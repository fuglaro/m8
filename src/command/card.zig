//! A still, plain-terminal view of a ledger.

const std = @import("std");
const api = @import("../api.zig");
const cast = @import("cast.zig");
const testing = std.testing;

pub const command: api.Command = .{
    .name = "card",
    .summary = "render a ledger as a still SVG terminal",
    .takes = .nothing,
    .run = cast.runCard,
    .help = help,
};

fn help(ctx: api.Ctx, w: *std.Io.Writer) !void {
    _ = ctx;
    try w.writeAll(
        \\  m8 card ADDRESS [--size COLSxROWS] [--skip-snips]
        \\
        \\Reads a ledger on stdin and writes a still SVG of a plain terminal.
        \\Each 🙋 is shown as a command to ADDRESS; the final one is left unsent.
        \\
        \\  m8 say --no-send :games/zork | m8 encode | m8 card :games/zork >zork.svg
        \\
        \\OPTIONS:
        \\
        \\  --size COLSxROWS   terminal size (default: 80x24, minimum: 8x4).
        \\
        \\  --skip-snips       omit kept-aside thought records and the 🧠
        \\                     references naming where they went.
        \\
    );
}

test "card consumes supplied ledger through EOF, including terminal-marked input" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    for ([_]bool{ false, true }) |terminal| {
        var invocation = try Invocation.init();
        defer invocation.deinit();
        var input: std.Io.Reader = .fixed("▐ 🤖:\n│ HiddenPrelude\n▐ 🙋:\n│ SentQuestion\n▐ 🤖:\n│ VisibleReply\n▐ 🙋:\n│ UnsentDraft");
        var ctx = invocation.ctx(&.{":games/zork"}, &input);
        ctx.stdin_terminal = terminal;
        try testing.expectEqual(@as(u8, 0), try cast.runCard(ctx));
        const svg = invocation.out.written();
        try testing.expect(std.mem.startsWith(u8, svg, "<svg"));
        try testing.expect(std.mem.endsWith(u8, svg, "</svg>\n"));
        try testing.expect(std.mem.indexOf(u8, svg, "HiddenPrelude") == null);
        const question = std.mem.indexOf(u8, svg, "SentQuestion").?;
        const reply = std.mem.indexOf(u8, svg, "VisibleReply").?;
        try testing.expect(question < reply);
        try testing.expect(std.mem.indexOf(u8, svg, "UnsentDraft") != null);
        try testing.expect(std.mem.indexOf(u8, svg, "m8 :games/zork") != null);
        try testing.expect(std.mem.indexOf(u8, svg, "@keyframes") == null);
        try testing.expectEqualStrings("", input.buffered());
        try testing.expectEqualStrings("", invocation.err.written());
    }
}

test "card requires its plain-terminal address" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    var invocation = try Invocation.init();
    defer invocation.deinit();
    var input: std.Io.Reader = .fixed("unconsumed");
    try testing.expectEqual(@as(u8, 1), try cast.runCard(invocation.ctx(&.{}, &input)));
    try testing.expectEqualStrings("unconsumed", input.buffered());
    try testing.expectEqualStrings("m8 card: ADDRESS is required, as in m8 card :games/zork\n", invocation.err.written());
}
