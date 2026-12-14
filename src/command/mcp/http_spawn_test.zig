//! Regression for piped subprocesses inside detached HTTP workers.
//! Worker standard descriptors must stay occupied during child pipe setup.
const std = @import("std");
const driver = @import("http_driver.zig");
const Invocation = @import("../../command_input_test.zig").Invocation;

const Config = struct { timeout: u32 = 2 };
const Reply = struct { body: []const u8, session: ?[]const u8 = null, protocol: ?[]const u8 = null };

fn spawnExchange(ctx: anytype, _: Config, payload: []const u8, _: ?[]const u8, _: ?[]const u8) !Reply {
    // Deliberately match curl's process setup: child stdin/stdout are pipes,
    // and stderr is ignored. cat echoes the written request back to us.
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ "/bin/cat" },
        .environ_map = ctx.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(ctx.io);
    try child.stdin.?.writeStreamingAll(ctx.io, payload);
    child.stdin.?.close(ctx.io);
    child.stdin = null;
    var storage: [1024]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(ctx.io, &storage);
    const echoed = try reader.interface.allocRemaining(ctx.arena, .limited(payload.len + 1));
    if (!std.mem.eql(u8, echoed, payload)) return error.SubprocessPipeRoundTripFailed;
    return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"spawn-test\"}}" };
}

test "HTTP worker can spawn a piped subprocess without descriptor collisions" {
    var invocation = try Invocation.init();
    defer invocation.deinit();
    var input_pipe: [2]c_int = undefined;
    var output_pipe: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&input_pipe));
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&output_pipe));
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        _ = std.c.close(input_pipe[1]);
        _ = std.c.close(output_pipe[0]);
        if (std.c.dup2(input_pipe[0], 0) < 0 or std.c.dup2(output_pipe[1], 1) < 0) std.c._exit(90);
        const status = driver.run(invocation.ctx(&.{}, null), Config{}, spawnExchange) catch std.c._exit(91);
        std.c._exit(status);
    }
    _ = std.c.close(input_pipe[0]);
    _ = std.c.close(output_pipe[1]);
    const request = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{}}\n";
    var at: usize = 0;
    while (at < request.len) {
        const n = std.c.write(input_pipe[1], request[at..].ptr, request.len - at);
        if (n <= 0) return error.WriteFailed;
        at += @intCast(n);
    }
    _ = std.c.close(input_pipe[1]);
    var response: std.ArrayList(u8) = .empty;
    defer response.deinit(std.testing.allocator);
    var chunk: [1024]u8 = undefined;
    while (true) {
        const n = std.c.read(output_pipe[0], &chunk, chunk.len);
        if (n == 0) break;
        if (n < 0) return error.ReadFailed;
        try response.appendSlice(std.testing.allocator, chunk[0..@intCast(n)]);
    }
    _ = std.c.close(output_pipe[0]);
    var status: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    try std.testing.expectEqual(@as(c_int, 0), status);
    try std.testing.expect(std.mem.indexOf(u8, response.items, "\"id\":0,\"result\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, response.items, "spawn-test") != null);
}
