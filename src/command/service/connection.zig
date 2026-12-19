//! Borrowed-resource Unix socket connection and bounded duplex relay.
const std = @import("std");
const Io = std.Io;

/// Kernel-reported PID of the connected Unix peer. Borrows the socket without
/// sending protocol bytes; filesystem access remains the service trust boundary.
pub fn peerPid(socket: std.posix.socket_t) !std.posix.pid_t {
    var pid: std.posix.pid_t = -1;
    if (@import("builtin").os.tag == .linux) {
        // Linux returns the whole ucred even though stop needs only its PID.
        const Cred = extern struct { pid: std.posix.pid_t, uid: u32, gid: u32 };
        var cred: Cred = undefined;
        var length: std.posix.socklen_t = @sizeOf(Cred);
        const result = std.posix.system.getsockopt(socket, std.posix.SOL.SOCKET, std.posix.SO.PEERCRED, @ptrCast(&cred), &length);
        if (std.posix.errno(result) != .SUCCESS or length != @sizeOf(Cred)) return error.PeerIdentityUnavailable;
        pid = cred.pid;
    } else if (@import("builtin").os.tag == .macos) {
        var length: std.posix.socklen_t = @sizeOf(@TypeOf(pid));
        // XNU sys/un.h: SOL_LOCAL = 0, LOCAL_PEERPID = 2.
        const result = std.posix.system.getsockopt(socket, 0, 2, &pid, &length);
        if (std.posix.errno(result) != .SUCCESS or length != @sizeOf(@TypeOf(pid))) return error.PeerIdentityUnavailable;
    } else return error.UnsupportedPlatform;
    if (pid <= 0) return error.PeerIdentityUnavailable;
    return pid;
}

const ConnectCompletion = union(enum) {
    stream: anyerror!Io.net.Stream,
    deadline: Io.Cancelable!void,
};

fn connectTask(io: Io, address: *const Io.net.UnixAddress) anyerror!Io.net.Stream {
    return address.connect(io);
}

/// Connect before an absolute awake-clock deadline. The address remains borrowed
/// until the connect task has been joined, including when the deadline wins.
pub fn connect(io: Io, address: Io.net.UnixAddress, deadline: Io.Clock.Timestamp) !Io.net.Stream {
    if (deadline.clock != .awake) return error.InvalidDeadline;
    if (deadline.raw.nanoseconds <= Io.Clock.awake.now(io).nanoseconds) return error.Timeout;

    var storage: [2]ConnectCompletion = undefined;
    var tasks = Io.Select(ConnectCompletion).init(io, &storage);
    defer while (tasks.cancel()) |completion| switch (completion) {
        .stream => |value| if (value) |stream| stream.close(io) else |_| {},
        .deadline => {},
    };

    try tasks.concurrent(.stream, connectTask, .{ io, &address });
    try tasks.concurrent(.deadline, Io.Clock.Timestamp.wait, .{ deadline, io });
    return switch (try tasks.await()) {
        .stream => |value| blk: {
            const stream = try value;
            // Timer scheduling must not admit a connect completed past its
            // absolute deadline merely because the stream is dequeued first.
            if (deadline.raw.nanoseconds <= Io.Clock.awake.now(io).nanoseconds) {
                stream.close(io);
                break :blk error.Timeout;
            }
            break :blk stream;
        },
        .deadline => |wait_result| blk: {
            try wait_result;
            break :blk error.Timeout;
        },
    };
}

const InputContext = struct { io: Io, stream: Io.net.Stream, input: Io.File };
const OutputContext = struct { io: Io, stream: Io.net.Stream, output: Io.File };

fn relayInput(ctx: InputContext) anyerror!void {
    var file_buffer: [16 * 1024]u8 = undefined;
    var socket_buffer: [16 * 1024]u8 = undefined;
    var writer = ctx.stream.writer(ctx.io, &socket_buffer);
    while (true) {
        const n = ctx.input.readStreaming(ctx.io, &.{&file_buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        writer.interface.writeAll(file_buffer[0..n]) catch |err| {
            if (writer.err) |socket_err| return socket_err;
            return err;
        };
        writer.interface.flush() catch |err| {
            if (writer.err) |socket_err| return socket_err;
            return err;
        };
    }
    writer.interface.flush() catch |err| {
        if (writer.err) |socket_err| return socket_err;
        return err;
    };
    try ctx.stream.shutdown(ctx.io, .send);
}

fn relayOutput(ctx: OutputContext) anyerror!void {
    var socket_buffer: [16 * 1024]u8 = undefined;
    var vectors: [1][]u8 = .{&socket_buffer};
    while (true) {
        const n = try ctx.stream.read(ctx.io, &vectors);
        if (n == 0) return;
        try ctx.output.writeStreamingAll(ctx.io, socket_buffer[0..n]);
    }
}

/// Wait for peer loss after request read EOF, without confusing write-half-close
/// with full close. The socket is borrowed and must remain open until this task
/// has been canceled/joined. Own one such task only while a request is outstanding;
/// cancel it when work/response delivery finishes. There is no service-wide timer.
///
/// Darwin requires writable interest to observe full close, but live sockets are
/// normally writable. Sample once, then sleep rather than spinning on readiness.
/// Detection can lag by 25ms plus scheduling; no bytes or socket flags are changed.
/// TODO: replace sampling when std.Io exposes a suitable full-close wait operation.
pub fn waitForFullClose(io: Io, stream: Io.net.Stream) !void {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .linux) return error.UnsupportedPlatform;
    while (true) {
        try io.checkCancel();
        var fds = [_]std.posix.pollfd{.{
            .fd = stream.socket.handle,
            .events = std.posix.POLL.OUT,
            .revents = 0,
        }};
        _ = try std.posix.poll(&fds, 0);
        const events = fds[0].revents;
        if (events & std.posix.POLL.NVAL != 0) return error.InvalidSocket;
        if (events & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) return;
        try io.sleep(.fromMilliseconds(25), .awake);
    }
}

const RelayCompletion = union(enum) { input: anyerror!void, output: anyerror!void };

/// Relay a file to the socket and the socket to a file independently. All
/// handles are borrowed. Request EOF half-closes only the send side; response
/// EOF ends the relay and cancels/joins any input still waiting on its file.
pub fn relay(io: Io, stream: Io.net.Stream, input: Io.File, output: Io.File) !void {
    var storage: [2]RelayCompletion = undefined;
    var tasks = Io.Select(RelayCompletion).init(io, &storage);
    defer tasks.cancelDiscard();

    try tasks.concurrent(.input, relayInput, .{InputContext{ .io = io, .stream = stream, .input = input }});
    try tasks.concurrent(.output, relayOutput, .{OutputContext{ .io = io, .stream = stream, .output = output }});
    var remaining: usize = 2;
    while (remaining > 0) {
        const completion = try tasks.await();
        remaining -= 1;
        switch (completion) {
            .input => |result| try result,
            .output => |result| {
                try result;
                // A completed input failure remains visible even if response
                // EOF wins the race. Cancellation itself is not a failure.
                while (tasks.cancel()) |pending| switch (pending) {
                    .input => |input_result| input_result catch |err| {
                        if (err != error.Canceled) return err;
                    },
                    .output => unreachable,
                };
                return;
            },
        }
    }
}
