# MCP work plan — generic services

Parent: [Execution plan](PLAN_MCP.ms). Design: [MCP](IDEAS_MCP.md).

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
