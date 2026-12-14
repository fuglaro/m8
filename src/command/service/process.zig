//! POSIX process ownership for short-lived send commands and detached services.
const std = @import("std");
const api = @import("../../api.zig");

extern "c" fn signal(c_int, usize) usize;
extern "c" fn kill(c_int, c_int) c_int;
extern "c" fn waitpid(c_int, *c_int, c_int) c_int;
extern "c" fn pipe(*[2]c_int) c_int;
extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn close(c_int) c_int;
extern "c" fn _exit(c_int) noreturn;
extern "c" fn usleep(c_uint) c_int;

var interrupted: std.atomic.Value(c_int) = .init(0);
fn onSignal(sig: c_int) callconv(.c) void {
    interrupted.store(sig, .seq_cst);
}

pub const Signals = struct {
    old_int: usize,
    old_term: usize,
    old_pipe: usize,

    pub fn init() !Signals {
        interrupted.store(0, .seq_cst);
        const old_int = signal(2, @intFromPtr(&onSignal));
        if (old_int == std.math.maxInt(usize)) return error.SignalSetupFailed;
        errdefer _ = signal(2, old_int);
        const old_term = signal(15, @intFromPtr(&onSignal));
        if (old_term == std.math.maxInt(usize)) return error.SignalSetupFailed;
        errdefer _ = signal(15, old_term);
        const old_pipe = signal(13, 1);
        if (old_pipe == std.math.maxInt(usize)) return error.SignalSetupFailed;
        return .{ .old_int = old_int, .old_term = old_term, .old_pipe = old_pipe };
    }

    pub fn deinit(self: Signals) void {
        _ = signal(2, self.old_int);
        _ = signal(15, self.old_term);
        _ = signal(13, self.old_pipe);
    }
};

pub fn check() !void {
    if (interrupted.load(.seq_cst) != 0) return error.Interrupted;
}
pub fn interruptStatus() u8 {
    return @intCast(128 + interrupted.load(.seq_cst));
}
pub fn ignorePipeSignal() void {
    _ = signal(13, 1);
}
pub fn defaultPipeSignal() void {
    _ = signal(13, 0);
}

/// Wait without hiding an interrupt behind a blocking child wait. The caller
/// retains the Child pipes, and relinquishes its pid after this reaps it.
pub fn wait(pid: c_int) !u8 {
    while (true) {
        try check();
        var status: c_int = 0;
        const result = waitpid(pid, &status, 1);
        if (result == pid) return decodeStatus(status);
        if (result < 0 and std.c.errno(@as(c_int, -1)) != .INTR) return error.WaitFailed;
        _ = usleep(10_000);
    }
}
fn decodeStatus(status: c_int) u8 {
    const sig = status & 0x7f;
    return if (sig == 0) @intCast((status >> 8) & 0xff) else @intCast(128 + sig);
}

/// Stop only the process group we just launched, never a pid read from disk.
/// Even if the leader exits first, descendants receive the final kill.
pub fn stopGroup(pid: c_int, reap: bool) void {
    const sig = interrupted.load(.seq_cst);
    var reaped = !reap;
    for ([_]c_int{ if (sig != 0) sig else 2, 15 }) |graceful_signal| {
        _ = kill(-pid, graceful_signal);
        for (0..25) |_| {
            if (!reaped) {
                var status: c_int = 0;
                const result = waitpid(pid, &status, 1);
                if (result == pid or (result < 0 and std.c.errno(@as(c_int, -1)) == .CHILD)) reaped = true;
            }
            if (kill(-pid, 0) != 0 and std.c.errno(@as(c_int, -1)) == .SRCH) {
                if (reaped) return;
                break;
            }
            _ = usleep(10_000);
        }
    }
    _ = kill(-pid, 9);
    if (!reaped) {
        var status: c_int = 0;
        while (waitpid(pid, &status, 0) < 0 and std.c.errno(@as(c_int, -1)) == .INTR) {}
    }
}

/// Startup stays supervised until a listening socket is handed to a client.
/// Closing the control pipe (including connector death) stops and reaps the
/// launched group. Releasing it after readiness reparents the persistent service
/// and reaps the launcher, without retaining the connector's terminal or pipes.
pub const Startup = struct {
    launcher: c_int,
    control: c_int,
    report: c_int,

    pub fn checkAlive(self: Startup) !void {
        try check();
        var fds = [_]std.posix.pollfd{.{ .fd = self.report, .events = 1, .revents = 0 }};
        const result = std.c.poll(&fds, 1, 0);
        if (result < 0 and std.c.errno(@as(c_int, -1)) != .INTR) return error.PollFailed;
        if (result > 0) return error.ServiceLaunchFailed;
    }

    pub fn finish(self: Startup, keep: bool) bool {
        _ = write(self.control, if (keep) "r" else "x", 1);
        _ = close(self.control);
        _ = close(self.report);
        var status: c_int = 0;
        while (true) {
            const result = waitpid(self.launcher, &status, 0);
            if (result == self.launcher) return status == 0;
            if (result < 0 and std.c.errno(@as(c_int, -1)) == .INTR) continue;
            return false;
        }
    }
};

/// Only the forked launcher calls setsid. The actual service is a separate
/// process-group leader and cannot accidentally acquire a controlling terminal.
/// No threads are introduced; spawn and pipe IO in the launcher are synchronous.
pub fn launch(ctx: api.Ctx, argv: []const []const u8, env: *const std.process.Environ.Map, path: []const u8) !Startup {
    try ctx.out.flush();
    try ctx.err.flush();
    var report: [2]c_int = undefined;
    if (pipe(&report) != 0) return error.PipeFailed;
    var owned = false;
    errdefer if (!owned) {
        _ = close(report[0]);
        _ = close(report[1]);
    };
    var control: [2]c_int = undefined;
    if (pipe(&control) != 0) return error.PipeFailed;
    errdefer if (!owned) {
        _ = close(control[0]);
        _ = close(control[1]);
    };
    for ([_]c_int{ report[0], report[1], control[0], control[1] }) |fd| {
        if (std.c.fcntl(fd, @as(c_int, 2), @as(c_int, 1)) != 0) return error.FcntlFailed;
    }
    const launcher = std.c.fork();
    if (launcher < 0) return error.ForkFailed;
    if (launcher == 0) {
        _ = close(report[0]);
        _ = close(control[1]);
        defaultPipeSignal();
        if (std.c.setsid() < 0) _exit(1);
        const child = std.process.spawn(ctx.io, .{
            .argv = argv,
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        }) catch _exit(1);
        const pid: c_int = @intCast(child.id.?);
        ignorePipeSignal();
        // The endpoint is bounded by sockaddr_un and fits in any pipe.
        if (child.stdin) |input| {
            const fd: c_int = @intCast(input.handle);
            if (write(fd, path.ptr, path.len) != path.len or write(fd, "\n", 1) != 1) {
                stopGroup(pid, true);
                _exit(1);
            }
            _ = close(fd);
        }
        if (write(report[1], "1", 1) != 1) {
            stopGroup(pid, true);
            _exit(1);
        }
        while (true) {
            var status: c_int = 0;
            const result = waitpid(pid, &status, 1);
            if (result == pid) {
                // Descendants of a failed launcher must not survive startup.
                stopGroup(pid, false);
                _exit(1);
            }
            if (result < 0 and std.c.errno(@as(c_int, -1)) != .INTR) _exit(1);
            var fds = [_]std.posix.pollfd{.{ .fd = control[0], .events = 1, .revents = 0 }};
            const polled = std.c.poll(&fds, 1, 20);
            if (polled < 0) {
                if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                stopGroup(pid, true);
                _exit(1);
            }
            if (polled > 0) {
                var action: [1]u8 = undefined;
                if (read(control[0], &action, 1) == 1 and action[0] == 'r') _exit(0);
                stopGroup(pid, true);
                _exit(1);
            }
        }
    }
    _ = close(report[1]);
    _ = close(control[0]);
    owned = true;
    const startup: Startup = .{ .launcher = launcher, .control = control[1], .report = report[0] };
    // From here Startup owns the remaining descriptors, including error paths.
    var first: [1]u8 = undefined;
    while (true) {
        const n = read(report[0], &first, 1);
        if (n < 0 and std.c.errno(@as(c_int, -1)) == .INTR) continue;
        if (n != 1 or first[0] != '1') {
            _ = startup.finish(false);
            return error.ServiceLaunchFailed;
        }
        return startup;
    }
}
