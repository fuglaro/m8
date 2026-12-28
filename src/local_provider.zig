//! Read an m8 ledger from a local provider's stdin without involving a codec.

const std = @import("std");
const Ctx = @import("api.zig").Ctx;
const doc = @import("m8/doc.zig");
const ledger = @import("ledger.zig");

pub const Request = struct {
    mode: doc.Mode,
    records: []const doc.Record,
    model: []const u8,
};

/// Null means a diagnostic has already been written.
pub fn read(ctx: Ctx, name: []const u8, page: *const fn (Ctx, *std.Io.Writer) anyerror!void) !?Request {
    // A terminal is nobody piping a request, so don't wait for EOF.
    if (ctx.stdin_terminal) {
        try ctx.err.print("m8 {s}: no request on stdin\n", .{name});
        try page(ctx, ctx.err);
        try ctx.err.flush();
        return null;
    }

    var empty: std.Io.Reader = .fixed(&.{});
    const input = ctx.stdin orelse &empty;
    const request = try input.allocRemaining(ctx.arena, .unlimited);
    var diag: doc.Diagnostic = .{};
    const records = try doc.parse(ctx.arena, request, &diag);
    const m = (try ledger.runsOn(ctx.arena, records)) orelse {
        try ctx.err.print("m8 {s}: the request names no model\n", .{name});
        try ctx.err.flush();
        return null;
    };
    return .{ .mode = doc.detect(request) orelse .md, .records = records, .model = m.name };
}
