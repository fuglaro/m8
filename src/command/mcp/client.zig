//! One-shot MCP JSON-RPC CLI clients and result projection.
const std = @import("std");
const api = @import("../../api.zig");
const doc = @import("../../m8/doc.zig");
const params = @import("params.zig");
const tools = @import("tools.zig");
const process = @import("../service/process.zig");
const service_exchange = @import("../service/exchange.zig");
const rpc_envelope = @import("envelope.zig");
const get = rpc_envelope.get;

pub const Error = error{ InvalidArguments, InvalidResponse, ResponseIdMismatch, RpcFailure, CommandFailed, MissingStdin, MissingResult, InvalidToolResult };
var next_id: u64 = 1;

pub fn request(a: std.mem.Allocator, id: u64, method: []const u8, arguments: std.json.Value) ![]const u8 {
    var buf: std.Io.Writer.Allocating = .init(a);
    var s: std.json.Stringify = .{ .writer = &buf.writer };
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write("2.0");
    try s.objectField("id");
    try s.write(id);
    try s.objectField("method");
    try s.write(method);
    try s.objectField("params");
    try s.write(arguments);
    try s.endObject();
    try buf.writer.writeByte('\n');
    return buf.written();
}

const Response = union(enum) {
    result: std.json.Value,
    rpc_error: std.json.Value,
    invalid: []const u8,
    wrong_id: i64,
};

fn validateResponse(a: std.mem.Allocator, bytes: []const u8, expected_id: u64) !Response {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return .{ .invalid = "connection closed without a reply; check MCP startup and initialization (run the upstream server directly to see its stderr)" };
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .invalid = "expected one JSON-RPC object on stdout; the output is malformed JSON or contains extra data" },
    };
    if (v != .object) return .{ .invalid = "expected a JSON-RPC object, not a JSON array or scalar" };
    const id = v.object.get("id") orelse return .{ .invalid = "JSON-RPC response is missing 'id'" };
    if (id != .integer) return .{ .invalid = "JSON-RPC response 'id' must be an integer matching the request" };
    if (id.integer != expected_id) return .{ .wrong_id = id.integer };
    const version = v.object.get("jsonrpc") orelse return .{ .invalid = "JSON-RPC response is missing 'jsonrpc'" };
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return .{ .invalid = "JSON-RPC response 'jsonrpc' must be \"2.0\"" };
    const has_error = v.object.contains("error");
    const has_result = v.object.contains("result");
    if (has_error == has_result) return .{ .invalid = "JSON-RPC response must contain exactly one of 'result' or 'error'" };
    if (v.object.get("error")) |rpc_error| {
        const bad_error: Response = .{ .invalid = "JSON-RPC 'error' must be an object with an integer 'code' and a string 'message'" };
        if (rpc_error != .object) return bad_error;
        const code = rpc_error.object.get("code") orelse return bad_error;
        const message = rpc_error.object.get("message") orelse return bad_error;
        if (code != .integer or message != .string) return bad_error;
        return .{ .rpc_error = rpc_error };
    }
    return .{ .result = v.object.get("result").? };
}

const Exchange = struct { response: []const u8, stderr: []const u8, status: u8 };
const TaskResult = struct { pipes: service_exchange.Result, term: std.process.Child.Term };
const Completion = union(enum) { child: anyerror!TaskResult, interrupt: anyerror!void };

fn exchangeAndWait(allocator: std.mem.Allocator, io: std.Io, child: *std.process.Child, input: []const u8) !TaskResult {
    const pipes = service_exchange.exchange(allocator, io, child, .{ .input = input }) catch |err| {
        if (err == error.BrokenPipe) return error.WriteFailed;
        return err;
    };
    errdefer pipes.deinit(allocator);
    return .{ .pipes = pipes, .term = try service_exchange.wait(io, child) };
}

/// Race the complete duplex exchange and child wait against the existing
/// signal wake source. The child task alone owns pipes and wait state.
fn exchange(ctx: api.Ctx, argv: []const []const u8, bytes: []const u8) !Exchange {
    if (argv.len == 0) return Error.InvalidArguments;
    const signals = process.Signals.init();
    defer signals.deinit();
    if (process.wakeFd() < 0) return error.WakeUnavailable;
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .pgid = 0,
        .environ_map = try api.childEnvironment(ctx.arena, ctx, ctx.extra_env),
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const pid = child.id orelse return error.MissingChildId;
    var succeeded = false;
    defer {
        // The leader can finish while interruption wins the result race.
        // Failure still owns the group even when the wait already reaped it.
        if (!succeeded) {
            process.stopGroup(ctx.io, pid, child.id != null);
            child.id = null;
        }
        if (child.stdin) |file| file.close(ctx.io);
        if (child.stdout) |file| file.close(ctx.io);
        if (child.stderr) |file| file.close(ctx.io);
    }

    var completions: [2]Completion = undefined;
    var select = std.Io.Select(Completion).init(ctx.io, &completions);
    defer while (select.cancel()) |completion| switch (completion) {
        .child => |result| if (result) |value| value.pipes.deinit(ctx.arena) else |_| {},
        .interrupt => {},
    };
    try select.concurrent(.child, exchangeAndWait, .{ ctx.arena, ctx.io, &child, bytes });
    try select.concurrent(.interrupt, process.awaitInterrupt, .{ctx.io});
    switch (try select.await()) {
        .interrupt => |result| {
            try result;
            return error.Interrupted;
        },
        .child => |result| {
            const value = try result;
            succeeded = true;
            const status: u8 = switch (value.term) {
                .exited => |code| code,
                else => 1,
            };
            return .{ .response = value.pipes.stdout, .stderr = value.pipes.stderr, .status = status };
        },
    }
}

fn invoke(ctx: api.Ctx, argv: []const []const u8, method: []const u8, value: std.json.Value) !std.json.Value {
    const id = next_id;
    next_id +%= 1;
    const req = try request(ctx.arena, id, method, value);
    const result = try exchange(ctx, argv, req);
    if (result.stderr.len > 0) {
        try ctx.err.writeAll(result.stderr);
        if (result.stderr[result.stderr.len - 1] != '\n') try ctx.err.writeByte('\n');
    }
    if (result.status != 0) {
        try ctx.err.print("m8 mcp: {s} (request id {d}): connection command '{s}' failed (status {d})\n", .{ method, id, argv[0], result.status });
        return Error.CommandFailed;
    }
    return switch (try validateResponse(ctx.arena, result.response, id)) {
        .result => |reply| reply,
        .invalid => |reason| {
            try ctx.err.print("m8 mcp: {s} (request id {d}, {d} stdout bytes): {s}\n", .{ method, id, result.response.len, reason });
            return Error.InvalidResponse;
        },
        .wrong_id => |actual| {
            try ctx.err.print("m8 mcp: {s}: JSON-RPC response ID mismatch (expected {d}, got {d})\n", .{ method, id, actual });
            return Error.ResponseIdMismatch;
        },
        .rpc_error => |rpc_error| {
            try ctx.err.print("m8 mcp: {s} (request id {d}): JSON-RPC error: {f}\n", .{ method, id, std.json.fmt(rpc_error, .{}) });
            return Error.RpcFailure;
        },
    };
}

fn readLine(ctx: api.Ctx) ![]const u8 {
    const reader = ctx.stdin orelse return Error.MissingStdin;
    var line: std.ArrayList(u8) = .empty;
    while (true) {
        const ch = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => if (line.items.len == 0) return Error.MissingStdin else break,
            else => return err,
        };
        if (ch == '\n') break;
        try line.append(ctx.arena, ch);
    }
    return std.mem.trimEnd(u8, line.items, "\r");
}

fn collectParams(ctx: api.Ctx, args: []const []const u8, begin: usize, end: usize, base_flag: []const u8, pair_flag: []const u8) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    var i = begin;
    while (i < end) {
        if (std.mem.eql(u8, args[i], base_flag)) {
            if (i + 1 >= end) return Error.InvalidArguments;
            i += 1;
            var raw = args[i];
            if (std.mem.eql(u8, raw, "-")) raw = try readLine(ctx);
            const parsed = try params.jsonValue(ctx.arena, raw);
            if (parsed != .object) return error.ParametersMustBeObject;
            try params.mergeObject(ctx.arena, &object, parsed.object);
        } else if (std.mem.eql(u8, args[i], pair_flag)) {
            if (i + 2 >= end) return Error.InvalidArguments;
            const path = args[i + 1];
            var raw = args[i + 2];
            if (std.mem.eql(u8, raw, "-")) raw = try readLine(ctx);
            try params.setPath(ctx.arena, &object, path, try params.jsonValue(ctx.arena, raw));
            i += 2;
        } else return Error.InvalidArguments;
        i += 1;
    }
    return .{ .object = object };
}

fn separator(args: []const []const u8, start: usize) ?usize {
    for (args[start..], start..) |arg, i| if (std.mem.eql(u8, arg, "--")) return i;
    return null;
}
fn jsonOut(ctx: api.Ctx, value: std.json.Value) !void {
    try std.json.Stringify.value(value, .{}, ctx.out);
    try ctx.out.writeByte('\n');
}

const Invocation = struct { ctx: api.Ctx, argv: []const []const u8 };
fn toolsInvoke(raw: *anyopaque, method: []const u8, p: std.json.Value) anyerror!std.json.Value {
    const state: *Invocation = @ptrCast(@alignCast(raw));
    return invoke(state.ctx, state.argv, method, p);
}

fn toolList(ctx: api.Ctx, args: []const []const u8) !u8 {
    const sep = separator(args, 1) orelse return Error.InvalidArguments;
    var state = Invocation{ .ctx = ctx, .argv = args[sep + 1 ..] };
    const all = try tools.list(ctx.arena, .{ .context = &state, .invoke = toolsInvoke });
    for (all.items) |tool| {
        const name = get(tool, "name") orelse return Error.InvalidToolResult;
        if (name != .string) return Error.InvalidToolResult;
        try ctx.out.writeAll(name.string);
        try ctx.out.writeByte('\n');
    }
    return 0;
}

fn outputDetails(ctx: api.Ctx, selected_tools: std.json.Array, as_m8: bool, command: []const []const u8) !void {
    if (as_m8) {
        const definitions = try tools.m8Definitions(ctx.arena, selected_tools, command, ctx.mode);
        try ctx.out.writeAll(definitions);
        return;
    }
    for (selected_tools.items) |item| try jsonOut(ctx, item);
}

fn toolDetails(ctx: api.Ctx, args: []const []const u8) !u8 {
    const sep = separator(args, 1) orelse return Error.InvalidArguments;
    const argv = args[sep + 1 ..];
    var m8 = false;
    var names: std.ArrayList([]const u8) = .empty;
    for (args[1..sep]) |arg| {
        if (std.mem.eql(u8, arg, "--m8")) m8 = true else try names.append(ctx.arena, arg);
    }
    var state = Invocation{ .ctx = ctx, .argv = argv };
    const all = try tools.list(ctx.arena, .{ .context = &state, .invoke = toolsInvoke });
    const chosen = try tools.selected(ctx.arena, all, names.items);
    try outputDetails(ctx, chosen, m8, argv);
    return 0;
}

noinline fn saveEmbedded(ctx: api.Ctx, mime: []const u8, encoded: []const u8) ![]const u8 {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return Error.InvalidToolResult;
    const bytes = try ctx.arena.alloc(u8, size);
    try decoder.decode(bytes, encoded);
    const ext = if (std.mem.eql(u8, mime, "image/png")) "png" else if (std.mem.eql(u8, mime, "image/jpeg")) "jpg" else if (std.mem.eql(u8, mime, "image/gif")) "gif" else if (std.mem.eql(u8, mime, "image/webp")) "webp" else if (std.mem.eql(u8, mime, "audio/wav")) "wav" else if (std.mem.eql(u8, mime, "audio/mpeg")) "mp3" else if (std.mem.eql(u8, mime, "audio/ogg")) "ogg" else "bin";
    const dir = ctx.env.get("TMPDIR") orelse ".";
    var nonce: [16]u8 = undefined;
    ctx.io.random(&nonce);
    const filename = try std.fmt.allocPrint(ctx.arena, "mcp-{x}-{x}.{s}", .{ std.mem.readInt(u64, nonce[0..8], .little), std.mem.readInt(u64, nonce[8..16], .little), ext });
    const path = if (std.fs.path.isAbsolute(dir))
        try std.fs.path.join(ctx.arena, &.{ dir, filename })
    else
        try std.fs.path.join(ctx.arena, &.{ try std.process.currentPathAlloc(ctx.io, ctx.arena), dir, filename });
    const file = try std.Io.Dir.createFileAbsolute(ctx.io, path, .{ .exclusive = true, .permissions = @fromBackingInt(@intCast(0o600)) });
    defer file.close(ctx.io);
    try file.writeStreamingAll(ctx.io, bytes);
    return path;
}

fn jsonFence(a: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    const encoded = try std.json.Stringify.valueAlloc(a, value, .{});
    var longest: usize = 0;
    var backticks: usize = 0;
    for (encoded) |ch| {
        if (ch == '`') {
            backticks += 1;
            longest = @max(longest, backticks);
        } else backticks = 0;
    }
    const width = @max(@as(usize, 3), longest + 1);
    const fence = try a.alloc(u8, width);
    @memset(fence, '`');
    return std.fmt.allocPrint(a, "{s}json\n{s}\n{s}", .{ fence, encoded, fence });
}

fn projectResult(ctx: api.Ctx, result: std.json.Value) !u8 {
    const is_error = if (get(result, "isError")) |v| blk: {
        if (v != .bool) return Error.InvalidToolResult;
        break :blk v.bool;
    } else false;
    const content = get(result, "content") orelse return Error.InvalidToolResult;
    if (content != .array) return Error.InvalidToolResult;
    for (content.array.items) |block| {
        const kind = get(block, "type") orelse return Error.InvalidToolResult;
        if (kind != .string) return Error.InvalidToolResult;
        if (std.mem.eql(u8, kind.string, "text")) {
            const text = get(block, "text") orelse return Error.InvalidToolResult;
            if (text != .string) return Error.InvalidToolResult;
            try doc.write(ctx.out, ctx.mode, .{ .sigil = .result, .value = ctx.call_id, .content = text.string });
            if (block == .object) {
                var metadata: std.json.ObjectMap = .empty;
                var fields = block.object.iterator();
                while (fields.next()) |entry| {
                    if (std.mem.eql(u8, entry.key_ptr.*, "type") or std.mem.eql(u8, entry.key_ptr.*, "text")) continue;
                    try metadata.put(ctx.arena, entry.key_ptr.*, entry.value_ptr.*);
                }
                if (metadata.count() > 0) {
                    const metadata_value: std.json.Value = .{ .object = metadata };
                    try doc.write(ctx.out, ctx.mode, .{ .sigil = .scroll, .value = ctx.call_id, .content = try std.json.Stringify.valueAlloc(ctx.arena, metadata_value, .{}) });
                }
            }
        } else if (std.mem.eql(u8, kind.string, "image") or std.mem.eql(u8, kind.string, "audio")) {
            const encoded = get(block, "data") orelse return Error.InvalidToolResult;
            const mime = get(block, "mimeType") orelse return Error.InvalidToolResult;
            if (encoded != .string or mime != .string) return Error.InvalidToolResult;
            const path = try saveEmbedded(ctx, mime.string, encoded.string);
            const reference = try std.fmt.allocPrint(ctx.arena, "<{s}", .{path});
            try doc.write(ctx.out, ctx.mode, .{ .sigil = .link, .value = ctx.call_id, .content = reference });
            var metadata = block.object;
            _ = metadata.swapRemove("data");
            try metadata.put(ctx.arena, "savedPath", .{ .string = path });
            try doc.write(ctx.out, ctx.mode, .{ .sigil = .scroll, .value = ctx.call_id, .content = try jsonFence(ctx.arena, .{ .object = metadata }) });
        } else {
            // Emit a usable reference when present, and retain the complete block
            // (including extensions/annotations) as JSON without fetching it.
            const reference = get(block, "uri") orelse if (get(block, "resource")) |r| get(r, "uri") else null;
            if (reference) |uri| if (uri == .string) {
                try doc.write(ctx.out, ctx.mode, .{ .sigil = .link, .value = ctx.call_id, .content = try std.fmt.allocPrint(ctx.arena, "<{s}", .{uri.string}) });
            };
            try doc.write(ctx.out, ctx.mode, .{ .sigil = .scroll, .value = ctx.call_id, .content = try std.json.Stringify.valueAlloc(ctx.arena, block, .{}) });
        }
    }
    if (get(result, "structuredContent")) |structured| {
        try doc.write(ctx.out, ctx.mode, .{ .sigil = .scroll, .value = ctx.call_id, .content = try jsonFence(ctx.arena, structured) });
    }
    if (get(result, "_meta")) |metadata| {
        try doc.write(ctx.out, ctx.mode, .{ .sigil = .scroll, .value = ctx.call_id, .content = try std.json.Stringify.valueAlloc(ctx.arena, metadata, .{}) });
    }
    if (is_error) {
        try doc.write(ctx.out, ctx.mode, .{ .sigil = .failed, .value = ctx.call_id, .content = "MCP tool reported isError: true" });
        return 1;
    }
    try doc.write(ctx.out, ctx.mode, .{ .sigil = .ok, .value = ctx.call_id });
    return 0;
}

/// CLI leaf: args[0] is request/tool-list/tool-details/tool-call.
pub fn run(ctx: api.Ctx, args: []const []const u8) !u8 {
    return runInner(ctx, args) catch |err| {
        if (err == error.Interrupted) return 130;
        switch (err) {
            Error.InvalidResponse, Error.ResponseIdMismatch, Error.CommandFailed, Error.RpcFailure => {}, // Already reported by invoke.
            else => try ctx.err.print("m8 mcp: {s}\n", .{@errorName(err)}),
        }
        try ctx.err.flush();
        return 1;
    };
}

fn runInner(ctx: api.Ctx, args: []const []const u8) !u8 {
    if (args.len == 0) return Error.InvalidArguments;
    if (std.mem.eql(u8, args[0], "request")) {
        const sep = separator(args, 1) orelse return Error.InvalidArguments;
        if (sep < 2) return Error.InvalidArguments;
        const method = args[1];
        const p = try collectParams(ctx, args, 2, sep, "--params", "--param");
        const result = try invoke(ctx, args[sep + 1 ..], method, p);
        try jsonOut(ctx, result);
        return 0;
    }
    if (std.mem.eql(u8, args[0], "tool-list")) return toolList(ctx, args);
    if (std.mem.eql(u8, args[0], "tool-details")) return toolDetails(ctx, args);
    if (std.mem.eql(u8, args[0], "tool-call")) {
        const sep = separator(args, 1) orelse return Error.InvalidArguments;
        if (sep < 2) return Error.InvalidArguments;
        const name = args[1];
        const p = try collectParams(ctx, args, 2, sep, "--arguments", "--argument");
        var call_params: std.json.ObjectMap = .empty;
        try call_params.put(ctx.arena, "name", .{ .string = name });
        if (p == .object) try call_params.put(ctx.arena, "arguments", p);
        const result = try invoke(ctx, args[sep + 1 ..], "tools/call", .{ .object = call_params });
        var answering = ctx;
        if (answering.call_id.len == 0) answering.call_id = ctx.env.get("M8_CALL_ID") orelse "";
        return projectResult(answering, result);
    }
    return Error.InvalidArguments;
}

test "subprocess exchange pumps large request and output simultaneously" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const pad = try invocation.arena.allocator().alloc(u8, 256 * 1024);
    @memset(pad, 'z');
    const base = try std.fmt.allocPrint(invocation.arena.allocator(), "{{\"pad\":\"{s}\"}}", .{pad});
    const argv = [_][]const u8{ "request", "ping", "--params", base, "--", @import("test_options").fixture, "rpc-duplex" };
    try std.testing.expectEqual(@as(u8, 0), try run(invocation.ctx(&argv, null), &argv));
    try std.testing.expect(std.mem.indexOf(u8, invocation.out.written(), "42") != null);
    try std.testing.expect(invocation.err.written().len >= 128 * 1024);
}

test "tool error projection preserves text and structured data without success verdict" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    var ctx = invocation.ctx(&.{}, null);
    ctx.call_id = "fixture";
    const result = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, "{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"kept\"}],\"structuredContent\":{\"answer\":42}}", .{});
    try std.testing.expectEqual(@as(u8, 1), try projectResult(ctx, result));
    const output = invocation.out.written();
    try std.testing.expect(std.mem.indexOf(u8, output, "kept") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "42") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "```json") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, ":ok:") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, ":no_entry_sign:") != null);
    const malformed = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, "{\"isError\":\"true\",\"content\":[]}", .{});
    try std.testing.expectError(Error.InvalidToolResult, projectResult(ctx, malformed));
}

test "request and response envelope validates ID and method encoding" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const req = try request(a, 4, "tools/list", .{ .object = .empty });
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/list\",\"params\":{}}\n", req);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"quote\\\"\\n\",\"params\":\"line\\n\"}\n",
        try request(a, 4, "quote\"\n", .{ .string = "line\n" }),
    );
    try std.testing.expect((try validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{}}", 4)).result == .object);
    try std.testing.expectEqual(@as(i64, 3), (try validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}", 4)).wrong_id);
    try std.testing.expect((try validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{},\"error\":{\"code\":-1,\"message\":\"bad\"}}", 4)) == .invalid);
    try std.testing.expect((try validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":\"bad\",\"message\":\"bad\"}}", 4)) == .invalid);
    try std.testing.expect((try validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":null}", 4)).result == .null);
    for ([_][]const u8{ "{not-json", "{}", "{\"jsonrpc\":\"2.0\",\"id\":4}", "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{}} trailing" }) |invalid| {
        try std.testing.expect((try validateResponse(a, invalid, 4)) == .invalid);
    }
    const failure = try validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-1,\"message\":\"bad\"}}", 4);
    try std.testing.expectEqual(@as(i64, -1), failure.rpc_error.object.get("code").?.integer);
    try std.testing.expectEqualStrings("bad", failure.rpc_error.object.get("message").?.string);
}

test "exchange closes empty stdin so a child can observe EOF" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const result = try exchange(invocation.ctx(&.{}, null), &.{ @import("test_options").fixture, "empty" }, "");
    try std.testing.expectEqual(@as(u8, 0), result.status);
    try std.testing.expectEqualStrings("stdout-after-eof", result.response);
    try std.testing.expectEqualStrings("stderr-after-eof", result.stderr);
}

test "exchange keeps draining stderr after stdout EOF while sending large stdin" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const input = try invocation.arena.allocator().alloc(u8, 256 * 1024);
    @memset(input, 'i');
    const result = try exchange(invocation.ctx(&.{}, null), &.{ @import("test_options").fixture, "stdout-first" }, input);
    try std.testing.expectEqual(@as(u8, 0), result.status);
    try std.testing.expectEqual(@as(usize, 0), result.response.len);
    try std.testing.expectEqual(@as(usize, 128 * 1024), result.stderr.len);
    for (result.stderr) |byte| try std.testing.expectEqual(@as(u8, 'e'), byte);
}

test "exchange keeps draining stdout after stderr EOF while sending large stdin" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const input = try invocation.arena.allocator().alloc(u8, 256 * 1024);
    @memset(input, 'i');
    const result = try exchange(invocation.ctx(&.{}, null), &.{ @import("test_options").fixture, "stderr-first" }, input);
    try std.testing.expectEqual(@as(u8, 0), result.status);
    try std.testing.expectEqual(@as(usize, 128 * 1024), result.response.len);
    for (result.response) |byte| try std.testing.expectEqual(@as(u8, 'o'), byte);
    try std.testing.expectEqual(@as(usize, 0), result.stderr.len);
}

test "exchange retains nonzero exit status and stderr diagnostics" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const result = try exchange(invocation.ctx(&.{}, null), &.{ @import("test_options").fixture, "failure" }, "");
    try std.testing.expectEqual(@as(u8, 23), result.status);
    try std.testing.expectEqualStrings("diagnostic", result.stderr);
    const high_exit = try exchange(invocation.ctx(&.{}, null), &.{ @import("test_options").fixture, "exit-200" }, "");
    try std.testing.expectEqual(@as(u8, 200), high_exit.status);
    const signaled = try exchange(invocation.ctx(&.{}, null), &.{ @import("test_options").fixture, "terminate" }, "");
    try std.testing.expectEqual(@as(u8, 1), signaled.status);
}

test "exchange cleans up when the child closes stdin before a large write" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const input = try invocation.arena.allocator().alloc(u8, 8 * 1024 * 1024);
    @memset(input, 'x');
    try std.testing.expectError(error.WriteFailed, exchange(invocation.ctx(&.{}, null), &.{ @import("test_options").fixture, "reject" }, input));
}

test "one-shot RPC errors preserve structured diagnostics without a result" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    try std.testing.expectError(Error.RpcFailure, invoke(ctx, &.{ @import("test_options").fixture, "rpc-error" }, "ping", .{ .object = .empty }));
    try std.testing.expectEqual(@as(usize, 0), invocation.out.written().len);
    const label = "): JSON-RPC error: ";
    const diagnostics = invocation.err.written();
    try std.testing.expect(std.mem.startsWith(u8, diagnostics, "m8 mcp: ping (request id "));
    const label_at = std.mem.indexOf(u8, diagnostics, label) orelse return error.MissingRpcDiagnostic;
    const reported = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, std.mem.trimEnd(u8, diagnostics[label_at + label.len ..], "\n"), .{});
    try std.testing.expectEqual(@as(i64, -32000), reported.object.get("code").?.integer);
    try std.testing.expectEqualStrings("quoted \"message\"", reported.object.get("message").?.string);
    try std.testing.expect(reported.object.get("data").?.object.get("retained").?.bool);
}

test "request serialization escapes methods and preserves structured parameters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const method = "fixture/quote\"\n";
    const parameters = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"text\":\"café\",\"values\":[null,true,7]}", .{});
    const encoded = try request(a, 9, method, parameters);
    try std.testing.expect(std.mem.endsWith(u8, encoded, "\n"));
    const envelope = try std.json.parseFromSliceLeaky(std.json.Value, a, encoded, .{});
    try std.testing.expectEqualStrings(method, envelope.object.get("method").?.string);
    const p = envelope.object.get("params").?.object;
    try std.testing.expectEqualStrings("café", p.get("text").?.string);
    const values = p.get("values").?.array.items;
    try std.testing.expect(values[0] == .null);
    try std.testing.expect(values[1].bool);
    try std.testing.expectEqual(@as(i64, 7), values[2].integer);
}

test "one-shot interruption settles pipe tasks and the post-EOF child wait" {
    const Deadline = struct {
        fn run(io: std.Io) std.Io.Cancelable!void {
            try io.sleep(.fromSeconds(5), .awake);
        }
    };
    for ([_][]const u8{ "interrupt-parent", "interrupt-after-eof" }) |mode| {
        var invocation = try @import("../../command_input_test.zig").Invocation.init();
        defer invocation.deinit();
        const argv = [_][]const u8{ "request", "ping", "--", @import("test_options").fixture, mode };
        const ctx = invocation.ctx(&argv, null);
        const Event = union(enum) { reply: anyerror!u8, timeout: std.Io.Cancelable!void };
        var storage: [2]Event = undefined;
        var tasks = std.Io.Select(Event).init(ctx.io, &storage);
        defer tasks.cancelDiscard();
        try tasks.concurrent(.reply, run, .{ ctx, &argv });
        try tasks.concurrent(.timeout, Deadline.run, .{ctx.io});
        switch (try tasks.await()) {
            .reply => |result| try std.testing.expectEqual(@as(u8, 130), try result),
            .timeout => return error.TestTimedOut,
        }
        try std.testing.expectEqualStrings("", invocation.out.written());
    }
}
