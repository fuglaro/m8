# MCP

MCP support is composition, not a service plugin: `m8 service` owns a local
socket and relays bytes (see [local services](services.md)); `m8 mcp` is the optional protocol-aware client or
adapter. [Service configuration](configs.md#mcp-service) selects command argv
like any other service.

## One-shot client commands

A one-shot command launches its connection command directly (no shell), sends
one JSON-RPC request on stdin, validates the matching response, and exits:

```sh
m8 mcp request tools/list -- m8 service connect repo 0
m8 mcp request resources/read --params '{"uri":"repo://README.md"}' -- \
  m8 service connect repo 0
m8 mcp tool-list -- m8 service connect repo 0
m8 mcp tool-details --m8 -- m8 service connect repo 0
m8 mcp tool-call search --arguments '{"query":"socket"}' -- \
  m8 service connect repo 0
```

`request METHOD` accepts `--params JSON` and repeated `--param KEY.SUBKEY
JSON`; tool calls accept `--arguments JSON` and `--argument KEY.SUBKEY JSON`.
Options apply in order, and `-` reads one JSON line from stdin. JSON values
are literal JSON, so strings need quotes. `request` prints result JSON.
`tool-list` follows pagination; `tool-details` returns advertised schemas;
`tool-details --m8` emits ordinary m8 toolbox definitions. Generated wrappers
use `m8`; when using the `m8st8` spelling, change the executable spelling in
both generated command positions. `tool-call` projects returned content to
m8 records; `isError: true` fails the call but preserves its content. Compose
with `m8 call --no-wrap`.

## Persistent service adapters

Use `stdio` to keep one MCP stdio server behind a service socket:

```sh
m8 service connect repo 0 -- m8 mcp stdio -- my-mcp-server --root .
```

For Streamable HTTP (curl by default; the standard-library HTTP client with
`-Dno-curl-dep=true`):

```sh
m8 service connect remote 0 -- m8 mcp stream
```

Configure adapters in `core/services.json`; service environment values are
strings. For HTTP, each value below is a string containing JSON encoding of an
argv vector. The command runs directly (no shell) at service launch and its
stdout supplies the value:

```json
{
  "repo": {
    "command": ["m8", "mcp", "stdio", "--", "my-mcp-server", "--root", "."]
  },
  "remote": {
    "command": ["m8", "mcp", "stream"],
    "environment": {
      "M8_MCP_url": "[\"printenv\",\"MCP_ENDPOINT\"]",
      "M8_MCP_token": "[\"my-secret-command\",\"token\"]",
      "M8_MCP_timeout": "[\"printf\",\"30\\n\"]"
    }
  }
}
```

`M8_MCP_url` is required; token is optional; timeout is seconds (default 30).
Commands are evaluated once per launch; avoid putting credentials in argv.
There are no `M8_MCP_config`, `--url`, `--token`, `--timeout`, or `--config`
settings.

Both adapters support MCP `2025-03-26`. Stdio speaks newline-delimited JSON
to its configured upstream process. HTTP has one protocol/session state owner;
independent local-socket and HTTP-exchange tasks send typed completions to it.
The owner does not invoke `mcp stdio` or create an m8 application worker per
POST. Curl remains the default HTTP backend and its process is the exchange;
request configuration and bodies travel through private pipes, never credential-
bearing process arguments or temporary files.

JSON responses and incremental SSE events are supported. A matching SSE result
completes a request without waiting for stream EOF. Server requests such as ping
and roots/list receive separate POST replies while the original stream remains
open. Incoming notifications, including progress, are ignored. The local
connection receives only its matching reply. Session and protocol headers are
retained.

`-Dno-curl-dep=true` selects the standard-library `std.http.Client` exchange in
the same owner, with standard TLS. Both backends share JSON/SSE response policy;
there is no fiber adapter, second event loop, or separate HTTP owner.

Optional idle GET and resumable `Last-Event-ID` are not
implemented. The supported client profile uses POST response streams for server
requests; servers that require a standalone idle event stream are not supported.
This is deliberate: the pinned protocol makes client GET optional, and this
client neither subscribes to idle notifications nor resumes disconnected streams.
Shutdown attempts a session DELETE, bounded by the configured
timeout and the service's process-shutdown grace period; servers may reject it
with HTTP 405. The curl backend disables user curl configuration and neither
backend follows redirects, so credentials stay with the configured endpoint.

Both owners retain the original IDs for local replies; the stdio broker and HTTP
owner each use private upstream IDs to isolate concurrent calls. HTTP replies
are associated with their exchange, while all session/profile transitions stay
with the single owner. Both keep one upstream initialization result and fixed
roots from absolute `M8_MOB_DIR` and `TMPDIR`. Supported server requests are
answered locally; unknown methods receive -32601. Full client disconnect
cancels the exchange and attempts an upstream cancellation notification;
write-half-close alone does not. Disconnect observation is per pending client;
there is no service-wide idle probe.
Dropped requests are never automatically replayed. A session-bearing HTTP 404 fails the affected call and stops/fails
other outstanding calls as uncertain. The adapter initializes a fresh session
without the expired headers, then sends `notifications/initialized` before
handling later calls. No failed call is resent. The fresh session must retain
the original protocol and capabilities because local initialization replies are
a session-owned snapshot. If recovery fails or changes that profile, later calls
receive a visible recovery error until the service is explicitly restarted.
Authentication failures and dropped streams do not trigger this recovery.

### Admission, buffering and interruption

The persistent stdio broker admits at most 64 local connections. A connection
carries one request; later requests, including local ping/initialize requests,
are rejected without abandoning the original pending request. It permits up to
64 MiB per encoded frame, cumulative client input, or ordinary output/upstream
queue. Upstream control messages have a separate 64 KiB reserve. Aggregate live
queue data and client arena capacity are each checked against 256 MiB on each
scheduler turn. These are turn-boundary budgets, **not** an RSS ceiling: parsing
a frame can temporarily overshoot, and other buffers/worker address spaces add
overhead. A client input limit/read failure disconnects that
client and cancels its pending request; a shared frame/queue-budget failure
fails the adapter rather than dropping or replaying uncertain work. Excess
connections are closed before admission.

The direct HTTP owner admits at most 64 local clients and 80 HTTP exchanges
(the extra slots accommodate lifecycle and server-response POSTs). Each socket
carries one request, accepting CRLF or a final unterminated record at read EOF.
Input, encoded curl configuration, response streams and per-client output are
bounded at 64 MiB; response headers are bounded at 64 KiB. One allocator enforces
a 256 MiB aggregate cap before allocating memory for client, session, and exchange
arenas, including results and messages waiting in queues. A shared budget failure
closes the owner and its exchanges rather than replaying uncertain work.

The owner consumes typed accept, read, write, exchange, disconnect, deadline and
signal completions from a bounded event queue. Client socket I/O and HTTP
exchanges can progress independently; the owner alone mutates session state.
Waits use absolute exchange/client deadlines with no recurring service-wide idle
probe. Curl children are stopped and reaped on completion, timeout, disconnect
and shutdown. A SIGCHLD wake is not an interruption. Runtime task stacks and curl child processes are outside the allocator budget,
so this is not an RSS ceiling.

Signal and child-exit notifications share a nonblocking, close-on-exec wake
pipe; handlers do not reap children. Pipe exchange/relay waits and persistent
scheduler waits have no recurring signal-check timer. Process-group shutdown
grace and startup/connect deadlines remain real timed policies. Shutdown DELETE
remains bounded by the configured timeout.

These persistent budgets do not make the one-shot tool pagination/result
collection or trusted configuration-value commands globally bounded. Config
commands run before the HTTP driver's signal scope; configure those commands
with appropriate external limits if they may block.

Service sockets grant connection authority, not confinement: fixed roots
specify scope but do not confine the server or its tools. OAuth login and
native resource helpers are not included. `tool-details --m8` generates simple
flat-schema wrappers by expanding arguments into a whole-call JSON object.
Schemas it cannot flatten fall back to an `arguments` object and preserve the
full schema description. Media content is written to exclusive random
0600-mode temporary files; artifacts are not automatically archived or fetched.

For resource composition from ordinary requests and a shell wrapper, see
[Composing an MCP resource reader](examples/mcp-resource.md).

For syntax and options, run `m8 mcp --help` and `m8 service --help`; help is the
command reference.


## Acceptance status

Run `zig build test` for current verification; see [Building: Tests](building.md#tests).
The acceptance matrix and its filtered targets have been retired.

**Historical matrix result: PASS**, superseding earlier smoke-only, pending-race, and
partial-matrix checkpoints below and elsewhere in historical development notes.
On each of macOS and Linux, all eight combinations of monolithic/split,
curl/stdlib, and Debug/ReleaseFast completed five independent invocations per
root, each under an independent 15-second process deadline: 400 invocations per
platform, 800 total.

The eight filtered roots are `service-inline` (5 cases), `service-cli` (12),
`service-cli-lifecycle` (6), `mcp-inline` (64), `stdio-cli` (5), `protocol-cli`
(9), the HTTP owner (15), and `resource` (3). Each also ran the I/O root (38
cases) and live root (161 cases with curl, 48 with stdlib), five times per
configuration. The stdlib live root reports 43 passes and 5 expected curl-only
skips. On macOS, Debug/curl reports 158 passes and 3 established allocator
skips; Fast/curl reports 161 passes. These filtered roots are the runtime
acceptance scope. Full non-MCP roots were compile-only; this is not broad
repository runtime acceptance. The 15-case public HTTP owner is included in
this matrix, not an additional tally.

The branch-owned `tests/mcp_protocol.py` has been deleted after approved review
and exit-leader verification on macOS and Linux (five runs each). Protocol CLI
coverage is now the Zig `protocol-cli` root; no branch Python/native probes or
pump acceptance remains. The former `mcp-http-native-probe` and `socket-io-probe`
products and drivers are retired. Live tests require local socket binds; denied
binds are failures, not successful skips. The live TLS root uses installed
OpenSSL as a test peer. The three established macOS Debug allocator guards are
unchanged. The new parser-deadline regression adds one expected curl-only skip
in stdlib builds:
those runs now report five skips total (the prior four plus this one), not a
runtime failure or extra acceptance execution.

Historical failures remain evidence and are not counted as passes: the earlier
unauthorized case in an unfiltered run timed out at 60 seconds; an earlier
macOS root-five attempt timed out; this chat's first marker attempt failed on a
newline mismatch; and an earlier Linux run used a stale fixture path. A
**test-only** explicit 500 ms request-deadline workaround was briefly used to
avoid an equal one-second curl cancellation/parser race, then reverted after
review; it is not part of final acceptance. The configured one-second timeout
is unchanged. The final production fix in `http_exchange.run` checks the
absolute deadline on the output branch before propagating a parser error. A
deterministic regression uses valid HTTP with malformed JSON and a controlled
test clock; without the product fix, the negative control returned
`InvalidJson` instead of expected `Timeout`. The original curl cancellation test
remains unchanged. Both focused cases passed five times each in Debug and
ReleaseFast on both platforms (40 executions total). The stdio marker reader was
also corrected to wait for the complete newline-terminated `sent` line. The
macOS combined service root exceeded its 15-second boundary; it was split into
12-case CLI and 6-case lifecycle roots without dropping assertions or widening
deadlines.

Final macOS and Linux partitioned results supersede incomplete attempts.
All-eight product and compile roots were rebuilt after the production fix; the
Linux staged artifacts/hashes were verified. `zig build test-compile` remains
compile-only and makes no runtime claim. Evidence: macOS
`$TMPDIR/mcp-final-macos-acceptance-deadlinefixed.{log,status}` (status 0);
Linux `$TMPDIR/LINUX_FULL8_ACCEPTANCE_STATUS.md` and
`$TMPDIR/mcp-linux-full8/runtime-production-deadline-summary.log` (400/400
exits 0). Earlier 360-run, incorrect-filter, and interim test-only-workaround
Linux summaries are superseded and are not combined with the final result.
