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

fn readLine(reader: *Io.File.Reader, allocator: std.mem.Allocator) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(allocator);
    while (true) {
        const byte = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => if (line.items.len == 0) return error.EndOfStream else return line.toOwnedSlice(allocator),
            else => return err,
        };
        if (byte == '\n') return line.toOwnedSlice(allocator);
        try line.append(allocator, byte);
    }
}

fn writeRpc(io: Io, id: std.json.Value, result: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(std.heap.page_allocator, .{ .jsonrpc = "2.0", .id = id, .result = result }, .{});
    defer std.heap.page_allocator.free(bytes);
    try Io.File.stdout().writeStreamingAll(io, bytes);
    try Io.File.stdout().writeStreamingAll(io, "\n");
}

fn writeLargeRpc(io: Io, id: std.json.Value) !void {
    const allocator = std.heap.page_allocator;
    const padding = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(padding);
    @memset(padding, 's');
    const bytes = try std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .result = .{ .which = "slow", .padding = padding } }, .{});
    defer allocator.free(bytes);
    try Io.File.stdout().writeStreamingAll(io, bytes);
    try Io.File.stdout().writeStreamingAll(io, "\n");
}

fn writeRpcError(io: Io, id: std.json.Value) !void {
    const bytes = try std.json.Stringify.valueAlloc(std.heap.page_allocator, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = @as(i64, -32601), .message = "Method not found" } }, .{});
    defer std.heap.page_allocator.free(bytes);
    try Io.File.stdout().writeStreamingAll(io, bytes);
    try Io.File.stdout().writeStreamingAll(io, "\n");
}

fn expectInitReply(reader: *Io.File.Reader, allocator: std.mem.Allocator, expected_id: []const u8) !std.json.Parsed(std.json.Value) {
    const line = try readLine(reader, allocator);
    defer allocator.free(line);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    const id = parsed.value.object.get("id") orelse return error.MissingInitReplyId;
    if (id != .string or !std.mem.eql(u8, id.string, expected_id)) return error.BadInitReplyOrder;
    return parsed;
}

fn waitForMarker(io: Io, path: ?[]const u8) !void {
    const marker_path = path orelse return;
    for (0..500) |_| {
        if (Io.Dir.cwd().readFileAlloc(io, marker_path, std.heap.page_allocator, .limited(16))) |contents| {
            const complete = std.mem.endsWith(u8, contents, "\n");
            std.heap.page_allocator.free(contents);
            if (complete) return;
            try Io.sleep(io, .fromMilliseconds(2), .awake);
        } else |err| switch (err) {
            error.FileNotFound => try Io.sleep(io, .fromMilliseconds(2), .awake),
            else => return err,
        }
    }
    return error.TestMarkerTimeout;
}

fn initServerRequests(io: Io, reader: *Io.File.Reader, allocator: std.mem.Allocator, clients_marker: ?[]const u8, expected_mob_uri: ?[]const u8, expected_temp_uri: ?[]const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, "{\"jsonrpc\":\"2.0\",\"id\":\"during-ping\",\"method\":\"ping\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":\"during-roots\",\"method\":\"roots/list\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":\"during-unsupported\",\"method\":\"not-supported\"}\n");
    var ping = try expectInitReply(reader, allocator, "during-ping");
    defer ping.deinit();
    if (ping.value.object.get("result") == null) return error.MissingInitPingResult;
    var roots = try expectInitReply(reader, allocator, "during-roots");
    defer roots.deinit();
    const root_list = roots.value.object.get("result") orelse return error.MissingInitRootsResult;
    const root_items = root_list.object.get("roots").?.array.items;
    if (root_items.len != 2) return error.BadInitRootsResult;
    const expected_names = [_][]const u8{ "m8-mob", "temporary" };
    const expected_uris = [_][]const u8{ expected_mob_uri orelse "file:///tmp/mob%20root", expected_temp_uri orelse "file:///tmp/tool-temp" };
    for (root_items, expected_names, expected_uris) |item, name, uri| {
        const actual_name = item.object.get("name") orelse return error.MissingInitRootName;
        const actual_uri = item.object.get("uri") orelse return error.MissingInitRootUri;
        if (actual_name != .string or !std.mem.eql(u8, actual_name.string, name)) return error.BadInitRootName;
        if (actual_uri != .string or !std.mem.eql(u8, actual_uri.string, uri)) return error.BadInitRootUri;
    }
    var unsupported = try expectInitReply(reader, allocator, "during-unsupported");
    defer unsupported.deinit();
    const err = unsupported.value.object.get("error") orelse return error.MissingInitUnsupportedError;
    if (err.object.get("code").?.integer != -32601) return error.BadInitUnsupportedError;
    try waitForMarker(io, clients_marker);
}

fn writeMarker(io: Io, path: ?[]const u8) !void {
    const marker_path = path orelse return;
    const marker = try Io.Dir.createFileAbsolute(io, marker_path, .{});
    defer marker.close(io);
    try marker.writeStreamingAll(io, "seen\n");
}

fn answerResourceRequest(io: Io, request: std.json.Value, expected_uri: []const u8, case: []const u8, text: []const u8) !void {
    const object = request.object;
    const method = object.get("method") orelse return error.MissingResourceMethod;
    if (method != .string) return error.InvalidMethod;
    const params = object.get("params") orelse .null;
    const id = object.get("id") orelse return error.MissingResourceRequestId;
    if (std.mem.eql(u8, method.string, "resources/read")) {
        const uri = params.object.get("uri") orelse return error.MissingResourceUri;
        if (uri != .string or !std.mem.eql(u8, uri.string, expected_uri)) return error.ResourceUriMismatch;
        if (std.mem.eql(u8, case, "error")) {
            try writeRpcError(io, id);
        } else if (std.mem.eql(u8, case, "binary")) {
            try writeRpc(io, id, .{ .contents = .{.{ .uri = expected_uri, .mimeType = "application/octet-stream", .blob = "AAEC/w==" }} });
        } else if (std.mem.eql(u8, case, "text")) {
            try writeRpc(io, id, .{ .contents = .{.{ .uri = expected_uri, .mimeType = "text/plain", .text = text }} });
        } else return error.UnknownResourceCase;
    } else if (std.mem.eql(u8, method.string, "resources/list")) {
        const cursor = if (params == .object) params.object.get("cursor") orelse .null else .null;
        if (cursor == .string and std.mem.eql(u8, cursor.string, "page-2")) {
            try writeRpc(io, id, .{ .resources = .{.{ .uri = "repo://files/second.txt", .name = "second.txt", .mimeType = "text/plain" }} });
        } else {
            try writeRpc(io, id, .{ .resources = .{.{ .uri = "repo://files/README.md", .name = "README.md", .mimeType = "text/plain" }}, .nextCursor = "page-2" });
        }
    } else if (std.mem.eql(u8, method.string, "resources/templates/list")) {
        try writeRpc(io, id, .{ .resourceTemplates = .{.{ .uriTemplate = "repo://files/{path}", .name = "repository file", .description = "Read a repository-relative file." }} });
    } else return error.UnexpectedResourceMethod;
}

fn mcpResource(io: Io, init: std.process.Init) !void {
    const allocator = std.heap.page_allocator;
    var buffer: [1024]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buffer);
    const expected_uri = init.environ_map.get("MCP_RESOURCE_EXPECT_URI") orelse return error.MissingResourceExpectedUri;
    const case = init.environ_map.get("MCP_RESOURCE_CASE") orelse return error.MissingResourceCase;
    const text = init.environ_map.get("MCP_RESOURCE_TEXT") orelse return error.MissingResourceText;
    var first_line = try readLine(&input, allocator);
    defer allocator.free(first_line);
    var first = try std.json.parseFromSlice(std.json.Value, allocator, first_line, .{});
    defer first.deinit();
    const first_method = first.value.object.get("method") orelse return error.MissingResourceMethod;
    if (first_method == .string and std.mem.eql(u8, first_method.string, "initialize")) {
        try writeRpc(io, first.value.object.get("id").?, .{ .protocolVersion = "2025-03-26", .capabilities = .{}, .serverInfo = .{ .name = "resource-fixture", .version = "1" } });
        allocator.free(first_line);
        first_line = try readLine(&input, allocator);
        first.deinit();
        first = try std.json.parseFromSlice(std.json.Value, allocator, first_line, .{});
        if (std.mem.eql(u8, first.value.object.get("method").?.string, "notifications/initialized")) {
            allocator.free(first_line);
            first_line = try readLine(&input, allocator);
            first.deinit();
            first = try std.json.parseFromSlice(std.json.Value, allocator, first_line, .{});
        }
    }
    try answerResourceRequest(io, first.value, expected_uri, case, text);
}

fn mcpProtocol(io: Io, mode: []const u8) !u8 {
    const allocator = std.heap.page_allocator;
    if (std.mem.eql(u8, mode, "duplex")) {
        const marker = "fixture-stderr:";
        const stderr = try allocator.alloc(u8, marker.len * 131072);
        defer allocator.free(stderr);
        for (0..131072) |i| @memcpy(stderr[i * marker.len ..][0..marker.len], marker);
        try Io.File.stderr().writeStreamingAll(io, stderr);
    }
    var buffer: [4096]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &buffer);
    const line = try readLine(&reader, allocator);
    defer allocator.free(line);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const request = parsed.value;
    const id = request.object.get("id") orelse return error.MissingRequestId;
    const method = request.object.get("method") orelse return error.MissingMethod;
    if (method != .string) return error.InvalidMethod;
    const params_value: std.json.Value = request.object.get("params") orelse .{ .object = .empty };

    if (std.mem.eql(u8, method.string, "fixture/mismatch")) {
        try writeRpc(io, .{ .integer = id.integer + 1 }, .{});
    } else if (std.mem.eql(u8, method.string, "fixture/missing")) {
        try Io.File.stdout().writeStreamingAll(io, "{\"jsonrpc\":\"2.0\",\"result\":{}}\n");
    } else if (std.mem.eql(u8, method.string, "fixture/malformed")) {
        try Io.File.stdout().writeStreamingAll(io, "{not json\n");
    } else if (std.mem.eql(u8, method.string, "fixture/trailing")) {
        try writeRpc(io, id, .{});
        try Io.File.stdout().writeStreamingAll(io, "trailing\n");
    } else if (std.mem.eql(u8, method.string, "fixture/rpc-error")) {
        try writeRpcError(io, id);
    } else if (std.mem.eql(u8, method.string, "fixture/is-error")) {
        try writeRpc(io, id, .{ .isError = true });
    } else if (std.mem.eql(u8, method.string, "fixture/exit")) {
        try Io.File.stderr().writeStreamingAll(io, "child-failed\n");
        return 7;
    } else if (std.mem.eql(u8, method.string, "fixture/echo")) {
        try writeRpc(io, id, .{ .method = method.string, .params = params_value });
    } else if (std.mem.eql(u8, method.string, "fixture/duplex") and std.mem.eql(u8, mode, "duplex")) {
        const params = params_value.object;
        const payload = params.get("payload") orelse return error.MissingPayload;
        if (payload != .string) return error.InvalidPayload;
        const large = try allocator.alloc(u8, 1_050_000);
        defer allocator.free(large);
        @memset(large, 'r');
        try writeRpc(io, id, .{ .method = method.string, .params = params_value, .largeResponse = large });
    } else if (std.mem.eql(u8, method.string, "tools/list")) {
        if (std.mem.eql(u8, mode, "schema")) {
            try writeRpc(io, id, .{ .tools = .{
                .{ .name = "faithful", .description = "Flat schema", .inputSchema = .{ .type = "object", .properties = .{
                    .text = .{ .type = "string", .description = "Words" },
                    .choice = .{ .type = "string", .@"enum" = .{ "red", "blue" } },
                    .count = .{ .type = "integer", .minimum = 1 },
                    .tags = .{ .type = "array", .items = .{ .type = "string" } },
                }, .required = .{ "text", "count" } } },
                .{ .name = "nested", .description = "Nested constraints", .inputSchema = .{ .type = "object", .properties = .{ .config = .{ .type = "object", .properties = .{ .enabled = .{ .type = "boolean" } } } }, .required = .{"config"} } },
            } });
        } else {
            try writeRpc(io, id, .{ .tools = .{.{ .name = "echo", .description = "Echo a message", .inputSchema = .{ .type = "object", .properties = .{ .message = .{ .type = "string", .description = "Message" } }, .required = .{"message"} } }} });
        }
    } else if (std.mem.eql(u8, method.string, "tools/call")) {
        const params = params_value.object;
        const arguments: std.json.Value = params.get("arguments") orelse .{ .object = .empty };
        const message = if (arguments == .object) arguments.object.get("message") orelse .null else .null;
        const message_text = if (message == .string) message.string else "missing";
        if (std.mem.eql(u8, message_text, "malformed-content")) {
            try writeRpc(io, id, .{ .isError = false, .content = .{.{ .type = "text" }} });
        } else if (std.mem.eql(u8, message_text, "unknown-content")) {
            try writeRpc(io, id, .{ .isError = false, .content = .{.{ .type = "vendor:block", .value = 7 }} });
        } else if (std.mem.eql(u8, message_text, "success")) {
            try writeRpc(io, id, .{ .isError = false, .content = .{.{ .type = "text", .text = "tool succeeded" }} });
        } else {
            try writeRpc(io, id, .{ .isError = true, .content = .{
                .{ .type = "text", .text = try std.fmt.allocPrint(allocator, "tool says no: {s}", .{message_text}), .name = "reply" },
                .{ .type = "image", .mimeType = "image/png", .data = "AAECAw==", .annotations = .{ .audience = .{"user"} } },
                .{ .type = "resource", .resource = .{ .uri = "file:///fixture/item", .mimeType = "text/plain" } },
            }, .structuredContent = .{ .echoed = arguments }, ._meta = .{ .fixture = true } });
        }
    } else {
        try writeRpc(io, id, .{ .method = method.string, .params = params_value });
    }
    return 0;
}

fn writeAbsoluteText(io: Io, path: []const u8, text: []const u8) !void {
    const file = try Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, text);
    if (!std.mem.endsWith(u8, text, "\n")) try file.writeStreamingAll(io, "\n");
}

fn mcpProtocolExitedLeader(io: Io, init: std.process.Init, executable: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &buffer);
    const line = try readLine(&reader, std.heap.page_allocator);
    defer std.heap.page_allocator.free(line);
    const request = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, line, .{});
    defer request.deinit();
    const leader_marker = init.environ_map.get("MCP_PROTOCOL_GROUP_LEADER_MARKER") orelse return error.MissingGroupLeaderMarker;
    const child_ready_marker = init.environ_map.get("MCP_PROTOCOL_DESCENDANT_READY_MARKER") orelse return error.MissingDescendantReadyMarker;
    const leader = std.posix.system.getpid();
    var pid_buffer: [32]u8 = undefined;
    try writeAbsoluteText(io, leader_marker, try std.fmt.bufPrint(&pid_buffer, "{d}", .{leader}));
    const group_arg = try std.fmt.allocPrint(std.heap.page_allocator, "{d}", .{leader});
    defer std.heap.page_allocator.free(group_arg);
    _ = try std.process.spawn(io, .{
        .argv = &.{ executable, "mcp-protocol-exited-witness", group_arg },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    // Keep the leader alive until the stubborn group member owns both pipes.
    try waitForMarker(io, child_ready_marker);
}

fn mcpProtocolExitedWitness(io: Io, init: std.process.Init, args: []const []const u8) !void {
    if (args.len != 3) return error.MissingGroupLeader;
    const leader = try std.fmt.parseInt(std.posix.pid_t, args[2], 10);
    const child_ready_marker = init.environ_map.get("MCP_PROTOCOL_DESCENDANT_READY_MARKER") orelse return error.MissingDescendantReadyMarker;
    const ready_marker = init.environ_map.get("MCP_PROTOCOL_GROUP_READY_MARKER") orelse return error.MissingGroupReadyMarker;
    const done_marker = init.environ_map.get("MCP_PROTOCOL_GROUP_DONE_MARKER") orelse return error.MissingGroupDoneMarker;
    var descendant = try std.process.spawn(io, .{
        .argv = &.{ args[0], "mcp-protocol-exited-descendant" },
        .pgid = leader,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    defer descendant.kill(io);
    try waitForMarker(io, child_ready_marker);
    for (0..500) |_| {
        if (std.posix.system.getppid() != leader) break;
        try Io.sleep(io, .fromMilliseconds(4), .awake);
    } else return error.GroupLeaderDidNotExit;
    var ready: [64]u8 = undefined;
    try writeAbsoluteText(io, ready_marker, try std.fmt.bufPrint(&ready, "{d}\n{d}\n{d}", .{ leader, std.posix.system.getpid(), descendant.id.? }));
    const term = try descendant.wait(io);
    if (term != .signal or term.signal != .KILL) return error.StubbornDescendantNotKilled;
    try writeAbsoluteText(io, done_marker, "reaped");
}

fn mcpProtocolExitedDescendant(io: Io, init: std.process.Init) !void {
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &ignore, null);
    std.posix.sigaction(.TERM, &ignore, null);
    const marker = init.environ_map.get("MCP_PROTOCOL_DESCENDANT_READY_MARKER") orelse return error.MissingDescendantReadyMarker;
    try writeAbsoluteText(io, marker, "ready");
    while (true) try Io.sleep(io, .fromSeconds(60), .awake);
}

fn mcpProtocolStubborn(io: Io, init: std.process.Init, close_pipes: bool) !void {
    var buffer: [512]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &buffer);
    const line = try readLine(&reader, std.heap.page_allocator);
    defer std.heap.page_allocator.free(line);
    const request = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, line, .{});
    defer request.deinit();
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
    const marker_path = init.environ_map.get("MCP_PROTOCOL_GROUP_MARKER") orelse return error.MissingGroupMarker;
    const marker = try Io.Dir.createFileAbsolute(io, marker_path, .{});
    defer marker.close(io);
    var pid_buffer: [32]u8 = undefined;
    try marker.writeStreamingAll(io, try std.fmt.bufPrint(&pid_buffer, "{d}\n", .{std.posix.system.getpid()}));
    if (close_pipes) {
        Io.File.stdin().close(io);
        Io.File.stdout().close(io);
        Io.File.stderr().close(io);
    }
    while (true) try Io.sleep(io, .fromSeconds(60), .awake);
}

fn mcpUpstream(io: Io, mode: []const u8, init_clients_marker: ?[]const u8, explicit_cancel_marker: ?[]const u8, fullclose_marker: ?[]const u8, fullclose_cancel_marker: ?[]const u8, expected_mob_uri: ?[]const u8, expected_temp_uri: ?[]const u8) !void {
    var buffer: [1024]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buffer);
    const allocator = std.heap.page_allocator;
    const init_line = try readLine(&input, allocator);
    defer allocator.free(init_line);
    const init = try std.json.parseFromSlice(std.json.Value, allocator, init_line, .{});
    defer init.deinit();
    if (!std.mem.eql(u8, init.value.object.get("method").?.string, "initialize")) return error.ExpectedInitialize;
    // Exercise server-originated requests while initialize remains outstanding.
    // The owner must answer these and continue waiting for the initialize reply.
    try initServerRequests(io, &input, allocator, init_clients_marker, expected_mob_uri, expected_temp_uri);
    try Io.sleep(io, .fromMilliseconds(120), .awake);
    try writeRpc(io, init.value.object.get("id").?, .{ .protocolVersion = "2025-03-26", .capabilities = .{}, .serverInfo = .{ .name = "fixture", .version = "1" } });
    const initialized_line = try readLine(&input, allocator);
    defer allocator.free(initialized_line);
    const initialized = try std.json.parseFromSlice(std.json.Value, allocator, initialized_line, .{});
    defer initialized.deinit();
    if (!std.mem.eql(u8, initialized.value.object.get("method").?.string, "notifications/initialized")) return error.ExpectedInitialized;
    if (std.mem.eql(u8, mode, "mcp-upstream-eof")) return;
    if (std.mem.eql(u8, mode, "mcp-upstream-invalid")) {
        try Io.File.stdout().writeStreamingAll(io, "not-json\n");
        return;
    }

    while (true) {
        const first_line = readLine(&input, allocator) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        defer allocator.free(first_line);
        const first = try std.json.parseFromSlice(std.json.Value, allocator, first_line, .{});
        defer first.deinit();
        const first_method = first.value.object.get("method") orelse continue;
        if (first_method != .string) return error.InvalidMethod;
        if (std.mem.eql(u8, first_method.string, "initialize")) return error.RepeatedUpstreamInitialize;
        if (std.mem.eql(u8, first_method.string, "notifications/cancelled")) return error.UnexpectedCancellation;
        if (std.mem.eql(u8, mode, "mcp-upstream-invalid-call") and std.mem.eql(u8, first_method.string, "fixture/invalid")) {
            try Io.File.stdout().writeStreamingAll(io, "not-json\n");
            return;
        }
        if (std.mem.eql(u8, mode, "mcp-upstream-exit-call") and std.mem.eql(u8, first_method.string, "fixture/exit")) return error.SimulatedUpstreamExit;
        if (std.mem.eql(u8, first_method.string, "tools/call")) {
            const first_params = first.value.object.get("params") orelse .null;
            const first_call_name = if (first_params == .object) first_params.object.get("name") orelse .null else .null;
            if (first_call_name == .string and std.mem.eql(u8, first_call_name.string, "fullclose")) try writeMarker(io, fullclose_marker);
            // The first call is deliberately left outstanding so another client
            // can be issued; the next call is answered first, then the original.
            const second_line = try readLine(&input, allocator);
            defer allocator.free(second_line);
            const second = try std.json.parseFromSlice(std.json.Value, allocator, second_line, .{});
            defer second.deinit();
            const first_name = first_call_name.string;
            if (std.mem.eql(u8, second.value.object.get("method").?.string, "notifications/cancelled")) {
                if (!std.mem.eql(u8, first_name, "cancel") and !std.mem.eql(u8, first_name, "fullclose")) return error.UnexpectedCancellation;
                const cancel_params = second.value.object.get("params").?.object;
                const request_id = cancel_params.get("requestId").?;
                if (request_id != .integer or request_id.integer != first.value.object.get("id").?.integer) return error.BadWrappedCancel;
                if (cancel_params.get("reason")) |reason| {
                    if (reason == .string and std.mem.eql(u8, reason.string, "caller disconnected")) try writeMarker(io, fullclose_cancel_marker);
                } else try writeMarker(io, explicit_cancel_marker);
                const third_line = try readLine(&input, allocator);
                defer allocator.free(third_line);
                const third = try std.json.parseFromSlice(std.json.Value, allocator, third_line, .{});
                defer third.deinit();
                if (!std.mem.eql(u8, third.value.object.get("method").?.string, "tools/call")) return error.ExpectedSurvivingCall;
                const third_params = third.value.object.get("params") orelse .null;
                const third_name = if (third_params == .object) third_params.object.get("name") orelse .null else .null;
                if (third_name != .string or !std.mem.eql(u8, third_name.string, "survivor")) return error.WrongSurvivorIdentity;
                try writeRpc(io, first.value.object.get("id").?, .{ .late = true });
                try writeRpc(io, third.value.object.get("id").?, .{ .which = "survivor" });
            } else {
                if (!std.mem.eql(u8, second.value.object.get("method").?.string, "tools/call")) return error.ExpectedConcurrentCall;
                const second_params = second.value.object.get("params") orelse .null;
                const second_name_value = if (second_params == .object) second_params.object.get("name") orelse .null else .null;
                if (second_name_value != .string) return error.MissingSecondRequestIdentity;
                const second_name = second_name_value.string;
                if (std.mem.eql(u8, first_name, "slow") or std.mem.eql(u8, second_name, "slow")) {
                    if (!((std.mem.eql(u8, first_name, "slow") and std.mem.eql(u8, second_name, "independent")) or (std.mem.eql(u8, second_name, "slow") and std.mem.eql(u8, first_name, "independent")))) return error.BadSlowPair;
                    try writeLargeRpc(io, if (std.mem.eql(u8, first_name, "slow")) first.value.object.get("id").? else second.value.object.get("id").?);
                    try writeRpc(io, if (std.mem.eql(u8, first_name, "independent")) first.value.object.get("id").? else second.value.object.get("id").?, .{ .which = "independent-survivor" });
                } else {
                    if (!((std.mem.eql(u8, first_name, "first") and std.mem.eql(u8, second_name, "second")) or (std.mem.eql(u8, first_name, "second") and std.mem.eql(u8, second_name, "first")))) return error.BadConcurrentPair;
                    try writeRpc(io, if (std.mem.eql(u8, first_name, "second")) first.value.object.get("id").? else second.value.object.get("id").?, .{ .which = "second" });
                    try writeRpc(io, if (std.mem.eql(u8, first_name, "first")) first.value.object.get("id").? else second.value.object.get("id").?, .{ .which = "first" });
                }
            }
        } else if (std.mem.eql(u8, first_method.string, "not-supported")) {
            try writeRpcError(io, first.value.object.get("id").?);
        } else if (std.mem.eql(u8, first_method.string, "fixture/echo")) {
            const params = first.value.object.get("params") orelse .null;
            try writeRpc(io, first.value.object.get("id").?, .{ .method = first_method.string, .params = params });
        } else {
            try writeRpc(io, first.value.object.get("id").?, .{ .ok = true });
        }
    }
}

fn pendingTask(io: Io, entered: *Io.Queue(u8), pending: *Io.Queue(u8)) !u8 {
    try entered.putOne(io, 1);
    return pending.getOne(io);
}

fn echoConnection(io: Io, stream: Io.net.Stream) !void {
    defer stream.close(io);
    var buffer: [16384]u8 = undefined;
    var output_buffer: [16384]u8 = undefined;
    var writer = stream.writer(io, &output_buffer);
    var vectors: [1][]u8 = .{&buffer};
    while (true) {
        const n = try stream.read(io, &vectors);
        if (n == 0) return;
        try writer.interface.writeAll(buffer[0..n]);
        try writer.interface.flush();
    }
}

var service_group_signal: std.atomic.Value(u8) = .init(0);

fn recordServiceGroupSignal(signal: std.posix.SIG) callconv(.c) void {
    service_group_signal.store(if (signal == .INT) 1 else 2, .release);
}

fn terminateAndReapSurvivor(io: Io, witness: *std.process.Child, survivor: std.process.Child.Id) !void {
    std.posix.kill(survivor, .KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => return err,
    };
    _ = try witness.wait(io);
    witness.id = null;
}

fn writeProcessMarker(io: Io, path: []const u8, pid: std.posix.pid_t) !void {
    const file = try Io.Dir.cwd().createFile(io, path, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    defer file.close(io);
    var pid_buffer: [32]u8 = undefined;
    try file.writeStreamingAll(io, try std.fmt.bufPrint(&pid_buffer, "{d}\n", .{pid}));
}

fn waitForWitnessMarker(io: Io, path: []const u8) !void {
    while (true) {
        if (Io.Dir.cwd().readFileAlloc(io, path, std.heap.page_allocator, .limited(32))) |contents| {
            const complete = std.mem.endsWith(u8, contents, "\n");
            std.heap.page_allocator.free(contents);
            if (complete) return;
            try Io.sleep(io, .fromMilliseconds(5), .awake);
        } else |err| switch (err) {
            error.FileNotFound => try Io.sleep(io, .fromMilliseconds(5), .awake),
            else => return err,
        }
    }
}

fn serviceGroupSurvivor(init: std.process.Init, io: Io) !void {
    service_group_signal.store(0, .release);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = recordServiceGroupSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
    const marker = init.environ_map.get("M8_TEST_LAUNCH_MARKER") orelse return error.MissingLaunchMarker;
    const leader = std.posix.system.getpid();
    const leader_arg = try std.fmt.allocPrint(init.gpa, "{d}", .{leader});
    defer init.gpa.free(leader_arg);
    const witness_path = try std.fmt.allocPrint(init.gpa, "{s}.witness", .{marker});
    defer init.gpa.free(witness_path);
    const survivor_path = try std.fmt.allocPrint(init.gpa, "{s}.survivor", .{marker});
    defer init.gpa.free(survivor_path);
    const reaped_path = try std.fmt.allocPrint(init.gpa, "{s}.reaped", .{marker});
    defer init.gpa.free(reaped_path);
    // The product service supervisor deliberately calls setsid before starting
    // this child, so a test-process witness cannot join its target process group
    // across the session boundary. Keep the test-only reaper in this session but
    // in its own group; it records a successful wait and exits after group cleanup.
    var witness = try std.process.spawn(io, .{
        .argv = &.{ (try init.minimal.args.toSlice(init.gpa))[0], "service-group-survivor-witness", leader_arg, survivor_path, reaped_path },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    try writeProcessMarker(io, witness_path, witness.id.?);
    try waitForWitnessMarker(io, survivor_path);
    const survivor_record = try Io.Dir.cwd().readFileAlloc(io, survivor_path, init.gpa, .limited(32));
    defer init.gpa.free(survivor_record);
    const survivor = try std.fmt.parseInt(std.process.Child.Id, std.mem.trimEnd(u8, survivor_record, "\r\n"), 10);
    try writeProcessMarker(io, marker, leader);
    while (service_group_signal.load(.acquire) != 2) try Io.sleep(io, .fromMilliseconds(5), .awake);
    try terminateAndReapSurvivor(io, &witness, survivor);
    return;
}

fn serviceGroupSurvivorWitness(io: Io, args: []const []const u8) !void {
    if (args.len != 5) return error.MissingServiceGroupWitnessArguments;
    const leader = try std.fmt.parseInt(std.posix.pid_t, args[2], 10);
    var child = try std.process.spawn(io, .{
        .argv = &.{ args[0], "group-survivor" },
        .pgid = leader,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var ready: [1]u8 = undefined;
    if (try child.stdout.?.readStreaming(io, &.{&ready}) != 1 or ready[0] != 1) return error.ServiceSurvivorNotReady;
    child.stdout.?.close(io);
    child.stdout = null;
    try writeProcessMarker(io, args[3], child.id.?);
    const term = try child.wait(io);
    child.id = null;
    if (term != .signal or term.signal != .KILL) return error.ServiceSurvivorNotKilled;
    try writeProcessMarker(io, args[4], std.posix.system.getpid());
}

fn sendGroupSurvivor(init: std.process.Init, io: Io) !void {
    service_group_signal.store(0, .release);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = recordServiceGroupSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
    const args = try init.minimal.args.toSlice(init.gpa);
    const marker = init.environ_map.get("M8_TEST_LAUNCH_MARKER") orelse return error.MissingLaunchMarker;
    const leader = std.posix.system.getpid();
    const leader_arg = try std.fmt.allocPrint(init.gpa, "{d}", .{leader});
    defer init.gpa.free(leader_arg);
    const witness_path = try std.fmt.allocPrint(init.gpa, "{s}.witness", .{marker});
    defer init.gpa.free(witness_path);
    const survivor_path = try std.fmt.allocPrint(init.gpa, "{s}.survivor", .{marker});
    defer init.gpa.free(survivor_path);
    const reaped_path = try std.fmt.allocPrint(init.gpa, "{s}.reaped", .{marker});
    defer init.gpa.free(reaped_path);
    var witness = try std.process.spawn(io, .{
        .argv = &.{ args[0], "service-group-survivor-witness", leader_arg, survivor_path, reaped_path },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    try writeProcessMarker(io, witness_path, witness.id.?);
    try waitForWitnessMarker(io, survivor_path);
    try writeProcessMarker(io, marker, leader);
    if (try consume(io) == 0) return error.MissingSendInput;
    // Force m8 service send to relay until the test closes its output reader.
    var write_error: ?anyerror = null;
    for (0..128) |_| fill(io, .stdout(), 's') catch |err| {
        write_error = err;
        break;
    };
    _ = try witness.wait(io);
    witness.id = null;
    if (write_error) |err| return err;
    return;
}

fn serviceDuplex(init: std.process.Init, io: Io) !void {
    var input_buffer: [256]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &input_buffer);
    const supplied_path = try input.interface.allocRemaining(init.gpa, .limited(256));
    defer init.gpa.free(supplied_path);
    const path = std.mem.trimEnd(u8, supplied_path, "\r\n");
    if (path.len == 0) return error.EmptySocketPath;
    const address = try Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.accept(io);
    defer stream.close(io);

    const response: [4096]u8 = @splat('R');
    var output_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &output_buffer);
    for (0..(2 * 1024 * 1024 / response.len)) |_| try writer.interface.writeAll(&response);
    try writer.interface.flush();

    var input_bytes: std.ArrayList(u8) = .empty;
    defer input_bytes.deinit(init.gpa);
    var buffer: [16384]u8 = undefined;
    var vectors: [1][]u8 = .{&buffer};
    while (true) {
        const n = try stream.read(io, &vectors);
        if (n == 0) break;
        try input_bytes.appendSlice(init.gpa, buffer[0..n]);
    }
    const marker = init.environ_map.get("M8_TEST_RECEIVED_BYTES_MARKER") orelse return error.MissingReceivedBytesMarker;
    const file = try Io.Dir.cwd().createFile(io, marker, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    // Preserve the exact wire bytes: this fixture proves service connect can
    // keep draining a full response while its 2 MiB binary request is sent.
    try file.writeStreamingAll(io, input_bytes.items);
    try writer.interface.writeAll("response-after-write-eof");
    try writer.interface.flush();
}

fn servicePeer(init: std.process.Init, io: Io, pending: bool) !void {
    var input_buffer: [256]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &input_buffer);
    const supplied_path = try input.interface.allocRemaining(init.gpa, .limited(256));
    defer init.gpa.free(supplied_path);
    const path = std.mem.trimEnd(u8, supplied_path, "\n");
    if (path.len == 0) return error.EmptySocketPath;

    const marker = init.environ_map.get("M8_TEST_LAUNCH_MARKER") orelse return error.MissingLaunchMarker;
    const marker_file = try Io.Dir.cwd().createFile(io, marker, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    defer marker_file.close(io);
    var pid_buffer: [32]u8 = undefined;
    const pid_line = try std.fmt.bufPrint(&pid_buffer, "{d}\n", .{std.posix.system.getpid()});
    try marker_file.writeStreamingAll(io, pid_line);
    if (pending) {
        // Startup ownership is observable before any socket can become ready.
        var storage: [1]u8 = undefined;
        var held: Io.Queue(u8) = .init(&storage);
        _ = try held.getOne(io);
        return error.UnexpectedStartupRelease;
    }

    const address = try Io.net.UnixAddress.init(path);
    var server = blk: {
        if (@import("builtin").os.tag == .linux) {
            const linux = std.os.linux;
            const old_mask = linux.syscall1(.umask, 0o077);
            defer _ = linux.syscall1(.umask, old_mask);
            break :blk try address.listen(io, .{});
        }
        const old_mask = std.posix.system.umask(0o077);
        defer _ = std.posix.system.umask(old_mask);
        break :blk try address.listen(io, .{});
    };
    defer server.deinit(io);

    while (true) try echoConnection(io, try server.accept(io));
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
    if (args.len < 2 or args.len > 5) return error.ExpectedFixtureMode;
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
    } else if (std.mem.eql(u8, mode, "service-peer") or std.mem.eql(u8, mode, "service-pending")) {
        try servicePeer(init, io, std.mem.eql(u8, mode, "service-pending"));
    } else if (std.mem.eql(u8, mode, "service-duplex") or std.mem.eql(u8, mode, "service-backpressure")) {
        try serviceDuplex(init, io);
    } else if (std.mem.eql(u8, mode, "service-group-survivor")) {
        try serviceGroupSurvivor(init, io);
    } else if (std.mem.eql(u8, mode, "service-group-survivor-witness")) {
        try serviceGroupSurvivorWitness(io, args);
    } else if (std.mem.eql(u8, mode, "service-send-group-survivor")) {
        try sendGroupSurvivor(init, io);
    } else if (std.mem.eql(u8, mode, "unix-peer")) {
        var input_buffer: [256]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(io, &input_buffer);
        const path = try input.interface.allocRemaining(init.gpa, .limited(256));
        defer init.gpa.free(path);
        const address = try Io.net.UnixAddress.init(path);
        var server = try address.listen(io, .{});
        defer server.deinit(io);
        defer Io.Dir.cwd().deleteFile(io, path) catch {};
        try Io.File.stdout().writeStreamingAll(io, "1");
        const stream = try server.accept(io);
        defer stream.close(io);
        var buffer: [256]u8 = undefined;
        var output_buffer: [256]u8 = undefined;
        var writer = stream.writer(io, &output_buffer);
        var vectors: [1][]u8 = .{&buffer};
        while (true) {
            const n = try stream.read(io, &vectors);
            if (n == 0) break;
            try writer.interface.writeAll(buffer[0..n]);
            try writer.interface.flush();
        }
    } else if (std.mem.eql(u8, mode, "mcp-resource")) {
        try mcpResource(io, init);
    } else if (std.mem.eql(u8, mode, "mcp-protocol")) {
        return try mcpProtocol(io, if (args.len == 3) args[2] else "");
    } else if (std.mem.eql(u8, mode, "mcp-protocol-stubborn")) {
        try mcpProtocolStubborn(io, init, false);
    } else if (std.mem.eql(u8, mode, "mcp-protocol-closed")) {
        try mcpProtocolStubborn(io, init, true);
    } else if (std.mem.eql(u8, mode, "mcp-protocol-exited-leader")) {
        try mcpProtocolExitedLeader(io, init, args[0]);
    } else if (std.mem.eql(u8, mode, "mcp-protocol-exited-witness")) {
        try mcpProtocolExitedWitness(io, init, args);
    } else if (std.mem.eql(u8, mode, "mcp-protocol-exited-descendant")) {
        try mcpProtocolExitedDescendant(io, init);
    } else if (std.mem.eql(u8, mode, "mcp-upstream") or std.mem.eql(u8, mode, "mcp-upstream-eof") or std.mem.eql(u8, mode, "mcp-upstream-invalid") or std.mem.eql(u8, mode, "mcp-upstream-invalid-call") or std.mem.eql(u8, mode, "mcp-upstream-exit-call")) {
        try mcpUpstream(
            io,
            mode,
            init.environ_map.get("M8_TEST_MCP_INIT_CLIENTS_MARKER"),
            init.environ_map.get("M8_TEST_MCP_CANCEL_MARKER"),
            init.environ_map.get("M8_TEST_MCP_FULLCLOSE_MARKER"),
            init.environ_map.get("M8_TEST_MCP_FULLCLOSE_CANCEL_MARKER"),
            init.environ_map.get("M8_TEST_MCP_EXPECT_MOB_URI"),
            init.environ_map.get("M8_TEST_MCP_EXPECT_TEMP_URI"),
        );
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
    } else if (std.mem.eql(u8, mode, "startup-control-closed")) {
        Io.File.stdin().close(io);
        try Io.File.stdout().writeStreamingAll(io, "x");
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
    } else if (std.mem.eql(u8, mode, "group-survivor-owner")) {
        // Stay alive until the separately test-owned witness has joined this
        // group with its child. The test releases and reaps this leader first.
        var release: [1]u8 = undefined;
        if (try Io.File.stdin().readStreaming(io, &.{&release}) != 1 or release[0] != 1) return error.MissingGroupRelease;
    } else if (std.mem.eql(u8, mode, "group-survivor-witness")) {
        if (args.len != 3) return error.MissingGroupLeader;
        const group_leader = try std.fmt.parseInt(std.posix.pid_t, args[2], 10);
        var child = try std.process.spawn(io, .{
            .argv = &.{ args[0], "group-survivor" },
            .pgid = group_leader,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        // The witness is a direct test child, outside the target process group.
        // It retains ownership of the stubborn member and reaps it after KILL.
        errdefer child.kill(io);
        var ready: [1]u8 = undefined;
        if (try child.stdout.?.readStreaming(io, &.{&ready}) != 1 or ready[0] != 1) return error.SurvivorNotReady;
        child.stdout.?.close(io);
        child.stdout = null;
        var buffer: [64]u8 = undefined;
        try Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&buffer, "{d}\n", .{child.id.?}));
        _ = try child.wait(io);
    } else if (std.mem.eql(u8, mode, "group-survivor")) {
        const ignore: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &ignore, null);
        std.posix.sigaction(.TERM, &ignore, null);
        try Io.File.stdout().writeStreamingAll(io, "\x01");
        var storage: [1]u8 = undefined;
        var pending: Io.Queue(u8) = .init(&storage);
        _ = try pending.getOne(io);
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
