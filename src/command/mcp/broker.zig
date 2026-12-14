//! Persistent MCP session broker for local stdio and service transports.
const std = @import("std");
const api = @import("../../api.zig");
const stdio = @import("stdio.zig");
const http = @import("http.zig");

pub fn run(ctx: api.Ctx, args: []const []const u8) !u8 {
    if (args.len == 0) {
        try ctx.err.writeAll("usage: mcp stdio|stream [transport options] -- SERVER [ARGS...]\n");
        return 2;
    }
    if (std.mem.eql(u8, args[0], "stdio")) return stdio.run(ctx, args[1..]);
    if (std.mem.eql(u8, args[0], "stream")) return http.run(ctx, args[1..]);
    try ctx.err.print("mcp: unknown transport '{s}' (expected stdio or stream)\n", .{args[0]});
    return 2;
}

/// Encode one JSON-RPC message as an MCP stdio line.
pub fn writeLine(writer: *std.Io.Writer, body: []const u8) !void {
    try writer.writeAll(body);
    try writer.writeByte('\n');
    try writer.flush();
}

/// Write a complete byte slice to a POSIX descriptor, tolerating short writes.
pub fn writeFd(fd: c_int, bytes: []const u8) !void {
    var at: usize = 0;
    while (at < bytes.len) {
        const n = posix_write(fd, bytes[at..].ptr, bytes.len - at);
        if (n <= 0) return error.WriteFailed;
        at += @intCast(n);
    }
}
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn pipe([*]c_int) c_int;
extern "c" fn close(c_int) c_int;
fn posix_write(fd: c_int, bytes: [*]const u8, len: usize) isize { return write(fd, bytes, len); }

/// Read a newline-terminated JSON message, permitting fragmentation and CRLF.
pub fn readLine(allocator: std.mem.Allocator, fd: c_int, buffer: *std.ArrayList(u8)) !?[]const u8 {
    var chunk: [4096]u8 = undefined;
    while (true) {
        if (std.mem.indexOfScalar(u8, buffer.items, '\n')) |at| {
            const line = try allocator.dupe(u8, std.mem.trimEnd(u8, buffer.items[0..at], "\r"));
            std.mem.copyForwards(u8, buffer.items[0 .. buffer.items.len - at - 1], buffer.items[at + 1 ..]);
            buffer.items.len -= at + 1;
            return line;
        }
        const n = read(fd, &chunk, chunk.len);
        if (n == 0) {
            if (buffer.items.len == 0) return null;
            const line = try allocator.dupe(u8, std.mem.trimEnd(u8, buffer.items, "\r"));
            buffer.items.len = 0;
            return line;
        }
        if (n < 0) return error.ReadFailed;
        try buffer.appendSlice(allocator, chunk[0..@intCast(n)]);
    }
}
extern "c" fn read(c_int, [*]u8, usize) isize;

/// Tests and transports share strict JSON-RPC envelope validation.
pub fn validEnvelope(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    const v = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always }) catch return error.InvalidJson;
    if (v != .object) return error.InvalidEnvelope;
    const version = v.object.get("jsonrpc") orelse return error.InvalidEnvelope;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return error.InvalidEnvelope;
    if (v.object.get("id")) |id| switch (id) {
        .string, .integer, .float, .number_string, .null => {},
        else => return error.InvalidEnvelope,
    };
    if (v.object.get("method")) |method| {
        if (method != .string or v.object.contains("result") or v.object.contains("error")) return error.InvalidEnvelope;
        if (v.object.get("params")) |params| if (params != .object and params != .array) return error.InvalidEnvelope;
    } else {
        if (!v.object.contains("id") or v.object.contains("result") == v.object.contains("error")) return error.InvalidEnvelope;
        if (v.object.get("error")) |err| {
            if (err != .object) return error.InvalidEnvelope;
            const code = err.object.get("code") orelse return error.InvalidEnvelope;
            const message = err.object.get("message") orelse return error.InvalidEnvelope;
            if (code != .integer or message != .string) return error.InvalidEnvelope;
        }
    }
    return v;
}

test "MCP stdio messages are newline delimited JSON" {
    var storage: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&storage);
    try writeLine(&w, "{}");
    try std.testing.expectEqualStrings("{}\n", w.buffered());
}

test "newline framing reads multiple messages coalesced in a pipe" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&fds));
    defer _ = close(fds[0]);
    try writeFd(fds[1], "{\"id\":1}\n{\"id\":2}\n");
    // EOF makes a framing regression fail rather than block the test runner.
    _ = close(fds[1]);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buffered: std.ArrayList(u8) = .empty;
    try std.testing.expectEqualStrings("{\"id\":1}", (try readLine(arena_state.allocator(), fds[0], &buffered)).?);
    try std.testing.expectEqualStrings("{\"id\":2}", (try readLine(arena_state.allocator(), fds[0], &buffered)).?);
}

test "newline framing returns a final unterminated message at EOF" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&fds));
    defer _ = close(fds[0]);
    try writeFd(fds[1], "{\"id\":3}");
    _ = close(fds[1]);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buffered: std.ArrayList(u8) = .empty;
    try std.testing.expectEqualStrings("{\"id\":3}", (try readLine(arena_state.allocator(), fds[0], &buffered)).?);
    try std.testing.expect((try readLine(arena_state.allocator(), fds[0], &buffered)) == null);
}

test "JSON-RPC envelope rejects non objects and wrong versions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.InvalidEnvelope, validEnvelope(arena_state.allocator(), "[]"));
    try std.testing.expectError(error.InvalidEnvelope, validEnvelope(arena_state.allocator(), "{\"jsonrpc\":\"1.0\"}"));
}
