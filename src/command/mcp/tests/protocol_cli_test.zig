//! Public MCP protocol CLI acceptance without the Python protocol fixture.
const std = @import("std");
const config = @import("../../../config.zig");
const exchange = @import("../../service/exchange.zig");
const options = @import("test_options");
const Io = std.Io;
const allocator = std.testing.allocator;

const Result = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: Result) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

fn environment(root: []const u8) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(allocator);
    errdefer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    try env.put("M8_MOB_DIR", root);
    try env.put("M8_CALL_ID", "mcp-protocol-cli-test");
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    return env;
}

fn cli(args: []const []const u8, input: []const u8, env: *const std.process.Environ.Map) !Result {
    const argv = try allocator.alloc([]const u8, args.len + 1);
    defer allocator.free(argv);
    argv[0] = options.launcher;
    @memcpy(argv[1..], args);
    var child = try std.process.spawn(std.testing.io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(std.testing.io);
    const output = try exchange.exchange(allocator, std.testing.io, &child, .{
        .input = input,
        .stdout_limit = 4 * 1024 * 1024,
        .stderr_limit = 4 * 1024 * 1024,
    });
    errdefer output.deinit(allocator);
    const term = try exchange.wait(std.testing.io, &child);
    return .{ .term = term, .stdout = output.stdout, .stderr = output.stderr };
}

fn field(value: std.json.Value, name: []const u8) !std.json.Value {
    if (value != .object) return error.ExpectedObject;
    return value.object.get(name) orelse error.MissingField;
}

fn parsed(bytes: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
}

fn parseCommandWords(arena: std.mem.Allocator, output: []const u8) ![][]const u8 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "`m8` `call` `--no-wrap`") == null) continue;
        var words: std.ArrayList([]const u8) = .empty;
        var cursor: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, cursor, '`')) |open| {
            const close = std.mem.indexOfScalarPos(u8, line, open + 1, '`') orelse return error.UnclosedCommandWord;
            try words.append(arena, line[open + 1 .. close]);
            cursor = close + 1;
        }
        return words.toOwnedSlice(arena);
    }
    return error.GeneratedCommandNotFound;
}

fn runGeneratedCall(env: *const std.process.Environ.Map, words: []const []const u8, argument: []const u8) !Result {
    if (words.len < 9 or !std.mem.eql(u8, words[0], "m8") or !std.mem.eql(u8, words[7], "{{|--arguments}}"))
        return error.UnexpectedGeneratedCommand;
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(allocator, words[1..7]);
    try args.append(allocator, "--arguments");
    try args.append(allocator, argument);
    try args.appendSlice(allocator, words[8..]);
    defer args.deinit(allocator);
    return cli(args.items, "", env);
}

test "MCP request composes ordered parameter JSON read from stdin" {
    const root = try @import("../../../testing/test_tmp.zig").make(allocator, std.testing.io, "mcp-protocol-params");
    defer {
        Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
        allocator.free(root);
    }
    var env = try environment(root);
    defer env.deinit();
    const input = "\"alpha\"\nnull\n{\"nested\":{\"other\":3},\"base\":true}\n";
    const result = try cli(&.{
        "mcp",           "request",      "fixture/echo",
        "--param",       "first",        "-",
        "--param",       "nested.value", "-",
        "--params",      "-",            "--",
        options.fixture, "mcp-protocol",
    }, input, &env);
    defer result.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    const json = try parsed(result.stdout);
    defer json.deinit();
    try std.testing.expectEqualStrings("fixture/echo", (try field(json.value, "method")).string);
    const params = try field(json.value, "params");
    try std.testing.expectEqualStrings("alpha", (try field(params, "first")).string);
    const nested = try field(params, "nested");
    try std.testing.expect((try field(nested, "value")) == .null);
    try std.testing.expectEqual(@as(i64, 3), (try field(nested, "other")).integer);
    try std.testing.expect((try field(params, "base")).bool);
}

test "MCP request rejects malformed parameter JSON and reports child failure" {
    const root = try @import("../../../testing/test_tmp.zig").make(allocator, std.testing.io, "mcp-protocol-input-errors");
    defer {
        Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
        allocator.free(root);
    }
    var env = try environment(root);
    defer env.deinit();
    const malformed = try cli(&.{ "mcp", "request", "fixture/echo", "--param", "x", "not-json", "--", options.fixture, "mcp-protocol" }, "", &env);
    defer malformed.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, malformed.term);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.len);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr, "m8 mcp:") != null);

    const failed = try cli(&.{ "mcp", "request", "fixture/exit", "--", options.fixture, "mcp-protocol" }, "", &env);
    defer failed.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, failed.term);
    try std.testing.expectEqual(@as(usize, 0), failed.stdout.len);
    try std.testing.expect(std.mem.indexOf(u8, failed.stderr, "child-failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, failed.stderr, "failed (status 7)") != null);
}

test "MCP request validates response envelopes and separates RPC errors from isError" {
    const root = try @import("../../../testing/test_tmp.zig").make(allocator, std.testing.io, "mcp-protocol-envelopes");
    defer {
        Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
        allocator.free(root);
    }
    var env = try environment(root);
    defer env.deinit();
    const invalid_cases = .{
        .{ "fixture/mismatch", "ID mismatch (expected 1, got 2)" },
        .{ "fixture/no-reply", "0 stdout bytes): connection closed without a reply" },
        .{ "fixture/missing", "response is missing 'id'" },
        .{ "fixture/malformed", "malformed JSON or contains extra data" },
        .{ "fixture/trailing", "malformed JSON or contains extra data" },
    };
    inline for (invalid_cases) |case| {
        const result = try cli(&.{ "mcp", "request", case[0], "--", options.fixture, "mcp-protocol" }, "", &env);
        defer result.deinit();
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
        try std.testing.expectEqual(@as(usize, 0), result.stdout.len);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, case[0]) != null);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, case[1]) != null);
    }
    const rpc_error = try cli(&.{ "mcp", "request", "fixture/rpc-error", "--", options.fixture, "mcp-protocol" }, "", &env);
    defer rpc_error.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, rpc_error.term);
    try std.testing.expectEqual(@as(usize, 0), rpc_error.stdout.len);
    try std.testing.expect(std.mem.indexOf(u8, rpc_error.stderr, "JSON-RPC error") != null);

    const tool_error = try cli(&.{ "mcp", "request", "fixture/is-error", "--", options.fixture, "mcp-protocol" }, "", &env);
    defer tool_error.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tool_error.term);
    const result = try parsed(tool_error.stdout);
    defer result.deinit();
    try std.testing.expect((try field(result.value, "isError")).bool);
}

test "MCP tool-call validates content and emits a success verdict only for success" {
    const root = try @import("../../../testing/test_tmp.zig").make(allocator, std.testing.io, "mcp-protocol-content");
    defer {
        Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
        allocator.free(root);
    }
    var env = try environment(root);
    defer env.deinit();
    const malformed = try cli(&.{ "mcp", "tool-call", "echo", "--argument", "message", "\"malformed-content\"", "--", options.fixture, "mcp-protocol" }, "", &env);
    defer malformed.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, malformed.term);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stdout, "no_entry_sign") == null);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stdout, ":ok:") == null);

    const unknown = try cli(&.{ "mcp", "tool-call", "echo", "--argument", "message", "\"unknown-content\"", "--", options.fixture, "mcp-protocol" }, "", &env);
    defer unknown.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, unknown.term);
    try std.testing.expect(std.mem.indexOf(u8, unknown.stdout, "vendor:block") != null);
    try std.testing.expect(std.mem.indexOf(u8, unknown.stdout, "green_circle") != null);

    const success = try cli(&.{ "mcp", "tool-call", "echo", "--argument", "message", "\"success\"", "--", options.fixture, "mcp-protocol" }, "", &env);
    defer success.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, success.term);
    try std.testing.expect(std.mem.indexOf(u8, success.stdout, "tool succeeded") != null);
    try std.testing.expect(std.mem.indexOf(u8, success.stdout, "green_circle") != null);
}

test "MCP tool-call projects mixed error content and retains saved binary data" {
    const root = try @import("../../../testing/test_tmp.zig").make(allocator, std.testing.io, "mcp-protocol-mixed");
    defer {
        Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
        allocator.free(root);
    }
    var env = try environment(root);
    defer env.deinit();
    const result = try cli(&.{ "mcp", "tool-call", "echo", "--argument", "message", "\"hello\"", "--", options.fixture, "mcp-protocol" }, "", &env);
    defer result.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "tool says no: hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "file:///fixture/item") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"echoed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "no_entry_sign") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, ":ok:") == null);
    const marker = "\"savedPath\":\"";
    const start = (std.mem.indexOf(u8, result.stdout, marker) orelse return error.MissingSavedPath) + marker.len;
    const end = std.mem.indexOfScalarPos(u8, result.stdout, start, '"') orelse return error.MissingSavedPathEnd;
    const file = try Io.Dir.openFileAbsolute(std.testing.io, result.stdout[start..end], .{});
    defer file.close(std.testing.io);
    var image: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try file.readStreaming(std.testing.io, &.{&image}));
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3 }, &image);
}

test "approved MCP call carries JSON and emits one tagged verdict through call no-wrap" {
    const root = try @import("../../../testing/test_tmp.zig").make(allocator, std.testing.io, "mcp-protocol-approved");
    defer {
        Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
        allocator.free(root);
    }
    var env = try environment(root);
    defer env.deinit();
    const id = "batch1234567:call_1";
    try env.put("M8_CALL_ID", id);
    const argv: []const []const u8 = &.{
        "ask-shield",       "ask", options.launcher, "call",         "--no-wrap", "m8", "mcp", "tool-call", "echo",
        "{{|--arguments}}", "--",  options.fixture,  "mcp-protocol",
    };
    try env.put("____", "{\"message\":\"hello\",\"operations\":[{\"cmd\":\"ls\",\"args\":[\"hf://models/gpt2\"]}]}");
    const asked = try cli(argv, "", &env);
    defer asked.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 75 }, asked.term);
    try std.testing.expectEqualStrings("", asked.stdout);
    const command = try std.mem.join(allocator, " ", argv[2..]);
    defer allocator.free(command);
    const question = try std.fmt.allocPrint(allocator, "QUESTION:shield_ask: **run this?** [yes/no]\n`{s}`\n", .{command});
    defer allocator.free(question);
    try std.testing.expectEqualStrings(question, asked.stderr);

    try env.put("M8_EXCLAMATION_1_ask", "no");
    const denied = try cli(argv, "", &env);
    defer denied.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 75 }, denied.term);
    try std.testing.expectEqualStrings("", denied.stdout);

    try env.put("M8_EXCLAMATION_1_ask", "yes");
    const failed = try cli(argv, "", &env);
    defer failed.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, failed.term);
    try std.testing.expect(std.mem.indexOf(u8, failed.stdout, "hf://models/gpt2") != null);
    const doc = @import("../../../m8/doc.zig");
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var diagnostic: doc.Diagnostic = .{};
    const records = try doc.parse(arena_state.allocator(), failed.stdout, &diagnostic);
    var verdicts: usize = 0;
    for (records) |record| {
        try std.testing.expectEqualStrings(id, record.value);
        if (record.sigil == .failed or record.sigil == .ok) verdicts += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), verdicts);
    try std.testing.expectEqual(doc.Sigil.failed, records[records.len - 1].sigil);
    try std.testing.expectEqualStrings("MCP tool reported isError: true", records[records.len - 1].content.?);
}

fn commandWords(arena: std.mem.Allocator, output: []const u8) ![][]const u8 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "`m8` `call` `--no-wrap`") == null) continue;
        var words: std.ArrayList([]const u8) = .empty;
        var cursor: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, cursor, '`')) |open| {
            const close = std.mem.indexOfScalarPos(u8, line, open + 1, '`') orelse return error.UnclosedCommandWord;
            try words.append(arena, line[open + 1 .. close]);
            cursor = close + 1;
        }
        return words.toOwnedSlice(arena);
    }
    return error.GeneratedCommandNotFound;
}

fn executeGeneratedTool(env: *const std.process.Environ.Map, words: []const []const u8, arguments: []const u8) !Result {
    if (words.len < 9 or !std.mem.eql(u8, words[0], "m8") or !std.mem.eql(u8, words[7], "{{|--arguments}}"))
        return error.UnexpectedGeneratedToolCommand;
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(allocator, words[1..7]);
    try args.append(allocator, "--arguments");
    try args.append(allocator, arguments);
    try args.appendSlice(allocator, words[8..]);
    defer args.deinit(allocator);
    return cli(args.items, "", env);
}

test "MCP tool-details generates faithful schema commands that execute through call no-wrap" {
    const root = try @import("../../../testing/test_tmp.zig").make(allocator, std.testing.io, "mcp-protocol-schema");
    defer {
        Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
        allocator.free(root);
    }
    var env = try environment(root);
    defer env.deinit();
    const schema = try cli(&.{ "mcp", "tool-details", "--m8", "--", options.fixture, "mcp-protocol", "schema" }, "", &env);
    defer schema.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, schema.term);
    try std.testing.expect(std.mem.indexOf(u8, schema.stdout, "* `text` **string**") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema.stdout, "Words") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema.stdout, "* `count` **integer,minimum:1**") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema.stdout, "* `choice?` **string,enum:") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema.stdout, "* `tags?` **string[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema.stdout, "Nested constraints") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema.stdout, "\"config\":{\"type\":\"object\"") != null);

    const selected = try cli(&.{ "mcp", "tool-details", "faithful", "--m8", "--", options.fixture, "mcp-protocol", "schema" }, "", &env);
    defer selected.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, selected.term);
    const words = try commandWords(allocator, selected.stdout);
    defer allocator.free(words);
    try std.testing.expectEqualStrings("faithful", words[6]);
    const args_json = "{\"text\":\"hello\",\"count\":2,\"choice\":\"blue\",\"tags\":[\"a\",\"b\"]}";
    const called = try executeGeneratedTool(&env, words, args_json);
    defer called.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, called.term);
    try std.testing.expect(std.mem.indexOf(u8, called.stdout, "\"text\":\"hello\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, called.stdout, "\"count\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, called.stdout, "\"tags\":[\"a\",\"b\"]") != null);

    const default_schema = try cli(&.{ "mcp", "tool-details", "--m8", "--", options.fixture, "mcp-protocol" }, "", &env);
    defer default_schema.deinit();
    const default_words = try commandWords(allocator, default_schema.stdout);
    defer allocator.free(default_words);
    const generated = try executeGeneratedTool(&env, default_words, "{\"message\":\"generated\"}");
    defer generated.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, generated.term);
    try std.testing.expect(std.mem.indexOf(u8, generated.stdout, "tool says no: generated") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated.stdout, "no_entry_sign") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated.stdout, ":ok:") == null);
    try std.testing.expectEqual(@as(usize, 2), try countMcpImages(std.testing.io, root));
}

fn countMcpImages(io: Io, root: []const u8) !usize {
    var dir = try Io.Dir.openDirAbsolute(io, root, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "mcp-") and std.mem.endsWith(u8, entry.name, ".png")) count += 1;
    }
    return count;
}

test "MCP protocol CLI drains a large duplex request, response, and fixture stderr" {
    const root = try @import("../../../testing/test_tmp.zig").make(allocator, std.testing.io, "mcp-protocol-duplex");
    defer {
        Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
        allocator.free(root);
    }
    var env = try environment(root);
    defer env.deinit();
    const payload = try allocator.alloc(u8, 1_300_000);
    defer allocator.free(payload);
    @memset(payload, 'q');
    const params = try std.json.Stringify.valueAlloc(allocator, .{ .payload = payload }, .{});
    defer allocator.free(params);
    const input = try std.fmt.allocPrint(allocator, "{s}\n", .{params});
    defer allocator.free(input);
    const result = try cli(&.{ "mcp", "request", "fixture/duplex", "--params", "-", "--", options.fixture, "mcp-protocol", "duplex" }, input, &env);
    defer result.deinit();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    const response = try parsed(result.stdout);
    defer response.deinit();
    try std.testing.expectEqualStrings("fixture/duplex", (try field(response.value, "method")).string);
    try std.testing.expectEqualStrings(payload, (try field(try field(response.value, "params"), "payload")).string);
    const large = (try field(response.value, "largeResponse")).string;
    try std.testing.expectEqual(@as(usize, 1_050_000), large.len);
    try std.testing.expect(std.mem.allEqual(u8, large, 'r'));
    const marker = "fixture-stderr:";
    try std.testing.expectEqual(marker.len * 131072 + 1, result.stderr.len);
    for (0..131072) |i| try std.testing.expectEqualStrings(marker, result.stderr[i * marker.len ..][0..marker.len]);
    try std.testing.expectEqual(@as(u8, '\n'), result.stderr[result.stderr.len - 1]);
}

fn waitMarker(io: Io, path: []const u8) !void {
    for (0..500) |_| {
        if (Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64))) |bytes| {
            const complete = std.mem.endsWith(u8, bytes, "\n");
            allocator.free(bytes);
            if (complete) return;
            try Io.sleep(io, .fromMilliseconds(4), .awake);
        } else |err| switch (err) {
            error.FileNotFound => try Io.sleep(io, .fromMilliseconds(4), .awake),
            else => return err,
        }
    }
    return error.MarkerTimeout;
}

test "MCP CLI interruption cleans open and closed pipe children" {
    const io = std.testing.io;
    const modes = [_][]const u8{ "mcp-protocol-stubborn", "mcp-protocol-closed" };
    for (modes) |mode| {
        const root = try @import("../../../testing/test_tmp.zig").make(allocator, io, mode);
        defer {
            Io.Dir.cwd().deleteTree(io, root) catch {};
            allocator.free(root);
        }
        var env = try environment(root);
        defer env.deinit();
        const marker = try std.fmt.allocPrint(allocator, "{s}/child.pid", .{root});
        defer allocator.free(marker);
        try env.put("MCP_PROTOCOL_GROUP_MARKER", marker);
        var fixture_group: ?std.posix.pid_t = null;
        defer if (fixture_group) |pgid| std.posix.kill(-pgid, .KILL) catch {};
        const argv = [_][]const u8{ options.launcher, "mcp", "request", "fixture/hang", "--", options.fixture, mode };
        var cli_child = try std.process.spawn(io, .{ .argv = &argv, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
        defer cli_child.kill(io);
        cli_child.stdin.?.close(io);
        cli_child.stdin = null;
        waitMarker(io, marker) catch |err| {
            std.posix.kill(cli_child.id.?, .INT) catch {};
            var out_buffer: [256]u8 = undefined;
            var out_reader = cli_child.stdout.?.readerStreaming(io, &out_buffer);
            const out = try out_reader.interface.allocRemaining(allocator, .limited(4096));
            defer allocator.free(out);
            var err_buffer: [256]u8 = undefined;
            var err_reader = cli_child.stderr.?.readerStreaming(io, &err_buffer);
            const diagnostics = try err_reader.interface.allocRemaining(allocator, .limited(4096));
            defer allocator.free(diagnostics);
            std.debug.print("fixture marker missing; cli out={s} err={s}\n", .{ out, diagnostics });
            return err;
        };
        const pid_text = try Io.Dir.cwd().readFileAlloc(io, marker, allocator, .limited(64));
        defer allocator.free(pid_text);
        const fixture_pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, pid_text, "\r\n"), 10);
        fixture_group = fixture_pid;
        try std.posix.kill(cli_child.id.?, .INT);
        var stdout_buffer: [256]u8 = undefined;
        var stdout_reader = cli_child.stdout.?.readerStreaming(io, &stdout_buffer);
        const stdout = try stdout_reader.interface.allocRemaining(allocator, .limited(4096));
        defer allocator.free(stdout);
        var stderr_buffer: [256]u8 = undefined;
        var stderr_reader = cli_child.stderr.?.readerStreaming(io, &stderr_buffer);
        const stderr = try stderr_reader.interface.allocRemaining(allocator, .limited(4096));
        defer allocator.free(stderr);
        cli_child.stdout.?.close(io);
        cli_child.stdout = null;
        cli_child.stderr.?.close(io);
        cli_child.stderr = null;
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 130 }, try cli_child.wait(io));
        try std.testing.expectEqual(@as(usize, 0), stdout.len);
        try std.testing.expectEqual(@as(usize, 0), stderr.len);
        std.posix.kill(fixture_pid, @fromBackingInt(0)) catch |err| switch (err) {
            error.ProcessNotFound => {
                fixture_group = null;
                continue;
            },
            else => return err,
        };
        return error.StubbornFixtureSurvived;
    }
}

test "MCP CLI interrupt after leader exit cleans its pipe-holding descendant" {
    const io = std.testing.io;
    const root = try @import("../../../testing/test_tmp.zig").make(allocator, io, "mcp-protocol-exited-leader");
    defer {
        Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    var env = try environment(root);
    defer env.deinit();
    const leader_marker = try std.fmt.allocPrint(allocator, "{s}/leader.pid", .{root});
    defer allocator.free(leader_marker);
    const child_ready_marker = try std.fmt.allocPrint(allocator, "{s}/descendant.ready", .{root});
    defer allocator.free(child_ready_marker);
    const ready_marker = try std.fmt.allocPrint(allocator, "{s}/group.ready", .{root});
    defer allocator.free(ready_marker);
    const done_marker = try std.fmt.allocPrint(allocator, "{s}/witness.done", .{root});
    defer allocator.free(done_marker);
    try env.put("MCP_PROTOCOL_GROUP_LEADER_MARKER", leader_marker);
    try env.put("MCP_PROTOCOL_DESCENDANT_READY_MARKER", child_ready_marker);
    try env.put("MCP_PROTOCOL_GROUP_READY_MARKER", ready_marker);
    try env.put("MCP_PROTOCOL_GROUP_DONE_MARKER", done_marker);

    var group_id: ?std.posix.pid_t = null;
    defer if (group_id) |pgid| std.posix.kill(-pgid, .KILL) catch {};
    const argv = [_][]const u8{ options.launcher, "mcp", "request", "fixture/hang", "--", options.fixture, "mcp-protocol-exited-leader" };
    var cli_child = try std.process.spawn(io, .{ .argv = &argv, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer cli_child.kill(io);
    cli_child.stdin.?.close(io);
    cli_child.stdin = null;

    try waitMarker(io, leader_marker);
    const leader_text = try Io.Dir.cwd().readFileAlloc(io, leader_marker, allocator, .limited(64));
    defer allocator.free(leader_text);
    const leader = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, leader_text, "\r\n"), 10);
    group_id = leader;
    // The witness publishes readiness only after the leader exits and the
    // stubborn descendant has joined its process group and kept both pipes open.
    try waitMarker(io, ready_marker);
    const ready_text = try Io.Dir.cwd().readFileAlloc(io, ready_marker, allocator, .limited(128));
    defer allocator.free(ready_text);
    var fields = std.mem.splitScalar(u8, ready_text, '\n');
    try std.testing.expectEqual(leader, try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, fields.next() orelse return error.MissingReadyLeader, "\r\n"), 10));
    const witness = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, fields.next() orelse return error.MissingReadyWitness, "\r\n"), 10);
    const descendant = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, fields.next() orelse return error.MissingReadyDescendant, "\r\n"), 10);
    try std.testing.expect(descendant != leader);
    try std.testing.expect(witness > 0);
    // The exited leader's process group remains present because the stubborn
    // descendant still owns the child's stdout/stderr pipes.
    try std.posix.kill(-leader, @fromBackingInt(0));
    try std.posix.kill(cli_child.id.?, @fromBackingInt(0));
    try std.posix.kill(cli_child.id.?, .INT);

    var stdout_buffer: [256]u8 = undefined;
    var stdout_reader = cli_child.stdout.?.readerStreaming(io, &stdout_buffer);
    const stdout = try stdout_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(stdout);
    var stderr_buffer: [256]u8 = undefined;
    var stderr_reader = cli_child.stderr.?.readerStreaming(io, &stderr_buffer);
    const stderr = try stderr_reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(stderr);
    cli_child.stdout.?.close(io);
    cli_child.stdout = null;
    cli_child.stderr.?.close(io);
    cli_child.stderr = null;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 130 }, try cli_child.wait(io));
    try std.testing.expectEqual(@as(usize, 0), stdout.len);
    try std.testing.expectEqual(@as(usize, 0), stderr.len);

    try waitMarker(io, done_marker);
    const done = try Io.Dir.cwd().readFileAlloc(io, done_marker, allocator, .limited(16));
    defer allocator.free(done);
    try std.testing.expectEqualStrings("reaped", std.mem.trimEnd(u8, done, "\r\n"));
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(descendant, @fromBackingInt(0)));
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(-leader, @fromBackingInt(0)));
    group_id = null;
}
