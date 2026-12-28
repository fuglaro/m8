//! `z-machine` — play a local story file through the model interface.

const std = @import("std");
const api = @import("../api.zig");
const local = @import("../local_provider.zig");
const story = @import("z-machine/zmachine.zig");
const Ctx = api.Ctx;

pub const command: api.Command = .{
    .name = "z-machine",
    .summary = "provider for story games running as a model",
    .takes = .nothing,
    .run = run,
    .help = page,
};

fn page(_: Ctx, w: *std.Io.Writer) !void {
    try w.writeAll(
        \\  ... | m8 z-machine
        \\  m8 z-machine --models
        \\
        \\Reads a ledger on stdin and writes the answer as m8 records on stdout,
        \\in the ledger's document mode. The last 🧠 selects a story model such
        \\as `/game/Z-Machine/zork1` for `zork1.z3` in `core/Z-Machine` under a
        \\config directory. `--models` lists the stories found, one per line.
        \\
    );
}

fn run(ctx: Ctx) !u8 {
    if (ctx.args.len > 0 and std.mem.eql(u8, ctx.args[0], "--models")) {
        for (try story.available(ctx)) |name| try ctx.out.print("{s}{s}\n", .{ story.prefix, name });
        try ctx.out.flush();
        return 0;
    }

    const req = (try local.read(ctx, command.name, page)) orelse return 1;
    if (story.serves(req.model)) return story.answer(ctx, req.mode, req.records, req.model);

    try ctx.err.print("m8 z-machine: no model named '{s}'\n  /game/{s}...\n", .{ req.model, story.prefix });
    try ctx.err.flush();
    return 1;
}
