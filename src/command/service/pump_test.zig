const std = @import("std");
const pump = @import("pump.zig");
const process = @import("process.zig");
const linux = std.os.linux;
const is_linux = @import("builtin").os.tag == .linux;

const nonblock: c_int = if (is_linux) @bitCast(linux.O{ .NONBLOCK = true }) else @bitCast(std.c.O{ .NONBLOCK = true });
const getfl: c_int = if (is_linux) linux.F.GETFL else std.c.F.GETFL;
const setfl: c_int = if (is_linux) linux.F.SETFL else std.c.F.SETFL;
const getfd: c_int = if (is_linux) linux.F.GETFD else std.c.F.GETFD;

fn pair() ![2]c_int {
    var fds: [2]c_int = undefined;
    if (is_linux) {
        const raw = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds);
        if (linux.errno(raw) != .SUCCESS) return error.SocketpairFailed;
    } else if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketpairFailed;
    return fds;
}
fn closeParent(fds: [2]c_int) void {
    std.Io.Threaded.closeFd(fds[0]); // spawnPump already closed the parent's inherited child end.
}
fn spawnPump(a: [2]c_int, b: [2]c_int) !c_int {
    const pid: c_int = if (is_linux) blk: {
        const raw = linux.fork();
        if (linux.errno(raw) != .SUCCESS) break :blk -1;
        break :blk @intCast(raw);
    } else std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        if (is_linux) {
            const timer = linux.itimerspec{
                .it_interval = .{ .sec = 0, .nsec = 0 },
                .it_value = .{ .sec = 20, .nsec = 0 },
            };
            _ = linux.setitimer(@backingInt(linux.ITIMER.REAL), &timer, null);
        } else {
            _ = std.c.alarm(20);
        }
        std.Io.Threaded.closeFd(a[0]);
        std.Io.Threaded.closeFd(b[0]);
        var streams = [_]pump.Stream{
            .{ .source = .{ .fd = a[1] }, .sink = b[1], .finish = .half_close },
            .{ .source = .{ .fd = b[1] }, .sink = a[1], .finish = .half_close },
        };
        pump.run(std.testing.io, &streams) catch std.process.exit(2);
        std.process.exit(0);
    }
    std.Io.Threaded.closeFd(a[1]);
    std.Io.Threaded.closeFd(b[1]);
    return pid;
}
fn cleanupChild(pid: c_int) void {
    var status: c_int = 0;
    const result: isize = if (is_linux) @bitCast(linux.waitpid(pid, &status, 1)) else std.c.waitpid(pid, &status, 1);
    if (result == pid or result < 0) return; // Already exited/reaped.
    std.posix.kill(pid, .KILL) catch {};
    while (true) {
        const waited: isize = if (is_linux) @bitCast(linux.waitpid(pid, &status, 0)) else std.c.waitpid(pid, &status, 0);
        if (waited >= 0) break;
        if (is_linux) {
            if (linux.errno(@as(usize, @bitCast(waited))) != .INTR) break;
        } else if (std.c.errno(-1) != .INTR) break;
    }
}
fn waitOk(pid: c_int) !void {
    var status: c_int = 0;
    const waited: isize = if (is_linux) @bitCast(linux.waitpid(pid, &status, 0)) else std.c.waitpid(pid, &status, 0);
    if (waited != pid or status != 0) return error.ChildFailed;
}
fn nonblocking(fd: c_int) !void {
    const flags: c_int = if (is_linux) blk: {
        const raw = linux.fcntl(fd, getfl, 0);
        if (linux.errno(raw) != .SUCCESS) return error.FcntlFailed;
        break :blk @intCast(raw);
    } else std.c.fcntl(fd, getfl);
    if (flags < 0) return error.FcntlFailed;
    const result: c_int = if (is_linux) blk: {
        const raw = linux.fcntl(fd, setfl, @intCast(flags | nonblock));
        break :blk if (linux.errno(raw) == .SUCCESS) 0 else -1;
    } else std.c.fcntl(fd, setfl, flags | nonblock);
    if (result < 0) return error.FcntlFailed;
}
fn smallSendBuffer(fd: c_int) !void {
    const size: c_int = 4096;
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, std.mem.asBytes(&size)) catch return error.SetsockoptFailed;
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
        const ready = std.posix.poll(&fds, 3000) catch return error.ExchangeTimeout;
        if (ready == 0) return error.ExchangeTimeout;
        for (0..4) |i| {
            const events: i16 = if (i % 2 == 0) 4 else 1;
            if (fds[i].revents & events == 0) continue;
            const fd = if (i < 2) a else b;
            const sending = i % 2 == 0;
            const pos = if (i < 2) (if (sending) &sent_a else &got_a) else (if (sending) &sent_b else &got_b);
            const buffer = if (sending) outgoing else incoming;
            const size = @min(buffer.len - pos.*, 4096);
            const n: usize = if (sending) blk: {
                if (is_linux) {
                    const raw = linux.write(fd, outgoing[pos.*..][0..size].ptr, size);
                    const err = linux.errno(raw);
                    if (err == .AGAIN or err == .INTR) continue;
                    if (err != .SUCCESS) return error.ExchangeIoFailed;
                    break :blk raw;
                }
                const written = std.c.write(fd, outgoing[pos.*..][0..size].ptr, size);
                if (written < 0) return error.ExchangeIoFailed;
                break :blk @intCast(written);
            } else std.posix.read(fd, incoming[pos.*..][0..size]) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return error.ExchangeIoFailed,
            };
            if (n == 0) return error.ExchangeUnexpectedEof;
            if (!sending) try std.testing.expectEqualSlices(u8, outgoing[pos.*..][0..n], incoming[pos.*..][0..n]);
            pos.* += n;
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
    std.testing.io.vtable.netShutdown(std.testing.io.userdata, a[0], .send) catch {};
    std.testing.io.vtable.netShutdown(std.testing.io.userdata, b[0], .send) catch {};
    try waitOk(pid);
}

test "request EOF permits a delayed response" {
    const a = try pair();
    const b = try pair();
    const pid = try spawnPump(a, b);
    defer cleanupChild(pid);
    defer closeParent(a);
    defer closeParent(b);
    std.testing.io.vtable.netShutdown(std.testing.io.userdata, a[0], .send) catch {};
    std.Io.sleep(std.testing.io, .fromMicroseconds(100_000), .awake) catch {};
    const message = "delayed response after request EOF";
    const written = if (is_linux) blk: {
        const raw = linux.write(b[0], message.ptr, message.len);
        if (linux.errno(raw) != .SUCCESS) return error.ExchangeIoFailed;
        break :blk raw;
    } else @as(usize, @intCast(std.c.write(b[0], message.ptr, message.len)));
    try std.testing.expectEqual(@as(usize, message.len), written);
    std.testing.io.vtable.netShutdown(std.testing.io.userdata, b[0], .send) catch {};
    var result: [message.len]u8 = undefined;
    var offset: usize = 0;
    while (offset < result.len) {
        const n = std.posix.read(a[0], result[offset..]) catch return error.ExchangeReadFailed;
        if (n == 0) return error.ExchangeReadFailed;
        offset += n;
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
        const ready = std.posix.poll(&fds, 3000) catch return error.ExchangeTimeout;
        if (ready == 0) return error.ExchangeTimeout;
        for (0..2) |i| {
            if (fds[i].revents & (if (i == 0) @as(i16, 4) else @as(i16, 1)) == 0) continue;
            const pos = if (i == 0) &sent else &got;
            const buffer = if (i == 0) payload else received;
            const fd = if (i == 0) input else output;
            const count = @min(buffer.len - pos.*, 4096);
            if (i == 0) {
                if (is_linux) {
                    const raw = linux.write(fd, payload[pos.*..][0..count].ptr, count);
                    const err = linux.errno(raw);
                    if (err == .INTR or err == .AGAIN) continue;
                    if (err != .SUCCESS) return error.ExchangeIoFailed;
                    if (raw == 0) return error.ExchangeIoFailed;
                    pos.* += raw;
                } else {
                    const n = std.c.write(fd, payload[pos.*..][0..count].ptr, count);
                    if (n <= 0) return error.ExchangeIoFailed;
                    pos.* += @intCast(n);
                }
            } else {
                const n = std.posix.read(fd, received[pos.*..][0..count]) catch |err| switch (err) {
                    error.WouldBlock => continue,
                    else => return error.ExchangeIoFailed,
                };
                if (n == 0) return error.ExchangeIoFailed;
                pos.* += n;
            }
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
    std.testing.io.vtable.netShutdown(std.testing.io.userdata, b[0], .send) catch {}; // End the response source while requests continue on A.
    const payload = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(payload);
    const received = try std.testing.allocator.alloc(u8, payload.len);
    defer std.testing.allocator.free(received);
    @memset(payload, 0x6d);
    try exchangeOne(a[0], b[0], payload, received);
    std.testing.io.vtable.netShutdown(std.testing.io.userdata, a[0], .send) catch {};
    try waitOk(pid);
}

test "pump restores status flags across sinks sharing an OFD" {
    const p = try pair();
    defer {
        std.Io.Threaded.closeFd(p[0]);
        std.Io.Threaded.closeFd(p[1]);
    }
    const duplicate: c_int = if (is_linux) blk: {
        const raw = linux.dup(p[0]);
        if (linux.errno(raw) != .SUCCESS) break :blk -1;
        break :blk @intCast(raw);
    } else std.c.dup(p[0]);
    try std.testing.expect(duplicate >= 0);
    defer std.Io.Threaded.closeFd(duplicate);
    const before: c_int = if (is_linux) blk: {
        const raw = linux.fcntl(p[0], getfl, 0);
        if (linux.errno(raw) != .SUCCESS) break :blk -1;
        break :blk @intCast(raw);
    } else std.c.fcntl(p[0], getfl);
    try std.testing.expect(before >= 0);
    var streams = [_]pump.Stream{
        .{ .source = .{ .bytes = "" }, .sink = p[0] },
        .{ .source = .{ .bytes = "" }, .sink = duplicate },
    };
    try pump.run(std.testing.io, &streams);
    try std.testing.expectEqual(before, (if (is_linux) blk: {
        const raw = linux.fcntl(p[0], getfl, 0);
        break :blk if (linux.errno(raw) == .SUCCESS) @as(c_int, @intCast(raw)) else -1;
    } else std.c.fcntl(p[0], getfl)));
    try std.testing.expectEqual(before, (if (is_linux) blk: {
        const raw = linux.fcntl(duplicate, getfl, 0);
        break :blk if (linux.errno(raw) == .SUCCESS) @as(c_int, @intCast(raw)) else -1;
    } else std.c.fcntl(duplicate, getfl)));
}

test "broken pump sink reports a write failure" {
    const signals = process.Signals.init();
    defer signals.deinit();
    const p = try pair();
    std.Io.Threaded.closeFd(p[1]);
    defer std.Io.Threaded.closeFd(p[0]);
    var streams = [_]pump.Stream{.{ .source = .{ .bytes = "broken" }, .sink = p[0] }};
    try std.testing.expectError(error.WriteFailed, pump.run(std.testing.io, &streams));
}

fn expectClosed(fd: c_int) !void {
    try std.testing.expect((if (is_linux) blk: {
        const raw = linux.fcntl(fd, getfd, 0);
        break :blk if (linux.errno(raw) == .SUCCESS) @as(c_int, @intCast(raw)) else -1;
    } else std.c.fcntl(fd, getfd)) < 0);
}
fn closeIfOpen(fd: c_int) void {
    if ((if (is_linux) blk: {
        const raw = linux.fcntl(fd, getfd, 0);
        break :blk if (linux.errno(raw) == .SUCCESS) @as(c_int, @intCast(raw)) else -1;
    } else std.c.fcntl(fd, getfd)) >= 0) std.Io.Threaded.closeFd(fd);
}

test "owned close sinks are closed on early initialization failure" {
    const first = try pair();
    const after_invalid = try pair();
    std.Io.Threaded.closeFd(first[1]);
    std.Io.Threaded.closeFd(after_invalid[0]);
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
    std.Io.Threaded.closeFd(broken[1]);
    defer closeIfOpen(broken[0]);
    const other = try pair();
    defer closeIfOpen(other[1]);
    defer std.Io.Threaded.closeFd(other[0]);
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
    std.Io.Threaded.closeFd(rejected[1]);
    defer std.Io.Threaded.closeFd(rejected[0]);
    const accepted = try pair();
    defer std.Io.Threaded.closeFd(accepted[0]);
    defer closeIfOpen(accepted[1]);
    const message = "independent output still delivered";
    var streams = [_]pump.Stream{
        .{ .source = .{ .bytes = "peer rejected this" }, .sink = rejected[0], .drain_on_broken_pipe = true },
        .{ .source = .{ .bytes = message }, .sink = accepted[1], .finish = .close },
    };
    try pump.run(std.testing.io, &streams);
    try std.testing.expect(streams[0].rejected);
    var received: [message.len]u8 = undefined;
    try std.testing.expectEqual(@as(usize, message.len), try std.posix.read(accepted[0], &received));
    try std.testing.expectEqualSlices(u8, message, &received);
    try expectClosed(accepted[1]);
}

test "interruption cancels pending operations, closes owned sinks, and restores flags" {
    const source_a = try pair();
    const source_b = try pair();
    const sink_owned = try pair();
    const sink_borrowed = try pair();
    const pid: c_int = if (is_linux) blk: {
        const raw = linux.fork();
        if (linux.errno(raw) != .SUCCESS) break :blk -1;
        break :blk @intCast(raw);
    } else std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        if (is_linux) {
            const timer = linux.itimerspec{
                .it_interval = .{ .sec = 0, .nsec = 0 },
                .it_value = .{ .sec = 15, .nsec = 0 },
            };
            _ = linux.setitimer(@backingInt(linux.ITIMER.REAL), &timer, null);
        } else {
            _ = std.c.alarm(15);
        }
        std.Io.Threaded.closeFd(source_a[0]);
        std.Io.Threaded.closeFd(source_b[0]);
        std.Io.Threaded.closeFd(sink_owned[0]);
        std.Io.Threaded.closeFd(sink_borrowed[0]);
        const original_flags = (if (is_linux) blk: {
            const raw = linux.fcntl(sink_borrowed[1], getfl, 0);
            break :blk if (linux.errno(raw) == .SUCCESS) @as(c_int, @intCast(raw)) else -1;
        } else std.c.fcntl(sink_borrowed[1], getfl));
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
        const closed = if (is_linux)
            linux.errno(linux.fcntl(sink_owned[1], getfd, 0)) == .BADF
        else
            std.c.fcntl(sink_owned[1], getfd) < 0 and std.c.errno(-1) == .BADF;
        const restored = (if (is_linux) blk: {
            const raw = linux.fcntl(sink_borrowed[1], getfl, 0);
            break :blk if (linux.errno(raw) == .SUCCESS) @as(c_int, @intCast(raw)) else -1;
        } else std.c.fcntl(sink_borrowed[1], getfl)) == original_flags;
        signals.deinit();
        std.process.exit(if (closed and restored) 0 else 5);
    }
    defer cleanupChild(pid);
    // Parent only needs its signal target; closing child-side descriptors also
    // ensures the pending reads cannot complete through an inherited writer.
    std.Io.Threaded.closeFd(source_a[1]);
    std.Io.Threaded.closeFd(source_b[1]);
    std.Io.Threaded.closeFd(sink_owned[1]);
    std.Io.Threaded.closeFd(sink_borrowed[1]);
    defer std.Io.Threaded.closeFd(source_a[0]);
    defer std.Io.Threaded.closeFd(source_b[0]);
    defer std.Io.Threaded.closeFd(sink_owned[0]);
    defer std.Io.Threaded.closeFd(sink_borrowed[0]);
    std.Io.sleep(std.testing.io, .fromMilliseconds(150), .awake) catch {};
    std.posix.kill(pid, .INT) catch return error.SignalFailed;
    try waitOk(pid);
}

test "initialization failure restores flags on sinks sharing an OFD" {
    const p = try pair();
    defer std.Io.Threaded.closeFd(p[0]);
    defer std.Io.Threaded.closeFd(p[1]);
    const duplicate: c_int = if (is_linux) blk: {
        const raw = linux.dup(p[0]);
        if (linux.errno(raw) != .SUCCESS) break :blk -1;
        break :blk @intCast(raw);
    } else std.c.dup(p[0]);
    try std.testing.expect(duplicate >= 0);
    defer std.Io.Threaded.closeFd(duplicate);
    const before = (if (is_linux) blk: {
        const raw = linux.fcntl(p[0], getfl, 0);
        break :blk if (linux.errno(raw) == .SUCCESS) @as(c_int, @intCast(raw)) else -1;
    } else std.c.fcntl(p[0], getfl));
    try std.testing.expect(before >= 0);
    var streams = [_]pump.Stream{
        .{ .source = .{ .bytes = "" }, .sink = p[0] },
        .{ .source = .{ .bytes = "" }, .sink = duplicate },
        .{ .source = .{ .bytes = "" }, .sink = -1 },
    };
    try std.testing.expectError(error.FcntlFailed, pump.run(std.testing.io, &streams));
    try std.testing.expectEqual(before, (if (is_linux) blk: {
        const raw = linux.fcntl(p[0], getfl, 0);
        break :blk if (linux.errno(raw) == .SUCCESS) @as(c_int, @intCast(raw)) else -1;
    } else std.c.fcntl(p[0], getfl)));
    try std.testing.expectEqual(before, (if (is_linux) blk: {
        const raw = linux.fcntl(duplicate, getfl, 0);
        break :blk if (linux.errno(raw) == .SUCCESS) @as(c_int, @intCast(raw)) else -1;
    } else std.c.fcntl(duplicate, getfl)));
}
