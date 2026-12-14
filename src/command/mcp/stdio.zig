//! Persistent newline-delimited MCP stdio upstream and multiplexed Unix clients.
const std = @import("std");
const api = @import("../../api.zig");
const broker = @import("broker.zig");
const service = @import("../service.zig");
const process = @import("../service/process.zig");

const PollFd = std.posix.pollfd;
const poll_in: i16 = std.c.POLL.IN;
const poll_out: i16 = std.c.POLL.OUT;
const poll_err: i16 = std.c.POLL.ERR;
const poll_hup: i16 = std.c.POLL.HUP;
fn probeDisconnected(fd: c_int) bool {
    var empty: u8 = 0;
    if (std.c.send(fd, @ptrCast(&empty), 0, 0) == 0) return false;
    const code = std.c.errno(@as(c_int, -1));
    return code == .PIPE or code == .CONNRESET;
}
const o_nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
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
    pending: bool = false,
    original_id: ?std.json.Value = null,
    wrapped_id: i64 = 0,
    eof: bool = false,
    close_after_output: bool = false,

    fn allocator(self: *Client) std.mem.Allocator {
        return if (self.arena) |*a| a.allocator() else std.heap.page_allocator;
    }

    fn finishResponse(self: *Client, bytes: []const u8) !void {
        try queueJson(self.allocator(), self, bytes);
        self.pending = false;
        self.close_after_output = true;
    }

    fn finishInput(self: *Client) void {
        self.eof = true;
        if (!self.pending and self.output.items.len == self.output_offset) {
            _ = std.c.close(self.fd);
            releaseClient(self);
        }
    }
};

const writeAll = broker.writeFd;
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
fn response(a: std.mem.Allocator, id: std.json.Value, result: std.json.Value) ![]const u8 {
    var m: std.json.ObjectMap = .empty;
    try m.put(a, "jsonrpc", .{ .string = "2.0" });
    try m.put(a, "id", id);
    try m.put(a, "result", result);
    return json(a, .{ .object = m });
}
fn rpcError(a: std.mem.Allocator, id: std.json.Value, code: i64, message: []const u8) ![]const u8 {
    var e: std.json.ObjectMap = .empty;
    try e.put(a, "code", .{ .integer = code });
    try e.put(a, "message", .{ .string = message });
    var m: std.json.ObjectMap = .empty;
    try m.put(a, "jsonrpc", .{ .string = "2.0" });
    try m.put(a, "id", id);
    try m.put(a, "error", .{ .object = e });
    return json(a, .{ .object = m });
}
fn queueBytes(a: std.mem.Allocator, queue: *std.ArrayList(u8), bytes: []const u8) !void {
    try queue.appendSlice(a, bytes);
    try queue.append(a, '\n');
}
fn queueJson(a: std.mem.Allocator, client: *Client, bytes: []const u8) !void {
    try queueBytes(a, &client.output, bytes);
}
fn sendJson(io: std.Io, fd: c_int, bytes: []const u8) !void {
    try writeAll(io, fd, bytes);
    try writeAll(io, fd, "\n");
}
fn drainLines(a: std.mem.Allocator, fd: c_int, buffer: *std.ArrayList(u8), callback: anytype, state: anytype) !void {
    var temp: [8192]u8 = undefined;
    const n = std.c.read(fd, &temp, temp.len);
    if (n < 0) return error.ReadFailed;
    if (n == 0) {
        // Detach the final record before invoking a callback that may free buffer.
        const line = try a.dupe(u8, std.mem.trimEnd(u8, buffer.items, "\r"));
        buffer.clearRetainingCapacity();
        if (line.len != 0) try callback(line, state);
        return error.PeerEof;
    }
    try buffer.appendSlice(a, temp[0..@intCast(n)]);
    while (std.mem.indexOfScalar(u8, buffer.items, '\n')) |at| {
        const line = try a.dupe(u8, std.mem.trimEnd(u8, buffer.items[0..at], "\r"));
        const remaining = buffer.items.len - at - 1;
        std.mem.copyForwards(u8, buffer.items[0..remaining], buffer.items[at + 1 ..]);
        buffer.items.len = remaining;
        if (line.len != 0) try callback(line, state);
    }
}

fn percentPath(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const hex = "0123456789ABCDEF";
    for (path) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "/-._~:", ch) != null) {
            try out.append(a, ch);
        } else {
            try out.append(a, '%');
            try out.append(a, hex[ch >> 4]);
            try out.append(a, hex[ch & 15]);
        }
    }
    return out.items;
}
fn rootsResult(ctx: api.Ctx) !std.json.Value {
    var roots: std.json.Array = .init(ctx.arena);
    const values = [_]?[]const u8{ ctx.env.get("M8_MOB_DIR"), ctx.env.get("TMPDIR") };
    const names = [_][]const u8{ "m8-mob", "temporary" };
    for (values, names) |maybe_path, name| {
        const path = maybe_path orelse continue;
        if (!std.fs.path.isAbsolute(path)) continue;
        const uri = try std.fmt.allocPrint(ctx.arena, "file://{s}", .{try percentPath(ctx.arena, path)});
        var item: std.json.ObjectMap = .empty;
        try item.put(ctx.arena, "name", .{ .string = name });
        try item.put(ctx.arena, "uri", .{ .string = uri });
        try roots.append(.{ .object = item });
    }
    var result: std.json.ObjectMap = .empty;
    try result.put(ctx.arena, "roots", .{ .array = roots });
    return .{ .object = result };
}

fn frameInit(ctx: api.Ctx, upstream_stdout: c_int, upstream_stdin: c_int, buffer: *std.ArrayList(u8)) !std.json.Value {
    while (true) {
        if (std.mem.indexOfScalar(u8, buffer.items, '\n')) |at| {
            // Parse into owned values before shifting potentially coalesced frames.
            const line = try ctx.arena.dupe(u8, std.mem.trimEnd(u8, buffer.items[0..at], "\r"));
            const msg = if (line.len == 0) null else try broker.validEnvelope(ctx.arena, line);
            const remaining = buffer.items.len - at - 1;
            std.mem.copyForwards(u8, buffer.items[0..remaining], buffer.items[at + 1 ..]);
            buffer.items.len = remaining;
            if (msg == null) continue;
            const id = get(msg.?, "id");
            if (id == null) continue; // Upstream notification.
            const method = get(msg.?, "method");
            if (method) |m| {
                if (m == .string) {
                    const sid = try json(ctx.arena, id.?);
                    if (std.mem.eql(u8, m.string, "ping")) {
                        try sendJson(ctx.io, upstream_stdin, try std.fmt.allocPrint(ctx.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{sid}));
                    } else if (std.mem.eql(u8, m.string, "roots/list")) {
                        try sendJson(ctx.io, upstream_stdin, try std.fmt.allocPrint(ctx.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ sid, try json(ctx.arena, try rootsResult(ctx)) }));
                    } else {
                        try sendJson(ctx.io, upstream_stdin, try std.fmt.allocPrint(ctx.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"method not supported\"}}}}", .{sid}));
                    }
                    continue;
                }
            }
            return msg.?;
        }
        var chunk: [4096]u8 = undefined;
        const n = std.c.read(upstream_stdout, &chunk, chunk.len);
        if (n <= 0) return error.UpstreamClosedDuringInitialize;
        try buffer.appendSlice(std.heap.page_allocator, chunk[0..@intCast(n)]);
    }
}

// The handshake completes before ordinary caller traffic enters the session.
fn initializeSession(ctx: api.Ctx, upstream_stdout: c_int, upstream_stdin: c_int, buffer: *std.ArrayList(u8)) !std.json.Value {
    const init = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"roots\":{\"listChanged\":false}},\"clientInfo\":{\"name\":\"m8\",\"version\":\"1\"}}}";
    try writeAll(ctx.io, upstream_stdin, init);
    try writeAll(ctx.io, upstream_stdin, "\n");
    const initialized = try frameInit(ctx, upstream_stdout, upstream_stdin, buffer);
    const version = get(initialized, "jsonrpc") orelse return error.InvalidInitializeResponse;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return error.InvalidInitializeResponse;
    const init_id = get(initialized, "id") orelse return error.InvalidInitializeResponse;
    if (init_id != .integer or init_id.integer != 0 or get(initialized, "error") != null or get(initialized, "result") == null) return error.InitializeFailed;
    const init_result = get(initialized, "result").?;
    const negotiated = get(init_result, "protocolVersion") orelse return error.InvalidInitializeResponse;
    if (negotiated != .string or !std.mem.eql(u8, negotiated.string, "2025-03-26")) return error.UnsupportedProtocolVersion;
    try writeAll(ctx.io, upstream_stdin, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");
    return init_result;
}

fn releaseClient(client: *Client) void {
    if (client.arena) |*arena| arena.deinit();
    client.* = .{};
}
fn failPending(ctx: api.Ctx, clients: []Client, upstream_fd: c_int, message: []const u8) !void {
    _ = upstream_fd;
    for (clients) |*client| {
        if (client.fd < 0) continue;
        if (client.pending) sendJson(ctx.io, client.fd, try rpcError(ctx.arena, client.original_id.?, -32000, message)) catch {};
        _ = std.c.close(client.fd);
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
    const endpoint_input = ctx.stdin orelse return error.MissingSocketEndpoint;
    const endpoint_bytes = try endpoint_input.allocRemaining(ctx.arena, .limited(109));
    const endpoint_path = std.mem.trimEnd(u8, endpoint_bytes, "\r\n");
    if (endpoint_path.len == 0 or std.mem.indexOfAny(u8, endpoint_path, "\r\n") != null) return error.InvalidSocketEndpoint;
    var owned_listener = try service.listenRestricted(ctx.io, ctx.arena, endpoint_path);
    defer owned_listener.deinit(ctx.io);
    const listener = owned_listener.server.socket.handle;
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
    var upstream_pending: std.ArrayList(u8) = .empty;
    defer upstream_pending.deinit(std.heap.page_allocator);

    var clients: std.ArrayList(Client) = .empty;
    defer {
        for (clients.items) |*c| releaseClient(c);
        clients.deinit(std.heap.page_allocator);
    }
    var poll_fds: std.ArrayList(PollFd) = .empty;
    defer poll_fds.deinit(std.heap.page_allocator);
    var next_id: i64 = 1;
    while (true) {
        try poll_fds.resize(std.heap.page_allocator, clients.items.len + 3);
        const fds = poll_fds.items;
        fds[0] = .{ .fd = listener, .events = poll_in, .revents = 0 };
        fds[1] = .{ .fd = out_fd, .events = poll_in, .revents = 0 };
        fds[2] = .{ .fd = in_fd, .events = if (upstream_pending.items.len > 0) poll_out else 0, .revents = 0 };
        const polled_client_count = clients.items.len;
        for (clients.items, 0..) |client, i| fds[i + 3] = .{ .fd = if (client.eof and client.output.items.len == client.output_offset) -1 else client.fd, .events = (if (client.fd >= 0 and !client.eof) poll_in else 0) | (if (client.fd >= 0 and (client.output.items.len > client.output_offset or client.close_after_output)) poll_out else 0), .revents = 0 };
        const polled = std.c.poll(fds.ptr, @intCast(fds.len), 250);
        if (process.isInterrupted()) {
            try failPending(ctx, clients.items, in_fd, "service is shutting down");
            return 0;
        }
        if (polled < 0) return error.PollFailed;
        // POLLHUP cannot distinguish a write-half close from a full disconnect.
        // A zero-length send is side-effect free and exposes only a broken peer.
        for (clients.items) |*client| {
            if (client.fd < 0 or !client.eof or !client.pending) continue;
            if (!probeDisconnected(client.fd)) continue;
            const cancel = try std.fmt.allocPrint(client.allocator(), "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d},\"reason\":\"caller disconnected\"}}}}", .{client.wrapped_id});
            try queueBytes(std.heap.page_allocator, &upstream_pending, cancel);
            _ = std.c.close(client.fd);
            releaseClient(client);
        }
        if ((fds[0].revents & poll_in) != 0) {
            // Keep this readiness-driven accept until interruption is wired to
            // Io cancellation: Threaded's blocking Server.accept retries EINTR
            // without observing process.isInterrupted().
            const fd = std.c.accept(listener, null, null);
            if (fd >= 0) {
                setNonblocking(fd) catch {
                    _ = std.c.close(fd);
                    continue;
                };
                var inserted = false;
                for (clients.items) |*client| if (client.fd < 0) {
                    client.* = .{ .fd = fd, .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
                    inserted = true;
                    break;
                };
                if (!inserted) {
                    try clients.append(std.heap.page_allocator, .{ .fd = fd, .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) });
                    inserted = true;
                }
                if (!inserted) _ = std.c.close(fd);
            }
        }
        if ((fds[1].revents & (poll_in | poll_hup | poll_err)) != 0) {
            var chunk: [8192]u8 = undefined;
            const n = std.c.read(out_fd, &chunk, chunk.len);
            if (n <= 0) {
                try failPending(ctx, clients.items, in_fd, "upstream process exited");
                try ctx.err.writeAll("mcp stdio: upstream process exited\n");
                return 1;
            }
            try upstream_buffer.appendSlice(std.heap.page_allocator, chunk[0..@intCast(n)]);
        }
        if ((fds[2].revents & (poll_hup | poll_err)) != 0) {
            try failPending(ctx, clients.items, in_fd, "upstream input closed");
            return 1;
        }
        if ((fds[2].revents & poll_out) != 0 and upstream_pending.items.len > 0) {
            const n = std.c.write(in_fd, upstream_pending.items.ptr, upstream_pending.items.len);
            if (n > 0) {
                const used: usize = @intCast(n);
                std.mem.copyForwards(u8, upstream_pending.items[0 .. upstream_pending.items.len - used], upstream_pending.items[used..]);
                upstream_pending.items.len -= used;
            } else if (n < 0 and std.c.errno(@as(c_int, -1)) != .AGAIN and std.c.errno(@as(c_int, -1)) != .INTR) {
                try failPending(ctx, clients.items, in_fd, "upstream input failed");
                return 1;
            }
        }
        for (clients.items[0..polled_client_count], 0..) |*client, i| {
            if (client.fd < 0) continue;
            if ((fds[i + 3].revents & poll_out) != 0 and client.output_offset < client.output.items.len) {
                const n = std.c.write(client.fd, client.output.items.ptr + client.output_offset, client.output.items.len - client.output_offset);
                if (n > 0) {
                    client.output_offset += @intCast(n);
                } else if (n < 0 and std.c.errno(@as(c_int, -1)) != .AGAIN) {
                    if (client.pending) try ctx.err.writeAll("mcp stdio: client disconnected before response delivery\n");
                    _ = std.c.close(client.fd);
                    releaseClient(client);
                    continue;
                }
                if (client.output_offset == client.output.items.len) {
                    client.output.clearRetainingCapacity();
                    client.output_offset = 0;
                    if (client.close_after_output) {
                        _ = std.c.close(client.fd);
                        releaseClient(client);
                        continue;
                    }
                }
            }
            if ((fds[i + 3].revents & (poll_in | poll_hup | poll_err)) == 0) continue;
            const slot = i;
            var release_after_drain = false;
            drainLines(client.allocator(), client.fd, &client.input, struct {
                fn handle(line: []const u8, state: anytype) !void {
                    const tuple = state;
                    const release_flag: *bool = tuple.release_flag;
                    if (release_flag.*) return;
                    const c: *Client = tuple.client;
                    const id_ptr: *i64 = tuple.next_id;
                    var ctxv: api.Ctx = tuple.ctx;
                    ctxv.arena = c.allocator();
                    const upstream_queue: *std.ArrayList(u8) = tuple.upstream_queue;
                    const envelope = broker.validEnvelope(ctxv.arena, line) catch {
                        try queueJson(c.allocator(), c, try rpcError(ctxv.arena, .null, -32700, "Parse error"));
                        c.close_after_output = true;
                        return;
                    };
                    const method = get(envelope, "method") orelse {
                        const id = get(envelope, "id") orelse .null;
                        try queueJson(c.allocator(), c, try rpcError(ctxv.arena, id, -32600, "Invalid Request"));
                        c.close_after_output = true;
                        return;
                    };
                    if (method != .string) {
                        const id = get(envelope, "id") orelse .null;
                        try queueJson(c.allocator(), c, try rpcError(ctxv.arena, id, -32600, "Invalid Request"));
                        c.close_after_output = true;
                        return;
                    }
                    const req_id = get(envelope, "id");
                    if (std.mem.eql(u8, method.string, "notifications/cancelled")) {
                        const cancelled = if (get(envelope, "params")) |p| get(p, "requestId") else null;
                        if (c.pending and cancelled != null and equal(ctxv.arena, cancelled.?, c.original_id.?)) {
                            const cancel = try std.fmt.allocPrint(ctxv.arena, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d}}}}}\n", .{c.wrapped_id});
                            try queueBytes(std.heap.page_allocator, upstream_queue, cancel);
                            release_flag.* = true;
                        }
                        return;
                    }
                    if (req_id == null) {
                        // Only client notifications with defined session effect
                        // are forwarded; notifications never receive a reply.
                        if (std.mem.eql(u8, method.string, "notifications/initialized")) return;
                        return;
                    }
                    if (std.mem.eql(u8, method.string, "initialize")) {
                        try queueJson(c.allocator(), c, try response(ctxv.arena, req_id.?, tuple.init_result));
                        c.close_after_output = true;
                        return;
                    }
                    if (std.mem.eql(u8, method.string, "ping")) {
                        try queueJson(c.allocator(), c, try response(ctxv.arena, req_id.?, .{ .object = .empty }));
                        c.close_after_output = true;
                        return;
                    }
                    if (std.mem.eql(u8, method.string, "roots/list")) {
                        try queueJson(c.allocator(), c, try response(ctxv.arena, req_id.?, try rootsResult(ctxv)));
                        c.close_after_output = true;
                        return;
                    }
                    if (c.pending) {
                        try queueJson(c.allocator(), c, try rpcError(ctxv.arena, req_id.?, -32600, "one request per local connection"));
                        return;
                    }
                    c.pending = true;
                    const serialized_id = try json(ctxv.arena, req_id.?);
                    c.original_id = try std.json.parseFromSliceLeaky(std.json.Value, c.allocator(), serialized_id, .{});
                    c.wrapped_id = id_ptr.*;
                    id_ptr.* +%= 1;
                    var rewritten = envelope.object;
                    try rewritten.put(ctxv.arena, "id", .{ .integer = c.wrapped_id });
                    const bytes = try json(ctxv.arena, .{ .object = rewritten });
                    try queueBytes(std.heap.page_allocator, upstream_queue, bytes);
                }
            }.handle, .{ .client = client, .next_id = &next_id, .ctx = ctx, .upstream_queue = &upstream_pending, .slot = slot, .init_result = init_result, .release_flag = &release_after_drain }) catch |err| switch (err) {
                error.PeerEof => {
                    // Write-half EOF is normal completion; retain a pending
                    // request until its response can be delivered.
                    client.finishInput();
                },
                else => return err,
            };
            if (release_after_drain and client.fd >= 0) {
                _ = std.c.close(client.fd);
                releaseClient(client);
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
                    try failPending(ctx, clients.items, in_fd, "upstream sent invalid JSON-RPC");
                    try ctx.err.writeAll("mcp stdio: upstream sent invalid JSON-RPC\n");
                    return 1;
                };
                var message_ctx = ctx;
                message_ctx.arena = line_arena.allocator();
                if (get(msg, "method")) |method| {
                    if (method == .string and get(msg, "id") != null) {
                        const sid = get(msg, "id").?;
                        if (std.mem.eql(u8, method.string, "ping")) {
                            try queueBytes(std.heap.page_allocator, &upstream_pending, try std.fmt.allocPrint(line_arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}\n", .{try json(line_arena.allocator(), sid)}));
                        } else if (std.mem.eql(u8, method.string, "roots/list")) {
                            try queueBytes(std.heap.page_allocator, &upstream_pending, try std.fmt.allocPrint(line_arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}\n", .{ try json(line_arena.allocator(), sid), try json(line_arena.allocator(), try rootsResult(message_ctx)) }));
                        } else {
                            try queueBytes(std.heap.page_allocator, &upstream_pending, try std.fmt.allocPrint(line_arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"method not supported\"}}}}\n", .{try json(line_arena.allocator(), sid)}));
                        }
                    }
                } else if (get(msg, "id")) |sid| {
                    if (sid == .integer) for (clients.items) |*client| {
                        if (client.fd < 0 or !client.pending or client.wrapped_id != sid.integer) continue;
                        var restored = msg.object;
                        try restored.put(line_arena.allocator(), "id", client.original_id.?);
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
    }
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

test "drainLines detaches and removes records before callbacks mutate the buffer" {
    var pair: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer _ = std.c.close(pair[0]);
    defer _ = std.c.close(pair[1]);
    try writeAll(std.testing.io, pair[0], "first\nsecond\n");
    var line_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer line_arena.deinit();
    var buffer: std.ArrayList(u8) = .empty;
    const State = struct { seen: usize = 0 };
    var state = State{};
    try drainLines(line_arena.allocator(), pair[1], &buffer, struct {
        fn handle(line: []const u8, st: *State) !void {
            st.seen += 1;
            try std.testing.expect(std.mem.eql(u8, line, if (st.seen == 1) "first" else "second"));
        }
    }.handle, &state);
    try std.testing.expectEqual(@as(usize, 2), state.seen);
    try std.testing.expectEqual(@as(usize, 0), buffer.items.len);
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
    const probe = service.bindRestricted(std.testing.io, endpoint) catch |err| {
        if (err == error.SocketsUnavailable) return error.SkipZigTest;
        return err;
    };
    _ = std.c.close(probe);
    _ = std.c.unlink(try invocation.arena.allocator().dupeSentinel(u8, endpoint, 0));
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
    var client: Client = .{ .fd = pair[1], .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .pending = true };
    defer {
        if (client.fd >= 0) _ = std.c.close(client.fd);
        releaseClient(&client);
    }
    client.finishInput();
    try client.finishResponse("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}");
    try std.testing.expect(client.fd >= 0);
    try std.testing.expect(!client.pending);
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
    try writeAll(std.testing.io,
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
