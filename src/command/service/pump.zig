//! Bounded, independent byte streams driven by a fixed Zig I/O batch.
const std = @import("std");
const process = @import("process.zig");

const linux = std.os.linux;
const is_linux = @import("builtin").os.tag == .linux;
const nonblock: c_int = if (is_linux) @bitCast(linux.O{ .NONBLOCK = true }) else @bitCast(std.c.O{ .NONBLOCK = true });

pub const Stream = struct {
    source: union(enum) { fd: c_int, bytes: []const u8 },
    sink: c_int,
    /// A pipe created for a child, with this process as its only writer.
    /// After writable readiness, a PIPE_BUF-sized write fits without changing
    /// the descriptor's blocking mode. Other descriptors need nonblocking I/O.
    pipe_sink: bool = false,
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
        // Even a close-owned sink can share status flags with a surviving dup.
        if (self.flags) |flags| {
            if (is_linux) {
                _ = linux.fcntl(self.sink, linux.F.SETFL, @intCast(flags));
            } else {
                _ = std.c.fcntl(self.sink, std.c.F.SETFL, flags);
            }
        }
        self.flags = null;
    }
    fn finishOutput(self: *Stream, io: std.Io) !void {
        if (self.finish == .half_close) io.vtable.netShutdown(io.userdata, self.sink, .send) catch return error.ShutdownFailed;
        if (self.finish == .close) {
            self.restore();
            (std.Io.File{ .handle = self.sink, .flags = .{ .nonblocking = !self.pipe_sink } }).close(io);
        }
        self.done = true;
    }
};

/// A close-finish sink transfers ownership, including on error. Sources and
/// leave-open/half-close sinks remain owned by the caller. Read EOF ends only
/// that stream, never an independent stream in the opposite direction.
pub fn run(io: std.Io, streams: []Stream) !void {
    const signals = process.Signals.init();
    defer signals.deinit();
    std.debug.assert(streams.len <= 3);
    defer {
        // stdout and stderr may share an open file description (2>&1).
        var i = streams.len;
        while (i > 0) {
            i -= 1;
            const stream = &streams[i];
            stream.restore();
            if (!stream.done and stream.finish == .close) (std.Io.File{ .handle = stream.sink, .flags = .{ .nonblocking = !stream.pipe_sink } }).close(io);
        }
    }
    // Owned child-input pipes use bounded writes below. Borrowed outputs and
    // sockets can share writers or have different readiness thresholds.
    for (streams) |*stream| {
        if (stream.pipe_sink) continue;
        const flags: c_int = if (is_linux) blk: {
            const raw = linux.fcntl(stream.sink, linux.F.GETFL, 0);
            if (linux.errno(raw) != .SUCCESS) return error.FcntlFailed;
            break :blk @intCast(raw);
        } else std.c.fcntl(stream.sink, std.c.F.GETFL);
        if (flags < 0) return error.FcntlFailed;
        if (is_linux) {
            const raw = linux.fcntl(stream.sink, linux.F.SETFL, @intCast(flags | nonblock));
            if (linux.errno(raw) != .SUCCESS) return error.FcntlFailed;
        } else if (std.c.fcntl(stream.sink, std.c.F.SETFL, flags | nonblock) < 0) return error.FcntlFailed;
        stream.flags = flags;
    }
    // One operation per stream: fill its fixed buffer, then drain it before
    // reading again. Other streams continue independently under backpressure.
    // Vectors and buffers must not change until their completion is dequeued.
    var storage: [4]std.Io.Operation.Storage = undefined;
    var batch = std.Io.Batch.init(&storage);
    var pending = [3]bool{ false, false, false };
    var read_vectors: [3][1][]u8 = undefined;
    var write_vectors: [3][1][]const u8 = undefined;
    var wake_vectors: [1][]u8 = undefined;
    var wake_byte: [1]u8 = undefined;
    if (!process.addWake(&batch, 3, &wake_vectors, &wake_byte)) return error.WakeUnavailable;
    // Cancel before restoring flags, closing owned sinks, or ending buffer lifetime.
    defer batch.cancel(io);
    while (true) {
        try process.check();
        var active = false;
        for (streams, 0..) |*stream, i| {
            if (stream.done) continue;
            if (pending[i]) {
                active = true;
                continue;
            }
            if (stream.start == stream.end) {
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
                if (stream.eof and stream.end == 0) {
                    try stream.finishOutput(io);
                    continue;
                }
            }
            if (stream.start < stream.end) {
                // Keep the large read buffer; only split writes to exclusive
                // child-input pipes at their target's safe readiness bound.
                const end = if (stream.pipe_sink) @min(stream.end, stream.start + process.pipe_write_limit) else stream.end;
                write_vectors[i] = .{stream.buffer[stream.start..end]};
                batch.addAt(@intCast(i), .{ .file_write_streaming = .{
                    .file = .{ .handle = stream.sink, .flags = .{ .nonblocking = !stream.pipe_sink } },
                    .data = &write_vectors[i],
                } });
            } else {
                read_vectors[i] = .{&stream.buffer};
                batch.addAt(@intCast(i), .{ .file_read_streaming = .{
                    .file = .{ .handle = stream.source.fd, .flags = .{ .nonblocking = false } },
                    .data = &read_vectors[i],
                } });
            }
            pending[i] = true;
            active = true;
        }
        if (!active) return;
        try batch.awaitConcurrent(io, .none);
        while (batch.next()) |completion| {
            if (completion.index == 3) {
                _ = completion.result.file_read_streaming catch |err| switch (err) {
                    error.WouldBlock => 0,
                    else => return error.WakeFailed,
                };
                try process.consumeWake();
                if (!process.addWake(&batch, 3, &wake_vectors, &wake_byte)) return error.WakeFailed;
                continue;
            }
            const stream = &streams[completion.index];
            pending[completion.index] = false;
            switch (completion.result) {
                .file_read_streaming => |result| {
                    const n = result catch |err| switch (err) {
                        error.EndOfStream => {
                            stream.eof = true;
                            continue;
                        },
                        error.WouldBlock => continue,
                        else => return error.ReadFailed,
                    };
                    if (n == 0) stream.eof = true else stream.end = n;
                },
                .file_write_streaming => |result| {
                    const n = result catch |err| switch (err) {
                        error.WouldBlock => continue,
                        error.BrokenPipe => {
                            if (!stream.drain_on_broken_pipe) return error.WriteFailed;
                            stream.rejected = true;
                            stream.eof = true;
                            stream.start = 0;
                            stream.end = 0;
                            try stream.finishOutput(io);
                            continue;
                        },
                        else => return error.WriteFailed,
                    };
                    if (n == 0) return error.WriteFailed;
                    stream.start += n;
                },
                else => unreachable,
            }
        }
    }
}
