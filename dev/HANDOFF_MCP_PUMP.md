# Handoff: bounded service pump → real Zig I/O

## User direction

Continue the MCP/service stdlib cleanup. The next bounded architectural task
is `src/command/service/pump.zig`, not a persistent broker or HTTP rewrite.

Authoritative priorities:

> SMALL BUILD. LOW COMPLEXITY. PROPER USE OF ZIG — not just lip service and
> reimplementing. CLEAN.

Curl remains the lean default; `-Dno-curl-dep=true` selects stdlib HTTP/TLS at
compile time. Read `src/command/url-provider.zig` before changing transport
code; no transport change is needed for this task. No custom event-loop
framework, unnecessary threads, or second fallback pump.

Read `dev/HANDOFF_MCP_STDLIB.md` for the wider cleanup requirements and
`dev/SIZE_REPORT.md` for measurements and completed passes. This document
supersedes their next-step suggestions where the client exchange is concerned:
**that migration is now complete and committed.**

## Checkpoint

* HEAD: `ccbf259 Pass 3 cleanup towards stdlib`.
* Earlier commits: `81ceeae` (typed listener/startup-lock pass), `59f20b9`
  (initial stdlib/signal cleanup).
* `git status --short` was empty immediately before writing this handoff.
  Recheck status/diffs; do not reset, stage, or commit others' work.
* Installed Zig is **0.17.1**, native aarch64 macOS.
* No implementation delegates are running. The user requested a handoff,
  not another implementation pass.

## What the last pass proved

`src/command/mcp/client.zig:exchange` now uses a fixed `std.Io.Batch` with
three operations: one stdin write and two independent stdout/stderr reads.
It is a useful working example, not a general pump to extend indiscriminately.

* `file_read_streaming` and `file_write_streaming` operations, `addAt`, `next`,
  and `awaitConcurrent` replace application-level poll/read/write/close.
* Stable read buffers and vector arrays live longer than submitted operations.
  Rearm a slot only after its completion is dequeued.
* Writes remain at most 4096 bytes; reads use two 16 KiB buffers.
* Timed waits use
  `.{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }`.
  `error.Timeout` returns to `process.check()`. This interval is not an
  overall request deadline.
* `defer batch.cancel(ctx.io)` executes before pipe closure/group teardown
  and buffer lifetime ends, including on allocation failure/broken input.
* Child output collection is still unbounded, as before. **Do not transplant
  that collection strategy into the bounded service relay.**
* After pipe EOF, shared `process.waitTerm` retains interruption while waiting
  for the child. It factors the existing WNOHANG wait loop and preserves
  `std.process.Child.Term` mapping. `process.wait` still exposes shell status
  for service send. Group cleanup still uses the existing POSIX boundary.

### Corrected stdlib finding — important

Earlier reports were too conservative about Batch in single-threaded builds.
Source inspection and passing tests establish that Zig 0.17.1's **POSIX
Threaded backend multiplexes streaming file operations using poll**, without
worker threads, even with the test module's `single_threaded = true`.

Inspect the installed sources rather than relying on prior speculation:

* `std/Io.zig`: `Operation` and `Batch` are defined inline (there is no
  `std/Io/Batch.zig` in this installation).
* `std/Io/Threaded.zig`: `batchAwaitConcurrent`, `batchCancel`, `operate`,
  and the streaming read/write implementations.
* `Batch.awaitConcurrent` can still return `ConcurrencyUnavailable` with an
  unsupported backend. Do not hide that behind a duplicate poll implementation.
* `File.MultiReader` drains several inputs but does not solve simultaneous
  writes; it was not needed for the client exchange.

## Next task: `service/pump.zig`

Current `run(streams)` drives up to three independent streams with raw poll,
fcntl, read/write and shutdown. Each stream owns a 16 KiB fixed buffer, source
(fd or in-memory bytes), sink fd, EOF/progress state and finish behavior.

Callers:

* `src/command/service.zig:relayFd`: two directions between stdin/socket/stdout.
* `src/command/service.zig:sendCommand`: stdin (or literal request) to child,
  child stdout to fd 1, child stderr to fd 2.
* `src/command/service/pump_test.zig`.

Pass `std.Io` from `ctx.io` into the pump and callers; use typed file/socket
ownership where it genuinely simplifies the boundary. Do not merely move the
same raw calls behind a new compatibility namespace.

### Suggested small design experiment

1. Read current pump and tests, inspect Batch/file/network operation behavior.
2. Prototype fixed Batch storage for the bounded streams. A simple per-stream
   read-then-write cycle may suffice: wait for input only when that stream has
   buffer capacity, drain its bytes before reusing storage, while all other
   streams remain independently active. Measure throughput/size and preserve
   full duplex; do not make a sequential copy across the entire relay.
3. Give submitted operations stable vectors and slices. Never compact/reset a
   buffer while a pending read/write still refers to it. Handle partial writes,
   read zero versus `EndOfStream`, transient `WouldBlock`, and short reads.
4. Preserve timed signal checks and cancel-before-close/restore ordering.
5. Run tests and measure. Keep only if correctness and artifact size justify it.

**Do not assume the client pipe case proves arbitrary socket/TTY writes safe.**
The current pump marks sinks nonblocking and can write up to its buffer size.
The Batch backend calls an actual I/O operation after readiness; a large
blocking write can still stall all streams. Investigate file nonblocking flags
and `net_read`/`net_write` semantics before deciding whether fcntl can disappear.
A tiny honest platform boundary is better than silently losing cancellation
or backpressure. Avoid hanging the test suite during the experiment.

### Semantics and ownership that must survive

* Bounded memory: no arbitrary traffic collection or unbounded queues.
* Independent EOF: stdin EOF half-closes only socket sending; delayed responses
  still arrive. stdout/stderr EOF must not cancel the other streams or stdin.
* Large simultaneous transfers in both directions must make progress.
* Finish `.leave_open`: caller retains sink. `.half_close`: shut down only
  sending, retain socket. `.close`: transfer ownership to pump, close exactly
  once on success **and every error path**. Source fds remain caller-owned.
* `service send` sets `drain_on_broken_pipe` on child stdin. On EPIPE mark
  `rejected`, finish that stream, continue draining child output/diagnostics.
  Successful child exit plus rejected input is still `WriteFailed` to caller.
* Original sink status flags are restored, including partial initialization
  failure and stdout/stderr sharing an open file description (`2>&1`). Current
  reverse-order restoration is intentional. Avoid closing an fd while another
  operation still references it, and do not double-close child pipes.
* Preserve interruption, child-group cleanup and reaping. Group descendants
  must be killed even if the leader exits first.
* Service remains protocol-blind: no JSON-RPC/provider/HTTP coupling.

## Tests and validation

Existing pump tests use socketpair/fork and cover:

* large simultaneous bidirectional traffic (512 KiB);
* delayed response after request EOF;
* continued request after response EOF;
* restoration with sinks sharing an OFD;
* broken sink errors.

These do not require a named socket bind, so they run in this sandbox. Forked
pump test children have alarms; retain bounded watchdogs. Add focused coverage
for partial write/backpressure, independent stdout/stderr completion, error
cleanup/owned sinks, interruption, and rejected-input drain behavior as needed.
Do not replace meaningful tests with blanket skips for single-threaded builds.

Last pass validation:

* `zig build test`
* `zig build test -Dno-curl-dep=true`
* Native small mono (`-Dsplit=`) and split (`-Dsplit=all`), both transports.
* x86_64-linux-musl small mono/split, both transports — compilation only.
* `python3 tests/mcp_protocol.py ABSOLUTE_M8_PATH`: all **11 tests** pass in
  native mono/split × curl/stdlib. No local socket bind required. Includes
  large duplex stdout/stderr, interruption with an already-exited leader and
  stubborn descendant retaining pipes, and interruption after all pipe EOFs
  with a still-live child. Cleanup is checked before test fallback kills.
* The closed-pipes interruption regression times out against the pass-2 binary
  and passes now, so it demonstrates a real final-wait fix.
* `git diff --check`.

Other useful live suites: `src/command/service/integration_test.py` with
`M8_SERVICE_TEST_BINARY`, and `tests/mcp_services.sh ABSOLUTE_M8_PATH`.

**Full live acceptance is still outstanding:** `sh tests/mcp_acceptance.sh`
stops at its initial local socket-bind probe with `EPERM / Operation not
permitted` here. Unit/offline tests do not establish persistent service/HTTP
lifecycle correctness. Run full acceptance on unrestricted macOS and Linux.
macOS also restricts `ps` in this sandbox; the protocol tests handle this
conservatively. Linux process liveness checks distinguish zombies via `/proc`.

## Size baseline and build hygiene

Current native small split sizes, bytes, aarch64 macOS / Zig 0.17.1:

| Artifact | curl | stdlib HTTP/TLS |
| --- | ---: | ---: |
| `m8` | 274,960 | 275,824 |
| `m8-mcp` | 351,784 | 661,016 |
| `m8-service` | 276,088 | 276,472 |

The client Batch pass cost +272 / +192 bytes for MCP; launcher/service stayed
unchanged. This is not a size win, but no substantial concurrency runtime was
introduced. Rebaseline before editing: dirty version strings/alignment affect
small deltas. Install under temporary `$TMPDIR` prefixes, not the user's build.

Production MCP/service still explicitly link libc. This task is not permission
to remove linkage settings early. On macOS libSystem is the supported OS
interface; Linux libc-free artifacts are a later target requiring actual
build/link inspection. Shared process/group supervision, peer credentials,
metadata ownership and persistent broker/HTTP worker architecture still retain
OS-specific code. Keep the registry `moduleName`/`command_name` metadata
boundary intact: resolving runtime command values can drag libc dependencies
into unrelated split artifacts.
