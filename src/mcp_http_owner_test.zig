//! Public CLI regression for the persistent Streamable HTTP session owner.
const std = @import("std");
const config = @import("config.zig");
const options = @import("test_options");
const Io = std.Io;
const allocator = std.testing.allocator;

const Peer = struct {
    io: Io,
    server: *Io.net.Server,

    fn exchange(self: *Peer, expected_method: []const u8) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedHttpRequest;
        var checked_headers: u8 = 0;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("owner-http-session", header.value);
                checked_headers |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                checked_headers |= 2;
            }
        }
        if (std.mem.eql(u8, expected_method, "initialize")) {
            try std.testing.expectEqual(@as(u8, 0), checked_headers);
        } else {
            try std.testing.expectEqual(@as(u8, 3), checked_headers);
        }
        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        const method = (parsed.value.object.get("method") orelse return error.MissingMethod).string;
        try std.testing.expectEqualStrings(expected_method, method);
        if (std.mem.eql(u8, expected_method, "tools/call")) {
            const id = (parsed.value.object.get("id") orelse return error.MissingUpstreamId).integer;
            const response_body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"http-upstream\"}}}}", .{id});
            defer allocator.free(response_body);
            try request.respond(response_body, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
        } else if (std.mem.eql(u8, expected_method, "initialize")) {
            try request.respond("{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"fixture\",\"version\":\"1\"}}}", .{
                .keep_alive = false,
                .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "MCP-Session-Id", .value = "owner-http-session" } },
            });
        } else {
            try request.respond("", .{ .status = .accepted, .keep_alive = false });
        }
    }

    fn serve(self: *Peer) !void {
        try self.exchange("initialize");
        try self.exchange("notifications/initialized");
        try self.exchange("tools/call");
    }
};

fn putValueCommand(env: *std.process.Environ.Map, key: []const u8, value: []const u8) !void {
    const command = try std.json.Stringify.valueAlloc(allocator, &.{ "/bin/echo", value }, .{});
    defer allocator.free(command);
    try env.put(key, command);
}

fn httpEnv(root: []const u8, url: []const u8, token: ?[]const u8, timeout: ?[]const u8) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(allocator);
    errdefer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    try putValueCommand(&env, "M8_MCP_url", url);
    if (token) |value| try putValueCommand(&env, "M8_MCP_token", value);
    if (timeout) |value| try putValueCommand(&env, "M8_MCP_timeout", value);
    return env;
}

fn startHttpOwner(io: Io, env: *const std.process.Environ.Map, endpoint: []const u8) !std.process.Child {
    const argv: []const []const u8 = &.{ options.launcher, "mcp", "stream" };
    var owner = try std.process.spawn(io, .{ .argv = argv, .environ_map = env, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    errdefer owner.kill(io);
    try owner.stdin.?.writeStreamingAll(io, endpoint);
    owner.stdin.?.close(io);
    owner.stdin = null;
    return owner;
}

const IncomingHttp = struct {
    stream: Io.net.Stream,
    method: std.http.Method,
    parsed: std.json.Parsed(std.json.Value),

    fn deinit(self: *IncomingHttp, io: Io) void {
        self.parsed.deinit();
        self.stream.close(io);
    }

    fn respond(self: *IncomingHttp, io: Io, status: []const u8, content_type: ?[]const u8, session: ?[]const u8, body: []const u8) !void {
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(allocator);
        try wire.appendSlice(allocator, "HTTP/1.1 ");
        try wire.appendSlice(allocator, status);
        try wire.appendSlice(allocator, "\r\nConnection: close\r\n");
        if (content_type) |value| {
            const header = try std.fmt.allocPrint(allocator, "Content-Type: {s}\r\n", .{value});
            defer allocator.free(header);
            try wire.appendSlice(allocator, header);
        }
        if (session) |value| {
            const header = try std.fmt.allocPrint(allocator, "MCP-Session-Id: {s}\r\n", .{value});
            defer allocator.free(header);
            try wire.appendSlice(allocator, header);
        }
        const length_header = try std.fmt.allocPrint(allocator, "Content-Length: {d}\r\n\r\n", .{body.len});
        defer allocator.free(length_header);
        try wire.appendSlice(allocator, length_header);
        try wire.appendSlice(allocator, body);
        var buffer: [2048]u8 = undefined;
        var writer = self.stream.writer(io, &buffer);
        try writer.interface.writeAll(wire.items);
        try writer.interface.flush();
    }
};

fn receiveHttp(io: Io, server: *Io.net.Server, expected_session: ?[]const u8, expected_token: ?[]const u8) !IncomingHttp {
    const stream = try server.accept(io);
    errdefer stream.close(io);
    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    var http = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try http.receiveHead();
    if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedHttpExchange;
    var session: ?[]const u8 = null;
    var protocol: ?[]const u8 = null;
    var authorization: ?[]const u8 = null;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
            if (session != null) return error.DuplicateSessionHeader;
            session = header.value;
        } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
            if (protocol != null) return error.DuplicateProtocolHeader;
            protocol = header.value;
        } else if (std.ascii.eqlIgnoreCase(header.name, "Authorization")) {
            authorization = header.value;
        }
    }
    if (expected_session) |value| {
        try std.testing.expectEqualStrings(value, session orelse return error.MissingSessionHeader);
        try std.testing.expectEqualStrings("2025-03-26", protocol orelse return error.MissingProtocolHeader);
    } else try std.testing.expect(session == null and protocol == null);
    if (expected_token) |value| {
        const expected_authorization = try std.fmt.allocPrint(allocator, "Bearer {s}", .{value});
        defer allocator.free(expected_authorization);
        try std.testing.expectEqualStrings(expected_authorization, authorization orelse return error.MissingAuthorization);
    } else try std.testing.expect(authorization == null);
    var body_buffer: [512]u8 = undefined;
    const body_reader = request.readerExpectNone(&body_buffer);
    const body = try body_reader.allocRemaining(allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(body);
    return .{ .stream = stream, .method = request.head.method, .parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{}) };
}

fn rpcMethod(value: std.json.Value) ![]const u8 {
    return (value.object.get("method") orelse return error.MissingHttpRpcMethod).string;
}

fn rpcId(value: std.json.Value) !i64 {
    return (value.object.get("id") orelse return error.MissingHttpRpcId).integer;
}

fn rpcCallName(value: std.json.Value) ![]const u8 {
    const params = value.object.get("params") orelse return error.MissingHttpRpcParams;
    return (params.object.get("name") orelse return error.MissingHttpCallName).string;
}

fn httpHandshake(io: Io, server: *Io.net.Server, session: []const u8, token: ?[]const u8) !void {
    var init = try receiveHttp(io, server, null, token);
    defer init.deinit(io);
    try std.testing.expectEqualStrings("initialize", try rpcMethod(init.parsed.value));
    try init.respond(io, "200 OK", "application/json", session, "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"fixture\",\"version\":\"1\"}}}");
    var initialized = try receiveHttp(io, server, session, token);
    defer initialized.deinit(io);
    try std.testing.expectEqualStrings("notifications/initialized", try rpcMethod(initialized.parsed.value));
    try initialized.respond(io, "202 Accepted", null, null, "");
}

test "mcp HTTP CLI keeps a session after upstream 401 and 403 responses" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    for ([_]struct { name: []const u8, status: []const u8 }{
        .{ .name = "unauthorized", .status = "401 Unauthorized" },
        .{ .name = "forbidden", .status = "403 Forbidden" },
    }) |case| try runAuthorizationFailure(io, case.name, case.status);
}

fn runAuthorizationFailure(io: Io, name: []const u8, status: []const u8) !void {
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-auth");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env = try httpEnv(root, url, "offline-fixture-token", "3");
    defer env.deinit();
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    var owner = try startHttpOwner(io, &env, endpoint);
    defer stopOwner(io, &owner);
    const AuthCasePeer = struct {
        io: Io,
        server: *Io.net.Server,
        rejected: []const u8,
        status: []const u8,
        fn serve(self: *@This()) !void {
            try httpHandshake(self.io, self.server, "auth-session", "offline-fixture-token");
            var rejected = try receiveHttp(self.io, self.server, "auth-session", "offline-fixture-token");
            defer rejected.deinit(self.io);
            try std.testing.expectEqualStrings("tools/call", try rpcMethod(rejected.parsed.value));
            try std.testing.expectEqualStrings(self.rejected, try rpcCallName(rejected.parsed.value));
            try rejected.respond(self.io, self.status, null, null, "");
            var future = try receiveHttp(self.io, self.server, "auth-session", "offline-fixture-token");
            defer future.deinit(self.io);
            try std.testing.expectEqualStrings("tools/call", try rpcMethod(future.parsed.value));
            try std.testing.expectEqualStrings("future", try rpcCallName(future.parsed.value));
            const reply = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"future\"}}}}", .{try rpcId(future.parsed.value)});
            defer allocator.free(reply);
            try future.respond(self.io, "200 OK", "application/json", null, reply);
        }
    };
    var peer: AuthCasePeer = .{ .io = io, .server = &server, .rejected = name, .status = status };
    var peer_task = try io.concurrent(AuthCasePeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};

    const address = try Io.net.UnixAddress.init(endpoint);
    var denied = try connect(io, address);
    defer denied.close(io);
    const denied_request = try std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = "denied", .method = "tools/call", .params = .{ .name = name } }, .{});
    defer allocator.free(denied_request);
    try send(io, denied, denied_request);
    const denied_reply = try response(io, denied);
    defer denied_reply.deinit();
    try std.testing.expectEqualStrings("denied", (denied_reply.value.object.get("id") orelse return error.MissingDeniedId).string);
    const denied_error = denied_reply.value.object.get("error") orelse return error.MissingDeniedError;
    try std.testing.expectEqual(@as(i64, -32603), (denied_error.object.get("code") orelse return error.MissingDeniedCode).integer);
    try std.testing.expectEqualStrings("upstream exchange failed; call outcome uncertain", (denied_error.object.get("message") orelse return error.MissingDeniedMessage).string);

    var future = try connect(io, address);
    defer future.close(io);
    try send(io, future, "{\"jsonrpc\":\"2.0\",\"id\":\"after-auth-error\",\"method\":\"tools/call\",\"params\":{\"name\":\"future\"}}");
    const future_reply = try response(io, future);
    defer future_reply.deinit();
    try std.testing.expectEqualStrings("after-auth-error", (future_reply.value.object.get("id") orelse return error.MissingFutureId).string);
    try std.testing.expectEqualStrings("future", (future_reply.value.object.get("result") orelse return error.MissingFutureResult).object.get("which").?.string);
    try peer_task.await(io);
}

fn connect(io: Io, address: Io.net.UnixAddress) !Io.net.Stream {
    for (0..250) |_| {
        if (address.connect(io)) |stream| return stream else |err| switch (err) {
            error.ConnectionRefused, error.FileNotFound => try Io.sleep(io, .fromMilliseconds(4), .awake),
            else => return err,
        }
    }
    return error.ServiceDidNotStart;
}

fn stopOwner(io: Io, child: *std.process.Child) void {
    if (child.id == null) return;
    std.posix.kill(child.id.?, .KILL) catch {};
    _ = child.wait(io) catch {};
}

fn send(io: Io, stream: Io.net.Stream, text: []const u8) !void {
    var storage: [512]u8 = undefined;
    var writer = stream.writer(io, &storage);
    try writer.interface.writeAll(text);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();
}

fn response(io: Io, stream: Io.net.Stream) !std.json.Parsed(std.json.Value) {
    var storage: [1024]u8 = undefined;
    var reader = stream.reader(io, &storage);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    while (true) {
        const byte = try reader.interface.takeByte();
        if (byte == '\n') break;
        try bytes.append(allocator, byte);
    }
    defer bytes.deinit(allocator);
    return std.json.parseFromSlice(std.json.Value, allocator, bytes.items, .{});
}

const InitSsePeer = struct {
    io: Io,
    server: *Io.net.Server,
    streaming: *Io.Queue(u8),
    release: *Io.Queue(u8),

    fn readBody(request: *std.http.Server.Request, limit: usize) ![]u8 {
        var buffer: [512]u8 = undefined;
        const body_reader = request.readerExpectNone(&buffer);
        return body_reader.allocRemaining(allocator, .limited(limit));
    }

    fn answer(self: *InitSsePeer, expected_id: []const u8, expected_method: []const u8) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedAnswerRequest;
        var checked_headers: u8 = 0;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("init-sse-session", header.value);
                checked_headers |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                checked_headers |= 2;
            }
        }
        try std.testing.expectEqual(@as(u8, 3), checked_headers);
        const bytes = try readBody(&request, 4096);
        defer allocator.free(bytes);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
        defer parsed.deinit();
        const id = parsed.value.object.get("id") orelse return error.MissingAnswerId;
        try std.testing.expectEqualStrings(expected_id, id.string);
        if (std.mem.eql(u8, expected_method, "ping")) {
            const result = parsed.value.object.get("result") orelse return error.MissingPingAnswer;
            try std.testing.expect(result == .object and result.object.count() == 0);
        } else if (std.mem.eql(u8, expected_method, "roots/list")) {
            const result = parsed.value.object.get("result") orelse return error.MissingRootsAnswer;
            const roots = (result.object.get("roots") orelse return error.MissingRoots).array.items;
            try std.testing.expectEqual(@as(usize, 2), roots.len);
            try std.testing.expectEqualStrings("m8-mob", (roots[0].object.get("name") orelse return error.MissingMobRootName).string);
            try std.testing.expectEqualStrings("file:///tmp/mob%20root", (roots[0].object.get("uri") orelse return error.MissingMobRootUri).string);
            try std.testing.expectEqualStrings("temporary", (roots[1].object.get("name") orelse return error.MissingTempRootName).string);
            try std.testing.expectEqualStrings("file:///tmp/tool-temp", (roots[1].object.get("uri") orelse return error.MissingTempRootUri).string);
        } else {
            const err = parsed.value.object.get("error") orelse return error.MissingUnsupportedError;
            try std.testing.expectEqual(@as(i64, -32601), (err.object.get("code") orelse return error.MissingErrorCode).integer);
        }
        try request.respond("", .{ .status = .accepted, .keep_alive = false });
    }

    fn post(self: *InitSsePeer, expected_method: []const u8) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedPost;
        const bytes = try readBody(&request, 4096);
        defer allocator.free(bytes);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(expected_method, (parsed.value.object.get("method") orelse return error.MissingPostMethod).string);
        if (std.mem.eql(u8, expected_method, "not-supported")) {
            const id = (parsed.value.object.get("id") orelse return error.MissingUnsupportedCallId).integer;
            const response_body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32601,\"message\":\"method not found\"}}}}", .{id});
            defer allocator.free(response_body);
            try request.respond(response_body, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
        } else {
            try request.respond("", .{ .status = .accepted, .keep_alive = false });
        }
    }

    fn serve(self: *InitSsePeer) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedInitialize;
        const init_bytes = try readBody(&request, 4096);
        defer allocator.free(init_bytes);
        const init_json = try std.json.parseFromSlice(std.json.Value, allocator, init_bytes, .{});
        defer init_json.deinit();
        try std.testing.expectEqualStrings("initialize", (init_json.value.object.get("method") orelse return error.MissingInitializeMethod).string);
        var body_buffer: [256]u8 = undefined;
        var body = try request.respondStreaming(&body_buffer, .{ .respond_options = .{
            .keep_alive = false,
            .extra_headers = &.{ .{ .name = "content-type", .value = "text/event-stream" }, .{ .name = "MCP-Session-Id", .value = "init-sse-session" } },
        } });
        try body.writer.writeAll("data: {\"jsonrpc\":\"2.0\",\"id\":\"srv-ping\",\"method\":\"ping\"}\n\n");
        try body.writer.flush();
        try body.flush();
        try self.streaming.putOne(self.io, 1);
        _ = try self.release.getOne(self.io);

        try self.answer("srv-ping", "ping");
        try body.writer.writeAll("data: {\"jsonrpc\":\"2.0\",\"id\":\"srv-roots\",\"method\":\"roots/list\"}\n\n");
        try body.writer.flush();
        try body.flush();
        try self.answer("srv-roots", "roots/list");
        try body.writer.writeAll("data: {\"jsonrpc\":\"2.0\",\"id\":\"srv-unknown\",\"method\":\"not-supported\"}\n\n");
        try body.writer.flush();
        try body.flush();
        try self.answer("srv-unknown", "not-supported");
        try body.writer.writeAll("data: {\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"sse-init\",\"version\":\"1\"}}}\n\n");
        try body.writer.flush();
        try body.end();
        try self.post("notifications/initialized");
        try self.post("not-supported");
    }
};

const ConcurrentPeer = struct {
    io: Io,
    server: *Io.net.Server,

    const PendingCall = struct { stream: Io.net.Stream, upstream_id: i64, name: []const u8 };

    fn post(self: *ConcurrentPeer, expected_method: []const u8, initialize: bool) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedRequest;
        var session_seen = false;
        var protocol_seen = false;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("same-id-session", header.value);
                session_seen = true;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                protocol_seen = true;
            }
        }
        if (initialize) {
            try std.testing.expect(!session_seen and !protocol_seen);
        } else {
            try std.testing.expect(session_seen and protocol_seen);
        }
        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(expected_method, (parsed.value.object.get("method") orelse return error.MissingMethod).string);
        if (initialize) {
            try request.respond("{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"concurrent\",\"version\":\"1\"}}}", .{
                .keep_alive = false,
                .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "MCP-Session-Id", .value = "same-id-session" } },
            });
        } else {
            try request.respond("", .{ .status = .accepted, .keep_alive = false });
        }
    }

    fn receiveCall(self: *ConcurrentPeer) !PendingCall {
        const stream = try self.server.accept(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedCall;
        var checked: u8 = 0;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("same-id-session", header.value);
                checked |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                checked |= 2;
            }
        }
        try std.testing.expectEqual(@as(u8, 3), checked);
        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("tools/call", (parsed.value.object.get("method") orelse return error.MissingCallMethod).string);
        const id = (parsed.value.object.get("id") orelse return error.MissingUpstreamId).integer;
        const name = (parsed.value.object.get("params") orelse return error.MissingParams).object.get("name") orelse return error.MissingCallName;
        return .{ .stream = stream, .upstream_id = id, .name = try allocator.dupe(u8, name.string) };
    }

    fn respond(self: *ConcurrentPeer, call: PendingCall) !void {
        defer call.stream.close(self.io);
        defer allocator.free(call.name);
        const body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"{s}\"}}}}", .{ call.upstream_id, call.name });
        defer allocator.free(body);
        const wire = try std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
        defer allocator.free(wire);
        var buffer: [1024]u8 = undefined;
        var writer = call.stream.writer(self.io, &buffer);
        try writer.interface.writeAll(wire);
        try writer.interface.flush();
    }

    fn serve(self: *ConcurrentPeer) !void {
        try self.post("initialize", true);
        try self.post("notifications/initialized", false);
        const first = try self.receiveCall();
        const second = try self.receiveCall();
        try self.respond(second);
        try self.respond(first);
    }
};

fn respondHttp(io: Io, stream: Io.net.Stream, body: []const u8) !void {
    const wire = try std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
    defer allocator.free(wire);
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(wire);
    try writer.interface.flush();
}

const DisconnectPeer = struct {
    io: Io,
    server: *Io.net.Server,
    call_seen: *Io.Queue(u8),
    cancel_seen: *Io.Queue(u8),

    const Call = struct { stream: Io.net.Stream, id: i64, name: []const u8 };

    fn receive(self: *DisconnectPeer) !Call {
        const stream = try self.server.accept(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedMcpPost;
        var checked: u8 = 0;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("cancel-session", header.value);
                checked |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                checked |= 2;
            }
        }
        try std.testing.expectEqual(@as(u8, 3), checked);
        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("tools/call", (parsed.value.object.get("method") orelse return error.MissingMethod).string);
        const id = (parsed.value.object.get("id") orelse return error.MissingCallId).integer;
        const params = parsed.value.object.get("params") orelse return error.MissingParams;
        const name = (params.object.get("name") orelse return error.MissingName).string;
        return .{ .stream = stream, .id = id, .name = try allocator.dupe(u8, name) };
    }

    fn initial(self: *DisconnectPeer, initialize: bool) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        const expected = if (initialize) "initialize" else "notifications/initialized";
        try std.testing.expectEqualStrings(expected, (parsed.value.object.get("method") orelse return error.MissingMethod).string);
        if (initialize) {
            try request.respond("{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"cancel\",\"version\":\"1\"}}}", .{
                .keep_alive = false,
                .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "MCP-Session-Id", .value = "cancel-session" } },
            });
        } else try request.respond("", .{ .status = .accepted, .keep_alive = false });
    }

    fn cancellation(self: *DisconnectPeer, expected_id: i64) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedCancelPost;
        var checked: u8 = 0;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("cancel-session", header.value);
                checked |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                checked |= 2;
            }
        }
        try std.testing.expectEqual(@as(u8, 3), checked);
        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("notifications/cancelled", (parsed.value.object.get("method") orelse return error.MissingCancelMethod).string);
        const params = parsed.value.object.get("params") orelse return error.MissingCancelParams;
        try std.testing.expectEqual(expected_id, (params.object.get("requestId") orelse return error.MissingCancelRequestId).integer);
        try request.respond("", .{ .status = .accepted, .keep_alive = false });
        try self.cancel_seen.putOne(self.io, 1);
    }

    fn serve(self: *DisconnectPeer) !void {
        try self.initial(true);
        try self.initial(false);
        const dropped = try self.receive();
        defer allocator.free(dropped.name);
        if (!std.mem.eql(u8, dropped.name, "drop")) return error.UnexpectedDroppedCall;
        var header_buffer: [256]u8 = undefined;
        var header_writer = dropped.stream.writer(self.io, &header_buffer);
        try header_writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\nMCP-Session-Id: cancel-session\r\n\r\n");
        try header_writer.interface.flush();
        try self.call_seen.putOne(self.io, 1);
        try self.cancellation(dropped.id);
        const late = try std.fmt.allocPrint(allocator, "data: {{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"late\"}}}}\n\n", .{dropped.id});
        defer allocator.free(late);
        const chunk = try std.fmt.allocPrint(allocator, "{x}\r\n{s}\r\n", .{ late.len, late });
        defer allocator.free(chunk);
        header_writer.interface.writeAll(chunk) catch {};
        header_writer.interface.flush() catch {};
        header_writer.interface.writeAll("0\r\n\r\n") catch {};
        header_writer.interface.flush() catch {};
        dropped.stream.close(self.io);

        const survivor = try self.receive();
        defer allocator.free(survivor.name);
        defer survivor.stream.close(self.io);
        if (!std.mem.eql(u8, survivor.name, "survivor")) return error.UnexpectedSurvivorCall;
        const response_body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"survivor\"}}}}", .{survivor.id});
        defer allocator.free(response_body);
        try respondHttp(self.io, survivor.stream, response_body);
    }
};

test "mcp HTTP CLI disconnect cancels only its call and late reply cannot reach a same-ID survivor" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-cancel");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    const url_command = try std.json.Stringify.valueAlloc(allocator, &.{ "/bin/echo", url }, .{});
    defer allocator.free(url_command);
    try env.put("M8_MCP_url", url_command);
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    const argv: []const []const u8 = &.{ options.launcher, "mcp", "stream" };
    var owner = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .ignore, .stderr = .pipe });
    defer stopOwner(io, &owner);
    try owner.stdin.?.writeStreamingAll(io, endpoint);
    owner.stdin.?.close(io);
    owner.stdin = null;

    var call_seen_storage: [1]u8 = undefined;
    var cancel_seen_storage: [1]u8 = undefined;
    var call_seen: Io.Queue(u8) = .init(&call_seen_storage);
    defer call_seen.close(io);
    var cancel_seen: Io.Queue(u8) = .init(&cancel_seen_storage);
    defer cancel_seen.close(io);
    var peer: DisconnectPeer = .{ .io = io, .server = &server, .call_seen = &call_seen, .cancel_seen = &cancel_seen };
    var peer_task = try io.concurrent(DisconnectPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const local = try Io.net.UnixAddress.init(endpoint);
    var dropped = try connect(io, local);
    try send(io, dropped, "{\"jsonrpc\":\"2.0\",\"id\":\"same-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"drop\"}}");
    _ = try call_seen.getOne(io);
    dropped.close(io);
    _ = try cancel_seen.getOne(io);

    var survivor = try connect(io, local);
    defer survivor.close(io);
    try send(io, survivor, "{\"jsonrpc\":\"2.0\",\"id\":\"same-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"survivor\"}}");
    const survivor_reply = try response(io, survivor);
    defer survivor_reply.deinit();
    try std.testing.expectEqualStrings("same-id", (survivor_reply.value.object.get("id") orelse return error.MissingSurvivorId).string);
    const result = survivor_reply.value.object.get("result") orelse return error.MissingSurvivorResult;
    try std.testing.expectEqualStrings("survivor", (result.object.get("which") orelse return error.MissingSurvivorWhich).string);
    try peer_task.await(io);
}

test "mcp HTTP CLI isolates concurrent local clients sharing an ID across reversed replies" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-same-id");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    const url_command = try std.json.Stringify.valueAlloc(allocator, &.{ "/bin/echo", url }, .{});
    defer allocator.free(url_command);
    try env.put("M8_MCP_url", url_command);
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");

    const argv: []const []const u8 = &.{ options.launcher, "mcp", "stream" };
    var owner = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .ignore, .stderr = .pipe });
    defer stopOwner(io, &owner);
    try owner.stdin.?.writeStreamingAll(io, endpoint);
    owner.stdin.?.close(io);
    owner.stdin = null;
    var peer: ConcurrentPeer = .{ .io = io, .server = &server };
    var peer_task = try io.concurrent(ConcurrentPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};

    const local = try Io.net.UnixAddress.init(endpoint);
    var first = try connect(io, local);
    defer first.close(io);
    var second = try connect(io, local);
    defer second.close(io);
    try send(io, first, "{\"jsonrpc\":\"2.0\",\"id\":\"same-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"first\"}}");
    try send(io, second, "{\"jsonrpc\":\"2.0\",\"id\":\"same-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"second\"}}");
    const first_reply = try response(io, first);
    defer first_reply.deinit();
    const second_reply = try response(io, second);
    defer second_reply.deinit();
    try std.testing.expectEqualStrings("same-id", (first_reply.value.object.get("id") orelse return error.MissingFirstId).string);
    try std.testing.expectEqualStrings("same-id", (second_reply.value.object.get("id") orelse return error.MissingSecondId).string);
    const first_result = first_reply.value.object.get("result") orelse return error.MissingFirstResult;
    const second_result = second_reply.value.object.get("result") orelse return error.MissingSecondResult;
    try std.testing.expectEqualStrings("first", (first_result.object.get("which") orelse return error.MissingFirstWhich).string);
    try std.testing.expectEqualStrings("second", (second_result.object.get("which") orelse return error.MissingSecondWhich).string);
    try peer_task.await(io);
}

test "mcp HTTP CLI routes local barrier requests and answers initialize SSE server requests" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-init-sse");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", "/tmp/tool-temp");
    try env.put("M8_MOB_DIR", "/tmp/mob root");
    const url_command = try std.json.Stringify.valueAlloc(allocator, &.{ "/bin/echo", url }, .{});
    defer allocator.free(url_command);
    try env.put("M8_MCP_url", url_command);
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");

    const argv: []const []const u8 = &.{ options.launcher, "mcp", "stream" };
    var owner = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .ignore, .stderr = .pipe });
    defer stopOwner(io, &owner);
    try owner.stdin.?.writeStreamingAll(io, endpoint);
    owner.stdin.?.close(io);
    owner.stdin = null;

    var streaming_storage: [1]u8 = undefined;
    var release_storage: [1]u8 = undefined;
    var streaming: Io.Queue(u8) = .init(&streaming_storage);
    defer streaming.close(io);
    var release: Io.Queue(u8) = .init(&release_storage);
    defer release.close(io);
    var peer: InitSsePeer = .{ .io = io, .server = &server, .streaming = &streaming, .release = &release };
    var peer_task = try io.concurrent(InitSsePeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    _ = try streaming.getOne(io);

    const local = try Io.net.UnixAddress.init(endpoint);
    var ping = try connect(io, local);
    defer ping.close(io);
    try send(io, ping, "{\"jsonrpc\":\"2.0\",\"id\":\"local-ping\",\"method\":\"ping\"}");
    var unsupported = try connect(io, local);
    defer unsupported.close(io);
    try send(io, unsupported, "{\"jsonrpc\":\"2.0\",\"id\":\"local-unknown\",\"method\":\"not-supported\"}");
    try release.putOne(io, 1);

    const ping_reply = try response(io, ping);
    defer ping_reply.deinit();
    try std.testing.expectEqualStrings("local-ping", (ping_reply.value.object.get("id") orelse return error.MissingLocalPingId).string);
    try std.testing.expect((ping_reply.value.object.get("result") orelse return error.MissingLocalPingResult) == .object);
    const unsupported_reply = try response(io, unsupported);
    defer unsupported_reply.deinit();
    try std.testing.expectEqualStrings("local-unknown", (unsupported_reply.value.object.get("id") orelse return error.MissingUnsupportedId).string);
    const local_error = unsupported_reply.value.object.get("error") orelse return error.MissingLocalError;
    try std.testing.expectEqual(@as(i64, -32601), (local_error.object.get("code") orelse return error.MissingLocalErrorCode).integer);
    try peer_task.await(io);
}

test "mcp HTTP CLI initializes upstream and rewrites then restores client request ID" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-owner");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    const url_command = try std.json.Stringify.valueAlloc(allocator, &.{ "/bin/echo", url }, .{});
    defer allocator.free(url_command);
    try env.put("M8_MCP_url", url_command);
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");

    const argv: []const []const u8 = &.{ options.launcher, "mcp", "stream" };
    var owner = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .ignore, .stderr = .pipe });
    defer stopOwner(io, &owner);
    try owner.stdin.?.writeStreamingAll(io, endpoint);
    owner.stdin.?.close(io);
    owner.stdin = null;

    var peer: Peer = .{ .io = io, .server = &server };
    var peer_task = try io.concurrent(Peer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};

    const local = try Io.net.UnixAddress.init(endpoint);
    {
        var init_client = try connect(io, local);
        defer init_client.close(io);
        try send(io, init_client, "{\"jsonrpc\":\"2.0\",\"id\":\"local-init\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}");
        const init_reply = try response(io, init_client);
        defer init_reply.deinit();
        try std.testing.expectEqualStrings("local-init", (init_reply.value.object.get("id") orelse return error.MissingInitializeId).string);
        const initialized = init_reply.value.object.get("result") orelse return error.MissingInitializeResult;
        const server_info = initialized.object.get("serverInfo") orelse return error.MissingServerInfo;
        try std.testing.expectEqualStrings("fixture", (server_info.object.get("name") orelse return error.MissingServerName).string);
    }

    var call_client = try connect(io, local);
    defer call_client.close(io);
    try send(io, call_client, "{\"jsonrpc\":\"2.0\",\"id\":\"public-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"demo\"}}");
    const reply = try response(io, call_client);
    defer reply.deinit();
    try std.testing.expectEqualStrings("public-id", (reply.value.object.get("id") orelse return error.MissingClientId).string);
    const result = reply.value.object.get("result") orelse return error.MissingResult;
    try std.testing.expectEqualStrings("http-upstream", (result.object.get("which") orelse return error.MissingResultField).string);
}


const RecoveryPeer = struct {
    io: Io,
    server: *Io.net.Server,
    original_calls: usize = 0,

    const Step = enum { original_initialize, original_barrier, expired_call, recovery_initialize, recovery_barrier, future_call };

    fn exchange(self: *RecoveryPeer, step: Step) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedRecoveryRequest;

        const is_init = step == .original_initialize or step == .recovery_initialize;
        var checked_headers: u8 = 0;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                const expected_session = if (step == .recovery_barrier or step == .future_call) "recovery-session-2" else "recovery-session-1";
                try std.testing.expectEqualStrings(expected_session, header.value);
                checked_headers |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                checked_headers |= 2;
            }
        }
        if (is_init) {
            try std.testing.expectEqual(@as(u8, 0), checked_headers);
        } else {
            try std.testing.expectEqual(@as(u8, 3), checked_headers);
        }

        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        const message = parsed.value;
        const expected_method: []const u8 = switch (step) {
            .original_initialize, .recovery_initialize => "initialize",
            .original_barrier, .recovery_barrier => "notifications/initialized",
            .expired_call, .future_call => "tools/call",
        };
        try std.testing.expectEqualStrings(expected_method, (message.object.get("method") orelse return error.MissingRecoveryMethod).string);

        switch (step) {
            .original_initialize => try request.respond("{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{},\"resources\":{\"subscribe\":false}},\"serverInfo\":{\"name\":\"original-identity\",\"version\":\"1\"}}}", .{
                .keep_alive = false,
                .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "MCP-Session-Id", .value = "recovery-session-1" } },
            }),
            .recovery_initialize => try request.respond("{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"resources\":{\"subscribe\":false},\"tools\":{}},\"serverInfo\":{\"name\":\"replacement-identity\",\"version\":\"9\"}}}", .{
                .keep_alive = false,
                .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "MCP-Session-Id", .value = "recovery-session-2" } },
            }),
            .original_barrier, .recovery_barrier => try request.respond("", .{ .status = .accepted, .keep_alive = false }),
            .expired_call => {
                self.original_calls += 1;
                try std.testing.expectEqual(@as(usize, 1), self.original_calls);
                const params = message.object.get("params") orelse return error.MissingExpiredParams;
                try std.testing.expectEqualStrings("no-replay", (params.object.get("name") orelse return error.MissingExpiredName).string);
                try request.respond("", .{ .status = .not_found, .keep_alive = false });
            },
            .future_call => {
                const params = message.object.get("params") orelse return error.MissingFutureParams;
                try std.testing.expectEqualStrings("future", (params.object.get("name") orelse return error.MissingFutureName).string);
                const id = (message.object.get("id") orelse return error.MissingFutureUpstreamId).integer;
                const result = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"recovered\"}}}}", .{id});
                defer allocator.free(result);
                try request.respond(result, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
            },
        }
    }

    fn serve(self: *RecoveryPeer) !void {
        try self.exchange(.original_initialize);
        try self.exchange(.original_barrier);
        try self.exchange(.expired_call);
        try self.exchange(.recovery_initialize);
        try self.exchange(.recovery_barrier);
        try self.exchange(.future_call);
        try std.testing.expectEqual(@as(usize, 1), self.original_calls);
    }
};

test "mcp HTTP CLI expires a 404 call without replay and retains original profile on recovery" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-recovery");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    const url_command = try std.json.Stringify.valueAlloc(allocator, &.{ "/bin/echo", url }, .{});
    defer allocator.free(url_command);
    try env.put("M8_MCP_url", url_command);
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");

    const argv: []const []const u8 = &.{ options.launcher, "mcp", "stream" };
    var owner = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .ignore, .stderr = .pipe });
    defer stopOwner(io, &owner);
    try owner.stdin.?.writeStreamingAll(io, endpoint);
    owner.stdin.?.close(io);
    owner.stdin = null;
    var peer: RecoveryPeer = .{ .io = io, .server = &server };
    var peer_task = try io.concurrent(RecoveryPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};

    const local = try Io.net.UnixAddress.init(endpoint);
    var first_init_client = try connect(io, local);
    try send(io, first_init_client, "{\"jsonrpc\":\"2.0\",\"id\":\"init-before\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}");
    const first_init = try response(io, first_init_client);
    defer first_init.deinit();
    first_init_client.close(io);
    const first_profile = first_init.value.object.get("result") orelse return error.MissingInitialProfile;
    try std.testing.expectEqualStrings("original-identity", ((first_profile.object.get("serverInfo") orelse return error.MissingInitialServerInfo).object.get("name") orelse return error.MissingInitialServerName).string);

    var expired_client = try connect(io, local);
    try send(io, expired_client, "{\"jsonrpc\":\"2.0\",\"id\":\"uncertain\",\"method\":\"tools/call\",\"params\":{\"name\":\"no-replay\"}}");
    const expired_reply = try response(io, expired_client);
    defer expired_reply.deinit();
    expired_client.close(io);
    try std.testing.expectEqualStrings("uncertain", (expired_reply.value.object.get("id") orelse return error.MissingExpiredClientId).string);
    const expired_error = expired_reply.value.object.get("error") orelse return error.MissingExpiredClientError;
    try std.testing.expectEqual(@as(i64, -32603), (expired_error.object.get("code") orelse return error.MissingExpiredCode).integer);
    try std.testing.expectEqualStrings("upstream session expired; call outcome uncertain", (expired_error.object.get("message") orelse return error.MissingExpiredMessage).string);

    var recovery_init_client = try connect(io, local);
    try send(io, recovery_init_client, "{\"jsonrpc\":\"2.0\",\"id\":\"init-after\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}");
    const recovery_init = try response(io, recovery_init_client);
    defer recovery_init.deinit();
    recovery_init_client.close(io);
    const recovered_profile = recovery_init.value.object.get("result") orelse return error.MissingRecoveredProfile;
    try std.testing.expectEqualStrings("original-identity", ((recovered_profile.object.get("serverInfo") orelse return error.MissingRecoveredServerInfo).object.get("name") orelse return error.MissingRecoveredServerName).string);

    var future_client = try connect(io, local);
    defer future_client.close(io);
    try send(io, future_client, "{\"jsonrpc\":\"2.0\",\"id\":\"future-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"future\"}}");
    const future_reply = try response(io, future_client);
    defer future_reply.deinit();
    try std.testing.expectEqualStrings("future-id", (future_reply.value.object.get("id") orelse return error.MissingFutureClientId).string);
    const future_result = future_reply.value.object.get("result") orelse return error.MissingFutureResult;
    try std.testing.expectEqualStrings("recovered", (future_result.object.get("which") orelse return error.MissingFutureWhich).string);
    try peer_task.await(io);
}


const LargeResultPeer = struct {
    io: Io,
    server: *Io.net.Server,
    large_written: *Io.Queue(u8),

    fn post(self: *LargeResultPeer, expected_method: []const u8, init: bool) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedLargePeerPost;
        var headers = request.iterateHeaders();
        var checked: u8 = 0;
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("large-session", header.value);
                checked |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                checked |= 2;
            }
        }
        if (init) try std.testing.expectEqual(@as(u8, 0), checked) else try std.testing.expectEqual(@as(u8, 3), checked);
        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(expected_method, (parsed.value.object.get("method") orelse return error.MissingLargePeerMethod).string);
        if (init) {
            try request.respond("{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"large\",\"version\":\"1\"}}}", .{
                .keep_alive = false,
                .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "MCP-Session-Id", .value = "large-session" } },
            });
        } else try request.respond("", .{ .status = .accepted, .keep_alive = false });
    }

    fn call(self: *LargeResultPeer, expected_name: []const u8, large: bool) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/mcp")) return error.UnexpectedLargeCall;
        var checked: u8 = 0;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("large-session", header.value);
                checked |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                checked |= 2;
            }
        }
        try std.testing.expectEqual(@as(u8, 3), checked);
        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("tools/call", (parsed.value.object.get("method") orelse return error.MissingToolCall).string);
        const params = parsed.value.object.get("params") orelse return error.MissingLargeParams;
        try std.testing.expectEqualStrings(expected_name, (params.object.get("name") orelse return error.MissingLargeName).string);
        const id = (parsed.value.object.get("id") orelse return error.MissingLargeUpstreamId).integer;
        if (large) {
            const value = try allocator.alloc(u8, 8 * 1024 * 1024);
            defer allocator.free(value);
            @memset(value, 'x');
            const response_body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"large\":\"{s}\"}}}}", .{ id, value });
            defer allocator.free(response_body);
            try request.respond(response_body, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
            while (true) {
                _ = reader.interface.takeByte() catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                return error.UnexpectedClientDataAfterResponse;
            }
            try self.large_written.putOne(self.io, 1);
        } else {
            const response_body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"{s}\"}}}}", .{ id, expected_name });
            defer allocator.free(response_body);
            try request.respond(response_body, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
        }
    }

    fn serve(self: *LargeResultPeer) !void {
        try self.post("initialize", true);
        try self.post("notifications/initialized", false);
        try self.call("slow", true);
        try self.call("independent", false);
        try self.call("survivor", false);
    }
};

test "mcp HTTP CLI keeps ping and tool calls live while a large result has no downstream reader" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-large-result");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    const url_command = try std.json.Stringify.valueAlloc(allocator, &.{ "/bin/echo", url }, .{});
    defer allocator.free(url_command);
    try env.put("M8_MCP_url", url_command);
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    const argv: []const []const u8 = &.{ options.launcher, "mcp", "stream" };
    var owner = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .ignore, .stderr = .pipe });
    defer stopOwner(io, &owner);
    try owner.stdin.?.writeStreamingAll(io, endpoint);
    owner.stdin.?.close(io);
    owner.stdin = null;

    var large_written_storage: [1]u8 = undefined;
    var large_written: Io.Queue(u8) = .init(&large_written_storage);
    defer large_written.close(io);
    var peer: LargeResultPeer = .{ .io = io, .server = &server, .large_written = &large_written };
    var peer_task = try io.concurrent(LargeResultPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const local = try Io.net.UnixAddress.init(endpoint);
    var slow = try connect(io, local);
    try send(io, slow, "{\"jsonrpc\":\"2.0\",\"id\":\"slow-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"slow\"}}");
    _ = try large_written.getOne(io);
    var slow_poll = [_]std.posix.pollfd{.{ .fd = slow.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const readable = try std.posix.poll(&slow_poll, 3000);
    try std.testing.expectEqual(@as(usize, 1), readable);
    try std.testing.expect(slow_poll[0].revents & std.posix.POLL.IN != 0);

    var ping = try connect(io, local);
    defer ping.close(io);
    try send(io, ping, "{\"jsonrpc\":\"2.0\",\"id\":\"independent-ping\",\"method\":\"ping\"}");
    const ping_reply = try response(io, ping);
    defer ping_reply.deinit();
    try std.testing.expectEqualStrings("independent-ping", (ping_reply.value.object.get("id") orelse return error.MissingIndependentPingId).string);

    var independent = try connect(io, local);
    defer independent.close(io);
    try send(io, independent, "{\"jsonrpc\":\"2.0\",\"id\":\"independent-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"independent\"}}");
    const independent_reply = try response(io, independent);
    defer independent_reply.deinit();
    try std.testing.expectEqualStrings("independent-id", (independent_reply.value.object.get("id") orelse return error.MissingIndependentId).string);
    const independent_result = independent_reply.value.object.get("result") orelse return error.MissingIndependentResult;
    try std.testing.expectEqualStrings("independent", (independent_result.object.get("which") orelse return error.MissingIndependentWhich).string);
    slow.close(io);

    var survivor = try connect(io, local);
    defer survivor.close(io);
    try send(io, survivor, "{\"jsonrpc\":\"2.0\",\"id\":\"survivor-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"survivor\"}}");
    const survivor_reply = try response(io, survivor);
    defer survivor_reply.deinit();
    try std.testing.expectEqualStrings("survivor-id", (survivor_reply.value.object.get("id") orelse return error.MissingLargeSurvivorId).string);
    const survivor_result = survivor_reply.value.object.get("result") orelse return error.MissingLargeSurvivorResult;
    try std.testing.expectEqualStrings("survivor", (survivor_result.object.get("which") orelse return error.MissingLargeSurvivorWhich).string);
    try peer_task.await(io);
}


const DeletePeer = struct {
    io: Io,
    server: *Io.net.Server,
    ready: *Io.Queue(u8),
    status: std.http.Status,

    fn serve(self: *DeletePeer) !void {
        const init_stream = try self.server.accept(self.io);
        defer init_stream.close(self.io);
        var init_read_buffer: [4096]u8 = undefined;
        var init_reader = init_stream.reader(self.io, &init_read_buffer);
        var init_write_buffer: [2048]u8 = undefined;
        var init_writer = init_stream.writer(self.io, &init_write_buffer);
        var init_http = std.http.Server.init(&init_reader.interface, &init_writer.interface);
        var init_request = try init_http.receiveHead();
        if (init_request.head.method != .POST or !std.mem.eql(u8, init_request.head.target, "/mcp")) return error.UnexpectedDeleteInit;
        var init_body_buffer: [256]u8 = undefined;
        const init_body_reader = init_request.readerExpectNone(&init_body_buffer);
        const init_body = try init_body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(init_body);
        const init_json = try std.json.parseFromSlice(std.json.Value, allocator, init_body, .{});
        defer init_json.deinit();
        try std.testing.expectEqualStrings("initialize", (init_json.value.object.get("method") orelse return error.MissingDeleteInitialize).string);
        try init_request.respond("{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"delete\",\"version\":\"1\"}}}", .{
            .keep_alive = false,
            .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "MCP-Session-Id", .value = "delete-session" } },
        });

        const barrier_stream = try self.server.accept(self.io);
        defer barrier_stream.close(self.io);
        var barrier_read_buffer: [4096]u8 = undefined;
        var barrier_reader = barrier_stream.reader(self.io, &barrier_read_buffer);
        var barrier_write_buffer: [2048]u8 = undefined;
        var barrier_writer = barrier_stream.writer(self.io, &barrier_write_buffer);
        var barrier_http = std.http.Server.init(&barrier_reader.interface, &barrier_writer.interface);
        var barrier_request = try barrier_http.receiveHead();
        if (barrier_request.head.method != .POST or !std.mem.eql(u8, barrier_request.head.target, "/mcp")) return error.UnexpectedDeleteBarrier;
        var barrier_headers = barrier_request.iterateHeaders();
        var barrier_checked: u8 = 0;
        while (barrier_headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("delete-session", header.value);
                barrier_checked |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                barrier_checked |= 2;
            }
        }
        try std.testing.expectEqual(@as(u8, 3), barrier_checked);
        var barrier_body_buffer: [256]u8 = undefined;
        const barrier_body_reader = barrier_request.readerExpectNone(&barrier_body_buffer);
        const barrier_body = try barrier_body_reader.allocRemaining(allocator, .limited(4096));
        defer allocator.free(barrier_body);
        const barrier_json = try std.json.parseFromSlice(std.json.Value, allocator, barrier_body, .{});
        defer barrier_json.deinit();
        try std.testing.expectEqualStrings("notifications/initialized", (barrier_json.value.object.get("method") orelse return error.MissingDeleteBarrierMethod).string);
        try barrier_request.respond("", .{ .status = .accepted, .keep_alive = false });
        try self.ready.putOne(self.io, 1);

        const delete_stream = try self.server.accept(self.io);
        defer delete_stream.close(self.io);
        var delete_read_buffer: [4096]u8 = undefined;
        var delete_reader = delete_stream.reader(self.io, &delete_read_buffer);
        var delete_write_buffer: [2048]u8 = undefined;
        var delete_writer = delete_stream.writer(self.io, &delete_write_buffer);
        var delete_http = std.http.Server.init(&delete_reader.interface, &delete_writer.interface);
        var delete_request = try delete_http.receiveHead();
        if (delete_request.head.method != .DELETE or !std.mem.eql(u8, delete_request.head.target, "/mcp")) return error.UnexpectedDelete;
        var delete_headers = delete_request.iterateHeaders();
        var delete_checked: u8 = 0;
        while (delete_headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("delete-session", header.value);
                delete_checked |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                delete_checked |= 2;
            }
        }
        try std.testing.expectEqual(@as(u8, 3), delete_checked);
        try delete_request.respond("", .{ .status = self.status, .keep_alive = false });
    }
};

fn gracefulDeleteCase(io: Io, status: std.http.Status) !void {
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-delete");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    const url_command = try std.json.Stringify.valueAlloc(allocator, &.{ "/bin/echo", url }, .{});
    defer allocator.free(url_command);
    try env.put("M8_MCP_url", url_command);
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    const argv: []const []const u8 = &.{ options.launcher, "mcp", "stream" };
    var owner = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer stopOwner(io, &owner);
    try owner.stdin.?.writeStreamingAll(io, endpoint);
    owner.stdin.?.close(io);
    owner.stdin = null;

    var ready_storage: [1]u8 = undefined;
    var ready: Io.Queue(u8) = .init(&ready_storage);
    defer ready.close(io);
    var peer: DeletePeer = .{ .io = io, .server = &server, .ready = &ready, .status = status };
    var peer_task = try io.concurrent(DeletePeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    _ = try ready.getOne(io);
    const local = try Io.net.UnixAddress.init(endpoint);
    var ping = try connect(io, local);
    defer ping.close(io);
    try send(io, ping, "{\"jsonrpc\":\"2.0\",\"id\":\"shutdown-ready\",\"method\":\"ping\"}");
    const ping_reply = try response(io, ping);
    defer ping_reply.deinit();
    try std.testing.expectEqualStrings("shutdown-ready", (ping_reply.value.object.get("id") orelse return error.MissingShutdownPingId).string);

    try std.posix.kill(owner.id.?, .TERM);
    try peer_task.await(io);
    const term = try owner.wait(io);
    try std.testing.expect(term == .exited);
    try std.testing.expectEqual(@as(u8, 143), term.exited);
}

test "mcp HTTP CLI graceful SIGTERM DELETE accepts 204 and expired 404" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    try gracefulDeleteCase(io, .no_content);
    try gracefulDeleteCase(io, .not_found);
}


fn expectPublicCallError(io: Io, address: Io.net.UnixAddress, id: []const u8, name: []const u8) !void {
    var client = try connect(io, address);
    defer client.close(io);
    const request = try std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .method = "tools/call", .params = .{ .name = name } }, .{});
    defer allocator.free(request);
    try send(io, client, request);
    const reply = try response(io, client);
    defer reply.deinit();
    try std.testing.expectEqualStrings(id, (reply.value.object.get("id") orelse return error.MissingFailedCallId).string);
    const err = reply.value.object.get("error") orelse return error.MissingFailedCallError;
    try std.testing.expectEqual(@as(i64, -32603), (err.object.get("code") orelse return error.MissingFailedCallCode).integer);
}

const SseFailurePeer = struct {
    io: Io,
    server: *Io.net.Server,

    fn call(self: *SseFailurePeer, expected_name: []const u8, result_kind: enum { malformed, wrong_id, good }) !void {
        var incoming = try receiveHttp(self.io, self.server, "sse-failure-session", null);
        defer incoming.deinit(self.io);
        try std.testing.expectEqualStrings("tools/call", try rpcMethod(incoming.parsed.value));
        try std.testing.expectEqualStrings(expected_name, try rpcCallName(incoming.parsed.value));
        if (result_kind == .malformed) {
            try incoming.respond(self.io, "200 OK", "text/event-stream", null, "data: {not-json}\r\n\r\n");
        } else if (result_kind == .wrong_id) {
            try incoming.respond(self.io, "200 OK", "text/event-stream", null, "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":\"unrelated\",\"result\":{}}\r\n\r\n");
        } else {
            const body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"future\"}}}}", .{try rpcId(incoming.parsed.value)});
            defer allocator.free(body);
            try incoming.respond(self.io, "200 OK", "application/json", null, body);
        }
    }

    fn serve(self: *SseFailurePeer) !void {
        try httpHandshake(self.io, self.server, "sse-failure-session", null);
        try self.call("malformed", .malformed);
        try self.call("wrong-id", .wrong_id);
        try self.call("future", .good);
    }
};

test "mcp HTTP CLI rejects malformed SSE and wrong JSON-RPC IDs without replay" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-sse-errors");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env = try httpEnv(root, url, null, "3");
    defer env.deinit();
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    var owner = try startHttpOwner(io, &env, endpoint);
    defer stopOwner(io, &owner);
    var peer: SseFailurePeer = .{ .io = io, .server = &server };
    var peer_task = try io.concurrent(SseFailurePeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const address = try Io.net.UnixAddress.init(endpoint);
    try expectPublicCallError(io, address, "malformed-id", "malformed");
    try expectPublicCallError(io, address, "wrong-id", "wrong-id");
    var future = try connect(io, address);
    defer future.close(io);
    try send(io, future, "{\"jsonrpc\":\"2.0\",\"id\":\"after-sse-errors\",\"method\":\"tools/call\",\"params\":{\"name\":\"future\"}}");
    const reply = try response(io, future);
    defer reply.deinit();
    try std.testing.expectEqualStrings("after-sse-errors", (reply.value.object.get("id") orelse return error.MissingAfterSseId).string);
    try std.testing.expectEqualStrings("future", (reply.value.object.get("result") orelse return error.MissingAfterSseResult).object.get("which").?.string);
    try peer_task.await(io);
}

const TerminalPeer = struct {
    io: Io,
    server: *Io.net.Server,
    mode: enum { dropped, timeout },
    seen: *Io.Queue(u8),
    release: *Io.Queue(u8),
    failed_calls: usize = 0,

    fn cancellation(self: *TerminalPeer, request_id: i64) !void {
        var incoming = try receiveHttp(self.io, self.server, "terminal-session", null);
        defer incoming.deinit(self.io);
        try std.testing.expectEqualStrings("notifications/cancelled", try rpcMethod(incoming.parsed.value));
        const params = incoming.parsed.value.object.get("params") orelse return error.MissingTerminalCancelParams;
        try std.testing.expectEqual(request_id, (params.object.get("requestId") orelse return error.MissingTerminalCancelId).integer);
        try incoming.respond(self.io, "202 Accepted", null, null, "");
    }

    fn serve(self: *TerminalPeer) !void {
        try httpHandshake(self.io, self.server, "terminal-session", null);
        var failed_upstream_id: i64 = 0;
        {
            var failed = try receiveHttp(self.io, self.server, "terminal-session", null);
            defer failed.deinit(self.io);
            try std.testing.expectEqualStrings("tools/call", try rpcMethod(failed.parsed.value));
            const expected_name = if (self.mode == .dropped) "drop" else "timeout";
            try std.testing.expectEqualStrings(expected_name, try rpcCallName(failed.parsed.value));
            failed_upstream_id = try rpcId(failed.parsed.value);
            self.failed_calls += 1;
            try self.seen.putOne(self.io, 1);
            if (self.mode == .timeout) {
                _ = try self.release.getOne(self.io);
                const late = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"late\":true}}}}", .{failed_upstream_id});
                defer allocator.free(late);
                failed.respond(self.io, "200 OK", "application/json", null, late) catch {};
            }
            try std.testing.expectEqual(@as(usize, 1), self.failed_calls);
        }

        var future = try receiveHttp(self.io, self.server, "terminal-session", null);
        if (std.mem.eql(u8, try rpcMethod(future.parsed.value), "notifications/cancelled")) {
            const params = future.parsed.value.object.get("params") orelse return error.MissingTerminalCancelParams;
            try std.testing.expectEqual(failed_upstream_id, (params.object.get("requestId") orelse return error.MissingTerminalCancelId).integer);
            try future.respond(self.io, "202 Accepted", null, null, "");
            future.deinit(self.io);
            future = try receiveHttp(self.io, self.server, "terminal-session", null);
        }
        defer future.deinit(self.io);
        try std.testing.expectEqualStrings("tools/call", try rpcMethod(future.parsed.value));
        try std.testing.expectEqualStrings("future", try rpcCallName(future.parsed.value));
        const body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"future\"}}}}", .{try rpcId(future.parsed.value)});
        defer allocator.free(body);
        try future.respond(self.io, "200 OK", "application/json", null, body);
    }
};

fn runTerminalHttpCase(io: Io, mode: @FieldType(TerminalPeer, "mode")) !void {
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-terminal");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env = try httpEnv(root, url, null, "1");
    defer env.deinit();
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    var owner = try startHttpOwner(io, &env, endpoint);
    defer stopOwner(io, &owner);
    var seen_storage: [1]u8 = undefined;
    var release_storage: [1]u8 = undefined;
    var seen: Io.Queue(u8) = .init(&seen_storage);
    defer seen.close(io);
    var release: Io.Queue(u8) = .init(&release_storage);
    defer release.close(io);
    var peer: TerminalPeer = .{ .io = io, .server = &server, .mode = mode, .seen = &seen, .release = &release };
    var peer_task = try io.concurrent(TerminalPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const address = try Io.net.UnixAddress.init(endpoint);
    var failed_client = try connect(io, address);
    try send(io, failed_client, if (mode == .dropped)
        "{\"jsonrpc\":\"2.0\",\"id\":\"drop-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"drop\"}}"
    else
        "{\"jsonrpc\":\"2.0\",\"id\":\"timeout-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"timeout\"}}");
    _ = try seen.getOne(io);
    const failed_id = if (mode == .dropped) "drop-id" else "timeout-id";
    if (mode == .dropped) {
        const failed_reply = try response(io, failed_client);
        defer failed_reply.deinit();
        try std.testing.expectEqualStrings(failed_id, (failed_reply.value.object.get("id") orelse return error.MissingTerminalId).string);
        try std.testing.expect(failed_reply.value.object.get("error") != null);
    } else {
        if (response(io, failed_client)) |failed_reply| {
            defer failed_reply.deinit();
            try std.testing.expectEqualStrings(failed_id, (failed_reply.value.object.get("id") orelse return error.MissingTerminalId).string);
            try std.testing.expect(failed_reply.value.object.get("error") != null);
        } else |err| {
            try std.testing.expectEqual(error.EndOfStream, err);
        }
    }
    failed_client.close(io);
    if (mode == .timeout) try release.putOne(io, 1);

    var future = try connect(io, address);
    defer future.close(io);
    try send(io, future, "{\"jsonrpc\":\"2.0\",\"id\":\"terminal-survivor\",\"method\":\"tools/call\",\"params\":{\"name\":\"future\"}}");
    const future_reply = try response(io, future);
    defer future_reply.deinit();
    try std.testing.expectEqualStrings("terminal-survivor", (future_reply.value.object.get("id") orelse return error.MissingTerminalSurvivorId).string);
    try std.testing.expectEqualStrings("future", (future_reply.value.object.get("result") orelse return error.MissingTerminalSurvivorResult).object.get("which").?.string);
    try peer_task.await(io);
}

test "mcp HTTP CLI times out and drops calls without replay before a survivor" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    try runTerminalHttpCase(io, .dropped);
    try runTerminalHttpCase(io, .timeout);
}

const LargePayloadPeer = struct {
    io: Io,
    server: *Io.net.Server,
    expected: []const u8,

    fn serve(self: *LargePayloadPeer) !void {
        try httpHandshake(self.io, self.server, "large-payload-session", null);
        var incoming = try receiveHttp(self.io, self.server, "large-payload-session", null);
        defer incoming.deinit(self.io);
        try std.testing.expectEqualStrings("tools/call", try rpcMethod(incoming.parsed.value));
        const params = incoming.parsed.value.object.get("params") orelse return error.MissingLargeHttpParams;
        try std.testing.expectEqualStrings("large", (params.object.get("name") orelse return error.MissingLargeHttpName).string);
        try std.testing.expectEqualStrings(self.expected, (params.object.get("payload") orelse return error.MissingLargeHttpPayload).string);
        const body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"payloadBytes\":{d},\"exact\":true}}}}", .{ try rpcId(incoming.parsed.value), self.expected.len });
        defer allocator.free(body);
        try incoming.respond(self.io, "200 OK", "application/json", null, body);
    }
};

test "mcp HTTP CLI preserves large quoted multiline UTF-8 tool arguments exactly" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-large-payload");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const unit = "line one\nquote: \"snowman ☃ and emoji 😀\"\n";
    const repeat_count = @divTrunc(256 * 1024 + unit.len - 1, unit.len);
    const payload = try allocator.alloc(u8, repeat_count * unit.len);
    defer allocator.free(payload);
    for (0..repeat_count) |index| @memcpy(payload[index * unit.len ..][0..unit.len], unit);

    const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env = try httpEnv(root, url, null, "5");
    defer env.deinit();
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    var owner = try startHttpOwner(io, &env, endpoint);
    defer stopOwner(io, &owner);
    var peer: LargePayloadPeer = .{ .io = io, .server = &server, .expected = payload };
    var peer_task = try io.concurrent(LargePayloadPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const address = try Io.net.UnixAddress.init(endpoint);
    var client = try connect(io, address);
    defer client.close(io);
    const request = try std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = "large-payload", .method = "tools/call", .params = .{ .name = "large", .payload = payload } }, .{});
    defer allocator.free(request);
    try send(io, client, request);
    const reply = try response(io, client);
    defer reply.deinit();
    try std.testing.expectEqualStrings("large-payload", (reply.value.object.get("id") orelse return error.MissingLargePayloadId).string);
    const result = reply.value.object.get("result") orelse return error.MissingLargePayloadResult;
    try std.testing.expectEqual(@as(i64, @intCast(payload.len)), (result.object.get("payloadBytes") orelse return error.MissingLargePayloadBytes).integer);
    try std.testing.expect((result.object.get("exact") orelse return error.MissingLargePayloadExact).bool);
    try peer_task.await(io);
}


const PublicHttpPeer = struct {
    io: Io,
    server: *Io.net.Server,
    mode: enum { service_unavailable, fragmented_sse, server_request_sse },

    fn expectCall(incoming: IncomingHttp, name: []const u8) !i64 {
        try std.testing.expectEqualStrings("tools/call", try rpcMethod(incoming.parsed.value));
        try std.testing.expectEqualStrings(name, try rpcCallName(incoming.parsed.value));
        return rpcId(incoming.parsed.value);
    }

    fn serve(self: *PublicHttpPeer) !void {
        const session = switch (self.mode) {
            .service_unavailable => "http-503-session",
            .fragmented_sse => "fragmented-sse-session",
            .server_request_sse => "call-sse-server-request-session",
        };
        try httpHandshake(self.io, self.server, session, null);
        switch (self.mode) {
            .service_unavailable => {
                {
                    var failed = try receiveHttp(self.io, self.server, session, null);
                    defer failed.deinit(self.io);
                    _ = try expectCall(failed, "unavailable");
                    try failed.respond(self.io, "503 Service Unavailable", null, null, "");
                }
                var future = try receiveHttp(self.io, self.server, session, null);
                defer future.deinit(self.io);
                try std.testing.expectEqualStrings("future", try rpcCallName(future.parsed.value));
                const body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"future-after-503\"}}}}", .{try rpcId(future.parsed.value)});
                defer allocator.free(body);
                try future.respond(self.io, "200 OK", "application/json", null, body);
            },
            .fragmented_sse => {
                var call = try receiveHttp(self.io, self.server, session, null);
                defer call.deinit(self.io);
                const id = try expectCall(call, "sse");
                const unrelated = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":999,\"result\":{\"unrelated\":true}}\r\n\r\n";
                const comment = ": valid keepalive\r\n\r\n";
                const final = try std.fmt.allocPrint(allocator, "event: message\r\ndata: {{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"fragmented-sse\"}}}}\r\n\r\n", .{id});
                defer allocator.free(final);
                try fragmentedResponse(self.io, call, session, &.{ unrelated, comment, "event: message\r\n", "data: ", final[std.mem.indexOf(u8, final, "data: ").? + 6 ..] });
            },
            .server_request_sse => {
                var call = try receiveHttp(self.io, self.server, session, null);
                defer call.deinit(self.io);
                const id = try expectCall(call, "server-request");
                const server_request = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":\"during-call-ping\",\"method\":\"ping\"}\r\n\r\n";
                const final = try std.fmt.allocPrint(allocator, "data: {{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"which\":\"call-server-request-answered\"}}}}\r\n\r\n", .{id});
                defer allocator.free(final);
                try fragmentedResponseHeaders(self.io, call, session, server_request.len + final.len);
                var call_writer_storage: [1024]u8 = undefined;
                var call_writer = call.stream.writer(self.io, &call_writer_storage);
                try call_writer.interface.writeAll(server_request);
                try call_writer.interface.flush();
                var answer = try receiveHttp(self.io, self.server, session, null);
                defer answer.deinit(self.io);
                try std.testing.expectEqualStrings("during-call-ping", (answer.parsed.value.object.get("id") orelse return error.MissingCallPingId).string);
                try std.testing.expect((answer.parsed.value.object.get("result") orelse return error.MissingCallPingResult) == .object);
                try std.testing.expect(answer.parsed.value.object.get("error") == null);
                try answer.respond(self.io, "202 Accepted", null, null, "");
                call_writer.interface.writeAll(final) catch {};
                call_writer.interface.flush() catch {};
            },
        }
    }
};

fn fragmentedResponseHeaders(io: Io, call: IncomingHttp, session: []const u8, body_length: usize) !void {
    const headers = try std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nMCP-Session-Id: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ session, body_length });
    defer allocator.free(headers);
    var buffer: [1024]u8 = undefined;
    var writer = call.stream.writer(io, &buffer);
    try writer.interface.writeAll(headers);
    try writer.interface.flush();
}

fn fragmentedResponse(io: Io, call: IncomingHttp, session: []const u8, chunks: []const []const u8) !void {
    var length: usize = 0;
    for (chunks) |chunk| length += chunk.len;
    try fragmentedResponseHeaders(io, call, session, length);
    var buffer: [2048]u8 = undefined;
    var writer = call.stream.writer(io, &buffer);
    for (chunks) |chunk| {
        try writer.interface.writeAll(chunk);
        try writer.interface.flush();
    }
}

fn runPublicHttpCase(io: Io, mode: @FieldType(PublicHttpPeer, "mode")) !void {
    const root = try @import("test_tmp.zig").make(allocator, io, "mcp-http-public-outcome");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env = try httpEnv(root, url, null, "3");
    defer env.deinit();
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/endpoint.sock", .{root});
    defer allocator.free(endpoint);
    var owner = try startHttpOwner(io, &env, endpoint);
    defer stopOwner(io, &owner);
    var peer: PublicHttpPeer = .{ .io = io, .server = &server, .mode = mode };
    var peer_task = try io.concurrent(PublicHttpPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const address = try Io.net.UnixAddress.init(endpoint);

    if (mode == .service_unavailable) {
        try expectPublicCallError(io, address, "unavailable-id", "unavailable");
        var future = try connect(io, address);
        defer future.close(io);
        try send(io, future, "{\"jsonrpc\":\"2.0\",\"id\":\"future-503\",\"method\":\"tools/call\",\"params\":{\"name\":\"future\"}}");
        const reply = try response(io, future);
        defer reply.deinit();
        try std.testing.expectEqualStrings("future-503", (reply.value.object.get("id") orelse return error.MissingFuture503Id).string);
        try std.testing.expectEqualStrings("future-after-503", (reply.value.object.get("result") orelse return error.MissingFuture503Result).object.get("which").?.string);
    } else {
        const method = if (mode == .fragmented_sse) "sse" else "server-request";
        var client = try connect(io, address);
        defer client.close(io);
        const request = try std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = "sse-cli", .method = "tools/call", .params = .{ .name = method } }, .{});
        defer allocator.free(request);
        try send(io, client, request);
        const reply = try response(io, client);
        defer reply.deinit();
        try std.testing.expectEqualStrings("sse-cli", (reply.value.object.get("id") orelse return error.MissingSseClientId).string);
        const expected = if (mode == .fragmented_sse) "fragmented-sse" else "call-server-request-answered";
        const result = reply.value.object.get("result") orelse return error.MissingSseResult;
        try std.testing.expectEqualStrings(expected, (result.object.get("which") orelse return error.MissingSseWhich).string);
    }
    try peer_task.await(io);
}

test "mcp HTTP CLI preserves errors and session after upstream HTTP 503" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    try runPublicHttpCase(std.testing.io, .service_unavailable);
}

test "mcp HTTP CLI accepts fragmented SSE with unrelated event before matching tool reply" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    try runPublicHttpCase(std.testing.io, .fragmented_sse);
}

test "mcp HTTP CLI answers server request during call SSE before final reply" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    try runPublicHttpCase(std.testing.io, .server_request_sse);
}


const McpRequestOutput = struct { term: std.process.Child.Term, stdout: []u8, stderr: []u8 };

fn writeRequestInput(io: Io, child: *std.process.Child, bytes: []const u8) !void {
    const stdin = child.stdin orelse return error.MissingMcpRequestStdin;
    try stdin.writeStreamingAll(io, bytes);
    stdin.close(io);
    child.stdin = null;
}

fn runMcpRequest(io: Io, env: *const std.process.Environ.Map, argv: []const []const u8) !McpRequestOutput {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .environ_map = env,
        .stdout_limit = .limited(8192),
        .stderr_limit = .limited(8192),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(8), .clock = .awake } },
    });
    return .{ .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
}

fn expectMcpRequest(output: McpRequestOutput, method: []const u8) !void {
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, output.term);
    try std.testing.expectEqualStrings("", output.stderr);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trimEnd(u8, output.stdout, "\r\n"), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(method, (parsed.value.object.get("fixtureMethod") orelse return error.MissingComposedFixtureMethod).string);
    const content = (parsed.value.object.get("content") orelse return error.MissingComposedFixtureContent).array.items;
    try std.testing.expectEqual(@as(usize, 1), content.len);
    try std.testing.expectEqualStrings("http-ok", (content[0].object.get("text") orelse return error.MissingComposedFixtureText).string);
}

fn respondMcpRequest(io: Io, incoming: *IncomingHttp) !void {
    const method = try rpcMethod(incoming.parsed.value);
    const result = try std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = incoming.parsed.value.object.get("id") orelse return error.MissingMcpRequestId,
        .result = .{ .content = .{.{ .type = "text", .text = "http-ok" }}, .fixtureMethod = method },
    }, .{});
    defer allocator.free(result);
    try incoming.respond(io, "200 OK", "application/json", null, result);
}

const ServiceCompositionPeer = struct {
    io: Io,
    server: *Io.net.Server,
    large_payload: []const u8,

    fn serve(self: *ServiceCompositionPeer) !void {
        try httpHandshake(self.io, self.server, "composed-http-session", "offline-fixture-token");
        for (0..2) |_| {
            var incoming = try receiveHttp(self.io, self.server, "composed-http-session", "offline-fixture-token");
            defer incoming.deinit(self.io);
            try std.testing.expectEqualStrings("fixture/json", try rpcMethod(incoming.parsed.value));
            const body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"http-ok\"}}],\"fixtureMethod\":\"fixture/json\"}}}}", .{try rpcId(incoming.parsed.value)});
            defer allocator.free(body);
            try incoming.respond(self.io, "200 OK", "application/json", null, body);
        }

        var slow = try receiveHttp(self.io, self.server, "composed-http-session", "offline-fixture-token");
        defer slow.deinit(self.io);
        var fast = try receiveHttp(self.io, self.server, "composed-http-session", "offline-fixture-token");
        defer fast.deinit(self.io);
        const slow_method = try rpcMethod(slow.parsed.value);
        const fast_method = try rpcMethod(fast.parsed.value);
        try std.testing.expect((std.mem.eql(u8, slow_method, "fixture/delay-0.35") and std.mem.eql(u8, fast_method, "fixture/delay-0.05")) or
            (std.mem.eql(u8, slow_method, "fixture/delay-0.05") and std.mem.eql(u8, fast_method, "fixture/delay-0.35")));
        try std.testing.expect(try rpcId(slow.parsed.value) != try rpcId(fast.parsed.value));
        try respondMcpRequest(self.io, &fast);
        try respondMcpRequest(self.io, &slow);

        var large = try receiveHttp(self.io, self.server, "composed-http-session", "offline-fixture-token");
        defer large.deinit(self.io);
        try std.testing.expectEqualStrings("fixture/large", try rpcMethod(large.parsed.value));
        const params = large.parsed.value.object.get("params") orelse return error.MissingComposedLargeParams;
        const payload = (params.object.get("payload") orelse return error.MissingComposedLargePayload).string;
        try std.testing.expectEqualStrings(self.large_payload, payload);
        const echo = try std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = large.parsed.value.object.get("id") orelse return error.MissingComposedLargeId, .result = .{ .payload = payload } }, .{});
        defer allocator.free(echo);
        try large.respond(self.io, "200 OK", "application/json", null, echo);

        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .DELETE or !std.mem.eql(u8, request.head.target, "/mcp")) return error.ExpectedServiceStopDelete;
        var session: ?[]const u8 = null;
        var protocol: ?[]const u8 = null;
        var authorization: ?[]const u8 = null;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) session = header.value else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) protocol = header.value else if (std.ascii.eqlIgnoreCase(header.name, "Authorization")) authorization = header.value;
        }
        try std.testing.expectEqualStrings("composed-http-session", session orelse return error.MissingDeleteSession);
        try std.testing.expectEqualStrings("2025-03-26", protocol orelse return error.MissingDeleteProtocol);
        try std.testing.expectEqualStrings("Bearer offline-fixture-token", authorization orelse return error.MissingDeleteAuthorization);
        try request.respond("", .{ .status = .ok, .keep_alive = false });
    }
};

test "mcp HTTP CLI composes request through service connect and service stop sends authenticated DELETE" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const bind = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://{f}/mcp", .{server.socket.address});
    defer allocator.free(url);
    var env = try httpEnv(root, url, "offline-fixture-token", "5");
    defer env.deinit();
    try env.put("M8_MOB_DIR", root);
    const large_unit = "line one\nquote: \"snowman ☃ and emoji 😀\"\n";
    const large_repeats = @divTrunc(256 * 1024 + large_unit.len - 1, large_unit.len);
    const large_payload = try allocator.alloc(u8, large_repeats * large_unit.len);
    defer allocator.free(large_payload);
    for (0..large_repeats) |index| @memcpy(large_payload[index * large_unit.len ..][0..large_unit.len], large_unit);

    var peer: ServiceCompositionPeer = .{ .io = io, .server = &server, .large_payload = large_payload };
    var peer_task = try io.concurrent(ServiceCompositionPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const connector: []const []const u8 = &.{ options.launcher, "mcp", "request", "fixture/json", "--", options.launcher, "service", "connect", "remote", "h", "--", options.launcher, "mcp", "stream" };
    for (0..2) |_| {
        const result = try std.process.run(allocator, io, .{ .argv = connector, .environ_map = &env, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096), .timeout = .{ .duration = .{ .raw = .fromSeconds(8), .clock = .awake } } });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trimEnd(u8, result.stdout, "\r\n"), .{});
        defer parsed.deinit();
        const items = (parsed.value.object.get("content") orelse return error.MissingComposedContent).array.items;
        try std.testing.expectEqual(@as(usize, 1), items.len);
        try std.testing.expectEqualStrings("http-ok", (items[0].object.get("text") orelse return error.MissingComposedText).string);
        try std.testing.expectEqualStrings("fixture/json", (parsed.value.object.get("fixtureMethod") orelse return error.MissingComposedMethod).string);
    }

    const slow_call: []const []const u8 = &.{ options.launcher, "mcp", "request", "fixture/delay-0.35", "--", options.launcher, "service", "connect", "remote", "h", "--", options.launcher, "mcp", "stream" };
    const fast_call: []const []const u8 = &.{ options.launcher, "mcp", "request", "fixture/delay-0.05", "--", options.launcher, "service", "connect", "remote", "h", "--", options.launcher, "mcp", "stream" };
    var slow_task = try io.concurrent(runMcpRequest, .{ io, &env, slow_call });
    var fast_task = try io.concurrent(runMcpRequest, .{ io, &env, fast_call });
    const slow_result = try slow_task.await(io);
    defer allocator.free(slow_result.stdout);
    defer allocator.free(slow_result.stderr);
    const fast_result = try fast_task.await(io);
    defer allocator.free(fast_result.stdout);
    defer allocator.free(fast_result.stderr);
    try expectMcpRequest(slow_result, "fixture/delay-0.35");
    try expectMcpRequest(fast_result, "fixture/delay-0.05");

    const large_params = try std.json.Stringify.valueAlloc(allocator, .{ .payload = large_payload }, .{});
    defer allocator.free(large_params);
    const large_input = try std.fmt.allocPrint(allocator, "{s}\n", .{large_params});
    defer allocator.free(large_input);
    const large_call: []const []const u8 = &.{ options.launcher, "mcp", "request", "fixture/large", "--params", "-", "--", options.launcher, "service", "connect", "remote", "h", "--", options.launcher, "mcp", "stream" };
    var large_cli = try std.process.spawn(io, .{ .argv = large_call, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer large_cli.kill(io);
    var input_task = try io.concurrent(writeRequestInput, .{ io, &large_cli, large_input });
    var stdout_storage: [16384]u8 = undefined;
    var stdout_reader = large_cli.stdout.?.readerStreaming(io, &stdout_storage);
    const large_output = try stdout_reader.interface.allocRemaining(allocator, .limited(1024 * 1024));
    defer allocator.free(large_output);
    large_cli.stdout.?.close(io);
    large_cli.stdout = null;
    var stderr_storage: [1024]u8 = undefined;
    var stderr_reader = large_cli.stderr.?.readerStreaming(io, &stderr_storage);
    const large_stderr = try stderr_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(large_stderr);
    large_cli.stderr.?.close(io);
    large_cli.stderr = null;
    try input_task.await(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try large_cli.wait(io));
    try std.testing.expectEqualStrings("", large_stderr);
    const large_result = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trimEnd(u8, large_output, "\r\n"), .{});
    defer large_result.deinit();
    try std.testing.expectEqualStrings(large_payload, (large_result.value.object.get("payload") orelse return error.MissingComposedLargePayload).string);

    const stop_argv: []const []const u8 = &.{ options.launcher, "service", "stop", "remote", "h" };
    const stopped = try std.process.run(allocator, io, .{ .argv = stop_argv, .environ_map = &env, .stdout_limit = .limited(1024), .stderr_limit = .limited(1024), .timeout = .{ .duration = .{ .raw = .fromSeconds(8), .clock = .awake } } });
    defer allocator.free(stopped.stdout);
    defer allocator.free(stopped.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, stopped.term);
    try peer_task.await(io);
}
