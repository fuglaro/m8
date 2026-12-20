//! Exercise the production full-close watcher over a named Unix stream.
const std = @import("std");
const Io = std.Io;
const test_tmp = @import("../../../testing/test_tmp.zig");
const connection = @import("../connection.zig");

fn timeout(io: Io) Io.Cancelable!void {
    try io.sleep(.fromSeconds(5), .awake);
}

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
