//! `secure-shield` — combine the space-separated restriction names in its
//! first argument into one sandbox profile, then run the wrapped command.

const std = @import("std");
const builtin = @import("builtin");
const api = @import("../api.zig");
const sandbox = @import("../sandbox.zig");
const linux = @import("../sandbox_linux.zig");
const wrapping = @import("shield/wrapping.zig");
const Ctx = api.Ctx;

pub const command: api.Command = .{
    .name = "secure-shield",
    .summary = "run it inside the sandbox profile, with restrictions applied",
    .takes = .nothing,
    .run = run,
    .help = page,
};

fn run(handed: Ctx) !u8 {
    const ctx = api.transportContext(handed);
    const w = try wrapping.cut(ctx.args);

    var names: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, w.name, " \t");
    while (it.next()) |name| try names.append(ctx.arena, name);
    if (names.items.len == 0) return wrapping.Error.UnknownRestriction;

    // A name with no line in the profile is refused. Not understanding what
    // was asked for is never a reason to apply less than was asked for.
    for (names.items) |n| if (sandbox.find(n) == null) {
        try ctx.err.print("m8 secure-shield: no restriction named '{s}'\n", .{n});
        return wrapping.Error.UnknownRestriction;
    };

    // The mob's scratch, which m8 made before the tool was launched. Run
    // straight from a shell there is no mob and nothing made one, so this
    // makes its own rather than refusing.
    var tmp = ctx.env.get("TMPDIR") orelse "";
    var made = false;

    if (builtin.os.tag != .macos and builtin.os.tag != .linux) {
        try ctx.err.writeAll("m8 secure-shield: needs macOS sandbox-exec or Linux Bubblewrap (bwrap)\n");
        return wrapping.Error.Unsupported;
    }
    if (tmp.len == 0) {
        tmp = try sandbox.makeTmp(ctx.arena, ctx.io, ctx.env);
        made = true;
    }
    const full = if (builtin.os.tag == .linux)
        linux.exec(ctx.arena, ctx.io, ctx.env, w.argv, names.items, tmp) catch |err| {
            if (err == error.UnsupportedRestriction)
                try ctx.err.writeAll("m8 secure-shield: Linux bwrap does not support airgap, no-loop or no-edit-m8-st8\n");
            return err;
        }
    else
        try sandbox.exec(ctx.arena, ctx.io, ctx.env, w.argv, names.items, tmp);

    var environ: ?*const std.process.Environ.Map = null;
    if (made)
        environ = try api.childEnvironment(ctx.arena, ctx, &.{.{ .key = "TMPDIR", .value = tmp }});
    return wrapping.through(ctx, full, environ);
}

fn page(ctx: Ctx, out: *std.Io.Writer) !void {
    _ = ctx;
    try out.writeAll(
        \\  m8 secure-shield "RESTRICTIONS" CMD [ARGS ...]
        \\
        \\Run CMD in the native sandbox with the named restrictions combined
        \\into one profile. RESTRICTIONS must be one argument containing one
        \\or more space-separated names. Unknown names are rejected.
        \\
        \\EXAMPLE:
        \\
        \\  m8 secure-shield "private contain-writes" bash -c 'ls'
        \\
        \\DOCUMENT ACTIVATION:
        \\
        \\  ▐ 🛡️:secure
        \\  │ `m8` `secure-shield`
        \\  ▐ 🛡️:secure private contain-writes
        \\
        \\RESTRICTIONS:
        \\
        \\
    );
    // Read from the same table validation uses, so help cannot drift from
    // what secure accepts.
    for (sandbox.all) |r|
        try out.print("  {s: <22} {s}\n", .{ r.name, r.summary });
    try out.writeAll(
        \\
        \\Requires macOS `sandbox-exec` or Linux `bwrap` (Bubblewrap). Linux
        \\supports read/write restrictions and no-edit-git; contain-writes-soft is
        \\equivalent to contain-writes (writable scratch is also mounted at /tmp).
        \\Network restrictions and no-edit-m8-st8 are unsupported on Linux. Unsupported restrictions,
        \\missing backends and unknown names fail closed.
        \\
    );
}

test "secure shield transports M8_CHAT when native sandboxing is available" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var probe = std.process.spawn(std.testing.io, .{
        .argv = &.{ "sandbox-exec", "-p", "(version 1) (allow default)", "/usr/bin/true" },
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    switch (try probe.wait(std.testing.io)) {
        .exited => |code| if (code != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }

    var invocation = try @import("../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    try invocation.env.put("M8_CHAT", ":demo/mathy//job");
    try invocation.env.put("TMPDIR", "/tmp");
    const ctx = invocation.ctx(&.{
        "no-writes",
        "/bin/sh",
        "-c",
        "[ \"${M8_CHAT-unset}\" = ':demo/mathy//job' ]",
    }, null);
    try std.testing.expectEqual(@as(u8, 0), try run(ctx));
}
