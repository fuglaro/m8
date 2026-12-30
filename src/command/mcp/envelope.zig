//! Pure JSON-RPC envelope parsing and validation.
const std = @import("std");

/// Look up a JSON object member, returning null for non-objects or absent keys.
pub fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(key) else null;
}

/// Parse and validate a JSON-RPC 2.0 request or response envelope.
///
/// This module intentionally has no transport or service dependencies so it can
/// be used by both broker and HTTP response handling.
pub fn validEnvelope(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    const v = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
    if (v != .object) return error.InvalidEnvelope;
    const version = v.object.get("jsonrpc") orelse return error.InvalidEnvelope;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return error.InvalidEnvelope;
    if (v.object.get("id")) |id| switch (id) {
        .string, .integer, .float, .number_string, .null => {},
        else => return error.InvalidEnvelope,
    };
    if (v.object.get("method")) |method| {
        if (method != .string or v.object.contains("result") or v.object.contains("error")) return error.InvalidEnvelope;
        if (v.object.get("params")) |params| if (params != .object and params != .array) return error.InvalidEnvelope;
    } else {
        if (!v.object.contains("id") or v.object.contains("result") == v.object.contains("error")) return error.InvalidEnvelope;
        if (v.object.get("error")) |err| {
            if (err != .object) return error.InvalidEnvelope;
            const code = err.object.get("code") orelse return error.InvalidEnvelope;
            const message = err.object.get("message") orelse return error.InvalidEnvelope;
            if (code != .integer or message != .string) return error.InvalidEnvelope;
        }
    }
    return v;
}

test "valid JSON-RPC requests and notifications" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    const request = try validEnvelope(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"params\":{},\"id\":7}");
    try std.testing.expectEqualStrings("tools/list", request.object.get("method").?.string);
    try std.testing.expectEqual(@as(i64, 7), request.object.get("id").?.integer);

    const notification = try validEnvelope(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":[]}");
    try std.testing.expect(notification.object.get("id") == null);
}

test "valid JSON-RPC result and error responses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    const result = try validEnvelope(allocator, "{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{\"ok\":true}}");
    try std.testing.expect(result.object.get("result").? == .object);

    const failure = try validEnvelope(allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"request-1\",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}");
    const rpc_error = failure.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32601), rpc_error.get("code").?.integer);
    try std.testing.expectEqualStrings("Method not found", rpc_error.get("message").?.string);
}

test "malformed JSON-RPC envelopes are rejected" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();
    const malformed = [_][]const u8{
        "[]",
        "{}",
        "{\"jsonrpc\":\"1.0\",\"method\":\"ping\"}",
        "{\"jsonrpc\":2,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":{},\"result\":null}",
        "{\"jsonrpc\":\"2.0\",\"method\":7}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"params\":null}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"result\":null}",
        "{\"jsonrpc\":\"2.0\",\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null,\"error\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\"-1\",\"message\":\"bad\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-1}}",
    };
    for (malformed) |bytes| try std.testing.expectError(error.InvalidEnvelope, validEnvelope(allocator, bytes));
}

test "invalid JSON is distinguished from malformed envelopes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.InvalidJson, validEnvelope(arena_state.allocator(), "{not json"));
}

test "allocation failure remains OutOfMemory and arena releases parser allocations" {
    var backing: [1]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);
    var arena_state = std.heap.ArenaAllocator.init(fixed.allocator());
    defer arena_state.deinit();
    try std.testing.expectError(error.OutOfMemory, validEnvelope(arena_state.allocator(), "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":1}"));
}
