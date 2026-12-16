# MCP/service architecture audit against main

## Executive assessment

There is a substantial **design simplification opportunity**, not a measured
promise of massive CPU or binary-size savings. The problem is systemic:
independent loops repeatedly compensate for a flag-only signal model, lifecycle
ownership is distributed, and some supposedly concurrent paths perform blocking
writes outside their scheduler. Changing poll to Batch did not resolve those
architectural issues. Earlier reports gave API substitutions and passing offline
tests too much weight.

This is a read-only implementation audit of the current `git diff main`,
including the dirty initialization-read experiment. No implementation was
changed for this audit. The diff includes roughly 5,000 Zig lines across the
MCP/service modules and their Zig tests, plus Python/shell tests, build/registry
changes, and substantial planning/history material. The large development
ledger is not executable complexity. References below are current working-tree
line numbers, not immutable revision anchors.

The review distinguishes code-confirmed failure paths, architectural debt,
local experimental evidence, and unverified runtime scenarios. It is not a
claim that every path has been exercised on both platforms.

## What went wrong in the engineering approach

1. **Started with API substitutions instead of an event/lifetime model.**
   Replacing handwritten declarations, then reads/writes, then poll storage did
   not answer who owns cancellation, accepted sockets, queues, child groups,
   and deadlines. Some of those migrations are useful, but not completion.
2. **Mistook an abstraction's scope for the platform's capability.** Batch has
   no accept tag; that does not mean Zig cannot multiplex accept tasks or that
   periodic signal checks are required. `Io.Select` is a generic function, not
   a `pub const` declaration; narrow searches can even miss its existence.
3. **Retained flag-only interruption and repeatedly paid for it downstream.**
   A timeout check was presented as a Zig workaround instead of debt in our
   signal integration. The HTTP driver even has its own separate flag/handlers.
4. **Conflated bounded transfer buffers with bounded systems.** The service
   pump is bounded; broker clients, partial frames, output queues, HTTP jobs,
   and one-shot output collection are not globally bounded.
5. **Overread validation.** Socketpair/fork and protocol tests establish useful
   properties, not named-socket persistent-session/HTTP correctness. The full
   acceptance matrix exists but cannot run in this sandbox. Small artifact-size
   deltas do not establish an overall architectural improvement.

## 1. Event and wakeup inventory

| Location | Current mechanism | What it is really checking |
| --- | --- | --- |
| `mcp/client.zig:92–97` | Batch, 100 ms | Signal flag during pipe exchange |
| `service/pump.zig:109–112` | Batch, 100 ms | Signal flag during bounded relay |
| `mcp/stdio.zig:191–208` (dirty patch) | Batch, 100 ms | Signal flag during initialization read |
| `mcp/stdio.zig:307–329` | poll, 250 ms | Signal flag **and pending-client disconnect probes** |
| `mcp/http_driver.zig:331–383` | poll, 50 ms | Separate signal flag and active-job deadlines |
| `mcp/http_driver.zig:135–148,178–217` | poll, at most 50 ms | Lifecycle/DELETE deadlines plus interruption |
| `service/process.zig:59–67` | WNOHANG + 10 ms sleep | Child termination plus interruption |
| `service/process.zig:203–224` | WNOHANG + 20 ms poll | Child termination plus startup-control messages |
| `service.zig:206–222,436–446,470–492` | Retry/poll/sleep counts | Bounded connect, lock acquisition and endpoint discovery |
| `service/process.zig:95–117` | Repeated probes and grace waits | Whole process-group teardown, including descendants |

These are not all busy-spins. Most block between checks. But they mix **I/O
readiness, external interruption, child exit, full disconnect, and deadlines**
in ad hoc ways. A clean wait should wake for a represented event, or the next
actual deadline. An idle flag-check tick is not itself a deadline.

### What has actually been established

* Installed Zig 0.17.1 has `Io.Select` (`std/Io.zig:1496`), Group/Future
  cancellation, and cancelable Threaded POSIX accept. The latter checks Io
  cancellation after EINTR; worker cancellation uses internal SIGIO signaling.
  These APIs are real alternatives to manually scheduling every operation.
* On Threaded, task concurrency uses worker resources; `async` can execute
  eagerly and is not a guarantee of independent progress. The single-threaded
  test setting is not the production executable configuration (`build.zig:80`
  versus `:123–131`). Neither a blanket thread ban nor assuming workers are free
  is adequate analysis: measure a bounded candidate.
* Batch supports file/socket operations but not accept/readiness. Evented
  backends are not interchangeable complete implementations here: installed
  Dispatch/Uring accept is unavailable and Kqueue accept is TODO. That is a
  specific installed-backend fact, not a language-wide impossibility claim.
* A local `zig test -fsingle-threaded -lc` prototype passed: a Batch waited
  indefinitely on an upstream read and a signal-pipe read with `.none`. SIGINT
  wrote the nonblocking wake pipe. No timer or worker was needed. This proves
  the handshake's signal-check timeout is avoidable; it is not yet production
  signal lifecycle code.

### A crucial additional event: full disconnect after write-half EOF

At `stdio.zig:314`, a client with EOF and no queued output is excluded from
poll, even while its request remains pending. `:323–329` periodically probes
it with a zero-byte send. Removing the 250 ms timeout after adding only a
signal pipe can therefore leave a disconnected caller uncancelled indefinitely.

Local macOS socketpair experiments confirmed:

* read EOF follows peer `shutdown(SHUT_WR)`;
* `poll(events=0)` returned no events both after half-close and after full close;
* zero-byte send succeeded after half-close and failed EPIPE after full close;
* a kqueue write filter with EV_CLEAR, after draining the initial writable edge,
  produced no event for peer write-half EOF and an EV_EOF event for full close.

This is evidence of a **platform event-driven route**, not a completed portable
solution. Validate Linux separately and use an honest platform boundary if
needed. Do not replace the timer with a permanently readable EOF watch or a
permanently writable watch; that creates the very busy loop we want to avoid.

## 2. Code-confirmed failure paths to fix before larger rewrites

### A. Blocking HTTP output bypasses the scheduler — high priority

`http_driver.zig:32–45` forwards worker events through synchronous stdout
writes; `:398–424` delivers job results the same way. `broker.zig:26–29` uses
`File.writeStreamingAll`. If the reader stops draining, that write can block
while job deadlines and `wasInterrupted()` checks cannot run. The stdlib's Io
cancellation is not automatically the driver's separate boolean flag.

This is not merely idle inefficiency: the advertised timeout/control behavior
is suspended under output backpressure. The blocking condition is evident in
code; an end-to-end blocked-output regression is still required. Keep outbound
control/results in a bounded queue drained by the same scheduler, or use an
explicitly cancelable owner task. Do not add another independent timeout loop.

### B. HTTP waitpid loops can genuinely spin — high priority, conditional trigger

`http_driver.zig:152,173,215,389` use
`while (std.c.waitpid(..., 0) < 0) {}`. They retry persistent failures such as
ECHILD forever, not just EINTR. This is an actual potential tight loop, unlike
the timed readiness waits. The code defect is certain; this audit has not
established a common normal-workload trigger. Cleanup at `:322,433,458` also
uses one-shot waits without a consistent EINTR/error policy.

Centralize owned-child reaping with explicit success, EINTR retry, and terminal
error handling. Do not infer that leader exit means all descendants have gone.

### C. A client read failure escapes the shared broker — high priority

`stdio.zig:98–101` maps every negative read to ReadFailed. The caller at
`:476–482` handles PeerEof only and propagates other failures out of `run`,
tearing down the shared session. A connection-local reset/read failure should
not automatically fail unrelated clients. EAGAIN/EINTR also need explicit
handling, not accidental whole-session failure. The blast radius is visible
in source; platform-specific reset reproduction is still to be added.

Define per-client failure/cancellation separately from upstream/session failure.
Do not turn normal read EOF into cancellation: response direction stays valid.

### D. Acquisition is not consistently paired with ownership — medium priority

* `stdio.zig:335–351`: raw accepted sockets get nonblocking mode but **not
  CLOEXEC**; if `clients.append` fails the new fd is not closed. The existing
  `service.zig:817–840` CLOEXEC test exercises stdlib Server.accept, not this
  production raw-accept path. A claim that production accepted sockets were
  thereby covered was incorrect.
* `stdio.zig:229–232,299–303`: outer client cleanup frees arenas but does not
  close still-live client fds. Normal branches close explicitly; propagated
  errors bypass them. The executable usually exits afterward, limiting the
  leak duration, but this is still incorrect function-level ownership.
* `http_driver.zig:346–354`: worker PID/read-fd ownership is registered in jobs
  only after fallible allocation/ID duplication/append. Failure in that interval
  can leave an untracked worker/fd; the jobs defer cannot clean what it never
  owned. This needs allocation-failure coverage.
* `service/process.zig:211`: a non-EINTR wait error exits the launcher without
  group cleanup, unlike the poll-error branch. Low-frequency error path, real
  inconsistency; child-wait failure alone does not prove descendants are gone.

Use immediate local error cleanup, then a single explicit ownership transfer.
Keep closure, operation settlement, arena release, and slot reuse ordered.

### E. Nested HTTP lifecycle exchanges reset the effective time budget

`http_driver.zig:197–200` synchronously starts another lifecycle exchange for a
server response. Every call creates a fresh deadline at `:178`, while the outer
exchange cannot check its own deadline until the nested call returns. Nested
work can therefore extend the outer initialization budget. A shared absolute
deadline must constrain all work in one lifecycle, including output and reap.
This needs a near-deadline server-request regression, not just ordinary timeout
coverage.

## 3. Resource and protocol policies missing from the architecture

### Persistent memory/process growth — high-priority policy gap

`stdio.zig:27–37,87–115,291–305,362,474` have growable client lists, frame
buffers, output queues, and upstream queues without an aggregate budget.
`http_driver.zig:331–354` can fork one worker per queued message without an
in-flight limit. `http.zig:205,218–249` accepts unlimited JSON bodies/SSE records.
A stalled upstream, oversized frame, slow reader, or burst of local requests can
consume memory/processes beyond any fixed transfer-buffer size.

Specify admission, per-frame/message, per-client, aggregate-output and in-flight
job budgets, and the failure/backpressure policy for each. Preserve currently
supported large responses; do not smuggle in arbitrary small limits as a bug
fix. Leave capacity for cancellation/control messages so backpressure cannot
block recovery/shutdown. Wakeup plumbing alone does not solve this.

### Single-request connection state is not consistently enforced

In `stdio.zig:447–464`, local initialize/ping/roots requests are answered before
the `c.pending` guard. Sending a pending routed request followed by ping can
queue a local reply and set close-after-output, then close/release the client
with the original upstream request still pending and no corresponding cancel.
This is source-derived behavior, not yet a live regression. State-machine tests
must cover multiple coalesced requests, control notifications and late results.

### Lower-priority one-shot resource contracts

`client.zig:69–70,122–124` collects arbitrary stdout/stderr. Tools pagination
(`tools.zig:17–35`) rejects repeated cursors but has no page/aggregate budget.
`http.zig:11–24` runs config-value commands before the driver's signal ownership
is installed, with unlimited default std.process.run capture and no application
deadline. These are real limits of the current contracts, but shorter-lived
CLI allocations should not be misrepresented as the same risk as an unbounded
persistent service. Decide user-visible limits explicitly.

## 4. Other safety debt and boundaries to preserve

* `service.zig:689–717` looks up a peer PID, closes the connection, and signals
  that numeric PID. There is a process-exit/PID-reuse identity race; a live socket
  lookup is better than trusting a PID file, but not a stable process handle.
  Investigate platform-supported stable peer identification. Opening a pidfd
  from a numeric PID **after** the lookup is not by itself an atomic identity
  fix. Do not introduce MCP control semantics into the protocol-blind relay.
* Raw fork workers execute allocator/Io/process logic after fork. Introducing
  Threaded concurrent tasks into their parent would require re-auditing inherited
  locks/backend state. A later spawn/exec private-worker design may be cleaner;
  do not combine fork and worker-thread changes casually.
* Filesystem no-follow checks, lock inode persistence, restrictive creation
  permissions, endpoint identity cleanup and peer credentials are genuine
  safety properties. Do not delete them merely to remove std.c calls.
* Curl remains the lean compile-time default; stdlib HTTP/TLS is opt-in. Keep
  credentials off argv/temp files, disable user curl config, do not follow
  redirects, and do not auto-replay uncertain calls.
* The registry's metadata-only command-name boundary prevents unrelated split
  artifacts from resolving dependency-bearing runtime code. Preserve it.
* The fixed-buffer service pump and the one-shot client's independent output
  drains are useful. This audit does not recommend replacing working bounded
  duplex I/O with sequential copies or per-stream worker threads.
* Build dirty-diff streaming is a reasonable bounded replacement for capturing
  a huge git patch. It is not evidence about broker runtime architecture.

## 5. Recommended implementation plan — separately reviewable phases

### Phase 0 — freeze and make failures executable

Keep the current initialization experiment uncommitted; retain its useful
fragmentation/interruption tests, but stop extending its timer-based design.
Add deterministic tests for blocked HTTP output, client-local read failure,
waitpid terminal errors, allocation-failure ownership gaps, pending-request plus
local ping, and nested lifecycle deadlines. Refactor test seams only as needed;
socketpair/preaccepted-client harnesses can exercise session logic without named
binds. Record which failures reproduce before each fix.

### Phase 1 — fix concrete error/ownership defects

Correct the waitpid loops, ensure ownership immediately after acquisition,
close accepted sockets on all paths, set CLOEXEC on the actual accept path,
and keep client failures local. These are bounded changes and do not require a
new concurrency framework. Add regression tests with each fix.

### Phase 2 — establish one wake/control contract

Introduce signal-safe wake notification with explicit scope and descriptor
ownership; preserve errno, handle EAGAIN on saturated wake pipes, set CLOEXEC,
restore handlers safely before closing/reusing fds, and account for fork and
nested use. Signal handlers must not call Io task cancellation APIs directly.
Use the notification in client, bounded relay and initialization waits. Define
child-exit notification/reaping of **owned** children; do not let a SIGCHLD
handler reap arbitrary children behind std.process.Child's back.

Goal: no recurring flag-check wakeups in those paths, no lost wakeups, and no
new threads needed merely to observe SIGINT. Retain real teardown grace timers.

### Phase 3 — choose a persistent broker scheduling model by experiment

Compare two *small bounded prototypes*, not two production fallback loops:

1. Native readiness with explicit signal/child/disconnect events and the nearest
   real deadline. The tested macOS kqueue write-EOF watch is a candidate for the
   disconnect event; Linux needs its own verified semantics.
2. std.Io.Select with a bounded number of owner tasks (not automatically a
   thread/task per client), real cancellation, stable storage and bounded queues.
   Measure Threaded worker/runtime costs and remove raw-fork assumptions before
   using worker threads in the HTTP driver's parent.

Choose one coherent model. Preserve independent half-close, wrapped-ID routing,
late-response discard, listener responsiveness and process-group cleanup. Do
not force Batch to pretend it has listener readiness; do not keep periodic
probes hidden under new names. If a narrow OS boundary is simpler, retain it
honestly. Small/clean matters more than the API's name.

### Phase 4 — put HTTP control/backpressure under that owner

Queue stdout nonblockingly or assign it a cancelable owner so deadlines cannot
be suspended by a slow reader. Enforce bounded job admission and output budget;
compute wait time from nearest absolute job/lifecycle deadline, not a fixed
50 ms tick. Share deadline budgets through lifecycle/server-response work.
Only after these invariants work, assess replacing fork workers with spawned
private workers or direct cancelable HTTP tasks. Keep process workers if their
cancellation/isolation value earns their cost; fork-per-request is not something
Select alone automatically eliminates.

### Phase 5 — acceptance, artifact inspection, then optional libc work

Run unrestricted macOS **and Linux runtime** acceptance, mono/split with both
transports. Add explicit idle-wakeup and blocked-output tests, steady-state
memory/process-count tests, fault-injection cleanup tests and cancellation races
(signal before wait, after arm, saturated wake pipe, child exits before leader
reap, stubborn descendants holding pipes, closed output with live child).

Measure stripped bytes, worker threads, idle syscall/wakeup counts, RSS plateau,
throughput and cancellation latency against the current checkpoint. Tests and
measurements decide whether the architecture improved. Linux cross-compilation
is not Linux runtime acceptance. Remove explicit libc linkage only after actual
Linux dependencies are gone and link inspection proves it; macOS libSystem is
not a failure of Zig abstraction.

## Completion criteria

* Idle waits wake only for represented events or actual deadlines, including
  proven full disconnect after write-half EOF.
* No blocking output path can stop the scheduler from observing cancellation or
  enforcing a deadline; memory/process growth has an explicit policy.
* Acquired resources have one owner immediately, and operations settle before
  buffers/fds/slots are released or reused.
* No non-EINTR error can become an infinite retry loop; a client-local fault
  cannot accidentally terminate unrelated sessions.
* Named-socket session/service/HTTP acceptance runs on both platforms; skips are
  reported as gaps rather than converted into success claims.
* Default curl remains lean; measured complexity and artifact cost justify the
  chosen stdlib/platform boundary. No claim of a massive size win without data.
