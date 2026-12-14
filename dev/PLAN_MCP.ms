# MCP implementation plan

Status: initial implementation committed in `b804ded`; service follow-up
implemented and verified as recorded in [the service plan](PLAN_MCP_SERVICE.md).
Protocol/tool and transport review fixes and available checks are recorded below;
named-socket integration and the remaining acceptance gaps are still open.

## Authority and scope

[IDEAS_MCP.md](IDEAS_MCP.md) is the design checkpoint. This plan describes how
to execute it, not a replacement architecture.

* Deliver the whole initial scope, including stdio and Streamable HTTP.
* Keep MCP out of the harness, agent assembly, ledger grammar, and provider APIs.
* Tools remain ordinary commands; services remain protocol-blind.
* No OAuth commands, native resource/template helpers, or URI expander.
* Include the composed Bash/jq resource example and an offline test.
* No new fetched or vendored dependencies; concurrency is processes, not threads.
* Keep credentials out of diagnostics, receipts, and test artifacts.

## Reading and repository seams

* Read README mission, dev/STYLE_GUIDE.md, and the MCP design notes first.
* The minimum Zig version is in `build.zig.zon` (currently 0.17.1).
  * Use installed-toolchain APIs, not examples assuming an older Zig release.
* `src/command.zig` registers command modules.
* `build.zig` discovers direct `src/command/*.zig` files for split builds.
  * New command roots are `service.zig` and `mcp.zig`.
  * Private implementation files belong below command subdirectories.
* `src/api.zig` supplies command context and child environment handling.
* `src/config.zig` and `src/provider.zig` establish layered configuration patterns.
* `src/command/call.zig` establishes child IO and m8 output conventions.
* `src/command/url-provider.zig` establishes value commands and curl selection.
  * Reuse useful low-level boundaries, not provider retry or status semantics.
* `src/m8/` holds record writing and schema representation.
* `src/tests.zig`, existing process tests, and `tests/` establish test patterns.

## Work plans and ownership

* [Services](PLAN_MCP_SERVICE.md)
  * Generic service commands, service configuration, Unix sockets and lifecycle.
* [Protocol and tools](PLAN_MCP_PROTOCOL.md)
  * Request helper, JSON-RPC session, tool helpers, and m8 projection.
* [Transports and integration](PLAN_MCP_TRANSPORTS.md)
  * Upstream stdio/HTTP IO, offline fixtures, full-pipeline acceptance and docs.

These are bounded work packages, not permission to create a plugin framework.
File boundaries may become smaller when implementation shows a simpler shape.

### Coordinator

* Own `src/command/mcp.zig`, command registry, build/test registration, and final docs.
* Agree narrow internal interfaces with workers before parallel edits.
* Keep one owner per shared file; workers report requested integration changes.
* Review dependency reachability and split sizes, not just functional tests.
* Maintain progress and verification results in this file during execution.
* Do not touch unrelated staged or unstaged user changes.

### Delegation

* Service worker owns `src/command/service.zig` and `service/`.
  * Coordinate any `src/config.zig` edits with the coordinator.
* Protocol worker owns request/parameter and tool-helper modules under `mcp/`.
* Transport worker owns broker/upstream transport modules under `mcp/`.
* Fixtures can be delegated after their wire behaviour is agreed.
* Coordinator implements shared session routing or assigns it to exactly one worker.
* Delegation is optional; execute serially when that is cheaper than coordination.

## Execution order

### Establish the contracts

* Run baseline tests and record the toolchain and existing failures.
* Inspect actual Unix socket, poll/process, and signal APIs on the installed Zig.
* Check current authoritative MCP transport/session requirements.
  * Record the supported protocol version(s) in code/help and fixture expectations.
  * Current Streamable HTTP may use SSE response bodies; that is not the legacy
    HTTP+SSE transport being excluded.
* Agree the local one-request/one-response contract and session routing boundary.
* Build a thin real-socket/process probe before extensive helper code.
  * Verify write-half EOF, full disconnect, interruption, and duplex backpressure.
  * A read returning EOF alone must never be interpreted as cancellation.
  * Prove full-disconnect detection on Linux/macOS rather than assuming it.
* Choose straightforward config field names and parameter-update semantics.
  * Document them locally; do not ask the user to settle implementation trivia.

### Build the vertical slice

* Register command roots with useful help.
* Deliver explicit-command `service connect` and `send`.
* Deliver `mcp request` independently against a fixture command.
* Deliver one initialized stdio session and a request through the full pipeline.
* Test two callers with identical original IDs and out-of-order upstream replies.
* Confirm failures and interrupts reach the actual CLI caller, not just unit tests.

### Complete independent surfaces

* Complete named service config, listing, stopping, startup races and cleanup.
* Complete tool listing/details/calling and faithful m8 definitions.
* Complete session capabilities, roots, ping, unsupported requests and cancellation.
* Implement Streamable HTTP with session state, headers and streamed responses.
* Finish both HTTP build branches using the existing `no-curl-dep` convention.
* Test the resource composition example without adding native resource features.

### Integrate and finish

* Run the acceptance matrix in the work plans.
* Complete command help, configuration and composition documentation.
* Review size reports and imports; split commands must not pull in the harness.
* Record platform checks actually performed and any unverified platform cases.
* Update progress and non-pivotal assumptions; report completion and remaining caveats.

## Working rules

* Keep moving through ordinary implementation choices.
* Put non-pivotal assumptions in [CONFIRM_LATER.md](CONFIRM_LATER.md), with their
  consequence and the selected default; do not make them blocking questionnaires.
* Stop only for a pivotal uncertainty with no clearly aligned default.
* Do not silently reduce scope, mask failures, or claim unsupported platforms tested.
* Avoid policy limits disguised as security; validate framing and release completed
  state, and use explicit timeouts where the contract requires them.
* Hold active request/response state, not conversation history or an unbounded cache.
* Do not automatically replay uncertain side-effecting calls.

## Completion checks

* `zig build test`
* `zig build test -Dno-curl-dep=true`
* `zig build -Dsmall=true`
* `zig build -Dsmall=true -Dsplit=all`
* `zig build -Dsmall=true -Dsplit=all -Dno-curl-dep=true`
* Help and real command invocation through monolithic and split launchers.
* Real Unix-socket lifecycle checks on Linux and macOS where available.
* Offline protocol/HTTP fixtures; no credentials or public MCP endpoint required.
* Resource example tested with jq when installed; optional example dependency
  must not become a prerequisite for the ordinary Zig build/test target.
* `git diff --check` and documentation/example review.
* Capture command sizes using the repository's existing reporting workflow.
  * Explain significant weight rather than inventing arbitrary byte thresholds.

## Progress

* [ ] Baseline and contracts.
* [x] Service layer (available checks pass; named-socket runner limits recorded separately).
* [ ] Request helper and stdio vertical slice.
* [ ] Session and tool helpers.
* [ ] Streamable HTTP, both build branches.
* [x] Resource composition example (offline Bash/jq checks pass).
* [ ] Cross-command acceptance, docs, size and platform review.

## Protocol and transport follow-up

* Reviewed existing code rather than replacing the initial implementation.
* Corrected stdio initialization's reversed pipe descriptors, response queues
  closed before delivery, EOF handling of locally answered requests, and mixed
  allocators in persistent IO buffers.
* Buffered upstream initialization frames are processed even during idle polls;
  broken upstream input fails pending callers rather than spinning.
* Fixed request-child group escalation after the leader exits.
* Added strict pagination-cursor and HTTP session-header validation.
* HTTP cancellation is a protocol POST, not merely worker termination.
* Added bounded best-effort session DELETE on shutdown in both HTTP branches.
  Cleanup output is discarded, and another shutdown signal can abort it.
* Curl ignores user curl configuration; neither backend follows redirects.
* Available verification on aarch64 macOS / Zig 0.17.1:
  * `zig build` passed.
  * `zig build test`: 644 passed, 11 skipped (655 total).
  * `zig build test -Dno-curl-dep=true`: 641 passed, 14 skipped (655 total).
  * Small, split-all, and no-curl split-all builds passed.
  * Seven offline protocol CLI tests passed through monolithic, split launcher,
    direct split MCP command, and the no-curl split launcher.
  * Resource composition shell checks passed against monolithic and both split
    branches with jq; ordinary Zig tests do not require jq.
  * Socketpair/pipe regression tests exercise response retention and upstream
    initialization IO without named sockets.
  * HTTP integration explicitly skipped because the runner denies socket binds.
  * Python compilation, shell syntax, and unstaged `git diff --check` passed.
* [SIZE_REPORT.md](SIZE_REPORT.md) records measured artifact sizes and import review.
* Do not mark the whole MCP scope finished:
  * Named-socket multi-client routing/cancellation and real HTTP integration,
    including session DELETE, need unrestricted Linux and macOS execution.
  * Optional idle GET/resumption is not implemented; supported server requests
    are handled on POST response streams. Reconcile that plan item explicitly
    before declaring transport acceptance complete.
  * Session initialization failure, unsupported server requests, late replies,
    large duplex traffic and faithful-schema edge cases need broader fixture
    acceptance, beyond the current unit/CLI coverage.
* Existing staging is preserved; follow-up edits are unstaged. The user-owned
  ledger remains untouched, including its pre-existing staged whitespace.

### Offline session/failure/large-IO acceptance

* Extracted the existing initialization exchange into one shared handshake boundary
  without changing its protocol behavior; pipe tests exercise that production path.
* Added initialization rejection, roots/URI, ping, unsupported sampling and
  coalesced-frame retention checks; these do not replace live broker acceptance.
* Expanded the process-only HTTP driver fixture for auth/session-expiry errors
  and single-attempt behavior; real HTTP status handling still needs integration.
* Expanded offline CLI acceptance to 9 cases, adding faithful-schema fallback and
  large request/response traffic with concurrent, separately drained stderr.
* Verification: default 646 passed / 11 skipped; no-curl 643 passed / 14 skipped
  (657 total). Ordinary and small split-all builds pass; 9 CLI tests pass through
  rebuilt monolithic, split launcher and direct split MCP invocations.
* No bind restrictions bypassed. Named-socket routing/cancellation/late responses,
  real HTTP and Linux runtime checks, and optional GET scope remain open.
* Existing staging is preserved; this acceptance follow-up is unstaged.

### Live fixture and runner preparation

* Added named-socket stdio session acceptance and strengthened HTTP acceptance;
  [the transport plan](PLAN_MCP_TRANSPORTS.md#live-acceptance-fixture-package)
  records exact coverage, available checks and unverified live assertions.
* Added a strict four-build runtime matrix: `sh tests/mcp_acceptance.sh`.
  It requires unrestricted binds, the existing Zig toolchain, Python and curl;
  it does not install dependencies or treat denied binds as successful acceptance.
* Offline checks pass: 6 HTTP fixture tests, stdio fixture self-check, 9 protocol
  CLI cases via existing split launcher/direct binary; both Zig suites succeed
  from cache. Service CLI checks: 19 passed / 9 skipped.
* Real stdio/HTTP scripts still skip here on EPERM; strict matrix preflight fails
  as intended. No unrestricted macOS/Linux runtime result is claimed.
* Reconciled optional client GET/resumption as an explicitly unsupported profile
  extension, with the protocol's MAY/conditional wording and compatibility limits
  recorded in docs. POST streams carry supported server requests.
* Transport-spec review identifies the session-bearing HTTP 404 initialization
  requirement. The subsequent recovery package implements it without call replay;
  fixture-only checks are not evidence of full HTTP lifecycle conformity.
* Existing staged work is preserved. This package is unstaged; no commit made.


### HTTP expiry recovery

* Implemented single-owner fresh initialization after session-bearing HTTP 404,
  with old workers stopped, visible failures, initialized ordering, and no replay.
* Recovery failure or a changed initialization profile leaves matching errors for
  later callers until explicit restart, rather than exiting and discarding replies.
* Process-only tests and session-retiring HTTP fixtures are recorded in
  [the transport plan](PLAN_MCP_TRANSPORTS.md#http-404-recovery-without-replay).
* Existing index and user ledger are preserved; this follow-up is unstaged.
