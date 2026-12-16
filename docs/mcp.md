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
to its configured upstream process. The default HTTP adapter owns each local
Unix connection and its curl exchange directly in one single-threaded poll loop.
It does not invoke `mcp stdio`, create a transport subprocess, or start an m8
worker for each POST. Curl remains the default HTTP implementation; its process
is the HTTP exchange, not an application worker. Request IDs are retained, so
identical IDs on different local connections do not share routing state.

JSON responses and incremental SSE events are supported. A matching SSE result
completes a request without waiting for stream EOF. Server requests such as ping
and roots/list receive separate POST replies while the original stream remains
open. Notifications can be delivered to the owning local connection. The owner
feeds curl configuration and request bodies through private pipes in bounded
writes, interleaved with socket and response I/O; credentials are not put in
process arguments or temporary files. Session and protocol headers are retained.

`-Dno-curl-dep=true` selects a native exchange in that **same owner**, using
`std.http.Client` and its TLS implementation. A narrow `std.Io` adapter yields
socket waits to the existing poll loop, then resumes the exchange's private
call stack. There are no native HTTP worker processes, OS threads, external
runtime dependencies or second event loop. JSON/SSE response policy is shared
between the two backends. The old broker/worker driver and private HTTP modes
have been removed.

Native DNS addresses and system trust roots are loaded at service startup.
Addresses remain fixed until restart; startup DNS/filesystem work is synchronous
and is not covered by the serving-loop timeout. Live DNS refresh and a bounded
startup-resolution policy remain unresolved, not silently supplied by a worker.
The current native continuation bootstrap supports x86_64/aarch64 on Linux and
macOS. Curl retains its own DNS/TLS behaviour and remains the default.

Optional idle GET and resumable `Last-Event-ID` are not
implemented. The supported client profile uses POST response streams for server
requests; servers that require a standalone idle event stream are not supported.
This is deliberate: the pinned protocol makes client GET optional, and this
client neither subscribes to idle notifications nor resumes disconnected streams.
Shutdown attempts a session DELETE, bounded by the configured
timeout and the service's process-shutdown grace period; servers may reject it
with HTTP 405. The curl backend disables user curl configuration and neither
backend follows redirects, so credentials stay with the configured endpoint.

The stdio broker rewrites IDs for its shared upstream stream. HTTP
instead routes replies through the connection's own exchange, with no shared
stdio stream or ID rewrite. Both keep one upstream initialization result and
fixed roots from absolute `M8_MOB_DIR` and `TMPDIR`. Supported server requests
are answered locally; unknown methods receive -32601. Full client disconnect
cancels the exchange and attempts an upstream cancellation notification;
write-half-close alone does not. A native disconnect watcher distinguishes the
two without periodically probing idle sockets.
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
bounded at 64 MiB; response headers are bounded at 64 KiB. Aggregate arena
capacity plus native stack mappings is checked against 256 MiB at each loop turn. These are finite,
turn-boundary budgets, not an RSS ceiling; JSON encoding/parsing can temporarily
overshoot. A shared budget failure closes the owner and its exchanges rather
than replaying uncertain work.

The owner polls client/upstream sockets, curl pipes, disconnect events and signal
wakes together.
Waits use the earliest absolute exchange/client deadline, with no recurring idle
probe. Curl children are forcibly stopped and reaped on completion, timeout,
disconnect and shutdown. A SIGCHLD wake is not an interruption. Native exchanges
unwind normally on cancellation, closing their sockets before releasing their
1 MiB stacks, which have inaccessible guard pages at both ends. Standard HTTP/TLS
connection allocations and the startup certificate bundle add memory outside the
arena/stack budget; these budgets are not an RSS ceiling.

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


## Acceptance checks

On unrestricted Linux and macOS with Zig, Python 3, curl and OpenSSL installed:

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

The native-adapter regression uses the actual production exchange (not a second
implementation) to check overlapping same-ID POSTs, large UTF-8 bodies, TLS
hostname validation, cancellation and OS thread count:

```sh
zig build mcp-http-native-probe -Dsmall=true
python3 tests/mcp_http_native.py "$PWD/zig-out/bin/mcp-http-native-probe"
```

It requires OpenSSL to generate a local certificate. The acceptance matrix also
runs this check. Tests are supplied for the user to execute.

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
