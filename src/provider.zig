//! Talking to a provider.
//!
//! A provider is a command. It reads a request on stdin and writes a response
//! on stdout, which is the same shape a tool has — a filter that stays in a
//! pipeline. Reaching a url is one such command rather than the privileged
//! path, so anything you can write a program for is a provider.
//!
//! What m8 writes is the ledger, as m8, and what it reads is the turn, as m8.
//! A provider that speaks something else names two more commands, and the
//! three are one pipeline: `encode` makes the ledger a request, `cmd` gets it
//! answered, and `parse` makes the answer a turn. Which apis there are is
//! then nothing m8 holds a list of: the ones it ships are `m8 encode` and
//! `m8 parse`, named in an entry the way anyone's own would be.
//!
//! Every string in the entry is handed to all three as `M8_PROVIDER_*` on
//! top of the inherited environment. A `key` is nothing special to m8; it is
//! passed through, and whether it means anything is between you and the
//! command.
//!
//! Shields are not applied here. That is safe rather than generous: a shield
//! is the process a child is launched inside, and `sandbox-exec` is one way —
//! a provider inherits whatever m8 is already inside and can never shed it. So
//! this only ever means m8 adds nothing, which is what lets a jailed agent
//! still reach its own model. Trust is held where the command is written
//! down: `core/`, which a cloned project cannot reach.

const std = @import("std");
const Allocator = std.mem.Allocator;
const codec = @import("codec.zig");
const sigil = @import("m8/sigil.zig");
const doc = @import("m8/doc.zig");

pub const Error = error{
    UnknownProvider,
    NoCommand,
    CommandNotFound,
    CommandNotExecutable,
    ProviderFailed,
};

/// One object from core/providers/NAME.json, as far as m8 reads it.
pub const Provider = struct {
    name: []const u8,
    /// What to run, before any path has been resolved.
    cmd: []const []const u8,
    /// What makes the ledger a request for it, and its answer a turn. With
    /// neither, the command is handed m8 and answers in it.
    encode: ?[]const []const u8 = null,
    parse: ?[]const []const u8 = null,
    /// What lists the models it serves, one name a line. `m8 models` runs
    /// it; nothing else does.
    models: ?[]const []const u8 = null,
    /// Everything else the entry said, for the environment.
    args: []const Arg,

    pub fn get(p: Provider, key: []const u8) ?[]const u8 {
        for (p.args) |a| if (std.mem.eql(u8, a.key, key)) return a.value;
        return null;
    }
};

pub const Arg = struct {
    key: []const u8,
    value: []const u8,
};

/// The prefix every provider argument reaches its command under.
pub const env_prefix = "M8_PROVIDER_";

/// Read an entry, keeping command keys for the pipeline and turning every
/// other nameable value into an environment argument. Objects and arrays are
/// JSON text; command definitions remain framework-owned.
pub fn read(arena: Allocator, providers: std.json.ObjectMap, name: []const u8) !Provider {
    const v = providers.get(name) orelse return Error.UnknownProvider;
    if (v != .object) return Error.UnknownProvider;
    const o = v.object;

    const cmd = (try words(arena, o.get("cmd"))) orelse return Error.NoCommand;

    var args: std.ArrayList(Arg) = .empty;
    var it = o.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        if (!nameable(key) or reserved(key)) continue;
        const value = switch (e.value_ptr.*) {
            .string, .number_string => |t| t,
            .bool => |b| if (b) "true" else "false",
            .integer => |n| try std.fmt.allocPrint(arena, "{d}", .{n}),
            .float => |n| try std.fmt.allocPrint(arena, "{d}", .{n}),
            .object, .array => try std.json.Stringify.valueAlloc(arena, e.value_ptr.*, .{}),
            else => continue,
        };
        try args.append(arena, .{ .key = key, .value = value });
    }

    return .{
        .name = name,
        .cmd = cmd,
        .encode = try words(arena, o.get("encode")),
        .parse = try words(arena, o.get("parse")),
        .models = try words(arena, o.get("models")),
        .args = args.items,
    };
}

fn words(arena: Allocator, v: ?std.json.Value) !?[]const []const u8 {
    const list = v orelse return null;
    if (list == .null) return null;
    if (list != .array or list.array.items.len == 0) return Error.NoCommand;
    var out: std.ArrayList([]const u8) = .empty;
    for (list.array.items) |item| {
        if (item != .string) return Error.NoCommand;
        try out.append(arena, item.string);
    }
    return out.items;
}

/// A provider argument can preserve any key that is representable after the
/// prefix, except an empty name or bytes that cannot occur in an environment
/// variable name.
fn nameable(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| if (c == '=' or c == 0) return false;
    return true;
}

fn reserved(key: []const u8) bool {
    return std.mem.eql(u8, key, "cmd") or std.mem.eql(u8, key, "encode") or
        std.mem.eql(u8, key, "parse") or std.mem.eql(u8, key, "models");
}

/// Preserve the config key byte-for-byte after the provider prefix.
pub fn envName(arena: Allocator, key: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ env_prefix, key });
}

/// Add everything a provider entry said to the child environment already
/// made for it. Kept separate from cloning so a launch copies its base once.
pub fn addEnvironment(
    arena: Allocator,
    p: Provider,
    env: *std.process.Environ.Map,
) !void {
    for (p.args) |a| try env.put(try envName(arena, a.key), a.value);
    // The selected entry name is metadata, not an entry argument. Set it last
    // so an entry's own `NAME` field cannot shadow the actual selection.
    try env.put("M8_PROVIDER_NAME", p.name);
}

/// Where the command actually is.
///
/// `m8` means the m8 that is running, so a provider reaches this build rather
/// than whichever one happens to be on a PATH — or none at all. After that it
/// reads like a shell: an absolute path is one, a name that names a file in
/// a `core/` is that file, nearest first, and a bare word is searched for.
pub fn resolve(
    arena: Allocator,
    io: std.Io,
    self: []const u8,
    core_dirs: []const []const u8,
    cmd: []const []const u8,
) ![]const []const u8 {
    if (cmd.len == 0) return Error.NoCommand;

    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, try locate(arena, io, self, core_dirs, cmd[0]));
    try out.appendSlice(arena, cmd[1..]);
    return out.items;
}

fn locate(
    arena: Allocator,
    io: std.Io,
    self: []const u8,
    core_dirs: []const []const u8,
    first: []const u8,
) ![]const u8 {
    if (std.mem.eql(u8, first, "m8")) return self;
    if (first.len > 0 and first[0] == '/') return first;

    for (core_dirs) |dir| {
        const path = try std.fs.path.join(arena, &.{ dir, first });
        if (look(io, path)) |found| {
            // Named a file that is there but cannot be run: say so rather
            // than falling through to something else of the same name.
            if (!found.runnable) return Error.CommandNotExecutable;
            return path;
        }
    }

    if (std.mem.indexOfScalar(u8, first, '/') == null) return first;
    return Error.CommandNotFound;
}

/// Whether a path names a file, and whether anyone may run it.
const Found = struct { runnable: bool };

fn look(io: std.Io, path: []const u8) ?Found {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (st.kind != .file) return null;
    return .{ .runnable = st.permissions.toMode() & 0o111 != 0 };
}

/// The path of the m8 that is running.
///
/// Zig has no self-path for this target, so argv[0] is resolved the way a
/// shell resolved it: a path is made absolute, and a bare name is looked for
/// on PATH.
pub fn selfPath(
    arena: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv0: []const u8,
) ![]const u8 {
    if (argv0.len == 0) return "m8";
    if (argv0[0] == '/') return argv0;

    if (std.mem.indexOfScalar(u8, argv0, '/') != null) return fromCwd(arena, io, argv0);

    const path = env.get("PATH") orelse return argv0;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fs.path.join(arena, &.{ dir, argv0 });
        if (look(io, candidate)) |found| {
            // A PATH entry may itself be relative, and what is handed on is
            // read by something that has since changed directory.
            if (found.runnable) return if (dir[0] == '/') candidate else fromCwd(arena, io, candidate);
        }
    }
    return argv0;
}

/// A relative path, made absolute against the working directory.
fn fromCwd(arena: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = std.process.currentPath(io, &buf) catch 0;
    return std.fs.path.resolve(arena, &.{ buf[0..len], path });
}

/// The commands a provider is, resolved: what makes the request, what gets
/// it answered, and what reads the answer. Only the middle one is always
/// there.
pub const Stages = struct {
    encode: ?[]const []const u8 = null,
    cmd: []const []const u8,
    parse: ?[]const []const u8 = null,
};

pub fn stages(
    arena: Allocator,
    io: std.Io,
    self: []const u8,
    core_dirs: []const []const u8,
    p: Provider,
) !Stages {
    return .{
        .encode = if (p.encode) |c| try resolve(arena, io, self, core_dirs, c) else null,
        .cmd = try resolve(arena, io, self, core_dirs, p.cmd),
        .parse = if (p.parse) |c| try resolve(arena, io, self, core_dirs, c) else null,
    };
}

///
/// The stages are one pipeline, each one's stdout the next one's stdin, and
/// m8 holds only the two ends: it writes the ledger to the first and reads
/// the turn from the last.
///
/// The ledger is written and stdin closed before anything is read back. A
/// stage reads what it is handed before answering — it cannot answer
/// otherwise — so the one shape this would deadlock on is a command that
/// writes more than a pipe holds before reading, which is not a thing a
/// provider does.
///
/// Ordinary stage stderr is forwarded as complete lines while the turn is
/// read. Stats stay with the turn, and a failed stage's stderr is also kept
/// as its failure explanation.
///
/// Packed records are an editing spelling, not provider input. Expand them to
/// the ordinary markdown ledger at the process boundary.
fn providerInput(arena: Allocator, input: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, input, '\n');
    var has_packed = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "- ")) {
            has_packed = true;
            break;
        }
    }
    if (!has_packed) return input;

    var diag: doc.Diagnostic = .{};
    const records = try doc.parse(arena, input, &diag);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (records) |record| try doc.write(&out.writer, .md, record);
    return out.written();
}

/// Read only the machine usage diagnostic. A malformed or overflowing line is
/// intentionally indistinguishable from unavailable metadata.
fn usageInput(line: []const u8) ?u64 {
    const prefix = "::usage::input_tokens=";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    var value = line[prefix.len..];
    if (std.mem.endsWith(u8, value, "\n")) value = value[0 .. value.len - 1];
    if (std.mem.endsWith(u8, value, "\r")) value = value[0 .. value.len - 1];
    if (value.len == 0) return null;
    for (value) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u64, value, 10) catch null;
}

/// The turn and diagnostics share one poll loop, so a provider can explain a
/// wait even while the turn parser is blocked waiting for its next record.
const PipelineReader = struct {
    interface: std.Io.Reader,
    streams: *std.Io.File.MultiReader,
    arena: Allocator,
    err: *std.Io.Writer,
    said: [3]std.ArrayList(u8) = @splat(.empty),
    stages: []const usize,
    input_tokens: ?u64 = null,
    provider_failed: bool = false,

    fn diagnostics(self: *PipelineReader) !void {
        for (self.stages, 1..) |stage, index| {
            const reader = self.streams.reader(index);
            const text = reader.buffered();
            var start: usize = 0;
            while (start < text.len) {
                const end = if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |end|
                    end + 1
                else if (self.streams.streams.contexts()[index].err != null)
                    text.len
                else
                    break;
                const line = text[start..end];
                const is_usage = std.mem.startsWith(u8, line, "::usage::");
                if (stage == self.stages[self.stages.len - 1] and std.mem.eql(u8, line, codec.failure_diagnostic)) {
                    self.provider_failed = true;
                } else if (is_usage) {
                    if (usageInput(line)) |count| self.input_tokens = count;
                } else {
                    // Keep the existing bounded failure explanation, but drain and
                    // show diagnostics even after that explanation is full.
                    const room = 8192 - self.said[stage].items.len;
                    try self.said[stage].appendSlice(self.arena, line[0..@min(room, line.len)]);
                    if (!(line[line.len - 1] == '\n' and std.mem.startsWith(u8, line, "::stats::"))) {
                        try self.err.writeAll(line);
                        try self.err.flush();
                    }
                }
                start = end;
            }
            reader.toss(start);
        }
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *PipelineReader = @alignCast(@fieldParentPtr("interface", r));
        while (true) {
            self.diagnostics() catch return error.ReadFailed;
            const output = self.streams.reader(0);
            const bytes = limit.slice(output.buffered());
            if (bytes.len > 0) {
                const n = try w.write(bytes);
                output.toss(n);
                return n;
            }
            if (self.streams.streams.contexts()[0].err) |e| switch (e) {
                error.EndOfStream => return error.EndOfStream,
                else => return error.ReadFailed,
            };
            self.streams.fill(4096, .none) catch |e| switch (e) {
                error.EndOfStream => return error.EndOfStream,
                else => return error.ReadFailed,
            };
        }
    }
};

pub fn run(
    arena: Allocator,
    io: std.Io,
    s: Stages,
    environ: ?*const std.process.Environ.Map,
    ledger: []const u8,
    sink: codec.Sink,
    err: *std.Io.Writer,
) !codec.Reply {
    const request = try providerInput(arena, ledger);
    const names = [_][]const u8{ "encode", "cmd", "parse" };
    const argvs = [_]?[]const []const u8{ s.encode, s.cmd, s.parse };
    var children: [3]?std.process.Child = @splat(null);

    var first: ?std.Io.File = null;
    var last: ?std.Io.File = null;
    for (argvs, 0..) |argv, n| {
        children[n] = std.process.spawn(io, .{
            .argv = argv orelse continue,
            .environ_map = environ,
            .stdin = if (last) |from| .{ .file = from } else .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch return Error.CommandNotFound;
        // The stage before it is this one's to read now, and nobody else's:
        // held open here, its end would never be seen.
        if (last) |from| from.close(io) else first = children[n].?.stdin.?;
        children[n].?.stdin = null;
        for (children[0..n]) |*before| if (before.*) |*b| {
            b.stdout = null;
        };
        last = children[n].?.stdout.?;
    }

    var write_buf: [16 * 1024]u8 = undefined;
    var w = first.?.writerStreaming(io, &write_buf);
    try w.interface.writeAll(request);
    try w.interface.flush();
    first.?.close(io);

    var files: [4]std.Io.File = undefined;
    var stage_indices: [3]usize = undefined;
    files[0] = last.?;
    var count: usize = 0;
    for (children, 0..) |child, n| if (child) |c| {
        stage_indices[count] = n;
        count += 1;
        files[count] = c.stderr.?;
    };
    var two_streams: std.Io.File.MultiReader.Buffer(2) = undefined;
    var three_streams: std.Io.File.MultiReader.Buffer(3) = undefined;
    var four_streams: std.Io.File.MultiReader.Buffer(4) = undefined;
    const stream_storage = switch (count) {
        1 => two_streams.toStreams(),
        2 => three_streams.toStreams(),
        3 => four_streams.toStreams(),
        else => unreachable,
    };
    var streams: std.Io.File.MultiReader = undefined;
    streams.init(arena, io, stream_storage, files[0 .. count + 1]);
    defer streams.deinit();
    var read_buf: [64 * 1024]u8 = undefined;
    var r: PipelineReader = .{
        .interface = .{ .vtable = &.{ .stream = PipelineReader.stream }, .buffer = &read_buf, .seek = 0, .end = 0 },
        .streams = &streams,
        .arena = arena,
        .err = err,
        .stages = stage_indices[0..count],
    };
    const reply = codec.m8.codec.parse(arena, io, &r.interface, sink);
    // Drain after an early parser return too: unread stdout must not keep a
    // stage blocked or accumulate while the remaining diagnostics arrive.
    _ = r.interface.discardRemaining() catch {};

    while (streams.fill(4096, .none)) |_| {
        try r.diagnostics();
    } else |e| switch (e) {
        error.EndOfStream => {},
        else => return e,
    }
    try r.diagnostics();
    try streams.checkAnyError();
    var failed = false;
    var said: [3][]const u8 = @splat("");
    for (&children, 0..) |*c, n| if (c.*) |*child| {
        said[n] = r.said[n].items;
        const why = std.mem.trimEnd(u8, said[n], "\n");
        const code: ?u8 = switch (child.wait(io) catch std.process.Child.Term{ .unknown = 0 }) {
            .exited => |code| if (code == 0) continue else code,
            else => null,
        };
        failed = true;
        try err.print("m8: provider {s} failed", .{names[n]});
        if (code) |x| try err.print(" with exit code {d}", .{x});
        if (why.len > 0) try err.print(": {s}", .{why});
        try err.writeAll("\n");
    };
    var turn = reply catch |parse_err| {
        if (!failed) try err.print("m8: provider: {s}\n", .{@errorName(parse_err)});
        return parse_err;
    };
    if (failed) return Error.ProviderFailed;
    turn.input_tokens = r.input_tokens;
    turn.failed = r.provider_failed;
    for (said) |diagnostic| if (diagnostic.len > 0) {
        try routeDiagnostics(arena, diagnostic, &turn.aside);
    };
    return turn;
}

fn routeDiagnostics(arena: Allocator, text: []const u8, aside: *[]const u8) !void {
    var start: usize = 0;
    while (start < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        const complete = end < text.len;
        const next = if (complete) end + 1 else end;
        const line = text[start..next];
        if (complete and std.mem.startsWith(u8, line, "::stats::")) {
            aside.* = try std.mem.concat(arena, u8, &.{ aside.*, line });
        }
        start = next;
    }
}

const testing = std.testing;
const test_tmp = @import("testing/test_tmp.zig");

fn providersFrom(arena: Allocator, json: []const u8) !std.json.ObjectMap {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    return v.object;
}

test "an entry is its commands, and whatever else it wants to say" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    const ps = try providersFrom(arena,
        \\{"local": {
        \\  "cmd": ["m8", "url-provider"],
        \\  "encode": ["m8", "encode", "openai-completions"],
        \\  "parse": ["m8", "parse"],
        \\  "models": ["m8", "models"],
        \\  "url": "http://x/v1/chat/completions",
        \\  "key": "cat ~/.key",
        \\  "name": "not-the-selection",
        \\  "api-version": "2024-02-01",
        \\  "timeout": 30,
        \\  "use-cache": true,
        \\  "headers": {"x": "y"},
        \\  "features": ["one", 2, true],
        \\  "stats": {"cmd": ["not", "special"], "enabled": true},
        \\  "Weird_Key": {"ignored": true},
        \\  "MiXeD-key_2": {"nested": [1, true]},
        \\  "bad=key": "ignored",
        \\  "nul\u0000key": "ignored",
        \\  "": "ignored",
        \\  "unset": null
        \\}}
    );
    const p = try read(arena, ps, "local");

    // Pipeline commands remain separate from environment arguments.
    try testing.expectEqualStrings("openai-completions", p.encode.?[2]);
    try testing.expect(p.parse != null);
    try testing.expectEqualStrings("models", p.models.?[1]);
    try testing.expectEqual(@as(usize, 2), p.cmd.len);
    try testing.expectEqualStrings("m8", p.cmd[0]);

    // Reserved command keys and invalid environment names stay behind.
    try testing.expectEqualStrings("http://x/v1/chat/completions", p.get("url").?);
    try testing.expectEqualStrings("cat ~/.key", p.get("key").?);
    try testing.expectEqualStrings("2024-02-01", p.get("api-version").?);
    try testing.expect(p.get("cmd") == null);
    try testing.expect(p.get("encode") == null);
    try testing.expect(p.get("parse") == null);
    try testing.expect(p.get("models") == null);
    try testing.expectEqualStrings("{\"ignored\":true}", p.get("Weird_Key").?);
    try testing.expectEqualStrings("{\"nested\":[1,true]}", p.get("MiXeD-key_2").?);
    try testing.expect(p.get("bad=key") == null);
    try testing.expect(p.get("nul\x00key") == null);
    try testing.expect(p.get("") == null);
    try testing.expect(p.get("unset") == null);
    try testing.expectEqualStrings("30", p.get("timeout").?);
    try testing.expectEqualStrings("true", p.get("use-cache").?);
    try testing.expectEqualStrings("{\"x\":\"y\"}", p.get("headers").?);
    try testing.expectEqualStrings("[\"one\",2,true]", p.get("features").?);
    try testing.expectEqualStrings("{\"cmd\":[\"not\",\"special\"],\"enabled\":true}", p.get("stats").?);

    try testing.expectEqualStrings("M8_PROVIDER_api-version", try envName(arena, "api-version"));
    try testing.expectEqualStrings("M8_PROVIDER_Weird_Key", try envName(arena, "Weird_Key"));

    var env: std.process.Environ.Map = .init(arena);
    try env.put("M8_PROVIDER_NAME", "inherited-value");
    try addEnvironment(arena, p, &env);
    try testing.expectEqualStrings("local", env.get("M8_PROVIDER_NAME").?);
    try testing.expectEqualStrings("http://x/v1/chat/completions", env.get("M8_PROVIDER_url").?);
    try testing.expectEqualStrings("[\"one\",2,true]", env.get("M8_PROVIDER_features").?);
    try testing.expectEqualStrings("{\"cmd\":[\"not\",\"special\"],\"enabled\":true}", env.get("M8_PROVIDER_stats").?);
    try testing.expectEqualStrings("{\"ignored\":true}", env.get("M8_PROVIDER_Weird_Key").?);
}

test "an entry with no command is not a provider" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    const ps = try providersFrom(arena,
        \\{"bare": {"url": "http://x"}, "wrong": {"cmd": "not an array"}}
    );
    try testing.expectError(Error.NoCommand, read(arena, ps, "bare"));
    try testing.expectError(Error.NoCommand, read(arena, ps, "wrong"));
    try testing.expectError(Error.UnknownProvider, read(arena, ps, "nosuch"));
}

test "a command is found the way a shell would find it" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();

    const core_dir = try test_tmp.make(arena, io, "m8-provider-resolve");
    defer std.Io.Dir.cwd().deleteTree(io, core_dir) catch {};

    const runnable = try std.fs.path.join(arena, &.{ core_dir, "runnable" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = runnable, .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    const plain = try std.fs.path.join(arena, &.{ core_dir, "plain" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = plain, .data = "text\n" });

    // `m8` is this m8, whatever is on PATH.
    const self = "/opt/m8/bin/m8";
    try testing.expectEqualStrings(
        self,
        (try resolve(arena, io, self, &.{core_dir}, &.{ "m8", "url-provider", "--get" }))[0],
    );
    // An absolute path is one.
    try testing.expectEqualStrings("/bin/sh", (try resolve(arena, io, self, &.{core_dir}, &.{"/bin/sh"}))[0]);
    // A file in core/ is that file.
    try testing.expectEqualStrings(runnable, (try resolve(arena, io, self, &.{core_dir}, &.{"runnable"}))[0]);
    // There, but not runnable, is an error rather than a fall-through.
    try testing.expectError(
        Error.CommandNotExecutable,
        resolve(arena, io, self, &.{core_dir}, &.{"plain"}),
    );
    // A bare name that is not in core/ is left for PATH.
    try testing.expectEqualStrings("curl", (try resolve(arena, io, self, &.{core_dir}, &.{"curl"}))[0]);
    // A path that is neither absolute nor in core/ has nowhere left to look.
    try testing.expectError(
        Error.CommandNotFound,
        resolve(arena, io, self, &.{core_dir}, &.{"nope/missing"}),
    );
    // Arguments are carried through untouched.
    const full = try resolve(arena, io, self, &.{core_dir}, &.{ "m8", "url-provider", "--get" });
    try testing.expectEqual(@as(usize, 3), full.len);
    try testing.expectEqualStrings("url-provider", full[1]);
}

test "the m8 that is running is named absolutely, however it was found" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();

    var env: std.process.Environ.Map = .init(arena);
    // Enough `..` to reach the root from anywhere, so /bin is named relatively.
    const ups = try arena.alloc(u8, 64 * 3);
    for (0..64) |i| @memcpy(ups[i * 3 ..][0..3], "../");
    const path_env = try std.fmt.allocPrint(arena, "/nowhere:{s}bin", .{ups});
    try env.put("PATH", path_env);

    // An absolute path is one.
    try testing.expectEqualStrings("/opt/m8/bin/m8", try selfPath(arena, io, &env, "/opt/m8/bin/m8"));
    // A relative one is made absolute.
    try testing.expectEqualStrings("/bin/sh", try selfPath(arena, io, &env, try std.fmt.allocPrint(arena, "{s}bin/sh", .{ups})));
    // A bare name found under a relative PATH entry is too.
    try testing.expectEqualStrings("/bin/sh", try selfPath(arena, io, &env, "sh"));
}

/// A sink that keeps what it is given, so a test can see what streamed rather
/// than only what came back at the end.
const Collect = struct {
    arena: Allocator,
    seen: std.ArrayList(u8) = .empty,
    got: codec.Gather = .{ .arena = undefined },

    fn sink(self: *Collect) codec.Sink {
        return .{ .ctx = self, .open = openFn, .write = writeFn, .close = closeFn };
    }
    fn openFn(ctx: *anyopaque, s: sigil.Sigil, value: []const u8) anyerror!void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        self.got.arena = self.arena;
        self.got.open(s, value);
    }
    fn writeFn(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        try self.seen.appendSlice(self.arena, bytes);
        try self.got.write(bytes);
    }
    fn closeFn(ctx: *anyopaque) anyerror!void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        _ = try self.got.close();
    }
};

test "usage protocol accepts only exact unsigned decimal counts" {
    try testing.expectEqual(@as(?u64, 52341), usageInput("::usage::input_tokens=52341\n"));
    try testing.expectEqual(@as(?u64, 52341), usageInput("::usage::input_tokens=52341\r\n"));
    try testing.expectEqual(@as(?u64, 0), usageInput("::usage::input_tokens=0"));
    try testing.expect(usageInput("::usage::input_tokens=\n") == null);
    try testing.expect(usageInput("::usage::input_tokens=12x\n") == null);
    try testing.expect(usageInput("::usage::input_tokens=-1\n") == null);
    try testing.expect(usageInput("::usage::input_tokens=18446744073709551616\n") == null);
    try testing.expect(usageInput("::stats::52341 in\n") == null);
}

test "pipeline returns exact usage metadata, and ignores absent or malformed diagnostics" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();

    inline for (.{
        .{ "printf '::usage::input_tokens=52341\\n' >&2;", @as(?u64, 52341) },
        .{ "printf '::usage::input_tokens=oops\\n' >&2;", @as(?u64, null) },
        .{ "printf '::stats::52341 in\\n' >&2;", @as(?u64, null) },
        .{ "true;", @as(?u64, null) },
    }) |case| {
        var thrown: std.Io.Writer.Allocating = .init(arena);
        var collect: Collect = .{ .arena = arena };
        const script = try std.fmt.allocPrint(
            arena,
            "cat >/dev/null; {s} printf '* :robot::\\n  > answer\\n'",
            .{case[0]},
        );
        const reply = try run(arena, io, .{ .cmd = &.{ "/bin/sh", "-c", script } }, null, "", collect.sink(), &thrown.writer);
        try testing.expectEqual(case[1], reply.input_tokens);
        try testing.expectEqualStrings("answer", try collect.got.said(arena));
    }
}

test "OpenAI stats emit exact input usage only when an input field is present" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();

    const config_text = try std.Io.Dir.cwd().readFileAlloc(io, ".m8st8/core/providers/openai-common.json", arena, .unlimited);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, config_text, .{});
    const script = root.object.get("stats").?.object.get("cmd").?.array.items[1].string;

    const output_only = try runStatsFormatter(arena, io, script, "body.usage.output_tokens: 12\n");
    try testing.expect(std.mem.indexOf(u8, output_only, "::usage::") == null);

    const cached = try runStatsFormatter(arena, io, script, "body.usage.prompt_tokens: 88\nbody.usage.prompt_tokens_details.cached_tokens: 17\n");
    try testing.expect(std.mem.indexOf(u8, cached, "::usage::input_tokens=88\n") != null);

    const canonical = try runStatsFormatter(arena, io, script, "body.usage.input_tokens: 88\nbody.usage.prompt_tokens: 99\nbody.usage.input_tokens_details.cached_tokens: 17\n");
    try testing.expect(std.mem.indexOf(u8, canonical, "::usage::input_tokens=88\n") != null);
    try testing.expect(std.mem.indexOf(u8, canonical, "::usage::input_tokens=105") == null);
}

test "Anthropic stats select whole and streaming usage and include all input categories" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();
    const config_text = try std.Io.Dir.cwd().readFileAlloc(io, ".m8st8/core/providers/anthropic.json", arena, .unlimited);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, config_text, .{});
    const stats = root.object.get("stats").?;
    const script = stats.object.get("cmd").?.array.items[1].string;
    var paths: std.ArrayList([]const u8) = .empty;
    for (stats.object.get("body").?.array.items) |path| try paths.append(arena, path.string);

    // Keep the standalone documentation fragment usable and in sync.
    const example_text = try std.Io.Dir.cwd().readFileAlloc(io, "docs/examples/stats-anthropic.json", arena, .unlimited);
    const example = try std.json.parseFromSliceLeaky(std.json.Value, arena, example_text, .{});
    try testing.expectEqualStrings(
        try std.json.Stringify.valueAlloc(arena, stats, .{}),
        try std.json.Stringify.valueAlloc(arena, example.object.get("stats").?, .{}),
    );

    for ([_]struct { response: []const u8, usage: ?u64, detail: []const u8 }{
        .{
            .response = "{\"usage\":{\"input_tokens\":20,\"cache_read_input_tokens\":60,\"cache_creation_input_tokens\":20,\"output_tokens\":12}}",
            .usage = 100,
            .detail = "100 in, 60 cached (60%), 20 written, 12 out",
        },
        .{
            .response = "event: message_start\ndata: {\"message\":{\"usage\":{\"input_tokens\":20,\"cache_read_input_tokens\":60,\"cache_creation_input_tokens\":20,\"output_tokens\":1}}}\n\n" ++
                "event: message_delta\ndata: {\"usage\":{\"output_tokens\":12}}\n\n" ++
                "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
            .usage = 100,
            .detail = "100 in, 60 cached (60%), 20 written, 12 out",
        },
        .{
            .response = "{\"usage\":{\"input_tokens\":88,\"output_tokens\":12}}",
            .usage = 88,
            .detail = "88 in, 0 cached (0%), 12 out",
        },
        .{
            .response = "{\"usage\":{\"input_tokens\":0,\"cache_read_input_tokens\":100,\"output_tokens\":12}}",
            .usage = 100,
            .detail = "100 in, 100 cached (100%), 12 out",
        },
        .{
            .response = "{\"usage\":{\"output_tokens\":12}}",
            .usage = null,
            .detail = "0 in, 0 cached (0%), 12 out",
        },
        .{
            .response = "{\"usage\":{\"input_tokens\":20,\"cache_read_input_tokens\":-1,\"output_tokens\":12}}",
            .usage = null,
            .detail = "20 in, 0 cached (0%), 12 out",
        },
        .{
            .response = "{\"usage\":{\"input_tokens\":9007199254740991,\"cache_creation_input_tokens\":1}}",
            .usage = null,
            .detail = "",
        },
        .{ .response = "{\"error\":{\"message\":\"unavailable\"}}", .usage = null, .detail = "" },
    }) |case| {
        const selected = try @import("command/url-provider/stats.zig").select(arena, case.response, "", &.{}, paths.items);
        const output = try runStatsFormatter(arena, io, script, selected);
        if (case.usage) |count| {
            const diagnostic = try std.fmt.allocPrint(arena, "::usage::input_tokens={d}\n", .{count});
            try testing.expect(std.mem.startsWith(u8, output, diagnostic));
        } else try testing.expect(std.mem.indexOf(u8, output, "::usage::") == null);
        if (case.detail.len > 0) {
            try testing.expect(std.mem.indexOf(u8, output, "::stats::") != null);
            try testing.expect(std.mem.indexOf(u8, output, case.detail) != null);
        }
        if (std.mem.indexOf(u8, case.response, "unavailable") != null)
            try testing.expectEqualStrings("", output);
    }
}

fn runStatsFormatter(arena: Allocator, io: std.Io, script: []const u8, input: []const u8) ![]const u8 {
    const command = try std.fmt.allocPrint(arena, "printf %s {s} | awk {s}", .{
        try shellQuote(arena, input),
        try shellQuote(arena, script),
    });
    const result = try std.process.run(arena, io, .{ .argv = &.{ "/bin/sh", "-c", command } });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    return result.stdout;
}

fn shellQuote(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeByte(39);
    for (text) |c| {
        if (c == 39) try out.writer.writeAll("'\\''") else try out.writer.writeByte(c);
    }
    try out.writer.writeByte(39);
    return out.written();
}

test "packed input is expanded before the provider command" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();

    var thrown: std.Io.Writer.Allocating = .init(arena);
    var collect: Collect = .{ .arena = arena };
    _ = try run(
        arena,
        io,
        .{
            .cmd = &.{ "/bin/sh", "-c", "if grep -q '^- '; then exit 9; fi; printf '* :robot::\n  > got expanded input\n'" },
        },
        null,
        "- :raising_hand::↵  > ask\n",
        collect.sink(),
        &thrown.writer,
    );
    try testing.expectEqualStrings("got expanded input", try collect.got.said(arena));
}

test "a provider is a command: what it writes is the answer" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();

    var thrown: std.Io.Writer.Allocating = .init(arena);
    var collect: Collect = .{ .arena = arena };

    // Says the request back, so the test can see it arrived whole.
    const reply = try run(
        arena,
        io,
        .{
            .cmd = &.{ "/bin/sh", "-c", "cat >/dev/null; printf '* :robot::\n  > said it\n'" },
        },
        null,
        "* :raising_hand::\n  > ask\n",
        collect.sink(),
        &thrown.writer,
    );
    try testing.expectEqualStrings("said it", try collect.got.said(arena));
    // Streamed as bytes too, which is what a terminal watches.
    try testing.expectEqualStrings("said it", collect.seen.items);
    try testing.expectEqual(@as(usize, 0), reply.calls.len);
}

test "a provider that fails says why, and the run stops" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();

    var thrown: std.Io.Writer.Allocating = .init(arena);
    var collect: Collect = .{ .arena = arena };

    try testing.expectError(Error.ProviderFailed, run(
        arena,
        io,
        .{
            .cmd = &.{ "/bin/sh", "-c", "cat >/dev/null; echo 'that api is not supported' >&2; exit 3" },
        },
        null,
        "",
        collect.sink(),
        &thrown.writer,
    ));
    // The exit code and whatever it said, so the reason is not lost.
    try testing.expect(std.mem.indexOf(u8, thrown.written(), "exit code 3") != null);
    try testing.expect(std.mem.indexOf(u8, thrown.written(), "not supported") != null);
}

test "the stages are one pipeline, diagnostics stream and stats stay with the turn" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();

    var thrown: std.Io.Writer.Allocating = .init(arena);
    var collect: Collect = .{ .arena = arena };
    const reply = try run(
        arena,
        io,
        .{
            .encode = &.{ "/bin/sh", "-c", "tr a-z A-Z" },
            .cmd = &.{ "/bin/sh", "-c", "sed 's/$/!/'" },
            .parse = &.{ "/bin/sh", "-c", "echo 'ordinary note' >&2; echo '::stats::x' >&2; printf '* :robot::\\n  > '; cat" },
        },
        null,
        "ask",
        collect.sink(),
        &thrown.writer,
    );
    try testing.expectEqualStrings("ASK!", try collect.got.said(arena));
    try testing.expectEqualStrings("ordinary note\n", thrown.written());
    try testing.expectEqualStrings("::stats::x\n", reply.aside);

    // The stage that failed is the one named.
    try testing.expectError(Error.ProviderFailed, run(
        arena,
        io,
        .{ .encode = &.{ "/bin/sh", "-c", "cat >/dev/null; echo nope >&2; exit 2" }, .cmd = &.{"cat"} },
        null,
        "ask",
        collect.sink(),
        &thrown.writer,
    ));
    try testing.expect(std.mem.indexOf(u8, thrown.written(), "provider encode failed with exit code 2: nope") != null);
}

test "everything the entry said reaches the command, and nothing else does" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();

    const ps = try providersFrom(arena,
        \\{"probe": {
        \\  "cmd": ["/bin/sh"],
        \\  "url": "http://x/v1/chat/completions",
        \\  "api-version": "2024-02-01"
        \\}}
    );
    const p = try read(arena, ps, "probe");

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("M8_TEST_INHERITED", "yes");
    try addEnvironment(arena, p, &environ);

    // On top of what was already there, not instead of it.
    try testing.expectEqualStrings("yes", environ.get("M8_TEST_INHERITED").?);
    try testing.expectEqualStrings("http://x/v1/chat/completions", environ.get("M8_PROVIDER_url").?);
    try testing.expectEqualStrings("2024-02-01", environ.get("M8_PROVIDER_api-version").?);
    // `cmd` does not: the command already knows what it is.
    try testing.expect(environ.get("M8_PROVIDER_CMD") == null);

    var thrown: std.Io.Writer.Allocating = .init(arena);
    var collect: Collect = .{ .arena = arena };
    _ = try run(
        arena,
        io,
        .{
            .cmd = &.{ "/bin/sh", "-c", "cat >/dev/null; printf '* :robot::\n  > %s\n' \"$M8_PROVIDER_url\"" },
        },
        &environ,
        "",
        collect.sink(),
        &thrown.writer,
    );
    try testing.expectEqualStrings("http://x/v1/chat/completions", try collect.got.said(arena));
}

test "provider input normalizes mixed records and preserves literal arrows" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const input = "* :brain::model\n\n- :raising_hand::↵  > literal ↵↵↵  > next\n";
    try testing.expectEqualStrings(
        "* :brain::model\n* :raising_hand::\n  > literal ↵\n  > next\n",
        try providerInput(a.allocator(), input),
    );
    const block = "* :robot::\n  > literal ↵\n";
    try testing.expectEqualStrings(block, try providerInput(a.allocator(), block));
}

test "null disables optional provider commands" {
    const arena = testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena,
        \\{"local":{"cmd":["m8","demo-provider"],"encode":null,"parse":null,"models":null}}
    , .{});
    defer parsed.deinit();
    var a: std.heap.ArenaAllocator = .init(arena);
    defer a.deinit();
    const p = try read(a.allocator(), parsed.value.object, "local");
    try testing.expect(p.encode == null);
    try testing.expect(p.parse == null);
    try testing.expect(p.models == null);
}

test "provider diagnostics are forwarded and flushed while it is still running" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = threaded.io();

    const dir = try test_tmp.make(testing.allocator, io, "provider-live-stderr");
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        testing.allocator.free(dir);
    }
    const path = try std.fs.path.join(arena, &.{ dir, "diagnostics" });
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    var file_buf: [256]u8 = undefined;
    var file_writer = file.writerStreaming(io, &file_buf);
    defer file.close(io);
    var collect: Collect = .{ .arena = arena };
    const reply = try run(
        arena,
        io,
        .{
            .cmd = &.{
                "/bin/sh",
                "-c",
                // Give slow/loaded CI workers a generous window for the parent
                // process to receive and flush the diagnostic. The success path
                // still exits as soon as the live output is visible.
                "printf 'waiting\\n' >&2; i=0; while [ \"$i\" -lt 2000 ]; do if grep -q waiting \"$1\"; then break; fi; i=$((i+1)); sleep .01; done; grep -q waiting \"$1\" || exit 7; printf '* :robot::\\n  > answer\\n'",
                "provider-test",
                path,
            },
        },
        null,
        "",
        collect.sink(),
        &file_writer.interface,
    );
    try testing.expectEqualStrings("answer", try collect.got.said(arena));
    try testing.expectEqualStrings("waiting\n", try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited));
    try testing.expectEqual(@as(usize, 0), reply.calls.len);
}
