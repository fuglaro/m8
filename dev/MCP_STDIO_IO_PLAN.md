# Persistent stdio broker: Zig 0.17.1 I/O boundary

## Current ownership

- `stdio.zig` owns one upstream process and 64 fixed local-client slots.
  - Per-client arenas retain parsed IDs and queued responses until release.
  - Frame, queue and aggregate arena limits bound admission and retained memory.
  - Pending state pairs the caller's original JSON ID with the private upstream ID.
  - Released slots are reused only after consuming the current readiness turn.
- `broker.zig` owns shared JSON-RPC envelopes, result/error replies and local roots.
  - Stdio and HTTP adapters use the same reply construction and root policy.
  - File URIs use `std.Uri` path escaping, not transport-local encoders.
- The service layer remains protocol-blind.
  - Its fixed byte pump is not a client-routing or JSON-RPC event-loop framework.

## Initialization

- A two-operation Batch waits on upstream input and the shared signal wake pipe.
  - INT/TERM takes precedence over accepting a ready initialization response.
  - SIGCHLD wakes the wait without being mistaken for service interruption.
  - Cancellation settles the read before its storage expires or the pipe closes.
  - No periodic signal-check timer or worker thread is used.
- Initialization handles upstream ping, roots and unsupported-method requests.
  - Temporary envelopes and replies use a per-frame arena.
  - Read-ahead bytes survive into the ordinary session loop.
- Writes use the service pump's exclusive-child-input-pipe bound.
  - Each write is at most 4096 bytes on Linux or 512 on macOS.
  - This is not a general guarantee for inherited outputs or arbitrary sockets.

## Persistent traffic

- One nonblocking readiness loop owns listener, clients and upstream pipes.
  - Partial writes retain offsets or queued bytes under backpressure.
  - A half-closed caller can still receive its pending response.
  - Full disconnect forwards cancellation with the private upstream ID.
  - Late replies cannot be delivered to a replacement client.
- Client framing and JSON-RPC routing have concrete, separate boundaries.
  - Routing parses borrowed input before compaction; retained strings belong to
    the client arena, without a detached copy of every line.
  - A matching cancellation stops coalesced framing before client release.
  - EOF routes a final unterminated record before the half-close transition.
- Full-disconnect readiness uses kqueue on macOS and epoll on Linux.
  - Read EOF alone does not distinguish write-half shutdown from full close.
- Signal wakeup, child ownership and descriptor setup remain explicit.
  - The handler preserves errno and writes to a nonblocking close-on-exec pipe.
  - The session closes upstream pipes and stops/reaps the process group on exit.

## Remaining standard-library composition work

- Installed `Server.accept` and `net_write` do not supply the existing
  nonblocking accept/write semantics as drop-in replacements.
  - Missing one Batch operation is not evidence that a whole feature is blocked.
  - Streaming File writes treat socket reset as impossible; do not silently
    replace normal reset handling with that assumption.
- Do not add per-client tasks, idle accept probes, a worker thread or a second
  scheduler merely to remove a visible native call.
- Any outstanding-operation migration must settle borrowed queue storage before
  compaction, arena release, descriptor closure or slot reuse.
- [GAPS.md](GAPS.md) records behavioural requirements and upstream evidence.
  - These are remaining design questions, not proven Zig-wide limitations.
