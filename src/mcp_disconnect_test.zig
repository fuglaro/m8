//! Live named-Unix-stream half-close/full-close contract for stdlib-owned I/O.
//! A denied bind is a failure, not a skip; run on Linux and macOS before making
//! portability claims about POLL.HUP.
const std = @import("std");
const Io = std.Io;
const test_tmp = @import("test_tmp.zig");

const Observation = struct { half: bool = false, full: bool = false };

const Case = struct {
    io: Io,
    server: *Io.net.Server,
    eof_seen: Io.Queue(u8),
    full_closed: Io.Queue(u8),
    full_close: bool,
    hup: bool = false,

    fn serve(self: *Case) !void {
        const peer = try self.server.accept(self.io);
        defer peer.close(self.io);
        var request: [32]u8 = undefined;
        var got: usize = 0;
        while (true) {
            var parts = [_][]u8{request[got..]};
            const n = try peer.read(self.io, &parts);
            if (n == 0) break;
            got += n;
            if (got == request.len) return error.RequestTooLong;
        }
        if (!std.mem.eql(u8, request[0..got], "request\n")) return error.BadRequest;
        try self.eof_seen.putOne(self.io, 1);
        if (self.full_close) _ = try self.full_closed.getOne(self.io);

        // One public typed poll observation per connection, on the server's
        // still-open stream. Darwin requires writable interest to report this
        // HUP; events=0 reports neither half nor full closure here. OUT is also
        // normally ready on live sockets, so this snapshot is NOT an efficient
        // blocking full-disconnect watcher or an application event loop.
        var fds = [_]std.posix.pollfd{.{
            .fd = peer.socket.handle,
            .events = std.posix.POLL.OUT,
            .revents = 0,
        }};
        _ = try std.posix.poll(&fds, 0);
        self.hup = (fds[0].revents & std.posix.POLL.HUP) != 0;

        if (!self.full_close) {
            var output: [128]u8 = undefined;
            var writer = peer.writer(self.io, &output);
            try writer.interface.writeAll("delayed response\n");
            try writer.interface.flush();
        }
    }
};

fn exchange(io: Io, address: Io.net.UnixAddress, full_close: bool) !bool {
    var eof_storage: [1]u8 = undefined;
    var close_storage: [1]u8 = undefined;
    var scenario: Case = .{
        .io = io,
        .server = undefined,
        .eof_seen = .init(&eof_storage),
        .full_closed = .init(&close_storage),
        .full_close = full_close,
    };
    defer scenario.eof_seen.close(io);
    defer scenario.full_closed.close(io);
    var server = address.listen(io, .{}) catch |err| {
        std.debug.print("\nnamed Unix socket bind failed: {s}; live contract not proven\n", .{@errorName(err)});
        return err;
    };
    defer server.deinit(io);
    scenario.server = &server;

    var task = try io.concurrent(Case.serve, .{&scenario});
    defer _ = task.cancel(io) catch {};
    const client = try Io.net.UnixAddress.connect(&address, io);
    var client_open = true;
    defer if (client_open) client.close(io);
    var output: [128]u8 = undefined;
    var writer = client.writer(io, &output);
    try writer.interface.writeAll("request\n");
    try writer.interface.flush();
    try client.shutdown(io, .send);
    _ = try scenario.eof_seen.getOne(io);

    if (full_close) {
        client.close(io);
        client_open = false;
        try scenario.full_closed.putOne(io, 1);
    } else {
        var input: [128]u8 = undefined;
        var reader = client.reader(io, &input);
        var response: ["delayed response\n".len]u8 = undefined;
        try reader.interface.readSliceAll(&response);
        try std.testing.expectEqualStrings("delayed response\n", &response);
    }
    try task.await(io);
    return scenario.hup;
}

fn runCases(io: Io, half: Io.net.UnixAddress, full: Io.net.UnixAddress, result: *Observation) !void {
    result.half = try exchange(io, half, false);
    result.full = try exchange(io, full, true);
}

fn timeout(io: Io) Io.Cancelable!void {
    try io.sleep(.fromSeconds(5), .awake);
}

test "named Unix request EOF permits delayed response and distinguishes full close" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos)
        return error.UnsupportedPlatform;
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const path = try test_tmp.makeSocketDir(std.testing.allocator, io, "mcp-disconnect");
    defer {
        std.Io.Dir.cwd().deleteTree(io, path) catch {};
        std.testing.allocator.free(path);
    }
    const half_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/half.sock", .{path});
    defer std.testing.allocator.free(half_path);
    const full_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/full.sock", .{path});
    defer std.testing.allocator.free(full_path);
    const half_address = try Io.net.UnixAddress.init(half_path);
    const full_address = try Io.net.UnixAddress.init(full_path);

    const Completion = union(enum) { scenario: anyerror!void, timeout: Io.Cancelable!void };
    var storage: [2]Completion = undefined;
    var tasks = Io.Select(Completion).init(io, &storage);
    defer tasks.cancelDiscard();
    var observation: Observation = .{};
    try tasks.concurrent(.scenario, runCases, .{ io, half_address, full_address, &observation });
    try tasks.concurrent(.timeout, timeout, .{io});
    switch (try tasks.await()) {
        .scenario => |result| try result,
        .timeout => return error.TestTimedOut,
    }
    const result = observation;
    const half_hup = result.half;
    const full_hup = result.full;
    std.debug.print("\nUnix POLL.HUP observation: half-close={any}, full-close={any} ({s})\n", .{
        half_hup, full_hup, @tagName(@import("builtin").os.tag),
    });
    try std.testing.expect(!half_hup);
    try std.testing.expect(full_hup);
}

// Exercise the actual scoped watcher, not just a readiness snapshot. The work
// queue stands in for an upstream operation which has no result available yet.
const connection = @import("command/service/connection.zig");
const LifecycleMode = enum { reply, disconnect, preclosed, cancel, cancel_borrowed };
const Lifecycle = struct {
    io: Io,
    server: *Io.net.Server,
    eof: *Io.Queue(u8),
    start: *Io.Queue(u8),
    watching: *Io.Queue(u8),
    work: *Io.Queue(u8),
    work_canceled: bool = false,
    watch_canceled: bool = false,

    fn pendingWork(self: *Lifecycle) !void {
        _ = self.work.getOne(self.io) catch |err| {
            if (err == error.Canceled) self.work_canceled = true;
            return err;
        };
    }

    fn watch(self: *Lifecycle, peer: Io.net.Stream) !void {
        // Publish entry even if owner cancellation arrives before this task runs.
        try self.watching.putOneUncancelable(self.io, 1);
        connection.waitForFullClose(self.io, peer) catch |err| {
            if (err == error.Canceled) self.watch_canceled = true;
            return err;
        };
    }

    fn serve(self: *Lifecycle) !bool {
        const peer = try self.server.accept(self.io);
        // This defer runs after the task group's defer below: the watcher and
        // upstream work must be joined before the borrowed socket is released.
        defer peer.close(self.io);
        var input: [16]u8 = undefined;
        var vectors = [_][]u8{&input};
        var length: usize = 0;
        while (true) {
            const n = try peer.read(self.io, &vectors);
            if (n == 0) break;
            length += n;
        }
        if (length != "request".len) return error.BadRequest;
        try self.eof.putOne(self.io, 1);
        _ = try self.start.getOne(self.io);

        const Completion = union(enum) { work: anyerror!void, lost: anyerror!void };
        var storage: [2]Completion = undefined;
        var tasks = Io.Select(Completion).init(self.io, &storage);
        defer tasks.cancelDiscard();
        try tasks.concurrent(.work, pendingWork, .{self});
        try tasks.concurrent(.lost, watch, .{ self, peer });
        switch (try tasks.await()) {
            .lost => |result| {
                try result;
                // Finish cancel/join before returning the peer-loss outcome.
                tasks.cancelDiscard();
                return true;
            },
            .work => |result| {
                try result;
                var output: [128]u8 = undefined;
                var writer = peer.writer(self.io, &output);
                try writer.interface.writeAll("delayed response\n");
                try writer.interface.flush();
                // The watcher remains owned through response delivery and is
                // canceled/joined by the defer before the stream is closed.
                return false;
            },
        }
    }
};

fn lifecycle(io: Io, mode: LifecycleMode) !void {
    const allocator = std.testing.allocator;
    const dir = try test_tmp.makeSocketDir(allocator, io, "mcp-disconnect-lifetime");
    defer {
        Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    const path = try std.fmt.allocPrint(allocator, "{s}/peer.sock", .{dir});
    defer allocator.free(path);
    const address = try Io.net.UnixAddress.init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var eof_storage: [1]u8 = undefined;
    var start_storage: [1]u8 = undefined;
    var watching_storage: [1]u8 = undefined;
    var work_storage: [1]u8 = undefined;
    var eof: Io.Queue(u8) = .init(&eof_storage);
    var start: Io.Queue(u8) = .init(&start_storage);
    var watching: Io.Queue(u8) = .init(&watching_storage);
    var work: Io.Queue(u8) = .init(&work_storage);
    defer eof.close(io);
    defer start.close(io);
    defer watching.close(io);
    defer work.close(io);
    var ctx: Lifecycle = .{ .io = io, .server = &server, .eof = &eof, .start = &start, .watching = &watching, .work = &work };
    if (mode == .cancel_borrowed) {
        const client = try address.connect(io);
        defer client.close(io);
        const peer = try server.accept(io);
        defer peer.close(io);
        try client.shutdown(io, .send);
        var input: [128]u8 = undefined;
        var vectors = [_][]u8{&input};
        try std.testing.expectEqual(@as(usize, 0), try peer.read(io, &vectors));
        var watcher = try io.concurrent(Lifecycle.watch, .{ &ctx, peer });
        defer _ = watcher.cancel(io) catch {};
        _ = try watching.getOne(io);
        try std.testing.expectError(error.Canceled, watcher.cancel(io));
        try std.testing.expect(ctx.watch_canceled);

        // Cancellation relinquishes the borrow, not the socket. It must still
        // deliver an exact response, without probe bytes injected by the watcher.
        var output: [128]u8 = undefined;
        var writer = peer.writer(io, &output);
        try writer.interface.writeAll("still usable");
        try writer.interface.flush();
        try peer.shutdown(io, .send);
        var reader = client.reader(io, &input);
        const response = try reader.interface.allocRemaining(allocator, .limited(128));
        defer allocator.free(response);
        try std.testing.expectEqualStrings("still usable", response);
        return;
    }
    var owner = try io.concurrent(Lifecycle.serve, .{&ctx});
    defer _ = owner.cancel(io) catch {};
    const client = try address.connect(io);
    var open = true;
    defer if (open) client.close(io);
    var output: [128]u8 = undefined;
    var writer = client.writer(io, &output);
    try writer.interface.writeAll("request");
    try writer.interface.flush();
    try client.shutdown(io, .send);
    _ = try eof.getOne(io);
    if (mode == .preclosed) {
        client.close(io);
        open = false;
    }
    try start.putOne(io, 1);
    _ = try watching.getOne(io);
    switch (mode) {
        .reply => {
            // Deliberately keep a half-closed peer alive for multiple sampling
            // periods. This is the contract under test, not a startup guess.
            try io.sleep(.fromMilliseconds(100), .awake);
            try work.putOne(io, 1);
            var input: [128]u8 = undefined;
            var reader = client.reader(io, &input);
            var response: ["delayed response\n".len]u8 = undefined;
            try reader.interface.readSliceAll(&response);
            try std.testing.expectEqualStrings("delayed response\n", &response);
            try std.testing.expect(!try owner.await(io));
            try std.testing.expect(ctx.watch_canceled);
            try std.testing.expect(!ctx.work_canceled);
        },
        .disconnect, .preclosed => {
            if (open) {
                client.close(io);
                open = false;
            }
            try std.testing.expect(try owner.await(io));
            try std.testing.expect(ctx.work_canceled);
            try std.testing.expect(!ctx.watch_canceled);
        },
        .cancel => {
            try std.testing.expectError(error.Canceled, owner.cancel(io));
            try std.testing.expect(ctx.work_canceled);
            try std.testing.expect(ctx.watch_canceled);
        },
        .cancel_borrowed => unreachable,
    }
}

fn boundedLifecycle(mode: LifecycleMode) !void {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const Completion = union(enum) { scenario: anyerror!void, timeout: Io.Cancelable!void };
    var storage: [2]Completion = undefined;
    var tasks = Io.Select(Completion).init(io, &storage);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.scenario, lifecycle, .{ io, mode });
    try tasks.concurrent(.timeout, timeout, .{io});
    switch (try tasks.await()) {
        .scenario => |result| try result,
        .timeout => return error.TestTimedOut,
    }
}

test "scoped full-close watcher preserves half-close through delayed response and joins on completion" {
    try boundedLifecycle(.reply);
}

test "scoped full-close watcher cancels and joins outstanding work after client loss" {
    try boundedLifecycle(.disconnect);
}

test "scoped full-close watcher observes a client already closed before registration" {
    try boundedLifecycle(.preclosed);
}

test "canceling request owner joins its full-close watcher and pending work" {
    try boundedLifecycle(.cancel);
}

test "canceling full-close watcher preserves borrowed socket and injects no bytes" {
    try boundedLifecycle(.cancel_borrowed);
}
