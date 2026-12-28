# Providers

A provider is a command. It reads a request on stdin and
writes a response on stdout — the same shape a tool has, a
filter that stays in a pipeline. Reaching a url is one such
command rather than the privileged path, so anything you can
write a program for is a provider.

`core/providers/demo.json`:

```json
{
  "cmd": [
    "m8",
    "demo-provider"
  ],
  "models": [
    "m8",
    "demo-provider",
    "--models"
  ]
}
```

`core/providers/local.json`:

```json
{
  "cmd": [
    "m8",
    "url-provider"
  ],
  "encode": [
    "m8",
    "encode",
    "openai-responses"
  ],
  "parse": [
    "m8",
    "parse",
    "openai-responses"
  ],
  "url": ["echo", "http://127.0.0.1:8000/v1/responses"],
  "models_url": "http://127.0.0.1:8000/v1/models",
  "models": [
    "bash",
    "-c",
    "\"$M8\" url-provider --get \"$M8_PROVIDER_models_url\" | tr ',' '\\n' | sed -n 's/.*\"id\" *: *\"\\([^\"]*\\)\".*/\\1/p'"
  ],
  "header_Authorization": ["sh", "-c", "echo Bearer $(cat ~/.omlx/key)"]
}
```

`core/providers/anthropic.json`:

```json
{
  "cmd": [
    "m8",
    "url-provider"
  ],
  "encode": [
    "m8",
    "encode",
    "anthropic-messages"
  ],
  "parse": [
    "m8",
    "parse",
    "anthropic-messages"
  ],
  "url": ["echo", "https://api.anthropic.com/v1/messages"],
  "header_anthropic-version": ["echo", "2023-06-01"],
  "header_x-api-key": ["security", "find-generic-password", "-s", "anthropic-api-key", "-w"]
}
```

Four entries name commands directly:

* `cmd` gets the request answered.
* `encode` makes the ledger a request.
* `parse` makes the answer a turn. Its argv may include parser options; for
  example, `"parse": ["m8", "parse", "anthropic-messages", "--snip-chars", "80", "--snip-lines", "2"]`
  keeps the readable part of long thoughts short and stores the exact remainder
  as a snip. The first limit reached wins. With neither option, parsing is
  unchanged.
* `models` lists what it serves. See [Listing models](#listing-models).

The first three are one pipeline, each one's output the next
one's input:

* m8 writes the ledger in, as m8.
* m8 reads the turn out, as m8.
* With no `encode` or `parse`, `cmd` is handed m8 and
  answers in it, as `demo` does.
* The harness normalizes packed records into block spelling before handing
  the ledger to a provider command or its encoder.
  * Third-party providers and encoders support only the block form.
* Which apis there are is no list m8 holds.
  The ones it ships are `m8 encode` and `m8 parse`,
  named the way a command of your own would be.

Ordinary stage stderr is forwarded as complete lines while the turn streams.
A final fragment is forwarded when the stage closes stderr.

* A failed provider also has its stderr given as the reason.
* A complete `::stats::` line goes to the chat's
  `+.log`, and to the terminal under `-v`. See [Stats commands](#stats-commands).
* `::usage::input_tokens=52341` is a machine diagnostic for an exact total
  input-token count (including cached input). It is consumed by the provider
  pipeline and returned as optional `codec.Reply.input_tokens`; it is not shown
  as a human diagnostic or written into the ledger. A provider should emit it on
  stderr only when it has an exact count. Missing, malformed, or overflowing
  values mean unavailable, never an estimate from `::stats::` or another
  human-readable line.
* The final stage can emit `::provider::failed` as a complete stderr line when
  its output contains a terminal provider error notice rather than an answer.
  The pipeline consumes this line; the notice stays in the turn, and
  `say --answer` reports it on stderr and exits nonzero.
* `-v` reaches every stage as `M8_VERBOSITY`, so each says no more than was
  asked for.

`cmd`, `encode`, `parse` and `models` name pipeline commands; `parent` is
loader metadata. Every other key reaches the stages as `M8_PROVIDER_*`,
and means whatever the command makes of it.

* A key arrives verbatim after `M8_PROVIDER_`: `apiVersion` arrives as
  `M8_PROVIDER_apiVersion`, and `api-version` as `M8_PROVIDER_api-version`.
* Keys must be nonempty and contain neither `=` nor NUL.
* A scalar arrives as written, numbers and booleans as JSON text.
* An object or array arrives as JSON, so `stats` is `M8_PROVIDER_stats`, and
  only `m8 url-provider` gives it a meaning.
* An unnameable key, or a null, is left out.
* `M8_PROVIDER_NAME` identifies the selected provider entry.

`url` and `header_` are nothing special to m8. They are conventions of
`m8 url-provider`, rather than the config language.

`url` is a non-empty argv array whose stdout supplies the whole endpoint,
with surrounding whitespace trimmed. Constants use
`["echo", "https://example.com/v1/messages"]`; to read an environment
variable use `["printenv", "MY_API_URL"]`. Literal URL strings are no longer
accepted. A failed command, empty output, or output containing an embedded
newline is an error before the request is read. `--get URL` and
`--upload URL FILE` still take literal URLs directly.

The entry beside the url knows its headers: a key named
`header_x-api-key` arrives as `M8_PROVIDER_header_x-api-key`,
what it says is run, and its output is that header's value.

Each is an argv array, like `cmd`, rather than an implicit shell script.
Its stdout supplies the header value after trimming surrounding whitespace.

* A constant is `["echo", "2023-06-01"]`.
* Shell syntax is explicit: `["sh", "-c", "echo Bearer $(cat ~/.api-key)"]`.
  * Direct arguments do not expand `~`, variables or command substitutions.
* `m8` names the running launcher; other executables use an absolute path or
  are searched for on `PATH`.
* Commands inherit the provider environment, including `M8_PROVIDER_*`.
* Existing string-valued header commands must be changed to argv arrays.
  * Wrap a shell snippet in `["sh", "-c", "..."]`; strings are not executed.

Each is a command rather than a value so a config can commit
safely and still reach a keychain.
A command that fails or says nothing leaves its header off,
so a machine with no key configured still reaches a provider
that wants none. A value containing a newline is also omitted.

A bearer token, an api version, a beta flag and a tenant are
all just headers, and not one of them is a format's business
— which is the same reason there is no path m8 appends. So
none of them is known about here and there is one rule rather
than a field per vendor habit.

A provider you write reads whatever its own entry says,
under its own `M8_PROVIDER_` name, and owes none of this.

## Server-directed rate-limit retry

`m8 url-provider` handles HTTP 429 with a valid `Retry-After` by waiting
as directed and replaying the request **once**. This applies to both HTTP
transports, including GET and upload requests; it needs no provider config.

* Before waiting, stderr reports HTTP 429 and the delay in seconds from `Retry-After`.
  * The notice is flushed immediately, including during `m8 say`.
* Integer-second delays are used unchanged.
* IMF-shaped date values ending in `GMT` are treated as short-range time hints:
  only minutes and seconds are parsed and compared with local UTC, modulo one
  hour. Values up to five minutes behind are considered already due; otherwise
  the wait is forward, less than 55 minutes. A two-second cushion is added.
  Calendar dates and hours are deliberately ignored, and old formats are not
  supported. This assumes a nearby deadline, not an arbitrary future date.
* The initial rate-limit body goes verbatim to stderr before the wait notice.
  * A missing final newline is added to separate it from the notice.
  * Only the replay's response is passed to the parser and response stats.
* A missing or invalid header means no retry. Other status codes are passed
  through unchanged, and the replay is never retried, even if it is another 429.
* There is no fallback delay, exponential backoff, or curl retry policy.

## Listing models

```bash
m8 models                  every provider that can say
m8 models local codex      the ones named
```
```m8
* :brain::/local/Ternary-Bonsai-8B-mlx-2bit
* :brain::/codex/gpt-5.5
```

> * :brain::/local/Ternary-Bonsai-8B-mlx-2bit
> * :brain::/codex/gpt-5.5

* `models` in an entry is a command that prints one model
  name a line.
  * It is handed the entry as `M8_PROVIDER_*`, as `cmd` is.
  * `$M8` names the m8 that is running.
* `m8 models` runs each and writes a 🧠 per name, spelled
  the way one is asked for.
* m8 knows no api's shape for a list.
  * Reaching the list and picking the names out of it are
    the command's business, beside the url that needs them.
  * A list that cannot be fetched is a `printf` of names.
* `m8 url-provider --get URL` asks a url with the entry's
  headers, so a key is not spelled out twice. `--upload`
  posts a file the same way; see [Uploading](#uploading).
  * `models_url` is no key of m8's: it arrives as
    `M8_PROVIDER_models_url` like any other string.
* A provider with no `models` is left out.
* m8 says nothing of its own: what a command says on
  stderr is passed on.

There is no path m8 appends to a url. Which api lives where is
a fact about a provider, not about a format, and m8 keeps no
table of those. The whole endpoint goes in `url`.

Which models a provider serves is the ledger's business,
written on the 🧠 that names one, so nothing here has to be
kept in step with what a provider offers.

A provider that speaks two apis is two entries pointing at one
url, rather than a second kind of override.

## Inheriting a provider

A provider may name another provider as its `parent`:

```json
{
  "parent": "openai-responses",
  "url": ["echo", "http://127.0.0.1:8000/v1/responses"],
  "stats": {
    "cmd": ["my-stats"]
  }
}
```

* `parent` names a provider file without `.json`.
  * Parents may have parents; missing parents and cycles are errors.
  * A parent must name an object, not another JSON type.
* Objects merge recursively, with the child's subkeys winning.
  * This example replaces `stats.cmd` while retaining the parent's selectors.
* Arrays and scalars replace the inherited value, rather than appending.
* An explicit `null` replaces an inherited value too.
  * It disables an inherited setting rather than falling back to it.
* File selection happens first, nearest file per provider name.
  * Same-named files in different config layers are not merged.
  * Parent names resolve against those selected files.
* `parent` is loader metadata and never reaches `M8_PROVIDER_*`.

The repository's `openai-common.json` holds the shared transport, stats formatter,
inline upload and model-list command. Both `openai-responses.json` and
`openai-completions.json` inherit it, adding their encoder, parser, request
parameter defaults and usage selectors. The formatter accepts either API's token
field names; Completions requests `stream_options.include_usage` for streaming
stats. When exact usage is present, the shared formatter emits its normalized
input count as `::usage::input_tokens=...` as well as rendering human stats.
Providers may omit cached or reasoning token counts.

`local.json` and `codex.json` inherit Responses; `google.json` inherits
Completions. The shared inline uploader verifies the file's hash before emitting
base64 data; supported attachment types still depend on the encoder and endpoint.
The model-list command accepts `id` or `slug` and runs only when `models_url`
is set, so the base itself emits no models.
Copy the full parent chain along with a provider that inherits it.

## Request parameter defaults and translation

A provider's `param_` entries still supply request defaults to `m8 encode`:

```json
{
  "parent": "my-gateway",
  "param_keys": {
    "reasoning_effort": ["reasoning", "effort"]
  },
  "param_values": {
    "reasoning_effort": {"gateway_alias": "medium"}
  }
}
```

* `param_top_p` arrives as `M8_PROVIDER_param_top_p` and supplies `top_p`.
  * The field name after `param_` is preserved exactly, including case.
* Defaults apply when `M8_PROVIDER_NAME` matches the model's provider.
* Explicit model parameters override provider defaults; a model-level `null`
  removes that parameter.
* A provider's optional `param_keys` object is a routing table for model parameters.
  * Every supplied parameter must be listed when the table is present; an
    unlisted one is an error.
  * A string destination renames/passes the value through as a top-level field.
    Use the same name to explicitly allow raw passthrough.
  * An array of strings is an object path, e.g. `reasoning.effort`.
  * `null` is not a destination; use a self-mapping string for passthrough.
* Optional `param_values` maps a source parameter's string enum values to JSON
  values. A matching value is replaced; an unmatched value is passed through
  unchanged. Values may be scalars, arrays, or objects. In the example,
  `gateway_alias` is an illustrative, provider-defined literal—not a standard
  value or convention.
* Parameters targeting the same nested object merge recursively when fields do
  not overlap. Conflicting values or paths that cross a scalar are errors.
* Without a matching provider environment, encoding uses only model parameters
  and applies no provider mappings/defaults. Standalone `m8 encode` does not
  load provider configuration.

Mappings are applied after provider defaults and model-level overrides are
combined, before the selected codec writes the request. That lets a provider
translate a model parameter without changing the codec or the model's stored
parameter spelling.

Parameters in the reserved `m8(...)` namespace configure the m8 runtime and
are never included in an api request. For example:

```m8
* :brain::/local/model,m8(parallelwait):10,m8(parallelthreads):3,temperature:0.2
```

* With neither parallel setting, tool calls run serially.
* Either setting enables parallel batches.
* `m8(parallelwait)` sets the quiet period in seconds; it defaults to `0`,
  which reveals pending calls immediately.
* `m8(parallelthreads)` caps simultaneously running tools; if omitted, there is
  no cap. It must be a positive integer.
* An unknown `m8(...)` setting is an error rather than an api parameter.

## Streamed Completions

* Tool-call fragments require a nonnegative integer `index`.
  * Each call's ID stays bound to its index; conflicting or reused IDs are errors.
* Whole-response tool calls use array order and need no streaming index.

## Streamed Responses

* Output items are emitted in `output_index` order.
  * Interleaved tool calls keep their own names, call IDs and arguments.
  * Later items wait while earlier ones stream or await completion.
* Completed tool arguments take precedence over accumulated argument fragments.
* A self-contained completed item is accepted without an earlier opening event.
* Tool calls require completed items and a finished stream.
* Explicitly incomplete Responses replies stop with `IncompleteResponse`.
  * Received text, thoughts and the supplied stop reason are retained;
    tool calls are not dispatched.
  * The embedded status is honored even in a `response.completed` event.
* If the stream ends early, received content is preserved separately per item.

## OpenAI tool-call identity

The Completions and Responses codecs carry batch identity inside each opaque
ledger call ID; the framework matches calls and answers by the complete ID and
does not interpret batches. This keeps calls from one provider response grouped
when their tool answers are interleaved, and keeps identical provider call IDs
from different batches distinct.

For provider call IDs up to 80 characters, the codec keeps the ID as the
call-ID portion. Longer IDs use a short local number within the batch, and the
exact original ID is kept in a code-span aside immediately after the call:

```m8
▐ 📲:say,isuIHy18_ELu:1
│ * text `"hi"`
▐ 💭::call:isuIHy18_ELu:1
│ `the-exact-original-provider-call-id`
```

When encoding again, the codec restores the original provider ID from that
aside. This aside is distinct from provider-specific JSON call metadata, whose
value is exactly `:call:`. See [kept-aside forms](language.md#kept-aside).

## Finding the command

The first word of `cmd` is looked for in order:

* `m8` is the m8 that is running, so a provider reaches this
  build rather than whichever one is on a `PATH`, or none.
* An absolute path is one.
* A name that names a file in a `core/` is that file, nearest
  first — and if it is not executable, that is an error rather
  than a fall-through to something else of the same name.
* A bare word is searched for on `PATH`.
* Anything else fails.

So a provider you write lives beside the config that names it,
in `core/`, and is reached as `["my-provider"]`.

## Speaking m8

A provider declaring `api: "m8"` is handed the ledger itself
rather than a projection of it — 🧰 with its command and its 🛡
included — and answers in the same language.

Worth knowing in both directions: it is more capable, and it
means a shim that forwards what it receives will forward your
local command lines. A provider speaking m8 is responsible for
projecting before anything leaves the machine.

## Shields

Shields are not applied to a provider command. That is safe
rather than generous, and the reason matters:

A shield is a process the child is launched inside, and
`sandbox-exec` is one way — a provider inherits whatever m8 is
already inside and can never shed it. So the rule only ever
means m8 adds nothing. A jailed agent's tool that reaches a
provider is still jailed, because it is a descendant of a
jailed process; what the rule buys is that a jailed *agent*
can still reach its own model, since an agent's shields are
applied to its tools rather than to m8.

Worked entries for oMLX, Anthropic and a ChatGPT plan
are in [Setting up](#setting-up).

## The ones m8 ships with

```bash
m8 url-provider              post the request to $M8_PROVIDER_url
m8 url-provider --get URL    ask a url, with the same headers
m8 demo-provider              answer with echo, runner, or eliza
m8 demo-provider --models     list those three models
m8 z-machine                  play a local story game as a model
m8 z-machine --models         list the stories it finds
```

* Each is a command like any other, with a page of its own
  under `--help`.
* A provider command reads a request on stdin.
  * A terminal there is nobody piping one, so it says what
    it is instead of waiting for an end of file that is not
    coming.
* Which models a provider serves is in no config; `m8 models` asks.

### Demo models

`demo` is configured in `core/providers/demo.json` as shown above.
It speaks m8 and answers without a network, so the loop and tool calling
can be tested locally. Create `mobs/demo/echo.md`, `runner.md`, and `eliza.md`
with the respective model records `/demo/echo`, `/demo/runner`, and `/demo/eliza`.

```bash
m8 :demo/echo -- hello     # says the last thing said
m8 :demo/runner -- '`say --text=hello\ world`'
m8 :demo/eliza -- "I am not sleeping well."
```

`runner` turns each standalone code span in the last user message into a
call, for example `` `say --text=hello\ world` `` or `` `say` ``. All values
are strings. Use `\ ` for a literal space and `\\` for a literal backslash;
there is no shell quoting or expansion. Lines that do not match are echoed.

`eliza` is Weizenbaum's doctor of 1966: a keyword found in
what you said, whatever followed it with its pronouns
turned around, and a sentence to put the two into. Which
of a rule's replies comes back is decided by how many
times you have spoken, which the ledger already says — so
she varies through a conversation while remembering
nothing outside it, and a conversation replays exactly.
It is a chat that is worth having a few turns of while
the loop around it is being worked on.

### Story games

`core/providers/game.json` points to `m8 z-machine` for requests and
`m8 z-machine --models` for discovery. The agent in `mobs/games/zork.md` uses `/game/Z-Machine/zork1`.

```bash
m8 :games/zork -- "I would like to play"
```

The Z-machine has no weights. It is a virtual machine wearing a model's
interface, and it is here because a model api is stateless and so is it.

Which is the whole of the design. A model is sent the messages
every time, so the machine is rebuilt every time and the ledger
is replayed through it. Nothing is kept between calls because
there is nowhere to keep it — so the chat is the save file,
forking a chat forks the world, and two runs of the same words
cannot differ. Saving is not implemented and does not need to
be: `m8 say --no-send :games/zork | m8 encode m8 >save.md` already is one, and
`m8 tag :games/zork <save.md` restores that mob's conversation.

The first thing you say is not played. It is hashed, and the
hash is the seed the world is built from, so "hello" and
"hello!" are two different games.

```
.m8st8/core/Z-Machine/       nearest first, like everything
~/.config/m8st8/core/Z-Machine/
```

m8 ships with no story files: it plays whichever are there,
`.z1` through `.z8`. The name is the file's own and the folder's,
spelled the way they are, like every other name in m8.
Zork I to III are MIT-licensed source from Microsoft and their
repositories carry the compiled files. `m8 z-machine --models` lists what it can find.

[src/zmachine/README.md](../src/zmachine/README.md) is the rest of it: the seam between
the machine and the provider, the invariant every stored
ledger rests on, and what a headless Z-machine has to decide.

## Uploading

An entry's `upload` says how each file a 🔗 names reaches the
api: carried whole in every request, or uploaded once and
named by the id the api gave back.

```json
"openai": {
  "cmd": ["m8", "url-provider"],
  "encode": ["m8", "encode", "openai-responses"],
  "parse": ["m8", "parse", "openai-responses"],
  "url": "https://api.openai.com/v1/responses",
  "files_url": "https://api.openai.com/v1/files",
  "upload": "…one of the scripts below, as one string…",
  "header_Authorization": ["sh", "-c", "echo Bearer $(cat ~/.openai/key)"]
}
```

* `upload` is a command that says one line of a file:
  `MIME URI NAME`.
  * `$1` is the 🔗's line after its `<`, as written.
  * `$2` is the config directory m8 keeps things in, the
    nearest, for whatever the command keeps.
  * It arrives as `M8_PROVIDER_upload`, as any string does,
    and `encode` runs it.
  * One that fails, or says no such line, fails the encode,
    which is how an entry turns down a file its models do
    not take.
* `encode` runs `upload` for every file before the codec
  sees the ledger.
* With no `upload`, a 🔗 fails the encode.
  * Set `"upload": null` in a child to disable inherited attachment support.
* m8 holds no view of the line. The codecs it ships read it:
  * a `data:` url carries the file whole;
  * `ref:` and an id names a file the api has;
  * any other url is for the api to fetch.
  * NAME is the file's, for an api that wants one.
  * A type opening with `image/` goes as an image, anything
    else as a file.
  * Chat completions names no image by id, so a `ref:`
    image fails there.

Both read `<path (SHA-256)`, resolve relative paths against
`M8_MOB_ST8_DIR`, and refuse a file whose hash differs from
the link.

This one carries a file whole, as the shared Responses provider does.
It tries GNU/Linux then BSD/macOS `stat` to detect ordinary concurrent
changes; a failed command's output is
discarded. It does not defend against adversarial timing:

```bash
p=${1% (*} h=${1##* (} h=${h%)}; n=${p##*/}
case $n in
  *.jpeg|*.jpg) m=image/jpeg ;; *.png) m=image/png ;; *.gif) m=image/gif ;;
  *.webp) m=image/webp ;; *.pdf) m=application/pdf ;;
  *) echo "upload: no type for $n" >&2; exit 1 ;;
esac
case $p in /*) f=$p ;; *) f=$M8_MOB_ST8_DIR/$p ;; esac

stamp() { stat -c '%d:%i:%s:%Y:%Z' -- "$1" 2>/dev/null || stat -f '%d:%i:%z:%m:%c' -- "$1"; }
before=$(stamp "$f") || exit
[ "$({ sha256sum 2>/dev/null || shasum -a 256; } <"$f" | cut -c1-64)" = "$h" ] || { echo "upload: $p is not the file linked" >&2; exit 1; }
printf '%s data:%s;base64,' $m $m; base64 <"$f" | tr -d '\n'; printf ' %s' "$n"
after=$(stamp "$f") || exit
[ "$before" = "$after" ] || { echo "upload: $p changed while encoding" >&2; exit 1; }
```

This one uploads to OpenAI, once per file:

```bash
p=${1% (*} h=${1##* (} h=${h%)}; n=${p##*/}
case $n in
  *.jpeg|*.jpg) m=image/jpeg ;; *.png) m=image/png ;; *.gif) m=image/gif ;;
  *.webp) m=image/webp ;; *.pdf) m=application/pdf ;;
  *) echo "upload: no type for $n" >&2; exit 1 ;;
esac
case $p in /*) f=$p ;; *) f=$M8_MOB_ST8_DIR/$p ;; esac

t=$(mktemp -d) && trap 'rm -rf "$t"' EXIT && c=$t/$n && cat -- "$f" >"$c" || exit
[ "$(shasum -a 256 <"$c" | cut -c1-64)" = "$h" ] || { echo "upload: $p is not the file linked" >&2; exit 1; }
u=$M8_PROVIDER_files_url k=$M8_MOB_ST8_DIR/cache/$M8_PROVIDER_NAME/${M8_PROVIDER_account:-_}/uploads/$h.txt
id() { grep -o '"id": *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/'; }
i=$(cat "$k" 2>/dev/null)
[ -n "$i" ] && [ "$("$M8" url-provider --get "$u/$i" | id)" = "$i" ] && { echo "$m ref:$i $n"; exit; }
case $m in image/*) q=vision ;; *) q=user_data ;; esac
i=$("$M8" url-provider --upload "$u" "$c" purpose=$q | id)
[ -n "$i" ] || { echo "upload: no id for $n" >&2; exit 1; }
mkdir -p "${k%/*}" && printf %s "$i" >"$k" && echo "$m ref:$i $n"
```

* `m8 url-provider --upload URL FILE [NAME=VALUE]...` posts a
  file as a form, with the entry's headers.
  * The temporary copy keeps the verified bytes stable while
    the remote upload runs; a later local failure cannot undo
    a remote upload.
* Remembering what was uploaded is the command's business.
  * This one keeps each id in the owning config's `cache/`,
    grouped by `M8_PROVIDER_NAME` (the selected provider
    entry's name), account, and the verified SHA-256.
  * `account` in the entry names whose ids they are, `_`
    when unsaid, so two keys never share one.
  * An image goes up as `vision` and a pdf as `user_data`,
    the purposes OpenAI names for each.
  * Before using an id again it asks whether the api still
    has the file, and uploads it again when it does not.
  * Anthropic's files api takes no `purpose`; a script for
    it leaves that field off.

## Setting up

The entries worth having written down.

### Bonsai setup on oMLX

```bash
# Check metal is available so fast kernels install.
brew tap jundot/omlx https://github.com/jundot/omlx
brew install jundot/omlx/omlx --with-custom-kernel --with-grammar
```


### Groq setup

Copy `.m8st8/core/providers/groq.json` and its parent
`openai-responses.json` into your config's `core/providers/`.

* Put your Groq API key in `~/.config/groq/api-key`, the location read by
  the shipped authorization command, or edit that command to read your own store.
  * This path is an example convention, not a Groq-defined default.
  * Keep the file outside the repository and readable only by you (`chmod 600`).
  * The secret stays out of the provider config.
* Groq's Responses endpoint is beta, and support depends on the model.
  * `m8 models groq` lists Groq's models, not just Responses-compatible ones.
  * Check [Groq's API reference](https://console.groq.com/docs/api-reference)
    for compatibility.

For a Responses-compatible model, put this in `mobs/demo/groq.md`:

```m8
* :brain::/groq/openai/gpt-oss-120b
```

```bash
m8 models groq
m8 :demo/groq -- "Hello."
```

### Claude setup on the Anthropic api

The `anthropic.json` entry at the top reaches `https://api.anthropic.com/v1/messages`
and needs an api key. A Claude subscription does not include
one — the api is a separate product with its own billing — so
take a key from platform.claude.com/settings/keys and put it
where `header_x-api-key` looks:

```bash
security add-generic-password -s anthropic-api-key -a "$USER" -w
```

That header is a command, so anywhere else you already keep
secrets works as well — `pass`, `op read`, `gpg -d`, an
environment variable, a file only you can read.

Then put the model in `mobs/demo/claude.md` to give it the address
`:demo/claude`:

```m8
▐ 🧠:/anthropic/claude-opus-5,max_tokens:16000,thinking:{"type":"adaptive","display":"summarized"}
```

> * :brain::/anthropic/claude-opus-5,max_tokens:16000,thinking:{"type":"adaptive","display":"summarized"}

A parameter may be JSON, and a `,` inside it is the JSON's
rather than the form's, so an object goes on a 🧠 whole.

`display` is worth writing down. It is `omitted` by default on
every current model, which streams a thought with no text in
it — so without this a 💭 reaches the ledger carrying nothing
but its 🔏, and a terminal shows a long pause and then an
answer. Thinking happens and is billed the same either way;
the only question is whether the ledger gets to record it.

```bash
m8 :demo/claude -- "Tell me about the Riemann Sphere."
m8 :demo/claude -- "In one line."
```

### Codex setup on a ChatGPT plan

Unlike a Claude subscription, a ChatGPT plan reaches the api:
OpenAI has publicly backed third-party harnesses on a plan,
and GPT-5.5 is subscription-auth only with no api key at all.
It is tolerated rather than contracted, so the token shape is
theirs to change and this is the entry most likely to need a
line moved.

`codex login` writes an OAuth token to `~/.codex/auth.json`,
and requests carrying it reach the responses api billed to the
plan. So `core/providers/codex.json` is a single object with a url and a command that reads the token:

```json
{
  "cmd": ["m8", "url-provider"],
  "encode": ["m8", "encode", "openai-responses"],
  "parse": ["m8", "parse", "openai-responses"],
  "url": "https://chatgpt.com/backend-api/codex/responses",
  "models_url": "https://chatgpt.com/backend-api/codex/models?client_version=99.0.0",
  "models": ["bash", "-c", "\"$M8\" url-provider --get \"$M8_PROVIDER_models_url\" | tr ',' '\\n' | sed -n 's/.*\"slug\" *: *\"\\([^\"]*\\)\".*/\\1/p'"],
  "header_Authorization": ["sh", "-c", "echo Bearer $(...access_token from ~/.codex/auth.json...)"],
  "header_ChatGPT-Account-ID": ["sh", "-c", "...the account id claim in that token..."],
  "header_Originator": ["echo", "m8"],
  "header_OpenAI-Beta": ["echo", "responses=experimental"],
  "header_Accept": ["echo", "text/event-stream"]
}
```

None of that is a published api, so it is worth saying where it
came from: it is what Pi sends, and Pi is a harness reaching the
same endpoint for the same reason. `originator` is the client
naming itself — Pi sends `pi`, so m8 sends `m8`, and copying
somebody else's would be a lie told to a server that asked.

The endpoint speaks websockets first and falls back to server-sent
events, so posting to it is a supported path rather than a trick.
That is the whole reason `m8 url-provider` can reach it at all.

Two things the codec sends without being asked, because every
client that speaks this api sends them and a ledger cannot do
without either: `store` off, so the conversation stays yours
rather than being kept and replayed by id at the far end, and
`include` naming `reasoning.encrypted_content`, without which a
💭 comes home with nothing to sign it. A 🧠 that names either
overrules it. One gotcha that is neither: the subscription
endpoint refuses `max_output_tokens`, so do not put one on a
🧠 aimed at it.

`m8 models codex` lists what the plan serves:

* The list is a sibling url, asked with the same headers.
* It refuses a request with no `client_version`, and shows
  a client naming an old one fewer models. So the entry
  names a high one.
* Each model is named by its `slug` there, where the public
  api says `id`.

An api key instead, in `core/providers/openai.json`, reaches the same codec:

```json
{
  "cmd": ["m8", "url-provider"],
  "encode": ["m8", "encode", "openai-responses"],
  "parse": ["m8", "parse", "openai-responses"],
  "url": "https://api.openai.com/v1/responses",
  "header_Authorization": ["sh", "-c", "echo Bearer $(security find-generic-password -s openai-api-key -w)"]
}
```

```bash
m8 :demo/gpt -- "Tell me about the Riemann Sphere."
m8 :demo/gpt -- "In one line."
```

GPT-5.6 is three models rather than one: `sol` is the
flagship, `terra` the balanced middle, `luna` the fast and
cheap one — the same three tiers as opus, sonnet and haiku,
and a file each. Which of them a subscription endpoint serves,
and whether it wants a `-codex` variant of the name instead,
is that endpoint's business rather than this file's.

## Stats commands

Stats configuration is an ordinary provider value to the generic framework.
It serializes the object as JSON in `M8_PROVIDER_stats`; only `m8 url-provider`
interprets it. A custom provider command can use that value for
its own purposes. For the url transport, an optional object can select
response metadata and name a formatter:

```json
"stats": {
  "headers": ["x-request-id"],
  "body": ["usage.input_tokens", "response.usage.input_tokens"],
  "cmd": ["awk", "...inline program..."]
}
```

`headers` selects response headers case-insensitively. `body` selects object
fields by dot-separated paths: from the whole JSON response, or from each
JSON SSE `data:` event. Missing paths and non-JSON events (including
`[DONE]`) produce nothing. Selected objects are allowed too; this is not a
query language and does not traverse arrays or escape dots in field names.

The formatter receives named, JSON-valued lines on stdin:

```text
header.x-request-id: "req_123"
body.response.usage.input_tokens: 1200
```

Each value occupies one physical line, including strings with escaped
newlines. Names retain their configured spelling. Headers come first, in
selection order; repeated headers produce repeated lines. Body events retain
arrival order, with paths emitted in configuration order within each event.
A later value does not erase an earlier line: retaining counts or doing
arithmetic is the formatter's business. Anthropic, for example, supplies
input/cache counts at message start and updates output counts later.

The formatter's stdout is status output, not ledger content. Complete lines
beginning `::stats::` written to provider stderr are routed to the existing
converse log and verbosity handling. Other stderr is ordinary diagnostics.
Formatter errors do not change the HTTP command's exit status. Without
`stats`, curl's stdout and stderr are inherited unchanged and the response
body is not captured.

With stats enabled, curl response chunks continue to stdout unchanged. The
body is retained in memory only when `body` selectors are configured; it is
never prefixed with headers or otherwise altered. Selected headers use curl's
`--dump-header /dev/stderr`; `std.Io.File.MultiReader` drains the response and
stderr pipes while keeping header metadata separate from curl diagnostics.
The stdlib HTTP transport uses its header iterator and an optional in-memory
body copy. In either transport, after the response reaches EOF the formatter
runs with selected lines on stdin, stdout forwarded to stderr, and its stderr
preserved as diagnostics. Stats therefore describe the completed response;
no live-timing guarantee is made.

### Examples

The built-in `anthropic.json` also emits human stats and exact input usage.
Its formatter handles whole-response and streaming usage, retaining input/cache
counts from message start while later events update the output count. Anthropic's
`input_tokens`, `cache_read_input_tokens`, and `cache_creation_input_tokens` are
disjoint, so all three are added for the total input count. Missing optional cache
counts default to zero; without a valid base input count, no machine usage is
emitted.

[The Anthropic stats fragment](examples/stats-anthropic.json) is a self-contained
copy of that configuration. The existing
[Codex configuration](../.m8st8/core/providers/codex.json) shows OpenAI usage.
Neither requires an installed helper script.

### Logged stats

Stats are appended to the chat’s sibling `+.log`.
Logged stats prefix the detail field with the latest saved ledger reference,
for example `::stats::✥80▆1K::+/abcdefghij: 1200 in, 80 out`; the compact panel
and provider formatter are unchanged. Without a saved stage, stats stay unlinked.

The log carries stats only, not pointer changes or resets. It is advisory, not
another ledger: no locks, transactions, or delivery guarantees.
Concurrent or interrupted writes may leave malformed lines. The pointer remains
authoritative even when the log is missing or truncated.
