//! Private test child. Built by the test graph, never installed or dispatched by m8.
const std = @import("std");
const Io = std.Io;
const size = 128 * 1024;

fn fill(io: Io, file: Io.File, byte: u8) !void {
    var buffer: [4096]u8 = @splat(byte);
    for (0..size / buffer.len) |_| try file.writeStreamingAll(io, &buffer);
}

fn consume(io: Io) !usize {
    var buffer: [16384]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const n = Io.File.stdin().readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => return total,
            else => return err,
        };
        if (n == 0) return total;
        total += n;
    }
}

fn catchTermination(_: std.posix.SIG) callconv(.c) void {}

fn pendingTask(io: Io, entered: *Io.Queue(u8), pending: *Io.Queue(u8)) !u8 {
    try entered.putOne(io, 1);
    return pending.getOne(io);
}

const NestedCancel = struct {
    fn fast(io: Io, observed: *Io.Queue(u8)) !void {
        try observed.putOne(io, 1);
    }
    fn slow(io: Io, held: *Io.Queue(u8)) !void {
        _ = try held.getOne(io);
    }
    fn owner(io: Io, observed: *Io.Queue(u8), held: *Io.Queue(u8)) !void {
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
    fn run(io: Io) !void {
        var observed_storage: [1]u8 = undefined;
        var held_storage: [1]u8 = undefined;
        var observed: Io.Queue(u8) = .init(&observed_storage);
        var held: Io.Queue(u8) = .init(&held_storage);
        defer observed.close(io);
        defer held.close(io);
        var task = try io.concurrent(owner, .{ io, &observed, &held });
        defer _ = task.cancel(io) catch {};
        _ = try observed.getOne(io);
        if (task.cancel(io)) |_| return error.UnexpectedCompletion else |err| {
            if (err != error.Canceled) return err;
        }
        try Io.File.stdout().writeStreamingAll(io, "nested-cancel-ok");
    }
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedFixtureMode;
    const io = init.io;
    const mode = args[1];
    if (std.mem.eql(u8, mode, "runtime-nested-cancel")) {
        try NestedCancel.run(io);
    } else if (std.mem.eql(u8, mode, "runtime")) {
        // Same application-provided Io entry point as m8, not a replacement
        // Threaded instance manufactured by a test to enable concurrency.
        var entered_storage: [1]u8 = undefined;
        var pending_storage: [1]u8 = undefined;
        var entered: Io.Queue(u8) = .init(&entered_storage);
        var pending: Io.Queue(u8) = .init(&pending_storage);
        var future = try io.concurrent(pendingTask, .{ io, &entered, &pending });
        defer _ = future.cancel(io) catch {};
        _ = try entered.getOne(io);
        if (future.cancel(io)) |_| return error.PendingTaskUnexpectedlyCompleted else |err| switch (err) {
            error.Canceled => {},
            else => return err,
        }
        try Io.File.stdout().writeStreamingAll(io, "runtime-concurrency-ok");
    } else if (std.mem.eql(u8, mode, "echo")) {
        var buffer: [16384]u8 = undefined;
        while (true) {
            const n = Io.File.stdin().readStreaming(io, &.{&buffer}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) break;
            try Io.File.stdout().writeStreamingAll(io, buffer[0..n]);
        }
    } else if (std.mem.eql(u8, mode, "duplex")) {
        // Exceeds both output pipe capacities before accepting a large input.
        try fill(io, .stdout(), 'o');
        try fill(io, .stderr(), 'e');
        const n = try consume(io);
        var buffer: [64]u8 = undefined;
        try Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&buffer, "\n{d}\n", .{n}));
    } else if (std.mem.eql(u8, mode, "empty")) {
        if (try consume(io) != 0) return error.UnexpectedInput;
        try Io.File.stdout().writeStreamingAll(io, "stdout-after-eof");
        try Io.File.stderr().writeStreamingAll(io, "stderr-after-eof");
    } else if (std.mem.eql(u8, mode, "stdout-first")) {
        Io.File.stdout().close(io);
        _ = try consume(io);
        try fill(io, .stderr(), 'e');
    } else if (std.mem.eql(u8, mode, "stderr-first")) {
        Io.File.stderr().close(io);
        _ = try consume(io);
        try fill(io, .stdout(), 'o');
    } else if (std.mem.eql(u8, mode, "rpc-duplex") or std.mem.eql(u8, mode, "rpc-error")) {
        if (std.mem.eql(u8, mode, "rpc-duplex")) {
            try fill(io, .stdout(), ' ');
            try fill(io, .stderr(), 'e');
        }
        var buffer: [4096]u8 = undefined;
        var reader = Io.File.stdin().readerStreaming(io, &buffer);
        const body = try reader.interface.allocRemaining(init.gpa, .limited(2 * 1024 * 1024));
        defer init.gpa.free(body);
        const request = try std.json.parseFromSlice(std.json.Value, init.gpa, body, .{});
        defer request.deinit();
        const id = request.value.object.get("id") orelse return error.MissingRequestId;
        const reply = if (std.mem.eql(u8, mode, "rpc-error"))
            try std.fmt.allocPrint(init.gpa, "{f}\n", .{std.json.fmt(.{
                .jsonrpc = "2.0",
                .id = id,
                .@"error" = .{ .code = @as(i64, -32000), .message = "quoted \"message\"", .data = .{ .retained = true } },
            }, .{})})
        else
            try std.fmt.allocPrint(init.gpa, "{f}\n", .{std.json.fmt(.{ .jsonrpc = "2.0", .id = id, .result = .{ .answer = 42 } }, .{})});
        defer init.gpa.free(reply);
        try Io.File.stdout().writeStreamingAll(io, reply);
    } else if (std.mem.eql(u8, mode, "exit-200")) {
        return 200;
    } else if (std.mem.eql(u8, mode, "terminate")) {
        try std.posix.raise(.TERM);
        return error.SignalDidNotTerminateFixture;
    } else if (std.mem.eql(u8, mode, "reject")) {
        Io.File.stdin().close(io);
    } else if (std.mem.eql(u8, mode, "reject-diagnostics")) {
        Io.File.stdin().close(io);
        try Io.File.stdout().writeStreamingAll(io, "stdout-after-refusal");
        try fill(io, .stderr(), 'e');
        return 23;
    } else if (std.mem.eql(u8, mode, "failure")) {
        _ = try consume(io);
        try Io.File.stderr().writeStreamingAll(io, "diagnostic");
        return 23;
    } else if (std.mem.eql(u8, mode, "group-owner")) {
        // Catch rather than ignore: exec resets caught handlers for the child,
        // so group INT terminates it while this owner stays to reap it.
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = catchTermination },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &action, null);
        std.posix.sigaction(.TERM, &action, null);
        var child = try std.process.spawn(io, .{
            .argv = &.{ args[0], "hold" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(io);
        var buffer: [64]u8 = undefined;
        try Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&buffer, "{d}\n", .{child.id.?}));
        _ = try child.wait(io);
    } else if (std.mem.eql(u8, mode, "hold") or std.mem.eql(u8, mode, "interrupt-parent") or std.mem.eql(u8, mode, "interrupt-after-eof")) {
        if (std.mem.eql(u8, mode, "interrupt-after-eof")) {
            _ = try consume(io);
            Io.File.stdout().close(io);
            Io.File.stderr().close(io);
        }
        if (!std.mem.eql(u8, mode, "hold")) try std.posix.kill(std.posix.getppid(), .INT);
        // The parent's handler is installed before spawn; sending the signal
        // needs no guessed delay. Keep the child owned until group cleanup.
        var storage: [1]u8 = undefined;
        var pending: Io.Queue(u8) = .init(&storage);
        _ = try pending.getOne(io);
    } else return error.UnknownFixtureMode;
    return 0;
}
