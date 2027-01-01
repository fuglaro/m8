# Commands

```bash
m8 [:MOB/AGENT[:|-|=] [-r] [-v] [-- PROMPT]]
m8 COMMAND [ARGS]
```

```bash
m8 :crew/cody -- "Tell me about the Riemann Sphere\nin detail."
m8 :crew/devyn -- "Tell me more."
m8 :crew/cody//aside -- "And what about the Möbius strip?"
```

```bash
echo "Tell me about the Riemann Sphere\nin detail." | m8 :crew/cody
```
```
▐ 🤖:
│ The Riemann Sphere is a ...

▐ 🧠:crew/cody/+/tduyxbutjb
```

* The reply went to a tty, so it is rendered.
* The turn it saved is a file, so it is markdown:

```bash
cat ".m8st8/mobs/crew/.chats/cody/+/tduyxbutjb.md"
```
```
* :brain::crew/cody

* :raising_hand::
  > Tell me about the Riemann Sphere
  > in detail.

* :robot::
  > The Riemann Sphere is a ...
```

```bash
m8 :crew/cody/+/tduyxbutjb -- "Tell me more."
```
```
▐ 🤖:
│ Additionally,
│ ...

▐ 🧠:crew/cody/+/ypfpkuimzg
```

* `:MOB/AGENT` sits where a command would as convenience shorthand for `say`.
  Put `--` after the address for normal output, or `---` for just the unwrapped
  reply (`say --answer --unwrap`). Both join following words as the prompt and
  append redirected stdin as prose. For example:
  `m8 :crew/cody --- "Summarize this:" <notes.txt`.
  Explicit `say` can take one quoted prompt argument without a separator:
  `m8 say :crew/cody "tell me"`.
* A bare `m8` shows help. There is no global/default chat and no `@` address.
* An address explicitly names an agent's chat, a subchat, or an immutable turn:
  ```
  :crew/cody                          that agent's own chat
  :shared/utils/runners               a nested authored agent's own chat
  :crew/cody//aside                   a subchat
  :crew/cody/+/tduyxbutjb             a turn in the agent's own chat
  :crew/cody//aside/+/tduyxbutjb      a turn in the subchat
  ```
* `:brain:` and 🧠 also mark an address, so a printed reference can be pasted back.
* `say` keeps completed model and tool output as the run progresses.
  * Ctrl-C stops the run and prints its last saved 🧠 checkpoint. If no
    reply has been saved yet, `say` saves the submission on its own.
  * The checkpoint goes to stderr with `--answer` or `--unwrap`, leaving stdout
    for the requested payload. Interrupted runs exit with status 130.
  * A second Ctrl-C forces termination without waiting for a checkpoint.
  * A tool left without an answer is not automatically rerun: its side effects
    may already have happened.
* A trailing `:` asks without advancing the chat. `-` starts from the authored
  agent; `=` starts from the chat's parent.
* Compose the addressed run from filters when needed:
  `m8 say --no-send :crew/cody "hi" | m8 send | m8 tag :crew/cody`.
* Every agent belongs to one mob: `mobs/crew/cody.md`. Agent definitions may
  nest, for example `mobs/shared/utils/runners.md`, and path components cannot
  start with a period. `//` separates an authored agent path from a subchat
  path; `/+/TURN` names an immutable turn within either the main chat or a
  subchat. Authored definitions may include other mobs and resolve per file
  across layers. Chats and turns stay mob-local. See
  [Compose across layers](configs.md#compose-across-layers).
* A 🧠 with a leading `/` names a model rather than an agent, for example
  `/local/Bonsai-8B,max_output_tokens:8192`. Put it in an agent definition
  to give it an address and a chat. See [Models](configs.md#models).
* State is written to the selected mob's storage, not the nearest arbitrary
  config folder. See [Configs](configs.md).
* At a terminal, an address alone opens the configured UI. `say -r` renders
  and streams even when stdout is not a terminal. Ordinary filters write
  markdown; `m8 render` gives any document its rendered spelling.
  * Rendered 📜, 🤖, 💭 and 📲 text is highlighted as markdown, without
    leaving anything out. Non-markdown text indented four spaces is shown as is.
    Wide lines wrap with their quote and indent carried along.
* `-v` reports progress on stderr; `-vv` reports more detail.
  * `💭` shows the opening of a thought once; `📲` shows a tool call as
    `name(argument=value,…)`. Each is one line, cut where it gets long,
    and stays the last thing said until the next. Snipped thoughts are omitted.

Every command has a page:

```bash
m8 --help                  every command, and what m8 reads
m8 send --help             one command
m8 munge --help            one tool and all its operations
```

A leading `--help` is m8's rather than any command's, so no
command has to parse it and no two answer it differently.
It is the only help option; `-h` remains an ordinary argument.
In launcher shorthand, words after the address require `--`; in explicit
`say`, the prompt is one quoted argument. A prompt beginning with `--help` is
prose rather than help.

A page you asked for is written to stdout, where it can
be paged and piped. A page handed back instead of what
you asked for goes to stderr, where it cannot become part
of a document.

## Assembling

`say` reads an addressed conversation and an optional prompt. It reads stdin
only with `-i`, appending that prose after the prompt; otherwise stdin is
untouched. It does not infer m8 documents from stdin.

```bash
m8 say :crew/devyn "Summarize this:"
m8 say -i :crew/devyn "Summarize this:" <notes.txt
m8 say --no-send :crew/cody | m8 encode openai-responses
```

With no prompt and no explicit input, an address at a terminal opens the
configured UI. By default this is riff, which submits each message with
`m8 say -r -v -i :MOB/AGENT`.

```json
{ "tui": ["m8", "riff", "m8", "say", "-r", "-v", "-i"] }
```

* `-r` renders and streams even when stdout is not a terminal.
* A document follows an address only when explicitly composed, for
  example with `say --no-send` and `send`.

## Composing

* Commands compose through stdin and stdout.
* Commands that take an address resolve it themselves.
* `say` combines address resolution, optional prompt and stdin prose,
  model execution, and chat advancement in one operation.

```bash
m8 say :crew/cody "Tell me more."
m8 say -r -i :crew/cody "Summarize this:" <notes.txt
m8 say --no-send :crew/cody | m8 encode openai-responses
m8 say --answer --unwrap :crew/devyn//job "Review that."
```

* `--no-send` emits the reference and optional submission without running or
  changing a chat.
* `--answer` selects a reply or question from this run; pair it with `--unwrap`
  for plain answer text. A provider rejection is still saved in the chat, but
  goes to stderr with a nonzero exit status instead of becoming answer text.
* `-i` explicitly adds stdin as prose. Without it stdin is untouched.
* `--no-advance`, `--new`, and `--parent` control whether a run moves a chat and
  where it starts. Address suffixes provide the same starting choices and apply
  to the final target after any `--chat` paths are appended.
* `--mob MOB --agent AGENT` selects an agent without a compact address. Both
  options are required and cannot be combined with a compact address; the agent
  name is relative to the mob and may be nested.
* `--chat PATH` appends a relative chat path to an agent or existing chat. Repeat
  it to append more segments: `--mob crew --agent devyn --chat delegated --chat job`
  targets the same chat as `:crew/devyn//delegated/job`.
* Options may precede or follow a compact address, before the prompt. Use `--`
  before a prompt that could be mistaken for an option.

* `send` runs a ledger and writes the turn without keeping it.
* `tag :MOB/AGENT` keeps a turn and points the chat at it.
  * `--no-advance` keeps the turn and moves nothing.
  * `tag :MOB/AGENT/+/TURN` points the turn's own agent/chat at that existing
    turn directly. The subchat form works too: `tag :MOB/AGENT//CHAT/+/TURN`.
* Promptless `say CHAT-` resets a chat to its authored agent; `say CHAT=` resets it
  to its parent. `say --new CHAT` and `say --parent CHAT` are the equivalent
  spellings.
* `cat` reads a document and writes block markdown by default.
  * `cat REF` reads the document the chat resolves to, or a named turn, without
    expanding its lineage or included documents. A chat without a kept turn
    reads its authored agent document. It ignores stdin.
  * `--pack` writes each record on one physical line for shell filters.
  * `--unwrap` writes generic Markdown: record values become `# VALUE`
    headings, and content is unquoted.
* `render` writes a document in the rendered spelling, and
  `render -r` writes markdown back.
* `top :MOB/AGENT` writes a file's self-reference. See [Tops](language.md#tops).

A document follows an address by being written after it:

```bash
{ m8 say --no-send :crew/cody; echo "* :brain::/local/Bonsai-8B"; } | m8 send
{ m8 top :demo/tight-docs; m8 say --no-send :crew/cody "Tidy the README."; } | m8 send
```

What `m8 :MOB/AGENT` writes ends on the 🧠 of the turn it kept.

Only the explicitly addressed chat moves. To resume it, name it again.

## Riffing

```bash
m8 riff CMD [ARGS]         an editor pinned under CMD's output
m8 :crew/cody                   at a terminal: m8 riff m8 say -r -v -i :crew/cody
m8 riff -c python3 -i -u -q    one Python, a message at a time
m8 riff -c -s 2 python3 -i -u -q    with its last error above its prompt
```

* `riff` is a conversation at a terminal, made of the command
  line rather than beside it.
* The `m8 :MOB/AGENT` shorthand checks the address before opening
  the UI, so an unknown agent or missing turn is reported before
  you write a message.

* Every message sent is a run of CMD.
  * The message is its stdin.
  * A message sent mid-run waits its turn.
  * If CMD fails without writing any stdout, its stdin is put
    back in the editor before anything typed while it ran.
    Stderr does not prevent recovery. In continuous mode,
    recovered messages are separated by newlines.
* CMD's stdout is ordinary terminal scrollback.
  * Only CMD writes there, so it scrolls, selects and copies
    as any output does.
  * riff never repaints it and keeps no copy.
* The last line CMD wrote to stderr is the status line.
  * `-s N` is N status lines, from 1 to 8: the last N it wrote,
    newest at the bottom.
  * What riff says itself takes the bottom one.
  * While CMD runs, elapsed time appears at the bottom-right of
    the status area as minutes and seconds (for example, `0:56`),
    when CMD has not written status text yet or more than one status
    line is visible.
  * A nonzero exit remains `Stopped(N) and waiting ...` until
    the next message is dispatched. A signal uses its number.
* A stderr line that leads with `::stats::` carries a panel.
  * The panel is what follows, up to a `::` or the line's end.
  * It sits at the right end of the top status line, hard
    against the text, and stays until the next one. It takes
    priority over elapsed time when only one status line is visible.
  * Anything after the `::` is a status line as usual.
  * A provider's optional `stats` command says one under `-v`:
    `::stats::✥19▇16K::` is what came out, the share the
    prompt cache held as a block, and what went in.
    See [Stats commands](providers.md#stats-commands).
* The editor is the rows under that.
  * It starts as one row and grows with the message, to at most
    half the terminal.
  * It does not shrink while a message is being written.
  * Sending makes it one row again, before CMD says anything.
  * Enter sends.
  * Ctrl-j is a new line, and so is Alt-Enter.
  * A paste keeps its lines: nothing in one sends.
  * Ctrl-d sends too, and leaves when there is nothing to send.
  * PgUp and PgDn move by the editor's height.
  * Ctrl-c interrupts a run, and leaves when nothing is running.
* `-c` is continuous: one run of CMD for every message.
  * The first message starts it, and each is a line on its
    stdin.
  * Ctrl-d with nothing to send closes its stdin.
  * CMD has to work a line at a time on a pipe, and say so as
    it goes. Python needs `-i` for the first and `-u` for the
    second; its `>>>` is on stderr, so it is the status line.
  * `-t` is `-c` with a NUL byte ending each message rather
    than a new line, for a CMD that takes messages of more
    than one line.
* CMD has no terminal.
  * It runs in a session of its own, so `/dev/tty` is not
    there to open and riff keeps the one it has.
  * Its environment is riff's as it arrived, apart from
    `COLUMNS` tracking the terminal width.
  * A tool that asks the person does it through the ledger, so
    the question is the last thing a run says and the next
    message sent is the answer. See [Asking the Person](tools.md#asking-the-person).
  * `m8 riff --detached CMD` is that half alone.

riff knows nothing about m8. `m8 riff sh -c 'cat; date'` is as
much a riff as a chat is.

### Kitty resizing

Kitty defers screen updates during window resizing by default. With riff,
this can leave the status bar wrapped or fragments in scrollback when the
resize finishes. To keep Kitty updating during the drag, add to `kitty.conf`:

```conf
resize_debounce_time 0 0
```

## Casting

`cast` replays a ledger as riff would have shown it, as an
animated SVG: a session a README can carry.

```bash
m8 say --no-send :games/zork | m8 encode | m8 cast >zork.svg
m8 say --no-send :games/zork | m8 encode | m8 cast --size 100x30 --speed 40l,🤖60w >zork.svg
```

* A small build keeps it in `m8`; the still plain-terminal
  `card` command is split out as `m8-card`. See [Building](building.md).
* Each 🙋 is typed into the editor and sent, and what follows
  arrives above it, as riff shows it.
  * Records before the first 🙋 are left out, as riff shows
    nothing until something is sent.
  * The editor grows with the message, keeping its line
    breaks, to half the terminal, then scrolls within, and
    is one row again once sent.
* `--speed` is a default, then sigils, each a number of
  milliseconds and what it is per.
  * `c` a character, `w` a word, `l` a line, `b` a block.
  * A number after that is the pause before it starts, as in
    `🙋50c1000`.
  * Unless named, 🙋 is typed at `50c` after 600 ms, and the
    rest arrive at `30l`.
    * An answer to a 🙋 starts 200 ms after it is sent, and
      anything else straight on.
* It is CSS and nothing else, so it plays wherever an image
  does.
  * It holds the last frame for 3 seconds and plays again.
  * Opened as a page of its own, holding the mouse down on
    it pauses it. As an image it cannot be pressed, so link
    the image to its raw file:
    `[![Zork](zork.svg)](https://raw.githubusercontent.com/OWNER/REPO/main/zork.svg)`.
  * The text is m8's own rendering, so it keeps m8's look.
  * Every run sits on a cell grid, so a viewer's font cannot
    push it out of line.

`card` renders a ledger as a still image of a plain terminal:

```bash
m8 say --no-send :games/zork | m8 encode | m8 card :games/zork >zork.svg
```

* Each 🙋 is shown at a `>>> ` prompt as the command that says it:
  `m8 ADDRESS -- 'MESSAGE'`.
* A message with a `'` or a line break in it, or too wide for one line,
  is a heredoc: `m8 ADDRESS <<'^^'`.
* What follows is what that command writes, so not the 🙋.
* A 🙋 at the end is left typed and unsent.
* A small build has it beside `m8` as `m8-card`.
* `--skip-snips` leaves out what a turn kept aside: thought records with a discriminator value and block,
  and the 🧠 naming where one went.
* `--size` is the terminal, `80x24` unless said.
  * A line wider than it wraps, as a terminal wraps it.
* The text is m8's own rendering, so it keeps m8's look.
* Every run sits on a cell grid, so a viewer's font cannot push it out of line.

## Encoding

```bash
m8 encode [--break NAME] [FORMAT]  a ledger, as some api sees it
m8 parse FORMAT                    that api's response, as a turn
m8 send                            run a ledger and write the turn
```

There are four:

* `m8` — the language itself, so encoding is writing it
  out and loses nothing.
* `openai-completions` — OpenAI chat completions, and the
  many servers that answer in its shape.
* `anthropic-messages` — Anthropic's messages api, which
  is where Claude answers.
* `openai-responses` — OpenAI's responses api, which is
  where Codex and a ChatGPT plan answer.

* `openai-completions` and `anthropic-messages` group consecutive
  tool calls onto one assistant message, followed by their answers.
  * A call after an answer starts another assistant turn, even without
    assistant text between the rounds.
* `openai-responses` keeps calls and outputs as separate items in ledger order.

* `m8 encode --help` is the same list, and any provider may
  name any of them.
* With no format named, `m8 encode` uses `m8`, the lossless format.
* `m8` is a format like any other here, so `encode m8` is
  how a chat becomes one flat document.

```bash
m8 say --no-send :crew/cody | m8 encode m8
m8 say --no-send :crew/cody | m8 encode m8 >full-ledger-copy.md
```

```bash
m8 say --no-send :crew/cody | m8 encode openai-completions
m8 encode openai-completions <full-ledger-copy.md >openai.json
```

`--break NAME` leaves a 🧠 naming NAME as it was written
rather than expanding it, so what comes out is the ledger
from there on.

```bash
m8 say --no-send :crew/cody | m8 encode --break cody/+/tduyxbutjb
m8 say --no-send :crew/cody | m8 encode --break cody     # the chat, without its agent
```

* NAME is what a 🧠 says: a turn, or an agent.
* It may be said more than once.
* What is written still reads as the whole ledger, because
  the 🧠 left standing names the rest.

A ledger always has an api view. An api request never has
a ledger. That asymmetry is not a gap in any one format —
a request carries what one model needs in order to answer
once, and a ledger carries what happened and what it was
allowed to do.

So encoding is total, and loses whatever the target cannot
say. That is what makes it a projection, and the ledger it
came from still holds all of it.

How much of a ledger survives is the api's own affair rather
than the codec's care, and the three wire formats differ in
a way worth setting out, because it is the argument for the
grammar rather than an accident of it.

A call is answered by what the tool said and then by how it
went — 🧾, then 🟢 or 🚫. No api carries both halves:

```
                     the saying finished   how it went
openai-completions   —                     —
openai-responses     status                —
anthropic-messages   —                     is_error
```

Two records where every wire format has one field, and each
of them keeps a different half. That is why there are three
records and not one.

Thinking divides them the same way. Chat completions has no
field a 💭 could go out in at all. The other two do, and both
want it signed: a thought carries a 🔏 — a signature under
messages, an id and its encrypted content under responses,
written as a code span because it is data and never prose —
and a 💭 with no 🔏 is dropped rather than sent, because the
api refuses an unsigned one and a thought that arrived off
some other wire has no signature to give. So a reply that
thought before it answered can be replayed and believed.

The ledger holds all of it either way, which is the point of
a projection losing things.

`m8` is the one format whose view is the whole ledger. That
is why it is in the table at all.

A request says which model and everything to ask it for,
and never whose model it was. That is why parameters live
on the 🧠 rather than in a config keyed by a name the wire
never carries.

`parse` is the other direction, and the way in rather than a
filter, so it takes stdin exactly as it arrives. `encode` is about requests,
which are ledger-shaped; a response is turn-shaped, so it is
read into the records it adds to a ledger rather than into
one. With it, the whole loop is something you can watch
happen:

```bash
m8 say --no-send :crew/cody "Say hi." \
  | m8 encode openai-responses \
  | M8_PROVIDER_url='["echo","http://127.0.0.1:8000/v1/responses"]' m8 url-provider \
  | m8 parse openai-responses
```

* `url-provider` on its own knows no provider, so the
  endpoint is said in its environment.
* A header goes the same way, as `M8_PROVIDER_header_*`.
  See [Providers](providers.md).
* Reading is incremental whether or not the provider streamed.
  * A provider that writes everything at once is a stream of one
    chunk, which is what lets streaming be something a provider
    MAY do rather than MUST.
  * Where an api has both a streamed and a whole shape — chat
    completions changes shape, not just delivery, when `stream`
    is set — the one that actually arrived is the one that is
    read.

* Parse errors name the failure, such as `InvalidResponseJson`,
  `UnknownOutputItem` or `OutputItemIdMismatch`.
* For wire capture, compose with `tee`:
  `... | tee response.sse | m8 parse openai-responses`.
  * Capture may be incomplete if a pipeline stage exits early.

## Calling

```bash
m8 call PROG [ARGS]             a program from the environment
m8 call --no-wrap PROG [ARGS]   one that writes its own records
```

`call` runs a program and writes its answer as m8.

* It is how an ordinary program becomes a tool: a 🧰
  names it, or does the same job itself.
* A whole word naming a call variable becomes whole
  arguments. See [Commands That Want Flags](tools.md#commands-that-want-flags).
* Stdin is whatever `call` was given, so a program can
  read a pipe or reach the terminal.
* What a command may not do is not a flag here: a 🛡 is
  the process a command runs inside, so it is arranged
  around `call` rather than asked about within it.

```bash
m8 secure-shield "private airgap" bash -c "ls"
```

Output is m8: what the program writes becomes a 🧾
receipt, written as it arrives rather than gathered
up, and then 🟢 or 🚫 for how it ended. Both name the
call in `M8_CALL_ID`, when there is one.

`--no-wrap` passes what the program wrote through as
records, such as a 🔗 for files it hands over, and adds
the verdict. See [Handing Over Files](language.md#handing-over-files).

`--md` writes a 📜 rather than a 🧾, for a program whose
output is markdown. A model is handed either as text.

Because the receipt streams, a tool may write more
than there is memory to hold and m8 will not hold it.
A failure keeps the *last* 8K of what the program
complained about — the end is where a program says
why — and marks it `...` when there was more.

A 🛡 expands into a command such as `m8 secure-shield`. See [Shields](shields.md).

`munge` provides the file tools as `m8 munge read`,
`write` and `scan`.

```bash
m8 munge read [--pages RANGE] [--offset N] [--limit N] PATH
m8 munge write [--old TEXT] [--new TEXT] [--pages RANGE] [--offset N] [--limit N] [--near N] PATH
m8 munge scan [--regex PATTERN] [--pages RANGE] [GLOB]
```

It is an ordinary command line: options, a word, and `--`
to end the options. A 🧰 reaches it through `m8 call`,
which is what turns a call's values into those flags.

For `read` and `write`, `--offset N` uses a zero-based line offset and
`--limit N` counts lines. They select whole pages. Without `--pages`, an
offset starts at its page and continues to EOF; a limit sets the ending page.
With `--pages`, offset can only move the start earlier, and limit can only
move the end earlier. For `write`, `--near N` adds up to N neighboring pages
to an explicit match scope (default 0); the receipt says when that margin
found the match. Read's byte cap still bounds what is returned.

A page is about 100 lines, every answer
says which pages it gave and how to ask for the next, and
nothing is ever asserted against a page. Precision lives in
the strings read out of one, so a page number that has
drifted still names the right part of the file.

What that buys is forgiveness with a receipt. A block is
matched down a ladder — indentation, then all whitespace,
then an argument whose escaping doubled in transport, then
a line number pasted on the front, then a quarter of a
block once its ends hold — and whatever was forgiven is
named in what comes back, because forgiveness nobody is
told about is how a near miss lands on the wrong code. A
block that matches twice is still refused: `pages` is how
a model says which one it meant, rather than pasting more
of the file around it.

`write` answers with its diff fenced as `diff`, which is
why a 🧰 runs it under `m8 call --md`: a terminal and
GitHub both colour it.

`scan` answers in the same terms, over the files a glob
names, with its own small regex engine — no captures, no
matching across lines, and linear time by construction
rather than by a timeout. `--page-lines` and
`--page-bytes` set the source-file page shape.

Scan has a second, distinct page coordinate: each result page
contains the complete matches from one source-file page. Adjacent
source pages are not merged, and a result group is never cut to fit
`--byte-cap`; an oversized group is returned whole. Use
`--pages` to select result pages, not the source pages
printed inside them. The cap is applied between result
pages, the first selected page is always retained, and the continuation
trailer is not counted.
