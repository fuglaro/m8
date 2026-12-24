# MCP

`m8 mcp` makes one-shot MCP requests or runs a persistent adapter. `m8 service`
can keep an adapter running behind a local socket; it relays bytes without
interpreting MCP. You can also use a one-shot client with another connection
command.

## Connect to a server

Add a named adapter as [`core/services/NAME.json`](configs.md#service-configuration).
For example, `core/services/repo.json` runs a stdio server:

```json
{
  "command": ["m8", "mcp", "stdio", "--", "my-mcp-server", "--root", "."]
}
```

For an HTTP adapter, use `core/services/remote.json` and set the connection and
optional auth via environment:

```json
{
  "command": ["m8", "mcp", "stream"],
  "environment": {
    "M8_MCP_url": "[\"printenv\",\"MCP_ENDPOINT\"]",
    "M8_MCP_token": "[\"my-secret-command\",\"token\"]"
  }
}
```

`stdio` launches a server that speaks newline-delimited JSON. `stream` connects
to a Streamable HTTP endpoint. For `stream` only, each `M8_MCP_*` setting is a
string containing a JSON argv array. The adapter runs those commands once per
launch, without a shell, and reads their stdout. `M8_MCP_url` is required;
`M8_MCP_token` is optional. To override the 30-second timeout, set
`M8_MCP_timeout` to a command that prints the desired number of seconds (for
example, `"[\"printf\",\"60\"]"`). Keep credentials out of command arguments.

With an absolute `M8_MOB_DIR` set, list the server's tools:

```sh
m8 mcp tool-list -- m8 service connect repo 0
```

`m8 service connect` starts the named instance on demand and reuses it on later
calls. Use `remote` instead of `repo` to connect to the HTTP adapter. See
[local services](services.md) for socket access, lifetime, and shutdown.

## Make requests and call tools

The one-shot client runs the connection command after `--` directly, without a
shell. It sends one JSON-RPC request and waits for the matching response.

```sh
m8 mcp request resources/read --params '{"uri":"repo://README.md"}' -- \
  m8 service connect repo 0
m8 mcp tool-details --m8 -- m8 service connect repo 0
m8 mcp tool-call search --arguments '{"query":"socket"}' -- \
  m8 service connect repo 0
```

- `request` prints result JSON. Use `--params JSON` or repeat
  `--param KEY.SUBKEY JSON`. Tool calls use `--arguments JSON` and
  `--argument KEY.SUBKEY JSON`. Options apply in order; `-` reads one JSON line
  from stdin. String values must be quoted as JSON strings.
- `tool-list` follows pagination. `tool-details` returns the advertised schemas;
  `--m8` generates toolbox definitions, using an `arguments` object when a
  schema cannot be flattened. For `m8st8`, replace `m8` in both executable
  positions in the generated wrapper.
- `tool-call` converts tool content to m8 records. An `isError: true` result
  fails the call but preserves its content. Media is stored in private temporary
  files, not automatically archived. Compose tool calls with `m8 call --no-wrap`.

See [the resource reader example](examples/mcp-resource.md) to wrap a resource
request as a toolbox command. Run `m8 mcp --help` for the command reference.

## Adapter behavior and limits

Both adapters support MCP `2025-03-26` and accept one request per local
connection. They answer supported server requests such as ping and roots/list
and ignore notifications, including progress. Roots come from absolute
`M8_MOB_DIR` and `TMPDIR` values; they do not confine the server or its tools.
A full client disconnect attempts upstream cancellation; closing only the write
side still lets the client receive its reply.

Streamable HTTP supports JSON and SSE responses on POST. It does not open a
standalone GET event stream, resume a disconnected stream, follow redirects, or
perform OAuth login. Shutdown attempts to close the remote session with DELETE.
The default backend is curl; see [HTTP transport builds](building.md#http-transport) for the build option
that selects Zig's HTTP client instead.

Failed calls are never automatically replayed. An HTTP 404 on a request with a
session ID fails outstanding calls and triggers a fresh session for later calls.
If recovery fails or changes the negotiated protocol or capabilities, restart
the service. Authentication failures and dropped streams do not trigger session
recovery.

Each adapter admits up to 64 local connections and applies 64 MiB limits to
request and response data. Oversized client input disconnects that client; if
the adapter exceeds its shared buffering budget, it stops rather than dropping
or replaying uncertain requests. These limits are not process memory ceilings
and do not cover one-shot result collection or `M8_MCP_*` commands. Set an
external timeout on a configuration command if it may block.
