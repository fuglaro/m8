//! Full-disconnect readiness for clients that have finished their request input.
const std = @import("std");
const c = std.c;
const EPOLL = std.os.linux.EPOLL;
const os = @import("builtin").os.tag;

/// Reports full peer disconnects, not a peer's write-half shutdown. Register a
/// socket after its read side reaches EOF. The descriptor returned by
/// waitableFd can be included in an existing poll loop; drain is always
/// nonblocking and returns disconnected socket descriptors as identities.
pub const Watcher = struct {
    fd: c.fd_t = -1,

    pub fn init() !Watcher {
        if (os == .macos) {
            const fd = c.kqueue();
            if (fd < 0) return error.SystemCallFailed;
            errdefer _ = c.close(fd);
            if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.SystemCallFailed;
            return .{ .fd = fd };
        } else if (os == .linux) {
            const fd = c.epoll_create1(EPOLL.CLOEXEC);
            if (fd < 0) return error.SystemCallFailed;
            return .{ .fd = fd };
        } else return error.UnsupportedPlatform;
    }

    pub fn deinit(self: *Watcher) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
    }

    pub fn waitableFd(self: *const Watcher) c.fd_t {
        return self.fd;
    }

    pub fn add(self: *Watcher, socket_fd: c.fd_t) !void {
        if (os == .macos) {
            const change = keventChange(socket_fd, true);
            if (c.kevent(self.fd, &.{change}, 1, &.{}, 0, null) < 0)
                return error.SystemCallFailed;
        } else if (os == .linux) {
            var event: c.epoll_event = .{ .events = EPOLL.HUP | EPOLL.ET, .data = .{ .fd = socket_fd } };
            if (c.epoll_ctl(self.fd, EPOLL.CTL_ADD, socket_fd, &event) < 0)
                return error.SystemCallFailed;
        }
    }

    pub fn remove(self: *Watcher, socket_fd: c.fd_t) !void {
        if (os == .macos) {
            const change = keventChange(socket_fd, false);
            if (c.kevent(self.fd, &.{change}, 1, &.{}, 0, null) < 0)
                return error.SystemCallFailed;
        } else if (os == .linux) {
            if (c.epoll_ctl(self.fd, EPOLL.CTL_DEL, socket_fd, null) < 0)
                return error.SystemCallFailed;
        }
    }

    /// Drain currently queued full-disconnect notifications into `out`.
    /// Events are edge-triggered; remove a registration after consuming it.
    pub fn drain(self: *Watcher, out: []c.fd_t) !usize {
        if (out.len == 0) return 0;
        if (os == .macos) {
            var events: [64]c.Kevent = undefined;
            const cap = @min(out.len, events.len);
            const n = c.kevent(self.fd, &.{}, 0, &events, @intCast(cap), &.{ .sec = 0, .nsec = 0 });
            if (n < 0) {
                if (c.errno(@as(c_int, -1)) == .INTR) return 0;
                return error.SystemCallFailed;
            }
            var count: usize = 0;
            for (events[0..@intCast(n)]) |event| {
                // EVFILT_WRITE is immediately ready on healthy sockets. Ignore
                // that initial writable edge; EOF marks the actual close.
                if ((event.flags & c.EV.EOF) != 0) {
                    out[count] = @intCast(event.ident);
                    count += 1;
                }
            }
            return count;
        } else if (os == .linux) {
            var events: [64]c.epoll_event = undefined;
            const cap = @min(out.len, events.len);
            const n = c.epoll_wait(self.fd, &events, @intCast(cap), 0);
            if (n < 0) {
                if (c.errno(@as(c_int, -1)) == .INTR) return 0;
                return error.SystemCallFailed;
            }
            for (events[0..@intCast(n)], 0..) |event, i| out[i] = event.data.fd;
            return @intCast(n);
        } else return error.UnsupportedPlatform;
    }
};

fn keventChange(fd: c.fd_t, add: bool) c.Kevent {
    return .{
        .ident = @intCast(fd),
        .filter = c.EVFILT.WRITE,
        .flags = if (add) c.EV.ADD | c.EV.CLEAR else c.EV.DELETE,
        .fflags = 0,
        .data = 0,
        .udata = 0,
    };
}

test "socket full close is distinct from half-close" {
    if (os != .macos and os != .linux) return error.SkipZigTest;
    var watcher = try Watcher.init();
    defer watcher.deinit();
    const flags = c.fcntl(watcher.waitableFd(), c.F.GETFD);
    try std.testing.expect(flags >= 0 and flags & @as(c_int, c.FD_CLOEXEC) != 0);

    var pair: [2]c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer _ = c.close(pair[0]);
    defer {
        if (pair[1] >= 0) _ = c.close(pair[1]);
    }
    try watcher.add(pair[0]);

    // Consume kqueue's initial writable notification while the socket is live.
    var events: [4]c.fd_t = undefined;
    _ = try watcher.drain(&events);
    try std.testing.expectEqual(@as(c_int, 0), c.shutdown(pair[1], c.SHUT.WR));
    var byte: u8 = 0;
    try std.testing.expectEqual(@as(isize, 0), c.recv(pair[0], &byte, 1, 0));

    // Read EOF / write-half shutdown alone is not a full disconnect.
    var ready = c.pollfd{ .fd = watcher.waitableFd(), .events = c.POLL.IN, .revents = 0 };
    try std.testing.expectEqual(@as(c_int, 0), c.poll(@ptrCast(&ready), 1, 0));
    try std.testing.expectEqual(@as(usize, 0), try watcher.drain(&events));

    // Closing the still-open peer end must produce a notification promptly.
    _ = c.close(pair[1]);
    var notified = false;
    for (0..100) |_| {
        ready.revents = 0;
        if (c.poll(@ptrCast(&ready), 1, 10) > 0 and try watcher.drain(&events) > 0) {
            notified = true;
            break;
        }
    }
    try std.testing.expect(notified);
    try std.testing.expectEqual(pair[0], events[0]);
    try std.testing.expectEqual(@as(usize, 0), try watcher.drain(&events));
    try watcher.remove(pair[0]);
    try std.testing.expectEqual(@as(c_int, 0), c.poll(@ptrCast(&ready), 1, 0));
    try std.testing.expectEqual(@as(usize, 0), try watcher.drain(&events));
    pair[1] = -1; // already closed above
}
