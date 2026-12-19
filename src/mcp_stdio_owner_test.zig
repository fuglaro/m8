//! Public CLI regression for the persistent stdio upstream session owner.
const std = @import("std");
const config = @import("config.zig");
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
    try marker.writeStreamingAll(io, "sent");
}

fn waitMarker(io: Io, path: []const u8) !void {
    for (0..250) |_| {
        if (Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16))) |seen| {
            allocator.free(seen);
            return;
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

test "mcp stdio CLI owns one persistent upstream across initialization and clients" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos)
        return error.UnsupportedPlatform;
    const io = std.testing.io;
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-stdio-owner");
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
        const root = try @import("test_tmp.zig").make(allocator, io, mode);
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
