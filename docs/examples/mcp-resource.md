# Compose an MCP resource reader from requests

This example deliberately uses the ordinary `m8 mcp request` client and a Bash
wrapper: resources do not need a special m8 tool kind. jq is an optional,
external dependency of this example only. It is not an m8 build or runtime
dependency.

Configure a service named `myRepo` that launches the MCP server, and confirm
that it advertises the known RFC 6570 template `repo://files/{path}`:

```bash
m8 mcp request resources/templates/list -- \
  m8 service connect myRepo 0 |
  jq -e '.resourceTemplates[] | select(.uriTemplate == "repo://files/{path}")'
```

This checks only the listed page. A general listing client should follow
`nextCursor`. This wrapper implements this particular one-variable template;
it does not try to expand arbitrary RFC 6570 expressions. jq's `@uri` encodes
the entire path as one variable (including `/`), so `space dir/a?#%雪.txt`
becomes a single template value rather than multiple URI path segments.

The toolbox definition below accepts a repository-relative `path`, reads the
concrete URI, emits text, and fails if the server returns non-text content.
RPC errors and nonzero server exits propagate as failed calls. This version
requires Bash and jq wherever the tool runs.

```m8
▐ 🏃:bash
│ `m8` `call` `bash` `-e` `-c`

▐ 🧰:read-repo-file
│ │ Read a text file through myRepo's resource interface.
│
│ ```bash
│ set -euo pipefail
│ params=$(jq -cn --arg path "$__path__" \
│   '{uri: ("repo://files/" + ($path | @uri))}')
│ m8 mcp request resources/read --params "$params" -- \
│   m8 service connect myRepo 0 |
│   jq -er '.contents[] | if has("text") then .text else error("non-text resource content") end'
│ ```
│ * `path` **string**
│   Repository-relative file path.
```

The same definition in stored-Markdown spelling (the quoted form parsed by
m8; this is not rendered output):

> * :runner::bash
>   > `m8` `call` `bash` `-e` `-c`
>
> * :toolbox::read-repo-file
>   > > Read a text file through myRepo's resource interface.
>   >
>   > ```bash
>   > set -euo pipefail
>   > params=$(jq -cn --arg path "$__path__" \
>   >   '{uri: ("repo://files/" + ($path | @uri))}')
>   > m8 mcp request resources/read --params "$params" -- \
>   >   m8 service connect myRepo 0 |
>   >   jq -er '.contents[] | if has("text") then .text else error("non-text resource content") end'
>   > ```
>   > * `path` **string**
>   >   Repository-relative file path.

The example's encoding applies to the supplied path as a single variable. Other
server templates can have different variable semantics and require a different
expansion strategy. Binary resources can instead be retained as JSON or saved
from their `blob` content; this definition intentionally rejects them.
