# Handoff: execute the MCP/service architecture repair through completion

## Immediate user instruction / authorization

The user accepted the architecture audit and implementation sequence, then said:

> Agreed. Context is grown so prepare handoff an trigger it and set it up to run
> until completion

**Continue autonomously after reading this handoff. Do not ask whether to start,
and do not stop after another small cleanup pass or plan-only answer.** Execute
the agreed phases, use bounded checkpoints/reviews, and validate through the
available acceptance boundary. You may create another handoff when context
requires it, carrying the same run-to-completion direction. Report genuine
blockers honestly; do not pretend sandbox-skipped live tests are acceptance.
No authorization to stage/commit/reset other work has been given.

## User priorities and why the audit happened

Authoritative priorities:

> SMALL BUILD. LOW COMPLEXITY. PROPER USE OF ZIG — not just lip service and
> reimplementing. CLEAN.

The user discovered repeated timeout-based signal checks, challenged the
assistant's stdlib-limit explanations, and requested a candid review of the
whole `git diff main`. They are rightly dissatisfied with incremental API
substitutions being passed off as architectural simplification. Avoid repeated
apologies or blaming Zig. Establish invariants, inspect APIs broadly, test
alternatives, implement, measure. The missing event/lifetime model is our
engineering debt, not a blanket language limitation.

Do not force use of a particular API because its name is Select. Distinguish
POSIX select/poll readiness from Zig `Io.Select` task composition. Use actual
stdlib abstractions where they earn their cost; a small honest platform boundary
is better than another framework or misleading compatibility namespace.

## Read these first

1. **`dev/MCP_ARCHITECTURE_AUDIT.md`** — 330 lines, authoritative findings,
   evidence classifications, event inventory, preservation requirements,
   six-phase plan and completion criteria. User explicitly agreed to this plan.
2. Current implementation, especially `src/command/service/process.zig`,
   `service/pump.zig`, `mcp/client.zig`, `mcp/stdio.zig`, `mcp/http_driver.zig`.
3. `src/command/url-provider.zig` before any transport changes. Curl remains the
   lean compile-time default; `-Dno-curl-dep=true` selects stdlib HTTP/TLS.
4. `dev/SIZE_REPORT.md`, `docs/services.md`, `docs/mcp.md` for current semantics.

`dev/MCP_STDIO_IO_PLAN.md` contains a prominent research correction and earlier
narrower ideas. The architecture audit supersedes its suggested next steps.
Older `HANDOFF_MCP*.md` documents provide history, not authority over this plan.

## Current checkpoint and working tree

HEAD: `4be4036 Pass 4 cleanup towards stdlib`.
Previous: `ccbf259 Pass 3 cleanup towards stdlib`, `81ceeae Pass 2 cleanup towards
stdlib`, `59f20b9 Pass 1 cleanup towards stdlib`.

Status immediately before writing this handoff:

```
 M dev/SIZE_REPORT.md
 M src/command/mcp/stdio.zig
?? .m8st8/core/providers/deepseek.json
?? dev/MCP_ARCHITECTURE_AUDIT.md
?? dev/MCP_STDIO_IO_PLAN.md
```

Recheck status/diff. **Do not touch `.m8st8/core/providers/deepseek.json`**: it
appeared during read-only delegate research; provenance is not established.
Leave unrelated user/harness files alone. Do not reset the dirty implementation
or stage/commit it without authorization. No implementation delegates are
running. Earlier audit/research delegates finished; see notes on reliability
below.

### What the dirty stdio patch actually does

Only `frameInit` production code changed: one-slot Batch streaming read,
100 ms timed waits checking `process.check`, stable 4096-byte buffer/vector,
deferred cancel before buffer/pipe teardown. It replaces raw libc read, preserves
framing, and returns Interrupted for SIGINT instead of misreporting EINTR as
UpstreamClosedDuringInitialize. This is **not evidence of an old hang**.

Two appended offline tests cover interruption during silent initialization
and a 9000-byte result field written in 73-byte fragments. Keep those useful
regressions, but replace the timer-based implementation as part of the unified
wake design. Handshake writes remain synchronous. Do not present this patch as
a completed architecture pass.

## Confirmed research (inspect installed sources, not old speculation)

Installed Zig: **0.17.1**, native aarch64 macOS.
Stdlib: `/opt/homebrew/Cellar/zig/0.17.1/lib/zig/std` (also homebrew symlink).

* `Io.Select` EXISTS as `pub fn Select` at `std/Io.zig:1496`. Searching only
  `pub const Select` misses it. Group/Future cancellation and queues also exist.
* Threaded POSIX blocking accept is cancelable through Io task cancellation;
  EINTR checks task cancellation. Worker cancellation uses internal SIGIO.
  Our external process-global flag is not automatically Io cancellation.
* Threaded task concurrency costs worker resources; async can run eagerly and
  cannot guarantee independent progress. `concurrent` requires concurrency.
  Source tests are single-threaded (`build.zig:80`), production executable
  module is not forced single-threaded (`build.zig:123–131`). Do not confuse them.
* Threaded Batch multiplexes streaming file operations using poll, WITHOUT
  worker threads, including in single-threaded tests. Batch has no accept or
  standalone readiness tag. net_read/net_write map EAGAIN to errnoBug on POSIX;
  File streaming ops return WouldBlock. net_receive/net_send have nonblocking
  machinery with different completion contracts.
* Installed evented backends are not complete interchangeable escape routes:
  Dispatch/Uring netAccept is unavailable; Kqueue netAccept is TODO. That fact
  does not establish a Zig-wide inability to implement the system cleanly.
* Batch must settle before buffers, descriptors, queues or client slots are
  moved/freed/reused. File write readiness does NOT make arbitrary full-buffer
  blocking socket/TTY writes safe; retain nonblocking sink policy where needed.

### Executed counterexamples / research probes

A local Zig prototype passed with `zig test -fsingle-threaded -lc`:
`$TMPDIR/zig-wakeup-research.ClrqyZ/wakeup.zig`.
It waits indefinitely (`awaitConcurrent(io, .none)`) with two File reads: an
upstream pipe and a control pipe. SIGINT handler writes a nonblocking wake pipe.
The control completion arrives without a timer or worker. This is demonstration
code, NOT production signal hygiene (errno/ownership/CLOEXEC/etc need work).

Local macOS Python socketpair experiments:

1. Peer shutdown(SHUT_WR) -> read EOF; zero-byte send still succeeds.
2. Peer full close -> zero-byte send EPIPE.
3. poll(events=0) reported no events in BOTH states.
4. kqueue write filter EV_ADD|EV_CLEAR: drain initial writable edge, half-close
   produces no event, full close produces EV_EOF. This is an event-driven
   disconnect candidate, not yet a production cross-platform design.

Reproduce experiment 4:

```python
import socket, select
a,b = socket.socketpair(); k = select.kqueue()
k.control([select.kevent(b.fileno(), filter=select.KQ_FILTER_WRITE,
    flags=select.KQ_EV_ADD|select.KQ_EV_CLEAR)], 0)
print(k.control([],8,0))  # initial writable edge
a.shutdown(socket.SHUT_WR); print(b.recv(1)); print(k.control([],8,0))
a.close(); print(k.control([],8,0))  # write EV_EOF
b.close(); k.close()
```

**Important:** stdio's 250 ms timer also drives disconnect probes on pending
EOF clients that are excluded from its poll set. A signal pipe alone DOES NOT
permit removing this timer safely. Represent full disconnect separately. Do
not watch level-triggered read EOF/POLLOUT continuously and create a busy loop.
Validate Linux independently; cross-compilation proves no runtime semantics.

## Implementation sequence: execute, do not merely restate

The audit has details and exact source refs. Priorities:

### 0. Freeze assumptions; add reproducing tests

Add deterministic regressions/fault-injection seams for:
* Blocked HTTP stdout must not suspend timeout/interruption control.
* Client-local read failure must not kill the shared broker.
* Terminal waitpid errors must not spin.
* Allocation failure immediately after accept/fork must close/kill/reap.
* Pending routed request followed by local ping must not abandon original work.
* Nested server-response work must not extend outer lifecycle deadline.

Use socketpair/preaccepted-client or pipe harnesses where named binds are not
available. Avoid time-sleep-only races where handshakes can synchronize tests.
All fork/process tests need watchdogs and unconditional bounded cleanup.

### 1. Fix concrete errors and ownership

* HTTP driver has `while(waitpid(...) < 0){}` at lines152/173/215/389. Retry EINTR
  only, handle terminal errors. Other reaping branches also need consistent
  ownership/error policy. This is a potential actual tight loop on ECHILD,
  unlike blocking timed readiness waits; normal trigger not yet demonstrated.
* stdio raw accept at335 lacks CLOEXEC; service test of stdlib Server.accept
  does NOT cover this production path. clients.append failure leaks new fd;
  outer releaseClient cleanup frees arenas without closing live client fds.
* HTTP fork348 -> ID duplication/jobs.append354 has fallible unowned interval.
* stdio drainLines any negative read -> ReadFailed -> global run error; define
  per-client retry/disconnect separately from upstream/session failure.
* launcher wait error at process.zig211 bypasses group cleanup.

### 2. Establish wake/control ownership

Unify signal wake notification (HTTP currently installs separate boolean/handlers)
and owned-child exit notification. Account for async-signal-safe writes, saved
errno, saturation, CLOEXEC, handler restoration/descriptor teardown order,
fork inheritance and scoped/nested use. Never call arbitrary Io cancellation
APIs from a signal handler; never reap children owned by other Child values.
Use notifications in client/pump/handshake; no timer solely to check a flag.
Keep genuine group teardown grace deadlines and surviving-descendant behavior.

### 3. Choose one persistent event model with measured bounded prototypes

Compare a small native-readiness model with explicit signal/child/disconnect
watches against bounded std.Io.Select owner tasks. No two production fallback
loops. No automatic task/thread per client. Stable operation storage and queue
lifetimes are mandatory: clients ArrayList and output/upstream queues relocate.

If choosing tasks/workers, first handle raw-fork-after-thread safety. If a
narrow platform readiness boundary is smallest/cleanest, keep it honestly.
Do not force Batch or Select to be the whole solution by name alone.

Define admission, frame, per-client/aggregate queue, and in-flight job budgets;
reserve progress for control/cancel messages. Current persistent memory and
process counts are NOT globally bounded. Preserve existing large response
support; choose explicit policy rather than arbitrary small limits.

### 4. Put HTTP backpressure/deadlines under one owner

Driver synchronous stdout writes (consumeWorker32–45 and delivery398–424) can
block the loop that enforces deadlines and sees interruption. Queue/drain under
the scheduler or use an explicitly cancelable owner. Derive waits from nearest
real absolute deadline, share lifecycle budget through nested response work;
remove fixed50ms signal-check ticks. Enforce job admission limits.

Only then assess fork-worker replacement with spawned private workers or real
cancelable HTTP tasks. Keep workers if isolation/cancellation earns its cost.
Do not mix a huge HTTP rewrite into the first correctness fixes.

### 5. Acceptance and measurements

Run available tests and native/cross build matrix; require unrestricted macOS
and Linux runtime acceptance for final live confidence. Actual sandbox blockers
must be reported as blockers, not worked around with blanket skips. Finish all
feasible implementation/validation instead of stopping merely because this
last external runtime gate is unavailable.

Measure bytes, idle wakeups/syscalls, worker count, steady-state RSS/process
plateau, throughput, cancellation latency and cleanup under faults. No massive
performance/size-win claim without data. Linux libc removal is optional last
work only when dependencies/link inspection actually justify it.

## Preserve these contracts

* Protocol-blind service, no MCP/HTTP/provider coupling in relay.
* Bounded duplex service buffers; independent EOF and half-close; large
  simultaneous stdout/stderr/request progress; reject-input drain semantics.
* Group descendants killed even if leader exits first; all owned leaders reaped.
* Wrapped-ID routing, cancellation for proven full disconnect only, late-response
  discard, one upstream initialize, server ping/roots handling, initialized
  barrier, session recovery without replay of uncertain calls.
* Restrictive private directories/creation mask, no-follow checks, persistent
  lock inode, metadata ownership, endpoint inode-guarded cleanup.
* Credential config through pipes, not argv/tempfiles; curl user-config disabled,
  no redirects; compile-time default curl vs opt-in stdlib separation.
* Registry command_name/moduleName metadata boundary, no unnecessary split deps.

## Validation commands and existing evidence

* `zig build test` and `zig build test -Dno-curl-dep=true`.
  Last dirty patch: 670 passed/12 skipped vs667 passed/15 skipped,682 total.
* Native `zig build -Dsmall=true -Dsplit=all --prefix "$TMPDIR/..."` and
  `-Dsplit=` for mono; both transports.
* Same mono/split transport matrix with `-Dtarget=x86_64-linux-musl` is
  COMPILATION ONLY. Keep install prefixes temporary, not user's zig-out.
* `python3 tests/mcp_protocol.py ABSOLUTE_M8_PATH`: last run all11 pass in
  native mono/split x curl/stdlib. Does not exercise named-socket sessions.
* `M8_SERVICE_TEST_BINARY=... python3 src/command/service/integration_test.py`:
  previous run29 tests,20 passed9 bind skips, both split transports.
* `sh tests/mcp_acceptance.sh` fails its initial Unix/inet bind probe with EPERM
  here. It is the full matrix on unrestricted systems; includes service,
  session, HTTP and optional resource tests.
* `git diff --check`.
* Tool output does not always show stderr; append `2>&1` to see test results.
  Tool bash may stop after a failed command; don't assume commands after it ran.

Native small split baseline at HEAD/pass4:

| Artifact | curl | stdlib |
| --- | ---: | ---: |
| m8 | 274960 | 275824 |
| m8-mcp | 351784 | 661016 |
| m8-service | 276200 | 276584 |

Dirty handshake alone measured m8-mcp351912/661096 (+128/+80); launcher/service
unchanged. Remeasure before major work: dirty version strings/alignment affect
small deltas. Baseline temp installs `$TMPDIR/stdio-before-{curl,std}` and dirty
builds `$TMPDIR/stdio-after-{curl,std}`, mono `$TMPDIR/stdio-mono-{curl,std}`.

## Audit reliability and remaining uncertainty

Read primary code yourself. Several audit delegates made false claims (one
missed `Io.Select` by declaration search; another claimed accepted sockets were
CLOEXEC by inspecting the wrong accept path). Those were rejected/corrected in
the final audit. Some delegate provider calls failed. All substantive claims
in the audit were checked against actual source; source-confirmed error paths
are NOT all end-to-end reproduced bugs. Distinguish that in progress reports.
Do not blindly transplant delegate conclusions or older handoff assumptions.

## Completion / communication

Work until the agreed repair phases are implemented and available validation
passes, or a genuine blocker prevents further safe progress. Use delegates for
bounded independent code/tests/reviews, but verify their work. Short factual
progress reports; no placating claims or repetitive request for permission to
continue. If context fills, hand over with exact checkpoint and outstanding work
and trigger it, preserving the user's instruction to run through completion.
Final report must distinguish completed invariants from environment-blocked
runtime acceptance and measured improvements from hypotheses. Do not finish
with just another next-step recommendation.
