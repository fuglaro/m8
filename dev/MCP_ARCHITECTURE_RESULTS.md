# MCP/service architecture repair: implementation and acceptance record

Status and remaining work: [GAPS.md](GAPS.md). This record describes the
implemented HTTP architecture and the scope of available verification.

## Current HTTP model: shared owner, build-selected exchanges

Both backends now use `http_session.zig` for local clients, initialization,
server replies, recovery without replay and shutdown. `http_response.zig` owns
JSON/SSE policy. Curl remains default (`http_exchange.zig`); the build flag
selects `http_native.zig`, using `std.http.Client`, standard TLS and a narrow
`std.Io` continuation adapter. No external dependency or OS thread was added.
Native stacks are finite and guard-protected; both exchange types use the same
owner readiness/deadline loop. Native DNS remains startup-pinned with synchronous
startup DNS/CA work; live refresh and startup-timeout policy remain outstanding.

Deleted: `http_legacy.zig`, `http_driver.zig`, both private HTTP subprocess modes,
and their worker-specific test machinery. The temporary implementation proof
was removed. `tests/mcp_http_native.py` drives the actual native backend via a
small test-only client. `src/mcp_http_owner_test.zig` exercises the public HTTP
owner, CLI composition, recovery and shutdown paths with inline Zig peers.
Persistent stdio and HTTP adapters share broker-owned JSON-RPC replies and
local roots; file URI escaping uses `std.Uri`. HTTP-specific parsing remains
shared between the two exchange backends. No binary-size/performance claim.

## Verification evidence

- The integrated code was compile-checked in both build selections, including
  complete Zig suite artifacts and the production-adapter probe for
  aarch64/x86_64 macOS and Linux. Python/shell syntax was checked.
- The user reports the native runtime rerun after the ARM64 continuation fix
  is fine. The earlier crash is resolved, not awaiting another rerun.
- This report does not enumerate a full cross-platform acceptance matrix.
- Earlier worker-model test counts, sandbox bind failures and size measurements
  do not describe this integrated source. See git history for those checkpoints;
  no current binary-size or performance result is established by them.
