# MCP

MCP support is composition, not a service plugin: `m8 service` owns a local
socket and relays bytes; `m8 mcp` is the optional protocol-aware client or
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

For Streamable HTTP:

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
matching JSON-RPC results incrementally from JSON or SSE without waiting for
response EOF, and forwards server-initiated requests received mid-response to
the corresponding local client. Session and protocol-version headers are
retained. HTTP uses a concurrent process-per-POST driver and a timeout in both
transport branches. Optional idle GET and resumable `Last-Event-ID` are not
implemented.

Both transports use a shared stdio broker: connections have unique IDs and
are multiplexed to the matching clients; concurrent writes use nonblocking
queues. Roots are fixed at startup from absolute `M8_MOB_DIR` and `TMPDIR`.
Ping and other supported server requests are handled; unsupported server
requests receive an unsupported-method response. Cancellation is sent upstream
only when disconnect is proven by zero-byte send or `EPIPE` (full close, not a
write-half-close); normal EOF is a write-half-close. The zero-byte-send check
has been verified with unnamed socketpairs on macOS; named-socket tests are
skipped where permissions prevent them. Dropped requests are never automatically
replayed. HTTP session expiry is currently an error; there is no automatic
reinitialization, so the service may need an explicit restart.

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
