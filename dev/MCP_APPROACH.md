# MCP approach: Zig architecture, not C-call replacement

> **Final acceptance checkpoint (supersedes the dated/in-progress snapshots
> below):** The final partitioned MCP matrix passed on macOS and Linux: 8
> mono/split × curl/stdlib × Debug/ReleaseFast configurations, five independent
> 15-second-bounded runs per root, 400 invocations per platform. Runtime roots:
> service-inline (5), service-cli (12), service-cli-lifecycle (6), mcp-inline
> (64), stdio-cli (5), protocol-cli (9), HTTP owner (15), and resource (3),
> plus I/O (38) and live (161 curl / 48 stdlib; stdlib 43 pass / 5 skips).
> macOS Debug/curl has 158 pass / 3 established allocator skips; Fast/curl has
> 161 pass. Full non-MCP roots were compile-only; no broad repository runtime
> claim is made. The protocol Python harness is deleted after approved
> macOS/Linux exit-leader review (5 each); branch Python/native probes and pump
> acceptance are retired. The standard-library timeout is unchanged: a
> production `http_exchange.run` deadline-precedence fix is covered by a
> deterministic parser-error-after-deadline regression. The test-only 500 ms
> workaround was reverted after review. Final evidence and retained historical
> failures are in [MCP acceptance status](../docs/mcp.md#acceptance-status).
> Sections below are investigation/design history, not a current list of open
> acceptance gates; read the final status above and linked acceptance record
> instead of earlier “pending” or “not yet wired” snapshots.

---

## Historical investigation record

The original approach, evidence, and gates below are retained as historical
context. Their checkpoint claims are superseded by the final acceptance status
above and in `docs/mcp.md`.

## Decision and authority

Use community implementations as architectural guidance, **not dependencies**.
Build this feature with the Zig toolchain and the repository's existing patterns.
No Zio, libxev, Dusty, TLS package, Python test harness, or other new dependency
is approved for the product. The user approves an installed OpenSSL `s_server`
as a test-only TLS peer: Zig orchestrates it and asserts results against checked-in
certificate assets. It is not fetched, linked, or used at product runtime; the
ordinary unit/I/O tests do not require it. Other dependency proposals require
explicit user review; they are not fallback implementation details.

**No application or test `std.c` references are acceptable.** This includes
aliases, types, constants, probes, fixtures, and platform branches, not just
function calls. Moving them to a compatibility namespace, `@cImport`, handwritten
extern declarations, copied platform machinery, or a helper executable does not
satisfy the architectural goal. Standard-library internals and macOS's system
linkage are not application source dependencies to rewrite; do not confuse
"no application `std.c`" with "an OS has no ABI."

The user approves the existing `std.posix.system` backend for connected-peer
PID queries, detached-session setup, and existing filesystem-owner metadata
operations (`geteuid`, `fstat`/`fstatat`), creation-time `umask` permissions,
and signal-scope local PID lookup, nonblocking handler wake-pipe writes and
Darwin errno preservation, without adding linkage, bindings, or shims. This uses
Linux syscalls in no-libc builds and macOS's existing libSystem linkage; it is not
permission for a compatibility layer or preservation of the old native event
loops. Filesystem access remains the authority boundary; do not add peer UID
authorization.

The behavioral contract is [IDEAS_MCP.md](IDEAS_MCP.md), including its authority
boundary and explicitly deferred features. The user's current constraints above
supersede older handoffs. The existing implementation, tests, fixed descriptor
slots, single-thread assertions, and old audit exclusions are not a second
specification. A rewrite of any size is permitted, but the destination must be
simple, clean, and tight—not another framework.

Execution and full branch disposition:
[PLAN_ROUGHOUT_MCP_CONSOLIDATION.md](PLAN_ROUGHOUT_MCP_CONSOLIDATION.md).

## What changed our understanding

The previous native-boundary audit inventories source sites and identifies
specific API mismatches. It mostly asks whether the current machinery has
**drop-in replacements**, while excluding architectural alternatives such as
tasks/threads. That cannot establish the correct Zig design or a Zig limitation.
Its observations can inform focused tests; its exclusions do not constrain this
rewrite. No runtime proof of impossibility was established by that audit.

### Community guidance actually consulted

1. [Io Event Loop Architecture, maintainer reply](https://ziggit.dev/t/15802/2).
   A developer porting C networking proposed a central socket-readiness task.
   Lukáš Lalinský replied:

   > In the std.Io model, you would have a separate task/future/thread/coroutine
   > for each connection/socket. In each of the tasks, you handle the reads using
   > blocking reader API. And then use queue to communicate with the rest of the
   > system, as needed.

   He also cautioned that building an event loop out of `std.Io` would be a bad
   experience. This directly addresses our architectural question, rather than
   the spelling of an individual syscall.
2. [Community std.Io overview](https://ziggit.dev/t/14994). Explains runtime
   selection, asynchronous versus guaranteed-concurrent work, futures as owned
   resources, cancellation followed by joining, queues, groups, and selects.
   Important distinction: use guaranteed concurrency where independent progress
   is necessary; `async` alone is not a guarantee against deadlock.
3. [Zio](https://github.com/lalinsky/zio), including
   [the std.Io echo server](https://github.com/lalinsky/zio/blob/main/examples/tcp_echo_server_stdio.zig),
   [HTTP client](https://github.com/lalinsky/zio/blob/main/examples/http_client.zig),
   and [signal example](https://github.com/lalinsky/zio/blob/main/examples/signal_demo.zig).
   Its current documentation describes a Zig 0.17 `std.Io` runtime with structured
   concurrency, cancellation, networking including Unix sockets, and process I/O.
   The echo example uses connection tasks and ordinary readers/writers. The
   signal example shows signal handling as a lifetime-owned task. These are
   design examples, not proof that identical facilities exist in every backend.
4. [Dusty](https://github.com/lalinsky/dusty). Its documentation targets Zig
   0.17.1 and describes HTTP client/server operation on `std.Io`, streaming, SSE,
   timeouts, and Unix sockets. This is evidence of community practice—not a
   proposal to import its HTTP parser or TLS dependencies.
5. [libxev](https://github.com/mitchellh/libxev). Provides a completion-oriented
   event-loop design used by real Zig applications. Its README explicitly says
   its API predates and does not implement `std.Io`; do not mistake it for a
   drop-in backend or use its raw bindings to justify ours.
6. [Concurrent TLS reader/writer discussion](https://ziggit.dev/t/17335).
   Warns that a shared `std.crypto.tls.Client` is not automatically safe for
   concurrent reader/writer access. Tasks are not permission to share mutable
   HTTP/TLS internals unsafely. Our HTTP exchange ownership should avoid needing
   that sharing; prove the actual streaming/server-request behavior.

These are version-sensitive external sources, not normative guarantees. The
local investigation used installed Zig **0.17.1**. Consult the implementations
and examples before making claims; verify the selected pattern locally before
landing it.

## Executable evidence and its limits

Temporary investigation files live under `.mob-space/zio-investigation/`; they
are not merge artifacts or repository dependencies.

A queue-based proof ran the **same scenario** with explicit `std.Io.Threaded`
and with Zio's `rt.io()`:

- A slow task signals its start and waits on an empty input queue.
- Another task independently delivers a result through a different queue.
- The owner receives the result and joins that task.
- The owner cancels the slow task's separate group and joins it; the task
  observes `error.Canceled` while waiting for input.

Both backends passed, including five additional bounded runs. A subsequent
local verification also exited zero with:

```text
PASS (std.Io.Threaded): fast queue result delivered; isolated slow task canceled while blocked
PASS (zio.Runtime): fast queue result delivered; isolated slow task canceled while blocked
```

The temporary command was:

```sh
cd "$TMPDIR/zio-investigation/zio-main"
zig build examples -Dexample=queue-cancel-isolation
timeout 20s ./zig-out/bin/queue-cancel-isolation
```

That external build and `timeout` command are investigation history, **not**
proposed prerequisites for m8's builds/tests. The useful scenario must become a
small Zig-owned test using the chosen stdlib runtime, without Zio.

An ordinary `std.http.Client` overlapping-request/cancellation proof compiled
against Zio, as did its HTTP, echo, and signal examples. **HTTP execution was
not verified**: the Python investigation fixture failed to bind loopback with
`EPERM`. An independent check found both TCP and Unix named binds denied in
this environment. Do not carry the Python fixture into the branch. This is an
environment limitation, not evidence for a Zig gap or a passing transport test.

The queue proof establishes concurrent progress, queue blocking, and isolated
cancellation for those runtime configurations. It does **not** establish socket
cancellation, half-close/full-disconnect distinction, TLS behavior, process
supervision, or compatibility with m8's production `init.io`. Those remain
explicit integration proofs.

## First in-repository proof slice

The temporary queue experiment now has stdlib-only repository tests:

```sh
zig build test-mcp-io
zig build test-mcp-live-compile
zig build test-mcp-live
```

`test-mcp-io` runs a separate concurrent root and a private, non-installed Zig
child fixture. Eleven tests pass locally: application-provided `init.io` concurrency and
cancellation; queue progress/cancellation/deadline;
large simultaneous child input and both outputs; empty-input EOF; either output
ending first; diagnostics/status; refused input; cancellation/join; output-limit
failure while input is blocked; result-allocation failure cleanup; and ownership
of a canceled child wait. The one-shot client's existing shell-based subprocess
fixtures have also been replaced with this Zig fixture, preserving assertions.

`service/exchange.zig` has no direct C bindings, poll loop, or nonblocking-flag
mutations. It owns transferred pipes, bounds collected output, and joins its I/O
tasks before releasing their handles and input buffers. Each reader has
independent storage; workers do not concurrently mutate the caller's arena.
The one-shot MCP client now uses it in production, racing the full exchange and
owned wait against interruption. Lost-race results are disposed before caller
cleanup, and failure still terminates the group if the leader was already
reaped. A one-operation Batch adapter bridges the **existing** signal wake pipe;
signal installation is explicitly still an old native boundary to replace.

The service `send` wait also now races a standard child wait against that signal
adapter, retaining caller-owned pipes. Group cleanup keeps the existing two
250ms grace budgets, then kills the group and uses a standard owned wait to reap;
it no longer polls native `waitpid`. New Zig fixture tests exercise interruption
during pipe I/O and after EOF, retained diagnostics/status/pipes, termination and
reaping of an owner plus its descendant, and cleanup despite owner cancellation.
The child value remains valid: pipes transfer explicitly to their I/O owner
before waiting, rather than leaving handles inside a reaped `Child`.
`service_cli_test.zig` now tests twelve real launcher/send cases using only Zig
peers and bounded standard process runs: literal and empty/stdin-EOF input,
diagnostics/status (including diagnostics and nonzero status after input refusal),
interruption with open pipes and after EOF, large duplex input/output, and either
output ending first.

Production `service send` no longer calls the old Batch/nonblocking pipe pump.
`service/exchange.zig` now also has a streaming relay: three independent tasks,
fixed-size buffers, borrowed caller input/destinations, and owned child pipes.
Empty input closes child stdin; rejected input is reported after draining both
outputs, while a broken destination fails immediately and cancels/joins the
other directions before process-group cleanup. The signal task is joined before
transitioning to the owned wait, keeping interruption visible across that
transition. Six focused relay tests check exact binary echo and empty-input
output, borrowed file input and destination lifetime, real broken-pipe failure,
refusal/status, and cancellation with byte and pending borrowed-file input.
The socket connector still uses the old pump pending live socket acceptance.
This closes a useful production slice, not detached-startup/signal-installation
or persistent-session gates.

The general test root now enables concurrency too, so production client tests
exercise the actual task path. The earlier single-threaded compile experiment
remains useful evidence of why guaranteed concurrency cannot be assumed. The
focused root remains available for quick I/O checks (now 32 tests including the
streaming relay, HTTP ownership and pure parsing cases).

An executable test exposed a concrete ownership detail: on this Zig 0.17.1 POSIX
backend, canceling `Child.wait` clears its `Child` value and closes its pipes,
even though no successful wait result was returned. Calling `kill` afterwards
on that cleared value is not a child-ownership strategy. The candidate waits
through a pipe-less local view and transfers ownership only on success, retaining
the original identity for cleanup on cancellation. Both canceled-wait cleanup
and successful status transfer are tested. This is a tested composition, not a
claim that nonblocking native reaping is inherently necessary. Callers must not
wait/kill the same child concurrently with it.

The live HTTP proof uses ordinary `std.http.Server` and `std.http.Client`, an
ephemeral port, and a request-arrival handshake—not sleeps or an external peer.
It checks a fast exchange while another waits for headers, cancellation of the
stalled exchange, and a subsequent unaffected exchange. Reader-wrapped failures
are unwrapped so cancellation is not accidentally treated as a generic read
failure. The live root also includes a named-Unix test for delayed response after
half-close and an explicit `POLL.HUP` observation after half/full close. This is
an observation test, not a new application poll loop or a proved replacement for
the old watcher.

### Ordinary HTTP exchange candidate (not yet wired into the service owner)

`command/mcp/http_request.zig` now provides a scoped ordinary `std.http.Client`
exchange using the **same `http_response.Reply` parser** as the existing HTTP
transports. `envelope.zig` extracts pure JSON-RPC validation from the broker,
removing the parser's import cycle through service/transport code; the broker's
public validation API remains an alias. Allocation failure now remains
`OutOfMemory`, rather than being reported as invalid JSON.

Each exchange owns its client/TLS/request in one task. A second task enforces one
absolute awake-clock deadline from entry through connection setup, request send,
headers, body, and bounded event-queue puts. An owner-supplied earlier deadline
also covers queue time and cannot extend the configured timeout. Redirects are
returned to shared policy without following them; there is no retry/replay loop.
Request cleanup explicitly marks the connection closing before `Request.deinit`;
its short-circuited reuse path therefore does not drain an unfinished body on
policy failure or cancellation. Result arenas have stable addresses and explicit
owners, and losing successful results are destroyed after cancel/join.

Parsed server messages can be sent to a bounded queue **before the exchange
completes**. Each queued message owns its bytes and carries an owner-assigned
exchange identity; failed/canceled puts free their payloads. The receiving owner
must dispose messages even from retired exchanges. The live root now exercises
the candidate, rather than a separate test-only client, for:

- overlapping calls and isolated cancellation during pending headers;
- cancellation after a parsed server request in an unfinished chunked body;
- a server request answered by a separate POST while the original exchange is
  pending, followed by a fragmented matching SSE result **before stream EOF**;
- absolute deadline expiry with headers held, and with an unfinished body;
  header/event handshakes must arrive before the supplied deadline expires;
- actual auth/session/protocol/Accept headers and response session metadata;
- redirect/404/content-type/duplicate-session/wrong-ID failure policy, RPC errors,
  accepted notifications, missing replies, and DELETE/405. Error-header peers
  deliberately never end their bodies, detecting accidental draining/replay.

Portable tests exercise configuration/metadata limits, expired deadlines,
result-arena cleanup, event transfer/closed queues, every allocation failure in
those paths, and cancellation of a send to a full event queue. The focused root
now has 32 tests (the original eleven, six relay tests, and fifteen HTTP/parser/
envelope cases).
These prove ownership and pure policy, **not live HTTP**. The HTTP candidate is
not selected by the legacy production owner, and `http_native.zig`/the custom
fiber machinery still need removal with the session replacement.

### Network-enabled macOS evidence and reopened cancellation gate

Sandbox network permissions now permit TCP and named Unix sockets. All six
ordinary HTTP cases above pass on this macOS arm64 runner. The Unix observation
initially failed because Darwin returned no HUP with `poll.events = 0`; requesting
`POLL.OUT` gives half-close=false/full-close=true while preserving the delayed
half-close response. The observation now requests OUT and passes. **This is not
a blocking watcher replacement**: OUT is normally ready on a live socket, so
looping on it would spin. Gate 3 remains open.

`service/connection.zig` is a typed socket connect/relay candidate, not wired into
production. Its live tests cover exact large binary duplex traffic, response
footer after request EOF, 32 repeated clients, read/write cancellation and closed
peer failure. Darwin can report `SocketUnconnected` on closure; the test accepts
that concrete transport failure as well as pipe/reset, not a generic wrapper
error. These five tests and the in-process reduced cancellation test have passed
in complete 28-test runs. **Repeated cold runs also hung**, so those green runs
are not cancellation acceptance.

The hang reduces to a stdlib-only composition: a future owns a two-task Select;
one task puts a handshake into a queue and completes; the other waits on an empty
queue; the parent receives the handshake and cancels the owning future. This
intermittently fails to join on Zig 0.17.1/macOS. It reproduces without sockets,
files, native application handlers or transport code, with both Select and Group
variants, and in a separate executable using application `init.io`. A direct
single-queue waiter passed the small comparison runs. The subsequent investigation
below identifies swallowed cancellation in stdlib allocator stack tracing; this is
not evidence that nested task ownership is
inherently unsupported.

The fixture now has `runtime-nested-cancel`, and `mcp_runtime_test.zig` runs eight
fresh processes with independent two-second absolute deadlines. The latest live
run reports **28 passed, one failed**: the first cold application-runtime attempt
timed out; that child was killed/reaped. No skip or passing runtime gate is
claimed. Earlier queue/child proofs and production task paths need revalidation
against this cold nested-cancellation failure before broad replacement proceeds.

`test-mcp-live` now runs through the private Zig `mcp_live_runner.zig`, with a
15-second absolute **process-level** deadline. An in-task timeout cannot protect
a test whose cancel/join itself hangs. Two orphaned investigation test processes
were identified and killed; subsequent bounded runs left none. Use the build
entry point, not an unguarded direct run of the socket test root, when diagnosing
this failure. The runner is built by the graph, not installed or an external
fixture dependency. Linux runtime, stalled DNS/connect, the full-disconnect
watcher, signal/endpoint lifetimes and TLS acceptance remain open.

Before the new cold-start regression was isolated, `zig build test` and
`zig build test -Dno-curl-dep=true` passed on this host, including the focused
32-test concurrent artifact. Those results do not settle the reopened runtime
gate above. The legacy general suite still
has skipped cases (13/default, 16/no-curl in the recorded run); those are not
new proof coverage or full live acceptance. Both new test roots and the fixture
also cross-compile for Linux/macOS x86_64/aarch64. These results do not close the
remaining endpoint, disconnect, process/signal, streaming/deadline, or TLS gates.
A `ReleaseSmall` build with `-Dsplit=service,mcp` also passes a real launcher
`service send` echo smoke check for both default and no-curl choices using the
private Zig fixture. This is a split-dispatch/send check, not live MCP or full
build/layout-matrix acceptance.

### Cancellation root cause and upstream resolution

A standalone Debug fixture reproduced the hang on the fifth cold launch. A
macOS `sample` and LLDB attachment showed the main thread joining the outer
future while the owner remained in `Select.await`/`Queue.get`. The owner had the
correct future identity and unblocked cancellation protection, but its Threaded
status was already **canceled** (acknowledged), not pending cancellation. Its
subsequent futex syscall therefore had no cancellation owner.

Instrumentation in a **temporary copy** of the installed standard library caught
that acknowledgement during this call chain:

```text
Threaded.groupConcurrent -> Group.Task.create -> SafeAllocator.alloc
  -> captureStackTrace -> debug.captureCurrentStackTrace
  -> StackIterator.next -> MachO.unwindFrame -> SelfInfo.findModule
  -> Mutex.lock -> futexWait -> Syscall.start -> error.Canceled
```

`StackIterator.next` catches the unwind error and falls back to frame-pointer
unwinding. Allocation and task spawning then succeed, but the application's
cancellation has been consumed by diagnostics. This explains why the owner can
subsequently sleep forever and why the cold Debug allocation interleaving
matters. Neither a socket mechanism nor an application signal handler is needed.

Upstream already fixes this exact class of defect:
[`0aab22eb30a9ead12a93cd967426637d8ff35a70`,
“std.debug: do not collect task cancellations”](https://github.com/ziglang/zig/commit/0aab22eb30a9ead12a93cd967426637d8ff35a70).
The patch blocks cancellation around stack capture/printing and restores prior
protection afterwards. This is stronger evidence than inferring a general
Threaded limitation from the failing test. Ziggit searches for `SafeAllocator
cancel` and `cancel stack trace` did not supply this exact diagnosis; the
upstream source and commit did.

Diagnostic verification on this macOS arm64 host:

- Installed Zig 0.17.1 standard library: cold fixture hang reproduced and sampled.
- Temporary library copy, with cancellation protection added to stack capture:
  **100/100** fresh standalone fixture processes passed.
- With that temporary copy selected through `ZIG_LIB_DIR`,
  `zig build test-mcp-live --summary all`: **29/29 passed**, including all eight
  cold application-runtime subprocesses and socket relay cancellation.

The installed compiler/library has **not** been edited. Those patched-library
runs are conditional diagnostic evidence, not acceptance on the unmodified
installed toolchain.

The user approved a temporary skip for the two reduced nested-cancellation
regressions when macOS builds enable SafeAllocator's default stack capture. The
guards inspect `SafeAllocator.Options.stack_trace_frames`, not just the allocator
name: on this toolchain ReleaseSafe still uses SafeAllocator, but defaults to no
allocation stack capture, so the tests remain enabled there. Other cancellation
and transport tests remain enabled. Guard comments link to the removal TODO in
`dev/IDEAS.md` and the upstream commit.

Verification using the **unmodified installed Zig 0.17.1**, without `ZIG_LIB_DIR`:

- `zig build test-mcp-live --summary all`: **27 passed, 2 skipped, 0 failed**.
- `zig build test-mcp-live -Doptimize=ReleaseFast --summary all`:
  **29/29 passed**, including the eight cold application-runtime processes.
- `zig build test-mcp-live -Doptimize=ReleaseSafe --summary all`:
  **29/29 passed**, with those regressions enabled as well.

This establishes the local no-allocation-stack-capture path, not acceptance of
Debug cancellation in the affected stdlib. Remove the guards after updating to a
toolchain containing the upstream fix and rerun Debug coverage. Linux, TLS,
full-disconnect watcher and endpoint/signal gates remain separate obligations.

### Full-disconnect watcher investigation

The next proof slice checked whether ordinary stdlib operations can replace the
full-close watcher while retaining the current request-EOF wire. No production
replacement is selected yet.

Community guidance consulted:

- [Expose Io polling to consumer](https://ziggit.dev/t/15511), especially
  [Lukáš Lalinský's reply](https://ziggit.dev/t/15511/3): the interface does not
  currently expose readiness polling. His follow-up links
  [Add net_poll to Io.Operation, #35306](https://codeberg.org/ziglang/zig/issues/35306).
  That issue is closed without an explanatory implementation reference in its
  timeline; closure alone is not evidence that the operation exists.
- [Allow to poll file descriptors without reading/writing, #35608](https://codeberg.org/ziglang/zig/issues/35608)
  remains open in the fetched upstream response. Its comments link #35306 and
  say an implementation was planned but not being worked on at that point.
- [Handle clients with std.Io.Batch](https://ziggit.dev/t/15345/12): Batch is
  completion-based, not a readiness replacement. Tasks/Select compose available
  operations; they do not manufacture a missing full-disconnect observation.
- [State of networking in std.Io](https://ziggit.dev/t/16553), including the
  discussion of missing poll operations and backend-specific workarounds.

The installed Zig 0.17.1 `Io.Operation`/stream interface and the fetched upstream
master `Io.zig` do not expose the proposed poll operation. This is a specific
surface observation, not proof that Zig cannot implement this behavior.

An additional temporary, stdlib-only ReleaseFast executable tested eleven public
`std.posix.poll` masks on **real named Unix streams** on this macOS arm64 host.
For each mask it connected/accepted, shut down the client's send half, consumed
server-side read EOF, observed readiness with a bounded 25ms wait, then fully
closed the client and observed again. No sleeps, payload probes, foreign peers,
or application C bindings were needed:

| Requested interest | After write-half-close | After full close |
|---|---|---|
| none, ERR | no event (timeout) | no event (timeout) |
| IN, PRI, HUP, PRI\|HUP, RDNORM, RDBAND | HUP (with requested read bits where applicable) | same HUP |
| OUT, WRNORM, WRBAND | writable | HUP |

Thus requesting HUP explicitly is **not** a solution: it also reports HUP after
half-close. Writable interest distinguishes the states, but is already ready
while the caller is still reading; repeating that wait without another blocking
condition spins. The existing OUT snapshot test remains correct and useful, but
is not an ongoing event-driven watcher. Apple's
[`sys_generic.c` poll registration/callback](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/sys_generic.c)
corroborates the observation: HUP interest registers a read filter; write
interest registers a write filter. No OS implementation was copied into m8.
The temporary source/results live under `.mob-space/` as `m8_disconnect_masks.zig`
and `m8-disconnect-mask.log`, not as a new installed probe or acceptance product.
These measurements are macOS evidence only.

Reading again after request EOF cannot distinguish these states. Waiting for a
nonempty response write to fail detects loss too late to cancel work while its
result is pending. Zero-byte probes are not an accepted disconnect mechanism.

The user explicitly approved **timer-backed OUT snapshots**, conditional on
watchers existing only for outstanding client interactions and being fully joined
when those interactions finish. This relaxes the event-driven-only goal without
changing the wire, adding a dependency, or keeping a native watcher exception.
An upstream full-close wait remains the eventual replacement; rewriting the wire
or disguising the old native watcher is not selected.

`service/connection.zig` now contains `waitForFullClose`: check cancellation, make
one nonblocking public `std.posix.poll` observation, and sleep on `io` for 25ms
before checking again. HUP/socket error ends the wait; an invalid handle is an
error. It borrows the stream, sends no bytes, changes no flags and allocates no
state. Detection can lag by one interval plus scheduling. The request owner must
start it only after request EOF and cancel/join it when work and response delivery
finish, before closing the socket. No service-wide task or idle timer exists.

Five additional live tests call this actual candidate, with pending queue work
standing in for an upstream call. They prove:

- Half-close preserves an exact response delayed across several sample periods;
  successful delivery joins the canceled watcher before closing the stream.
- Full close cancels and joins the outstanding work, including close before
  watcher startup.
- Canceling the owner joins both pending work and the watcher.
- Canceling just the watcher leaves the borrowed socket usable and injects no
  probe bytes into its subsequent response.

On the unmodified macOS arm64 toolchain, `test-mcp-live` now reports **32 passed,
2 known allocator-related skips in Debug**, and **34/34 passed in ReleaseFast**.
Five additional ReleaseFast runs passed. The live root, fixture and process runner
also cross-compile for Linux x86_64 GNU. On the existing ARM64 Linux Lima VM,
Zig 0.17.1 `aarch64-linux-musl` artifacts pass **34/34 live tests in Debug and
ReleaseFast**, with no skips, including five additional ReleaseFast runs. The
VM runs Linux 7.3.0-9-generic. The private runner enforces its existing
15-second process deadline; no guest Zig installation or new fixture runtime is
needed. These runs exercise ordinary HTTP, socket relay/cancellation, all five
full-close watcher lifecycles, and cold application-runtime cancellation.
The candidate is **not yet wired into the legacy session owners**, and
`mcp/disconnect.zig` must be removed with their replacement. Gate 3 has passing
macOS and ARM64 Linux lifecycle proofs, not a completed production migration.

## Peer PID and detached-session backend

`connection.peerPid` uses the approved existing POSIX backend. A spawned Zig Unix
peer proves the result equals the separate child's PID and leaves its socket
usable for an exact byte exchange. Invalid handles fail visibly. The production
`list --active`/`stop` query shares this implementation; no peer UID policy is
added. macOS live results are 33 pass/2 known skips in Debug and 35/35 in
ReleaseFast; ARM64 Linux Debug and ReleaseFast pass 35/35 with statically linked
artifacts.

Detached startup uses `std.posix.system.setsid` without a custom binding. The
existing macOS startup regression confirms handoff, session/group separation and
absence of inherited pipeline descriptors. Project tests/launcher compile for
macOS and no-curl ARM64 Linux. Broader endpoint/process replacement remains open.

## Endpoint filesystem boundary proof

Filesystem-owner metadata and creation-time restrictions use the approved existing
POSIX backend, without new bindings or linkage. Linux retains its stdlib `statx`
path; macOS uses the backend's `fstat`/no-follow `fstatat`. This preserves the
existing filesystem authority checks, not peer-UID authorization.

Seven named endpoint tests (plus their anonymous import test) pass on macOS and
statically linked ARM64 Linux in Debug and ReleaseFast, with five Fast repetitions
on each platform. The focused tests exercise the production endpoint helpers:

- Handle/path metadata agree; a symlink is inspected without following it.
- Owned service directories start private and narrow the same opened inode;
  read-only lookup rejects loose permissions, and symlinks leave targets untouched.
- A test-local bind observer delegates to the real `Io` backend and inspects the
  socket before the helper's chmod. Under ambient umask zero, it is already
  user-only at bind; the ambient mask returns on both success and failed rebind.
- Existing startup-lock tests retain inode/content and reject symlink/hardlink
  substitutions. Listener cleanup preserves socket, file and symlink replacements.

Linux permission narrowing requires a chmod-capable directory handle. The helper
opens with iteration capability whenever creation permits narrowing, rather than
passing an `O_PATH` handle to `setPermissions`. The live regression exposes this
failure without changing owner or no-follow policy.

General project tests/launcher compile on macOS and no-curl ARM64 Linux after this
slice. These are endpoint foundation proofs, not startup-contention, stop/signal,
or complete endpoint/process migration acceptance.

## Ordinary HTTPS fixture proof

Four live tests use the ordinary stdlib exchange candidate: trusted HTTPS returns
an exact JSON-RPC body, a trusted certificate fails for the wrong hostname, a
private bundle without the issuer fails, and the public `run` path rejects the
private CA under system trust. Each exchange owns its client. A test-only seam
supplies a private DER trust bundle and fixed validation time; production has no
trust override. No machine trust store is modified.

The approved installed OpenSSL `s_server` supplies TLS only. Zig writes checked-in
credentials into a temporary directory, observes readiness and the decrypted
request through pipes, supplies the HTTP response, and cancels/joins before pipe
and directory cleanup. Each scenario has a five-second cancelable deadline; the
whole live binary retains its independent 15-second process limit. The
[fixture README](../tests/fixtures/tls/README.md) documents OpenSSL selection.

- macOS ReleaseFast: 39/39 pass with installed OpenSSL 3, plus ten repeated runs.
- macOS ReleaseSafe: 39/39 pass, plus five repeated runs; both cold cancellation
  regressions run without skips because default allocator stack capture is off.
- ARM64 Linux static Debug and ReleaseFast: 39/39 pass with installed OpenSSL 4;
  three ReleaseFast runs pass under the existing process runner.
- macOS Debug initially passes 37 tests/2 approved skips, including all TLS cases,
  but repeated execution also hangs in the existing pending socket-read cancel
  test before TLS. A bounded reproduction samples the relay in `Select.await`,
  its canceler waiting for join and the output task in `recvmsg`. Scratch stdlib
  instrumentation then records `Syscall.start` acknowledging cancellation with
  stack capture active in that same test before the same hang. This confirms the
  known stack-capture cancellation consumption, not a TLS failure. The existing
  approved allocator-diagnostic workaround also guards this reproduced test;
  it still runs on macOS ReleaseSafe/ReleaseFast and Linux. With the narrow guard,
  unmodified-toolchain Debug passes 36 tests/3 skips, plus ten repeated live runs.
  Acceptance uses no allocator warmup or installed-toolchain edits. Guard removal
  stays tracked in `IDEAS.md`; passing guarded tests does not mean Zig's defect
  is fixed.
- The portable I/O root still passes 32/32 without OpenSSL.

These are candidate foundation proofs, not production-owner HTTPS integration.

### Real named-service CLI lifecycle

`service_cli_test.zig` also launches two real `service connect` processes before
supplying either input. Both must return their exact binary payload, empty
diagnostics and status zero. The private Zig `service-peer` exclusively creates
a launch marker, so a competing launch fails visibly rather than being counted
as reuse. The marker records a PID for observation only; `stop` receives only
the service name and instance, never that PID.

The test verifies:

- reuse without a launch command after both connectors exit;
- unchanged launch evidence and `list --active` output;
- peer-identified SIGINT stop while a separate client holds an open connection;
- EOF for that client, refused connections and inactive listing after stop;
- the expected no-matching-service diagnostic on a second targeted stop;
- a retained stale socket, successful restart and joined connector cleanup;
- explicit stop and refusal for the restarted service too.

The test has a ten-second cancelable deadline; focused acceptance also uses the
existing independent fifteen-second process runner. The two CLI tests (twelve
send cases plus this lifecycle) pass five repetitions each in Debug and
ReleaseFast on macOS and static ARM64 Linux. These launches overlap process
lifetimes; they do not force a particular startup-lock interleaving. The socket
connector uses the typed connect and relay described below.

### Signal boundary and task-owned startup wait

The signal scope uses the approved existing POSIX backend for local PID lookup,
Darwin wake-pipe writes and errno preservation. Linux keeps its raw write, which
does not mutate libc errno even in a libc-linked build. The handler remains a
nonblocking self-pipe notification, not an `Io` call in signal context. The
saturated-pipe test verifies interruption state and Darwin errno preservation.

The supervisor races one owned child-wait task against the connector's control
byte and interruption. All tasks join before child identity or handoff is
examined. Canceled waits retain child ownership for group cleanup; a successful
reap or real wait failure that races release prevents handoff. There is no
application `WNOHANG` polling or direct `std.c` reference in `process.zig`.

A new real-CLI test verifies exit-before-readiness failure and INT/TERM/KILL of
a connector while its fixture has consumed the endpoint but has not bound a
socket. The marker only observes the child PID; cleanup belongs to the connector
and supervisor control pipe, including when SIGKILL prevents connector defers.
Success requires the pending service to be terminated and reaped, not merely
losing its socket. The three CLI tests and saturated-pipe test pass 4/4 for five
repetitions each on macOS and static ARM64 Linux in Debug and ReleaseFast.
The existing detached-session/descriptor handoff and closed-control failure
regressions also pass 2/2 per platform and optimization. General test compilation
passes for all four combinations. The new tests use only Zig peers; legacy
shell/fork process regressions remain pending behavioral replacement.

### Typed production socket relay

The connector transfers its owned, blocking Unix socket into the stdlib stream
relay and races it against the existing interrupt task. All tasks join before
the socket closes; stdin/stdout remain borrowed. Typed connect retains the
one-second deadline, signal wake and absent/busy error distinctions.

Each input chunk flushes before another stdin read, so small interactive writes
reach the peer before request EOF. Input EOF half-closes only the send side and
continues draining the response. Response EOF cancels and joins pending input;
already completed input failures remain visible, while cancellation itself is
not a transport failure. A peer closed before either direction progresses may
therefore complete through response EOF or report a real write error, depending
on which direction observes it first.

A focused live test keeps the input pipe writer open, observes a byte at the
peer before EOF, sends an exact response and closes the peer, then verifies the
relay joins and leaves borrowed input usable by its next owner. Real CLI tests
exercise small binary streaming with stdin open, INT/TERM statuses 130/143 with
empty diagnostics and service reuse, and peer stop causing connector status 0
and output EOF without closing stdin.

The live root passes 40/40 on macOS ReleaseFast and static ARM64 Linux Debug/Fast;
macOS Debug passes 37 with the same three established allocator-diagnostic skips.
Each combination passes five repetitions through the independent fifteen-second
runner. All three CLI tests pass five repetitions in those four combinations.
General test compilation passes for macOS and no-curl ARM64 Linux Debug/Fast;
the portable I/O target also passes. No new skip or backend exception is added.

### Typed connect backlog proof and unresolved refusal policy

- A real listener with backlog one fills dynamically, without assuming the
  kernel's queue capacity. Successful streams remain owned until cleanup.
- Static ARM64 Linux queues two streams, then typed blocking connect reaches its
  200ms deadline and cancels/joins. macOS queues one, then refuses immediately.
- After saturation the pathname retains its inode and socket kind. Draining the
  successful connects permits a retry on the same listener; exact retry bytes
  also detect an unwanted queued stream from a canceled attempt.
- The 41-test live root passes five repetitions per platform and mode:
  macOS Debug 38 pass/3 established skips, ReleaseFast 41/41;
  static ARM64 Linux Debug and ReleaseFast 41/41. Each uses the independent
  fifteen-second runner. No new guard or backend exception is needed.
- Typed-connect cancellation is proved. The accepted migration preserves current
  refusal/stale-recovery behavior rather than adding lifetime machinery.
  `connectSocket` maps `ConnectionRefused` into
  `ConnectFailed`; `existingSocket` treats that as absent. `removeStale` repeats
  the probe and checks inode identity, but a live saturated macOS listener can
  keep refusing at the same inode. This source path can unlink its live name.
- Connect refusal alone cannot prove staleness on macOS. Failing closed would
  preserve live endpoints but disable automatic recovery from ambiguous stale
  sockets. Preserving both behaviors requires a separate lifetime-ownership
  mechanism. The user accepts the existing rare saturation ambiguity rather
  than adding that mechanism. Production listeners use stdlib backlog defaults;
  no production connect or cleanup behavior is changed by this proof.

### Typed production connect

- `connectSocket` uses the proved typed connect/deadline operation, raced against
  the signal wake task. All tasks join before ownership transfers to the caller;
  unclaimed streams close even if connect succeeds while interruption wins.
- Missing/refused endpoints remain `ConnectFailed`; timeout/would-block remains
  `ServiceBusy`; access/permission failures remain `PermissionDenied`. Other
  errors stay visible rather than becoming evidence of absence.
- A successful completion also checks the absolute clock deadline, so delayed
  scheduling of the timer task cannot admit an expired connection. A controlled
  live test advances the observed clock after a real connect while withholding
  the timer completion, then verifies timeout and peer EOF.
- Inline tests inject backend errors and return real acquired sockets after
  cancellation. They verify timeout/interruption, exact close counts, joined
  completion and peer EOF. Existing listener tests retain blocking/CLOEXEC,
  replacement cleanup and startup-lock contracts.
- Focused CLI 3/3 and endpoint 7/7 pass five repetitions in macOS and static ARM64
  Linux Debug/Fast. The live root passes five final repetitions: macOS Debug
  39 pass/3 established skips, all other combinations 42/42. General compilation
  passes all four combinations; portable I/O tests pass.
- One earlier macOS Debug full-root run times out in the existing raw-stdlib
  half/full-close snapshot test. That path does not call the typed connector.
  Ten focused repetitions and five final full-root repetitions pass; the
  intermittent timeout remains unexplained, not fixed or suppressed.

### Failed startup-release fixture

- The closed-control regression uses a Zig child that closes stdin before
  publishing readiness, replacing its shell snippet. `Startup.finish(true)`
  must report failure with SIGPIPE at its default disposition and leave no
  child identity or pipe ownership behind.
- The focused case passes five repetitions in macOS and static ARM64 Linux
  Debug/Fast, plus an independent parent verification in each combination.
  General test compilation passes in all four combinations. The remaining
  fork-based detach/session and inherited-signal regressions are still pending
  replacement; this fixture does not claim to replace them.

## Persistent stdio owner and HTTP exchange preparation

### Production stdio

- `mcp stdio` initializes with typed reads raced against interruption, then runs
  one task coordinator for routing, client slots and serialized upstream writes.
- Local reads/writes and accept make independent progress. Write snapshots are
  freed after completion; retired slots remain owned until active operations join.
- Outstanding write-half-closed clients use the proved scoped full-close watcher.
  Generations isolate late completion events from reused slots.
- The old `legacySessionLoop` has no callers and is removed. Its deterministic
  pipe-read-fault case now exercises the task owner. A completed read failure
  retires without socket shutdown when no operation remains outstanding.
- Public Zig CLI tests cover initialization/server requests and the local barrier,
  exact escaped root URIs, duplicate IDs with reversed replies, slow-reader
  independence, fragmented/coalesced/unterminated frames, half-close, cancellation
  and late-result isolation, full close, and invalid/closed upstreams.
- Fixture request identity and marker acknowledgements replace scheduling-order
  assumptions that caused earlier intermittent Linux failures. The removed
  redundant shell routing fixture also emitted a literal `\\1` instead of an ID.
- Fresh CLI and migrated read-fault cases pass five repetitions per macOS/static
  ARM64 Linux Debug/Fast combination. The macOS explicit inline stdio root passes
  20 tests per run, five repetitions in both modes; this includes a transitive
  import test. The deterministic pipe read fault emits the expected ENOTSOCK
  diagnostic in Debug while the owner handles the recoverable error.
- macOS endpoint coverage passes 13 tests per run, five repetitions per mode;
  service CLI passes 3/3 and the prior live root passes 39/3 established skips in
  Debug and 42/42 in Fast, five repetitions each. General compilation passes on
  both platforms/modes. Inline stdio tests require an explicit module import;
  the general root's `stdio` filter alone does not discover them.
- This is not final no-native acceptance: remaining fork fixtures, shutdown
  error delivery, and the upstream pipe pump still need consolidation.

### HTTP exchange preparation, not owner integration

- `http_exchange.run` adds a scoped curl exchange alongside the old adapter API
  still required by the unmigrated HTTP owner. It shares the ordinary HTTP
  request/result/event types and response policy, not a new transport framework.
- Independent input, incremental output, owned child wait and absolute deadline
  tasks join before pipe/parser storage is released. Buffered stdout remains
  authoritative when curl exits before the reader completes. Unscheduled pipes
  retain cleanup ownership; expired work is rejected before request transmission.
- Both concrete exchange APIs recheck the absolute deadline after worker
  completion, rather than relying on timer completion ordering. The ordinary
  HTTP path destroys a late result before reporting timeout.
- Three default-curl live cases prove a 2 MiB JSON result after child exit,
  cancellation/deadline cleanup and subsequent reuse, and an actual server request
  answered via a second POST while fragmented SSE completes before EOF.
- These cases pass five repetitions in macOS and static ARM64 Linux Debug/Fast.
  Curl-only cases are explicitly skipped in no-curl builds, which do not invoke
  curl. The three established macOS Debug allocator-diagnostic guards are unchanged.
- Deterministic delayed-timer tests advance the observed clock only after the
  complete response marker is read, hold timer completion, and require timeout
  from both concrete APIs. They pass five repetitions per platform/mode.
  Final Linux no-curl live roots pass 43 tests/4 curl-choice skips; macOS default
  full roots pass 157/3 established skips in Debug and 160/160 in Fast, five times
  each, including transitive inline tests. Independent review finds no remaining
  consequential exchange/late-deadline ownership defects.
- The live root receives the selected build options. On macOS use the explicitly
  approved OpenSSL executable, not the incompatible default LibreSSL command.
  Earlier attempts with that default failed TLS setup and are not passing runs.
- This exchange-preparation checkpoint is historical. The production HTTP owner
  is now migrated and separately proved as described below.

## Production HTTP owner checkpoint

`command/mcp/http_session.zig` now uses the concrete stdlib/curl exchange functions
in production. One task mutates protocol/session/client state; scoped workers
perform typed accept/read/write/full-disconnect observation, interruption and HTTP
exchanges. A client's group owns its borrowed read buffer and in-flight write
snapshot until cancellation/join. Each exchange has a separate group and stable
payload/session storage. Monotonic exchange identities reject stale completions
and events; monotonic wrapped request IDs restore each caller's original ID even
when same-ID callers finish in reverse order.

An exchange-local task select forwards precompletion messages before its terminal
result into the owner queue. Messages own JSON **and session-header metadata**,
so an upstream initialize SSE request can receive a separate POST answer before
initialize completes. Both concrete APIs allocate these messages through their
caller allocator. A local thread-safe allocator budget preserves the existing
256 MiB aggregate cap across exchange/result arenas, event-queue allocations and
write snapshots, rather than counting only arenas currently visible to the owner.
Absolute transfer/client deadlines are also rechecked by the owner at dispatch
and completion, not only by timer-task scheduling.

The original profile validation/recovery policy remains structural. Expiry fails
in-flight uncertain calls without replay, reinitializes for future calls and
retains original server identity when capabilities still match. Shutdown DELETE
is best effort even for 404: it cannot move a stopping owner into failed/recovery
and leave shutdown waiting forever.

Fifteen public CLI scenarios in `mcp_http_owner_test.zig` cover the production
HTTP owner: status failures/recovery, session/header retention, initialization
and call-time SSE server requests with separate answer POSTs, fragmented matching
SSE, malformed/wrong-ID responses, no-replay timeout/drop, same-ID concurrency,
large UTF-8 bodies, and shutdown. The composition case runs
`mcp request -> service connect -> mcp stream`, overlaps two helper processes
whose local JSON-RPC IDs are both 1, sends a 256 KiB UTF-8 `--params -` body, and
checks authenticated DELETE HTTP 200 from `service stop`.

The final partitioned acceptance matrix passed on macOS and Linux: all eight
mono/split × curl/stdlib × Debug/ReleaseFast configurations, five independent
15-second-bounded runs of each filtered root (400 invocations per platform,
800 total). Scope is service-inline (5), service-cli (12),
service-cli-lifecycle (6), mcp-inline (64), stdio-cli (5), protocol-cli (9),
HTTP owner (15), and resource (3), plus I/O (38) and live (161 curl / 48
stdlib; 43 pass / 5 expected curl-only skips). Full non-MCP roots were
compile-only, not broad runtime acceptance. On macOS Debug/curl the live root
reports 158 passes and 3 established allocator skips; Fast/curl reports 161
passes. The branch Python protocol harness was deleted after approved review
and exit-leader verification on macOS/Linux (five runs each); branch
Python/native probes and pump acceptance are retired. The production HTTP
exchange now checks the absolute deadline before propagating parser errors;
the configured one-second timeout is unchanged. The interim test-only 500 ms
workaround was reverted after review. The recorded historical failures and
exact final evidence are in
[docs/mcp.md](../docs/mcp.md#acceptance-status); do not treat their older
pending/smoke-only claims as current.

The production stdio owner now uses the approved bounded best-effort failure
reply flush: typed writers share an absolute 250 ms window, then stalled writers
are shut down and joined before descriptors close. This removes the native
production stdio send/nonblocking mutation without widening the deadline or
changing other production policy. The healthy-delivery and stalled-writer
isolation tests are included in the final filtered acceptance roots. This is a
focused acceptance checkpoint, not a declaration that every merge criterion has
been audited or satisfied.

## Target design

- Let the application choose its `std.Io` runtime. Pass `Io` through existing
  context plumbing. Start with stdlib Threaded/production `init.io`; do not build
  or import a scheduler. Tests needing concurrency must actually enable it.
- Express a connection or exchange as sequential protocol code in a task.
  Blocking-looking I/O yields control through the runtime, not an application
  readiness state machine or stack-switching adapter.
- Give the upstream MCP session **one state owner**. It alone assigns wrapped
  IDs, maintains routing and session generations, gates initialization, and
  decides cancellation, expiry, failure, and shutdown policy.
- Use bounded typed queues for actual communication with that owner. Queue
  messages must own their payloads or have an explicit acknowledgement/lifetime;
  they cannot borrow a task arena that is freed before consumption.
- Keep independent byte directions independently progressing. Request write EOF
  completes input, not the response or the request's cancellation lifetime.
- Scope every task, pipe, child, socket, request buffer, and result. Cancel and
  join before destroying what a task can touch. Preserve cancellation through
  reader/writer error wrappers. Do not fire and forget.
- Use ordinary `std.http.Client` exchanges in the no-curl build. Preserve the
  existing provider-style curl choice without duplicating session policy.
  Distinct HTTP exchanges need not share one mutable request/TLS object.
- Keep service lifecycle and byte relay protocol-blind. Reuse one bounded child
  exchange/relay mechanism for `service send`, one-shot MCP clients, and curl
  where the behaviors genuinely match; do not add a universal transport engine.
- Keep useful pure logic: ordered parameters, JSON-RPC validation, tool schema
  projection, and incremental JSON/SSE parsing. Rewrite I/O-heavy glue freely.

## Requirements the pattern does not automatically solve

A task blocked on a second read after request EOF cannot infer whether its peer
only closed its write half or fully disappeared. A queue cannot create that
missing observation. Prove cancellation-on-full-disconnect without truncating
valid delayed responses before declaring the old watcher unnecessary.

Likewise, connected peer identity for `stop`, creation-time socket privacy,
no-follow ownership checks, stale-path replacement safety, detached process
ownership, signal delivery, and descendant cleanup require concrete designs and
live Linux/macOS evidence. They are not solved by naming `Io.Group`.

Investigate community patterns and executable stdlib compositions first. Do not
claim impossibility from a brief source scan, weaken the behavior, disguise a C
boundary, or add a dependency to get past a failed proof. If an essential
requirement and the constraints still conflict after serious investigation,
bring the exact reproduced conflict and clean alternatives to the user. No
silent fallback is approved.

## Meaning of tight

Fewer independently maintained mechanisms and clearer ownership—not fewer
`std.c` spellings, arbitrary line-count reduction, or hiding complexity in tests.
The merge result should have one session policy, thin transport adapters, a
small protocol-blind service layer, and Zig-owned contract tests. No Python
files or invocations added by this branch, no custom HTTP fibers/vtable, no
native compatibility layer, no unnecessary probe products, and no stack of
contradictory implementation handoffs presented as current instructions.
