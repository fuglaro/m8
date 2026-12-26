//! `call` — run a command.
//!
//!     m8 call PROG [ARGS]             run a program from the environment
//!     m8 call --no-wrap PROG [ARGS]   one that answers in records itself
//!     m8 call --md PROG [ARGS]        one that answers in markdown
//!
//! What a command may not do is not asked about here. A 🛡 is the process a
//! command runs inside, so refusing, asking and confining are all arranged
//! around this rather than as conditions within it — which is why there is no
//! flag, no list, and nothing to keep in step with what a shield can mean.
//!
//! Output is m8: the child's stdout becomes a 🧾 receipt, or a 📜 under `--md`. A non-zero exit is a
//! 🚫 naming the code, with the child's stderr after it when there was any —
//! a failure with no reason in it tells a model only that something broke.
//! Stdin remains whatever descriptor call was given. Stdout is captured only
//! so it can be written as the m8 answer while the program is still speaking.
//!
//! One ending is neither: exit 75 having said nothing, with a stderr that
//! opens `QUESTION:`. That is a question for the person, and it leaves here the way
//! it arrived so the run that made the call can put it to them.

const std = @import("std");
const api = @import("../api.zig");
const doc = @import("../m8/doc.zig");
const width = @import("../m8/width.zig");
const highlight = @import("../m8/highlight.zig");
const argline = @import("call/argline.zig");
const diagnostic_lock = @import("../diagnostics.zig");
const Ctx = api.Ctx;

pub const command: api.Command = .{
    .name = "call",
    .summary = "run a program and write its result as m8",
    // A spawned program owns stdin. Reading it here would take the bytes it
    // is waiting for.
    .takes = .nothing,
    .run = run,
    .help = page,
};

pub const Error = error{ NothingToRun, MissingTmpdir };

const Options = struct {
    how: Answer = .framed,
    mob_space: bool = false,
    args: []const []const u8,

    fn parse(args: []const []const u8) Options {
        var options: Options = .{ .args = args };
        while (options.args.len > 0) {
            const arg = options.args[0];
            if (std.mem.eql(u8, arg, "--mob-space")) {
                options.mob_space = true;
            } else if (std.mem.eql(u8, arg, "--no-wrap")) {
                options.how = .unwrapped;
            } else if (std.mem.eql(u8, arg, "--md")) {
                options.how = .scrolled;
            } else break;
            options.args = options.args[1..];
        }
        return options;
    }
};

fn run(ctx: Ctx) !u8 {
    const options = Options.parse(ctx.args);
    if (options.args.len == 0) return help(ctx);
    const cwd = if (options.mob_space) blk: {
        const tmpdir = ctx.env.get("TMPDIR") orelse "";
        if (tmpdir.len == 0) {
            try ctx.err.writeAll("m8 call: --mob-space requires TMPDIR to be set and non-empty\n");
            return Error.MissingTmpdir;
        }
        break :blk tmpdir;
    } else null;
    const expanded = try argline.line(ctx.arena, ctx.env, ctx.err, options.args);
    if (expanded.len == 0) {
        try ctx.err.writeAll("m8 call: everything expanded away\n");
        return Error.NothingToRun;
    }

    const inner = api.transportContext(ctx);
    var answering = inner;
    if (ctx.env.get("M8_CALL_ID")) |id| answering.call_id = id;
    return spawn(answering, expanded, options.how, cwd, if (ctx.verbosity > 0) ctx.err else null);
}

/// Run an already-built command line.
///
/// Whatever may not happen has already been arranged: the argv it is handed is
/// the tool standing inside its shields, so there is nothing left here to
/// gate. Refusing, asking and confining are wrappers around this, not
/// conditions inside it.
pub fn execute(ctx: Ctx, argv: []const []const u8, how: Answer) !u8 {
    return executeWithDiagnostics(ctx, argv, how, ctx.err);
}

/// Keep protocol diagnostics on `ctx.err`, but stream verbose child stderr to
/// a separate display. The capture must not receive successful status chatter.
pub fn executeWithDiagnostics(ctx: Ctx, argv: []const []const u8, how: Answer, diagnostics: *std.Io.Writer) !u8 {
    if (argv.len == 0) return Error.NothingToRun;
    return spawn(ctx, argv, how, null, if (ctx.verbosity > 0) diagnostics else null);
}

/// What becomes of what the command said.
///
/// Framing is what `m8 call` is for, and a definition asks for it by naming
/// `call`. A tool's own command is run without it: it answers in m8, by
/// whatever means its definition chose, and is read rather than quoted.
pub const Answer = enum {
    /// Quoted into a 🧾, with a verdict under it. What `m8 call` does.
    framed,
    /// Quoted into a 📜 instead, to be read as markdown. What `m8 call --md`
    /// does.
    scrolled,
    /// Records the program wrote itself, such as a 🔗, with the verdict under
    /// them if missing. What `m8 call --no-wrap` does.
    unwrapped,
    /// Passed through exactly as it stands. The caller reads the records; it
    /// neither needs nor receives framing from here.
    document,
};

/// Resolve the program after placeholders have settled which word is argv0.
/// `m8` there is the launcher that established this environment, just as it
/// is for a provider, tool, shield, or riff.
fn executable(arena: std.mem.Allocator, self: []const u8, expanded: []const []const u8) ![]const []const u8 {
    if (!std.mem.eql(u8, expanded[0], "m8")) return expanded;
    const copy = try arena.dupe([]const u8, expanded);
    copy[0] = self;
    return copy;
}

fn spawn(ctx: Ctx, argv: []const []const u8, how: Answer, cwd: ?[]const u8, diagnostics: ?*std.Io.Writer) !u8 {
    // What was inherited, and then what this call is saying. The call's own
    // values are put last, so an inherited variable cannot shadow them. What
    // a shield does to an environment it does in its own process, further out
    // than this one.
    const environ = try api.childEnvironment(ctx.arena, ctx, ctx.extra_env);
    // The outer display budgets for its quote lead. Here only a literal
    // receipt adds indentation; markdown and document passthrough add none.
    const padding = if (how == .framed) doc.Sigil.result.indent().len else 0;
    try width.reserve(ctx.arena, environ, highlight.terminalWidth(ctx.env), padding);
    const full = try executable(ctx.arena, ctx.self, argv);

    var child = try std.process.spawn(ctx.io, .{
        .argv = full,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
        .environ_map = environ,
        .stdin = .inherit,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    // Both pipes are drained together. Reading one and then the other
    // deadlocks as soon as a tool fills the pipe nobody is reading — which is
    // why `std.process.run` did it this way, and the only thing that changes
    // here is that what arrives is written out rather than kept.
    var streams: std.Io.File.MultiReader.Buffer(2) = undefined;
    var pipes: std.Io.File.MultiReader = undefined;
    pipes.init(ctx.arena, ctx.io, streams.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();

    var said: Body = .{
        .out = ctx.out,
        .mode = ctx.mode,
        .call_id = ctx.call_id,
        .frame = how == .framed or how == .scrolled,
        .sigil = if (how == .scrolled) .scroll else .result,
    };
    var verdict_diag: doc.Diagnostic = .{};
    var parser: doc.Parser = .{ .arena = ctx.arena, .diag = &verdict_diag };
    var verdict: Verdict = .{ .id = ctx.call_id };
    var read_verdict = how == .unwrapped;
    var complaint: Tail = .{};

    // Read as much at a time as anything else here does. Everything is tossed
    // each round, so asking for the window back is a rebase rather than a
    // growth: the buffers settle at one window and stay there, however much
    // goes through them.
    //
    // What is passed on ends on a whole character. A read that stopped inside
    // one leaves it in the buffer, where the next read finishes it.
    const window = 64 * 1024;
    while (pipes.fill(window, .none)) |_| {
        const out = wholeChars(pipes.reader(0).buffered());
        if (out.len > 0) {
            if (read_verdict) parser.feed(out, &verdict) catch {
                read_verdict = false;
            };
            try said.write(out);
            try ctx.out.flush();
            pipes.reader(0).toss(out.len);
        }
        const complained = pipes.reader(1).buffered();
        if (complained.len > 0) {
            complaint.keep(complained);
            if (diagnostics) |err| {
                diagnostic_lock.lock();
                defer diagnostic_lock.unlock();
                try err.writeAll(complained);
                try err.flush();
            }
            pipes.reader(1).toss(complained.len);
        }
    } else |e| switch (e) {
        error.EndOfStream => {},
        else => return e,
    }
    try pipes.checkAnyError();
    // The stream stopped, so what is left is a character that never finished.
    const rest = pipes.reader(0).buffered();
    try said.write(rest);
    if (read_verdict) {
        const completed = if (parser.feed(rest, &verdict)) |_| parser.finish(&verdict) else |err| err;
        completed catch {
            read_verdict = false;
        };
    }

    const code = status(try child.wait(ctx.io));
    const wrote = try said.finish();
    const why = complaint.written(ctx.arena) catch "";
    // A separate capture still needs the protocol message. When display and
    // capture are the same writer, it has already arrived byte for byte.
    const replay = diagnostics == null or diagnostics.? != ctx.err;

    // A question for the person is handed up as it was asked, so whatever
    // stands outside this sees what the tool itself would have shown it.
    if (code == api.ask_exit and !wrote and std.mem.startsWith(u8, why, api.ask_lead)) {
        if (replay) try ctx.err.print("{s}\n", .{why});
        return code;
    }
    if (how == .document) {
        // Nothing said and a failure is a wrapper that stopped the tool, and
        // why it did is all there is to tell the model.
        if (replay and !wrote and code != 0 and why.len > 0) try ctx.err.print("{s}\n", .{why});
        return code;
    }

    // The verdict, which is only knowable now. Everything the tool said is
    // already written and already gone.
    if (wrote and !said.ended) try ctx.out.writeByte('\n');
    if (read_verdict and verdict.found) return code;
    if (code == 0) {
        try doc.write(ctx.out, ctx.mode, .{ .sigil = .ok, .value = ctx.call_id });
        return 0;
    }

    try doc.write(ctx.out, ctx.mode, .{
        .sigil = .failed,
        .value = ctx.call_id,
        .content = if (why.len > 0)
            try std.fmt.allocPrint(ctx.arena, "Failed with exit code {d}: {s}", .{ code, why })
        else
            try std.fmt.allocPrint(ctx.arena, "Failed with exit code {d}", .{code}),
    });
    return code;
}

/// Recognize an explicit verdict in passthrough output without holding its
/// body or delaying display. With no matching verdict, the exit code still
/// supplies one, including when the child failed without writing records.
const Verdict = struct {
    id: []const u8,
    found: bool = false,

    pub fn begin(v: *Verdict, sigil: doc.Sigil, value: []const u8) error{}!void {
        if ((sigil == .ok or sigil == .failed) and std.mem.eql(u8, value, v.id)) v.found = true;
    }
    pub fn line(_: *Verdict) error{}!void {}
    pub fn text(_: *Verdict, _: []const u8) error{}!void {}
    pub fn end(_: *Verdict) error{}!void {}
};

/// `bytes` up to its last whole character. A character is at most four
/// bytes, so only the last three can belong to one that is unfinished.
fn wholeChars(bytes: []const u8) []const u8 {
    var i = bytes.len;
    while (i > 0 and bytes.len - i < 3) {
        i -= 1;
        if (bytes[i] & 0xC0 != 0x80) {
            const need = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return bytes;
            return if (i + need > bytes.len) bytes[0..i] else bytes;
        }
    }
    return bytes;
}

/// What a tool said, written into a 🧾 as it says it.
///
/// The record is opened on the first byte, because a tool that says nothing is
/// answered by its verdict alone and an empty 🧾 is a record of nothing.
///
/// Newlines at the end are held rather than written. A program ends its last
/// line, and that final newline is how it ends the line rather than a blank
/// line of content — but which newline is the last one cannot be known until
/// the stream stops. So they are kept back and written only once something
/// follows them, which is the streaming form of trimming the end.
const Body = struct {
    out: *std.Io.Writer,
    mode: doc.Mode,
    call_id: []const u8,
    /// False for a 🧰 that declared it answers in m8: what it says is already
    /// records, and quoting them would make them content.
    frame: bool = true,
    sigil: doc.Sigil = .result,
    w: ?doc.ContentWriter = null,
    held: usize = 0,
    wrote: bool = false,
    /// Whether what was passed through ended its last line, so a verdict
    /// after it starts on a line of its own either way.
    ended: bool = false,

    /// What a tool says is bytes, and a record is text: a request carries it
    /// as a JSON string, which only valid UTF-8 can be. So what is not a
    /// character becomes U+FFFD, once per byte, here where it is first said
    /// rather than in every codec that will later send it. Pieces arrive
    /// ending on whole characters, so a broken one here is really broken.
    fn write(b: *Body, bytes: []const u8) !void {
        var start: usize = 0;
        var i: usize = 0;
        while (i < bytes.len) {
            const need = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
            if (need > 0 and i + need <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i..][0..need])) {
                i += need;
                continue;
            }
            try b.put(bytes[start..i]);
            try b.put(&std.unicode.replacement_character_utf8);
            i += 1;
            start = i;
        }
        try b.put(bytes[start..]);
    }

    fn put(b: *Body, bytes: []const u8) !void {
        if (!b.frame) {
            if (bytes.len == 0) return;
            b.wrote = true;
            b.ended = bytes[bytes.len - 1] == '\n';
            return b.out.writeAll(bytes);
        }
        var end = bytes.len;
        while (end > 0 and bytes[end - 1] == '\n') end -= 1;

        if (end == 0) {
            b.held += bytes.len;
            return;
        }
        if (b.w == null)
            b.w = try doc.ContentWriter.begin(b.out, b.mode, b.sigil, b.call_id);
        while (b.held > 0) : (b.held -= 1) try b.w.?.write("\n");
        try b.w.?.write(bytes[0..end]);
        b.held = bytes.len - end;
    }

    /// Whether anything was written, so the caller knows to separate what
    /// comes next from it.
    fn finish(b: *Body) !bool {
        if (!b.frame) return b.wrote;
        if (b.w) |*w| {
            try w.finish();
            return true;
        }
        return false;
    }
};

/// The last of what a tool complained about.
///
/// A failing program says why it failed at the end, so the end is what is
/// worth keeping — a fixed window that the newest bytes push the oldest out
/// of. Nothing grows, however much is written to it, and what lands in the
/// ledger is what a person would have scrolled to.
const Tail = struct {
    /// Whatever fits. A reason longer than this is a program logging rather
    /// than explaining, and the explanation is still at the bottom of it.
    const size = 8 * 1024;

    buf: [size]u8 = undefined,
    at: usize = 0,
    /// Whether the oldest bytes have been pushed out, which is what the
    /// leading `...` says when it lands.
    lost: bool = false,

    fn keep(t: *Tail, bytes: []const u8) void {
        // More than the window in one go: only its own tail can survive.
        if (bytes.len >= size) {
            @memcpy(&t.buf, bytes[bytes.len - size ..]);
            t.at = 0;
            t.lost = true;
            return;
        }
        const room = size - t.at;
        if (bytes.len < room) {
            @memcpy(t.buf[t.at..][0..bytes.len], bytes);
            t.at += bytes.len;
            return;
        }
        @memcpy(t.buf[t.at..][0..room], bytes[0..room]);
        @memcpy(t.buf[0 .. bytes.len - room], bytes[room..]);
        t.at = bytes.len - room;
        t.lost = true;
    }

    /// What was kept, oldest first, said to be a tail when it is one.
    /// Text, like a body, since it lands in a 🚫.
    fn written(t: *const Tail, arena: std.mem.Allocator) ![]const u8 {
        const kept = try t.raw(arena);
        if (std.unicode.utf8ValidateSlice(kept)) return kept;
        return std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(kept)});
    }

    fn raw(t: *const Tail, arena: std.mem.Allocator) ![]const u8 {
        if (!t.lost) return std.mem.trimEnd(u8, t.buf[0..t.at], "\n");

        var whole: std.ArrayList(u8) = .empty;
        try whole.appendSlice(arena, t.buf[t.at..]);
        try whole.appendSlice(arena, t.buf[0..t.at]);

        // Begin at a line rather than wherever the window happened to cut,
        // which also keeps the cut from landing inside a character — unless
        // that would leave nothing, which is a program that wrote more than
        // the window without ever ending a line. Then the cut is where it
        // fell, since a partial line beats no line.
        var from: usize = 0;
        if (std.mem.indexOfScalar(u8, whole.items, '\n')) |nl| {
            if (nl + 1 < whole.items.len) from = nl + 1;
        }
        const kept = std.mem.trimEnd(u8, whole.items[from..], "\n");
        return std.fmt.allocPrint(arena, "...{s}", .{kept});
    }
};

fn status(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        // A signalled child is not an exit status; report it the way a shell
        // does rather than pretending it returned something.
        .signal => |s| @as(u8, 128) +| @as(u8, @truncate(@backingInt(s))),
        else => 1,
    };
}

fn help(ctx: Ctx) !u8 {
    // Naming nothing to run is somebody finding out what may be run, so it is
    // a page they asked for rather than a mistake.
    try page(ctx, ctx.out);
    try ctx.out.flush();
    return 0;
}

fn page(ctx: Ctx, w: *std.Io.Writer) !void {
    _ = ctx;
    try w.writeAll(
        \\  m8 call [--mob-space] [--no-wrap | --md] PROG [ARGS]
        \\
        \\Runs PROG with ARGS. Stdin remains the descriptor call received.
        \\Stdout becomes a 🧾 receipt followed by 🟢 or 🚫 for its outcome.
        \\
        \\OPTIONS:
        \\
        \\  --mob-space  Run with TMPDIR as the working directory. TMPDIR must
        \\               be set and non-empty. Without this option, inherit
        \\               the working directory.
        \\  --md         Write the answer as a 📜 markdown document.
        \\  --no-wrap    Pass through stdout records (for example, 🔗 files)
        \\               and add the verdict if the child did not write one.
        \\
        \\PROGRAM ENVIRONMENT:
        \\
        \\A PROG named `m8` means the current launcher. Every program also
        \\receives its absolute path as M8.
        \\
        \\A program can ask a question by exiting 75, writing nothing to
        \\stdout, and opening stderr with `QUESTION:tool:`. It is run again
        \\after the answer, in $M8_EXCLAMATION_1 (then _2, and so on). Exiting
        \\75 again without asking returns the conversation to the person.
        \\
        \\CALL VARIABLES:
        \\
        \\A whole-argument placeholder expands to whole argv elements:
        \\
        \\  {{command}}       --command VALUE
        \\  {{command|-c}}    -c VALUE
        \\  {{command|}}      VALUE
        \\  {{deep?--deep}}   --deep, only when exactly true
        \\  {{deep!--deep}}   --deep, omitted only when exactly true
        \\  {{}}              -- followed by the whole call as JSON
        \\  {{|}}             the whole call as JSON, without a flag
        \\
        \\An unset variable leaves nothing; an empty one remains an empty
        \\argument. Placeholders must be whole words, so values cannot become
        \\command syntax.
        \\
        \\SECURITY:
        \\
        \\What a program may not do is a 🛡, not a flag here. A shield is the
        \\process a program runs inside. See `m8 secure-shield` and
        \\`m8 ask-shield`.
        \\
    );
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "m8 in executable position is the current launcher" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    const own = try executable(arena, "/opt/m8/bin/m8", &.{ "m8", "munge" });
    try testing.expectEqualStrings("/opt/m8/bin/m8", own[0]);
    try testing.expectEqualStrings("munge", own[1]);

    const other = &[_][]const u8{ "printf", "m8" };
    const untouched = try executable(arena, "/opt/m8/bin/m8", other);
    try testing.expectEqual(other.ptr, untouched.ptr);
    try testing.expectEqualStrings("m8", untouched[1]);
}

test "a tail keeps the end, and says when it dropped the start" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    // Under the window, it is everything, and the newline a program ends its
    // last line with is not part of what it said.
    var small: Tail = .{};
    small.keep("one\ntwo\n");
    try testing.expectEqualStrings("one\ntwo", try small.written(arena));

    // Over it, the end survives and the start is marked as gone.
    var full: Tail = .{};
    for (0..2000) |i|
        full.keep(try std.fmt.allocPrint(arena, "line {d}\n", .{i}));
    const kept = try full.written(arena);
    try testing.expect(std.mem.startsWith(u8, kept, "..."));
    try testing.expect(std.mem.endsWith(u8, kept, "line 1999"));
    try testing.expect(kept.len <= Tail.size + 3);
    // Whole lines: the window cut somewhere, and what is shown starts after
    // the next newline rather than mid-line.
    try testing.expect(std.mem.indexOf(u8, kept, "\nline ") != null);
    try testing.expect(std.mem.indexOf(u8, kept, "line 0\n") == null);

    // One write larger than the window is its own tail.
    var flood: Tail = .{};
    const big = try arena.alloc(u8, Tail.size * 3);
    @memset(big, 'x');
    @memcpy(big[big.len - 4 ..], "end\n");
    flood.keep(big);
    try testing.expect(std.mem.endsWith(u8, try flood.written(arena), "end"));
}

test "a body opens on the first byte and holds the last newline" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    // Nothing said is no record at all, so a verdict stands alone.
    var quiet: std.Io.Writer.Allocating = .init(arena);
    var none: Body = .{ .out = &quiet.writer, .mode = .md, .call_id = "c1" };
    try testing.expect(!try none.finish());
    try testing.expectEqualStrings("", quiet.written());

    // Newlines only are the same thing: a program that ended a line it never
    // began has said nothing.
    var blank: std.Io.Writer.Allocating = .init(arena);
    var only: Body = .{ .out = &blank.writer, .mode = .md, .call_id = "c1" };
    try only.write("\n\n");
    try testing.expect(!try only.finish());

    // Arriving in pieces reads the same as arriving whole, and the newline at
    // the end is how the last line ended rather than a line of its own.
    var split: std.Io.Writer.Allocating = .init(arena);
    var body: Body = .{ .out = &split.writer, .mode = .md, .call_id = "c1" };
    for ([_][]const u8{ "a\n", "\n", "b\n", "\n\n" }) |chunk| try body.write(chunk);
    try testing.expect(try body.finish());
    try testing.expectEqualStrings(
        \\* :receipt::c1
        \\  >     a
        \\  >
        \\  >     b
        \\
    , split.written());

    // Under --md the same answer is a 📜, carried as it is.
    var md: std.Io.Writer.Allocating = .init(arena);
    var scroll: Body = .{ .out = &md.writer, .mode = .md, .call_id = "c1", .sigil = .scroll };
    try scroll.write("# a\n");
    try testing.expect(try scroll.finish());
    try testing.expectEqualStrings("* :scroll::c1\n  > # a\n", md.written());
}

test "unwrapped records pass through, and a verdict always starts its own line" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    var body: Body = .{ .out = &out.writer, .mode = .md, .call_id = "c1", .frame = false };
    try body.write("* :link::c1\n  > <a.jpeg");
    try testing.expect(try body.finish());
    try testing.expect(!body.ended);
    try testing.expectEqualStrings("* :link::c1\n  > <a.jpeg", out.written());

    try body.write("\n");
    try testing.expect(body.ended);
}

test "what is not a character is said as U+FFFD, wherever a read cuts" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    // What `cat -v` makes of ▐ on macOS: the lead byte kept, the rest escaped.
    var broken: std.Io.Writer.Allocating = .init(arena);
    var body: Body = .{ .out = &broken.writer, .mode = .md, .call_id = "c1", .frame = false };
    try body.write("\xe2M-^V \xf0\x9f x \xff");
    _ = try body.finish();
    try testing.expectEqualStrings("\u{FFFD}M-^V \u{FFFD}\u{FFFD} x \u{FFFD}", broken.written());

    // A read that stops inside a character passes on what comes before it,
    // wherever the cut falls.
    const word = "a📜é▐z";
    for (1..word.len) |at| {
        const whole = wholeChars(word[0..at]);
        try testing.expect(std.unicode.utf8ValidateSlice(whole));
        try testing.expect(at - whole.len < 4);
    }
    try testing.expectEqualStrings(word, wholeChars(word));
    // Broken bytes are not held back: they will never finish.
    try testing.expectEqualStrings("x\xff", wholeChars("x\xff"));

    // One the stream stopped inside of is not a character either.
    var short: std.Io.Writer.Allocating = .init(arena);
    var cut: Body = .{ .out = &short.writer, .mode = .md, .call_id = "c1", .frame = false };
    try cut.write("ok\xf0\x9f");
    _ = try cut.finish();
    try testing.expectEqualStrings("ok\u{FFFD}\u{FFFD}", short.written());

    var complaint: Tail = .{};
    complaint.keep("bad \xe2M\n");
    try testing.expectEqualStrings("bad \u{FFFD}M", try complaint.written(arena));
}
test "mob-space combines with answer options and leaves program arguments alone" {
    for ([_][]const []const u8{
        &.{ "--mob-space", "--md", "pwd", "--no-wrap" },
        &.{ "--md", "--mob-space", "pwd", "--no-wrap" },
    }) |args| {
        const options = Options.parse(args);
        try testing.expect(options.mob_space);
        try testing.expectEqual(Answer.scrolled, options.how);
        try testing.expectEqualSlices([]const u8, args[2..], options.args);
    }
    const plain = Options.parse(&.{ "pwd", "--mob-space" });
    try testing.expect(!plain.mob_space);
    try testing.expectEqual(Answer.framed, plain.how);
    try testing.expectEqual(@as(usize, 2), plain.args.len);

    const unwrapped = Options.parse(&.{ "--mob-space", "--no-wrap", "pwd" });
    try testing.expect(unwrapped.mob_space);
    try testing.expectEqual(Answer.unwrapped, unwrapped.how);
    try testing.expectEqualStrings("pwd", unwrapped.args[0]);
}

test "execute hides successful stderr unless verbose" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var io: std.Io.Threaded = .init(testing.allocator, .{});
    defer io.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const argv = &[_][]const u8{ "/bin/sh", "-c", "printf 'body'; printf 'chatter\\n' >&2" };

    var ctx: Ctx = .{
        .arena = arena,
        .io = io.io(),
        .mode = .md,
        .env = &env,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &err.writer,
        .tty = null,
    };
    try testing.expectEqual(@as(u8, 0), try execute(ctx, argv, .framed));
    try testing.expectEqualStrings("", err.written());
    try testing.expect(std.mem.indexOf(u8, out.written(), "body") != null);

    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    ctx.verbosity = 1;
    try testing.expectEqual(@as(u8, 0), try execute(ctx, argv, .framed));
    try testing.expectEqualStrings("chatter\n", err.written());
}

test "diagnostics stream separately while failures remain in protocol capture" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var io: std.Io.Threaded = .init(testing.allocator, .{});
    defer io.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    var protocol_err: std.Io.Writer.Allocating = .init(arena);
    var display: std.Io.Writer.Allocating = .init(arena);
    const ctx: Ctx = .{
        .arena = arena,
        .io = io.io(),
        .mode = .md,
        .env = &env,
        .verbosity = 1,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &protocol_err.writer,
        .tty = null,
    };
    const argv = &[_][]const u8{ "/bin/sh", "-c", "printf 'bad reason\\n' >&2; exit 7" };
    try testing.expectEqual(@as(u8, 7), try executeWithDiagnostics(ctx, argv, .framed, &display.writer));
    try testing.expectEqualStrings("bad reason\n", display.written());
    try testing.expectEqualStrings("", protocol_err.written());
    try testing.expect(std.mem.indexOf(u8, out.written(), "Failed with exit code 7: bad reason") != null);
}

test "QUESTION diagnostics are retained once when display and capture are shared" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var io: std.Io.Threaded = .init(testing.allocator, .{});
    defer io.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const ctx: Ctx = .{
        .arena = arena,
        .io = io.io(),
        .mode = .md,
        .env = &env,
        .verbosity = 1,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &err.writer,
        .tty = null,
    };
    const argv = &[_][]const u8{ "/bin/sh", "-c", "printf 'QUESTION:tool:continue?\\n' >&2; exit 75" };
    try testing.expectEqual(@as(u8, 75), try execute(ctx, argv, .framed));
    try testing.expectEqualStrings("QUESTION:tool:continue?\n", err.written());
    try testing.expectEqualStrings("", out.written());
}

test "document diagnostics keep successful stderr out of protocol capture" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var io: std.Io.Threaded = .init(testing.allocator, .{});
    defer io.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    var protocol_err: std.Io.Writer.Allocating = .init(arena);
    var display: std.Io.Writer.Allocating = .init(arena);
    const ctx: Ctx = .{
        .arena = arena,
        .io = io.io(),
        .mode = .md,
        .env = &env,
        .verbosity = 1,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &protocol_err.writer,
        .tty = null,
    };
    const argv = &[_][]const u8{ "/bin/sh", "-c", "printf 'status chatter\\n' >&2" };
    try testing.expectEqual(@as(u8, 0), try executeWithDiagnostics(ctx, argv, .document, &display.writer));
    try testing.expectEqualStrings("status chatter\n", display.written());
    try testing.expectEqualStrings("", protocol_err.written());
    try testing.expectEqualStrings("", out.written());
}

test "document failure copies its reason to separate protocol capture" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var io: std.Io.Threaded = .init(testing.allocator, .{});
    defer io.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    var protocol_err: std.Io.Writer.Allocating = .init(arena);
    var display: std.Io.Writer.Allocating = .init(arena);
    const ctx: Ctx = .{
        .arena = arena,
        .io = io.io(),
        .mode = .md,
        .env = &env,
        .verbosity = 1,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &protocol_err.writer,
        .tty = null,
    };
    const argv = &[_][]const u8{ "/bin/sh", "-c", "printf 'document failed\\n' >&2; exit 9" };
    try testing.expectEqual(@as(u8, 9), try executeWithDiagnostics(ctx, argv, .document, &display.writer));
    try testing.expectEqualStrings("document failed\n", display.written());
    try testing.expectEqualStrings("document failed\n", protocol_err.written());
    try testing.expectEqualStrings("", out.written());
}

test "document QUESTION is shown separately and retained for protocol capture" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var io: std.Io.Threaded = .init(testing.allocator, .{});
    defer io.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    var protocol_err: std.Io.Writer.Allocating = .init(arena);
    var display: std.Io.Writer.Allocating = .init(arena);
    const ctx: Ctx = .{
        .arena = arena,
        .io = io.io(),
        .mode = .md,
        .env = &env,
        .verbosity = 1,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &protocol_err.writer,
        .tty = null,
    };
    const argv = &[_][]const u8{ "/bin/sh", "-c", "printf 'QUESTION:tool:continue?\\n' >&2; exit 75" };
    try testing.expectEqual(@as(u8, 75), try executeWithDiagnostics(ctx, argv, .document, &display.writer));
    try testing.expectEqualStrings("QUESTION:tool:continue?\n", display.written());
    try testing.expectEqualStrings("QUESTION:tool:continue?\n", protocol_err.written());
    try testing.expectEqualStrings("", out.written());
}

test "call gives children only its own padding budget in every output mode" {
    for ([_]Answer{ .framed, .scrolled, .unwrapped, .document }) |how| {
        var invocation = try @import("../command_input_test.zig").Invocation.init();
        defer invocation.deinit();
        const arena = invocation.arena.allocator();
        const expected = if (how == .framed) "76" else "80";
        const script = "printf '%s\\n' \"$COLUMNS\"";
        try testing.expectEqual(@as(u8, 0), try execute(invocation.ctx(&.{}, null), &.{ "/bin/sh", "-c", script }, how));
        if (how == .framed or how == .scrolled) {
            var diag: doc.Diagnostic = .{};
            const records = try doc.parse(arena, invocation.out.written(), &diag);
            try testing.expectEqualStrings(expected, records[0].content.?);
        } else {
            try testing.expect(std.mem.startsWith(u8, invocation.out.written(), expected));
        }
    }
}

test "call preserves unknown widths and clamps tiny widths for the subprocess" {
    for ([_]?[]const u8{ null, "bad", "0", "1", "20" }) |columns| {
        var invocation = try @import("../command_input_test.zig").Invocation.init();
        defer invocation.deinit();
        if (columns) |value| try invocation.env.put("COLUMNS", value) else _ = invocation.env.swapRemove("COLUMNS");
        // A known fallback is tested in width.zig. Unknown remains unknown
        // here when the test process is not attached to a terminal.
        if (highlight.terminalWidth(&invocation.env) > 0 and (columns == null or std.mem.eql(u8, columns.?, "bad") or std.mem.eql(u8, columns.?, "0"))) continue;
        try testing.expectEqual(@as(u8, 0), try execute(invocation.ctx(&.{}, null), &.{ "/bin/sh", "-c", "printf '%s\\n' \"${COLUMNS-unset}\"" }, .framed));
        var diag: doc.Diagnostic = .{};
        const records = try doc.parse(invocation.arena.allocator(), invocation.out.written(), &diag);
        const expected = if (columns) |value| (if (std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "20")) "20" else value) else "unset";
        try testing.expectEqualStrings(expected, records[0].content.?);
    }
}

test "document and no-wrap wrappers do not repeatedly shrink nested calls" {
    for ([_]Answer{ .document, .unwrapped }) |how| {
        var invocation = try @import("../command_input_test.zig").Invocation.init();
        defer invocation.deinit();
        // Model the budget already reserved by an outer display.
        try invocation.env.put("COLUMNS", "76");
        var ctx = invocation.ctx(&.{}, null);
        ctx.self = @import("test_options").launcher;
        try testing.expectEqual(@as(u8, 0), try execute(ctx, &.{ "m8", "call", "/bin/sh", "-c", "printf '%s\\n' \"$COLUMNS\"" }, how));
        var diag: doc.Diagnostic = .{};
        const records = try doc.parse(invocation.arena.allocator(), invocation.out.written(), &diag);
        try testing.expectEqualStrings("72", records[0].content.?);
    }
}

test "a transported chat survives nested m8 call process boundaries" {
    var invocation = try @import("../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    try invocation.env.put("M8_CHAT", ":demo/mathy//job");
    var ctx = invocation.ctx(&.{
        "m8",
        "call",
        "--md",
        "/bin/sh",
        "-c",
        "printf '%s' \"${M8_CHAT-unset}\"",
    }, null);
    ctx.self = @import("test_options").launcher;

    // This invokes the outer `m8 call`; its child starts a new m8 process,
    // whose root Ctx has no `.chat` field populated from the environment.
    try testing.expectEqual(@as(u8, 0), try run(ctx));
    try testing.expect(std.mem.indexOf(u8, invocation.out.written(), ":demo/mathy//job") != null);
}
