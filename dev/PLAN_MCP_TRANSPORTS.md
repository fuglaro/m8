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

## Follow-up verification

* Supported version remains `2025-03-26`, pinned in help and fixtures; reviewed
  [its transport specification](https://modelcontextprotocol.io/specification/2025-03-26/basic/transports).
* Fixed shared stdio initialization IO, pending-response delivery, EOF response
  retention, persistent buffer allocation, and broken upstream-input handling.
* HTTP session IDs reject empty, whitespace, control and non-ASCII values.
* Cancellation reaches HTTP as a `notifications/cancelled` POST. The process-only
  driver fixture checks forwarding and a lost exchange with exactly one attempt.
* HTTP session DELETE runs best-effort on EOF/interrupt after active jobs stop.
  Both backends retain session/auth/protocol headers, accept unsupported DELETE
  (405), and bound cleanup by the timeout; broker shutdown may shorten that grace.
  The process-only fixture checks metadata and preserves interrupt status 130.
* Curl disables user configuration to prevent accidental redirect/credential
  policy overrides. Neither backend follows redirects.
* Full tests pass in both HTTP builds: 644 passed / 11 skipped and
  641 passed / 14 skipped, each of 655 total.
* Small, split-all and no-curl split-all builds pass. Seven offline protocol CLI
  tests and resource shell checks pass with monolithic and split launchers.
* `tests/mcp_http.sh` explicitly skips on this runner's denied socket binds.
  Its DELETE assertion follows service stop; fixture checks include auth,
  negotiated headers, JSON/SSE, interleaving, timeout, invalid responses and no replay.
* Python compilation, shell syntax and unstaged whitespace checks pass.
* Measured sizes and import review: [SIZE_REPORT.md](SIZE_REPORT.md).

### Open acceptance

* Run named-socket stdio and HTTP suites on unrestricted macOS and Linux; the
  existing skip is not a pass. Real HTTP DELETE and cross-stream server-request
  handling remain unverified here.
* Optional idle GET and resumption remain unimplemented. POST SSE handles the
  currently supported server requests; resolve this plan requirement explicitly
  before calling the entire transport package complete.
* Expand fixtures for session expiry/auth failures, numeric and string routing
  IDs, unsupported server requests, late replies and large duplex traffic.
* Linux runtime checks are still required; prior Linux cross-compilation is not
  evidence of peer/disconnect behavior on that platform.

### Offline fixture expansion

* The process-only HTTP driver fixture injects `AuthFailure` and `SessionExpired`.
  * Both failures reach their matching JSON-RPC request; each exchange runs once.
  * This checks driver propagation/no replay, not actual HTTP 401/403/404 handling
    or backend header parsing; real HTTP integration remains unverified here.
* Shared stdio handshake checks cover initialization failure, roots, ping,
  unsupported server requests and retained coalesced frames without named binds.
* The offline CLI fixture checks large params, echoed payload and a large response
  while a child process emits separate stderr; no threads or dependencies added.
  * This exercises the request subprocess launcher, not the live broker pump.
* `zig build` and `zig build -Dsmall=true -Dsplit=all` pass.
* Full suites: default 646 passed / 11 skipped; no-curl 643 passed / 14 skipped
  (657 total). All 9 CLI tests pass through monolithic and split invocations.

### Live acceptance fixture package

* `tests/mcp_session.py` exercises the real named-socket stdio broker through
  `service connect` and direct local callers.
  * One shared initialize/initialized exchange; reversed replies for identical
    numeric and string caller IDs; one restored reply followed by connection close.
  * Half-close callers do not cancel; full disconnect cancels the wrapped ID.
  * A late response precedes the reply to a new caller reusing the original ID.
  * Startup ping/roots/unsupported replies, raw upstream error envelopes, helper
    failure status and a large broker request/response are asserted.
* Its deterministic peer has an offline reorder/cancellation self-check.
* HTTP integration adds real 401/403/404 cases, wrong SSE response IDs,
  exact-once initialization and distinguishable concurrent response content.
  * Corrected the positive SSE fixture's non-JSON keepalive to an SSE comment.
  * Ping cannot report success without receiving the broker's separate POST.
* Six socket-free HTTP fixture tests check statuses, SSE payloads, header
  rejection, ping success/failure, initialization and DELETE. These are fixture
  tests, not backend integration evidence.
* Both live suites isolate harness/config environment and keep Unix endpoint
  paths short enough for ordinary macOS temporary-directory layouts.
* `tests/mcp_acceptance.sh` builds/tests all four launcher/backend combinations
  on an unrestricted host. It fails denied-bind preflight instead of accepting skips.
* Available verification: both Zig suites succeed (cached); 9 protocol CLI cases
  pass through the existing split launcher and direct MCP binary; all 6 HTTP
  fixture tests and the stdio fixture self-check pass. Service CLI tests report
  19 passed / 9 skipped. Live stdio/HTTP scripts skip on EPERM; the strict matrix
  correctly exits nonzero at its bind preflight. Linux/macOS live runs remain open.

### Optional stream scope decision

* Reviewed the pinned [2025-03-26 transport specification](https://modelcontextprotocol.io/specification/2025-03-26/basic/transports).
* Client idle GET is MAY; stream resumption is conditional on wishing to resume.
* This client deliberately uses POST streams for its supported server requests,
  with no idle subscriptions and no reconnect/resume. Optional GET/resumption
  are outside this supported profile, not a missing mandatory client method.
* Servers requiring a standalone idle event stream are not supported. Docs state
  that limitation; do not infer unrestricted Streamable HTTP interoperability.
* Session-bearing HTTP 404 requires fresh initialization, separately from the
  no-replay rule. The recovery package below implements that lifecycle boundary;
  unrestricted backend integration remains required before claiming conformity.


### HTTP 404 recovery without replay

* Both backends classify a session-bearing POST 404 as `SessionExpired`.
  Stateless 404, authentication errors and other statuses remain request failures.
* The driver fails the affected call, kills/reaps other old-session workers and
  fails their requests as uncertain. No failed or outstanding call is replayed.
* One driver owner initializes with the original payload and no session/protocol
  headers, then completes a private initialized-notification barrier.
  * Session/protocol metadata is replaced, not inherited from expired state.
  * Server-request responses can pass during lifecycle exchanges while new calls wait.
  * Local initialize replies remain a broker snapshot; changed protocol or
    capabilities fail recovery rather than silently exposing stale metadata.
* Recovery failure leaves the driver alive but unavailable, returning matching
  JSON-RPC errors for later calls until explicit restart. It attempts DELETE if
  fresh initialization created a session before the barrier/profile failed.
* Four process-only recovery tests cover fresh headers, barrier ordering, ping
  during recovery, old-worker result suppression, no replay, initialization and
  barrier failures, and changed-profile rejection. Existing multiplexing coverage
  keeps expiry separate from the requests whose successful ordering it asserts.
* The real HTTP fixture retires its session, issues unique IDs and rejects old
  IDs and pre-initialized calls. Live tests require exactly two initializations
  around expiry and a successful later call; these live assertions have not run.
* Verification: default 652 passed / 11 skipped; no-curl 649 passed / 14 skipped
  (663 total each). Seven socket-free HTTP fixture tests and nine protocol CLI
  cases pass. Ordinary and small split-all builds pass; the real HTTP script
  explicitly skips on EPERM. Unrestricted macOS/Linux acceptance remains open.
