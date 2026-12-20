# Roughout: MCP branch consolidation

> **Final acceptance checkpoint (supersedes the historical checkpoints below):**
> The partitioned MCP acceptance matrix passed on macOS and Linux: all 8
> mono/split × curl/stdlib × Debug/ReleaseFast configurations, five independent
> 15-second-bounded invocations per root (400 per platform, 800 total).
> Runtime scope: service-inline (5), service-cli (12), service-cli-lifecycle
> (6), mcp-inline (64), stdio-cli (5), protocol-cli (9), HTTP owner (15), and
> resource (3), plus I/O (38) and live (161 curl / 48 stdlib; stdlib 43 pass /
> 5 skips). macOS Debug/curl reports 158 pass / 3 established allocator skips;
> Fast/curl reports 161 pass. Full non-MCP roots are compile-only, not broad
> runtime acceptance. The Python protocol harness was deleted after approved
> macOS/Linux exit-leader verification (five runs each); branch Python/native
> probes and pump acceptance are retired. The production HTTP exchange now
> checks its absolute deadline before propagating parser errors; configured
> timeout remains unchanged. A test-only 500 ms workaround was reverted after
> review. See [authoritative evidence and retained failures](../docs/mcp.md#acceptance-status).
>
> Everything following this checkpoint is retained as historical execution
> notes; its “next”, “pending”, and incomplete-matrix statements are not current.
> This is an acceptance checkpoint, not a claim that every merge criterion has
> been audited or satisfied.

## Historical checkpoints (superseded)

### Earlier checkpoint: both persistent owners migrated; final cleanup remains

- Production `http_session` now has one protocol state owner consuming typed
  socket, interruption, message and exchange completions. Each client and HTTP
  transfer has a private cancel/join group. Transfer identities and wrapped IDs
  are monotonic, not reusable slot or descriptor identities. Both concrete
  exchange choices are used in production; there is no native/fiber HTTP owner.
- Precompletion server events own their JSON and session-header metadata, allowing
  separate answer POSTs during initialize SSE, before the final result arrives.
  Worker scopes serialize events before terminal completion. Stale events/results
  are disposed rather than routed to reused slots. A session-local thread-safe
  allocator budget retains the existing 256 MiB aggregate cap across arenas,
  queued messages/results and in-flight downstream write copies.
- Fifteen public Zig CLI scenarios in `mcp_http_owner_test.zig` cover status
  failures/recovery, session/header retention, initialization and call-time SSE
  server requests with separate answer POSTs, fragmented matching SSE,
  malformed/wrong-ID replies, timeout/drop without replay, same-ID concurrency,
  slow-reader independence, exact 256 KiB UTF-8 request integrity, and shutdown.
  A composition case runs `mcp request -> service connect -> mcp stream`, overlaps
  two helper calls whose local JSON-RPC IDs are both 1, and checks bearer-auth
  DELETE HTTP 200 on `service stop`.
- All fifteen HTTP owner cases pass five bounded repetitions in macOS/static ARM64
  Linux Debug/ReleaseFast, curl/no-curl: 600 test executions. Full compile-only
  test roots pass in those choices. The Python-free acceptance wrapper compiles
  the configured variants, but only two configuration smoke runs are recorded;
  its full runtime matrix is not claimed.
- Failure evidence remains: an earlier unfiltered ReleaseFast run timed out at
  60 seconds during an unauthorized case and is not acceptance. The filtered
  HTTP owner root uses an independent 15-second runner and its matrix passes.
  The previous macOS Debug/curl root-five timeout also remains historical failure
  evidence, although its cause was not identified in the buffered log.
- Removed the obsolete HTTP native/fiber/disconnect stack, socket/native probe
  products and drivers, HTTP/session/resource Python harnesses, and service
  integration/shell harnesses. The protocol CLI Python script remains pending a
  Zig replacement race fix. Remaining stdio/service native test and pump cleanup
  prevents a final no-Python acceptance claim.
- Production stdio uses the typed task owner, not the removed legacy session
  loop. Initialization and upstream writes now use typed file streaming, and
  production accepts use typed accepted descriptors. Remaining fork/native tests
  still need behavioral replacement. The user has now approved a bounded
  best-effort failure-reply flush: independent typed writers share one absolute
  250 ms window starting on entry, then stalled writers are shut down and joined
  before descriptors close. This uses the duration of the existing process grace;
  it replaces the last native production stdio send/nonblocking mutation.
- Legacy process tests no longer use fork/wait/handwritten session-query bindings;
  detached process outcomes are exercised by spawned service CLI and group-cleanup
  fixtures. Pure signal tests and startup control-pipe refusal remain. A delegate
  accidentally ran the full general suite directly (760 pass/1 skip); those
  unbounded runs are not independent-deadline acceptance. Focused bounded reruns
  of the retained process and related service CLI cases passed in both modes.
- The failure-flush healthy-delivery and deterministic stalled-writer/healthy-peer
  tests each pass five bounded runs in macOS/static ARM64 Linux Debug/Fast; the two
  public stdio cases also pass five runs per mode/platform. A prior real-buffer
  saturation test falsely assumed Linux readiness timeout meant no space for a
  smaller RPC reply. It failed its lower-time assertion and was replaced by a
  test-local cancelable `net_write` gate, not by weakening the timing assertion.
- Next: finish stdio/service legacy test and pump retirement and replace remaining
  branch Python suites with Zig behavioral coverage. This is not final
  no-C/no-Python acceptance.

### Foundation history (Zig 0.17.1; latest checkpoint supersedes earlier status)

- Added stdlib-only task/queue tests and a scoped child-pipe exchange
  (`src/command/service/exchange.zig`), with a private Zig child fixture and
  focused concurrent test root. The helper independently progresses stdin/stdout/
  stderr, limits output, and cancels/joins before releasing pipes/buffers.
- The one-shot MCP client's production pipe loop now uses that exchange and an
  owned child wait, raced against the existing signal wake source. Its subprocess
  fixtures use Zig rather than shell/head/tr/sed, retaining public assertions.
- Service `send` waiting now uses the same ownership-preserving wait plus signal
  task. Group cleanup uses cancellation-protected graceful phases and standard
  child reaping, not native nonblocking `waitpid`. New tests cover status/pipes,
  both interruption phases, an owner reaping its descendant, and cleanup despite
  owner cancellation. Production `service send` now also uses a scoped fixed-
  buffer child relay, not the old nonblocking/Batch pump: independent directions,
  borrowed stdin/stdout/stderr, input-rejection draining, fail-fast broken output,
  and joined interruption cleanup. Twelve real-CLI cases cover literal/empty/
  stdin EOF, diagnostics/status including input refusal, both interruption phases,
  large duplex output, and either output ending first. Signal installation, the
  socket connector and detached supervisor use typed operations described below;
  remaining legacy process tests still need behavioral replacement.
- Added the ordinary stdlib HTTP exchange candidate `mcp/http_request.zig`:
  per-task client/TLS ownership, shared `Reply` parsing, absolute deadline,
  no redirects/replay, pre-completion owned server events, and joined cleanup.
  Pure `envelope.zig` removes the response parser's broker/transport import cycle.
  The focused root now runs 32 portable tests including allocation/queue cleanup
  and six streaming relay tests (exact binary payloads, borrowed files, rejection,
  broken output, byte-input cancellation, and pending borrowed-input cancellation).
  Live proofs call this candidate for overlap, cancellation, server-request POST
  replies while SSE remains pending, fragmented completion before EOF, header/body
  deadlines, metadata, and failure policy without draining or replay. All six
  HTTP cases now pass on this network-enabled macOS runner; Linux/TLS acceptance
  remains open. No legacy owner has been rewired to the HTTP candidate.
- Added typed `service/connection.zig` and live socket proofs (large exact binary
  duplex, EOF-delayed response, repeated clients, cancel/join and closed peer).
  It is NOT wired into production: repeated cancellation runs hung. A reduced
  two-queue/nested-task fixture reproduces this without networking, including
  application `init.io` in fresh processes. Gate 1 is reopened, not solved by
  earlier warm/one-shot passing tests. Root cause is now traced to cancellation
  consumed by SafeAllocator stack capture; upstream fixes it in `0aab22eb30a9`
  (see the approach's root-cause section). A temporary stdlib copy with protected
  stack capture passed 100 cold launches, 29/29 live tests and 32/32 focused I/O
  tests. These are diagnostic results, not acceptance on unmodified Zig 0.17.1.
- The live root now uses a private Zig process runner with a 15-second absolute
  deadline; cold runtime fixture attempts have independent two-second process
  deadlines. The latest run reports 28 pass/one fail: the cold nested cancellation
  child timed out and was killed/reaped. It no longer wedges the tool runner.
  Do not run the cancellation test root directly without a process deadline.
- Build entry points: `zig build test-mcp-io`, `test-mcp-io-compile`,
  `test-mcp-live`, and `test-mcp-live-compile`. The ordinary `test` step includes
  the concurrent pipe/queue tests; live networking remains an explicit step.
- Both general and focused test roots now enable concurrency, exercising the
  production client's task path. The earlier `-fsingle-threaded` experiment
  returned `ConcurrencyUnavailable`; keeping that flag would no longer test the
  production implementation correctly.
- Named-Unix delayed responses now pass on macOS. HUP distinguishes half/full
  close when requesting writable interest; events=0 did not. This snapshot does
  not provide a non-spinning watcher, so gate 3 and Linux portability remain open.
- No production endpoint/stdio/HTTP owner replacement has landed. Old native
  code, Python suites, and probes still exist pending behavioral replacement;
  the branch does **not** yet satisfy final no-C/no-Python merge criteria.
- The user approved temporary guards for the two reduced cancellation tests on
  macOS when SafeAllocator allocation stack capture is enabled. Unmodified Zig
  0.17.1 now runs the live root with 27 pass/2 skip in Debug and 29/29 pass in
  both ReleaseFast and ReleaseSafe (no default allocator stack capture). The
  Debug runtime defect is not accepted; guard removal is tracked in `IDEAS.md`.
- The user approved a per-outstanding-request timer-backed full-close watcher:
  public writable/HUP snapshot, then a cancelable 25ms sleep, with no idle-service
  timer. `connection.waitForFullClose` and five lifecycle tests now pass locally:
  32 pass/2 known skips in Debug, 34/34 in ReleaseFast plus five repeated runs.
  Linux x86_64 cross-compilation passes. ARM64 Linux execution with Zig 0.17.1
  `aarch64-linux-musl` artifacts passes 34/34 live tests in Debug and ReleaseFast
  without skips, plus five additional ReleaseFast runs, under the existing
  private 15-second process deadline.
  Production-owner integration remains open. See the approach's full-disconnect
  investigation.
- Peer PID uses the approved existing POSIX backend, shared with production
  `list --active`/`stop`. A separate Zig child proves exact PID and unchanged byte
  traffic: macOS 33 pass/2 known skips in Debug, 35/35 in ReleaseFast; ARM64 Linux
  Debug and ReleaseFast 35/35 with static artifacts. No peer UID authorization
  is added.
  Session creation uses the same approved backend; the existing macOS startup
  handoff/session/group regression passes. Endpoint/process migration remains open.
- Four ordinary HTTPS proofs pass on macOS ReleaseSafe/ReleaseFast and ARM64
  Linux Debug/ReleaseFast (39/39 live tests). macOS Fast passes ten repetitions,
  Safe five, and Linux Fast three. The Debug socket read-cancel recurrence is
  confirmed as cancellation consumed inside stack capture. The approved narrow
  allocator-diagnostic workaround also guards that reproduced test, leaving it
  enabled on macOS Safe/Fast and Linux. Unmodified-toolchain macOS Debug passes
  36 tests/3 skips, plus ten repeated runs. OpenSSL is the explicitly approved
  test-only peer, not a product dependency; production-owner integration remains
  open. See the approach's HTTPS evidence.
- Endpoint filesystem helpers use the approved existing POSIX backend without
  new bindings/linkage. Eight focused tests pass on macOS and static ARM64 Linux
  in Debug/Fast, plus five Fast repetitions per platform. A real-bind observer
  verifies user-only creation before chmod and mask restoration after success
  and failure; directory/metadata, lock and replacement-cleanup checks pass.
  Linux narrowing uses a chmod-capable handle rather than `O_PATH`.
- Real named-service CLI tests overlap two connectors, assert exact binary
  output and one successful launch, reuse after handoff, active listing,
  connected-peer SIGINT stop with another client still open, and stale recovery.
  Both CLI tests pass five repetitions in Debug/Fast on macOS and static ARM64
  Linux, with ten-second task and fifteen-second process deadlines. The test
  does not force a specific startup-lock interleaving.
- The signal scope uses the approved existing backend for local PID lookup,
  Darwin handler wake writes and errno preservation. The supervisor races an
  owned child wait, connector control and interruption, joins before handoff,
  and retains group cleanup ownership when the wait is canceled. Its native
  `WNOHANG` polling is removed. New Zig real-CLI cases cover exit before readiness
  and pending-service termination/reaping after connector INT/TERM/KILL.
  The three CLI tests plus saturated-pipe test pass 4/4, five repetitions each
  in macOS/Linux Debug/Fast; existing detached handoff/closed-control regressions
  pass 2/2 in all four combinations. General compilation also passes in each.
  Legacy shell/fork regressions remain pending replacement.
- The production socket connector uses the typed fixed-buffer relay, raced
  against interruption and joined before its owned socket closes. Small input
  chunks flush before the next read. Request EOF preserves response draining;
  response EOF cancels/joins borrowed stdin. A held-input live proof verifies
  streaming and that the next input owner can still read its bytes. CLI tests
  verify INT/TERM with stdin open leave the service reusable and peer stop ends
  a connector with stdin still open. All three CLI tests pass five repetitions
  on macOS/static ARM64 Linux Debug/Fast. The live root passes five repetitions
  per combination: macOS Debug 37 pass/3 established skips, other modes 40/40.
  General compilation passes all four combinations. Typed connect retains the
  deadline/signal/error behavior as described below.
- A saturated-backlog live proof establishes that Linux typed blocking connect
  cancels/joins on its deadline and the same listener remains usable. macOS
  instead reports `ConnectionRefused` for the live full queue. Five repetitions
  of the 41-test root pass per platform/mode (macOS Debug 38 pass/3 existing
  skips; macOS Fast and static ARM64 Linux Debug/Fast 41/41).
  Native cleanup treats refusal as absence; its inode check cannot distinguish
  a live saturated listener from a stale socket. The user accepts preserving
  current refusal/stale-recovery semantics without extra lifetime machinery.
  Production listeners use stdlib backlog defaults rather than overriding 64.
- Production connect uses the typed operation raced against interruption, with
  joined ownership transfer and closure of late successful streams. Error
  mappings preserve absence/busy/permission distinctions and other failures.
  Successful streams also check the absolute deadline independently of timer
  scheduling. New injected-backend and live-clock tests prove these races.
  Five repetitions per macOS/static ARM64 Linux Debug/Fast pass CLI 3/3,
  endpoint 7/7 and live 42/42 (macOS Debug 39 pass/3 established skips).
  General compilation passes all four; portable I/O passes. An earlier macOS
  raw-stdlib snapshot timeout remains unexplained; focused ten repetitions and
  final five full-root repetitions pass without a new guard or test change.
- The closed startup-control regression uses a Zig fixture, not a shell snippet.
  It verifies failed release with default SIGPIPE and relinquished child/pipes.
  Five repetitions plus independent verification pass per macOS/static ARM64
  Linux Debug/Fast; general compilation passes in each. Fork-based detach/session
  and inherited-signal tests remain pending behavioral replacement.
- Next: finish pivotal gates 5/6 before wiring a replacement whose lifecycle
  depends on them.
  In particular, neither a second EOF read nor owner-directed control messages
  are approved replacements for full-disconnect detection or peer SIGINT stop.

See `MCP_APPROACH.md` for the current evidence and remaining limitations.

## 1. Destination and non-negotiables

Land the whole [MCP contract](IDEAS_MCP.md), simply, cleanly, and tightly.
[Architectural findings](MCP_APPROACH.md) explain why we are changing direction.
This is a consolidation of **all of `git diff main`**, not another native-call
migration pass. The reviewed baseline contains 70 changed paths, approximately
28,700 added lines, including a 13,929-line development conversation ledger.
These counts describe review scope, not a performance or quality metric.

- No new fetched, vendored, linked, or product runtime dependency. Zio/Dusty/libxev
  are architectural references only. The user approves installed OpenSSL solely
  as a test TLS peer with Zig orchestration and checked-in certificate assets.
  Other dependency proposals require the user's review.
- Zero `std.c` references in application, fixtures, tests, probes, types, or
  constants. No aliases, renamed bindings, `@cImport`, new extern-C shim,
  copied syscall layer, or subprocess workaround to disguise the same boundary.
  The user approves the existing `std.posix.system` backend for peer PID,
  detached-session operations, existing filesystem-owner metadata (`geteuid`,
  `fstat`/`fstatat`), creation-time `umask` permissions, and signal-scope local
  PID lookup, nonblocking handler wake-pipe writes and Darwin errno preservation,
  without new linkage, bindings, or shims. Filesystem access remains the authority
  boundary; do not add peer UID authorization. This does not permit a native
  compatibility layer; see the approach's authority section.
- No Python files or Python execution introduced by this branch. Remove its
  Python fixtures and orchestration, rather than merely making them optional.
- Preserve the provider-style default curl / `-Dno-curl-dep=true` choice. Curl is
  an existing, explicit transport choice, not permission to add test tools.
  The no-curl product and its acceptance path must not need curl.
- Bash/jq remain operator-chosen tools in the documented resource composition,
  not requirements of the Zig test driver. The live TLS target explicitly
  requires installed OpenSSL (`-Dtest-openssl`); no `nc`, `socat`, or other
  executable is an implicit fixture dependency.
- Rewrite production and tests as extensively as necessary; keep sound pure
  logic. Do not preserve mechanisms because many tests currently assert them.
- No custom scheduler, stack-switching HTTP fibers, generic event framework,
  or parallel legacy implementation left permanently alongside the replacement.
- Linux and macOS are required. Cross-compilation is not runtime acceptance.
  Source-level absence of `std.c` is not a claim that macOS avoids libSystem.

## 2. Architecture in one picture

```text
service connect/send                  MCP one-shot CLI
  protocol-blind relay                 params / tools / result projection
          |                                      |
          +------ scoped child / stream I/O ------+

MCP service listener
  -> local connection tasks -- bounded events --> session owner
  <- per-request response/completion ------------+
                                                   |
                         stdio adapter or HTTP exchange tasks
                         (ordinary std.http / existing curl choice)
```

The diagram names responsibilities, not a proposed package hierarchy. Start
with existing files; introduce a module only for a real shared responsibility.

### Runtime, progress, and lifetime

Use the application's `std.Io`; verify production `init.io` supplies required
concurrency. Independent reads/writes and owner/event producers need guaranteed
progress (`concurrent` where required), not speculative `async` that can execute
inline and deadlock. Handle concurrency exhaustion visibly and cleanly.

Use blocking-looking operations inside tasks. For bidirectional relay, give each
direction an independently progressing scope; don't cancel the response direction
when request input finishes. The owner of the pair decides when it is complete.
Bound buffers and admission. Avoid one queue per byte, unbounded task creation,
and a new descriptor table masquerading as tasks.

A single session owner mutates protocol state. Typed events carry stable request
identity, owned payloads, and completion/failure information. Use a monotonic
identity/generation, not fd or reusable slot identity. Initialization and any
HTTP recovery barrier finish before queued calls dispatch. A canceled request
cannot receive a late result or leak that result to a new caller.

Keep slow downstream writes out of the session-owner task. Bound per-request
response storage and total retained memory. Define admission/backpressure rather
than allowing a slow client to wedge unrelated callers. Exact old capacities
are not contractual, but boundedness is.

Join tasks before freeing arenas, closing resources they still use, or returning
stack storage. Ownership of queue entries transfers explicitly; canceled sends
and closed queues must release payloads. Treat success, RPC failure, transport
failure, timeout, and cancellation as distinct outcomes.

### Service and child ownership

Service remains byte-only. Reuse existing configuration precedence, argv/env
construction, and command dispatch. Keep startup serialization, stale recovery,
listener/endpoint ownership, and peer-authorized stop together and small.

A scoped child exchange writes stdin while independently draining stdout and
stderr, closes input even for an empty request, preserves diagnostics/status,
and settles all work on failure. Use it for matching one-shot/curl cases; do not
force persistent upstream stdio into a collect-all-output abstraction.

Explicitly distinguish (a) an owned one-shot child, (b) a service still being
started, and (c) an already established shared service. Canceling a connector
must not kill (c). Startup handoff, detach, group/session needs, signal policy,
and reaping must have one auditable owner, not globals repaired across arbitrary
fork continuations. Prefer spawnable fixture/entry-point modes over fork-based
application continuations where this simplifies the design.

### MCP transport boundaries

Keep shared initialization, roots, wrapped IDs, ping/unsupported server replies,
notifications, cancellation, failure, and no-replay policy in one session model.
Do not implement a generic transport plugin/vtable system. Stdio has one upstream
reader and serialized writes; events go through the owner. HTTP has exchange
tasks and session metadata owned by the session, not by a shared active fiber.

Use ordinary `std.http.Client` request/response lifetimes for the no-curl path.
Reuse the existing provider approach to transport selection, credentials and
child environment without inheriting provider retry policy for MCP calls.
Do not concurrently operate on one mutable TLS context just because tasks exist.
The same response-policy/parser tests apply to stdlib and curl adapters.

## 3. Proof gates before broad replacement

Each gate produces a minimal executable Zig test using the intended production
path, clear pass/fail observations, and resource cleanup. Community examples
come before assumptions; local source inspection verifies details, not an
impossibility conclusion. Land these proofs as useful tests, not probe products.

1. **Runtime and queue ownership.** The temporary task/queue cancellation
   scenario now has a stdlib-only executable test and a fixture using the same
   application-provided `init.io` entry point. General tests now enable
   concurrency to exercise production client tasks; the focused root remains
   useful for fast contract checks. Keep explicit lifetime/backpressure tests;
   do not infer socket behavior from queue success.
2. **Ordinary socket I/O.** Named Unix accept/connect; large simultaneous duplex
   traffic; request half-close followed by a delayed response; reset/broken pipe;
   blocked read/write cancellation and join; repeated clients and descriptor
   cleanup. No application nonblocking-flag choreography or socket-as-file writes.
3. **Full disconnect after request EOF.** Demonstrate a real full-close event
   cancels outstanding work while a write-half close does not. Task completion,
   a second EOF read, or a speculative zero-byte write is not automatically
   proof. Retire `disconnect.zig` only once this behavior has a proven clean
   replacement. Do not change the local wire contract silently. The user has
   approved a scoped timer-backed writable/HUP snapshot with cancelable 25ms
   sleeps, active only while client work/response delivery is outstanding. Five
   lifecycle tests pass on macOS and ARM64 Linux; owner integration remains.
4. **Ordinary HTTP.** Overlapping requests where one stalls; isolated cancel;
   absolute request deadline through connect, headers, and streaming body;
   fragmented/chunked JSON/SSE; matching response completion before stream EOF;
   server requests answered while another exchange is pending. Test the actual
   stdlib client, not merely a queue or a compiled adapter. No automatic replay.
5. **Secure endpoints and peer identity.** Creation-time privacy, current-user
   directory/socket/lock checks, no-follow traversal, native path length, safe
   stale cleanup and replacement races, startup lock, authenticated connected
   peer PID for `list --active`/SIGINT `stop` on Linux and macOS. Post-bind chmod
   and a PID file are not equivalent substitutes. Explore small stdlib designs
   and community practice; do not recreate the old C boundary under another name.
6. **Process and signal lifetimes.** Detached startup and failed handoff, connector
   death during startup, exit before readiness, termination/status, SIGINT/SIGTERM,
   broken output, child and descendant cleanup, and service survival after
   successful handoff. Verify cancellation wakes blocked operations and joins
   before resource release. A blocking child wait inside its own task may be
   appropriate; a wait that wedges the session owner is not.
7. **TLS verification and fixture strategy.** Four live tests exercise valid
   HTTPS with an exact RPC body, wrong hostname, absent issuer, and ordinary
   system-trust rejection of the private fixture CA through the stdlib candidate.
   The approved installed OpenSSL peer uses checked-in credentials and Zig-owned
   orchestration/assertions/cleanup, not a new TLS implementation. Private-trust
   tests use a fixed validation clock; production retains system trust. See
   [fixture requirements](../tests/fixtures/tls/README.md). macOS and ARM64 Linux
   TLS proofs pass; production-owner integration remains open.

Gates 5 and 6 remain design questions; gates 3 and 7 have passing foundation
proofs, not completed production integration. The task pattern alone does not
answer these obligations. If serious community investigation and
executable attempts expose a pivotal conflict with no aligned design, present
the exact behavior, evidence, and alternatives to the user. Do not weaken scope,
reintroduce `std.c`, or add dependencies autonomously. Do not stop at a stdlib
source scan and call it a Zig gap.

Named TCP/Unix binds now succeed on this macOS runner after sandbox permission
changes. Its live evidence does not establish Linux portability, and the cold
nested-cancellation failure above reopens runtime acceptance. Restricted runs
cannot sign off live acceptance; in-task deadlines cannot bound a stuck join.

## 4. Production file disposition (entire branch diff)

| Changed path | Consolidation |
|---|---|
| `src/command/service.zig` | Keep CLI/config/lifecycle contract; rewrite endpoint/connect/relay glue around proved typed I/O. Extract endpoint policy only if it makes the boundary materially clearer. Remove raw C types/constants as well as calls. |
| `src/command/service/process.zig` | Replace poll wake/global/fork-repair machinery with the smallest proved child/signal ownership design. Keep startup, detach, interruption, group cleanup and status semantics; don't transplant old internals. |
| `src/command/service/pump.zig` | Replace manual Batch readiness/nonblocking mutations with scoped independent typed stream operations. Share only actual relay/child exchange needs. Remove module if callers become clearer without it. |
| `src/command/service/exchange.zig` (new consolidation slice) | Retain the bounded child exchange used by the one-shot client, the fixed-buffer streaming relay used by `service send`, and the ownership-preserving wait. Revalidate cold nested cancellation before acceptance; don't turn persistent stdio into collect-all output. |
| `src/command/service/connection.zig` | Production typed connect/deadline and borrowed duplex socket relay. Retain joined cancellation, absolute deadlines, late-stream closure and request-EOF/response-EOF distinctions. The three narrowly established allocator-diagnostic guards remain test-only. |
| `src/command/mcp.zig` | Keep command dispatch/help; correct architectural claims after consolidation. |
| `src/command/mcp/broker.zig` | Become the small shared protocol/session core or split only pure framing from owner if necessary. Remove fd-based framing/writing and import cycles with transport dispatch. |
| `src/command/mcp/stdio.zig` | Rewrite around persistent upstream I/O tasks, local connection scopes, and shared session owner. Remove poller, descriptor tables, duplicated policy, and embedded fork/alarm fixtures. |
| `src/command/mcp/http.zig` | Retain validated value-command configuration and thin startup. Keep token out of diagnostics/argv; verify config failure/timeout cleanup. |
| `src/command/mcp/http_session.zig` | Rewrite poll/transfer-slot engine as HTTP integration with the shared session model and scoped exchanges. No second independent routing/session implementation. |
| `src/command/mcp/http_exchange.zig` | Retain useful curl argv/header/parser work; replace manual pipe progress with shared scoped child I/O. Thin backend, not a second scheduler. |
| `src/command/mcp/http_response.zig` | Keep/refine pure incremental status/session/JSON/SSE parsing and tests, shared by HTTP backends. |
| `src/command/mcp/http_request.zig` (new consolidation slice) | Ordinary stdlib exchange candidate exercised by live proofs: shared response parser, absolute deadline, owned pre-completion events and scoped cleanup. Wire with the proved session replacement, not as a permanent second owner. |
| `src/command/mcp/envelope.zig` (new consolidation slice) | Pure shared JSON-RPC validation extracted from broker; preserve its public broker alias and allocation-error identity. |
| `src/command/mcp/http_native.zig` | Delete custom vtable/socket/fiber implementation. Put ordinary stdlib exchange code with its transport responsibility; keeping the filename is optional, keeping the mechanism is not. |
| `src/command/mcp/http_fiber.zig` | Delete custom stacks/context switching/architecture assembly and all dependencies on it. |
| `src/command/mcp/disconnect.zig` | Retire native watcher once gate 3 proves replacement. Not approved as a permanent exception. |
| `src/command/mcp/client.zig` | Keep request validation/projection/CLI logic; rewrite its separate four-operation Batch/wake/child loop using scoped child exchange. Review global ID counter in any concurrent reuse. This file is in scope even though it has no persistent session. |
| `src/command/mcp/params.zig` | Retain ordered JSON/dotted update logic and focused tests; no blanket rewrite. |
| `src/command/mcp/tools.zig` | Retain pagination, selection, faithful schema projection and generated ordinary tool definitions. Tighten only concrete defects. |
| `src/command.zig` | Keep service/MCP registration. Re-evaluate metadata-only resolution helper after removing dependency-heavy native code; retain only with a demonstrated split-build need. |
| `src/main.zig`, `src/leaf.zig` | Use existing runtime/context plumbing. Re-evaluate branch-added Linux libc compile guards against project policy; no scheduler hidden in command registration. |

The unchanged `src/command/url-provider.zig`, `src/launch.zig`, `src/api.zig`,
`src/test_tmp.zig`, and `src/storage_process_test.zig` are reuse references, not
an invitation for an unrelated rewrite. Expand outside the diff only for a
clear shared improvement and test the existing users.

## 5. Replace the test architecture, not just the fixture language

Build a small **Zig fixture executable**, not a fixture framework or installed
product. A few explicit modes can serve as a child, generic byte service, MCP
stdio peer, and local HTTP peer. Share framing/scenario data where useful, but
keep fixture expectations independent of production policy so a shared bug
cannot make both sides agree incorrectly. Add TLS fixture capability only via
the proved minimal gate-7 design.

Use Zig test orchestration and `std.process`/`std.Io` with explicit deadlines,
ready/control channels, unique temporary roots, and deterministic handshakes.
Do not synchronize by guessed sleeps. Spawn fixture modes instead of fork-child
continuations, alarms, raw socketpair probes, and test-only C helpers. Always
kill/cancel/join on failure; fixture crashes must report diagnostics, not hang.
Reuse the built-launcher/test-options pattern in `storage_process_test.zig`.
Do not expose test fixture modes in production command help/dispatch.

Keep three clear layers, not several overlapping acceptance drivers:

- Pure in-process tests: parsing, state transitions, projection, framing,
  limits, no-replay decisions, queue ownership and cancellation.
- Live Zig integration: real CLI processes, Unix services, HTTP/TLS, startup,
  signals, races, teardown, and actual backend selection.
- Build/layout matrix: prove the public path with monolithic and split binaries
  and both build-time transports. Use the same scenarios, not four new suites.

No required test invokes Python, jq, shell socket snippets, or another fixture
runtime. Existing shell scripts may disappear or remain trivial wrappers around
Zig build steps; no logic or missing-tool skip path needs preserving.

### Every changed test/probe path

| Changed path | Action |
|---|---|
| `src/command/service/process_test.zig` | Rewrite behavioral process/startup/signal cases using Zig spawned fixtures; remove fork/alarm/C mechanism assertions. |
| `src/command/service/pump_test.zig` | Rewrite duplex/backpressure/EOF/error/interruption/ownership cases for new relay. Drop descriptor-flag restoration assertions if no flags change; retain proof borrowed handles remain usable. |
| `src/command/service/integration_test.py` | Remove; migrate service CLI/security/startup/status/cleanup assertions into live Zig suite. |
| `src/socket_io_probe.zig`, `tests/socket_io_probe.py` | Removed standalone poller proof and Python driver; useful reset/deadline/duplex cases live in tests of production I/O. |
| `src/mcp_http_native_probe.zig`, `tests/mcp_http_native.py` | Removed fiber-adapter probe and Python driver; overlapping requests, cancellation, payload integrity and TLS cases live in ordinary-client acceptance. One-thread/stack-count promises are dropped. |
| `src/mcp_resource_test.zig` | Keep docs/tool-definition parsing, extend resource request/error/content semantics in Zig. Distinguish parseability from executing the exact Bash/jq example. |
| `src/tests.zig` | Import retained pure tests; remove imports of deleted adapters. Wire concurrency/live tests deliberately, not accidentally through a single-threaded root. |
| `tests/fixtures/mcp_fixture.py` | Remove; retain resource/template, pagination, tool content/error scenarios in Zig fixture. |
| `tests/fixtures/mcp_session.py` | Remove; retain initialize, roots/ping/unsupported requests, routing, cancellation/late response, large duplex, malformed/exit scenarios in Zig fixture. |
| `tests/fixtures/mcp_http.py` | Removed; inline Zig HTTP peers cover statuses/headers, session barriers/recovery, fragmented SSE, server requests, drops/timeouts, no replay and large UTF-8 requests. |
| `tests/mcp_protocol.py` | **Removed (final).** Its approved-reviewed CLI coverage is in the Zig `protocol-cli` root (9 cases), included in the final bounded matrix; no Python command remains current. |
| `tests/mcp_session.py` | Remove; migrate concurrent callers, duplicate local IDs/reverse-order replies, cancellation, late responses, shared initialization/roots and upstream failure cases. |
| `tests/mcp_http.py` | Removed; public Zig CLI tests cover the service/request/stream chain, auth, SSE, timeout/expiry without replay, concurrent calls and shutdown DELETE. |
| `tests/mcp_http_fixture_test.py` | Removed with its private Python handler; production-facing outcomes are exercised by the inline Zig HTTP peers. |
| `tests/mcp_services.sh` | Replace with Zig service scenarios; remove inline Python echo/socket probe and success-on-denial skips. |
| `tests/mcp_resources.sh` | Replace required automation with Zig resource scenarios and existing docs parse test; no Python extraction/jq prerequisite or successful skip. Exact jq example execution is a separately labeled operator check, never misreported as covered by a parse test. |
| `tests/mcp_http.sh` | Removed; HTTP cases are imported from `src/mcp_http_owner_test.zig` and use the bounded live runner. |
| `tests/mcp_acceptance.sh` | **Final:** Python-free Zig wrapper; full compile coverage plus the filtered eight-configuration runtime matrix, partitioned into independently bounded roots. Final macOS/Linux results are recorded in `docs/mcp.md`. |

### New consolidation test files

- `src/mcp_fixture.zig`: private spawned Zig peers; never an installed product.
- `src/mcp_io_test.zig` and `src/mcp_process_test.zig`: focused queue, child pipe,
  binary round-trip, ownership/cancellation/limits/allocation-failure tests.
- `src/mcp_http_io_test.zig`: live HTTP contract and live-root wiring.
- `src/mcp_disconnect_test.zig`: named-Unix half/full-close snapshot with writable
  interest; passes on macOS, not a production blocking watcher replacement.
- `src/mcp_socket_io_test.zig`: typed connection/duplex/cancellation cases plus a
  network-independent nested-cancellation reduction. Run under the live runner.
- `src/mcp_runtime_test.zig`: cold application `init.io` nested-cancellation
  fixture runs, each with a separate absolute process deadline.
- `src/mcp_live_runner.zig`: private built test executor with a process-level
  deadline, so a failed cancel/join cannot hang the surrounding build/tool.
- `src/service_cli_test.zig`: actual launcher/service-send cases using Zig peers,
  isolated environment and bounded standard-process execution. Grow this only
  for necessary public contracts as Python cases are retired.

### Coverage obligations (outcomes, not old implementation)

- **Service:** simultaneous connectors start one owner; reuse live service
  without evaluating replacement launch config; failed/interrupted startup and
  handoff clean up; stale socket safely recovered; permissions/traversal/link
  replacement attacks rejected; correct listing and peer-based stop selection.
- **Byte/child I/O:** binary and large traffic both ways, bounded backpressure,
  either direction ending first, delayed response after write EOF, empty and
  explicit request, literal `--`, early input refusal, stderr after stdout EOF
  and vice versa, nonzero/signal status, broken output, cleanup of descendants.
- **Session:** initialized once, fixed roots, no requests before barrier,
  original ID restoration and collision isolation, cancellation with wrapped ID,
  late response discard, full close versus half close, ping/unsupported server
  replies, ignored notifications, upstream failure visible to every affected
  caller, bounded admission and shutdown under slow clients.
- **HTTP:** both build modes, header/token/session validation, JSON and SSE
  fragmentation/limits, session expiry and controlled subsequent initialization,
  no replay of uncertain side effects, concurrency, deadlines, isolated cancel,
  failure visibility, server requests and supported shutdown behavior; TLS
  certificate/hostname validation, not just successful plaintext requests.
- **CLI/projection:** ordered params and stdin JSON values, RPC/transport/tool
  error distinction, preserve error content, structured/text/media references,
  pagination, faithful schemas and executed generated tool definitions.
- **Resources:** raw request composition and known-template encoding, errors and
  text/non-text handling. Keep native resource helpers/URI engine out of scope.
  The documented optional jq example must not become an obligatory test tool.

Map every old externally meaningful assertion to a new test or an explicit
reason it was an incidental mechanism. Drop exact private error names, fixed
thread/fd counts, fiber stacks, fixture-private counters except where counters
independently prove no replay, and timing assumptions. No weakened assertions,
untested feature deletion, or growing test framework to preserve history.

## 6. Build, docs, and unrelated changes

| Changed path | Action |
|---|---|
| `build.zig` | The installed socket/HTTP probe products and targets are removed; retained Zig fixture/test targets use test options and bounded runners. `test-compile` remains compile-only. Review streamed dirty-hash change independently of MCP; its regression test must actually run via an appropriate target, not merely exist in the build file. |
| `README.md` | Restore simple no-fetch/toolchain-only explanation; add accurate service/MCP links. Separate proven runtime/target facts from libc/linkage history. |
| `docs/building.md` | Remove Python/jq test requirements, stale libc-link claims, probe commands, and native-fiber restrictions. Document actual Zig test/build steps, curl selection, split layouts, and honest live requirements. |
| `docs/services.md` | Keep public contract/security/config; replace wake-pipe, poll, supervisor implementation narration with actual ownership semantics. Update tests; don't preserve no-worker-thread claims or internal timeout numbers without reason. |
| `docs/mcp.md` | Keep supported behavior and limits; remove fiber/architecture/one-thread claims and Python acceptance. Describe shared session policy and actual transport support, not proposed guarantees. |
| `docs/configs.md` | Keep service precedence, environment/value-command and examples; verify all examples against final argv/config behavior. |
| `docs/examples/mcp-resource.md` | Keep optional Bash/jq composition with explicit example-only prerequisites and exact coverage statement. No new native resource category. |
| `.m8st8/core/providers/deepseek.json` | Unrelated provider/user configuration. Do not edit/delete as MCP cleanup; flag for separate user disposition before merge. |

### Development-document consolidation (all changed dev paths)

Do this after extracting durable requirements/evidence, not by keeping multiple
competing next-step instructions. Do not delete documents as part of this
planning-only change.

- Keep `dev/IDEAS_MCP.md` authoritative. Keep its linked scope companions
  `dev/IDEAS_MCP_OATH.md` and `dev/IDEAS_MCP_RESOURCES_AND_TEMLATES.md` unless
  deliberately consolidating their useful scope/example content and updating
  all links. Their existence does not authorize OAuth or native resources.
- The new `dev/MCP_APPROACH.md` and this plan replace current implementation
  instructions, not the product contract.
- Distill verified, still-relevant facts from `dev/GAPS.md`,
  `dev/MCP_ARCHITECTURE_AUDIT.md`, `dev/MCP_ARCHITECTURE_RESULTS.md`, and
  `dev/SIZE_REPORT.md`; remove superseded branch-added reports at cleanup.
  Remeasure final artifacts rather than carrying historical checkpoints forward.
- Retire overlapping `dev/PLAN_MCP.ms`, `dev/PLAN_MCP_PROTOCOL.md`,
  `dev/PLAN_MCP_SERVICE.md`, `dev/PLAN_MCP_TRANSPORTS.md`,
  `dev/MCP_STDIO_IO_PLAN.md`, and `dev/MCP_STDLIB_PLAN.md` after moving any valid
  remaining obligations here. They are not independent constraints.
- Retire checkpoint handoffs: `dev/HANDOFF_MCP.md`,
  `dev/HANDOFF_MCP_ARCHITECTURE.md`, `dev/HANDOFF_MCP_PUMP.md`,
  `dev/HANDOFF_MCP_REPAIR_REVIEW.md`, `dev/HANDOFF_MCP_STDLIB.md`,
  `dev/HANDOFF_MCP_STDLIB_RESEARCH.md`, and `dev/HANDOFF_HTTP_DIRECT_WORK.md`.
- Remove `dev/HTTP_NATIVE_PROOF.md` with the superseded adapter/probes.
  Remove `dev/debugthisledger.md` from merge scope; a conversation/tool ledger
  is not maintainable feature documentation. Extract decisions, not transcripts.
- `dev/MCP_RESEARCH.md` is deleted by this branch; review that deletion when
  cleaning docs, preserve any unique useful background in the approach if
  needed, and avoid reintroducing another competing research roadmap.

## 7. Execution order and stopping points

1. **Baseline/inventory:** record existing build/test results, preserve a mapping
   of public assertions, inspect existing main patterns, and resolve what is
   contract versus implementation history. Do not equate old tests passing with
   architecture acceptance. This document is the branch-wide roughout.
2. **Prove the foundations:** gates above with stdlib-only Zig fixtures/runtime.
   Attack pivotal endpoint/disconnect/process/TLS questions early, before a
   sweeping rewrite builds on unverified assumptions. Parallelize independent
   proofs with clear ownership, not independent competing architectures.
3. **Replace byte/child foundations:** service endpoint/lifetime and relay,
   `send`, one-shot MCP child exchange, and curl pipes. Preserve status,
   diagnostics, privacy and established-service survival. Test each vertical
   slice and remove superseded tests/helpers once covered.
4. **One clean stdio session slice:** shared state owner, local connections,
   upstream reader/writer, initialization/roots/routing/cancel, then all failure
   and resource-limit cases. Delete old stdio poll loop rather than wrapping it.
5. **HTTP slice on same model:** ordinary stdlib HTTP and existing curl selection,
   shared response policy, session/barrier/recovery/no-replay. Remove custom
   vtable/fiber and native probes. Prove both public CLI paths, not only units.
6. **Consolidate tests/build/docs:** finish the Zig-only scenario migration,
   remove all branch-added Python and probe products, update public docs, prune
   development history, and verify split isolation/size from fresh artifacts.
7. **Merge audit:** inspect fresh `git diff main` path by path. It must tell one
   coherent feature story, not a sequence of experiments and repairs. Keep user
   configuration separate. Run the full acceptance matrix below and publish
   exact results with any unavailable rows clearly unaccepted.

Each slice should remove more independent machinery than it introduces. Don't
add a generic abstraction in anticipation of later steps. Implementation may
reorder slices to expose risk sooner; do not reduce scope or lower proof gates.

## 8. Final acceptance and evidence

Planned public entry points are Zig build steps: pure/unit tests, compile-only,
and live MCP/service acceptance (final names chosen during build consolidation).
A single Zig test driver should exercise the already-built artifacts; it should
not recursively invent its own build system. Matrix orchestration can use normal
Zig build/CI invocations. No Python bootstrap, external download, or shell
network preflight.

Run live Linux and macOS, monolithic and split (`service,mcp,url-provider`),
default curl and no-curl. Check supported architectures through compile coverage
and live coverage where runners exist; do not retain the fiber's artificial
architecture restriction. Verify split service doesn't pull in HTTP/TLS and the
no-curl artifact doesn't invoke curl. Include normal project tests/regressions.
Measure artifact size only after correctness, with identical build settings;
reject unexplained duplication rather than imposing a fabricated byte budget.

A denied socket bind must make the **live acceptance** step fail clearly with
an environment diagnostic, not exit successfully after skipping the important
cases. Portable tests can pass separately. Distinguish compiled, executed,
passed, failed, and unavailable. No claim of Linux/macOS parity from compiling.

Merge checklist:

- [ ] Complete scope and authority in `IDEAS_MCP.md`; no accidental new features.
- [ ] Zero application/test `std.c` references or disguised replacements.
- [ ] No new dependency/package fetch/vendor/runtime or test prerequisite.
- [ ] No branch-added Python files, invocations, or missing-Python skip paths.
- [ ] No custom fiber/vtable scheduler, native poller probes, or duplicate owner.
- [ ] Scoped lifetimes, bounded memory/admission, independent progress and cleanup
      proven under slow/failing peers; no protocol failure reported as success.
- [ ] Full close/half close, endpoint authority, peer stop, signal/process and TLS
      proof gates met on required platforms, not waived by a source audit.
- [ ] Every old public-behavior assertion accounted for in the Zig-owned suite.
- [ ] CLI/config/projection/resource examples correct; exact optional-example
      execution distinguished from Zig protocol and document parsing coverage.
- [ ] Pure/live/build matrix accurately reported; unrestricted runtime evidence.
- [ ] Public docs describe final behavior; obsolete branch history/probes removed.
- [ ] Fresh full diff review: small coherent responsibilities, no unrelated data
      silently changed, and no architecture constrained by retired tests.
