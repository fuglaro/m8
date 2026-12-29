const std = @import("std");

/// Sort bytewise name lists without instantiating Zig's larger general sort.
/// Heap sort keeps arbitrary directory/config listings O(n log n).
pub noinline fn names(items: [][]const u8) void {
    heap([]const u8, items, {}, lessNames);
}

fn lessNames(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Generic in-place heapsort. Kept out of line so different bytewise name
/// lists share one implementation across commands.
pub noinline fn heap(comptime T: type, items: []T, context: anytype, comptime less: fn (@TypeOf(context), T, T) bool) void {
    var start = items.len / 2;
    while (start > 0) {
        start -= 1;
        sift(T, items, start, items.len, context, less);
    }
    var end = items.len;
    while (end > 1) {
        end -= 1;
        std.mem.swap(T, &items[0], &items[end]);
        sift(T, items, 0, end, context, less);
    }
}

fn sift(comptime T: type, items: []T, initial: usize, end: usize, context: anytype, comptime less: fn (@TypeOf(context), T, T) bool) void {
    var root = initial;
    while (root < end / 2) {
        var child = root * 2 + 1;
        if (child + 1 < end and less(context, items[child], items[child + 1])) child += 1;
        if (!less(context, items[root], items[child])) return;
        std.mem.swap(T, &items[root], &items[child]);
        root = child;
    }
}

const TestItem = struct { key: u8, tag: u8 };

fn lessTestItem(_: void, a: TestItem, b: TestItem) bool {
    return a.key < b.key;
}

test "generic heapsort orders other item types" {
    var items = [_]TestItem{
        .{ .key = 4, .tag = 'd' },
        .{ .key = 1, .tag = 'a' },
        .{ .key = 3, .tag = 'c' },
        .{ .key = 2, .tag = 'b' },
    };
    heap(TestItem, &items, {}, lessTestItem);
    for (items, 0..) |item, i| try std.testing.expectEqual(@as(u8, @intCast(i + 1)), item.key);
}

test "name heapsort handles empty, duplicate and unordered names" {
    var empty: [0][]const u8 = .{};
    names(&empty);
    var values = [_][]const u8{ "z", "a", "b", "a", "m", "c" };
    names(&values);
    try std.testing.expectEqualSlices([]const u8, &.{ "a", "a", "b", "c", "m", "z" }, &values);
}
