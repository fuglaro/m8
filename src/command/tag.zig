//! `tag` — keep a turn, and point an address at it.
//!
//! The one command that moves a chat on. A document that is one 🧠 already
//! names a turn, so the address is pointed at it and nothing is written;
//! anything else is kept as a new turn and pointed at. Either way what comes
//! out is the 🧠 of the turn now pointed at, and nothing else — it is a ref
//! being written, and the line is its receipt.
//!
//! Only the explicitly addressed chat moves.

const std = @import("std");
const doc = @import("../m8/doc.zig");
const config = @import("../config.zig");
const address = @import("../address.zig");
const session = @import("../session.zig");
const api = @import("../api.zig");
const Ctx = api.Ctx;

pub const command: api.Command = .{
    .name = "tag",
    .summary = "keep a turn, and point an address at it",
    .run = run,
    .help = help,
};

fn help(ctx: Ctx, w: *std.Io.Writer) !void {
    _ = ctx;
    try w.writeAll(
        \\  m8 tag [--no-advance] :MOB/AGENT
        \\  m8 tag :MOB/AGENT/+/TURN
        \\
        \\Read a document from stdin, keep it as a turn, and point the named
        \\agent or chat at that turn. If stdin is a single bare 🧠 reference,
        \\point at the existing turn instead. Writes the resulting 🧠 reference
        \\to stdout.
        \\
        \\OPTIONS:
        \\
        \\  --no-advance  Keep the turn without moving the address pointer.
        \\
        \\EXAMPLES:
        \\
        \\  m8 say --no-send :demo/mathy "hi" | m8 send | m8 tag :demo/mathy
        \\  m8 tag :demo/mathy/+/tduyxbutjb
        \\  m8 tag :demo/mathy//aside/+/tduyxbutjb
        \\  m8 say --no-send :demo/mathy | m8 tag :demo/mathy//aside
        \\  m8 say --no-send :demo/mathy "hi" | m8 send | m8 tag :demo/mathy//other
        \\
        \\A chat address advances its pointer by default. Use `--no-advance`
        \\for a side turn that should not move it.
        \\
    );
}

const Tagged = struct {
    final: []const u8,
    prior: []const []const u8,
};

fn tagLineages(arena: std.mem.Allocator, io: std.Io, dirs: config.Dirs, target: address.Address, records: []const doc.Record, moving: address.Moving) !Tagged {
    var prior: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var at: usize = 0;
    var found_boundary = false;
    while (at + 1 < records.len) : (at += 1) {
        const control = records[at];
        const next = records[at + 1];
        const is_control = control.sigil == .agent and control.content == null and
            (std.mem.eql(u8, control.value, "//new") or std.mem.eql(u8, control.value, "//parent"));
        const is_base = next.sigil == .agent and next.content == null and
            !std.mem.eql(u8, next.value, "//new") and !std.mem.eql(u8, next.value, "//parent");
        if (!is_control or !is_base) continue;
        if (at > start) try prior.append(arena, try address.tag(arena, io, dirs, target, records[start..at], .{ .stay = true }));
        found_boundary = true;
        // The control is consumed; the base and all following records seed
        // the fresh continuation. A later control may split it again.
        start = at + 1;
        at += 1;
    }
    const final = if (found_boundary)
        try address.tag(arena, io, dirs, target, records[start..], moving)
    else
        try address.tag(arena, io, dirs, target, records, moving);
    return .{ .final = final, .prior = try prior.toOwnedSlice(arena) };
}

fn run(ctx: Ctx) !u8 {
    var args = ctx.args;
    var moving: address.Moving = .{};
    if (args.len > 0 and std.mem.eql(u8, args[0], "--no-advance")) {
        moving.stay = true;
        args = args[1..];
    }
    if (args.len != 1 or !address.isAddress(args[0])) {
        try ctx.err.writeAll("m8 tag: name one :MOB/AGENT to point, after `--no-advance` if nothing is to move\n");
        return 1;
    }
    const dirs = try config.discover(ctx.arena, ctx.io, ctx.env);
    const a = try address.typed(ctx.arena, ctx.io, dirs, args[0], ctx.err);
    if (a.suffix != .none) {
        try ctx.err.writeAll(
            "m8 tag: the address carries no `:` or `-`; " ++
                "those are `m8 tag --no-advance` and `m8 say CHAT-` (or `say --parent CHAT`)\n",
        );
        return 1;
    }

    // A turn reference is a compact pointer operation: its containing chat is
    // the target, and the named immutable turn is what that chat should read.
    if (a.kind == .turn) {
        if (moving.stay or ctx.in.len != 0) {
            try ctx.err.writeAll("m8 tag: a turn reference takes no stdin or --no-advance\n");
            return 1;
        }
        if (!try session.exists(ctx.arena, ctx.io, dirs, a.name)) {
            try ctx.err.print("m8: no turn named '{s}'\n", .{a.name});
            return 1;
        }
        const marker = std.mem.indexOf(u8, a.name, "/+/") orelse return error.InvalidName;
        const chat = a.name[0..marker];
        const chat_address = try std.fmt.allocPrint(ctx.arena, ":{s}", .{chat});
        const target = try address.typed(ctx.arena, ctx.io, dirs, chat_address, ctx.err);
        if (target.kind != .chat) return error.InvalidName;
        try session.point(ctx.arena, ctx.io, dirs, try session.pointerOf(ctx.arena, chat), a.name);
        try doc.write(ctx.out, ctx.mode, .{ .sigil = .agent, .value = a.name });
        return 0;
    }

    if (ctx.in.len == 0 or doc.detect(ctx.in) == null) {
        try ctx.err.writeAll("m8 tag: pipe in a turn to keep, or a 🧠 to point at\n");
        return 1;
    }
    var diag: doc.Diagnostic = .{};
    const records = try doc.parse(ctx.arena, ctx.in, &diag);

    // A lone 🧠 is pointed at rather than kept, so it has to be there: a chat
    // pointed at a turn nobody kept would read as nothing.
    if (records.len == 1 and records[0].sigil == .agent and records[0].content == null) {
        const named = try session.settle(ctx.arena, ctx.io, dirs, records[0].value);
        if (session.isTurn(named) and !try session.exists(ctx.arena, ctx.io, dirs, named)) {
            try ctx.err.print("m8: no turn named '{s}'\n", .{named});
            return 1;
        }
    }

    const tagged = try tagLineages(ctx.arena, ctx.io, dirs, a, records, moving);
    try doc.write(ctx.out, ctx.mode, .{ .sigil = .agent, .value = tagged.final });
    return 0;
}
test "tag stores streamed context boundary as old turn plus fresh continuation" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var heap: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer heap.deinit();
    const arena = heap.allocator();
    const io = threaded.io();
    const root = try @import("../testing/test_tmp.zig").make(arena, io, "m8-tag-stream-boundary");
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const agent_path = try std.fs.path.join(arena, &.{ root, "mobs/demo/agent.md" });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(agent_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = agent_path, .data = "* :brain::/demo/echo\\n" });
    var env: std.process.Environ.Map = .init(arena);
    try env.put(config.dirs_var, root);
    try env.put("M8_CALL_ID", "tag-stream-boundary-test");
    try env.put(config.user_root_var, try std.fs.path.join(arena, &.{ root, "user" }));
    try env.put(config.data_root_var, try std.fs.path.join(arena, &.{ root, "data" }));
    try env.put("HOME", root);
    const stream_records = [_]doc.Record{
        .{ .sigil = .agent, .value = "demo/agent//job" },
        .{ .sigil = .user, .content = "old history" },
        .{ .sigil = .agent, .value = "//new" },
        .{ .sigil = .agent, .value = "demo/agent" },
        .{ .sigil = .user, .content = "handoff seed" },
        .{ .sigil = .bot, .value = "fresh reply" },
    };
    var input_writer: std.Io.Writer.Allocating = .init(arena);
    try doc.writeAll(&input_writer.writer, .md, &stream_records);
    const input = input_writer.written();
    var diag: doc.Diagnostic = .{};
    const records = try doc.parse(arena, input, &diag);
    var address_diag: address.Diagnostic = .{};
    const dirs = try config.discover(arena, io, &env);
    const target = try address.resolve(arena, io, dirs, ":demo/agent//job", &address_diag);
    const tagged = try tagLineages(arena, io, dirs, target, records, .{});
    try std.testing.expectEqual(@as(usize, 1), tagged.prior.len);
    const old_src = (try config.read(arena, io, dirs, try config.nameFile(arena, tagged.prior[0]))) orelse return error.MissingOldTurn;
    const fresh_src = (try config.read(arena, io, dirs, try config.nameFile(arena, tagged.final))) orelse return error.MissingFreshTurn;
    var old_diag: doc.Diagnostic = .{};
    const old_records = try doc.parse(arena, old_src, &old_diag);
    var fresh_diag: doc.Diagnostic = .{};
    const fresh_records = try doc.parse(arena, fresh_src, &fresh_diag);
    var old_history = false;
    var fresh_contains_old = false;
    var handoff_seed = false;
    var fresh_reply = false;
    for (old_records) |record| if (std.mem.eql(u8, record.content orelse "", "old history")) {
        old_history = true;
    };
    for (fresh_records) |record| {
        if (std.mem.eql(u8, record.content orelse "", "old history")) fresh_contains_old = true;
        if (std.mem.eql(u8, record.content orelse "", "handoff seed")) handoff_seed = true;
        if (std.mem.eql(u8, record.value, "fresh reply")) fresh_reply = true;
        try std.testing.expect(!(record.sigil == .agent and std.mem.eql(u8, record.value, "//new")));
    }
    try std.testing.expect(old_history);
    try std.testing.expect(!fresh_contains_old);
    try std.testing.expect(handoff_seed);
    try std.testing.expect(fresh_reply);

    const pointer_before = try session.head(arena, io, dirs, target.name);
    _ = try tagLineages(arena, io, dirs, target, records, .{ .stay = true });
    const pointer_after = try session.head(arena, io, dirs, target.name);
    try std.testing.expectEqualStrings(pointer_before, pointer_after);

    // A failure in the final continuation must not leave the pointer at the
    // successfully saved prefix. Prior segments are immutable checkpoints.
    const invalid_records = try arena.dupe(doc.Record, records);
    invalid_records[invalid_records.len - 1] = .{ .sigil = .agent, .value = "other/agent" };
    const failed_tag = tagLineages(arena, io, dirs, target, invalid_records, .{}) catch |err| blk: {
        try std.testing.expectEqual(error.CrossMobReference, err);
        break :blk null;
    };
    try std.testing.expect(failed_tag == null);
    const pointer_after_failure = try session.head(arena, io, dirs, target.name);
    try std.testing.expectEqualStrings(pointer_before, pointer_after_failure);
}
