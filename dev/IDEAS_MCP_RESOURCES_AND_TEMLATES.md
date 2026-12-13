# MCP resources and templates — composition, not native support

Native resource and template support is outside the
[initial MCP scope](IDEAS_MCP.md), and may remain outside m8 entirely.

The design treats these as a half-legacy part of MCP: resource operations should
have been implemented as tools themselves. Their existence in another protocol
category does not oblige m8 to grow another category of native commands.

## Available through requests

* `m8 mcp request resources/list -- CONNECTION …` lists concrete resources.
* `m8 mcp request resources/templates/list -- CONNECTION …` lists templates.
* `m8 mcp request resources/read --params JSON -- CONNECTION …` reads a URI.
* An operator can wrap these requests in ordinary agent tool definitions.
  * Inspect, select, paginate, and transform with Bash and jq as needed.
  * Construct a concrete URI in the definition and pass it to `resources/read`.
  * No automatic discovery, registration, or installation into an agent.

A resource template is data describing a family of URIs, not a new tool kind.
Reading a resource still takes a concrete URI.

## Initial-stage example

Include a tested example of this composition in the initial implementation's
documentation. jq is an external command chosen by this definition, not a build
or runtime dependency of m8 itself.

The example assumes a configured service named `myRepo` advertising the known
RFC 6570 template `repo://files/{path}`. It does not claim to expand arbitrary
templates. The template's simple variable expansion percent-encodes the supplied
path, including slashes; other templates can require different treatment.

A one-time inspection can confirm the template and its description:

```bash
set -euo pipefail
m8 mcp request resources/templates/list -- \
  m8 service connect myRepo 0 |
  jq -e '.resourceTemplates[] | select(.uriTemplate == "repo://files/{path}")'
```

This tool wraps a concrete resource read. It emits text through `m8 call` and
rejects non-text content rather than silently dropping it. Other definitions can
save binary content or return raw JSON instead.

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

The template inspection is a separate operator step, not hidden work before
every read. The example assumes the matching template is on the returned page;
a general listing script can follow `nextCursor` explicitly.

## No new template language

* MCP templates use RFC 6570; brace substitution alone is not a general expander.
* A definition can implement its known template with appropriate escaping.
* More elaborate cases can use an external standards-compliant expander.
* m8 does not need a URI expander, inferred parameter schema, subscription
  mechanism, or dedicated resource reader to make these operations available.
* Any later convenience command must earn its place over this composition.
