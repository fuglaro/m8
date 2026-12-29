# m8 binary-size assessment — implementation review

## Scope and method

This is a measurement-led assessment. Preserve features and the existing unwind-table policy; do not treat source-line reduction as a size goal. Avoid interpreting standalone command binaries as the incremental cost of their command: they each carry a shared executable/runtime baseline.

Initial measurements use Zig 0.17.1, `x86_64-linux-musl`, `-Dsmall=true`, ReleaseSmall, LLD and full LTO. Artifacts were built into temporary prefixes, not installed over the project’s normal `zig-out`.

## Current artifact inventory

`zig build -Dsmall=true -Dsplit=all -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSmall` built 25 executables (the launcher plus 24 commands). The table is disk bytes, with ELF `.text` and `.rodata` bytes for rough composition. These are standalone sizes, **not command deltas**.

| Artifact | File bytes | `.text` | `.rodata` |
|---|---:|---:|---:|
| m8 | 226,464 | 156,515 | 49,616 |
| m8-agents | 255,472 | 184,785 | 50,352 |
| m8-ask-shield | 147,144 | 102,408 | 24,404 |
| m8-call | 188,544 | 138,880 | 29,336 |
| m8-card | 190,768 | 141,542 | 28,892 |
| m8-cast | 200,400 | 149,106 | 30,964 |
| m8-cat | 168,664 | 123,336 | 24,996 |
| m8-chats | 167,512 | 122,592 | 24,588 |
| m8-demo-provider | 218,280 | 141,759 | 56,192 |
| m8-encode | 323,216 | 247,575 | 55,312 |
| m8-mcp | 352,880 | 263,310 | 69,224 |
| m8-models | 221,280 | 152,431 | 48,520 |
| m8-munge | 226,208 | 175,405 | 30,468 |
| m8-parse | 291,536 | 217,705 | 53,496 |
| m8-register | 149,296 | 104,249 | 24,716 |
| m8-render | 170,576 | 123,440 | 26,804 |
| m8-riff | 167,736 | 119,440 | 27,964 |
| m8-say | 377,120 | 298,825 | 57,960 |
| m8-secure-shield | 157,360 | 110,101 | 26,924 |
| m8-send | 362,224 | 286,760 | 55,136 |
| m8-service | 251,432 | 180,747 | 50,344 |
| m8-tag | 172,928 | 127,341 | 25,252 |
| m8-top | 153,816 | 109,321 | 24,164 |
| m8-url-provider | 238,696 | 165,838 | 52,528 |
| m8-z-machine | 204,456 | 153,431 | 30,692 |

Largest standalone files are `say`, `send`, `mcp`, `encode`, and `parse`. This is a useful prioritization hint, not yet proof of where a monolithic `m8` spends its bytes. Each includes substantial shared baseline. `m8` with all commands split was 226,464 bytes in the pre-sort baseline; the ordinary small launcher was 907,584 bytes before the fixed-point cast edit and 907,192 bytes before the sort improvements described below. Splitting commands is therefore the dominant launcher-size lever already in use. It is not a total-install-size win: the pre-sort small install (m8 + m8-card + m8-z-machine) totals 1,305,432 bytes, while `-Dsplit=all` installs 25 separate files totaling 5,584,008 bytes (5.33 MiB), largely repeating the shared executable baseline. The all-split launcher itself changes by only 688 bytes when all wire formats are omitted (226,464 → 225,776), so most of that launcher baseline is general runtime/dispatch rather than the codecs.

## Native macOS comparison

A native aarch64-macos small build (no LTO, because Zig 0.17.1/LLD does not support Mach-O LTO) produced:

| Artifact | File bytes |
|---|---:|
| m8 | 864,848 |
| m8-card | 223,624 |
| m8-z-machine | 240,160 |

These are platform-specific; do not compare section-by-section with Linux ELF as if the link layouts matched. Native `m8` is about 42 KB smaller on disk than the Linux musl small launcher, while card and z-machine are about 30–36 KB larger. This makes a macOS/Linux per-artifact baseline important for future claims.

## Confirmed small code-level change

`src/command/cast.zig` now emits animation percentages and eighth-cell geometry through integer formatting instead of `f64` formatting. On the same Linux small launcher, disk size changed from 907,584 to 907,192 bytes (−392 bytes); `.text` changed 749,215 → 748,860 and `.rodata` 138,024 → 137,984. This is real but modest (about 0.04% of the file). `zig build test` and `git diff --check` passed after the change.

## Help-text ceiling experiment

All 24 command help pages emit 29,339 bytes of output; launcher `m8 --help` adds 2,925 bytes. To estimate their actual binary cost, a temporary source copy set each launcher command’s `help` pointer to null while retaining names, summaries and run functions. The stripped Linux small launcher shrank from 907,192 to 891,368 bytes: **15,824 bytes saved** (about 1.7%). No project source was changed for this experiment.

That is an upper bound for removing the command help implementation and all command help content, not an estimate of what copy-editing can save. It confirms that help is worth considering if there are redundant passages, but even deleting every command help page cannot save more than ~16 KB in this build. Shared help templates or data compression should be A/B tested: they add code and may save less than the no-help ceiling.

## Wire-format feature costs

The small build defaults to three selectable wire formats. On the default small launcher (907,192 bytes), disabling one format at a time gave:

| Format omitted | Launcher bytes | Reduction |
|---|---:|---:|
| Anthropic Messages | 893,304 | 13,888 |
| OpenAI Responses | 884,976 | 22,216 |
| OpenAI Completions | 894,152 | 13,040 |
| All three (`-Dformats=`) | 848,696 | 58,496 |

These reductions are not additive because format code shares implementation. The existing `-Dformats` option is a meaningful choice for a deployment that does not need every provider; defaulting to three formats remains a feature decision, not a size bug.

## Integrated command deltas and HTTP client tradeoff

A controlled one-command-at-a-time build used `-Dsplit=all` as the common launcher baseline (226,464 bytes) and then integrated one command while splitting the other 23 commands. This captures *that command’s cost in an otherwise command-empty launcher*, not its marginal cost in the full launcher; link-time deduplication means these deltas do not add up linearly.

| Only integrated command | Launcher bytes | Increment over all-split launcher |
|---|---:|---:|
| cast | 280,344 | +53,880 |
| send | 386,072 | +159,608 |
| mcp | 394,800 | +168,336 |
| say | 401,176 | +174,712 |

The earlier cast A/B with the other commands present measured +33,368 bytes (before the 392-byte fixed-point improvement). The 53.9 KB isolated cast cost is larger because it cannot share as much code with the other commands. This shows why the reference build must be explicit when quoting “the cost” of a command.

The existing `-Dno-curl-dep=true` option is also an important size/distribution tradeoff. It switches MCP’s HTTP transport from an external `curl` command to Zig’s stdlib HTTP client. On the default small launcher, enabling it grew the file from 907,192 to 1,230,744 bytes (**+323,552**, +35.7%); `.text` grew by 271,641 and `.rodata` by 51,912. On standalone `m8-mcp`, it grew 352,880 → 682,496 bytes (+329,616). The size cost is measurable, but the user confirms this is an intentional, already-known tradeoff; it is not a proposed change or a new discovery.

## Preserved dynamic plugins: replace the general-purpose sibling sort

The dynamic sibling behavior is valuable: only commands actually installed beside the launcher are listed, so a `-Dsplit` command that was built but omitted from a small install stays absent, and arbitrary `m8-*` plugin binaries are still discovered. The 8.7 KB “static siblings” experiment removed that behavior, so it is not a suitable default change.

The actual code-size cost was largely the general-purpose `std.mem.sort` instantiated for the tiny sibling-name list. Replacing only that sort with insertion sort preserves directory scanning, installed-file filtering, alphabetical output, child `--help` summary discovery, and arbitrary plugin support. It saves **7,160 bytes** on x86_64-musl (907,192 → 900,032) and **16,416 bytes** on native aarch64-macos (864,848 → 848,432). A comparison of native `m8 --help` output before/after was byte-identical. `zig build test` and `zig build test -Dsmall=true` passed on rerun; one initial run hit an unrelated intermittent service disconnect test, which passed on rerun.

This is an implementation-only win, with a small-count performance tradeoff: insertion sort is O(n²), but the sibling list is normally a handful of commands and sorting runs only for help. The sort helper has a unit test for lexical order. The size result is saved in the worktree.

The same pattern applied to the Z-machine story list (`src/command/z-machine/zmachine.zig`): story directories are expected to contain a short list, and sorting happens only when listing available stories. Replacing that general sort with a tested case-insensitive insertion sort reduced standalone `m8-z-machine` from 204,456 to 194,904 bytes (**−9,552 bytes**) on Linux musl and from 240,160 to 223,744 bytes on macOS. The available-story ordering contract remains case-insensitive.

A third case needed to keep O(n log n) behavior because service and filesystem lists can be larger. I introduced one shared, out-of-line generic heapsort for bytewise names and custom item comparators, then reused it for service configured/active lists, authored agents, scan paths, chats, and directory entries. The service-only heapsort A/B saved 6,960 bytes on Linux; sharing it and replacing the other remaining generic sorts saved a further 18,192 bytes in the launcher (876,136 → 857,944). The same source reduced the native macOS launcher by another 16,416 bytes (832,016 → 815,600). Tests cover generic item sorting, chat recency/tie order, and directory-name order. `zig build test` and `zig build test -Dsmall=true` pass.

At this point there are **no `std.mem.sort` calls left under `src`**. Small, help-only sibling/story lists use insertion sort; potentially larger collections use the shared O(n log n) heapsort.

Cumulative small launcher change from the pre-sort baseline is 907,192 → **857,944 bytes** on x86_64-musl (−49,248) and 864,848 → **815,600 bytes** on native macOS (−49,248). Current default small installs total **1,246,632 bytes** on x86_64-musl (`m8` 857,944 + `m8-card` 193,784 + `m8-z-machine` 194,904), down 58,800 bytes from the pre-sort 1,305,432. Native macOS totals **1,262,968 bytes** (`m8` 815,600 + `m8-card` 223,624 + `m8-z-machine` 223,744), down 65,664 bytes from 1,328,632.

## Structural trial: shared SSE line iterator

The three provider codecs had nearly identical SSE envelope loops (`data:` detection, line trimming, advancing through `api.nextLine`) with different payload/error semantics. I extracted just that envelope scan into a shared `SseLines` iterator, keeping protocol decoding in each codec. Both `zig build test` and `zig build test -Dsmall=true` passed. The matched Linux small launcher grew from 907,192 to 907,240 bytes: `.text` +46 bytes and `.rodata` unchanged. I reverted the trial; the abstraction did not pay for itself in binary size. This is exactly the kind of structure that looks duplicative in source but is already optimized efficiently enough that centralizing it can add overhead.

## Structural trial: build-known sibling help

`main.siblings` is a ~10 KB routine that scans the install directory, sorts sibling `m8-*` files and runs each unknown sibling with `--help` to discover its summary. In a temporary build I replaced that with compile-time summaries for the commands named by `-Dsplit`. Built-in split command names and summaries remain in `m8 --help`; arbitrary extra `m8-*` binaries are no longer discovered or summarized. The stripped small launcher fell from 907,192 to 898,528 bytes (**−8,664 bytes**, about 0.96%).

This is a substantial small-build lever, but not a pure implementation win: it trades away runtime discovery of arbitrary extra sibling commands. A possible architecture is to retain discovery in general builds and use the build-known list for an explicitly smaller profile/option. I have not applied this behavior change to the project.

## Cross-command code sharing

The matched symbol dump (optimized full LTO, stack tracing explicitly off to match production small) shows an important architectural tradeoff. In the full small launcher, `converse.runContinued` is one 28,960-byte routine and `converse.answerWithCapture` is 11,210 bytes. In separate `m8-say` and `m8-send` leaf binaries, `runContinued` is 47,012 and 49,154 bytes respectively, and each has a 13,948-byte `answerWithCapture`.

So say/send are not good candidates for an indiscriminate “split every big command” policy: separate roots can produce larger specialized copies, while the launcher links one shared conversation engine. The full `m8` organization already has an important code-size advantage through shared call paths. Any proposed comptime specialization of `converse` must be tested carefully because it could trade a single shared implementation for duplicated branches.

## First symbol-level finding

For symbol attribution without touching the worktree, `build.zig` and source/test trees were copied under `$TMPDIR`. The copied build disables final symbol stripping while otherwise using the same optimized small build. There is an important Zig interaction: `strip=false` also makes `builtin.strip_debug_info` false, which defaults `std.Options.allow_stack_tracing` to true. A first symbol dump therefore included ~60 KB of stack-tracing code that is **not** in production small binaries. Do not use that first dump for production attribution.

A corrected analysis copy explicitly sets `std_options.allow_stack_tracing = false`, matching the production small build’s default when debug info is stripped. Its `.text` section was 748,864 bytes versus 748,860 in the actual stripped launcher, and `.rodata` differed by only 16 bytes. The stack-trace/ELF/DWARF routines then disappeared except for a tiny disabled stub. Thus stack tracing is already disabled in this small profile; it is not an available additional 60 KB win without changing the profile or diagnostics semantics.

With the corrected symbol view, prominent actual launcher routines include `command.cast.run` (~8.3 KB), `main.siblings` (~8.9 KB), `converse.answerWithCapture` (~11.2 KB), and `command.mcp.stdio.taskSessionLoop` (~25.1 KB). The biggest named cast-specific pieces include `Cast(false).settle` (~3.9 KB), `cast.layout` (~2.6 KB), and `Track.css` (~0.7 KB), alongside anonymous generated instances. The same-source launcher that splits cast out has 27,580 fewer `.text` bytes and 5,312 fewer `.rodata` bytes in this matched analysis; the production stripped file delta was 33,368 bytes before the fixed-point edit.

All-split standalone symbols corroborate the size ranking: `converse.runContinued` (~47–49 KB) is prominent in `say`/`send`; MCP’s `stdio.taskSessionLoop` and client/http routines are prominent in `mcp`; `command.encode.run` is prominent in `encode`; `munge.scan.run` and `munge.read.list` are prominent in `munge`. These are attribution leads, not proof of waste: the routines implement core features. A 262,144-byte thread signal-stack reservation and some progress buffers also show up in symbol tables, but are BSS/runtime memory costs, not equivalent disk-size savings.

## Implementation-level conclusions so far

- The build already uses meaningful compile-time architecture: `-Dsplit` excludes entire modules, `-Dformats` removes protocol implementations, and `Cast(comptime card)` specializes the shared renderer. This is better than generic runtime switches for the small profile; preserve and extend only where a measured option exists.
- Current split defaults trade launcher size for duplicated per-process baseline. Don’t expand splitting just because an individual launcher gets smaller; weigh installation size, runtime command boundaries, and which tools a user actually needs.
- Fixed-point cast output is a real but small result. The no-help experiment puts a hard ceiling on help-only savings (~15.8 KB); copy editing can only yield part of that. Help could still be a sensible collection of small wins if repetition is real, but it cannot be the main architectural answer.
- The largest integrated routines (`converse.runContinued`, MCP task/session loops, command dispatch) implement central behavior. Their size is a prompt to look for duplicated sub-paths or cross-module coupling, not a license to flatten or remove behavior.
- The obvious shared panic/stack-trace code is already dead-stripped in the production small profile.
- No unwind-table changes are proposed.

## Next investigations

1. Audit source structure around the largest integrated routines (`converse`, MCP, codecs, command dispatch) for repeated formatting/validation/serialization paths, and only change patterns that can be A/B measured.
2. Audit command help for duplicated explanations and avoidable repeated examples; test any compacted set as a whole, since a no-help build has a measured 15.8 KB ceiling.
3. Measure a few more isolated command integrations only where they expose architecture choices (rather than inventorying every command).
4. Broaden the LTO decision matrix (ReleaseSafe/ReleaseFast, supported Linux targets, build time and memory) separately from code-structure changes. Debug LTO stays disabled due to the recorded Zig 0.17.1 musl compiler crash.
5. Later compare native macOS section attribution and disk size; native Mach-O LTO is unavailable with this toolchain.
