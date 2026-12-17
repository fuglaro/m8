//! POSIX process ownership for short-lived send commands and detached services.
const std = @import("std");
const api = @import("../../api.zig");

const posix = std.posix;

/// Exclusive child-input pipes admit this much after writable readiness:
/// Linux exposes a free page slot; Darwin requires at least PIPE_BUF space.
/// Keep writes within the target's pipe atomic-write bound, not buffer capacity.
pub const pipe_write_limit: usize = if (@import("builtin").os.tag == .linux) 4096 else 512;

var interrupted: std.atomic.Value(c_int) = .init(0);
var wake_pipe = [_]c_int{ -1, -1 };
var scope_depth: usize = 0;
var scope_pid: c_int = 0;
var saved_int: posix.Sigaction = undefined;
var saved_term: posix.Sigaction = undefined;
var saved_pipe: posix.Sigaction = undefined;
var saved_chld: posix.Sigaction = undefined;

fn onSignal(sig: posix.SIG) callconv(.c) void {
    const saved_errno: c_int = if (@import("builtin").os.tag == .linux) 0 else @intCast(@backingInt(std.c.errno(-1)));
    if (sig == .INT or sig == .TERM) {
        interrupted.store(@intCast(@backingInt(sig)), .seq_cst);
    }
    if (wake_pipe[1] >= 0) {
        const byte: [1]u8 = .{@intCast(@backingInt(sig))};
        if (@import("builtin").os.tag == .linux) {
            _ = std.os.linux.write(wake_pipe[1], &byte, 1);
        } else {
            _ = std.c.write(wake_pipe[1], &byte, 1);
        }
    }
    if (@import("builtin").os.tag != .linux) std.c._errno().* = saved_errno;
}

fn signalAction(handler: anytype) posix.Sigaction {
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .INT);
    posix.sigaddset(&mask, .TERM);
    posix.sigaddset(&mask, .CHLD);
    return .{ .handler = .{ .handler = handler }, .mask = mask, .flags = 0 };
}

fn resetInheritedScope(pid: c_int) void {
    if (scope_pid == 0 or scope_pid == pid) return;
    // This process is a fork child. Restore the dispositions that preceded
    // the parent's scope and close only this process's descriptor copies.
    posix.sigaction(.INT, &saved_int, null);
    posix.sigaction(.TERM, &saved_term, null);
    posix.sigaction(.CHLD, &saved_chld, null);
    posix.sigaction(.PIPE, &saved_pipe, null);
    if (wake_pipe[0] >= 0) std.Io.Threaded.closeFd(wake_pipe[0]);
    if (wake_pipe[1] >= 0) std.Io.Threaded.closeFd(wake_pipe[1]);
    wake_pipe = .{ -1, -1 };
    scope_depth = 0;
    scope_pid = 0;
    interrupted.store(0, .seq_cst);
}

/// Call in a fork child that will continue running rather than exec immediately.
pub fn afterForkChild() void {
    resetInheritedScope((if (@import("builtin").os.tag == .linux) std.os.linux.getpid() else std.c.getpid()));
}

pub const Signals = struct {
    owner: c_int,

    pub fn init() Signals {
        const pid = (if (@import("builtin").os.tag == .linux) std.os.linux.getpid() else std.c.getpid());
        resetInheritedScope(pid);
        if (scope_depth == 0) {
            scope_pid = pid;
            interrupted.store(0, .seq_cst);
            wake_pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch .{ -1, -1 };
            posix.sigaction(.INT, &signalAction(&onSignal), &saved_int);
            posix.sigaction(.TERM, &signalAction(&onSignal), &saved_term);
            posix.sigaction(.CHLD, &signalAction(&onSignal), &saved_chld);
            posix.sigaction(.PIPE, &signalAction(posix.SIG.IGN), &saved_pipe);
        }
        scope_depth += 1;
        return .{ .owner = pid };
    }

    pub fn deinit(self: Signals) void {
        if (self.owner != (if (@import("builtin").os.tag == .linux) std.os.linux.getpid() else std.c.getpid()) or scope_pid != self.owner or scope_depth == 0) return;
        scope_depth -= 1;
        if (scope_depth != 0) return;
        // Restore dispositions before closing the handler's write descriptor.
        posix.sigaction(.INT, &saved_int, null);
        posix.sigaction(.TERM, &saved_term, null);
        posix.sigaction(.CHLD, &saved_chld, null);
        posix.sigaction(.PIPE, &saved_pipe, null);
        if (wake_pipe[0] >= 0) std.Io.Threaded.closeFd(wake_pipe[0]);
        if (wake_pipe[1] >= 0) std.Io.Threaded.closeFd(wake_pipe[1]);
        wake_pipe = .{ -1, -1 };
        scope_pid = 0;
        interrupted.store(0, .seq_cst);
    }
};

pub fn wakeFd() c_int {
    return wake_pipe[0];
}

/// Add one stable, nonblocking wake read to a Batch. Keep both vector and
/// byte storage alive until its completion has been dequeued.
pub fn addWake(batch: *std.Io.Batch, index: u16, vectors: *[1][]u8, byte: *[1]u8) bool {
    if (wakeFd() < 0) return false;
    vectors.* = .{byte};
    batch.addAt(index, .{ .file_read_streaming = .{
        .file = .{ .handle = wakeFd(), .flags = .{ .nonblocking = true } },
        .data = vectors,
    } });
    return true;
}

/// Drain coalesced wake bytes and report only interrupting signals. SIGCHLD
/// shares the pipe but never sets the interrupted flag.
pub fn consumeWake() !void {
    drainWake();
    try check();
}

pub fn drainWake() void {
    if (wake_pipe[0] < 0) return;
    var bytes: [128]u8 = undefined;
    while (true) {
        const n = posix.read(wake_pipe[0], &bytes) catch break;
        if (n == 0) break;
    }
}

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
pub fn waitTerm(pid: c_int) !std.process.Child.Term {
    const signals = Signals.init();
    defer signals.deinit();
    if (wakeFd() < 0) return error.WakeUnavailable;
    while (true) {
        try check();
        var status: c_int = 0;
        if (@import("builtin").os.tag == .linux) {
            const raw = std.os.linux.waitpid(pid, &status, std.os.linux.W.NOHANG);
            const result: isize = @bitCast(raw);
            if (result == pid) return std.Io.Threaded.statusToTerm(@bitCast(status));
            if (result < 0 and std.os.linux.errno(raw) != .INTR) return error.WaitFailed;
        } else {
            const result = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            if (result == pid) return std.Io.Threaded.statusToTerm(@bitCast(status));
            if (result < 0 and std.c.errno(@as(c_int, -1)) != .INTR) return error.WaitFailed;
        }
        const fd = wakeFd();
        if (fd >= 0) {
            var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
            _ = posix.poll(&fds, -1) catch |err| {
                if (err == error.Interrupted) continue;
                return error.PollFailed;
            };
            drainWake();
        }
    }
}

/// Shell status interface used by service send.
pub fn wait(pid: c_int) !u8 {
    return switch (try waitTerm(pid)) {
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
    for ([_]posix.SIG{ if (sig != 0) @fromBackingInt(@intCast(sig)) else .INT, .TERM }) |graceful_signal| {
        posix.kill(-pid, graceful_signal) catch {};
        for (0..25) |_| {
            if (!reaped) {
                var status: c_int = 0;
                if (@import("builtin").os.tag == .linux) {
                    const raw = std.os.linux.waitpid(pid, &status, std.os.linux.W.NOHANG);
                    const result: isize = @bitCast(raw);
                    if (result == pid or (result < 0 and std.os.linux.errno(raw) == .CHILD)) reaped = true;
                } else {
                    const result = std.c.waitpid(pid, &status, std.c.W.NOHANG);
                    if (result == pid or (result < 0 and std.c.errno(@as(c_int, -1)) == .CHILD)) reaped = true;
                }
            }
            const group_alive = blk: {
                posix.kill(-pid, @fromBackingInt(@intCast(0))) catch |err| break :blk err != error.ProcessNotFound;
                break :blk true;
            };
            if (!group_alive) {
                if (reaped) return;
                break;
            }
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        }
    }
    posix.kill(-pid, .KILL) catch {};
    if (!reaped) {
        var status: c_int = 0;
        if (@import("builtin").os.tag == .linux) {
            while (true) {
                const raw = std.os.linux.waitpid(pid, &status, 0);
                const result: isize = @bitCast(raw);
                if (result >= 0 or std.os.linux.errno(raw) != .INTR) break;
            }
        } else {
            while (std.c.waitpid(pid, &status, 0) < 0 and std.c.errno(@as(c_int, -1)) == .INTR) {}
        }
    }
}

/// The helper owns the service until the connector releases its control pipe.
/// EOF before release aborts startup, including when the connector is killed.
pub const Startup = struct {
    io: std.Io,
    child: std.process.Child,

    pub fn checkAlive(self: *const Startup) !void {
        try check();
        var storage: [1]std.Io.Operation.Storage = undefined;
        var batch = std.Io.Batch.init(&storage);
        defer batch.cancel(self.io);
        var byte: [1]u8 = undefined;
        const vectors = [1][]u8{&byte};
        batch.addAt(0, .{ .file_read_streaming = .{ .file = self.child.stdout.?, .data = &vectors } });
        batch.awaitConcurrent(self.io, .{ .duration = .{ .raw = .zero, .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => return,
            else => return err,
        };
        // The only report byte is consumed by launch; further data or EOF is failure.
        return error.ServiceLaunchFailed;
    }

    pub fn finish(self: *Startup, keep: bool) bool {
        if (self.child.id == null) return false;
        const signals = Signals.init();
        defer signals.deinit();
        var sent = true;
        if (keep) self.child.stdin.?.writeStreamingAll(self.io, "r") catch {
            sent = false;
        };
        self.child.stdin.?.close(self.io);
        self.child.stdin = null;
        const term = self.child.wait(self.io) catch return false;
        return sent and term.success();
    }
};

/// Spawn a fresh supervisor. Standard child pipes carry control and readiness;
/// no application state or I/O backend continues across a fork boundary.
pub fn launch(ctx: api.Ctx, argv: []const []const u8, env: *const std.process.Environ.Map, path: []const u8) !Startup {
    const signals = Signals.init();
    defer signals.deinit();
    if (wakeFd() < 0) return error.WakeUnavailable;
    const args = try std.mem.concat(ctx.arena, []const u8, &.{ &.{ ctx.self, "service", "--supervise", path }, argv });
    var startup: Startup = .{ .io = ctx.io, .child = try std.process.spawn(ctx.io, .{
        .argv = args,
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) };
    errdefer _ = startup.finish(false);
    var storage: [2]std.Io.Operation.Storage = undefined;
    var batch = std.Io.Batch.init(&storage);
    defer batch.cancel(ctx.io);
    var byte: [1]u8 = undefined;
    const vectors = [1][]u8{&byte};
    batch.addAt(0, .{ .file_read_streaming = .{ .file = startup.child.stdout.?, .data = &vectors } });
    var wake_vectors: [1][]u8 = undefined;
    var wake_byte: [1]u8 = undefined;
    if (!addWake(&batch, 1, &wake_vectors, &wake_byte)) return error.WakeUnavailable;
    while (true) {
        try batch.awaitConcurrent(ctx.io, .none);
        try check();
        while (batch.next()) |completion| {
            if (completion.index == 1) {
                try consumeWake();
                if (!addWake(&batch, 1, &wake_vectors, &wake_byte)) return error.WakeUnavailable;
                continue;
            }
            const n = completion.result.file_read_streaming catch return error.ServiceLaunchFailed;
            if (n != 1 or byte[0] != '1') return error.ServiceLaunchFailed;
            return startup;
        }
    }
}

/// Private service entry: a new session owns a separate service process group.
/// The service is not the session leader, so it cannot acquire a controlling tty.
pub fn supervise(ctx: api.Ctx, argv: []const []const u8, path: []const u8) !u8 {
    const signals = Signals.init();
    defer signals.deinit();
    if (wakeFd() < 0) return error.WakeUnavailable;
    if (@import("builtin").os.tag == .linux) {
        const raw = std.os.linux.setsid();
        if (@as(isize, @bitCast(raw)) < 0) return error.DetachFailed;
    } else if (std.c.setsid() < 0) return error.DetachFailed;
    const spawned = blk: {
        defaultPipeSignal();
        defer ignorePipeSignal();
        break :blk std.process.spawn(ctx.io, .{
            .argv = argv,
            .environ_map = ctx.env,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        });
    };
    var child = try spawned;
    const pid = child.id.?;
    var keep = false;
    var reaped = false;
    defer if (!keep) stopGroup(ctx.io, pid, !reaped);
    defer if (child.stdin) |input| input.close(ctx.io);
    // A fresh, exclusively written pipe holds the complete bounded endpoint.
    const endpoint = try std.fmt.allocPrint(ctx.arena, "{s}\n", .{path});
    try child.stdin.?.writeStreamingAll(ctx.io, endpoint);
    child.stdin.?.close(ctx.io);
    child.stdin = null;
    try ctx.out.writeByte('1');
    try ctx.out.flush();

    var storage: [2]std.Io.Operation.Storage = undefined;
    var batch = std.Io.Batch.init(&storage);
    defer batch.cancel(ctx.io);
    var action: [1]u8 = undefined;
    const vectors = [1][]u8{&action};
    batch.addAt(0, .{ .file_read_streaming = .{ .file = .stdin(), .data = &vectors } });
    var wake_vectors: [1][]u8 = undefined;
    var wake_byte: [1]u8 = undefined;
    if (!addWake(&batch, 1, &wake_vectors, &wake_byte)) return error.WakeUnavailable;
    while (true) {
        try check();
        // SIGCHLD wakes the batch; only this supervisor reaps its direct child.
        var status: c_int = 0;
        if (@import("builtin").os.tag == .linux) {
            const raw = std.os.linux.waitpid(pid, &status, std.os.linux.W.NOHANG);
            const result: isize = @bitCast(raw);
            if (result == pid) {
                reaped = true;
                return 1;
            }
            if (result < 0 and std.os.linux.errno(raw) != .INTR) return error.WaitFailed;
        } else {
            const result = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            if (result == pid) {
                reaped = true;
                return 1;
            }
            if (result < 0 and std.c.errno(@as(c_int, -1)) != .INTR) return error.WaitFailed;
        }
        try batch.awaitConcurrent(ctx.io, .none);
        try check();
        while (batch.next()) |completion| {
            if (completion.index == 1) {
                try consumeWake();
                if (!addWake(&batch, 1, &wake_vectors, &wake_byte)) return error.WakeUnavailable;
                continue;
            }
            const n = completion.result.file_read_streaming catch return 1;
            keep = n == 1 and action[0] == 'r';
            return if (keep) 0 else 1;
        }
    }
}

test "saturated wake pipe preserves errno and interruption state" {
    const signals = Signals.init();
    defer signals.deinit();
    try std.testing.expect(wakeFd() >= 0);
    var bytes: [4096]u8 = @splat(0);
    if (@import("builtin").os.tag == .linux) {
        while (true) {
            const raw = std.os.linux.write(wake_pipe[1], &bytes, bytes.len);
            if (std.os.linux.errno(raw) != .SUCCESS) break;
        }
        // Fill any remaining capacity down to one byte.
        while (true) {
            const raw = std.os.linux.write(wake_pipe[1], &bytes, 1);
            if (std.os.linux.errno(raw) != .SUCCESS) break;
        }
        onSignal(.INT);
    } else {
        while (std.c.write(wake_pipe[1], &bytes, bytes.len) > 0) {}
        // Fill any remaining capacity down to one byte.
        while (std.c.write(wake_pipe[1], &bytes, 1) > 0) {}
        std.c._errno().* = 22;
        onSignal(.INT);
        try std.testing.expectEqual(@as(c_int, 22), std.c._errno().*);
    }
    try std.testing.expectError(error.Interrupted, check());
    drainWake();
}
