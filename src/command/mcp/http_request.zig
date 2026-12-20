//! Scoped ordinary stdlib HTTP exchange for the consolidated MCP session.
//! One task owns each client/request (including TLS); no shared mutable TLS
//! context, custom Io adapter, readiness loop, retries, or automatic redirects.
const std = @import("std");
const Io = std.Io;
const response = @import("http_response.zig");
const header_limit = 64 * 1024;

pub const Config = response.Config;

/// Queue ownership transfers only after a successful put. The receiver must
/// deinit every message, including messages from canceled/retired exchanges.
pub const Message = struct {
    allocator: std.mem.Allocator,
    exchange_id: u64,
    json: []const u8,
    session: ?[]const u8 = null,

    pub fn deinit(self: Message) void {
        self.allocator.free(self.json);
        if (self.session) |sid| self.allocator.free(sid);
    }
};

pub const Request = struct {
    payload: []const u8,
    // The session validates/builds the payload and assigns upstream request IDs.
    expected_id: ?i64,
    method: enum { POST, DELETE } = .POST,
    session: ?[]const u8 = null,
    protocol: ?[]const u8 = null,
    /// A session can supply an earlier absolute deadline covering queue time.
    /// Otherwise the cfg timeout begins once, at run entry, not at each read.
    deadline: ?Io.Clock.Timestamp = null,
    /// Assigned by the session owner; never reuse while a queued event from a
    /// retired exchange can still arrive. Not a descriptor or reusable slot.
    exchange_id: u64 = 0,
    events: ?*Io.Queue(Message) = null,
};

/// Stable arena address: Reply's allocator and slices survive task return.
/// The caller owns this result and must deinit it, even after a lost race.
pub const Result = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    reply: response.Reply,

    pub fn deinit(self: *Result) void {
        const allocator = self.allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// All borrowed input and queue storage must outlive this call. The allocator
/// must support concurrent allocations when multiple exchanges/events use it.
/// Cancellation settles both tasks before releasing any borrowed storage.
pub fn run(allocator: std.mem.Allocator, io: Io, cfg: Config, input: Request) !*Result {
    return runUsingTrust(allocator, io, cfg, input, null);
}

const TestTrust = struct { der: []const u8, now: Io.Timestamp };
pub const testing = if (@import("builtin").is_test) struct {
    pub const runWithTrust = runUsingTrust;
} else struct {};

fn runUsingTrust(allocator: std.mem.Allocator, io: Io, cfg: Config, input: Request, trust: ?TestTrust) !*Result {
    var deadline = Io.Clock.Timestamp.fromNow(io, .{
        .raw = .fromSeconds(cfg.timeout),
        .clock = .awake,
    });
    try validate(cfg, input);
    if (input.deadline) |earlier| {
        if (earlier.clock != .awake) return error.InvalidConfiguration;
        if (earlier.raw.nanoseconds < deadline.raw.nanoseconds) deadline = earlier;
    }
    if (deadline.raw.nanoseconds <= Io.Clock.awake.now(io).nanoseconds) return error.Timeout;
    const Completion = union(enum) { exchange: anyerror!*Result, deadline: Io.Cancelable!void };
    var storage: [2]Completion = undefined;
    var tasks = Io.Select(Completion).init(io, &storage);
    defer while (tasks.cancel()) |completion| switch (completion) {
        .exchange => |result| if (result) |value| value.deinit() else |_| {},
        .deadline => {},
    };
    try tasks.concurrent(.exchange, exchange, .{ allocator, io, cfg, input, trust });
    try tasks.concurrent(.deadline, Io.Clock.Timestamp.wait, .{ deadline, io });
    switch (try tasks.await()) {
        .exchange => |result| {
            const value = try result;
            // The exchange may have completed before the deadline while its
            // task result sat unscheduled. The timer completion is not the
            // authority for the absolute deadline.
            if (deadline.raw.nanoseconds <= Io.Clock.awake.now(io).nanoseconds) {
                value.deinit();
                return error.Timeout;
            }
            return value;
        },
        .deadline => |result| {
            try result;
            return error.Timeout;
        },
    }
}

fn validate(cfg: Config, input: Request) !void {
    if (cfg.timeout == 0 or std.mem.indexOfAny(u8, cfg.token orelse "", "\r\n") != null or
        std.mem.indexOfAny(u8, input.protocol orelse "", "\r\n") != null or
        (input.session != null and !response.validSession(input.session.?))) return error.InvalidConfiguration;
    if (input.payload.len > response.limit) return error.FrameLimit;
    // Bound generated request metadata before duplicating credentials. Reserve
    // space for constant header names/values as well as the request target.
    const token_len = if (cfg.token) |value| value.len else 0;
    const session_len = if (input.session) |value| value.len else 0;
    const protocol_len = if (input.protocol) |value| value.len else 0;
    const metadata_size = cfg.url.len +| token_len +| session_len +| protocol_len +| 256;
    if (metadata_size > header_limit) return error.HeaderLimit;
    const uri = std.Uri.parse(cfg.url) catch return error.InvalidConfiguration;
    if ((!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) or
        uri.host == null or uri.user != null or uri.password != null) return error.InvalidConfiguration;
}

fn exchange(allocator: std.mem.Allocator, io: Io, cfg: Config, input: Request, trust: ?TestTrust) !*Result {
    const result = try allocator.create(Result);
    result.* = .{ .allocator = allocator, .arena = .init(allocator), .reply = undefined };
    errdefer result.deinit();
    const a = result.arena.allocator();
    result.reply = response.Reply.init(a, input.expected_id, @tagName(input.method), input.session != null);
    var headers: std.ArrayList(std.http.Header) = .empty;
    // Build all extra headers before exposing their stable slice to Request.
    try headers.append(a, .{ .name = "Accept", .value = "application/json, text/event-stream" });
    if (cfg.token) |token| try headers.append(a, .{
        .name = "Authorization",
        .value = try std.fmt.allocPrint(a, "Bearer {s}", .{token}),
    });
    if (input.session) |session| try headers.append(a, .{ .name = "MCP-Session-Id", .value = session });
    if (input.protocol) |protocol| try headers.append(a, .{ .name = "MCP-Protocol-Version", .value = protocol });
    var client: std.http.Client = .{ .allocator = a, .io = io, .read_buffer_size = header_limit };
    defer client.deinit();
    if (@import("builtin").is_test) {
        if (trust) |roots| {
            client.now = roots.now;
            try client.ca_bundle.bytes.appendSlice(a, roots.der);
            if (roots.der.len != 0) try client.ca_bundle.parseCert(a, 0, roots.now.toSeconds());
        }
    }
    var request = try client.request(if (input.method == .POST) .POST else .DELETE, try std.Uri.parse(cfg.url), .{
        .keep_alive = false,
        // Pass redirect statuses to Reply, which rejects them without reading
        // their bodies. Never resend a possibly side-effecting MCP request.
        .redirect_behavior = .unhandled,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = headers.items,
    });
    defer {
        // Even an early policy failure or an incomplete SSE body must close,
        // never drain for connection reuse during cancellation/cleanup.
        if (request.connection) |connection| connection.closing = true;
        request.deinit();
    }
    request.accept_encoding = @splat(false);
    request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
    if (input.method == .POST) {
        request.sendBodyComplete(@constCast(input.payload)) catch |err| return writeError(&request, err);
    } else request.sendBodiless() catch |err| return writeError(&request, err);
    var redirect_buffer: [0]u8 = .{};
    var head = request.receiveHead(&redirect_buffer) catch |err| return readError(&request, err);
    var session: ?[]const u8 = null;
    var it = head.head.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
            if (session != null) return error.InvalidSessionHeader;
            session = header.value;
        }
    }
    try result.reply.begin(@intCast(@backingInt(head.head.status)), session, head.head.content_type);
    if (result.reply.complete) return result;
    var transfer_buffer: [4096]u8 = undefined;
    const reader = head.reader(&transfer_buffer);
    while (!result.reply.complete) {
        // Never fill an arbitrary read buffer before feeding SSE: the matching
        // response may already be present while the HTTP stream remains open.
        const bytes = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                try result.reply.feed("", true);
                break;
            },
            else => return readError(&request, err),
        };
        try result.reply.feed(bytes, false);
        reader.toss(bytes.len);
        try publish(allocator, io, input, &result.reply);
    }
    return result;
}

fn publish(allocator: std.mem.Allocator, io: Io, input: Request, reply: *response.Reply) !void {
    const queue = input.events orelse return;
    for (reply.events.items) |json| {
        const message = try ownMessage(allocator, input.exchange_id, json, reply.session);
        try sendOwned(io, queue, message);
        reply.allocator.free(json);
    }
    reply.events.clearRetainingCapacity();
}

pub fn ownMessage(allocator: std.mem.Allocator, identity: u64, bytes: []const u8, session: ?[]const u8) !Message {
    const json = try allocator.dupe(u8, bytes);
    errdefer allocator.free(json);
    return .{ .allocator = allocator, .exchange_id = identity, .json = json, .session = if (session) |sid| try allocator.dupe(u8, sid) else null };
}

fn sendOwned(io: Io, queue: *Io.Queue(Message), message: Message) !void {
    errdefer message.deinit();
    try queue.putOne(io, message);
}

fn writeError(request: *std.http.Client.Request, err: anyerror) anyerror {
    return request.connection.?.stream_writer.err orelse err;
}

fn readError(request: *std.http.Client.Request, err: anyerror) anyerror {
    if (err == error.ReadFailed) {
        if (request.reader.body_err) |body_err| return body_err;
        if (request.connection.?.getReadError()) |read_err| return read_err;
    }
    return err;
}

test "ordinary HTTP exchange rejects unsafe configuration before starting work" {
    const io = std.testing.io;
    const payload = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    const cfg: Config = .{ .url = "http://127.0.0.1/", .token = null, .timeout = 1 };
    var bad = cfg;
    bad.token = "secret\r\ninjected: value";
    try std.testing.expectError(error.InvalidConfiguration, run(std.testing.allocator, io, bad, .{ .payload = payload, .expected_id = 1 }));
    var oversized: [header_limit]u8 = @splat('x');
    bad = cfg;
    bad.token = &oversized;
    try std.testing.expectError(error.HeaderLimit, run(std.testing.allocator, io, bad, .{ .payload = payload, .expected_id = 1 }));
    bad = cfg;
    bad.url = "https://user:password@example.com/";
    try std.testing.expectError(error.InvalidConfiguration, run(std.testing.allocator, io, bad, .{ .payload = payload, .expected_id = 1 }));
    try std.testing.expectError(error.InvalidConfiguration, run(std.testing.allocator, io, cfg, .{ .payload = payload, .expected_id = 1, .session = "bad session" }));
    try std.testing.expectError(error.InvalidConfiguration, run(std.testing.allocator, io, cfg, .{ .payload = payload, .expected_id = 1, .protocol = "bad\nversion" }));
    try std.testing.expectError(error.Timeout, run(std.testing.allocator, io, cfg, .{
        .payload = payload,
        .expected_id = 1,
        .deadline = .{ .clock = .awake, .raw = .{ .nanoseconds = 0 } },
    }));
}

fn exerciseEventOwnership(allocator: std.mem.Allocator) !void {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const payload = "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":1}";
    const event = "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":\"server\"}";
    var reply = response.Reply.init(arena.allocator(), 1, "POST", false);
    try reply.begin(200, "precompletion-session", "text/event-stream");
    try reply.feed("data: " ++ event ++ "\n\n", false);
    var storage: [1]Message = undefined;
    var queue: Io.Queue(Message) = .init(&storage);
    defer queue.close(io);
    const input: Request = .{ .payload = payload, .expected_id = 1, .exchange_id = 0x5eed, .events = &queue };
    try publish(allocator, io, input, &reply);
    const message = try queue.getOne(io);
    defer message.deinit();
    try std.testing.expectEqual(@as(u64, 0x5eed), message.exchange_id);
    try std.testing.expectEqualStrings(event, message.json);
    try std.testing.expectEqualStrings("precompletion-session", message.session.?);
    try std.testing.expectEqual(@as(usize, 0), reply.events.items.len);
    try std.testing.expect(!reply.complete);
    queue.close(io);
    try reply.feed("data: " ++ event ++ "\n\n", false);
    publish(allocator, io, input, &reply) catch |err| switch (err) {
        error.Closed => return,
        else => return err,
    };
    return error.ClosedQueueAcceptedMessage;
}

test "ordinary HTTP event ownership survives transfer, closed queue, and allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseEventOwnership, .{});
}

fn exerciseInvalidReply(allocator: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var reply = response.Reply.init(arena.allocator(), 1, "POST", false);
    defer reply.deinit();
    try reply.begin(200, null, "application/json");
    reply.feed("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[", true) catch |err| switch (err) {
        error.InvalidJson => return,
        else => return err,
    };
    return error.InvalidReplyAccepted;
}

test "ordinary HTTP reply allocations are released on invalid JSON and allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseInvalidReply, .{});
}

fn signalThenSend(io: Io, queue: *Io.Queue(Message), entered: *Io.Queue(u8), message: Message) !void {
    entered.putOne(io, 1) catch |err| {
        message.deinit();
        return err;
    };
    try sendOwned(io, queue, message);
}

test "ordinary HTTP canceled event send releases payload without disturbing queued message" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var storage: [1]Message = undefined;
    var queue: Io.Queue(Message) = .init(&storage);
    defer queue.close(io);
    var entered_storage: [1]u8 = undefined;
    var entered: Io.Queue(u8) = .init(&entered_storage);
    defer entered.close(io);
    const first: Message = .{
        .allocator = std.testing.allocator,
        .exchange_id = 1,
        .json = try std.testing.allocator.dupe(u8, "already queued"),
    };
    try sendOwned(io, &queue, first);
    // The first message remains queued until the sender of the second message
    // has joined. There is no capacity in which the canceled send can succeed.
    defer {
        queue.close(io);
        while (queue.getOne(io)) |message| message.deinit() else |_| {}
    }
    const second: Message = .{
        .allocator = std.testing.allocator,
        .exchange_id = 2,
        .json = try std.testing.allocator.dupe(u8, "canceled send"),
    };
    var sender = io.concurrent(signalThenSend, .{ io, &queue, &entered, second }) catch |err| {
        second.deinit();
        return err;
    };
    defer _ = sender.cancel(io) catch {};
    _ = try entered.getOne(io);
    try std.testing.expectError(error.Canceled, sender.cancel(io));
    const retained = try queue.getOne(io);
    defer retained.deinit();
    try std.testing.expectEqual(@as(u64, 1), retained.exchange_id);
    try std.testing.expectEqualStrings("already queued", retained.json);
}
