//! User-run socket composition proof. One owner, bounded client state, no tasks.
//! Linux must compile without libc; Darwin uses its mandatory system library.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const posix = std.posix;
const Watcher = @import("command/mcp/disconnect.zig").Watcher;
const is_linux = builtin.os.tag == .linux;
const response_size = 4 * 1024 * 1024;
var wake: [2]posix.fd_t = .{ -1, -1 };
var interrupted: std.atomic.Value(bool) = .init(false);

comptime {
    if (is_linux and builtin.link_libc) @compileError("the Linux socket proof must not link libc");
    if (!is_linux and builtin.os.tag != .macos) @compileError("proof targets Linux and macOS");
}

fn onSignal(_: posix.SIG) callconv(.c) void {
    interrupted.store(true, .seq_cst);
    if (is_linux) {
        // Raw Linux syscalls return errors directly and never change libc errno.
        _ = linux.write(wake[1], "x", 1);
    } else {
        const previous = std.c._errno().*;
        _ = std.c.write(wake[1], "x", 1);
        std.c._errno().* = previous;
    }
}

fn nonblocking(fd: posix.fd_t) !void {
    const result: isize = if (is_linux) @bitCast(linux.fcntl(fd, linux.F.GETFL, 0)) else std.c.fcntl(fd, std.c.F.GETFL);
    if (posix.errno(result) != .SUCCESS) return error.GetFlagsFailed;
    const flags: usize = @as(usize, @intCast(result)) | @as(u32, @bitCast(posix.O{ .NONBLOCK = true }));
    const changed: isize = if (is_linux) @bitCast(linux.fcntl(fd, linux.F.SETFL, flags)) else std.c.fcntl(fd, std.c.F.SETFL, @as(c_int, @intCast(flags)));
    if (posix.errno(changed) != .SUCCESS) return error.SetFlagsFailed;
}

const Client = struct {
    fd: posix.fd_t = -1,
    kind: u8 = 0,
    eof: bool = false,
    sent: usize = 0,
    deadline: i96 = 0,

    fn close(self: *Client) void {
        if (self.fd >= 0) std.Io.Threaded.closeFd(self.fd);
        self.* = .{};
    }
};

fn event(io: std.Io, name: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, name);
    try std.Io.File.stdout().writeStreamingAll(io, "\n");
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedSocketPath;
    const address = try std.Io.net.UnixAddress.init(args[1]);
    var server = try address.listen(io, .{ .kernel_backlog = 8 });
    defer {
        server.deinit(io);
        std.Io.Dir.cwd().deleteFile(io, args[1]) catch {};
    }
    try nonblocking(server.socket.handle);
    wake = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (wake) |fd| std.Io.Threaded.closeFd(fd);
    var old_term: posix.Sigaction = undefined;
    posix.sigaction(.TERM, &.{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = 0 }, &old_term);
    defer posix.sigaction(.TERM, &old_term, null);
    var old_pipe: posix.Sigaction = undefined;
    posix.sigaction(.PIPE, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, &old_pipe);
    defer posix.sigaction(.PIPE, &old_pipe, null);
    var watcher = try Watcher.init();
    defer watcher.deinit();
    var clients: [8]Client = @splat(.{});
    defer for (&clients) |*client| client.close();
    const bytes: [16384]u8 = @splat('s');
    try event(io, "ready");
    while (true) {
        const stamp = std.Io.Clock.awake.now(io).nanoseconds;
        var until: ?i96 = null;
        var fds: [11]posix.pollfd = undefined;
        fds[0] = .{ .fd = server.socket.handle, .events = posix.POLL.IN, .revents = 0 };
        fds[1] = .{ .fd = wake[0], .events = posix.POLL.IN, .revents = 0 };
        fds[2] = .{ .fd = watcher.waitableFd(), .events = posix.POLL.IN, .revents = 0 };
        for (&clients, 0..) |*cl, i| {
            if (cl.fd >= 0) {
                if (stamp >= cl.deadline) {
                    try event(io, "timeout");
                    cl.close();
                } else until = @min(until orelse cl.deadline, cl.deadline);
            }
            fds[i + 3] = .{ .fd = cl.fd, .events = (if (!cl.eof) posix.POLL.IN else @as(i16, 0)) | (if (cl.kind == 's' or cl.kind == 'r' or cl.kind == 'f') posix.POLL.OUT else @as(i16, 0)), .revents = 0 };
        }
        const ms: i32 = if (until) |end| @intCast(@max(0, @divTrunc(end - std.Io.Clock.awake.now(io).nanoseconds + std.time.ns_per_ms - 1, std.time.ns_per_ms))) else -1;
        _ = posix.poll(&fds, ms) catch |err| {
            if (err != error.Interrupted) return err;
            // Rebuild readiness after EINTR; the handler's flag and wake byte
            // must still reach the normal shutdown path.
            if (interrupted.load(.seq_cst)) {
                try event(io, "interrupted");
                return;
            }
            continue;
        };
        if (interrupted.load(.seq_cst)) {
            try event(io, "interrupted");
            return;
        }
        var dead: [8]posix.fd_t = undefined;
        const count = try watcher.drain(&dead);
        for (dead[0..count]) |fd| for (&clients) |*cl| if (cl.fd == fd) {
            try event(io, if (cl.kind == 'r') "reset-closed" else "cancelled");
            cl.close();
            break;
        };
        for (&clients, 0..) |*cl, i| {
            if (cl.fd < 0 or fds[i + 3].fd != cl.fd) continue;
            if (std.Io.Clock.awake.now(io).nanoseconds >= cl.deadline) {
                try event(io, "timeout");
                cl.close();
                continue;
            }
            const ready = fds[i + 3].revents;
            if (!cl.eof and ready & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR) != 0) {
                var input: [16]u8 = undefined;
                const n = posix.read(cl.fd, &input) catch |err| switch (err) {
                    error.WouldBlock => continue,
                    else => {
                        if (cl.kind == 'r') try event(io, "reset-closed");
                        cl.close();
                        continue;
                    },
                };
                if (n == 0) {
                    cl.eof = true;
                    try watcher.add(cl.fd);
                } else if (cl.kind == 0) {
                    cl.kind = input[0];
                    if (cl.kind == 'r') try event(io, "reset-armed");
                }
            }
            if (cl.kind != 's' and cl.kind != 'r' and cl.kind != 'f') continue;
            if (ready & posix.POLL.OUT == 0) continue;
            const total: usize = if (cl.kind != 'f') response_size else 3;
            const payload = if (cl.kind != 'f') bytes[0..@min(bytes.len, total - cl.sent)] else "ok\n"[cl.sent..];
            const rc: isize = if (is_linux) @bitCast(linux.sendto(cl.fd, payload.ptr, payload.len, linux.MSG.NOSIGNAL, null, 0)) else std.c.send(cl.fd, payload.ptr, payload.len, 0);
            switch (posix.errno(rc)) {
                .SUCCESS => cl.sent += @intCast(rc),
                .AGAIN, .INTR => continue,
                .PIPE, .CONNRESET, .NOTCONN => {
                    try event(io, if (cl.kind == 'r') "reset-closed" else "reset");
                    cl.close();
                    continue;
                },
                else => return error.SendFailed,
            }
            if (cl.sent == total) {
                try event(io, if (cl.kind == 's') "slow-complete" else "fast-complete");
                cl.close();
            }
        }
        // Admission follows consumption of readiness for all old slots.
        if (fds[0].revents & posix.POLL.IN != 0) {
            const rc: isize = if (is_linux) @bitCast(linux.accept4(server.socket.handle, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC)) else std.c.accept(server.socket.handle, null, null);
            switch (posix.errno(rc)) {
                .SUCCESS => {},
                .AGAIN, .INTR => continue,
                else => return error.AcceptFailed,
            }
            const fd: posix.fd_t = @intCast(rc);
            var owned = true;
            defer if (owned) std.Io.Threaded.closeFd(fd);
            if (!is_linux) {
                try nonblocking(fd);
                if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) return error.SetFlagsFailed;
            }
            for (&clients) |*cl| if (cl.fd < 0) {
                cl.* = .{ .fd = fd, .deadline = std.Io.Clock.awake.now(io).nanoseconds + 3 * std.time.ns_per_s };
                owned = false;
                break;
            };
        }
    }
}
