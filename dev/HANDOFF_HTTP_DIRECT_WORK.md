# HTTP direct/native integration — checkpoint handoff

Status and remaining work: [GAPS.md](GAPS.md). This file retains implementation
constraints for continuing HTTP work, not a separate progress report.

## User agreement
Keep curl default. Single-threaded owner, no threads or external dependency.
User approved focused std.Io + std.http.Client adapter, then reported the isolated
HTTP/TLS/overlap/cancellation proof works after fixing shared payload mutation.
User authorized continuing with integration and removal of the old architecture.
Index must stay untouched; compile only, user executes tests.

## Implemented
- `http_session.zig`: one local socket/session owner for both build selections.
- `http_exchange.zig`: direct curl pipe exchange (default).
- `http_native.zig`: std.http.Client/stdlib TLS over three narrow Io hooks.
  Socket waits and semantic metadata/body checkpoints yield to the same owner.
  No generic runtime or worker thread. Writes use partial native sends to handle
  socket resets safely; reads use standard nonblocking file operations.
- `http_response.zig`: shared bounded status/session/JSON/SSE response policy.
- `http_fiber.zig`: stdlib context switch, tiny x86_64/aarch64 entry bootstrap,
  bounded 1MiB mappings with guard pages. Cancellation unwinds before unmapping.
- Deleted http_legacy/http_driver, both private HTTP modes and worker-specific
  tests. Removed all three temporary dev/http_native_proof/fiber files.
- Actual-backend regression: `zig build mcp-http-native-probe -Dsmall=true`, then
  user runs `python3 tests/mcp_http_native.py zig-out/bin/mcp-http-native-probe`.
  Acceptance matrix includes this and shared MCP tests across both build flags.

## Important details
- sendBodyComplete takes mutable writer storage and can shift it on partial
  writes: NEVER constCast shared request payload. Each native exchange uses
  sendBodyUnflushed with private scratch then writeAll immutable bytes.
- Native runtime/Exchange must remain at stable addresses after initialization.
- Shared initialization headers publish before nested SSE replies. fd=-1 native
  checkpoint is runnable, not an idle socket; poll timeout must be zero for it.
- Native DNS is startup-resolved and pinned until restart; startup DNS/CA I/O is
  synchronous and not bounded by serving timeout. Live refresh/startup policy
  remains unresolved and explicitly documented. No hidden helper threads.
- 64 clients/80 exchanges, 64MiB frame/response, 256MiB arena+stack turn budget;
  standard HTTP/TLS heap allocations are additional, not an RSS guarantee.
- No replay on 404; shared profile cache rejects changed version/capabilities.
- Native bootstrap supports x86_64/aarch64 Linux/macOS; curl stays default.

## ARM64 continuation constraint
User's first integrated native test SIGSEGV (macOS arm64 ReleaseSmall). Crash
report UUID matched actual binary. At offset0x2ec8 Exchange.advance's active=null
write, Exchange pointer had been saved in LR around inlined stdcontextswitch;
after resume LR held a code address and dereference loaded instruction bytes.
Fixed all3switchsites with one noinline wrapper retaining its frame via
std.mem.doNotOptimizeAway(@frameAddress()). Noinline alone was NOT sufficient:
leaf wrapper omitted LRsave. Actual installed ReleaseSmall binary now has normal
call boundary and stack saves/restores of callee-saved regs+FP/LR. Added purefiber
alternation regression covers live locals across switches.
Do not remove the frame anchor as cosmetic; it is required for verified ABI.
