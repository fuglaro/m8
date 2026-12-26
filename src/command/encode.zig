//! `encode` — a ledger, in some other format.
//!
//! The ledger arrives on stdin, and every 🧠 in it is expanded into what it
//! names. What comes out is one api's view of that.
//!
//! `m8` is a format like any other here, which is why `m8 encode m8` is how a
//! chat gets flattened into a single document. It is the only one that loses
//! nothing.

const std = @import("std");
const codec = @import("../codec.zig");
const config = @import("../config.zig");
const address = @import("../address.zig");
const agent = @import("../agent.zig");
const ledger = @import("../ledger.zig");
const doc = @import("../m8/doc.zig");
const model = @import("../m8/model.zig");
const api = @import("../api.zig");
const link = @import("../link.zig");
const Ctx = api.Ctx;

pub const command: api.Command = .{
    .name = "encode",
    .summary = "write a ledger as some api's request",
    .run = run,
    .help = help,
};

fn run(ctx: Ctx) !u8 {
    // m8 is the lossless view of a ledger, so it is the useful default when
    // no projection was requested explicitly.
    var name: []const u8 = "m8";
    var breaks: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < ctx.args.len) : (i += 1) {
        const arg = ctx.args[i];
        if (!std.mem.eql(u8, arg, "--break")) {
            name = arg;
            continue;
        }
        i += 1;
        if (i == ctx.args.len) {
            try ctx.err.writeAll("m8 encode: `--break` is followed by the name to stop at\n");
            return 1;
        }
        // A 🧠 line pasted in names what it printed, mark and all.
        try breaks.append(ctx.arena, address.body(ctx.args[i]) orelse ctx.args[i]);
    }
    const c = codec.find(name) orelse {
        try ctx.err.print("m8 encode: no format named '{s}'\n", .{name});
        try ctx.err.flush();
        return 1;
    };

    const arena = ctx.arena;
    var diagnostic: ledger.Diagnostic = .{};
    const given = ledger.parseInput(arena, ctx.in, &diagnostic) catch |err|
        return diagnostic.report(ctx.err, "m8 encode", err);
    const dirs = try config.discover(arena, ctx.io, ctx.env);
    const expanded = ledger.expandInput(arena, ctx.io, dirs, given, .{ .names = breaks.items }, &diagnostic) catch |err|
        return diagnostic.report(ctx.err, "m8 encode", err);
    const input = ledger.withInheritedInitDiagnosed(arena, ctx.io, dirs, expanded, &diagnostic) catch |err|
        return diagnostic.report(ctx.err, "m8 encode", err);

    const env = try api.childEnvironment(arena, ctx, &.{});
    const handed = try link.handOver(arena, ctx.io, dirs, env, input.records);
    try ctx.out.writeAll(try c.encode(arena, handed, try target(ctx, input)));
    return 0;
}

/// Provider defaults and model parameters are translated only when the
/// selected provider declares a `param_keys` table. Without one, legacy
/// pass-through behavior is retained.
fn target(ctx: Ctx, input: ledger.Ledger) !codec.Target {
    const def = try agent.projectLocated(ctx.arena, input, ctx.err, "m8 encode");
    var source: std.ArrayList(model.Param) = .empty;
    const matching_provider = def.provider.len > 0 and
        std.mem.eql(u8, ctx.env.get("M8_PROVIDER_NAME") orelse "", def.provider);
    if (matching_provider) {
        var it = ctx.env.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "M8_PROVIDER_param_values") or
                std.mem.eql(u8, key, "M8_PROVIDER_param_keys")) continue;
            const prefix = "M8_PROVIDER_param_";
            if (!std.mem.startsWith(u8, key, prefix)) continue;
            const field = key[prefix.len..];
            if (field.len == 0) continue;
            for (def.params) |p| {
                if (std.mem.eql(u8, p.key, field)) break;
            } else if (model.json(ctx.arena, entry.value_ptr.*) != .null) {
                try source.append(ctx.arena, .{ .key = field, .value = entry.value_ptr.* });
            }
        }
    }
    for (def.params) |p| {
        if (model.json(ctx.arena, p.value) == .null) {
            // A model-level null explicitly removes a provider default.
            for (source.items, 0..) |old, i| if (std.mem.eql(u8, old.key, p.key)) {
                _ = source.orderedRemove(i);
                break;
            };
        } else {
            var replaced = false;
            for (source.items) |*old| if (std.mem.eql(u8, old.key, p.key)) {
                old.value = p.value;
                replaced = true;
                break;
            };
            if (!replaced) try source.append(ctx.arena, p);
        }
    }

    const mapping_text = if (matching_provider) ctx.env.get("M8_PROVIDER_param_keys") else null;
    const values_text = if (matching_provider) ctx.env.get("M8_PROVIDER_param_values") else null;
    const mapping = if (mapping_text) |text|
        (try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{}))
    else
        null;
    const values = if (values_text) |text|
        (try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{}))
    else
        null;
    if (mapping) |m| if (m != .object) return error.BadProviderParams;
    if (values) |v| if (v != .object) return error.BadProviderParamValues;

    var params: std.ArrayList(model.Param) = .empty;
    for (source.items) |p| {
        try appendTranslated(ctx.arena, &params, p, mapping, values);
    }
    return .{
        .mode = ctx.mode,
        .model = def.model,
        .params = params.items,
        .tools = try agent.offer(ctx.arena, def),
        .stream = true,
    };
}

fn appendTranslated(
    arena: std.mem.Allocator,
    params: *std.ArrayList(model.Param),
    source: model.Param,
    mapping: ?std.json.Value,
    values: ?std.json.Value,
) !void {
    var key = source.key;
    var path: []const []const u8 = &.{};
    if (mapping) |table| {
        const destination = table.object.get(source.key) orelse return error.UnmappedModelParam;
        switch (destination) {
            .null => return error.BadProviderParamPath,
            .string => |name| key = name,
            .array => |segments| {
                if (segments.items.len == 0) return error.EmptyProviderParamPath;
                var path_list: std.ArrayList([]const u8) = .empty;
                for (segments.items) |segment| {
                    if (segment != .string or segment.string.len == 0) return error.BadProviderParamPath;
                    try path_list.append(arena, segment.string);
                }
                path = path_list.items;
                key = path[0];
            },
            else => return error.BadProviderParamPath,
        }
    }

    var value = model.json(arena, source.value);
    if (values) |table| {
        if (table.object.get(source.key)) |translations| {
            if (translations != .object) return error.BadProviderParamValues;
            if (value == .string) {
                if (translations.object.get(value.string)) |translated| value = translated;
            }
        }
    }
    const serialized = try std.json.Stringify.valueAlloc(arena, value, .{});
    try params.append(arena, .{ .key = key, .path = path, .value = serialized });
}

test "provider param env defaults preserve names and explicit values override" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    var invocation = try Invocation.init();
    defer invocation.deinit();
    try invocation.env.put("M8_PROVIDER_NAME", "local");
    try invocation.env.put("M8_PROVIDER_param_temperature", "0.4");
    try invocation.env.put("M8_PROVIDER_param_x-y_A", "[1,\"x\"]");
    try invocation.env.put("M8_PROVIDER_param_omit", "null");
    try invocation.env.put("M8_PROVIDER_params_temperature", "99");
    const ctx = invocation.ctx(&.{}, null);
    var diag: doc.Diagnostic = .{};
    const records = try doc.parse(ctx.arena, "* :brain::/local/tiny,m8(parallelwait):10,m8(parallelthreads):3,temperature:0.2,x-y_A:null,max_tokens:10\n", &diag);
    const params = (try target(ctx, .{ .records = records })).params;
    try std.testing.expectEqual(@as(usize, 2), params.len);
    try std.testing.expectEqualStrings("temperature", params[0].key);
    try std.testing.expectEqualStrings("0.2", params[0].value);
    try std.testing.expectEqualStrings("max_tokens", params[1].key);
    try std.testing.expectEqualStrings("10", params[1].value);
}

test "provider param defaults require matching selection" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    var invocation = try Invocation.init();
    defer invocation.deinit();
    try invocation.env.put("M8_PROVIDER_param_temperature", "0.4");
    const ctx = invocation.ctx(&.{}, null);
    var diag: doc.Diagnostic = .{};
    const records = try doc.parse(ctx.arena, "* :brain::/local/tiny\n", &diag);
    try std.testing.expectEqual(@as(usize, 0), (try target(ctx, .{ .records = records })).params.len);
    try invocation.env.put("M8_PROVIDER_NAME", "elsewhere");
    try std.testing.expectEqual(@as(usize, 0), (try target(ctx, .{ .records = records })).params.len);
}

test "provider config defaults reach request fields verbatim" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    const provider_mod = @import("../provider.zig");
    const responses = @import("../codec/openai_responses.zig");
    var invocation = try Invocation.init();
    defer invocation.deinit();
    const arena = invocation.arena.allocator();
    const config_json = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"local":{"cmd":["unused"],"param_store":false,"param_maxOutputTokens":12,"param_exact-Name":["x"],"param_removed":null}}
    , .{});
    const configured = try provider_mod.read(arena, config_json.object, "local");
    try provider_mod.addEnvironment(arena, configured, &invocation.env);
    const ctx = invocation.ctx(&.{}, null);
    var diag: doc.Diagnostic = .{};
    const records = try doc.parse(ctx.arena, "* :brain::/local/tiny\n", &diag);
    const params = (try target(ctx, .{ .records = records })).params;
    const body = try responses.encode(arena, &.{}, .{ .model = "mock", .params = params });
    const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    try std.testing.expect(!request.object.get("store").?.bool);
    try std.testing.expectEqual(@as(i64, 12), request.object.get("maxOutputTokens").?.integer);
    try std.testing.expectEqualStrings("x", request.object.get("exact-Name").?.array.items[0].string);
    try std.testing.expect(request.object.get("removed") == null);
    try std.testing.expect(request.object.get("include") == null);
}

test "provider parameter paths and enum values translate into nested request fields" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    var invocation = try Invocation.init();
    defer invocation.deinit();
    try invocation.env.put("M8_PROVIDER_NAME", "test-provider");
    try invocation.env.put("M8_PROVIDER_param_keys", "{\"reasoning_effort\":[\"reasoning\",\"effort\"],\"trace\":\"trace\"}");
    try invocation.env.put("M8_PROVIDER_param_values", "{\"reasoning_effort\":{\"high\":44000}}");
    const ctx = invocation.ctx(&.{}, null);
    var diag: doc.Diagnostic = .{};
    const records = try doc.parse(ctx.arena, "* :brain::/test-provider/model,reasoning_effort:high,trace:{\"enabled\":true}\\n", &diag);
    const params = (try target(ctx, .{ .records = records })).params;
    try std.testing.expectEqual(@as(usize, 2), params.len);
    try std.testing.expectEqualStrings("reasoning", params[0].key);
    try std.testing.expectEqual(@as(usize, 2), params[0].path.len);
    try std.testing.expectEqualStrings("effort", params[0].path[1]);
    try std.testing.expectEqualStrings("44000", params[0].value);
    try std.testing.expectEqualStrings("trace", params[1].key);
    try std.testing.expectEqual(@as(usize, 0), params[1].path.len);
}
fn help(ctx: Ctx, w: *std.Io.Writer) !void {
    _ = ctx;
    try w.writeAll(
        \\  m8 encode [--break NAME]... [FORMAT]
        \\
        \\Reads a ledger from stdin and writes one API's view of it. With no
        \\FORMAT, writes m8, the lossless format. 🧠 references are expanded
        \\into what they name.
        \\
        \\EXAMPLES:
        \\
        \\  m8 say --no-send :demo/mathy | m8 encode m8 >ledger.md
        \\  m8 encode openai-completions <ledger.md >request.json
        \\
        \\FORMATS:
        \\
        \\Encoding is total and projects away what the target cannot express;
        \\the source ledger retains it. `m8` shows the whole ledger and is
        \\useful for flattening a chat. A 🔗 file is sent as its provider
        \\entry's `upload` specifies; absent or failed upload is an error.
        \\
        \\OPTIONS:
        \\
        \\  --break NAME  Leave 🧠 references named NAME unexpanded, so output
        \\                is the ledger from there on. NAME is the 🧠 name: a
        \\                turn or an agent.
        \\
        \\  m8 say --no-send :demo/mathy | m8 encode --break mathy/+/tduyxbutjb
        \\  m8 say --no-send :demo/mathy | m8 encode --break mathy
        \\
        \\PROVIDER DEFAULTS:
        \\
        \\A provider pipeline may set defaults in M8_PROVIDER_param_NAME, where
        \\NAME is the request field. Defaults apply only when
        \\M8_PROVIDER_NAME matches the model provider. Explicit model parameters
        \\override defaults; null omits the field. Standalone encoding has no
        \\provider defaults.
        \\
    );
    try codec.list(w);
}

test "encode reports an unavailable format in one line" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    var invocation = try Invocation.init();
    defer invocation.deinit();
    try std.testing.expectEqual(@as(u8, 1), try command.run(invocation.ctx(&.{"not-a-format"}, null)));
    try std.testing.expectEqualStrings("", invocation.out.written());
    try std.testing.expectEqualStrings(
        "m8 encode: no format named 'not-a-format'\n",
        invocation.err.written(),
    );
}

test "encode locates nested include errors and both tool owners" {
    const testing = std.testing;
    const Invocation = @import("../command_input_test.zig").Invocation;
    var invocation = try Invocation.init();
    defer invocation.deinit();
    var ctx = invocation.ctx(&.{"m8"}, null);
    const root = try @import("../testing/test_tmp.zig").make(ctx.arena, ctx.io, "m8-encode-diagnostic");
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(ctx.io, root) catch {};
    try invocation.env.put("M8_CALL_ID", "fixture");
    try invocation.env.put(config.dirs_var, root);
    const outer = try std.fs.path.join(ctx.arena, &.{ root, try config.nameFile(ctx.arena, "demo/outer") });
    const inner = try std.fs.path.join(ctx.arena, &.{ root, try config.nameFile(ctx.arena, "demo/inner") });
    try cwd.createDirPath(ctx.io, std.fs.path.dirname(outer).?);
    try cwd.createDirPath(ctx.io, std.fs.path.dirname(inner).?);
    try cwd.writeFile(ctx.io, .{ .sub_path = outer, .data = "\n* :brain::demo/inner\n" });
    const cases = [_]struct { body: []const u8, suffix: []const u8, detail: []const u8 }{
        .{ .body = "* :brain::demo/missing\n", .suffix = "", .detail = "include chain: demo/outer -> demo/inner -> demo/missing" },
        .{ .body = "* :brain::demo/outer\n", .suffix = "", .detail = "include chain: demo/outer -> demo/inner -> demo/outer" },
        .{ .body = "\n* :not-a-sigil::\n", .suffix = "", .detail = "demo/inner" },
        .{ .body = "* :toolbox::runner bad-name value\n", .suffix = "", .detail = "tool 'runner': invalid environment name 'bad-name'" },
        .{ .body = "* :toolbox::runner\n  > `echo` `one`\n", .suffix = "\n* :toolbox::runner\n  > `echo` `two`\n", .detail = "previous definition: " },
    };
    for (cases) |case| {
        try cwd.writeFile(ctx.io, .{ .sub_path = inner, .data = case.body });
        ctx.in = try std.mem.concat(ctx.arena, u8, &.{ "* :brain::demo/outer\n", case.suffix });
        invocation.err.clearRetainingCapacity();
        try testing.expectError(error.Said, command.run(ctx));
        const message = invocation.err.written();
        const location = try std.fmt.allocPrint(ctx.arena, "{s}:{d}", .{ inner, if (case.body[0] == '\n') @as(usize, 2) else 1 });
        try testing.expect(std.mem.indexOf(u8, message, location) != null);
        try testing.expect(std.mem.indexOf(u8, message, case.detail) != null);
        if (case.suffix.len != 0) {
            try testing.expect(std.mem.indexOf(u8, message, "stdin:3: conflicting definition for tool 'runner'") != null);
            try testing.expect(std.mem.indexOf(u8, message, "included from stdin:1") != null);
        }
    }
    try testing.expectEqualStrings("", invocation.out.written());
}
