//! Real child-pipe checks using a Zig fixture and the proposed scoped exchange.
const std = @import("std");
const Io = std.Io;
const pipes = @import("command/service/exchange.zig");
const process = @import("command/service/process.zig");
const fixture = @import("test_options").fixture;
const allocator = std.testing.allocator;

fn spawn(io: Io, mode: []const u8) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{ fixture, mode },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
}

fn timer(io: Io) Io.Cancelable!void {
    try io.sleep(.fromSeconds(5), .awake);
}

// Test-only deadline. Successful queued results still own memory on cancellation.
fn collect(io: Io, child: *std.process.Child, options: pipes.Options) !pipes.Result {
    const Event = union(enum) { result: anyerror!pipes.Result, timeout: Io.Cancelable!void };
    var storage: [2]Event = undefined;
    var select = Io.Select(Event).init(io, &storage);
    defer while (select.cancel()) |event| switch (event) {
        .result => |result| if (result) |r| r.deinit(allocator) else |_| {},
        .timeout => {},
    };
    try select.concurrent(.result, pipes.exchange, .{ allocator, io, child, options });
    try select.concurrent(.timeout, timer, .{io});
    return switch (try select.await()) {
        .result => |result| result,
        .timeout => error.TestTimedOut,
    };
}

fn relayTimer(io: Io) Io.Cancelable!void {
    try io.sleep(.fromSeconds(5), .awake);
}

fn relayWithDeadline(io: Io, child: *std.process.Child, input: pipes.RelayInput, output: Io.File, diagnostics: Io.File) !bool {
    const Event = union(enum) { result: anyerror!bool, timeout: Io.Cancelable!void };
    var storage: [2]Event = undefined;
    var select = Io.Select(Event).init(io, &storage);
    defer select.cancelDiscard();
    try select.concurrent(.result, pipes.relay, .{ io, child, input, output, diagnostics });
    try select.concurrent(.timeout, relayTimer, .{io});
    return switch (try select.await()) {
        .result => |result| try result,
        .timeout => error.TestTimedOut,
    };
}

fn tempDir(io: Io, name: []const u8) ![]const u8 {
    return @import("test_tmp.zig").make(allocator, io, name);
}

fn tempPath(dir: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dir, name });
}

fn readTemp(io: Io, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(allocator, .unlimited);
}

fn payload() ![]u8 {
    const bytes = try allocator.alloc(u8, 256 * 1024);
    for (bytes, 0..) |*byte, i| byte.* = @truncate(i);
    return bytes;
}

fn expectFill(bytes: []const u8, byte: u8) !void {
    try std.testing.expectEqual(@as(usize, 128 * 1024), bytes.len);
    for (bytes) |b| try std.testing.expectEqual(byte, b);
}

test "scoped relay streams file input and preserves exact binary echoed output" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = try tempDir(io, "mcp-relay-binary");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const input_path = try tempPath(dir, "input.bin");
    defer allocator.free(input_path);
    const output_path = try tempPath(dir, "stdout.bin");
    defer allocator.free(output_path);
    const diagnostics_path = try tempPath(dir, "stderr.bin");
    defer allocator.free(diagnostics_path);
    const input = try payload();
    defer allocator.free(input);

    const input_file = try std.Io.Dir.createFileAbsolute(io, input_path, .{ .exclusive = true });
    try input_file.writeStreamingAll(io, input);
    input_file.close(io);
    const borrowed_input = try std.Io.Dir.openFileAbsolute(io, input_path, .{ .mode = .read_only });
    defer borrowed_input.close(io);
    const output_file = try std.Io.Dir.createFileAbsolute(io, output_path, .{ .exclusive = true });
    defer output_file.close(io);
    const diagnostics_file = try std.Io.Dir.createFileAbsolute(io, diagnostics_path, .{ .exclusive = true });
    defer diagnostics_file.close(io);

    var child = try spawn(io, "echo");
    defer child.kill(io);
    try std.testing.expect(!try relayWithDeadline(io, &child, .{ .file = borrowed_input }, output_file, diagnostics_file));
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try pipes.wait(io, &child));

    var source_probe: [1]u8 = undefined;
    const source_eof = borrowed_input.readStreaming(io, &.{&source_probe}) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => return err,
    };
    try std.testing.expectEqual(@as(usize, 0), source_eof);
    const source_again = try readTemp(io, input_path);
    defer allocator.free(source_again);
    try std.testing.expectEqualSlices(u8, input, source_again);

    const echoed = try readTemp(io, output_path);
    defer allocator.free(echoed);
    try std.testing.expectEqualSlices(u8, input, echoed);
    const diagnostics = try readTemp(io, diagnostics_path);
    defer allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
}

test "scoped relay closes empty input and captures EOF diagnostics" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = try tempDir(io, "mcp-relay-empty");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const output_path = try tempPath(dir, "stdout");
    defer allocator.free(output_path);
    const diagnostics_path = try tempPath(dir, "stderr");
    defer allocator.free(diagnostics_path);
    const output_file = try std.Io.Dir.createFileAbsolute(io, output_path, .{ .exclusive = true });
    defer output_file.close(io);
    const diagnostics_file = try std.Io.Dir.createFileAbsolute(io, diagnostics_path, .{ .exclusive = true });
    defer diagnostics_file.close(io);

    var child = try spawn(io, "empty");
    defer child.kill(io);
    try std.testing.expect(!try relayWithDeadline(io, &child, .{ .bytes = "" }, output_file, diagnostics_file));
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try pipes.wait(io, &child));
    const output = try readTemp(io, output_path);
    defer allocator.free(output);
    const diagnostics = try readTemp(io, diagnostics_path);
    defer allocator.free(diagnostics);
    try std.testing.expectEqualStrings("stdout-after-eof", output);
    try std.testing.expectEqualStrings("stderr-after-eof", diagnostics);
}

test "scoped relay reports rejected input after draining child outputs" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = try tempDir(io, "mcp-relay-rejected");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const output_path = try tempPath(dir, "stdout");
    defer allocator.free(output_path);
    const diagnostics_path = try tempPath(dir, "stderr");
    defer allocator.free(diagnostics_path);
    const output = try std.Io.Dir.createFileAbsolute(io, output_path, .{ .exclusive = true });
    defer output.close(io);
    const diagnostics = try std.Io.Dir.createFileAbsolute(io, diagnostics_path, .{ .exclusive = true });
    defer diagnostics.close(io);

    const input = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(input);
    @memset(input, 'x');
    for ([_][]const u8{ "reject", "reject-diagnostics" }, 0..) |mode, i| {
        var child = try spawn(io, mode);
        defer child.kill(io);
        try std.testing.expect(try relayWithDeadline(io, &child, .{ .bytes = input }, output, diagnostics));
        try std.testing.expectEqual(std.process.Child.Term{ .exited = if (i == 0) 0 else 23 }, try pipes.wait(io, &child));
        const stdout = try readTemp(io, output_path);
        defer allocator.free(stdout);
        const stderr = try readTemp(io, diagnostics_path);
        defer allocator.free(stderr);
        if (i == 0) {
            try std.testing.expectEqualStrings("", stdout);
            try std.testing.expectEqualStrings("", stderr);
        } else {
            try std.testing.expectEqualStrings("stdout-after-refusal", stdout);
            try expectFill(stderr, 'e');
        }
    }
}

test "scoped relay fails fast on BrokenPipe and leaves borrowed destinations open" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = try tempDir(io, "mcp-relay-broken-pipe");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const sink_path = try tempPath(dir, "diagnostics");
    defer allocator.free(sink_path);
    const sink = try std.Io.Dir.createFileAbsolute(io, sink_path, .{ .exclusive = true });
    defer sink.close(io);

    var reject = try spawn(io, "reject");
    defer reject.kill(io);
    const broken_writer = reject.stdin.?;
    reject.stdin = null;
    defer broken_writer.close(io);
    reject.stdout.?.close(io);
    reject.stdout = null;
    reject.stderr.?.close(io);
    reject.stderr = null;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try pipes.wait(io, &reject));

    var child = try spawn(io, "duplex");
    defer child.kill(io);
    const input = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(input);
    @memset(input, 'x');
    try std.testing.expectError(error.WriteFailed, relayWithDeadline(io, &child, .{ .bytes = input }, broken_writer, sink));
    try std.testing.expect(child.stdin == null and child.stdout == null and child.stderr == null);
    try std.testing.expectError(error.BrokenPipe, broken_writer.writeStreamingAll(io, "still-borrowed"));
    try sink.writeStreamingAll(io, "borrowed-open");
    child.kill(io);
    try std.testing.expect(child.id == null);
}

test "scoped child exchange progresses large input and both outputs independently" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var child = try spawn(io, "duplex");
    defer child.kill(io);
    const input = try payload();
    defer allocator.free(input);
    const result = try collect(io, &child, .{ .input = input });
    defer result.deinit(allocator);
    try expectFill(result.stdout[0 .. 128 * 1024], 'o');
    try std.testing.expectEqualStrings("\n262144\n", result.stdout[128 * 1024 ..]);
    try expectFill(result.stderr, 'e');
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try pipes.wait(io, &child));
    try std.testing.expect(child.id == null);
    try std.testing.expect(child.stdin == null and child.stdout == null and child.stderr == null);

    var echo = try spawn(io, "echo");
    defer echo.kill(io);
    const echoed = try collect(io, &echo, .{ .input = input });
    defer echoed.deinit(allocator);
    try std.testing.expectEqualSlices(u8, input, echoed.stdout);
    try std.testing.expectEqualStrings("", echoed.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try pipes.wait(io, &echo));
}

test "scoped child exchange closes empty input and retains post-EOF output" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var child = try spawn(io, "empty");
    defer child.kill(io);
    const result = try collect(io, &child, .{ .input = "" });
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("stdout-after-eof", result.stdout);
    try std.testing.expectEqualStrings("stderr-after-eof", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try pipes.wait(io, &child));
}

test "scoped child exchange does not truncate the other direction at an output EOF" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const input = try payload();
    defer allocator.free(input);
    for ([_][]const u8{ "stdout-first", "stderr-first" }, 0..) |mode, i| {
        var child = try spawn(io, mode);
        defer child.kill(io);
        const result = try collect(io, &child, .{ .input = input });
        defer result.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), if (i == 0) result.stdout.len else result.stderr.len);
        try expectFill(if (i == 0) result.stderr else result.stdout, if (i == 0) 'e' else 'o');
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try pipes.wait(io, &child));
    }
}

test "scoped child exchange retains diagnostics and leaves status/reaping to its owner" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var child = try spawn(io, "failure");
    defer child.kill(io);
    const result = try collect(io, &child, .{ .input = "" });
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("diagnostic", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 23 }, try pipes.wait(io, &child));
}

test "scoped child exchange reports refused input and settles all pipe tasks" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var child = try spawn(io, "reject");
    defer child.kill(io);
    const input = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(input);
    @memset(input, 'x');
    try std.testing.expectError(error.BrokenPipe, collect(io, &child, .{ .input = input }));
    try std.testing.expect(child.stdin == null and child.stdout == null and child.stderr == null);
}

test "scoped relay cancellation joins blocked pipes before returning" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = try tempDir(io, "mcp-relay-cancel");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const sink_path = try tempPath(dir, "sink");
    defer allocator.free(sink_path);
    const sink = try std.Io.Dir.createFileAbsolute(io, sink_path, .{ .exclusive = true });
    defer sink.close(io);
    var child = try spawn(io, "hold");
    defer child.kill(io);
    const input = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(input);
    @memset(input, 'x');
    var future = try io.concurrent(pipes.relay, .{ io, &child, pipes.RelayInput{ .bytes = input }, sink, sink });
    defer _ = future.cancel(io) catch {};
    try std.testing.expectError(error.Canceled, future.cancel(io));
    try std.testing.expect(child.stdin == null and child.stdout == null and child.stderr == null);
    child.kill(io);
    try std.testing.expect(child.id == null);
}

test "scoped relay cancellation joins a pending borrowed file read without closing it" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var source = try spawn(io, "hold");
    const borrowed_input = source.stdout.?;
    source.stdout = null;
    source.stdin.?.close(io);
    source.stdin = null;
    source.stderr.?.close(io);
    source.stderr = null;
    defer {
        source.kill(io);
        borrowed_input.close(io);
    }

    const dir = try tempDir(io, "mcp-relay-file-cancel");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const sink_path = try tempPath(dir, "sink");
    defer allocator.free(sink_path);
    const sink = try std.Io.Dir.createFileAbsolute(io, sink_path, .{ .exclusive = true });
    defer sink.close(io);

    var target = try spawn(io, "hold");
    defer target.kill(io);
    var future = try io.concurrent(pipes.relay, .{ io, &target, pipes.RelayInput{ .file = borrowed_input }, sink, sink });
    defer _ = future.cancel(io) catch {};
    try std.testing.expectError(error.Canceled, future.cancel(io));
    try std.testing.expect(target.stdin == null and target.stdout == null and target.stderr == null);

    // The source writer remains open until its process is killed; detach the
    // borrowed reader first, then reap the source to make that reader reach EOF.
    source.kill(io);
    try std.testing.expect(source.id == null);
    var probe: [1]u8 = undefined;
    const n = borrowed_input.readStreaming(io, &.{&probe}) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => return err,
    };
    try std.testing.expectEqual(@as(usize, 0), n);
}

test "scoped child exchange cancellation joins blocked pipes before releasing buffers" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var child = try spawn(io, "hold");
    defer child.kill(io);
    const input = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(input);
    @memset(input, 'x');
    var future = try io.concurrent(pipes.exchange, .{ allocator, io, &child, pipes.Options{ .input = input } });
    defer if (future.cancel(io)) |result| result.deinit(allocator) else |_| {};
    try std.testing.expectError(error.Canceled, future.cancel(io));
    try std.testing.expect(child.stdin == null and child.stdout == null and child.stderr == null);
    // Cancellation settles I/O; it is not permission to abandon the child.
    child.kill(io);
    try std.testing.expect(child.id == null);
}

test "output limits cancel blocked input rather than wedging the child exchange" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const input = try payload();
    defer allocator.free(input);
    const cases = [_]pipes.Options{
        .{ .input = input, .stdout_limit = 1 },
        .{ .input = input, .stderr_limit = 1 },
    };
    for (cases) |options| {
        var child = try spawn(io, "duplex");
        defer child.kill(io);
        try std.testing.expectError(error.OutputLimitExceeded, collect(io, &child, options));
        try std.testing.expect(child.stdin == null and child.stdout == null and child.stderr == null);
    }
}

test "result allocation failure frees already transferred output" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    for (0..2) |fail_index| {
        var child = try spawn(io, "empty");
        defer child.kill(io);
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, pipes.exchange(failing.allocator(), io, &child, .{ .input = "" }));
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expect(child.stdin == null and child.stdout == null and child.stderr == null);
    }
}

test "child wait cancellation joins the waiter without abandoning child ownership" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var child = try spawn(io, "hold");
    defer child.kill(io);
    child.stdin.?.close(io);
    child.stdout.?.close(io);
    child.stderr.?.close(io);
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    var waiting = try io.concurrent(pipes.wait, .{ io, &child });
    defer _ = waiting.cancel(io) catch {};
    try std.testing.expectError(error.Canceled, waiting.cancel(io));
    try std.testing.expect(child.id != null);
    child.kill(io);
    try std.testing.expect(child.id == null);
}

test "application-provided init.io supports independent task progress and cancellation" {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var child = try spawn(io, "runtime");
    defer child.kill(io);
    const result = try collect(io, &child, .{ .input = "" });
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("runtime-concurrency-ok", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try pipes.wait(io, &child));
}

test "group cleanup runs both grace periods after the leader is reaped" {
    const io = std.testing.io;
    var leader_child = try std.process.spawn(io, .{
        .argv = &.{ fixture, "group-survivor-owner" },
        .pgid = 0,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const leader = leader_child.id.?;
    var leader_reaped = false;
    var witness: ?std.process.Child = null;
    defer {
        process.stopGroup(io, leader, !leader_reaped);
        if (witness) |*owned| {
            if (owned.id != null) {
                _ = owned.wait(io) catch {
                    owned.kill(io);
                };
            }
            if (owned.stdout) |file| file.close(io);
        }
        if (leader_child.stdin) |file| file.close(io);
    }

    const witness_mode = try std.fmt.allocPrint(allocator, "{d}", .{leader});
    defer allocator.free(witness_mode);
    witness = try std.process.spawn(io, .{
        .argv = &.{ fixture, "group-survivor-witness", witness_mode },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var line_buffer: [64]u8 = undefined;
    var reader = witness.?.stdout.?.readerStreaming(io, &line_buffer);
    const line = try reader.interface.takeDelimiterInclusive('\n');
    const descendant = try std.fmt.parseInt(std.process.Child.Id, std.mem.trimEnd(u8, line, "\n"), 10);
    try std.testing.expect(descendant != leader);

    // Release and reap the group leader only after the separate, test-owned
    // witness has spawned a live group member. The witness stays outside the
    // group and owns/reaps that member after cleanup's final SIGKILL.
    try leader_child.stdin.?.writeStreamingAll(io, "\x01");
    leader_child.stdin.?.close(io);
    leader_child.stdin = null;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try leader_child.wait(io));
    leader_reaped = true;

    try std.posix.kill(descendant, @fromBackingInt(0));
    try std.posix.kill(-leader, @fromBackingInt(0));
    const started = Io.Clock.awake.now(io).nanoseconds;
    process.stopGroup(io, leader, false);
    const elapsed = Io.Clock.awake.now(io).nanoseconds - started;
    try std.testing.expect(elapsed >= 450 * std.time.ns_per_ms);

    // The independent witness reaps the killed descendant, so the vanished
    // group cannot be held alive by an orphan zombie under a minimal PID 1.
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try witness.?.wait(io));
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(-leader, @fromBackingInt(0)));
}
