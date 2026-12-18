//! Protocol-blind service CLI contracts, driven entirely by Zig fixtures.
const std = @import("std");
const config = @import("config.zig");
const options = @import("test_options");

test "service send CLI preserves streaming, EOF, diagnostics, interruption, and status" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const root = try @import("test_tmp.zig").make(allocator, io, "service-cli");
    defer {
        std.Io.Dir.cwd().deleteTree(io, root) catch {};
        allocator.free(root);
    }
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    try env.put("M8_CALL_ID", "service-cli-test");
    try env.put(config.dirs_var, "");
    try env.put(config.user_root_var, "");
    try env.put(config.data_root_var, "");
    const large_input = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(large_input);
    @memset(large_input, 'i');
    const large_stdout = try allocator.alloc(u8, 128 * 1024);
    defer allocator.free(large_stdout);
    @memset(large_stdout, 'o');
    const large_stderr = try allocator.alloc(u8, 128 * 1024);
    defer allocator.free(large_stderr);
    @memset(large_stderr, 'e');
    const duplex_stdout = try std.mem.concat(allocator, u8, &.{ large_stdout, "\n65536\n" });
    defer allocator.free(duplex_stdout);
    const Case = struct { args: []const []const u8, out: []const u8, err: []const u8 = "", status: u8 = 0 };
    const cases = [_]Case{
        .{ .args = &.{ "", "--", options.fixture, "empty" }, .out = "stdout-after-eof", .err = "stderr-after-eof" },
        .{ .args = &.{ "--", options.fixture, "empty" }, .out = "stdout-after-eof", .err = "stderr-after-eof" },
        .{ .args = &.{ "--", "--", options.fixture, "echo" }, .out = "--" },
        .{ .args = &.{ "verbatim\ncafé", "--", options.fixture, "echo" }, .out = "verbatim\ncafé" },
        .{ .args = &.{ "", "--", options.fixture, "failure" }, .out = "", .err = "diagnostic", .status = 23 },
        .{ .args = &.{ "", "--", options.fixture, "terminate" }, .out = "", .status = 143 },
        .{ .args = &.{ "literal", "--", options.fixture, "interrupt-parent" }, .out = "", .status = 130 },
        .{ .args = &.{ "", "--", options.fixture, "interrupt-after-eof" }, .out = "", .status = 130 },
        .{ .args = &.{ large_input, "--", options.fixture, "duplex" }, .out = duplex_stdout, .err = large_stderr },
        .{ .args = &.{ "input", "--", options.fixture, "stdout-first" }, .out = "", .err = large_stderr },
        .{ .args = &.{ "input", "--", options.fixture, "stderr-first" }, .out = large_stdout },
        .{ .args = &.{ large_input, "--", options.fixture, "reject-diagnostics" }, .out = "stdout-after-refusal", .err = large_stderr, .status = 23 },
    };
    for (cases) |case| {
        const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ options.launcher, "service", "send" }, case.args });
        defer allocator.free(argv);
        const result = try std.process.run(allocator, io, .{
            .argv = argv,
            .environ_map = &env,
            .stdout_limit = .limited(256 * 1024),
            .stderr_limit = .limited(256 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case.status }, result.term);
        try std.testing.expectEqualStrings(case.out, result.stdout);
        try std.testing.expectEqualStrings(case.err, result.stderr);
    }
}
