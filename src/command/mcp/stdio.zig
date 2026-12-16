//! Persistent newline-delimited MCP stdio upstream and multiplexed Unix clients.
const std = @import("std");
const api = @import("../../api.zig");
const broker = @import("broker.zig");
const service = @import("../service.zig");
const Disconnect = @import("disconnect.zig").Watcher;
const process = @import("../service/process.zig");

const frame_limit = 64 * 1024 * 1024;
const aggregate_limit = 256 * 1024 * 1024;
const client_limit = 64;
const PollFd = std.posix.pollfd;
const poll_in: i16 = std.c.POLL.IN;
const poll_out: i16 = std.c.POLL.OUT;
const poll_err: i16 = std.c.POLL.ERR;
const poll_hup: i16 = std.c.POLL.HUP;
const o_nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
fn configureClient(fd: c_int) !void {
    const flags = std.c.fcntl(fd, std.c.F.GETFD);
    if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFD, flags | @as(c_int, std.c.FD_CLOEXEC)) < 0) return error.FcntlFailed;
    try setNonblocking(fd);
}
fn setNonblocking(fd: c_int) !void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | o_nonblock) < 0) return error.FcntlFailed;
}
const is_darwin = @import("builtin").os.tag == .macos;
const TestSock = std.c.sockaddr.un;
const wait_nohang = std.c.W.NOHANG;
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

// Initialization writes have a single writer to the spawned server's stdin.
fn writePipe(io: std.Io, fd: c_int, bytes: []const u8) !void {
    var streams = [_]@import("../service/pump.zig").Stream{.{ .source = .{ .bytes = bytes }, .sink = fd, .pipe_sink = true }};
    try @import("../service/pump.zig").run(io, &streams);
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

fn frameInit(ctx: api.Ctx, upstream_stdout: c_int, upstream_stdin: c_int, buffer: *std.ArrayList(u8)) !std.json.Value {
    const signals = process.Signals.init();
    defer signals.deinit();
    if (process.wakeFd() < 0) return error.WakeUnavailable;
    var chunk: [4096]u8 = undefined;
    const vectors = [1][]u8{&chunk};
    var storage: [2]std.Io.Operation.Storage = undefined;
    var batch = std.Io.Batch.init(&storage);
    var wake_byte: [1]u8 = undefined;
    var wake_vectors: [1][]u8 = undefined;
    if (!process.addWake(&batch, 1, &wake_vectors, &wake_byte)) return error.WakeUnavailable;
    // The caller owns the pipe; settle its operation before the read buffer
    // expires or upstream teardown can close/reuse the descriptor.
    defer batch.cancel(ctx.io);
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
        batch.addAt(0, .{ .file_read_streaming = .{
            .file = .{ .handle = upstream_stdout, .flags = .{ .nonblocking = false } },
            .data = &vectors,
        } });
        while (true) {
            try process.check();
            try batch.awaitConcurrent(ctx.io, .none);
            // Check before accepting a completion too: an interrupt must not
            // masquerade as a closed/invalid upstream initialization response.
            try process.check();
            const completion = batch.next() orelse continue;
            if (completion.index == 1) {
                _ = completion.result.file_read_streaming catch 0;
                try process.consumeWake();
                if (!process.addWake(&batch, 1, &wake_vectors, &wake_byte)) return error.WakeUnavailable;
                continue;
            }
            const n = completion.result.file_read_streaming catch |err| switch (err) {
                error.WouldBlock => break,
                else => return error.UpstreamClosedDuringInitialize,
            };
            if (n == 0) return error.UpstreamClosedDuringInitialize;
            if (n > frame_limit -| buffer.items.len) return error.FrameLimit;
            try buffer.appendSlice(std.heap.page_allocator, chunk[0..n]);
            break;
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

fn adoptClient(clients: []Client, fd: c_int) !void {
    errdefer _ = std.c.close(fd);
    for (clients) |*slot| if (slot.fd < 0) {
        try configureClient(fd);
        slot.* = .{ .fd = fd, .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
        return;
    };
    return error.TooManyClients;
}
fn rejectAdditionalRequest(c: *Client, id: std.json.Value) !bool {
    if (c.pending == null and !c.close_after_output) return false;
    try queueJson(c.allocator(), c, try broker.rpcError(c.allocator(), id, -32600, "one request per local connection"));
    return true;
}
fn releaseClient(client: *Client) void {
    if (client.fd >= 0) _ = std.c.close(client.fd);
    if (client.arena) |*arena| arena.deinit();
    client.* = .{};
}
fn disconnectClient(client: *Client, upstream_pending: *std.ArrayList(u8)) !void {
    if (client.pending) |pending| {
        const cancel = try std.fmt.allocPrint(client.allocator(), "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d},\"reason\":\"caller disconnected\"}}}}", .{pending.wrapped_id});
        try queueControl(std.heap.page_allocator, upstream_pending, cancel);
    }
    releaseClient(client);
}
fn failPending(ctx: api.Ctx, clients: []Client, message: []const u8) !void {
    for (clients) |*client| {
        if (client.fd < 0) continue;
        if (client.pending) |pending| {
            // Shutdown cannot wait for a stalled local reader. Descriptors are
            // nonblocking; make a best-effort error delivery before closing.
            const bytes = try std.fmt.allocPrint(ctx.arena, "{s}\n", .{try broker.rpcError(ctx.arena, pending.original_id, -32000, message)});
            _ = std.c.write(client.fd, bytes.ptr, bytes.len);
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
    const listener = owned_listener.server.socket.handle;
    try setNonblocking(listener);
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
    try setNonblocking(in_fd);
    try setNonblocking(out_fd);
    var clients: [client_limit]Client = @splat(.{});
    defer for (&clients) |*c| releaseClient(c);
    return sessionLoop(ctx, listener, in_fd, out_fd, init_result, &upstream_buffer, &clients);
}

// Owns readiness/state transitions; callers retain descriptors and fixed client slots.
// A negative listener permits preaccepted clients without a second test loop.
fn sessionLoop(ctx: api.Ctx, listener: c_int, in_fd: c_int, out_fd: c_int, init_result: std.json.Value, upstream_buffer: *std.ArrayList(u8), clients: []Client) !u8 {
    var upstream_pending: std.ArrayList(u8) = .empty;
    defer upstream_pending.deinit(std.heap.page_allocator);

    std.debug.assert(clients.len <= client_limit);
    var poll_fds: [client_limit + 5]PollFd = undefined;
    const fds = poll_fds[0 .. clients.len + 5];
    var disconnects = try Disconnect.init();
    defer disconnects.deinit();
    var next_id: i64 = 1;
    while (true) {
        var queued: usize = upstream_pending.items.len + upstream_buffer.items.len;
        var arena_capacity: usize = 0;
        for (clients) |c| {
            queued += c.input.items.len + c.output.items.len - c.output_offset;
            if (c.arena) |arena| arena_capacity += arena.queryCapacity();
        }
        if (queued > aggregate_limit or arena_capacity > aggregate_limit) return error.QueueLimit;
        fds[0] = .{ .fd = listener, .events = poll_in, .revents = 0 };
        fds[1] = .{ .fd = out_fd, .events = poll_in, .revents = 0 };
        fds[2] = .{ .fd = in_fd, .events = if (upstream_pending.items.len > 0) poll_out else 0, .revents = 0 };
        for (clients, 0..) |client, i| fds[i + 3] = .{ .fd = if (client.eof and client.output.items.len == client.output_offset) -1 else client.fd, .events = (if (client.fd >= 0 and !client.eof) poll_in else 0) | (if (client.fd >= 0 and (client.output.items.len > client.output_offset or client.close_after_output)) poll_out else 0), .revents = 0 };
        fds[fds.len - 2] = .{ .fd = process.wakeFd(), .events = poll_in, .revents = 0 };
        fds[fds.len - 1] = .{ .fd = disconnects.waitableFd(), .events = poll_in, .revents = 0 };
        // Initialization may have read ahead into a complete server request.
        // Buffered work is already runnable; do not wait for another fd edge.
        const polled = std.c.poll(fds.ptr, @intCast(fds.len), if (std.mem.indexOfScalar(u8, upstream_buffer.items, '\n') != null) 0 else -1);
        process.drainWake();
        if (process.isInterrupted()) {
            try failPending(ctx, clients, "service is shutting down");
            return 0;
        }
        if (polled < 0) {
            if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
            return error.PollFailed;
        }
        var disconnected: [client_limit]c_int = undefined;
        const disconnected_count = try disconnects.drain(&disconnected);
        for (disconnected[0..disconnected_count]) |fd| {
            for (clients) |*client| {
                if (client.fd != fd) continue;
                try disconnectClient(client, &upstream_pending);
                break;
            }
        }
        if ((fds[1].revents & (poll_in | poll_hup | poll_err)) != 0) {
            var chunk: [8192]u8 = undefined;
            const n = std.posix.read(out_fd, &chunk) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => 0, // Keep terminal read failures on the upstream-exit path.
            };
            if (n == 0) {
                try failPending(ctx, clients, "upstream process exited");
                try ctx.err.writeAll("mcp stdio: upstream process exited\n");
                return 1;
            }
            if (n > frame_limit -| upstream_buffer.items.len) return error.FrameLimit;
            try upstream_buffer.appendSlice(std.heap.page_allocator, chunk[0..n]);
        }
        if ((fds[2].revents & (poll_hup | poll_err)) != 0) {
            try failPending(ctx, clients, "upstream input closed");
            return 1;
        }
        if ((fds[2].revents & poll_out) != 0 and upstream_pending.items.len > 0) {
            const n = std.c.write(in_fd, upstream_pending.items.ptr, upstream_pending.items.len);
            if (n > 0) {
                const used: usize = @intCast(n);
                std.mem.copyForwards(u8, upstream_pending.items[0 .. upstream_pending.items.len - used], upstream_pending.items[used..]);
                upstream_pending.items.len -= used;
            } else if (n < 0 and std.c.errno(@as(c_int, -1)) != .AGAIN and std.c.errno(@as(c_int, -1)) != .INTR) {
                try failPending(ctx, clients, "upstream input failed");
                return 1;
            }
        }
        for (clients, 0..) |*client, i| {
            if (client.fd < 0) continue;
            if ((fds[i + 3].revents & poll_out) != 0 and client.output_offset < client.output.items.len) {
                const n = std.c.write(client.fd, client.output.items.ptr + client.output_offset, client.output.items.len - client.output_offset);
                if (n > 0) {
                    client.output_offset += @intCast(n);
                } else if (n < 0 and std.c.errno(@as(c_int, -1)) != .AGAIN and std.c.errno(@as(c_int, -1)) != .INTR) {
                    try disconnectClient(client, &upstream_pending);
                    continue;
                }
                if (client.output_offset == client.output.items.len) {
                    client.output.clearRetainingCapacity();
                    client.output_offset = 0;
                    if (client.close_after_output) {
                        releaseClient(client);
                        continue;
                    }
                }
            }
            if ((fds[i + 3].revents & (poll_in | poll_hup | poll_err)) == 0) continue;
            const state = readClient(ctx, client, &next_id, &upstream_pending, init_result) catch |err| switch (err) {
                error.ReadFailed, error.FrameLimit => {
                    try disconnectClient(client, &upstream_pending);
                    continue;
                },
                else => return err,
            };
            switch (state) {
                .eof => {
                    // Write-half EOF retains a pending call through response delivery.
                    client.finishInput();
                    if (client.fd >= 0) try disconnects.add(client.fd);
                },
                .cancelled => releaseClient(client),
                .active => {},
            }
        }
        // Process buffered upstream lines after reading. This routes arbitrarily
        // reordered responses by private ID, independent of connection order.
        while (std.mem.indexOfScalar(u8, upstream_buffer.items, '\n')) |at| {
            const line = std.mem.trimEnd(u8, upstream_buffer.items[0..at], "\r");
            if (line.len != 0) {
                var line_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer line_arena.deinit();
                const msg = broker.validEnvelope(line_arena.allocator(), line) catch {
                    try failPending(ctx, clients, "upstream sent invalid JSON-RPC");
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
                    if (sid == .integer) for (clients) |*client| {
                        const pending = client.pending orelse continue;
                        if (client.fd < 0 or pending.wrapped_id != sid.integer) continue;
                        var restored = msg.object;
                        try restored.put(line_arena.allocator(), "id", pending.original_id);
                        const out = try json(line_arena.allocator(), .{ .object = restored });
                        try client.finishResponse(out);
                        break;
                    };
                }
            }
            const remaining = upstream_buffer.items.len - at - 1;
            std.mem.copyForwards(u8, upstream_buffer.items[0..remaining], upstream_buffer.items[at + 1 ..]);
            upstream_buffer.items.len = remaining;
        }
        // Reuse released slots only after consuming this turn's readiness.
        // Otherwise old poll flags can be applied to a replacement client.
        if ((fds[0].revents & poll_in) != 0) {
            // Keep this readiness-driven accept until interruption is wired to
            // Io cancellation: Threaded's blocking Server.accept retries EINTR
            // without observing process.isInterrupted().
            const fd = std.c.accept(listener, null, null);
            if (fd >= 0) adoptClient(clients, fd) catch {};
        }
    }
}

fn writeAll(io: std.Io, fd: c_int, bytes: []const u8) !void {
    var streams = [_]@import("../service/pump.zig").Stream{.{ .source = .{ .bytes = bytes }, .sink = fd }};
    try @import("../service/pump.zig").run(io, &streams);
}

test "child shutdown escalates for surviving process-group descendants" {
    var ready_pipe: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&ready_pipe));
    const leader = std.c.fork();
    try std.testing.expect(leader >= 0);
    if (leader == 0) {
        _ = std.c.close(ready_pipe[0]);
        if (std.c.setpgid(0, 0) != 0) std.process.exit(2);
        const descendant = std.c.fork();
        if (descendant < 0) std.process.exit(3);
        if (descendant == 0) {
            const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
            std.posix.sigaction(.INT, &ignore, null);
            std.posix.sigaction(.TERM, &ignore, null);
            var ready: u8 = 1;
            _ = std.c.write(ready_pipe[1], @ptrCast(&ready), 1);
            _ = std.c.close(ready_pipe[1]);
            while (true) std.Io.sleep(std.testing.io, .fromMicroseconds(100_000), .awake) catch {};
        }
        _ = std.c.close(ready_pipe[1]);
        std.process.exit(0);
    }
    _ = std.c.close(ready_pipe[1]);
    defer _ = std.c.close(ready_pipe[0]);
    var status: c_int = 0;
    var reaped = false;
    defer process.stopGroup(std.testing.io, leader, !reaped);
    var ready: u8 = 0;
    try std.testing.expectEqual(@as(isize, 1), std.c.read(ready_pipe[0], @ptrCast(&ready), 1));
    try std.testing.expectEqual(@as(u8, 1), ready);
    try std.testing.expectEqual(leader, std.c.waitpid(leader, &status, 0));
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
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &half));
    defer _ = std.c.close(half[0]);
    defer _ = std.c.close(half[1]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.shutdown(half[0], std.c.SHUT.WR));
    var empty: u8 = 0;
    try std.testing.expectEqual(@as(isize, 0), std.c.send(half[1], @ptrCast(&empty), 0, 0));

    var full: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &full));
    defer _ = std.c.close(full[0]);
    _ = std.c.close(full[1]);
    try std.testing.expectEqual(@as(isize, -1), std.c.send(full[0], @ptrCast(&empty), 0, 0));
    const code = std.c.errno(@as(c_int, -1));
    try std.testing.expect(code == .PIPE or code == .CONNRESET);
}

test "socketpair write-half close still permits the pending response direction" {
    var pair: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer _ = std.c.close(pair[0]);
    defer _ = std.c.close(pair[1]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.shutdown(pair[0], std.c.SHUT.WR));
    var byte: [8]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), std.c.read(pair[1], &byte, byte.len));
    try writeAll(std.testing.io, pair[1], "response");
    try std.testing.expectEqual(@as(isize, 8), std.c.read(pair[0], &byte, byte.len)); // response write remains viable after peer EOF
}

test "stdio broker initializes once and routes concurrent callers by wrapped ID" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    try invocation.env.put("M8_MOB_DIR", "/tmp/mob root");
    try invocation.env.put("TMPDIR", "/tmp/tool-temp");
    const endpoint = try std.fmt.allocPrint(invocation.arena.allocator(), "/tmp/mcp-stdio-test-{d}.sock", .{std.c.getpid()});
    const endpoint_line = try std.fmt.allocPrint(invocation.arena.allocator(), "{s}\n", .{endpoint});
    var probe = service.listenRestricted(std.testing.io, invocation.arena.allocator(), endpoint) catch |err| {
        if (err == error.SocketsUnavailable) return error.SkipZigTest;
        return err;
    };
    probe.deinit(std.testing.io);
    var reader = std.Io.Reader.fixed(endpoint_line);
    const script =
        \\IFS= read -r init
        \\printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"2025-03-26","capabilities":{},"serverInfo":{"name":"fixture","version":"1"}}}'
        \\IFS= read -r initialized
        \\IFS= read -r one
        \\IFS= read -r two
        \\a=$(printf '%s' "$one" | sed -E 's/.*"id":([0-9]+).*/\1/')
        \\b=$(printf '%s' "$two" | sed -E 's/.*"id":([0-9]+).*/\1/')
        \\printf '{"jsonrpc":"2.0","id":%s,"result":{"which":2}}\n' "$b"
        \\printf '{"jsonrpc":"2.0","id":%s,"result":{"which":1}}\n' "$a"
        \\IFS= read -r three
        \\IFS= read -r cancellation
        \\c=$(printf '%s' "$three" | sed -E 's/.*"id":([0-9]+).*/\\1/')
        \\printf '{"jsonrpc":"2.0","id":%s,"result":{"late":true}}\n' "$c"
        \\IFS= read -r keepalive
    ;
    const launch = [_][]const u8{ "--", "/bin/sh", "-c", script };
    const child_ctx = invocation.ctx(&launch, &reader);
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        const status = run(child_ctx, &launch) catch 1;
        std.process.exit(status);
    }
    defer {
        _ = std.c.kill(pid, .INT);
        var status: c_int = 0;
        _ = std.c.waitpid(pid, &status, 0);
        const z = invocation.arena.allocator().dupeSentinel(u8, endpoint, 0) catch unreachable;
        _ = std.c.unlink(z);
    }

    const connectClient = struct {
        fn run(path: []const u8) !c_int {
            var addr: TestSock = undefined;
            if (is_darwin) {
                addr.len = @intCast(@offsetOf(TestSock, "path") + path.len);
                addr.family = 1; // AF_UNIX
            } else {
                addr.family = 1; // AF_UNIX
            }
            @memset(&addr.path, 0);
            @memcpy(addr.path[0..path.len], path);
            const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
            if (fd < 0) return error.SocketFailed;
            const terminator: usize = if (is_darwin) 0 else 1;
            if (std.c.connect(fd, @ptrCast(&addr), @intCast(@offsetOf(TestSock, "path") + path.len + terminator)) != 0) {
                _ = std.c.close(fd);
                return error.ConnectFailed;
            }
            return fd;
        }
    }.run;
    var first: ?c_int = null;
    for (0..200) |_| {
        first = connectClient(endpoint) catch {
            std.Io.sleep(std.testing.io, .fromMicroseconds(10_000), .awake) catch {};
            continue;
        };
        break;
    }
    const fd1 = first orelse return error.ServiceDidNotStart;
    defer _ = std.c.close(fd1);
    var second: ?c_int = null;
    for (0..200) |_| {
        second = connectClient(endpoint) catch {
            std.Io.sleep(std.testing.io, .fromMicroseconds(10_000), .awake) catch {};
            continue;
        };
        break;
    }
    const fd2 = second orelse return error.ServiceDidNotStart;
    defer _ = std.c.close(fd2);
    try writeAll(std.testing.io, fd1, "{\"jsonrpc\":\"2.0\",\"id\":\"alpha\",\"method\":\"tools/list\"}\n");
    _ = std.c.shutdown(fd1, std.c.SHUT.WR); // A write-half close is not request cancellation.
    try writeAll(std.testing.io, fd2, "{\"jsonrpc\":\"2.0\",\"id\":\"alpha\",\"method\":\"tools/list\"}\n");
    var b1: std.ArrayList(u8) = .empty;
    var b2: std.ArrayList(u8) = .empty;
    const out1 = (try broker.readLine(invocation.arena.allocator(), fd1, &b1)).?;
    const out2 = (try broker.readLine(invocation.arena.allocator(), fd2, &b2)).?;
    try std.testing.expect(std.mem.indexOf(u8, out1, "\"id\":\"alpha\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "\"id\":\"alpha\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out1, "\"which\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "\"which\":2") != null);

    const cancelled_fd = try connectClient(endpoint);
    defer _ = std.c.close(cancelled_fd);
    try writeAll(std.testing.io, cancelled_fd, "{\"jsonrpc\":\"2.0\",\"id\":\"cancel-me\",\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":\"cancel-me\"}}\n");
    var bc: std.ArrayList(u8) = .empty;
    try std.testing.expect((try broker.readLine(invocation.arena.allocator(), cancelled_fd, &bc)) == null);

    const ping_fd = try connectClient(endpoint);
    defer _ = std.c.close(ping_fd);
    try writeAll(std.testing.io, ping_fd, "{\"jsonrpc\":\"2.0\",\"id\":\"p\",\"method\":\"ping\"}\n");
    var bp: std.ArrayList(u8) = .empty;
    const ping_result = (try broker.readLine(invocation.arena.allocator(), ping_fd, &bp)).?;
    try std.testing.expect(std.mem.indexOf(u8, ping_result, "\"id\":\"p\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ping_result, "\"result\":{}") != null);

    const roots_fd = try connectClient(endpoint);
    defer _ = std.c.close(roots_fd);
    try writeAll(std.testing.io, roots_fd, "{\"jsonrpc\":\"2.0\",\"id\":\"r\",\"method\":\"roots/list\"}\n");
    var br: std.ArrayList(u8) = .empty;
    const roots = (try broker.readLine(invocation.arena.allocator(), roots_fd, &br)).?;
    try std.testing.expect(std.mem.indexOf(u8, roots, "file:///tmp/mob%20root") != null);
    try std.testing.expect(std.mem.indexOf(u8, roots, "file:///tmp/tool-temp") != null);
}

test "queued responses survive write-half EOF until output is drained" {
    var pair: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer _ = std.c.close(pair[0]);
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
    const n = std.c.read(pair[0], &bytes, bytes.len);
    try std.testing.expectEqualStrings(client.output.items, bytes[0..@intCast(n)]);
    client.output_offset = client.output.items.len;
    client.finishInput();
    try std.testing.expectEqual(@as(c_int, -1), client.fd);
}

test "initialize reads upstream stdout and answers server requests on stdin" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var incoming: [2]c_int = undefined;
    var outgoing: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&incoming));
    defer _ = std.c.close(incoming[0]);
    defer _ = std.c.close(incoming[1]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&outgoing));
    defer _ = std.c.close(outgoing[0]);
    defer _ = std.c.close(outgoing[1]);
    try writeAll(std.testing.io, incoming[1], "{\"jsonrpc\":\"2.0\",\"id\":\"server\",\"method\":\"ping\"}\n{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\"}}\n");
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(std.heap.page_allocator);
    const reply = try frameInit(invocation.ctx(&.{}, null), incoming[0], outgoing[1], &buffer);
    try std.testing.expectEqual(@as(i64, 0), get(reply, "id").?.integer);
    var bytes: [128]u8 = undefined;
    const n = std.c.read(outgoing[0], &bytes, bytes.len);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"server\",\"result\":{}}\n", bytes[0..@intCast(n)]);
}

test "session handshake handles server requests and retains post-initialize frames" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    try invocation.env.put("M8_MOB_DIR", "/tmp/mob root/#?é");
    try invocation.env.put("TMPDIR", "/tmp/tool-temp");
    var incoming: [2]c_int = undefined;
    var outgoing: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&incoming));
    defer _ = std.c.close(incoming[0]);
    defer _ = std.c.close(incoming[1]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&outgoing));
    defer _ = std.c.close(outgoing[0]);
    defer _ = std.c.close(outgoing[1]);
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
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&ready, 1, 0));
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
        var incoming: [2]c_int = undefined;
        var outgoing: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&incoming));
        defer _ = std.c.close(incoming[0]);
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&outgoing));
        defer _ = std.c.close(outgoing[0]);
        defer _ = std.c.close(outgoing[1]);
        try writeAll(std.testing.io, incoming[1], case[0]);
        _ = std.c.close(incoming[1]);
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(std.heap.page_allocator);
        try std.testing.expectError(case[1], initializeSession(invocation.ctx(&.{}, null), incoming[0], outgoing[1], &buffer));
        var replies: std.ArrayList(u8) = .empty;
        const a = invocation.arena.allocator();
        const init = try broker.validEnvelope(a, (try broker.readLine(a, outgoing[0], &replies)).?);
        try std.testing.expectEqualStrings("initialize", get(init, "method").?.string);
        try std.testing.expectEqual(@as(usize, 0), replies.items.len);
        var ready = [_]PollFd{.{ .fd = outgoing[0], .events = poll_in, .revents = 0 }};
        try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&ready, 1, 0));
    }
}

test "initializeSession interrupts a stalled handshake read after SIGINT" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var incoming: [2]c_int = undefined;
    var outgoing: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&incoming));
    defer {
        if (incoming[0] >= 0) _ = std.c.close(incoming[0]);
        if (incoming[1] >= 0) _ = std.c.close(incoming[1]);
    }
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&outgoing));
    defer {
        if (outgoing[0] >= 0) _ = std.c.close(outgoing[0]);
        if (outgoing[1] >= 0) _ = std.c.close(outgoing[1]);
    }

    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        _ = std.c.close(incoming[1]);
        _ = std.c.close(outgoing[0]);
        // Bound the child even if signal handling or I/O regresses.
        _ = std.c.alarm(5);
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
        _ = std.c.kill(pid, .KILL);
        var cleanup_status: c_int = 0;
        while (std.c.waitpid(pid, &cleanup_status, 0) < 0 and std.c.errno(@as(c_int, -1)) == .INTR) {}
    };
    // Keep the upstream writer open until after wait: EOF would complete the
    // read instead of leaving initializeSession stalled until SIGINT.
    _ = std.c.close(outgoing[1]);
    outgoing[1] = -1;
    var ready = [_]PollFd{.{ .fd = outgoing[0], .events = poll_in, .revents = 0 }};
    const polled = std.c.poll(&ready, 1, 2000);
    try std.testing.expect(polled > 0);
    try std.testing.expect((ready[0].revents & poll_in) != 0);
    var request_buffer: std.ArrayList(u8) = .empty;
    defer request_buffer.deinit(invocation.arena.allocator());
    // Seeing initialize on the pipe proves the child installed Signals and
    // entered the handshake before the interrupt is delivered.
    const request = (try broker.readLine(invocation.arena.allocator(), outgoing[0], &request_buffer)) orelse return error.MissingInitializeRequest;
    try std.testing.expect(std.mem.indexOf(u8, request, "\"method\":\"initialize\"") != null);
    std.Io.sleep(std.testing.io, .fromMilliseconds(150), .awake) catch {};
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(pid, .INT));

    var status: c_int = 0;
    // The child's alarm is a final bound; poll here as well to avoid a test
    // waiting forever if process behavior changes unexpectedly.
    for (0..200) |_| {
        const result = std.c.waitpid(pid, &status, wait_nohang);
        if (result == pid) {
            reaped = true;
            break;
        }
        if (result < 0 and std.c.errno(@as(c_int, -1)) != .INTR) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    if (!reaped) {
        _ = std.c.kill(pid, .KILL);
        while (std.c.waitpid(pid, &status, 0) < 0 and std.c.errno(@as(c_int, -1)) == .INTR) {}
        reaped = true;
        return error.InitializeInterruptTimedOut;
    }
    try std.testing.expect(std.c.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(c_int, 0), std.c.W.EXITSTATUS(@bitCast(status)));
}

test "initializeSession reads a fragmented initialize response larger than 4096 bytes" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var incoming: [2]c_int = undefined;
    var outgoing: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&incoming));
    defer {
        if (incoming[0] >= 0) _ = std.c.close(incoming[0]);
        if (incoming[1] >= 0) _ = std.c.close(incoming[1]);
    }
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&outgoing));
    defer {
        if (outgoing[0] >= 0) _ = std.c.close(outgoing[0]);
        if (outgoing[1] >= 0) _ = std.c.close(outgoing[1]);
    }

    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        _ = std.c.close(incoming[0]);
        _ = std.c.close(outgoing[0]);
        _ = std.c.alarm(5);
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
        _ = std.c.close(incoming[1]);
        std.process.exit(0);
    }

    var reaped = false;
    defer if (!reaped) {
        _ = std.c.kill(pid, .KILL);
        var cleanup_status: c_int = 0;
        while (std.c.waitpid(pid, &cleanup_status, 0) < 0 and std.c.errno(@as(c_int, -1)) == .INTR) {}
    };
    _ = std.c.close(incoming[1]);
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
        const waited = std.c.waitpid(pid, &status, wait_nohang);
        if (waited == pid) {
            reaped = true;
            break;
        }
        if (waited < 0 and std.c.errno(@as(c_int, -1)) != .INTR) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    if (!reaped) {
        _ = std.c.kill(pid, .KILL);
        while (std.c.waitpid(pid, &status, 0) < 0 and std.c.errno(@as(c_int, -1)) == .INTR) {}
        reaped = true;
        return error.FragmentedWriterTimedOut;
    }
    try std.testing.expect(std.c.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(c_int, 0), std.c.W.EXITSTATUS(@bitCast(status)));
}

test "client admission reuses released slots and closes excess descriptors" {
    var clients: [1]Client = @splat(.{});
    defer for (&clients) |*client| releaseClient(client);
    var first: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &first));
    defer _ = std.c.close(first[1]);
    try adoptClient(&clients, first[0]);
    try std.testing.expectEqual(first[0], clients[0].fd);
    try std.testing.expect((std.c.fcntl(first[0], std.c.F.GETFD) & @as(c_int, std.c.FD_CLOEXEC)) != 0);
    try std.testing.expect((std.c.fcntl(first[0], std.c.F.GETFL) & o_nonblock) != 0);

    var excess: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &excess));
    defer _ = std.c.close(excess[1]);
    try std.testing.expectError(error.TooManyClients, adoptClient(&clients, excess[0]));
    try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(excess[0], std.c.F.GETFD));
    try std.testing.expectEqual(first[0], clients[0].fd);

    releaseClient(&clients[0]);
    var replacement: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &replacement));
    defer _ = std.c.close(replacement[1]);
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
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer _ = std.c.close(pair[1]);
    try configureClient(pair[0]);
    try std.testing.expect((std.c.fcntl(pair[0], std.c.F.GETFD) & @as(c_int, std.c.FD_CLOEXEC)) != 0);
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var client: Client = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .fd = pair[0] };
    defer releaseClient(&client);
    var upstream: std.ArrayList(u8) = .empty;
    defer upstream.deinit(std.heap.page_allocator);
    var next_id: i64 = 1;
    try std.testing.expect(try readClient(invocation.ctx(&.{}, null), &client, &next_id, &upstream, .null) == .active);
    _ = std.c.close(pair[0]);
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
        var ready = PollFd{ .fd = fd, .events = poll_in, .revents = 0 };
        const ms: c_int = @intCast(@max(1, @divTrunc(remaining, std.time.ns_per_ms)));
        const n = std.c.poll(@ptrCast(&ready), 1, ms);
        if (n < 0 and std.c.errno(@as(c_int, -1)) == .INTR) continue;
        if (n <= 0) return error.BrokerTestTimeout;
        const got = std.c.read(fd, storage[used..].ptr, 1);
        if (got < 0 and std.c.errno(@as(c_int, -1)) == .INTR) continue;
        if (got != 1) return error.BrokerTestEof;
        if (storage[used] == '\n') return storage[0..used];
        used += 1;
    }
    return error.BrokerTestRecordTooLarge;
}

test "shared stdio loop retains pending calls and isolates disconnects and terminal read faults" {
    inline for (.{ false, true }) |read_fault| {
        var upstream: [2]c_int = undefined;
        var first: [2]c_int = undefined;
        var second: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &upstream));
        defer for (upstream) |fd| {
            if (fd >= 0) _ = std.c.close(fd);
        };
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &first));
        defer for (first) |fd| {
            if (fd >= 0) _ = std.c.close(fd);
        };
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &second));
        defer for (second) |fd| {
            if (fd >= 0) _ = std.c.close(fd);
        };
        const pid = std.c.fork();
        try std.testing.expect(pid >= 0);
        if (pid == 0) {
            _ = std.c.alarm(5);
            process.afterForkChild();
            const signals = process.Signals.init();
            _ = std.c.close(upstream[0]);
            _ = std.c.close(first[0]);
            _ = std.c.close(second[0]);
            var invocation = @import("../../command_input_test.zig").Invocation.init() catch std.c._exit(90);
            var clients: [client_limit]Client = @splat(.{});
            if (read_fault) {
                _ = std.c.close(first[1]);
                // Deterministic local read failure: poll-ready but not readable.
                var broken: [2]c_int = undefined;
                if (std.c.pipe(&broken) != 0) std.c._exit(95);
                _ = std.c.close(broken[0]);
                adoptClient(&clients, broken[1]) catch std.c._exit(91);
                clients[0].pending = .{ .wrapped_id = 99, .original_id = .{ .integer = 7 } };
            } else {
                adoptClient(&clients, first[1]) catch std.c._exit(91);
            }
            adoptClient(&clients, second[1]) catch std.c._exit(92);
            setNonblocking(upstream[1]) catch std.c._exit(93);
            var buffer: std.ArrayList(u8) = .empty;
            buffer.appendSlice(std.heap.page_allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"queued\",\"method\":\"ping\"}\n") catch std.c._exit(96);
            const code = sessionLoop(invocation.ctx(&.{}, null), -1, upstream[1], upstream[1], .{ .object = .empty }, &buffer, &clients) catch 94;
            for (&clients) |*c| releaseClient(c);
            signals.deinit();
            std.c._exit(code);
        }
        var reaped = false;
        defer if (!reaped) {
            _ = std.c.kill(pid, .KILL);
            var status: c_int = 0;
            while (std.c.waitpid(pid, &status, 0) < 0 and std.c.errno(@as(c_int, -1)) == .INTR) {}
        };
        _ = std.c.close(upstream[1]);
        upstream[1] = -1;
        _ = std.c.close(first[1]);
        first[1] = -1;
        _ = std.c.close(second[1]);
        second[1] = -1;
        var storage: [2048]u8 = undefined;
        // No caller traffic yet: read-ahead from initialization must itself
        // make the production owner runnable.
        const queued_ping = try testRecord(upstream[0], &storage);
        if (!read_fault) {
            try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"queued\",\"result\":{}}", queued_ping);
        } else {
            // The deliberately faulted client is also ready at startup; its
            // cancellation can precede the buffered ping on the control queue.
            try std.testing.expect(std.mem.indexOf(u8, queued_ping, "notifications/cancelled") != null);
            try std.testing.expect(std.mem.indexOf(u8, queued_ping, "\"requestId\":99") != null);
            const ping = try testRecord(upstream[0], &storage);
            try std.testing.expect(std.mem.indexOf(u8, ping, "\"id\":\"queued\"") != null);
        }
        if (!read_fault) {
            // Both frames arrive in one read; the local ping must not abandon id 7.
            try writeAll(std.testing.io, first[0], "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"ping\"}\n");
            const routed = try testRecord(upstream[0], &storage);
            try std.testing.expect(std.mem.indexOf(u8, routed, "\"id\":1") != null);
            const rejected = try testRecord(first[0], &storage);
            try std.testing.expect(std.mem.indexOf(u8, rejected, "\"id\":8,\"error\"") != null);
            try std.testing.expectEqual(@as(c_int, 0), std.c.shutdown(first[0], std.c.SHUT.WR));
            var ready = PollFd{ .fd = upstream[0], .events = poll_in, .revents = 0 };
            try std.testing.expectEqual(@as(c_int, 0), std.c.poll(@ptrCast(&ready), 1, 50));
            _ = std.c.close(first[0]);
            first[0] = -1;
        }
        if (!read_fault) {
            const cancel = try testRecord(upstream[0], &storage);
            try std.testing.expect(std.mem.indexOf(u8, cancel, "notifications/cancelled") != null);
            try std.testing.expect(std.mem.indexOf(u8, cancel, "\"requestId\":1") != null);
        }
        // A late reply must be discarded, not delivered to the other caller.
        try writeAll(std.testing.io, upstream[0], if (read_fault) "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"late\":true}}\n" else "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"late\":true}}\n");
        try writeAll(std.testing.io, second[0], if (read_fault) "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"tools/call\"}\n" else "{\"jsonrpc\":\"2.0\",\"id\":\"caller-70\",\"method\":\"tools/call\"}\n");
        const other = try testRecord(upstream[0], &storage);
        try std.testing.expect(std.mem.indexOf(u8, other, if (read_fault) "\"id\":1" else "\"id\":2") != null); // also rejects duplicate cancel
        try writeAll(std.testing.io, upstream[0], if (read_fault) "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"alive\":true}}\n" else "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"alive\":true}}\n");
        const reply = try testRecord(second[0], &storage);
        try std.testing.expectEqualStrings(if (read_fault) "{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{\"alive\":true}}" else "{\"jsonrpc\":\"2.0\",\"id\":\"caller-70\",\"result\":{\"alive\":true}}", reply);
        try std.testing.expectEqual(@as(c_int, 0), std.c.kill(pid, .INT));
        var status: c_int = 0;
        // The alarm bounds even this final wait; failure cleanup always reaps.
        try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
        reaped = true;
        try std.testing.expect(std.c.W.IFEXITED(@bitCast(status)));
        try std.testing.expectEqual(@as(u32, 0), std.c.W.EXITSTATUS(@bitCast(status)));
    }
}

test "client framing owns routed IDs across compaction and trailing EOF notifications" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var pair: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer _ = std.c.close(pair[1]);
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
    try std.testing.expectEqual(@as(c_int, 0), std.c.shutdown(pair[1], std.c.SHUT.WR));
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
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer _ = std.c.close(pair[1]);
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
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer _ = std.c.close(pair[1]);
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
    try std.testing.expectEqual(@as(c_int, 0), std.c.shutdown(pair[1], std.c.SHUT.WR));
    try std.testing.expect(try readClient(ctx, &client, &next_id, &upstream, .null) == .eof);
    client.finishInput();
    try std.testing.expect(client.fd >= 0);
    try std.testing.expectEqualStrings("final", client.pending.?.original_id.string);
    try std.testing.expectEqual(@as(usize, 0), client.input.items.len);
    try client.finishResponse("{\"jsonrpc\":\"2.0\",\"id\":\"final\",\"result\":{}}");
    try writeAll(std.testing.io, client.fd, client.output.items);
    var bytes: [128]u8 = undefined;
    const n = std.c.read(pair[1], &bytes, bytes.len);
    try std.testing.expect(n > 0);
    try std.testing.expectEqualStrings(client.output.items, bytes[0..@intCast(n)]);
}
