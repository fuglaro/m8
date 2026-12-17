//! User-run regression for the production native MCP HTTP adapter.
//! Build separately; no scheduler, HTTP client, or fiber implementation lives here.
const std = @import("std");
const native = @import("command/mcp/http_native.zig");
const c = std.c;
const gpa = std.heap.page_allocator;

comptime {
    if (@import("builtin").os.tag == .linux and @import("builtin").link_libc)
        @compileError("the Linux native HTTP probe must not link libc");
}

const Row = struct {
    index: usize,
    result: []const u8,
    status: u16,
    bytes: usize,
    sha256: []const u8,
    elapsed_ms: i64,
    events: usize,
};

fn done(ex: *const native.Exchange) bool {
    return if (ex.fiber) |fiber| fiber.done else false;
}

fn advance(ex: *native.Exchange, index: usize, io: std.Io, finished: *[2]?i96) !void {
    try ex.advance();
    if (done(ex) and finished[index] == null)
        finished[index] = std.Io.Clock.awake.now(io).nanoseconds;
}

pub fn main(init: std.process.Init) !void {
    _ = @import("build_options");
    const args = try init.minimal.args.toSlice(gpa);
    defer gpa.free(args);
    if (args.len != 5) {
        std.debug.print("usage: {s} URL1 URL2 CANCEL_FIRST_AFTER_MS CA_FILE_OR_DASH\n", .{args[0]});
        return error.InvalidArguments;
    }
    const cancel_ms = try std.fmt.parseInt(u32, args[3], 10);
    const unit = "native MCP ☃ emoji 😀\n";
    const payload = try gpa.alloc(u8, unit.len * 12000);
    defer gpa.free(payload);
    for (0..12000) |i| @memcpy(payload[i * unit.len ..][0..unit.len], unit);

    const request = try std.json.Stringify.valueAlloc(gpa, .{
        .jsonrpc = "2.0",
        .id = @as(u8, 1),
        .method = "native/probe",
        .params = .{ .payload = payload },
    }, .{});
    defer gpa.free(request);
    var runtime: native.Runtime = .{};
    try runtime.init(gpa, .{ .url = args[1], .token = null, .timeout = 8 }, if (std.mem.eql(u8, args[4], "-")) null else args[4]);
    defer runtime.deinit();

    var arenas = [2]std.heap.ArenaAllocator{ .init(gpa), .init(gpa) };
    defer for (&arenas) |*arena| arena.deinit();
    var exchanges: [2]native.Exchange = undefined;
    exchanges[0] = try native.Exchange.init(&runtime, arenas[0].allocator(), request, null, "2025-03-26", "POST");
    exchanges[1] = try native.Exchange.init(&runtime, arenas[1].allocator(), request, null, "2025-03-26", "POST");
    exchanges[1].uri = try std.Uri.parse(args[2]);
    var live = [_]bool{ true, true };
    defer for (&exchanges, &live) |*ex, *is_live| if (is_live.*) ex.deinit();

    const io = std.Io.Threaded.global_single_threaded.io();
    const started = std.Io.Clock.awake.now(io).nanoseconds;
    const deadline = started + 8 * std.time.ns_per_s;
    var finished = [_]?i96{ null, null };
    var canceled = false;
    var cancel_started: ?i96 = null;
    var saved_pipe: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 }, &saved_pipe);
    defer std.posix.sigaction(.PIPE, &saved_pipe, null);

    try advance(&exchanges[0], 0, io, &finished);
    try advance(&exchanges[1], 1, io, &finished);
    while (!done(&exchanges[0]) or !done(&exchanges[1])) {
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        if (cancel_ms != 0 and !canceled and !done(&exchanges[0]) and exchanges[0].reply.status == 200) {
            if (cancel_started == null) cancel_started = now;
            if (now >= cancel_started.? + @as(i96, cancel_ms) * std.time.ns_per_ms) {
                canceled = true;
                exchanges[0].deinit();
                finished[0] = now;
                live[0] = false;
                if (exchanges[0].err == null or exchanges[0].err.? != error.Canceled) return error.CancellationNotObserved;
            }
        }
        if (now >= deadline) return error.ProbeTimeout;
        var fds: [2]std.posix.pollfd = undefined;
        var indices: [2]usize = undefined;
        var count: usize = 0;
        var runnable = false;
        for (&exchanges, 0..) |*ex, index| {
            if (done(ex) or (canceled and index == 0)) continue;
            if (ex.fd < 0) {
                // A parser/header checkpoint is owner work, immediately runnable.
                try advance(ex, index, io, &finished);
                runnable = true;
                continue;
            }
            fds[count] = .{ .fd = ex.fd, .events = ex.events, .revents = 0 };
            indices[count] = index;
            count += 1;
        }
        if (count == 0) continue;
        const until = if (cancel_started) |armed|
            if (!canceled) @min(deadline, armed + @as(i96, cancel_ms) * std.time.ns_per_ms) else deadline
        else
            deadline;
        const wait_ms: c_int = if (runnable) 0 else @intCast(@max(0, @divTrunc(until - now + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
        _ = try std.posix.poll(fds[0..count], wait_ms);
        for (fds[0..count], indices[0..count]) |fd, index| if (fd.revents != 0) try advance(&exchanges[index], index, io, &finished);
    }

    for (&exchanges, 0..) |*ex, index| {
        if (canceled and index == 0) {
            const row: Row = .{ .index = index, .result = "Canceled", .status = 0, .bytes = 0, .sha256 = "", .elapsed_ms = @intCast(@divTrunc(finished[index].? - started, std.time.ns_per_ms)), .events = 0 };
            try writeRow(io, row);
            continue;
        }
        if (ex.err) |err| return err;
        if (!ex.reply.complete or ex.reply.final == null) return error.MissingFinalReply;
        const final = ex.reply.final.?;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(final, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        try writeRow(io, .{
            .index = index,
            .result = "ok",
            .status = ex.reply.status,
            .bytes = final.len,
            .sha256 = &hex,
            .elapsed_ms = @intCast(@divTrunc(finished[index].? - started, std.time.ns_per_ms)),
            .events = ex.reply.events.items.len,
        });
    }
    if (cancel_ms != 0 and !canceled) return error.CancellationNotObserved;
}

fn writeRow(io: std.Io, row: Row) !void {
    const line = try std.json.Stringify.valueAlloc(gpa, row, .{});
    defer gpa.free(line);
    try std.Io.File.stdout().writeStreamingAll(io, line);
    try std.Io.File.stdout().writeStreamingAll(io, "\n");
}
