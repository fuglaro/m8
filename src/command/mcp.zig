//! MCP adapters are ordinary commands; the harness and service relay stay protocol-blind.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../api.zig");
const client = @import("mcp/client.zig");
const broker = @import("mcp/broker.zig");

pub const command_name = "mcp";

pub const command: api.Command = .{
    .name = command_name,
    .summary = "compose MCP sessions, requests, and tools",
    .takes = .nothing,
    .run = run,
    .help = help,
};

fn run(ctx: api.Ctx) !u8 {
    if (ctx.args.len == 0) {
        try help(ctx, ctx.err);
        return 2;
    }
    if (std.mem.eql(u8, ctx.args[0], "stdio") or std.mem.eql(u8, ctx.args[0], "stream")) {
        return (if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .aarch64)
            @call(.never_inline, broker.run, .{ ctx, ctx.args })
        else
            broker.run(ctx, ctx.args)) catch |err| {
            try ctx.err.print("m8 mcp: {s}\n", .{@errorName(err)});
            return 1;
        };
    }
    return client.run(ctx, ctx.args);
}

fn help(_: api.Ctx, w: *std.Io.Writer) !void {
    try w.writeAll(
        \\  m8 mcp stdio -- SERVER [ARGS...]
        \\  m8 mcp stream
        \\  m8 mcp request METHOD [PARAMETERS...] -- CONNECTION [ARGS...]
        \\  m8 mcp tool-list -- CONNECTION [ARGS...]
        \\  m8 mcp tool-details [TOOL] [--m8] -- CONNECTION [ARGS...]
        \\  m8 mcp tool-call TOOL [ARGUMENTS...] -- CONNECTION [ARGS...]
        \\
        \\stdio and stream are service commands: read a Unix socket path on stdin,
        \\own one upstream MCP session, and serve local requests. Normally launch via
        \\m8 service connect NAME INSTANCE -- m8 mcp stdio -- SERVER.
        \\Supported protocol: 2025-03-26. Roots are fixed from absolute M8_MOB_DIR
        \\and TMPDIR at startup; roots describe scope, not confinement.
        \\
        \\stream reads M8_MCP_url (required), M8_MCP_token (optional Bearer token),
        \\and M8_MCP_timeout (optional seconds, default 30). Each environment value
        \\is a JSON argv vector for a command whose stdout supplies that setting.
        \\HTTP uses curl by default; -Dno-curl-dep=true selects stdlib HTTP.
        \\
        \\request accepts --params JSON and repeated --param KEY.SUBKEY JSON.
        \\tool-call accepts --arguments JSON and --argument KEY.SUBKEY JSON.
        \\Updates apply in option order. Values are JSON, including quoted strings.
        \\A value of - reads one JSON line from stdin, in option order.
        \\CONNECTION is run directly with a single JSON-RPC request on stdin.
        \\request prints result JSON, and fails on command or JSON-RPC errors.
        \\
        \\tool-list follows pagination. tool-details preserves advertised schemas;
        \\--m8 emits ordinary toolbox definitions, not automatic registration.
        \\tool-call writes m8 records and fails for isError:true while retaining
        \\returned content. Compose it with m8 call --no-wrap.
        \\
        \\No OAuth login, native resource helpers, or automatic replay of calls.
        \\See docs/mcp.md for configuration and resource composition.
        \\
    );
}
