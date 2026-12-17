# MCP/service: simplify mechanisms, preserve the boundary

## Scope

* The managed service infrastructure stays protocol-blind.
  * MCP owns sessions, JSON-RPC, routing, schemas and tool projection above it.
  * This separation already exists; it is not a missing refactoring.
* The earlier recommendation to remove managed services/persistent adapters is
  withdrawn. It confused a shared implementation dependency with failed layering.
* Simplify the mechanisms that deliver the existing behaviour.
  * Missing an equivalent API name is not evidence that a feature is blocked.
  * Do not add an application OS compatibility library, another scheduler,
    handwritten extern declarations or copied syscall machinery.
  * Do not hide direct C calls behind aliases.
* Preserve the product constraints.
  * Process concurrency and single-threaded I/O owners, not per-client tasks.
  * Curl stays the default; stdlib HTTP/TLS remains an explicit build choice.
  * No silent reduction in endpoint security, cancellation or child ownership.
  * No explicit libc link requirement justified merely by this implementation.
  * macOS's toolchain-owned libSystem use is not application C binding code.

## Concrete working record

* [GAPS.md](GAPS.md) records command uses, evidence and unresolved questions.
  * Public upstream discussions are evidence alongside installed source.
  * Version-specific reports are not generalized into unsupported features.
  * Bounded child-input writes, direct HTTP ownership and fresh service startup
    remove separate pieces of application-owned machinery.

## Bounded child-input writes

* The existing Batch loop retains its large read buffers and write offsets.
  * Small pipe writes complete in one submission.
  * Large chunks drain in bounded slices while child output remains readable.
  * No additional loop, recurring idle probe or task scheduler is introduced.
* Exclusive child-input pipes have an explicit bounded-write case.
  * `service send` caps child-stdin writes at 4096 bytes on Linux, 512 on macOS.
  * That pipe no longer needs status-flag changes or restoration.
  * MCP stdio initialization uses the same path for its server-input pipe.
  * The one-shot MCP client uses the same target-specific write-size bound.
  * Arbitrary sockets and inherited stdout/stderr keep their existing handling;
    the pipe guarantee is not applied to unrelated descriptor types.
* The readiness argument is target-specific and ownership-specific.
  * Linux pipe polling reports an available buffer slot.
  * Darwin pipe selection requires at least PIPE_BUF space for writable status.
  * Linux uses its 4096-byte PIPE_BUF; macOS uses the 512-byte POSIX minimum.
  * m8 alone writes the created child-input pipe.
  * PIPE_BUF atomicity alone would not establish this argument.
* The byte-copy code delegates socket write-half shutdown to the Io backend.
* Regression coverage uses real command processes, not another test scheduler.
  * The fixture writes large stderr before reading the request.
  * Both `service send` and one-shot MCP exchanges must drain it and complete.
  * Exact request, response and stderr contents are checked.
  * Timeout/group cleanup bounds failures.
  * Test execution belongs to the user; no pass or baseline-failure claim is made.

## HTTP initialization input

* `mcp stream` reads its initial message through a fixed two-operation Batch.
  * Stdin and the existing signal wake share one blocking wait.
  * The initialization reader no longer performs its own C poll/read sequence.
  * Pending reads survive a child-exit wake; interruption takes precedence over
    input that becomes ready in the same wait.
  * Cancellation precedes buffer destruction on every return path.
* Framing and admission behaviour stay local to the HTTP session owner.
  * Preserve coalesced messages for the later session loop.
  * Retain CRLF framing, the final unterminated message, EOF and the input limit.
  * No task, recurring idle probe or descriptor-mode change is added.
* The supplied process regression covers framing, EOF and SIGTERM while stdin
  remains open without input.
  * Native split artifacts and the focused test compile; no tests are run here.
  * Persistent HTTP traffic uses the direct owner described below.

## Direct HTTP ownership

* Both HTTP backends share `http_session.zig`, not private m8 workers.
  * The owner schedules exchanges, local clients, output and absolute deadlines.
  * Curl is the default exchange process; the native build uses `std.http.Client`
    with bounded continuation stacks and standard TLS.
  * `http_response.zig` owns shared JSON/SSE and status policy.
  * Recovery preserves uncertain-result handling without replay.
* The worker protocol, worker input queues and driver are removed.
  * [MCP_ARCHITECTURE_RESULTS.md](MCP_ARCHITECTURE_RESULTS.md) records the
    implemented shape and verification; worker-era instructions do not apply.
* Descriptor setup respects creation-time guarantees.
  * Standard listeners and spawned pipes are already close-on-exec.
  * The HTTP owner adds nonblocking status without reapplying descriptor flags;
    raw Darwin accepts acquire close-on-exec at acceptance.
* Endpoint operations retain their authority checks.
  * Standard permission changes follow the restrictive creation mask.
  * Standard removal follows the same device/inode/socket-type checks and runs
    with I/O cancellation blocked; it does not claim atomic conditional unlink.
* Native continuation stacks use standard memory protection.
  * `std.process.protectMemory` enables the usable stack, leaving both guards
    inaccessible without changing the context-switch boundary.
* Persistent upstream pipe writes use the standard streaming writer.
  * The descriptors are already nonblocking; partial writes advance the existing
    queues and WouldBlock returns control to the owner.
  * The stdio loop fixture uses real request/response pipes, not a socketpair.
  * Socket writes retain reset-aware handling rather than using a file writer.
* Native HTTP connection and send policy are shared across platforms.
  * Native calls and errno decoding stay explicit at the operation site.
  * Retry, readiness, reset handling and error mapping are not duplicated.
* Persistent socket owners retain explicit nonblocking readiness loops.
  * Socket reset, partial writes, cancellation and deadlines remain normal
    exchange outcomes, not assumptions hidden by a generic file writer.

## Fresh service supervisor

* `service connect` spawns a private `service --supervise` entry point.
  * Standard child pipes carry the endpoint, startup report and release.
  * No allocator or I/O backend continues across an application fork.
  * The helper creates a session, then spawns the service in a separate group.
  * The service is not a session leader and cannot acquire a controlling tty.
* The helper owns startup until readiness releases it.
  * Control-pipe EOF, including connector death, stops and reaps the group.
  * A two-operation Batch waits for control or the existing signal wake.
  * Successful release reaps the helper without stopping the persistent service.
* Native code is confined to the remaining OS behaviour.
  * `setsid`, nonblocking child reaping and whole-group shutdown remain.
  * Wake-pipe creation and child-status decoding use public stdlib utilities.
  * The signal handler uses an async-signal-safe write; Linux raw syscalls leave
    libc errno untouched, and Darwin preserves it explicitly.
* `build.zig` has no explicit libc linkage. Linux production, tests and probes
  compile without libc on amd64 and arm64; macOS uses mandatory `libSystem`.
  Linux command and probe roots reject libc linkage at compile time, including
  the complete test root.
* Keep Linux-specific syscalls narrow where semantics require them; use stdlib
  read, poll and close operations otherwise.

## One-shot exchange

* Keep collection local to the one-shot client.
  * Its Batch drains stdout/stderr independently while writing bounded stdin.
  * Pipe EOF does not relinquish the child; an interruptible wait still reaps it.
  * `Child.id` records whether cleanup retains child ownership, without a second
    reaped flag in the client or `service send`.
* Serialize the request envelope once, including structured parameters.
  * Validated replies distinguish results from parsed RPC errors.
  * Diagnostics reuse the parsed error, including its data, without reparsing.
  * JSON result/detail output streams directly to its writer.

## Continue behaviour-first

* Inherited outputs and sockets
  * Investigate their actual readiness/write guarantees separately from pipes.
  * Preserve existing descriptor modes and legitimate downstream backpressure.
  * Do not claim bounded pipe writes remove every nonblocking requirement.
* Signal interruption
  * The requirement is waking the wait and cleaning up, not retaining a self-pipe.
  * Examine atomic mask/wait composition and the actual Batch integration.
  * Account for SIGCHLD and target symbol availability as well as INT/TERM.
* Connection acceptance and disconnects
  * Seek the simplest single-threaded composition for listener and client I/O.
  * Preserve response delivery after write-half EOF and cancellation on full
    disconnect; do not confuse a missing Batch accept operation with no solution.
* Endpoint authority
  * Identify the necessary ownership and replacement-safety checks explicitly.
  * A missing Stat field is an API observation; verify the complete standard
    facilities before calling it a feature blocker.
  * Do not substitute unauthenticated PID files for connected-peer identity.
* Process lifetime
  * Separate survive-connector-exit, terminal/session behaviour, group signaling,
    child-exit observation and reaping instead of bundling them into one gap.
  * Keep service supervision in a fresh executable rather than an allocator-using
    fork continuation.
  * Preserve uncertain-result handling and no automatic replay during HTTP
    session recovery, plus bounded output and shutdown behaviour.

## Completion evidence

* Keep staged work and the index untouched; edits remain in the working tree.
* `zig build test-compile` compiles tests only. `zig build socket-io-probe`
  builds only; neither runs tests. The user runs runtime checks with:
  `python3 tests/socket_io_probe.py ./zig-out/bin/socket-io-probe`.
* The user reports the no-libc migration tests pass, alongside the prior ARM64
  continuation validation.
* Fixture simplification delegates pipe creation, Unix connections and send-side
  shutdown to existing stdlib APIs, without an application compatibility layer.
  Fixture and production follow-up checks are compile-only; runtime tests
  belong to the user.
* Report source/state removed and comparable split-artifact sizes when measured.
  * No byte saving, throughput gain or overall merge readiness is established
    by compile checks alone.
