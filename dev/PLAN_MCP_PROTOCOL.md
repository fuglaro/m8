# MCP work plan — protocol and tools

> **Final status:** This plan's historical Python commands and open-gap notes
> below are retired, not instructions to rerun. `tests/mcp_protocol.py` has
> been deleted after approved macOS/Linux review and exit-leader verification
> (five independent runs per platform). Its protocol CLI coverage is now the
> Zig `protocol-cli` root (9 cases), included in the final five-run, 15-second
> bounded macOS/Linux matrix across mono/split × curl/stdlib × Debug/ReleaseFast.
> The complete partitioned acceptance result is 400 invocations per platform;
> live roots have 161 curl cases and 48 stdlib cases (43 pass / 5 curl-only
> skips). The production exchange checks its absolute deadline before parser
> error propagation; configured timeout is unchanged. The interim test-only
> 500 ms workaround was reverted after review. See
> [docs/mcp.md acceptance status](../docs/mcp.md#acceptance-status). Full
> non-MCP roots remain compile-only. This checkpoint does not assert that every
> merge criterion has been audited or met.

## Historical plan and verification record (superseded)

The material below records the original implementation plan and prior evidence.
Commands mentioning the deleted Python harness are historical only.

Parent: [Execution plan](PLAN_MCP.ms). Design: [MCP](IDEAS_MCP.md).

## Boundary

Implement ordinary CLI clients and a narrow MCP session, not a harness tool API.
Suggested private modules under `src/command/mcp/`: request/parameters, session,
and tools/result projection. Split only at useful boundaries.

## Request helper

* Run supplied CMD with one JSON-RPC request on stdin; close input and read response.
* Allocate a request ID and validate the matching response envelope.
* Support `--params` and repeated dotted `--param` in argv order.
  * Parse strict JSON; string values need JSON quoting.
  * Read `-` values as one JSON line each in option order.
  * Choose and test deterministic dictionary update and conflicting-path semantics.
  * Reject malformed JSON, invalid paths and non-object top-level params clearly.
* Keep subprocess stdout and stderr separate and drain without deadlock.
* Return result JSON on success; errors to stderr and nonzero status on failure.
* Missing response, mismatched ID, malformed framing and failed CMD must not
  become successful empty results.
* Do not interpret `isError` here; JSON-RPC success and tool success differ.

## Session and routing

Coordinate this module's ownership with the transport worker before editing.

* Initialize once before accepting ordinary upstream work.
* Negotiate a supported protocol version and validate initialization success.
* Send `notifications/initialized` after the successful response.
* Advertise only capabilities actually implemented.
* Capture roots from `M8_MOB_DIR` and `TMPDIR` at service launch.
  * Implement `roots/list` with correctly encoded absolute file URIs.
  * Keep roots fixed; do not advertise root-change notifications.
  * Roots are not enforcement or permission grants.
* Assign each local caller a distinct upstream request ID.
  * Preserve original ID type/value when returning the response.
  * Handle duplicate original IDs across callers and out-of-order responses.
* Return one response per local connection, then close it.
* Answer `ping`; answer unsupported requests with JSON-RPC errors.
* Ignore unneeded notifications without replying or distributing them.
* On proven caller disconnection/interruption, cancel its outstanding wrapped ID.
  * Write-half EOF is normal request completion, never proof of cancellation.
  * Cancellation does not prove execution stopped; discard late replies safely.
* Clear completed routing state and close affected callers on upstream failure.
  * Choose a visible protocol/exit failure mechanism at the session boundary.
  * Never manufacture success or silently replay work.

## Tool helpers

* `tool-list` follows `tools/list` pagination and returns names.
* `tool-details` selects one or all tools and returns their advertised details.
  * Missing requested names fail clearly.
* `tool-details --m8` generates definitions with an executable composition example.
  * Preserve descriptions, required/optional distinctions, and faithful schema data.
  * Expand only representable parameters; fall back to an arguments object where
    expansion would lose schema constraints.
  * Escape tool names/descriptions and JSON without creating command syntax.
  * Do not expose generated definitions automatically to the running agent.
* `tool-call` supports positional tool name and ordered `--arguments`/`--argument`.
  * Reuse parameter-update behaviour; strings are JSON values, not shell fragments.
* Helpers invoke the supplied connection CMD directly; no redundant `service send`.

## m8 result projection

* Inspect current record writers and `call --no-wrap` behaviour before implementing.
* Preserve returned content for both successful and `isError: true` results.
* Emit receipts for text blocks and a JSON scroll for structured content.
  * Retain structured content even when it duplicates text JSON.
* Emit available metadata and URI/temp-file references for other content.
  * Decode embedded media correctly; use safe unique temporary filenames.
  * Do not silently fetch external URIs or invoke a vision tool.
  * Do not require durable archival or ledger attachment of external artifacts.
* Distinguish protocol/transport failure from a server-reported tool error.
* Return nonzero for `isError: true`; never emit a contradictory green verdict.
* Exercise under `m8 call --no-wrap` and a real tool invocation so verdict ownership
  and stderr handling match the existing tool contract.

## Acceptance

### Verification in this review

* `zig build` passed after the protocol/process edits.
* `python3 tests/mcp_protocol.py "$PWD/zig-out/bin/m8-mcp" -v` passed all 7
  offline CLI tests against the existing split binary. The same 7 tests passed
  against `zig-out/bin/m8`.
* The CLI matrix checks ordered stdin JSON updates, malformed parameters,
  subprocess failure status/stderr, mismatched IDs, missing/malformed/trailing
  responses, JSON-RPC errors versus raw `isError` results, malformed and unknown
  tool content, successful tool verdicts, mixed text/image/resource/structured
  tool errors, generated-definition execution through `m8 call --no-wrap`, and
  descendant termination after the process-group leader exits.
* Media tests checked decoded PNG bytes and used temporary directories. The
  generated-definition test executes the emitted connection command unchanged.
* `python3 -m py_compile tests/mcp_protocol.py` passed.
* `zig fmt`, Python bytecode compilation, and `git diff --check` passed for the
  owned source, test, and plan files.
* The focused project test command exited zero but emitted no summary. Standalone
  testing of `tools.zig` cannot resolve imports outside its module root.

### Remaining verification / acceptance gaps

* Coordinator verification: the full suite passes in both HTTP builds (644/655
  and 641/655 passed; 11 and 14 environment skips respectively).
* Additional response stress/EOF cases, broader faithful-schema fixtures, and
  the full session/broker acceptance matrix remain to be checked.
* Session, broker routing/cancellation and initialization acceptance are outside
  this edit scope. Coordinate those checks with the stdio/broker owner; see the
  session/broker gaps reported separately.

* Ordered params, stdin values, strings/objects/null, conflicts and malformed input.
* Correct ID/method/envelope; raw result versus error; EOF and subprocess errors.
* Initialization failure and exactly one initialization across multiple callers.
* Numeric/string IDs, duplicate caller IDs, reversed replies and late replies.
* Roots, ping, unsupported requests, ignored notifications and cancellation IDs.
* Tool pagination, selection, missing tool and faithful schema fallback.
* Generated definitions parse and can call the fixture without manual repair.
* Mixed text/structured/media/reference results, tool errors with preserved content,
  malformed result content and unknown content types without false success.
* No implicit media viewing, installation, prompts, sampling or elicitation support.

### Coordinator session review

* Corrected reversed initialization pipe descriptors and added a pipe-based
  ping/initialize regression test.
* Routed responses remain queued until drained; write-half EOF does not discard
  a queued local response. An unnamed-socket regression covers both orderings.
* Persistent buffers use consistent allocators; per-message session replies do
  not accumulate serialized JSON in the service-lifetime arena.
* The named-socket concurrent-caller test is present but skips on this runner.
  Duplicate IDs, reversed/late replies and actual cancellation delivery are not
  runtime-verified here. Do not treat socketpair tests as full broker acceptance.

### Offline acceptance follow-up

* The shared initialization handshake has direct pipe-based success/failure checks.
  * Success checks advertised capabilities, ignored notifications, numeric/string
    server IDs, ping, roots URI encoding and unsupported sampling requests.
  * Frames following the initialization response remain available for routing.
  * EOF, invalid JSON, initialization errors, mismatched IDs, missing version and
    unsupported version fail without sending `notifications/initialized`.
* `tests/mcp_protocol.py` has 9 offline CLI cases.
  * Flat scalar/enum/constraint/array schemas expand; nested schemas fall back to
    an arguments object while retaining their original constraints.
  * The generated flat-schema command executes through `call --no-wrap`.
  * Large IO sends 1.3 MB of params and validates the echoed params plus a
    1.05 MB response field while draining 1.97 MB of separate stderr.
* Current full suites: 646 passed / 11 skipped and 643 passed / 14 skipped
  (657 total), for default and no-curl respectively.
* All 9 CLI cases pass through the rebuilt monolithic binary, rebuilt split
  launcher and rebuilt direct split MCP binary; Python compilation passes.
* These checks do not establish exactly-once initialization across real callers,
  post-initialization server-request handling, late-response routing or broker
  duplex backpressure. The named-socket acceptance gap remains open.

### Prepared live broker acceptance

* `tests/mcp_session.py` and its deterministic stdio peer cover shared startup,
  duplicate numeric/string IDs with reversed replies, half-close/full disconnect,
  wrapped cancellation IDs, late-response discard, server requests, visible raw
  upstream errors/helper failures and a large request/response.
* The fixture self-check passes; the live suite skips on denied Unix binds here.
  These assertions are prepared, not runtime-verified broker acceptance.
* `tests/mcp_acceptance.sh` runs the matrix on unrestricted Linux/macOS across
  monolithic/split layouts and both HTTP branches; denied binds are fatal there.
