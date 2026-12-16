const std = @import("std");
const process = @import("process.zig");
const Invocation = @import("../../command_input_test.zig").Invocation;

// Introspection used only by the detachment test; Zig 0.17 has no bindings.
extern "c" fn getpgid(c_int) c_int;
extern "c" fn getsid(c_int) c_int;

const read_only: std.c.O = .{ .ACCMODE = .RDONLY };

fn markerPid(path: [*:0]const u8) !?c_int {
    const fd = std.c.open(path, read_only);
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var buf: [32]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    const text = buf[0..@intCast(n)];
    const end = std.mem.indexOfScalar(u8, text, ' ') orelse return null;
    return try std.fmt.parseInt(c_int, text[0..end], 10);
}

test "Startup.finish(true) hands off a detached service without pipeline descriptors" {
    const gpa = std.testing.allocator;
    const path = try @import("../../test_tmp.zig").make(gpa, std.testing.io, "m8-service-process");
    defer {
        std.Io.Dir.cwd().deleteTree(std.testing.io, path) catch {};
        gpa.free(path);
    }
    const marker = try std.fmt.allocPrintSentinel(gpa, "{s}/ready", .{path}, 0);
    defer gpa.free(marker);
    const script =
        "IFS= read -r endpoint || exit 10; if IFS= read -r extra; then exit 11; fi; " ++
        "[ \"$endpoint\" = /no-named-socket-test ] || exit 12; " ++
        "printf '%s %s\\n' \"$$\" \"$endpoint\" > \"$1\" || exit 13; exec sleep 30";
    const marker_z: [*:0]const u8 = marker;

    var output: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&output));
    const connector = std.c.fork();
    try std.testing.expect(connector >= 0);
    if (connector == 0) {
        _ = std.c.close(output[0]);
        if (std.c.dup2(output[1], 1) < 0 or std.c.dup2(output[1], 2) < 0) std.c._exit(20);
        _ = std.c.close(output[1]);
        var invocation = Invocation.init() catch std.c._exit(21);
        var ctx = invocation.ctx(&.{}, null);
        ctx.self = @import("test_options").launcher;
        var startup = process.launch(ctx, &.{ "/bin/sh", "-c", script, "service-test", marker }, &invocation.env, "/no-named-socket-test") catch std.c._exit(22);
        startup.checkAlive() catch std.c._exit(23);
        if (!startup.finish(true)) std.c._exit(24);
        invocation.deinit();
        std.c._exit(0);
    }
    _ = std.c.close(output[1]);
    var status: c_int = 0;
    var connector_reaped = false;
    var service_pid: ?c_int = null;
    defer {
        if (service_pid) |pid| {
            _ = std.c.kill(-pid, .KILL);
            _ = std.c.kill(pid, .KILL);
        }
        if (!connector_reaped) {
            _ = std.c.kill(connector, .KILL);
            _ = std.c.waitpid(connector, &status, 0);
        }
        _ = std.c.close(output[0]);
    }

    // Both readiness and connector exit are deadline-bounded. Readiness is a
    // marker emitted only after the child consumed the endpoint line and EOF.
    var exited = false;
    for (0..500) |_| {
        service_pid = try markerPid(marker_z);
        if (!connector_reaped) {
            const result = std.c.waitpid(connector, &status, 1);
            if (result == connector) {
                connector_reaped = true;
                exited = true;
            } else if (result < 0) return error.ConnectorWaitFailed;
        }
        if (service_pid != null and exited) break;
        std.Io.sleep(std.testing.io, .fromMicroseconds(10_000), .awake) catch {};
    }
    try std.testing.expect(exited);
    try std.testing.expectEqual(@as(c_int, 0), status);
    const pid = service_pid orelse return error.ServiceReadinessTimeout;
    try std.testing.expectEqual(pid, getpgid(pid));
    try std.testing.expect(getsid(pid) > 0);
    try std.testing.expect(getsid(pid) != getsid(0));
    try std.testing.expect(getsid(pid) != pid); // Not a session leader able to acquire a terminal.
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(pid, @fromBackingInt(@intCast(0))));

    // EOF proves no surviving launcher/service retained the initiating pipe.
    var fds = [_]std.posix.pollfd{.{ .fd = output[0], .events = 1, .revents = 0 }};
    try std.testing.expect(std.c.poll(&fds, 1, 3000) > 0);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), std.c.read(output[0], &byte, 1));
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(pid, @fromBackingInt(@intCast(0))));
}

test "startup release returns failure when the supervisor closes its control pipe" {
    const io = std.testing.io;
    var startup: process.Startup = .{ .io = io, .child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec 0<&-; printf x" },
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

test "nested signal scopes share a nonblocking close-on-exec wake pipe" {
    const posix = std.posix;
    const outer = process.Signals.init();
    defer outer.deinit();
    const fd = process.wakeFd();
    try std.testing.expect(fd >= 0);
    const descriptor_flags = std.c.fcntl(fd, std.c.F.GETFD);
    const status_flags = std.c.fcntl(fd, std.c.F.GETFL);
    try std.testing.expect((descriptor_flags & @as(c_int, std.c.FD_CLOEXEC)) != 0);
    try std.testing.expect((status_flags & @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }))) != 0);
    {
        const inner = process.Signals.init();
        defer inner.deinit();
        try std.testing.expectEqual(fd, process.wakeFd());
    }
    try std.testing.expectEqual(fd, process.wakeFd());
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(std.c.getpid(), .CHLD));
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&fds, 1, 1000));
    process.drainWake();
    fds[0].revents = 0;
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&fds, 1, 0));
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

test "forked signal scope resets through afterForkChild and cleans up boundedly" {
    const posix = std.posix;
    var expected_int: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &expected_int);

    const parent_scope = process.Signals.init();
    defer parent_scope.deinit();
    try std.testing.expect(process.wakeFd() >= 0);

    var child: c_int = -1;
    var reaped = false;
    defer {
        if (child > 0 and !reaped) {
            _ = std.c.kill(child, .KILL);
            var status: c_int = 0;
            while (std.c.waitpid(child, &status, 0) < 0 and std.c.errno(@as(c_int, -1)) == .INTR) {}
        }
    }

    child = std.c.fork();
    try std.testing.expect(child >= 0);
    if (child == 0) {
        process.afterForkChild();
        if (process.wakeFd() != -1) std.c._exit(10);

        var restored: posix.Sigaction = undefined;
        posix.sigaction(.INT, null, &restored);
        if (restored.handler.handler != expected_int.handler.handler or restored.flags != expected_int.flags) std.c._exit(11);

        const child_scope = process.Signals.init();
        if (process.wakeFd() < 0) std.c._exit(12);
        child_scope.deinit();
        if (process.wakeFd() != -1) std.c._exit(13);
        posix.sigaction(.INT, null, &restored);
        if (restored.handler.handler != expected_int.handler.handler or restored.flags != expected_int.flags) std.c._exit(14);
        std.c._exit(0);
    }

    var status: c_int = 0;
    var exited = false;
    // A wedged child must not hang the test suite. The defer above kills and
    // reaps it on timeout or any assertion failure.
    for (0..200) |_| {
        const result = std.c.waitpid(child, &status, std.c.W.NOHANG);
        if (result == child) {
            reaped = true;
            exited = true;
            break;
        }
        if (result < 0 and std.c.errno(@as(c_int, -1)) != .INTR) return error.ChildWaitFailed;
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(exited);
    try std.testing.expect(std.c.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u32, 0), std.c.W.EXITSTATUS(@bitCast(status)));
    try std.testing.expect(process.wakeFd() >= 0);
    process.drainWake();
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(std.c.getpid(), .CHLD));
    var ready = posix.pollfd{ .fd = process.wakeFd(), .events = posix.POLL.IN, .revents = 0 };
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(@ptrCast(&ready), 1, 1000));
    process.drainWake();
}
