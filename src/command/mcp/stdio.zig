//! Persistent newline-delimited MCP stdio upstream and multiplexed Unix clients.
const std = @import("std");
const api = @import("../../api.zig");
const broker = @import("broker.zig");
const service = @import("../service.zig");
const process = @import("../service/process.zig");

const frame_limit = 64 * 1024 * 1024;
const aggregate_limit = 256 * 1024 * 1024;
const client_limit = 64;
const PollFd = std.posix.pollfd;
const is_linux = @import("builtin").os.tag == .linux;
const poll_in: i16 = std.posix.POLL.IN;
const o_nonblock: c_int = if (is_linux) @bitCast(std.os.linux.O{ .NONBLOCK = true }) else @bitCast(std.c.O{ .NONBLOCK = true });
const fd_cloexec: c_int = if (is_linux) @intCast(std.os.linux.FD_CLOEXEC) else @intCast(std.c.FD_CLOEXEC);
fn configureClient(fd: c_int) !void {
    if (is_linux) {
        const linux = std.os.linux;
        const descriptor_flags = linux.fcntl(fd, linux.F.GETFD, 0);
        if (linux.errno(descriptor_flags) != .SUCCESS) return error.FcntlFailed;
        const set_descriptor = linux.fcntl(fd, linux.F.SETFD, @as(usize, @intCast(descriptor_flags)) | linux.FD_CLOEXEC);
        if (linux.errno(set_descriptor) != .SUCCESS) return error.FcntlFailed;
        return setNonblocking(fd);
    }
    const flags = std.c.fcntl(fd, std.c.F.GETFD);
    if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFD, flags | @as(c_int, std.c.FD_CLOEXEC)) < 0) return error.FcntlFailed;
    try setNonblocking(fd);
}
fn setNonblocking(fd: c_int) !void {
    if (is_linux) {
        const linux = std.os.linux;
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS) return error.FcntlFailed;
        const nonblock: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
        const set_flags = linux.fcntl(fd, linux.F.SETFL, @as(usize, @intCast(flags)) | nonblock);
        if (linux.errno(set_flags) != .SUCCESS) return error.FcntlFailed;
        return;
    }
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | o_nonblock) < 0) return error.FcntlFailed;
}
const wait_nohang = std.posix.W.NOHANG;
const Client = struct {
    arena: ?std.heap.ArenaAllocator = null,
    fd: c_int = -1,
    input: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,
    output_offset: usize = 0,
    pending: ?struct { original_id: std.json.Value, wrapped_id: i64 } = null,
    received: usize = 0,
    eof: bool = false,
    close_after_output: bool = false,
    generation: u64 = 0,
    read_chunk: [8192]u8 = undefined,
    read_running: bool = false,
    write_running: bool = false,
    write_inflight: usize = 0,
    retiring: bool = false,

    fn allocator(self: *Client) std.mem.Allocator {
        return if (self.arena) |*a| a.allocator() else std.heap.page_allocator;
    }

    fn finishResponse(self: *Client, bytes: []const u8) !void {
        try queueJson(self.allocator(), self, bytes);
        self.pending = null;
        self.close_after_output = true;
    }

    fn finishInput(self: *Client) void {
        self.eof = true;
        if (self.pending == null and self.output.items.len == self.output_offset) {
            releaseClient(self);
        }
    }
};

// Initialization writes finish before the single upstream session writer starts.
fn writePipe(io: std.Io, fd: c_int, bytes: []const u8) !void {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    try file.writeStreamingAll(io, bytes);
}
fn json(a: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}
fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(key) else null;
}
fn equal(a: std.mem.Allocator, lhs: std.json.Value, rhs: std.json.Value) bool {
    const x = json(a, lhs) catch return false;
    const y = json(a, rhs) catch return false;
    return std.mem.eql(u8, x, y);
}
fn queueBytes(a: std.mem.Allocator, queue: *std.ArrayList(u8), bytes: []const u8) !void {
    try queueBytesLimit(a, queue, bytes, frame_limit);
}
fn queueControl(a: std.mem.Allocator, queue: *std.ArrayList(u8), bytes: []const u8) !void {
    try queueBytesLimit(a, queue, bytes, frame_limit + 64 * 1024);
}
fn queueBytesLimit(a: std.mem.Allocator, queue: *std.ArrayList(u8), bytes: []const u8, limit: usize) !void {
    if (bytes.len + 1 > limit -| queue.items.len) return error.QueueLimit;
    try queue.appendSlice(a, bytes);
    try queue.append(a, '\n');
}
fn queueJson(a: std.mem.Allocator, client: *Client, bytes: []const u8) !void {
    try queueBytes(a, &client.output, bytes);
}
fn sendJson(io: std.Io, fd: c_int, bytes: []const u8) !void {
    try writePipe(io, fd, bytes);
    try writePipe(io, fd, "\n");
}
// A matching cancellation ends this local connection after its upstream notice.
fn routeClientLine(ctx: api.Ctx, c: *Client, line: []const u8, next_id: *i64, upstream_queue: *std.ArrayList(u8), init_result: std.json.Value) !bool {
    if (line.len > frame_limit -| c.received) return error.FrameLimit;
    c.received += line.len;
    var ctxv = ctx;
    ctxv.arena = c.allocator();
    const envelope = broker.validEnvelope(ctxv.arena, line) catch {
        try queueJson(c.allocator(), c, try broker.rpcError(ctxv.arena, .null, -32700, "Parse error"));
        c.close_after_output = c.pending == null;
        return false;
    };
    const method = get(envelope, "method") orelse {
        const id = get(envelope, "id") orelse .null;
        try queueJson(c.allocator(), c, try broker.rpcError(ctxv.arena, id, -32600, "Invalid Request"));
        c.close_after_output = c.pending == null;
        return false;
    };
    const req_id = get(envelope, "id");
    if (std.mem.eql(u8, method.string, "notifications/cancelled")) {
        const cancelled = if (get(envelope, "params")) |p| get(p, "requestId") else null;
        if (c.pending) |pending| {
            if (cancelled != null and equal(ctxv.arena, cancelled.?, pending.original_id)) {
                const cancel = try std.fmt.allocPrint(ctxv.arena, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d}}}}}", .{pending.wrapped_id});
                try queueControl(std.heap.page_allocator, upstream_queue, cancel);
                c.pending = null;
                return true;
            }
        }
        return false;
    }
    // Cancellation is the only client notification with an upstream effect.
    if (req_id == null) return false;
    if (try rejectAdditionalRequest(c, req_id.?)) return false;
    if (std.mem.eql(u8, method.string, "initialize")) {
        try queueJson(c.allocator(), c, try broker.response(ctxv.arena, req_id.?, init_result));
        c.close_after_output = c.pending == null;
        return false;
    }
    if (std.mem.eql(u8, method.string, "ping")) {
        try queueJson(c.allocator(), c, try broker.response(ctxv.arena, req_id.?, .{ .object = .empty }));
        c.close_after_output = c.pending == null;
        return false;
    }
    if (std.mem.eql(u8, method.string, "roots/list")) {
        try queueJson(c.allocator(), c, try broker.response(ctxv.arena, req_id.?, try broker.roots(ctxv)));
        c.close_after_output = c.pending == null;
        return false;
    }
    const wrapped_id = next_id.*;
    next_id.* +%= 1;
    var rewritten = envelope.object;
    try rewritten.put(ctxv.arena, "id", .{ .integer = wrapped_id });
    const bytes = try json(ctxv.arena, .{ .object = rewritten });
    try queueBytes(std.heap.page_allocator, upstream_queue, bytes);
    c.pending = .{ .original_id = req_id.?, .wrapped_id = wrapped_id };
    return false;
}

// Parse borrowed input before compaction. validEnvelope owns all retained strings.
fn readClient(ctx: api.Ctx, client: *Client, next_id: *i64, upstream_queue: *std.ArrayList(u8), init_result: std.json.Value) !enum { active, eof, cancelled } {
    var chunk: [8192]u8 = undefined;
    const n = std.posix.read(client.fd, &chunk) catch |err| switch (err) {
        error.WouldBlock => return .active,
        else => return error.ReadFailed,
    };
    if (n > frame_limit -| client.input.items.len) return error.FrameLimit;
    try client.input.appendSlice(client.allocator(), chunk[0..n]);
    while (true) {
        const newline = std.mem.indexOfScalar(u8, client.input.items, '\n');
        const end = newline orelse if (n == 0 and client.input.items.len != 0) client.input.items.len else break;
        const line = std.mem.trimEnd(u8, client.input.items[0..end], "\r");
        if (line.len != 0 and try routeClientLine(ctx, client, line, next_id, upstream_queue, init_result)) return .cancelled;
        const consumed = if (newline != null) end + 1 else end;
        const remaining = client.input.items.len - consumed;
        std.mem.copyForwards(u8, client.input.items[0..remaining], client.input.items[consumed..]);
        client.input.items.len = remaining;
    }
    return if (n == 0) .eof else .active;
}

const InitRead = union(enum) { read: anyerror!usize, interrupted: anyerror!void };

fn initializationRead(io: std.Io, fd: c_int, buffer: []u8) anyerror!usize {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    return file.readStreaming(io, &.{buffer});
}

fn readInitializationOrInterrupt(io: std.Io, fd: c_int, buffer: []u8) !InitRead {
    var storage: [2]InitRead = undefined;
    var tasks = std.Io.Select(InitRead).init(io, &storage);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.read, initializationRead, .{ io, fd, buffer });
    try tasks.concurrent(.interrupted, process.awaitInterrupt, .{io});
    return tasks.await();
}

fn frameInit(ctx: api.Ctx, upstream_stdout: c_int, upstream_stdin: c_int, buffer: *std.ArrayList(u8)) !std.json.Value {
    const signals = process.Signals.init();
    defer signals.deinit();
    if (process.wakeFd() < 0) return error.WakeUnavailable;
    var chunk: [4096]u8 = undefined;
    while (true) {
        try process.check();
        if (std.mem.indexOfScalar(u8, buffer.items, '\n')) |at| {
            var frame_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer frame_arena.deinit();
            var frame_ctx = ctx;
            frame_ctx.arena = frame_arena.allocator();
            // Temporary server requests/notifications must not accumulate in
            // the session arena while waiting for initialization.
            const line = std.mem.trimEnd(u8, buffer.items[0..at], "\r");
            // Both parses own their strings before this borrowed line moves.
            defer {
                const remaining = buffer.items.len - at - 1;
                std.mem.copyForwards(u8, buffer.items[0..remaining], buffer.items[at + 1 ..]);
                buffer.items.len = remaining;
            }
            const msg = if (line.len == 0) null else try broker.validEnvelope(frame_ctx.arena, line);
            if (msg == null) continue;
            const id = get(msg.?, "id");
            if (id == null) continue; // Upstream notification.
            const method = get(msg.?, "method");
            if (method) |m| {
                if (m == .string) {
                    const reply = if (std.mem.eql(u8, m.string, "ping"))
                        try broker.response(frame_ctx.arena, id.?, .{ .object = .empty })
                    else if (std.mem.eql(u8, m.string, "roots/list"))
                        try broker.response(frame_ctx.arena, id.?, try broker.roots(frame_ctx))
                    else
                        try broker.rpcError(frame_ctx.arena, id.?, -32601, "method not supported");
                    try sendJson(ctx.io, upstream_stdin, reply);
                    continue;
                }
            }
            return broker.validEnvelope(ctx.arena, line);
        }
        const completion = try readInitializationOrInterrupt(ctx.io, upstream_stdout, &chunk);
        // An interrupt must not masquerade as a closed/invalid initialization response.
        try process.check();
        switch (completion) {
            .interrupted => |result| {
                result catch |err| return err;
                unreachable;
            },
            .read => |result| {
                const n = result catch |err| switch (err) {
                    error.WouldBlock => continue,
                    else => return error.UpstreamClosedDuringInitialize,
                };
                if (n == 0) return error.UpstreamClosedDuringInitialize;
                if (n > frame_limit -| buffer.items.len) return error.FrameLimit;
                try buffer.appendSlice(std.heap.page_allocator, chunk[0..n]);
            },
        }
    }
}

// The handshake completes before ordinary caller traffic enters the session.
fn initializeSession(ctx: api.Ctx, upstream_stdout: c_int, upstream_stdin: c_int, buffer: *std.ArrayList(u8)) !std.json.Value {
    const init = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"roots\":{\"listChanged\":false}},\"clientInfo\":{\"name\":\"m8\",\"version\":\"1\"}}}";
    try sendJson(ctx.io, upstream_stdin, init);
    const initialized = try frameInit(ctx, upstream_stdout, upstream_stdin, buffer);
    const version = get(initialized, "jsonrpc") orelse return error.InvalidInitializeResponse;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return error.InvalidInitializeResponse;
    const init_id = get(initialized, "id") orelse return error.InvalidInitializeResponse;
    if (init_id != .integer or init_id.integer != 0 or get(initialized, "error") != null or get(initialized, "result") == null) return error.InitializeFailed;
    const init_result = get(initialized, "result").?;
    const negotiated = get(init_result, "protocolVersion") orelse return error.InvalidInitializeResponse;
    if (negotiated != .string or !std.mem.eql(u8, negotiated.string, "2025-03-26")) return error.UnsupportedProtocolVersion;
    try writePipe(ctx.io, upstream_stdin, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");
    return init_result;
}

fn adoptClientConfigured(clients: []Client, fd: c_int, comptime configured: bool) !void {
    errdefer std.Io.Threaded.closeFd(fd);
    for (clients) |*slot| if (slot.fd < 0) {
        if (!configured) try configureClient(fd);
        slot.* = .{ .fd = fd, .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
        return;
    };
    return error.TooManyClients;
}
fn adoptClient(clients: []Client, fd: c_int) !void {
    return adoptClientConfigured(clients, fd, false);
}
fn rejectAdditionalRequest(c: *Client, id: std.json.Value) !bool {
    if (c.pending == null and !c.close_after_output) return false;
    try queueJson(c.allocator(), c, try broker.rpcError(c.allocator(), id, -32600, "one request per local connection"));
    return true;
}
fn releaseClient(client: *Client) void {
    if (client.fd >= 0) std.Io.Threaded.closeFd(client.fd);
    if (client.arena) |*arena| arena.deinit();
    client.* = .{};
}
const WriteOutcome = union(enum) { written: usize, would_block, interrupted, failed };
fn writeClientSocket(fd: c_int, bytes: []const u8) WriteOutcome {
    if (is_linux) {
        const linux = std.os.linux;
        const result = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
        return switch (linux.errno(result)) {
            .SUCCESS => .{ .written = result },
            .AGAIN => .would_block,
            .INTR => .interrupted,
            else => .failed,
        };
    }
    const result = std.c.write(fd, bytes.ptr, bytes.len);
    if (result > 0) return .{ .written = @intCast(result) };
    if (result == 0) return .failed;
    return switch (std.c.errno(@as(c_int, -1))) {
        .AGAIN => .would_block,
        .INTR => .interrupted,
        else => .failed,
    };
}
fn failPending(ctx: api.Ctx, clients: []Client, message: []const u8) !void {
    for (clients) |*client| {
        if (client.fd < 0) continue;
        if (client.pending) |pending| {
            // Shutdown cannot wait for a stalled local reader. Descriptors are
            // nonblocking; make a best-effort error delivery before closing.
            const bytes = try std.fmt.allocPrint(ctx.arena, "{s}\n", .{try broker.rpcError(ctx.arena, pending.original_id, -32000, message)});
            _ = writeClientSocket(client.fd, bytes);
        }
        releaseClient(client);
    }
}

pub fn run(ctx: api.Ctx, argv: []const []const u8) !u8 {
    const sep = for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) break i;
    } else argv.len;
    if (sep >= argv.len or sep + 1 >= argv.len) {
        try ctx.err.writeAll("mcp stdio: expected -- SERVER [ARGS...]\n");
        return 2;
    }
    const signals = process.Signals.init();
    defer signals.deinit();
    if (process.wakeFd() < 0) return error.WakeUnavailable;
    const endpoint_input = ctx.stdin orelse return error.MissingSocketEndpoint;
    const endpoint_bytes = try endpoint_input.allocRemaining(ctx.arena, .limited(109));
    const endpoint_path = std.mem.trimEnd(u8, endpoint_bytes, "\r\n");
    if (endpoint_path.len == 0 or std.mem.indexOfAny(u8, endpoint_path, "\r\n") != null) return error.InvalidSocketEndpoint;
    var owned_listener = try service.listenRestricted(ctx.io, ctx.arena, endpoint_path);
    defer owned_listener.deinit(ctx.io);
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv[sep + 1 ..],
        .pgid = 0,
        .environ_map = try api.childEnvironment(ctx.arena, ctx, ctx.extra_env),
        .stdin = .pipe,
        .stdout = .pipe,
        // Inherited stderr stays separate from JSON-RPC stdout and is drained
        // by the OS consumer instead of being allowed to fill an unread pipe.
        .stderr = .inherit,
    });
    defer {
        // Closing both pipe ends gives a cooperative child EOF and releases the
        // parent's descriptors before stopping any remaining process group.
        if (child.stdin) |file| {
            file.close(ctx.io);
            child.stdin = null;
        }
        if (child.stdout) |file| {
            file.close(ctx.io);
            child.stdout = null;
        }
        if (child.id) |pid_u| {
            const pid: c_int = @intCast(pid_u);
            process.stopGroup(ctx.io, pid, true);
        }
    }
    const upstream_in = child.stdin orelse return error.MissingUpstreamPipe;
    const upstream_out = child.stdout orelse return error.MissingUpstreamPipe;
    const in_fd: c_int = @intCast(upstream_in.handle);
    const out_fd: c_int = @intCast(upstream_out.handle);

    var upstream_buffer: std.ArrayList(u8) = .empty;
    defer upstream_buffer.deinit(std.heap.page_allocator);
    const init_result = try initializeSession(ctx, out_fd, in_fd, &upstream_buffer);
    var clients: [client_limit]Client = @splat(.{});
    defer for (&clients) |*c| releaseClient(c);
    return taskSessionLoop(ctx, &owned_listener.server, in_fd, out_fd, init_result, &upstream_buffer, &clients);
}

const OwnerRead = struct { slot: usize, generation: u64, result: anyerror!usize };
const OwnerWrite = struct { slot: usize, generation: u64, bytes: []u8, result: anyerror!void };
const UpstreamWrite = struct { bytes: []u8, result: anyerror!void };
const PeerClosed = struct { slot: usize, generation: u64 };
const OwnerCompletion = union(enum) {
    accept: anyerror!std.Io.net.Stream,
    upstream_read: anyerror!usize,
    upstream_write: UpstreamWrite,
    client_read: OwnerRead,
    client_write: OwnerWrite,
    interrupted: anyerror!void,
    peer_closed: anyerror!PeerClosed,
};

fn watchPeer(io: std.Io, fd: c_int, slot: usize, generation: u64, events: *std.Io.Queue(PeerClosed)) std.Io.Cancelable!void {
    const stream: std.Io.net.Stream = .{ .socket = .{ .handle = fd, .address = .{ .ip4 = undefined } } };
    @import("../service/connection.zig").waitForFullClose(io, stream) catch |err| {
        if (err == error.Canceled) return error.Canceled;
    };
    events.putOne(io, .{ .slot = slot, .generation = generation }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {},
    };
}
fn waitPeer(io: std.Io, events: *std.Io.Queue(PeerClosed)) !PeerClosed {
    return events.getOne(io);
}

fn ownerAccept(server: *std.Io.net.Server, io: std.Io) anyerror!std.Io.net.Stream {
    return server.accept(io);
}
fn ownerRead(io: std.Io, fd: c_int, buffer: []u8) anyerror!usize {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    return file.readStreaming(io, &.{buffer});
}
fn ownerClientRead(io: std.Io, fd: c_int, slot: usize, generation: u64, buffer: []u8) OwnerRead {
    const stream: std.Io.net.Stream = .{ .socket = .{ .handle = fd, .address = .{ .ip4 = undefined } } };
    var vectors = [1][]u8{buffer};
    return .{ .slot = slot, .generation = generation, .result = stream.read(io, &vectors) };
}
fn ownerWritePipe(io: std.Io, fd: c_int, bytes: []u8) UpstreamWrite {
    const result = writePipe(io, fd, bytes);
    return .{ .bytes = bytes, .result = result };
}
fn retireOwnerClient(io: std.Io, client: *Client, upstream_pending: *std.ArrayList(u8), cancel_pending: bool) !void {
    if (cancel_pending) {
        if (client.pending) |pending| {
            const cancel = try std.fmt.allocPrint(client.allocator(), "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d},\"reason\":\"caller disconnected\"}}}}", .{pending.wrapped_id});
            try queueControl(std.heap.page_allocator, upstream_pending, cancel);
            client.pending = null;
        }
    }
    client.eof = true;
    client.close_after_output = true;
    client.retiring = true;
    client.output.clearRetainingCapacity();
    client.output_offset = 0;
    if (client.read_running or client.write_running) {
        const stream: std.Io.net.Stream = .{ .socket = .{ .handle = client.fd, .address = .{ .ip4 = undefined } } };
        stream.shutdown(io, .both) catch {};
    } else releaseClient(client);
}

fn ownerWriteClient(io: std.Io, fd: c_int, slot: usize, generation: u64, bytes: []u8) OwnerWrite {
    var writer_buffer: [4096]u8 = undefined;
    var writer = (std.Io.net.Stream{ .socket = .{ .handle = fd, .address = .{ .ip4 = undefined } } }).writer(io, &writer_buffer);
    writer.interface.writeAll(bytes) catch |err| return .{ .slot = slot, .generation = generation, .bytes = bytes, .result = writer.err orelse err };
    const flushed: anyerror!void = writer.interface.flush() catch |err| (writer.err orelse err);
    return .{ .slot = slot, .generation = generation, .bytes = bytes, .result = flushed };
}

// One coordinator owns every protocol identity and schedules typed operations.
// Each socket has at most one read and one write in flight; upstream writes are
// snapshots drained by one serialized task at a time.
fn stopOwner(ctx: api.Ctx, clients: []Client, tasks: *std.Io.Select(OwnerCompletion), groups: []std.Io.Group, watching: []bool, message: []const u8) !void {
    for (groups, 0..) |*group, i| if (watching[i]) {
        group.cancel(ctx.io);
        watching[i] = false;
    };
    while (tasks.cancel()) |completion| switch (completion) {
        .accept => |result| if (result) |stream| stream.close(ctx.io) else |_| {},
        .upstream_write => |write| std.heap.page_allocator.free(write.bytes),
        .client_write => |write| std.heap.page_allocator.free(write.bytes),
        else => {},
    };
    for (clients) |client| if (client.fd >= 0) setNonblocking(client.fd) catch {};
    try failPending(ctx, clients, message);
}

fn taskSessionLoop(ctx: api.Ctx, server: ?*std.Io.net.Server, in_fd: c_int, out_fd: c_int, init_result: std.json.Value, upstream_buffer: *std.ArrayList(u8), clients: []Client) !u8 {
    const capacity = 2 * client_limit + 6;
    var peer_storage: [client_limit]PeerClosed = undefined;
    var peer_events: std.Io.Queue(PeerClosed) = .init(&peer_storage);
    defer peer_events.close(ctx.io);
    var peer_groups: [client_limit]std.Io.Group = @splat(.init);
    var watching: [client_limit]bool = @splat(false);
    defer for (&peer_groups, 0..) |*group, i| {
        if (watching[i]) group.cancel(ctx.io);
    };
    var storage: [capacity]OwnerCompletion = undefined;
    var tasks = std.Io.Select(OwnerCompletion).init(ctx.io, &storage);
    defer while (tasks.cancel()) |completion| switch (completion) {
        .accept => |result| if (result) |stream| stream.close(ctx.io) else |_| {},
        .upstream_write => |write| std.heap.page_allocator.free(write.bytes),
        .client_write => |write| std.heap.page_allocator.free(write.bytes),
        else => {},
    };
    var upstream_pending: std.ArrayList(u8) = .empty;
    defer upstream_pending.deinit(std.heap.page_allocator);
    var upstream_chunk: [8192]u8 = undefined;
    var accept_running = false;
    var upstream_read_running = false;
    var upstream_write_running = false;
    var upstream_write_inflight: usize = 0;
    var next_id: i64 = 1;
    var generation: [client_limit]u64 = @splat(0);
    std.debug.assert(clients.len <= client_limit);

    if (server) |listener| {
        try tasks.concurrent(.accept, ownerAccept, .{ listener, ctx.io });
        accept_running = true;
    }
    try tasks.concurrent(.upstream_read, ownerRead, .{ ctx.io, out_fd, &upstream_chunk });
    upstream_read_running = true;
    try tasks.concurrent(.interrupted, process.awaitInterrupt, .{ctx.io});
    try tasks.concurrent(.peer_closed, waitPeer, .{ ctx.io, &peer_events });

    while (true) {
        var queued = upstream_pending.items.len + upstream_buffer.items.len + upstream_write_inflight;
        var arena_capacity: usize = 0;
        for (clients) |c| {
            queued += c.input.items.len + c.output.items.len - c.output_offset + c.write_inflight;
            if (c.arena) |arena| arena_capacity += arena.queryCapacity();
        }
        if (queued > aggregate_limit or arena_capacity > aggregate_limit) return error.QueueLimit;

        // Initialization can leave complete requests buffered before the first read.
        while (std.mem.indexOfScalar(u8, upstream_buffer.items, '\n')) |at| {
            const line = std.mem.trimEnd(u8, upstream_buffer.items[0..at], "\r");
            if (line.len != 0) {
                var line_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer line_arena.deinit();
                const msg = broker.validEnvelope(line_arena.allocator(), line) catch {
                    try stopOwner(ctx, clients, &tasks, &peer_groups, &watching, "upstream sent invalid JSON-RPC");
                    try ctx.err.writeAll("mcp stdio: upstream sent invalid JSON-RPC\n");
                    return 1;
                };
                var message_ctx = ctx;
                message_ctx.arena = line_arena.allocator();
                if (get(msg, "method")) |method| {
                    if (method == .string and get(msg, "id") != null) {
                        const sid = get(msg, "id").?;
                        const reply = if (std.mem.eql(u8, method.string, "ping"))
                            try broker.response(message_ctx.arena, sid, .{ .object = .empty })
                        else if (std.mem.eql(u8, method.string, "roots/list"))
                            try broker.response(message_ctx.arena, sid, try broker.roots(message_ctx))
                        else
                            try broker.rpcError(message_ctx.arena, sid, -32601, "method not supported");
                        try queueControl(std.heap.page_allocator, &upstream_pending, reply);
                    }
                } else if (get(msg, "id")) |sid| {
                    if (sid == .integer) for (clients, 0..) |*client, i| {
                        const pending = client.pending orelse continue;
                        if (client.fd < 0 or pending.wrapped_id != sid.integer) continue;
                        if (watching[i]) {
                            peer_groups[i].cancel(ctx.io);
                            watching[i] = false;
                        }
                        var restored = msg.object;
                        try restored.put(line_arena.allocator(), "id", pending.original_id);
                        try client.finishResponse(try json(line_arena.allocator(), .{ .object = restored }));
                        break;
                    };
                }
            }
            const remaining = upstream_buffer.items.len - at - 1;
            std.mem.copyForwards(u8, upstream_buffer.items[0..remaining], upstream_buffer.items[at + 1 ..]);
            upstream_buffer.items.len = remaining;
        }

        if (!upstream_write_running and upstream_pending.items.len != 0) {
            if (queued + upstream_pending.items.len > aggregate_limit) return error.QueueLimit;
            const bytes = try std.heap.page_allocator.dupe(u8, upstream_pending.items);
            tasks.concurrent(.upstream_write, ownerWritePipe, .{ ctx.io, in_fd, bytes }) catch |err| {
                std.heap.page_allocator.free(bytes);
                return err;
            };
            upstream_write_inflight = bytes.len;
            queued += bytes.len;
            upstream_write_running = true;
        }
        for (clients, 0..) |*client, i| {
            if (client.fd < 0) continue;
            if (!client.read_running and !client.eof and !client.close_after_output) {
                try tasks.concurrent(.client_read, ownerClientRead, .{ ctx.io, client.fd, i, generation[i], &client.read_chunk });
                client.read_running = true;
            }
            if (!client.write_running and client.output_offset < client.output.items.len) {
                const bytes_len = client.output.items.len - client.output_offset;
                if (queued + bytes_len > aggregate_limit) return error.QueueLimit;
                const bytes = try std.heap.page_allocator.dupe(u8, client.output.items[client.output_offset..]);
                tasks.concurrent(.client_write, ownerWriteClient, .{ ctx.io, client.fd, i, generation[i], bytes }) catch |err| {
                    std.heap.page_allocator.free(bytes);
                    return err;
                };
                client.write_inflight = bytes.len;
                queued += bytes.len;
                client.write_running = true;
            }
        }
        if (!accept_running) if (server) |listener| {
            try tasks.concurrent(.accept, ownerAccept, .{ listener, ctx.io });
            accept_running = true;
        };
        if (!upstream_read_running) {
            try tasks.concurrent(.upstream_read, ownerRead, .{ ctx.io, out_fd, &upstream_chunk });
            upstream_read_running = true;
        }

        switch (try tasks.await()) {
            .peer_closed => |result| {
                const peer = result catch continue;
                try tasks.concurrent(.peer_closed, waitPeer, .{ ctx.io, &peer_events });
                if (peer.slot >= clients.len or !watching[peer.slot] or generation[peer.slot] != peer.generation) continue;
                try peer_groups[peer.slot].await(ctx.io);
                watching[peer.slot] = false;
                const client = &clients[peer.slot];
                if (client.fd >= 0 and client.pending != null) try retireOwnerClient(ctx.io, client, &upstream_pending, true);
            },
            .interrupted => |result| {
                result catch {};
                try stopOwner(ctx, clients, &tasks, &peer_groups, &watching, "service is shutting down");
                return 0;
            },
            .accept => |result| {
                accept_running = false;
                const stream = result catch |err| switch (err) {
                    error.Canceled => continue,
                    else => return err,
                };
                const fd: c_int = @intCast(stream.socket.handle);
                adoptClientConfigured(clients, fd, true) catch continue;
                for (clients, 0..) |*client, i| if (client.fd == fd) {
                    generation[i] +%= 1;
                    client.generation = generation[i];
                    break;
                };
            },
            .upstream_read => |result| {
                upstream_read_running = false;
                const n = result catch |err| switch (err) {
                    error.Canceled => continue,
                    else => 0,
                };
                if (n == 0) {
                    try stopOwner(ctx, clients, &tasks, &peer_groups, &watching, "upstream process exited");
                    try ctx.err.writeAll("mcp stdio: upstream process exited\n");
                    return 1;
                }
                if (n > frame_limit -| upstream_buffer.items.len) return error.FrameLimit;
                try upstream_buffer.appendSlice(std.heap.page_allocator, upstream_chunk[0..n]);
            },
            .upstream_write => |write| {
                upstream_write_running = false;
                upstream_write_inflight = 0;
                defer std.heap.page_allocator.free(write.bytes);
                write.result catch {
                    try stopOwner(ctx, clients, &tasks, &peer_groups, &watching, "upstream input failed");
                    return 1;
                };
                const used = write.bytes.len;
                std.mem.copyForwards(u8, upstream_pending.items[0 .. upstream_pending.items.len - used], upstream_pending.items[used..]);
                upstream_pending.items.len -= used;
            },
            .client_read => |read| {
                if (read.slot >= clients.len) continue;
                var client = &clients[read.slot];
                if (client.fd < 0 or generation[read.slot] != read.generation) continue;
                client.read_running = false;
                if (client.retiring) {
                    if (!client.write_running) releaseClient(client);
                    continue;
                }
                const n = read.result catch {
                    try retireOwnerClient(ctx.io, client, &upstream_pending, true);
                    continue;
                };
                if (n > frame_limit -| client.input.items.len) {
                    try retireOwnerClient(ctx.io, client, &upstream_pending, true);
                    continue;
                }
                try client.input.appendSlice(client.allocator(), client.read_chunk[0..n]);
                while (true) {
                    const newline = std.mem.indexOfScalar(u8, client.input.items, '\n');
                    const end = newline orelse if (n == 0 and client.input.items.len != 0) client.input.items.len else break;
                    const line = std.mem.trimEnd(u8, client.input.items[0..end], "\r");
                    const cancelled = line.len != 0 and try routeClientLine(ctx, client, line, &next_id, &upstream_pending, init_result);
                    const consumed = if (newline != null) end + 1 else end;
                    const remaining = client.input.items.len - consumed;
                    std.mem.copyForwards(u8, client.input.items[0..remaining], client.input.items[consumed..]);
                    client.input.items.len = remaining;
                    if (cancelled) {
                        try retireOwnerClient(ctx.io, client, &upstream_pending, false);
                        break;
                    }
                }
                if (client.fd < 0 or client.retiring) continue;
                if (n == 0) {
                    client.finishInput();
                    if (client.fd >= 0 and client.pending != null and !watching[read.slot]) {
                        try peer_groups[read.slot].concurrent(ctx.io, watchPeer, .{ ctx.io, client.fd, read.slot, read.generation, &peer_events });
                        watching[read.slot] = true;
                    }
                } else if (client.close_after_output and client.output.items.len == client.output_offset and !client.write_running) releaseClient(client);
            },
            .client_write => |write| {
                defer std.heap.page_allocator.free(write.bytes);
                if (write.slot >= clients.len) continue;
                var client = &clients[write.slot];
                if (client.fd < 0 or generation[write.slot] != write.generation) continue;
                client.write_running = false;
                client.write_inflight = 0;
                if (client.retiring) {
                    if (!client.read_running) releaseClient(client);
                    continue;
                }
                write.result catch {
                    try retireOwnerClient(ctx.io, client, &upstream_pending, true);
                    continue;
                };
                const consumed = @min(write.bytes.len, client.output.items.len - client.output_offset);
                client.output_offset += consumed;
                if (client.output_offset == client.output.items.len) {
                    client.output.clearRetainingCapacity();
                    client.output_offset = 0;
                    if (client.close_after_output) {
                        if (client.read_running) {
                            const stream: std.Io.net.Stream = .{ .socket = .{ .handle = client.fd, .address = .{ .ip4 = undefined } } };
                            stream.shutdown(ctx.io, .recv) catch {};
                        } else releaseClient(client);
                    }
                }
            },
        }
    }
}

fn writeAll(io: std.Io, fd: c_int, bytes: []const u8) !void {
    var streams = [_]@import("../service/pump.zig").Stream{.{ .source = .{ .bytes = bytes }, .sink = fd }};
    try @import("../service/pump.zig").run(io, &streams);
}

test "owner retirement joins a stalled socket writer and read before releasing its slot" {
    var pair: [2]c_int = undefined;
    try makeFixtureSocketPair(&pair);
    defer std.Io.Threaded.closeFd(pair[1]);
    var client: Client = .{
        .fd = pair[0],
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .pending = .{ .original_id = .{ .integer = 7 }, .wrapped_id = 1 },
    };
    defer releaseClient(&client);
    var upstream_pending: std.ArrayList(u8) = .empty;
    defer upstream_pending.deinit(std.heap.page_allocator);
    const bytes = try std.heap.page_allocator.alloc(u8, 16 * 1024 * 1024);
    @memset(bytes, 'x');
    client.read_running = true;
    client.write_running = true;
    client.write_inflight = bytes.len;
    var reader_task = try std.testing.io.concurrent(ownerClientRead, .{ std.testing.io, client.fd, 0, 1, &client.read_chunk });
    defer _ = reader_task.cancel(std.testing.io);
    var writer_task = std.testing.io.concurrent(ownerWriteClient, .{ std.testing.io, client.fd, 0, 1, bytes }) catch |err| {
        std.heap.page_allocator.free(bytes);
        return err;
    };
    var writer_joined = false;
    defer if (!writer_joined) {
        const result = writer_task.cancel(std.testing.io);
        std.heap.page_allocator.free(result.bytes);
    };
    std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch {};

    try retireOwnerClient(std.testing.io, &client, &upstream_pending, true);
    try std.testing.expect(client.fd >= 0);
    try std.testing.expect(client.retiring);
    try std.testing.expect(client.pending == null);

    const read_result = reader_task.cancel(std.testing.io);
    _ = read_result.result catch {};
    const write_result = writer_task.cancel(std.testing.io);
    writer_joined = true;
    defer std.heap.page_allocator.free(write_result.bytes);
    _ = write_result.result catch {};
    client.read_running = false;
    client.write_running = false;
    client.write_inflight = 0;
    releaseClient(&client);
    try std.testing.expectEqual(@as(c_int, -1), client.fd);
    try std.testing.expect(std.mem.indexOf(u8, upstream_pending.items, "\"requestId\":1") != null);
}

fn makeFixtureSocketPair(fds: *[2]c_int) !void {
    if (is_linux) {
        const l = std.os.linux;
        const r = l.socketpair(l.AF.UNIX, l.SOCK.STREAM, 0, fds);
        if (l.errno(r) != .SUCCESS) return error.SocketPairFailed;
    } else if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, fds) != 0) return error.SocketPairFailed;
}
fn fixtureTimeoutAlarm(seconds: u32) void {
    if (is_linux) {
        const l = std.os.linux;
        const timer = l.itimerspec{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{ .sec = seconds, .nsec = 0 },
        };
        _ = l.setitimer(@backingInt(l.ITIMER.REAL), &timer, null);
    } else {
        _ = std.c.alarm(seconds);
    }
}

test "child shutdown escalates for surviving process-group descendants" {
    const ready_pipe = try std.Io.Threaded.pipe2(.{});
    const leader = if (is_linux) blk: {
        const r = std.os.linux.fork();
        break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(c_int, @intCast(r)) else -1;
    } else std.c.fork();
    try std.testing.expect(leader >= 0);
    if (leader == 0) {
        std.Io.Threaded.closeFd(ready_pipe[0]);
        if ((if (is_linux) blk: {
            const r = std.os.linux.setpgid(0, 0);
            break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(c_int, 0) else -1;
        } else std.c.setpgid(0, 0)) != 0) std.process.exit(2);
        const descendant = if (is_linux) blk: {
            const r = std.os.linux.fork();
            break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(c_int, @intCast(r)) else -1;
        } else std.c.fork();
        if (descendant < 0) std.process.exit(3);
        if (descendant == 0) {
            const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
            std.posix.sigaction(.INT, &ignore, null);
            std.posix.sigaction(.TERM, &ignore, null);
            var ready: u8 = 1;
            if (is_linux) {
                _ = std.os.linux.write(ready_pipe[1], std.mem.asBytes(&ready).ptr, 1);
            } else {
                _ = std.c.write(ready_pipe[1], @ptrCast(&ready), 1);
            }
            std.Io.Threaded.closeFd(ready_pipe[1]);
            while (true) std.Io.sleep(std.testing.io, .fromMicroseconds(100_000), .awake) catch {};
        }
        std.Io.Threaded.closeFd(ready_pipe[1]);
        std.process.exit(0);
    }
    std.Io.Threaded.closeFd(ready_pipe[1]);
    defer std.Io.Threaded.closeFd(ready_pipe[0]);
    var status: c_int = 0;
    var reaped = false;
    defer process.stopGroup(std.testing.io, leader, !reaped);
    var ready: u8 = 0;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(ready_pipe[0], std.mem.asBytes(&ready)));
    try std.testing.expectEqual(@as(u8, 1), ready);
    try std.testing.expectEqual(leader, if (is_linux) blk: {
        const linux = std.os.linux;
        while (true) {
            const raw = linux.wait4(leader, &status, @intCast(0), null);
            switch (linux.errno(raw)) {
                .SUCCESS => break :blk @as(c_int, @intCast(raw)),
                .INTR => continue,
                else => break :blk -1,
            }
        }
    } else std.c.waitpid(leader, &status, @intCast(0)));
    reaped = true;
    const started = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    process.stopGroup(std.testing.io, leader, !reaped);
    const elapsed = std.Io.Clock.awake.now(std.testing.io).nanoseconds - started;
    try std.testing.expect(reaped);
    // Both grace periods must run because the surviving descendant ignores
    // SIGINT and SIGTERM, even though the group leader was already reaped.
    try std.testing.expect(elapsed >= 450 * std.time.ns_per_ms);
}

test "zero-byte send distinguishes socketpair half-close from full close" {
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var old_pipe: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &ignore, &old_pipe);
    defer std.posix.sigaction(.PIPE, &old_pipe, null);
    var half: [2]c_int = undefined;
    try makeFixtureSocketPair(&half);
    defer std.Io.Threaded.closeFd(half[0]);
    defer std.Io.Threaded.closeFd(half[1]);
    try std.testing.io.vtable.netShutdown(std.testing.io.userdata, half[0], .send);
    try std.testing.expectEqual(@as(isize, 0), (if (is_linux) blk: {
        const r = std.os.linux.sendto(half[1], "".ptr, 0, 0, null, 0);
        break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(isize, @intCast(r)) else -1;
    } else std.c.send(half[1], "".ptr, 0, 0)));

    var full: [2]c_int = undefined;
    try makeFixtureSocketPair(&full);
    defer std.Io.Threaded.closeFd(full[0]);
    std.Io.Threaded.closeFd(full[1]);
    const full_send = if (is_linux) blk: {
        const r = std.os.linux.sendto(full[0], "".ptr, 0, 0, null, 0);
        const err = std.os.linux.errno(r);
        break :blk .{
            .result = if (err == .SUCCESS) @as(isize, @intCast(r)) else -1,
            .expected_error = err == .PIPE or err == .CONNRESET,
        };
    } else blk: {
        const r = std.c.send(full[0], "".ptr, 0, 0);
        const err = std.c.errno(-1);
        break :blk .{
            .result = r,
            .expected_error = r < 0 and (err == .PIPE or err == .CONNRESET),
        };
    };
    try std.testing.expectEqual(@as(isize, -1), full_send.result);
    try std.testing.expect(full_send.expected_error);
}

test "socketpair write-half close still permits the pending response direction" {
    var pair: [2]c_int = undefined;
    try makeFixtureSocketPair(&pair);
    defer std.Io.Threaded.closeFd(pair[0]);
    defer std.Io.Threaded.closeFd(pair[1]);
    try std.testing.io.vtable.netShutdown(std.testing.io.userdata, pair[0], .send);
    var byte: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(pair[1], &byte));
    try writeAll(std.testing.io, pair[1], "response");
    try std.testing.expectEqual(@as(usize, 8), try std.posix.read(pair[0], &byte)); // response write remains viable after peer EOF
}

test "queued responses survive write-half EOF until output is drained" {
    var pair: [2]c_int = undefined;
    try makeFixtureSocketPair(&pair);
    defer std.Io.Threaded.closeFd(pair[0]);
    var client: Client = .{ .fd = pair[1], .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .pending = .{ .original_id = .{ .integer = 1 }, .wrapped_id = 1 } };
    defer {
        releaseClient(&client);
    }
    client.finishInput();
    try client.finishResponse("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}");
    try std.testing.expect(client.fd >= 0);
    try std.testing.expect(client.pending == null);
    try std.testing.expect(client.close_after_output);
    // A local ping may produce output before EOF is observed, unlike a routed
    // upstream result; both orderings retain the response direction.
    client.finishInput();
    try std.testing.expect(client.fd >= 0);
    try writeAll(std.testing.io, client.fd, client.output.items);
    var bytes: [128]u8 = undefined;
    const n = try std.posix.read(pair[0], &bytes);
    try std.testing.expectEqualStrings(client.output.items, bytes[0..@intCast(n)]);
    client.output_offset = client.output.items.len;
    client.finishInput();
    try std.testing.expectEqual(@as(c_int, -1), client.fd);
}

test "failure shutdown reports pending RPC errors" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var pair: [2]c_int = undefined;
    try makeFixtureSocketPair(&pair);
    defer std.Io.Threaded.closeFd(pair[1]);
    var clients = [_]Client{.{
        .fd = pair[0],
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .pending = .{ .original_id = .{ .string = "caller" }, .wrapped_id = 42 },
    }};
    defer for (&clients) |*slot| releaseClient(slot);
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(invocation.arena.allocator());
    try failPending(invocation.ctx(&.{}, null), &clients, "upstream process exited");
    const line = (try broker.readLine(invocation.arena.allocator(), pair[1], &buffer)).?;
    try std.testing.expectEqual(@as(c_int, -1), clients[0].fd);
    const message = try broker.validEnvelope(invocation.arena.allocator(), line);
    try std.testing.expectEqualStrings("caller", get(message, "id").?.string);
    const failure = get(message, "error").?;
    try std.testing.expectEqual(@as(i64, -32000), get(failure, "code").?.integer);
    try std.testing.expectEqualStrings("upstream process exited", get(failure, "message").?.string);
}

test "initialize reads upstream stdout and answers server requests on stdin" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const incoming = try std.Io.Threaded.pipe2(.{});
    defer std.Io.Threaded.closeFd(incoming[0]);
    defer std.Io.Threaded.closeFd(incoming[1]);
    const outgoing = try std.Io.Threaded.pipe2(.{});
    defer std.Io.Threaded.closeFd(outgoing[0]);
    defer std.Io.Threaded.closeFd(outgoing[1]);
    try writeAll(std.testing.io, incoming[1], "{\"jsonrpc\":\"2.0\",\"id\":\"server\",\"method\":\"ping\"}\n{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\"}}\n");
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(std.heap.page_allocator);
    const reply = try frameInit(invocation.ctx(&.{}, null), incoming[0], outgoing[1], &buffer);
    try std.testing.expectEqual(@as(i64, 0), get(reply, "id").?.integer);
    var bytes: [128]u8 = undefined;
    const n = try std.posix.read(outgoing[0], &bytes);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"server\",\"result\":{}}\n", bytes[0..@intCast(n)]);
}

test "session handshake handles server requests and retains post-initialize frames" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    try invocation.env.put("M8_MOB_DIR", "/tmp/mob root/#?é");
    try invocation.env.put("TMPDIR", "/tmp/tool-temp");
    const incoming = try std.Io.Threaded.pipe2(.{});
    defer std.Io.Threaded.closeFd(incoming[0]);
    defer std.Io.Threaded.closeFd(incoming[1]);
    const outgoing = try std.Io.Threaded.pipe2(.{});
    defer std.Io.Threaded.closeFd(outgoing[0]);
    defer std.Io.Threaded.closeFd(outgoing[1]);
    // Coalesced frames exercise notifications and requests during negotiation.
    try writeAll(
        std.testing.io,
        incoming[1],
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\"}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":\"probe\",\"method\":\"ping\"}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":91,\"method\":\"roots/list\"}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":\"unsupported\",\"method\":\"sampling/createMessage\"}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/after\"}\n",
    );
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(std.heap.page_allocator);
    const ctx = invocation.ctx(&.{}, null);
    const result = try initializeSession(ctx, incoming[0], outgoing[1], &buffer);
    try std.testing.expectEqualStrings("2025-03-26", get(result, "protocolVersion").?.string);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/after\"}\n", buffer.items);

    var replies: std.ArrayList(u8) = .empty;
    const a = invocation.arena.allocator();
    const init = try broker.validEnvelope(a, (try broker.readLine(a, outgoing[0], &replies)).?);
    try std.testing.expectEqualStrings("initialize", get(init, "method").?.string);
    const capabilities = get(get(init, "params").?, "capabilities").?;
    try std.testing.expectEqual(@as(usize, 1), capabilities.object.count());
    try std.testing.expect(!get(get(capabilities, "roots").?, "listChanged").?.bool);
    const ping = try broker.validEnvelope(a, (try broker.readLine(a, outgoing[0], &replies)).?);
    try std.testing.expectEqualStrings("probe", get(ping, "id").?.string);
    try std.testing.expectEqual(@as(usize, 0), get(ping, "result").?.object.count());
    const roots = try broker.validEnvelope(a, (try broker.readLine(a, outgoing[0], &replies)).?);
    try std.testing.expectEqual(@as(i64, 91), get(roots, "id").?.integer);
    const items = get(get(roots, "result").?, "roots").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("file:///tmp/mob%20root/%23%3F%C3%A9", get(items[0], "uri").?.string);
    try std.testing.expectEqualStrings("file:///tmp/tool-temp", get(items[1], "uri").?.string);
    const unsupported = try broker.validEnvelope(a, (try broker.readLine(a, outgoing[0], &replies)).?);
    try std.testing.expectEqualStrings("unsupported", get(unsupported, "id").?.string);
    try std.testing.expectEqual(@as(i64, -32601), get(get(unsupported, "error").?, "code").?.integer);
    const initialized = try broker.validEnvelope(a, (try broker.readLine(a, outgoing[0], &replies)).?);
    try std.testing.expectEqualStrings("notifications/initialized", get(initialized, "method").?.string);
    var ready = [_]PollFd{.{ .fd = outgoing[0], .events = poll_in, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&ready, 0));
    try std.testing.expectEqual(@as(usize, 0), replies.items.len);
}

test "session handshake rejects failure without announcing initialization" {
    const cases = .{
        .{ "", error.UpstreamClosedDuringInitialize },
        .{ "not json\n", error.InvalidJson },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32603,\"message\":\"failed\"}}\n", error.InitializeFailed },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":\"0\",\"result\":{}}\n", error.InitializeFailed },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n", error.InitializeFailed },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{}}\n", error.InvalidInitializeResponse },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"unsupported\"}}\n", error.UnsupportedProtocolVersion },
    };
    inline for (cases) |case| {
        var invocation = try @import("../../command_input_test.zig").Invocation.init();
        defer invocation.deinit();
        const incoming = try std.Io.Threaded.pipe2(.{});
        defer std.Io.Threaded.closeFd(incoming[0]);
        const outgoing = try std.Io.Threaded.pipe2(.{});
        defer std.Io.Threaded.closeFd(outgoing[0]);
        defer std.Io.Threaded.closeFd(outgoing[1]);
        try writeAll(std.testing.io, incoming[1], case[0]);
        std.Io.Threaded.closeFd(incoming[1]);
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(std.heap.page_allocator);
        try std.testing.expectError(case[1], initializeSession(invocation.ctx(&.{}, null), incoming[0], outgoing[1], &buffer));
        var replies: std.ArrayList(u8) = .empty;
        const a = invocation.arena.allocator();
        const init = try broker.validEnvelope(a, (try broker.readLine(a, outgoing[0], &replies)).?);
        try std.testing.expectEqualStrings("initialize", get(init, "method").?.string);
        try std.testing.expectEqual(@as(usize, 0), replies.items.len);
        var ready = [_]PollFd{.{ .fd = outgoing[0], .events = poll_in, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&ready, 0));
    }
}

test "initializeSession interrupts a stalled handshake read after SIGINT" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const incoming = try std.Io.Threaded.pipe2(.{});
    defer {
        if (incoming[0] >= 0) std.Io.Threaded.closeFd(incoming[0]);
        if (incoming[1] >= 0) std.Io.Threaded.closeFd(incoming[1]);
    }
    var outgoing = try std.Io.Threaded.pipe2(.{});
    defer {
        if (outgoing[0] >= 0) std.Io.Threaded.closeFd(outgoing[0]);
        if (outgoing[1] >= 0) std.Io.Threaded.closeFd(outgoing[1]);
    }

    const pid = if (is_linux) blk: {
        const r = std.os.linux.fork();
        break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(c_int, @intCast(r)) else -1;
    } else std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        std.Io.Threaded.closeFd(incoming[1]);
        std.Io.Threaded.closeFd(outgoing[0]);
        // Bound the child even if signal handling or I/O regresses.
        fixtureTimeoutAlarm(5);
        const signals = process.Signals.init();
        defer signals.deinit();
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(std.heap.page_allocator);
        _ = initializeSession(invocation.ctx(&.{}, null), incoming[0], outgoing[1], &buffer) catch |err| {
            std.process.exit(if (err == error.Interrupted) 0 else 1);
        };
        std.process.exit(2);
    }
    var reaped = false;
    defer if (!reaped) {
        std.posix.kill(pid, .KILL) catch {};
        var cleanup_status: c_int = 0;
        while (true) {
            const waited = if (is_linux) blk: {
                const linux = std.os.linux;
                while (true) {
                    const raw = linux.wait4(pid, &cleanup_status, 0, null);
                    switch (linux.errno(raw)) {
                        .SUCCESS => break :blk @as(c_int, @intCast(raw)),
                        .INTR => continue,
                        else => break :blk -1,
                    }
                }
            } else std.c.waitpid(pid, &cleanup_status, 0);
            if (waited >= 0) break;
            if (is_linux) break;
            if (std.c.errno(@as(c_int, -1)) != .INTR) break;
        }
    };
    // Keep the upstream writer open until after wait: EOF would complete the
    // read instead of leaving initializeSession stalled until SIGINT.
    std.Io.Threaded.closeFd(outgoing[1]);
    outgoing[1] = -1;
    var ready = [_]PollFd{.{ .fd = outgoing[0], .events = poll_in, .revents = 0 }};
    const polled = try std.posix.poll(&ready, 2000);
    try std.testing.expect(polled > 0);
    try std.testing.expect((ready[0].revents & poll_in) != 0);
    var request_buffer: std.ArrayList(u8) = .empty;
    defer request_buffer.deinit(invocation.arena.allocator());
    // Seeing initialize on the pipe proves the child installed Signals and
    // entered the handshake before the interrupt is delivered.
    const request = (try broker.readLine(invocation.arena.allocator(), outgoing[0], &request_buffer)) orelse return error.MissingInitializeRequest;
    try std.testing.expect(std.mem.indexOf(u8, request, "\"method\":\"initialize\"") != null);
    std.Io.sleep(std.testing.io, .fromMilliseconds(150), .awake) catch {};
    try std.posix.kill(pid, .INT);

    var status: c_int = 0;
    // The child's alarm is a final bound; poll here as well to avoid a test
    // waiting forever if process behavior changes unexpectedly.
    for (0..200) |_| {
        const result = if (is_linux) blk: {
            const linux = std.os.linux;
            while (true) {
                const raw = linux.wait4(pid, &status, @intCast(wait_nohang), null);
                switch (linux.errno(raw)) {
                    .SUCCESS => break :blk @as(c_int, @intCast(raw)),
                    .INTR => continue,
                    else => break :blk -1,
                }
            }
        } else std.c.waitpid(pid, &status, @intCast(wait_nohang));
        if (result == pid) {
            reaped = true;
            break;
        }
        if (result < 0) {
            if (is_linux) break;
            if (std.c.errno(@as(c_int, -1)) != .INTR) break;
        }
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    if (!reaped) {
        std.posix.kill(pid, .KILL) catch {};
        while (true) {
            const waited = if (is_linux) blk: {
                const linux = std.os.linux;
                while (true) {
                    const raw = linux.wait4(pid, &status, 0, null);
                    switch (linux.errno(raw)) {
                        .SUCCESS => break :blk @as(c_int, @intCast(raw)),
                        .INTR => continue,
                        else => break :blk -1,
                    }
                }
            } else std.c.waitpid(pid, &status, 0);
            if (waited >= 0) break;
            if (is_linux) break;
            if (std.c.errno(@as(c_int, -1)) != .INTR) break;
        }
        reaped = true;
        return error.InitializeInterruptTimedOut;
    }
    try std.testing.expect(std.posix.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u32, 0), std.posix.W.EXITSTATUS(@bitCast(status)));
}

test "initializeSession reads a fragmented initialize response larger than 4096 bytes" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var incoming = try std.Io.Threaded.pipe2(.{});
    defer {
        if (incoming[0] >= 0) std.Io.Threaded.closeFd(incoming[0]);
        if (incoming[1] >= 0) std.Io.Threaded.closeFd(incoming[1]);
    }
    const outgoing = try std.Io.Threaded.pipe2(.{});
    defer {
        if (outgoing[0] >= 0) std.Io.Threaded.closeFd(outgoing[0]);
        if (outgoing[1] >= 0) std.Io.Threaded.closeFd(outgoing[1]);
    }

    const pid = if (is_linux) blk: {
        const r = std.os.linux.fork();
        break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(c_int, @intCast(r)) else -1;
    } else std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        std.Io.Threaded.closeFd(incoming[0]);
        std.Io.Threaded.closeFd(outgoing[0]);
        fixtureTimeoutAlarm(5);
        const prefix = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"padding\":\"";
        const suffix = "\"}}\n";
        const padding_len = 9000;
        var payload: [prefix.len + padding_len + suffix.len]u8 = undefined;
        @memcpy(payload[0..prefix.len], prefix);
        @memset(payload[prefix.len .. prefix.len + padding_len], 'x');
        @memcpy(payload[prefix.len + padding_len ..], suffix);
        var offset: usize = 0;
        while (offset < payload.len) {
            const end = @min(offset + 73, payload.len);
            writeAll(std.testing.io, incoming[1], payload[offset..end]) catch std.process.exit(1);
            offset = end;
            std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        std.Io.Threaded.closeFd(incoming[1]);
        std.process.exit(0);
    }

    var reaped = false;
    defer if (!reaped) {
        std.posix.kill(pid, .KILL) catch {};
        var cleanup_status: c_int = 0;
        while (true) {
            const waited = if (is_linux) blk: {
                const linux = std.os.linux;
                while (true) {
                    const raw = linux.wait4(pid, &cleanup_status, 0, null);
                    switch (linux.errno(raw)) {
                        .SUCCESS => break :blk @as(c_int, @intCast(raw)),
                        .INTR => continue,
                        else => break :blk -1,
                    }
                }
            } else std.c.waitpid(pid, &cleanup_status, 0);
            if (waited >= 0) break;
            if (is_linux) break;
            if (std.c.errno(@as(c_int, -1)) != .INTR) break;
        }
    };
    std.Io.Threaded.closeFd(incoming[1]);
    incoming[1] = -1;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(std.heap.page_allocator);
    const result = try initializeSession(invocation.ctx(&.{}, null), incoming[0], outgoing[1], &buffer);
    try std.testing.expectEqualStrings("2025-03-26", get(result, "protocolVersion").?.string);
    const padding = get(result, "padding").?.string;
    try std.testing.expectEqual(@as(usize, 9000), padding.len);
    try std.testing.expect(std.mem.allEqual(u8, padding, 'x'));

    var replies: std.ArrayList(u8) = .empty;
    defer replies.deinit(invocation.arena.allocator());
    const a = invocation.arena.allocator();
    const init_request = try broker.validEnvelope(a, (try broker.readLine(a, outgoing[0], &replies)).?);
    try std.testing.expectEqualStrings("initialize", get(init_request, "method").?.string);
    const initialized = try broker.validEnvelope(a, (try broker.readLine(a, outgoing[0], &replies)).?);
    try std.testing.expectEqualStrings("notifications/initialized", get(initialized, "method").?.string);

    var status: c_int = 0;
    for (0..200) |_| {
        const waited = if (is_linux) blk: {
            const linux = std.os.linux;
            while (true) {
                const raw = linux.wait4(pid, &status, @intCast(wait_nohang), null);
                switch (linux.errno(raw)) {
                    .SUCCESS => break :blk @as(c_int, @intCast(raw)),
                    .INTR => continue,
                    else => break :blk -1,
                }
            }
        } else std.c.waitpid(pid, &status, @intCast(wait_nohang));
        if (waited == pid) {
            reaped = true;
            break;
        }
        if (waited < 0) {
            if (is_linux) break;
            if (std.c.errno(@as(c_int, -1)) != .INTR) break;
        }
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    if (!reaped) {
        std.posix.kill(pid, .KILL) catch {};
        while (true) {
            const waited = if (is_linux) blk: {
                const linux = std.os.linux;
                while (true) {
                    const raw = linux.wait4(pid, &status, 0, null);
                    switch (linux.errno(raw)) {
                        .SUCCESS => break :blk @as(c_int, @intCast(raw)),
                        .INTR => continue,
                        else => break :blk -1,
                    }
                }
            } else std.c.waitpid(pid, &status, 0);
            if (waited >= 0) break;
            if (is_linux) break;
            if (std.c.errno(@as(c_int, -1)) != .INTR) break;
        }
        reaped = true;
        return error.FragmentedWriterTimedOut;
    }
    try std.testing.expect(std.posix.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u32, 0), std.posix.W.EXITSTATUS(@bitCast(status)));
}

test "client admission reuses released slots and closes excess descriptors" {
    var clients: [1]Client = @splat(.{});
    defer for (&clients) |*client| releaseClient(client);
    var first: [2]c_int = undefined;
    try makeFixtureSocketPair(&first);
    defer std.Io.Threaded.closeFd(first[1]);
    try adoptClient(&clients, first[0]);
    try std.testing.expectEqual(first[0], clients[0].fd);
    try std.testing.expect(((if (is_linux) blk: {
        const r = std.os.linux.fcntl(first[0], std.os.linux.F.GETFD, 0);
        break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(c_int, @intCast(r)) else -1;
    } else std.c.fcntl(first[0], std.c.F.GETFD)) & fd_cloexec) != 0);
    try std.testing.expect(((if (is_linux) blk: {
        const r = std.os.linux.fcntl(first[0], std.os.linux.F.GETFL, 0);
        break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(c_int, @intCast(r)) else -1;
    } else std.c.fcntl(first[0], std.c.F.GETFL)) & o_nonblock) != 0);

    var excess: [2]c_int = undefined;
    try makeFixtureSocketPair(&excess);
    defer std.Io.Threaded.closeFd(excess[1]);
    try std.testing.expectError(error.TooManyClients, adoptClient(&clients, excess[0]));
    try std.testing.expectEqual(@as(c_int, -1), (if (is_linux) blk: {
        const r = std.os.linux.fcntl(excess[0], std.os.linux.F.GETFD, 0);
        break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(c_int, @intCast(r)) else -1;
    } else std.c.fcntl(excess[0], std.c.F.GETFD)));
    try std.testing.expectEqual(first[0], clients[0].fd);

    releaseClient(&clients[0]);
    var replacement: [2]c_int = undefined;
    try makeFixtureSocketPair(&replacement);
    defer std.Io.Threaded.closeFd(replacement[1]);
    try adoptClient(&clients, replacement[0]);
    try std.testing.expectEqual(replacement[0], clients[0].fd);
    try std.testing.expect(clients[0].pending == null);
    try std.testing.expectEqual(@as(usize, 0), clients[0].input.items.len);
    try std.testing.expectEqual(@as(usize, 0), clients[0].output.items.len);
}

test "pending routed request rejects local ping without abandoning original" {
    const ids = [_]std.json.Value{ .null, .{ .integer = 7 }, .{ .string = "caller-7" } };
    for (ids) |id| {
        var client: Client = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .pending = .{ .wrapped_id = 42, .original_id = id } };
        defer releaseClient(&client);
        try std.testing.expect(try rejectAdditionalRequest(&client, .{ .integer = 8 }));
        try std.testing.expect(client.pending != null);
        try std.testing.expect(!client.close_after_output);
        try std.testing.expectEqual(@as(i64, 42), client.pending.?.wrapped_id);
        try std.testing.expect(equal(client.allocator(), id, client.pending.?.original_id));
    }
}

test "transient and terminal client read errors are distinct" {
    var pair: [2]c_int = undefined;
    try makeFixtureSocketPair(&pair);
    defer std.Io.Threaded.closeFd(pair[1]);
    try configureClient(pair[0]);
    try std.testing.expect(((if (is_linux) blk: {
        const r = std.os.linux.fcntl(pair[0], std.os.linux.F.GETFD, 0);
        break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(c_int, @intCast(r)) else -1;
    } else std.c.fcntl(pair[0], std.c.F.GETFD)) & fd_cloexec) != 0);
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var client: Client = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .fd = pair[0] };
    defer releaseClient(&client);
    var upstream: std.ArrayList(u8) = .empty;
    defer upstream.deinit(std.heap.page_allocator);
    var next_id: i64 = 1;
    try std.testing.expect(try readClient(invocation.ctx(&.{}, null), &client, &next_id, &upstream, .null) == .active);
    std.Io.Threaded.closeFd(pair[0]);
    try std.testing.expectError(error.ReadFailed, readClient(invocation.ctx(&.{}, null), &client, &next_id, &upstream, .null));
    client.fd = -1;
}

// Reads only the tiny test records, with a deadline even if the broker wedges.
fn testRecord(fd: c_int, storage: []u8) ![]const u8 {
    const deadline = std.Io.Clock.awake.now(std.testing.io).nanoseconds + 2 * std.time.ns_per_s;
    var used: usize = 0;
    while (used < storage.len) {
        const remaining = deadline - std.Io.Clock.awake.now(std.testing.io).nanoseconds;
        if (remaining <= 0) return error.BrokerTestTimeout;
        const ready = PollFd{ .fd = fd, .events = poll_in, .revents = 0 };
        const ms: c_int = @intCast(@max(1, @divTrunc(remaining, std.time.ns_per_ms)));
        var fds = [_]PollFd{ready};
        const n = std.posix.poll(&fds, ms) catch |err| switch (err) {
            else => return error.BrokerTestTimeout,
        };
        if (n == 0) return error.BrokerTestTimeout;
        const got = std.posix.read(fd, storage[used .. used + 1]) catch |err| switch (err) {
            else => return error.BrokerTestEof,
        };
        if (got != 1) return error.BrokerTestEof;
        if (storage[used] == '\n') return storage[0..used];
        used += 1;
    }
    return error.BrokerTestRecordTooLarge;
}

test "stdio task owner retains pending calls and isolates disconnects and terminal read faults" {
    inline for (.{ false, true }) |read_fault| {
        var request_pipe = try std.Io.Threaded.pipe2(.{});
        defer for (request_pipe) |fd| {
            if (fd >= 0) std.Io.Threaded.closeFd(fd);
        };
        var response_pipe = try std.Io.Threaded.pipe2(.{});
        var first: [2]c_int = undefined;
        var second: [2]c_int = undefined;
        defer for (response_pipe) |fd| {
            if (fd >= 0) std.Io.Threaded.closeFd(fd);
        };
        try makeFixtureSocketPair(&first);
        defer for (first) |fd| {
            if (fd >= 0) std.Io.Threaded.closeFd(fd);
        };
        try makeFixtureSocketPair(&second);
        defer for (second) |fd| {
            if (fd >= 0) std.Io.Threaded.closeFd(fd);
        };
        const pid = if (is_linux) blk: {
            const r = std.os.linux.fork();
            break :blk if (std.os.linux.errno(r) == .SUCCESS) @as(c_int, @intCast(r)) else -1;
        } else std.c.fork();
        try std.testing.expect(pid >= 0);
        if (pid == 0) {
            fixtureTimeoutAlarm(5);
            process.afterForkChild();
            const signals = process.Signals.init();
            std.Io.Threaded.closeFd(request_pipe[0]);
            std.Io.Threaded.closeFd(response_pipe[1]);
            std.Io.Threaded.closeFd(first[0]);
            std.Io.Threaded.closeFd(second[0]);
            var invocation = @import("../../command_input_test.zig").Invocation.init() catch std.process.exit(90);
            var clients: [client_limit]Client = @splat(.{});
            if (read_fault) {
                std.Io.Threaded.closeFd(first[1]);
                // Deterministic local read failure: poll-ready but not readable.
                const broken = std.Io.Threaded.pipe2(.{}) catch std.process.exit(95);
                std.Io.Threaded.closeFd(broken[0]);
                adoptClient(&clients, broken[1]) catch std.process.exit(91);
                clients[0].pending = .{ .wrapped_id = 99, .original_id = .{ .integer = 7 } };
            } else {
                adoptClientConfigured(&clients, first[1], true) catch std.process.exit(91);
            }
            adoptClientConfigured(&clients, second[1], true) catch std.process.exit(92);
            var buffer: std.ArrayList(u8) = .empty;
            buffer.appendSlice(std.heap.page_allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"queued\",\"method\":\"ping\"}\n") catch std.process.exit(96);
            const test_ctx = invocation.ctx(&.{}, null);
            const code = taskSessionLoop(test_ctx, null, request_pipe[1], response_pipe[0], .{ .object = .empty }, &buffer, &clients) catch 94;
            for (&clients) |*c| releaseClient(c);
            signals.deinit();
            std.process.exit(code);
        }
        var reaped = false;
        defer if (!reaped) {
            std.posix.kill(pid, .KILL) catch {};
            var status: c_int = 0;
            while (true) {
                const waited = if (is_linux) blk: {
                    const linux = std.os.linux;
                    while (true) {
                        const raw = linux.wait4(pid, &status, 0, null);
                        switch (linux.errno(raw)) {
                            .SUCCESS => break :blk @as(c_int, @intCast(raw)),
                            .INTR => continue,
                            else => break :blk -1,
                        }
                    }
                } else std.c.waitpid(pid, &status, 0);
                if (waited >= 0) break;
                if (is_linux) break;
                if (std.c.errno(@as(c_int, -1)) != .INTR) break;
            }
        };
        std.Io.Threaded.closeFd(request_pipe[1]);
        request_pipe[1] = -1;
        std.Io.Threaded.closeFd(response_pipe[0]);
        response_pipe[0] = -1;
        std.Io.Threaded.closeFd(first[1]);
        first[1] = -1;
        std.Io.Threaded.closeFd(second[1]);
        second[1] = -1;
        var storage: [2048]u8 = undefined;
        // No caller traffic yet: read-ahead from initialization must itself
        // make the production owner runnable.
        const queued_ping = try testRecord(request_pipe[0], &storage);
        if (!read_fault) {
            try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"queued\",\"result\":{}}", queued_ping);
        } else {
            // The faulted client and read-ahead request run independently, so
            // either upstream control frame may be written first.
            var second_storage: [2048]u8 = undefined;
            const second_control = try testRecord(request_pipe[0], &second_storage);
            const controls = [_][]const u8{ queued_ping, second_control };
            var saw_cancel = false;
            var saw_ping = false;
            for (controls) |control| {
                if (std.mem.indexOf(u8, control, "notifications/cancelled") != null and
                    std.mem.indexOf(u8, control, "\"requestId\":99") != null) saw_cancel = true;
                if (std.mem.indexOf(u8, control, "\"id\":\"queued\"") != null) saw_ping = true;
            }
            try std.testing.expect(saw_cancel);
            try std.testing.expect(saw_ping);
        }
        if (!read_fault) {
            // Both frames arrive in one read; the local ping must not abandon id 7.
            try writeAll(std.testing.io, first[0], "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"ping\"}\n");
            const routed = try testRecord(request_pipe[0], &storage);
            try std.testing.expect(std.mem.indexOf(u8, routed, "\"id\":1") != null);
            const rejected = try testRecord(first[0], &storage);
            try std.testing.expect(std.mem.indexOf(u8, rejected, "\"id\":8,\"error\"") != null);
            try std.testing.io.vtable.netShutdown(std.testing.io.userdata, first[0], .send);
            var ready = [_]PollFd{.{ .fd = request_pipe[0], .events = poll_in, .revents = 0 }};
            try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&ready, 50));
            std.Io.Threaded.closeFd(first[0]);
            first[0] = -1;
        }
        if (!read_fault) {
            const cancel = try testRecord(request_pipe[0], &storage);
            try std.testing.expect(std.mem.indexOf(u8, cancel, "notifications/cancelled") != null);
            try std.testing.expect(std.mem.indexOf(u8, cancel, "\"requestId\":1") != null);
        }
        // A late reply must be discarded, not delivered to the other caller.
        try writeAll(std.testing.io, response_pipe[1], if (read_fault) "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"late\":true}}\n" else "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"late\":true}}\n");
        try writeAll(std.testing.io, second[0], if (read_fault) "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"tools/call\"}\n" else "{\"jsonrpc\":\"2.0\",\"id\":\"caller-70\",\"method\":\"tools/call\"}\n");
        const other = try testRecord(request_pipe[0], &storage);
        try std.testing.expect(std.mem.indexOf(u8, other, if (read_fault) "\"id\":1" else "\"id\":2") != null); // also rejects duplicate cancel
        try writeAll(std.testing.io, response_pipe[1], if (read_fault) "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"alive\":true}}\n" else "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"alive\":true}}\n");
        const reply = try testRecord(second[0], &storage);
        try std.testing.expectEqualStrings(if (read_fault) "{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{\"alive\":true}}" else "{\"jsonrpc\":\"2.0\",\"id\":\"caller-70\",\"result\":{\"alive\":true}}", reply);
        try std.posix.kill(pid, .INT);
        var status: c_int = 0;
        // The alarm bounds even this final wait; failure cleanup always reaps.
        try std.testing.expectEqual(pid, if (is_linux) blk: {
            const linux = std.os.linux;
            while (true) {
                const raw = linux.wait4(pid, &status, @intCast(0), null);
                switch (linux.errno(raw)) {
                    .SUCCESS => break :blk @as(c_int, @intCast(raw)),
                    .INTR => continue,
                    else => break :blk -1,
                }
            }
        } else std.c.waitpid(pid, &status, @intCast(0)));
        reaped = true;
        try std.testing.expect(std.posix.W.IFEXITED(@bitCast(status)));
        try std.testing.expectEqual(@as(u32, 0), std.posix.W.EXITSTATUS(@bitCast(status)));
    }
}

test "client framing owns routed IDs across compaction and trailing EOF notifications" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var pair: [2]c_int = undefined;
    try makeFixtureSocketPair(&pair);
    defer std.Io.Threaded.closeFd(pair[1]);
    var client: Client = .{ .fd = pair[0], .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer releaseClient(&client);
    var upstream: std.ArrayList(u8) = .empty;
    defer upstream.deinit(std.heap.page_allocator);
    var next_id: i64 = 1;
    const ctx = invocation.ctx(&.{}, null);
    try writeAll(std.testing.io, pair[1], "\r\n{\"jsonrpc\":\"2.0\",\"id\":\"retained\",\"method\":\"tools/list\"}\r\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/ignored\"}");
    try std.testing.expect(try readClient(ctx, &client, &next_id, &upstream, .null) == .active);
    try std.testing.expectEqualStrings("retained", client.pending.?.original_id.string);
    try std.testing.expectEqual(@as(i64, 1), client.pending.?.wrapped_id);
    try std.testing.expect(client.input.items.len != 0);
    try std.testing.io.vtable.netShutdown(std.testing.io.userdata, pair[1], .send);
    try std.testing.expect(try readClient(ctx, &client, &next_id, &upstream, .null) == .eof);
    try std.testing.expectEqual(@as(usize, 0), client.input.items.len);
    client.finishInput();
    try std.testing.expect(client.fd >= 0);
    try client.finishResponse("{\"jsonrpc\":\"2.0\",\"id\":\"retained\",\"result\":{}}");
    try std.testing.expect(client.output.items.len != 0);
}

test "client cancellation stops coalesced framing before later requests" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var pair: [2]c_int = undefined;
    try makeFixtureSocketPair(&pair);
    defer std.Io.Threaded.closeFd(pair[1]);
    var client: Client = .{ .fd = pair[0], .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer releaseClient(&client);
    var upstream: std.ArrayList(u8) = .empty;
    defer upstream.deinit(std.heap.page_allocator);
    var next_id: i64 = 1;
    try writeAll(std.testing.io, pair[1], "{\"jsonrpc\":\"2.0\",\"id\":\"cancel-me\",\"method\":\"tools/list\"}\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":\"cancel-me\"}}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n");
    try std.testing.expect(try readClient(invocation.ctx(&.{}, null), &client, &next_id, &upstream, .null) == .cancelled);
    try std.testing.expectEqual(@as(i64, 2), next_id);
    try std.testing.expectEqual(@as(usize, 0), client.output.items.len);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, upstream.items, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, upstream.items, "\"requestId\":1") != null);
}

test "client framing enforces cumulative receive limits across records" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var client: Client = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer releaseClient(&client);
    var upstream: std.ArrayList(u8) = .empty;
    defer upstream.deinit(std.heap.page_allocator);
    var next_id: i64 = 1;
    const line = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/ignored\"}";
    client.received = frame_limit - line.len;
    try std.testing.expect(!try routeClientLine(invocation.ctx(&.{}, null), &client, line, &next_id, &upstream, .null));
    try std.testing.expectEqual(frame_limit, client.received);
    try std.testing.expectError(error.FrameLimit, routeClientLine(invocation.ctx(&.{}, null), &client, line, &next_id, &upstream, .null));
}

test "fragmented unterminated client request routes at EOF and retains response direction" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var pair: [2]c_int = undefined;
    try makeFixtureSocketPair(&pair);
    defer std.Io.Threaded.closeFd(pair[1]);
    var client: Client = .{ .fd = pair[0], .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer releaseClient(&client);
    var upstream: std.ArrayList(u8) = .empty;
    defer upstream.deinit(std.heap.page_allocator);
    var next_id: i64 = 1;
    const ctx = invocation.ctx(&.{}, null);
    try writeAll(std.testing.io, pair[1], "{\"jsonrpc\":\"2.0\",\"id\":\"final\",");
    try std.testing.expect(try readClient(ctx, &client, &next_id, &upstream, .null) == .active);
    try writeAll(std.testing.io, pair[1], "\"method\":\"tools/list\"}");
    try std.testing.expect(try readClient(ctx, &client, &next_id, &upstream, .null) == .active);
    try std.testing.expect(client.pending == null);
    try std.testing.io.vtable.netShutdown(std.testing.io.userdata, pair[1], .send);
    try std.testing.expect(try readClient(ctx, &client, &next_id, &upstream, .null) == .eof);
    client.finishInput();
    try std.testing.expect(client.fd >= 0);
    try std.testing.expectEqualStrings("final", client.pending.?.original_id.string);
    try std.testing.expectEqual(@as(usize, 0), client.input.items.len);
    try client.finishResponse("{\"jsonrpc\":\"2.0\",\"id\":\"final\",\"result\":{}}");
    try writeAll(std.testing.io, client.fd, client.output.items);
    var bytes: [128]u8 = undefined;
    const n = try std.posix.read(pair[1], &bytes);
    try std.testing.expect(n > 0);
    try std.testing.expectEqualStrings(client.output.items, bytes[0..@intCast(n)]);
}

test "nonblocking upstream pipe writer reports saturation, resumes, and rejects a closed reader" {
    const io = std.testing.io;
    const signals = process.Signals.init();
    defer signals.deinit();
    var fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (fds) |fd| {
        if (fd >= 0) std.Io.Threaded.closeFd(fd);
    };
    const pipe: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = true } };
    const bytes: [16384]u8 = @splat('p');
    var written: usize = 0;
    var saturated = false;
    // Do not assume a platform's pipe capacity or require every write to fill
    // its buffer. Bound the fixture even if saturation is not reported.
    for (0..1024) |_| {
        const n = pipe.writeStreaming(io, "", &.{&bytes}, 1) catch |err| switch (err) {
            error.WouldBlock => {
                saturated = true;
                break;
            },
            else => return err,
        };
        try std.testing.expect(n > 0 and n <= bytes.len);
        written += n;
    }
    try std.testing.expect(saturated);
    try std.testing.expect(written > 0);
    var read: usize = 0;
    var buffer: [16384]u8 = undefined;
    while (read < written) {
        const n = try std.posix.read(fds[0], &buffer);
        try std.testing.expect(n > 0 and n <= written - read);
        try std.testing.expectEqualSlices(u8, bytes[0..n], buffer[0..n]);
        read += n;
    }
    try std.testing.expectEqual(written, read);
    const message = "resumed";
    try std.testing.expectEqual(message.len, try pipe.writeStreaming(io, "", &.{message}, 1));
    try std.testing.expectEqual(message.len, try std.posix.read(fds[0], &buffer));
    try std.testing.expectEqualStrings(message, buffer[0..message.len]);
    std.Io.Threaded.closeFd(fds[0]);
    fds[0] = -1;
    try std.testing.expectError(error.BrokenPipe, pipe.writeStreaming(io, "", &.{message}, 1));
}
