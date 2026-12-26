//! Protocol-blind service CLI contracts, driven entirely by Zig fixtures.
const std = @import("std");
const config = @import("../../../config.zig");
const options = @import("test_options");

test "service send CLI preserves streaming, EOF, diagnostics, interruption, and status" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const root = try @import("../../../testing/test_tmp.zig").make(allocator, io, "service-cli");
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

    fn run(env: *const std.process.Environ.Map, args: []const []const u8, timeout_seconds: i64) !std.process.RunResult {
        return runIn(env, args, timeout_seconds, .inherit);
    }

    fn runIn(env: *const std.process.Environ.Map, args: []const []const u8, timeout_seconds: i64, cwd: std.process.Child.Cwd) !std.process.RunResult {
        const allocator = std.testing.allocator;
        const launcher = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, options.launcher, allocator);
        defer allocator.free(launcher);
        const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ launcher, "service" }, args });
        defer allocator.free(argv);
        return try std.process.run(allocator, std.testing.io, .{
            .argv = argv,
            .cwd = cwd,
            .environ_map = env,
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_seconds), .clock = .awake } },
        });
    }

    fn expect(env: *const std.process.Environ.Map, args: []const []const u8, status: u8, out: []const u8, err: []const u8) !void {
        const allocator = std.testing.allocator;
        const result = try run(env, args, 5);
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (!std.meta.eql(std.process.Child.Term{ .exited = status }, result.term)) {
            std.debug.print("service CLI failure args={f} term={any} stdout={s} stderr={s}\n", .{ std.json.fmt(args, .{}), result.term, result.stdout, result.stderr });
        }
        try std.testing.expectEqual(std.process.Child.Term{ .exited = status }, result.term);
        try std.testing.expectEqualStrings(out, result.stdout);
        try std.testing.expectEqualStrings(err, result.stderr);
    }

    fn expectFailureContaining(env: *const std.process.Environ.Map, args: []const []const u8, text: []const u8) !void {
        const allocator = std.testing.allocator;
        const result = try run(env, args, 3);
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expect(result.term != .exited or result.term.exited != 0);
        try std.testing.expectEqualStrings("", result.stdout);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, text) != null);
    }
};

fn writePipeInput(io: std.Io, file: std.Io.File, bytes: []const u8) !void {
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

fn readPipeOutput(io: std.Io, allocator: std.mem.Allocator, file: std.Io.File) ![]u8 {
    defer file.close(io);
    var buffer: [16384]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return try reader.interface.allocRemaining(allocator, .limited(3 * 1024 * 1024));
}

fn writeTestFile(io: std.Io, path: []const u8, contents: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
}

fn initServiceEnv(allocator: std.mem.Allocator, root: []const u8) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(allocator);
    errdefer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    try env.put("M8_MOB_DIR", root);
    try env.put("M8_CALL_ID", "service-cli-regression");
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    return env;
}

const OwnedGroupProbe = struct {
    io: std.Io,
    connector: std.process.Child,
    marker: ?[]const u8 = null,
    leader: ?std.process.Child.Id = null,
    witness: ?std.process.Child.Id = null,
    survivor: ?std.process.Child.Id = null,

    fn cleanup(self: *OwnedGroupProbe) void {
        if (self.connector.id != null) self.connector.kill(self.io);
        if (self.leader) |leader| std.posix.kill(-@as(std.posix.pid_t, @intCast(leader)), .KILL) catch {};
        if (self.survivor) |survivor| std.posix.kill(survivor, .KILL) catch {};
        var witness_reaped_survivor = false;
        if (self.marker) |marker| {
            const reaped_path = std.fmt.allocPrint(std.testing.allocator, "{s}.reaped", .{marker}) catch null;
            if (reaped_path) |path| {
                for (0..400) |_| {
                    if (std.Io.Dir.cwd().statFile(self.io, path, .{})) |_| {
                        witness_reaped_survivor = true;
                        break;
                    } else |_| {
                        std.Io.sleep(self.io, .fromMilliseconds(5), .awake) catch {};
                    }
                }
                std.testing.allocator.free(path);
            }
        }
        // This PID belongs to a service descendant, not this test. The marker
        // proves the witness waited for its survivor; after that it returns
        // immediately, and probing/kill(0) cannot distinguish an orphan zombie
        // from a live process (nor safely reap it). Only force-stop it when
        // teardown has not observed its successful wait.
        if (!witness_reaped_survivor) if (self.witness) |witness| {
            std.posix.kill(witness, .KILL) catch {};
        };
        if (self.connector.stdin) |file| file.close(self.io);
        if (self.connector.stdout) |file| file.close(self.io);
        if (self.connector.stderr) |file| file.close(self.io);
    }
};

fn waitForProcessMarker(io: std.Io, allocator: std.mem.Allocator, marker: []const u8) !std.process.Child.Id {
    for (0..400) |_| {
        if (std.Io.Dir.cwd().readFileAlloc(io, marker, allocator, .limited(32))) |contents| {
            defer allocator.free(contents);
            if (!std.mem.endsWith(u8, contents, "\n")) {
                try std.Io.sleep(io, .fromMilliseconds(5), .awake);
                continue;
            }
            return std.fmt.parseInt(std.process.Child.Id, std.mem.trimEnd(u8, contents, "\r\n"), 10);
        } else |err| switch (err) {
            error.FileNotFound => try std.Io.sleep(io, .fromMilliseconds(5), .awake),
            else => return err,
        }
    }
    return error.TestProcessMarkerTimedOut;
}

fn expectGroupWitnessComplete(io: std.Io, allocator: std.mem.Allocator, marker: []const u8, witness: std.process.Child.Id, survivor: std.process.Child.Id) !void {
    const reaped_path = try std.fmt.allocPrint(allocator, "{s}.reaped", .{marker});
    defer allocator.free(reaped_path);
    const reaped_by = try waitForProcessMarker(io, allocator, reaped_path);
    try std.testing.expectEqual(witness, reaped_by);
    // The service fixture's witness is not our child (the service runs in a
    // separate session), so its PID cannot be waitpid'd here. The reaped marker
    // is written only after it successfully waits for the survivor. Do not use
    // kill(witness, 0): an exited orphan can remain a zombie under PID 1.
    var survivor_gone = false;
    for (0..400) |_| {
        std.posix.kill(survivor, @fromBackingInt(0)) catch |err| switch (err) {
            error.ProcessNotFound => {
                survivor_gone = true;
                break;
            },
            else => return err,
        };
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expect(survivor_gone);
}

fn captureChild(io: std.Io, allocator: std.mem.Allocator, child: *std.process.Child) !struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
} {
    var stdout_buffer: [128]u8 = undefined;
    var stdout_reader = child.stdout.?.readerStreaming(io, &stdout_buffer);
    const stdout = try stdout_reader.interface.allocRemaining(allocator, .limited(4096));
    errdefer allocator.free(stdout);
    child.stdout.?.close(io);
    child.stdout = null;
    var stderr_buffer: [128]u8 = undefined;
    var stderr_reader = child.stderr.?.readerStreaming(io, &stderr_buffer);
    const stderr = try stderr_reader.interface.allocRemaining(allocator, .limited(4096));
    errdefer allocator.free(stderr);
    child.stderr.?.close(io);
    child.stderr = null;
    return .{ .term = try child.wait(io), .stdout = stdout, .stderr = stderr };
}

fn finishGroupWitness(io: std.Io, allocator: std.mem.Allocator, probe: *const OwnedGroupProbe) !void {
    try expectGroupWitnessComplete(io, allocator, probe.marker.?, probe.witness.?, probe.survivor.?);
}

fn startServiceGroupProbe(io: std.Io, env: *const std.process.Environ.Map, name: []const u8) !OwnedGroupProbe {
    const argv: []const []const u8 = &.{ options.launcher, "service", "connect", name, "0", "--", options.fixture, "service-group-survivor" };
    var probe = OwnedGroupProbe{
        .io = io,
        .connector = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        }),
    };
    errdefer probe.cleanup();
    const marker = env.get("M8_TEST_LAUNCH_MARKER") orelse return error.MissingLaunchMarker;
    probe.marker = marker;
    probe.leader = try waitForProcessMarker(io, std.testing.allocator, marker);
    const witness_path = try std.fmt.allocPrint(std.testing.allocator, "{s}.witness", .{marker});
    defer std.testing.allocator.free(witness_path);
    const survivor_path = try std.fmt.allocPrint(std.testing.allocator, "{s}.survivor", .{marker});
    defer std.testing.allocator.free(survivor_path);
    probe.witness = try waitForProcessMarker(io, std.testing.allocator, witness_path);
    probe.survivor = try waitForProcessMarker(io, std.testing.allocator, survivor_path);
    return probe;
}

test "service CLI connection drains large response while sending binary input" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const received_marker = try std.fs.path.join(allocator, &.{ root, "received-record" });
    defer allocator.free(received_marker);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();
    try env.put("M8_TEST_RECEIVED_BYTES_MARKER", received_marker);

    const request = try allocator.alloc(u8, 2 * 1024 * 1024);
    defer allocator.free(request);
    for (request, 0..) |*byte, i| byte.* = @truncate(i *% 37);
    const argv: []const []const u8 = &.{ options.launcher, "service", "connect", "duplex", "0", "--", options.fixture, "service-backpressure" };
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    const child_stdin = child.stdin.?;
    child.stdin = null;
    const child_stdout = child.stdout.?;
    child.stdout = null;

    const Event = union(enum) { sent: anyerror!void, output: anyerror![]u8 };
    var storage: [2]Event = undefined;
    var tasks = std.Io.Select(Event).init(io, &storage);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.sent, writePipeInput, .{ io, child_stdin, request });
    try tasks.concurrent(.output, readPipeOutput, .{ io, allocator, child_stdout });
    var received: ?[]u8 = null;
    for (0..2) |_| switch (try tasks.await()) {
        .sent => |result| try result,
        .output => |result| received = try result,
    };
    tasks.cancelDiscard();
    const output = received orelse return error.MissingConnectionOutput;
    defer allocator.free(output);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));

    const trailer = "response-after-write-eof";
    const response_len = 2 * 1024 * 1024;
    try std.testing.expectEqual(response_len + trailer.len, output.len);
    try std.testing.expect(std.mem.allEqual(u8, output[0..response_len], 'R'));
    try std.testing.expectEqualStrings(trailer, output[response_len..]);

    const observed = try std.Io.Dir.cwd().readFileAlloc(io, received_marker, allocator, .limited(3 * 1024 * 1024));
    defer allocator.free(observed);
    try std.testing.expectEqualSlices(u8, request, observed);
}

test "service send relays through a nested service connect command" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const launch_marker = try std.fs.path.join(allocator, &.{ root, "launch" });
    defer allocator.free(launch_marker);
    const endpoint_path = try std.fs.path.join(allocator, &.{ root, ".services", "echo", "one" });
    defer allocator.free(endpoint_path);

    var env = try initServiceEnv(allocator, root);
    defer env.deinit();
    var stopped = false;
    defer if (!stopped) Cli.expect(&env, &.{ "stop", "echo", "one" }, 0, "", "") catch {};
    try env.put("M8_TEST_LAUNCH_MARKER", launch_marker);

    // Start the reusable echo peer, then exercise the exact nested command
    // composition that used to be covered only by tests/mcp_services.sh.
    try Cli.expect(&env, &.{ "connect", "echo", "one", "--", options.fixture, "service-peer" }, 0, "", "");
    const endpoint = try std.Io.Dir.cwd().statFile(io, endpoint_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.unix_domain_socket, endpoint.kind);
    const service_dir = std.fs.path.dirname(endpoint_path) orelse return error.MissingServiceDirectory;
    try std.testing.expectEqual(@as(u32, 0o700), (try std.Io.Dir.cwd().statFile(io, service_dir, .{})).permissions.toMode() & 0o777);

    const request = "send-live\n";
    var sender = try std.process.spawn(io, .{
        .argv = &.{ options.launcher, "service", "send", "--", options.launcher, "service", "connect", "echo", "one" },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer sender.kill(io);
    const sender_stdin = sender.stdin.?;
    sender.stdin = null;
    try writePipeInput(io, sender_stdin, request);
    const result = try captureChild(io, allocator, &sender);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expectEqualStrings(request, result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);

    try Cli.expect(&env, &.{ "stop", "echo", "one" }, 0, "", "");
    try Cli.waitStopped(io, try std.Io.net.UnixAddress.init(endpoint_path));
    stopped = true;
}

test "service CLI config precedence preserves configured environment and empty argv" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const project = try std.fs.path.join(allocator, &.{ root, ".m8st8" });
    defer allocator.free(project);
    const project_core = try std.fs.path.join(allocator, &.{ project, "core" });
    defer allocator.free(project_core);
    const user_root = try std.fs.path.join(allocator, &.{ root, "user-root" });
    defer allocator.free(user_root);
    const marker = try std.fs.path.join(allocator, &.{ root, "launch-record" });
    defer allocator.free(marker);
    const endpoint = try std.fs.path.join(allocator, &.{ root, ".services", "fixture", "0" });
    defer allocator.free(endpoint);

    const project_config = try std.fmt.allocPrint(allocator,
        "{{\"command\":[\"/bin/sh\",\"-c\",\"printf '%s\\\\n' \\\"$LAYER_VALUE\\\" \\\"$M8_SERVICE_SOCKET\\\" \\\"$#\\\" \\\"$1\\\" > \\\"$M8_MARKER\\\"; printf child-stdout; printf child-stderr >&2; exit 9\",\"fixture\",\"\"],\"environment\":{{\"LAYER_VALUE\":\"project\",\"M8_MARKER\":\"{s}\"}}}}",
        .{marker},
    );
    defer allocator.free(project_config);
    const project_services_dir = try std.fs.path.join(allocator, &.{ project_core, "services" });
    defer allocator.free(project_services_dir);
    try std.Io.Dir.cwd().createDirPath(io, project_services_dir);
    const project_fixture = try std.fs.path.join(allocator, &.{ project_services_dir, "fixture.json" });
    defer allocator.free(project_fixture);
    try writeTestFile(io, project_fixture, project_config);
    const user_services_dir = try std.fs.path.join(allocator, &.{ user_root, "core", "services" });
    defer allocator.free(user_services_dir);
    try std.Io.Dir.cwd().createDirPath(io, user_services_dir);
    const user_farther = try std.fs.path.join(allocator, &.{ user_services_dir, "farther.json" });
    defer allocator.free(user_farther);
    try writeTestFile(io, user_farther, "{\"command\":[\"/bin/false\"]}");
    const user_fixture = try std.fs.path.join(allocator, &.{ user_services_dir, "fixture.json" });
    defer allocator.free(user_fixture);
    try writeTestFile(io, user_fixture, "{\"command\":[\"/bin/false\"]}");

    var env = try initServiceEnv(allocator, root);
    defer env.deinit();
    const dirs = try std.mem.join(allocator, ":", &.{ project, user_root });
    defer allocator.free(dirs);
    const data_root = try std.fs.path.join(allocator, &.{ root, "data" });
    defer allocator.free(data_root);
    try env.put(config.dirs_var, dirs);
    try env.put(config.user_root_var, user_root);
    try env.put(config.data_root_var, data_root);

    try Cli.expect(&env, &.{"list"}, 0, "farther\nfixture\n", "");
    const configured_failure = try Cli.run(&env, &.{ "connect", "fixture", "0" }, 3);
    defer allocator.free(configured_failure.stdout);
    defer allocator.free(configured_failure.stderr);
    try std.testing.expect(configured_failure.term != .exited or configured_failure.term.exited != 0);
    try std.testing.expectEqualStrings("", configured_failure.stdout);
    try std.testing.expect(std.mem.indexOf(u8, configured_failure.stderr, "service") != null);
    try std.testing.expect(std.mem.indexOf(u8, configured_failure.stderr, "child-stdout") == null);
    try std.testing.expect(std.mem.indexOf(u8, configured_failure.stderr, "child-stderr") == null);
    const observed = try std.Io.Dir.cwd().readFileAlloc(io, marker, allocator, .limited(4096));
    defer allocator.free(observed);
    const expected = try std.fmt.allocPrint(allocator, "project\n{s}\n1\n\n", .{endpoint});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, observed);

    const override = "printf '%s\\n' \"$LAYER_VALUE\" \"$M8_SERVICE_SOCKET\" \"$#\" > \"$M8_MARKER\"; exit 9";
    try Cli.expectFailureContaining(&env, &.{ "connect", "fixture", "1", "--", "/bin/sh", "-c", override }, "service");
    const override_observed = try std.Io.Dir.cwd().readFileAlloc(io, marker, allocator, .limited(4096));
    defer allocator.free(override_observed);
    const override_endpoint = try std.fs.path.join(allocator, &.{ root, ".services", "fixture", "1" });
    defer allocator.free(override_endpoint);
    const override_expected = try std.fmt.allocPrint(allocator, "project\n{s}\n0\n", .{override_endpoint});
    defer allocator.free(override_expected);
    try std.testing.expectEqualStrings(override_expected, override_observed);
}

test "service connect cold starts a named mob from a shell without M8 variables" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try @import("../../../testing/test_tmp.zig").makeSocketDir(allocator, io, "svc-tmp");
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const project = try std.fs.path.join(allocator, &.{ root, config.dir_name });
    const mob = try std.fs.path.join(allocator, &.{ project, "mobs", "crew" });
    const launcher = try std.fs.path.join(allocator, &.{ mob, "launch.sh" });
    const marker = try std.fs.path.join(allocator, &.{ root, "launch-record" });
    const peer_marker = try std.fs.path.join(allocator, &.{ root, "peer-record" });
    try writeTestFile(io, launcher,
        \\set -eu
        \\test -d "$TMPDIR"
        \\printf '%s' "$TMPDIR" > "$2"
        \\M8_TEST_LAUNCH_MARKER="$3" exec "$1" service-peer
    );
    const service_config = try std.fs.path.join(allocator, &.{ project, "core", "services", "fixture.json" });
    const fixture = try std.Io.Dir.cwd().realPathFileAlloc(io, options.fixture, allocator);
    const command = [_][]const u8{ "/bin/sh", "-c", "exec /bin/sh \"$M8_MOB_ST8_DIR/mobs/crew/launch.sh\" \"$@\"", "fixture", fixture, marker, peer_marker };
    try writeTestFile(io, service_config, try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{ .command = command }, .{})}));

    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    try config.registerPath(allocator, io, &env, project);
    const cwd: std.process.Child.Cwd = .{ .path = root };
    const endpoint = try std.fs.path.join(allocator, &.{ mob, ".services", "fixture", "0" });
    defer {
        if (Cli.runIn(&env, &.{ "stop", "--mob", "crew", "fixture", "0" }, 3, cwd)) |stopped| {
            std.testing.allocator.free(stopped.stdout);
            std.testing.allocator.free(stopped.stderr);
            if (stopped.term.success()) Cli.waitStopped(io, std.Io.net.UnixAddress.init(endpoint) catch unreachable) catch {};
        } else |_| {}
    }
    for ([_][]const u8{ "fixture", "../fixture" }, [_][]const u8{ "MissingMobDirectory", "InvalidComponent" }) |name, diagnostic| {
        const rejected = try Cli.runIn(&env, &.{ "connect", name, "0" }, 3, cwd);
        defer std.testing.allocator.free(rejected.stdout);
        defer std.testing.allocator.free(rejected.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, rejected.term);
        try std.testing.expect(std.mem.indexOf(u8, rejected.stderr, diagnostic) != null);
    }
    const connected = try Cli.runIn(&env, &.{ "connect", "--mob", "crew", "fixture", "0" }, 5, cwd);
    defer std.testing.allocator.free(connected.stdout);
    defer std.testing.allocator.free(connected.stderr);
    try std.testing.expectEqualStrings("", connected.stderr);
    try std.testing.expect(connected.term.success());

    const listed = try Cli.runIn(&env, &.{ "list", "--active" }, 3, cwd);
    defer std.testing.allocator.free(listed.stdout);
    defer std.testing.allocator.free(listed.stderr);
    try std.testing.expect(listed.term.success());
    try std.testing.expectEqualStrings("crew fixture 0\n", listed.stdout);

    const m8 = try std.Io.Dir.cwd().realPathFileAlloc(io, options.launcher, allocator);
    const reused = try Cli.runIn(&env, &.{ "send", "hello", "--", m8, "service", "connect", "fixture", "0" }, 3, cwd);
    defer std.testing.allocator.free(reused.stdout);
    defer std.testing.allocator.free(reused.stderr);
    try std.testing.expectEqualStrings("", reused.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, reused.term);
    try std.testing.expectEqualStrings("hello", reused.stdout);

    const scratch = try std.fs.path.join(allocator, &.{ mob, config.tmp_dir_name });
    const expected = try std.Io.Dir.cwd().realPathFileAlloc(io, scratch, allocator);
    const observed = try std.Io.Dir.cwd().readFileAlloc(io, marker, allocator, .limited(4096));
    try std.testing.expectEqualStrings(expected, observed);
}

test "service CLI rejects symlink service roots without touching targets" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();

    const outside = try std.fs.path.join(allocator, &.{ root, "outside" });
    defer allocator.free(outside);
    try std.Io.Dir.cwd().createDirPath(io, outside);
    var outside_dir = try std.Io.Dir.cwd().openDir(io, outside, .{ .iterate = true });
    defer outside_dir.close(io);
    try outside_dir.setPermissions(io, .fromMode(0o755));
    const sentinel = try std.fs.path.join(allocator, &.{ outside, "sentinel" });
    defer allocator.free(sentinel);
    try writeTestFile(io, sentinel, "untouched");
    const services = try std.fs.path.join(allocator, &.{ root, ".services" });
    defer allocator.free(services);
    try std.Io.Dir.cwd().symLink(io, outside, services, .{ .is_directory = true });
    try Cli.expectFailureContaining(&env, &.{ "connect", "fixture", "0" }, "service");
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try std.Io.Dir.cwd().statFile(io, services, .{ .follow_symlinks = false })).kind);
    const retained = try std.Io.Dir.cwd().readFileAlloc(io, sentinel, allocator, .limited(32));
    defer allocator.free(retained);
    try std.testing.expectEqualStrings("untouched", retained);
    try std.testing.expectEqual(@as(u32, 0o755), (try std.Io.Dir.cwd().statFile(io, outside, .{})).permissions.toMode() & 0o777);
    const escaped_locks = try std.fs.path.join(allocator, &.{ outside, ".locks" });
    defer allocator.free(escaped_locks);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, escaped_locks, .{}));

    const second_root = try std.fs.path.join(allocator, &.{ root, "second" });
    defer allocator.free(second_root);
    try std.Io.Dir.cwd().createDirPath(io, second_root);
    var second_env = try initServiceEnv(allocator, second_root);
    defer second_env.deinit();
    const service_parent = try std.fs.path.join(allocator, &.{ second_root, ".services" });
    defer allocator.free(service_parent);
    try std.Io.Dir.cwd().createDirPath(io, service_parent);
    const service_link = try std.fs.path.join(allocator, &.{ service_parent, "fixture" });
    defer allocator.free(service_link);
    try std.Io.Dir.cwd().symLink(io, outside, service_link, .{ .is_directory = true });
    try Cli.expectFailureContaining(&second_env, &.{ "connect", "fixture", "0" }, "service");
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try std.Io.Dir.cwd().statFile(io, service_link, .{ .follow_symlinks = false })).kind);
    const retained_again = try std.Io.Dir.cwd().readFileAlloc(io, sentinel, allocator, .limited(32));
    defer allocator.free(retained_again);
    try std.testing.expectEqualStrings("untouched", retained_again);
    try std.testing.expectEqual(@as(u32, 0o755), (try std.Io.Dir.cwd().statFile(io, outside, .{})).permissions.toMode() & 0o777);
    const target_locks = try std.fs.path.join(allocator, &.{ outside, ".locks" });
    defer allocator.free(target_locks);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, target_locks, .{}));
}

test "service CLI rejects endpoint symlinks without connecting to their targets" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();

    const target_path = try std.fs.path.join(allocator, &.{ root, "victim.sock" });
    defer allocator.free(target_path);
    const target = try std.Io.net.UnixAddress.init(target_path);
    var listener = target.listen(io, .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.AddressFamilyUnsupported, error.AddressUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer listener.deinit(io);

    const endpoint_parent = try std.fs.path.join(allocator, &.{ root, ".services", "fixture" });
    defer allocator.free(endpoint_parent);
    try std.Io.Dir.cwd().createDirPath(io, endpoint_parent);
    const endpoint = try std.fs.path.join(allocator, &.{ endpoint_parent, "0" });
    defer allocator.free(endpoint);
    try std.Io.Dir.cwd().symLink(io, target_path, endpoint, .{});

    // Following the link would connect and wait on the live listener. The
    // bounded CLI run must instead reject the filesystem entry immediately.
    try Cli.expectFailureContaining(&env, &.{ "connect", "fixture", "0" }, "service");
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try std.Io.Dir.cwd().statFile(io, endpoint, .{ .follow_symlinks = false })).kind);
}

test "service CLI reports overlong socket endpoints" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const repeated = try allocator.alloc(u8, 140);
    defer allocator.free(repeated);
    @memset(repeated, 'x');
    const long_mob = try std.mem.concat(allocator, u8, &.{ root, "/", repeated });
    defer allocator.free(long_mob);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();
    try env.put("M8_MOB_DIR", long_mob);
    try Cli.expectFailureContaining(&env, &.{ "connect", "fixture", "0" }, "socket");
}

test "service CLI rejects invalid components without filesystem changes" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();

    try Cli.expectFailureContaining(&env, &.{ "connect", "../escape", "0" }, "service");
    for ([_][]const u8{ "", ".", "a/b", "a\\\\b", "-starting" }) |component| {
        try Cli.expectFailureContaining(&env, &.{ "connect", component, "0" }, "service");
    }
    try Cli.expectFailureContaining(&env, &.{ "connect", "fixture", "a/b" }, "service");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, "escape", .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, ".services", .{}));
}

test "service CLI coexists named instances and isolates live service stops" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const override_marker = try std.fs.path.join(allocator, &.{ root, "override-ran" });
    defer allocator.free(override_marker);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();
    defer Cli.expect(&env, &.{"stop"}, 0, "", "") catch {};

    const Service = struct { name: []const u8, instance: []const u8 };
    const services = [_]Service{
        .{ .name = "echo", .instance = "0" },
        .{ .name = "echo", .instance = "0.starting" },
        .{ .name = "other", .instance = "0" },
    };
    for (services, 0..) |service, index| {
        const marker = try std.fmt.allocPrint(allocator, "{s}/launch-{d}", .{ root, index });
        defer allocator.free(marker);
        try env.put("M8_TEST_LAUNCH_MARKER", marker);
        try Cli.expect(&env, &.{ "connect", service.name, service.instance, "--", options.fixture, "service-peer" }, 0, "", "");
        const endpoint = try std.fs.path.join(allocator, &.{ root, ".services", service.name, service.instance });
        defer allocator.free(endpoint);
        try std.testing.expectEqual(std.Io.File.Kind.unix_domain_socket, (try std.Io.Dir.cwd().statFile(io, endpoint, .{ .follow_symlinks = false })).kind);
    }

    const override = try std.fmt.allocPrint(allocator, "printf ran > '{s}'", .{override_marker});
    defer allocator.free(override);
    try Cli.expect(&env, &.{ "connect", "echo", "0", "--", "/bin/sh", "-c", override }, 0, "", "");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, override_marker, .{}));

    try Cli.expect(&env, &.{ "stop", "echo", "0" }, 0, "", "");
    try Cli.expect(&env, &.{ "connect", "echo", "0.starting" }, 0, "", "");
    try Cli.expect(&env, &.{ "connect", "other", "0" }, 0, "", "");
    try Cli.expect(&env, &.{ "stop", "other", "0" }, 0, "", "");
    try Cli.expect(&env, &.{ "connect", "echo", "0.starting" }, 0, "", "");
    try Cli.expect(&env, &.{ "stop", "echo", "0.starting" }, 0, "", "");
}

test "service CLI resolves mob-selected stop without stopping current-mob service" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const user_root = try std.fs.path.join(allocator, &.{ root, "user-root" });
    defer allocator.free(user_root);
    const data_root = try std.fs.path.join(allocator, &.{ root, "data" });
    defer allocator.free(data_root);
    const target_mob = try std.fs.path.join(allocator, &.{ root, "mobs", "d" });
    defer allocator.free(target_mob);
    const target_chats = try std.fs.path.join(allocator, &.{ target_mob, ".chats" });
    defer allocator.free(target_chats);
    try std.Io.Dir.cwd().createDirPath(io, target_chats);
    const target_marker = try std.fs.path.join(allocator, &.{ root, "target-launch" });
    defer allocator.free(target_marker);
    const current_marker = try std.fs.path.join(allocator, &.{ root, "current-launch" });
    defer allocator.free(current_marker);

    const config_json = try std.fmt.allocPrint(allocator,
        "{{\"command\":[\"{s}\",\"service-peer\"],\"environment\":{{\"M8_TEST_LAUNCH_MARKER\":\"{s}\"}}}}",
        .{ options.fixture, target_marker },
    );
    defer allocator.free(config_json);
    const config_dir = try std.fs.path.join(allocator, &.{ root, "core", "services" });
    defer allocator.free(config_dir);
    try std.Io.Dir.cwd().createDirPath(io, config_dir);
    const config_path = try std.fs.path.join(allocator, &.{ config_dir, "f.json" });
    defer allocator.free(config_path);
    try writeTestFile(io, config_path, config_json);

    var env = try initServiceEnv(allocator, root);
    defer env.deinit();
    defer Cli.expect(&env, &.{"stop"}, 0, "", "") catch {};
    try env.put(config.dirs_var, root);
    try env.put(config.user_root_var, user_root);
    try env.put(config.data_root_var, data_root);
    try env.put("M8_MOB_DIR", target_mob);
    try Cli.expect(&env, &.{ "connect", "f", "0" }, 0, "", "");
    const target_endpoint = try std.fs.path.join(allocator, &.{ target_mob, ".services", "f", "0" });
    defer allocator.free(target_endpoint);

    try env.put("M8_MOB_DIR", root);
    try env.put("M8_TEST_LAUNCH_MARKER", current_marker);
    try Cli.expect(&env, &.{ "connect", "current", "0", "--", options.fixture, "service-peer" }, 0, "", "");
    const current_endpoint = try std.fs.path.join(allocator, &.{ root, ".services", "current", "0" });
    defer allocator.free(current_endpoint);

    try Cli.expect(&env, &.{ "stop", "--mob", "d", "f", "0" }, 0, "", "");
    try Cli.waitStopped(io, try std.Io.net.UnixAddress.init(target_endpoint));
    try Cli.expect(&env, &.{ "connect", "current", "0" }, 0, "", "");
    try Cli.expect(&env, &.{ "stop", "current", "0" }, 0, "", "");
    try Cli.waitStopped(io, try std.Io.net.UnixAddress.init(current_endpoint));
}

test "service CLI concurrent failed launches share safe startup locks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();

    var children: [8]?std.process.Child = @splat(null);
    defer for (&children) |*slot| {
        if (slot.*) |*child| {
            child.kill(io);
            if (child.stdin) |file| file.close(io);
            if (child.stdout) |file| file.close(io);
            if (child.stderr) |file| file.close(io);
        }
    };

    for (&children) |*slot| {
        slot.* = try std.process.spawn(io, .{
            .argv = &.{ options.launcher, "service", "connect", "lock-race", "0", "--", "/bin/false" },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
    }

    for (&children) |*slot| {
        if (slot.*) |*child| {
            var stdout_buffer: [128]u8 = undefined;
            var stdout_reader = child.stdout.?.readerStreaming(io, &stdout_buffer);
            const stdout = try stdout_reader.interface.allocRemaining(allocator, .limited(4096));
            defer allocator.free(stdout);
            var stderr_buffer: [256]u8 = undefined;
            var stderr_reader = child.stderr.?.readerStreaming(io, &stderr_buffer);
            const stderr = try stderr_reader.interface.allocRemaining(allocator, .limited(4096));
            defer allocator.free(stderr);
            child.stdout.?.close(io);
            child.stdout = null;
            child.stderr.?.close(io);
            child.stderr = null;
            const term = try child.wait(io);
            slot.* = null;
            try std.testing.expect(term != .exited or term.exited != 0);
            try std.testing.expectEqualStrings("", stdout);
            try std.testing.expect(std.mem.indexOf(u8, stderr, "launch failed or service exited") != null);
            try std.testing.expect(std.mem.indexOf(u8, stderr, "ServiceLockFailed") == null);
        } else return error.MissingConcurrentLauncher;
    }
}

test "service CLI retries successfully after a failed startup" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const marker = try std.fs.path.join(allocator, &.{ root, "launch-marker" });
    defer allocator.free(marker);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();
    defer Cli.expect(&env, &.{"stop"}, 0, "", "") catch {};

    try Cli.expectFailureContaining(&env, &.{ "connect", "retry", "0", "--", "/bin/false" }, "service");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, marker, .{}));
    try env.put("M8_TEST_LAUNCH_MARKER", marker);

    const argv: []const []const u8 = &.{ options.launcher, "service", "connect", "retry", "0", "--", options.fixture, "service-peer" };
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
    try connector.stdin.?.writeStreamingAll(io, "retry-after-failure");
    connector.stdin.?.close(io);
    connector.stdin = null;

    var stdout_buffer: [128]u8 = undefined;
    var stdout_reader = connector.stdout.?.readerStreaming(io, &stdout_buffer);
    const stdout = try stdout_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(stdout);
    var stderr_buffer: [128]u8 = undefined;
    var stderr_reader = connector.stderr.?.readerStreaming(io, &stderr_buffer);
    const stderr = try stderr_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(stderr);
    try std.testing.expectEqualStrings("retry-after-failure", stdout);
    try std.testing.expectEqualStrings("", stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try connector.wait(io));
    const launch_record = try std.Io.Dir.cwd().readFileAlloc(io, marker, allocator, .limited(64));
    defer allocator.free(launch_record);
    try std.testing.expect(launch_record.len > 1);
    const endpoint = try std.Io.net.UnixAddress.init(try std.fs.path.join(allocator, &.{ root, ".services", "retry", "0" }));
    defer allocator.free(endpoint.path);
    try Cli.expect(&env, &.{ "stop", "retry", "0" }, 0, "", "");
    try Cli.waitStopped(io, endpoint);
}

test "service CLI reports early startup failure and handles SIGTERM during startup" {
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

    // SIGINT and SIGKILL are covered by the stubborn-descendant probes below.
    try servicePendingSignal(io, allocator, .TERM, .{ .exited = 143 });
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

test "service CLI startup interruption reaps a stubborn group descendant" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const marker = try std.fs.path.join(allocator, &.{ root, "service-pid" });
    defer allocator.free(marker);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();
    try env.put("M8_TEST_LAUNCH_MARKER", marker);

    var probe = try startServiceGroupProbe(io, &env, "interrupt-group");
    defer probe.cleanup();
    try std.posix.kill(probe.connector.id orelse return error.ConnectorMissingPid, .INT);
    const result = try captureChild(io, allocator, &probe.connector);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 130 }, result.term);
    try std.testing.expectEqualStrings("", result.stdout);
    try finishGroupWitness(io, allocator, &probe);
}

test "service CLI connector SIGKILL closes control and reaps group descendant" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const marker = try std.fs.path.join(allocator, &.{ root, "service-pid" });
    defer allocator.free(marker);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();
    try env.put("M8_TEST_LAUNCH_MARKER", marker);

    var probe = try startServiceGroupProbe(io, &env, "sigkill-group");
    defer probe.cleanup();
    try std.posix.kill(probe.connector.id orelse return error.ConnectorMissingPid, .KILL);
    const result = try captureChild(io, allocator, &probe.connector);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, result.term);
    try finishGroupWitness(io, allocator, &probe);
}

test "service send broken output pipe reaps a stubborn group descendant" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const marker = try std.fs.path.join(allocator, &.{ root, "send-pid" });
    defer allocator.free(marker);
    var env = try initServiceEnv(allocator, root);
    defer env.deinit();
    try env.put("M8_TEST_LAUNCH_MARKER", marker);

    var probe = OwnedGroupProbe{
        .io = io,
        .connector = try std.process.spawn(io, .{
            .argv = &.{ options.launcher, "service", "send", "--", options.fixture, "service-send-group-survivor" },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }),
    };
    defer probe.cleanup();
    probe.marker = marker;
    probe.leader = try waitForProcessMarker(io, allocator, marker);
    const witness_path = try std.fmt.allocPrint(allocator, "{s}.witness", .{marker});
    defer allocator.free(witness_path);
    const survivor_path = try std.fmt.allocPrint(allocator, "{s}.survivor", .{marker});
    defer allocator.free(survivor_path);
    probe.witness = try waitForProcessMarker(io, allocator, witness_path);
    probe.survivor = try waitForProcessMarker(io, allocator, survivor_path);

    probe.connector.stdout.?.close(io);
    probe.connector.stdout = null;
    try probe.connector.stdin.?.writeStreamingAll(io, "release");
    probe.connector.stdin.?.close(io);
    probe.connector.stdin = null;
    var error_buffer: [256]u8 = undefined;
    var error_reader = probe.connector.stderr.?.readerStreaming(io, &error_buffer);
    const diagnostics = try error_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(diagnostics);
    probe.connector.stderr.?.close(io);
    probe.connector.stderr = null;
    const term = try probe.connector.wait(io);
    try std.testing.expect(term != .exited or term.exited != 0);
    try finishGroupWitness(io, allocator, &probe);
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
    var connectors: [6]?std.process.Child = @splat(null);
    defer for (&connectors) |*slot| {
        if (slot.*) |*child| {
            child.kill(io);
            if (child.stdin) |file| file.close(io);
            if (child.stdout) |file| file.close(io);
            if (child.stderr) |file| file.close(io);
        }
    };
    for (&connectors) |*slot| {
        slot.* = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    }
    const requests = [_][]const u8{
        "first\n\x00café", "second\r\n\xff", "third", "fourth", "fifth", "sixth",
    };
    for (&connectors, requests) |*slot, request| {
        if (slot.*) |*child| {
            try child.stdin.?.writeStreamingAll(io, request);
            child.stdin.?.close(io);
            child.stdin = null;
        } else return error.MissingConcurrentConnector;
    }
    for (&connectors, requests) |*slot, request| {
        if (slot.*) |*child| {
            var buffer: [128]u8 = undefined;
            var reader = child.stdout.?.readerStreaming(io, &buffer);
            const output = try reader.interface.allocRemaining(allocator, .limited(4096));
            defer allocator.free(output);
            try std.testing.expectEqualStrings(request, output);
            child.stdout.?.close(io);
            child.stdout = null;
            var err_buffer: [128]u8 = undefined;
            var err_reader = child.stderr.?.readerStreaming(io, &err_buffer);
            const diagnostics = try err_reader.interface.allocRemaining(allocator, .limited(4096));
            defer allocator.free(diagnostics);
            try std.testing.expectEqualStrings("", diagnostics);
            child.stderr.?.close(io);
            child.stderr = null;
            try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
            slot.* = null;
        } else return error.MissingConcurrentConnector;
    }
    const launched = try tmp.dir.readFileAlloc(io, "launch", allocator, .limited(32));
    defer allocator.free(launched);
    const pid = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, launched, "\n"), 10);
    try std.testing.expect(pid > 0);
    try Cli.expect(&env, &.{ "list", "--active" }, 0, "tmp echo 0\n", "");
    // No launch command: this must reuse the service after all six connectors exit.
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
    try Cli.expect(&env, &.{ "list", "--active" }, 0, "tmp echo 0\n", "");
    try Cli.expect(&env, &.{ "stop", "echo", "0" }, 0, "", "");
    try Cli.waitStopped(io, address);
    try Cli.expect(&env, &.{ "list", "--active" }, 0, "", "");
}
