//! Focused concurrent MCP I/O contracts, also runnable independently of the
//! complete project suite. Production and both test roots enable concurrency.
const std = @import("std");

comptime {
    _ = @import("mcp_process_test.zig");
    _ = @import("command/mcp/http_request.zig");
}
const Io = std.Io;

const Message = union(enum) { result: u32, unused: u8 };
const DeadlineEvent = union(enum) { expired: u8, canceled: u8 };

const Scenario = struct {
    io: Io,
    input: *Io.Queue(u32),
    entered: *Io.Queue(u8),
    canceled: std.atomic.Value(bool),

    fn blocked(self: *Scenario) Io.Cancelable!void {
        self.entered.putOne(self.io, 1) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => unreachable,
        };
        _ = self.input.getOne(self.io) catch |err| switch (err) {
            error.Canceled => {
                self.canceled.store(true, .release);
                return error.Canceled;
            },
            error.Closed => unreachable,
        };
    }

    fn deliver(io: Io, output: *Io.Queue(Message)) Io.Cancelable!void {
        output.putOne(io, .{ .result = 0x5eed }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => unreachable,
        };
    }

    fn deadline(io: Io, duration: Io.Duration) DeadlineEvent {
        io.sleep(duration, .awake) catch |err| return switch (err) {
            error.Canceled => .{ .canceled = 1 },
        };
        return .{ .expired = 1 };
    }

    fn waitForResult(io: Io, output: *Io.Queue(Message)) Message {
        return output.getOne(io) catch |err| switch (err) {
            error.Canceled => .{ .unused = 0 },
            error.Closed => .{ .unused = 0 },
        };
    }
};

test "Threaded queue ownership: independent result, isolated blocked-task cancellation, deadline" {
    var threaded = Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var input_storage: [1]u32 = undefined;
    var entered_storage: [1]u8 = undefined;
    var output_storage: [1]Message = undefined;
    var input = Io.Queue(u32).init(&input_storage);
    var entered = Io.Queue(u8).init(&entered_storage);
    var output = Io.Queue(Message).init(&output_storage);
    defer input.close(io);
    defer entered.close(io);
    defer output.close(io);
    var scenario: Scenario = .{ .io = io, .input = &input, .entered = &entered, .canceled = .init(false) };
    var slow_group: Io.Group = .init;
    defer slow_group.cancel(io);
    var fast_group: Io.Group = .init;
    defer fast_group.cancel(io);

    try slow_group.concurrent(io, Scenario.blocked, .{&scenario});
    _ = try entered.getOne(io);
    try fast_group.concurrent(io, Scenario.deliver, .{ io, &output });
    const message = try output.getOne(io);
    switch (message) {
        .result => |value| try std.testing.expectEqual(@as(u32, 0x5eed), value),
        .unused => return error.UnexpectedQueueMessage,
    }
    try fast_group.await(io);

    slow_group.cancel(io);
    try slow_group.await(io);
    try std.testing.expect(scenario.canceled.load(.acquire));

    const TimeoutResult = union(enum) { deadline: DeadlineEvent, response: Message };
    var timeout_storage: [2]TimeoutResult = undefined;
    var deadline = Io.Select(TimeoutResult).init(io, &timeout_storage);
    defer deadline.cancelDiscard();
    try deadline.concurrent(.response, Scenario.waitForResult, .{ io, &output });
    try deadline.concurrent(.deadline, Scenario.deadline, .{ io, .{ .nanoseconds = 20 * std.time.ns_per_ms } });
    const winner = try deadline.await();
    switch (winner) {
        .deadline => |event| switch (event) {
            .expired => |value| try std.testing.expectEqual(@as(u8, 1), value),
            .canceled => return error.DeadlineCanceledUnexpectedly,
        },
        .response => return error.ResponseWonBeforeDeadline,
    }
}
