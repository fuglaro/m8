const std = @import("std");
const process = @import("process.zig");
const Invocation = @import("../../command_input_test.zig").Invocation;

const builtin = @import("builtin");
const linux = std.os.linux;

// These session queries predate std.posix wrappers in Zig 0.17.1.
fn processGroup(pid: c_int) !c_int {
    if (builtin.os.tag == .linux) {
        const raw = linux.getpgid(pid);
        if (linux.errno(raw) != .SUCCESS) return error.ProcessGroupQueryFailed;
        return @intCast(raw);
    }
    return getpgid(pid);
}
fn session(pid: c_int) !c_int {
    if (builtin.os.tag == .linux) {
        const raw = linux.getsid(pid);
        if (linux.errno(raw) != .SUCCESS) return error.SessionQueryFailed;
        return @intCast(raw);
    }
    return getsid(pid);
}

extern "c" fn getpgid(c_int) c_int;
extern "c" fn getsid(c_int) c_int;

// These process primitives have no std.posix wrapper in Zig 0.17.1.
fn exitChild(code: c_int) noreturn {
    if (builtin.os.tag == .linux) linux.exit(code);
    std.c._exit(code);
}

fn waitFlagsNoHang() u32 {
    return if (builtin.os.tag == .linux) linux.W.NOHANG else std.c.W.NOHANG;
}

fn waitChild(pid: c_int, status: *c_int, flags: u32) error{ Interrupted, WaitFailed }!c_int {
    if (builtin.os.tag == .linux) {
        const raw = linux.waitpid(pid, status, flags);
        return switch (linux.errno(raw)) {
            .SUCCESS => @intCast(raw),
            .INTR => error.Interrupted,
            else => error.WaitFailed,
        };
    }
    const result = std.c.waitpid(pid, status, @intCast(flags));
    if (result >= 0) return result;
    return if (std.c.errno(-1) == .INTR) error.Interrupted else error.WaitFailed;
}
fn markerPid(path: [*:0]const u8) !?c_int {
    const fd = std.posix.openatZ(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0) catch return null;
    defer std.Io.Threaded.closeFd(fd);
    var buf: [32]u8 = undefined;
    const n = std.posix.read(fd, buf[0..]) catch return null;
    if (n == 0) return null;
    const text = buf[0..n];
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

    const output = try std.Io.Threaded.pipe2(.{});
    const connector: c_int = if (builtin.os.tag == .linux) blk: {
        const raw = linux.fork();
        if (linux.errno(raw) != .SUCCESS) break :blk -1;
        break :blk @intCast(raw);
    } else std.c.fork();
    try std.testing.expect(connector >= 0);
    if (connector == 0) {
        std.Io.Threaded.closeFd(output[0]);
        std.Io.Threaded.dup2(output[1], 1) catch exitChild(20);
        std.Io.Threaded.dup2(output[1], 2) catch exitChild(20);
        std.Io.Threaded.closeFd(output[1]);
        var invocation = Invocation.init() catch exitChild(21);
        var ctx = invocation.ctx(&.{}, null);
        ctx.self = @import("test_options").launcher;
        var startup = process.launch(ctx, &.{ "/bin/sh", "-c", script, "service-test", marker }, &invocation.env, "/no-named-socket-test") catch exitChild(22);
        startup.checkAlive() catch exitChild(23);
        if (!startup.finish(true)) exitChild(24);
        invocation.deinit();
        exitChild(0);
    }
    std.Io.Threaded.closeFd(output[1]);
    var status: c_int = 0;
    var connector_reaped = false;
    var service_pid: ?c_int = null;
    defer {
        if (service_pid) |pid| {
            std.posix.kill(-pid, .KILL) catch {};
            std.posix.kill(pid, .KILL) catch {};
        }
        if (!connector_reaped) {
            std.posix.kill(connector, .KILL) catch {};
            while (true) {
                _ = waitChild(connector, &status, 0) catch |err| {
                    if (err == error.Interrupted) continue;
                    break;
                };
                break;
            }
        }
        std.Io.Threaded.closeFd(output[0]);
    }

    // Both readiness and connector exit are deadline-bounded. Readiness is a
    // marker emitted only after the child consumed the endpoint line and EOF.
    var exited = false;
    for (0..500) |_| {
        service_pid = try markerPid(marker_z);
        if (!connector_reaped) {
            const result = waitChild(connector, &status, waitFlagsNoHang()) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WaitFailed => return error.ConnectorWaitFailed,
            };
            if (result == connector) {
                connector_reaped = true;
                exited = true;
            }
        }
        if (service_pid != null and exited) break;
        std.Io.sleep(std.testing.io, .fromMicroseconds(10_000), .awake) catch {};
    }
    try std.testing.expect(exited);
    try std.testing.expectEqual(@as(c_int, 0), status);
    const pid = service_pid orelse return error.ServiceReadinessTimeout;
    try std.testing.expectEqual(pid, try processGroup(pid));
    const child_session = try session(pid);
    const parent_session = try session(0);
    try std.testing.expect(child_session > 0);
    try std.testing.expect(child_session != parent_session);
    try std.testing.expect(child_session != pid); // Not a session leader able to acquire a terminal.
    try std.posix.kill(pid, @fromBackingInt(@intCast(0)));

    // EOF proves no surviving launcher/service retained the initiating pipe.
    var fds = [_]std.posix.pollfd{.{ .fd = output[0], .events = 1, .revents = 0 }};
    try std.testing.expect((try std.posix.poll(&fds, 3000)) > 0);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(output[0], byte[0..]));
    try std.posix.kill(pid, @fromBackingInt(@intCast(0)));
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
    const descriptor_flags = if (builtin.os.tag == .linux) blk: {
        const raw = linux.fcntl(fd, std.c.F.GETFD, 0);
        if (linux.errno(raw) != .SUCCESS) return error.FcntlFailed;
        break :blk @as(c_int, @intCast(raw));
    } else std.c.fcntl(fd, std.c.F.GETFD);
    const status_flags = if (builtin.os.tag == .linux) blk: {
        const raw = linux.fcntl(fd, std.c.F.GETFL, 0);
        if (linux.errno(raw) != .SUCCESS) return error.FcntlFailed;
        break :blk @as(c_int, @intCast(raw));
    } else std.c.fcntl(fd, std.c.F.GETFL);
    try std.testing.expect((descriptor_flags & @as(c_int, std.c.FD_CLOEXEC)) != 0);
    try std.testing.expect((status_flags & @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }))) != 0);
    {
        const inner = process.Signals.init();
        defer inner.deinit();
        try std.testing.expectEqual(fd, process.wakeFd());
    }
    try std.testing.expectEqual(fd, process.wakeFd());
    try std.posix.kill(if (builtin.os.tag == .linux) @as(c_int, @intCast(linux.getpid())) else std.c.getpid(), .CHLD);
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 1), @as(c_int, @intCast(try std.posix.poll(&fds, 1000))));
    process.drainWake();
    fds[0].revents = 0;
    try std.testing.expectEqual(@as(c_int, 0), @as(c_int, @intCast(try std.posix.poll(&fds, 0))));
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
            std.posix.kill(child, .KILL) catch {};
            var status: c_int = 0;
            while (true) {
                _ = waitChild(child, &status, 0) catch |err| {
                    if (err == error.Interrupted) continue;
                    break;
                };
                break;
            }
        }
    }

    child = if (builtin.os.tag == .linux) blk: {
        const raw = linux.fork();
        if (linux.errno(raw) != .SUCCESS) break :blk -1;
        break :blk @intCast(raw);
    } else std.c.fork();
    try std.testing.expect(child >= 0);
    if (child == 0) {
        process.afterForkChild();
        if (process.wakeFd() != -1) exitChild(10);

        var restored: posix.Sigaction = undefined;
        posix.sigaction(.INT, null, &restored);
        if (restored.handler.handler != expected_int.handler.handler or restored.flags != expected_int.flags) exitChild(11);

        const child_scope = process.Signals.init();
        if (process.wakeFd() < 0) exitChild(12);
        child_scope.deinit();
        if (process.wakeFd() != -1) exitChild(13);
        posix.sigaction(.INT, null, &restored);
        if (restored.handler.handler != expected_int.handler.handler or restored.flags != expected_int.flags) exitChild(14);
        exitChild(0);
    }

    var status: c_int = 0;
    var exited = false;
    // A wedged child must not hang the test suite. The defer above kills and
    // reaps it on timeout or any assertion failure.
    for (0..200) |_| {
        const result = waitChild(child, &status, waitFlagsNoHang()) catch |err| switch (err) {
            error.Interrupted => continue,
            error.WaitFailed => return error.ChildWaitFailed,
        };
        if (result == child) {
            reaped = true;
            exited = true;
            break;
        }
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(exited);
    try std.testing.expect(std.c.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u32, 0), std.c.W.EXITSTATUS(@bitCast(status)));
    try std.testing.expect(process.wakeFd() >= 0);
    process.drainWake();
    try std.posix.kill(if (builtin.os.tag == .linux) @as(c_int, @intCast(linux.getpid())) else std.c.getpid(), .CHLD);
    var ready = [_]posix.pollfd{.{ .fd = process.wakeFd(), .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 1), @as(c_int, @intCast(try std.posix.poll(&ready, 1000))));
    process.drainWake();
}
