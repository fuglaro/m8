//! MCP tools/list pagination, selection, and m8 definition generation.
const std = @import("std");
const doc = @import("../../m8/doc.zig");
const toolbox = @import("../../toolbox.zig");
const argline = @import("../call/argline.zig");

pub const Invoke = *const fn (context: *anyopaque, method: []const u8, params: std.json.Value) anyerror!std.json.Value;
pub const Client = struct { context: *anyopaque, invoke: Invoke };

fn field(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

/// Fetch all pages and return the tools array. Cursor repetition is rejected
/// rather than turning a broken server into an infinite CLI invocation.
pub fn list(a: std.mem.Allocator, client: Client) !std.json.Array {
    var tools: std.json.Array = .init(a);
    var cursor: ?[]const u8 = null;
    var seen: std.ArrayList([]const u8) = .empty;
    while (true) {
        var p: std.json.ObjectMap = .empty;
        if (cursor) |c| try p.put(a, "cursor", .{ .string = c });
        const result = try client.invoke(client.context, "tools/list", .{ .object = p });
        const entries = field(result, "tools") orelse return error.InvalidToolsList;
        if (entries != .array) return error.InvalidToolsList;
        for (entries.array.items) |item| try tools.append(item);
        const next = field(result, "nextCursor") orelse break;
        if (next != .string) return error.InvalidToolsList;
        if (next.string.len == 0) break;
        for (seen.items) |prior| if (std.mem.eql(u8, prior, next.string)) return error.RepeatedCursor;
        try seen.append(a, next.string);
        cursor = next.string;
    }
    return tools;
}

pub fn selected(a: std.mem.Allocator, all: std.json.Array, names: []const []const u8) !std.json.Array {
    var out: std.json.Array = .init(a);
    if (names.len == 0) return all;
    for (names) |name| {
        var found = false;
        for (all.items) |tool| {
            const n = field(tool, "name") orelse continue;
            if (n == .string and std.mem.eql(u8, n.string, name)) {
                try out.append(tool);
                found = true;
                break;
            }
        }
        if (!found) return error.ToolNotFound;
    }
    return out;
}

fn appendCommandWord(a: std.mem.Allocator, out: *std.ArrayList(u8), word: []const u8) !void {
    if (std.mem.indexOfAny(u8, word, "`\r\n") != null) return error.UnrepresentableCommand;
    try out.append(a, '`');
    try out.appendSlice(a, word);
    try out.append(a, '`');
}

fn safeFlatSchema(a: std.mem.Allocator, schema: std.json.Value) !?[]toolbox.Property {
    if (schema != .object) return null;
    var root_it = schema.object.iterator();
    while (root_it.next()) |entry| {
        const k = entry.key_ptr.*;
        if (!std.mem.eql(u8, k, "type") and !std.mem.eql(u8, k, "properties") and !std.mem.eql(u8, k, "required") and !std.mem.eql(u8, k, "title")) return null;
    }
    const typ = field(schema, "type") orelse return null;
    if (typ != .string or !std.mem.eql(u8, typ.string, "object")) return null;
    const props_val = field(schema, "properties") orelse return null;
    if (props_val != .object) return null;
    var required_names: std.StringHashMap(void) = .init(a);
    if (field(schema, "required")) |req| {
        if (req != .array) return null;
        for (req.array.items) |r| {
            if (r != .string) return null;
            if (!props_val.object.contains(r.string)) return null;
            try required_names.put(r.string, {});
        }
    }
    var props: std.ArrayList(toolbox.Property) = .empty;
    var it = props_val.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (name.len == 0 or std.mem.indexOfAny(u8, name, ".`?") != null) return null;
        for (name) |byte| if (std.ascii.isWhitespace(byte)) return null;
        const spec = entry.value_ptr.*;
        if (spec != .object) return null;
        var base: []const u8 = undefined;
        var nullable_union = false;
        if (field(spec, "type")) |sv| {
            if (sv != .string) return null;
            base = sv.string;
        } else if (field(spec, "anyOf")) |any_of| {
            if (any_of != .array or any_of.array.items.len != 2 or required_names.contains(name)) return null;
            var scalar: ?[]const u8 = null;
            var has_null = false;
            for (any_of.array.items) |variant| {
                const variant_type = field(variant, "type") orelse return null;
                if (variant_type != .string) return null;
                if (std.mem.eql(u8, variant_type.string, "null")) {
                    if (has_null) return null;
                    has_null = true;
                } else {
                    if (scalar != null or !scalarType(variant_type.string)) return null;
                    scalar = variant_type.string;
                }
            }
            if (!has_null) return null;
            base = scalar orelse return null;
            nullable_union = true;
        } else return null;
        var extras: std.ArrayList(toolbox.Extra) = .empty;
        var array = false;
        if (std.mem.eql(u8, base, "array")) {
            array = true;
            const items = field(spec, "items") orelse return null;
            if (items != .object) return null;
            var item_it = items.object.iterator();
            while (item_it.next()) |item_entry| {
                if (!std.mem.eql(u8, item_entry.key_ptr.*, "type") and !supportedParameterKeyword(item_entry.key_ptr.*)) return null;
            }
            const item_type = field(items, "type") orelse return null;
            if (item_type != .string or !scalarType(item_type.string)) return null;
            base = item_type.string;
            try extras.append(a, .{ .key = "items", .value = items });
        } else if (!scalarType(base)) return null;
        var desc: std.ArrayList(u8) = .empty;
        if (field(spec, "title")) |title| {
            if (title != .string) return null;
            if (!titleMatchesName(name, title.string)) try desc.appendSlice(a, title.string);
        }
        var sit = spec.object.iterator();
        while (sit.next()) |se| {
            const key = se.key_ptr.*;
            if (std.mem.eql(u8, key, "type") or (nullable_union and std.mem.eql(u8, key, "anyOf")) or std.mem.eql(u8, key, "title")) continue;
            if (std.mem.eql(u8, key, "description")) {
                if (se.value_ptr.* != .string) return null;
                if (se.value_ptr.string.len > 0) {
                    if (desc.items.len > 0) try desc.appendSlice(a, " — ");
                    try desc.appendSlice(a, se.value_ptr.string);
                }
            } else if (std.mem.eql(u8, key, "format")) {
                if (se.value_ptr.* != .string) return null;
                try appendDescriptionNote(a, &desc, try std.fmt.allocPrint(a, "Format: {s}.", .{se.value_ptr.string}));
            } else if (std.mem.eql(u8, key, "examples")) {
                if (se.value_ptr.* != .array) return null;
                const examples = try std.json.Stringify.valueAlloc(a, se.value_ptr.*, .{});
                try appendDescriptionNote(a, &desc, try std.fmt.allocPrint(a, "Examples: {s}.", .{examples}));
            } else if (std.mem.eql(u8, key, "deprecated")) {
                if (se.value_ptr.* != .bool) return null;
                if (se.value_ptr.bool) try appendDescriptionNote(a, &desc, "Deprecated; avoid using this parameter.");
            } else if (std.mem.eql(u8, key, "readOnly")) {
                if (se.value_ptr.* != .bool) return null;
                if (se.value_ptr.bool) try appendDescriptionNote(a, &desc, "Read-only; do not provide this parameter.");
            } else if (std.mem.eql(u8, key, "writeOnly")) {
                if (se.value_ptr.* != .bool) return null;
                if (se.value_ptr.bool) try appendDescriptionNote(a, &desc, "Write-only parameter.");
            } else if (array and std.mem.eql(u8, key, "items")) {
                continue;
            } else if (supportedParameterKeyword(key)) {
                try extras.append(a, .{ .key = key, .value = se.value_ptr.* });
            } else return null;
        }
        const type_name = if (array) try std.fmt.allocPrint(a, "{s}[]", .{base}) else base;
        try props.append(a, .{ .name = name, .type = type_name, .description = desc.items, .required = required_names.contains(name), .extras = try extras.toOwnedSlice(a) });
    }
    return try props.toOwnedSlice(a);
}
fn scalarType(s: []const u8) bool {
    inline for (.{ "string", "number", "integer", "boolean", "null" }) |t| if (std.mem.eql(u8, s, t)) return true;
    return false;
}

fn titleMatchesName(name: []const u8, title: []const u8) bool {
    var ni: usize = 0;
    var ti: usize = 0;
    while (true) {
        while (ni < name.len and !std.ascii.isAlphanumeric(name[ni]) and name[ni] < 0x80) : (ni += 1) {}
        while (ti < title.len and !std.ascii.isAlphanumeric(title[ti]) and title[ti] < 0x80) : (ti += 1) {}
        if (ni == name.len or ti == title.len) return ni == name.len and ti == title.len;
        if (std.ascii.toLower(name[ni]) != std.ascii.toLower(title[ti])) return false;
        ni += 1;
        ti += 1;
    }
}

fn appendDescriptionNote(a: std.mem.Allocator, desc: *std.ArrayList(u8), note: []const u8) !void {
    if (desc.items.len > 0) try desc.append(a, ' ');
    try desc.appendSlice(a, note);
}

fn supportedParameterKeyword(s: []const u8) bool {
    inline for (.{
        "default", "enum", "const", "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf",
        "minLength", "maxLength", "pattern", "minItems", "maxItems", "uniqueItems",
    }) |key| if (std.mem.eql(u8, s, key)) return true;
    return false;
}

/// Generate actual m8 toolbox records, expanding schemas when the pretty form
/// can represent every advertised constraint without loss.
pub fn m8Definitions(a: std.mem.Allocator, advertised: std.json.Array, command: []const []const u8, mode: doc.Mode) ![]const u8 {
    if (command.len == 0) return error.MissingCommand;
    var result: std.Io.Writer.Allocating = .init(a);
    var labels: std.ArrayList([]const u8) = .empty;
    for (advertised.items) |tool| {
        const name = field(tool, "name") orelse return error.InvalidTool;
        if (name != .string or name.string.len == 0) return error.InvalidTool;
        const description: std.json.Value = field(tool, "description") orelse .{ .string = "" };
        const schema: std.json.Value = field(tool, "inputSchema") orelse .{ .object = .empty };
        const name_json = try std.json.Stringify.valueAlloc(a, name, .{});
        const schema_json = try std.json.Stringify.valueAlloc(a, schema, .{});
        const name_is_literal = std.mem.indexOfAny(u8, name.string, "`\r\n{}") == null and std.mem.indexOf(u8, name.string, "{{") == null;
        const expanded = if (name_is_literal) try safeFlatSchema(a, schema) else null;
        const required_args = blk: {
            if (expanded) |properties| {
                for (properties) |p| if (p.required) break :blk true;
                break :blk false;
            }
            const required = field(schema, "required") orelse break :blk false;
            break :blk required == .array and required.array.items.len > 0;
        };
        const label = try uniqueLabel(a, &labels, name.string);
        const literal_name = std.mem.indexOfAny(u8, name.string, "`\r\n{}") == null and std.mem.indexOf(u8, name.string, "{{") == null;
        var body: std.ArrayList(u8) = .empty;
        var description_lines = std.mem.splitScalar(u8, if (description == .string) description.string else "", '\n');
        while (description_lines.next()) |line| {
            try body.appendSlice(a, "> ");
            try body.appendSlice(a, line);
            try body.append(a, '\n');
        }
        try appendCommandWord(a, &body, "m8");
        try body.append(a, ' ');
        try appendCommandWord(a, &body, "call");
        try body.append(a, ' ');
        try appendCommandWord(a, &body, "--no-wrap");
        try body.append(a, ' ');
        try appendCommandWord(a, &body, "m8");
        try body.append(a, ' ');
        try appendCommandWord(a, &body, "mcp");
        try body.append(a, ' ');
        try appendCommandWord(a, &body, "tool-call");
        try body.append(a, ' ');
        if (literal_name) {
            try appendCommandWord(a, &body, name.string);
        } else {
            try appendCommandWord(a, &body, "{{tool|}}");
        }
        try body.append(a, ' ');
        try appendCommandWord(a, &body, if (expanded != null and literal_name) "{{|--arguments}}" else "{{arguments|--arguments}}");
        try body.append(a, ' ');
        try appendCommandWord(a, &body, "--");
        for (command) |word| {
            try body.append(a, ' ');
            try appendCommandWord(a, &body, word);
        }
        try body.append(a, '\n');
        if (!literal_name) {
            try body.appendSlice(a, "* `tool` **string**\n  MCP tool name; default to ");
            try body.appendSlice(a, name_json);
            try body.append(a, '\n');
        }
        if (expanded) |properties| {
            const rendered = try toolbox.render(a, .md, .{ .name = name.string, .properties = properties });
            try body.appendSlice(a, rendered);
        } else {
            try body.appendSlice(a, if (required_args) "* `arguments` **object**\n" else "* `arguments?` **object**\n");
            try body.appendSlice(a, "  Pass the complete arguments object matching this JSON Schema; the MCP server validates it: ");
            try body.appendSlice(a, schema_json);
            try body.append(a, '\n');
        }
        const definition = try toolbox.parse(a, .md, label, body.items);
        const content = try toolbox.render(a, mode, definition);
        try doc.write(&result.writer, mode, .{ .sigil = .tool, .value = label, .content = content });
        if (labels.items.len < advertised.items.len) try result.writer.writeByte('\n');
    }
    return result.written();
}

fn uniqueLabel(a: std.mem.Allocator, labels: *std.ArrayList([]const u8), name: []const u8) ![]const u8 {
    var base: std.ArrayList(u8) = .empty;
    for (name) |byte| {
        if (byte != '\r' and byte != '\n') try base.append(a, byte);
    }
    if (base.items.len == 0) try base.appendSlice(a, "tool");

    var candidate = try a.dupe(u8, base.items);
    var suffix: usize = 2;
    while (containsLabel(labels.items, candidate)) : (suffix += 1) {
        candidate = try std.fmt.allocPrint(a, "{s}_{d}", .{ base.items, suffix });
    }
    try labels.append(a, candidate);
    return candidate;
}

fn containsLabel(labels: []const []const u8, candidate: []const u8) bool {
    for (labels) |label| if (std.mem.eql(u8, label, candidate)) return true;
    return false;
}

test "nullable optional search index and schema titles become flat parameters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const advertised = try std.json.parseFromSliceLeaky(std.json.Value, a,
        "[{\"name\":\"search_manual_docs\",\"description\":\"Search docs\",\"inputSchema\":{\"properties\":{\"query\":{\"title\":\"Search terms\",\"type\":\"string\"},\"max_results\":{\"default\":20,\"title\":\"Max Results\",\"type\":\"integer\"},\"context\":{\"default\":0,\"title\":\"Context\",\"type\":\"integer\"},\"index\":{\"anyOf\":[{\"type\":\"integer\"},{\"type\":\"null\"}],\"default\":null,\"title\":\"Index\"}},\"required\":[\"query\"],\"title\":\"search_manual_docsArguments\",\"type\":\"object\"}}]", .{});
    const generated = try m8Definitions(a, advertised.array, &.{"server"}, .md);
    try std.testing.expect(std.mem.indexOf(u8, generated, "title:") == null);
    var diagnostic: doc.Diagnostic = .{};
    const records = try doc.parse(a, generated, &diagnostic);
    try std.testing.expectEqual(@as(usize, 1), records.len);
    const parsed = try toolbox.parse(a, .md, records[0].value, records[0].content.?);
    try std.testing.expectEqual(@as(usize, 4), parsed.properties.len);
    try std.testing.expectEqualStrings("query", parsed.properties[0].name);
    try std.testing.expectEqualStrings("Search terms", parsed.properties[0].description);
    try std.testing.expect(parsed.properties[0].required);
    try std.testing.expectEqualStrings("integer", parsed.properties[3].type);
    try std.testing.expect(!parsed.properties[3].required);
}

test "m8 labels keep names, strip line breaks, and deduplicate" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const advertised = try std.json.parseFromSliceLeaky(std.json.Value, a,
        "[{\"name\":\"read\\nfile\"},{\"name\":\"readfile\"},{\"name\":\"readfile\"}]", .{});
    const generated = try m8Definitions(a, advertised.array, &.{"server"}, .md);
    var diagnostic: doc.Diagnostic = .{};
    const records = try doc.parse(a, generated, &diagnostic);
    try std.testing.expectEqual(@as(usize, 3), records.len);
    try std.testing.expectEqualStrings("readfile", records[0].value);
    try std.testing.expectEqualStrings("readfile_2", records[1].value);
    try std.testing.expectEqualStrings("readfile_3", records[2].value);
}

test "flat schemas expand faithfully and invoke with whole-call JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const advertised = try std.json.parseFromSliceLeaky(std.json.Value, a, "[{\"name\":\"typed\",\"description\":\"Do it\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\",\"description\":\"words\"},\"choice\":{\"type\":\"string\",\"enum\":[\"a\",\"b\"]},\"maybe\":{\"type\":\"null\"},\"nums\":{\"type\":\"array\",\"items\":{\"type\":\"integer\"}}},\"required\":[\"text\",\"maybe\"]}}]", .{});
    const generated = try m8Definitions(a, advertised.array, &.{"server"}, .md);
    try std.testing.expect(std.mem.indexOf(u8, generated, "{{|--arguments}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "* `text` **string**") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "* `choice?` **string,enum:") != null);
    var diagnostic: doc.Diagnostic = .{};
    const records = try doc.parse(a, generated, &diagnostic);
    try std.testing.expectEqual(@as(usize, 1), records.len);
    const parsed = try toolbox.parse(a, .md, records[0].value, records[0].content.?);
    try std.testing.expectEqualStrings("Do it", parsed.description);
    try std.testing.expect(std.mem.indexOf(u8, generated, "Description (JSON string)") == null);
    try std.testing.expectEqual(@as(usize, 4), parsed.properties.len);
    var encoded: std.Io.Writer.Allocating = .init(a);
    var stringify: std.json.Stringify = .{ .writer = &encoded.writer };
    try toolbox.writeParameters(&stringify, parsed.properties);
    const roundtrip = try std.json.parseFromSliceLeaky(std.json.Value, a, encoded.written(), .{});
    const original = field(advertised.array.items[0], "inputSchema").?;
    const original_props = field(original, "properties").?.object;
    const roundtrip_props = field(roundtrip, "properties").?.object;
    try std.testing.expectEqualStrings("string", field(original_props.get("choice").?, "type").?.string);
    try std.testing.expect(field(roundtrip_props.get("choice").?, "enum") != null);
    try std.testing.expectEqualStrings("integer", field(field(roundtrip_props.get("nums").?, "items").?, "type").?.string);
}

test "tools list rejects malformed and repeated pagination cursors" {
    const Fixture = struct {
        response: []const u8,
        fn call(raw: *anyopaque, method: []const u8, p: std.json.Value) anyerror!std.json.Value {
            _ = p;
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("tools/list", method);
            return try std.json.parseFromSliceLeaky(std.json.Value, std.heap.page_allocator, self.response, .{});
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var malformed = Fixture{ .response = "{\"tools\":[],\"nextCursor\":42}" };
    try std.testing.expectError(error.InvalidToolsList, list(a, .{ .context = &malformed, .invoke = Fixture.call }));
    var repeated = Fixture{ .response = "{\"tools\":[],\"nextCursor\":\"same\"}" };
    try std.testing.expectError(error.RepeatedCursor, list(a, .{ .context = &repeated, .invoke = Fixture.call }));
}

test "unsafe tool names use a dynamic fallback with an explicit default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const advertised = try std.json.parseFromSliceLeaky(std.json.Value, a, "[{\"name\":\"odd`name\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\"}}}}]", .{});
    var array: std.json.Array = .init(a);
    try array.append(advertised.array.items[0]);
    const generated = try m8Definitions(a, array, &.{"server"}, .md);
    try std.testing.expect(std.mem.indexOf(u8, generated, "{{tool|}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "default to \"odd`name\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "matching this JSON Schema") != null);
}

test "pagination, selected tool and faithful definition schema" {
    const Fixture = struct {
        count: usize = 0,
        fn call(raw: *anyopaque, method: []const u8, p: std.json.Value) anyerror!std.json.Value {
            _ = p;
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("tools/list", method);
            self.count += 1;
            const json = if (self.count == 1) "{\"tools\":[{\"name\":\"a\",\"inputSchema\":{\"type\":\"object\",\"additionalProperties\":false}}],\"nextCursor\":\"n\"}" else "{\"tools\":[{\"name\":\"b\",\"description\":\"quoted \\\"name\\\"\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"x\":{\"enum\":[1,2]}}}}]}";
            return try std.json.parseFromSliceLeaky(std.json.Value, std.heap.page_allocator, json, .{});
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fixture: Fixture = .{};
    const all = try list(a, .{ .context = &fixture, .invoke = Fixture.call });
    try std.testing.expectEqual(@as(usize, 2), all.items.len);
    const names = [_][]const u8{"b"};
    const subset = try selected(a, all, &names);
    const m8_text = try m8Definitions(a, subset, &.{ "fixture-server", "arg with space" }, .md);
    var diagnostic: doc.Diagnostic = .{};
    const records = try doc.parse(a, m8_text, &diagnostic);
    try std.testing.expectEqual(@as(usize, 1), records.len);
    try std.testing.expectEqual(doc.Sigil.tool, records[0].sigil);
    const parsed = try toolbox.parse(a, .md, records[0].value, records[0].content.?);
    try std.testing.expect(parsed.command == .argv);
    try std.testing.expectEqualStrings("m8", parsed.command.argv[0]);
    try std.testing.expectEqualStrings("fixture-server", parsed.command.argv[9]);
    try std.testing.expectEqualStrings("arg with space", parsed.command.argv[10]);
    try std.testing.expect(parsed.properties.len == 1);
    try std.testing.expectEqualStrings("arguments", parsed.properties[0].name);
    try std.testing.expect(!parsed.properties[0].required);
    try std.testing.expect(std.mem.indexOf(u8, records[0].content.?, "`b`") != null);
    try std.testing.expect(std.mem.indexOf(u8, records[0].content.?, "* `tool`") == null);
    try std.testing.expect(std.mem.indexOf(u8, records[0].content.?, "enum") != null);
    try std.testing.expect(std.mem.indexOf(u8, records[0].content.?, "{{arguments|--arguments}}") != null);
    var env: std.process.Environ.Map = .init(a);
    try env.put("__tool__", "b");
    try env.put("__arguments__", "{\"x\":1}");
    var errors: std.Io.Writer.Allocating = .init(a);
    const argv = try argline.line(a, &env, &errors.writer, parsed.command.argv);
    try std.testing.expectEqualStrings("b", argv[6]);
    try std.testing.expectEqualStrings("--arguments", argv[7]);
    try std.testing.expectEqualStrings("{\"x\":1}", argv[8]);
    try std.testing.expectEqualStrings("fixture-server", argv[10]);
}
