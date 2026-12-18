//! Bounded-lifetime duplex exchange with an already-spawned child.
//! The caller retains process and process-group ownership. The allocator is used
//! only by the calling task after all I/O tasks have joined; worker buffers use
//! independent page-allocator storage and never touch caller-owned arenas.
const std = @import("std");

pub const Result = struct {
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Result, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

const Completion = union(enum) {
    input: anyerror!void,
    stdout: anyerror![]u8,
    stderr: anyerror![]u8,
};

const RelayCompletion = union(enum) {
    input: anyerror!bool,
    stdout: anyerror!void,
    stderr: anyerror!void,
};

pub const RelayInput = union(enum) {
    bytes: []const u8,
    file: std.Io.File,
};

const RelayWriteContext = struct { io: std.Io, source: RelayInput, destination: std.Io.File };

fn relayInput(ctx: RelayWriteContext) anyerror!bool {
    var buffer: [16 * 1024]u8 = undefined;
    switch (ctx.source) {
        .bytes => |bytes| {
            ctx.destination.writeStreamingAll(ctx.io, bytes) catch |err| switch (err) {
                error.BrokenPipe => return true,
                else => return err,
            };
        },
        .file => |file| while (true) {
            const n = file.readStreaming(ctx.io, &.{&buffer}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) break;
            ctx.destination.writeStreamingAll(ctx.io, buffer[0..n]) catch |err| switch (err) {
                error.BrokenPipe => return true,
                else => return err,
            };
        },
    }
    return false;
}

const RelayReadContext = struct { io: std.Io, source: std.Io.File, destination: std.Io.File };

fn relayOutput(ctx: RelayReadContext) anyerror!void {
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const n = ctx.source.readStreaming(ctx.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        if (n == 0) return;
        ctx.destination.writeStreamingAll(ctx.io, buffer[0..n]) catch |err| switch (err) {
            error.BrokenPipe => return error.WriteFailed,
            else => return err,
        };
    }
}

/// Stream borrowed input into the child's stdin while independently forwarding
/// both child output pipes. Child pipe ownership is transferred; process
/// identity and waiting remain with the caller.
pub fn relay(io: std.Io, child: *std.process.Child, input: RelayInput, output: std.Io.File, diagnostics: std.Io.File) !bool {
    const stdin = child.stdin orelse return error.MissingPipe;
    const stdout = child.stdout orelse return error.MissingPipe;
    const stderr = child.stderr orelse return error.MissingPipe;
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;

    var input_open = true;
    defer if (input_open) stdin.close(io);
    defer stdout.close(io);
    defer stderr.close(io);

    var completions: [3]RelayCompletion = undefined;
    var select = std.Io.Select(RelayCompletion).init(io, &completions);
    defer select.cancelDiscard();

    try select.concurrent(.input, relayInput, .{RelayWriteContext{ .io = io, .source = input, .destination = stdin }});
    try select.concurrent(.stdout, relayOutput, .{RelayReadContext{ .io = io, .source = stdout, .destination = output }});
    try select.concurrent(.stderr, relayOutput, .{RelayReadContext{ .io = io, .source = stderr, .destination = diagnostics }});

    var remaining: usize = 3;
    var rejected = false;
    while (remaining != 0) {
        const completion = try select.await();
        remaining -= 1;
        switch (completion) {
            .input => |result| {
                rejected = try result;
                stdin.close(io);
                input_open = false;
            },
            .stdout => |result| try result,
            .stderr => |result| try result,
        }
    }
    return rejected;
}

pub const Options = struct {
    input: []const u8,
    stdout_limit: usize = 64 * 1024 * 1024,
    stderr_limit: usize = 64 * 1024 * 1024,
};

const ReadContext = struct { io: std.Io, file: std.Io.File, limit: usize };

fn drain(ctx: ReadContext) anyerror![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(std.heap.page_allocator);
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const n = ctx.file.readStreaming(ctx.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        if (n > ctx.limit - bytes.items.len) return error.OutputLimitExceeded;
        try bytes.appendSlice(std.heap.page_allocator, buffer[0..n]);
    }
    return bytes.toOwnedSlice(std.heap.page_allocator);
}

const WriteContext = struct { io: std.Io, file: std.Io.File, bytes: []const u8 };

fn feed(ctx: WriteContext) anyerror!void {
    try ctx.file.writeStreamingAll(ctx.io, ctx.bytes);
}

fn release(completion: Completion) void {
    switch (completion) {
        .stdout, .stderr => |result| if (result) |slice| std.heap.page_allocator.free(slice) else |_| {},
        .input => {},
    }
}

/// Writes all input while draining both output pipes concurrently, then closes
/// all three child-side pipes. Returned slices are owned by `allocator`.
pub fn exchange(allocator: std.mem.Allocator, io: std.Io, child: *std.process.Child, options: Options) !Result {
    const stdin = child.stdin orelse return error.MissingPipe;
    const stdout = child.stdout orelse return error.MissingPipe;
    const stderr = child.stderr orelse return error.MissingPipe;

    // Transfer the pipe handles only after validating the complete set. The
    // caller still owns the child itself and must kill/reap it on failure.
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    var input_open = true;
    defer if (input_open) stdin.close(io);
    defer stdout.close(io);
    defer stderr.close(io);

    var completions: [3]Completion = undefined;
    var select = std.Io.Select(Completion).init(io, &completions);
    // Join before closing handles or ending the input's borrowed lifetime.
    defer while (select.cancel()) |completion| release(completion);

    try select.concurrent(.input, feed, .{WriteContext{ .io = io, .file = stdin, .bytes = options.input }});
    try select.concurrent(.stdout, drain, .{ReadContext{ .io = io, .file = stdout, .limit = options.stdout_limit }});
    try select.concurrent(.stderr, drain, .{ReadContext{ .io = io, .file = stderr, .limit = options.stderr_limit }});

    var out: ?[]u8 = null;
    var err: ?[]u8 = null;
    defer if (out) |slice| std.heap.page_allocator.free(slice);
    defer if (err) |slice| std.heap.page_allocator.free(slice);
    var remaining: usize = 3;
    while (remaining != 0) {
        const completion = try select.await();
        remaining -= 1;
        switch (completion) {
            .input => |result| {
                try result;
                stdin.close(io);
                input_open = false;
            },
            .stdout => |result| out = try result,
            .stderr => |result| err = try result,
        }
    }
    // Every completion is consumed; settle the task wrappers as well before
    // touching the caller's allocator (which may be an unsynchronized arena).
    select.cancelDiscard();
    const output = try allocator.dupe(u8, out.?);
    errdefer allocator.free(output);
    return .{
        .stdout = output,
        .stderr = try allocator.dupe(u8, err.?),
    };
}

/// Wait after pipe ownership has been transferred out of Child. A canceled
/// POSIX Child.wait in Zig 0.17.1 clears its value without successfully reaping.
/// Give that operation a local wait view: only success consumes the owner's
/// identity. Cancellation leaves a valid Child for subsequent cleanup.
/// Do not wait/kill or mutate `child` concurrently with this function.
pub fn wait(io: std.Io, child: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
    std.debug.assert(child.stdin == null and child.stdout == null and child.stderr == null);
    var waiting = child.*;
    const term = try waiting.wait(io);
    child.id = null;
    child.resource_usage_statistics = waiting.resource_usage_statistics;
    return term;
}
