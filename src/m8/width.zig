//! A content-width budget carried through pipes in COLUMNS. Each layer
//! reserves only its own framing; passing through a document costs nothing.
const std = @import("std");

pub fn remaining(columns: usize, padding: usize) usize {
    return @max(20, columns -| padding);
}

/// Prefer an inherited budget to terminal discovery: rediscovering the full
/// width in a nested wrapper would undo its parent's reservation. Zero,
/// missing, and malformed widths are unknown, not a twenty-column terminal.
pub fn reserve(arena: std.mem.Allocator, env: *std.process.Environ.Map, fallback: usize, padding: usize) !void {
    const inherited = if (env.get("COLUMNS")) |value| std.fmt.parseInt(usize, value, 10) catch 0 else 0;
    const columns = if (inherited > 0) inherited else fallback;
    if (columns == 0) return;
    try env.put("COLUMNS", try std.fmt.allocPrint(arena, "{d}", .{remaining(columns, padding)}));
}

test "width reservations compose and saturate at twenty" {
    try std.testing.expectEqual(@as(usize, 76), remaining(80, 4));
    try std.testing.expectEqual(@as(usize, 72), remaining(remaining(80, 4), 4));
    for ([_]usize{ 0, 1, 19, 20, 21 }) |columns|
        try std.testing.expectEqual(@as(usize, 20), remaining(columns, 4));
    try std.testing.expectEqual(@as(usize, 20), remaining(80, std.math.maxInt(usize)));
}

test "environment budgets survive wrappers and unknown widths stay unknown" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var env: std.process.Environ.Map = .init(arena);
    try reserve(arena, &env, 0, 4);
    try std.testing.expect(env.get("COLUMNS") == null);
    for ([_][]const u8{ "", "0", "bad", "-1", "999999999999999999999999999999999999" }) |value| {
        try env.put("COLUMNS", value);
        try reserve(arena, &env, 0, 4);
        try std.testing.expectEqualStrings(value, env.get("COLUMNS").?);
    }
    try reserve(arena, &env, 80, 4);
    try std.testing.expectEqualStrings("76", env.get("COLUMNS").?);
    try reserve(arena, &env, 200, 4);
    try std.testing.expectEqualStrings("72", env.get("COLUMNS").?);
    try env.put("COLUMNS", "1");
    try reserve(arena, &env, 80, 4);
    try std.testing.expectEqualStrings("20", env.get("COLUMNS").?);
}
