//! Concurrent process-per-request driver for Streamable HTTP MCP.
const std = @import("std");
const api = @import("../../api.zig");

const PollFd = std.posix.pollfd;
const poll_in: i16 = std.c.POLL.IN;
const poll_hup: i16 = std.c.POLL.HUP;
const poll_err: i16 = std.c.POLL.ERR;
const sigint = std.c.SIG.INT;
const sigkill = std.c.SIG.KILL;
const wnohang = std.c.W.NOHANG;
var interrupted = std.atomic.Value(bool).init(false);
fn onInterrupt(_: std.posix.SIG) callconv(.c) void { interrupted.store(true, .release); }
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
const writeAll = @import("broker.zig").writeFd;
fn consumeWorker(io: std.Io, a: std.mem.Allocator, buffer: *std.ArrayList(u8), final: *?[]const u8, bytes: []const u8, eof: bool) !void {
    try buffer.appendSlice(a, bytes);
    while (true) {
        const end = std.mem.indexOfScalar(u8, buffer.items, '\n') orelse if (eof and buffer.items.len != 0) buffer.items.len else break;
        const line = std.mem.trimEnd(u8, buffer.items[0..end], "\r");
        var message_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, message_arena.allocator(), line, .{}) catch .null;
        if (get(parsed, "event")) |event| {
            if (event == .string) { try writeAll(io, 1, event.string); try writeAll(io, 1, "\n"); }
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
    // Keep standard descriptors occupied: subprocess pipe setup may otherwise
    // reuse 0/1 and close its own redirected stdin/stdout during spawn.
    const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .RDWR }); // O_RDWR on supported hosts.
    if (null_fd < 0) std.process.exit(1);
    if (std.c.dup2(null_fd, 0) < 0 or std.c.dup2(null_fd, 1) < 0) std.process.exit(1);
    if (null_fd > 1) _ = std.c.close(null_fd);
    _ = std.c.setpgid(0, 0);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();
    var child_ctx = ctx;
    child_ctx.arena = a;
    var worker_config = config;
    if (@hasField(@TypeOf(config), "event_fd")) worker_config.event_fd = fd;
    if (exchange(child_ctx, worker_config, payload, session, protocol)) |reply| {
        const Success = struct { body: []const u8, session: ?[]const u8, protocol: ?[]const u8 };
        const wire = std.json.Stringify.valueAlloc(a, Success{ .body = reply.body, .session = reply.session, .protocol = reply.protocol }, .{}) catch "{}";
        writeAll(ctx.io, fd, wire) catch {};
    } else |err| {
        const Failure = struct { @"error": []const u8 };
        const wire = std.json.Stringify.valueAlloc(a, Failure{ .@"error" = @errorName(err) }, .{}) catch "{}";
        writeAll(ctx.io, fd, wire) catch {};
    }
    writeAll(ctx.io, fd, "\n") catch {};
    _ = std.c.close(fd);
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
        const n = std.c.read(0, &chunk, chunk.len);
        if (n == 0) { eof.* = true; continue; }
        if (n < 0) return error.ReadFailed;
        try buf.appendSlice(a, chunk[0..@intCast(n)]);
    }
}

fn cleanupWorker(ctx: api.Ctx, config: anytype, comptime exchange: anytype, session: []const u8, protocol: ?[]const u8) void {
    if (!@hasField(@TypeOf(config), "method")) return;
    var pipefd: [2]c_int = undefined;
    if (std.c.pipe(&pipefd) != 0) return;
    const pid = std.c.fork();
    if (pid < 0) { _ = std.c.close(pipefd[0]); _ = std.c.close(pipefd[1]); return; }
    if (pid == 0) {
        _ = std.c.close(pipefd[0]);
        var cleanup_config = config;
        cleanup_config.method = "DELETE";
        workerMain(ctx, cleanup_config, exchange, "", session, protocol, pipefd[1]);
    }
    _ = std.c.close(pipefd[1]);
    _ = std.c.setpgid(pid, pid);
    const deadline = nowNs(ctx.io) + @as(i96, config.timeout) * std.time.ns_per_s;
    var done = false;
    while (!done and !wasInterrupted()) {
        const remaining = deadline - nowNs(ctx.io);
        if (remaining <= 0) break;
        const ms: c_int = @intCast(@max(1, @min(50, @divTrunc(remaining, std.time.ns_per_ms))));
        var pfd = PollFd{ .fd = pipefd[0], .events = poll_in, .revents = 0 };
        _ = std.c.poll(@ptrCast(&pfd), 1, ms);
        if (pfd.revents & (poll_in | poll_hup | poll_err) != 0) {
            var chunk: [4096]u8 = undefined;
            const n = std.c.read(pipefd[0], &chunk, chunk.len);
            if (n == 0) done = true;
        }
    }
    if (!done) { _ = std.c.kill(-pid, sigkill); _ = std.c.kill(pid, sigkill); }
    _ = std.c.close(pipefd[0]);
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {}
}

const LifecycleInput = struct { allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), eof: *bool };

// A lifecycle exchange is bounded like ordinary jobs, but owned by the driver.
// Its result stays private during recovery; worker events still reach the broker.
fn lifecycleExchange(ctx: api.Ctx, config: anytype, comptime exchange: anytype, a: std.mem.Allocator, payload: []const u8, session: ?[]const u8, protocol: ?[]const u8, incoming: ?LifecycleInput) !std.json.Value {
    var init_pipe: [2]c_int = undefined;
    if (std.c.pipe(&init_pipe) != 0) return error.PipeFailed;
    const init_pid = std.c.fork();
    if (init_pid < 0) { _ = std.c.close(init_pipe[0]); _ = std.c.close(init_pipe[1]); return error.ForkFailed; }
    if (init_pid == 0) { _ = std.c.close(init_pipe[0]); workerMain(ctx, config, exchange, payload, session, protocol, init_pipe[1]); }
    _ = std.c.close(init_pipe[1]);
    _ = std.c.setpgid(init_pid, init_pid);
    var reaped = false;
    defer {
        _ = std.c.close(init_pipe[0]);
        if (!reaped) {
            _ = std.c.kill(-init_pid, sigkill); _ = std.c.kill(init_pid, sigkill);
            var status: c_int = 0;
            while (std.c.waitpid(init_pid, &status, 0) < 0) {}
        }
    }
    var init_wire: std.ArrayList(u8) = .empty;
    var init_final: ?[]const u8 = null;
    const init_deadline = nowNs(ctx.io) + @as(i96, config.timeout) * std.time.ns_per_s;
    var init_done = false;
    while (!init_done and !wasInterrupted()) {
        const remaining = init_deadline - nowNs(ctx.io);
        if (remaining <= 0) break;
        const ms: c_int = @intCast(@max(1, @min(50, @divTrunc(remaining, std.time.ns_per_ms))));
        var pfds = [_]PollFd{
            .{ .fd = init_pipe[0], .events = poll_in, .revents = 0 },
            .{ .fd = if (incoming) |in| (if (in.eof.*) -1 else 0) else -1, .events = poll_in, .revents = 0 },
        };
        _ = std.c.poll(&pfds, pfds.len, ms);
        if (pfds[1].revents & (poll_in | poll_hup | poll_err) != 0) {
            const in = incoming.?;
            var chunk: [8192]u8 = undefined;
            const n = std.c.read(0, &chunk, chunk.len);
            if (n == 0) in.eof.* = true else if (n > 0) try in.buffer.appendSlice(in.allocator, chunk[0..@intCast(n)]);
            // The broker may answer a server ping/roots request during the
            // lifecycle. Forward responses, but hold new calls until initialized.
            var held: std.ArrayList(u8) = .empty;
            while (try nextBuffered(a, in.buffer, false)) |line| {
                const value = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch .null;
                if (get(value, "method") == null and get(value, "id") != null) {
                    _ = lifecycleExchange(ctx, config, exchange, a, line, session, protocol, null) catch {};
                } else { try held.appendSlice(in.allocator, line); try held.append(in.allocator, '\n'); }
            }
            try held.appendSlice(in.allocator, in.buffer.items);
            in.buffer.* = held;
        }
        if (pfds[0].revents & (poll_in | poll_hup | poll_err) != 0) {
            var chunk: [8192]u8 = undefined;
            const n = std.c.read(init_pipe[0], &chunk, chunk.len);
            if (n == 0) { init_done = true; try consumeWorker(ctx.io, a, &init_wire, &init_final, "", true); }
            else if (n > 0) try consumeWorker(ctx.io, a, &init_wire, &init_final, chunk[0..@intCast(n)], false);
        }
    }
    if (!init_done) { _ = std.c.kill(-init_pid, sigkill); _ = std.c.kill(init_pid, sigkill); }
    var init_status: c_int = 0;
    while (std.c.waitpid(init_pid, &init_status, 0) < 0) {}
    reaped = true;
    if (!init_done) return if (wasInterrupted()) error.Interrupted else error.InitTimeout;
    const final = init_final orelse return error.InvalidInitReply;
    const message = try std.json.parseFromSliceLeaky(std.json.Value, a, final, .{});
    if (get(message, "error")) |failure| {
        // Worker failures contain only Zig error names, never HTTP bodies or
        // configuration. Keep the transport cause visible at this boundary.
        if (failure == .string) {
            try ctx.err.print("mcp HTTP lifecycle exchange: {s}\n", .{failure.string});
            try ctx.err.flush();
        }
        return error.InitializationFailed;
    }
    return message;
}

fn applyInitialization(a: std.mem.Allocator, message: std.json.Value, session_arena: *std.heap.ArenaAllocator, session: *?[]const u8, protocol_arena: *std.heap.ArenaAllocator, protocol: *?[]const u8) ![]const u8 {
    if (get(message, "session")) |s| { if (s == .string) try setMetadata(session_arena, session, s.string); }
    const body = get(message, "body") orelse return error.InvalidInitReply;
    if (body != .string) return error.InvalidInitReply;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, body.string, .{});
    const id = get(parsed, "id") orelse return error.InvalidInitReply;
    if (id != .integer or id.integer != 0 or get(parsed, "error") != null) return error.InvalidInitReply;
    if (!(try updateProtocol(a, protocol_arena, body.string, protocol))) return error.InvalidInitReply;
    return body.string;
}

// Capability objects are unordered; recovery must preserve the broker's
// advertised profile, not the spelling of the server's JSON.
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

test "recovery profile compares unordered capabilities and ignores server identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try initializationProfile(a, "{\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{},\"resources\":{\"subscribe\":false}},\"serverInfo\":{\"name\":\"old\"}}}");
    const reordered = try initializationProfile(a, "{\"result\":{\"serverInfo\":{\"name\":\"new\"},\"capabilities\":{\"resources\":{\"subscribe\":false},\"tools\":{}},\"protocolVersion\":\"2025-03-26\"}}");
    const changed = try initializationProfile(a, "{\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}}}}");
    try std.testing.expect(sameProfile(first, reordered));
    try std.testing.expect(!sameProfile(first, changed));
}

fn initializationProfile(a: std.mem.Allocator, body: []const u8) !std.json.Value {
    const message = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    return get(message, "result") orelse error.InvalidInitReply;
}

fn sameProfile(lhs: std.json.Value, rhs: std.json.Value) bool {
    return sameValue(get(lhs, "protocolVersion") orelse .null, get(rhs, "protocolVersion") orelse .null) and
        sameValue(get(lhs, "capabilities") orelse .null, get(rhs, "capabilities") orelse .null);
}

/// `exchange` handles one HTTP method synchronously; cleanup uses the same exchange with DELETE.
pub fn run(ctx: api.Ctx, config: anytype, comptime exchange: anytype) !u8 {
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = &onInterrupt }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var old_int: std.posix.Sigaction = undefined;
    var old_term: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &action, &old_int);
    std.posix.sigaction(.TERM, &action, &old_term);
    defer {
        std.posix.sigaction(.INT, &old_int, null);
        std.posix.sigaction(.TERM, &old_term, null);
        interrupted.store(false, .release);
    }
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
    const init_message = try lifecycleExchange(ctx, config, exchange, a, init_line, null, null, .{ .allocator = a, .buffer = &input, .eof = &eof });
    const init_body = try applyInitialization(a, init_message, &session_arena, &session, &protocol_arena, &protocol);
    const initial_profile = try initializationProfile(a, init_body);
    try writeAll(ctx.io, 1, init_body); try writeAll(ctx.io, 1, "\n");

    var jobs: std.ArrayList(Job) = .empty;
    defer {
        for (jobs.items) |j| { _ = std.c.kill(-j.pid, sigkill); _ = std.c.kill(j.pid, sigkill); }
        for (jobs.items) |*j| { var status: c_int = 0; _ = std.c.waitpid(j.pid, &status, 0); _ = std.c.close(j.fd); j.arena.deinit(); }
    }
    var line_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer line_arena.deinit();
    var inbuf: std.ArrayList(u8) = .empty;
    var pfds: std.ArrayList(PollFd) = .empty;
    try inbuf.appendSlice(a, input.items);
    input.clearRetainingCapacity();
    var unavailable = false;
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
            if (unavailable) {
                if (id) |rid| { try writeAll(ctx.io, 1, try rpcFailure(line_arena.allocator(), rid, "session recovery failed")); try writeAll(ctx.io, 1, "\n"); }
                line_arena.deinit(); line_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                continue;
            }
            var pipefd: [2]c_int = undefined;
            if (std.c.pipe(&pipefd) != 0) return error.PipeFailed;
            const pid = std.c.fork();
            if (pid < 0) { _ = std.c.close(pipefd[0]); _ = std.c.close(pipefd[1]); return error.ForkFailed; }
            if (pid == 0) { _ = std.c.close(pipefd[0]); workerMain(ctx, config, exchange, line, session, protocol, pipefd[1]); }
            _ = std.c.close(pipefd[1]); _ = std.c.setpgid(pid, pid);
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
        _ = std.c.poll(pfds.items.ptr, @intCast(pfds.items.len), wait_ms);
        if (pfds.items[0].revents & (poll_in | poll_hup | poll_err) != 0 and !eof) {
            var chunk: [8192]u8 = undefined;
            const n = std.c.read(0, &chunk, chunk.len);
            if (n == 0) eof = true else if (n > 0) try inbuf.appendSlice(a, chunk[0..@intCast(n)]);
        }
        var recover_session = false;
        var i = jobs.items.len;
        while (i > 0) {
            i -= 1;
            const jptr = &jobs.items[i];
            const timeout_ns: i96 = @as(i96, config.timeout) * std.time.ns_per_s;
            if (!jptr.expired and nowNs(ctx.io) - jptr.started >= timeout_ns) {
                jptr.expired = true;
                _ = std.c.kill(-jptr.pid, sigkill);
                _ = std.c.kill(jptr.pid, sigkill);
            }
            if (pfds.items[i + 1].revents & (poll_in | poll_hup | poll_err) != 0) {
                var chunk: [8192]u8 = undefined;
                const n = std.c.read(jptr.fd, &chunk, chunk.len);
                if (n > 0) try consumeWorker(ctx.io, jptr.arena.allocator(), &jptr.input, &jptr.final, chunk[0..@intCast(n)], false)
                else if (n == 0) { jptr.eof = true; try consumeWorker(ctx.io, jptr.arena.allocator(), &jptr.input, &jptr.final, "", true); }
            }
            if (!jptr.eof) continue;
            var j = jobs.orderedRemove(i);
            _ = std.c.close(j.fd);
            var status: c_int = 0;
            while (std.c.waitpid(j.pid, &status, 0) < 0) {}
            if (!j.expired and session != null) {
                if (j.final) |final_line| {
                    const wire = std.json.parseFromSliceLeaky(std.json.Value, j.arena.allocator(), final_line, .{}) catch .null;
                    if (get(wire, "error")) |err| {
                        recover_session = err == .string and std.mem.eql(u8, err.string, "SessionExpired");
                    }
                }
            }
            if (j.id_json) |rid| {
                if (j.expired) {
                    try writeAll(ctx.io, 1, try rpcFailure(j.arena.allocator(), rid, "timeout")); try writeAll(ctx.io, 1, "\n");
                } else if (j.final) |final_line| {
                    const wire = std.json.parseFromSliceLeaky(std.json.Value, j.arena.allocator(), final_line, .{}) catch {
                        try writeAll(ctx.io, 1, try rpcFailure(j.arena.allocator(), rid, "invalid worker response")); try writeAll(ctx.io, 1, "\n");
                        j.arena.deinit();
                        continue;
                    };
                    if (get(wire, "error")) |err| { try writeAll(ctx.io, 1, try rpcFailure(j.arena.allocator(), rid, if (err == .string) err.string else "exchange failed")); try writeAll(ctx.io, 1, "\n"); }
                    else {
                        if (get(wire, "session")) |s| { if (s == .string) try setMetadata(&session_arena, &session, s.string); }
                        if (get(wire, "protocol")) |p| { if (p == .string) try setMetadata(&protocol_arena, &protocol, p.string); }
                        const body = get(wire, "body") orelse .null;
                        if (body == .string and body.string.len != 0) { try writeAll(ctx.io, 1, body.string); try writeAll(ctx.io, 1, "\n"); }
                        else { try writeAll(ctx.io, 1, try rpcFailure(j.arena.allocator(), rid, "empty HTTP response")); try writeAll(ctx.io, 1, "\n"); }
                    }
                } else { try writeAll(ctx.io, 1, try rpcFailure(j.arena.allocator(), rid, "empty worker response")); try writeAll(ctx.io, 1, "\n"); }
            } else if (!j.expired) {
                if (j.final) |final_line| {
                    if (std.json.parseFromSliceLeaky(std.json.Value, j.arena.allocator(), final_line, .{})) |wire| {
                        if (get(wire, "error")) |_| { if (j.barrier and !recover_session) { j.arena.deinit(); return error.InitializedNotificationFailed; } }
                        if (get(wire, "session")) |s| { if (s == .string) try setMetadata(&session_arena, &session, s.string); }
                        if (get(wire, "protocol")) |p| { if (p == .string) try setMetadata(&protocol_arena, &protocol, p.string); }
                    } else |_| { if (j.barrier and !recover_session) { j.arena.deinit(); return error.InitializedNotificationFailed; } }
                } else if (j.barrier and !recover_session) { j.arena.deinit(); return error.InitializedNotificationFailed; }
            } else if (j.barrier and !recover_session) { j.arena.deinit(); return error.InitializedNotificationFailed; }
            j.arena.deinit();
            if (recover_session) break;
        }
        if (recover_session) {
            // All old-generation work is uncertain. Stop and fail it before
            // changing metadata so neither stale replies nor recovery storms survive.
            for (jobs.items) |j| { _ = std.c.kill(-j.pid, sigkill); _ = std.c.kill(j.pid, sigkill); }
            for (jobs.items) |*j| {
                var status: c_int = 0; _ = std.c.waitpid(j.pid, &status, 0); _ = std.c.close(j.fd);
                if (j.id_json) |rid| { try writeAll(ctx.io, 1, try rpcFailure(j.arena.allocator(), rid, "SessionExpired")); try writeAll(ctx.io, 1, "\n"); }
                j.arena.deinit();
            }
            jobs.clearRetainingCapacity();
            session = null;
            protocol = null;
            var recovery_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer recovery_arena.deinit();
            const ra = recovery_arena.allocator();
            const recovered = recovery: {
                const message = lifecycleExchange(ctx, config, exchange, ra, init_line, null, null, .{ .allocator = a, .buffer = &inbuf, .eof = &eof }) catch break :recovery false;
                const body = applyInitialization(ra, message, &session_arena, &session, &protocol_arena, &protocol) catch break :recovery false;
                const profile = initializationProfile(ra, body) catch break :recovery false;
                if (!sameProfile(initial_profile, profile)) break :recovery false;
                _ = lifecycleExchange(ctx, config, exchange, ra, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", session, protocol, .{ .allocator = a, .buffer = &inbuf, .eof = &eof }) catch break :recovery false;
                break :recovery true;
            };
            if (!recovered) {
                if (session) |sid| cleanupWorker(ctx, config, exchange, sid, protocol);
                session = null; protocol = null; unavailable = true;
            }
        }
    }
    for (jobs.items) |j| { _ = std.c.kill(-j.pid, sigkill); _ = std.c.kill(j.pid, sigkill); }
    for (jobs.items) |*j| { var status: c_int = 0; _ = std.c.waitpid(j.pid, &status, 0); _ = std.c.close(j.fd); j.arena.deinit(); }
    jobs.clearRetainingCapacity();
    if (session) |sid| if (eof or wasInterrupted()) {
        const interrupted_before_cleanup = interrupted.swap(false, .acq_rel);
        cleanupWorker(ctx, config, exchange, sid, protocol);
        if (interrupted_before_cleanup) interrupted.store(true, .release);
    };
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
const TestConfig = struct { timeout: u32, method: []const u8 = "POST", event_fd: c_int = -1, cleanup_fd: c_int = -1 };
fn fakeExchange(ctx: api.Ctx, config: anytype, payload: []const u8, session: ?[]const u8, protocol: ?[]const u8) !TestReply {
    if (@hasField(@TypeOf(config), "method") and std.mem.eql(u8, config.method, "DELETE")) {
        if (!std.mem.eql(u8, session orelse "", "test-session") or !std.mem.eql(u8, protocol orelse "", "test-version")) {
            try writeAll(ctx.io, config.cleanup_fd, "bad-delete-metadata\n");
            return error.MissingDeleteMetadata;
        }
        try writeAll(ctx.io, config.cleanup_fd, "DELETE test-session test-version\n");
        return .{ .body = "" };
    }
    if (std.mem.indexOf(u8, payload, "notifications/cancelled") != null) {
        try writeAll(ctx.io, config.event_fd, "{\"event\":\"cancelled-forwarded\"}\n");
        return .{ .body = "" };
    }
    if (std.mem.indexOf(u8, payload, "\"id\":5") != null) {
        try writeAll(ctx.io, config.event_fd, "{\"event\":\"lost-exchange-attempt\"}\n");
        return error.SimulatedLostResponse;
    }
    if (std.mem.indexOf(u8, payload, "\"id\":6") != null) {
        try writeAll(ctx.io, config.event_fd, "{\"event\":\"auth-failure-attempt\"}\n");
        return error.AuthFailure;
    }
    if (std.mem.indexOf(u8, payload, "\"id\":7") != null) {
        try writeAll(ctx.io, config.event_fd, "{\"event\":\"session-expiry-attempt\"}\n");
        return error.SessionExpired;
    }
    if (std.mem.indexOf(u8, payload, "\"method\":\"initialize\"") != null)
        return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"test-version\"}}", .session = "test-session" };
    if (std.mem.indexOf(u8, payload, "\"id\":1") != null) { std.Io.sleep(std.testing.io, .fromMicroseconds(150_000), .awake) catch {}; return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" }; }
    if (std.mem.indexOf(u8, payload, "\"id\":2") != null) {
        try writeAll(ctx.io, config.event_fd, "{\"event\":\"{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"method\\\":\\\"notifications/message\\\"}\"}\n");
        std.Io.sleep(std.testing.io, .fromMicroseconds(20_000), .awake) catch {};
        return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}" };
    }
    if (std.mem.indexOf(u8, payload, "\"id\":3") != null) { std.Io.sleep(std.testing.io, .fromMicroseconds(1_500_000), .awake) catch {}; return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}" }; }
    if (std.mem.indexOf(u8, payload, "\"id\":\"server\"") != null) return .{ .body = "SHOULD_NOT_FORWARD" };
    return .{ .body = "" };
}

test "run multiplexes workers, honors initialized barrier, and times out a request" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var input_pipe: [2]c_int = undefined;
    var output_pipe: [2]c_int = undefined;
    var marker_pipe: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&input_pipe));
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&output_pipe));
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&marker_pipe));
    const child = std.c.fork();
    try std.testing.expect(child >= 0);
    if (child == 0) {
        _ = std.c.dup2(input_pipe[0], 0);
        _ = std.c.dup2(output_pipe[1], 1);
        _ = std.c.close(input_pipe[0]); _ = std.c.close(input_pipe[1]);
        _ = std.c.close(output_pipe[0]); _ = std.c.close(output_pipe[1]);
        _ = std.c.close(marker_pipe[0]);
        const code = run(invocation.ctx(&.{}, null), TestConfig{ .timeout = 1, .cleanup_fd = marker_pipe[1] }, fakeExchange) catch 99;
        std.process.exit(code);
    }
    _ = std.c.close(input_pipe[0]); _ = std.c.close(output_pipe[1]); _ = std.c.close(marker_pipe[1]);
    try writeAll(std.testing.io, input_pipe[1], "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\"}\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"id\":\"server\",\"result\":{}}\n");
    try writeAll(std.testing.io, input_pipe[1], "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":4}}\n{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\"}\n{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\"}\n");
    std.Io.sleep(std.testing.io, .fromMicroseconds(1_200_000), .awake) catch {};
    try writeAll(std.testing.io, input_pipe[1], "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\"}\n");
    std.Io.sleep(std.testing.io, .fromMicroseconds(150_000), .awake) catch {};
    _ = std.c.kill(child, sigint);
    _ = std.c.close(input_pipe[1]);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var output: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) { const n = std.c.read(output_pipe[0], &chunk, chunk.len); if (n <= 0) break; try output.appendSlice(arena.allocator(), chunk[0..@intCast(n)]); }
    _ = std.c.close(output_pipe[0]);
    var status: c_int = 0;
    _ = std.c.waitpid(child, &status, 0);
    try std.testing.expectEqual(@as(c_int, 130), status >> 8);
    var marker: [128]u8 = undefined;
    const marker_len = std.c.read(marker_pipe[0], &marker, marker.len);
    _ = std.c.close(marker_pipe[0]);
    try std.testing.expectEqualStrings("DELETE test-session test-version\n", marker[0..@intCast(marker_len)]);
    const text = output.items;
    const p1 = std.mem.indexOf(u8, text, "\"id\":1") orelse return error.MissingId1;
    const p2 = std.mem.indexOf(u8, text, "\"id\":2") orelse return error.MissingId2;
    const event_at = std.mem.indexOf(u8, text, "notifications/message") orelse return error.MissingServerEvent;
    try std.testing.expect(p2 < p1);
    try std.testing.expect(event_at < p2);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"id\":3,\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"id\":5,\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "cancelled-forwarded") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "lost-exchange-attempt"));
    try std.testing.expect(std.mem.indexOf(u8, text, "\"id\":6,\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "HTTP request failed: AuthFailure") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "auth-failure-attempt"));
    try std.testing.expect(std.mem.indexOf(u8, text, "\"id\":7,\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "HTTP request failed: SessionExpired") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "session-expiry-attempt"));
    try std.testing.expect(std.mem.indexOf(u8, text, "\"id\":0,\"result\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "SHOULD_NOT_FORWARD") == null);
}

test { _ = @import("http_recovery_test.zig"); }
test { _ = @import("http_spawn_test.zig"); }
