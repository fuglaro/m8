# MCP

MCP is a set of ordinary commands composed into tools, not another tool kind
inside the harness.

* `service` owns process lifetime and local connections.
* `mcp` owns the foreign protocol and its session.
* Agent definitions choose what to expose.
* Tools project results into m8; the harness does not need to know MCP exists.
* Prefer a small, useful implementation over exhaustive protocol coverage.
  * Support current stdio and Streamable HTTP, not legacy transports.
  * Be forgiving where that does not misreport an outcome or leave work hanging.

## Initial scope

* Generic service commands and named service configuration.
* MCP stdio and Streamable HTTP services, with externally supplied Bearer tokens.
* Raw JSON-RPC requests and tool listing, inspection, and calling helpers.
* A documented resource/template example composed from Bash, `request`, and jq.
  * jq is an operator-chosen example dependency, not a dependency of m8.
* No bundled OAuth login or credential-management commands.
  * Future direction: [OAuth](IDEAS_MCP_OATH.md).
* No native resource or resource-template helpers, subscriptions, or URI expander.
  * Rationale and composition: [Resources and templates](IDEAS_MCP_RESOURCES_AND_TEMLATES.md).

## Service commands

The service layer is protocol-blind. It does not parse JSON-RPC or know roots.

* A service command receives a socket path on stdin.
  * It creates a Unix domain listening socket restricted to the current user.
  * It gives no output on stdout; diagnostics go to stderr.
* `m8 service connect NAME INSTANCE -- SERVICE_CMD …`
  * Connects to `M8_MOB_DIR/.services/NAME/INSTANCE`.
  * Starts the service if needed, passing its socket path on stdin.
  * Streams stdin and stdout through the connection until it closes.
  * Preserves write-side EOF without closing the read side.
  * Leaves the service running for other connections.
* `m8 service send [REQUEST] -- CMD …`
  * Runs CMD, writes REQUEST verbatim to its stdin, then closes that input.
  * Takes REQUEST from stdin when omitted.
  * Streams the command's stdout verbatim until EOF.
  * Knows nothing about what constitutes a protocol response.
* `m8 service stop [--mob MOB] [NAME [INSTANCE]]`
  * Sends SIGINT to the socket peer process for matching active services.
  * Supports Linux and macOS.
* `m8 service list`
  * Lists configured service names.
* `m8 service list --active`
  * Lists active service names and instances.

`m8st8/core/services.json` defines named launch commands and their environment,
following the provider configuration pattern. A configured name allows
SERVICE_CMD to be omitted from `service connect`.

Startup handles simultaneous connectors without competing service owners,
and distinguishes stale sockets from active services.

### Authority

* Connecting to an existing service does not put it inside the caller's shield.
* Access to a service socket grants access to that service's authority.
  * This is the same trust boundary as access to an existing tmux socket.
  * User-only permissions separate users, not agents running as the same user.
* A shield can restrict the connector and its access to service sockets.
* The connector does not introduce a separate permission system.

## MCP services

An MCP service is a small MCP client serving multiple local callers.
It owns one initialized upstream session, not one session per caller.

* `m8 mcp stdio -- MCP_LAUNCH_CMD …`
  * Implements the service command contract for an MCP stdio server.
  * Starts the server and performs initialization.
* `m8 mcp stream`
  * Implements the same local service contract for MCP Streamable HTTP.
  * URL, authentication, and timeout come through environment configuration.
  * Value-returning commands follow the provider configuration pattern.
  * Supports Bearer authentication.
  * Follows the provider build-option pattern for depending on curl.

### Session and roots

* The service owns initialization and advertises only implemented capabilities.
* Roots are fixed from the service's launch environment for its lifetime.
  * Use the mob directory and temporary directory (`M8_MOB_DIR` and `TMPDIR`).
  * There is no per-caller `--root` option.
  * Later connections do not change the running service's roots.
* Roots describe working scope, not confinement; shields govern authority.
* The same session rules apply to both transports.

### Local request lifecycle

* One local connection carries one JSON-RPC request.
* The broker wraps its request ID with a client identity for upstream routing.
  * It restores the original request ID in the response.
  * Parsing stays limited to what session management and routing require.
* The caller finishes writing, then waits for the response.
  * Write-side EOF means the request is complete, not cancelled.
* The broker writes the matching response and closes the local connection.
  * The upstream session stays alive.
* If a caller disconnects with work outstanding, cancel that request upstream
  where supported.
  * Cancellation uses the wrapped upstream request ID.
  * Late responses must not be delivered to another caller.
* Interruption propagates through the command pipeline to cancel pending work.
* Upstream failure must end affected local connections with a visible failure,
  not an apparent successful empty result.

### Notifications and server requests

JSON-RPC notifications have no `id` and expect no response. Requests have an
`id` and need a response even when the requested feature is unsupported.

* Send `notifications/initialized` after successful initialization.
* Send `notifications/cancelled` when cancelling an outstanding request.
* Answer incoming `ping` requests with an empty result.
  * Do not originate periodic pings without a demonstrated need.
* Answer unsupported server requests with protocol errors.
  * Sampling and elicitation must not leave the server waiting indefinitely.
* Ignore unneeded notifications, including unfamiliar ones.
  * No generic notification fan-out to local callers.
  * Do not advertise list-change support or request progress notifications.
  * Tool listings are fetched when asked, not maintained as caches.

Prompts, completion, sampling, list-change handling, progress, logging, and
elicitation are outside the initial feature set.

### Authentication

* Bearer tokens come from the configured value-returning command.
  * The command may be a script, password manager, or external OAuth helper.
  * Obtaining credentials does not trigger interactive login inside a tool call.
* Authentication failure is reported to the caller.
* Do not silently replay a potentially side-effecting call after connection loss.
* Bundled OAuth discovery, login, token storage, and refresh are outside initial
  scope; see [OAuth](IDEAS_MCP_OATH.md).

## Request command

`m8 mcp request METHOD [PARAMS …] -- CMD …` runs CMD, sends a formed JSON-RPC
request through stdin, and reads its response.

* Writes the result to stdout on JSON-RPC success.
* Writes an error to stderr and exits nonzero on transport or JSON-RPC failure.
* Accepts `--params '<json>'` for a parameters object.
* Accepts repeated `--param KEY.SUBKEY… '<json>'` for individual values.
  * Values are JSON, so string values require JSON quoting.
* Both forms accept `-` to read one JSON value from a line of stdin.
  * Reads those lines in option order.
* Applies parameter updates in option order as chained dictionary updates.

This command speaks JSON, not m8. A successful JSON-RPC result is not itself a
claim that an MCP tool succeeded; interpreting `isError` belongs to `tool-call`.

A raw exchange can also be composed without the request helper:

```sh
m8 call m8 service send "$REQUEST" -- \
  m8 service connect myApp 0 -- m8 mcp stdio -- myAppMCP

m8 call m8 service send "$REQUEST" -- \
  m8 service connect myRemote 0
```

## Tool helpers

Helpers are optional projections, not privileged harness integration.

* `m8 mcp tool-list -- CMD …`
  * Lists tool names from `tools/list`.
* `m8 mcp tool-details [TOOL] [--m8] -- CMD …`
  * Returns the tool's description and schema directly from `tools/list`.
  * Omitting TOOL returns all tool details.
  * `--m8` emits m8 tool definitions, including example command definitions.
  * Expands parameters where the schema permits a faithful representation.
* `m8 mcp tool-call TOOL [ARGUMENTS …] -- CMD …`
  * Calls `tools/call` and projects the result into m8.
  * Accepts `--arguments '<json>'` and repeated `--argument KEY.SUBKEY… '<json>'`.
  * Uses the request command's ordered JSON update and stdin-value conventions.

CMD is the connection command. These helpers form their own requests; they do
not need an intervening `service send`.

### Result projection

* Preserve the difference between:
  * Transport or JSON-RPC failure.
  * A completed exchange with a tool result containing `isError: true`.
  * A successful tool result.
* Preserve returned content even when the tool reports an error.
* `tool-call` returns nonzero for a tool error, not just a transport error.
  * Its m8 output must not claim success for `isError: true`.
* Emit a receipt for each text content block.
* Emit a scroll with a JSON code block for `structuredContent`, when present.
  * Keep it even when a text block contains equivalent JSON.
* Emit references for other content types.
  * Include available name, type, MIME type, and URI or saved temporary path.
  * Embedded media can be saved in `TMPDIR` for another tool to inspect.

The ledger holds the conversation loop, not every external artifact. Returning
a temporary media reference does not oblige m8 to archive or view that media.
The operator can compose a vision or archival tool when that is wanted.

### Example tool definition

The adapter writes m8 itself, so `m8 call --no-wrap` expands arguments without
wrapping its output in another receipt.

```m8
▐ 🧰:call-myApp-mcp-tool
│ │ Call a myApp MCP tool.
│
│ `m8` `call` `--no-wrap` `m8` `mcp` `tool-call` `{{tool|}}` `{{arguments|--arguments}}` `--` `m8` `service` `connect` `myApp` `0` `--` `m8` `mcp` `stdio` `--` `myAppMCP`
│ * `tool` **string**
│   The tool name to call.
│ * `arguments` **object**
│   Arguments matching the tool's input schema.
```

> * :toolbox::call-myApp-mcp-tool
>   > > Call a myApp MCP tool.
>   >
>   > `m8` `call` `--no-wrap` `m8` `mcp` `tool-call` `{{tool|}}` `{{arguments|--arguments}}` `--` `m8` `service` `connect` `myApp` `0` `--` `m8` `mcp` `stdio` `--` `myAppMCP`
>   > * `tool` **string**
>   >   The tool name to call.
>   > * `arguments` **object**
>   >   Arguments matching the tool's input schema.

Agents may instead expose listing, inspection, or raw requests, or hardcode
individual MCP tools with expanded parameters. No automatic discovery or
installation into the active agent is required.

## Resources and templates by composition

Resources and templates are treated as a half-legacy part of MCP: operations
that should have been exposed as tools, rather than requiring another native
interface in each client. m8 may never need dedicated support for them.

* `m8 mcp request` can call `resources/list`, `resources/templates/list`, and
  `resources/read` without native helpers.
* An operator can expose those operations as ordinary agent tools.
* Bash, jq, and URI munging belong in that tool's definition when needed.
* Initial scope includes a worked example, tested against a local fixture.
  * It demonstrates a known template, not a generic URI-template engine.
  * It adds no resource commands, discovery policy, or automatic tool installation.
* See [Resources and templates](IDEAS_MCP_RESOURCES_AND_TEMLATES.md) for the example.

## Planning and execution

* Plan the whole feature before building; implementation stages are practical
  divisions, not reductions of the intended scope.
* Put non-pivotal uncertainties in [CONFIRM_LATER.md](CONFIRM_LATER.md) and
  continue through implementation.
* Choose straightforward implementation details without requiring advance approval.
* Escalate only pivotal uncertainties without a clearly aligned default.
* Delegate bounded independent work where useful.
