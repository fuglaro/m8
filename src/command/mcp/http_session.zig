//! Persistent HTTP session: one protocol owner, independently scoped socket and HTTP tasks.
const std = @import("std");
const api = @import("../../api.zig");
const service = @import("../service.zig");
const process = @import("../service/process.zig");
const http_request = @import("http_request.zig");
const Config = http_request.Config;
const broker = @import("broker.zig");
const Io = std.Io;
const frame_limit = 64 * 1024 * 1024;
const aggregate_limit = 256 * 1024 * 1024;
const max_clients = 64;
const protocol = "2025-03-26";
const init_payload = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"roots\":{\"listChanged\":false}},\"clientInfo\":{\"name\":\"m8\",\"version\":\"1\"}}}";
const initialized_payload = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
// One session-wide allocation budget, shared by scoped workers. This retains
// the existing aggregate limit even while results/messages await the owner.
// No resizing in place: the normal allocator fallback reserves both copies.
const Budget = struct {
    used: std.atomic.Value(usize) = .init(0),
    exhausted: std.atomic.Value(bool) = .init(false),

    fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        var used = self.used.load(.monotonic);
        while (true) {
            if (len > aggregate_limit -| used) {
                self.exhausted.store(true, .release);
                return null;
            }
            used = self.used.cmpxchgWeak(used, used + len, .monotonic, .monotonic) orelse break;
        }
        return std.heap.page_allocator.rawAlloc(len, alignment, ret) orelse {
            _ = self.used.fetchSub(len, .monotonic);
            return null;
        };
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ptr: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        std.heap.page_allocator.rawFree(bytes, alignment, ret);
        _ = self.used.fetchSub(bytes.len, .monotonic);
    }
};

const Client = struct {
    stream: ?Io.net.Stream = null,
    generation: u64 = 0,
    group: Io.Group = .init,
    read_chunk: ?*[8192]u8 = null,
    read_running: bool = false,
    write_running: bool = false,
    watching: bool = false,
    original_id: ?std.json.Value = null,
    wrapped_id: ?i64 = null,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    input: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,
    sent: usize = 0,
    half_closed: bool = false,
    request: ?std.json.Value = null,
    dispatched: bool = false,
    done: bool = false,
    deadline: i96 = 0,

    // The client group is cancelled before its arena is freed.
    fn readBuffer(self: *Client) !*[8192]u8 {
        if (self.read_chunk == null) self.read_chunk = try self.arena.allocator().create([8192]u8);
        return self.read_chunk.?;
    }
};
const Kind = enum { call, initialize, initialized, answer, cancel, delete };
const Transfer = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    active: bool = false,
    identity: u64 = 0,
    group: Io.Group = .init,
    kind: Kind = .call,
    client: ?usize = null,
    deadline: i96 = 0,
};
const Phase = enum { initializing, barrier, ready, failed, stopping };
fn now(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}
fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(key) else null;
}
fn json(a: std.mem.Allocator, v: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, v, .{});
}
const Owner = struct {
    ctx: api.Ctx,
    cfg: Config,
    events: ?*Io.Queue(Completion) = null,
    allocator: std.mem.Allocator = std.heap.page_allocator,
    next_identity: u64 = 1,
    next_id: i64 = 1,
    clients: [max_clients]Client = @splat(.{}),
    transfers: [max_clients + 16]Transfer = @splat(.{}),
    session_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    profile_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    session: ?[]const u8 = null,
    profile: ?std.json.Value = null,
    root_result: std.json.Value,
    phase: Phase = .initializing,
    recovering: bool = false,

    fn deadline(self: *Owner) i96 {
        return now(self.ctx.io) + @as(i96, self.cfg.timeout) * std.time.ns_per_s;
    }

    fn closeClient(self: *Owner, i: usize) void {
        const cl = &self.clients[i];
        const stream = cl.stream orelse return;
        for (&self.transfers) |*t| if (t.active and t.client == i) self.closeTransfer(t);
        cl.group.cancel(self.ctx.io);
        stream.close(self.ctx.io);
        cl.arena.deinit();
        const generation = cl.generation;
        cl.* = .{ .generation = generation, .arena = .init(self.allocator) };
    }

    fn disconnectClient(self: *Owner, i: usize) void {
        const cl = &self.clients[i];
        if (cl.dispatched and !cl.done and self.phase == .ready) {
            if (cl.wrapped_id) |id| {
                const payload = json(cl.arena.allocator(), .{ .jsonrpc = "2.0", .method = "notifications/cancelled", .params = .{ .requestId = id } }) catch {
                    self.closeClient(i);
                    return;
                };
                self.start(.cancel, null, payload) catch {};
            }
        }
        self.closeClient(i);
    }

    fn closeTransfer(self: *Owner, t: *Transfer) void {
        t.group.cancel(self.ctx.io);
        t.arena.deinit();
        t.* = .{ .arena = .init(self.allocator) };
    }

    fn start(self: *Owner, kind: Kind, client: ?usize, payload: []const u8) !void {
        for (&self.transfers) |*t| if (!t.active) {
            errdefer self.closeTransfer(t);
            const a = t.arena.allocator();
            t.kind = kind;
            t.client = client;
            t.deadline = self.deadline();
            t.identity = self.next_identity;
            self.next_identity = std.math.add(u64, self.next_identity, 1) catch return error.IdentityExhausted;
            const input: http_request.Request = .{
                .payload = try a.dupe(u8, payload),
                .session = if (self.session) |sid| try a.dupe(u8, sid) else null,
                .protocol = if (kind == .initialize) null else protocol,
                .method = if (kind == .delete) .DELETE else .POST,
                .deadline = .{ .raw = .{ .nanoseconds = t.deadline }, .clock = .awake },
                .exchange_id = t.identity,
            };
            try t.group.concurrent(self.ctx.io, transferTask, .{ self.ctx, self.allocator, self.cfg, input, self.events.? });
            t.active = true;
            return;
        };
        return error.TooManyExchanges;
    }

    fn queue(self: *Owner, i: usize, bytes: []const u8, final: bool) !void {
        const cl = &self.clients[i];
        if (bytes.len + 1 > frame_limit -| cl.output.items.len) return error.FrameLimit;
        try cl.output.appendSlice(cl.arena.allocator(), bytes);
        try cl.output.append(cl.arena.allocator(), '\n');
        cl.done = final;
    }

    fn failClient(self: *Owner, i: usize, text: []const u8) !void {
        const cl = &self.clients[i];
        if (cl.request) |request| {
            if (get(request, "id")) |id| {
                try self.queue(i, try broker.rpcError(cl.arena.allocator(), cl.original_id orelse id, -32603, text), true);
                return;
            }
        }
        self.closeClient(i);
    }

    fn failSession(self: *Owner) !void {
        self.phase = .failed;
        for (&self.transfers) |*t| if (t.active) self.closeTransfer(t);
        for (&self.clients, 0..) |*cl, i| if (cl.stream != null and !cl.done) try self.failClient(i, "upstream session unavailable");
    }

    fn expired(self: *Owner) !void {
        // Nothing in flight is replayed: its application outcome is unknown.
        for (&self.transfers) |*t| if (t.active) {
            if (t.client) |i| try self.failClient(i, "upstream session expired; call outcome uncertain");
            self.closeTransfer(t);
        };
        if (self.recovering or self.phase != .ready) return self.failSession();
        self.recovering = true;
        self.phase = .initializing;
        _ = self.session_arena.reset(.free_all);
        self.session = null;
        self.start(.initialize, null, init_payload) catch {
            try self.failSession();
        };
    }

    fn dispatch(self: *Owner, i: usize) !void {
        const cl = &self.clients[i];
        const request = cl.request orelse return;
        if (cl.dispatched or cl.done) return;
        const method = get(request, "method") orelse {
            self.closeClient(i);
            return;
        };
        if (method != .string) {
            self.closeClient(i);
            return;
        }
        if (std.mem.eql(u8, method.string, "notifications/initialized")) {
            self.closeClient(i);
            return;
        }
        if (self.phase == .failed) return self.failClient(i, "upstream session unavailable");
        if (self.phase != .ready) return;
        cl.dispatched = true;
        const a = cl.arena.allocator();
        if (std.mem.eql(u8, method.string, "initialize")) {
            const id = get(request, "id") orelse {
                self.closeClient(i);
                return;
            };
            try self.queue(i, try broker.response(a, id, self.profile.?), true);
        } else if (std.mem.eql(u8, method.string, "ping")) {
            if (get(request, "id")) |id| try self.queue(i, try broker.response(a, id, .{ .object = .empty }), true) else self.closeClient(i);
        } else {
            var forwarded = request;
            if (get(request, "id")) |id| {
                cl.original_id = id;
                cl.wrapped_id = self.next_id;
                self.next_id = std.math.add(i64, self.next_id, 1) catch return error.IdentityExhausted;
                // The parsed map belongs to this client only.
                try forwarded.object.put(a, "id", .{ .integer = cl.wrapped_id.? });
            }
            self.start(.call, i, try json(a, forwarded)) catch {
                try self.failClient(i, "cannot start upstream exchange");
            };
        }
    }

    fn event(self: *Owner, t: *Transfer, bytes: []const u8) !void {
        const a = t.arena.allocator();
        const msg = try broker.validEnvelope(a, bytes);
        const method = get(msg, "method") orelse return;
        if (get(msg, "id")) |id| {
            const reply = if (method == .string and std.mem.eql(u8, method.string, "ping"))
                try broker.response(a, id, .{ .object = .empty })
            else if (method == .string and std.mem.eql(u8, method.string, "roots/list"))
                try broker.response(a, id, self.root_result)
            else
                try broker.rpcError(a, id, -32601, "method not found");
            try self.start(.answer, null, reply);
        } else if (t.client) |i| try self.queue(i, bytes, false);
    }

    fn cacheProfile(self: *Owner, result: std.json.Value) !void {
        const version = get(result, "protocolVersion") orelse return error.InvalidInitReply;
        const caps = get(result, "capabilities") orelse return error.InvalidInitReply;
        if (version != .string or !std.mem.eql(u8, version.string, protocol) or caps != .object) return error.IncompatibleUpstreamProfile;
        if (self.profile) |original| {
            if (!sameValue(get(original, "capabilities").?, caps)) return error.IncompatibleUpstreamProfile;
        } else {
            const a = self.profile_arena.allocator();
            self.profile = try std.json.parseFromSliceLeaky(std.json.Value, a, try json(a, result), .{ .allocate = .alloc_always });
        }
    }

    fn finished(self: *Owner, t: *Transfer, completed: *http_request.Result) !void {
        const ex = &completed.reply;
        if (t.kind == .initialize and ex.session != null and self.session == null)
            self.session = try self.session_arena.allocator().dupe(u8, ex.session.?);
        switch (t.kind) {
            .initialize => {
                const bytes = ex.final orelse return error.InvalidInitReply;
                const msg = try broker.validEnvelope(t.arena.allocator(), bytes);
                const result = get(msg, "result") orelse return error.InvalidInitReply;
                try self.cacheProfile(result);
                self.closeTransfer(t);
                self.phase = .barrier;
                self.start(.initialized, null, initialized_payload) catch {
                    try self.failSession();
                };
            },
            .initialized => {
                self.closeTransfer(t);
                self.phase = .ready;
                self.recovering = false;
            },
            .call => {
                if (t.client) |i| {
                    if (ex.final) |bytes| {
                        const cl = &self.clients[i];
                        var reply = try broker.validEnvelope(cl.arena.allocator(), bytes);
                        if (cl.original_id) |id| try reply.object.put(cl.arena.allocator(), "id", id);
                        try self.queue(i, try json(cl.arena.allocator(), reply), true);
                    } else self.closeClient(i);
                }
                self.closeTransfer(t);
            },
            .answer, .cancel, .delete => self.closeTransfer(t),
        }
    }

    fn transferError(self: *Owner, t: *Transfer, err: anyerror) !void {
        // DELETE is best effort, including an already expired session. It must
        // never restart initialization or move a stopping owner into failed.
        if (t.kind == .delete) {
            self.closeTransfer(t);
            return;
        }
        if (err == error.SessionExpired) return self.expired();
        switch (t.kind) {
            .initialize, .initialized, .answer => try self.failSession(),
            .call => {
                if (t.client) |i| try self.failClient(i, "upstream exchange failed; call outcome uncertain");
                self.closeTransfer(t);
            },
            .cancel, .delete => self.closeTransfer(t),
        }
    }

    fn readClient(self: *Owner, i: usize, n: usize) !void {
        const cl = &self.clients[i];
        if (n == 0) cl.half_closed = true;
        if (cl.request == null) {
            if (n > frame_limit -| cl.input.items.len) {
                self.closeClient(i);
                return;
            }
            try cl.input.appendSlice(cl.arena.allocator(), cl.read_chunk.?[0..n]);
            const end = std.mem.indexOfScalar(u8, cl.input.items, '\n') orelse if (cl.half_closed) cl.input.items.len else return;
            const raw = std.mem.trimEnd(u8, cl.input.items[0..end], "\r");
            cl.request = broker.validEnvelope(cl.arena.allocator(), raw) catch {
                self.closeClient(i);
                return;
            };
        }
    }

    fn memory(self: *Owner) usize {
        var total = self.session_arena.queryCapacity() + self.profile_arena.queryCapacity();
        for (&self.clients) |*cl| total += cl.arena.queryCapacity();
        for (&self.transfers) |*t| total += t.arena.queryCapacity();
        return total;
    }
};

fn sameValue(lhs: std.json.Value, rhs: std.json.Value) bool {
    if (std.meta.activeTag(lhs) != std.meta.activeTag(rhs)) return false;
    return switch (lhs) {
        .null => true,
        .bool => |v| v == rhs.bool,
        .integer => |v| v == rhs.integer,
        .float => |v| v == rhs.float,
        .number_string => |v| std.mem.eql(u8, v, rhs.number_string),
        .string => |v| std.mem.eql(u8, v, rhs.string),
        .array => |v| blk: {
            if (v.items.len != rhs.array.items.len) break :blk false;
            for (v.items, rhs.array.items) |x, y| if (!sameValue(x, y)) break :blk false;
            break :blk true;
        },
        .object => |v| blk: {
            if (v.count() != rhs.object.count()) break :blk false;
            var it = v.iterator();
            while (it.next()) |entry| if (!sameValue(entry.value_ptr.*, rhs.object.get(entry.key_ptr.*) orelse break :blk false)) break :blk false;
            break :blk true;
        },
    };
}

const ClientEvent = struct { slot: usize, generation: u64, result: anyerror!usize };
const Peer = struct { slot: usize, generation: u64 };
const TransferResult = struct { identity: u64, result: anyerror!*http_request.Result };
const Completion = union(enum) {
    accept: anyerror!Io.net.Stream,
    read: ClientEvent,
    write: ClientEvent,
    closed: Peer,
    timeout: Peer,
    message: http_request.Message,
    transfer: TransferResult,
    interrupt,
};

fn dispose(io: Io, event: Completion) void {
    switch (event) {
        .accept => |result| if (result) |stream| stream.close(io) else |_| {},
        .message => |message| message.deinit(),
        .transfer => |done| if (done.result) |result| result.deinit() else |_| {},
        else => {},
    }
}
fn send(io: Io, events: *Io.Queue(Completion), event: Completion) Io.Cancelable!void {
    events.putOne(io, event) catch |err| {
        dispose(io, event);
        if (err == error.Canceled) return error.Canceled;
    };
}
fn acceptTask(io: Io, server: *Io.net.Server, events: *Io.Queue(Completion)) Io.Cancelable!void {
    // Only one accept is outstanding. The owner rearms after adopting its result.
    try send(io, events, .{ .accept = server.accept(io) });
}
fn interruptTask(io: Io, events: *Io.Queue(Completion)) Io.Cancelable!void {
    process.awaitInterrupt(io) catch |err| {
        if (err == error.Canceled) return error.Canceled;
    };
    try send(io, events, .interrupt);
}
fn readTask(io: Io, stream: Io.net.Stream, slot: usize, generation: u64, buffer: []u8, events: *Io.Queue(Completion)) Io.Cancelable!void {
    var vectors = [1][]u8{buffer};
    try send(io, events, .{ .read = .{ .slot = slot, .generation = generation, .result = stream.read(io, &vectors) } });
}
fn writeTask(io: Io, allocator: std.mem.Allocator, stream: Io.net.Stream, slot: usize, generation: u64, bytes: []u8, events: *Io.Queue(Completion)) Io.Cancelable!void {
    defer allocator.free(bytes);
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    const result: anyerror!usize = result: {
        writer.interface.writeAll(bytes) catch |err| break :result writer.err orelse err;
        writer.interface.flush() catch |err| break :result writer.err orelse err;
        break :result bytes.len;
    };
    try send(io, events, .{ .write = .{ .slot = slot, .generation = generation, .result = result } });
}
fn peerTask(io: Io, stream: Io.net.Stream, peer: Peer, events: *Io.Queue(Completion)) Io.Cancelable!void {
    @import("../service/connection.zig").waitForFullClose(io, stream) catch |err| {
        if (err == error.Canceled) return error.Canceled;
    };
    try send(io, events, .{ .closed = peer });
}
fn timeoutTask(io: Io, end: i96, peer: Peer, events: *Io.Queue(Completion)) Io.Cancelable!void {
    try (Io.Clock.Timestamp{ .raw = .{ .nanoseconds = end }, .clock = .awake }).wait(io);
    try send(io, events, .{ .timeout = peer });
}
fn concreteExchange(ctx: api.Ctx, allocator: std.mem.Allocator, cfg: Config, input: http_request.Request) anyerror!*http_request.Result {
    if (comptime @import("build_options").no_curl_dep)
        return http_request.run(allocator, ctx.io, cfg, input)
    else
        return @import("http_exchange.zig").run(ctx, allocator, cfg, input);
}
fn getMessage(io: Io, messages: *Io.Queue(http_request.Message)) anyerror!http_request.Message {
    return messages.getOne(io);
}

// This scope serializes precompletion messages and the terminal result into the
// same owner queue. Even when result wins the select, every already parsed
// message is forwarded first. Cancellation disposes lost-race allocations.
fn transferTask(ctx: api.Ctx, allocator: std.mem.Allocator, cfg: Config, input: http_request.Request, events: *Io.Queue(Completion)) Io.Cancelable!void {
    transferLoop(ctx, allocator, cfg, input, events) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        try send(ctx.io, events, .{ .transfer = .{ .identity = input.exchange_id, .result = err } });
    };
}
fn transferLoop(ctx: api.Ctx, allocator: std.mem.Allocator, cfg: Config, input: http_request.Request, events: *Io.Queue(Completion)) !void {
    var message_storage: [8]http_request.Message = undefined;
    var messages: Io.Queue(http_request.Message) = .init(&message_storage);
    defer messages.close(ctx.io);
    defer {
        var remaining: [8]http_request.Message = undefined;
        while (true) {
            const n = messages.getUncancelable(ctx.io, &remaining, 0) catch break;
            for (remaining[0..n]) |message| message.deinit();
            if (n == 0) break;
        }
    }
    const Event = union(enum) { result: anyerror!*http_request.Result, message: anyerror!http_request.Message };
    var storage: [2]Event = undefined;
    var tasks = Io.Select(Event).init(ctx.io, &storage);
    defer while (tasks.cancel()) |event| switch (event) {
        .result => |result| if (result) |value| value.deinit() else |_| {},
        .message => |result| if (result) |message| message.deinit() else |_| {},
    };
    var owned = input;
    owned.events = &messages;
    try tasks.concurrent(.result, concreteExchange, .{ ctx, allocator, cfg, owned });
    try tasks.concurrent(.message, getMessage, .{ ctx.io, &messages });
    while (true) switch (try tasks.await()) {
        .message => |result| {
            const message = result catch |err| {
                if (err == error.Canceled) return error.Canceled;
                return;
            };
            try send(ctx.io, events, .{ .message = message });
            try tasks.concurrent(.message, getMessage, .{ ctx.io, &messages });
        },
        .result => |result| {
            var value = result;
            // Retain result ownership until all earlier messages are delivered.
            defer if (value) |success| success.deinit() else |_| {};
            while (tasks.cancel()) |event| switch (event) {
                .message => |pending| if (pending) |message| try send(ctx.io, events, .{ .message = message }) else |_| {},
                .result => unreachable,
            };
            var remaining: [8]http_request.Message = undefined;
            while (true) {
                const n = messages.get(ctx.io, &remaining, 0) catch |err| {
                    if (err == error.Canceled) return error.Canceled;
                    break;
                };
                // Each send consumes ownership even on failure.
                for (remaining[0..n], 0..) |message, i| send(ctx.io, events, .{ .message = message }) catch |err| {
                    for (remaining[i + 1 .. n]) |rest| rest.deinit();
                    return err;
                };
                if (n == 0) break;
            }
            const terminal = value;
            value = error.Canceled;
            try send(ctx.io, events, .{ .transfer = .{ .identity = input.exchange_id, .result = terminal } });
            return;
        },
    };
}

/// One endpoint owner; only this task mutates protocol and client state.
pub fn run(ctx: api.Ctx, cfg: Config) !u8 {
    const signals = process.Signals.init();
    defer signals.deinit();
    if (process.wakeFd() < 0) return error.WakeUnavailable;
    const stdin = ctx.stdin orelse return error.MissingEndpointStdin;
    const raw = try stdin.allocRemaining(ctx.arena, .limited(256));
    const endpoint = std.mem.trimEnd(u8, raw, "\r\n");
    if (endpoint.len == 0 or std.mem.indexOfAny(u8, endpoint, "\r\n\x00") != null) return error.InvalidSocketPath;
    var listener = try service.listenRestricted(ctx.io, ctx.arena, endpoint);
    defer listener.deinit(ctx.io);
    var storage: [2 * max_clients + 32]Completion = undefined;
    var events: Io.Queue(Completion) = .init(&storage);
    defer events.close(ctx.io);
    defer {
        var pending: [16]Completion = undefined;
        while (true) {
            const n = events.getUncancelable(ctx.io, &pending, 0) catch break;
            for (pending[0..n]) |event| dispose(ctx.io, event);
            if (n == 0) break;
        }
    }
    var budget: Budget = .{};
    const allocator = budget.allocator();
    // Queue disposal runs after all groups are joined, but before budget storage
    // leaves this scope. All result/message allocations borrow this allocator.
    var owner: Owner = .{ .ctx = ctx, .cfg = cfg, .events = &events, .allocator = allocator, .root_result = try broker.roots(ctx), .clients = undefined, .session_arena = .init(allocator), .profile_arena = .init(allocator) };
    for (&owner.clients) |*cl| cl.* = .{ .arena = .init(allocator) };
    for (&owner.transfers) |*t| t.arena = .init(allocator);
    defer owner.session_arena.deinit();
    defer owner.profile_arena.deinit();
    defer for (0..max_clients) |i| owner.closeClient(i);
    defer for (&owner.transfers) |*t| if (t.active) owner.closeTransfer(t);
    var accept_group: Io.Group = .init;
    defer accept_group.cancel(ctx.io);
    var signal_group: Io.Group = .init;
    defer signal_group.cancel(ctx.io);
    try accept_group.concurrent(ctx.io, acceptTask, .{ ctx.io, &listener.server, &events });
    try signal_group.concurrent(ctx.io, interruptTask, .{ ctx.io, &events });
    try owner.start(.initialize, null, init_payload);
    while (true) {
        for (&owner.clients, 0..) |*cl, i| if (cl.stream) |stream| {
            if (now(ctx.io) >= cl.deadline) {
                owner.disconnectClient(i);
                continue;
            }
            try owner.dispatch(i);
            if (cl.stream == null) continue;
            if (cl.done and cl.sent == cl.output.items.len and !cl.write_running) {
                owner.closeClient(i);
                continue;
            }
            if (!cl.read_running and !cl.half_closed and !cl.done) {
                try cl.group.concurrent(ctx.io, readTask, .{ ctx.io, stream, i, cl.generation, try cl.readBuffer(), &events });
                cl.read_running = true;
            }
            if (!cl.write_running and cl.sent < cl.output.items.len) {
                const bytes = try allocator.dupe(u8, cl.output.items[cl.sent..]);
                cl.group.concurrent(ctx.io, writeTask, .{ ctx.io, allocator, stream, i, cl.generation, bytes, &events }) catch |err| {
                    allocator.free(bytes);
                    return err;
                };
                cl.write_running = true;
            }
            if (cl.half_closed and !cl.done and !cl.watching) {
                try cl.group.concurrent(ctx.io, peerTask, .{ ctx.io, stream, Peer{ .slot = i, .generation = cl.generation }, &events });
                cl.watching = true;
            }
        };
        if (budget.exhausted.load(.acquire) or owner.memory() > aggregate_limit) return error.AggregateLimit;
        if (owner.phase == .stopping) {
            var active = false;
            for (owner.transfers) |t| active = active or t.active;
            if (!active) break;
        }
        const event = try events.getOne(ctx.io);
        switch (event) {
            .accept => |result| {
                const stream = result catch |err| {
                    if (owner.phase == .stopping and err == error.Canceled) continue;
                    return err;
                };
                var adopted = false;
                if (owner.phase != .stopping) for (&owner.clients, 0..) |*cl, i| {
                    if (cl.stream != null) continue;
                    cl.generation = std.math.add(u64, cl.generation, 1) catch return error.IdentityExhausted;
                    cl.stream = stream;
                    cl.deadline = owner.deadline();
                    try cl.group.concurrent(ctx.io, timeoutTask, .{ ctx.io, cl.deadline, Peer{ .slot = i, .generation = cl.generation }, &events });
                    adopted = true;
                    break;
                };
                if (!adopted) stream.close(ctx.io);
                if (owner.phase != .stopping) try accept_group.concurrent(ctx.io, acceptTask, .{ ctx.io, &listener.server, &events });
            },
            .interrupt => {
                accept_group.cancel(ctx.io);
                for (0..max_clients) |i| owner.closeClient(i);
                for (&owner.transfers) |*t| if (t.active) owner.closeTransfer(t);
                owner.phase = .stopping;
                if (owner.session != null) owner.start(.delete, null, "") catch {};
            },
            .read, .write => |done| {
                const cl = &owner.clients[done.slot];
                if (cl.stream == null or cl.generation != done.generation) continue;
                if (event == .read) cl.read_running = false else cl.write_running = false;
                const n = done.result catch {
                    owner.disconnectClient(done.slot);
                    continue;
                };
                if (event == .read) try owner.readClient(done.slot, n) else cl.sent += n;
            },
            .closed, .timeout => |peer| {
                const cl = &owner.clients[peer.slot];
                if (cl.stream != null and cl.generation == peer.generation) owner.disconnectClient(peer.slot);
            },
            .message => |message| {
                defer message.deinit();
                for (&owner.transfers) |*t| if (t.active and t.identity == message.exchange_id) {
                    if (t.kind == .initialize and owner.session == null) {
                        if (message.session) |sid| owner.session = try owner.session_arena.allocator().dupe(u8, sid);
                    }
                    owner.event(t, message.json) catch |err| try owner.transferError(t, err);
                    break;
                };
            },
            .transfer => |done| {
                defer if (done.result) |result| result.deinit() else |_| {};
                for (&owner.transfers) |*t| if (t.active and t.identity == done.identity) {
                    if (now(ctx.io) >= t.deadline) {
                        try owner.transferError(t, error.Timeout);
                        break;
                    }
                    const result = done.result catch |err| {
                        try owner.transferError(t, err);
                        break;
                    };
                    owner.finished(t, result) catch |err| try owner.transferError(t, err);
                    break;
                };
            },
        }
    }
    return process.interruptStatus();
}

test "HTTP client read storage is lazy and reused" {
    var client: Client = .{ .arena = .init(std.testing.allocator) };
    defer client.arena.deinit();
    try std.testing.expect(client.read_chunk == null);
    try std.testing.expectEqual(@as(usize, 0), client.arena.queryCapacity());
    const buffer = try client.readBuffer();
    try std.testing.expectEqual(buffer, try client.readBuffer());
}

test "direct local initialize preserves independent client IDs and cached profile" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    const a = ctx.arena;
    const profile = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{}}", .{});
    var owner: Owner = .{ .ctx = ctx, .cfg = .{ .url = "http://fixture.invalid", .token = null, .timeout = 1 }, .root_result = .null, .phase = .ready, .profile = profile };
    defer for (&owner.clients) |*cl| cl.arena.deinit();
    for (0..2) |i| {
        owner.clients[i].request = try broker.validEnvelope(a, "{\"jsonrpc\":\"2.0\",\"id\":\"same-id\",\"method\":\"initialize\"}");
        try owner.dispatch(i);
        try std.testing.expect(owner.clients[i].done);
        const reply = try broker.validEnvelope(a, std.mem.trimEnd(u8, owner.clients[i].output.items, "\n"));
        try std.testing.expectEqualStrings("same-id", get(reply, "id").?.string);
        try std.testing.expect(sameValue(profile, get(reply, "result").?));
    }
}

test "recovery capabilities compare structurally rather than JSON key order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tools\":{},\"resources\":{\"subscribe\":false}}", .{});
    const two = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"resources\":{\"subscribe\":false},\"tools\":{}}", .{});
    const different = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tools\":{}}", .{});
    try std.testing.expect(sameValue(one, two));
    try std.testing.expect(!sameValue(one, different));
}

test "initialization cache rejects recovery changes and retains original identity" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    var owner: Owner = .{ .ctx = ctx, .cfg = .{ .url = "http://fixture.invalid", .token = null, .timeout = 1 }, .root_result = .null };
    defer owner.profile_arena.deinit();
    const original = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, "{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{},\"resources\":{}},\"serverInfo\":{\"name\":\"original\"}}", .{});
    try owner.cacheProfile(original);
    const reordered = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, "{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"resources\":{},\"tools\":{}},\"serverInfo\":{\"name\":\"replacement\"}}", .{});
    try owner.cacheProfile(reordered);
    try std.testing.expectEqualStrings("original", get(get(owner.profile.?, "serverInfo").?, "name").?.string);
    const incompatible = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, "{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{}}", .{});
    try std.testing.expectError(error.IncompatibleUpstreamProfile, owner.cacheProfile(incompatible));
    const wrong_version = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, "{\"protocolVersion\":\"unknown\",\"capabilities\":{}}", .{});
    try std.testing.expectError(error.IncompatibleUpstreamProfile, owner.cacheProfile(wrong_version));
}

test "HTTP session budget retains queued messages and results until their final disposal" {
    var budget: Budget = .{};
    const a = budget.allocator();
    const result = try a.create(http_request.Result);
    result.* = .{ .allocator = a, .arena = .init(a), .reply = undefined };
    _ = try result.arena.allocator().alloc(u8, 8192);
    const message = try http_request.ownMessage(a, 1, "{\"jsonrpc\":\"2.0\",\"method\":\"notice\"}", "session");
    const all_live = budget.used.load(.monotonic);
    try std.testing.expect(all_live > 8192);
    result.deinit();
    try std.testing.expectEqual(message.json.len + message.session.?.len, budget.used.load(.monotonic));
    message.deinit();
    try std.testing.expectEqual(@as(usize, 0), budget.used.load(.monotonic));
}

test "HTTP session budget enforces the existing aggregate cap before allocation" {
    var budget: Budget = .{};
    const a = budget.allocator();
    const live = try a.alloc(u8, 128);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, aggregate_limit));
    try std.testing.expect(budget.exhausted.load(.acquire));
    try std.testing.expectEqual(@as(usize, 128), budget.used.load(.monotonic));
    a.free(live);
    try std.testing.expectEqual(@as(usize, 0), budget.used.load(.monotonic));
}
