//! MCP Streamable HTTP transport. Configuration is supplied by the caller's
//! environment (normally populated by a value-returning command):
//! M8_MCP_url, M8_MCP_token, and M8_MCP_timeout (seconds, default 30).
const std = @import("std");
const api = @import("../../api.zig");

const Config = @import("http_exchange.zig").Config;
fn valueCommand(ctx: api.Ctx, name: []const u8, required: bool) !?[]const u8 {
    const raw = ctx.env.get(name) orelse return if (required) error.MissingValueCommand else null;
    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.arena, raw, .{});
    if (parsed.value != .array or parsed.value.array.items.len == 0) return error.InvalidValueCommand;
    const argv = try ctx.arena.alloc([]const u8, parsed.value.array.items.len);
    for (parsed.value.array.items, 0..) |item, i| {
        if (item != .string) return error.InvalidValueCommand;
        argv[i] = item.string;
    }
    const result = try std.process.run(ctx.arena, ctx.io, .{ .argv = argv, .environ_map = try api.childEnvironment(ctx.arena, ctx, ctx.extra_env) });
    switch (result.term) {
        .exited => |code| if (code != 0) return error.ValueCommandFailed,
        else => return error.ValueCommandFailed,
    }
    const value = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (value.len == 0 and (required or std.mem.eql(u8, name, "M8_MCP_token"))) return error.EmptyValue;
    return value;
}

fn config(ctx: api.Ctx, args: []const []const u8) !Config {
    if (args.len != 0) return error.InvalidOption;
    const endpoint = (try valueCommand(ctx, "M8_MCP_url", true)).?;
    const token = try valueCommand(ctx, "M8_MCP_token", false);
    const timeout_text = try valueCommand(ctx, "M8_MCP_timeout", false);
    const timeout = if (timeout_text) |text| try std.fmt.parseInt(u32, text, 10) else 30;
    const cfg: Config = .{ .url = endpoint, .token = token, .timeout = timeout };
    try validateConfig(cfg);
    return cfg;
}

fn validateConfig(cfg: Config) !void {
    if (cfg.timeout == 0 or std.mem.indexOfAny(u8, cfg.token orelse "", "\r\n") != null) return error.InvalidConfiguration;
    const uri = try std.Uri.parse(cfg.url);
    if ((!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) or uri.user != null or uri.password != null or cfg.url.len == 0) return error.InvalidConfiguration;
}

/// The default HTTP service owns local clients and curl pipes directly.
pub fn run(ctx: api.Ctx, args: []const []const u8) !u8 {
    return @import("http_session.zig").run(ctx, try config(ctx, args));
}
