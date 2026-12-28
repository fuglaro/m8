//! Say something to an explicitly addressed conversation. Starting point,
//! storage and presentation are independent; stdin belongs to the caller
//! unless `-i` explicitly makes it part of the submission.
const std = @import("std");
const api = @import("../api.zig");
const doc = @import("../m8/doc.zig");
const config = @import("../config.zig");
const address = @import("../address.zig");
const assembly = @import("../assembly.zig");
const ledger = @import("../ledger.zig");
const session = @import("../session.zig");
const converse = @import("../converse.zig");
const Keeping = @import("../keeping.zig").Keeping;
const Ctx = api.Ctx;

pub const command: api.Command = .{
    .name = "say",
    .summary = "say something to a chat, and keep the run",
    .takes = .nothing,
    .terminal = true,
    .run = run,
    .help = help,
};

const Options = struct {
    word: []const u8,
    prompt: []const u8 = "",
    chats: std.ArrayList([]const u8) = .empty,
    mob: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    start: address.Start = .head,
    stay: bool = false,
    piped: bool = false,
    render: bool = false,
    unwrap: bool = false,
    answer: bool = false,
    send: bool = true,
    verbosity: u8 = 0,

    fn parse(arena: std.mem.Allocator, args: []const []const u8) !Options {
        var o: Options = .{ .word = "" };
        var compact = false;
        var prompt_seen = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--")) {
                if ((o.word.len == 0 and (o.mob == null or o.agent == null)) or prompt_seen or i + 2 != args.len) return error.InvalidOptions;
                o.prompt = args[i + 1];
                prompt_seen = true;
                i += 1;
                continue;
            }
            if (prompt_seen) return error.InvalidOptions;
            if (std.mem.eql(u8, arg, "-r")) {
                o.render = true;
            } else if (std.mem.eql(u8, arg, "-v")) {
                o.verbosity = @max(o.verbosity, 1);
            } else if (std.mem.eql(u8, arg, "-vv")) {
                o.verbosity = 2;
            } else if (std.mem.eql(u8, arg, "-i")) {
                o.piped = true;
            } else if (std.mem.eql(u8, arg, "--no-advance")) {
                o.stay = true;
            } else if (std.mem.eql(u8, arg, "--no-send")) {
                o.send = false;
            } else if (std.mem.eql(u8, arg, "--unwrap")) {
                o.unwrap = true;
            } else if (std.mem.eql(u8, arg, "--answer")) {
                o.answer = true;
            } else if (std.mem.eql(u8, arg, "--new")) {
                if (o.start != .head) return error.InvalidOptions;
                o.start = .new;
            } else if (std.mem.eql(u8, arg, "--parent")) {
                if (o.start != .head) return error.InvalidOptions;
                o.start = .parent;
            } else if (std.mem.eql(u8, arg, "--chat")) {
                if (i + 1 >= args.len or address.isAddress(args[i + 1])) return error.InvalidOptions;
                i += 1;
                try o.chats.append(arena, args[i]);
            } else if (std.mem.eql(u8, arg, "--mob")) {
                if (compact or o.word.len != 0 or o.mob != null or i + 1 >= args.len or address.isAddress(args[i + 1])) return error.InvalidOptions;
                i += 1;
                o.mob = args[i];
            } else if (std.mem.eql(u8, arg, "--agent")) {
                if (compact or o.word.len != 0 or o.agent != null or i + 1 >= args.len or address.isAddress(args[i + 1])) return error.InvalidOptions;
                i += 1;
                o.agent = args[i];
            } else if (address.isAddress(arg) and o.word.len == 0) {
                if (o.word.len != 0 or o.mob != null or o.agent != null) return error.InvalidOptions;
                o.word = arg;
                compact = true;
            } else if (o.word.len != 0 or (o.mob != null and o.agent != null)) {
                o.prompt = arg;
                prompt_seen = true;
            } else {
                return error.InvalidOptions;
            }
        }
        if (compact and (o.mob != null or o.agent != null)) return error.InvalidOptions;
        if (!compact) {
            if (o.mob == null or o.agent == null) return error.InvalidOptions;
            const mob = o.mob.?;
            const agent = o.agent.?;
            if (mob.len == 0 or agent.len == 0 or std.mem.indexOfScalar(u8, mob, '/') != null or
                std.mem.indexOf(u8, agent, "//") != null or std.mem.endsWith(u8, agent, ":") or
                std.mem.endsWith(u8, agent, "-") or std.mem.endsWith(u8, agent, "=")) return error.InvalidOptions;
            const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ mob, agent });
            if (config.mobName(full) == null or !std.mem.eql(u8, config.mobName(full).?, mob) or !config.authored(full)) return error.InvalidOptions;
            o.word = try std.fmt.allocPrint(arena, ":{s}", .{full});
        }
        if (o.render and o.unwrap or !o.send and o.answer) return error.InvalidOptions;
        return o;
    }

    fn validChatPath(path: []const u8) bool {
        if (path.len == 0 or std.mem.startsWith(u8, path, "/") or std.mem.endsWith(u8, path, "/")) return false;
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, "+") or std.mem.indexOfAny(u8, part, "\\:=") != null) return false;
        }
        return true;
    }

    fn target(self: *Options, a: address.Address, arena: std.mem.Allocator) !address.Address {
        var out = a;
        if (self.chats.items.len > 0) {
            if (a.kind != .chat) return error.ChatAddressConflict;
            const owner = if (std.mem.indexOf(u8, a.name, "//")) |marker| a.name[0..marker] else a.name;
            if (!config.authored(owner)) return error.ChatAddressConflict;
            var name = a.name;
            for (self.chats.items, 0..) |chat, index| {
                if (!validChatPath(chat)) return error.InvalidName;
                const separator: []const u8 = if (index == 0 and std.mem.indexOf(u8, name, "//") == null) "//" else "/";
                name = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ name, separator, chat });
            }
            if (config.mobName(name) == null or !session.isChat(name)) return error.InvalidName;
            out.name = name;
        }
        switch (a.suffix) {
            .none => {},
            .oneshot => self.stay = true,
            .reset, .reset_parent => {
                const start: address.Start = if (a.suffix == .reset) .new else .parent;
                if (self.start != .head and self.start != start) return error.StartConflict;
                self.start = start;
            },
        }
        if (self.start != .head and a.kind != .chat) return error.NothingToReset;
        return out;
    }
};

fn run(given: Ctx) !u8 {
    var o = Options.parse(given.arena, given.args) catch {
        try given.err.writeAll("m8 say: name one address and at most one quoted prompt; see m8 say --help\n");
        return 1;
    };
    var ctx = given;
    if (o.render) ctx.mode = .m8;
    if (o.unwrap or !o.send) ctx.mode = if (o.render) .m8 else .md;
    const arena = ctx.arena;
    const io = ctx.io;
    const dirs = try config.discover(arena, io, ctx.env);
    const typed = try address.typed(arena, io, dirs, o.word, ctx.err);
    const a = o.target(typed, arena) catch |e| {
        try ctx.err.writeAll(switch (e) {
            error.ChatAddressConflict => "m8 say: --chat needs an authored agent or chat address; use --no-advance, --parent or --new\n",
            error.StartConflict => "m8 say: the address suffix and starting option disagree\n",
            error.NothingToReset => "m8 say: only a chat can start from its parent or agent\n",
            error.InvalidName => "m8 say: --chat needs a relative chat path\n",
            else => return e,
        });
        return 1;
    };
    const name = if (o.start == .head)
        try address.found(arena, io, dirs, a, ctx.err)
    else
        try address.readFrom(arena, io, dirs, a, o.start);
    const asked = ledger.waiting(arena, io, dirs, name);
    const terminal = o.piped and ctx.stdin_terminal;
    const prose = if (!o.piped) "" else if (terminal)
        try readTerminal(ctx.stdin, arena)
    else if (ctx.stdin) |reader|
        try reader.allocRemaining(arena, .unlimited)
    else
        "";
    const said = try assembly.said(arena, o.prompt, prose, asked);
    var records: std.ArrayList(doc.Record) = .empty;
    try records.append(arena, .{ .sigil = .agent, .value = name });
    if (said) |r| try records.append(arena, r);
    var unwrapped: doc.Unwrap = .{};
    if (!o.send) {
        for (records.items) |r| {
            if (o.unwrap) try unwrapped.write(r, true, ctx.out) else try doc.write(ctx.out, ctx.mode, r);
        }
        return 0;
    }
    if (said == null) {
        if (terminal) return 0;
        if (!o.stay and !o.answer and o.start != .head) {
            if (o.start == .new) try address.renew(arena, io, dirs, a) else try address.reset(arena, io, dirs, a);
            return 0;
        }
        try ctx.err.writeAll("m8 say: say something after the address, or read prose with -i\n");
        return 1;
    }
    const interrupts = converse.Interrupts.begin();
    defer interrupts.end();

    // Rendered submissions belong in scrollback even when stdin is a pipe
    // (as it is under riff). Only the padding is for terminal input echo.
    if (ctx.mode == .m8 and !o.answer and !o.unwrap) {
        const submission = said.?;
        const look: ?doc.Look = if (submission.sigil == .exclaim) try config.highlights(arena, io, ctx.env) else null;
        if (terminal) try ctx.out.writeAll("  \n");
        // The agent reference and submission are separate records; user
        // submissions open a paragraph of their own.
        try ctx.out.writeByte('\n');
        try doc.writeLooking(ctx.out, .m8, look, submission);
        try ctx.out.flush();
    }
    var document: std.Io.Writer.Allocating = .init(arena);
    try doc.writeAll(&document.writer, .md, records.items);
    var discard_buf: [1024]u8 = undefined;
    var discard: std.Io.Writer.Discarding = .init(&discard_buf);
    var inner = ctx;
    inner.chat = if (a.kind == .chat)
        try std.fmt.allocPrint(arena, ":{s}", .{a.name})
    else
        "";
    inner.in = document.written();
    const deferred = o.unwrap or o.answer;
    if (deferred) inner.out = &discard.writer;
    var keeping: Keeping = .{
        .arena = arena,
        .io = io,
        .dirs = dirs,
        .a = a,
        .moving = .{ .stay = o.stay },
        .home = try address.home(arena, io, dirs, a, name),
    };
    const verbosity = @max(ctx.verbosity, o.verbosity);
    var answer_start = records.items.len;
    var answer_failed = false;
    const result = converse.run(inner, .{
        .owner = a.name,
        .answer_start = if (o.answer) &answer_start else null,
        .answer_failed = if (o.answer) &answer_failed else null,
        .keep = keeping.keeper(),
        .echo_given = !deferred and ctx.mode == .md,
        .verbosity = verbosity,
        .previous = if (ctx.mode == .m8 and !o.answer and !o.unwrap) said.?.sigil else null,
        .trace = if (verbosity >= 2) ctx.err else null,
    });
    if (converse.wasInterrupted()) {
        // If nothing was kept, the submission itself is the checkpoint.
        const checkpoint = keeping.last orelse try keeping.finish(records.items);
        // Answer-only and unwrapped output remain payloads. Their checkpoint
        // belongs on stderr, framed as m8 so it can still be used as a reference.
        const writer = if (deferred) ctx.err else ctx.out;
        try doc.write(writer, if (deferred) .md else ctx.mode, .{ .sigil = .agent, .value = checkpoint });
        try writer.flush();
        return 130;
    }
    const turn = try result;
    const kept = try keeping.finish(turn);
    if (o.answer) {
        if (answer_failed) {
            var n = turn.len;
            while (n > answer_start) {
                n -= 1;
                const r = turn[n];
                if (r.sigil != .bot or r.content != null or r.value.len == 0) continue;
                try ctx.err.print("{s}\n", .{r.value});
                try ctx.err.flush();
                return 1;
            }
            try ctx.err.writeAll("m8 say: the provider returned an error\n");
            try ctx.err.flush();
            return 1;
        }
        var n = turn.len;
        while (n > answer_start) : (n -= 1) {
            const r = turn[n - 1];
            if ((r.sigil == .bot and (r.content != null or r.value.len > 0)) or (r.sigil == .question and r.content != null)) {
                if (o.unwrap) {
                    // A question's value identifies it; the answer text is its
                    // content, not that routing identifier.
                    try ctx.out.writeAll(r.content orelse r.value);
                    try ctx.out.writeByte('\n');
                } else try doc.write(ctx.out, ctx.mode, r);
                return 0;
            }
        }
        try ctx.err.writeAll("m8 say: the run ended without a reply or a question\n");
        return 1;
    }
    const receipt: doc.Record = .{ .sigil = .agent, .value = kept };
    if (o.unwrap) {
        for (turn) |r| try unwrapped.write(r, true, ctx.out);
        try unwrapped.write(receipt, true, ctx.out);
    } else {
        try doc.write(ctx.out, ctx.mode, receipt);
    }
    return 0;
}

// Canonical terminal reads end a submission at Ctrl-D, even when its final
// line has no newline. This is a single submission, not an editor or UI.
fn readTerminal(reader: ?*std.Io.Reader, arena: std.mem.Allocator) ![]const u8 {
    const r = reader orelse return "";
    var text: std.ArrayList(u8) = .empty;
    while (true) {
        r.fill(1) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        const got = r.buffered();
        try text.appendSlice(arena, got);
        r.toss(got.len);
        if (got[got.len - 1] != '\n') break;
    }
    return text.items;
}

fn help(_: Ctx, w: *std.Io.Writer) !void {
    try w.writeAll(
        \\  m8 say [OPTS] :MOB/AGENT[:|-|=] ["PROMPT"]
        \\  m8 say --mob MOB --agent AGENT [OPTS] ["PROMPT"]
        \\
        \\Says something to a chat and keeps the run. Only that chat advances.
        \\A subchat is a fork: :mob/agent//aside starts where its parent is.
        \\A trailing : asks without advancing; - starts from the authored agent;
        \\= starts from the parent. With no submission, - or = resets the chat
        \\without running it.
        \\
        \\PROMPT:
        \\
        \\PROMPT is one argument, even if it begins with a dash. It is a 🙋
        \\submission, or the ❗ answer when the conversation awaits one.
        \\Options may precede or follow the address and must come before PROMPT.
        \\A prompt beginning with a dash is preserved; use -- before it when
        \\it could be mistaken for an option. Use -- to disambiguate a prompt from an option.
        \\Stdin is untouched unless -i is given.
        \\
        \\OPTIONS:
        \\
        \\  -r             Render and stream, even when stdout is not a terminal.
        \\  -v             Report thoughts and tool calls on stderr, one line each.
        \\  -vv            Write the whole turn to stderr as it happens.
        \\  -i             Read stdin as prose and say it after PROMPT.
        \\  --mob MOB --agent AGENT
        \\                 Select an agent; both are required and cannot accompany an address.
        \\  --chat PATH     Select a subchat; repeat to append relative path segments.
        \\  --new          Start from the agent, not the chat's current head.
        \\  --parent       Start from the chat's parent.
        \\  --no-advance   Keep the run without moving any chat.
        \\  --no-send      Show the reference and submission; run and change nothing.
        \\  --answer       Write only this run's final reply or question.
        \\  --unwrap       Remove m8 framing and write Markdown, as cat does.
        \\
        \\CONSTRAINTS AND OUTPUT:
        \\
        \\--chat takes an authored agent or existing chat; it appends path segments.
        \\The address suffix applies to the final chat. Use --no-advance, --parent
        \\or --new to control how that final chat starts. Starting options must
        \\agree with the suffix, and --new and --parent cannot be combined.
        \\--unwrap and -r are alternatives; --answer needs a run.
        \\
        \\A terminal receives rendered records; other stdout receives m8
        \\Markdown. --answer --unwrap writes only answer text, without routing
        \\values. An answer is taken only from this run, never an earlier turn.
        \\Ctrl-C prints the last saved brain reference, if any, and exits 130.
        \\With --answer or --unwrap that reference goes to stderr, not stdout.
        \\A second Ctrl-C forces termination without waiting.
        \\
        \\EXAMPLES:
        \\
        \\  m8 say :demo/mathy "Tell me about the Riemann sphere."
        \\  m8 say --chat aside --no-advance :demo/mathy "And the Möbius strip?"
        \\  m8 say --answer --unwrap :demo/critic "Review that."
        \\  m8 say --no-send :demo/mathy "Hello" | m8 send | m8 tag :demo/mathy
        \\
    );
}

test "say addressing syntax and prompt parsing" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const o = try Options.parse(alloc, &.{ ":mob/agent-", "--chat", "nested/first", "--chat", "second", "--no-advance", "--help" });
    try t.expectEqualStrings("--help", o.prompt);
    try t.expectEqual(@as(usize, 2), o.chats.items.len);
    try t.expect(o.stay);
    const mob_flags = try Options.parse(alloc, &.{ "--mob", "mob", "--agent", "agent", "--no-send", "--", "-hello" });
    try t.expectEqualStrings(":mob/agent", mob_flags.word);
    try t.expectEqualStrings("-hello", mob_flags.prompt);
    try t.expectError(error.InvalidOptions, Options.parse(t.allocator, &.{ "--mob", "mob" }));
    try t.expectError(error.InvalidOptions, Options.parse(alloc, &.{ "--mob", "mob", "--agent", "agent", ":other/agent" }));
    try t.expectError(error.InvalidOptions, Options.parse(alloc, &.{ ":mob/agent", "--mob", "mob", "--agent", "agent" }));
    const mob_agent_chat = try Options.parse(alloc, &.{ "--mob", "mob", "--agent", "agent", "--chat", "x" });
    try t.expectEqualStrings(":mob/agent", mob_agent_chat.word);
    try t.expectEqualStrings("x", mob_agent_chat.chats.items[0]);
    const bare_colon_prompt = try Options.parse(alloc, &.{ ":mob/agent", ":prompt" });
    try t.expectEqualStrings(":prompt", bare_colon_prompt.prompt);
    const colon_prompt = try Options.parse(alloc, &.{ ":mob/agent", "--", ":prompt" });
    try t.expectEqualStrings(":prompt", colon_prompt.prompt);
    try t.expectError(error.InvalidOptions, Options.parse(alloc, &.{ "--mob", "mob", "--agent", "agent", ":prompt" }));
    const mob_agent_colon_prompt = try Options.parse(alloc, &.{ "--mob", "mob", "--agent", "agent", "--", ":prompt" });
    try t.expectEqualStrings(":prompt", mob_agent_colon_prompt.prompt);
    for ([_][]const []const u8{
        &.{ "--mob", "crew/sub", "--agent", "cody" },
        &.{ "--mob", "crew", "--agent", "../cody" },
        &.{ "--mob", "crew", "--agent", "cody//other" },
        &.{ "--mob", "crew", "--agent", "cody-" },
    }) |invalid| try t.expectError(error.InvalidOptions, Options.parse(alloc, invalid));
}

test "chat paths append safely to agents and existing chats" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const base: address.Address = .{ .kind = .chat, .name = "mob/agent" };
    var repeated = try Options.parse(allocator, &.{ ":mob/agent", "--chat", "one", "--chat", "two/three", "--no-advance" });
    const assembled = try repeated.target(base, allocator);
    try t.expectEqualStrings("mob/agent//one/two/three", assembled.name);
    var existing = try Options.parse(allocator, &.{ "--chat", "leaf", ":mob/agent//parent" });
    const nested = try existing.target(.{ .kind = .chat, .name = "mob/agent//parent" }, allocator);
    try t.expectEqualStrings("mob/agent//parent/leaf", nested.name);
    for ([_][]const u8{ "", "/absolute", "../escape", "a/../b", "a//b", "a/", "./x", "a\\b", "a/+/turn" }) |path| {
        var invalid: Options = .{ .word = "" };
        try invalid.chats.append(allocator, path);
        try t.expectError(error.InvalidName, invalid.target(base, allocator));
    }
    var conflict: Options = .{ .word = "" };
    try conflict.chats.append(allocator, "child");
    try t.expectError(error.ChatAddressConflict, conflict.target(.{ .kind = .model, .name = "model" }, allocator));
}
test "say options leave the prompt alone and stdin opt-in" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const o = try Options.parse(alloc, &.{ "--chat", "aside", ":mob/agent", "--help" });
    try t.expectEqualStrings("--help", o.prompt);
    try t.expectEqualStrings("aside", o.chats.items[0]);
    try t.expect(!o.piped);
    try t.expect((try Options.parse(alloc, &.{ "-i", ":mob/agent" })).piped);
    for ([_][]const []const u8{
        &.{ "--new", "--parent", ":mob/agent" },
        &.{ "--chat", ":mob/agent" },
        &.{ "--no-store", ":mob/agent" },
        &.{ "--piped", ":mob/agent" },
        &.{ "-r", "--unwrap", ":mob/agent" },
        &.{ "--answer", "--no-send", ":mob/agent" },
        &.{ ":mob/agent", "one", "two" },
    }) |args| try t.expectError(error.InvalidOptions, Options.parse(alloc, args));
}

test "chat options append paths before applying suffixes" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for ([_]address.Suffix{ .none, .oneshot, .reset, .reset_parent }) |suffix| {
        var o: Options = .{ .word = ":mob/agent" };
        const a: address.Address = .{ .kind = .chat, .name = "mob/agent", .suffix = suffix };
        _ = try o.target(a, arena.allocator());
        try t.expectEqual(suffix == .oneshot, o.stay);
        var explicit: Options = .{ .word = ":mob/agent" };
        try explicit.chats.append(arena.allocator(), "aside");
        if (suffix == .none) {
            const result = try explicit.target(a, arena.allocator());
            try t.expectEqualStrings("mob/agent//aside", result.name);
        } else {
            const result = try explicit.target(a, arena.allocator());
            try t.expectEqualStrings("mob/agent//aside", result.name);
            try t.expectEqual(suffix == .oneshot, explicit.stay);
        }
    }
    var o: Options = .{ .word = "" };
    try o.chats.append(arena.allocator(), "aside");
    const nested = try o.target(.{ .kind = .chat, .name = "mob/agent//other" }, arena.allocator());
    try t.expectEqualStrings("mob/agent//other/aside", nested.name);
    var bad: Options = .{ .word = "", .start = .parent };
    try t.expectError(error.StartConflict, bad.target(.{ .kind = .chat, .name = "mob/agent", .suffix = .reset }, arena.allocator()));
}

// The provider still runs as a real child; only the command's process boundary
// is supplied in memory. Each invocation gets its own config and storage.
const Invocation = struct {
    out: []const u8,
    err: []const u8,
    status: u8,
    consumed: usize,

    fn say(arena: std.mem.Allocator, io: std.Io, args: []const []const u8, input: []const u8, terminal: bool) !Invocation {
        const root = try @import("../testing/test_tmp.zig").make(arena, io, "m8-say-ctx");
        defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
        const agent = try std.fs.path.join(arena, &.{ root, "mobs/demo" });
        const providers = try std.fs.path.join(arena, &.{ root, "core/providers" });
        try std.Io.Dir.cwd().createDirPath(io, agent);
        try std.Io.Dir.cwd().createDirPath(io, providers);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ agent, "echo.md" }), .data = "* :brain::/demo/echo\n" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ providers, "demo.json" }), .data = "{\"cmd\":[\"m8\",\"demo-provider\"]}\n" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ agent, "rejected.md" }), .data = "* :brain::/rejected/mock\n" });
        const rejected = try std.json.Stringify.valueAlloc(arena, .{
            .cmd = &.{ "/bin/sh", "-c", "cat >/dev/null; printf '%s' \"$1\"", "mock", "{\"error\":{\"message\":\"Request blocked.\",\"type\":\"invalid_request_error\",\"code\":\"invalid_value\",\"param\":\"input\"}}" },
            .parse = &.{ "m8", "parse", "openai-responses" },
        }, .{});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ providers, "rejected.json" }), .data = rejected });
        var env: std.process.Environ.Map = .init(arena);
        try env.put("M8_CALL_ID", "ctx-test");
        try env.put(config.dirs_var, root);
        try env.put(config.user_root_var, try std.fs.path.join(arena, &.{ root, "user" }));
        try env.put(config.data_root_var, try std.fs.path.join(arena, &.{ root, "data" }));
        try env.put("HOME", root);
        try env.put("XDG_CONFIG_HOME", root);
        try env.put("XDG_DATA_HOME", root);
        try env.put("TMPDIR", root);
        var input_reader: std.Io.Reader = .fixed(input);
        var out: std.Io.Writer.Allocating = .init(arena);
        var err: std.Io.Writer.Allocating = .init(arena);
        const status = try command.run(.{
            .arena = arena,
            .io = io,
            .mode = .md,
            .env = &env,
            .self = @import("test_options").launcher,
            .args = args,
            .stdin = &input_reader,
            .stdin_terminal = terminal,
            .in = "",
            .out = &out.writer,
            .err = &err.writer,
            .stdout_pipe = true,
            .tty = null,
        });
        return .{ .out = out.written(), .err = err.written(), .status = status, .consumed = input_reader.seek };
    }
};

test "say --mob/--agent resolves like a :mob/agent address" {
    const t = std.testing;
    var heap: std.heap.ArenaAllocator = .init(t.allocator);
    defer heap.deinit();
    var threaded: std.Io.Threaded = .init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const arena = heap.allocator();
    const sigil_address = try Invocation.say(arena, io, &.{ "--no-send", ":demo/echo", "hello" }, "", false);
    const mob_agent_flags = try Invocation.say(arena, io, &.{ "--no-send", "--mob", "demo", "--agent", "echo", "hello" }, "", false);
    try t.expectEqual(@as(u8, 0), sigil_address.status);
    try t.expectEqual(@as(u8, 0), mob_agent_flags.status);
    try t.expectEqualStrings(sigil_address.out, mob_agent_flags.out);
    try t.expectEqualStrings(sigil_address.err, mob_agent_flags.err);
    const named = try Invocation.say(arena, io, &.{ "--no-send", ":demo/echo//parent/child", "hello" }, "", false);
    const repeated = try Invocation.say(arena, io, &.{ "--no-send", ":demo/echo", "--chat", "parent", "--chat", "child", "hello" }, "", false);
    try t.expectEqual(@as(u8, 0), named.status);
    try t.expectEqual(@as(u8, 0), repeated.status);
    try t.expectEqualStrings(named.out, repeated.out);
    try t.expectEqualStrings(named.err, repeated.err);
}
test "say --answer returns the ordinary run's final reply only" {
    const t = std.testing;
    var heap: std.heap.ArenaAllocator = .init(t.allocator);
    defer heap.deinit();
    var threaded: std.Io.Threaded = .init(t.allocator, .{});
    defer threaded.deinit();
    const result = try Invocation.say(heap.allocator(), threaded.io(), &.{ "--answer", ":demo/echo", "hello" }, "", false);
    try t.expectEqual(@as(u8, 0), result.status);
    try t.expectEqualStrings("* :robot::\n  > hello\n", result.out);
    try t.expectEqualStrings("", result.err);
}

test "say --answer reports a provider rejection on stderr and exits nonzero" {
    const t = std.testing;
    var heap: std.heap.ArenaAllocator = .init(t.allocator);
    defer heap.deinit();
    var threaded: std.Io.Threaded = .init(t.allocator, .{});
    defer threaded.deinit();
    const arena = heap.allocator();
    const notice = "(Request blocked. - failed with invalid_request_error; code: invalid_value; param: input)";
    for ([_][]const []const u8{
        &.{ "--answer", ":demo/rejected", "hello" },
        &.{ "--answer", "--unwrap", ":demo/rejected", "hello" },
    }) |args| {
        const result = try Invocation.say(arena, threaded.io(), args, "", false);
        try t.expectEqual(@as(u8, 1), result.status);
        try t.expectEqualStrings("", result.out);
        try t.expectEqualStrings(notice ++ "\n", result.err);
    }
    const normal = try Invocation.say(arena, threaded.io(), &.{ ":demo/rejected", "hello" }, "", false);
    try t.expectEqual(@as(u8, 0), normal.status);
    try t.expect(std.mem.indexOf(u8, normal.out, notice) != null);
    try t.expectEqualStrings("", normal.err);
}

test "say --answer finds a reply after an empty handoff" {
    const t = std.testing;
    var heap: std.heap.ArenaAllocator = .init(t.allocator);
    defer heap.deinit();
    var threaded: std.Io.Threaded = .init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const arena = heap.allocator();
    const root = try @import("../testing/test_tmp.zig").make(arena, io, "m8-say-answer-empty-handoff");
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const agent_dir = try std.fs.path.join(arena, &.{ root, "mobs/demo" });
    const providers_dir = try std.fs.path.join(arena, &.{ root, "core/providers" });
    try std.Io.Dir.cwd().createDirPath(io, agent_dir);
    try std.Io.Dir.cwd().createDirPath(io, providers_dir);
    const provider_script = try std.fs.path.join(arena, &.{ root, "provider.sh" });
    const tool_script = try std.fs.path.join(arena, &.{ root, "handoff.sh" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = provider_script,
        .data = "#!/bin/sh\n" ++
            "request=$(cat)\n" ++
            "if printf '%s' \"$request\" | grep -q 'original prompt'; then\n" ++
            "  printf '* :calling::handoff,c1\\n  > {}\\n'\n" ++
            "else\n" ++
            "  printf '* :robot::\\n  > final handoff reply\\n'\n" ++
            "fi\n",
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tool_script, .data = "#!/bin/sh\nprintf '* :brain:://new\\n'\n" });
    const provider_config = try std.json.Stringify.valueAlloc(arena, .{ .cmd = &.{ "/bin/sh", provider_script } }, .{});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ providers_dir, "scripted.json" }), .data = provider_config });
    const agent_text = try std.fmt.allocPrint(
        arena,
        "* :brain::/scripted/model\n\n* :toolbox::handoff\n  > `/bin/sh` `{s}`\n\n* :toolbox::handoff\n",
        .{tool_script},
    );
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ agent_dir, "agent.md" }), .data = agent_text });
    var env: std.process.Environ.Map = .init(arena);
    try env.put("M8_CALL_ID", "say-answer-empty-handoff-test");
    try env.put(config.dirs_var, root);
    try env.put(config.user_root_var, try std.fs.path.join(arena, &.{ root, "user" }));
    try env.put(config.data_root_var, try std.fs.path.join(arena, &.{ root, "data" }));
    try env.put("HOME", root);
    try env.put("XDG_CONFIG_HOME", root);
    try env.put("XDG_DATA_HOME", root);
    try env.put("TMPDIR", root);
    var input: std.Io.Reader = .fixed("");
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const status = try command.run(.{
        .arena = arena,
        .io = io,
        .mode = .md,
        .env = &env,
        .self = @import("test_options").launcher,
        .args = &.{ "--answer", ":demo/agent", "original prompt" },
        .stdin = &input,
        .in = "",
        .out = &out.writer,
        .err = &err.writer,
        .stdout_pipe = true,
        .tty = null,
    });
    try t.expectEqual(@as(u8, 0), status);
    try t.expectEqualStrings("* :robot::\n  > final handoff reply\n", out.written());
    try t.expectEqualStrings("", err.written());
}

test "say through Ctx retains piped submissions in every presentation" {
    const t = std.testing;
    var heap: std.heap.ArenaAllocator = .init(t.allocator);
    defer heap.deinit();
    const arena = heap.allocator();
    var threaded: std.Io.Threaded = .init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cases = [_]struct { flags: []const []const u8, user: ?[]const u8, bot: []const u8, texts: usize = 2 }{
        .{ .flags = &.{ "-r", "-i", "--no-advance", ":demo/echo" }, .user = "🙋", .bot = "🤖" },
        .{ .flags = &.{ "-i", "--no-advance", ":demo/echo" }, .user = ":raising_hand:", .bot = ":robot:" },
        .{ .flags = &.{ "-r", "-i", "--no-advance", "--answer", ":demo/echo" }, .user = null, .bot = "🤖", .texts = 1 },
        .{ .flags = &.{ "-i", "--no-advance", "--unwrap", ":demo/echo" }, .user = null, .bot = "ctx submission" },
    };
    for (cases) |case| {
        const result = try Invocation.say(arena, io, case.flags, "ctx submission\n", false);
        try t.expectEqual(@as(u8, 0), result.status);
        try t.expectEqualStrings("", result.err);
        try t.expectEqual(case.texts, std.mem.count(u8, result.out, "ctx submission"));
        const reply = std.mem.indexOf(u8, result.out, case.bot) orelse return error.MissingReply;
        if (case.user) |user| {
            try t.expectEqual(@as(usize, 1), std.mem.count(u8, result.out, user));
            const submitted = std.mem.indexOf(u8, result.out, user).?;
            try t.expect(submitted < reply);
            try t.expect(std.mem.indexOf(u8, result.out[submitted..reply], "ctx submission") != null);
        } else {
            try t.expectEqual(@as(usize, 0), std.mem.count(u8, result.out, "🙋"));
            try t.expectEqual(@as(usize, 0), std.mem.count(u8, result.out, ":raising_hand:"));
        }
        if (case.user != null and std.mem.eql(u8, case.flags[0], "-r")) {
            try t.expect(std.mem.indexOf(u8, result.out, "\n\n") != null);
            try t.expect(std.mem.indexOf(u8, result.out, "\n\n▐ 🤖") != null);
            try t.expect(std.mem.indexOf(u8, result.out, "ctx submission") != null);
            try t.expect(std.mem.indexOf(u8, result.out, "\n\n▐ 🧠") == null);
        }
    }
}

test "say supplied stdin is opt-in and terminal EOF is a single submission" {
    const t = std.testing;
    var heap: std.heap.ArenaAllocator = .init(t.allocator);
    defer heap.deinit();
    const arena = heap.allocator();
    var threaded: std.Io.Threaded = .init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const untouched = try Invocation.say(arena, io, &.{ "--no-send", ":demo/echo", "prompt" }, "not submitted", false);
    try t.expectEqual(@as(u8, 0), untouched.status);
    try t.expectEqual(@as(usize, 0), untouched.consumed);
    try t.expect(std.mem.indexOf(u8, untouched.out, "not submitted") == null);
    for ([_][]const u8{ "", "final without newline", "first\nsecond\n" }) |input| {
        const result = try Invocation.say(arena, io, &.{ "-i", "--no-send", ":demo/echo" }, input, true);
        try t.expectEqual(@as(u8, 0), result.status);
        try t.expectEqualStrings("", result.err);
        var lines = std.mem.tokenizeScalar(u8, input, '\n');
        while (lines.next()) |line| try t.expect(std.mem.indexOf(u8, result.out, line) != null);
        try t.expectEqual(input.len, result.consumed);
    }
}
