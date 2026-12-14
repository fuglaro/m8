const std = @import("std");
const pump = @import("pump.zig");
const process = @import("process.zig");

const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });

fn pair() ![2]c_int {
    var fds: [2]c_int = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketpairFailed;
    return fds;
}
fn closeParent(fds: [2]c_int) void {
    _ = std.c.close(fds[0]); // spawnPump already closed the parent's inherited child end.
}
fn spawnPump(a: [2]c_int, b: [2]c_int) !c_int {
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = std.c.alarm(20);
        _ = std.c.close(a[0]);
        _ = std.c.close(b[0]);
        var streams = [_]pump.Stream{
            .{ .source = .{ .fd = a[1] }, .sink = b[1], .finish = .half_close },
            .{ .source = .{ .fd = b[1] }, .sink = a[1], .finish = .half_close },
        };
        pump.run(std.testing.io, &streams) catch std.process.exit(2);
        std.process.exit(0);
    }
    _ = std.c.close(a[1]);
    _ = std.c.close(b[1]);
    return pid;
}
fn cleanupChild(pid: c_int) void {
    var status: c_int = 0;
    const result = std.c.waitpid(pid, &status, 1);
    if (result == pid or result < 0) return; // Already exited/reaped.
    _ = std.c.kill(pid, .KILL);
    while (std.c.waitpid(pid, &status, 0) < 0 and std.c.errno(-1) == .INTR) {}
}
fn waitOk(pid: c_int) !void {
    var status: c_int = 0;
    if (std.c.waitpid(pid, &status, 0) != pid or status != 0) return error.ChildFailed;
}
fn nonblocking(fd: c_int) !void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) return error.FcntlFailed;
}
fn smallSendBuffer(fd: c_int) !void {
    const size: c_int = 4096;
    if (std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.SNDBUF, &size, @sizeOf(c_int)) != 0) return error.SetsockoptFailed;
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
            const n = if (sending) std.c.write(fd, outgoing[pos.*..][0..size].ptr, size) else std.c.read(fd, incoming[pos.*..][0..size].ptr, size);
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
    // Small send queues force the pump to drain its 16 KiB buffers in pieces
    // while both directions remain active.
    try smallSendBuffer(a[0]);
    try smallSendBuffer(a[1]);
    try smallSendBuffer(b[0]);
    try smallSendBuffer(b[1]);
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
    _ = std.c.shutdown(a[0], std.c.SHUT.WR);
    _ = std.c.shutdown(b[0], std.c.SHUT.WR);
    try waitOk(pid);
}

test "request EOF permits a delayed response" {
    const a = try pair();
    const b = try pair();
    const pid = try spawnPump(a, b);
    defer cleanupChild(pid);
    defer closeParent(a);
    defer closeParent(b);
    _ = std.c.shutdown(a[0], std.c.SHUT.WR);
    std.Io.sleep(std.testing.io, .fromMicroseconds(100_000), .awake) catch {};
    const message = "delayed response after request EOF";
    try std.testing.expectEqual(@as(isize, message.len), std.c.write(b[0], message.ptr, message.len));
    _ = std.c.shutdown(b[0], std.c.SHUT.WR);
    var result: [message.len]u8 = undefined;
    var offset: usize = 0;
    while (offset < result.len) {
        const n = std.c.read(a[0], result[offset..].ptr, result.len - offset);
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
            const n = if (i == 0) std.c.write(fd, payload[pos.*..][0..count].ptr, count) else std.c.read(fd, received[pos.*..][0..count].ptr, count);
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
    _ = std.c.shutdown(b[0], std.c.SHUT.WR); // End the response source while requests continue on A.
    const payload = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(payload);
    const received = try std.testing.allocator.alloc(u8, payload.len);
    defer std.testing.allocator.free(received);
    @memset(payload, 0x6d);
    try exchangeOne(a[0], b[0], payload, received);
    _ = std.c.shutdown(a[0], std.c.SHUT.WR);
    try waitOk(pid);
}

test "pump restores status flags across sinks sharing an OFD" {
    const p = try pair();
    defer {
        _ = std.c.close(p[0]);
        _ = std.c.close(p[1]);
    }
    const duplicate = std.c.dup(p[0]);
    try std.testing.expect(duplicate >= 0);
    defer _ = std.c.close(duplicate);
    const before = std.c.fcntl(p[0], std.c.F.GETFL);
    try std.testing.expect(before >= 0);
    var streams = [_]pump.Stream{
        .{ .source = .{ .bytes = "" }, .sink = p[0] },
        .{ .source = .{ .bytes = "" }, .sink = duplicate },
    };
    try pump.run(std.testing.io, &streams);
    try std.testing.expectEqual(before, std.c.fcntl(p[0], std.c.F.GETFL));
    try std.testing.expectEqual(before, std.c.fcntl(duplicate, std.c.F.GETFL));
}

test "broken pump sink reports a write failure" {
    const signals = process.Signals.init();
    defer signals.deinit();
    const p = try pair();
    _ = std.c.close(p[1]);
    defer _ = std.c.close(p[0]);
    var streams = [_]pump.Stream{.{ .source = .{ .bytes = "broken" }, .sink = p[0] }};
    try std.testing.expectError(error.WriteFailed, pump.run(std.testing.io, &streams));
}

fn expectClosed(fd: c_int) !void {
    try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(fd, std.c.F.GETFD));
    try std.testing.expectEqual(std.c.E.BADF, std.c.errno(-1));
}
fn closeIfOpen(fd: c_int) void {
    if (std.c.fcntl(fd, std.c.F.GETFD) >= 0) _ = std.c.close(fd);
}

test "owned close sinks are closed on early initialization failure" {
    const first = try pair();
    const after_invalid = try pair();
    _ = std.c.close(first[1]);
    _ = std.c.close(after_invalid[0]);
    defer closeIfOpen(first[0]);
    defer closeIfOpen(after_invalid[1]);
    var streams = [_]pump.Stream{
        .{ .source = .{ .bytes = "" }, .sink = first[0], .finish = .close },
        .{ .source = .{ .bytes = "" }, .sink = -1 },
        .{ .source = .{ .bytes = "" }, .sink = after_invalid[1], .finish = .close },
    };
    try std.testing.expectError(error.FcntlFailed, pump.run(std.testing.io, &streams));
    try expectClosed(first[0]);
    // Initialization failed before this valid owned sink was visited.
    try expectClosed(after_invalid[1]);
}

test "owned close sinks are closed when a write fails" {
    const signals = process.Signals.init();
    defer signals.deinit();
    const broken = try pair();
    _ = std.c.close(broken[1]);
    defer closeIfOpen(broken[0]);
    const other = try pair();
    defer closeIfOpen(other[1]);
    defer _ = std.c.close(other[0]);
    var streams = [_]pump.Stream{
        .{ .source = .{ .bytes = "broken" }, .sink = broken[0], .finish = .close },
        .{ .source = .{ .bytes = "" }, .sink = other[1], .finish = .close },
    };
    try std.testing.expectError(error.WriteFailed, pump.run(std.testing.io, &streams));
    try expectClosed(broken[0]);
    try expectClosed(other[1]);
}

test "rejected EPIPE input does not stop another output stream" {
    const signals = process.Signals.init();
    defer signals.deinit();
    const rejected = try pair();
    _ = std.c.close(rejected[1]);
    defer _ = std.c.close(rejected[0]);
    const accepted = try pair();
    defer _ = std.c.close(accepted[0]);
    defer closeIfOpen(accepted[1]);
    const message = "independent output still delivered";
    var streams = [_]pump.Stream{
        .{ .source = .{ .bytes = "peer rejected this" }, .sink = rejected[0], .drain_on_broken_pipe = true },
        .{ .source = .{ .bytes = message }, .sink = accepted[1], .finish = .close },
    };
    try pump.run(std.testing.io, &streams);
    try std.testing.expect(streams[0].rejected);
    var received: [message.len]u8 = undefined;
    try std.testing.expectEqual(@as(isize, message.len), std.c.read(accepted[0], received[0..].ptr, received.len));
    try std.testing.expectEqualSlices(u8, message, &received);
    try expectClosed(accepted[1]);
}

test "interruption cancels pending operations, closes owned sinks, and restores flags" {
    const source_a = try pair();
    const source_b = try pair();
    const sink_owned = try pair();
    const sink_borrowed = try pair();
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = std.c.alarm(15);
        _ = std.c.close(source_a[0]);
        _ = std.c.close(source_b[0]);
        _ = std.c.close(sink_owned[0]);
        _ = std.c.close(sink_borrowed[0]);
        const original_flags = std.c.fcntl(sink_borrowed[1], std.c.F.GETFL);
        if (original_flags < 0) std.process.exit(2);
        const signals = process.Signals.init();
        var streams = [_]pump.Stream{
            .{ .source = .{ .fd = source_a[1] }, .sink = sink_owned[1], .finish = .close },
            .{ .source = .{ .fd = source_b[1] }, .sink = sink_borrowed[1] },
        };
        if (pump.run(std.testing.io, &streams)) |_| {
            signals.deinit();
            std.process.exit(3);
        } else |err| {
            if (err != error.Interrupted) {
                signals.deinit();
                std.process.exit(4);
            }
        }
        const closed = std.c.fcntl(sink_owned[1], std.c.F.GETFD) < 0 and std.c.errno(-1) == .BADF;
        const restored = std.c.fcntl(sink_borrowed[1], std.c.F.GETFL) == original_flags;
        signals.deinit();
        std.process.exit(if (closed and restored) 0 else 5);
    }
    defer cleanupChild(pid);
    // Parent only needs its signal target; closing child-side descriptors also
    // ensures the pending reads cannot complete through an inherited writer.
    _ = std.c.close(source_a[1]);
    _ = std.c.close(source_b[1]);
    _ = std.c.close(sink_owned[1]);
    _ = std.c.close(sink_borrowed[1]);
    defer _ = std.c.close(source_a[0]);
    defer _ = std.c.close(source_b[0]);
    defer _ = std.c.close(sink_owned[0]);
    defer _ = std.c.close(sink_borrowed[0]);
    std.Io.sleep(std.testing.io, .fromMilliseconds(150), .awake) catch {};
    if (std.c.kill(pid, .INT) != 0) return error.SignalFailed;
    try waitOk(pid);
}

test "initialization failure restores flags on sinks sharing an OFD" {
    const p = try pair();
    defer _ = std.c.close(p[0]);
    defer _ = std.c.close(p[1]);
    const duplicate = std.c.dup(p[0]);
    try std.testing.expect(duplicate >= 0);
    defer _ = std.c.close(duplicate);
    const before = std.c.fcntl(p[0], std.c.F.GETFL);
    try std.testing.expect(before >= 0);
    var streams = [_]pump.Stream{
        .{ .source = .{ .bytes = "" }, .sink = p[0] },
        .{ .source = .{ .bytes = "" }, .sink = duplicate },
        .{ .source = .{ .bytes = "" }, .sink = -1 },
    };
    try std.testing.expectError(error.FcntlFailed, pump.run(std.testing.io, &streams));
    try std.testing.expectEqual(before, std.c.fcntl(p[0], std.c.F.GETFL));
    try std.testing.expectEqual(before, std.c.fcntl(duplicate, std.c.F.GETFL));
}
