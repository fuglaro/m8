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
to its upstream process. The HTTP adapter uses Streamable HTTP POST, parses
JSON responses and incremental SSE events. An SSE result completes the request
without waiting for stream EOF; server-initiated requests received mid-response
are answered by the shared broker, not forwarded to local callers. Session and protocol-version headers are
retained. HTTP uses a concurrent process-per-POST driver and a timeout in both
transport branches. Optional idle GET and resumable `Last-Event-ID` are not
implemented. The supported client profile uses POST response streams for server
requests; servers that require a standalone idle event stream are not supported.
This is deliberate: the pinned protocol makes client GET optional, and this
client neither subscribes to idle notifications nor resumes disconnected streams.
Shutdown attempts a session DELETE, bounded by the configured
timeout and the service's process-shutdown grace period; servers may reject it
with HTTP 405. The curl backend disables user curl configuration and neither
backend follows redirects, so credentials stay with the configured endpoint.

Both transports use a shared stdio broker: connections have unique IDs and
are multiplexed to the matching clients; concurrent writes use nonblocking
queues. Roots are fixed at startup from absolute `M8_MOB_DIR` and `TMPDIR`.
Ping and other supported server requests are handled; unsupported server
requests receive an unsupported-method response. Cancellation is sent upstream
only when disconnect is proven by zero-byte send or `EPIPE` (full close, not a
write-half-close); normal EOF is a write-half-close. The zero-byte-send check
has been verified with unnamed socketpairs on macOS; named-socket tests are
skipped where permissions prevent them. Dropped requests are never automatically
replayed. A session-bearing HTTP 404 fails the affected call and stops/fails
other outstanding calls as uncertain. The adapter initializes a fresh session
without the expired headers, then sends `notifications/initialized` before
handling later calls. No failed call is resent. The fresh session must retain
the original protocol and capabilities because local initialization replies are
a broker-owned snapshot. If recovery fails or changes that profile, later calls
receive a visible recovery error until the service is explicitly restarted.
Authentication failures and dropped streams do not trigger this recovery.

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


## Acceptance checks

On unrestricted Linux and macOS with Zig, Python 3 and curl installed:

```sh
sh tests/mcp_acceptance.sh 2>&1
```

* The runner builds monolithic and split layouts with both HTTP backends.
* It runs service lifecycle, shared-session routing/cancellation, protocol/tool,
  and real loopback HTTP checks for each layout.
* Socket bind restrictions fail its preflight rather than producing an
  apparently successful acceptance result.
* The resource composition check runs when jq is installed; its omission is
  reported and does not add a build dependency.
* Run the matrix on both operating systems; a cross-build is not a runtime check.

Useful checks on a runner that denies socket binds:

```sh
python3 tests/fixtures/mcp_session.py --self-check
python3 tests/mcp_http_fixture_test.py -v
python3 tests/mcp_protocol.py "$PWD/zig-out/bin/m8" -v
```

* Fixture self-checks validate deterministic test-peer behavior, not networking
  or the actual HTTP backends.
* Individual live scripts report skips when binds are denied; those skips are
  not live acceptance passes.
