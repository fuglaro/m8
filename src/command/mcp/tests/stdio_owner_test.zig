//! Public CLI regression for the persistent stdio upstream session owner.
const std = @import("std");
const config = @import("../../../config.zig");
const options = @import("test_options");
const allocator = std.testing.allocator;
const Io = std.Io;

fn connect(io: Io, address: Io.net.UnixAddress) !Io.net.Stream {
    for (0..250) |_| {
        if (address.connect(io)) |stream| return stream else |err| switch (err) {
            error.ConnectionRefused, error.FileNotFound => try Io.sleep(io, .fromMilliseconds(4), .awake),
            else => return err,
        }
    }
    return error.ServiceDidNotStart;
}

fn send(io: Io, stream: Io.net.Stream, request: []const u8, half_close: bool) !void {
    var storage: [512]u8 = undefined;
    var writer = stream.writer(io, &storage);
    try writer.interface.writeAll(request);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();
    if (half_close) try stream.shutdown(io, .send);
}

fn readLine(io: Io, stream: Io.net.Stream, arena: std.mem.Allocator) ![]u8 {
    var storage: [1024]u8 = undefined;
    var reader = stream.reader(io, &storage);
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(arena);
    while (true) {
        const byte = try reader.interface.takeByte();
        if (byte == '\n') return line.toOwnedSlice(arena);
        try line.append(arena, byte);
    }
}

fn publishMarker(io: Io, path: []const u8) !void {
    const marker = try Io.Dir.createFileAbsolute(io, path, .{});
    defer marker.close(io);
    try marker.writeStreamingAll(io, "sent\n");
}

fn waitMarker(io: Io, path: []const u8) !void {
    for (0..250) |_| {
        if (Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16))) |seen| {
            const complete = std.mem.endsWith(u8, seen, "\n");
            allocator.free(seen);
            if (complete) return;
            try Io.sleep(io, .fromMilliseconds(4), .awake);
        } else |err| switch (err) {
            error.FileNotFound => try Io.sleep(io, .fromMilliseconds(4), .awake),
            else => return err,
        }
    }
    return error.MarkerNotObserved;
}

fn field(value: std.json.Value, key: []const u8) !std.json.Value {
    return value.object.get(key) orelse error.MissingField;
}

fn exchange(io: Io, stream: Io.net.Stream, request: []const u8, half_close: bool) !std.json.Parsed(std.json.Value) {
    try send(io, stream, request, half_close);
    const line = try readLine(io, stream, allocator);
    defer allocator.free(line);
    return std.json.parseFromSlice(std.json.Value, allocator, line, .{});
}

const CliOutput = struct { term: std.process.Child.Term, stdout: []u8, stderr: []u8 };

fn runCli(io: Io, env: *const std.process.Environ.Map, argv: []const []const u8, input: ?[]const u8) !CliOutput {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = if (input != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    if (input) |bytes| {
        try child.stdin.?.writeStreamingAll(io, bytes);
        child.stdin.?.close(io);
        child.stdin = null;
    }
    var storage: [16384]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &storage);
    const stdout = try reader.interface.allocRemaining(allocator, .limited(4 * 1024 * 1024));
    errdefer allocator.free(stdout);
    child.stdout.?.close(io);
    child.stdout = null;
    var err_storage: [4096]u8 = undefined;
    var err_reader = child.stderr.?.readerStreaming(io, &err_storage);
    const stderr = try err_reader.interface.allocRemaining(allocator, .limited(64 * 1024));
    child.stderr.?.close(io);
    child.stderr = null;
    return .{ .term = try child.wait(io), .stdout = stdout, .stderr = stderr };
}

fn serviceEnv(root: []const u8, marker: ?[]const u8, allocator_: std.mem.Allocator) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(allocator_);
    errdefer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    try env.put("M8_MOB_DIR", root);
    try env.put("M8_CALL_ID", "mcp-stdio-service-connect-test");
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    const uri = try std.fmt.allocPrint(allocator_, "file://{s}", .{root});
    defer allocator_.free(uri);
    try env.put("M8_TEST_MCP_EXPECT_MOB_URI", uri);
    const temp_uri = try std.fmt.allocPrint(allocator_, "{s}/{s}", .{ uri, config.tmp_dir_name });
    defer allocator_.free(temp_uri);
    try env.put("M8_TEST_MCP_EXPECT_TEMP_URI", temp_uri);
    if (marker) |path| try env.put("M8_TEST_MCP_INIT_CLIENTS_MARKER", path);
    return env;
}

fn serviceEndpoint(allocator_: std.mem.Allocator, root: []const u8, name: []const u8, instance: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator_, "{s}/.services/{s}/{s}", .{ root, name, instance });
}

fn waitServiceClient(io: Io, address: Io.net.UnixAddress) !Io.net.Stream {
    for (0..1000) |_| {
        if (address.connect(io)) |stream| return stream else |err| switch (err) {
            error.ConnectionRefused, error.FileNotFound => try Io.sleep(io, .fromMilliseconds(4), .awake),
            else => return err,
        }
    }
    return error.ServiceDidNotStart;
}

fn stopService(io: Io, env: *const std.process.Environ.Map, name: []const u8, instance: []const u8) void {
    const argv: []const []const u8 = &.{ options.launcher, "service", "stop", name, instance };
    const result = std.process.run(allocator, io, .{ .argv = argv, .environ_map = env, .stdout_limit = .limited(1024), .stderr_limit = .limited(1024), .timeout = .{ .duration = .{ .raw = .fromSeconds(4), .clock = .awake } } }) catch return;
    allocator.free(result.stdout);
    allocator.free(result.stderr);
}

fn checkReplyId(value: std.json.Value, expected: []const u8) !void {
    const id = value.object.get("id") orelse return error.MissingReplyId;
    if (id == .string) return std.testing.expectEqualStrings(expected, id.string);
    return error.WrongReplyIdType;
}

test "service connect owns MCP stdio startup while named clients share the production boundary" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const marker = try std.fmt.allocPrint(allocator, "{s}/init-clients-sent", .{root});
    defer allocator.free(marker);
    const fullclose_marker = try std.fmt.allocPrint(allocator, "{s}/fullclose-seen", .{root});
    defer allocator.free(fullclose_marker);
    const fullclose_cancel_marker = try std.fmt.allocPrint(allocator, "{s}/fullclose-cancel-seen", .{root});
    defer allocator.free(fullclose_cancel_marker);
    var env = try serviceEnv(root, marker, allocator);
    defer env.deinit();
    try env.put("M8_TEST_MCP_FULLCLOSE_MARKER", fullclose_marker);
    try env.put("M8_TEST_MCP_FULLCLOSE_CANCEL_MARKER", fullclose_cancel_marker);

    const endpoint = try serviceEndpoint(allocator, root, "remote", "0");
    defer allocator.free(endpoint);
    const argv: []const []const u8 = &.{ options.launcher, "service", "connect", "remote", "0", "--", options.launcher, "mcp", "stdio", "--", options.fixture, "mcp-upstream" };
    const request = "{\"jsonrpc\":\"2.0\",\"id\":\"connector\",\"method\":\"tools/call\",\"params\":{\"name\":\"first\"}}\n";
    var connector = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    defer connector.kill(io);
    defer stopService(io, &env, "remote", "0");
    try connector.stdin.?.writeStreamingAll(io, request);
    connector.stdin.?.close(io);
    connector.stdin = null;

    const address = try Io.net.UnixAddress.init(endpoint);
    var ping = try waitServiceClient(io, address);
    defer ping.close(io);
    try send(io, ping, "{\"jsonrpc\":\"2.0\",\"id\":\"barrier-ping\",\"method\":\"ping\"}", true);
    var roots = try waitServiceClient(io, address);
    defer roots.close(io);
    try send(io, roots, "{\"jsonrpc\":\"2.0\",\"id\":\"barrier-roots\",\"method\":\"roots/list\"}", true);
    try publishMarker(io, marker);

    const ping_line = try readLine(io, ping, allocator);
    defer allocator.free(ping_line);
    const ping_reply = try std.json.parseFromSlice(std.json.Value, allocator, ping_line, .{});
    defer ping_reply.deinit();
    try checkReplyId(ping_reply.value, "barrier-ping");
    try std.testing.expect((ping_reply.value.object.get("result") orelse return error.MissingPingResult) == .object);
    const roots_line = try readLine(io, roots, allocator);
    defer allocator.free(roots_line);
    const roots_reply = try std.json.parseFromSlice(std.json.Value, allocator, roots_line, .{});
    defer roots_reply.deinit();
    try checkReplyId(roots_reply.value, "barrier-roots");
    const roots_items = (roots_reply.value.object.get("result") orelse return error.MissingRootsResult).object.get("roots") orelse return error.MissingRoots;
    try std.testing.expectEqual(@as(usize, 2), roots_items.array.items.len);
    try std.testing.expectEqualStrings("m8-mob", (roots_items.array.items[0].object.get("name") orelse return error.MissingMobName).string);
    try std.testing.expectEqualStrings("temporary", (roots_items.array.items[1].object.get("name") orelse return error.MissingTempName).string);
    const expected_uri = try std.fmt.allocPrint(allocator, "file://{s}", .{root});
    defer allocator.free(expected_uri);
    try std.testing.expectEqualStrings(expected_uri, (roots_items.array.items[0].object.get("uri") orelse return error.MissingMobUri).string);
    try std.testing.expectEqualStrings(env.get("M8_TEST_MCP_EXPECT_TEMP_URI").?, (roots_items.array.items[1].object.get("uri") orelse return error.MissingTempUri).string);

    var second_call = try waitServiceClient(io, address);
    defer second_call.close(io);
    try send(io, second_call, "{\"jsonrpc\":\"2.0\",\"id\":\"second\",\"method\":\"tools/call\",\"params\":{\"name\":\"second\"}}", true);
    const second_line = try readLine(io, second_call, allocator);
    defer allocator.free(second_line);
    const second_reply = try std.json.parseFromSlice(std.json.Value, allocator, second_line, .{});
    defer second_reply.deinit();
    try checkReplyId(second_reply.value, "second");
    try std.testing.expectEqualStrings("second", (second_reply.value.object.get("result") orelse return error.MissingSecondResult).object.get("which").?.string);

    var connector_storage: [4096]u8 = undefined;
    var connector_reader = connector.stdout.?.readerStreaming(io, &connector_storage);
    const connector_output = try connector_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(connector_output);
    connector.stdout.?.close(io);
    connector.stdout = null;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try connector.wait(io));
    const connector_reply = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trimEnd(u8, connector_output, "\r\n"), .{});
    defer connector_reply.deinit();
    try checkReplyId(connector_reply.value, "connector");
    const connector_result = connector_reply.value.object.get("result") orelse return error.MissingConnectorResult;
    try std.testing.expectEqualStrings("first", (connector_result.object.get("which") orelse return error.MissingConnectorWhich).string);

    var persistent = try waitServiceClient(io, address);
    defer persistent.close(io);
    try send(io, persistent, "{\"jsonrpc\":\"2.0\",\"id\":\"persistent\",\"method\":\"ping\"}", true);
    const persistent_line = try readLine(io, persistent, allocator);
    defer allocator.free(persistent_line);
    const persistent_reply = try std.json.parseFromSlice(std.json.Value, allocator, persistent_line, .{});
    defer persistent_reply.deinit();
    try checkReplyId(persistent_reply.value, "persistent");
    try std.testing.expect((persistent_reply.value.object.get("result") orelse return error.MissingPersistentResult) == .object);

    var abandoned = try waitServiceClient(io, address);
    try send(io, abandoned, "{\"jsonrpc\":\"2.0\",\"id\":\"wrapper-reuse\",\"method\":\"tools/call\",\"params\":{\"name\":\"fullclose\"}}", false);
    try waitMarker(io, fullclose_marker);
    abandoned.close(io);
    try waitMarker(io, fullclose_cancel_marker);
    var after_cancel = try waitServiceClient(io, address);
    defer after_cancel.close(io);
    try send(io, after_cancel, "{\"jsonrpc\":\"2.0\",\"id\":\"wrapper-reuse\",\"method\":\"tools/call\",\"params\":{\"name\":\"survivor\"}}", true);
    const after_cancel_line = try readLine(io, after_cancel, allocator);
    defer allocator.free(after_cancel_line);
    const after_cancel_reply = try std.json.parseFromSlice(std.json.Value, allocator, after_cancel_line, .{});
    defer after_cancel_reply.deinit();
    try checkReplyId(after_cancel_reply.value, "wrapper-reuse");
    try std.testing.expectEqualStrings("survivor", (after_cancel_reply.value.object.get("result") orelse return error.MissingWrapperSurvivor).object.get("which").?.string);

    stopService(io, &env, "remote", "0");
}

test "service connect preserves raw MCP errors while request helper reports command failure" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    var env = try serviceEnv(root, null, allocator);
    defer env.deinit();
    defer stopService(io, &env, "raw", "0");
    defer stopService(io, &env, "helper", "0");
    defer stopService(io, &env, "raw-exit", "0");
    defer stopService(io, &env, "helper-exit", "0");

    const raw_argv: []const []const u8 = &.{ options.launcher, "service", "connect", "raw", "0", "--", options.launcher, "mcp", "stdio", "--", options.fixture, "mcp-upstream-invalid-call" };
    const raw = try runCli(io, &env, raw_argv, "{\"jsonrpc\":\"2.0\",\"id\":\"raw-id\",\"method\":\"fixture/invalid\"}\n");
    defer allocator.free(raw.stdout);
    defer allocator.free(raw.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, raw.term);
    const raw_reply = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trimEnd(u8, raw.stdout, "\r\n"), .{});
    defer raw_reply.deinit();
    try checkReplyId(raw_reply.value, "raw-id");
    const raw_error = raw_reply.value.object.get("error") orelse return error.MissingRawError;
    try std.testing.expectEqual(@as(i64, -32000), (raw_error.object.get("code") orelse return error.MissingRawErrorCode).integer);
    try std.testing.expect(std.mem.indexOf(u8, (raw_error.object.get("message") orelse return error.MissingRawErrorMessage).string, "upstream") != null);
    stopService(io, &env, "raw", "0");

    const helper_argv: []const []const u8 = &.{ options.launcher, "mcp", "request", "fixture/invalid", "--", options.launcher, "service", "connect", "helper", "0", "--", options.launcher, "mcp", "stdio", "--", options.fixture, "mcp-upstream-invalid-call" };
    const helper = try runCli(io, &env, helper_argv, null);
    defer allocator.free(helper.stdout);
    defer allocator.free(helper.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, helper.term);
    try std.testing.expect(helper.stderr.len != 0);
    stopService(io, &env, "helper", "0");

    const raw_exit_argv: []const []const u8 = &.{ options.launcher, "service", "connect", "raw-exit", "0", "--", options.launcher, "mcp", "stdio", "--", options.fixture, "mcp-upstream-exit-call" };
    const raw_exit = try runCli(io, &env, raw_exit_argv, "{\"jsonrpc\":\"2.0\",\"id\":\"exit-id\",\"method\":\"fixture/exit\"}\n");
    defer allocator.free(raw_exit.stdout);
    defer allocator.free(raw_exit.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, raw_exit.term);
    const raw_exit_reply = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trimEnd(u8, raw_exit.stdout, "\r\n"), .{});
    defer raw_exit_reply.deinit();
    try checkReplyId(raw_exit_reply.value, "exit-id");
    const raw_exit_error = raw_exit_reply.value.object.get("error") orelse return error.MissingRawExitError;
    try std.testing.expectEqual(@as(i64, -32000), (raw_exit_error.object.get("code") orelse return error.MissingRawExitCode).integer);
    try std.testing.expect(std.mem.indexOf(u8, (raw_exit_error.object.get("message") orelse return error.MissingRawExitMessage).string, "upstream") != null);
    stopService(io, &env, "raw-exit", "0");

    const helper_exit_argv: []const []const u8 = &.{ options.launcher, "mcp", "request", "fixture/exit", "--", options.launcher, "service", "connect", "helper-exit", "0", "--", options.launcher, "mcp", "stdio", "--", options.fixture, "mcp-upstream-exit-call" };
    const helper_exit = try runCli(io, &env, helper_exit_argv, null);
    defer allocator.free(helper_exit.stdout);
    defer allocator.free(helper_exit.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, helper_exit.term);
    try std.testing.expect(helper_exit.stderr.len != 0);
    stopService(io, &env, "helper-exit", "0");
}

test "service connect and stdio broker pump a large RPC request and response duplex" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    var env = try serviceEnv(root, null, allocator);
    defer env.deinit();
    defer stopService(io, &env, "duplex", "0");

    const payload = try allocator.alloc(u8, 7 * 220_000);
    defer allocator.free(payload);
    @memset(payload, 'd');
    const request = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":\"large\",\"method\":\"fixture/echo\",\"params\":{{\"payload\":\"{s}\"}}}}\n", .{payload});
    defer allocator.free(request);
    const argv: []const []const u8 = &.{ options.launcher, "service", "connect", "duplex", "0", "--", options.launcher, "mcp", "stdio", "--", options.fixture, "mcp-upstream" };
    var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    defer child.kill(io);
    var write_task = try io.concurrent(writeChildInput, .{ io, &child, request });
    var out_storage: [16384]u8 = undefined;
    var out_reader = child.stdout.?.readerStreaming(io, &out_storage);
    const output = try out_reader.interface.allocRemaining(allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(output);
    child.stdout.?.close(io);
    child.stdout = null;
    try write_task.await(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trimEnd(u8, output, "\r\n"), .{});
    defer parsed.deinit();
    try checkReplyId(parsed.value, "large");
    const echoed = (parsed.value.object.get("result") orelse return error.MissingLargeEcho).object.get("params") orelse return error.MissingLargeEchoParams;
    try std.testing.expectEqualStrings(payload, (echoed.object.get("payload") orelse return error.MissingLargePayload).string);
}

fn writeChildInput(io: Io, child: *std.process.Child, bytes: []const u8) !void {
    const stdin = child.stdin orelse return error.MissingChildStdin;
    try stdin.writeStreamingAll(io, bytes);
    stdin.close(io);
    child.stdin = null;
}

test "mcp stdio CLI owns one persistent upstream across initialization and clients" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos)
        return error.UnsupportedPlatform;
    const io = std.testing.io;
    const root = try @import("../../../testing/test_tmp.zig").makeSocketDir(allocator, io, "mcp-stdio-owner");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    const init_clients_marker = try std.fmt.allocPrint(allocator, "{s}/init-clients-sent", .{root});
    defer allocator.free(init_clients_marker);
    const cancel_marker = try std.fmt.allocPrint(allocator, "{s}/cancel-seen", .{root});
    defer allocator.free(cancel_marker);
    const fullclose_marker = try std.fmt.allocPrint(allocator, "{s}/fullclose-seen", .{root});
    defer allocator.free(fullclose_marker);
    const fullclose_cancel_marker = try std.fmt.allocPrint(allocator, "{s}/fullclose-cancel-seen", .{root});
    defer allocator.free(fullclose_cancel_marker);
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", "/tmp/tool-temp");
    try env.put("M8_MOB_DIR", "/tmp/mob root");
    try env.put("M8_CALL_ID", "mcp-stdio-owner-test");
    try env.put("M8_TEST_MCP_INIT_CLIENTS_MARKER", init_clients_marker);
    try env.put("M8_TEST_MCP_CANCEL_MARKER", cancel_marker);
    try env.put("M8_TEST_MCP_FULLCLOSE_MARKER", fullclose_marker);
    try env.put("M8_TEST_MCP_FULLCLOSE_CANCEL_MARKER", fullclose_cancel_marker);
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");

    const argv: []const []const u8 = &.{ options.launcher, "mcp", "stdio", "--", options.fixture, "mcp-upstream" };
    var owner = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .ignore, .stderr = .pipe });
    defer owner.kill(io);
    try owner.stdin.?.writeStreamingAll(io, endpoint);
    try owner.stdin.?.writeStreamingAll(io, "\n");
    owner.stdin.?.close(io);
    owner.stdin = null;
    const address = try Io.net.UnixAddress.init(endpoint);

    // The socket is bound before upstream initialize is answered. These requests
    // arrive during that barrier and must be handled only after initialization.
    var unsupported = try connect(io, address);
    defer unsupported.close(io);
    try send(io, unsupported, "{\"jsonrpc\":\"2.0\",\"id\":\"u\",\"method\":\"not-supported\"}", false);
    var ping = try connect(io, address);
    defer ping.close(io);
    try send(io, ping, "{\"jsonrpc\":\"2.0\",\"id\":\"p\",\"method\":\"ping\"}", false);
    var roots_client = try connect(io, address);
    defer roots_client.close(io);
    try send(io, roots_client, "{\"jsonrpc\":\"2.0\",\"id\":\"r\",\"method\":\"roots/list\"}", false);
    // The fixture blocks before initialize until this explicit acknowledgement,
    // proving these local requests were queued during the initialization barrier.
    try publishMarker(io, init_clients_marker);
    const ping_line = try readLine(io, ping, allocator);
    defer allocator.free(ping_line);
    const ping_json = try std.json.parseFromSlice(std.json.Value, allocator, ping_line, .{});
    defer ping_json.deinit();
    try std.testing.expectEqualStrings("p", (try field(ping_json.value, "id")).string);
    try std.testing.expect((try field(ping_json.value, "result")) == .object);
    const roots_line = try readLine(io, roots_client, allocator);
    defer allocator.free(roots_line);
    const roots_json = try std.json.parseFromSlice(std.json.Value, allocator, roots_line, .{});
    defer roots_json.deinit();
    try std.testing.expectEqualStrings("r", (try field(roots_json.value, "id")).string);
    const local_roots = (try field(try field(roots_json.value, "result"), "roots")).array.items;
    try std.testing.expectEqual(@as(usize, 2), local_roots.len);
    try std.testing.expectEqualStrings("m8-mob", (try field(local_roots[0], "name")).string);
    try std.testing.expectEqualStrings("file:///tmp/mob%20root", (try field(local_roots[0], "uri")).string);
    try std.testing.expectEqualStrings("temporary", (try field(local_roots[1], "name")).string);
    try std.testing.expectEqualStrings("file:///tmp/tool-temp", (try field(local_roots[1], "uri")).string);

    // Fragmented CRLF, coalesced records, and a final unterminated frame all
    // traverse the public socket parser rather than a test-only framing path.
    var fragmented = try connect(io, address);
    defer fragmented.close(io);
    var fragment_storage: [128]u8 = undefined;
    var fragment_writer = fragmented.writer(io, &fragment_storage);
    try fragment_writer.interface.writeAll("{\"jsonrpc\":\"2.0\",");
    try fragment_writer.interface.flush();
    try fragment_writer.interface.writeAll("\"id\":\"fragmented\",\"method\":\"ping\"}");
    try fragment_writer.interface.flush();
    try fragment_writer.interface.writeAll("\r");
    try fragment_writer.interface.flush();
    try fragment_writer.interface.writeAll("\n");
    try fragment_writer.interface.flush();
    try fragmented.shutdown(io, .send);
    const fragmented_line = try readLine(io, fragmented, allocator);
    defer allocator.free(fragmented_line);
    const fragmented_json = try std.json.parseFromSlice(std.json.Value, allocator, fragmented_line, .{});
    defer fragmented_json.deinit();
    try std.testing.expectEqualStrings("fragmented", (try field(fragmented_json.value, "id")).string);

    var unterminated = try connect(io, address);
    defer unterminated.close(io);
    var unterminated_storage: [128]u8 = undefined;
    var unterminated_writer = unterminated.writer(io, &unterminated_storage);
    try unterminated_writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":\"eof\",\"method\":\"ping\"}");
    try unterminated_writer.interface.flush();
    try unterminated.shutdown(io, .send);
    const unterminated_line = try readLine(io, unterminated, allocator);
    defer allocator.free(unterminated_line);
    const unterminated_json = try std.json.parseFromSlice(std.json.Value, allocator, unterminated_line, .{});
    defer unterminated_json.deinit();
    try std.testing.expectEqualStrings("eof", (try field(unterminated_json.value, "id")).string);

    var coalesced = try connect(io, address);
    defer coalesced.close(io);
    var coalesced_writer = coalesced.writer(io, &fragment_storage);
    try coalesced_writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":\"one\",\"method\":\"ping\"}\r\n{\"jsonrpc\":\"2.0\",\"id\":\"two\",\"method\":\"ping\"}\n");
    try coalesced_writer.interface.flush();
    try coalesced.shutdown(io, .send);
    var coalesced_reader = coalesced.reader(io, &fragment_storage);
    const coalesced_output = try coalesced_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(coalesced_output);
    var records = std.mem.splitScalar(u8, std.mem.trimEnd(u8, coalesced_output, "\n"), '\n');
    const first_record = records.next() orelse return error.MissingFirstCoalescedReply;
    const second_record = records.next() orelse return error.MissingSecondCoalescedReply;
    const first_coalesced = try std.json.parseFromSlice(std.json.Value, allocator, first_record, .{});
    defer first_coalesced.deinit();
    const second_coalesced = try std.json.parseFromSlice(std.json.Value, allocator, second_record, .{});
    defer second_coalesced.deinit();
    try std.testing.expectEqualStrings("one", (try field(first_coalesced.value, "id")).string);
    try std.testing.expectEqualStrings("two", (try field(second_coalesced.value, "id")).string);

    const unsupported_line = try readLine(io, unsupported, allocator);
    defer allocator.free(unsupported_line);
    const unsupported_json = try std.json.parseFromSlice(std.json.Value, allocator, unsupported_line, .{});
    defer unsupported_json.deinit();
    const unsupported_error = try field(unsupported_json.value, "error");
    try std.testing.expectEqual(@as(i64, -32601), (try field(unsupported_error, "code")).integer);

    // Same original JSON-RPC ID on distinct local streams. The upstream fixture
    // intentionally reverses its two replies; ownership must use wrapped IDs.
    var first = try connect(io, address);
    defer first.close(io);
    var second = try connect(io, address);
    defer second.close(io);
    try send(io, first, "{\"jsonrpc\":\"2.0\",\"id\":\"same\",\"method\":\"tools/call\",\"params\":{\"name\":\"first\"}}", true);
    try send(io, second, "{\"jsonrpc\":\"2.0\",\"id\":\"same\",\"method\":\"tools/call\",\"params\":{\"name\":\"second\"}}", false);
    const first_line = try readLine(io, first, allocator);
    defer allocator.free(first_line);
    const second_line = try readLine(io, second, allocator);
    defer allocator.free(second_line);
    const first_json = try std.json.parseFromSlice(std.json.Value, allocator, first_line, .{});
    defer first_json.deinit();
    const second_json = try std.json.parseFromSlice(std.json.Value, allocator, second_line, .{});
    defer second_json.deinit();
    try std.testing.expectEqualStrings("same", (try field(first_json.value, "id")).string);
    try std.testing.expectEqualStrings("same", (try field(second_json.value, "id")).string);
    try std.testing.expectEqualStrings("first", (try field(try field(first_json.value, "result"), "which")).string);
    try std.testing.expectEqualStrings("second", (try field(try field(second_json.value, "result"), "which")).string);

    var numeric_first = try connect(io, address);
    defer numeric_first.close(io);
    var numeric_second = try connect(io, address);
    defer numeric_second.close(io);
    try send(io, numeric_first, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"first\"}}", true);
    try send(io, numeric_second, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"second\"}}", false);
    const numeric_first_line = try readLine(io, numeric_first, allocator);
    defer allocator.free(numeric_first_line);
    const numeric_second_line = try readLine(io, numeric_second, allocator);
    defer allocator.free(numeric_second_line);
    const numeric_first_json = try std.json.parseFromSlice(std.json.Value, allocator, numeric_first_line, .{});
    defer numeric_first_json.deinit();
    const numeric_second_json = try std.json.parseFromSlice(std.json.Value, allocator, numeric_second_line, .{});
    defer numeric_second_json.deinit();
    try std.testing.expectEqual(@as(i64, 3), (try field(numeric_first_json.value, "id")).integer);
    try std.testing.expectEqual(@as(i64, 3), (try field(numeric_second_json.value, "id")).integer);
    try std.testing.expectEqualStrings("first", (try field(try field(numeric_first_json.value, "result"), "which")).string);
    try std.testing.expectEqualStrings("second", (try field(try field(numeric_second_json.value, "result"), "which")).string);

    // Leave a large response unread on one local connection while its sibling
    // completes independently. The fixture writes the slow result first.
    var slow = try connect(io, address);
    defer slow.close(io);
    var independent = try connect(io, address);
    defer independent.close(io);
    try send(io, slow, "{\"jsonrpc\":\"2.0\",\"id\":\"slow\",\"method\":\"tools/call\",\"params\":{\"name\":\"slow\"}}", false);
    try send(io, independent, "{\"jsonrpc\":\"2.0\",\"id\":\"independent\",\"method\":\"tools/call\",\"params\":{\"name\":\"independent\"}}", false);
    const independent_line = try readLine(io, independent, allocator);
    defer allocator.free(independent_line);
    const independent_json = try std.json.parseFromSlice(std.json.Value, allocator, independent_line, .{});
    defer independent_json.deinit();
    try std.testing.expectEqualStrings("independent", (try field(independent_json.value, "id")).string);
    try std.testing.expectEqualStrings("independent-survivor", (try field(try field(independent_json.value, "result"), "which")).string);
    const slow_line = try readLine(io, slow, allocator);
    defer allocator.free(slow_line);
    const slow_json = try std.json.parseFromSlice(std.json.Value, allocator, slow_line, .{});
    defer slow_json.deinit();
    try std.testing.expectEqual(@as(usize, 512 * 1024), (try field(try field(slow_json.value, "result"), "padding")).string.len);

    // Cancellation is rewritten to the upstream ID. Close the canceled local
    // stream, then prove its deliberately late result cannot satisfy the next
    // caller with the same original ID.
    var cancelled = try connect(io, address);
    try send(io, cancelled, "{\"jsonrpc\":\"2.0\",\"id\":\"again\",\"method\":\"tools/call\",\"params\":{\"name\":\"cancel\"}}", false);
    try send(io, cancelled, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":\"again\"}}", false);
    try waitMarker(io, cancel_marker);
    cancelled.close(io);
    var survivor = try connect(io, address);
    defer survivor.close(io);
    try send(io, survivor, "{\"jsonrpc\":\"2.0\",\"id\":\"again\",\"method\":\"tools/call\",\"params\":{\"name\":\"survivor\"}}", false);
    const survivor_line = try readLine(io, survivor, allocator);
    defer allocator.free(survivor_line);
    const survivor_json = try std.json.parseFromSlice(std.json.Value, allocator, survivor_line, .{});
    defer survivor_json.deinit();
    try std.testing.expectEqualStrings("again", (try field(survivor_json.value, "id")).string);
    try std.testing.expectEqualStrings("survivor", (try field(try field(survivor_json.value, "result"), "which")).string);

    // Full-close the requester without sending notifications/cancelled. The
    // owner must generate its wrapped upstream cancellation and isolate the
    // late result from this next client, which reuses the same original ID.
    var vanished = try connect(io, address);
    try send(io, vanished, "{\"jsonrpc\":\"2.0\",\"id\":\"fullclose\",\"method\":\"tools/call\",\"params\":{\"name\":\"fullclose\"}}", false);
    try waitMarker(io, fullclose_marker);
    vanished.close(io);
    try waitMarker(io, fullclose_cancel_marker);
    var after_fullclose = try connect(io, address);
    defer after_fullclose.close(io);
    try send(io, after_fullclose, "{\"jsonrpc\":\"2.0\",\"id\":\"fullclose\",\"method\":\"tools/call\",\"params\":{\"name\":\"survivor\"}}", false);
    const after_fullclose_line = try readLine(io, after_fullclose, allocator);
    defer allocator.free(after_fullclose_line);
    const after_fullclose_json = try std.json.parseFromSlice(std.json.Value, allocator, after_fullclose_line, .{});
    defer after_fullclose_json.deinit();
    try std.testing.expectEqualStrings("fullclose", (try field(after_fullclose_json.value, "id")).string);
    try std.testing.expectEqualStrings("survivor", (try field(try field(after_fullclose_json.value, "result"), "which")).string);
}

test "mcp stdio CLI surfaces upstream EOF and invalid frames" {
    const io = std.testing.io;
    for ([_][]const u8{ "mcp-upstream-eof", "mcp-upstream-invalid" }) |mode| {
        const root = try @import("../../../testing/test_tmp.zig").makeSocketDir(allocator, io, mode);
        defer {
            Io.Dir.cwd().deleteTree(io, root) catch {};
            allocator.free(root);
        }
        const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
        defer allocator.free(endpoint);
        var env: std.process.Environ.Map = .init(allocator);
        defer env.deinit();
        try env.put("HOME", root);
        try env.put("TMPDIR", "/tmp/tool-temp");
        try env.put("M8_MOB_DIR", "/tmp/mob root");
        try env.put("M8_CALL_ID", "mcp-stdio-invalid-upstream-test");
        try env.put(config.dirs_var, "");
        try env.put(config.user_root_var, "");
        try env.put(config.data_root_var, "");
        const argv: []const []const u8 = &.{ options.launcher, "mcp", "stdio", "--", options.fixture, mode };
        var owner = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        defer owner.kill(io);
        try owner.stdin.?.writeStreamingAll(io, endpoint);
        try owner.stdin.?.writeStreamingAll(io, "\n");
        owner.stdin.?.close(io);
        owner.stdin = null;
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try owner.wait(io));
    }
}
