//! `ask-shield` — put the command to the person.
//!
//! It asks the way any tool does: by stopping with the question, and being
//! run again once it is answered. So it needs no terminal, and whoever
//! answers the conversation is who it asked.

const std = @import("std");
const api = @import("../api.zig");
const markdown = @import("../m8/markdown.zig");
const wrapping = @import("shield/wrapping.zig");
const Ctx = api.Ctx;

pub const command: api.Command = .{
    .name = "ask-shield",
    .summary = "ask the person before running it",
    .takes = .nothing,
    .run = run,
    .help = page,
};

fn run(ctx: Ctx) !u8 {
    const w = try wrapping.cut(ctx.args);
    const name = try api.component(ctx.arena, w.name);

    // Who it stands as, which is who it asks as and what its answer is
    // called. Run by hand there is no answer, which is a question nobody has
    // answered yet like any other.
    const said = ctx.env.get(try std.fmt.allocPrint(ctx.arena, "{s}1_{s}", .{ api.exclamation, name }));

    const answer = std.mem.trim(u8, said orelse {
        try ctx.err.print("{s}{s}{s}: **run this?** [yes/no]\n", .{ api.ask_lead, api.asks_shield, name });
        try markdown.writeSpan(ctx.err, try std.mem.join(ctx.arena, " ", w.argv));
        try ctx.err.writeByte('\n');
        return api.ask_exit;
    }, " \t\r\n");

    // The same status as asking, and no question: the person is who decides
    // what happens instead, so the conversation goes back to them.
    if (!std.ascii.eqlIgnoreCase(answer, "y") and !std.ascii.eqlIgnoreCase(answer, "yes")) {
        try ctx.err.writeAll("The person said no to running this, and is being asked what to do instead.\n");
        return api.ask_exit;
    }

    return wrapping.through(ctx, w.argv, null);
}

fn page(ctx: Ctx, out: *std.Io.Writer) !void {
    _ = ctx;
    try out.writeAll(
        \\  m8 ask-shield NAME CMD [ARGS ...]
        \\
        \\Ask the person before running CMD. The shield stops with a yes/no
        \\question; on resumption, only `y` or `yes` (case-insensitive) runs
        \\the command. Any other answer refuses it and returns control to the
        \\person who can choose what to do instead.
        \\
        \\ARGUMENTS:
        \\
        \\  NAME       Shield identity used to match the question and answer.
        \\  CMD [ARGS] Command to run if approved.
        \\
        \\When activated from a document, the activation name overrides the
        \\configured identity. NAME is made safe for question/answer IDs.
        \\
        \\EXAMPLE:
        \\
        \\  m8 ask-shield shell rm -i unwanted-file
        \\
    );
}
