//! List persisted chats for one authored agent, newest pointer first.

const std = @import("std");
const config = @import("../config.zig");
const session = @import("../session.zig");
const api = @import("../api.zig");
const small_sort = @import("../small_sort.zig");
const Ctx = api.Ctx;

const Chat = struct { address: []const u8, modified: i96 };

pub const command: api.Command = .{
    .name = "chats",
    .summary = "list an agent's chats, newest first",
    .takes = .nothing,
    .run = run,
    .help = help,
};

fn help(ctx: Ctx, w: *std.Io.Writer) !void {
    _ = ctx;
    try w.writeAll(
        \\  m8 chats :AGENT
        \\
        \\List persisted chats for an agent, newest first.
        \\
    );
}

fn run(ctx: Ctx) !u8 {
    if (ctx.args.len != 1) {
        try ctx.err.writeAll("m8 chats: expected one agent address\n");
        return 1;
    }
    const raw = ctx.args[0];
    const name = if (std.mem.startsWith(u8, raw, ":")) raw[1..] else raw;
    const dirs = try config.discover(ctx.arena, ctx.io, ctx.env);
    if (!(try session.isAgent(ctx.arena, ctx.io, dirs, name))) {
        try ctx.err.print("m8 chats: no agent named '{s}'\n", .{name});
        return 1;
    }
    const mob = config.mobName(name).?;
    const home = (try config.mobHome(ctx.arena, ctx.io, dirs, name)) orelse return 0;
    const base = try std.fs.path.join(ctx.arena, &.{ home, config.state_dir, name[mob.len + 1 ..] });
    var found: std.ArrayList(Chat) = .empty;
    try scan(ctx, base, name, "", &found);
    small_sort.heap(Chat, found.items, {}, newer);
    for (found.items) |chat| try ctx.out.print(":{s}\n", .{chat.address});
    return 0;
}

fn scan(ctx: Ctx, path: []const u8, agent_name: []const u8, relative: []const u8, found: *std.ArrayList(Chat)) anyerror!void {
    var dir = std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind == .directory) {
            if (std.mem.eql(u8, entry.name, "+")) continue;
            const child = try std.fs.path.join(ctx.arena, &.{ path, entry.name });
            const rel = if (relative.len == 0) try ctx.arena.dupe(u8, entry.name) else try std.fs.path.join(ctx.arena, &.{ relative, entry.name });
            try scan(ctx, child, agent_name, rel, found);
        } else if (entry.kind == .file and std.mem.eql(u8, entry.name, "+.md")) {
            const pointer = try std.fs.path.join(ctx.arena, &.{ path, entry.name });
            const modified = blk: {
                var file = try std.Io.Dir.cwd().openFile(ctx.io, pointer, .{});
                defer file.close(ctx.io);
                break :blk (try file.stat(ctx.io)).mtime.nanoseconds;
            };
            const address = if (relative.len == 0)
                try ctx.arena.dupe(u8, agent_name)
            else if (std.mem.startsWith(u8, relative, "_/"))
                try std.fmt.allocPrint(ctx.arena, "{s}//{s}", .{ agent_name, relative[2..] })
            else
                try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ agent_name, relative });
            try found.append(ctx.arena, .{ .address = address, .modified = modified });
        }
    }
}

fn newer(_: void, a: Chat, b: Chat) bool {
    return if (a.modified != b.modified) a.modified > b.modified else std.mem.lessThan(u8, a.address, b.address);
}

test "chat sort is newest first with address tie-breaking" {
    var found = [_]Chat{
        .{ .address = ":z", .modified = 1 },
        .{ .address = ":c", .modified = 3 },
        .{ .address = ":a", .modified = 3 },
        .{ .address = ":b", .modified = 2 },
    };
    small_sort.heap(Chat, &found, {}, newer);
    try std.testing.expectEqualStrings(":a", found[0].address);
    try std.testing.expectEqualStrings(":c", found[1].address);
    try std.testing.expectEqualStrings(":b", found[2].address);
    try std.testing.expectEqualStrings(":z", found[3].address);
}
