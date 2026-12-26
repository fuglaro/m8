* :raising_hand::
  > # m8 harness — authoring skill
  >
  > Compose Markdown records and shell commands before changing Zig. The same record format describes agents, ledgers, and tool I/O. Examples below use `m8`; use the installed launcher name if different.
  >
  > ## Place and compose
  >
  > - Config roots: nearest registered `.m8st8/` → `${XDG_CONFIG_HOME:-$HOME/.config}/m8st8/` → `/etc/m8st8/` by default. Nearest file wins, without merging. Inspect executable config before `m8 register`; `m8 register -l` checks trust. Exception: `core/init.md` from each layer prefixes agents system → user → project.
  > - `mobs/MOB/AGENT.md` → `:MOB/AGENT`; agent paths may nest inside a mob. The nearest mob directory owns state: project-local for project mobs, under `${XDG_DATA_HOME:-$HOME/.local/share}/m8st8/` for user/system mobs. Ignore generated `.chats/`, `.uploads/`, `.services/`, and `.mob-space/`.
  > - `* :brain::shared/helpers` includes an agent body. `* :books::shared/helpers` includes only its optional preface (between two opening `* :top::` records). Last model wins. Each tool name has one command/schema owner: identical imports are OK, conflicting owners fail. Add descriptions or shields in a commandless block. `:compass::` sets instructions, not permissions.
  >
  > ## Agent and tool
  >
  > Save as `mobs/demo/reviewer.md`; replace `/PROVIDER/MODEL` with a configured model.
  >
  > ```markdown
  > * :brain::/PROVIDER/MODEL
  >
  > * :compass::
  >   > Flag concrete problems. Keep the review short.
  >
  > * :toolbox::line-count
  >   > > Count lines in a file.
  >   > `m8` `call` `wc` `-l` `--` `{{path|}}`
  >   > * `path` **string**
  >   >   File path.
  >
  > * :toolbox::line-count
  > ```
  >
  > - Backticked words are argv, not shell. `m8 call` wraps ordinary stdout; `--md` wraps Markdown; `--no-wrap` passes through m8 records. Only `m8 call` expands whole-word placeholders: `{{path|}}` is positional, `{{path|--file}}` emits a flag + value, `{{[paths]|-f}}` repeats a flag per item, and `{{|--arguments}}` passes the whole JSON. For a `bash` fence in a tool body, first define `* :runner::bash` with a quoted argv body: `` `m8` `call` `bash` `-e` `-c` ``.
  > - Scalars arrive as `__name__`; use `____` (whole-call JSON) for arrays and nested data. `?` after a schema name makes it optional. `* :toolbox::NAME KEY VALUE` fixes a parameter and hides it from the model schema. A definition alone isn't offered: add a bare `* :toolbox::NAME` for each exposed tool.
  > - Tool runtime: `$M8` is the current launcher, `$TMPDIR` is persistent mob scratch, `$M8_CALL_ID` identifies the call, and `$M8_CHAT` names the addressed chat when available. For file tools, `m8 munge read|write|scan` gives built-in primitives (see `m8 munge --help`).
  > - Subagents are tools invoking `m8 say --answer --unwrap :demo/reviewer//job -- "$__task__"`. Reuse the address to continue; `--new` starts fresh and `--no-advance` leaves the chat head unchanged.
  > - Shields wrap commands. For example, define `* :shield::ask` with a quoted argv body `` `m8` `ask-shield` ``; a bare `* :shield::ask` applies it to subsequent tool **command definitions**. Or add `> :shield:ask` inside one tool body. Shields accumulate; an approval prompt isn't a sandbox. Custom tools can ask with empty stdout, `QUESTION:tool: prompt` on stderr, and exit 75. The same call reruns with `M8_EXCLAMATION_1`; ask before side effects. For OS restrictions use `m8 secure-shield --help` and validate on the deployment host.
  >
  > - Runtime knobs (on the model): `,m8(parallelthreads):3` enables parallel tool batches with a cap; `,m8(parallelwait):10` gives a ten-second quiet period before showing pending calls. Default is serial. `* :brain:://context>50:Prepare a handoff.` reminds once after a tool batch when exact provider-reported input exceeds 50k tokens. A record-producing handoff tool can emit `* :brain:://new` followed by a handoff seed; the context changes only if the tool batch succeeds.
  >
  > ## MCP: configure → discover → expose
  >
  > - Stdio `core/services/repo.json`: `{"command":["m8","mcp","stdio","--","my-mcp-server"]}`.
  > - Streamable HTTP, same file shape: `{"command":["m8","mcp","stream"],"environment":{"M8_MCP_url":"[\"printenv\",\"MCP_ENDPOINT\"]"}}`. `M8_MCP_token` (optional bearer) and `M8_MCP_timeout` (optional seconds, default 30) are also **strings containing JSON argv**. Their stdout supplies the value at startup. Use a secret reader; no OAuth login.
  >
  > ```sh
  > m8 mcp tool-list -- m8 service connect --mob demo repo 0
  > m8 mcp tool-details --m8 -- m8 service connect --mob demo repo 0
  > m8 mcp tool-call search --arguments '{"query":"sample"}' -- m8 service connect --mob demo repo 0
  > ```
  >
  > - Keep only intended generated definitions, add shields and bare offers, then save as a fragment and include with `:brain::`. Omit `--mob demo` in reusable wrappers: calls inherit `M8_MOB_DIR`; standalone cold starts need a mob selector. Use `m8 mcp request resources/read --params '{"uri":"repo://example"}' -- m8 service connect --mob demo repo 0` for raw RPC results.
  > - Services relay bytes over per-mob Unix sockets and reuse live instances. After changing config, `m8 service stop --mob demo repo 0`. Launch logs are discarded; run the adapter directly to debug startup. Prefer explicit paths for launch dependencies; check host Unix socket path limits (103 bytes macOS, 107 Linux). Socket access grants the server's authority; MCP roots and shields on the client do not confine an already-running server.
  >
  > ## Provider: match the wire API
  >
  > Save as `core/providers/gateway.json`; set `GATEWAY_URL` to the **full** endpoint (e.g. `https://host/v1/chat/completions`). Select it with `* :brain::/gateway/MODEL,temperature:0.2`.
  >
  > ```json
  > {
  >   "cmd": ["m8", "url-provider"],
  >   "encode": ["m8", "encode", "openai-completions"],
  >   "parse": ["m8", "parse", "openai-completions"],
  >   "url": ["printenv", "GATEWAY_URL"]
  > }
  > ```
  >
  > - Use `openai-responses` or `anthropic-messages` in **both** codec commands when that is the endpoint's API. `url` and `header_NAME` are argv arrays for `url-provider`; stdout supplies the value. E.g. `"header_Authorization":["my-secret-reader","gateway-bearer"]` must print the full `Bearer …` value. No implicit shell, no legacy `header-` keys, no committed secrets.
  > - `parent` optionally names another installed provider (no `.json`): objects merge recursively, scalars/arrays replace, `null` clears. `param_NAME` sets request defaults; model parameters override them (`null` removes one). `param_keys`, if set, is an allowlist and routes each name to a field or nested path.
  > - Custom `cmd` can speak m8 directly (omit codecs). Optional `models` argv prints one ID per line for `m8 models NAME`. Extra config keys reach provider stages as `M8_PROVIDER_*`. Attachments require provider `upload` support: a record-producing tool emits `* :link::CALL_ID` with body `> <PATH (SHA256)` for a matching hash-checking uploader.
  >
  > ## Verify
  >
  > - Offline: `m8 say --no-send :demo/reviewer | m8 encode`; test argv with `__path__=/dev/null m8 call wc -l -- '{{path|}}'`.
  > - Test MCP tools directly before exposing them.
