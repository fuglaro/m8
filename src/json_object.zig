const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Collision = enum { reject, override };

pub fn copy(arena: Allocator, source: std.json.ObjectMap) !std.json.ObjectMap {
    var result: std.json.ObjectMap = .empty;
    var fields = source.iterator();
    while (fields.next()) |field| try result.put(arena, field.key_ptr.*, field.value_ptr.*);
    return result;
}

pub fn merge(
    arena: Allocator,
    left: std.json.ObjectMap,
    right: std.json.ObjectMap,
    collision: Collision,
    skip_key: ?[]const u8,
) !std.json.ObjectMap {
    var result = if (collision == .override) try copy(arena, left) else left;
    var fields = right.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        if (skip_key) |skip| if (std.mem.eql(u8, key, skip)) continue;
        const value = field.value_ptr.*;
        if (result.get(key)) |old| {
            if (old == .object and value == .object) {
                try result.put(arena, key, .{ .object = try merge(arena, old.object, value.object, collision, null) });
            } else switch (collision) {
                .reject => return error.ParameterCollision,
                .override => try result.put(arena, key, value),
            }
        } else try result.put(arena, key, value);
    }
    return result;
}
