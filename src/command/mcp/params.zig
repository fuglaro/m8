//! Ordered MCP parameter parsing and dotted-path updates.
const std = @import("std");

pub const Pair = struct { path: []const u8, value: std.json.Value };

pub fn validPath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '.' or path[path.len - 1] == '.') return false;
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |part| if (part.len == 0) return false;
    return true;
}

pub fn setPath(a: std.mem.Allocator, root: *std.json.ObjectMap, path: []const u8, value: std.json.Value) !void {
    if (!validPath(path)) return error.InvalidParameterPath;
    var parts = std.mem.splitScalar(u8, path, '.');
    var map = root;
    while (parts.next()) |part| {
        if (part.len == 0) return error.InvalidParameterPath;
        const last = parts.peek() == null;
        if (last) {
            try map.put(a, part, value);
        } else {
            const entry = try map.getOrPut(a, part);
            if (!entry.found_existing or entry.value_ptr.* != .object) entry.value_ptr.* = .{ .object = .empty };
            map = &entry.value_ptr.object;
        }
    }
}

/// Recursive dictionary update: incoming object keys update the existing map;
/// a non-object replaces the old value. This matches chained --params updates.
pub fn mergeObject(a: std.mem.Allocator, target: *std.json.ObjectMap, incoming: std.json.ObjectMap) !void {
    var it = incoming.iterator();
    while (it.next()) |entry| {
        if (target.getPtr(entry.key_ptr.*)) |prior| {
            if (prior.* == .object and entry.value_ptr.* == .object) {
                try mergeObject(a, &prior.object, entry.value_ptr.object);
                continue;
            }
        }
        try target.put(a, entry.key_ptr.*, entry.value_ptr.*);
    }
}

pub fn parse(a: std.mem.Allocator, base: ?[]const u8, pairs: []const Pair) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    if (base) |bytes| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
        if (v != .object) return error.ParametersMustBeObject;
        obj = v.object;
    }
    for (pairs) |p| try setPath(a, &obj, p.path, p.value);
    return .{ .object = obj };
}

pub fn jsonValue(a: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
}

test "JSON values and recursive base updates retain JSON types" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var value = try parse(a, "{\"object\":{\"keep\":1,\"replace\":2}}", &.{});
    try mergeObject(a, &value.object, (try jsonValue(a, "{\"object\":{\"replace\":3}}")).object);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("object").?.object.get("keep").?.integer);
    try std.testing.expectEqual(@as(i64, 3), value.object.get("object").?.object.get("replace").?.integer);
    try std.testing.expectEqualStrings("quoted string", (try jsonValue(a, "\"quoted string\"")).string);
    try std.testing.expect((try jsonValue(a, "null")) == .null);
    try std.testing.expectError(error.SyntaxError, jsonValue(a, "not-json"));
}

test "ordered dotted updates replace conflicts and preserve later children" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const pairs = [_]Pair{
        .{ .path = "nested", .value = .{ .integer = 2 } },
        .{ .path = "nested.child", .value = .{ .string = "later" } },
        .{ .path = "x.y", .value = .{ .integer = 1 } },
        .{ .path = "x", .value = .null },
    };
    var v = try parse(a, null, &pairs);
    try std.testing.expect(v.object.get("nested").? == .object);
    try std.testing.expect(v.object.get("x").? == .null);
    try std.testing.expect(!validPath(""));
    try std.testing.expect(!validPath("a..b"));
    try std.testing.expectError(error.InvalidParameterPath, setPath(a, &v.object, "a..b", .null));
    try std.testing.expectError(error.ParametersMustBeObject, parse(a, "[]", &.{}));
}
