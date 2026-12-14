//! Concurrent process-per-request driver for Streamable HTTP MCP.
const std = @import("std");
const api = @import("../../api.zig");

extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn close(c_int) c_int;
extern "c" fn pipe(*[2]c_int) c_int;
extern "c" fn fork() c_int;
extern "c" fn setpgid(c_int, c_int) c_int;
extern "c" fn kill(c_int, c_int) c_int;
extern "c" fn waitpid(c_int, *c_int, c_int) c_int;
extern "c" fn poll([*]PollFd, c_uint, c_int) c_int;
extern "c" fn signal(c_int, ?*const fn (c_int) callconv(.c) void) ?*const fn (c_int) callconv(.c) void;
const PollFd = extern struct { fd: c_int, events: i16, revents: i16 };
const poll_in: i16 = 1;
const poll_hup: i16 = 16;
const poll_err: i16 = 8;
const sigint: c_int = 2;
const sigkill: c_int = 9;
const sigterm: c_int = 15;
const wnohang: c_int = 1;
var interrupted = std.atomic.Value(bool).init(false);
fn onInterrupt(_: c_int) callconv(.c) void { interrupted.store(true, .release); }
fn wasInterrupted() bool { return interrupted.load(.acquire); }

const Job = struct {
    arena: std.heap.ArenaAllocator,
    pid: c_int,
    fd: c_int,
    started: i96,
    id_json: ?[]const u8,
    input: std.ArrayList(u8) = .empty,
    final: ?[]const u8 = null,
    expired: bool = false,
    eof: bool = false,
    barrier: bool = false,
};
fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}
fn writeAll(fd: c_int, bytes: []const u8) !void {
    var at: usize = 0;
    while (at < bytes.len) { const n = write(fd, bytes[at..].ptr, bytes.len - at); if (n <= 0) return error.WriteFailed; at += @intCast(n); }
}
fn consumeWorker(a: std.mem.Allocator, buffer: *std.ArrayList(u8), final: *?[]const u8, bytes: []const u8, eof: bool) !void {
    try buffer.appendSlice(a, bytes);
    while (true) {
        const end = std.mem.indexOfScalar(u8, buffer.items, '\n') orelse if (eof and buffer.items.len != 0) buffer.items.len else break;
        const line = std.mem.trimEnd(u8, buffer.items[0..end], "\r");
        var message_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, message_arena.allocator(), line, .{}) catch .null;
        if (get(parsed, "event")) |event| {
            if (event == .string) { try writeAll(1, event.string); try writeAll(1, "\n"); }
        } else if (line.len != 0) final.* = try a.dupe(u8, line);
        if (end == buffer.items.len) { buffer.clearRetainingCapacity(); message_arena.deinit(); break; }
        std.mem.copyForwards(u8, buffer.items[0 .. buffer.items.len - end - 1], buffer.items[end + 1 ..]);
        buffer.items.len -= end + 1;
        message_arena.deinit();
    }
}
fn get(v: std.json.Value, key: []const u8) ?std.json.Value { return if (v == .object) v.object.get(key) else null; }
fn idJson(a: std.mem.Allocator, msg: []const u8) ?[]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, msg, .{}) catch return null;
    if (get(v, "method") == null) return null;
    const id = get(v, "id") orelse return null;
    return std.json.Stringify.valueAlloc(a, id, .{}) catch null;
}
fn isInitialized(a: std.mem.Allocator, msg: []const u8) bool {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, msg, .{}) catch return false;
    const method = get(v, "method") orelse return false;
    return method == .string and std.mem.eql(u8, method.string, "notifications/initialized");
}
fn setMetadata(arena: *std.heap.ArenaAllocator, slot: *?[]const u8, value: []const u8) !void {
    if (slot.*) |old| if (std.mem.eql(u8, old, value)) return;
    arena.deinit();
    arena.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    slot.* = try arena.allocator().dupe(u8, value);
}
fn updateProtocol(a: std.mem.Allocator, protocol_arena: *std.heap.ArenaAllocator, body: []const u8, protocol: *?[]const u8) !bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return false;
    const result = get(parsed, "result") orelse return false;
    const value = get(result, "protocolVersion") orelse return false;
    if (value != .string) return false;
    try setMetadata(protocol_arena, protocol, value.string);
    return true;
}
fn workerMain(ctx: api.Ctx, config: anytype, comptime exchange: anytype, payload: []const u8, session: ?[]const u8, protocol: ?[]const u8, fd: c_int) noreturn {
    _ = close(0);
    _ = close(1);
    _ = setpgid(0, 0);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();
    var child_ctx = ctx;
    child_ctx.arena = a;
    var worker_config = config;
    if (@hasField(@TypeOf(config), "event_fd")) worker_config.event_fd = fd;
    if (exchange(child_ctx, worker_config, payload, session, protocol)) |reply| {
        const Success = struct { body: []const u8, session: ?[]const u8, protocol: ?[]const u8 };
        const wire = std.json.Stringify.valueAlloc(a, Success{ .body = reply.body, .session = reply.session, .protocol = reply.protocol }, .{}) catch "{}";
        writeAll(fd, wire) catch {};
    } else |err| {
        const Failure = struct { @"error": []const u8 };
        const wire = std.json.Stringify.valueAlloc(a, Failure{ .@"error" = @errorName(err) }, .{}) catch "{}";
        writeAll(fd, wire) catch {};
    }
    writeAll(fd, "\n") catch {};
    _ = close(fd);
    arena.deinit();
    std.process.exit(0);
}
fn rpcFailure(a: std.mem.Allocator, id: []const u8, message: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32000,\"message\":\"HTTP request failed: {s}\"}}}}", .{ id, message });
}
fn readLine(a: std.mem.Allocator, buf: *std.ArrayList(u8), eof: *bool) !?[]const u8 {
    while (true) {
        if (std.mem.indexOfScalar(u8, buf.items, '\n')) |i| {
            const result = try a.dupe(u8, std.mem.trimEnd(u8, buf.items[0..i], "\r"));
            std.mem.copyForwards(u8, buf.items[0 .. buf.items.len - i - 1], buf.items[i + 1 ..]); buf.items.len -= i + 1;
            return result;
        }
        if (eof.*) { if (buf.items.len == 0) return null; const result = try a.dupe(u8, buf.items); buf.items.len = 0; return result; }
        var chunk: [4096]u8 = undefined;
        const n = read(0, &chunk, chunk.len);
        if (n == 0) { eof.* = true; continue; }
        if (n < 0) return error.ReadFailed;
        try buf.appendSlice(a, chunk[0..@intCast(n)]);
    }
}

/// `exchange` is the transport's synchronous single-POST function.
pub fn run(ctx: api.Ctx, config: anytype, comptime exchange: anytype) !u8 {
    const old_int = signal(sigint, onInterrupt);
    const old_term = signal(sigterm, onInterrupt);
    defer { _ = signal(sigint, old_int); _ = signal(sigterm, old_term); interrupted.store(false, .release); }
    interrupted.store(false, .release);
    var input_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer input_arena.deinit();
    const a = input_arena.allocator();
    var input: std.ArrayList(u8) = .empty;
    var eof = false;
    const init_line = (try readLine(a, &input, &eof)) orelse return 0;
    var session: ?[]const u8 = null;
    var protocol: ?[]const u8 = null;
    var session_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer session_arena.deinit();
    var protocol_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer protocol_arena.deinit();
    var init_pipe: [2]c_int = undefined;
    if (pipe(&init_pipe) != 0) return error.PipeFailed;
    const init_pid = fork();
    if (init_pid < 0) { _ = close(init_pipe[0]); _ = close(init_pipe[1]); return error.ForkFailed; }
    if (init_pid == 0) { _ = close(init_pipe[0]); workerMain(ctx, config, exchange, init_line, null, null, init_pipe[1]); }
    _ = close(init_pipe[1]);
    _ = setpgid(init_pid, init_pid);
    var init_wire: std.ArrayList(u8) = .empty;
    var init_final: ?[]const u8 = null;
    const init_deadline = nowNs(ctx.io) + @as(i96, config.timeout) * std.time.ns_per_s;
    var init_done = false;
    while (!init_done and !wasInterrupted()) {
        const remaining = init_deadline - nowNs(ctx.io);
        if (remaining <= 0) break;
        const ms: c_int = @intCast(@max(1, @min(50, @divTrunc(remaining, std.time.ns_per_ms))));
        var pfd = PollFd{ .fd = init_pipe[0], .events = poll_in, .revents = 0 };
        _ = poll(@ptrCast(&pfd), 1, ms);
        if (pfd.revents & (poll_in | poll_hup | poll_err) != 0) {
            var chunk: [8192]u8 = undefined;
            const n = read(init_pipe[0], &chunk, chunk.len);
            if (n == 0) { init_done = true; try consumeWorker(a, &init_wire, &init_final, "", true); }
            else if (n > 0) try consumeWorker(a, &init_wire, &init_final, chunk[0..@intCast(n)], false);
        }
    }
    if (!init_done) { _ = kill(-init_pid, sigkill); _ = kill(init_pid, sigkill); }
    _ = close(init_pipe[0]);
    var init_status: c_int = 0;
    _ = waitpid(init_pid, &init_status, 0);
    if (!init_done) return if (wasInterrupted()) error.Interrupted else error.InitTimeout;
    const init_line_result = init_final orelse return error.InvalidInitReply;
    const init_message = try std.json.parseFromSliceLeaky(std.json.Value, a, init_line_result, .{});
    if (get(init_message, "error") != null) return error.InitializationFailed;
    if (get(init_message, "session")) |s| { if (s == .string) try setMetadata(&session_arena, &session, s.string); }
    if (get(init_message, "protocol")) |p| { if (p == .string) try setMetadata(&protocol_arena, &protocol, p.string); }
    const init_body_value = get(init_message, "body") orelse return error.InvalidInitReply;
    if (init_body_value != .string) return error.InvalidInitReply;
    const init_body = init_body_value.string;
    if (!(try updateProtocol(a, &protocol_arena, init_body, &protocol))) return error.InvalidInitReply;
    if (init_body.len != 0) { try writeAll(1, init_body); try writeAll(1, "\n"); }

    var jobs: std.ArrayList(Job) = .empty;
    defer {
        for (jobs.items) |j| { _ = kill(-j.pid, sigkill); _ = kill(j.pid, sigkill); }
        for (jobs.items) |*j| { var status: c_int = 0; _ = waitpid(j.pid, &status, 0); _ = close(j.fd); j.arena.deinit(); }
    }
    var line_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer line_arena.deinit();
    var inbuf: std.ArrayList(u8) = .empty;
    var pfds: std.ArrayList(PollFd) = .empty;
    try inbuf.appendSlice(a, input.items);
    input.clearRetainingCapacity();
    while (!wasInterrupted()) {
        // An initialized notification is a POST barrier before normal calls.
        while (true) {
            var blocked = false;
            for (jobs.items) |job| if (job.barrier) { blocked = true; break; };
            if (blocked) break;
            const next_line = try nextBuffered(line_arena.allocator(), &inbuf, eof) orelse break;
            const line = next_line;
            if (line.len == 0) continue;
            const id = idJson(line_arena.allocator(), line);
            var pipefd: [2]c_int = undefined;
            if (pipe(&pipefd) != 0) return error.PipeFailed;
            const pid = fork();
            if (pid < 0) { _ = close(pipefd[0]); _ = close(pipefd[1]); return error.ForkFailed; }
            if (pid == 0) { _ = close(pipefd[0]); workerMain(ctx, config, exchange, line, session, protocol, pipefd[1]); }
            _ = close(pipefd[1]); _ = setpgid(pid, pid);
            var ja = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            const jid = if (id) |v| try ja.allocator().dupe(u8, v) else null;
            try jobs.append(a, .{ .arena = ja, .pid = pid, .fd = pipefd[0], .started = nowNs(ctx.io), .id_json = jid, .barrier = isInitialized(line_arena.allocator(), line) });
            line_arena.deinit(); line_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        }
        if (eof) break;
        pfds.clearRetainingCapacity();
        try pfds.append(a, .{ .fd = if (eof) -1 else 0, .events = poll_in, .revents = 0 });
        for (jobs.items) |j| try pfds.append(a, .{ .fd = j.fd, .events = poll_in, .revents = 0 });
        const wait_ms: c_int = 50;
        _ = poll(pfds.items.ptr, @intCast(pfds.items.len), wait_ms);
        if (pfds.items[0].revents & (poll_in | poll_hup | poll_err) != 0 and !eof) {
            var chunk: [8192]u8 = undefined;
            const n = read(0, &chunk, chunk.len);
            if (n == 0) eof = true else if (n > 0) try inbuf.appendSlice(a, chunk[0..@intCast(n)]);
        }
        var i = jobs.items.len;
        while (i > 0) {
            i -= 1;
            const jptr = &jobs.items[i];
            const timeout_ns: i96 = @as(i96, config.timeout) * std.time.ns_per_s;
            if (!jptr.expired and nowNs(ctx.io) - jptr.started >= timeout_ns) {
                jptr.expired = true;
                _ = kill(-jptr.pid, sigkill);
                _ = kill(jptr.pid, sigkill);
            }
            if (pfds.items[i + 1].revents & (poll_in | poll_hup | poll_err) != 0) {
                var chunk: [8192]u8 = undefined;
                const n = read(jptr.fd, &chunk, chunk.len);
                if (n > 0) try consumeWorker(jptr.arena.allocator(), &jptr.input, &jptr.final, chunk[0..@intCast(n)], false)
                else if (n == 0) { jptr.eof = true; try consumeWorker(jptr.arena.allocator(), &jptr.input, &jptr.final, "", true); }
            }
            if (!jptr.eof) continue;
            var j = jobs.orderedRemove(i);
            _ = close(j.fd);
            var status: c_int = 0;
            while (waitpid(j.pid, &status, 0) < 0) {}
            if (j.id_json) |rid| {
                if (j.expired) {
                    try writeAll(1, try rpcFailure(j.arena.allocator(), rid, "timeout")); try writeAll(1, "\n");
                } else if (j.final) |final_line| {
                    const wire = std.json.parseFromSliceLeaky(std.json.Value, j.arena.allocator(), final_line, .{}) catch {
                        try writeAll(1, try rpcFailure(j.arena.allocator(), rid, "invalid worker response")); try writeAll(1, "\n");
                        j.arena.deinit();
                        continue;
                    };
                    if (get(wire, "error")) |err| { try writeAll(1, try rpcFailure(j.arena.allocator(), rid, if (err == .string) err.string else "exchange failed")); try writeAll(1, "\n"); }
                    else {
                        if (get(wire, "session")) |s| { if (s == .string) try setMetadata(&session_arena, &session, s.string); }
                        if (get(wire, "protocol")) |p| { if (p == .string) try setMetadata(&protocol_arena, &protocol, p.string); }
                        const body = get(wire, "body") orelse .null;
                        if (body == .string and body.string.len != 0) { try writeAll(1, body.string); try writeAll(1, "\n"); }
                        else { try writeAll(1, try rpcFailure(j.arena.allocator(), rid, "empty HTTP response")); try writeAll(1, "\n"); }
                    }
                } else { try writeAll(1, try rpcFailure(j.arena.allocator(), rid, "empty worker response")); try writeAll(1, "\n"); }
            } else if (!j.expired) {
                if (j.final) |final_line| {
                    if (std.json.parseFromSliceLeaky(std.json.Value, j.arena.allocator(), final_line, .{})) |wire| {
                        if (get(wire, "error")) |_| { if (j.barrier) { j.arena.deinit(); return error.InitializedNotificationFailed; } }
                        if (get(wire, "session")) |s| { if (s == .string) try setMetadata(&session_arena, &session, s.string); }
                        if (get(wire, "protocol")) |p| { if (p == .string) try setMetadata(&protocol_arena, &protocol, p.string); }
                    } else |_| { if (j.barrier) { j.arena.deinit(); return error.InitializedNotificationFailed; } }
                } else if (j.barrier) { j.arena.deinit(); return error.InitializedNotificationFailed; }
            } else if (j.barrier) { j.arena.deinit(); return error.InitializedNotificationFailed; }
            j.arena.deinit();
        }
    }
    for (jobs.items) |j| { _ = kill(-j.pid, sigkill); _ = kill(j.pid, sigkill); }
    for (jobs.items) |*j| { var status: c_int = 0; _ = waitpid(j.pid, &status, 0); _ = close(j.fd); j.arena.deinit(); }
    jobs.clearRetainingCapacity();
    return if (wasInterrupted()) 130 else 0;
}

fn nextBuffered(a: std.mem.Allocator, buf: *std.ArrayList(u8), eof: bool) !?[]const u8 {
    const at = std.mem.indexOfScalar(u8, buf.items, '\n') orelse {
        if (!eof or buf.items.len == 0) return null;
        const tail = try a.dupe(u8, std.mem.trimEnd(u8, buf.items, "\r"));
        buf.clearRetainingCapacity();
        return tail;
    };
    const line = try a.dupe(u8, std.mem.trimEnd(u8, buf.items[0..at], "\r"));
    std.mem.copyForwards(u8, buf.items[0 .. buf.items.len - at - 1], buf.items[at + 1 ..]); buf.items.len -= at + 1;
    return line;
}

const TestReply = struct { body: []const u8, session: ?[]const u8 = null, protocol: ?[]const u8 = null };
extern "c" fn dup2(c_int, c_int) c_int;
extern "c" fn usleep(c_uint) c_int;
const TestConfig = struct { timeout: u32, event_fd: c_int = -1 };
fn fakeExchange(_: api.Ctx, config: anytype, payload: []const u8, _: ?[]const u8, _: ?[]const u8) !TestReply {
    if (std.mem.indexOf(u8, payload, "\"method\":\"initialize\"") != null)
        return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"test-version\"}}", .session = "test-session" };
    if (std.mem.indexOf(u8, payload, "\"id\":1") != null) { _ = usleep(150_000); return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" }; }
    if (std.mem.indexOf(u8, payload, "\"id\":2") != null) {
        try writeAll(config.event_fd, "{\"event\":\"{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"method\\\":\\\"notifications/message\\\"}\"}\n");
        _ = usleep(20_000);
        return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}" };
    }
    if (std.mem.indexOf(u8, payload, "\"id\":3") != null) { _ = usleep(1_500_000); return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}" }; }
    if (std.mem.indexOf(u8, payload, "\"id\":\"server\"") != null) return .{ .body = "SHOULD_NOT_FORWARD" };
    return .{ .body = "" };
}

test "run multiplexes workers, honors initialized barrier, and times out a request" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var input_pipe: [2]c_int = undefined;
    var output_pipe: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&input_pipe));
    try std.testing.expectEqual(@as(c_int, 0), pipe(&output_pipe));
    const child = fork();
    try std.testing.expect(child >= 0);
    if (child == 0) {
        _ = dup2(input_pipe[0], 0);
        _ = dup2(output_pipe[1], 1);
        _ = close(input_pipe[0]); _ = close(input_pipe[1]);
        _ = close(output_pipe[0]); _ = close(output_pipe[1]);
        const code = run(invocation.ctx(&.{}, null), TestConfig{ .timeout = 1 }, fakeExchange) catch 99;
        std.process.exit(code);
    }
    _ = close(input_pipe[0]); _ = close(output_pipe[1]);
    try writeAll(input_pipe[1], "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\"}\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"id\":\"server\",\"result\":{}}\n");
    _ = usleep(1_200_000);
    _ = close(input_pipe[1]);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var output: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) { const n = read(output_pipe[0], &chunk, chunk.len); if (n <= 0) break; try output.appendSlice(arena.allocator(), chunk[0..@intCast(n)]); }
    _ = close(output_pipe[0]);
    var status: c_int = 0;
    _ = waitpid(child, &status, 0);
    const text = output.items;
    const p1 = std.mem.indexOf(u8, text, "\"id\":1") orelse return error.MissingId1;
    const p2 = std.mem.indexOf(u8, text, "\"id\":2") orelse return error.MissingId2;
    const event_at = std.mem.indexOf(u8, text, "notifications/message") orelse return error.MissingServerEvent;
    try std.testing.expect(p2 < p1);
    try std.testing.expect(event_at < p2);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"id\":3,\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"id\":0,\"result\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "SHOULD_NOT_FORWARD") == null);
}
