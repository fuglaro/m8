//! Parsing for the bare-brain context notification directive.
const std = @import("std");

/// A valid directive's configured token threshold, in tokens. The authored
/// decimal is thousands of tokens; malformed spellings are not directives.
pub fn threshold(value: []const u8) ?u64 {
    const prefix = "//context>";
    if (!std.mem.startsWith(u8, value, prefix)) return null;
    const rest = value[prefix.len..];
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    const digits = rest[0..colon];
    if (digits.len == 0) return null;
    for (digits) |c| if (c < '0' or c > '9') return null;
    const thousands = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (thousands > std.math.maxInt(u64) / 1000) return null;
    if (rest[colon + 1 ..].len == 0) return null;
    return thousands * 1000;
}

/// The exact authored text following the threshold separator.
pub fn message(value: []const u8) ?[]const u8 {
    if (threshold(value) == null) return null;
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return null;
    return value[colon + 1 ..];
}

pub fn isDirective(r: anytype) bool {
    return r.sigil == .agent and r.content == null and threshold(r.value) != null;
}

test "context directive grammar and decimal-thousands threshold" {
    try std.testing.expectEqual(@as(?u64, 50_000), threshold("//context>50:[harness] Context is large; prepare handoff soon."));
    try std.testing.expectEqualStrings("[harness] Context is large; prepare handoff soon.", message("//context>50:[harness] Context is large; prepare handoff soon.").?);
    try std.testing.expectEqual(@as(?u64, 5_000_000), threshold("//context>5000:arbitrary text"));
    try std.testing.expect(threshold("//context>50:") == null);
    try std.testing.expect(threshold("//context>=50:[harness] no") == null);
    try std.testing.expect(threshold("//context>50x:[harness] no") == null);
    try std.testing.expect(threshold("//context>18446744073709551615:overflow") == null);
}
