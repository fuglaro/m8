# Handoff: review and finish MCP architecture repair verification

## Authorization / immediate next action

The user asked after the implementation report:

> What's next? if it's clear enough handover and trigger

I answered that next is a focused review of the new event/ownership model,
stronger offline broker integration tests where denied binds left gaps, and
simplification where justified—not more API substitutions. **Start this work
autonomously after reading; do not just offer another plan or ask to begin.**
The prior agreed architecture repair plan remains in `dev/MCP_ARCHITECTURE_AUDIT.md`.
User priorities: **SMALL BUILD. LOW COMPLEXITY. PROPER USE OF ZIG. CLEAN.**
Do not claim final live acceptance when only offline tests/cross compilation ran.

## State and protection of user work

HEAD is still `4be4036 Pass 4 cleanup towards stdlib`.
The previous assistant made implementation edits but did NOT stage or commit.
**On the latest status check, all prior changes are now staged**, including
`.m8st8/core/providers/deepseek.json`. This staging occurred outside our edits.
Do not unstage, reset, commit, or otherwise alter the index without permission.
Use `git diff HEAD` / `git diff --cached` for review; plain git diff is empty for
staged work. Leave the unrelated provider file alone. Recheck status first.
This new handoff file will initially be untracked, unless the harness stages it.

Read these first:
1. `dev/MCP_ARCHITECTURE_RESULTS.md` — current implementation and honest evidence.
2. `dev/MCP_ARCHITECTURE_AUDIT.md` — accepted findings/plan/preservation contracts.
3. Current source: service/process.zig, service/pump.zig, mcp/client.zig,
   mcp/stdio.zig, mcp/disconnect.zig, mcp/http_driver.zig, mcp/http.zig.
4. `docs/mcp.md` and `docs/services.md` for new policies.
5. `src/command/url-provider.zig` before any transport change. Curl stays the
   lean default; `-Dno-curl-dep=true` selects stdlib HTTP/TLS.

`dev/HANDOFF_MCP_ARCHITECTURE.md` explains the earlier audit checkpoint, not the
current implementation. The old stdio timer experiment is superseded.

## What was implemented in the preceding session

* Shared serial process-global Signals scope with nested borrowers, nonblocking
  CLOEXEC wake pipe, saved errno, signal mask preventing nested handled signals,
  handler restoration before descriptor close, saturation-tolerant notification.
  SIGCHLD handler only writes: never reaps arbitrary children. Fork children
  continuing without exec discard inherited scope; launcher creates its own.
  Interrupt generation lets a second interrupt abort shutdown DELETE without
  clearing the original interrupted flag. Last scope clears stale flag.
* Pump/client fixed Batch storage has an extra wake read. No recurring 100 ms
  checks. Scope setup failure is an explicit event-owner error. Operations cancel
  before descriptor/flag/buffer teardown. waitTerm and launcher use SIGCHLD wake
  plus owned WNOHANG checks instead of child-status ticks. stopGroup retains real
  grace waits and descendant-group escalation.
* Stdio persistent poll includes wake and native disconnect-watch fd, no 250 ms
  probes. macOS kqueue EVFILT.WRITE + EV.CLEAR, EOF means full disconnect;
  Linux epoll EPOLL.HUP + EPOLL.ET (not RDHUP). Uses stdlib constants and libc
  bindings, not handwritten declarations. Linux runtime semantics untested.
  Initial writable kqueue edge is drained/ignored without a permanent writable
  watch. Listener/clients nonblocking; actual accepted fd path sets CLOEXEC.
  releaseClient now closes fd, append failure closes immediately. Client read
  EINTR/EAGAIN are transient, terminal read errors stay local and cancel pending.
  Pending + local ping/initialize cannot abandon original work. Initialization
  writes use bounded interruptible pump. Per-frame init scratch is freed; only
  final initialize response survives in session arena.
* HTTP stdout is a bounded nonblocking owning queue, independent of job/temporary
  arenas. Poll waits on stdout/wake/worker pipes and nearest real deadline.
  Delivery timeout cannot be suspended by blocked stdout; closed stdout errors
  instead of spinning. Shared absolute lifecycle deadline includes nested server
  responses. Child EOF is independent of child exit; normal WNOHANG reaping does
  not block scheduler. waitpid retries EINTR only. Job capacity/ID allocations
  occur before fork so post-fork ownership transfer is infallible. Recovery pops
  jobs before fallible error delivery, avoiding double cleanup. Temporary held
  lifecycle inputs use scratch arenas and separately owned buffers.
* Persistent policies: 64 stdio clients; 64 MiB frame/cumulative client input/
  ordinary queues; upstream control reserve 64 KiB. HTTP 60 normal +4 reserved
  control worker slots, scans buffered lines for control while ordinary admission
  full. Output 64 MiB +64 KiB control reserve; HTTP bodies/SSE/worker wire records
  64 MiB. Aggregate queue data and retained client/job arena capacity checked at
  turns against 256 MiB. Not an RSS ceiling or allocation-time hard cap: parsing
  a frame may temporarily overshoot; other buffers/workers add overhead.
  Overflow policy is explicit fail-closed for shared limits; client input limit
  drops/cancels that client. Wire escaping counts toward limits.
* One-shot capture/pagination and trusted config-value command limits were NOT
  made globally bounded. They are explicitly documented separate limitations.

## Next work: bounded review, integration gaps, then measurements

1. Independently inspect the implementation/diff, especially new failure and
   state transitions. Do not trust the prior report as proof. Review cancellation
   races, fd/slot reuse, queued output lifetimes, partial frames, EOF vs child exit,
   post-fork scope ownership, reserved admission/barrier semantics, aggregate
   memory policy and recovery cleanup. Review against preservation contracts.
   Fix confirmed defects with focused regressions; do not invent a framework.
2. Strengthen offline persistent broker coverage. New client read-fault and
   pending+ping tests exercise extracted helpers/state only, NOT the shared loop.
   Named-socket tests are skipped here. Prefer a minimal preaccepted/socketpair
   seam to demonstrate one client's terminal fault does not tear down another,
   pending request + coalesced local ping retains original work, half-close then
   full disconnect yields one cancellation, and late responses are discarded.
   Keep readiness/state-machine ownership explicit; do not duplicate production
   loops in tests or add a second scheduler. All new process tests need watchdogs
   and unconditional bounded cleanup. If a safe seam requires disproportionate
   churn, report that tradeoff rather than force a rewrite.
3. Check complexity/size cost. MCP grew ~18 KiB. Some HTTP diff growth is formatter
   expansion and substantial regression tests; actual production logic also grew.
   Prefer eliminating duplicate state/cleanup or unnecessary copies over API-name
   swaps. Do not optimize away cancellation/group/security contracts. No per-client
   threads/tasks; introducing Threaded concurrency would require fork-state audit.
4. Re-run available matrix and update results for actual final source. Full live
   unrestricted macOS AND Linux acceptance is still an external gate. Do feasible
   work without repeatedly rerunning the known EPERM gate or claiming skips pass.
   Don't commit/stage; report actual blockers and measured vs hypothetical wins.

## Validation already executed on current checkpoint

Native aarch64 macOS, Zig 0.17.1 at /opt/homebrew/Cellar/zig/0.17.1.
* `zig build test --summary all`: **681 pass /12 skip, 693 total**.
* `zig build test -Dno-curl-dep=true --summary all`: **678 pass /15 skip**.
* Native small mono/split curl/stdlib: builds pass; all 11 tests in
  `python3 tests/mcp_protocol.py ABS_M8_PATH` pass in each combination.
* x86_64-linux-musl small mono/split curl/stdlib builds pass. COMPILATION ONLY.
* Service integration with both split transports: 29 total, 20 pass/9 bind skips.
  One combined long build/test tool call timed out at 120 s during stdlib service
  tests; rerunning that suite alone passed in 7.5 s. Do not infer test failure.
* `sh tests/mcp_acceptance.sh` fails initial Unix/inet socket bind probe with EPERM.
* `ps -M` process/thread inspection also denied EPERM. Idle tracing and steady-state
  RSS/process plateau are not measured. No Linux runtime environment was used.
* `git diff --check` passes.

New regressions include accepted-fd allocation failure/CLOEXEC, client transient
vs terminal read, pending extra-request state, nested signal scope/handler restore,
saturated wake/errno, socketpair full vs half close, terminal waitpid ECHILD.
Supervised actual HTTP-driver test leaves stdout undrained and proves delivery
expiry/worker cleanup. Another supervised test gives nested server-response work
100 ms outer budget despite configured 2 s timeout; asserts no reset to fresh
budget. No exhaustive allocation-fault sweep/live broker acceptance was run.

## Temporary build/measurement artifacts

$TMPDIR is `/Users/jvl/dev/m8/.m8st8/mobs/crew/.mob-space/` (use env variable).
Never install into user's zig-out for these probes.
* Native split `$TMPDIR/mcp-repair-{curl,std}/bin/m8` and m8-mcp/m8-service.
* Native mono `$TMPDIR/mcp-repair-mono-{curl,std}/bin/m8`.
* Linux `$TMPDIR/mcp-repair-linux-{mono,split}-{curl,std}`.
* Baseline pass4 `$TMPDIR/stdio-before-{curl,std}` still exists.
* Latest protocol/service logs `$TMPDIR/mcp-repair-*-{protocol,service}-final.log`.

Latest small split byte counts:
| artifact | curl baseline | curl current | stdlib baseline | stdlib current |
| m8 |274960|274960|275824|275824|
| m8-mcp |351784|370408|661016|679896|
| m8-service |276200|276696|276584|277080|
MCP +18624/+18880 bytes; service +496. No size-win claim.

Local five-run medians (one warmup) baseline/current:
* 32 MiB `service send -- cat` subprocess capture: 0.3622/0.3437 s.
* SIGINT after child `printf ready; exec sleep 30`: 113.0/12.9 ms completion,
  including group teardown. Not live HTTP latency/throughput evidence.

Toy bounded native-vs-Select probes in $TMPDIR:
`mcp-owner-probe.zig` (four Select.concurrent 2-second sleeps via process.Init.io)
and `mcp-native-probe.zig` (four pipes, poll with real 2-second deadline), binaries
`mcp-owner-select`/`mcp-owner-native`. Sizes183264/165120, child CPU0.0068/0.0030 s.
Operations/initialization differ: NOT a fair throughput or production-size win
comparison. Both completed. ps thread/resource inspection was denied. Choice of
native persistent boundary is about avoiding worker/raw-fork coupling and keeping
small honest ownership, not falsely claiming Select absent from Zig.

## Tools / communication

Earlier delegates did bounded edits but required substantial independent repair
(e.g. queue arena lifetime, escaped newlines, fixed polling ticks). Later delegate
provider calls failed (curl connection reset). No delegates are currently running.
Verify primary sources; do not blindly trust delegate or old handoff conclusions.
Keep factual short updates. Continue until this next bounded review/verification
pass is complete or a real blocker prevents progress. If context fills, write
another exact handoff and trigger it, carrying these instructions forward.
