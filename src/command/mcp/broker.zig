//! Persistent MCP session broker for local stdio and service transports.
const std = @import("std");
const api = @import("../../api.zig");
const stdio = @import("stdio.zig");
const http = @import("http.zig");
const envelope = @import("envelope.zig");

/// Preserve the broker API while keeping validation transport-independent.
pub const validEnvelope = envelope.validEnvelope;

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

/// Write a complete message through Zig's streaming file interface.
pub fn writeFd(io: std.Io, fd: c_int, bytes: []const u8) !void {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    try file.writeStreamingAll(io, bytes);
}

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
        const n = try std.posix.read(fd, &chunk);
        if (n == 0) {
            if (buffer.items.len == 0) return null;
            const line = try allocator.dupe(u8, std.mem.trimEnd(u8, buffer.items, "\r"));
            buffer.items.len = 0;
            return line;
        }
        try buffer.appendSlice(allocator, chunk[0..@intCast(n)]);
    }
}

const Outcome = union(enum) {
    result: std.json.Value,
    rpc_error: struct { code: i64, message: []const u8 },
    cancelled: i64,
};

fn writeReply(a: std.mem.Allocator, id: std.json.Value, outcome: Outcome) ![]const u8 {
    var buf: std.Io.Writer.Allocating = .init(a);
    var s: std.json.Stringify = .{ .writer = &buf.writer };
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write("2.0");
    if (outcome != .cancelled) {
        try s.objectField("id");
        try s.write(id);
    }
    switch (outcome) {
        .result => |value| {
            try s.objectField("result");
            try s.write(value);
        },
        .rpc_error => |failure| {
            try s.objectField("error");
            try s.beginObject();
            try s.objectField("code");
            try s.write(failure.code);
            try s.objectField("message");
            try s.write(failure.message);
            try s.endObject();
        },
        .cancelled => |request_id| {
            try s.objectField("method");
            try s.write("notifications/cancelled");
            try s.objectField("params");
            try s.beginObject();
            try s.objectField("requestId");
            try s.write(request_id);
            try s.endObject();
        },
    }
    try s.endObject();
    return buf.written();
}

/// Construct a JSON-RPC result independently of the transport.
pub fn response(a: std.mem.Allocator, id: std.json.Value, result: std.json.Value) ![]const u8 {
    return writeReply(a, id, .{ .result = result });
}

/// Construct a JSON-RPC error independently of the transport.
pub fn rpcError(a: std.mem.Allocator, id: std.json.Value, code: i64, message: []const u8) ![]const u8 {
    return writeReply(a, id, .{ .rpc_error = .{ .code = code, .message = message } });
}

/// Construct the cancellation notification relayed by both persistent transports.
pub fn cancelled(a: std.mem.Allocator, request_id: i64) ![]const u8 {
    return writeReply(a, .null, .{ .cancelled = request_id });
}

/// Rewrite a validated request's ID for its upstream exchange.
pub fn forwarded(a: std.mem.Allocator, request: std.json.Value, id: i64) ![]const u8 {
    var copy = request;
    try copy.object.put(a, "id", .{ .integer = id });
    return std.json.Stringify.valueAlloc(a, copy, .{});
}

/// Compare JSON values structurally, independent of object member order.
pub fn sameValue(lhs: std.json.Value, rhs: std.json.Value) bool {
    if (std.meta.activeTag(lhs) != std.meta.activeTag(rhs)) return false;
    return switch (lhs) {
        .null => true,
        .bool => |v| v == rhs.bool,
        .integer => |v| v == rhs.integer,
        .float => |v| v == rhs.float,
        .number_string => |v| std.mem.eql(u8, v, rhs.number_string),
        .string => |v| std.mem.eql(u8, v, rhs.string),
        .array => |v| blk: {
            if (v.items.len != rhs.array.items.len) break :blk false;
            for (v.items, rhs.array.items) |x, y| if (!sameValue(x, y)) break :blk false;
            break :blk true;
        },
        .object => |v| blk: {
            if (v.count() != rhs.object.count()) break :blk false;
            var it = v.iterator();
            while (it.next()) |entry| if (!sameValue(entry.value_ptr.*, rhs.object.get(entry.key_ptr.*) orelse break :blk false)) break :blk false;
            break :blk true;
        },
    };
}

/// The same local roots are advertised by both persistent transports.
pub fn roots(ctx: api.Ctx) !std.json.Value {
    var list: std.json.Array = .init(ctx.arena);
    const paths = [_]?[]const u8{ ctx.env.get("M8_MOB_DIR"), ctx.env.get("TMPDIR") };
    const names = [_][]const u8{ "m8-mob", "temporary" };
    for (paths, names) |maybe_path, name| {
        const path = maybe_path orelse continue;
        if (!std.fs.path.isAbsolute(path)) continue;
        const uri: std.Uri = .{ .scheme = "file", .host = .{ .raw = "" }, .path = .{ .raw = path } };
        var item: std.json.ObjectMap = .empty;
        try item.put(ctx.arena, "name", .{ .string = name });
        try item.put(ctx.arena, "uri", .{ .string = try std.fmt.allocPrint(ctx.arena, "{f}", .{uri}) });
        try list.append(.{ .object = item });
    }
    var result: std.json.ObjectMap = .empty;
    try result.put(ctx.arena, "roots", .{ .array = list });
    return .{ .object = result };
}

test "JSON value equality ignores object member order but preserves JSON types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const left = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"outer\":{\"a\":1,\"b\":[true,null]},\"label\":\"x\"}", .{});
    const reordered = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"label\":\"x\",\"outer\":{\"b\":[true,null],\"a\":1}}", .{});
    const different = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"label\":\"x\",\"outer\":{\"b\":[true,null],\"a\":1.0}}", .{});
    try std.testing.expect(sameValue(left, reordered));
    try std.testing.expect(!sameValue(left, different));
}

test "MCP stdio messages are newline delimited JSON" {
    var storage: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&storage);
    try writeLine(&w, "{}");
    try std.testing.expectEqualStrings("{}\n", w.buffered());
}

test "newline framing reads multiple messages coalesced in a pipe" {
    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer std.Io.Threaded.closeFd(fds[0]);
    try writeFd(std.testing.io, fds[1], "{\"id\":1}\n{\"id\":2}\n");
    // EOF makes a framing regression fail rather than block the test runner.
    std.Io.Threaded.closeFd(fds[1]);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buffered: std.ArrayList(u8) = .empty;
    try std.testing.expectEqualStrings("{\"id\":1}", (try readLine(arena_state.allocator(), fds[0], &buffered)).?);
    try std.testing.expectEqualStrings("{\"id\":2}", (try readLine(arena_state.allocator(), fds[0], &buffered)).?);
}

test "newline framing returns a final unterminated message at EOF" {
    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer std.Io.Threaded.closeFd(fds[0]);
    try writeFd(std.testing.io, fds[1], "{\"id\":3}");
    std.Io.Threaded.closeFd(fds[1]);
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

test "persistent roots use file URI escaping and omit relative paths" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const path = "/tmp/mob root/café#?%";
    try invocation.env.put("M8_MOB_DIR", path);
    try invocation.env.put("TMPDIR", "relative/path");
    const ctx = invocation.ctx(&.{}, null);
    const result = try roots(ctx);
    const items = result.object.get("roots").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("m8-mob", items[0].object.get("name").?.string);
    const encoded = items[0].object.get("uri").?.string;
    try std.testing.expectEqualStrings("file:///tmp/mob%20root/caf%C3%A9%23%3F%25", encoded);
    const uri = try std.Uri.parse(encoded);
    try std.testing.expectEqualStrings(path, try uri.path.toRawMaybeAlloc(ctx.arena));

    try invocation.env.put("M8_MOB_DIR", "//double/root");
    const doubled = (try roots(ctx)).object.get("roots").?.array.items[0].object.get("uri").?.string;
    try std.testing.expectEqualStrings("file:////double/root", doubled);
    const double_uri = try std.Uri.parse(doubled);
    try std.testing.expectEqualStrings("//double/root", try double_uri.path.toRawMaybeAlloc(ctx.arena));

    try invocation.env.put("M8_MOB_DIR", "relative");
    try invocation.env.put("TMPDIR", "/tmp/tool-temp");
    const temporary = (try roots(ctx)).object.get("roots").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), temporary.len);
    try std.testing.expectEqualStrings("temporary", temporary[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("file:///tmp/tool-temp", temporary[0].object.get("uri").?.string);
}

test "shared result and error replies preserve local JSON-RPC IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ids = [_]std.json.Value{ .{ .integer = 7 }, .{ .string = "quote\" and newline\n" }, .null };
    for (ids) |id| {
        const reply = try validEnvelope(a, try response(a, id, .{ .object = .empty }));
        const failure = try validEnvelope(a, try rpcError(a, id, -32601, "method not found"));
        const expected = try std.json.Stringify.valueAlloc(a, id, .{});
        try std.testing.expectEqualStrings(
            try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{expected}),
            try response(a, id, .{ .object = .empty }),
        );
        try std.testing.expectEqualStrings(
            try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"method not found\"}}}}", .{expected}),
            try rpcError(a, id, -32601, "method not found"),
        );
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":-19}}",
            try cancelled(a, -19),
        );
        const forwarded_request = try validEnvelope(a, "{\"jsonrpc\":\"2.0\",\"id\":\"caller\",\"method\":\"tools/list\",\"params\":{\"cursor\":\"next\"}}");
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/list\",\"params\":{\"cursor\":\"next\"}}",
            try forwarded(a, forwarded_request, 12),
        );
        for ([_]std.json.Value{ reply, failure }) |message| {
            try std.testing.expectEqualStrings(expected, try std.json.Stringify.valueAlloc(a, message.object.get("id").?, .{}));
        }
        try std.testing.expect(reply.object.get("result").? == .object);
        const err = failure.object.get("error").?.object;
        try std.testing.expectEqual(@as(i64, -32601), err.get("code").?.integer);
        try std.testing.expectEqualStrings("method not found", err.get("message").?.string);
    }
}
