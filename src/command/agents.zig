//! `agents` — list authored agents visible in the discovered config layers.

const std = @import("std");
const config = @import("../config.zig");
const session = @import("../session.zig");
const agent = @import("../agent.zig");
const api = @import("../api.zig");
const Ctx = api.Ctx;

pub const command: api.Command = .{
    .name = "agents",
    .summary = "list authored agents",
    .takes = .nothing,
    .run = run,
    .help = help,
};

fn help(ctx: Ctx, w: *std.Io.Writer) !void {
    _ = ctx;
    try w.writeAll(
        \\  m8 agents
        \\
        \\List authored agents visible in the current configuration, nearest layer first.
        \\Each line is an address that can be passed to m8.
        \\
        \\EXAMPLE:
        \\
        \\  m8 agents
        \\
    );
}

fn run(ctx: Ctx) !u8 {
    if (ctx.args.len != 0) {
        try ctx.err.writeAll("m8 agents: takes no arguments\n");
        return 1;
    }
    const dirs = try config.discover(ctx.arena, ctx.io, ctx.env);
    var names: std.ArrayList([]const u8) = .empty;
    for (dirs.roots) |root| {
        const mobs = try std.fs.path.join(ctx.arena, &.{ root, "mobs" });
        try walk(ctx, dirs, mobs, "", &names);
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| try ctx.out.print(":{s}\n", .{name});
    return 0;
}

fn walk(ctx: Ctx, dirs: config.Dirs, path: []const u8, relative: []const u8, names: *std.ArrayList([]const u8)) !void {
    var dir = std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return,
        else => return err,
    };
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        const child_path = try std.fs.path.join(ctx.arena, &.{ path, entry.name });
        const child_name = if (relative.len == 0)
            try ctx.arena.dupe(u8, entry.name)
        else
            try std.fs.path.join(ctx.arena, &.{ relative, entry.name });
        if (entry.kind == .directory) {
            try walk(ctx, dirs, child_path, child_name, names);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
        const name = child_name[0 .. child_name.len - 3];
        if (!(try session.isAgent(ctx.arena, ctx.io, dirs, name))) continue;
        _ = agent.load(ctx.arena, ctx.io, dirs, name) catch |err| switch (err) {
            error.NoModel => continue,
            else => return err,
        };
        var duplicate = false;
        for (names.items) |existing| if (std.mem.eql(u8, existing, name)) {
            duplicate = true;
            break;
        };
        if (!duplicate) try names.append(ctx.arena, name);
    }
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
