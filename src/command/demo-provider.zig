//! `demo-provider` — answer the request here, with no network.
//!
//! These exist so that the loop, tool calling, and picking up a call that was
//! never answered can all be run without a model. `api: "m8"`, so the request
//! is a ledger and the response is the records it adds to one.

const std = @import("std");
const api = @import("../api.zig");
const doc = @import("../m8/doc.zig");
const markdown = @import("../m8/markdown.zig");
const toolbox = @import("../toolbox.zig");
const ledger = @import("../ledger.zig");
const local = @import("../local_provider.zig");
const eliza = @import("demo-provider/eliza.zig");
const Ctx = api.Ctx;

const testing = std.testing;

pub const command: api.Command = .{
    .name = "demo-provider",
    .summary = "local demo models: echo, runner, and eliza",
    // Read the request from stdin ourselves, including terminal refusal.
    .takes = .nothing,
    .run = run,
    .help = page,
};

fn page(ctx: Ctx, w: *std.Io.Writer) !void {
    _ = ctx;
    try w.writeAll(
        \\  ... | m8 demo-provider
        \\  m8 demo-provider --models
        \\
        \\Reads a ledger on stdin and writes the answer as m8 records on stdout,
        \\in the ledger's document mode. The last 🧠 selects the model; its
        \\name is `/demo/NAME`. `--models` lists names that answer, one per line.
        \\
        \\MODELS:
        \\
        \\
    );
    for (models) |m| try w.print("  {s: <16} {s}\n", .{ m.name, m.summary });
    try w.writeAll(
        \\
        \\RUNNER:
        \\
        \\  A line containing only `tool --property=value ...` in the last user
        \\  message becomes a tool call. Each value is a string. Use `\ ` for a
        \\  literal space and `\\` for a backslash; there is no shell quoting or
        \\  expansion. Other lines are said back as text.
        \\
    );
}

const Model = struct {
    name: []const u8,
    summary: []const u8,
    answer: *const fn (Ctx, doc.Mode, []const doc.Record) anyerror!u8,
};

const models = [_]Model{
    .{
        .name = "echo",
        .summary = "says the last thing anybody said, back",
        .answer = echo,
    },
    .{
        .name = "runner",
        .summary = "calls a tool per standalone `tool --property=value` span",
        .answer = runner,
    },
    .{
        .name = "eliza",
        .summary = "Weizenbaum's doctor, 1966: your own words, turned around",
        .answer = doctor,
    },
};

/// Answer the request here. `api: "m8"`, so the request is a ledger and the
/// response is the records it adds to one.
///
/// These exist so that the loop, tool calling, and picking up a call that was
/// never answered can all be run without a model — which is what makes them
/// testable rather than only demonstrable.
fn run(ctx: Ctx) !u8 {
    if (ctx.args.len > 0 and std.mem.eql(u8, ctx.args[0], "--models")) return names(ctx);

    const req = (try local.read(ctx, command.name, page)) orelse return 1;
    for (models) |candidate| {
        if (std.mem.eql(u8, candidate.name, req.model))
            return candidate.answer(ctx, req.mode, req.records);
    }

    try ctx.err.print("m8 demo-provider: no model named '{s}'\n", .{req.model});
    for (models) |candidate| try ctx.err.print("  /demo/{s}\n", .{candidate.name});
    // Buffered, and the process is about to end: without this the caller is
    // told a provider failed and never told why.
    try ctx.err.flush();
    return 1;
}

fn names(ctx: Ctx) !u8 {
    for (models) |m| try ctx.out.print("{s}\n", .{m.name});
    try ctx.out.flush();
    return 0;
}

fn echo(ctx: Ctx, mode: doc.Mode, records: []const doc.Record) !u8 {
    return say(ctx, mode, lastSaid(records));
}

/// ELIZA. What she says back is decided by the last thing the person said and
/// by how many times they have spoken, both of which the ledger already holds
/// — so she keeps nothing, and a conversation with her replays exactly.
fn doctor(ctx: Ctx, mode: doc.Mode, records: []const doc.Record) !u8 {
    var said: []const u8 = "";
    var spoken: usize = 0;
    for (records) |r| if (r.sigil == .user) {
        said = r.content orelse "";
        spoken += 1;
    };
    return say(ctx, mode, try eliza.reply(ctx.arena, said, spoken -| 1));
}

fn say(ctx: Ctx, mode: doc.Mode, what: []const u8) !u8 {
    try doc.write(ctx.out, mode, .{ .sigil = .bot, .content = what });
    return 0;
}

/// The last thing anybody said, whoever said it.
fn lastSaid(records: []const doc.Record) []const u8 {
    var i = records.len;
    while (i > 0) {
        i -= 1;
        switch (records[i].sigil) {
            .user, .bot => return records[i].content orelse "",
            else => {},
        }
    }
    return "";
}

/// Calls whatever the last user message asked for, one call per standalone
/// `tool --property=value ...` span. Anything else is said back as text.
fn runner(ctx: Ctx, mode: doc.Mode, records: []const doc.Record) !u8 {
    var last: []const u8 = "";
    var at: usize = 0;
    for (records, 0..) |r, i| if (r.sigil == .user) {
        last = r.content orelse "";
        at = i;
    };

    // m8 puts no cap on a model that keeps calling tools, so a model that
    // cannot tell it has already been answered would run forever. Anything
    // asked for since the last thing said has been asked for already.
    for (records[@min(at + 1, records.len)..]) |r| {
        if (r.sigil == .call) return say(ctx, mode, "Done.");
    }

    var said: std.ArrayList(u8) = .empty;
    var calls: std.ArrayList(doc.Record) = .empty;
    var n: usize = 0;

    var fence: ?usize = null;
    var lines = std.mem.splitScalar(u8, last, '\n');
    while (lines.next()) |line| {
        const call = call: {
            const row = std.mem.trimEnd(u8, line, "\r");
            if (fence) |ticks| {
                if (markdown.closesFence(row, ticks)) fence = null;
                break :call null;
            }
            fence = markdown.fenceOpening(row);
            break :call if (fence == null) try parseCall(ctx.arena, row) else null;
        } orelse {
            if (said.items.len > 0) try said.append(ctx.arena, '\n');
            try said.appendSlice(ctx.arena, line);
            continue;
        };
        var json: std.Io.Writer.Allocating = .init(ctx.arena);
        try std.json.Stringify.value(std.json.Value{ .object = call.args }, .{}, &json.writer);

        n += 1;
        try calls.append(ctx.arena, .{
            .sigil = .call,
            .value = try ledger.callValue(ctx.arena, call.tool, try std.fmt.allocPrint(ctx.arena, "run-{d}", .{n})),
            .content = try toolbox.renderArgs(ctx.arena, mode, json.written()),
        });
    }

    var out: std.ArrayList(doc.Record) = .empty;
    const text = std.mem.trim(u8, said.items, "\n");
    if (text.len > 0 or calls.items.len == 0)
        try out.append(ctx.arena, .{ .sigil = .bot, .content = text });
    try out.appendSlice(ctx.arena, calls.items);

    try doc.writeAll(ctx.out, mode, out.items);
    return 0;
}

const Call = struct {
    tool: []const u8,
    args: std.json.ObjectMap = .empty,
};

fn parseCall(arena: std.mem.Allocator, line: []const u8) !?Call {
    var rest = markdown.wholeSpan(line) orelse return null;

    const tool = nextWord(arena, &rest) catch |err| switch (err) {
        error.InvalidEscape => return null,
        error.OutOfMemory => return err,
    };
    if (tool.len == 0 or tool[0] == '-' or std.mem.indexOfAny(u8, tool, " ,=`\r\x00") != null) return null;
    var call: Call = .{ .tool = tool };
    while (true) {
        const arg = nextWord(arena, &rest) catch |err| switch (err) {
            error.InvalidEscape => return null,
            error.OutOfMemory => return err,
        };
        if (arg.len == 0) break;
        if (!std.mem.startsWith(u8, arg, "--")) return null;
        const cut = std.mem.indexOfScalar(u8, arg, '=') orelse return null;
        if (cut == 2 or std.mem.indexOfAny(u8, arg[2..cut], " `\r\x00") != null) return null;
        try call.args.put(arena, arg[2..cut], .{ .string = arg[cut + 1 ..] });
    }
    return call;
}

/// Empty means end of input. Invalid escapes reject the whole span.
fn nextWord(arena: std.mem.Allocator, rest: *[]const u8) error{ OutOfMemory, InvalidEscape }![]const u8 {
    const text = std.mem.trimStart(u8, rest.*, " \t");
    var decoded: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    var i: usize = 0;
    while (i < text.len and text[i] != ' ' and text[i] != '\t') : (i += 1) {
        if (text[i] != '\\') continue;
        if (i + 1 == text.len or (text[i + 1] != ' ' and text[i + 1] != '\\')) return error.InvalidEscape;
        try decoded.appendSlice(arena, text[from..i]);
        i += 1;
        from = i;
    }
    rest.* = text[i..];
    if (from == 0) return text[0..i];
    try decoded.appendSlice(arena, text[from..i]);
    return decoded.items;
}

// ---------------------------------------------------------------- tests

test "every model is named once and says what it is" {
    for (models) |m| {
        try testing.expect(m.name.len > 0);
        try testing.expect(m.summary.len > 0);
    }
    for (models, 0..) |a, i| for (models[i + 1 ..]) |b| {
        try testing.expect(!std.mem.eql(u8, a.name, b.name));
    };
}

test "every model it serves is on its page" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    var env: std.process.Environ.Map = .init(arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    try page(.{
        .arena = arena,
        .io = threaded.io(),
        .mode = .md,
        .env = &env,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &out.writer,
        .tty = null,
    }, &out.writer);

    for (models) |m| try testing.expect(std.mem.indexOf(u8, out.written(), m.name) != null);
}

test "demo-provider answers supplied requests in their document mode" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    const cases = [_]struct { request: []const u8, reply: []const u8 }{
        .{
            .request = "* :brain::/demo/echo\n\n* :raising_hand::\n  > supplied answer",
            .reply = "* :robot::\n  > supplied answer\n",
        },
        .{
            .request = "▐ 🧠:/demo/echo\n\n▐ 🙋:\n│ supplied answer",
            .reply = "▐ 🤖:\n│ supplied answer\n",
        },
    };
    for (cases) |case| {
        var invocation = try Invocation.init();
        defer invocation.deinit();
        var input: std.Io.Reader = .fixed(case.request);
        try testing.expectEqual(@as(u8, 0), try command.run(invocation.ctx(&.{}, &input)));
        try testing.expectEqualStrings(case.reply, invocation.out.written());
        try testing.expectEqualStrings("", invocation.err.written());
        try testing.expectEqualStrings("", input.buffered());
    }
}

test "demo-provider rejects terminal input without consuming it" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    var invocation = try Invocation.init();
    defer invocation.deinit();
    var input: std.Io.Reader = .fixed("unconsumed");
    var ctx = invocation.ctx(&.{}, &input);
    ctx.stdin_terminal = true;
    try testing.expectEqual(@as(u8, 1), try command.run(ctx));
    try testing.expectEqualStrings("unconsumed", input.buffered());
    try testing.expectEqualStrings("", invocation.out.written());
    try testing.expect(std.mem.startsWith(u8, invocation.err.written(), "m8 demo-provider: no request on stdin\n"));
}

test "demo-provider diagnoses missing and unknown models on stderr" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    const cases = [_]struct { request: ?[]const u8, diagnostic: []const u8 }{
        .{ .request = null, .diagnostic = "m8 demo-provider: the request names no model\n" },
        .{ .request = "", .diagnostic = "m8 demo-provider: the request names no model\n" },
        .{ .request = "* :raising_hand::\n  > no model\n", .diagnostic = "m8 demo-provider: the request names no model\n" },
        .{ .request = "* :brain::/demo/unknown\n", .diagnostic = "m8 demo-provider: no model named 'unknown'\n" },
    };
    for (cases) |case| {
        var invocation = try Invocation.init();
        defer invocation.deinit();
        var input: std.Io.Reader = .fixed(case.request orelse "");
        try testing.expectEqual(@as(u8, 1), try command.run(invocation.ctx(&.{}, if (case.request != null) &input else null)));
        try testing.expectEqualStrings("", invocation.out.written());
        try testing.expect(std.mem.startsWith(u8, invocation.err.written(), case.diagnostic));
    }
}

test "demo-provider models bypasses terminal refusal and leaves input unread" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    var invocation = try Invocation.init();
    defer invocation.deinit();
    var input: std.Io.Reader = .fixed("unconsumed");
    var ctx = invocation.ctx(&.{"--models"}, &input);
    ctx.stdin_terminal = true;
    try testing.expectEqual(@as(u8, 0), try command.run(ctx));
    try testing.expectEqualStrings("unconsumed", input.buffered());
    try testing.expectEqualStrings("echo\nrunner\neliza\n", invocation.out.written());
    try testing.expectEqualStrings("", invocation.err.written());
}

test "demo-provider propagates malformed supplied request errors without output" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    var invocation = try Invocation.init();
    defer invocation.deinit();
    var input: std.Io.Reader = .fixed("* :not-a-sigil::\n");
    try testing.expectError(error.UnknownSigil, command.run(invocation.ctx(&.{}, &input)));
    try testing.expectEqualStrings("", invocation.out.written());
    try testing.expectEqualStrings("", invocation.err.written());
}

test "runner emits one call per standalone command span and echoes other lines" {
    const Invocation = @import("../command_input_test.zig").Invocation;
    var invocation = try Invocation.init();
    defer invocation.deinit();
    var input: std.Io.Reader = .fixed(
        \\* :brain::/demo/runner
        \\* :raising_hand::
        \\  > See `say --text=inline` here.
        \\  > `say --text=hello\ world --path=C:\\tmp --empty= --eq=a=b --quoted="literal" --trail=end\ `
        \\  > `invalid --arg=ok --missing-value`
        \\  > `invalid --arg=bad\q`
        \\  > `invalid --arg=dangling\`
        \\  > `invalid --arg="no shell quoting"`
        \\  > `one` `two`
        \\  > ```text
        \\  > `say --text=example`
        \\  > ```
        \\  > ``show --text=a`b``
        \\  > `approve`
        \\
    );
    try testing.expectEqual(@as(u8, 0), try command.run(invocation.ctx(&.{}, &input)));
    const arena = invocation.ctx(&.{}, null).arena;
    var diag: doc.Diagnostic = .{};
    const records = try doc.parse(arena, invocation.out.written(), &diag);
    try testing.expectEqual(@as(usize, 4), records.len);
    try testing.expectEqual(doc.Sigil.bot, records[0].sigil);
    try testing.expectEqualStrings(
        \\See `say --text=inline` here.
        \\`invalid --arg=ok --missing-value`
        \\`invalid --arg=bad\q`
        \\`invalid --arg=dangling\`
        \\`invalid --arg="no shell quoting"`
        \\`one` `two`
        \\```text
        \\`say --text=example`
        \\```
    , records[0].content.?);
    for (records[1..], [_][]const u8{ "say,run-1", "show,run-2", "approve,run-3" }, [_][]const u8{
        \\{"text":"hello world","path":"C:\\tmp","empty":"","eq":"a=b","quoted":"\"literal\"","trail":"end "}
        ,
        \\{"text":"a`b"}
        ,
        "{}",
    }) |r, id, expected| {
        try testing.expectEqual(doc.Sigil.call, r.sigil);
        try testing.expectEqualStrings(id, r.value);
        try testing.expectEqualStrings(expected, try toolbox.parseArgs(arena, .md, r.content orelse ""));
    }
}
