//! Keeping a run as it goes.
//!
//! A run is tagged a piece at a time, so the address moves with every model
//! call and every tool call rather than once at the end. Each piece is a turn
//! naming the one before it, which is all a chat ever was — and a run that
//! dies keeps everything up to where it died.
//!
//! `say` keeps and advances only the explicitly addressed chat.

const config = @import("config.zig");
const std = @import("std");
const doc = @import("m8/doc.zig");
const address = @import("address.zig");
const converse = @import("converse.zig");

pub const Keeping = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    dirs: config.Dirs,
    a: address.Address,
    moving: address.Moving = .{},
    /// Where every piece of this run is kept: each continues the one before
    /// it, so the folder the first goes in is the folder they all do.
    home: []const u8,
    /// The most recent checkpoint, even if a fork has not kept a new piece yet.
    last: ?[]const u8 = null,
    rebased: bool = false,

    pub fn keeper(self: *Keeping) converse.Keeper {
        return .{ .ctx = self, .home = self.home, .keep = keep, .rebase = rebase };
    }

    fn keep(ctx: *anyopaque, piece: []const doc.Record) anyerror![]const u8 {
        const self: *Keeping = @ptrCast(@alignCast(ctx));
        const name = try address.tag(self.arena, self.io, self.dirs, self.a, piece, self.moving);
        self.last = name;
        self.rebased = false;
        return name;
    }

    fn rebase(ctx: *anyopaque) void {
        const self: *Keeping = @ptrCast(@alignCast(ctx));
        self.rebased = true;
    }

    /// The current lineage needs a turn even if no output was kept.
    pub fn finish(self: *Keeping, turn: []const doc.Record) ![]const u8 {
        if (!self.rebased) if (self.last) |name| return name;
        return keep(self, turn);
    }
};

test "rebasing preserves the last saved checkpoint and movement policy" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var keeping: Keeping = .{
        .arena = arena_state.allocator(),
        .io = threaded.io(),
        .dirs = .{},
        .a = .{ .kind = .chat, .name = "mob/agent//job" },
        .moving = .{ .stay = true },
        .home = "",
        .last = "old-checkpoint",
    };
    const keeper = keeping.keeper();
    keeper.rebase.?(keeper.ctx);
    try std.testing.expect(keeping.rebased);
    try std.testing.expectEqualStrings("old-checkpoint", keeping.last.?);
    try std.testing.expect(keeping.moving.stay);
}
