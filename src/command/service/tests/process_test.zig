const std = @import("std");
const process = @import("../process.zig");
test "startup release returns failure when the supervisor closes its control pipe" {
    const io = std.testing.io;
    var startup: process.Startup = .{ .io = io, .child = try std.process.spawn(io, .{
        .argv = &.{ @import("test_options").fixture, "startup-control-closed" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) };
    defer _ = startup.finish(false);
    var buffer: [8]u8 = undefined;
    var report = startup.child.stdout.?.readerStreaming(io, &buffer);
    try std.testing.expectEqual(@as(u8, 'x'), try report.interface.takeByte());
    // Exercise finish without an enclosing signal scope. Its failed write must
    // report failure, not terminate the connector with SIGPIPE.
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 }, &previous);
    defer std.posix.sigaction(.PIPE, &previous, null);
    try std.testing.expect(!startup.finish(true));
    try std.testing.expect(startup.child.id == null);
    try std.testing.expect(startup.child.stdin == null);
    try std.testing.expect(startup.child.stdout == null);
}

test "nested signal scopes share a wake notification" {
    const posix = std.posix;
    const outer = process.Signals.init();
    defer outer.deinit();
    const fd = process.wakeFd();
    try std.testing.expect(fd >= 0);
    {
        const inner = process.Signals.init();
        defer inner.deinit();
        try std.testing.expectEqual(fd, process.wakeFd());
    }
    try std.testing.expectEqual(fd, process.wakeFd());
    try std.posix.kill(@intCast(posix.system.getpid()), .CHLD);
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 1), @as(c_int, @intCast(try std.posix.poll(&fds, 1000))));
    process.drainWake();
    fds[0].revents = 0;
    try std.testing.expectEqual(@as(c_int, 0), @as(c_int, @intCast(try std.posix.poll(&fds, 0))));
}

test "interrupt wait blocks while idle and ignores child notifications" {
    const posix = std.posix;
    const io = std.testing.io;
    const scope = process.Signals.init();
    defer scope.deinit();

    const Waiter = struct {
        result: std.atomic.Value(u8) = .init(0),

        fn run(self: *@This(), thread_io: std.Io) void {
            var result: u8 = 0;
            process.awaitInterrupt(thread_io) catch |err| {
                result = if (err == error.Interrupted) 1 else 2;
            };
            self.result.store(result, .release);
        }
    };
    var waiter: Waiter = .{};
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{ &waiter, io });
    var joined = false;
    defer {
        if (!joined) {
            posix.kill(@intCast(posix.system.getpid()), .TERM) catch {};
            thread.join();
        }
    }
    const before = std.Io.Clock.now(.cpu_process, io).nanoseconds;
    std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
    const cpu = std.Io.Clock.now(.cpu_process, io).nanoseconds - before;
    try std.testing.expect(cpu < 60 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u8, 0), waiter.result.load(.acquire));

    try posix.kill(@intCast(posix.system.getpid()), .CHLD);
    std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    try std.testing.expectEqual(@as(u8, 0), waiter.result.load(.acquire));
    try posix.kill(@intCast(posix.system.getpid()), .TERM);
    thread.join();
    joined = true;
    try std.testing.expectEqual(@as(u8, 1), waiter.result.load(.acquire));
}

test "signal scope restores the complete previous action" {
    const posix = std.posix;
    var previous: posix.Sigaction = undefined;
    var custom: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    posix.sigaddset(&custom.mask, .USR1);
    posix.sigaction(.INT, &custom, &previous);
    defer posix.sigaction(.INT, &previous, null);
    var expected: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &expected);
    {
        const signals = process.Signals.init();
        defer signals.deinit();
        var installed: posix.Sigaction = undefined;
        posix.sigaction(.INT, null, &installed);
        try std.testing.expect(installed.handler.handler != posix.SIG.IGN);
    }
    var restored: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &restored);
    try std.testing.expectEqual(expected.handler.handler, restored.handler.handler);
    try std.testing.expectEqual(expected.flags, restored.flags);
    try std.testing.expect(posix.sigismember(&restored.mask, .USR1));
}
