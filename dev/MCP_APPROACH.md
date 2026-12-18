# MCP approach: Zig architecture, not C-call replacement

## Decision and authority

Use community implementations as architectural guidance, **not dependencies**.
Build this feature with the Zig toolchain and the repository's existing patterns.
No Zio, libxev, Dusty, TLS package, Python test harness, or other new dependency
is approved. Any dependency proposal requires a strong, explicit argument and
user review; it is not a fallback implementation detail.

**No application or test `std.c` references are acceptable.** This includes
aliases, types, constants, probes, fixtures, and platform branches, not just
function calls. Moving them to a compatibility namespace, `@cImport`, handwritten
extern declarations, copied platform machinery, or a helper executable does not
satisfy the architectural goal. Standard-library internals and macOS's system
linkage are not application source dependencies to rewrite; do not confuse
"no application `std.c`" with "an OS has no ABI."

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
also cross-compile for Linux x86_64 GNU; Linux execution remains unverified.
The candidate is **not yet wired into the legacy session owners**, and
`mcp/disconnect.zig` must be removed with their replacement. Gate 3 now has a
selected design and passing local lifecycle proof, not Linux acceptance or a
completed production migration.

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
