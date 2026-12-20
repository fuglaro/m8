//! Live Unix-socket checks for the stdlib-only connection candidate.
//! Use `zig build test-mcp-live`: its separate process deadline remains effective
//! if a cancel/join contract hangs. In-task deadlines alone cannot guarantee it.
const std = @import("std");
const Io = std.Io;
const connection = @import("command/service/connection.zig");
const allocator = std.testing.allocator;

const Peer = struct {
    io: Io,
    server: *Io.net.Server,
    request: []const u8,
    fn serve(self: *Peer) !void {
        const socket = try self.server.accept(self.io);
        defer socket.close(self.io);
        var block: [16 * 1024]u8 = undefined;
        var socket_buffer: [1024]u8 = undefined;
        var writer = socket.writer(self.io, &socket_buffer);
        var sent: usize = 0;
        // Deliberately fill the response direction before consuming request.
        while (sent < 256 * 1024) {
            const n = @min(block.len, 256 * 1024 - sent);
            for (block[0..n], 0..) |*byte, i| byte.* = @truncate(sent + i);
            try writer.interface.writeAll(block[0..n]);
            try writer.interface.flush();
            sent += n;
        }
        var received: usize = 0;
        var vectors: [1][]u8 = .{&block};
        while (true) {
            const n = try socket.read(self.io, &vectors);
            if (n == 0) break;
            if (n > self.request.len - received) return error.BadRequestLength;
            try std.testing.expectEqualSlices(u8, self.request[received .. received + n], block[0..n]);
            received += n;
        }
        if (received != self.request.len) return error.BadRequestLength;
        try writer.interface.writeAll("FOOTER!");
        try writer.interface.flush();
        try socket.shutdown(self.io, .send);
    }
};

fn readAll(io: Io, file: Io.File) ![]u8 {
    var storage: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &storage);
    return reader.interface.allocRemaining(allocator, .unlimited);
}

fn duplexScenario(io: Io) !void {
    const dir = try @import("test_tmp.zig").makeSocketDir(allocator, io, "mcp-socket-io");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const socket_path = try std.fs.path.join(allocator, &.{ dir, "peer.sock" });
    defer allocator.free(socket_path);
    const input_path = try std.fs.path.join(allocator, &.{ dir, "input" });
    defer allocator.free(input_path);
    const output_path = try std.fs.path.join(allocator, &.{ dir, "output" });
    defer allocator.free(output_path);

    const input_bytes = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(input_bytes);
    for (input_bytes, 0..) |*byte, i| byte.* = @truncate(i * 37);
    const source = try std.Io.Dir.createFileAbsolute(io, input_path, .{ .exclusive = true });
    defer source.close(io);
    try source.writeStreamingAll(io, input_bytes);
    const input = try std.Io.Dir.openFileAbsolute(io, input_path, .{ .mode = .read_only });
    defer input.close(io);
    const output = try std.Io.Dir.createFileAbsolute(io, output_path, .{ .exclusive = true });
    var output_open = true;
    defer if (output_open) output.close(io);

    const address = try Io.net.UnixAddress.init(socket_path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var peer: Peer = .{ .io = io, .server = &server, .request = input_bytes };
    var peer_task = try io.concurrent(Peer.serve, .{&peer});
    var peer_joined = false;
    defer {
        if (!peer_joined) _ = peer_task.cancel(io) catch {};
    }
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake });
    const stream = try connection.connect(io, address, deadline);
    defer stream.close(io);
    try connection.relay(io, stream, input, output);
    try peer_task.await(io);
    peer_joined = true;
    output.close(io);
    output_open = false;
    const output_read = try std.Io.Dir.openFileAbsolute(io, output_path, .{ .mode = .read_only });
    defer output_read.close(io);

    const actual = try readAll(io, output_read);
    defer allocator.free(actual);
    try std.testing.expectEqual(@as(usize, 256 * 1024 + 7), actual.len);
    for (actual[0 .. 256 * 1024], 0..) |byte, i| try std.testing.expectEqual(@as(u8, @truncate(i)), byte);
    try std.testing.expectEqualStrings("FOOTER!", actual[256 * 1024 ..]);
}

const ScenarioCompletion = union(enum) { scenario: anyerror!void, deadline: Io.Cancelable!void };

fn boundedScenario(io: Io, comptime scenario: anytype, args: anytype) !void {
    var storage: [2]ScenarioCompletion = undefined;
    var tasks = Io.Select(ScenarioCompletion).init(io, &storage);
    defer tasks.cancelDiscard();
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake });
    try tasks.concurrent(.scenario, scenario, args);
    try tasks.concurrent(.deadline, Io.Clock.Timestamp.wait, .{ deadline, io });
    switch (try tasks.await()) {
        .scenario => |result| try result,
        .deadline => |result| {
            try result;
            return error.TestTimedOut;
        },
    }
}

test "named Unix socket duplex relays large binary streams and EOF footer" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    try boundedScenario(threaded.io(), duplexScenario, .{threaded.io()});
}

const repeat_count = 32;
const RepeatPeer = struct {
    io: Io,
    server: *Io.net.Server,
    fn serve(self: *RepeatPeer) !void {
        for (0..repeat_count) |_| {
            const socket = try self.server.accept(self.io);
            defer socket.close(self.io);
            var buffer: [64]u8 = undefined;
            var vectors: [1][]u8 = .{&buffer};
            while (try socket.read(self.io, &vectors) != 0) {}
            var out: [16]u8 = undefined;
            var writer = socket.writer(self.io, &out);
            try writer.interface.writeAll("EOF-OK");
            try writer.interface.flush();
            try socket.shutdown(self.io, .send);
        }
    }
};

fn repeatedClients(io: Io) !void {
    const dir = try @import("test_tmp.zig").makeSocketDir(allocator, io, "mcp-socket-repeat");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const sockpath = try std.fs.path.join(allocator, &.{ dir, "repeat.sock" });
    defer allocator.free(sockpath);
    const emptypath = try std.fs.path.join(allocator, &.{ dir, "empty" });
    defer allocator.free(emptypath);
    const empty = try std.Io.Dir.createFileAbsolute(io, emptypath, .{ .exclusive = true });
    defer empty.close(io);
    const address = try Io.net.UnixAddress.init(sockpath);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var peer: RepeatPeer = .{ .io = io, .server = &server };
    var peer_task = try io.concurrent(RepeatPeer.serve, .{&peer});
    var peer_joined = false;
    defer {
        if (!peer_joined) _ = peer_task.cancel(io) catch {};
    }
    for (0..repeat_count) |i| {
        const output_path = try std.fmt.allocPrint(allocator, "{s}/out-{d}", .{ dir, i });
        defer allocator.free(output_path);
        const input = try std.Io.Dir.openFileAbsolute(io, emptypath, .{ .mode = .read_only });
        defer input.close(io);
        const output = try std.Io.Dir.createFileAbsolute(io, output_path, .{ .exclusive = true });
        var output_open = true;
        defer if (output_open) output.close(io);
        const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
        const client = try connection.connect(io, address, deadline);
        defer client.close(io);
        try connection.relay(io, client, input, output);
        output.close(io);
        output_open = false;
        const result_file = try std.Io.Dir.openFileAbsolute(io, output_path, .{ .mode = .read_only });
        defer result_file.close(io);
        const actual = try readAll(io, result_file);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings("EOF-OK", actual);
    }
    try peer_task.await(io);
    peer_joined = true;
}

test "32 repeated named Unix clients relay EOF and clean up" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    try boundedScenario(threaded.io(), repeatedClients, .{threaded.io()});
}

const HeldPeer = struct {
    io: Io,
    server: *Io.net.Server,
    observed: *Io.Queue(u8),
    release: *Io.Queue(u8),
    wait_for_byte: bool,
    fn serve(self: *HeldPeer) !void {
        const socket = try self.server.accept(self.io);
        defer socket.close(self.io);
        var byte: [1]u8 = undefined;
        var vectors: [1][]u8 = .{&byte};
        if (self.wait_for_byte) {
            if (try socket.read(self.io, &vectors) != 1) return error.ExpectedRequestByte;
        } else {
            // The read-cancel case starts with empty input. Observe the relay's
            // send-side EOF before signaling: accept alone doesn't establish
            // that the relay has even started.
            if (try socket.read(self.io, &vectors) != 0) return error.ExpectedRequestEof;
        }
        try self.observed.putOne(self.io, 1);
        _ = try self.release.getOne(self.io);
    }
};

fn cancelRelay(io: Io, write_case: bool) !void {
    const dir = try @import("test_tmp.zig").makeSocketDir(allocator, io, if (write_case) "mcp-socket-write-cancel" else "mcp-socket-read-cancel");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const sockpath = try std.fs.path.join(allocator, &.{ dir, "held.sock" });
    defer allocator.free(sockpath);
    const inpath = try std.fs.path.join(allocator, &.{ dir, "input" });
    defer allocator.free(inpath);
    const outpath = try std.fs.path.join(allocator, &.{ dir, "output" });
    defer allocator.free(outpath);
    const source = try std.Io.Dir.createFileAbsolute(io, inpath, .{ .exclusive = true });
    defer source.close(io);
    if (write_case) {
        const data = try allocator.alloc(u8, 64 * 1024 * 1024);
        defer allocator.free(data);
        @memset(data, 0xA5);
        try source.writeStreamingAll(io, data);
    }
    const input = try std.Io.Dir.openFileAbsolute(io, inpath, .{ .mode = .read_only });
    defer input.close(io);
    const output = try std.Io.Dir.createFileAbsolute(io, outpath, .{ .exclusive = true });
    defer output.close(io);
    const address = try Io.net.UnixAddress.init(sockpath);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var observed_storage: [1]u8 = undefined;
    var release_storage: [1]u8 = undefined;
    var observed: Io.Queue(u8) = .init(&observed_storage);
    var release: Io.Queue(u8) = .init(&release_storage);
    defer observed.close(io);
    defer release.close(io);
    var peer: HeldPeer = .{ .io = io, .server = &server, .observed = &observed, .release = &release, .wait_for_byte = write_case };
    var peer_task = try io.concurrent(HeldPeer.serve, .{&peer});
    var peer_joined = false;
    defer {
        if (!peer_joined) {
            release.putOne(io, 1) catch {};
            _ = peer_task.cancel(io) catch {};
        }
    }
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    const socket = try connection.connect(io, address, deadline);
    defer socket.close(io);
    var relay_task = try io.concurrent(connection.relay, .{ io, socket, input, output });
    defer _ = relay_task.cancel(io) catch {};
    _ = try observed.getOne(io);
    try std.testing.expectError(error.Canceled, relay_task.cancel(io));
    try release.putOne(io, 1);
    try peer_task.await(io);
    peer_joined = true;
}

fn cancelReadScenario(io: Io) !void {
    try cancelRelay(io, false);
}
fn cancelWriteScenario(io: Io) !void {
    try cancelRelay(io, true);
}

test "cancel pending socket read joins relay before cleanup" {
    // TODO(dev/IDEAS.md): remove after updating Zig with upstream 0aab22eb30a9.
    // Cancellation during nested relay startup can be consumed by allocator
    // stack capture, just as in the reduced cold regression below.
    if (@import("builtin").os.tag == .macos and
        @as(std.heap.SafeAllocator.Options, .{}).stack_trace_frames != 0)
        return error.SkipZigTest;

    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    try boundedScenario(threaded.io(), cancelReadScenario, .{threaded.io()});
}

test "cancel socket write under peer backpressure joins relay before cleanup" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    try boundedScenario(threaded.io(), cancelWriteScenario, .{threaded.io()});
}

const ClosedPeer = struct {
    io: Io,
    server: *Io.net.Server,
    closed: *Io.Queue(u8),
    fn serve(self: *ClosedPeer) !void {
        const socket = try self.server.accept(self.io);
        socket.close(self.io);
        try self.closed.putOne(self.io, 1);
    }
};

fn closedPeerWrite(io: Io) !void {
    const dir = try @import("test_tmp.zig").makeSocketDir(allocator, io, "mcp-socket-closed-peer");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const sockpath = try std.fs.path.join(allocator, &.{ dir, "closed.sock" });
    defer allocator.free(sockpath);
    const inpath = try std.fs.path.join(allocator, &.{ dir, "input" });
    defer allocator.free(inpath);
    const outpath = try std.fs.path.join(allocator, &.{ dir, "output" });
    defer allocator.free(outpath);
    const source = try std.Io.Dir.createFileAbsolute(io, inpath, .{ .exclusive = true });
    defer source.close(io);
    const data = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(data);
    @memset(data, 0x5A);
    try source.writeStreamingAll(io, data);
    const input = try std.Io.Dir.openFileAbsolute(io, inpath, .{ .mode = .read_only });
    defer input.close(io);
    const output = try std.Io.Dir.createFileAbsolute(io, outpath, .{ .exclusive = true });
    defer output.close(io);
    const address = try Io.net.UnixAddress.init(sockpath);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var closed_storage: [1]u8 = undefined;
    var closed: Io.Queue(u8) = .init(&closed_storage);
    defer closed.close(io);
    var peer: ClosedPeer = .{ .io = io, .server = &server, .closed = &closed };
    var peer_task = try io.concurrent(ClosedPeer.serve, .{&peer});
    var joined = false;
    defer {
        if (!joined) _ = peer_task.cancel(io) catch {};
    }
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    const socket = try connection.connect(io, address, deadline);
    defer socket.close(io);
    _ = try closed.getOne(io);
    const relay_result = connection.relay(io, socket, input, output);
    if (relay_result) |_| {} else |err| {
        // Response EOF can cancel input before its first write. If input sees
        // closure first, retain the real pipe/reset/unconnected failure.
        try std.testing.expect(err == error.BrokenPipe or err == error.ConnectionResetByPeer or err == error.SocketUnconnected);
    }
    try peer_task.await(io);
    joined = true;
}

test "real closed Unix peer settles relay with EOF or a transport failure" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    try boundedScenario(threaded.io(), closedPeerWrite, .{threaded.io()});
}

// Reduced from the relay cancellation hang: no sockets, files, signals or
// application transport code are involved. Cold nested task startup/cancellation
// must settle just as a single queue waiter does. Unfixed Zig 0.17.1 can swallow
// cancellation in SafeAllocator's stack capture on macOS (upstream 0aab22eb30a9).
// Keep this regression under the process deadline; do not warm the allocator or
// disable stack tracing to hide the failure.
const NestedCancellation = struct {
    fn fast(io: Io, observed: *Io.Queue(u8)) !void {
        try observed.putOne(io, 1);
    }
    fn slow(io: Io, held: *Io.Queue(u8)) !void {
        _ = try held.getOne(io);
    }
    fn run(io: Io, observed: *Io.Queue(u8), held: *Io.Queue(u8)) !void {
        const Completion = union(enum) { fast: anyerror!void, slow: anyerror!void };
        var storage: [2]Completion = undefined;
        var tasks = Io.Select(Completion).init(io, &storage);
        defer tasks.cancelDiscard();
        try tasks.concurrent(.fast, fast, .{ io, observed });
        try tasks.concurrent(.slow, slow, .{ io, held });
        for (0..2) |_| switch (try tasks.await()) {
            inline else => |result| try result,
        };
    }
};

test "cold nested task cancellation joins independently of socket I/O" {
    // TODO(dev/IDEAS.md): remove after updating Zig with upstream 0aab22eb30a9.
    // SafeAllocator stack capture can consume cancellation on macOS.
    if (@import("builtin").os.tag == .macos and
        @as(std.heap.SafeAllocator.Options, .{}).stack_trace_frames != 0)
        return error.SkipZigTest;

    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var observed_storage: [1]u8 = undefined;
    var held_storage: [1]u8 = undefined;
    var observed: Io.Queue(u8) = .init(&observed_storage);
    var held: Io.Queue(u8) = .init(&held_storage);
    defer observed.close(io);
    defer held.close(io);
    var task = try io.concurrent(NestedCancellation.run, .{ io, &observed, &held });
    defer _ = task.cancel(io) catch {};
    _ = try observed.getOne(io);
    try std.testing.expectError(error.Canceled, task.cancel(io));
}

fn connectedPeerPid(io: Io) !void {
    const dir = try @import("test_tmp.zig").makeSocketDir(allocator, io, "mcp-peer-pid");
    defer {
        Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const path = try std.fs.path.join(allocator, &.{ dir, "peer.sock" });
    defer allocator.free(path);
    var child = try std.process.spawn(io, .{
        .argv = &.{ @import("test_options").fixture, "unix-peer" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer child.kill(io);
    const expected_pid = child.id.?;
    try child.stdin.?.writeStreamingAll(io, path);
    child.stdin.?.close(io);
    child.stdin = null;
    var ready: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try child.stdout.?.readStreaming(io, &.{&ready}));
    try std.testing.expectEqual(@as(u8, '1'), ready[0]);
    child.stdout.?.close(io);
    child.stdout = null;

    const address = try Io.net.UnixAddress.init(path);
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake });
    const stream = try connection.connect(io, address, deadline);
    defer stream.close(io);
    try std.testing.expectEqual(expected_pid, try connection.peerPid(stream.socket.handle));
    try std.testing.expectError(error.PeerIdentityUnavailable, connection.peerPid(-1));

    // The query borrows the connected socket and injects no application bytes.
    var output_buffer: [16]u8 = undefined;
    var writer = stream.writer(io, &output_buffer);
    try writer.interface.writeAll("peer");
    try writer.interface.flush();
    try stream.shutdown(io, .send);
    var input_buffer: [16]u8 = undefined;
    var reader = stream.reader(io, &input_buffer);
    const echoed = try reader.interface.allocRemaining(allocator, .limited(16));
    defer allocator.free(echoed);
    try std.testing.expectEqualStrings("peer", echoed);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
}

test "Unix peer PID identifies a separate process without altering its byte stream" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    try boundedScenario(threaded.io(), connectedPeerPid, .{threaded.io()});
}

fn peerEofWithHeldInput(io: Io) !void {
    const dir = try @import("test_tmp.zig").makeSocketDir(allocator, io, "mcp-held-input");
    defer {
        Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const path = try std.fs.path.join(allocator, &.{ dir, "peer.sock" });
    defer allocator.free(path);
    const outpath = try std.fs.path.join(allocator, &.{ dir, "output" });
    defer allocator.free(outpath);
    const output = try Io.Dir.createFileAbsolute(io, outpath, .{ .exclusive = true, .read = true });
    defer output.close(io);
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const input: Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer input.close(io);
    const held: Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    defer held.close(io);
    try held.writeStreamingAll(io, "?");

    const address = try Io.net.UnixAddress.init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const stream = try connection.connect(io, address, Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake }));
    defer stream.close(io);
    var relay_task = try io.concurrent(connection.relay, .{ io, stream, input, output });
    defer _ = relay_task.cancel(io) catch {};
    const peer = try server.accept(io);
    var peer_open = true;
    defer if (peer_open) peer.close(io);
    var byte: [1]u8 = undefined;
    var vectors: [1][]u8 = .{&byte};
    try std.testing.expectEqual(@as(usize, 1), try peer.read(io, &vectors));
    try std.testing.expectEqual(@as(u8, '?'), byte[0]);
    var buffer: [16]u8 = undefined;
    var writer = peer.writer(io, &buffer);
    try writer.interface.writeAll("DONE");
    try writer.interface.flush();
    peer.close(io);
    peer_open = false;
    // The writer stays open: response EOF, not input EOF, must settle the relay.
    try relay_task.await(io);
    var actual: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try output.readPositional(io, &.{&actual}, 0));
    try std.testing.expectEqualStrings("DONE", &actual);
    // Cancellation joins without closing the borrowed input or leaving a read
    // behind that could consume the next owner's bytes.
    try held.writeStreamingAll(io, "!");
    try std.testing.expectEqual(@as(usize, 1), try input.readStreaming(io, &.{&byte}));
    try std.testing.expectEqual(@as(u8, '!'), byte[0]);
}

test "peer EOF joins relay with borrowed input held open and streams before request EOF" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    try boundedScenario(threaded.io(), peerEofWithHeldInput, .{threaded.io()});
}

fn saturatedConnect(io: Io) !void {
    const dir = try @import("test_tmp.zig").makeSocketDir(allocator, io, "mcp-backlog");
    defer {
        Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const path = try std.fs.path.join(allocator, &.{ dir, "peer.sock" });
    defer allocator.free(path);
    const address = try Io.net.UnixAddress.init(path);
    var server = try address.listen(io, .{ .kernel_backlog = 1 });
    defer server.deinit(io);
    const before = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    var clients: [64]Io.net.Stream = undefined;
    var count: usize = 0;
    defer for (clients[0..count]) |client| client.close(io);
    var saturation: ?anyerror = null;
    while (count < clients.len) {
        const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(200), .clock = .awake });
        clients[count] = connection.connect(io, address, deadline) catch |err| {
            saturation = err;
            break;
        };
        count += 1;
    }
    try std.testing.expect(count > 0);
    const failure = saturation orelse return error.BacklogNotSaturated;
    std.debug.print("\nUnix backlog observation: queued={d}, saturated={s} ({s})\n", .{ count, @errorName(failure), @tagName(@import("builtin").os.tag) });
    if (@import("builtin").os.tag == .linux) {
        try std.testing.expect(failure == error.Timeout or failure == error.WouldBlock);
    } else {
        try std.testing.expect(failure == error.Timeout or failure == error.WouldBlock or failure == error.ConnectionRefused);
    }
    const after = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectEqual(.unix_domain_socket, after.kind);
    // Drain only successful attempts; a canceled connect must not leave an
    // extra queued stream or an unjoined task borrowing the address.
    for (0..count) |_| {
        const peer = try server.accept(io);
        peer.close(io);
    }
    const retry = try connection.connect(io, address, Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake }));
    defer retry.close(io);
    const peer = try server.accept(io);
    defer peer.close(io);
    var buffer: [8]u8 = undefined;
    var writer = retry.writer(io, &buffer);
    try writer.interface.writeAll("!");
    try writer.interface.flush();
    try retry.shutdown(io, .send);
    var byte: [1]u8 = undefined;
    var vectors: [1][]u8 = .{&byte};
    try std.testing.expectEqual(@as(usize, 1), try peer.read(io, &vectors));
    try std.testing.expectEqual(@as(u8, '!'), byte[0]);
    try std.testing.expectEqual(@as(usize, 0), try peer.read(io, &vectors));
}

test "saturated Unix backlog settles bounded connect and preserves listener for retry" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    try boundedScenario(threaded.io(), saturatedConnect, .{threaded.io()});
}

fn lateConnectBeforeTimer(io: Io) !void {
    const dir = try @import("test_tmp.zig").makeSocketDir(allocator, io, "mcp-late-connect");
    defer {
        Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const path = try std.fs.path.join(allocator, &.{ dir, "peer.sock" });
    defer allocator.free(path);
    const address = try Io.net.UnixAddress.init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const Clock = struct {
        var original: Io = undefined;
        var expired: std.atomic.Value(bool) = .init(false);
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .{ .nanoseconds = if (expired.load(.seq_cst)) 2 else 0 };
        }
        fn connect(userdata: ?*anyopaque, addr: *const Io.net.UnixAddress) Io.net.UnixAddress.ConnectError!Io.net.Socket.Handle {
            const handle = try original.vtable.netConnectUnix(userdata, addr);
            expired.store(true, .seq_cst);
            return handle;
        }
        fn sleep(_: ?*anyopaque, _: Io.Timeout) Io.Cancelable!void {
            // Hold the timer completion back even though the observed clock
            // has expired: the connect result itself must enforce the deadline.
            try original.sleep(.fromSeconds(30), .awake);
        }
    };
    Clock.original = io;
    Clock.expired = .init(false);
    var vtable = io.vtable.*;
    vtable.now = Clock.now;
    vtable.netConnectUnix = Clock.connect;
    vtable.sleep = Clock.sleep;
    const observed_io: Io = .{ .userdata = io.userdata, .vtable = &vtable };
    try std.testing.expectError(error.Timeout, connection.connect(observed_io, address, .{ .raw = .{ .nanoseconds = 1 }, .clock = .awake }));
    const peer = try server.accept(io);
    defer peer.close(io);
    var byte: [1]u8 = undefined;
    var vectors: [1][]u8 = .{&byte};
    try std.testing.expectEqual(@as(usize, 0), try peer.read(io, &vectors));
}

test "Unix connect closes a late successful stream even when timer completion is delayed" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    try boundedScenario(threaded.io(), lateConnectBeforeTimer, .{threaded.io()});
}
