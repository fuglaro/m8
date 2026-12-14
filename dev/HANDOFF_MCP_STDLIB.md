# Handoff: remaining MCP/service libc and POSIX removal

## User direction — authoritative

The user reviewed the MCP addition with `git diff main` and objected to its
handwritten C bindings and fragile process/I/O plumbing. Their priorities:

> SMALL BUILD. LOW COMPLEXITY. PROPER USE OF ZIG — not just lip service and
> reimplementing. CLEAN.

Preserve the provider-system design: **curl is the lean default**;
`-Dno-curl-dep=true` selects Zig HTTP/TLS at compile time. Read
`src/command/url-provider.zig` before changing the HTTP implementation.
Do not make the curl executable carry stdlib HTTP/TLS, a second transport
framework, or unnecessary concurrency machinery.

The user has now requested this handoff, not another implementation pass.

## Current checkpoint

* HEAD when writing: `59f20b9 Pass 1 cleanup towards stdlib`.
* `git status --short` was empty before creating this handoff. The previous
  cleanup has been committed; do not assume it is still an unstaged patch.
* Zig version is **0.17.1**, not an older Zig with a full legacy `std.posix` API.
* Read current status and diffs before working. Do not reset, stage or commit
  other people's work. This document supersedes the older MCP handoff's
  staging/next-task instructions **for this cleanup only**. The older document
  still contains valuable protocol, lifecycle and regression context.
* No delegates are running.

### What pass 1 actually accomplished

* Removed handwritten libc declarations from production MCP/service code.
  Remaining raw calls use `std.c`; **this did not remove libc dependence**.
* Replaced hand-declared poll/socket address layouts and many magic constants
  and errno numbers with stdlib declarations.
* Streaming message writes use `std.Io.File.writeStreamingAll` through the small
  broker helper instead of duplicated short-write loops.
* Startup locking uses `std.Io.File.tryLock`/`unlock`; delays use `std.Io.sleep`.
* Client, broker and service share signal/group-teardown handling in
  `service/process.zig`. Full `std.posix.Sigaction` values are saved/restored;
  integer handler pointers and private errno-accessor declarations are gone.
* Added a signal-action restoration regression test.
* Registry lookup can read optional `command_name` metadata without resolving
  the whole command value. MCP/service expose that metadata. This matters:
  merely reading `m.command.name` caused unrelated split binaries to resolve
  libc-using runtime implementations and fail Linux compilation without libc.
  Do not regress that boundary by removing `moduleName` in `src/command.zig`.

**Do not describe replacing `extern` with `std.c` as completion of the user's
request. Most remaining low-level I/O and process architecture still exists.**

## Target and platform distinction

There are two different goals:

1. Application code uses real Zig I/O/process/network abstractions, with little
   or no application-level POSIX plumbing.
2. Linux artifacts no longer explicitly link libc where it is unnecessary.

On macOS, libc/libSystem is the supported OS syscall interface. Stdlib use
cannot promise a literally system-library-free macOS executable. State that
clearly; do not replace macOS libc calls with unsupported direct syscalls.
On Linux, stdlib has direct-syscall implementations, so libc-free builds can
be a meaningful acceptance target once the remaining calls are removed.

`build.zig` currently still sets `link_libc = true` for:
* MCP and service leaves;
* monolithic executables containing either command;
* the source test suite.

Do not simply delete those settings before the implementation supports it.
Some tests may retain test-only libc needs independently of production.

## Remaining hotspots

### `src/command/service.zig`

* `listenRestricted`, `connectSocket`, `acceptLoop`, `relayFd`: manual Unix
  socket lifecycle, nonblocking connect/poll, raw descriptor ownership.
* `Endpoint`, `metadata`, `removeStale`: ownership-sensitive endpoint metadata
  and unlinking. Linux uses `statx`; Darwin uses libc stat interfaces.
* Startup lock opening still uses `openat`/flags and metadata checks even though
  actual locking now uses `std.Io.File`. Preserve no-follow and inode checks.
* `peerPid`: Linux SO_PEERCRED and Darwin peer PID lookup; this is OS-specific
  behavior, not something ordinary stream APIs necessarily replace.
* Linux credentials payload remains a tiny `extern struct` because the current
  stdlib exposes SO_PEERCRED but not the corresponding ucred declaration.

Investigate `std.Io.net.UnixAddress.init/listen/connect`, `Server.accept`,
`Stream.close/shutdown`, and filesystem APIs before retaining custom code.
Pass `ctx.io` and typed resource ownership through callers where needed.
Do not wrap the old raw calls in a new homegrown compatibility namespace.

### `src/command/service/pump.zig`

A bounded full-duplex poll pump, up to three independent streams, currently
using raw descriptors, fcntl, poll, read/write and shutdown. Used for service
relay and `service send`. A plain sequential copy is **not** equivalent.

Investigate `std.Io` operations/Batch, streaming readers/writers, and available
concurrency support. Preserve bounded memory, independent EOF, short writes,
backpressure and cancellation. Do not assume Threaded concurrency is free in
binary size, or that APIs work under the test module's single-threaded setting.
Measure rather than exchanging a small poll loop for a larger framework.

### `src/command/service/process.zig`

* `Signals`: still `std.posix.sigaction` and process-global interruption state.
* `wait`, `stopGroup`: raw waitpid/kill group management.
* `Startup`/`launch`: forked launcher, setsid, control/report pipes, supervised
  startup, detachment and ownership transfer.

Normal child spawning already uses `std.process.spawn`, including `.pgid = 0`.
Check this version's process facilities before deciding fork/setsid remain
necessary. A supervised private subprocess mode may be an alternative, but
that is a design change, not a mechanical replacement. Avoid overengineering.

### `src/command/mcp/client.zig`

`exchange` manually pumps child stdin/stdout/stderr in a poll loop. This is a
promising bounded first architectural migration: independent one-shot command
exchange, no persistent session routing. It must write large stdin while
concurrently draining stdout **and** stderr and remain interruptible.

Inspect `std.process.run` options and `std.Io.File.MultiReader` rather than
reimplementing collection. MultiReader exists in 0.17.1, but do not assume it
solves simultaneous input writing or cancellation without checking. Preserve
explicit process-group cleanup and diagnostic forwarding.

### `src/command/mcp/stdio.zig`

Persistent upstream process, handshake and multiplexed Unix clients. Still
has raw accept/read/write/poll/fcntl/send, per-client queues and framing.
`probeDisconnected` deliberately distinguishes write-half EOF from full client
disconnection; replacing it with "EOF means dead client" breaks behavior.
This is not just a blocking request/response adapter.

### `src/command/mcp/http_driver.zig`

Process-per-request driver with worker pipes, polling, deadlines, cancellation,
barriers, session expiry/recovery and bounded DELETE cleanup. Also forks for
stdlib HTTP requests, not just curl. Moving to spawned private worker modes or
stdlib concurrency requires preserving those semantics and checking size.
Do not serialize every request just to remove fork, or replace process cleanup
with threads that cannot cancel blocking network/child operations.

### `src/command/mcp/http.zig` / `broker.zig`

* HTTP transport selection is already compile-time. `stdBackend` and its
  `std.http` types do not pull HTTP/TLS into the default curl binary.
* Keep tokens/config on stdin pipes, not argv or temporary files.
* The custom HTTP `takeLine` loop supports lines longer than reader storage.
  A naive `takeDelimiter` replacement can introduce a new line-length limit.
* Broker `readLine` is used by tests and currently uses `std.posix.read`.
* Broker `writeFd(io, fd, bytes)` now delegates to real `std.Io.File` writes.

## Behavior that must survive

* Service stays protocol-blind. No JSON-RPC, TLS, or provider/harness coupling
  in the service implementation.
* stdin EOF half-closes only the socket's sending side; pending responses must
  still arrive. stdout/stderr EOF do not cancel independent streams.
* Large bidirectional transfers do not deadlock. Buffers stay bounded where
  the existing relay is bounded; do not collect arbitrary service traffic.
* Concurrent first connectors have one startup owner. Lock files are never
  unlinked/replaced as a shortcut. Preserve NOFOLLOW, ownership, regular-file
  and single-link validation and endpoint inode checks.
* Failed/cancelled startup kills and reaps the launched group. Successful
  startup releases supervision and detaches without retaining terminal/pipeline
  descriptors. Never signal a process group based only on an untrusted PID file.
* Group descendants must be terminated even if the leader exited first.
* Preserve CLOEXEC and FD ownership/error cleanup. Never close a child pipe
  twice or let temporary plumbing reuse/close descriptors 0/1 accidentally.
* MCP handshake once per upstream session, wrapped request IDs, concurrent
  callers, notifications, roots, server requests and cancellation all survive.
* Preserve HTTP initialized barriers, concurrent events, timeouts, DELETE
  cleanup and session recovery. Do not retry arbitrary failed tool calls in
  ways that duplicate side effects.

## Suggested work order / definition of progress

1. Read the APIs in the installed 0.17.1 stdlib and make a short design for the
   first hotspot. Identify any missing primitives rather than inventing them.
2. Migrate the isolated client exchange or typed Unix socket lifecycle first;
   run focused tests and measure curl size. Keep changes independently reviewable.
3. Revisit shared pump and persistent broker with an explicit cancellation and
   ownership model. Reuse stdlib, not a new event-loop framework.
4. Address startup/worker process architecture separately. If a genuinely small
   platform boundary is unavoidable, document it honestly; do not claim POSIX
   elimination while hiding the same implementation behind renamed wrappers.
5. Remove production libc linkage on Linux only when proven by actual builds
   and binary inspection, including mono/split and both HTTP selections.
6. Reconsider test-only linkage last. `process_test.zig` still declares getpgid
   and getsid because 0.17.1 has no bindings; these are test introspection, not
   production requirements. Tests use fork/socketpair extensively.

Do not turn this into an unrelated MCP feature rewrite. Prioritize deletion,
small artifacts and simple ownership over elaborate general abstractions.

## Validation and measurements

Pass 1 verified:
* `zig build test`
* `zig build test -Dno-curl-dep=true`
* Native small mono (`-Dsplit=`) and split (`-Dsplit=all`) builds, both transports.
* `-Dtarget=x86_64-linux-musl -Dsmall=true -Dsplit=all`, both transports.
  These are **cross-compilation successes, not Linux runtime acceptance**.
* `git diff --check`.

Native small split final sizes (bytes, aarch64 macOS / Zig 0.17.1):

| Artifact | curl | Zig HTTP/TLS |
| --- | ---: | ---: |
| `m8` | 274,960 | 275,824 |
| `m8-mcp` | 351,704 | 660,984 |
| `m8-service` | 275,816 | 276,392 |

Pass 1 sizes were effectively unchanged; do not call it a major binary-size
win. See `dev/SIZE_REPORT.md`. Dirty version strings/alignment affect small
deltas. Record new baselines before architectural changes. Use temporary
install prefixes under `$TMPDIR` rather than overwriting the user's build.

Full acceptance command: `sh tests/mcp_acceptance.sh`. It exercises native
mono/split × curl/stdlib, service integration, MCP protocol/session/HTTP and
optional resources. **This environment denies local socket binds**: the
matrix stopped at its initial probe with `EPERM / Operation not permitted`.
Native unit tests pass but some socket cases can be skipped. Do not infer live
acceptance from them. Run the full matrix on unrestricted macOS and Linux.

Useful focused suites:
* `src/command/service/integration_test.py` with `M8_SERVICE_TEST_BINARY` set.
* `tests/mcp_services.sh ABSOLUTE_M8_PATH`
* `tests/mcp_protocol.py`, `tests/mcp_session.py`
* `tests/mcp_http.sh ABSOLUTE_CLI ABSOLUTE_SERVICE_COMMAND`
* `tests/mcp_resources.sh` (requires jq)
* `service/pump_test.zig`, `service/process_test.zig`
* `mcp/http_recovery_test.zig`, `mcp/http_spawn_test.zig`

Keep size/linkage checks and live lifecycle checks as separate evidence. A
clean source grep is not proof of libc-free linkage, and a smaller binary is
not proof of correct cancellation or process cleanup.
