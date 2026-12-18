//! Cold application-runtime cancellation proof. A child-process deadline is
//! independent of the nested cancel/join behavior being tested.
const std = @import("std");
const fixture = @import("test_options").fixture;

test "cold application init.io nested cancellation settles and releases its group" {
    // TODO(dev/IDEAS.md): remove after updating Zig with upstream 0aab22eb30a9.
    // SafeAllocator stack capture can consume cancellation on macOS.
    if (@import("builtin").os.tag == .macos and
        @as(std.heap.SafeAllocator.Options, .{}).stack_trace_frames != 0)
        return error.SkipZigTest;

    const io = std.testing.io;
    // Fresh processes matter: warm debug-info/allocator state can hide swallowed
    // cancellation during SafeAllocator stack capture (upstream 0aab22eb30a9).
    for (0..8) |attempt| {
        const result = std.process.run(std.testing.allocator, io, .{
            .argv = &.{ fixture, "runtime-nested-cancel" },
            .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake }) },
            .stdout_limit = .limited(1024),
            .stderr_limit = .limited(4096),
        }) catch |err| {
            std.debug.print("\ncold nested cancellation attempt {d}/8: {s}; child terminated and reaped\n", .{ attempt + 1, @errorName(err) });
            return err;
        };
        defer std.testing.allocator.free(result.stdout);
        defer std.testing.allocator.free(result.stderr);
        if (result.stderr.len != 0) std.debug.print("\nfixture stderr: {s}\n", .{result.stderr});
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expectEqualStrings("nested-cancel-ok", result.stdout);
    }
}
