//! The documented resource tool is executable m8 in both public spellings.
const std = @import("std");
const doc = @import("../../../m8/doc.zig");
const toolbox = @import("../../../toolbox.zig");

test "MCP resource example parses in terminal and stored Markdown spellings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/examples/mcp-resource.md", allocator, .unlimited);

    var diagnostic: doc.Diagnostic = .{};
    const quote_start = (std.mem.indexOf(u8, source, "\n> * :runner::bash\n") orelse return error.StoredDefinitionMissing) + 1;
    var quoted: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, source[quote_start..], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, ">")) break;
        const inner = if (std.mem.startsWith(u8, line, "> ")) line[2..] else line[1..];
        try quoted.appendSlice(allocator, inner);
        try quoted.append(allocator, '\n');
    }
    const stored = try doc.parseMode(allocator, quoted.items, .md, &diagnostic);
    var stored_tool: ?doc.Record = null;
    for (stored) |record| {
        if (record.sigil == .tool and std.mem.eql(u8, record.value, "read-repo-file")) {
            stored_tool = record;
            break;
        }
    }
    const stored_record = stored_tool orelse return error.StoredMarkdownToolMissing;
    const stored_parsed = try toolbox.parse(allocator, .md, stored_record.value, stored_record.content orelse "");
    try std.testing.expectEqualStrings("read-repo-file", stored_parsed.name);
    try std.testing.expect(stored_parsed.command == .block);
    try std.testing.expectEqual(@as(usize, 1), stored_parsed.properties.len);
    try std.testing.expectEqualStrings("path", stored_parsed.properties[0].name);
    try std.testing.expect(std.mem.indexOf(u8, stored_record.content.?, "$__path__") != null);

    const fence_start = (std.mem.indexOf(u8, source, "```m8\n") orelse return error.TerminalDefinitionMissing) + "```m8\n".len;
    const fence_end = fence_start + (std.mem.indexOf(u8, source[fence_start..], "\n```") orelse return error.TerminalDefinitionUnclosed);
    const terminal_doc = try std.fmt.allocPrint(allocator, "{s}", .{source[fence_start..fence_end]});
    const terminal = try doc.parseMode(allocator, terminal_doc, .m8, &diagnostic);
    var terminal_tool: ?doc.Record = null;
    for (terminal) |record| {
        if (record.sigil == .tool and std.mem.eql(u8, record.value, "read-repo-file")) {
            terminal_tool = record;
            break;
        }
    }
    const terminal_record = terminal_tool orelse return error.TerminalToolMissing;
    const terminal_parsed = try toolbox.parse(allocator, .m8, terminal_record.value, terminal_record.content orelse "");
    try std.testing.expectEqualStrings("read-repo-file", terminal_parsed.name);
    try std.testing.expectEqual(@as(usize, 1), terminal_parsed.properties.len);
    try std.testing.expectEqualStrings("path", terminal_parsed.properties[0].name);
    try std.testing.expect(terminal_parsed.command == .block);
}
const options = @import("test_options");
const config = @import("../../../config.zig");
const test_allocator = std.testing.allocator;
const Io = std.Io;

fn extractWrapper(source: []const u8, alloc: std.mem.Allocator) ![]u8 {
    const start = std.mem.indexOf(u8, source, "▐ 🧰:read-repo-file\n") orelse return error.TerminalToolMissing;
    const bash = std.mem.indexOf(u8, source[start..], "│ ```bash\n") orelse return error.TerminalBashBlockMissing;
    var script: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, source[start + bash + "│ ```bash\n".len ..], '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, "│ ```")) return script.toOwnedSlice(alloc);
        if (!std.mem.startsWith(u8, line, "│ ")) return error.MalformedTerminalBashBlock;
        try script.appendSlice(alloc, line["│ ".len..]);
        try script.append(alloc, '\n');
    }
    return error.TerminalBashBlockUnclosed;
}

fn runMcpRequest(method: []const u8, params: []const u8, expected_uri: []const u8, case: []const u8, text: []const u8) !std.process.RunResult {
    var env: std.process.Environ.Map = .init(test_allocator);
    defer env.deinit();
    try env.put("HOME", "/tmp");
    try env.put("TMPDIR", "/tmp");
    try env.put("M8_MOB_DIR", "/tmp");
    try env.put("M8_CALL_ID", "mcp-resource-protocol-test");
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    try env.put("MCP_RESOURCE_EXPECT_URI", expected_uri);
    try env.put("MCP_RESOURCE_CASE", case);
    try env.put("MCP_RESOURCE_TEXT", text);
    return std.process.run(test_allocator, std.testing.io, .{
        .argv = &.{ options.launcher, "mcp", "request", method, "--params", params, "--", options.fixture, "mcp-resource" },
        .environ_map = &env,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
}

fn resultJson(result: std.process.RunResult, alloc: std.mem.Allocator) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, result.stdout, .{});
}

fn writeFile(io: Io, path: []const u8, bytes: []const u8) !void {
    const file = try Io.Dir.createFileAbsolute(io, path, .{ .permissions = .fromMode(0o700) });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

fn hasCommand(name: []const u8) bool {
    const result = std.process.run(test_allocator, std.testing.io, .{
        .argv = &.{ "bash", "-c", "command -v -- \"$1\" >/dev/null 2>&1", "check", name },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    }) catch return false;
    defer test_allocator.free(result.stdout);
    defer test_allocator.free(result.stderr);
    return result.term == .exited and result.term.exited == 0;
}

fn runWrapper(io: Io, wrapper: []const u8, shim_dir: []const u8, path: []const u8, uri: []const u8, case: []const u8, content: []const u8) !std.process.RunResult {
    const env_script = try std.fmt.allocPrint(test_allocator,
        "export PATH=\"$1:$PATH\" HOME=\"$1\" TMPDIR=\"$1\" M8_MOB_DIR=\"$1\" M8_CALL_ID=mcp-resource-test M8_REAL_LAUNCHER=\"$4\" M8_TEST_FIXTURE=\"$5\" MCP_RESOURCE_EXPECT_URI=\"$6\" MCP_RESOURCE_CASE=\"$7\" MCP_RESOURCE_TEXT=\"$8\" __path__=\"$3\" {s}=\"\" {s}=\"\" {s}=\"\"; exec bash \"$2\"\n",
        .{ config.dirs_var, config.user_root_var, config.data_root_var },
    );
    defer test_allocator.free(env_script);
    return std.process.run(test_allocator, io, .{
        .argv = &.{ "bash", "-c", env_script, "resource-test", shim_dir, wrapper, path, options.launcher, options.fixture, uri, case, content },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
}


test "required MCP resource RPC client contracts need no Bash or jq" {
    const cases = [_]struct { path: []const u8, uri: []const u8, text: []const u8 }{
        .{ .path = "space dir/a?#%雪.txt", .uri = "repo://files/space%20dir%2Fa%3F%23%25%E9%9B%AA.txt", .text = "fixture file: space dir/a?#%雪.txt" },
        .{ .path = "reserved !*()[];:@&=+$,?/雪", .uri = "repo://files/reserved%20%21%2A%28%29%5B%5D%3B%3A%40%26%3D%2B%24%2C%3F%2F%E9%9B%AA", .text = "fixture file: reserved !*()[];:@&=+$,?/雪" },
    };
    for (cases) |case| {
        const params = try std.fmt.allocPrint(test_allocator, "{{\"uri\":\"{s}\"}}", .{case.uri});
        defer test_allocator.free(params);
        const response = try runMcpRequest("resources/read", params, case.uri, "text", case.text);
        defer test_allocator.free(response.stdout);
        defer test_allocator.free(response.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, response.term);
        var parsed = try resultJson(response, test_allocator);
        defer parsed.deinit();
        const content = parsed.value.object.get("contents").?.array.items[0].object;
        try std.testing.expectEqualStrings(case.text, content.get("text").?.string);
        try std.testing.expectEqualStrings(case.uri, content.get("uri").?.string);
    }

    const binary = try runMcpRequest("resources/read", "{\"uri\":\"repo://files/binary\"}", "repo://files/binary", "binary", "unused");
    defer test_allocator.free(binary.stdout);
    defer test_allocator.free(binary.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, binary.term);
    var binary_json = try resultJson(binary, test_allocator);
    defer binary_json.deinit();
    const binary_content = binary_json.value.object.get("contents").?.array.items[0].object;
    try std.testing.expectEqualStrings("AAEC/w==", binary_content.get("blob").?.string);
    try std.testing.expect(binary_content.get("text") == null);

    const rpc_error = try runMcpRequest("resources/read", "{\"uri\":\"repo://files/upstream-error\"}", "repo://files/upstream-error", "error", "unused");
    defer test_allocator.free(rpc_error.stdout);
    defer test_allocator.free(rpc_error.stderr);
    try std.testing.expect(rpc_error.term != .exited or rpc_error.term.exited != 0);
    try std.testing.expect(std.mem.indexOf(u8, rpc_error.stderr, "RPC") != null or std.mem.indexOf(u8, rpc_error.stderr, "error") != null);

    const first_page = try runMcpRequest("resources/list", "{}", "", "text", "unused");
    defer test_allocator.free(first_page.stdout);
    defer test_allocator.free(first_page.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, first_page.term);
    var first_json = try resultJson(first_page, test_allocator);
    defer first_json.deinit();
    const first_result = first_json.value.object;
    try std.testing.expectEqualStrings("repo://files/README.md", first_result.get("resources").?.array.items[0].object.get("uri").?.string);
    try std.testing.expectEqualStrings("page-2", first_result.get("nextCursor").?.string);

    const second_page = try runMcpRequest("resources/list", "{\"cursor\":\"page-2\"}", "", "text", "unused");
    defer test_allocator.free(second_page.stdout);
    defer test_allocator.free(second_page.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, second_page.term);
    var second_json = try resultJson(second_page, test_allocator);
    defer second_json.deinit();
    try std.testing.expectEqualStrings("repo://files/second.txt", second_json.value.object.get("resources").?.array.items[0].object.get("uri").?.string);

    const templates = try runMcpRequest("resources/templates/list", "{}", "", "text", "unused");
    defer test_allocator.free(templates.stdout);
    defer test_allocator.free(templates.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, templates.term);
    var templates_json = try resultJson(templates, test_allocator);
    defer templates_json.deinit();
    try std.testing.expectEqualStrings("repo://files/{path}", templates_json.value.object.get("resourceTemplates").?.array.items[0].object.get("uriTemplate").?.string);
}

test "optional extracted Bash+jq wrapper checks text projection and failure behavior" {
    if (!hasCommand("bash") or !hasCommand("jq")) {
        std.debug.print("skip: resource wrapper runtime test requires Bash and jq\n", .{});
        return error.SkipZigTest;
    }
    const io = std.testing.io;
    const dir = try @import("../../../testing/test_tmp.zig").make(test_allocator, io, "mcp-resource-wrapper");
    defer {
        Io.Dir.cwd().deleteTree(io, dir) catch {};
        test_allocator.free(dir);
    }
    const source = try Io.Dir.cwd().readFileAlloc(io, "docs/examples/mcp-resource.md", test_allocator, .unlimited);
    defer test_allocator.free(source);
    const script = try extractWrapper(source, test_allocator);
    defer test_allocator.free(script);
    const wrapper = try std.fs.path.join(test_allocator, &.{ dir, "resource-wrapper.sh" });
    defer test_allocator.free(wrapper);
    try writeFile(io, wrapper, script);
    const shim_dir = try std.fs.path.join(test_allocator, &.{ dir, "bin" });
    defer test_allocator.free(shim_dir);
    try Io.Dir.cwd().createDir(io, shim_dir, .default_dir);
    const shim = try std.fs.path.join(test_allocator, &.{ shim_dir, "m8" });
    defer test_allocator.free(shim);
    try writeFile(io, shim,
        "#!/usr/bin/env bash\n" ++
        "set -e\n" ++
        "if [[ ${1-} == service && ${2-} == connect && ${3-} == myRepo && ${4-} == 0 ]]; then\n" ++
        "  exec \"$M8_TEST_FIXTURE\" mcp-resource\n" ++
        "fi\n" ++
        "exec \"$M8_REAL_LAUNCHER\" \"$@\"\n");

    const cases = [_]struct { path: []const u8, uri: []const u8, result: []const u8 }{
        .{ .path = "space dir/a?#%雪.txt", .uri = "repo://files/space%20dir%2Fa%3F%23%25%E9%9B%AA.txt", .result = "fixture file: space dir/a?#%雪.txt" },
        .{ .path = "reserved !*()[];:@&=+$,?/雪", .uri = "repo://files/reserved%20%21%2A%28%29%5B%5D%3B%3A%40%26%3D%2B%24%2C%3F%2F%E9%9B%AA", .result = "fixture file: reserved !*()[];:@&=+$,?/雪" },
    };
    for (cases) |case| {
        const result = try runWrapper(io, wrapper, shim_dir, case.path, case.uri, "text", case.result);
        defer test_allocator.free(result.stdout);
        defer test_allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        const expected_output = try std.fmt.allocPrint(test_allocator, "{s}\n", .{case.result});
        defer test_allocator.free(expected_output);
        try std.testing.expectEqualStrings(expected_output, result.stdout);
    }
    const binary = try runWrapper(io, wrapper, shim_dir, "binary", "repo://files/binary", "binary", "ignored");
    defer test_allocator.free(binary.stdout);
    defer test_allocator.free(binary.stderr);
    try std.testing.expect(binary.term != .exited or binary.term.exited != 0);
    const rpc_error = try runWrapper(io, wrapper, shim_dir, "upstream-error", "repo://files/upstream-error", "error", "ignored");
    defer test_allocator.free(rpc_error.stdout);
    defer test_allocator.free(rpc_error.stderr);
    try std.testing.expect(rpc_error.term != .exited or rpc_error.term.exited != 0);
}
