# MCP work plan — protocol and tools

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
