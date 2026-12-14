//! POSIX process ownership for short-lived send commands and detached services.
const std = @import("std");
const api = @import("../../api.zig");

const posix = std.posix;

var interrupted: std.atomic.Value(c_int) = .init(0);
fn onSignal(sig: posix.SIG) callconv(.c) void {
    interrupted.store(@intCast(@intFromEnum(sig)), .seq_cst);
}

fn signalAction(handler: anytype) posix.Sigaction {
    return .{ .handler = .{ .handler = handler }, .mask = posix.sigemptyset(), .flags = 0 };
}

pub const Signals = struct {
    old_int: posix.Sigaction,
    old_term: posix.Sigaction,
    old_pipe: posix.Sigaction,

    pub fn init() Signals {
        interrupted.store(0, .seq_cst);
        var old_int: posix.Sigaction = undefined;
        posix.sigaction(.INT, &signalAction(&onSignal), &old_int);

        var old_term: posix.Sigaction = undefined;
        posix.sigaction(.TERM, &signalAction(&onSignal), &old_term);

        var old_pipe: posix.Sigaction = undefined;
        posix.sigaction(.PIPE, &signalAction(posix.SIG.IGN), &old_pipe);
        return .{ .old_int = old_int, .old_term = old_term, .old_pipe = old_pipe };
    }

    pub fn deinit(self: Signals) void {
        posix.sigaction(.INT, &self.old_int, null);
        posix.sigaction(.TERM, &self.old_term, null);
        posix.sigaction(.PIPE, &self.old_pipe, null);
    }
};

pub fn isInterrupted() bool {
    return interrupted.load(.seq_cst) != 0;
}
pub fn check() !void {
    if (isInterrupted()) return error.Interrupted;
}
pub fn interruptStatus() u8 {
    return @intCast(128 + interrupted.load(.seq_cst));
}
pub fn ignorePipeSignal() void {
    posix.sigaction(.PIPE, &signalAction(posix.SIG.IGN), null);
}
pub fn defaultPipeSignal() void {
    posix.sigaction(.PIPE, &signalAction(posix.SIG.DFL), null);
}

/// Wait without hiding an interrupt behind a blocking child wait. The caller
/// retains the Child pipes, and relinquishes its pid after this reaps it.
pub fn waitTerm(io: std.Io, pid: c_int) !std.process.Child.Term {
    while (true) {
        try check();
        var status: c_int = 0;
        const result = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (result == pid) return decodeStatus(status);
        if (result < 0 and std.c.errno(@as(c_int, -1)) != .INTR) return error.WaitFailed;
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
}

/// Preserve the POSIX Child.Term mapping used by Threaded.statusToTerm.
fn decodeStatus(status: c_int) std.process.Child.Term {
    const bits: u32 = @bitCast(status);
    return if (std.c.W.IFEXITED(bits))
        .{ .exited = std.c.W.EXITSTATUS(bits) }
    else if (std.c.W.IFSIGNALED(bits))
        .{ .signal = std.c.W.TERMSIG(bits) }
    else if (std.c.W.IFSTOPPED(bits))
        .{ .stopped = std.c.W.STOPSIG(bits) }
    else
        .{ .unknown = bits };
}

/// Shell status interface used by service send.
pub fn wait(io: std.Io, pid: c_int) !u8 {
    return switch (try waitTerm(io, pid)) {
        .exited => |code| code,
        .signal => |sig| @intCast(128 + @backingInt(sig)),
        .stopped => |sig| @intCast(128 + @backingInt(sig)),
        .unknown => |status| @intCast(128 + @backingInt(std.c.W.TERMSIG(status))),
    };
}

/// Stop only the process group we just launched, never a pid read from disk.
/// Even if the leader exits first, descendants receive the final kill.
pub fn stopGroup(io: std.Io, pid: c_int, reap: bool) void {
    const sig = interrupted.load(.seq_cst);
    var reaped = !reap;
    for ([_]posix.SIG{ if (sig != 0) @enumFromInt(sig) else .INT, .TERM }) |graceful_signal| {
        _ = std.c.kill(-pid, graceful_signal);
        for (0..25) |_| {
            if (!reaped) {
                var status: c_int = 0;
                const result = std.c.waitpid(pid, &status, std.c.W.NOHANG);
                if (result == pid or (result < 0 and std.c.errno(@as(c_int, -1)) == .CHILD)) reaped = true;
            }
            if (std.c.kill(-pid, @enumFromInt(0)) != 0 and std.c.errno(@as(c_int, -1)) == .SRCH) {
                if (reaped) return;
                break;
            }
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        }
    }
    _ = std.c.kill(-pid, .KILL);
    if (!reaped) {
        var status: c_int = 0;
        while (std.c.waitpid(pid, &status, 0) < 0 and std.c.errno(@as(c_int, -1)) == .INTR) {}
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
        var fds = [_]std.posix.pollfd{.{ .fd = self.report, .events = std.c.POLL.IN, .revents = 0 }};
        const result = std.c.poll(&fds, 1, 0);
        if (result < 0 and std.c.errno(@as(c_int, -1)) != .INTR) return error.PollFailed;
        if (result > 0) return error.ServiceLaunchFailed;
    }

    pub fn finish(self: Startup, keep: bool) bool {
        _ = std.c.write(self.control, if (keep) "r" else "x", 1);
        _ = std.c.close(self.control);
        _ = std.c.close(self.report);
        var status: c_int = 0;
        while (true) {
            const result = std.c.waitpid(self.launcher, &status, 0);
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
    if (std.c.pipe(&report) != 0) return error.PipeFailed;
    var owned = false;
    errdefer if (!owned) {
        _ = std.c.close(report[0]);
        _ = std.c.close(report[1]);
    };
    var control: [2]c_int = undefined;
    if (std.c.pipe(&control) != 0) return error.PipeFailed;
    errdefer if (!owned) {
        _ = std.c.close(control[0]);
        _ = std.c.close(control[1]);
    };
    for ([_]c_int{ report[0], report[1], control[0], control[1] }) |fd| {
        if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) return error.FcntlFailed;
    }
    const launcher = std.c.fork();
    if (launcher < 0) return error.ForkFailed;
    if (launcher == 0) {
        _ = std.c.close(report[0]);
        _ = std.c.close(control[1]);
        defaultPipeSignal();
        if (std.c.setsid() < 0) std.c._exit(1);
        const child = std.process.spawn(ctx.io, .{
            .argv = argv,
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        }) catch std.c._exit(1);
        const pid: c_int = @intCast(child.id.?);
        ignorePipeSignal();
        // The endpoint is bounded by sockaddr_un and fits in any pipe.
        if (child.stdin) |input| {
            const fd: c_int = @intCast(input.handle);
            if (std.c.write(fd, path.ptr, path.len) != path.len or std.c.write(fd, "\n", 1) != 1) {
                stopGroup(ctx.io, pid, true);
                std.c._exit(1);
            }
            _ = std.c.close(fd);
        }
        if (std.c.write(report[1], "1", 1) != 1) {
            stopGroup(ctx.io, pid, true);
            std.c._exit(1);
        }
        while (true) {
            var status: c_int = 0;
            const result = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            if (result == pid) {
                // Descendants of a failed launcher must not survive startup.
                stopGroup(ctx.io, pid, false);
                std.c._exit(1);
            }
            if (result < 0 and std.c.errno(@as(c_int, -1)) != .INTR) std.c._exit(1);
            var fds = [_]std.posix.pollfd{.{ .fd = control[0], .events = std.c.POLL.IN, .revents = 0 }};
            const polled = std.c.poll(&fds, 1, 20);
            if (polled < 0) {
                if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                stopGroup(ctx.io, pid, true);
                std.c._exit(1);
            }
            if (polled > 0) {
                var action: [1]u8 = undefined;
                if (std.c.read(control[0], &action, 1) == 1 and action[0] == 'r') std.c._exit(0);
                stopGroup(ctx.io, pid, true);
                std.c._exit(1);
            }
        }
    }
    _ = std.c.close(report[1]);
    _ = std.c.close(control[0]);
    owned = true;
    const startup: Startup = .{ .launcher = launcher, .control = control[1], .report = report[0] };
    // From here Startup owns the remaining descriptors, including error paths.
    var first: [1]u8 = undefined;
    while (true) {
        const n = std.c.read(report[0], &first, 1);
        if (n < 0 and std.c.errno(@as(c_int, -1)) == .INTR) continue;
        if (n != 1 or first[0] != '1') {
            _ = startup.finish(false);
            return error.ServiceLaunchFailed;
        }
        return startup;
    }
}
