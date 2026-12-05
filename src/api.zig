//! The command contract: what every command is handed, and what it may talk to.
//!
//! Most commands are filters over an m8 stream: they read a document on stdin
//! and write one on stdout. Anything said to the *person* goes to the terminal
//! instead, on its own channel, so a command that opens a UI is still a legal
//! member of a pipeline.
//!
//! Keeping interaction off stdout is the whole reason this works. A command
//! that printed its prompt to stdout would corrupt every downstream reader.

const std = @import("std");
const Allocator = std.mem.Allocator;
const doc = @import("m8/doc.zig");
const config = @import("config.zig");

pub const Ctx = struct {
    arena: Allocator,
    io: std.Io,
    /// The spelling to write in. Markdown for every command, whatever stdout
    /// is, so a command says the same thing to a terminal as to a pipe. Only
    /// the address prompt and a command marked `terminal` are handed the rendered
    /// spelling when stdout is one.
    mode: doc.Mode,
    /// The environment inherited at startup, or a narrower copy with values
    /// belonging to an outer call removed. Borrowed and never mutated here.
    env: *const std.process.Environ.Map,
    /// The launcher executable for this process and its descendants.
    self: []const u8 = "m8",
    /// Verbosity parsed at the process root and raised for this run.
    verbosity: u8 = 0,
    /// Explicit chat addressed by the current command, in canonical address
    /// spelling (for example `:demo/mathy//job`). Empty when no chat was
    /// explicitly addressed; model and turn targets are never chats.
    chat: []const u8 = "",
    /// The call this is answering, which names the 🧾 or 🚫 written back.
    /// Empty when a command was run straight from the shell.
    call_id: []const u8 = "",
    /// What a call hands its tool, in the environment rather than in the
    /// command, which is the one way a call is carried.
    extra_env: []const EnvVar = &.{},
    /// The words this process was started with, its own name first. Empty
    /// where there is no process around a command, as in a test.
    argv: []const []const u8 = &.{},
    /// Arguments after the command name.
    args: []const []const u8,
    /// Process stdin, available only when the command owns raw stdin (or opts in).
    /// Null means no process input was supplied. `in` remains the pre-read document.
    stdin: ?*std.Io.Reader = null,
    /// Whether process stdin is a terminal; distinct from the interaction tty.
    stdin_terminal: bool = false,
    /// The incoming document, pre-read for commands that take a document.
    /// Empty when nothing was piped in. Its reader is then null, preventing a
    /// command from accidentally consuming the same process input a second time.
    in: []const u8,
    /// The outgoing document.
    out: *std.Io.Writer,
    /// Diagnostics and help. Never part of the document, always visible, and
    /// unlike `tty` it is there even under a pipe.
    err: *std.Io.Writer,
    /// Whether stdout is a pipe. A downstream command such as `head` is
    /// allowed to close it early; a write failure there is a successful early
    /// termination rather than a diagnostic.
    stdout_pipe: bool = false,
    /// The person, when there is one, for anything that needs an answer back.
    /// Null under a pipe or in a script, which is the signal to run
    /// non-interactively rather than to fail.
    tty: ?Tty,
};

/// One variable handed to a child. Named rather than positional, so a tool
/// written in any language reads it the way that language already reads its
/// environment.
pub const EnvVar = struct { key: []const u8, value: []const u8 };

/// Recover chat identity carried across a process boundary. Explicit command
/// context wins; callers that establish a fresh/unaddressed run must clear
/// `M8_CHAT` before calling this.
pub fn transportContext(ctx: Ctx) Ctx {
    if (ctx.chat.len > 0) return ctx;
    var transported = ctx;
    if (ctx.env.get("M8_CHAT")) |chat| transported.chat = chat;
    return transported;
}

/// Build the environment for an external process boundary.
pub fn childEnvironment(arena: Allocator, ctx: Ctx, overlays: []const EnvVar) !*std.process.Environ.Map {
    var m = try ctx.env.clone(arena);
    for (overlays) |v| try m.put(v.key, v.value);
    // Identity and run state are canonical: neither an inherited value nor an
    // overlay belonging to one child may say something else.
    try m.put("M8", ctx.self);
    var verbosity_buf: [3]u8 = undefined;
    const verbosity = try std.fmt.bufPrint(&verbosity_buf, "{}", .{ctx.verbosity});
    try m.put("M8_VERBOSITY", verbosity);
    // A child inherits only the chat explicitly addressed by this run. This
    // also removes a caller's stale M8_CHAT when this run has no chat target.
    if (ctx.chat.len > 0) {
        try m.put("M8_CHAT", ctx.chat);
    } else {
        _ = m.swapRemove("M8_CHAT");
    }
    // Preserve the parent's config context; process launch neither discovers
    // config nor revalidates the list, and overlays cannot replace it.
    for ([_][]const u8{ config.dirs_var, config.user_root_var, config.data_root_var }) |key| {
        if (ctx.env.get(key)) |value| {
            try m.put(key, value);
        } else {
            _ = m.swapRemove(key);
        }
    }
    const out = try arena.create(std.process.Environ.Map);
    out.* = m;
    return out;
}

/// How a tool asks the person something: this exit status, nothing on stdout,
/// and a stderr that opens with `ask_lead`. `EX_TEMPFAIL` — it could not
/// finish, and is worth running again.
pub const ask_exit = 75;
pub const ask_lead = "QUESTION:";
/// Who is asking follows the lead and closes with a colon: the tool itself,
/// or a shield by the name it was told it stands as.
pub const asks_tool = "tool";
pub const asks_shield = "shield_";
/// What the person answered, in the environment of the call it was said to.
/// `M8_EXCLAMATION_1` is the first thing they answered the tool, and so on
/// up. What they answered a shield has its name after: `M8_EXCLAMATION_1_ask`.
pub const exclamation = "M8_EXCLAMATION_";

/// A name as part of a variable's. Whoever chose it was not choosing a
/// variable's name, and nothing says they chose one a variable can have.
pub fn component(arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, name);
    for (out) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
        c.* = '_';
    };
    return out;
}

/// The interaction channel. Separate from `in`/`out` by construction.
pub const Tty = struct {
    r: *std.Io.Reader,
    w: *std.Io.Writer,
};

/// What a command is handed on `in`.
///
/// Every command is `m8 CMD ARGS` with stdin, and none of them is handed a
/// name the command line resolved for it: a command that wants one takes it
/// as an argument and resolves it itself, as `m8 say :demo/mathy` does.
///
/// So the one question is whether stdin is the command's to read. Most read
/// it whole. `call` and anything else that hands stdin to a child must not,
/// or it would swallow the bytes that child is waiting for.
pub const Takes = enum {
    stdin,
    nothing,
};

pub const Command = struct {
    name: []const u8,
    summary: []const u8,
    /// Whether `in` is filled with stdin.
    takes: Takes = .stdin,
    /// Whether it is handed the rendered spelling when stdout is a terminal.
    /// Almost nothing is: a command that answered a terminal differently
    /// would be two commands, and only one of them could be piped.
    terminal: bool = false,
    /// The exit status. A filter returns 0; `call` returns whatever it ran.
    run: *const fn (Ctx) anyerror!u8,
    /// This command at length, after the line that names it: what it takes
    /// and what it answers with. `page` writes that line from `summary`.
    ///
    /// The writer is handed in rather than taken from `Ctx`, because which
    /// channel a page belongs on is the caller's business: a page somebody
    /// asked for goes to stdout where it can be paged and piped, and a page
    /// handed back instead of what they asked for goes to stderr where it
    /// cannot become part of a document.
    ///
    /// `ctx.args` are the words after the command's own name.
    help: ?*const fn (Ctx, *std.Io.Writer) anyerror!void = null,
};

/// Whether the next word is asking for a page rather than naming anything.
///
/// Asked once, here, so no command has to remember to answer `--help` and no
/// two answer it differently. m8 reads it before a command sees its arguments;
/// prompt words after an address are prose only after their `--` separator.
/// A command's page as `--help` answers it: its name and summary on the first
/// line, the way a manual's NAME line reads, and then whatever the command
/// has to say for itself. The line is written here and nowhere else, so what
/// a listing says about a command is what its own page opens with.
pub fn page(c: Command, ctx: Ctx, w: *std.Io.Writer) !void {
    try w.print("m8 {s} - {s}\n", .{ c.name, c.summary });
    const body = c.help orelse return;
    try w.writeByte('\n');
    try body(ctx, w);
}

pub fn wantsHelp(args: []const []const u8) bool {
    return args.len > 0 and std.mem.eql(u8, args[0], "--help");
}

test "a child environment adds process state without changing its base" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    var base: std.process.Environ.Map = .init(arena);
    try base.put("KEPT", "yes");
    try base.put("M8", "/wrong");
    try base.put(config.dirs_var, "/p/.m8st8:/u/m8st8");
    var out: std.Io.Writer.Allocating = .init(arena);
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const ctx: Ctx = .{
        .arena = arena,
        .io = threaded.io(),
        .mode = .md,
        .env = &base,
        .self = "/right/m8",
        .verbosity = 2,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &out.writer,
        .tty = null,
    };
    const child = try childEnvironment(arena, ctx, &.{.{ .key = "EXTRA", .value = "one" }});
    try std.testing.expectEqualStrings("/wrong", base.get("M8").?);
    try std.testing.expectEqualStrings("/right/m8", child.get("M8").?);
    try std.testing.expectEqualStrings("2", child.get("M8_VERBOSITY").?);
    try std.testing.expectEqualStrings("yes", child.get("KEPT").?);
    try base.put("M8_CHAT", ":stale/parent");
    var addressed_ctx = ctx;
    addressed_ctx.chat = ":demo/mathy//job";
    const addressed = try childEnvironment(arena, addressed_ctx, &.{.{ .key = "M8_CHAT", .value = ":wrong/chat" }});
    try std.testing.expectEqualStrings(":demo/mathy//job", addressed.get("M8_CHAT").?);
    const unaddressed = try childEnvironment(arena, ctx, &.{.{ .key = "M8_CHAT", .value = ":wrong/chat" }});
    try std.testing.expect(unaddressed.get("M8_CHAT") == null);
    try std.testing.expectEqualStrings("one", child.get("EXTRA").?);
    try std.testing.expectEqualStrings(base.get(config.dirs_var).?, child.get(config.dirs_var).?);
    // Even a bad registry location must not be inspected during child launch.
    try base.put("XDG_CONFIG_HOME", "/dev/null");
    const inherited = try childEnvironment(arena, ctx, &.{.{ .key = config.dirs_var, .value = "/wrong" }});
    try std.testing.expectEqualStrings(base.get(config.dirs_var).?, inherited.get(config.dirs_var).?);
    try base.put(config.user_root_var, "/u/m8st8");
    try base.put(config.data_root_var, "/data/m8st8");
    const layered = try childEnvironment(arena, ctx, &.{
        .{ .key = config.user_root_var, .value = "/wrong" },
        .{ .key = config.data_root_var, .value = "/wrong" },
    });
    try std.testing.expectEqualStrings("/u/m8st8", layered.get(config.user_root_var).?);
    try std.testing.expectEqualStrings("/data/m8st8", layered.get(config.data_root_var).?);

    // No inherited context means no eager discovery, even with an overlay.
    _ = base.swapRemove(config.dirs_var);
    const unset = try childEnvironment(arena, ctx, &.{.{ .key = config.dirs_var, .value = "/wrong" }});
    try std.testing.expect(unset.get(config.dirs_var) == null);
    try base.put(config.dirs_var, "");
    const empty = try childEnvironment(arena, ctx, &.{});
    try std.testing.expectEqualStrings("", empty.get(config.dirs_var).?);
}

test "only a leading long help option asks for help" {
    try std.testing.expect(wantsHelp(&.{"--help"}));
    try std.testing.expect(wantsHelp(&.{ "--help", "more" }));
    try std.testing.expect(!wantsHelp(&.{}));
    try std.testing.expect(!wantsHelp(&.{"-h"}));
    try std.testing.expect(!wantsHelp(&.{ "value", "--help" }));
}

/// The terminal, opened as its own channel.
pub const TtyFiles = struct {
    file: std.Io.File,
    r: std.Io.File.Reader,
    w: std.Io.File.Writer,
    r_buf: [4096]u8,
    w_buf: [4096]u8,
};

/// Open the terminal as its own channel. Absent under a pipe, which commands
/// read as "run non-interactively" rather than as a failure.
pub fn openTty(io: std.Io, storage: *TtyFiles) ?Tty {
    const f = std.Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write }) catch return null;
    storage.file = f;
    storage.r = f.readerStreaming(io, &storage.r_buf);
    storage.w = f.writerStreaming(io, &storage.w_buf);
    return .{ .r = &storage.r.interface, .w = &storage.w.interface };
}

/// Read the incoming document.
///
/// A terminal on stdin means there is no incoming document — nobody pipes a
/// conversation in by hand — so it reads as empty. Waiting for an EOF the
/// terminal will never send just hangs.
pub fn readDocument(reader: *std.Io.Reader, terminal: bool, arena: Allocator) ![]const u8 {
    if (terminal) return "";
    return reader.allocRemaining(arena, .unlimited);
}
