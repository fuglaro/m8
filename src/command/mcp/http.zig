//! MCP Streamable HTTP transport. Configuration is supplied by the caller's
//! environment (normally populated by a value-returning command):
//! M8_MCP_url, M8_MCP_token, and M8_MCP_timeout (seconds, default 30).
const std = @import("std");
const api = @import("../../api.zig");
const build_options = @import("build_options");
const broker = @import("broker.zig");
const stdio = @import("stdio.zig");

const Config = struct { url: []const u8, token: ?[]const u8, timeout: u32, method: []const u8 = "POST", event_fd: c_int = -1 };
fn valueCommand(ctx: api.Ctx, name: []const u8, required: bool) !?[]const u8 {
    const raw = ctx.env.get(name) orelse return if (required) error.MissingValueCommand else null;
    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.arena, raw, .{});
    if (parsed.value != .array or parsed.value.array.items.len == 0) return error.InvalidValueCommand;
    const argv = try ctx.arena.alloc([]const u8, parsed.value.array.items.len);
    for (parsed.value.array.items, 0..) |item, i| {
        if (item != .string) return error.InvalidValueCommand;
        argv[i] = item.string;
    }
    const result = try std.process.run(ctx.arena, ctx.io, .{ .argv = argv, .environ_map = try api.childEnvironment(ctx.arena, ctx, ctx.extra_env) });
    switch (result.term) { .exited => |code| if (code != 0) return error.ValueCommandFailed, else => return error.ValueCommandFailed }
    const value = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (value.len == 0 and (required or std.mem.eql(u8, name, "M8_MCP_token"))) return error.EmptyValue;
    return value;
}

fn config(ctx: api.Ctx, args: []const []const u8) !Config {
    if (args.len != 0) return error.InvalidOption;
    const endpoint = (try valueCommand(ctx, "M8_MCP_url", true)).?;
    const token = try valueCommand(ctx, "M8_MCP_token", false);
    const timeout_text = try valueCommand(ctx, "M8_MCP_timeout", false);
    const timeout = if (timeout_text) |text| try std.fmt.parseInt(u32, text, 10) else 30;
    if (timeout == 0 or std.mem.indexOfAny(u8, token orelse "", "\r\n") != null) return error.InvalidConfiguration;
    const uri = try std.Uri.parse(endpoint);
    if ((!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) or uri.user != null or uri.password != null or endpoint.len == 0) return error.InvalidConfiguration;
    return .{ .url = endpoint, .token = token, .timeout = timeout };
}

const HttpReply = struct { body: []const u8, session: ?[]const u8 = null, protocol: ?[]const u8 = null, content_type: ?[]const u8 = null, status: u16 = 200 };

/// The stdio broker owns the local MCP session and its request routing. Its
/// upstream child is this executable's private HTTP transport mode.
pub fn run(ctx: api.Ctx, args: []const []const u8) !u8 {
    if (args.len != 0) return error.InvalidOption;
    const upstream = [_][]const u8{ "--", ctx.self, "mcp", "__http-transport" };
    return stdio.run(ctx, &upstream);
}

/// Private newline-RPC backend used only as the stdio broker's upstream child.
/// Session identifiers are retained for the lifetime of this process.
pub fn transport(ctx: api.Ctx) !u8 {
    const cfg = try config(ctx, &.{});
    return @import("http_driver.zig").run(ctx, cfg, exchange);
}

fn get(v: std.json.Value, key: []const u8) ?std.json.Value { return if (v == .object) v.object.get(key) else null; }

fn validSessionId(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| if (byte < 0x21 or byte > 0x7e) return false;
    return true;
}

fn validContentType(value: ?[]const u8) bool {
    const raw = value orelse return false;
    const media = std.mem.trim(u8, std.mem.sliceTo(raw, ';'), " \t");
    return std.ascii.eqlIgnoreCase(media, "application/json") or std.ascii.eqlIgnoreCase(media, "text/event-stream");
}

fn headerValue(head: std.http.Client.Response.Head, name: []const u8) ?[]const u8 {
    var iter = head.iterateHeaders();
    while (iter.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn configLine(a: std.mem.Allocator, text: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    try text.appendSlice(a, key);
    try text.appendSlice(a, " = ");
    try text.appendSlice(a, try std.json.Stringify.valueAlloc(a, value, .{}));
    try text.append(a, '\n');
}

fn exchange(ctx: api.Ctx, cfg: Config, payload: []const u8, session: ?[]const u8, protocol: ?[]const u8) !HttpReply {
    if ((!std.mem.eql(u8, cfg.method, "POST") and !std.mem.eql(u8, cfg.method, "DELETE")) or
        (session != null and !validSessionId(session.?)) or std.mem.indexOfAny(u8, protocol orelse "", "\r\n") != null) return error.InvalidSessionHeader;
    if (comptime build_options.no_curl_dep) return stdBackend(ctx, cfg, payload, session, protocol);
    // Configuration arrives on a pipe: neither Bearer credentials nor arbitrarily
    // large RPC parameters belong in process arguments or temporary files.
    var text: std.ArrayList(u8) = .empty;
    try configLine(ctx.arena, &text, "url", cfg.url);
    try configLine(ctx.arena, &text, "request", cfg.method);
    if (std.mem.eql(u8, cfg.method, "POST")) {
        try configLine(ctx.arena, &text, "header", "Content-Type: application/json");
        try configLine(ctx.arena, &text, "header", "Accept: application/json, text/event-stream");
        try configLine(ctx.arena, &text, "data-binary", payload);
    }
    if (cfg.token) |token| try configLine(ctx.arena, &text, "header", try std.fmt.allocPrint(ctx.arena, "Authorization: Bearer {s}", .{token}));
    if (session) |sid| try configLine(ctx.arena, &text, "header", try std.fmt.allocPrint(ctx.arena, "MCP-Session-Id: {s}", .{sid}));
    if (protocol) |version| try configLine(ctx.arena, &text, "header", try std.fmt.allocPrint(ctx.arena, "MCP-Protocol-Version: {s}", .{version}));
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ "curl", "--disable", "--silent", "--no-buffer", "--include", "--suppress-connect-headers", "--max-time", try std.fmt.allocPrint(ctx.arena, "{d}", .{cfg.timeout}), "--config", "-" },
        .environ_map = try api.childEnvironment(ctx.arena, ctx, ctx.extra_env),
        .stdin = .pipe, .stdout = .pipe, .stderr = .ignore,
    });
    defer child.kill(ctx.io);
    try child.stdin.?.writeStreamingAll(ctx.io, text.items);
    child.stdin.?.close(ctx.io);
    child.stdin = null;
    var storage: [8192]u8 = undefined;
    var file_reader = child.stdout.?.readerStreaming(ctx.io, &storage);
    const r = &file_reader.interface;
    var reply: HttpReply = .{ .body = "" };
    var line_buffer: std.ArrayList(u8) = .empty;
    while (true) {
        const status_line = (try takeLine(ctx.arena, r, &line_buffer)) orelse return error.InvalidHttpResponse;
        var parts = std.mem.tokenizeScalar(u8, status_line, ' ');
        const version = parts.next() orelse return error.InvalidHttpResponse;
        if (!std.mem.startsWith(u8, version, "HTTP/")) return error.InvalidHttpResponse;
        reply.status = try std.fmt.parseInt(u16, parts.next() orelse return error.InvalidHttpResponse, 10);
        while (try takeLine(ctx.arena, r, &line_buffer)) |line| {
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHttpResponse;
            const key = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(key, "MCP-Session-Id")) reply.session = try ctx.arena.dupe(u8, value);
            if (std.ascii.eqlIgnoreCase(key, "Content-Type")) reply.content_type = try ctx.arena.dupe(u8, value);
        }
        if (reply.status >= 200) break;
    }
    if (reply.session) |sid| if (!validSessionId(sid)) return error.InvalidSessionHeader;
    try checkStatus(cfg.method, session, reply.status, reply.content_type, payload, ctx.arena);
    if (std.mem.eql(u8, cfg.method, "DELETE") or reply.status == 202 or reply.status == 204) return reply;
    reply.body = try readResponse(ctx, cfg, r, reply.content_type.?, payload);
    return reply;
}

fn stdBackend(ctx: api.Ctx, cfg: Config, payload: []const u8, session: ?[]const u8, protocol: ?[]const u8) !HttpReply {
    var client: std.http.Client = .{ .allocator = ctx.arena, .io = ctx.io };
    defer client.deinit();
    var headers: std.ArrayList(std.http.Header) = .empty;
    if (std.mem.eql(u8, cfg.method, "POST")) try headers.appendSlice(ctx.arena, &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept", .value = "application/json, text/event-stream" },
    });
    if (cfg.token) |token| try headers.append(ctx.arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(ctx.arena, "Bearer {s}", .{token}) });
    if (session) |sid| try headers.append(ctx.arena, .{ .name = "MCP-Session-Id", .value = sid });
    if (protocol) |version| try headers.append(ctx.arena, .{ .name = "MCP-Protocol-Version", .value = version });
    const method: std.http.Method = if (std.mem.eql(u8, cfg.method, "POST")) .POST else .DELETE;
    var request = try client.request(method, try std.Uri.parse(cfg.url), .{ .redirect_behavior = .not_allowed, .extra_headers = headers.items });
    defer request.deinit();
    if (method == .POST) {
        request.transfer_encoding = .{ .content_length = payload.len };
        try request.sendBodyComplete(@constCast(payload));
    } else {
        request.transfer_encoding = .{ .content_length = 0 };
        try request.sendBodyComplete("");
    }
    var redirect_buffer: [0]u8 = .{};
    var response = try request.receiveHead(&redirect_buffer);
    const status: u16 = @intFromEnum(response.head.status);
    const sid = headerValue(response.head, "MCP-Session-Id");
    var reply: HttpReply = .{ .body = "", .status = status, .session = if (sid) |s| try ctx.arena.dupe(u8, s) else null };
    if (reply.session) |value| if (!validSessionId(value)) return error.InvalidSessionHeader;
    try checkStatus(cfg.method, session, status, response.head.content_type, payload, ctx.arena);
    if (std.mem.eql(u8, cfg.method, "DELETE")) return reply;
    if (status == 202 or status == 204) return reply;
    reply.content_type = try ctx.arena.dupe(u8, response.head.content_type.?);
    var storage: [8192]u8 = undefined;
    reply.body = try readResponse(ctx, cfg, response.reader(&storage), reply.content_type.?, payload);
    return reply;
}

fn checkStatus(method: []const u8, session: ?[]const u8, status: u16, content_type: ?[]const u8, payload: []const u8, a: std.mem.Allocator) !void {
    if (std.mem.eql(u8, method, "DELETE")) {
        if (status == 200 or status == 202 or status == 204 or status == 405) return;
        return error.HttpStatusFailure;
    }
    if (session != null and status == 404) return error.SessionExpired;
    if (status == 202 or status == 204) {
        const request = try broker.validEnvelope(a, payload);
        if (get(request, "method") != null and get(request, "id") != null) return error.MissingHttpResponse;
        return;
    }
    if (status != 200) return error.HttpStatusFailure;
    if (!validContentType(content_type)) return error.InvalidContentType;
}

fn takeLine(a: std.mem.Allocator, r: *std.Io.Reader, buffer: *std.ArrayList(u8)) !?[]const u8 {
    buffer.clearRetainingCapacity();
    while (true) {
        const byte = r.takeByte() catch |err| switch (err) {
            error.EndOfStream => return if (buffer.items.len == 0) null else std.mem.trimEnd(u8, buffer.items, "\r"),
            else => return err,
        };
        if (byte == '\n') return std.mem.trimEnd(u8, buffer.items, "\r");
        try buffer.append(a, byte);
    }
}

fn readResponse(ctx: api.Ctx, cfg: Config, r: *std.Io.Reader, content_type: []const u8, payload: []const u8) ![]const u8 {
    const media = std.mem.trim(u8, std.mem.sliceTo(content_type, ';'), " \t");
    if (std.ascii.eqlIgnoreCase(media, "application/json")) {
        const raw = try r.allocRemaining(ctx.arena, .unlimited);
        const envelope = try broker.validEnvelope(ctx.arena, raw);
        const outgoing = try broker.validEnvelope(ctx.arena, payload);
        if (get(outgoing, "method") != null) if (get(outgoing, "id")) |expected| {
            const received = get(envelope, "id") orelse return error.ResponseIdMismatch;
            if (get(envelope, "method") != null or !std.mem.eql(u8,
                try std.json.Stringify.valueAlloc(ctx.arena, expected, .{}),
                try std.json.Stringify.valueAlloc(ctx.arena, received, .{}))) return error.ResponseIdMismatch;
        };
        return std.json.Stringify.valueAlloc(ctx.arena, envelope, .{});
    }
    const outgoing = try broker.validEnvelope(ctx.arena, payload);
    const expected = if (get(outgoing, "method") != null) get(outgoing, "id") else null;
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(std.heap.page_allocator);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(std.heap.page_allocator);
    while (try takeLine(std.heap.page_allocator, r, &lines)) |line| {
        if (line.len != 0) {
            if (std.mem.startsWith(u8, line, "data:")) {
                if (data.items.len != 0) try data.append(std.heap.page_allocator, '\n');
                const value = line[5..];
                try data.appendSlice(std.heap.page_allocator, if (std.mem.startsWith(u8, value, " ")) value[1..] else value);
            }
            continue;
        }
        if (data.items.len == 0) continue;
        var event_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer event_arena.deinit();
        const a = event_arena.allocator();
        const envelope = try broker.validEnvelope(a, data.items);
        const encoded = try std.json.Stringify.valueAlloc(a, envelope, .{});
        if (expected) |id| {
            if (get(envelope, "method") == null) if (get(envelope, "id")) |received| {
                if (std.mem.eql(u8, try std.json.Stringify.valueAlloc(a, id, .{}), try std.json.Stringify.valueAlloc(a, received, .{}))) return ctx.arena.dupe(u8, encoded);
            };
        }
        // A server request may require a concurrent POST response before the
        // stream can yield its result. The driver forwards it immediately.
        if (cfg.event_fd >= 0) {
            const event = try std.json.Stringify.valueAlloc(a, .{ .event = encoded }, .{});
            try broker.writeFd(ctx.io, cfg.event_fd, event);
            try broker.writeFd(ctx.io, cfg.event_fd, "\n");
        }
        data.clearRetainingCapacity();
    }
    if (data.items.len != 0) return error.UnterminatedSseEvent;
    return if (expected != null) error.MissingHttpResponse else "";
}

test "HTTP session IDs use visible ASCII" {
    try std.testing.expect(validSessionId("session-123"));
    try std.testing.expect(!validSessionId(""));
    try std.testing.expect(!validSessionId("has space"));
    try std.testing.expect(!validSessionId("bad\rvalue"));
    try std.testing.expect(!validSessionId("\x7f"));
}

test "SSE handles CRLF multiline events and stops at its result without EOF" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    const cfg: Config = .{ .url = "http://fixture.invalid", .token = null, .timeout = 1 };
    var reader = std.Io.Reader.fixed(
        ": comment\r\nid: primer\r\ndata:\r\n\r\n" ++
        "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\r\ndata: \"id\":1,\"result\":{\"ok\":true}}\r\n\r\n" ++
        "this is deliberately not read"
    );
    const reply = try readResponse(ctx, cfg, &reader, "text/event-stream; charset=utf-8", "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":1}");
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}", reply);
    try std.testing.expectEqualStrings("this is deliberately not read", reader.buffered());
}

test "SSE failure does not invent a response and HTTP acceptance is notification-only" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    const cfg: Config = .{ .url = "http://fixture.invalid", .token = null, .timeout = 1 };
    const request = "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":1}";
    var wrong = std.Io.Reader.fixed("data: {\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{}}\n\n");
    try std.testing.expectError(error.MissingHttpResponse, readResponse(ctx, cfg, &wrong, "text/event-stream", request));
    var broken = std.Io.Reader.fixed("data: not-json\n\n");
    try std.testing.expectError(error.InvalidJson, readResponse(ctx, cfg, &broken, "text/event-stream", request));
    try std.testing.expectError(error.MissingHttpResponse, checkStatus("POST", null, 202, null, request, ctx.arena));
    try checkStatus("POST", null, 202, null, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", ctx.arena);
    try std.testing.expectError(error.HttpStatusFailure, checkStatus("POST", null, 401, null, request, ctx.arena));
    try std.testing.expectError(error.HttpStatusFailure, checkStatus("POST", null, 404, null, request, ctx.arena));
    try std.testing.expectError(error.SessionExpired, checkStatus("POST", "old-session", 404, null, request, ctx.arena));
    for ([_]u16{ 401, 403 }) |status| try std.testing.expectError(error.HttpStatusFailure, checkStatus("POST", "old-session", status, null, request, ctx.arena));
    try std.testing.expectError(error.InvalidContentType, checkStatus("POST", null, 200, "text/html", request, ctx.arena));
    try checkStatus("DELETE", null, 200, null, "", ctx.arena);
    try checkStatus("DELETE", null, 405, "text/plain", "", ctx.arena);
    try checkStatus("DELETE", null, 204, null, "", ctx.arena);
    try std.testing.expectError(error.HttpStatusFailure, checkStatus("DELETE", null, 500, null, "", ctx.arena));
}

test "MCP HTTP config executes argv values and rejects CLI configuration" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    try invocation.env.put("M8_MCP_url", "[\"/bin/sh\",\"-c\",\"printf 'https://example.invalid/mcp\\\\n'\"]");
    const cfg = try config(invocation.ctx(&.{}, null), &.{});
    try std.testing.expectEqualStrings("https://example.invalid/mcp", cfg.url);
    try std.testing.expectEqual(@as(u32, 30), cfg.timeout);
    try std.testing.expectError(error.InvalidOption, config(invocation.ctx(&.{}, null), &.{ "--url", "http://localhost" }));
    try invocation.env.put("M8_MCP_token", "[\"/usr/bin/true\"]");
    try std.testing.expectError(error.EmptyValue, config(invocation.ctx(&.{}, null), &.{}));
    try invocation.env.put("M8_MCP_token", "[\"/bin/sh\",\"-c\",\"exit 3\"]");
    try std.testing.expectError(error.ValueCommandFailed, config(invocation.ctx(&.{}, null), &.{}));
}
