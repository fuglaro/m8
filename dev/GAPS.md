# MCP/service migration work

## Status

- The user reran the native runtime after the ARM64 continuation fix and reports it is fine.
- Both HTTP backends share the direct session owner and response policy; the legacy driver and private m8 HTTP workers are removed. Curl remains default.
- Persistent stdio and HTTP adapters share broker-owned JSON-RPC replies and roots;
  file URIs use standard URI formatting rather than duplicated escaping loops.
- The service relay uses Io.Batch with bounded writes to exclusive child-input pipes.
- One-shot requests serialize their envelope in one pass; result/error validation
  retains the parsed value, and ordinary JSON output streams directly to writers.
- Service listeners retain owned, identity-checked endpoint cleanup; raw binding
  entry points are removed. Pending connects wait on socket and signal wake
  against one absolute deadline, without periodic interruption probes.
  Endpoint permission changes and guarded removal use standard filesystem
  operations. The restrictive creation mask and native ownership/identity
  checks remain; cleanup blocks I/O cancellation before attempting removal.
- Service startup uses a fresh standard-spawned supervisor, not an application fork.
  The user reports the split and monolithic startup checks pass.
- `build.zig` has no explicit libc linkage. Linux production, tests and probes
  compile without libc on amd64 and arm64; macOS uses mandatory `libSystem`.
  Linux command and probe roots reject libc linkage at compile time, including
  the complete test root.
- Use narrow `std.os.linux` syscalls only where Linux-specific semantics require
  them; use stdlib read, poll and close operations otherwise.
- DNS lookup and trust-root setup remain synchronous; addresses stay pinned
  until restart. Refresh and bounded startup lookup remain unresolved.

## Remaining cleanup

- Review the diff against main for redundant ownership, state and cleanup paths.
- Remove machinery rather than rename native calls or hide them behind a compatibility layer.
- Preserve protocol-blind services, single-threaded execution, backpressure, interruption, child cleanup, endpoint security and half-close semantics.
- The findings below identify remaining behaviours and API questions, not proven blockers or an established implementation order.
- Remaining native operations serve explicit behaviour:
  - Status-flag changes/restoration preserve shared open-file descriptions,
    including when a close-owned sink has surviving duplicates.
  - Readiness-driven accept handles WouldBlock without a blocking accept loop.
  - Endpoint metadata retains UID, device/inode and no-follow checks; peer
    identity comes from the connected socket rather than a PID file.
  - Signal-safe wake writes, session/group ownership and nonblocking reaping
    preserve interruption and descendant cleanup.
  - Socket sends keep reset errors and partial writes as normal outcomes.
- Native HTTP connection and send policy share one state machine per operation;
  only the platform-specific calls and errno decoding branch locally.
- The user reports the no-libc migration tests pass.
- Fixture plumbing uses standard pipe creation, Unix connections and send-side
  shutdown rather than separate platform implementations.
  Follow-up fixture and production changes compile on macOS and Linux
  amd64/arm64; runtime checks belong to the user. `test-compile` compiles only; `socket-io-probe` builds only.

## Linux socket probe

- Compile tests and build the probe without running either:
  ```sh
  zig build test-compile
  zig build socket-io-probe
  ```
- Run the user-controlled socket check from the repository root:
  ```sh
  python3 tests/socket_io_probe.py ./zig-out/bin/socket-io-probe
  ```
- The Python fixture checks a stalled 4 MiB peer alongside a fast client,
  half-close and full-close cancellation, reset-peer recovery, a deadline and
  signal wake. Building the probe does not execute it.

## Concurrent socket and child-process I/O is supported

- **Used for:**
  - `service connect`: copy stdin to the service's Unix socket and socket responses to stdout.
  - `service send`: send stdin or a supplied request to a child command while draining its stdout and stderr.
  - `mcp stdio`: write initialization messages to the upstream MCP server with interruption support.
- **Existing implementation:** `src/command/service/pump.zig`, `run()`.
  - This is not the MCP client-routing loop or the HTTP response-output queue.
- **Upstream design:** `Io.Batch` explicitly supports single-threaded concurrent I/O.
  - [The introducing PR, Zig #30743](https://codeberg.org/ziglang/zig/pulls/30743), demonstrates collecting child stdout and stderr with `-fsingle-threaded`.
  - Its stated motivation includes replacing poll without requiring task concurrency.
  - [A community socket example](https://ziggit.dev/t/concurrently-reading-and-writing-from-std-crypto-tls-client/17335/9) submits `net_read` and `net_write` together in a Batch.
    - That example uses an external TLS implementation; it demonstrates socket operations, not a recommendation to add that dependency.
  - Network operations are present in installed Zig 0.17.1; older 0.16 discussions saying they are absent do not describe this version.

### Reported bug: large writes to blocking child-process pipes

- **Used for:** `service send` writing a request while reading the child's stdout and stderr.
- **Failure to prevent:**
  - The parent blocks writing a request larger than the child-input pipe can hold.
  - The child blocks writing output before it reads the rest of that request.
  - Neither reaches the read that would let the other finish.
- **Public evidence:** [Zig #31718](https://codeberg.org/ziglang/zig/issues/31718), “Io.Threaded: detecting non-blocking IO with poll is unsound”.
  - The second reproducer submits a child-stdin write and child-stdout read in one Batch, then deadlocks with large blocking writes.
  - The first reproducer separately shows readiness becoming stale when another reader consumes the data.
  - The report targets 0.16 development; it remains open when checked.
  - Installed 0.17.1 still has the relevant poll-then-blocking-write mechanism; no local reproduction was run in this research.
- **Upstream response:** [Andrew Kelley's comment](https://codeberg.org/ziglang/zig/issues/31718#issuecomment-13000053) discusses rejecting blocking files for concurrent operations or having the backend manage nonblocking flags.
- **General-descriptor workaround:** make sinks nonblocking with `fcntl`, then restore their flags. Exclusive child-input pipes use the bounded path below instead.
- **Bounded-write implementation:**
  - `service send` marks the child-input pipe it creates as an exclusive-writer pipe.
  - Each Batch write to that pipe is at most 4096 bytes on Linux or 512 on macOS; the 16 KiB read buffer and completion offset remain unchanged.
  - Small chunks take one write; larger chunks drain through successive completions in the same Batch loop.
  - This pipe no longer needs fcntl flag changes or restoration.
  - MCP stdio initialization also uses this path for the spawned server's stdin; generic socket-write fixtures keep their separate test-only setup.
  - The one-shot MCP client shares the same bound: Linux retains 4096 bytes; macOS uses 512 instead of 4096.
  - Idle waits remain blocking Batch waits, not periodic probes or a second scheduler.
- **Why that cap is justified for these pipes:**
  - [Linux `pipe_poll` and `anon_pipe_write`](https://github.com/torvalds/linux/blob/master/fs/pipe.c) report writable when a buffer slot is free; a slot accommodates the capped write.
  - [Darwin `pipe_select`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/sys_pipe.c) reports writable when at least PIPE_BUF bytes of pipe space are available, or the peer has closed.
  - The cap is Linux's 4096-byte PIPE_BUF or the 512-byte POSIX minimum on macOS. The parent is the only writer to the child-input pipe; a reader can only increase its available space.
  - This argument uses the target readiness implementations and exclusive ownership, not pipe atomicity alone.
- **Remaining scope:**
  - Inherited stdout/stderr and arbitrary sockets do not acquire these exclusive-pipe guarantees. Their existing nonblocking flag handling remains pending separate simplification.
  - Setting `File.flags.nonblocking` alone does not change the descriptor's OS flags.
  - Slow consumption of m8's stdout may legitimately propagate backpressure; there is no blanket promise that all transfers keep progressing.
  - Socket write-half shutdown in the shared byte-copy code uses the existing Io backend operation rather than an application C call.
- **Regression supplied, not run here:**
  - `tests/mcp_protocol.py` writes large stderr output before the fixture reads any request input, with no helper writer process.
  - Its large-exchange check covers both the one-shot MCP client and `service send`, including exact input/output/stderr contents and timeout cleanup.
  - No baseline-failure result or throughput/size improvement is claimed.

### Direct HTTP ownership (both backends)

- **Used for:** `mcp stream` retaining each local Unix client through its HTTP
  exchange, including initialization, SSE server requests, recovery and DELETE.
- **Implementation:** `http_session.zig` owns sockets and curl pipes in one
  single-threaded poll loop; `http_exchange.zig` incrementally parses responses.
  The default path no longer has a stdio-broker transport child or per-POST m8
  workers. Curl itself remains the default, legitimate HTTP child process.
- **Used for — readiness/setup:** bounded nonblocking socket/pipe I/O preserves
  backpressure and absolute deadlines while other exchanges progress. Reads,
  pipe writes, polling and closes use stdlib operations; Linux-specific syscalls stay narrow
  where target semantics require them.
  Listener and child-pipe close-on-exec flags come from standard creation;
  raw Darwin accepts acquire that flag explicitly. Owner setup changes only
  nonblocking status flags. A child-pipe regression checks both requirements.
  Stdio and curl owners issue one standard streaming write per ready pipe;
  partial progress advances their existing queues, and WouldBlock retains data
  for the next turn. Socket writes keep their reset-aware native bridge.
  Pipe fixtures cover saturation, resumed writes, exact bytes and closed readers.
- **Used for — child lifetime:** finishing an SSE result, timing out or losing a
  client stops and reaps its curl child via `Child.kill`. SIGCHLD only wakes the
  owner; it does not initiate shutdown. No wait thread was added.
- **Used for — native HTTP waits:** `http_native.zig` wraps `std.http.Client` in
  a narrow `std.Io` adapter. Bounded x86_64/aarch64 stacks use stdlib context
  switching and guard pages; socket waits return to the existing owner. No
  general-purpose runtime, OS thread or external dependency was added.
  Stack protection uses `std.process.protectMemory`; the finite mapping,
  inaccessible guard pages and context-switch ABI remain the same.
  Reads use standard nonblocking file operations. Writes use a short native send
  bridge because Threaded's file writer treats socket ECONNRESET as impossible;
  partial sends, WouldBlock and reset peers remain ordinary exchange outcomes.
  Installed Threaded `operate(.net_send)` is not a drop-in alternative: its
  message API supplies destinations and its synchronous path treats WouldBlock
  as unreachable. The connected byte-stream adapter yields on that outcome.
- **Shared policy:** `http_response.zig` handles JSON/SSE and HTTP status policy.
  `http_legacy.zig`, `http_driver.zig` and private HTTP subprocess modes are gone.
- **Remaining native policy:** DNS and trust roots are loaded synchronously at
  startup; native addresses are fixed until restart. Live refresh and bounded
  startup lookup remain unresolved. Serving waits retain absolute deadlines.
- **Relevant evidence:** [child-exit discussion](https://ziggit.dev/t/any-easy-way-to-check-if-the-childprocess-has-exited/3270)
  distinguishes exit notification from reaping. [Nonblocking discussion](https://codeberg.org/ziglang/zig/issues/37660#issuecomment-27837442)
  explains why readiness needs actual nonblocking descriptors. Neither establishes
  a missing current Zig API; aliasing C through `std.posix.system` is no migration.
### Socket-backend caveat, not a lack of duplex support

- [The networking discussion](https://ziggit.dev/t/state-of-networking-in-std-io/16553/19) explicitly identifies blocking sockets after poll as a timeout/readiness-race concern in `Io.Threaded`.
- [Zig #37660](https://codeberg.org/ziglang/zig/issues/37660) requests explicit nonblocking socket support; its comments discuss making Threaded sockets nonblocking internally for safe Batch operation.
- These reports concern backend guarantees and nonblocking controls, not the availability of concurrent socket read/write operations.
- The remaining signal, lifecycle and security entries below are separate research questions; these I/O findings do not establish or resolve them.

## Immediate signal interruption

- **Used for:**
  - `service connect`: interrupt a connection waiting for input or output.
  - `service send`: interrupt a child command exchange and start child cleanup.
  - One-shot `mcp request` and tool commands: interrupt the connection command exchange.
  - `mcp stdio` and `mcp stream`: interrupt waits for client traffic, server traffic or HTTP results.
- **Feature:** SIGINT/SIGTERM must wake these waits immediately.
- **Current mechanism:** A signal handler writes to a nonblocking self-pipe included in the wait set.
- **Standard composition:** `std.posix.sigaction` installs the handlers;
  `std.Io.Threaded.pipe2` creates the nonblocking close-on-exec wake pipe.
  Batch and explicit readiness sets consume the same wake descriptor.
- **Remaining native boundary:** the handler writes directly and preserves errno.
  Ordinary I/O-backend operations are not substituted inside a signal handler.
  Batch cancellation alone does not connect OS signals to a wait.
- **Alternative investigated:** a handler flag plus an atomic signal-mask/wait transition, rather than preserving a self-pipe by assumption.
  - `std.posix.ppoll` supplies the needed shape on Linux.
  - On macOS, the installed libSystem symbol table includes pselect but not ppoll; the stdlib ppoll declaration alone does not establish usable target support.
  - A replacement must wake the actual Batch waits as well as the explicit descriptor waits, and account for SIGCHLD, not just SIGINT/SIGTERM.
  - The self-pipe remains the shared signal-to-readiness bridge; no second
    mask/wait mechanism is introduced.

## Half-close versus full disconnect

- **Used for:** Concurrent callers connected to `mcp stdio` through the local service socket.
  - Finishing request input must not cancel a call whose response the caller is still reading.
  - Closing the connection completely must cancel its outstanding upstream request.
- **Feature:** A caller can finish sending and still receive its response. Fully disconnecting cancels pending work.
- **Current mechanism:**
  - macOS: kqueue write-filter EOF.
  - Linux: epoll HUP.
- **API observation, not an established feature blocker:** Read EOF does not distinguish those cases.
  - Linux has stdlib epoll bindings.
  - I found no public macOS replacement outside `std.c` for the current watcher.
  - **The unresolved target here is macOS.**

## Endpoint and startup-lock security

- **Used for:** `service connect` finding or starting a named service.
  - Check service directories and startup-lock files before using them.
  - Remove stale socket paths without deleting a replacement endpoint.
- **Feature:** Verify ownership, permissions and object identity before trusting or deleting service files.
- **Current mechanism:** Metadata checks use owner UID, device, inode, type, mode and link count.
- **API observation, not an established feature blocker:** `Io.File.Stat` exposes inode, type, permissions and link count, but not owner UID or device.
  - Replacing the existing metadata calls with `File.stat` alone would lose checks.

## Stopping the actual service process

- **Used for:**
  - `service stop`: identify the connected service process before signaling it.
  - `service list --active`: identify live service endpoints through a connection and peer query.
- **Feature:** `service stop` signals the process identified through the connected socket.
- **Current mechanism:** A peer-PID query through `getsockopt`.
- **API observation, not an established feature blocker:** I found no public `Io.net` or `std.posix` peer-credential query.
  - Socket-file ownership does not establish the connected process’s identity.

## Detached startup and process-group cleanup

- **Used for:**
  - `service connect` starting a missing service that remains alive after the connecting command exits.
  - `service send` and one-shot MCP commands stopping their connection/child commands on interruption or failure.
  - `mcp stdio` stopping its upstream server, and `mcp stream` stopping timed-out or cancelled curl exchanges. Native exchanges unwind without child processes.
- **Feature:** Start a detached service, then support bounded whole-group shutdown and reaping.
- **Current composition:** `std.process.spawn` starts a fresh private supervisor
  with standard stdin/stdout control/report pipes. It calls `setsid`, then
  standard-spawns the service with `.pgid = 0` and explicit stdio.
  - The helper is the session leader; the service is a separate group leader,
    not a session leader capable of acquiring a controlling terminal.
  - A two-operation Batch waits on control and signal wake. Connector EOF aborts
    and reaps the service group; release after readiness lets the service persist.
  - The connector uses `Child.wait` to reap the supervisor. Status decoding in
    other process waits uses `std.Io.Threaded.statusToTerm`.
- **Remaining native boundary:** session creation, nonblocking `waitpid` and
  whole-group signaling/escalation. `Child.wait/kill` owns an individual child,
  not surviving descendants in its group.
- **Evidence:** [Zig #19205](https://github.com/ziglang/zig/issues/19205) discusses
  detached spawn; installed `SpawnOptions` has group selection but no session
  option. [Croner's Zig supervisor](https://github.com/xcaeser/croner) also uses
  standard spawning with native group supervision; delegating daemon startup
  to a service manager is not a replacement for m8's on-demand ownership.
- **Verification:** startup changes compile; the user reports the split and
  monolithic service integration checks pass.

## Accepting connections while serving existing clients

- **Used for:** `mcp stdio` accepting another local caller while existing callers are waiting for responses from the shared MCP session.
- **Feature:** Accept new clients without stopping existing traffic.
- **Facility already found:** `Server.accept`.
- **Composition question:** Accept is not an `Io.Batch` operation. That does not establish that accepting while serving clients is blocked.
  - Evaluate the simplest supported readiness/accept composition; do not introduce per-client tasks merely to fit one API shape.

## Not blocked by the research

- The existing service/MCP layering.
- JSON-RPC, schemas and tool projection.
- Typed Unix socket lifecycle and write-half shutdown.
- Ordinary process spawning.
- Single-threaded bounded duplex Batch I/O and Batch deadline waits.

**These are unresolved API or composition points in my research—not proof that the features are impossible.**
