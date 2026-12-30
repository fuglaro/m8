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
    const saved_errno: c_int = if (@import("builtin").os.tag == .linux) 0 else posix.system._errno().*;
    if (sig == .INT or sig == .TERM) {
        interrupted.store(@intCast(@backingInt(sig)), .seq_cst);
    }
    if (wake_pipe[1] >= 0) {
        const byte: [1]u8 = .{@intCast(@backingInt(sig))};
        if (@import("builtin").os.tag == .linux) {
            // Raw Linux writes leave libc errno untouched in either build mode.
            _ = std.os.linux.write(wake_pipe[1], &byte, 1);
        } else {
            _ = posix.system.write(wake_pipe[1], &byte, 1);
        }
    }
    if (@import("builtin").os.tag != .linux) posix.system._errno().* = saved_errno;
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
    resetInheritedScope(posix.system.getpid());
}

pub const Signals = struct {
    owner: c_int,

    pub fn init() Signals {
        const pid = posix.system.getpid();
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
        if (self.owner != posix.system.getpid() or scope_pid != self.owner or scope_depth == 0) return;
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

/// Await the existing signal wake source until an interrupting signal arrives.
/// SIGCHLD and other wakeups are drained and do not complete this task.
pub fn awaitInterrupt(io: std.Io) !void {
    if (wakeFd() < 0) return error.WakeUnavailable;
    // Keep two cancellable reads outstanding. Zig 0.17.1's threaded batch
    // fast-path executes a single nonblocking read directly, so one empty wake
    // pipe would complete with WouldBlock and hot-loop here.
    var storage: [2]std.Io.Operation.Storage = undefined;
    var batch = std.Io.Batch.init(&storage);
    var vectors: [2][1][]u8 = undefined;
    var bytes: [2][1]u8 = undefined;
    if (!addWake(&batch, 0, &vectors[0], &bytes[0]) or !addWake(&batch, 1, &vectors[1], &bytes[1]))
        return error.WakeUnavailable;
    defer batch.cancel(io);
    while (true) {
        try check();
        try batch.awaitConcurrent(io, .none);
        while (batch.next()) |completion| {
            _ = completion.result.file_read_streaming catch |err| switch (err) {
                error.WouldBlock => 0,
                else => return error.WakeFailed,
            };
            try consumeWake();
            const index: usize = completion.index;
            if (!addWake(&batch, @intCast(completion.index), &vectors[index], &bytes[index])) return error.WakeUnavailable;
        }
    }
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

/// Race a child wait against interruption after pipe ownership is transferred.
/// Join both tasks before the caller inspects id or cleans up the process group.
pub fn waitTerm(io: std.Io, child: *std.process.Child) !std.process.Child.Term {
    std.debug.assert(child.stdin == null and child.stdout == null and child.stderr == null);
    const signals = Signals.init();
    defer signals.deinit();
    if (wakeFd() < 0) return error.WakeUnavailable;
    const Event = union(enum) { child: anyerror!std.process.Child.Term, interrupt: anyerror!void };
    var storage: [2]Event = undefined;
    var tasks = std.Io.Select(Event).init(io, &storage);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.child, @import("exchange.zig").wait, .{ io, child });
    try tasks.concurrent(.interrupt, awaitInterrupt, .{io});
    return switch (try tasks.await()) {
        .child => |result| result,
        .interrupt => |result| {
            try result;
            return error.Interrupted;
        },
    };
}

/// Shell status interface used by service send.
pub fn wait(io: std.Io, child: *std.process.Child) !u8 {
    return switch (try waitTerm(io, child)) {
        .exited => |code| code,
        .signal => |sig| @intCast(128 + @backingInt(sig)),
        .stopped => |sig| @intCast(128 + @backingInt(sig)),
        .unknown => |status| @intCast(128 + @backingInt(posix.W.TERMSIG(status))),
    };
}

/// Stop only the process group we just launched, never a pid read from disk.
/// Even if the leader exits first, descendants receive the final kill.
pub fn stopGroup(io: std.Io, pid: std.process.Child.Id, reap: bool) void {
    // Cleanup must finish even when its owner was canceled. Give each graceful
    // phase the existing 250ms budget, then kill the entire group, not just its
    // leader. No periodic waitpid/readiness loop is needed for that policy.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const sig = interrupted.load(.seq_cst);
    var group_exists = true;
    for ([_]posix.SIG{ if (sig != 0) @fromBackingInt(@intCast(sig)) else .INT, .TERM }) |graceful_signal| {
        posix.kill(-pid, graceful_signal) catch |err| {
            if (err == error.ProcessNotFound) {
                group_exists = false;
                break;
            }
        };
        std.Io.sleep(io, .fromMilliseconds(250), .awake) catch unreachable;
    }
    if (group_exists) posix.kill(-pid, .KILL) catch {};
    if (reap) {
        // This scope owns the unreaped child identity, not the caller's pipes.
        var child: std.process.Child = .{
            .id = pid,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
        _ = child.wait(io) catch {};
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
    const session_result = posix.system.setsid();
    if (posix.errno(session_result) != .SUCCESS) return error.DetachFailed;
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
    defer if (!keep) stopGroup(ctx.io, pid, child.id != null);
    defer if (child.stdin) |input| input.close(ctx.io);
    // A fresh, exclusively written pipe holds the complete bounded endpoint.
    const endpoint = try std.fmt.allocPrint(ctx.arena, "{s}\n", .{path});
    try child.stdin.?.writeStreamingAll(ctx.io, endpoint);
    child.stdin.?.close(ctx.io);
    child.stdin = null;
    try ctx.out.writeByte('1');
    try ctx.out.flush();

    const Event = union(enum) {
        child: std.process.Child.WaitError!std.process.Child.Term,
        control: anyerror!bool,
        interrupt: anyerror!void,
    };
    var storage: [3]Event = undefined;
    var tasks = std.Io.Select(Event).init(ctx.io, &storage);
    // Child identity is inspected only after its sole wait task has joined.
    defer tasks.cancelDiscard();
    try tasks.concurrent(.child, @import("exchange.zig").wait, .{ ctx.io, &child });
    try tasks.concurrent(.control, startupControl, .{ctx.io});
    try tasks.concurrent(.interrupt, awaitInterrupt, .{ctx.io});
    const released = switch (try tasks.await()) {
        .child => |result| {
            _ = result catch return error.WaitFailed;
            return 1;
        },
        .interrupt => |result| {
            try result;
            return error.Interrupted;
        },
        .control => |result| result catch return 1,
    };
    // A reap or real wait failure that races the release is not a handoff.
    // Canceling the wait retains the unreaped child's identity for cleanup.
    var wait_failed = false;
    while (tasks.cancel()) |completion| switch (completion) {
        .child => |result| {
            if (result) |_| {} else |err| {
                if (err != error.Canceled) wait_failed = true;
            }
        },
        .interrupt => |result| result catch |err| {
            if (err != error.Canceled) return err;
        },
        .control => unreachable,
    };
    if (wait_failed) return error.WaitFailed;
    try check();
    keep = released and child.id != null;
    return if (keep) 0 else 1;
}

fn startupControl(io: std.Io) !bool {
    var action: [1]u8 = undefined;
    const n = std.Io.File.stdin().readStreaming(io, &.{&action}) catch |err| switch (err) {
        error.EndOfStream => return false,
        else => return err,
    };
    return n == 1 and action[0] == 'r';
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
        while (posix.system.write(wake_pipe[1], &bytes, bytes.len) > 0) {}
        // Fill any remaining capacity down to one byte.
        while (posix.system.write(wake_pipe[1], &bytes, 1) > 0) {}
        posix.system._errno().* = 22;
        onSignal(.INT);
        try std.testing.expectEqual(@as(c_int, 22), posix.system._errno().*);
    }
    try std.testing.expectError(error.Interrupted, check());
    drainWake();
}

test "stdlib group cleanup terminates and reaps a spawned owner and descendant" {
    const Scenario = struct {
        fn run(io: std.Io) !void {
            var child = try std.process.spawn(io, .{
                .argv = &.{ @import("test_options").fixture, "group-owner" },
                .pgid = 0,
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .ignore,
            });
            const pid = child.id.?;
            var reaped = false;
            defer {
                if (!reaped) stopGroup(io, pid, true);
                if (child.stdout) |file| file.close(io);
            }
            var buffer: [64]u8 = undefined;
            var reader = child.stdout.?.readerStreaming(io, &buffer);
            const line = try reader.interface.takeDelimiterInclusive('\n');
            const descendant = try std.fmt.parseInt(std.process.Child.Id, std.mem.trimEnd(u8, line, "\n"), 10);
            stopGroup(io, pid, true);
            reaped = true;
            child.id = null;
            try std.testing.expectError(error.ProcessNotFound, posix.kill(pid, @fromBackingInt(0)));
            try std.testing.expectError(error.ProcessNotFound, posix.kill(descendant, @fromBackingInt(0)));
        }

        fn timeout(io: std.Io) std.Io.Cancelable!void {
            try io.sleep(.fromSeconds(5), .awake);
        }
    };
    const io = std.testing.io;
    const Event = union(enum) { scenario: anyerror!void, timeout: std.Io.Cancelable!void };
    var storage: [2]Event = undefined;
    var tasks = std.Io.Select(Event).init(io, &storage);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.scenario, Scenario.run, .{io});
    try tasks.concurrent(.timeout, Scenario.timeout, .{io});
    switch (try tasks.await()) {
        .scenario => |result| try result,
        .timeout => return error.TestTimedOut,
    }
}

fn waitForTest(io: std.Io, child: *std.process.Child) !u8 {
    const Deadline = struct {
        fn run(current_io: std.Io) std.Io.Cancelable!void {
            try current_io.sleep(.fromSeconds(5), .awake);
        }
    };
    const Event = union(enum) { status: anyerror!u8, timeout: std.Io.Cancelable!void };
    var storage: [2]Event = undefined;
    var tasks = std.Io.Select(Event).init(io, &storage);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.status, wait, .{ io, child });
    try tasks.concurrent(.timeout, Deadline.run, .{io});
    return switch (try tasks.await()) {
        .status => |result| result,
        .timeout => error.TestTimedOut,
    };
}

test "task-owned service wait preserves shell status and caller-owned pipes" {
    const io = std.testing.io;
    const modes = [_][]const u8{ "failure", "exit-200", "terminate" };
    const statuses = [_]u8{ 23, 200, 143 };
    for (modes, statuses) |mode, expected| {
        var child = try std.process.spawn(io, .{
            .argv = &.{ @import("test_options").fixture, mode },
            .pgid = 0,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        const pid = child.id.?;
        const output = child.stdout.?;
        const diagnostics_pipe = child.stderr.?;
        child.stdout = null;
        child.stderr = null;
        defer {
            if (child.id != null) stopGroup(io, pid, true);
            output.close(io);
            diagnostics_pipe.close(io);
        }
        try std.testing.expectEqual(expected, try waitForTest(io, &child));
        try std.testing.expect(child.id == null);
        var buffer: [64]u8 = undefined;
        var reader = diagnostics_pipe.readerStreaming(io, &buffer);
        const diagnostics = try reader.interface.allocRemaining(std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(diagnostics);
        try std.testing.expectEqualStrings(if (expected == 23) "diagnostic" else "", diagnostics);
    }
}

test "interrupted service wait retains identity and pipes for group cleanup" {
    const io = std.testing.io;
    const signals = Signals.init();
    defer signals.deinit();
    var child = try std.process.spawn(io, .{
        .argv = &.{ @import("test_options").fixture, "interrupt-after-eof" },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const pid = child.id.?;
    const output = child.stdout.?;
    const diagnostics = child.stderr.?;
    child.stdout = null;
    child.stderr = null;
    defer {
        if (child.id != null) stopGroup(io, pid, true);
        output.close(io);
        diagnostics.close(io);
    }
    try std.testing.expectError(error.Interrupted, waitForTest(io, &child));
    try std.testing.expect(child.id != null);
    try std.testing.expectEqual(@as(u8, 130), interruptStatus());
}

test "canceling an owner still completes its deferred group cleanup" {
    const Cleanup = struct {
        fn run(io: std.Io, pid: std.process.Child.Id, entered: *std.Io.Queue(u8)) !void {
            defer stopGroup(io, pid, true);
            try entered.putOne(io, 1);
        }
    };
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ @import("test_options").fixture, "hold" },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const pid = child.id.?;
    var reaped = false;
    defer if (!reaped) stopGroup(io, pid, true);
    var storage: [1]u8 = undefined;
    var entered: std.Io.Queue(u8) = .init(&storage);
    defer entered.close(io);
    var task = try io.concurrent(Cleanup.run, .{ io, pid, &entered });
    defer _ = task.cancel(io) catch {};
    _ = try entered.getOne(io);
    const result = task.cancel(io);
    reaped = true;
    child.id = null;
    result catch |err| if (err != error.Canceled) return err;
    try std.testing.expectError(error.ProcessNotFound, posix.kill(pid, @fromBackingInt(0)));
}
