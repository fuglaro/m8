//! Process-level HTTP session recovery tests. The fake exchange never opens a
//! socket: all coordination and observations use inherited pipes.
const std = @import("std");
const driver = @import("http_driver.zig");
const Invocation = @import("../../command_input_test.zig").Invocation;

extern "c" fn pipe(*[2]c_int) c_int;
extern "c" fn fork() c_int;
extern "c" fn dup2(c_int, c_int) c_int;
extern "c" fn close(c_int) c_int;
extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn poll([*]PollFd, c_uint, c_int) c_int;
extern "c" fn waitpid(c_int, *c_int, c_int) c_int;
extern "c" fn kill(c_int, c_int) c_int;
extern "c" fn _exit(c_int) noreturn;
extern "c" fn usleep(c_uint) c_int;
const PollFd = extern struct { fd: c_int, events: i16, revents: i16 };

const Failure = enum { none, initialize, initialized, profile };
const Config = struct { timeout: u32 = 2, token_fd: c_int, marker_fd: c_int, event_fd: c_int = -1, ping_read: c_int, ping_write: c_int, fail: Failure = .none };

fn log(config: Config, bytes: []const u8) void {
    _ = write(config.marker_fd, bytes.ptr, bytes.len);
    _ = write(config.marker_fd, "\n", 1);
}

/// Every worker writes its exact request and metadata before replying. The
/// token pipe has two bytes preloaded by the parent, so forked workers share a
/// kernel-maintained count without shared-memory races.
fn fakeExchange(_: anytype, config: Config, payload: []const u8, session: ?[]const u8, protocol: ?[]const u8) !struct { body: []const u8, session: ?[]const u8, protocol: ?[]const u8 } {
    if (std.mem.indexOf(u8, payload, "\"id\":\"recovery-ping\"") != null) {
        _ = write(config.ping_write, "p", 1);
        return .{ .body = "", .session = null, .protocol = null };
    }
    var token: [1]u8 = undefined;
    var n: isize = 0;
    if (std.mem.indexOf(u8, payload, "initialize") != null and session == null) n = read(config.token_fd, &token, 1);
    const generation: u8 = if (n == 1) token[0] else if (session != null and std.mem.eql(u8, session.?, "session-2")) '2' else '1';
    const metadata = try std.fmt.allocPrint(std.heap.page_allocator, "request={s};session={s};protocol={s};generation={c}", .{ payload, session orelse "NULL", protocol orelse "NULL", generation });
    log(config, metadata);
    if (n == 1 and generation == '2' and config.fail == .initialize) return error.RecoveryInitializeFailed;
    if (std.mem.indexOf(u8, payload, "notifications/initialized") != null and generation == '2' and config.fail == .initialized) return error.RecoveryBarrierFailed;
    if (session != null and std.mem.indexOf(u8, payload, "expired") != null) { _ = usleep(50_000); return error.SessionExpired; }
    if (std.mem.indexOf(u8, payload, "notifications/initialized") != null) return .{ .body = "", .session = session, .protocol = protocol };
    if (std.mem.indexOf(u8, payload, "initialize") != null) {
        if (generation == '2' and config.fail == .none) {
            const event = "{\"event\":\"{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":\\\"recovery-ping\\\",\\\"method\\\":\\\"ping\\\"}\"}\n";
            _ = write(config.event_fd, event.ptr, event.len);
            var answer: [1]u8 = undefined;
            if (read(config.ping_read, &answer, 1) != 1) return error.MissingPingReply;
        }
        if (generation == '2' and config.fail == .profile) return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"different-version\"}}", .session = "session-2", .protocol = null };
        const body = if (generation == '2') "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"proto-1\"}}" else "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"proto-1\"}}";
        const sid = if (generation == '2') "session-2" else "session-1";
        return .{ .body = body, .session = sid, .protocol = if (generation == '2') "proto-1" else "proto-1" };
    }
    if (std.mem.indexOf(u8, payload, "also-outstanding") != null) _ = usleep(400_000);
    const body = if (std.mem.indexOf(u8, payload, "survivor") != null) "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"ok\":true}}" else "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"ok\":true}}";
    return .{ .body = body, .session = session, .protocol = protocol };
}

const Result = struct { output: []u8, status: c_int, markers: []u8 };
fn execute(input_bytes: []const u8, fail: Failure) !Result {
    const allocator = std.testing.allocator;
    var input_pipe: [2]c_int = undefined;
    var output_pipe: [2]c_int = undefined;
    var marker_pipe: [2]c_int = undefined;
    var token_pipe: [2]c_int = undefined;
    var ping_pipe: [2]c_int = undefined;
    if (pipe(&input_pipe) != 0 or pipe(&output_pipe) != 0 or pipe(&marker_pipe) != 0 or pipe(&token_pipe) != 0 or pipe(&ping_pipe) != 0) return error.PipeFailed;
    _ = write(token_pipe[1], "12", 2);
    const pid = fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = close(input_pipe[1]); _ = close(output_pipe[0]); _ = close(marker_pipe[0]); _ = close(token_pipe[1]);
        if (dup2(input_pipe[0], 0) < 0 or dup2(output_pipe[1], 1) < 0) _exit(80);
        var invocation = Invocation.init() catch _exit(81);
        const config = Config{ .token_fd = token_pipe[0], .marker_fd = marker_pipe[1], .ping_read = ping_pipe[0], .ping_write = ping_pipe[1], .fail = fail };
        _ = driver.run(invocation.ctx(&.{}, null), config, fakeExchange) catch _exit(82);
        _exit(0);
    }
    _ = close(input_pipe[0]); _ = close(output_pipe[1]); _ = close(marker_pipe[1]); _ = close(token_pipe[0]); _ = close(token_pipe[1]);
    _ = close(ping_pipe[0]); _ = close(ping_pipe[1]);
    errdefer { _ = kill(pid, 9); var ignored: c_int = 0; _ = waitpid(pid, &ignored, 0); }
    // Keep the local transport open across recovery; EOF is shutdown, not a
    // request-completion signal. Queue the later caller only after failures.
    const split = std.mem.lastIndexOf(u8, input_bytes[0 .. input_bytes.len - 1], "\n") orelse return error.InvalidTestInput;
    var at: usize = 0;
    while (at < split + 1) { const n = write(input_pipe[1], input_bytes[at..].ptr, split + 1 - at); if (n <= 0) break; at += @intCast(n); }
    var observed: std.ArrayList(u8) = .empty;
    defer observed.deinit(allocator);
    try readUntil(output_pipe[0], allocator, &observed, "\"id\":1,\"error\"");
    // A later caller may arrive while the private lifecycle barrier runs.
    const later = input_bytes[split + 1 ..];
    _ = write(input_pipe[1], later.ptr, later.len);
    if (fail == .none) {
        try readUntil(output_pipe[0], allocator, &observed, "recovery-ping");
        const reply = "{\"jsonrpc\":\"2.0\",\"id\":\"recovery-ping\",\"result\":{}}\n";
        _ = write(input_pipe[1], reply.ptr, reply.len);
    }
    try readUntil(output_pipe[0], allocator, &observed, if (fail == .none) "\"id\":3,\"result\"" else "session recovery failed");
    _ = close(input_pipe[1]);
    const tail = try collect(output_pipe[0], allocator);
    defer allocator.free(tail);
    try observed.appendSlice(allocator, tail);
    const output = try observed.toOwnedSlice(allocator);
    errdefer allocator.free(output);
    const markers = try collect(marker_pipe[0], allocator);
    _ = close(output_pipe[0]); _ = close(marker_pipe[0]);
    var status: c_int = 0;
    if (waitpid(pid, &status, 0) != pid) return error.WaitFailed;
    return .{ .output = output, .status = status, .markers = markers };
}
fn readUntil(fd: c_int, a: std.mem.Allocator, bytes: *std.ArrayList(u8), needle: []const u8) !void {
    var attempts: usize = 0;
    while (std.mem.indexOf(u8, bytes.items, needle) == null) {
        if (attempts >= 20) return error.OutputTimeout;
        attempts += 1;
        var pfd = PollFd{ .fd = fd, .events = 1, .revents = 0 };
        if (poll(@ptrCast(&pfd), 1, 200) == 0) continue;
        var chunk: [4096]u8 = undefined;
        const n = read(fd, &chunk, chunk.len);
        if (n <= 0) return error.UnexpectedEof;
        try bytes.appendSlice(a, chunk[0..@intCast(n)]);
    }
}
fn collect(fd: c_int, allocator: std.mem.Allocator) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    while (true) {
        var pfd = PollFd{ .fd = fd, .events = 1, .revents = 0 };
        const ready = poll(@ptrCast(&pfd), 1, 3000);
        if (ready == 0) return error.PipeTimeout;
        var chunk: [4096]u8 = undefined;
        const n = read(fd, &chunk, chunk.len);
        if (n == 0) break;
        if (n < 0) return error.ReadFailed;
        try result.appendSlice(allocator, chunk[0..@intCast(n)]);
    }
    return try result.toOwnedSlice(allocator);
}

// EOF follows the final response, since closing stdin asks the driver to stop.
const initial = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"original\":true}}\n";

test "session expiration recovers once, barriers later dispatch, and never replays work" {
    const input = initial ++ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"expired\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"also-outstanding\"}\n{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"survivor\"}\n";
    const result = try execute(input, .none);
    defer std.testing.allocator.free(result.output);
    defer std.testing.allocator.free(result.markers);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "session expired") != null or std.mem.indexOf(u8, result.output, "SessionExpired") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"id\":3") != null);
    try std.testing.expect(std.mem.count(u8, result.markers, "session-2") >= 2);
    try std.testing.expect(std.mem.indexOf(u8, result.markers, "session=NULL;protocol=NULL;generation=2") != null);
    const barrier_at = std.mem.indexOf(u8, result.markers, "notifications/initialized") orelse return error.MissingRecoveryBarrier;
    const later_at = std.mem.indexOf(u8, result.markers, "survivor") orelse return error.LaterCallWasNotDispatched;
    try std.testing.expect(barrier_at < later_at);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.markers, "\"method\":\"expired\""));
    try std.testing.expect(std.mem.indexOf(u8, result.markers, "also-outstanding") != null);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, result.markers, "\"original\":true"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.output, "\"id\":0,\"result\""));
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"id\":2,\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\"id\":2,\"result\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.markers, "session=session-2;protocol=proto-1") != null);
}

test "recovery initialize failure makes process unavailable without another retry" {
    const result = try execute(initial ++ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"expired\"}\n{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"later\"}\n", .initialize);
    defer std.testing.allocator.free(result.output); defer std.testing.allocator.free(result.markers);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "session recovery failed") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.markers, "generation=2"));
}

test "initialized barrier failure makes process unavailable without another retry" {
    const result = try execute(initial ++ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"expired\"}\n{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"later\"}\n", .initialized);
    defer std.testing.allocator.free(result.output); defer std.testing.allocator.free(result.markers);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "session recovery failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.markers, "notifications/initialized") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, result.markers, "generation=2"));
}


test "changed recovery profile fails closed instead of leaving broker metadata stale" {
    const result = try execute(initial ++ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"expired\"}\n{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"later\"}\n", .profile);
    defer std.testing.allocator.free(result.output); defer std.testing.allocator.free(result.markers);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "session recovery failed") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.markers, "generation=2"));
    try std.testing.expect(std.mem.indexOf(u8, result.markers, "notifications/initialized") == null);
}
