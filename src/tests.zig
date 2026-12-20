//! Root module for the complete project test suite.

comptime {
    _ = @import("storage_process_test.zig");
    _ = @import("command/service/tests/cli_test.zig");
    _ = @import("command/service/tests/disconnect_test.zig");
    _ = @import("command/service/tests/process_io_test.zig");
    _ = @import("command/service/tests/socket_io_test.zig");
    _ = @import("command/mcp/tests/http_io_test.zig");
    _ = @import("command/mcp/tests/http_owner_test.zig");
    _ = @import("command/mcp/tests/protocol_cli_test.zig");
    _ = @import("command/mcp/tests/resource_test.zig");
    _ = @import("command/mcp/tests/stdio_owner_test.zig");
    _ = @import("command/mcp/tests/tls_io_test.zig");
    _ = @import("command/mcp/http_request.zig");
    _ = @import("main.zig");
    _ = @import("m8/sigil.zig");
    _ = @import("m8/markdown.zig");
    _ = @import("m8/highlight.zig");
    _ = @import("m8/doc.zig");
    _ = @import("m8/model.zig");
    _ = @import("session.zig");
    _ = @import("sandbox.zig");
    _ = @import("sandbox_linux.zig");
    _ = @import("toolbox.zig");
    _ = @import("shield.zig");
    _ = @import("provider.zig");
    _ = @import("agent.zig");
    _ = @import("ledger.zig");
    _ = @import("assembly.zig");
    _ = @import("codec.zig");
    _ = @import("config.zig");
    _ = @import("command.zig");
    _ = @import("command/service/process.zig");
    _ = @import("command/mcp/client.zig");
    _ = @import("command/mcp/params.zig");
    _ = @import("command/mcp/tools.zig");
    _ = @import("command/mcp/broker.zig");
    _ = @import("command/mcp/stdio.zig");
    _ = @import("command/mcp/http_session.zig");
    _ = @import("command/mcp/http_exchange.zig");
    _ = @import("command/mcp/http_response.zig");
    _ = @import("launch.zig");
    _ = @import("address.zig");
    _ = @import("keeping.zig");
    _ = @import("link.zig");
    _ = @import("zmachine/zmachine.zig");
}
