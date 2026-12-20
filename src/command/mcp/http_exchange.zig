//! Scoped curl exchange with incremental shared HTTP response parsing.
const std = @import("std");
const api = @import("../../api.zig");
const process = @import("../service/process.zig");
const response = @import("http_response.zig");
const child_exchange = @import("../service/exchange.zig");
const http_request = @import("http_request.zig");

pub const Config = response.Config;
pub const Reply = response.Reply;
const header_limit = 64 * 1024;

pub const Exchange = struct {
    child: std.process.Child,
    input: []const u8,
    offset: usize = 0,
    allocator: std.mem.Allocator,
    reply: Reply,
    response: std.ArrayList(u8) = .empty,
    headers_done: bool = false,

    pub fn init(ctx: api.Ctx, allocator: std.mem.Allocator, cfg: Config, request: http_request.Request) !Exchange {
        const method = @tagName(request.method);
        const session = request.session;
        const protocol = request.protocol;
        if (cfg.timeout == 0 or (!std.mem.eql(u8, method, "POST") and !std.mem.eql(u8, method, "DELETE")) or
            (session != null and !response.validSession(session.?)) or std.mem.indexOfAny(u8, protocol orelse "", "\r\n") != null or
            std.mem.indexOfAny(u8, cfg.token orelse "", "\r\n") != null) return error.InvalidConfiguration;
        var input: std.ArrayList(u8) = .empty;
        errdefer input.deinit(allocator);
        try line(allocator, &input, "url", cfg.url);
        try line(allocator, &input, "request", method);
        if (std.mem.eql(u8, method, "POST")) {
            try line(allocator, &input, "header", "Content-Type: application/json");
            try line(allocator, &input, "header", "Accept: application/json, text/event-stream");
            try line(allocator, &input, "data-binary", request.payload);
        }
        if (cfg.token) |token| try line(allocator, &input, "header", try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{token}));
        if (session) |sid| try line(allocator, &input, "header", try std.fmt.allocPrint(allocator, "MCP-Session-Id: {s}", .{sid}));
        if (protocol) |version| try line(allocator, &input, "header", try std.fmt.allocPrint(allocator, "MCP-Protocol-Version: {s}", .{version}));
        if (input.items.len > response.limit) return error.FrameLimit;

        const reply = Reply.init(allocator, request.expected_id, method, session != null);
        const owned_input = try input.toOwnedSlice(allocator);
        errdefer allocator.free(owned_input);
        var exchange: Exchange = .{
            .child = undefined,
            .input = owned_input,
            .allocator = allocator,
            .reply = reply,
        };
        const timeout = try std.fmt.allocPrint(allocator, "{d}", .{cfg.timeout});
        const environment = try api.childEnvironment(allocator, ctx, ctx.extra_env);
        exchange.child = try std.process.spawn(ctx.io, .{
            .argv = &.{ "curl", "--disable", "--silent", "--no-buffer", "--include", "--suppress-connect-headers", "--max-time", timeout, "--config", "-" },
            .environ_map = environment,
            .pgid = 0,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        return exchange;
    }

    pub fn inputSlice(self: *const Exchange) []const u8 {
        return self.input[self.offset..][0..@min(self.input.len - self.offset, process.pipe_write_limit)];
    }
    pub fn wrote(self: *Exchange, n: usize) void {
        self.offset += @min(n, self.input.len - self.offset);
    }
    pub fn closeInput(self: *Exchange, io: std.Io) void {
        if (self.child.stdin) |pipe| pipe.close(io);
        self.child.stdin = null;
    }

    /// Feed raw curl stdout bytes; parsing and response policy live in Reply.
    pub fn feed(self: *Exchange, bytes: []const u8, eof: bool) !void {
        if (self.reply.complete) return;
        if (!self.headers_done) {
            try self.response.appendSlice(self.allocator, bytes);
            try self.parseHeaders();
            if (self.headers_done) {
                try self.reply.feed(self.response.items, eof);
                self.response.clearRetainingCapacity();
            } else if (eof) return error.InvalidHttpResponse;
        } else try self.reply.feed(bytes, eof);
    }

    fn parseHeaders(self: *Exchange) !void {
        while (true) {
            const end = std.mem.indexOf(u8, self.response.items, "\r\n\r\n") orelse std.mem.indexOf(u8, self.response.items, "\n\n") orelse {
                if (self.response.items.len > header_limit) return error.HeaderLimit;
                return;
            };
            if (end > header_limit) return error.HeaderLimit;
            const sep: usize = if (std.mem.startsWith(u8, self.response.items[end..], "\r\n\r\n")) 4 else 2;
            const block = self.response.items[0..end];
            var it = std.mem.splitScalar(u8, block, '\n');
            const status_line = std.mem.trimEnd(u8, it.next() orelse return error.InvalidHttpResponse, "\r");
            var words = std.mem.tokenizeScalar(u8, status_line, ' ');
            const version = words.next() orelse return error.InvalidHttpResponse;
            if (!std.mem.startsWith(u8, version, "HTTP/")) return error.InvalidHttpResponse;
            const status = try std.fmt.parseInt(u16, words.next() orelse return error.InvalidHttpResponse, 10);
            if (status < 200) {
                consumePrefix(&self.response, end + sep);
                continue;
            }
            var session: ?[]const u8 = null;
            var content_type: ?[]const u8 = null;
            while (it.next()) |raw| {
                const head = std.mem.trimEnd(u8, raw, "\r");
                if (head.len == 0) continue;
                const colon = std.mem.indexOfScalar(u8, head, ':') orelse return error.InvalidHttpResponse;
                const key = head[0..colon];
                const value = std.mem.trim(u8, head[colon + 1 ..], " \t");
                if (std.ascii.eqlIgnoreCase(key, "MCP-Session-Id")) session = value else if (std.ascii.eqlIgnoreCase(key, "Content-Type")) content_type = value;
            }
            try self.reply.begin(status, session, content_type);
            consumePrefix(&self.response, end + sep);
            self.headers_done = true;
            return;
        }
    }

    pub fn deinit(self: *Exchange, io: std.Io) void {
        self.dispose(io, false);
    }

    fn dispose(self: *Exchange, io: std.Io, transfer_reply: bool) void {
        self.child.kill(io);
        if (self.child.stdin) |pipe| pipe.close(io);
        if (self.child.stdout) |pipe| pipe.close(io);
        if (self.child.stderr) |pipe| pipe.close(io);
        self.response.deinit(self.allocator);
        if (!transfer_reply) self.reply.deinit();
        self.allocator.free(self.input);
    }
};

const RunCompletion = union(enum) {
    input: anyerror!void,
    output: anyerror!void,
    child: anyerror!std.process.Child.Term,
    deadline: std.Io.Cancelable!void,
};

const PipeTask = struct { io: std.Io, file: std.Io.File, exchange: *Exchange, message_allocator: std.mem.Allocator = std.heap.page_allocator };

/// One-shot curl exchange. Each pipe direction, the owned child wait, and the
/// absolute deadline are independent tasks. The caller receives an arena-owned
/// reply and owns it through http_request.Result; emitted server messages use
/// the caller allocator and can safely outlive this exchange.
pub fn run(ctx: api.Ctx, allocator: std.mem.Allocator, cfg: Config, request: http_request.Request) !*http_request.Result {
    if (cfg.timeout == 0) return error.InvalidConfiguration;
    var deadline = std.Io.Clock.Timestamp.fromNow(ctx.io, .{ .raw = .fromSeconds(cfg.timeout), .clock = .awake });
    if (request.deadline) |earlier| {
        if (earlier.clock != .awake) return error.InvalidConfiguration;
        if (earlier.raw.nanoseconds < deadline.raw.nanoseconds) deadline = earlier;
    }
    if (deadline.raw.nanoseconds <= std.Io.Clock.awake.now(ctx.io).nanoseconds) return error.Timeout;
    const result = try allocator.create(http_request.Result);
    result.* = .{ .allocator = allocator, .arena = .init(allocator), .reply = undefined };
    errdefer result.deinit();
    const a = result.arena.allocator();
    var exchange = try Exchange.init(ctx, a, cfg, request);
    var completion_storage: [4]RunCompletion = undefined;
    var tasks = std.Io.Select(RunCompletion).init(ctx.io, &completion_storage);
    var exchange_owned = true;
    const stdin_pipe = exchange.child.stdin;
    const stdout_pipe = exchange.child.stdout;
    var stdin_unscheduled = stdin_pipe != null;
    var stdout_unscheduled = stdout_pipe != null;
    defer {
        // Cancel/join scheduled workers before closing any pipe they may touch.
        tasks.cancelDiscard();
        if (stdin_unscheduled) {
            if (stdin_pipe) |pipe| pipe.close(ctx.io);
            exchange.child.stdin = null;
        }
        if (stdout_unscheduled) {
            if (stdout_pipe) |pipe| pipe.close(ctx.io);
            exchange.child.stdout = null;
        }
        if (exchange_owned) exchange.deinit(ctx.io);
    }

    if (deadline.raw.nanoseconds <= std.Io.Clock.awake.now(ctx.io).nanoseconds) return error.Timeout;
    try tasks.concurrent(.input, writePipe, .{PipeTask{ .io = ctx.io, .file = stdin_pipe orelse return error.MissingPipe, .exchange = &exchange }});
    exchange.child.stdin = null;
    stdin_unscheduled = false;
    try tasks.concurrent(.output, readPipe, .{ PipeTask{ .io = ctx.io, .file = stdout_pipe orelse return error.MissingPipe, .exchange = &exchange, .message_allocator = allocator }, request });
    exchange.child.stdout = null;
    stdout_unscheduled = false;
    try tasks.concurrent(.child, waitChild, .{ ctx.io, &exchange.child });
    try tasks.concurrent(.deadline, std.Io.Clock.Timestamp.wait, .{ deadline, ctx.io });

    var child_status: ?std.process.Child.Term = null;
    var child_wait_failed = false;
    while (true) switch (try tasks.await()) {
        .input => |completion| try completion,
        .output => |completion| {
            // Deadline precedence applies to failures too: curl's own timeout
            // can close stdout at the same instant as our deadline, making the
            // parser report EOF/InvalidHttpResponse. Observe the absolute
            // deadline before propagating that terminal parser result.
            if (deadline.raw.nanoseconds <= std.Io.Clock.awake.now(ctx.io).nanoseconds) return error.Timeout;
            // This completion joins the only parser task. Its successful
            // return, not a concurrent read of Exchange.reply, establishes a
            // complete response (possibly before curl reaches EOF).
            try completion;
            if (deadline.raw.nanoseconds <= std.Io.Clock.awake.now(ctx.io).nanoseconds) return error.Timeout;
            break;
        },
        .child => |completion| {
            // curl may exit while valid response bytes remain buffered in the
            // pipe. Record status but let the reader/parser settle the result.
            if (completion) |status| {
                child_status = status;
            } else |_| {
                child_wait_failed = true;
            }
        },
        .deadline => |completion| {
            try completion;
            return error.Timeout;
        },
    };

    // A matching response can precede EOF on an SSE stream. Join/cancel every
    // pipe and wait task before killing curl or releasing parser/request memory.
    tasks.cancelDiscard();
    if ((child_status == null or child_wait_failed) and exchange.child.id != null) exchange.child.kill(ctx.io);
    if (deadline.raw.nanoseconds <= std.Io.Clock.awake.now(ctx.io).nanoseconds) return error.Timeout;
    if (request.events != null) exchange.reply.events.clearRetainingCapacity();
    result.reply = exchange.reply;
    exchange.reply = undefined;
    exchange.dispose(ctx.io, true);
    exchange_owned = false;
    return result;
}

fn writePipe(task: PipeTask) !void {
    defer task.file.close(task.io);
    var offset: usize = 0;
    const bytes = task.exchange.input;
    while (offset < bytes.len) {
        const end = @min(bytes.len, offset + process.pipe_write_limit);
        task.file.writeStreamingAll(task.io, bytes[offset..end]) catch |err| switch (err) {
            error.BrokenPipe => return,
            else => return err,
        };
        offset = end;
    }
}

fn readPipe(task: PipeTask, request: http_request.Request) !void {
    defer task.file.close(task.io);
    var buffer: [16 * 1024]u8 = undefined;
    while (!task.exchange.reply.complete) {
        const n = task.file.readStreaming(task.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
        if (n == 0) {
            try task.exchange.feed("", true);
            break;
        }
        try task.exchange.feed(buffer[0..n], false);
        try publishEventsUsing(task.message_allocator, task.io, request, &task.exchange.reply);
    }
}

fn publishEvents(io: std.Io, request: http_request.Request, reply: *Reply) !void {
    return publishEventsUsing(std.heap.page_allocator, io, request, reply);
}
fn publishEventsUsing(allocator: std.mem.Allocator, io: std.Io, request: http_request.Request, reply: *Reply) !void {
    const queue = request.events orelse return;
    for (reply.events.items) |bytes| {
        const message = try http_request.ownMessage(allocator, request.exchange_id, bytes, reply.session);
        errdefer message.deinit();
        try queue.putOne(io, message);
    }
    reply.events.clearRetainingCapacity();
}

fn waitChild(io: std.Io, child: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
    return child_exchange.wait(io, child);
}

fn line(a: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    try out.appendSlice(a, key);
    try out.appendSlice(a, " = ");
    try out.appendSlice(a, try std.json.Stringify.valueAlloc(a, value, .{}));
    try out.append(a, '\n');
}
fn consumePrefix(buffer: *std.ArrayList(u8), count: usize) void {
    std.mem.copyForwards(u8, buffer.items[0 .. buffer.items.len - count], buffer.items[count..]);
    buffer.items.len -= count;
}

test "curl exchange runner validates before spawning and returns compatible result ownership" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    const request: http_request.Request = .{ .payload = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", .expected_id = 1 };
    const cfg: Config = .{ .url = "http://127.0.0.1/", .token = null, .timeout = 1 };
    var invalid = cfg;
    invalid.timeout = 0;
    try std.testing.expectError(error.InvalidConfiguration, run(ctx, std.testing.allocator, invalid, request));
    try std.testing.expectError(error.Timeout, run(ctx, std.testing.allocator, cfg, .{
        .payload = request.payload,
        .expected_id = 1,
        .deadline = .{ .clock = .awake, .raw = .{ .nanoseconds = 0 } },
    }));
}

test "curl exchange publishes owned precompletion server events" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const payload = "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":1}";
    var reply = Reply.init(arena.allocator(), 1, "POST", false);
    defer reply.deinit();
    try reply.begin(200, "curl-precompletion-session", "text/event-stream");
    try reply.feed("data: {\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":2}\n\n", false);
    var storage: [1]http_request.Message = undefined;
    var queue: std.Io.Queue(http_request.Message) = .init(&storage);
    defer queue.close(std.testing.io);
    try publishEvents(std.testing.io, .{ .payload = payload, .expected_id = 1, .exchange_id = 44, .events = &queue }, &reply);
    const event = try queue.getOne(std.testing.io);
    defer event.deinit();
    try std.testing.expectEqual(@as(u64, 44), event.exchange_id);
    try std.testing.expectEqualStrings("curl-precompletion-session", event.session.?);
    try std.testing.expect(!reply.complete);
    try std.testing.expectEqual(@as(usize, 0), reply.events.items.len);
}
