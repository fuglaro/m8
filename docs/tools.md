# Tools

A tool is a program that reads m8 and writes m8. This is how a call reaches
one, how a tool asks the person something, and how a definition fixes its
defaults. What a tool may not do is [Shields](shields.md).

## Carrying the Call

What a call said reaches its tool in the environment,
and nowhere else. A tool written as an argv is the words
it was written as, one written as a fenced block is the
script it was written as, and m8 hands either to its
command unchanged.

A tool's command answers in m8, and how is the
definition's business.

* `m8 call` turns an ordinary program's output into a 🧾
  and a verdict.
* A command that writes m8 itself is named directly.
* m8 keeps no note of which is which. It reads what came
  back, retaining allowed tool records even without a verdict.
  If no explicit verdict names the call, m8 supplies 🟢 for
  exit status zero or 🚫 for a nonzero exit or interruption.
* For a single tool call, its allowed records are displayed as
  they arrive. Multi-call responses are displayed after completion.

```m8
▐ 🏃:bash
│ `m8` `call` `bash` `-e` `-c`

▐ 🧰:search
│ │ Look for something.
│
│ ```bash
│ grep -r "$__pattern__" .
│ ```
│ * `pattern` **string**
│   what to look for
```

> * :runner::bash
>   > `m8` `call` `bash` `-e` `-c`
>
> * :toolbox::search
>   > > Look for something.
>   >
>   > ```bash
>   > grep -r "$__pattern__" .
>   > ```
>   > * `pattern` **string**
>   >   what to look for

What a tool is handed:

* `__<NAME>__` per scalar, preserving the argument's
  original capitalization, when it is a portable identifier.
* `____`, always, carrying the whole call as JSON.
  Anything nested, dotted or arrayed has no scalar env
  spelling and lives here instead.
* `M8_CALL_ID`, which call this is.
* `M8_EXCLAMATION_1` and up, what the person answered the call. See
  [Asking the Person](#asking-the-person).

`M8_CHAT`, when present, is the canonical address of the chat explicitly
addressed by `m8 say`, or named by a leading chat reference in `m8 send`,
including the leading `:` (for example `:demo/mathy//job`). A tool can use it
to act on or archive the chat it was called from. It is absent for `say`
addressed to a turn or model, or for `send` whose input does not identify a
chat. Each command boundary sets or clears it from that command's own target,
so a nested unaddressed command does not inherit an outer chat and a nested
`say` names its own chat.

A tool may ask the active run to fork its context by writing a bare brain
record in its response:

```m8
* :brain:://new
```

`//new` starts the next model request from the chat's authored agent;
`//parent` starts from the addressed chat's parent head. These are transient
control records, not ledger entries or tool receipts. The request is deferred
until every tool in that model response's batch has succeeded. When multiple
controls are returned, the last one in the batch determines the base; ordinary
records following a control in that same tool response are carried into the
fresh context, but its 🟢/🚫 verdict is not. If any call fails, the run keeps
and returns the ordinary history—including calls and verdicts—and does not
change context. A successful request begins a fresh ledger lineage at the
selected base. The control itself is consumed, but ordinary records from the
tool response remain in the old lineage and display; records after the boundary
are also copied into the new context as its seed. On a successful live boundary,
`send` streams the consumed control followed by its resolved base brain and the
handoff seed. `tag` recognizes that sequence, keeps the preceding history as
its own immutable turn, and keeps following records as a fresh lineage. Failed
batches emit no boundary, so old history remains one turn. If the run is later
read from its ledger, stored `//new` and `//parent` brain records are ordinary
historical records and never replay a control. `say` does not emit this pipeline
boundary; its own keeper already handles the fresh lineage. The run must have
an active chat (`M8_CHAT`) to resolve either control; otherwise it reports
`NothingToReset`.

When `m8 say --no-advance` is used, this fresh context does not move the chat
pointer. It still refreshes the active base for the rest of the run.

An inherited `__<NAME>__` environment variable is available
as a fallback when the call does not supply that argument.

An argument that was not supplied is unset rather than
empty, which is the whole of what optional means to
whatever reads it. A required one that is missing is
refused before a command is built at all.

### Commands That Want Flags

A shell reads its environment. `curl` and `git` do not,
and turning variables back into flags for them is a
command's own business rather than the framework's.
`m8 call` is the one m8 ships for it.

```m8
▐ 🧰:bash
│ │ Run a bash command.
│
│ `m8` `call` `bash` `-euo` `pipefail` `{{command|-c}}`
│ * `command` **string**
│   The bash command to run.
```

> * :toolbox::bash
>   > > Run a bash command.
>   >
>   > `m8` `call` `bash` `-euo` `pipefail` `{{command|-c}}`
>   > * `command` **string**
>   >   The bash command to run.

Given `__command__=echo hi`:

```
{{command}}       --command "echo hi"
{{command|-c}}    -c "echo hi"
{{command|}}      "echo hi"
{{deep?--deep}}   --deep, when the value is exactly true
{{}}              -- followed by the whole call as JSON
{{|}}             the whole call as JSON, without a flag
{{[files]}}       --files "a.txt" --files "two words.txt"
{{[files]|-f}}    -f "a.txt" -f "two words.txt"
{{[files]|}}      "a.txt" "two words.txt"
```

The flag a bare placeholder carries is the argument's
own name, preserving its spelling. An empty name is the
whole call: `{{}}` gives it the `--` flag, while `{{|}}`
injects it directly.

The list examples use `files = ["a.txt", "two words.txt"]`.
Brackets read a top-level array from the whole-call JSON in `____`,
repeating the flag for each item, or emitting positional arguments
when the flag is empty. Missing and empty lists emit nothing.
Items may be strings, numbers or booleans; other items and non-array
values are errors. Each item stays one argument, including empty
strings, and its contents are never expanded again.

A placeholder is a whole argument and is never spliced
into a larger one, so a value cannot become syntax in
what runs. Only an explicit `m8 call` expands one; the
harness passes every other command as written, and a shield
reads what it was told from its environment.

* An unset variable leaves nothing behind. An empty one
  is a value a command was given, and is passed as an
  empty argument.
* `?` requires a boolean: `true` emits the flag, `false`
  emits nothing, and anything else is an error naming
  what arrived, because a call that looked like it
  succeeded while ignoring what was asked is worse than
  one that failed.
* Only a whole argv word shaped as `{{name}}` is looked at,
  so values are never spliced into larger words. Other brace
  expressions survive — `m8 call awk '{{print $1}}' f` runs
  the awk program it was handed.

None of this is privileged. An argv is passed on as it
was written, so a toolbox naming some other expander
works the same way, and deleting `call` leaves the
framework whole.

### Definition variables

A tool definition can supply fixed environment values without
putting them on the definition header. Each value gets its own
blockless header, and a final bare header offers the tool:

```m8
▐ 🧰:read
│ │ Read a file or directory.
│
│ `m8` `call` `m8` `munge` `read` `{{page_lines|--page-lines}}` `--` `{{path|}}`
│ * `path` **string**

▐ 🧰:read page_lines 100
▐ 🧰:read
```

> * :toolbox::read
>   > > Read a file or directory.
>   >
>   > `m8` `call` `m8` `munge` `read` `{{page_lines|--page-lines}}` `--` `{{path|}}`
>   > * `path` **string**
>
> * :toolbox::read page_lines 100
> * :toolbox::read

Definition variables and call parameters share the `__name__`
environment convention. Definitions are written with logical names,
for example `read page_lines 100` or `sandbox byte_cap 20000`. Several
ledger values for the same name are joined with a space, in ledger order.
Shields use the same convention, so their definition values participate in
that merge.

When a tool declares a property with the same name as a definition variable,
the ledger owns that parameter: it is omitted from the model-facing schema,
and any value the model sends for it is discarded. The ledger values still
reach the tool through the normal environment variable. This lets a ledger
(or inherited ledger context) fix parameters without relying on the model to
respect an instruction.

* Content defines, a variable header configures, and a bare header offers.
  * The three stay apart, so a definition with several defaults still reads.
  * A defining header cannot also carry a variable.
* Several variable headers may be written.
* A variable reaches a command the way a call's own values do: in the
  environment, and as flags wherever the command line names it.

### Asking the Person

A tool that needs something from the person asks through
the ledger, so the question and its answer are part of the
conversation.

```m8
▐ 📲:deploy,c1
│ * target `"prod"`

▐ ❓:tool,c1
│ deploy to prod?

▐ ❗:tool,c1
│     yes

▐ 🧾:c1
│     deployed
▐ 🟢:c1
```

> * :calling::deploy,c1
>   > * target `"prod"`
>
> * :question::tool,c1
>   > deploy to prod?
>
> * :exclamation::tool,c1
>   >     yes
>
> * :receipt::c1
>   >     deployed
> * :green_circle::c1

* A tool asks by ending in a particular way.
  * Exit status 75.
  * Nothing on stdout.
  * A stderr that opens `QUESTION:tool:`, with the question
    after it.
* A shield asks the same way, under its own name.
  * `QUESTION:shield_ask:` is `🛡️ask` asking.
  * Every shield receives one names argument before the command it wraps.
    It defaults to the shield's identity (`ask` here); activation names
    replace that default. `ask-shield` makes it safe for question/answer IDs.
  * `ask-shield` puts **run this?** [yes/no] above the command,
    which it shows as an inline code span.
* The ❓ says who asked and of which call: `❓tool,c1`.
  * Its content is rendered as Markdown.
* The run stops on the ❓.
  * Calls the model made alongside it are written down
    first, unanswered.
  * No model is told anything: the call is still owed.
* Whatever is said next is the ❗, to whoever asked.
  * Its content is indented and rendered literally, like a 🧾.
  * It takes the place of a 🙋 whenever a ledger ends in a ❓.
  * Whoever says it is who answered. A person, a script
    and another agent are all the same to m8.
* The call is then run again, from the start.
  * A tool is safe to repeat up to the point it asks.
  * The owed calls follow it, and then the model.
* A tool asks as many times as it needs.
  * Each run is handed every answer so far.
  * A tool and the shields it stands inside each ask their
    own, and each finds only what was said to it.
  * Questions are asked in the same order every run, which
    is what makes the second answer the second question's.
* Exit status 75 without a question, once answered, is the
  tool saying no.
  * Its result is written as any failure is.
  * Calls made alongside it lean on each other, so the ones
    still owed are not run. Each is closed with a 🚫 saying
    another was refused.
  * The conversation goes to the person, not the model, so
    a refusal is followed by what to do instead.

What the person answered is in the call's environment:

```
M8_EXCLAMATION_1          the tool's first answer
M8_EXCLAMATION_2          its second
M8_EXCLAMATION_1_ask      a shield's first
```

* The tool and every shield around it are handed the same
  ones.
  * None set is nothing answered yet.
  * They are made from the ledger every run, so the ledger
    is the only place an answer lives.
* An answer has to fit in an environment.
  * One too long for it is a call that fails to start.
* A run of `m8` starts with none.
  * It drops any it was handed, so an agent run by a tool
    never takes that tool's answers as its own.

```bash
[ -n "${M8_EXCLAMATION_1+x}" ] || { echo "QUESTION:tool: deploy to prod?" >&2; exit 75; }
```

## Context notifications

An agent definition can configure a one-time context reminder with a bare brain
record:

```m8
* :brain:://context>50:[harness] Context is large; prepare handoff soon.
```

The decimal threshold is in thousands of tokens, and triggers only when the
last provider-reported input usage is strictly greater than it (here, 50,000).
After a completed tool batch, if the model will continue, m8 checks that exact
usage from the provider response that requested the batch. An identical user
header in the expanded ledger suppresses another reminder; the directive itself
does not. Otherwise m8 appends and displays a raising-hand record whose header
is exactly the text after the colon (including `[harness]`, if present), before
the next model request. There is no estimate,
usage is not carried across requests, and a final model reply, a tool question,
or a stopping refusal does not trigger a reminder. A reminder never restarts or
otherwise changes context. The directive remains in the active configuration
but is not expanded as an agent reference or selected as a model.

The directive can be written anywhere records can be authored, including an
agent definition, input ledger, or tool output. A malformed `//context...`
spelling is not a directive; it is handled like an ordinary brain reference
and may therefore report a missing agent.
