//! Running a ledger: saying what it says, and doing what it asks for.
//!
//! The ledger is the conversation. A reply is appended to it, a 📲 is
//! appended to it, and the answer to that 📲 is appended to it — so what goes
//! back to the model next time round is the same records a person would read.
//! Nothing is assembled on the side and nothing is thrown away.
//!
//! What a run hands back is the ledger as it arrived, still naming what it
//! continues, plus whatever this run added — a turn, ready to be kept.
//! Expanding that gives back exactly what ran. Keeping it is `tag`'s business,
//! not this one's.

const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent.zig");
const config = @import("config.zig");
const ledger = @import("ledger.zig");
const policy = @import("policy.zig");
const provider = @import("provider.zig");
const session = @import("session.zig");
const codec = @import("codec.zig");
const toolbox = @import("toolbox.zig");
const shield = @import("shield.zig");
const doc = @import("m8/doc.zig");
const sigil = @import("m8/sigil.zig");
const highlight = @import("m8/highlight.zig");
const api = @import("api.zig");
const Ctx = api.Ctx;
const posix = std.posix;

/// Ctrl-C reaches a run and the tool it is running together, as one process
/// group. The tool stops however it stops; the run outlives it long enough
/// to write down how, close what it will not now run, and keep all of it.
var interrupted = std.atomic.Value(bool).init(false);

/// Whether the run received a request to stop, even if a child reports its
/// termination as a provider or tool failure instead of `Interrupted`.
pub fn wasInterrupted() bool {
    return interrupted.load(.monotonic);
}

fn onInterrupt(sig: posix.SIG) callconv(.c) void {
    // A second one is someone who meant it: stop where it stands.
    if (interrupted.swap(true, .monotonic)) {
        posix.sigaction(sig, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 }, null);
        posix.raise(sig) catch {};
    }
}

const stopped = "Not run: the run was interrupted.";
const died = "Interrupted: the run stopped while this was running, so it may or may not have finished.";

pub const Options = struct {
    /// Explicit addressed owner, retained even if its chat currently points
    /// directly to a model and expansion therefore has no authored origin.
    owner: []const u8 = "",
    /// Write the ledger that arrived ahead of what the run adds, so what goes
    /// out is the whole turn. What `send` does; the address prompt shows only
    /// what the run adds.
    echo_given: bool = false,
    /// Keep the run as it goes rather than once it is over. What a provider
    /// or a tool has finished saying happened, whatever becomes of the next
    /// one, so a run that dies keeps everything up to where it died.
    keep: ?Keeper = null,
    /// The last record already rendered by the caller, if this run continues
    /// an existing display (for example, `say`'s rendered submission).
    previous: ?sigil.Sigil = null,
    /// Stream the complete turn in markdown to this writer as records arrive.
    trace: ?*std.Io.Writer = null,
    /// How much is said on stderr about what the run is doing: nothing, a
    /// line as each thing happens, or more. Whatever the run starts is told
    /// the same, as `M8_VERBOSITY`, and a run started with that set says as
    /// much without being asked.
    verbosity: u8 = 0,
};

/// Somewhere a run is kept, a piece at a time.
///
/// A piece is a turn: the 🧠 it continues, and what one model call or one
/// tool call added. The first opens with the ledger as it arrived, and each
/// one after with the name the last was kept under — so the pieces are a
/// chain, and expanding the last gives back the whole run.
pub const Keeper = struct {
    ctx: *anyopaque,
    /// The folder its turns go in, which is where their snips go too.
    home: []const u8,
    /// Keep these records as a turn, and say what it is called.
    keep: *const fn (ctx: *anyopaque, piece: []const doc.Record) anyerror![]const u8,
};

/// How much of a run has been handed to its keeper, and what the next piece
/// continues.
const Progress = struct {
    keeper: ?Keeper,
    lead: []const doc.Record,
    kept: usize = 0,

    fn keep(self: *Progress, arena: Allocator, turn: []const doc.Record) !void {
        const k = self.keeper orelse return;
        if (turn.len == self.kept) return;
        var piece: std.ArrayList(doc.Record) = .empty;
        try piece.appendSlice(arena, self.lead);
        try piece.appendSlice(arena, turn[self.kept..]);
        const name = try k.keep(k.ctx, piece.items);
        const lead = try arena.alloc(doc.Record, 1);
        lead[0] = .{ .sigil = .agent, .value = name };
        self.lead = lead;
        self.kept = turn.len;
    }
};

/// Run whatever `ctx.in` holds, writing the reply as it arrives, and hand
/// back the turn: what arrived, settled, and everything the run added.
pub fn run(handed: Ctx, opts: Options) ![]const doc.Record {
    interrupted.store(false, .monotonic);
    const arena = handed.arena;
    var ctx = handed;
    ctx.verbosity = @max(handed.verbosity, opts.verbosity);
    ctx.env = try unanswered(arena, handed.env);
    const level = ctx.verbosity;
    const io = ctx.io;
    const out = ctx.out;
    const mode = ctx.mode;

    var diag: doc.Diagnostic = .{};
    const given = try doc.parse(arena, ctx.in, &diag);

    const full_dirs = try config.discover(arena, io, ctx.env);
    const dirs = if (config.mobName(opts.owner) != null)
        try config.pin(arena, io, full_dirs, opts.owner)
    else
        full_dirs;
    // Tool children inherit the parent's validated config context, not the
    // original environment's possibly unvalidated list.
    const inherited = try arena.create(std.process.Environ.Map);
    inherited.* = try ctx.env.clone(arena);
    try config.inherit(arena, full_dirs, inherited);
    ctx.env = inherited;
    const expanded = try ledger.expandRecords(
        arena,
        io,
        dirs,
        given,
        doc.detect(ctx.in) orelse .md,
    );

    // A mob's own scratch, made before any tool runs. Worked out once: it
    // belongs to the mob rather than to a call, which is what lets a tool
    // write a file and answer with a path the next call can open.
    const owner = if (config.mobName(opts.owner) != null) opts.owner else expanded.origin;
    const mob_dir = (try config.mobDir(arena, io, dirs, owner)) orelse "";
    const mob_st8_dir = (try config.mobSt8Dir(arena, io, dirs, owner)) orelse "";
    const scratch = (try config.mobTmp(arena, io, dirs, owner)) orelse "";

    var records: std.ArrayList(doc.Record) = .empty;
    try records.appendSlice(arena, try ledger.withInheritedInit(arena, io, full_dirs, expanded.records));

    const def = try agent.project(arena, records.items);
    if (def.model.len == 0) return agent.Error.NoModel;
    if (def.provider.len == 0) return agent.Error.NoProvider;

    const providers = try config.providers(arena, io, ctx.env);
    const p = try provider.read(arena, providers, def.provider);

    // The commands are found once, before anything is said, so a provider
    // that is not there fails before a turn is half made.
    const stages = try provider.stages(arena, io, ctx.self, try config.coreDirs(arena, io, ctx.env), p);
    var provider_env: std.ArrayList(api.EnvVar) = .empty;
    if (scratch.len > 0) try provider_env.append(arena, .{ .key = "TMPDIR", .value = scratch });
    if (mob_dir.len > 0) try provider_env.append(arena, .{ .key = "M8_MOB_DIR", .value = mob_dir });
    if (mob_st8_dir.len > 0) try provider_env.append(arena, .{ .key = "M8_MOB_ST8_DIR", .value = mob_st8_dir });
    const environ = try api.childEnvironment(arena, ctx, provider_env.items);
    try provider.addEnvironment(arena, p, environ);

    // Only what a blockless 🧰 named reaches the model.
    const offered = try agent.offer(arena, def);

    // Shields come from the ledger alone, and stack rather than replace: a
    // second one can only tighten. m8 defines none, so a name means whatever
    // the agent or something it includes says it does.
    const shields: shield.Set = .{
        .defs = def.shields,
        .runners = def.runners,
        .active = def.active,
    };

    // Lineage names what it continues, never a pointer to it: pointers move.
    const settled = try session.settleAll(arena, io, dirs, given);

    // Everything this run adds, in the order it happened.
    var turn: std.ArrayList(doc.Record) = .empty;
    var progress: Progress = .{ .keeper = opts.keep, .lead = settled };
    // Records normally get a blank line, so writing one has to know what came
    // before it. Some records belong together and are shown touching. A
    // terminal is shown every 📜, 🤖, 💭 and 📲 highlighted as markdown.
    var look: doc.Look = if (mode == .m8) try config.highlights(ctx.arena, ctx.io, ctx.env) else .{};
    look.width = highlight.renderWidth(highlight.terminalWidth(ctx.env));
    var shown: Shown = .{ .last = opts.previous, .written = opts.previous != null, .look = if (mode == .m8) look else null, .trace = opts.trace };
    var status: Status = .{ .err = if (level > 0 and opts.trace == null) ctx.err else null };
    if (opts.echo_given) {
        for (settled) |r| try show(arena, out, mode, &shown, r);
    } else if (opts.trace != null) {
        for (settled) |r| try shown.traceRecord(arena, r);
    }

    for ([_]posix.SIG{ .INT, .TERM }) |sig|
        posix.sigaction(sig, &.{ .handler = .{ .handler = onInterrupt }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART }, null);

    // A call and its answer are two records, so a ledger can arrive between
    // them. What it already asked for and never got is owed before anything
    // new is said, and nothing already answered is run a second time.
    //
    // A call that asked the person something is one of them: it said nothing
    // but its question, so it is run again with whatever they answered.
    talking: {
        const owed = try ledger.outstanding(arena, records.items);
        // Only a question leaves a call owed, and it writes down the call that
        // asked and those made alongside it ahead of the ❓. One with no ❓
        // after it was running when its run stopped. How far it got nobody
        // can say, so it is closed rather than run a second time, and what to
        // do about it is the model's.
        var unasked = records.items.len;
        while (unasked > 0 and records.items[unasked - 1].sigil != .question) unasked -= 1;
        for (owed, 0..) |asked, n| {
            const cut = for (records.items[unasked..]) |r| {
                if (r.sigil == .call and std.mem.eql(u8, ledger.callId(r.value), ledger.callId(asked.value))) break true;
            } else false;
            if (cut or interrupted.load(.monotonic)) {
                const closed = (try failure(arena, ledger.callId(asked.value), "{s}", .{if (cut) died else stopped}))[0];
                try show(arena, out, mode, &shown, closed);
                try records.append(arena, closed);
                try turn.append(arena, closed);
                try progress.keep(arena, turn.items);
                continue;
            }
            const c: codec.Call = .{
                .id = ledger.callId(asked.value),
                .name = ledger.callName(asked.value),
                // A call that does not read is handed on as written, for
                // `answer` to fail.
                .arguments = toolbox.parseArgs(arena, .md, asked.content orelse "") catch asked.content orelse "",
            };
            const said = try ledger.exclamations(arena, records.items, c.id);
            try status.call(arena, c);
            var how: Went = .settled;
            var live: LiveTool = .{ .arena = arena, .out = out, .mode = mode, .shown = &shown };
            const streaming = owed.len == 1;
            for (try answer(ctx, scratch, mob_dir, mob_st8_dir, shields, offered, def.tools, c, said, &how, if (streaming) &live else null), 0..) |record, at| {
                if (streaming and at < live.displayed)
                    try shown.traceRecord(arena, record)
                else
                    try show(arena, out, mode, &shown, record);
                try records.append(arena, record);
                try turn.append(arena, record);
            }
            // The person said no. Calls made together lean on each other, so
            // none of the rest is run: each is closed saying why, and it is
            // the person rather than the model who is waited on next.
            if (how == .refused) for (owed[n + 1 ..]) |later| {
                const closed = (try failure(arena, ledger.callId(later.value), "{s}", .{dropped}))[0];
                try show(arena, out, mode, &shown, closed);
                try records.append(arena, closed);
                try turn.append(arena, closed);
            };
            try out.flush();
            try progress.keep(arena, turn.items);
            if (how != .settled) break :talking;
        }

        // No cap. A model that keeps calling tools is doing what it was given
        // tools for, and where to stop is the trust model's business — `ask`
        // already gates every call for anyone who wants that.
        while (true) {
            if (interrupted.load(.monotonic)) return error.Interrupted;
            var reply: LiveReply = .{
                .arena = arena,
                .io = io,
                .dirs = dirs,
                .snips = if (opts.keep) |k| k.home else null,
                .said = .{ .arena = arena },
                .out = out,
                .mode = mode,
                .shown = &shown,
                .status = &status,
            };
            // The ledger as it stands, in the language itself. What a model
            // is sent of it is the provider's to make.
            const request = try codec.m8.codec.encode(arena, records.items, .{});
            const answered = provider.run(
                arena,
                io,
                stages,
                environ,
                request,
                reply.sink(),
                ctx.err,
            ) catch |run_error| {
                // Parsing can fail after the codec has closed a partial
                // record. Finish any record still open, then keep exactly
                // what arrived before propagating the provider failure.
                try reply.finish();
                try out.flush();
                try turn.appendSlice(arena, reply.kept.items);
                try progress.keep(arena, turn.items);
                return run_error;
            };
            try reply.finish();
            try out.flush();

            // A provider that said only thoughts, or said nothing at all, has
            // still answered: keep a visible value so the transcript and
            // callers do not mistake the invocation for one that never ran.
            // Tool calls are different — their answer is the tool's records,
            // so a tool-only response stays exactly that.
            var no_response = answered.calls.len == 0;
            for (reply.said.records.items) |r| if (r.sigil == .bot) {
                no_response = false;
                break;
            };
            try records.appendSlice(arena, reply.said.records.items);
            try turn.appendSlice(arena, reply.kept.items);
            if (no_response) {
                const record: doc.Record = .{ .sigil = .bot, .value = "(no response)" };
                try show(arena, out, mode, &shown, record);
                try records.append(arena, record);
                try turn.append(arena, record);
            }
            try progress.keep(arena, turn.items);
            if (answered.aside.len > 0) {
                if (opts.keep) |k| {
                    if (std.mem.endsWith(u8, k.home, "/+")) {
                        const chat = k.home[0 .. k.home.len - 2];
                        var lines = std.mem.splitScalar(u8, answered.aside, '\n');
                        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "::stats::")) {
                            session.appendStats(arena, io, dirs, chat, if (progress.kept > 0) progress.lead[0].value else null, line["::stats::".len..]) catch {};
                        };
                    }
                }
                if (level > 0 and opts.trace == null) {
                    try ctx.err.writeAll(answered.aside);
                    if (!std.mem.endsWith(u8, answered.aside, "\n")) try ctx.err.writeByte('\n');
                    try ctx.err.flush();
                }
            }
            if (answered.calls.len == 0) break;
            const calls = answered.calls;
            for (calls, 0..) |c, n| {
                const asked = try called(arena, c);
                // Show the call before running it: on a terminal that is the only
                // sign anything is happening while a tool takes its time. And
                // keep it: a call is the truth the moment it is made, and one
                // left with nothing under it by a run that died is closed as
                // interrupted by the next, never run again.
                try show(arena, out, mode, &shown, asked);
                try out.flush();
                try status.call(arena, c);
                try records.append(arena, asked);
                try turn.append(arena, asked);
                var asides: [2]doc.Record = undefined;
                var aside_count: usize = 0;
                if (c.aside_value.len > 0) {
                    asides[aside_count] = .{ .sigil = .thought, .value = c.aside_value, .content = c.aside_content };
                    aside_count += 1;
                }
                if (c.metadata.len > 0) {
                    asides[aside_count] = .{ .sigil = .thought, .value = session.call_metadata, .content = try codec.sealedCall(arena, c.metadata) };
                    aside_count += 1;
                }
                if (aside_count > 0) {
                    const aside_records = asides[0..aside_count];
                    const kept = try keptAsides(arena, io, dirs, opts.keep, out, mode, &shown, aside_records);
                    try records.appendSlice(arena, aside_records);
                    try turn.appendSlice(arena, kept);
                }

                // Made, and never started.
                if (interrupted.load(.monotonic)) {
                    const closed = (try failure(arena, c.id, "{s}", .{stopped}))[0];
                    try show(arena, out, mode, &shown, closed);
                    try records.append(arena, closed);
                    try turn.append(arena, closed);
                    try progress.keep(arena, turn.items);
                    continue;
                }
                try progress.keep(arena, turn.items);

                // The answer comes from the tool, not the model, and was already
                // checked against what a tool may say.
                var how: Went = .settled;
                var live: LiveTool = .{ .arena = arena, .out = out, .mode = mode, .shown = &shown };
                const streaming = calls.len == 1;
                const answers = try answer(ctx, scratch, mob_dir, mob_st8_dir, shields, offered, def.tools, c, &.{}, &how, if (streaming) &live else null);
                // A question stops the run, so the calls behind it are written
                // down first. They are owed, and whoever picks this up with the
                // person's answer runs them once the one that asked is through.
                if (how == .asked) for (calls[n + 1 ..]) |later| {
                    const waits = try called(arena, later);
                    try show(arena, out, mode, &shown, waits);
                    try records.append(arena, waits);
                    try turn.append(arena, waits);
                };
                for (answers, 0..) |record, at| {
                    if (streaming and at < live.displayed)
                        try shown.traceRecord(arena, record)
                    else
                        try show(arena, out, mode, &shown, record);
                    try records.append(arena, record);
                    try turn.append(arena, record);
                }
                try out.flush();
                try progress.keep(arena, turn.items);
                if (how == .asked) break :talking;
            }
        }
    }

    try out.flush();

    var whole: std.ArrayList(doc.Record) = .empty;
    try whole.appendSlice(arena, settled);
    try whole.appendSlice(arena, turn.items);
    return whole.items;
}

/// The 📲 a call is written down as.
fn called(arena: Allocator, c: codec.Call) !doc.Record {
    return .{
        .sigil = .call,
        .value = try ledger.callValue(arena, c.name, c.id),
        // Kept in the spelling every file is written in; the reader is handed
        // whichever one they are being written. Arguments that are not a JSON
        // object are kept as the model wrote them, and `answer` fails them.
        .content = toolbox.renderArgs(arena, .md, c.arguments) catch c.arguments,
    };
}

/// What a call is closed with when one made alongside it was refused.
const dropped = "Not run: the person refused another call made alongside this one.";

/// How a call went, for whoever decides what happens next.
const Went = enum {
    /// It answered, well or badly, and the model is told.
    settled,
    /// It asked the person something, and the run stops on the question.
    asked,
    /// It had asked, was answered, and gave up the same way without asking
    /// again. The person is who it is waiting on, not the model.
    refused,
};

/// What the person answered, as the variables a call reads it from.
///
/// Made from the ledger each time, so the ledger is the only place an answer
/// lives. The tool's own are numbered and nothing more, and a shield's have
/// its name after, each counted from one — so everything a call stands
/// inside is handed the same environment and finds only what was said to it.
fn exclaimed(arena: Allocator, said: []const ledger.Answer) ![]const api.EnvVar {
    var out: std.ArrayList(api.EnvVar) = .empty;
    for (said, 0..) |s, at| {
        if (!asks(s.who)) continue;
        var n: usize = 1;
        for (said[0..at]) |earlier| {
            if (std.mem.eql(u8, earlier.who, s.who)) n += 1;
        }
        try out.append(arena, .{
            .key = if (std.mem.eql(u8, s.who, api.asks_tool))
                try std.fmt.allocPrint(arena, "{s}{d}", .{ api.exclamation, n })
            else
                try std.fmt.allocPrint(arena, "{s}{d}_{s}", .{ api.exclamation, n, s.who[api.asks_shield.len..] }),
            .value = s.text,
        });
    }
    return out.items;
}

/// The environment without what somebody was answered further up. An agent
/// run by a tool counts its shields from one again, and would otherwise take
/// what was said to that tool's as said to its own.
fn unanswered(arena: Allocator, env: *const std.process.Environ.Map) !*const std.process.Environ.Map {
    var probe = env.iterator();
    while (probe.next()) |e| {
        if (!std.mem.startsWith(u8, e.key_ptr.*, api.exclamation)) continue;

        const own = try arena.create(std.process.Environ.Map);
        own.* = .init(arena);
        var it = env.iterator();
        while (it.next()) |entry| {
            if (!std.mem.startsWith(u8, entry.key_ptr.*, api.exclamation))
                try own.put(entry.key_ptr.*, entry.value_ptr.*);
        }
        return own;
    }
    return env;
}

/// Whether a name is one a question can come from: the tool, or a shield
/// under a name that is safe to be a variable's.
fn asks(who: []const u8) bool {
    if (std.mem.eql(u8, who, api.asks_tool)) return true;
    if (!std.mem.startsWith(u8, who, api.asks_shield) or who.len == api.asks_shield.len) return false;
    for (who) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

fn mergeEnv(arena: Allocator, vars: *std.ArrayList(api.EnvVar)) !void {
    var i: usize = 0;
    while (i < vars.items.len) : (i += 1) {
        var j = i + 1;
        while (j < vars.items.len) {
            if (std.mem.eql(u8, vars.items[i].key, vars.items[j].key)) {
                vars.items[i].value = try std.fmt.allocPrint(arena, "{s} {s}", .{
                    vars.items[i].value, vars.items[j].value,
                });
                _ = vars.orderedRemove(j);
            } else j += 1;
        }
    }
}

/// Run one call and hand back the records that answer it.
///
/// A tool writes what it says as it says it and then how it went, so an answer
/// is a 🧾 and a verdict rather than one record — and a tool that hands back
/// definitions as well is answering with those too. All of it is kept, which
/// is the ledger's rule and not this function's.
///
/// A failure is a 🚫 with the reason in it, never an error out of the run: the
/// model asked for something, and being told what went wrong is how it gets to
/// try something else.
fn answer(
    ctx: Ctx,
    scratch: []const u8,
    mob_dir: []const u8,
    mob_st8_dir: []const u8,
    shields: shield.Set,
    tools: []const toolbox.Tool,
    /// Every tool with a definition, offered or not, to say which is missing.
    defined: []const toolbox.Tool,
    c: codec.Call,
    /// What the person has answered this call's questions with so far.
    said: []const ledger.Answer,
    how: *Went,
    live: ?*LiveTool,
) ![]const doc.Record {
    const arena = ctx.arena;
    const io = ctx.io;

    const tool = for (tools) |t| {
        if (std.mem.eql(u8, t.name, c.name)) break t;
    } else {
        for (defined) |t| if (std.mem.eql(u8, t.name, c.name))
            return failure(arena, c.id, "tool '{s}' is defined but not offered.", .{c.name});
        return failure(arena, c.id, "no tool named '{s}'", .{c.name});
    };

    if (tool.command == .none)
        return failure(
            arena,
            c.id,
            "'{s}' arrived without a command, so there is nothing to run. A " ++
                "tool read back from an api is an interface only: a model " ++
                "call never carried how the tool runs.",
            .{c.name},
        );

    var args = std.json.parseFromSliceLeaky(std.json.Value, arena, c.arguments, .{}) catch
        return failure(arena, c.id, "arguments could not be read", .{});
    if (args != .object) return failure(arena, c.id, "arguments could not be read", .{});
    const argument_count = args.object.count();
    args = try toolbox.stripLocked(arena, tool, args);
    var raw_args = c.arguments;
    if (args.object.count() != argument_count)
        raw_args = try std.json.Stringify.valueAlloc(arena, args, .{});

    for (tool.properties) |prop| {
        if (toolbox.locked(tool, prop.name)) continue;
        if (!prop.required) continue;
        if (args.object.get(prop.name) == null)
            return failure(arena, c.id, "'{s}' is required", .{prop.name});
    }

    // Two ways to say how a tool runs, and neither carries what the call
    // said: an argv is the words it was written as, a block is the script it
    // was written as, and the values reach both in the environment.
    const argv = switch (tool.command) {
        .none => unreachable,
        .argv => |a| a,
        .block => |b| shield.through(arena, shields.runners, b) catch |e|
            return failure(arena, c.id, "{s}", .{@errorName(e)}),
    };
    if (argv.len == 0) return failure(arena, c.id, "the command is empty", .{});

    // Top-level activations were scoped to command definitions during agent
    // projection; the tool's shields already include those that precede it.
    // Tool-local activations follow them, so they can only add inner wrappers.
    const stood = shield.resolve(arena, shields.defs, tool.shields) catch |e|
        return failure(arena, c.id, "{s}", .{@errorName(e)});
    const wrapped = try shield.wrap(arena, stood.wrappers, argv, ctx.self);

    var env: std.ArrayList(api.EnvVar) = .empty;
    // The mob's scratch and identity. Scratch is made by m8, so a tool
    // neither creates one nor finds a trailing slash on it.
    if (scratch.len > 0) try env.append(arena, .{ .key = "TMPDIR", .value = scratch });
    if (mob_dir.len > 0) try env.append(arena, .{ .key = "M8_MOB_DIR", .value = mob_dir });
    if (mob_st8_dir.len > 0) try env.append(arena, .{ .key = "M8_MOB_ST8_DIR", .value = mob_st8_dir });
    // What the tool's own definition adds, which is neither the machine's nor
    // the call's and so is written down once rather than supplied every time.
    if (tool.env_vars.len > 0) {
        try env.appendSlice(arena, tool.env_vars);
    } else if (tool.env_var.len > 0) try env.append(arena, .{
        .key = tool.env_var,
        .value = try std.mem.join(arena, " ", tool.env_values),
    });
    // Enforce required top-level enums against converted strings before running the tool.
    const call_env = try toolbox.callEnv(arena, args, raw_args, c.id);
    for (tool.properties) |prop| {
        if (toolbox.locked(tool, prop.name) or !prop.required or std.mem.indexOfScalar(u8, prop.name, '.') != null or
            std.mem.endsWith(u8, prop.type, "[]") or std.mem.indexOfScalar(u8, prop.type, '|') == null) continue;

        // Restrict the value the command receives, not its original JSON type.
        const key = (try toolbox.envName(arena, prop.name)) orelse continue;
        const value: ?[]const u8 = for (call_env) |v| {
            if (std.mem.eql(u8, v.key, key)) break v.value;
        } else null;
        if (value) |v| {
            var choices = std.mem.splitScalar(u8, prop.type, '|');
            while (choices.next()) |choice| {
                if (std.mem.eql(u8, v, std.mem.trim(u8, choice, " \t"))) break;
            } else return failure(arena, c.id, "'{s}' must be one of {s}; got '{s}'", .{ prop.name, prop.type, v });
        } else return failure(arena, c.id, "'{s}' must be one of {s}; no scalar value supplied", .{ prop.name, prop.type });
    }
    try env.appendSlice(arena, call_env);
    try mergeEnv(arena, &env);

    try env.appendSlice(arena, try exclaimed(arena, said));

    var captured: std.Io.Writer.Allocating = .init(arena);
    if (live) |l| l.captured = &captured.writer;
    defer if (live) |l| l.finish() catch {};
    var err_sink: std.Io.Writer.Allocating = .init(arena);
    var tty_storage: api.TtyFiles = undefined;

    // Budget only our displayed quote lead and right-hand breathing room.
    // A nested `m8 call` separately reserves its literal receipt indentation.
    const tool_env = try api.childEnvironment(arena, ctx, env.items);
    const lead_columns: usize = if (ctx.mode == .m8) 2 else doc.lead(.md).len;
    const width = @import("m8/width.zig");
    try width.reserve(arena, tool_env, highlight.terminalWidth(ctx.env), lead_columns);
    try width.reserve(arena, tool_env, 0, @import("build_options").output_margin);

    const call = @import("command/call.zig");
    // A tool command answers in m8. It may use `m8 call` to turn an ordinary
    // program into that answer, or implement the protocol itself; the choice
    // belongs to its definition rather than to the harness running it.
    const status = call.executeWithDiagnostics(.{
        .arena = arena,
        .io = io,
        .mode = ctx.mode,
        .env = tool_env,
        .self = ctx.self,
        .verbosity = ctx.verbosity,
        .call_id = c.id,
        .args = &.{},
        .in = "",
        .out = if (live) |l| &l.writer else &captured.writer,
        .err = &err_sink.writer,
        .tty = api.openTty(io, &tty_storage),
    }, wrapped, .document, ctx.err) catch |e| {
        if (live) |l| {
            l.finish() catch {};
            l.displayed = 0;
        }
        return failure(arena, c.id, "{s}", .{@errorName(e)});
    };

    // A question, which is the whole of what the tool said. The call stays
    // unanswered: it is run again once the person has said something.
    const complaint = std.mem.trim(u8, err_sink.written(), " \t\r\n");
    if (status == api.ask_exit and captured.written().len == 0 and
        std.mem.startsWith(u8, complaint, api.ask_lead))
    asked: {
        // Who is asking comes first, so the answer is named for them.
        const after = complaint[api.ask_lead.len..];
        const end = std.mem.indexOfScalar(u8, after, ':') orelse break :asked;
        if (!asks(after[0..end])) break :asked;
        how.* = .asked;
        const one = try arena.alloc(doc.Record, 1);
        one[0] = .{
            .sigil = .question,
            .value = try std.fmt.allocPrint(arena, "{s},{s}", .{ after[0..end], c.id }),
            .content = std.mem.trim(u8, after[end + 1 ..], " \t\r\n"),
        };
        return one;
    }
    if (status == api.ask_exit and said.len > 0) how.* = .refused;
    if (live) |l| try l.finish();

    var diag: doc.Diagnostic = .{};
    const records = doc.parse(arena, captured.written(), &diag) catch {
        if (live) |l| l.displayed = 0;
        return malformedToolAnswer(arena, captured.written(), c.id, err_sink.written());
    };
    const interrupted_now = interrupted.load(.monotonic);
    return toolAnswer(arena, records, c.id, status, complaint, interrupted_now);
}

/// Keep every record the tool was allowed to say. A missing verdict is
/// supplied here; an explicit verdict is authoritative. Disallowed records
/// are omitted, but reported alongside the allowed records rather than
/// replacing them.
fn toolAnswer(
    arena: Allocator,
    records: []const doc.Record,
    id: []const u8,
    status: anytype,
    complaint: []const u8,
    was_interrupted: bool,
) ![]const doc.Record {
    var kept: std.ArrayList(doc.Record) = .empty;
    var disallowed: ?sigil.Sigil = null;
    for (records) |r| {
        if (policy.fromTool(r.sigil)) {
            try kept.append(arena, r);
        } else if (disallowed == null) {
            disallowed = r.sigil;
        }
    }

    if (disallowed) |which| {
        try kept.append(arena, (try failure(arena, id, "a tool may not hand back {s}", .{which.word()}))[0]);
    } else if (!hasVerdict(kept.items, id)) {
        const verdict = if (was_interrupted)
            (try failure(arena, id, "Interrupted while it was running.", .{}))[0]
        else if (status == 0)
            doc.Record{ .sigil = .ok, .value = id }
        else if (complaint.len > 0)
            (try failure(arena, id, "Failed with exit code {d}: {s}", .{ status, complaint }))[0]
        else
            (try failure(arena, id, "The tool exited {d}.", .{status}))[0];
        try kept.append(arena, verdict);
    }
    return kept.items;
}

/// The one record that says a call could not be run. A slice, because that is
/// what answering a call is now, and one that never got as far as the tool has
/// nothing to put above it.
fn failure(
    arena: Allocator,
    id: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) ![]const doc.Record {
    const one = try arena.alloc(doc.Record, 1);
    one[0] = .{
        .sigil = .failed,
        .value = id,
        .content = try std.fmt.allocPrint(arena, fmt, args),
    };
    return one;
}

/// What was last put on the display, so the next record knows whether a
/// blank line separates it. Only the display: the parser does not need a
/// blank line between headers, and what is saved keeps them all.
const Shown = struct {
    written: bool = false,
    last: ?sigil.Sigil = null,
    /// How markdown is highlighted, for a terminal.
    look: ?doc.Look = null,
    trace: ?*std.Io.Writer = null,
    trace_written: bool = false,
    trace_last: ?sigil.Sigil = null,

    fn traceBegin(self: *Shown, s: sigil.Sigil) !?*std.Io.Writer {
        const out = self.trace orelse return null;
        if (self.trace_written and !touches(self.trace_last, s)) try out.writeByte('\n');
        self.trace_written = true;
        self.trace_last = s;
        return out;
    }

    fn traceRecord(self: *Shown, arena: Allocator, r: doc.Record) !void {
        const out = try self.traceBegin(r.sigil) orelse return;
        try doc.write(out, .md, try ledger.rendered(arena, .md, r));
        try out.flush();
    }

    fn begin(self: *Shown, out: *std.Io.Writer, s: sigil.Sigil) !void {
        if (self.written and !touches(self.last, s)) try out.writeByte('\n');
        self.written = true;
        self.last = s;
    }

    /// A reply's 💭 run together and so do its 🤖, and a call runs into its
    /// answer: 📲 then 🧾 then 🟢 or 🚫 is one exchange. Every other
    /// transition keeps the usual blank line.
    fn touches(last: ?sigil.Sigil, s: sigil.Sigil) bool {
        const l = last orelse return false;
        return switch (s) {
            // User submissions and model replies open their own paragraphs;
            // consecutive chunks from one model stay together.
            .user => false,
            .bot => l == .bot,
            .thought => l == .thought,
            // An agent receipt is a continuation, never a new paragraph.
            .agent => true,
            .result, .scroll, .link, .ok, .failed => l == .call or l == .agent or l == .result or l == .scroll or l == .link,
            else => false,
        };
    }
};

/// Replace a group of kept-aside records by one snip reference when there is
/// a folder to keep them in. A group stays together in one snip file.
fn snippedRecords(
    arena: Allocator,
    io: std.Io,
    dirs: config.Dirs,
    folder: ?[]const u8,
    records: []const doc.Record,
) ![]const doc.Record {
    const home = folder orelse return records;
    for (records) |record| if (!session.isSnip(record)) return records;
    const name = try session.keepSnips(arena, io, dirs, home, records);
    const reference = try arena.alloc(doc.Record, 1);
    reference[0] = .{ .sigil = .agent, .value = name };
    return reference;
}

/// Preserve adjacent call asides for providers and traces, showing one snip
/// reference for the group when the conversation is being kept.
fn keptAsides(
    arena: Allocator,
    io: std.Io,
    dirs: config.Dirs,
    keeper: ?Keeper,
    out: *std.Io.Writer,
    mode: doc.Mode,
    shown: *Shown,
    asides: []const doc.Record,
) ![]const doc.Record {
    const kept = try snippedRecords(arena, io, dirs, if (keeper) |k| k.home else null, asides);
    if (kept.len == 1 and kept[0].sigil == .agent) {
        try shown.begin(out, .agent);
        try doc.writeLooking(out, mode, shown.look, kept[0]);
        for (asides) |aside| try shown.traceRecord(arena, aside);
    } else if (mode == .m8) {
        for (asides) |aside| try shown.traceRecord(arena, aside);
    } else {
        for (asides) |aside| try show(arena, out, mode, shown, aside);
    }
    return kept;
}

/// Write a record, with the blank line that separates it from the last one.
fn show(
    arena: Allocator,
    out: *std.Io.Writer,
    mode: doc.Mode,
    shown: *Shown,
    r: doc.Record,
) !void {
    if (mode == .m8 and session.isSnip(r)) {
        try shown.traceRecord(arena, r);
        return;
    }
    try shown.begin(out, r.sigil);
    try doc.writeLooking(out, mode, shown.look, try ledger.rendered(arena, mode, r));
    try shown.traceRecord(arena, r);
}

test "trace writes records as markdown independently of display mode" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var display: std.Io.Writer.Allocating = .init(arena);
    var trace: std.Io.Writer.Allocating = .init(arena);
    var shown: Shown = .{ .trace = &trace.writer };
    try show(arena, &display.writer, .m8, &shown, .{ .sigil = .bot, .value = "answer", .content = "first\nsecond" });
    try std.testing.expect(std.mem.startsWith(u8, display.written(), "▐ 🤖:answer\n"));
    try std.testing.expectEqualStrings("* :robot::answer\n  > first\n  > second\n", trace.written());
}

test "tool-call agent receipts stay snug against the result" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var display: std.Io.Writer.Allocating = .init(arena);
    var shown: Shown = .{};
    try show(arena, &display.writer, .md, &shown, .{ .sigil = .call, .value = "look,call_1" });
    try show(arena, &display.writer, .md, &shown, .{ .sigil = .agent, .value = "local/model" });
    try show(arena, &display.writer, .md, &shown, .{ .sigil = .result, .value = "call_1", .content = "found it" });
    try show(arena, &display.writer, .md, &shown, .{ .sigil = .call, .value = "look,call_2" });
    try show(arena, &display.writer, .md, &shown, .{ .sigil = .agent, .value = "local/model" });
    try show(arena, &display.writer, .md, &shown, .{ .sigil = .ok, .value = "call_2" });
    try show(arena, &display.writer, .md, &shown, .{ .sigil = .call, .value = "look,call_3" });
    try show(arena, &display.writer, .md, &shown, .{ .sigil = .agent, .value = "local/model" });
    try show(arena, &display.writer, .md, &shown, .{ .sigil = .failed, .value = "call_3", .content = "nope" });

    try std.testing.expectEqualStrings(
        "* :calling::look,call_1\n* :brain::local/model\n* :receipt::call_1\n  >     found it\n\n* :calling::look,call_2\n* :brain::local/model\n* :green_circle::call_2\n\n* :calling::look,call_3\n* :brain::local/model\n* :no_entry_sign::call_3\n  >     nope\n",
        display.written(),
    );
}

/// What a run says it is doing, for whoever is watching it work rather than
/// reading what it says: one line on stderr as a thought opens, and one as a
/// tool is called. Each stays the last thing said until the next.
///
/// A thought is its opening and no more, said once: when a line's worth of
/// it has arrived, or when it ends short of that. So nothing of a thought is
/// kept past what fits on a line.
const Status = struct {
    err: ?*std.Io.Writer = null,
    line: [max]u8 = undefined,
    len: usize = 0,
    /// A thought is arriving and its line has room left.
    open: bool = false,

    const max = 120;

    fn thinking(self: *Status, yes: bool, value: []const u8) void {
        self.len = 0;
        self.open = yes and self.err != null;
        if (self.open) self.add(value);
        if (self.open) self.add(" ");
    }

    fn thought(self: *Status, bytes: []const u8) !void {
        if (!self.open) return;
        self.add(bytes);
        // Full, so it is said now and cut, with the rest still to come.
        if (!self.open) try self.say("\u{1F4AD} ", true);
    }

    /// The thought is over. One that never filled the line is said whole.
    fn thoughtOver(self: *Status) !void {
        if (!self.open) return;
        self.open = false;
        if (std.mem.trim(u8, self.line[0..self.len], " ").len > 0) try self.say("\u{1F4AD} ", false);
    }

    /// Text as one line: whatever space it has is one space, and none leads.
    fn add(self: *Status, bytes: []const u8) void {
        for (bytes) |b| {
            const space = b == ' ' or b == '\n' or b == '\r' or b == '\t';
            if (space and (self.len == 0 or self.line[self.len - 1] == ' ')) continue;
            if (self.len == max) {
                self.open = false;
                return;
            }
            self.line[self.len] = if (space) ' ' else b;
            self.len += 1;
        }
    }

    fn call(self: *Status, arena: Allocator, c: codec.Call) !void {
        if (self.err == null) return;
        self.open = false;
        var w: std.Io.Writer = .fixed(&self.line);
        // Past the end of the line is cut, which a full writer says by failing.
        const cut = if (named(arena, &w, c)) false else |_| true;
        self.len = w.end;
        try self.say("\u{1F4F2}", cut);
    }

    /// `edit(path=a.md,old=…`: the name, and each argument as it was given.
    fn named(arena: Allocator, w: *std.Io.Writer, c: codec.Call) !void {
        try w.print("{s}(", .{c.name});
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, c.arguments, .{}) catch null;
        if (parsed != null and parsed.? == .object) {
            var it = parsed.?.object.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) try w.writeByte(',');
                first = false;
                try w.print("{s}=", .{e.key_ptr.*});
                switch (e.value_ptr.*) {
                    .string => |s| for (s) |b| try w.writeByte(if (b == '\n' or b == '\r' or b == '\t') ' ' else b),
                    else => |v| try std.json.Stringify.value(v, .{}, w),
                }
            }
        } else try w.writeAll(c.arguments);
        try w.writeByte(')');
    }

    fn say(self: *Status, lead: []const u8, cut: bool) !void {
        const err = self.err orelse return;
        // A character that has only half arrived is not said yet.
        var end = self.len;
        while (end > 0 and self.line[end - 1] & 0xc0 == 0x80) end -= 1;
        if (end > 0 and self.line[end - 1] >= 0xc0) {
            const want = std.unicode.utf8ByteSequenceLength(self.line[end - 1]) catch 1;
            end = if (end - 1 + want <= self.len) end - 1 + want else end - 1;
        } else end = self.len;
        try err.print("{s}{s}{s}\n", .{ lead, std.mem.trimEnd(u8, self.line[0..end], " "), if (cut) "\u{2026}" else "" });
        try err.flush();
    }
};

/// Bridges the provider's byte stream into the document, flushing each
/// fragment so the text appears as it is generated rather than at the end.
const LiveReply = struct {
    arena: Allocator,
    io: std.Io,
    dirs: config.Dirs = .{},
    /// Where a kept-aside thought is kept as it arrives, or null to hand it on whole.
    snips: ?[]const u8 = null,
    out: *std.Io.Writer,
    mode: doc.Mode,
    shown: *Shown,
    status: *Status,
    /// Opened on the first byte. A model that only calls a tool says nothing,
    /// and an empty 🤖 above the call would be a record of nothing.
    body: ?doc.ContentWriter = null,
    trace_body: ?doc.ContentWriter = null,
    pending: ?sigil.Sigil = null,
    /// What the model said, for the ledger still running.
    said: codec.Gather,
    /// The same, as the turn keeps it: a snip is named rather than held.
    kept: std.ArrayList(doc.Record) = .empty,

    fn sink(self: *LiveReply) codec.Sink {
        return .{ .ctx = self, .open = openFn, .write = writeFn, .close = closeFn };
    }

    /// Remembered rather than written. A record with nothing in it is a record
    /// of nothing, and a codec is entitled to open one and find the model had
    /// no more to say — so the header waits for a byte, or a value, to justify
    /// it.
    ///
    /// The reply side is closed by construction — a model's text becomes 🤖
    /// content, which is quoted verbatim and so can never introduce a record.
    /// This is the one seam where model output does become records, and
    /// checking here keeps that a rule rather than a happy accident of the
    /// current data path.
    fn openFn(ctx: *anyopaque, s: sigil.Sigil, value: []const u8) anyerror!void {
        const self: *LiveReply = @ptrCast(@alignCast(ctx));
        if (!policy.fromModel(s)) return error.ModelSaidTooMuch;
        self.pending = s;
        self.said.open(s, value);
        // A thought kept aside follows the summary of it, and would take the
        // summary's place: the line is for the one a person would read.
        self.status.thinking(s == .thought and !session.isSnipValue(value), value);
    }

    fn snipped(self: *const LiveReply) bool {
        return self.pending == .thought and
            self.said.text.items.len > 0 and
            session.isSnipValue(self.said.value);
    }

    fn writeFn(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *LiveReply = @ptrCast(@alignCast(ctx));
        if (bytes.len == 0) return;
        try self.said.write(bytes);
        try self.status.thought(bytes);
        const s = self.pending orelse .bot;
        if (self.trace_body == null) {
            if (try self.shown.traceBegin(s)) |trace|
                self.trace_body = try doc.ContentWriter.begin(trace, .md, s, self.said.value);
        }
        // Kept aside is kept out of sight on the display, but trace retains
        // the complete streamed turn.
        if (self.snipped() and (self.snips != null or self.mode == .m8)) {
            if (self.trace_body) |*body| {
                try body.write(bytes);
                try body.w.flush();
            }
            return;
        }
        if (self.body == null) {
            try self.shown.begin(self.out, s);
            self.body = try doc.ContentWriter.beginLooking(
                self.out,
                self.mode,
                self.shown.look,
                s,
                self.said.value,
            );
        }
        try self.body.?.write(bytes);
        try self.out.flush();
        if (self.trace_body) |*body| {
            try body.write(bytes);
            try body.w.flush();
        }
    }

    fn closeFn(ctx: *anyopaque) anyerror!void {
        const self: *LiveReply = @ptrCast(@alignCast(ctx));
        try self.status.thoughtOver();
        if (try self.said.close()) |r| {
            const kept = try snippedRecords(
                self.arena,
                self.io,
                self.dirs,
                self.snips,
                &.{r},
            );
            const k = kept[0];
            try self.kept.append(self.arena, k);
            if (self.body) |*b| {
                try b.finish();
            } else if (k.value.len > 0) {
                // Said on the header alone — how a reply stopped short, or
                // where a snip went.
                try self.shown.begin(self.out, k.sigil);
                try doc.write(self.out, self.mode, .{ .sigil = k.sigil, .value = k.value });
                try self.out.flush();
            }
            const trace_sigil = self.pending orelse k.sigil;
            if (self.trace_body) |*body| {
                try body.finish();
                try body.w.flush();
                self.shown.trace_last = trace_sigil;
            } else try self.shown.traceRecord(self.arena, k);
        }
        self.body = null;
        self.trace_body = null;
        self.pending = null;
    }

    /// A codec that stopped without closing its record still said it.
    fn finish(self: *LiveReply) !void {
        if (self.pending != null) try closeFn(self);
    }
};

/// Incremental display for one tool response. The caller feeds bytes while
/// retaining them separately; only policy-approved records reach the display.
/// Trace is intentionally left to the completed records.
const LiveTool = struct {
    arena: Allocator,
    diag: doc.Diagnostic = .{},
    parser: ?doc.Parser = null,
    out: *std.Io.Writer,
    mode: doc.Mode,
    shown: *Shown,
    body: ?doc.ContentWriter = null,
    allowed: bool = false,
    displayed: usize = 0,
    lines: usize = 0,
    feed_error: bool = false,
    captured: ?*std.Io.Writer = null,
    writer: std.Io.Writer = .{ .vtable = &writer_vtable, .buffer = &.{} },

    const writer_vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *LiveTool = @fieldParentPtr("writer", w);
        var total: usize = 0;
        for (data, 0..) |bytes, at| {
            const repeats = if (at == data.len - 1) splat else 1;
            for (0..repeats) |_| {
                if (self.captured) |capture| try capture.writeAll(bytes);
                if (!self.feed_error) self.feed(bytes) catch {
                    self.feed_error = true;
                };
                total += bytes.len;
            }
        }
        return total;
    }

    fn feed(self: *LiveTool, bytes: []const u8) !void {
        if (self.parser == null) self.parser = .{ .arena = self.arena, .diag = &self.diag };
        try self.parser.?.feed(bytes, self);
        try self.out.flush();
    }

    fn finish(self: *LiveTool) !void {
        if (!self.feed_error) {
            if (self.parser) |*parser| parser.finish(self) catch {
                self.feed_error = true;
            };
        }
        try self.end();
        try self.out.flush();
    }

    pub fn begin(self: *LiveTool, s: sigil.Sigil, value: []const u8) !void {
        self.allowed = policy.fromTool(s);
        self.lines = 0;
        if (!self.allowed) return;
        try self.shown.begin(self.out, s);
        if (s.takesContent()) {
            self.body = try doc.ContentWriter.beginLooking(self.out, self.mode, self.shown.look, s, value);
        } else {
            try doc.writeLooking(self.out, self.mode, self.shown.look, .{ .sigil = s, .value = value });
            try self.out.flush();
        }
        self.displayed += 1;
    }

    pub fn line(self: *LiveTool) !void {
        if (!self.allowed) return;
        if (self.lines > 0) if (self.body) |*body| try body.write("\n");
        self.lines += 1;
    }

    pub fn text(self: *LiveTool, bytes: []const u8) !void {
        if (self.allowed) if (self.body) |*body| try body.write(bytes);
    }

    pub fn end(self: *LiveTool) !void {
        if (self.allowed) if (self.body) |*body| {
            try body.finish();
            self.body = null;
        };
        self.allowed = false;
    }
};

/// A verdict for another call is a valid record, but does not settle this one.
fn hasVerdict(records: []const doc.Record, id: []const u8) bool {
    for (records) |r| switch (r.sigil) {
        .ok, .failed => if (std.mem.eql(u8, r.value, id)) return true,
        else => {},
    };
    return false;
}

test "a run is kept a piece at a time, each naming the one before" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    const Kept = struct {
        arena: Allocator,
        pieces: std.ArrayList([]const doc.Record) = .empty,

        fn keep(ctx: *anyopaque, piece: []const doc.Record) anyerror![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.pieces.append(self.arena, piece);
            return std.fmt.allocPrint(self.arena, "+/t{d}", .{self.pieces.items.len});
        }
    };
    var kept: Kept = .{ .arena = arena };

    const given = [_]doc.Record{
        .{ .sigil = .agent, .value = "mathy" },
        .{ .sigil = .user, .content = "hi" },
    };
    var progress: Progress = .{ .keeper = .{ .ctx = &kept, .home = "", .keep = Kept.keep }, .lead = &given };
    var turn: std.ArrayList(doc.Record) = .empty;

    // Nothing added is nothing to keep.
    try progress.keep(arena, turn.items);
    try std.testing.expectEqual(@as(usize, 0), kept.pieces.items.len);

    try turn.append(arena, .{ .sigil = .bot, .content = "looking" });
    try progress.keep(arena, turn.items);
    try turn.append(arena, .{ .sigil = .call, .value = "read,c1" });
    try turn.append(arena, .{ .sigil = .ok, .value = "c1" });
    try progress.keep(arena, turn.items);
    try progress.keep(arena, turn.items);

    // The first piece opens with the ledger as it arrived, and the second
    // with the turn the first became and only what was added since.
    const pieces = kept.pieces.items;
    try std.testing.expectEqual(@as(usize, 2), pieces.len);
    try std.testing.expectEqual(@as(usize, 3), pieces[0].len);
    try std.testing.expectEqualStrings("mathy", pieces[0][0].value);
    try std.testing.expectEqual(sigil.Sigil.bot, pieces[0][2].sigil);
    try std.testing.expectEqual(@as(usize, 3), pieces[1].len);
    try std.testing.expectEqualStrings("+/t1", pieces[1][0].value);
    try std.testing.expectEqual(sigil.Sigil.call, pieces[1][1].sigil);
    try std.testing.expectEqual(sigil.Sigil.ok, pieces[1][2].sigil);
}

test "tool receipts survive a missing verdict" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const receipt = [_]doc.Record{
        .{ .sigil = .result, .value = "c1", .content = "receipt" },
        .{ .sigil = .scroll, .value = "c1", .content = "more" },
    };

    const success = try toolAnswer(arena, &receipt, "c1", 0, "", false);
    try std.testing.expectEqual(@as(usize, 3), success.len);
    try std.testing.expectEqual(sigil.Sigil.result, success[0].sigil);
    try std.testing.expectEqual(sigil.Sigil.scroll, success[1].sigil);
    try std.testing.expectEqual(sigil.Sigil.ok, success[2].sigil);

    const failed = try toolAnswer(arena, &receipt, "c1", 7, "bad", false);
    try std.testing.expectEqual(@as(usize, 3), failed.len);
    try std.testing.expectEqual(sigil.Sigil.failed, failed[2].sigil);
    const stopped_result = try toolAnswer(arena, &receipt, "c1", 0, "", true);
    try std.testing.expectEqual(@as(usize, 3), stopped_result.len);
    try std.testing.expectEqual(sigil.Sigil.failed, stopped_result[2].sigil);
}

test "tool explicit verdict stands and disallowed record is omitted without losing receipts" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const explicit = [_]doc.Record{
        .{ .sigil = .result, .value = "c1", .content = "receipt" },
        .{ .sigil = .failed, .value = "c1", .content = "explicit" },
    };
    const kept = try toolAnswer(arena, &explicit, "c1", 0, "", false);
    try std.testing.expectEqual(@as(usize, 2), kept.len);
    try std.testing.expectEqualStrings("explicit", kept[1].content.?);

    const forbidden = [_]doc.Record{
        .{ .sigil = .result, .value = "c1", .content = "receipt" },
        .{ .sigil = .bot, .content = "not allowed" },
    };
    const filtered = try toolAnswer(arena, &forbidden, "c1", 0, "", false);
    try std.testing.expectEqual(@as(usize, 2), filtered.len);
    try std.testing.expectEqual(sigil.Sigil.result, filtered[0].sigil);
    try std.testing.expectEqual(sigil.Sigil.failed, filtered[1].sigil);
}
test "live tool parses split headers and gates disallowed records" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var shown: Shown = .{};
    var captured: std.Io.Writer.Allocating = .init(arena);
    var live: LiveTool = .{
        .arena = arena,
        .out = &out.writer,
        .mode = .md,
        .shown = &shown,
        .captured = &captured.writer,
    };
    const wire = "* :receipt::one\n  >     visib✨e\n  >\n  >     second\n\n* :green_circle::c1\n";
    for (wire) |byte| try live.writer.writeByte(byte);
    try live.finish();
    try std.testing.expectEqualStrings(wire, captured.written());
    try std.testing.expectEqual(@as(usize, 2), live.displayed);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "visib✨e\n  >\n  >     second") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "* :green_circle::c1\n"));
}
test "answer tees a live single-call response and final trace once" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var env: std.process.Environ.Map = .init(arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    var trace: std.Io.Writer.Allocating = .init(arena);
    const ctx: Ctx = .{
        .arena = arena,
        .io = threaded.io(),
        .mode = .md,
        .env = &env,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &out.writer,
        .tty = null,
    };
    const tools = [_]toolbox.Tool{.{
        .name = "test",
        .command = .{ .argv = &.{ "/bin/sh", "-c", "printf '%s\\n' '* :receipt::c1' '  >     hello'" } },
    }};
    var shown: Shown = .{ .trace = &trace.writer };
    var live: LiveTool = .{ .arena = arena, .out = &out.writer, .mode = .md, .shown = &shown };
    var how: Went = .settled;
    const records = try answer(ctx, "", "", "", .{}, &tools, &tools, .{
        .name = "test",
        .id = "c1",
        .arguments = "{}",
    }, &.{}, &how, &live);
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqual(@as(usize, 1), live.displayed);
    for (records, 0..) |record, at| {
        if (at < live.displayed) try shown.traceRecord(arena, record) else try show(arena, &out.writer, .md, &shown, record);
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "* :receipt::c1"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace.written(), "* :receipt::c1"));
    try std.testing.expect(std.mem.indexOf(u8, trace.written(), "* :green_circle::c1") != null);
}

test "answer reserves tool COLUMNS budget for live and captured responses" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("COLUMNS", "80");
    var out: std.Io.Writer.Allocating = .init(arena);
    const ctx: Ctx = .{
        .arena = arena,
        .io = threaded.io(),
        .mode = .m8,
        .self = @import("test_options").launcher,
        .env = &env,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &out.writer,
        .tty = null,
    };

    const margin = @import("build_options").output_margin;
    const cases = [_]struct { custom: ?[]const u8, width: usize }{
        .{ .custom = null, .width = 80 },
        // A tool's own COLUMNS wins over the machine width before our lead
        // and margin are reserved.
        .{ .custom = "60", .width = 60 },
        .{ .custom = "1", .width = 1 },
    };
    for (cases) |case| for ([_]bool{ false, true }) |nested| for ([_]bool{ false, true }) |streaming| {
        var tool_env_vars: [1]api.EnvVar = undefined;
        const vars: []const api.EnvVar = if (case.custom) |custom| blk: {
            tool_env_vars[0] = .{ .key = "COLUMNS", .value = custom };
            break :blk &tool_env_vars;
        } else &.{};
        const base_width = @max(20, case.width -| 2 -| margin);
        const want = if (nested) @max(20, base_width -| 4) else base_width;
        const command: []const []const u8 = if (nested)
            &.{ "m8", "call", "/bin/sh", "-c", "printf '%s\\n' \"$COLUMNS\"" }
        else
            &.{ "/bin/sh", "-c", "printf '* :receipt::c1\\n  >     %s\\n' \"$COLUMNS\"" };
        const tools = [_]toolbox.Tool{.{
            .name = "width",
            .env_vars = vars,
            .command = .{ .argv = command },
        }};
        var shown: Shown = .{};
        var live: LiveTool = .{ .arena = arena, .out = &out.writer, .mode = .m8, .shown = &shown };
        var how: Went = .settled;
        const records = try answer(ctx, "", "", "", .{}, &tools, &tools, .{
            .name = "width",
            .id = "c1",
            .arguments = "{}",
        }, &.{}, &how, if (streaming) &live else null);
        try std.testing.expectEqual(@as(usize, 2), records.len);
        try std.testing.expectEqualStrings("c1", records[0].value);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{d}", .{want}), records[0].content.?);
        try std.testing.expectEqual(sigil.Sigil.ok, records[1].sigil);
    };
}

test "only a verdict naming the call settles it" {
    const said = [_]doc.Record{
        .{ .sigil = .result, .value = "c1", .content = "hi" },
        .{ .sigil = .ok, .value = "c1" },
    };
    try std.testing.expect(hasVerdict(&said, "c1"));
    try std.testing.expect(!hasVerdict(&said, "c2"));
    // A 🧾 alone is a tool that spoke and never said how it went.
    try std.testing.expect(!hasVerdict(said[0..1], "c1"));
    try std.testing.expect(hasVerdict(&.{.{ .sigil = .failed, .value = "c1", .content = "no" }}, "c1"));
}

test "live reply separates changes of sigil" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    var shown: Shown = .{};
    var status: Status = .{};
    var reply: LiveReply = .{
        .arena = arena,
        .io = undefined,
        .said = .{ .arena = arena },
        .out = &out.writer,
        .mode = .md,
        .shown = &shown,
        .status = &status,
    };
    const sink = reply.sink();

    try sink.record(.thought, "", "one");
    try sink.record(.thought, "", "two");
    try sink.record(.bot, "", "answer");
    try sink.record(.bot, "", "again");
    try sink.record(.thought, "", "three");

    try std.testing.expectEqualStrings(
        "* :thought_balloon::\n  > one\n* :thought_balloon::\n  > two\n\n" ++
            "* :robot::\n  > answer\n* :robot::\n  > again\n\n" ++
            "* :thought_balloon::\n  > three\n",
        out.written(),
    );
}

test "a run says what it is doing, a line at a time" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    var shown: Shown = .{};
    var status: Status = .{ .err = &err.writer };
    var reply: LiveReply = .{
        .arena = arena,
        .io = undefined,
        .said = .{ .arena = arena },
        .out = &out.writer,
        .mode = .md,
        .shown = &shown,
        .status = &status,
    };
    const sink = reply.sink();

    // A short thought is said once it is over, on one line.
    try sink.begin(.thought, "");
    try sink.text("\n  Looking at\nthe caf\xc3");
    try std.testing.expectEqualStrings("", err.written());
    try sink.text("\xa9 menu");
    try sink.end();
    try std.testing.expectEqualStrings("\u{1F4AD} Looking at the caf\u{e9} menu\n", err.written());

    // A long one is said as soon as the line is full, cut, and left alone.
    err.clearRetainingCapacity();
    try sink.begin(.thought, "plan");
    const plan = try arena.alloc(u8, 200);
    @memset(plan, 'x');
    try sink.text(plan);
    const full_body = try arena.alloc(u8, Status.max - 5);
    @memset(full_body, 'x');
    const full = try std.fmt.allocPrint(arena, "\u{1F4AD} plan {s}\u{2026}\n", .{full_body});
    try std.testing.expectEqualStrings(full, err.written());
    try sink.text("more");
    try sink.end();
    try std.testing.expectEqualStrings(full, err.written());

    // What is kept aside and what is answered are not what it is doing.
    err.clearRetainingCapacity();
    try sink.record(.thought, session.extended_thought, "the whole of it");
    try sink.record(.bot, "", "answer");
    try std.testing.expectEqualStrings("", err.written());

    // A call is its name and what it was given, cut where the line ends.
    try status.call(arena, .{ .id = "c1", .name = "edit", .arguments = "{\"path\":\"a.md\",\"n\":2,\"old\":\"one\\ntwo\"}" });
    try std.testing.expectEqualStrings("\u{1F4F2}edit(path=a.md,n=2,old=one two)\n", err.written());
    err.clearRetainingCapacity();
    const call_text = try arena.alloc(u8, 300);
    @memset(call_text, 'y');
    const call_args = try std.fmt.allocPrint(arena, "{{\"text\":\"{s}\"}}", .{call_text});
    try status.call(arena, .{ .id = "c2", .name = "write", .arguments = call_args });
    const clipped = try arena.alloc(u8, Status.max - 11);
    @memset(clipped, 'y');
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "\u{1F4F2}write(text={s}\u{2026}\n", .{clipped}), err.written());

    // Unasked, it says nothing.
    var quiet: Status = .{};
    try quiet.call(arena, .{ .id = "c3", .name = "edit", .arguments = "{}" });
    quiet.thinking(true, "");
    try quiet.thought("hm");
    try quiet.thoughtOver();
}

test "a call runs into its answer" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    var shown: Shown = .{};
    for ([_]doc.Record{
        .{ .sigil = .bot, .content = "looking" },
        .{ .sigil = .call, .value = "read,c1", .content = "* path x" },
        .{ .sigil = .result, .value = "c1", .content = "one" },
        .{ .sigil = .result, .value = "c1", .content = "two" },
        .{ .sigil = .ok, .value = "c1" },
        .{ .sigil = .call, .value = "read,c2", .content = "* path y" },
        .{ .sigil = .failed, .value = "c2", .content = "no" },
        .{ .sigil = .bot, .content = "done" },
    }) |r| try show(arena, &out.writer, .md, &shown, r);

    try std.testing.expectEqualStrings(
        "* :robot::\n  > looking\n\n" ++
            "* :calling::read,c1\n  > * path x\n" ++
            "* :receipt::c1\n  >     one\n* :receipt::c1\n  >     two\n* :green_circle::c1\n\n" ++
            "* :calling::read,c2\n  > * path y\n* :no_entry_sign::c2\n  >     no\n\n" ++
            "* :robot::\n  > done\n",
        out.written(),
    );
}

test "what the person answered is named for a call, and for what it stands inside" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    const env = try exclaimed(arena, &.{
        .{ .who = "shield_ask", .text = "yes" },
        .{ .who = "tool", .text = "John" },
        .{ .who = "tool", .text = "Leeds" },
        // Nobody a question can come from, so nothing to call it.
        .{ .who = "shield_a=b", .text = "no" },
        .{ .who = "shield-ask-1", .text = "no" },
        .{ .who = "", .text = "no" },
    });
    // Each is counted from one, whoever else was answered in between.
    try std.testing.expectEqual(@as(usize, 3), env.len);
    try std.testing.expectEqualStrings("M8_EXCLAMATION_1_ask", env[0].key);
    try std.testing.expectEqualStrings("yes", env[0].value);
    try std.testing.expectEqualStrings("M8_EXCLAMATION_1", env[1].key);
    try std.testing.expectEqualStrings("John", env[1].value);
    try std.testing.expectEqualStrings("M8_EXCLAMATION_2", env[2].key);
    try std.testing.expectEqualStrings("Leeds", env[2].value);
    try std.testing.expect(!asks("shield_"));
    try std.testing.expect(!asks("ask"));
}

test "a run starts with nothing answered, whatever it was handed" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    var env: std.process.Environ.Map = .init(arena);
    try env.put("M8_EXCLAMATION_1", "John");
    try env.put("M8_EXCLAMATION_1_ask", "yes");
    try env.put("PATH", "/bin");
    const own = try unanswered(arena, &env);
    try std.testing.expectEqual(@as(usize, 1), own.count());
    try std.testing.expectEqualStrings("/bin", own.get("PATH").?);
}

test "required top-level enums constrain converted call values before running" {
    const testing = std.testing;
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var env: std.process.Environ.Map = .init(arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    const ctx: Ctx = .{
        .arena = arena,
        .io = threaded.io(),
        .mode = .md,
        .env = &env,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &out.writer,
        .tty = null,
    };
    const cases = [_]struct {
        args: []const u8,
        type: []const u8 = "alpha | true | 42",
        required: bool = true,
        name: []const u8 = "choice",
        expected: []const u8,
    }{
        .{ .args = "{\"choice\":\"alpha\"}", .expected = "ran:alpha" },
        .{ .args = "{\"choice\":true}", .expected = "ran:true" },
        .{ .args = "{\"choice\":\"true\"}", .expected = "ran:true" },
        .{ .args = "{\"choice\":42}", .expected = "ran:42" },
        .{ .args = "{\"choice\":\"42\"}", .expected = "ran:42" },
        .{ .args = "{\"choice\":\"beta\"}", .expected = "'choice' must be one of alpha | true | 42; got 'beta'" },
        .{ .args = "{\"choice\":false}", .expected = "'choice' must be one of alpha | true | 42; got 'false'" },
        .{ .args = "{\"choice\":null}", .expected = "'choice' must be one of alpha | true | 42; no scalar value supplied" },
        .{ .args = "{\"choice\":{}}", .expected = "'choice' must be one of alpha | true | 42; no scalar value supplied" },
        .{ .args = "{\"choice\":[\"alpha\"]}", .expected = "'choice' must be one of alpha | true | 42; no scalar value supplied" },
        .{ .args = "{}", .expected = "'choice' is required" },
        .{ .args = "{\"choice\":\"beta\"}", .required = false, .expected = "ran:beta" },
        .{ .args = "{\"choice\":[\"beta\"]}", .type = "alpha|true|42[]", .expected = "ran:" },
        .{ .args = "{\"choice\":42}", .type = "string", .expected = "ran:42" },
        .{ .args = "{\"parent.choice\":\"beta\"}", .name = "parent.choice", .expected = "ran:" },
    };
    for (cases) |case| {
        const tools = [_]toolbox.Tool{.{
            .name = "test",
            .command = .{ .argv = &.{ "/bin/sh", "-c", "printf '* :no_entry_sign::c1\\n  >     ran:%s\\n' \"$__choice__\"" } },
            .properties = &.{.{ .name = case.name, .type = case.type, .required = case.required }},
        }};
        var how: Went = .settled;
        const records = try answer(ctx, "", "", "", .{}, &tools, &tools, .{
            .name = "test",
            .id = "c1",
            .arguments = case.args,
        }, &.{}, &how, null);
        try testing.expectEqual(@as(usize, 1), records.len);
        try testing.expectEqual(sigil.Sigil.failed, records[0].sigil);
        try testing.expectEqualStrings(case.expected, records[0].content.?);
    }
}

test "called renders JSON arguments without a tool schema" {
    const testing = std.testing;
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const args = "{\"text\":\"42\",\"count\":42,\"empty\":\"\",\"nothing\":null,\"extra\":true}";
    const record = try called(arena, .{ .id = "c1", .name = "measure", .arguments = args });
    try testing.expectEqualStrings(args, try toolbox.parseArgs(arena, .md, record.content.?));
}

test "a call that does not read is kept as written and failed" {
    const testing = std.testing;
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var env: std.process.Environ.Map = .init(arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    const ctx: Ctx = .{
        .arena = arena,
        .io = threaded.io(),
        .mode = .md,
        .env = &env,
        .args = &.{},
        .in = "",
        .out = &out.writer,
        .err = &out.writer,
        .tty = null,
    };
    const tools = [_]toolbox.Tool{.{ .name = "edit", .command = .{ .argv = &.{"true"} } }};
    // Cut off mid-JSON, a JSON array, and bullets whose span is not JSON.
    for ([_][]const u8{ "{\"path\":\"HAIKU", "[1]", "* path `HAIKU.md`" }) |args| {
        const c: codec.Call = .{ .id = "c1", .name = "edit", .arguments = args };
        try testing.expectEqualStrings(args, (try called(arena, c)).content.?);
        var how: Went = .settled;
        const records = try answer(ctx, "", "", "", .{}, &tools, &tools, c, &.{}, &how, null);
        try testing.expectEqual(sigil.Sigil.failed, records[0].sigil);
        try testing.expectEqualStrings("arguments could not be read", records[0].content.?);
    }
}

test "live tool separators match show in both document modes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const records = [_]doc.Record{
        .{ .sigil = .result, .value = "c1", .content = "receipt" },
        .{ .sigil = .ok, .value = "c1" },
        .{ .sigil = .result, .value = "c1", .content = "" },
        .{ .sigil = .scroll, .value = "c1", .content = "scroll\ntext" },
    };
    inline for (.{ doc.Mode.md, doc.Mode.m8 }) |wire_mode| {
        var wire: std.Io.Writer.Allocating = .init(arena);
        try doc.writeAll(&wire.writer, wire_mode, &records);
        inline for (.{ doc.Mode.md, doc.Mode.m8 }) |display_mode| {
            var expected: std.Io.Writer.Allocating = .init(arena);
            var shown_expected: Shown = .{};
            for (records) |record| try show(arena, &expected.writer, display_mode, &shown_expected, record);

            var actual: std.Io.Writer.Allocating = .init(arena);
            var shown_actual: Shown = .{};
            var live: LiveTool = .{ .arena = arena, .out = &actual.writer, .mode = display_mode, .shown = &shown_actual };
            try live.writer.writeAll(wire.written());
            try live.finish();
            try std.testing.expectEqualStrings(expected.written(), actual.written());
            try std.testing.expectEqual(records.len, live.displayed);
        }
    }
}
/// Preserve an invalid tool response verbatim as a receipt, and attach the
/// complete stderr diagnostic to the failure so the malformed wire is debuggable.
fn malformedToolAnswer(
    arena: Allocator,
    raw: []const u8,
    id: []const u8,
    stderr: []const u8,
) ![]const doc.Record {
    const records = try arena.alloc(doc.Record, 2);
    records[0] = .{ .sigil = .result, .value = id, .content = raw };
    const separator: []const u8 = if (stderr.len == 0 or stderr[stderr.len - 1] == '\n') "" else "\n";
    records[1] = .{
        .sigil = .failed,
        .value = id,
        .content = try std.fmt.allocPrint(arena, "{s}{s}(malformed response)", .{ stderr, separator }),
    };
    return records;
}

test "malformed tool output is kept literally with stderr on the failure" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const answer_records = try malformedToolAnswer(a.allocator(), "raw\nbytes\n", "c1", "first diagnostic\nsecond diagnostic");
    try std.testing.expectEqual(@as(usize, 2), answer_records.len);
    try std.testing.expectEqual(sigil.Sigil.result, answer_records[0].sigil);
    try std.testing.expectEqualStrings("raw\nbytes\n", answer_records[0].content.?);
    try std.testing.expectEqual(sigil.Sigil.failed, answer_records[1].sigil);
    try std.testing.expectEqualStrings("first diagnostic\nsecond diagnostic\n(malformed response)", answer_records[1].content.?);
}
test "kept-aside payloads stay in markdown output but are hidden in the m8 display" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const aside: doc.Record = .{
        .sigil = .thought,
        .value = ":call:batch:1",
        .content = "`opaque provider payload`",
    };
    var display: std.Io.Writer.Allocating = .init(arena);
    var trace: std.Io.Writer.Allocating = .init(arena);
    var shown: Shown = .{ .trace = &trace.writer };
    try show(arena, &display.writer, .m8, &shown, aside);
    try std.testing.expectEqualStrings("", display.written());
    try std.testing.expect(std.mem.indexOf(u8, trace.written(), "opaque provider payload") != null);

    var markdown: std.Io.Writer.Allocating = .init(arena);
    var markdown_shown: Shown = .{};
    try show(arena, &markdown.writer, .md, &markdown_shown, aside);
    try std.testing.expect(std.mem.indexOf(u8, markdown.written(), "opaque provider payload") != null);
}
