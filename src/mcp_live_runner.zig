//! Private process-level deadline for live tests. In-task cancellation is one
//! of the behaviors being tested, so it cannot also be the last-resort timeout.
const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedTestExecutable;
    const result = std.process.run(init.gpa, init.io, .{
        .argv = args[1..],
        .timeout = .{ .deadline = .fromNow(init.io, .{ .raw = .fromSeconds(15), .clock = .awake }) },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    }) catch |err| {
        std.debug.print("live test subprocess failed: {s}; any started subprocess was terminated and reaped\n", .{@errorName(err)});
        return 1;
    };
    defer init.gpa.free(result.stdout);
    defer init.gpa.free(result.stderr);
    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
    try std.Io.File.stderr().writeStreamingAll(init.io, result.stderr);
    switch (result.term) {
        .exited => |code| return if (code == 0) 0 else 1,
        else => {
            std.debug.print("live test subprocess terminated: {any}\n", .{result.term});
            return 1;
        },
    }
}
