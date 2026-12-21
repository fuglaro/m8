# Compose an MCP resource reader from requests

Use `m8 mcp request` in a toolbox wrapper to expose a text resource. This
example requires Bash and jq; m8 itself does not require jq.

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

Copy this stored-Markdown toolbox definition into your configuration. It reads
a repository-relative `path` and fails on RPC errors or non-text content.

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
