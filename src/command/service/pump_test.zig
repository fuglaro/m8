const std = @import("std");
const pump = @import("pump.zig");
const process = @import("process.zig");

extern "c" fn socketpair(c_int, c_int, c_int, *[2]c_int) c_int;
extern "c" fn fork() c_int;
extern "c" fn close(c_int) c_int;
extern "c" fn shutdown(c_int, c_int) c_int;
extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn waitpid(c_int, *c_int, c_int) c_int;
extern "c" fn alarm(c_uint) c_uint;
extern "c" fn usleep(c_uint) c_int;
extern "c" fn kill(c_int, c_int) c_int;
extern "c" fn dup(c_int) c_int;
extern "c" fn fcntl(c_int, c_int, ...) c_int;

const nonblock: c_int = if (@import("builtin").os.tag == .linux) 0x800 else 4;

fn pair() ![2]c_int {
    var fds: [2]c_int = undefined;
    if (socketpair(1, 1, 0, &fds) != 0) return error.SocketpairFailed;
    return fds;
}
fn closeParent(fds: [2]c_int) void {
    _ = close(fds[0]); // spawnPump already closed the parent's inherited child end.
}
fn spawnPump(a: [2]c_int, b: [2]c_int) !c_int {
    const pid = fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = alarm(20);
        _ = close(a[0]);
        _ = close(b[0]);
        var streams = [_]pump.Stream{
            .{ .source = .{ .fd = a[1] }, .sink = b[1], .finish = .half_close },
            .{ .source = .{ .fd = b[1] }, .sink = a[1], .finish = .half_close },
        };
        pump.run(&streams) catch std.process.exit(2);
        std.process.exit(0);
    }
    _ = close(a[1]);
    _ = close(b[1]);
    return pid;
}
fn cleanupChild(pid: c_int) void {
    var status: c_int = 0;
    const result = waitpid(pid, &status, 1);
    if (result == pid or result < 0) return; // Already exited/reaped.
    _ = kill(pid, 9);
    while (waitpid(pid, &status, 0) < 0 and std.c.errno(-1) == .INTR) {}
}
fn waitOk(pid: c_int) !void {
    var status: c_int = 0;
    if (waitpid(pid, &status, 0) != pid or status != 0) return error.ChildFailed;
}
fn nonblocking(fd: c_int) !void {
    const flags = fcntl(fd, 3);
    if (flags < 0 or fcntl(fd, 4, flags | nonblock) < 0) return error.FcntlFailed;
}

// Exchange data over both socketpairs without ever issuing a large blocking
// write. POLLOUT is followed by a bounded write; EAGAIN simply retries.
fn exchangeBoth(a: c_int, b: c_int, outgoing: []const u8, incoming: []u8) !void {
    var sent_a: usize = 0;
    var sent_b: usize = 0;
    var got_a: usize = 0;
    var got_b: usize = 0;
    while (sent_a < outgoing.len or sent_b < outgoing.len or got_a < incoming.len or got_b < incoming.len) {
        var fds = [_]std.posix.pollfd{
            .{ .fd = if (sent_a < outgoing.len) a else -1, .events = 4, .revents = 0 },
            .{ .fd = if (got_a < incoming.len) a else -1, .events = 1, .revents = 0 },
            .{ .fd = if (sent_b < outgoing.len) b else -1, .events = 4, .revents = 0 },
            .{ .fd = if (got_b < incoming.len) b else -1, .events = 1, .revents = 0 },
        };
        const ready = std.c.poll(&fds, 4, 3000);
        if (ready <= 0) return error.ExchangeTimeout;
        for (0..4) |i| {
            const events: i16 = if (i % 2 == 0) 4 else 1;
            if (fds[i].revents & events == 0) continue;
            const fd = if (i < 2) a else b;
            const sending = i % 2 == 0;
            const pos = if (i < 2) (if (sending) &sent_a else &got_a) else (if (sending) &sent_b else &got_b);
            const buffer = if (sending) outgoing else incoming;
            const size = @min(buffer.len - pos.*, 4096);
            const n = if (sending) write(fd, outgoing[pos.*..][0..size].ptr, size) else read(fd, incoming[pos.*..][0..size].ptr, size);
            if (n < 0) {
                const err = std.c.errno(-1);
                if (err == .AGAIN or err == .INTR) continue;
                return error.ExchangeIoFailed;
            }
            if (n == 0) return error.ExchangeUnexpectedEof;
            if (!sending) try std.testing.expectEqualSlices(u8, outgoing[pos.*..][0..@intCast(n)], incoming[pos.*..][0..@intCast(n)]);
            pos.* += @intCast(n);
        }
    }
    try std.testing.expectEqualSlices(u8, outgoing, incoming);
}

test "bounded pump carries large simultaneous traffic in both directions" {
    const a = try pair();
    const b = try pair();
    const pid = try spawnPump(a, b);
    defer cleanupChild(pid);
    defer closeParent(a);
    defer closeParent(b);
    try nonblocking(a[0]);
    try nonblocking(b[0]);
    const payload = try std.testing.allocator.alloc(u8, 512 * 1024);
    defer std.testing.allocator.free(payload);
    const received = try std.testing.allocator.alloc(u8, payload.len);
    defer std.testing.allocator.free(received);
    for (payload, 0..) |*byte, i| byte.* = @truncate(i * 37 + 11);
    try exchangeBoth(a[0], b[0], payload, received);
    _ = shutdown(a[0], 1);
    _ = shutdown(b[0], 1);
    try waitOk(pid);
}

test "request EOF permits a delayed response" {
    const a = try pair();
    const b = try pair();
    const pid = try spawnPump(a, b);
    defer cleanupChild(pid);
    defer closeParent(a);
    defer closeParent(b);
    _ = shutdown(a[0], 1);
    _ = usleep(100_000);
    const message = "delayed response after request EOF";
    try std.testing.expectEqual(@as(isize, message.len), write(b[0], message.ptr, message.len));
    _ = shutdown(b[0], 1);
    var result: [message.len]u8 = undefined;
    var offset: usize = 0;
    while (offset < result.len) {
        const n = read(a[0], result[offset..].ptr, result.len - offset);
        if (n <= 0) return error.ExchangeReadFailed;
        offset += @intCast(n);
    }
    try std.testing.expectEqualSlices(u8, message, &result);
    try waitOk(pid);
}

fn exchangeOne(input: c_int, output: c_int, payload: []const u8, received: []u8) !void {
    var sent: usize = 0;
    var got: usize = 0;
    while (sent < payload.len or got < received.len) {
        var fds = [_]std.posix.pollfd{
            .{ .fd = if (sent < payload.len) input else -1, .events = 4, .revents = 0 },
            .{ .fd = if (got < received.len) output else -1, .events = 1, .revents = 0 },
        };
        if (std.c.poll(&fds, 2, 3000) <= 0) return error.ExchangeTimeout;
        for (0..2) |i| {
            if (fds[i].revents & (if (i == 0) @as(i16, 4) else @as(i16, 1)) == 0) continue;
            const pos = if (i == 0) &sent else &got;
            const buffer = if (i == 0) payload else received;
            const fd = if (i == 0) input else output;
            const count = @min(buffer.len - pos.*, 4096);
            const n = if (i == 0) write(fd, payload[pos.*..][0..count].ptr, count) else read(fd, received[pos.*..][0..count].ptr, count);
            if (n < 0 and (std.c.errno(-1) == .INTR or std.c.errno(-1) == .AGAIN)) continue;
            if (n <= 0) return error.ExchangeIoFailed;
            pos.* += @intCast(n);
        }
    }
    try std.testing.expectEqualSlices(u8, payload, received);
}

test "response write EOF does not truncate continued request" {
    const a = try pair();
    const b = try pair();
    const pid = try spawnPump(a, b);
    defer cleanupChild(pid);
    defer closeParent(a);
    defer closeParent(b);
    try nonblocking(a[0]);
    try nonblocking(b[0]);
    _ = shutdown(b[0], 1); // End the response source while requests continue on A.
    const payload = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(payload);
    const received = try std.testing.allocator.alloc(u8, payload.len);
    defer std.testing.allocator.free(received);
    @memset(payload, 0x6d);
    try exchangeOne(a[0], b[0], payload, received);
    _ = shutdown(a[0], 1);
    try waitOk(pid);
}

test "pump restores status flags across sinks sharing an OFD" {
    const p = try pair();
    defer {
        _ = close(p[0]);
        _ = close(p[1]);
    }
    const duplicate = dup(p[0]);
    try std.testing.expect(duplicate >= 0);
    defer _ = close(duplicate);
    const before = fcntl(p[0], 3);
    try std.testing.expect(before >= 0);
    var streams = [_]pump.Stream{
        .{ .source = .{ .bytes = "" }, .sink = p[0] },
        .{ .source = .{ .bytes = "" }, .sink = duplicate },
    };
    try pump.run(&streams);
    try std.testing.expectEqual(before, fcntl(p[0], 3));
    try std.testing.expectEqual(before, fcntl(duplicate, 3));
}

test "broken pump sink reports a write failure" {
    const signals = try process.Signals.init();
    defer signals.deinit();
    const p = try pair();
    _ = close(p[1]);
    defer _ = close(p[0]);
    var streams = [_]pump.Stream{.{ .source = .{ .bytes = "broken" }, .sink = p[0] }};
    try std.testing.expectError(error.WriteFailed, pump.run(&streams));
}
