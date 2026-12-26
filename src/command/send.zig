//! `send` — run a ledger, and write the turn it makes.
//!
//! The ledger says which model and everything to ask it for, and whose model
//! it is. What comes out is the turn — the ledger as it arrived and whatever
//! the run added — and nothing is kept. Keeping it is `tag`'s business, which
//! is what lets one run be kept wherever it is tagged, or nowhere.

const std = @import("std");
const converse = @import("../converse.zig");
const api = @import("../api.zig");
const config = @import("../config.zig");
const address = @import("../address.zig");
const doc = @import("../m8/doc.zig");
const Ctx = api.Ctx;

pub const command: api.Command = .{
    .name = "send",
    .summary = "run a ledger and write the turn it makes",
    .run = run,
    .help = help,
};

fn help(ctx: Ctx, w: *std.Io.Writer) !void {
    _ = ctx;
    try w.writeAll(
        \\  m8 send
        \\
        \\Run the ledger on stdin and stream the completed turn to stdout as it
        \\happens. The ledger selects the answering model: its provider comes from the model
        \\address, and the last model named answers. Tool calls and their
        \\results are appended to the output.
        \\
        \\EXAMPLES:
        \\
        \\  m8 say --no-send :demo/mathy "hi" | m8 send
        \\  { m8 say --no-send :demo/mathy "hi"; echo "* :brain::/local/tiny"; } | m8 send
        \\  m8 say --no-send :demo/mathy "hi" | m8 send | m8 tag :demo/mathy
        \\
        \\`send` does not keep or advance a chat. When its input begins with a chat
        \\reference, tools receive that chat as `M8_CHAT`; pipe the turn to `m8 tag`
        \\to save it wherever you choose.
        \\It accepts no arguments. Use `m8 render` to display a turn for reading,
        \\or `m8 cat --unwrap` to convert packed records to Markdown.
        \\
    );
}

fn run(ctx: Ctx) !u8 {
    if (ctx.args.len > 0) {
        try ctx.err.writeAll(
            "m8 send: takes no arguments; whose model it is goes on the 🧠\n",
        );
        return 1;
    }
    // A piped submission may carry the chat reference it was assembled from.
    // Preserve that identity for tools (notably M8_CHAT) without keeping or
    // advancing anything: send is still a pure turn-producing command.
    var inner = ctx;
    if (ctx.in.len > 0 and doc.detect(ctx.in) != null) {
        const dirs = try config.discover(ctx.arena, ctx.io, ctx.env);
        var diag: doc.Diagnostic = .{};
        const records = doc.parse(ctx.arena, ctx.in, &diag) catch |err| {
            if (diag.detail.len == 0) return err;
            try ctx.err.print("m8 send: stdin:{d}: {s}\n", .{ diag.line, diag.detail });
            return error.Said;
        };
        if (records.len > 0 and records[0].sigil == .agent) {
            var address_diag: address.Diagnostic = .{};
            if (address.resolve(ctx.arena, ctx.io, dirs, records[0].value, &address_diag)) |a| {
                if (a.kind == .chat) inner.chat = try std.fmt.allocPrint(ctx.arena, ":{s}", .{a.name});
            } else |_| {}
        }
    }
    const interrupts = converse.Interrupts.begin();
    defer interrupts.end();
    const turn = try converse.run(inner, .{ .echo_given = true, .stream_boundaries = true });
    // `converse` writes the settled input and each new record as it happens.
    // The returned turn is still useful to callers, but serializing it here
    // would print the streamed records a second time.
    _ = turn;
    try ctx.out.flush();
    return 0;
}
