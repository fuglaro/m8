//! Bounded, independent byte streams driven together by POSIX poll.
const std = @import("std");
const process = @import("process.zig");

extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn close(c_int) c_int;
extern "c" fn shutdown(c_int, c_int) c_int;
extern "c" fn fcntl(c_int, c_int, ...) c_int;
const nonblock: c_int = if (@import("builtin").os.tag == .linux) 0x800 else 4;

pub const Stream = struct {
    source: union(enum) { fd: c_int, bytes: []const u8 },
    sink: c_int,
    finish: enum { leave_open, close, half_close } = .leave_open,
    buffer: [16384]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    eof: bool = false,
    done: bool = false,
    flags: ?c_int = null,
    drain_on_broken_pipe: bool = false,
    rejected: bool = false,

    fn restore(self: *Stream) void {
        if (self.flags) |flags| _ = fcntl(self.sink, @as(c_int, 4), flags);
        self.flags = null;
    }
    fn finishOutput(self: *Stream) !void {
        if (self.finish == .half_close and shutdown(self.sink, 1) != 0) return error.ShutdownFailed;
        if (self.finish == .close) {
            self.restore();
            _ = close(self.sink);
        }
        self.done = true;
    }
};

fn retryable() bool {
    const err = std.c.errno(@as(c_int, -1));
    return err == .AGAIN or err == .INTR;
}

/// A close-finish sink transfers ownership, including on error. Sources and
/// leave-open/half-close sinks remain owned by the caller. Read EOF ends only
/// that stream, never an independent stream in the opposite direction.
pub fn run(streams: []Stream) !void {
    std.debug.assert(streams.len <= 3);
    defer {
        // stdout and stderr may share an open file description (2>&1).
        var i = streams.len;
        while (i > 0) {
            i -= 1;
            const stream = &streams[i];
            stream.restore();
            if (!stream.done and stream.finish == .close) _ = close(stream.sink);
        }
    }
    for (streams) |*stream| {
        const flags = fcntl(stream.sink, @as(c_int, 3));
        if (flags < 0 or fcntl(stream.sink, @as(c_int, 4), flags | nonblock) < 0) return error.FcntlFailed;
        stream.flags = flags;
    }
    var fds: [6]std.posix.pollfd = undefined;
    while (true) {
        try process.check();
        var active = false;
        for (streams, 0..) |*stream, i| {
            if (!stream.done and stream.start == stream.end) {
                stream.start = 0;
                stream.end = 0;
                if (stream.source == .bytes and !stream.eof) {
                    const bytes = stream.source.bytes;
                    const n = @min(bytes.len, stream.buffer.len);
                    @memcpy(stream.buffer[0..n], bytes[0..n]);
                    stream.end = n;
                    stream.source = .{ .bytes = bytes[n..] };
                    stream.eof = n == bytes.len;
                }
                if (stream.eof and stream.end == 0) try stream.finishOutput();
            }
            active = active or !stream.done;
            fds[i * 2] = .{
                .fd = if (!stream.done and !stream.eof and stream.end < stream.buffer.len and stream.source == .fd) stream.source.fd else -1,
                .events = 1,
                .revents = 0,
            };
            fds[i * 2 + 1] = .{
                .fd = if (!stream.done and stream.start < stream.end) stream.sink else -1,
                .events = 4,
                .revents = 0,
            };
        }
        if (!active) return;
        const count = streams.len * 2;
        if (std.c.poll(&fds, @intCast(count), 100) < 0) {
            if (retryable()) continue;
            return error.PollFailed;
        }
        for (streams, 0..) |*stream, i| {
            if (stream.done) continue;
            if ((fds[i * 2].revents & (1 | 8 | 16)) != 0) {
                const n = read(stream.source.fd, stream.buffer[stream.end..].ptr, stream.buffer.len - stream.end);
                if (n == 0) stream.eof = true else if (n < 0) {
                    if (!retryable()) return error.ReadFailed;
                } else stream.end += @intCast(n);
            }
            if ((fds[i * 2 + 1].revents & (4 | 8 | 16)) != 0) {
                const n = write(stream.sink, stream.buffer[stream.start..].ptr, stream.end - stream.start);
                if (n < 0) {
                    if (stream.drain_on_broken_pipe and std.c.errno(@as(c_int, -1)) == .PIPE) {
                        stream.rejected = true;
                        stream.eof = true;
                        stream.start = 0;
                        stream.end = 0;
                        try stream.finishOutput();
                    } else if (!retryable()) return error.WriteFailed;
                } else if (n == 0) return error.WriteFailed else stream.start += @intCast(n);
            }
            if ((fds[i * 2].revents & 32) != 0 or (fds[i * 2 + 1].revents & 32) != 0) return error.InvalidDescriptor;
        }
    }
}
