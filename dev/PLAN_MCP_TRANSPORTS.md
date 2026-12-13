# MCP work plan — transports, fixtures and integration

Parent: [Execution plan](PLAN_MCP.ms). Design: [MCP](IDEAS_MCP.md).

## Boundary

Own long-lived upstream IO, not generic service configuration or tool schema
policy. Keep transport-specific code private under `src/command/mcp/`.
Agree the session/routing interface before parallel implementation.

## Process and IO approach

* Use the installed Zig's process/Unix socket primitives.
* Single-threaded event handling and child processes implement concurrency.
  * Existing pipe-draining code is a reference, not automatically a duplex relay.
* Stream IO with backpressure; retain only active messages/session state.
* Keep server stderr separate from its JSON-RPC stdout and drain it continuously.
* Do not collect a long-lived server with a run-and-wait subprocess API.
* Service SIGINT shuts down transports and reaps their children.
* Test true full close versus write-half close before relying on disconnect detection.

## Stdio

* Launch the exact supplied argv with the intended environment.
* Frame JSON-RPC as MCP stdio requires, including incremental/partial reads.
* Feed initialization and later requests through the same persistent process.
* Keep reading replies, notifications and server requests while writing requests.
* Support multiple outstanding local callers and interleaved upstream responses.
* Handle server exit, invalid stdout, broken pipes and launch failure visibly.
* No automatic restart/replay of uncertain calls.

## Streamable HTTP

* Follow the current Streamable HTTP specification, not legacy HTTP+SSE.
* Reuse `no-curl-dep` at compile time: curl by default, stdlib HTTP otherwise.
  * Do not link/carry both implementations into the same command artifact.
  * Extract shared low-level transport code only where it earns a real boundary.
* Evaluate configured URL, Bearer token and timeout commands using established
  value-command conventions; fail clearly rather than silently dropping required auth.
* Implement the initialization exchange, negotiated protocol header and optional
  server-issued session ID; retain session headers for later requests.
* Handle HTTP status and headers separately from JSON-RPC result/error payloads.
* Support both JSON responses and incremental SSE response bodies allowed by
  Streamable HTTP, including partial lines/events and multiple protocol messages.
* Handle notification POST acceptance without waiting for a JSON-RPC response.
* Support an optional server event stream where needed for supported server
  requests; lack of optional GET support must not prevent ordinary operation.
* Maintain routing when replies and server requests arrive on different streams.
* Handle auth errors, timeout, session expiry, dropped streams and invalid content types.
  * No interactive login, token storage or OAuth discovery inside the adapter.
  * No silent replay of an uncertain tool call after session/connection loss.
* Propagate cancellation through a protocol notification, not just a killed curl.
* Cleanly close session resources on shutdown where the protocol supports it.
* Avoid header/body credential leaks and forwarding credentials to a different origin.

## Fixtures

Use local deterministic fixtures with no fetched test dependencies.

* A stdio fixture speaks enough MCP to initialize and list/call tools.
  * Can delay/reorder responses, send server requests/notifications, report errors,
    return mixed content, and exit mid-request.
* A loopback HTTP fixture supplies JSON and SSE modes.
  * Checks Accept/content type, protocol/session headers and Bearer authentication.
  * Exercises 202 notification acceptance, optional GET, session expiry, malformed
    SSE, dropped connection, HTTP errors and explicit timeout.
* Prefer compiled fixture executables or existing test-process patterns.
  * Keep fixture complexity in tests rather than adding production abstraction.
* Assert no repeat of the side effect when a response stream is lost.
* Ensure fixtures and services are reaped even on test failure.

## End-to-end acceptance

* Real `service connect` → MCP service → fixture → restored response.
* One upstream process/session serves sequential and simultaneous callers.
* Duplicate original IDs do not collide and reversed replies reach correct callers.
* Interruption cancels the correct request; half-close does not cancel it.
* Upstream failure reaches raw callers as a visible JSON-RPC error, not empty EOF.
  * `request` and tool helpers turn that error into nonzero status.
  * Protocol-blind `service send` does not inspect JSON to infer failure status.
* Test stdout/stderr isolation and large duplex messages through the actual launcher.
* Run the HTTP suite against curl and stdlib builds without a public network.
* Test monolithic and split command invocation with the current launcher path rules.

## Resource composition example

Source: [Resources and templates](IDEAS_MCP_RESOURCES_AND_TEMLATES.md).

* Add fixture methods for template listing and concrete resource reading.
* Validate the documented `repo://files/{path}` composition, not arbitrary RFC 6570.
* Test spaces, slashes, Unicode and reserved characters in the path.
* Test text output, non-text rejection and upstream errors.
* Check the actual m8 definition parses and receives `__path__` correctly.
* Exercise with jq when available through an explicit optional test path.
  * Ordinary builds and tests must not acquire a jq dependency.
* Do not add native resource/template commands to simplify the fixture.

## Documentation and final review

Coordinator owns final integration; workers supply accurate local details.

* Help pages specify all subcommands/options, config environment and dependencies.
* Add `docs/mcp.md` and an appropriate README/command index link.
* Update configuration docs for `core/services.json` and service environment.
* Document service socket authority, fixed roots and non-confinement.
* Document one-request completion, cancellation limits and no automatic replay.
* Show explicit and configured launch, stdio and HTTP, raw requests, tool helpers,
  schema-generated definitions and resource composition.
* Present m8 definitions in terminal and stored Markdown spellings.
* State scope exclusions without implying OAuth or native resources are forthcoming.
* Update building docs for HTTP build-option behaviour and split commands.
* Record measured sizes using the existing report workflow and explain notable weight.
