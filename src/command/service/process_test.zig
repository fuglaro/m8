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
        const ctx = invocation.ctx(&.{}, null);
        const startup = process.launch(ctx, &.{ "/bin/sh", "-c", script, "service-test", marker }, &invocation.env, "/no-named-socket-test") catch std.c._exit(22);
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
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(pid, @enumFromInt(0)));

    // EOF proves no surviving launcher/service retained the initiating pipe.
    var fds = [_]std.posix.pollfd{.{ .fd = output[0], .events = 1, .revents = 0 }};
    try std.testing.expect(std.c.poll(&fds, 1, 3000) > 0);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), std.c.read(output[0], &byte, 1));
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(pid, @enumFromInt(0)));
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
