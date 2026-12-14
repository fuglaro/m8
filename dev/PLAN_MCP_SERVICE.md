# MCP work plan — generic services

Parent: [Execution plan](PLAN_MCP.ms). Design: [MCP](IDEAS_MCP.md).

Status: implementation complete; available verification passes. Named-socket
lifecycle checks remain unverified on this restricted runner, not marked passed.
See the completion record below.

## Boundary

Own process lifetime and byte connections, never JSON-RPC or MCP roots.
Use `src/command/service.zig` plus small private modules in `service/` where a
real boundary warrants them. No in-process threads or general daemon framework.

## Configuration and addressing

* Follow the existing config discovery/layer precedence for `core/services.json`.
* Define named launch argv and environment, permitting explicit launch override.
* Use child-environment conventions without pulling provider execution into service.
* Resolve mob context consistently for connect/list/stop and `stop --mob MOB`.
* Resolve sockets at `M8_MOB_DIR/.services/NAME/INSTANCE`.
  * Validate name/instance path components; reject traversal and ambiguous names.
  * Report Unix socket path-length failures clearly.
* Use user-restricted service directories and sockets.
* Configured listing and active listing remain distinct.

## Connect and startup

* Connect to an existing live socket before attempting startup.
* Serialize startup with a small OS/filesystem mechanism.
  * Handle failed launch, stale endpoints, and concurrent connectors.
  * Do not unlink a live service's socket or blindly kill a PID from stale metadata.
* Pass the socket path on the service child's stdin, then close that input.
* Keep diagnostics on stderr and protocol output free of startup messages.
* Let the service survive the initiating connector without inheriting its terminal
  or keeping its pipeline descriptors open accidentally.
* Relay stdin to socket and socket to stdout with bounded streaming buffers.
  * EOF on stdin shuts down the socket's write side only.
  * Continue reading the response until socket EOF.
  * Keep both directions moving; large output must not deadlock large input.
* Preserve command exit/failure semantics, including interruption and broken pipes.

## Send

* Run arbitrary CMD with REQUEST as its stdin, verbatim.
* Accept argv REQUEST or stdin when omitted; empty argv REQUEST is a real value.
* Close child input after sending, then forward stdout to EOF.
* Drain diagnostics without blocking stdout or exposing them as response data.
* Propagate nonzero status and interruption.
* Do not parse, delimit, or manufacture protocol responses.

## Stop, list, cleanup

* List configured names and live name/instance pairs deterministically.
* Match stop targets by mob, optional name and optional instance.
* Identify the actual socket peer and send SIGINT on Linux/macOS.
  * Investigate native peer-identity facilities rather than trusting a PID file.
* Service shutdown closes listeners, removes only its own endpoint, and reaps children.
* Stale cleanup never widens permissions or follows an arbitrary supplied path.
* Socket access is authority; a connector's shield cannot retroactively jail a server.

## Acceptance

* Explicit and configured commands; environment and config precedence.
* Service launch path delivered on stdin with no protocol pollution.
* Empty/binary/large request and response bytes remain unchanged.
* Large simultaneous duplex traffic completes without deadlock.
* Write EOF permits a delayed response; service stays alive for later callers.
* Simultaneous first callers produce one owner; failed startup can recover.
* Stale socket recovery; live owner is not replaced.
* Socket/directory permissions, invalid components and overlong paths.
* Active/configured listing and stop selection across mobs/instances.
* Linux/macOS peer identification, SIGINT and cleanup where runners are available.
* No leaked child processes, inherited pipeline descriptors or temporary files.

Return changed files, tests run, platform limitations, and integration requests
to the coordinator. Do not edit shared registry/build files without ownership.

## Completion record

Implementation:

* The initial service implementation is in `b804ded`; this follow-up completes
  lifecycle and streaming gaps found in its review.
* `service.zig` owns config discovery/precedence, endpoint addressing, private
  directory validation, startup locks, stale recovery, listing and peer stop.
  * Symlinks are not followed inside the service tree. Directory permissions
    are narrowed by descriptor, never widened during cleanup.
  * Only a missing/refused connection permits startup or stale recovery;
    a busy listener, permission failure or inconclusive probe is not stale.
  * Locks live under `NAME/.locks/INSTANCE`, avoiding collisions with valid
    instances such as `0.starting`. Stable lock inodes intentionally persist.
  * Linux metadata uses native `statx`; Darwin uses its native stat ABI.
* `service/process.zig` owns signals, child-group cleanup and startup supervision.
  * A separate-session launcher supervises startup until the first socket is
    ready. Failure, timeout, interrupt, or connector death stops the launch group.
  * Successful handoff reaps the launcher and leaves the service independent
    of the connector's terminal, pipeline descriptors and lifetime.
  * A busy newly launched listener is retained, not killed under other callers.
* `service/pump.zig` streams independent bounded byte directions. Request EOF
  half-closes the socket only after pending input is sent. Response EOF cannot
  truncate input. Send drains stdout and stderr independently, preserves child
  status, and reports rejected input even after a zero-status child exit.
* MCP's shared stdio broker uses the service's ownership-aware listener guard.
  Endpoint removal checks device/inode identity; child-group shutdown escalates
  even when the group leader exits before its descendants. HTTP shares this
  local listener through the broker, without gaining protocol logic in service.
* Command help and [local-service documentation](../docs/services.md) describe
  launch/environment overrides, timeouts, detached diagnostics and authority.
  Transport build documentation also matches the actual curl/stdlib selection.

Verification on aarch64 macOS with Zig 0.17.1:

* `zig build` — passed.
* `zig build test` — 639 passed, 11 skipped (650 total).
* `zig build test -Dno-curl-dep=true` — 636 passed, 14 skipped (650 total).
* `zig build -Dsmall=true` — passed.
* `zig build -Dsmall=true -Dsplit=all` — passed.
* `zig build -Dsmall=true -Dsplit=all -Dno-curl-dep=true` — passed.
* Service CLI integration against the monolithic launcher, split launcher, and
  no-curl split launcher — each 19 passed, 9 skipped (28 total).
  * Available cases include config-layer merging and environment precedence,
    empty/literal-separator argv requests, binary/large stdin, early stdout
    closure, concurrent diagnostics, status propagation, broken output pipes,
    startup timeout, SIGINT, SIGKILL control-pipe cleanup, and symlink safety.
* Unnamed-socket and process unit checks exercise simultaneous duplex traffic,
  delayed responses after EOF, continued input after response EOF, shared
  descriptor-flag restoration, descendant escalation, and successful detached
  handoff without inherited stdout/stderr pipeline descriptors.
* Monolithic/split command help and direct `m8-service send` invocation — passed.
* Real `mcp request` → `service send` → offline MCP fixture composition — passed.
* `tests/mcp_resources.sh` — passed with the installed jq/Python.
* `tests/mcp_services.sh` — explicit skip: runner denies Unix socket bind (EPERM).
* Python compilation, shell syntax, `zig fmt`, and `git diff --check` — passed.
* `zig build -Dtarget=x86_64-linux-gnu` — cross-compilation passed; not executed.

Size review (native ReleaseSmall, split-all; byte counts, not thresholds):

| Command | Default HTTP selection | `no-curl-dep=true` |
| --- | ---: | ---: |
| `m8-service` | 275816 | 276232 |
| `m8-mcp` | 351224 | 660328 |

Service's weight includes layered config/JSON/environment handling and POSIX
process/socket IO, not the harness or MCP protocol. The no-curl HTTP/TLS cost is
paid by MCP, not service. No registry, build, dependency, harness or provider
files needed modification.

Platform limits and integration follow-up:

* This runner forbids named AF_UNIX binding. The nine CLI skips cover actual
  listener reuse, stale recovery, concurrent startup ownership, socket/directory
  permissions, suffix-named instances, socket-target symlinks, active listing,
  and name/instance/mob stop selection. Run the checked-in suites on unrestricted
  Linux and macOS runners before claiming those platform checks passed.
* Native SO_PEERCRED (Linux) and LOCAL_PEERPID (macOS) code is implemented;
  signal delivery to a real named-socket peer is part of those pending checks.
* No additional build/test registry integration is required. The new Zig tests
  are imported through the existing service command test registration. The
  broader protocol/HTTP work packages retain their own acceptance ownership.
