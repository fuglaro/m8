//! The documented resource tool is executable m8 in both public spellings.
const std = @import("std");
const doc = @import("m8/doc.zig");
const toolbox = @import("toolbox.zig");

test "MCP resource example parses in terminal and stored Markdown spellings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/examples/mcp-resource.md", allocator, .unlimited);

    var diagnostic: doc.Diagnostic = .{};
    const quote_start = (std.mem.indexOf(u8, source, "\n> * :runner::bash\n") orelse return error.StoredDefinitionMissing) + 1;
    var quoted: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, source[quote_start..], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, ">")) break;
        const inner = if (std.mem.startsWith(u8, line, "> ")) line[2..] else line[1..];
        try quoted.appendSlice(allocator, inner);
        try quoted.append(allocator, '\n');
    }
    const stored = try doc.parseMode(allocator, quoted.items, .md, &diagnostic);
    var stored_tool: ?doc.Record = null;
    for (stored) |record| {
        if (record.sigil == .tool and std.mem.eql(u8, record.value, "read-repo-file")) {
            stored_tool = record;
            break;
        }
    }
    const stored_record = stored_tool orelse return error.StoredMarkdownToolMissing;
    const stored_parsed = try toolbox.parse(allocator, .md, stored_record.value, stored_record.content orelse "");
    try std.testing.expectEqualStrings("read-repo-file", stored_parsed.name);
    try std.testing.expect(stored_parsed.command == .block);
    try std.testing.expectEqual(@as(usize, 1), stored_parsed.properties.len);
    try std.testing.expectEqualStrings("path", stored_parsed.properties[0].name);
    try std.testing.expect(std.mem.indexOf(u8, stored_record.content.?, "$__path__") != null);

    const fence_start = (std.mem.indexOf(u8, source, "```m8\n") orelse return error.TerminalDefinitionMissing) + "```m8\n".len;
    const fence_end = fence_start + (std.mem.indexOf(u8, source[fence_start..], "\n```") orelse return error.TerminalDefinitionUnclosed);
    const terminal_doc = try std.fmt.allocPrint(allocator, "{s}", .{source[fence_start..fence_end]});
    const terminal = try doc.parseMode(allocator, terminal_doc, .m8, &diagnostic);
    var terminal_tool: ?doc.Record = null;
    for (terminal) |record| {
        if (record.sigil == .tool and std.mem.eql(u8, record.value, "read-repo-file")) {
            terminal_tool = record;
            break;
        }
    }
    const terminal_record = terminal_tool orelse return error.TerminalToolMissing;
    const terminal_parsed = try toolbox.parse(allocator, .m8, terminal_record.value, terminal_record.content orelse "");
    try std.testing.expectEqualStrings("read-repo-file", terminal_parsed.name);
    try std.testing.expectEqual(@as(usize, 1), terminal_parsed.properties.len);
    try std.testing.expectEqualStrings("path", terminal_parsed.properties[0].name);
    try std.testing.expect(terminal_parsed.command == .block);
}
