//! Protocol-blind service CLI contracts, driven entirely by Zig fixtures.
const std = @import("std");
const config = @import("config.zig");
const options = @import("test_options");

test "service send CLI preserves streaming, EOF, diagnostics, interruption, and status" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const root = try @import("test_tmp.zig").make(allocator, io, "service-cli");
    defer {
        std.Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    try env.put("M8_CALL_ID", "service-cli-test");
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    const large_input = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(large_input);
    @memset(large_input, 'i');
    const large_stdout = try allocator.alloc(u8, 128 * 1024);
    defer allocator.free(large_stdout);
    @memset(large_stdout, 'o');
    const large_stderr = try allocator.alloc(u8, 128 * 1024);
    defer allocator.free(large_stderr);
    @memset(large_stderr, 'e');
    const duplex_stdout = try std.mem.concat(allocator, u8, &.{ large_stdout, "\n65536\n" });
    defer allocator.free(duplex_stdout);
    const Case = struct { args: []const []const u8, out: []const u8, err: []const u8 = "", status: u8 = 0 };
    const cases = [_]Case{
        .{ .args = &.{ "", "--", options.fixture, "empty" }, .out = "stdout-after-eof", .err = "stderr-after-eof" },
        .{ .args = &.{ "--", options.fixture, "empty" }, .out = "stdout-after-eof", .err = "stderr-after-eof" },
        .{ .args = &.{ "--", "--", options.fixture, "echo" }, .out = "--" },
        .{ .args = &.{ "verbatim\ncafé", "--", options.fixture, "echo" }, .out = "verbatim\ncafé" },
        .{ .args = &.{ "", "--", options.fixture, "failure" }, .out = "", .err = "diagnostic", .status = 23 },
        .{ .args = &.{ "", "--", options.fixture, "terminate" }, .out = "", .status = 143 },
        .{ .args = &.{ "literal", "--", options.fixture, "interrupt-parent" }, .out = "", .status = 130 },
        .{ .args = &.{ "", "--", options.fixture, "interrupt-after-eof" }, .out = "", .status = 130 },
        .{ .args = &.{ large_input, "--", options.fixture, "duplex" }, .out = duplex_stdout, .err = large_stderr },
        .{ .args = &.{ "input", "--", options.fixture, "stdout-first" }, .out = "", .err = large_stderr },
        .{ .args = &.{ "input", "--", options.fixture, "stderr-first" }, .out = large_stdout },
        .{ .args = &.{ large_input, "--", options.fixture, "reject-diagnostics" }, .out = "stdout-after-refusal", .err = large_stderr, .status = 23 },
    };
    for (cases) |case| {
        const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ options.launcher, "service", "send" }, case.args });
        defer allocator.free(argv);
        const result = try std.process.run(allocator, io, .{
            .argv = argv,
            .environ_map = &env,
            .stdout_limit = .limited(256 * 1024),
            .stderr_limit = .limited(256 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case.status }, result.term);
        try std.testing.expectEqualStrings(case.out, result.stdout);
        try std.testing.expectEqualStrings(case.err, result.stderr);
    }
}

// Keep subprocess assertions here: lifecycle tests exercise the shipped CLI,
// not an in-process replacement for its startup and signal ownership.
const Cli = struct {
    fn waitStopped(io: std.Io, address: std.Io.net.UnixAddress) !void {
        for (0..250) |_| {
            if (address.connect(io)) |stream| {
                stream.close(io);
                try std.Io.sleep(io, .fromMilliseconds(2), .awake);
            } else |err| switch (err) {
                error.ConnectionRefused => return,
                else => return err,
            }
        }
        return error.ServiceDidNotStop;
    }

    fn expect(env: *const std.process.Environ.Map, args: []const []const u8, status: u8, out: []const u8, err: []const u8) !void {
        const allocator = std.testing.allocator;
        const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ options.launcher, "service" }, args });
        defer allocator.free(argv);
        const result = try std.process.run(allocator, std.testing.io, .{
            .argv = argv,
            .environ_map = env,
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = status }, result.term);
        try std.testing.expectEqualStrings(out, result.stdout);
        try std.testing.expectEqualStrings(err, result.stderr);
    }
};

test "service CLI startup failure and connector signal lifetimes" {
    const io = std.testing.io;
    const Event = union(enum) { result: anyerror!void, deadline: std.Io.Cancelable!void };
    var storage: [2]Event = undefined;
    var tasks = std.Io.Select(Event).init(io, &storage);
    defer tasks.cancelDiscard();
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake });
    try tasks.concurrent(.result, serviceFailureLifetimes, .{io});
    try tasks.concurrent(.deadline, std.Io.Clock.Timestamp.wait, .{ deadline, io });
    switch (try tasks.await()) {
        .result => |result| try result,
        .deadline => return error.TestTimedOut,
    }
}

fn serviceFailureLifetimes(io: std.Io) !void {
    const allocator = std.testing.allocator;
    // An early child exit is a launch failure, not a socket-readiness timeout.
    var early_tmp = std.testing.tmpDir(.{});
    defer early_tmp.cleanup();
    var early_path: [std.fs.max_path_bytes]u8 = undefined;
    const early_len = try early_tmp.dir.realPath(io, &early_path);
    const early_root = early_path[0..early_len];
    var early_env = try serviceTestEnv(allocator, early_root, null);
    defer early_env.deinit();
    try Cli.expect(&early_env, &.{ "connect", "early", "0", "--", options.fixture, "exit-200" }, 1, "", "m8 service: launch failed or service exited before its socket was ready\n");

    const SignalCase = struct { signal: std.posix.SIG, status: std.process.Child.Term };
    const cases = [_]SignalCase{
        .{ .signal = .INT, .status = .{ .exited = 130 } },
        .{ .signal = .TERM, .status = .{ .exited = 143 } },
        .{ .signal = .KILL, .status = .{ .signal = .KILL } },
    };
    for (cases) |case| try servicePendingSignal(io, allocator, case.signal, case.status);
}

fn serviceTestEnv(allocator: std.mem.Allocator, root: []const u8, marker: ?[]const u8) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(allocator);
    errdefer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    try env.put("M8_MOB_DIR", root);
    try env.put("M8_CALL_ID", "service-failure-test");
    if (marker) |path| try env.put("M8_TEST_LAUNCH_MARKER", path);
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    return env;
}

fn servicePendingSignal(io: std.Io, allocator: std.mem.Allocator, signal: std.posix.SIG, expected: std.process.Child.Term) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buffer);
    const root = path_buffer[0..path_len];
    const marker = try std.fs.path.join(allocator, &.{ root, "pending.pid" });
    defer allocator.free(marker);
    var env = try serviceTestEnv(allocator, root, marker);
    defer env.deinit();

    const argv: []const []const u8 = &.{ options.launcher, "service", "connect", "pending", "0", "--", options.fixture, "service-pending" };
    var connector = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer connector.kill(io);
    defer if (connector.stdin) |file| file.close(io);
    defer if (connector.stdout) |file| file.close(io);
    defer if (connector.stderr) |file| file.close(io);
    connector.stdin.?.close(io);
    connector.stdin = null;

    var pending_pid: ?i32 = null;
    for (0..250) |_| {
        if (tmp.dir.readFileAlloc(io, "pending.pid", allocator, .limited(32))) |contents| {
            defer allocator.free(contents);
            if (std.mem.endsWith(u8, contents, "\n")) {
                pending_pid = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, contents, "\n"), 10);
                break;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    const pid = pending_pid orelse return error.PendingServiceDidNotStart;
    try std.testing.expect(pid > 0);
    // The connector/control pipe owns cleanup. This PID is observation only,
    // including on failures, because it may already have been reaped.
    try std.posix.kill(connector.id orelse return error.ConnectorMissingPid, signal);
    var out_buffer: [64]u8 = undefined;
    var out_reader = connector.stdout.?.readerStreaming(io, &out_buffer);
    const out = try out_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(out);
    var err_buffer: [128]u8 = undefined;
    var err_reader = connector.stderr.?.readerStreaming(io, &err_buffer);
    const diagnostics = try err_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(diagnostics);
    try std.testing.expectEqualStrings("", out);
    try std.testing.expectEqualStrings("", diagnostics);
    try std.testing.expectEqual(expected, try connector.wait(io));

    for (0..250) |_| {
        std.posix.kill(pid, @fromBackingInt(0)) catch |err| switch (err) {
            error.ProcessNotFound => {
                return;
            },
            else => return err,
        };
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.PendingServiceDidNotExit;
}

test "service CLI concurrent startup, detached reuse, peer stop, and stale recovery" {
    const io = std.testing.io;
    const Event = union(enum) { result: anyerror!void, deadline: std.Io.Cancelable!void };
    var storage: [2]Event = undefined;
    var tasks = std.Io.Select(Event).init(io, &storage);
    defer tasks.cancelDiscard();
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake });
    try tasks.concurrent(.result, serviceLifecycle, .{io});
    try tasks.concurrent(.deadline, std.Io.Clock.Timestamp.wait, .{ deadline, io });
    switch (try tasks.await()) {
        .result => |result| try result,
        .deadline => return error.TestTimedOut,
    }
}

fn serviceLifecycle(io: std.Io) !void {
    const allocator = std.testing.allocator;
    // The native Unix socket limit includes the absolute test directory.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buffer);
    const root = path_buffer[0..path_len];
    const marker = try std.fs.path.join(allocator, &.{ root, "launch" });
    defer allocator.free(marker);
    const endpoint = try std.fs.path.join(allocator, &.{ root, ".services", "echo", "0" });
    defer allocator.free(endpoint);
    var env = try serviceTestEnv(allocator, root, marker);
    defer env.deinit();
    // Stop through the product path even when an assertion fails. The marker
    // is launch observability only; it is never supplied to the stop command.
    defer Cli.expect(&env, &.{"stop"}, 0, "", "") catch {};
    const argv: []const []const u8 = &.{ options.launcher, "service", "connect", "echo", "0", "--", options.fixture, "service-peer" };
    var first = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer first.kill(io);
    defer if (first.stdin) |file| file.close(io);
    defer if (first.stdout) |file| file.close(io);
    defer if (first.stderr) |file| file.close(io);
    var second = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer second.kill(io);
    defer if (second.stdin) |file| file.close(io);
    defer if (second.stdout) |file| file.close(io);
    defer if (second.stderr) |file| file.close(io);
    const requests = [_][]const u8{ "first\n\x00café", "second\r\n\xff" };
    for ([_]*std.process.Child{ &first, &second }, requests) |child, request| {
        try child.stdin.?.writeStreamingAll(io, request);
        child.stdin.?.close(io);
        child.stdin = null;
    }
    for ([_]*std.process.Child{ &first, &second }, requests) |child, request| {
        var buffer: [128]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(io, &buffer);
        const output = try reader.interface.allocRemaining(allocator, .limited(4096));
        defer allocator.free(output);
        try std.testing.expectEqualStrings(request, output);
        var err_buffer: [128]u8 = undefined;
        var err_reader = child.stderr.?.readerStreaming(io, &err_buffer);
        const diagnostics = try err_reader.interface.allocRemaining(allocator, .limited(4096));
        defer allocator.free(diagnostics);
        try std.testing.expectEqualStrings("", diagnostics);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    }
    const launched = try tmp.dir.readFileAlloc(io, "launch", allocator, .limited(32));
    defer allocator.free(launched);
    const pid = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, launched, "\n"), 10);
    try std.testing.expect(pid > 0);
    try Cli.expect(&env, &.{ "list", "--active" }, 0, "echo 0\n", "");
    // No launch command: this must reuse the service after both launchers exit.
    try Cli.expect(&env, &.{ "connect", "echo", "0" }, 0, "", "");
    const unchanged = try tmp.dir.readFileAlloc(io, "launch", allocator, .limited(32));
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings(launched, unchanged);

    // Signals belong to the connector process, not the service. Keep its input
    // pipe open after a binary round-trip so EOF cannot explain its exit.
    const SignalCase = struct { signal: std.posix.SIG, status: u8 };
    for ([_]SignalCase{
        .{ .signal = .INT, .status = 130 },
        .{ .signal = .TERM, .status = 143 },
    }) |case| {
        var connector = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer connector.kill(io);
        defer if (connector.stdin) |file| file.close(io);
        defer if (connector.stdout) |file| file.close(io);
        defer if (connector.stderr) |file| file.close(io);
        const payload = "typed\x00\xffecho";
        try connector.stdin.?.writeStreamingAll(io, payload);
        var echo_buffer: [32]u8 = undefined;
        var echo_reader = connector.stdout.?.readerStreaming(io, &echo_buffer);
        var echo: [payload.len]u8 = undefined;
        try echo_reader.interface.readSliceAll(&echo);
        try std.testing.expectEqualSlices(u8, payload, &echo);
        try std.posix.kill(connector.id orelse return error.ConnectorMissingPid, case.signal);
        const remaining_out = try echo_reader.interface.allocRemaining(allocator, .limited(4096));
        defer allocator.free(remaining_out);
        var err_buffer: [128]u8 = undefined;
        var err_reader = connector.stderr.?.readerStreaming(io, &err_buffer);
        const diagnostics = try err_reader.interface.allocRemaining(allocator, .limited(4096));
        defer allocator.free(diagnostics);
        try std.testing.expectEqualStrings("", remaining_out);
        try std.testing.expectEqualStrings("", diagnostics);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case.status }, try connector.wait(io));
        try Cli.expect(&env, &.{ "connect", "echo", "0" }, 0, "", "");
    }

    const address = try std.Io.net.UnixAddress.init(endpoint);
    // A real connector remains in a socket read with stdin open. Stop must
    // still find the service and make this connector observe socket EOF.
    var held = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer held.kill(io);
    defer if (held.stdin) |file| file.close(io);
    defer if (held.stdout) |file| file.close(io);
    defer if (held.stderr) |file| file.close(io);
    const held_payload = "held\x00\xff";
    try held.stdin.?.writeStreamingAll(io, held_payload);
    var held_out_buffer: [32]u8 = undefined;
    var held_reader = held.stdout.?.readerStreaming(io, &held_out_buffer);
    var held_echo: [held_payload.len]u8 = undefined;
    try held_reader.interface.readSliceAll(&held_echo);
    try std.testing.expectEqualSlices(u8, held_payload, &held_echo);
    try Cli.expect(&env, &.{ "stop", "echo", "0" }, 0, "", "");
    try std.testing.expectError(error.EndOfStream, held_reader.interface.takeByte());
    const held_remaining = try held_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(held_remaining);
    var held_err_buffer: [128]u8 = undefined;
    var held_err_reader = held.stderr.?.readerStreaming(io, &held_err_buffer);
    const held_diagnostics = try held_err_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(held_diagnostics);
    try std.testing.expectEqualStrings("", held_remaining);
    try std.testing.expectEqualStrings("", held_diagnostics);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try held.wait(io));
    // Stop sends a signal, not a synchronous wait. Observe refusal before
    // restarting, without making a scheduling sleep the success condition.
    try Cli.waitStopped(io, address);
    try Cli.expect(&env, &.{ "list", "--active" }, 0, "", "");
    try Cli.expect(&env, &.{ "stop", "echo", "0" }, 1, "", "m8 service stop: no matching live service\n");
    try std.testing.expectEqual(std.Io.File.Kind.unix_domain_socket, (try tmp.dir.statFile(io, ".services/echo/0", .{ .follow_symlinks = false })).kind);
    try tmp.dir.deleteFile(io, "launch");
    try Cli.expect(&env, argv[2..], 0, "", "");
    try Cli.expect(&env, &.{ "list", "--active" }, 0, "echo 0\n", "");
    try Cli.expect(&env, &.{ "stop", "echo", "0" }, 0, "", "");
    try Cli.waitStopped(io, address);
    try Cli.expect(&env, &.{ "list", "--active" }, 0, "", "");
}
