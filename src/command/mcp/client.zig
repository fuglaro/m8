//! One-shot MCP JSON-RPC CLI clients and result projection.
const std = @import("std");
const api = @import("../../api.zig");
const doc = @import("../../m8/doc.zig");
const params = @import("params.zig");
const tools = @import("tools.zig");

pub const Error = error{ InvalidArguments, InvalidResponse, ResponseIdMismatch, RpcFailure, CommandFailed, MissingStdin, MissingResult, InvalidToolResult };
var next_id: u64 = 1;

pub fn request(a: std.mem.Allocator, id: u64, method: []const u8, params_json: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{s},\"params\":{s}}}\n", .{ id, try std.json.Stringify.valueAlloc(a, method, .{}), params_json });
}

pub fn validateResponse(a: std.mem.Allocator, bytes: []const u8, expected_id: u64) !std.json.Value {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, trimmed, .{}) catch return Error.InvalidResponse;
    if (v != .object) return Error.InvalidResponse;
    const id = v.object.get("id") orelse return Error.InvalidResponse;
    if (id != .integer or id.integer != expected_id) return Error.ResponseIdMismatch;
    const version = v.object.get("jsonrpc") orelse return Error.InvalidResponse;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return Error.InvalidResponse;
    const has_error = v.object.contains("error");
    const has_result = v.object.contains("result");
    if (has_error and has_result) return Error.InvalidResponse;
    if (has_error) {
        const rpc_error = v.object.get("error").?;
        if (rpc_error != .object) return Error.InvalidResponse;
        const code = rpc_error.object.get("code") orelse return Error.InvalidResponse;
        const message = rpc_error.object.get("message") orelse return Error.InvalidResponse;
        if (code != .integer or message != .string) return Error.InvalidResponse;
        return Error.RpcFailure;
    }
    return v.object.get("result") orelse Error.InvalidResponse;
}

const Exchange = struct { response: []const u8, stderr: []const u8, status: u8 };

extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn close(c_int) c_int;
extern "c" fn signal(c_int, usize) usize;
extern "c" fn poll([*]std.posix.pollfd, usize, c_int) c_int;
extern "c" fn kill(c_int, c_int) c_int;
extern "c" fn waitpid(c_int, *c_int, c_int) c_int;
extern "c" fn usleep(c_uint) c_int;

const interrupted_error = error.Interrupted;
var interrupt_flag: std.atomic.Value(bool) = .init(false);
fn onInterrupt(_: c_int) callconv(.c) void {
    interrupt_flag.store(true, .seq_cst);
}
const wait_nohang: c_int = 1;
fn groupExists(pid: c_int) bool {
    if (kill(-pid, 0) == 0) return true;
    return std.c.errno(@as(c_int, -1)) != .SRCH;
}
fn stopChildGroup(pid: c_int, status: *c_int) void {
    var reaped = false;
    for ([_]c_int{ 2, 15 }) |sig| {
        _ = kill(-pid, sig);
        for (0..10) |_| {
            if (!reaped) {
                const result = waitpid(pid, status, wait_nohang);
                if (result == pid or (result < 0 and std.c.errno(@as(c_int, -1)) == .CHILD)) reaped = true;
            }
            if (!groupExists(pid)) {
                if (reaped) return;
                break;
            }
            _ = usleep(25_000);
        }
    }
    _ = kill(-pid, 9);
    if (!reaped) {
        while (waitpid(pid, status, 0) < 0 and std.c.errno(@as(c_int, -1)) == .INTR) {}
    }
}

const poll_in: i16 = 1;
const poll_out: i16 = 4;
const poll_hup: i16 = 16;
const poll_err: i16 = 8;

/// Spawn the supplied argv directly. poll pumps stdin and drains both output
/// streams in one event loop, avoiding full-duplex pipe stalls.
fn exchange(ctx: api.Ctx, argv: []const []const u8, bytes: []const u8) !Exchange {
    if (argv.len == 0) return Error.InvalidArguments;
    interrupt_flag.store(false, .seq_cst);
    const old_int = signal(2, @intFromPtr(&onInterrupt));
    if (old_int == std.math.maxInt(usize)) return error.SignalSetup;
    const old_term = signal(15, @intFromPtr(&onInterrupt));
    if (old_term == std.math.maxInt(usize)) {
        _ = signal(2, old_int);
        return error.SignalSetup;
    }
    const old_pipe = signal(13, 1);
    if (old_pipe == std.math.maxInt(usize)) {
        _ = signal(2, old_int);
        _ = signal(15, old_term);
        return error.SignalSetup;
    }
    defer {
        _ = signal(2, old_int);
        _ = signal(15, old_term);
        _ = signal(13, old_pipe);
    }
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .pgid = 0,
        .environ_map = try api.childEnvironment(ctx.arena, ctx, ctx.extra_env),
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    var reaped = false;
    const pid: c_int = @intCast(child.id orelse return error.MissingChildId);
    defer if (!reaped) {
        var wait_status: c_int = 0;
        stopChildGroup(pid, &wait_status);
    };
    const input = child.stdin orelse return error.MissingPipe;
    const output_file = child.stdout orelse return error.MissingPipe;
    const error_file = child.stderr orelse return error.MissingPipe;
    var input_open = true;
    var output_open = true;
    var error_open = true;
    var input_at: usize = 0;
    var output: std.ArrayList(u8) = .empty;
    var diagnostics: std.ArrayList(u8) = .empty;
    var fds = [_]std.posix.pollfd{
        .{ .fd = input.handle, .events = poll_out, .revents = 0 },
        .{ .fd = output_file.handle, .events = poll_in, .revents = 0 },
        .{ .fd = error_file.handle, .events = poll_in, .revents = 0 },
    };
    var buffer: [16 * 1024]u8 = undefined;
    while (input_open or output_open or error_open) {
        if (interrupt_flag.load(.seq_cst)) {
            var wait_status: c_int = 0;
            stopChildGroup(pid, &wait_status);
            reaped = true;
            return interrupted_error;
        }
        fds[0].fd = if (input_open) input.handle else -1;
        fds[1].fd = if (output_open) output_file.handle else -1;
        fds[2].fd = if (error_open) error_file.handle else -1;
        fds[0].events = if (input_open and input_at < bytes.len) poll_out else 0;
        fds[1].events = if (output_open) poll_in else 0;
        fds[2].events = if (error_open) poll_in else 0;
        const poll_result = poll(&fds, fds.len, 100);
        if (poll_result < 0) continue;
        if (input_open and input_at < bytes.len and (fds[0].revents & (poll_hup | poll_err)) != 0) return error.WriteFailed;
        if (input_open and (fds[0].revents & (poll_out | poll_hup | poll_err)) != 0) {
            if (input_at == bytes.len) {
                _ = close(input.handle);
                child.stdin = null;
                input_open = false;
            } else {
                const n = write(input.handle, bytes[input_at..].ptr, @min(bytes.len - input_at, 4096));
                if (n <= 0) return error.WriteFailed;
                input_at += @intCast(n);
            }
        }
        if (output_open and (fds[1].revents & (poll_in | poll_hup | poll_err)) != 0) {
            const n = read(output_file.handle, &buffer, buffer.len);
            if (n == 0) {
                _ = close(output_file.handle);
                child.stdout = null;
                output_open = false;
            } else if (n < 0) return error.ReadFailed else try output.appendSlice(ctx.arena, buffer[0..@intCast(n)]);
        }
        if (error_open and (fds[2].revents & (poll_in | poll_hup | poll_err)) != 0) {
            const n = read(error_file.handle, &buffer, buffer.len);
            if (n == 0) {
                _ = close(error_file.handle);
                child.stderr = null;
                error_open = false;
            } else if (n < 0) return error.ReadFailed else try diagnostics.appendSlice(ctx.arena, buffer[0..@intCast(n)]);
        }
        if (input_open and input_at == bytes.len) {
            _ = close(input.handle);
            child.stdin = null;
            input_open = false;
        }
    }
    const term = try child.wait(ctx.io);
    reaped = true;
    const status: u8 = switch (term) {
        .exited => |code| @intCast(@min(code, 255)),
        else => 1,
    };
    return .{ .response = output.items, .stderr = diagnostics.items, .status = status };
}

fn invoke(ctx: api.Ctx, argv: []const []const u8, method: []const u8, value: std.json.Value) !std.json.Value {
    const encoded = try std.json.Stringify.valueAlloc(ctx.arena, value, .{});
    const id = next_id;
    next_id +%= 1;
    const req = try request(ctx.arena, id, method, encoded);
    const result = try exchange(ctx, argv, req);
    if (result.stderr.len > 0) {
        try ctx.err.writeAll(result.stderr);
        if (result.stderr[result.stderr.len - 1] != '\n') try ctx.err.writeByte('\n');
    }
    if (result.status != 0) return Error.CommandFailed;
    const response = validateResponse(ctx.arena, result.response, id) catch |err| {
        if (err == Error.RpcFailure) {
            const envelope = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, std.mem.trim(u8, result.response, " \t\r\n"), .{}) catch null;
            if (envelope) |v| if (get(v, "error")) |rpc_error| {
                try ctx.err.writeAll("m8 mcp: JSON-RPC error: ");
                try ctx.err.writeAll(try std.json.Stringify.valueAlloc(ctx.arena, rpc_error, .{}));
                try ctx.err.writeByte('\n');
            };
        }
        return err;
    };
    return response;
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
    try ctx.out.writeAll(try std.json.Stringify.valueAlloc(ctx.arena, value, .{}));
    try ctx.out.writeByte('\n');
}
fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(key) else null;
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
    for (selected_tools.items) |item| {
        try ctx.out.writeAll(try std.json.Stringify.valueAlloc(ctx.arena, item, .{}));
        try ctx.out.writeByte('\n');
    }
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

fn saveEmbedded(ctx: api.Ctx, mime: []const u8, encoded: []const u8) ![]const u8 {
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
                    try doc.write(ctx.out, ctx.mode, .{ .sigil = .scroll, .content = try std.json.Stringify.valueAlloc(ctx.arena, metadata_value, .{}) });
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
            try doc.write(ctx.out, ctx.mode, .{ .sigil = .scroll, .content = try jsonFence(ctx.arena, .{ .object = metadata }) });
        } else {
            // Emit a usable reference when present, and retain the complete block
            // (including extensions/annotations) as JSON without fetching it.
            const reference = get(block, "uri") orelse if (get(block, "resource")) |r| get(r, "uri") else null;
            if (reference) |uri| if (uri == .string) {
                try doc.write(ctx.out, ctx.mode, .{ .sigil = .link, .content = try std.fmt.allocPrint(ctx.arena, "<{s}", .{uri.string}) });
            };
            try doc.write(ctx.out, ctx.mode, .{ .sigil = .scroll, .content = try std.json.Stringify.valueAlloc(ctx.arena, block, .{}) });
        }
    }
    if (get(result, "structuredContent")) |structured| {
        try doc.write(ctx.out, ctx.mode, .{ .sigil = .scroll, .content = try jsonFence(ctx.arena, structured) });
    }
    if (get(result, "_meta")) |metadata| {
        try doc.write(ctx.out, ctx.mode, .{ .sigil = .scroll, .content = try std.json.Stringify.valueAlloc(ctx.arena, metadata, .{}) });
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
        try ctx.err.print("m8 mcp: {s}\n", .{@errorName(err)});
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
        return projectResult(ctx, result);
    }
    return Error.InvalidArguments;
}

test "subprocess exchange pumps large request and output simultaneously" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const script = "head -c 131072 /dev/zero | tr '\\000' ' '; head -c 131072 /dev/zero | tr '\\000' x >&2; IFS= read -r req; id=$(printf '%s' \"$req\" | sed -E 's/.*\\\"id\\\":([0-9]+).*/\\1/'); printf '{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":%s,\\\"result\\\":{\\\"answer\\\":42}}\\n' \"$id\"";
    const pad = try invocation.arena.allocator().alloc(u8, 256 * 1024);
    @memset(pad, 'z');
    const base = try std.fmt.allocPrint(invocation.arena.allocator(), "{{\"pad\":\"{s}\"}}", .{pad});
    const argv = [_][]const u8{ "request", "ping", "--params", base, "--", "/bin/sh", "-c", script };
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
    const req = try request(a, 4, "tools/list", "{}");
    try std.testing.expect(std.mem.indexOf(u8, req, "\"id\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "tools/list") != null);
    try std.testing.expect((try validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{}}", 4)) == .object);
    try std.testing.expectError(Error.ResponseIdMismatch, validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}", 4));
    try std.testing.expectError(Error.InvalidResponse, validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{},\"error\":{\"code\":-1,\"message\":\"bad\"}}", 4));
    try std.testing.expectError(Error.InvalidResponse, validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":\"bad\",\"message\":\"bad\"}}", 4));
    try std.testing.expectError(Error.RpcFailure, validateResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-1,\"message\":\"bad\"}}", 4));
}
