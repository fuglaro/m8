
![m8 agent harness](docs/m8-banner.jpeg)

## Under a meg, built the shell way

m8 embeds agents into the shell, rather than slapping them on top.

With commands that do one thing well, pipes that pull them together,
and stdio streams all using the same grammar.

They compose into a minimalistic TUI,
complete with full ledger markdown rendering,
streaming the conversation straight into your own terminal scrollback,
so it's as fast as the terminal itself.

Jumping in and out of the TUI is instant and seamless
so there is no need for a separate command mode to learn,
the terminal is the terminal,
and nothing separates you from the power of the shell.

The ledger, agent definitions, wire messages, tool configuration,
safety shields, terminal highlighting, and session storage,
all speak the same Markdown. So you can `cat` them, `grep` them,
`cp` them, `vim` them, or even give them to your agents.

m8 is the agent harness which is truly at home in the shell.

## As timeless as Z-Machine

It can run any chat-based process - from frontier LLMs to 1960s ELIZA,
and even the Zork text adventure game on the Z-machine.

Here's a session replay with a Qwen 4 agent with its own Zork Z-Machine subagent:

*[Agent](docs/examples/coop/zork-player.md)
/[Ledger](docs/examples/coop/zork-player+.md)
/[Replay](docs/examples/coop/zork-player.svg)*
 ~&~ Sub-Agent-Zork:*[Agent](docs/examples/coop/zork.md)
/[Ledger](docs/examples/coop/zork+.md)
/[Replay](docs/examples/coop/zork.svg)*
[![Zork Player](docs/examples/coop/zork-player.svg)](https://raw.githubusercontent.com/fuglaro/m8/main/docs/examples/coop/zork-player.svg)

The above was created with `m8 cast`, which renders a session ledger
as an animated SVG in the style of the TUI,
demoing what can be done with an agentic harness which truly embraces the shell:
```bash
m8 cat :games/zork-player | m8 encode | m8 cast --size 90x40 \
  > docs/examples/coop/zork-player.svg
```

----

## What it is


* **One format does four jobs.**
  * An agent definition, a transcript, the wire format and the tool protocol
    are all one grammar.
  * So any of them can be written, piped, diffed or edited by hand.
* **The ledger is the truth.**
  * Records keep the order they happened in, and nothing is dropped.
  * Every api is a projection of it. Reordering, combining and forgetting are
    things a projection does, never something done to the ledger.
* **Turns are files, and chats reference them.**
  * A chat folder holds immutable turns naming their parent with a movable
    pointer into them, similar to Git's objects and refs but for conversations.
* **Tools are filters.**
  * A tool reads m8 and writes m8, and talks to the person through the ledger.
  * So it stays in the pipeline even while it is interactive.

It is fiercely opinionated about form so that it can hold no opinion at all
about model, prompt, tool or agent structure. Those are the operator's, in files
that are easy to write, generate and share.

## The mission

* The conversation is the artifact.
  * Files you own, in one grammar.
* The ledger is the truth.
  * Anything letting it say what did not happen is a bug, not a gap.
* Opinionated on form, and nothing else.
  * Capability by composition, never a plugin api.
* Sugar at the surface, and only there.
* Small enough for a distribution to carry for thirty years.

[Why m8](docs/why.md) is the argument, and the field it joins.

## Getting started

Building requires only Zig and standard system tools. No dependencies are fetched.

```bash
zig build -Dsmall=true
export PATH=$PWD/zig-out/bin:$PATH
```

A first agent, with no network or key, on the demo provider:

```bash
c=${XDG_CONFIG_HOME:-~/.config}/m8st8
mkdir -p $c/core/providers $c/mobs/demo
cp .m8st8/core/providers/demo.json $c/core/providers/
echo '* :brain::/demo/eliza' >$c/mobs/demo/eliza.md

m8 :demo/eliza -- "I am not sleeping well."
```

* `eliza` is Weizenbaum's doctor of 1966, played from the ledger.
* For a real model, [Providers](docs/providers.md) sets up oMLX, Anthropic and a
  ChatGPT plan.
* `m8 --help` lists every command, and `m8 COMMAND --help` explains one.

## Build options

`zig build -Doutput-margin=2` reserves two extra columns of breathing room
for tool output, in addition to framing and literal indentation. Use `0` to
disable the extra margin. Known widths passed to tools through `COLUMNS`
never shrink below 20 columns.

## Tests

Run `zig build test` for the full Zig suite, including live local transport checks.
See [Building: Tests](docs/building.md#tests) for prerequisites and build options.

## A short tour

An address names an agent's chat, and saying something to it moves the chat on:

```bash
m8 :crew/cody -- "Tell me about the Riemann Sphere."
m8 :crew/cody --- "And in one sentence?"          # just the reply on stdout
m8 :crew/cody//aside -- "And the Möbius strip?"     # a subchat, forked
```

Each turn it keeps is a markdown file:

```bash
cat .m8st8/mobs/crew/.chats/cody/+/tduyxbutjb.md
```
```
* :brain::crew/cody

* :raising_hand::
  > Tell me about the Riemann Sphere.

* :robot::
  > The Riemann Sphere is a ...
```

The same thing is a pipeline, and each step can be had on its own:

```bash
m8 say --no-send :crew/cody hi | m8 send | m8 tag :crew/cody  # what m8 say :crew/cody hi does
m8 say --no-send :crew/cody | m8 encode openai-responses      # the request a model would see
m8 say --answer --unwrap :crew/devyn//job "Review that."      # reply text
```

An address alone at a terminal opens `riff`, an editor pinned under the
conversation:

```>>> m8 :crew/devyn```
*[Agent](docs/examples/haiku/devyn.md)/[Ledger](docs/examples/haiku/devyn+.md)*
[![Haiku Making](docs/examples/haiku/devyn-riff.svg)](https://raw.githubusercontent.com/fuglaro/m8/main/docs/examples/haiku/devyn-riff.svg)

An agent is a file in the same grammar. This one cannot widen what it may do,
whatever it includes or is told:

```m8
▐ 🧠:demo/shields

▐ 🛡️:jail

▐ 🧠:demo/helpers

▐ 🧠:/local/Ternary-Bonsai-8B-mlx-2bit,max_output_tokens:8192
```

> * :brain::demo/shields
>
> * :shield::jail
>
> * :brain::demo/helpers
>
> * :brain::/local/Ternary-Bonsai-8B-mlx-2bit,max_output_tokens:8192

* `demo/shields` defines `jail`, and the bare 🛡 activates it for toolboxes defined after it.
* `demo/helpers` brings whatever tools it defines, and all of them run jailed.
* The model named last is the one that answers.

`m8 :games/zork` plays a 1979 Infocom story file through the same ledger as any
model. The chat is the save file, and forking it forks the world.

## Where things are

* [Why m8](docs/why.md) — what it is for, and what others have already proved.
* [Commands](docs/commands.md) — addresses, composing, riff, casting, encoding, calling.
* [The language](docs/language.md) — records, sigils, tops and types, enough to
  write a parser from.
* [Tools](docs/tools.md) — how a call reaches a program, and how a tool asks the
  person.
* [Shields](docs/shields.md) — what a tool runs inside, and why it cannot widen.
* [Configs](docs/configs.md) — layers, mobs, chats, models and the environment.
* [Local services](docs/services.md) — protocol-blind byte streams, startup and process lifetime.
* [MCP](docs/mcp.md) — one-shot clients, multiplexed stdio and Streamable HTTP
  service adapters, configuration, generated tool wrappers and known limits.
* [MCP resource example](docs/examples/mcp-resource.md) — compose a resource reader from requests.
* [Providers](docs/providers.md) — what a provider is, uploads, stats, and
  setting up real models.
* [Building](docs/building.md) — split commands, wire formats and the url
  transport, chosen at build time.
* [src/zmachine/README.md](src/zmachine/README.md) — the seam between a
  virtual machine and a provider.
* [dev/STYLE_GUIDE.md](dev/STYLE_GUIDE.md) — how the code and docs are written.

## Extra Details

‼️ Pre-release: open for comment, and still settling / [Style Guide here](dev/STYLE_GUIDE.md) ‼️

*[Agent Definition](docs/examples/haiku/devyn.md)/[Full Ledger](docs/examples/haiku/devyn+.md)*
[![Haiku Making](docs/examples/haiku/devyn.svg)](https://raw.githubusercontent.com/fuglaro/m8/main/docs/examples/haiku/devyn.svg)

