//! Transport-independent HTTP response metadata and JSON/SSE reply parsing.
const std = @import("std");
const rpc_envelope = @import("envelope.zig");

pub const limit = 64 * 1024 * 1024;

/// Configuration shared with HTTP transports.
pub const Config = struct {
    url: []const u8,
    token: ?[]const u8,
    timeout: u32,
};

pub const Reply = struct {
    allocator: std.mem.Allocator,
    method: []const u8,
    expected_id: ?[]const u8 = null,
    sent_session: bool,
    body: std.ArrayList(u8) = .empty,
    line: std.ArrayList(u8) = .empty,
    event_data: std.ArrayList(u8) = .empty,
    events: std.ArrayList([]const u8) = .empty,
    final: ?[]const u8 = null,
    session: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    status: u16 = 0,
    complete: bool = false,
    sse: bool = false,
    received: usize = 0,

    pub fn init(allocator: std.mem.Allocator, payload: []const u8, method: []const u8, sent_session: bool) !Reply {
        var result: Reply = .{ .allocator = allocator, .method = method, .sent_session = sent_session };
        errdefer result.deinit();
        if (std.mem.eql(u8, method, "POST")) {
            const envelope = try rpc_envelope.validEnvelope(allocator, payload);
            if (get(envelope, "method") != null) if (get(envelope, "id")) |id| {
                result.expected_id = try std.json.Stringify.valueAlloc(allocator, id, .{});
            };
        }
        return result;
    }

    /// Set final HTTP metadata. Header parsing itself remains the transport's responsibility.
    pub fn begin(self: *Reply, status: u16, session: ?[]const u8, content_type: ?[]const u8) !void {
        if (self.status != 0) return error.InvalidHttpResponse;
        self.status = status;
        if (session) |sid| {
            if (!validSession(sid)) return error.InvalidSessionHeader;
            self.session = try self.allocator.dupe(u8, sid);
        }
        if (content_type) |ct| self.content_type = try self.allocator.dupe(u8, ct);
        try self.checkStatus();
        if (status == 202 or status == 204 or std.mem.eql(u8, self.method, "DELETE")) {
            self.complete = true;
            return;
        }
        if (!validContentType(self.content_type)) return error.InvalidContentType;
        const media = std.mem.trim(u8, std.mem.sliceTo(self.content_type.?, ';'), " \t");
        self.sse = std.ascii.eqlIgnoreCase(media, "text/event-stream");
    }

    /// Feed only response body bytes. SSE parsing is incremental and bounded cumulatively.
    pub fn feed(self: *Reply, bytes: []const u8, eof: bool) !void {
        if (self.complete) return;
        if (self.status == 0) return error.InvalidHttpResponse;
        if (bytes.len > limit -| self.received) return error.FrameLimit;
        self.received += bytes.len;
        if (self.sse) {
            for (bytes) |byte| {
                if (self.complete) break;
                try self.consumeSseByte(byte);
            }
        } else {
            try self.body.appendSlice(self.allocator, bytes);
            if (eof) try self.finishJson();
        }
        if (eof and !self.complete) {
            if (self.sse) {
                if (self.line.items.len != 0 or self.event_data.items.len != 0) return error.UnterminatedSseEvent;
                if (self.expected_id != null) return error.MissingHttpResponse;
                self.complete = true;
            }
        }
    }

    fn checkStatus(self: *Reply) !void {
        if (std.mem.eql(u8, self.method, "DELETE")) {
            if (self.status == 200 or self.status == 202 or self.status == 204 or self.status == 405) return;
            return error.HttpStatusFailure;
        }
        if (self.sent_session and self.status == 404) return error.SessionExpired;
        if (self.status == 202 or self.status == 204) {
            if (self.expected_id != null) return error.MissingHttpResponse;
            return;
        }
        if (self.status != 200) return error.HttpStatusFailure;
    }

    fn finishJson(self: *Reply) !void {
        const envelope = try rpc_envelope.validEnvelope(self.allocator, self.body.items);
        if (self.expected_id) |expected| {
            const received = get(envelope, "id") orelse return error.ResponseIdMismatch;
            if (get(envelope, "method") != null or !std.mem.eql(u8, expected, try std.json.Stringify.valueAlloc(self.allocator, received, .{}))) return error.ResponseIdMismatch;
        }
        self.final = try std.json.Stringify.valueAlloc(self.allocator, envelope, .{});
        self.complete = true;
    }

    fn consumeSseByte(self: *Reply, byte: u8) !void {
        if (byte != '\n') {
            try self.line.append(self.allocator, byte);
            return;
        }
        const text = std.mem.trimEnd(u8, self.line.items, "\r");
        if (text.len == 0) {
            if (self.event_data.items.len != 0) try self.finishEvent();
        } else if (std.mem.startsWith(u8, text, "data:")) {
            if (self.event_data.items.len != 0) try self.event_data.append(self.allocator, '\n');
            const value = text[5..];
            try self.event_data.appendSlice(self.allocator, if (std.mem.startsWith(u8, value, " ")) value[1..] else value);
        }
        self.line.clearRetainingCapacity();
    }

    fn finishEvent(self: *Reply) !void {
        const envelope = try rpc_envelope.validEnvelope(self.allocator, self.event_data.items);
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, envelope, .{});
        errdefer self.allocator.free(encoded);
        const is_response = get(envelope, "method") == null;
        if (self.expected_id) |expected| if (is_response) {
            const id = get(envelope, "id") orelse return error.ResponseIdMismatch;
            if (std.mem.eql(u8, expected, try std.json.Stringify.valueAlloc(self.allocator, id, .{}))) {
                self.final = encoded;
                self.complete = true;
                return;
            }
        };
        if (!is_response) try self.events.append(self.allocator, encoded) else self.allocator.free(encoded);
        self.event_data.clearRetainingCapacity();
    }

    pub fn deinit(self: *Reply) void {
        self.body.deinit(self.allocator);
        self.line.deinit(self.allocator);
        self.event_data.deinit(self.allocator);
        for (self.events.items) |event| self.allocator.free(event);
        self.events.deinit(self.allocator);
        if (self.expected_id) |value| self.allocator.free(value);
        if (self.final) |value| self.allocator.free(value);
        if (self.session) |value| self.allocator.free(value);
        if (self.content_type) |value| self.allocator.free(value);
        self.* = undefined;
    }
};

fn get(value: std.json.Value, key: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}
pub fn validSession(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| if (byte < 0x21 or byte > 0x7e) return false;
    return true;
}
fn validContentType(value: ?[]const u8) bool {
    const raw = value orelse return false;
    const media = std.mem.trim(u8, std.mem.sliceTo(raw, ';'), " \t");
    return std.ascii.eqlIgnoreCase(media, "application/json") or std.ascii.eqlIgnoreCase(media, "text/event-stream");
}

test "incremental SSE retains events and completes at matching response before EOF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Reply.init(a, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":1}", "POST", false);
    defer r.deinit();
    try r.begin(200, null, "text/event-stream");
    try r.feed("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}}\r\n\r\n", false);
    try std.testing.expectEqual(@as(usize, 1), r.events.items.len);
    try r.feed("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\r\n\r\n", false);
    try std.testing.expect(r.complete);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", r.final.?);
}

test "404 expires an outgoing session without a response session header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var r = try Reply.init(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":2}", "POST", true);
    defer r.deinit();
    try std.testing.expectError(error.SessionExpired, r.begin(404, null, null));
}

test "202 accepts notifications without an id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var r = try Reply.init(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", "POST", false);
    defer r.deinit();
    try r.begin(202, null, null);
    try std.testing.expect(r.complete);
}

test "SSE supports UTF-8 multiline data and ignores unrelated responses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Reply.init(a, "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":1}", "POST", false);
    defer r.deinit();
    try r.begin(200, null, "text/event-stream");
    try r.feed("data: {\"jsonrpc\":\"2.0\",\"id\":99,\n", false);
    try r.feed("data: \"result\":{\"text\":\"café\"}}\r\n\r\n", false);
    try r.feed("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n\r\n", false);
    try r.feed("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\r\n\r\n", false);
    try std.testing.expect(r.complete);
    try std.testing.expectEqual(@as(usize, 1), r.events.items.len);
}

test "fragmented JSON and interim-independent Reply body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Reply.init(a, "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":2}", "POST", false);
    defer r.deinit();
    try r.begin(200, null, "application/json");
    try r.feed("{\"jsonrpc\":\"2.0\",\"id\":2,", false);
    try r.feed("\"result\":{}}", true);
    try std.testing.expect(r.complete);
}

test "session headers accept only nonempty visible ASCII" {
    try std.testing.expect(validSession("!session-123~"));
    for ([_][]const u8{ "", "with space", "tab\t", "line\r\n", "nul\x00", "del\x7f", "café" }) |invalid| {
        try std.testing.expect(!validSession(invalid));
    }
}
