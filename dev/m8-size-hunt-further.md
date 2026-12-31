# m8 size hunt — further runtime handoff

## Repository state

- Branch: `sizetune`; working tree was clean at handoff time.
- Latest commits: `862bfa4` (merge main), `7f83e16` (fix idle MCP stream interrupt wait), `f4513d8` (measured size-hunt wins).
- Do not reset or rewrite committed work. Preserve user changes in any subsequent pass.

## Size target and current result

Toolchain: Zig 0.17.1. Production comparison target: `x86_64-linux-musl`, `-Dsmall=true`, ReleaseSmall, full LTO + LLD. Native host: aarch64 macOS. Cross-target install prefixes must be under `$TMPDIR`.

Matched m8 launcher sizes:
- Start of the core pass, after MCP pass: 856,920 B.
- After core/runtime and codec/provider reductions: 851,120 B (−5,800 B).
- After the required idle-wait correction in `process.awaitInterrupt`: 851,160 B (+40 B versus size-only build; current runtime correctness takes priority).

Size wins were measured on the full launcher, not inferred from source repetition:
- `converse`: shared call-aside handling, control continuation, tool-answer recording, call closure, record append, common mob env, verdict tracking, shown-state update, mob path lookup, reveal hidden calls, parallel dispatch, direct answerWithCapture calls.
- `config`/provider: reuse core directory discovery for provider files and stage resolution.
- `json_object.zig`: share collision-aware recursive JSON object merge/copy between codec parameter assembly and provider inheritance.
- codec field writing and system/instruction text gathering shared across OpenAI Completions, OpenAI Responses, and Anthropic.

Useful matched checkpoints in `$TMPDIR` from the previous session include `m8-size-hunt-system-text` (851,120 B) and `m8-idle-fix-size` (851,160 B). Do not rely on those binaries as current source; rebuild before measuring.

## MCP stream idle bug — fixed, do not regress

User reported orphaned `.zig-cache/.../m8-test-launcher mcp stream` processes at 98–100% CPU. Read-only process inspection showed PPID 1 and test-launcher command lines. `http_owner_test.zig` starts these with `startHttpOwner`; normal test cleanup uses deferred `stopOwner`, but if the test runner itself is forcibly terminated, the defer cannot reap the child. Timed-out test commands in the prior work likely orphaned the newer process; the older orphan's exact launch could not be proven.

Sampling located the active waiter under `command.mcp.http_session.interruptTask -> process.awaitInterrupt`. Zig 0.17.1's threaded batch backend directly operates a *single* nonblocking read instead of waiting for readiness. An empty wake pipe returned `WouldBlock`, which `awaitInterrupt` drained/rearmed in a tight loop. The main HTTP event owner itself blocks on its event queue; the separate signal waiter was the CPU problem.

Commit `7f83e16` keeps two cancellable reads outstanding on the wake pipe so the batch backend uses its poll path, preserving task cancellation and making idle wait block. `src/command/service/tests/process_test.zig` now measures process CPU during an idle wait, verifies SIGCHLD does not finish it, and verifies SIGTERM does. Both `zig build test` and `zig build test -Dsmall=true` passed after this fix. Keep this fix even though it adds 40 B. Existing orphan processes have old mapped code; only stopping/restarting them applies the fix. Do not kill user processes without permission.

## Next size pass

Continue with symbol-guided binary honing, now past the `runContinued`, `answerWithCapture`, provider, and codec passes. Start by collecting an updated unstripped analysis build/map if feasible without leaving build edits, then inspect the next largest *linked* contributions in runtime/toolbox/config. Make a candidate only when there is concrete linked duplication or removable work; measure the complete matched production artifact. Preserve exact behavior, field order, failure/cleanup semantics, and idle waiting. Reject source-only cleanups without an artifact reduction.

Rejected candidates to avoid repeating:
- Merging `successfulToolAnswer`'s scan into answer recording grew the artifact by 24 B.
- Several output/dispatch and object-copy abstractions tied or grew the binary and were reverted.
- Combining `unanswered` filtering with environment inheritance failed delegated-storage behavior and was reverted.
- Avoiding the second LiveTool finish on success changed the error cleanup retry semantics; the semantics-preserving version grew the artifact and was reverted.
- Consolidating duplicated `callMetadataAfter` source did not change the artifact.
- A direct `posix.poll` replacement for `awaitInterrupt` was not cancellable and made the test suite hang; it was reverted in favor of the two-operation cancellable batch fix.

Use separate, matched install prefixes and rerun both test commands plus `git diff --check`. Be mindful that the MCP HTTP tests spawn long-lived children: do not let test commands time out without verifying child cleanup.


## Subsequent measured passes

### MCP JSON equality

`broker.sameValue` is shared by MCP stdio cancellation-ID checks and HTTP profile comparison. On matched `x86_64-linux-musl`, ReleaseSmall/full-LTO launcher builds: 851,160 -> 851,080 B (−80 B). Native aarch64 macOS tied at 815,600 B. The comparison avoids serializing two temporary JSON values and compares objects independent of member order. Focused tests passed for nested object order/type distinction, HTTP recovery-profile equality, and stdio cancellation framing.

### LTO matrix and current policy

Matched launcher comparisons use the same split/format choices and LLD. ReleaseSmall uses full LTO; ReleaseSafe/Fast now explicitly use `.none`, based on measured size:

| Target/profile | Full LTO | No LTO | LTO delta |
|---|---:|---:|---:|
| x86_64-linux-musl ReleaseSmall, strip/no-unwind | 851,080 B | 856,944 B | −5,864 B |
| x86_64-linux-musl ReleaseSafe, ordinary profile | 9,895,728 B | 9,806,912 B | +88,816 B |
| x86_64-linux-musl ReleaseFast, ordinary profile | 12,215,016 B | 11,965,600 B | +249,416 B |
| aarch64-linux-musl ReleaseSmall | 725,856 B | 730,024 B | −4,168 B |
| aarch64-linux-musl ReleaseSafe | 9,714,680 B | 9,572,504 B | +142,176 B |
| aarch64-linux-musl ReleaseFast | 12,719,528 B | 12,262,656 B | +456,872 B |

Thin LTO matched full-LTO file size in all three x86_64 modes tested: ReleaseSmall 851,080 B, ReleaseSafe 1,532,248 B (strip/no-unwind analysis profile), ReleaseFast 1,755,568 B (same analysis profile). A clean ReleaseSmall full-vs-thin build took about 67 s each and used about 452 vs 455 MB peak RSS. Keep full LTO for ReleaseSmall; thin showed no size or build-cost advantage. `docs/building.md` records the policy.

### Service-send call-site inlining

In `src/command/service.zig`, the `send` dispatch uses `@call(.never_inline, ...)` only for Linux x86_64. It preserves the normal inline path on other targets. Matched x86_64-linux-musl sizes with this change:

- ReleaseSmall: 851,080 -> 850,392 B (−688 B).
- ReleaseSafe: 9,806,792 -> 9,805,520 B (−1,272 B).
- ReleaseFast: 11,965,480 -> 11,964,632 B (−848 B).

Native macOS and aarch64-linux-musl tied with their respective inlined baselines. Focused service-send streaming and nested-connect tests passed. Other service subcommands were tried: individual no-inline changes varied (connect −296 B, stop −488 B, list +624 B on x86_64 ReleaseSmall), while combinations interfered; do not combine them with send without remeasurement.

Other rejected source trials: extracting shared OPTIONS/EXAMPLES help headings grew x86_64 Linux by 784 B and tied on macOS; dynamically concatenating shared URL-provider shell fragments saved only 8 B.

### Validation caveat

`zig build test-compile`, `zig build test-compile -Dsmall=true`, and `git diff --check` passed after the code/build changes. Focused MCP equality/profile/cancellation tests and both service-send tests passed. A full `zig build test` timed out earlier; process listing was unavailable afterward, so child cleanup could not be verified. Do not claim a current full-suite pass or launch another unbounded suite without a way to verify spawned-test cleanup.

Current matched ReleaseSmall x86_64-linux-musl launcher after the MCP and service-send wins: **850,392 B**.


### MCP stdio cancellation cleanup sharing

In `src/command/mcp/stdio.zig`, the `OwnerCompletion` drain switch was duplicated in `stopOwner` and `taskSessionLoop`'s defer. Extracted it as `disposeOwnerCompletion(io, completion)` and reused it at both sites, preserving the same order and cleanup actions (close accepted streams; free upstream/client write snapshots).

Matched results after the service-send call-site win:

| Target/profile | Before | After | Reduction |
|---|---:|---:|---:|
| x86_64-linux-musl ReleaseSmall | 850,392 B | 841,000 B | **9,392 B** |
| x86_64-linux-musl ReleaseSafe | 9,805,520 B | 9,726,968 B | **78,552 B** |
| x86_64-linux-musl ReleaseFast | 11,964,632 B | 11,885,544 B | **79,088 B** |
| aarch64-linux-musl ReleaseSmall | 725,856 B | 720,760 B | **5,096 B** |
| native aarch64 macOS ReleaseSmall | 815,600 B | 815,600 B | 0 B |

The matched unstripped x86_64 ReleaseSmall symbol view showed `taskSessionLoop` shrink from 0x6000 (24,576 B) to 0x3b82 (15,234 B), `stopOwner` from 0x0b92 (2,962 B) to 0x0ad0 (2,768 B), and one shared 0x8d (141 B) disposal helper.

Both test-compile variants pass. Focused tests passed for the stdio task owner, stalled writer/read retirement, pending-RPC shutdown, and coalesced cancellation framing. Full suite was not run because of the earlier timeout/process-cleanup caveat above. Current matched x86_64-linux-musl ReleaseSmall launcher after this win: **841,000 B**.


The same MCP stdio pass also tested `noinline fn frameClientInput`. It saves a further 376 B on x86_64-linux-musl ReleaseSmall (841,000 -> 840,624 B), 112 B on aarch64-linux-musl (720,760 -> 720,648 B), and ties on native macOS. ReleaseSafe/Fast x86_64 sizes tied with the cleanup-helper-only build. Focused tests passed for routed-ID framing, coalesced cancellation, cumulative receive limits, task-owner disconnect handling, and stalled I/O retirement. Current matched x86_64-linux-musl ReleaseSmall launcher after both MCP stdio wins: **840,624 B**.


### MCP client embedded-media helper

A linked-inlining trial marked `saveEmbedded` in `src/command/mcp/client.zig` noinline. It saves 328 B on x86_64-linux-musl ReleaseSmall (840,624 -> 840,296 B), 32 B on aarch64-linux-musl (720,648 -> 720,616 B), and ties on native macOS. ReleaseSafe saves 1,584 B; ReleaseFast grows 48 B. Noinline trials on `toolList`, `toolDetails`, `outputDetails`, and `projectResult` alone or combined with `saveEmbedded` were tied/growth, so only `saveEmbedded` is retained. Focused MCP tool-result and RPC error tests passed. Current matched x86_64-linux-musl ReleaseSmall launcher after all measured codegen wins in this pass: **840,296 B**.


After the MCP stdio/client changes, I reran the LTO A/Bs from the current source copy. Current matched ReleaseSmall full-LTO vs no-LTO sizes are x86_64-linux-musl 840,296 vs 850,728 B (LTO saves 10,432 B) and aarch64-linux-musl 720,616 vs 725,384 B (saves 4,768 B). Current ordinary non-small x86_64 builds still grow with full LTO: ReleaseSafe 9,806,176 vs 9,725,528 B (+80,648 B), and ReleaseFast 12,145,752 vs 11,885,736 B (+260,016 B). This confirms the ReleaseSmall-only LTO policy still fits after the latest codegen wins.


## Next handoff direction

Current matched ReleaseSmall x86_64-linux-musl launcher is 840,296 B. Full LTO is retained only for ReleaseSmall on Linux; the current-source A/Bs confirm it saves 10,432 B on x86_64 and 4,768 B on aarch64, while growing ReleaseSafe/Fast on both architectures checked.

The largest remaining named code paths in the current corrected unstripped analysis are `converse.runContinued` (~23.7 KB), `command.service.run` (~18.5 KB), `command.mcp.http_session.run` (~17.3 KB), and `command.mcp.client.runInner` (~16.1 KB); MCP stdio `taskSessionLoop` is now ~12.7 KB after cleanup sharing and the frame helper noinline trial. Continue with symbol-backed codegen trials around `converse.runContinued` first, then the HTTP/client loops only if a concrete duplicated linked path is identified. The obvious MCP/client noinline candidates and service subcommands have already been measured; do not repeat those results without a new hypothesis.

Both test-compile variants and focused tests pass. Do not claim a full test pass: a full run timed out earlier and process enumeration was unavailable. A future full-suite run needs a reliable child-cleanup/process-inspection plan before launch.


## Follow-up after the 840,296 B checkpoint

Continued symbol-guided work on the same matched production profile (`x86_64-linux-musl`, `-Dsmall=true`, `ReleaseSmall`, full LTO + LLD). New retained reductions:

- `src/command/mcp/http_session.zig`: `Owner.finished` is `noinline`; −88 B x86_64 Linux, −136 B aarch64 Linux, native aarch64 macOS tied. Unstripped analysis showed `http_session.run` shrink by ~1.2 KB while `Owner.finished` became a 0x46b helper.
- `src/command/url-provider.zig`: in the curl retry body, select the nonempty last chunk (or pending buffer) once instead of two independent last-byte checks; −88 B x86_64, −200 B aarch64, macOS tied.
- `src/command/munge/scan.zig`: `named` now shares the identical short file-size format for unavailable and binary files; −184 B x86_64, −56 B aarch64, macOS tied.
- `src/command/riff.zig`: `Riff.loop` is `noinline`; −152 B x86_64, −464 B aarch64, macOS tied. `Riff.render` and `Riff.ask` noinline trials tied and were reverted.
- `src/ledger.zig`: consolidate the duplicate canonical append/continue paths by representing the requested part as `?Part`; −16 B x86_64, −8 B aarch64, macOS tied.
- Codec response parsing in `src/codec/{openai_responses,openai_completions,anthropic_messages}.zig`: outline each whole-response parser; then share the identical whole-JSON buffering/parsing and the first-response-line discriminator in `src/codec.zig`. A Linux-x86_64-only never-inline call for Anthropic events is retained after measurement. These codec changes in aggregate reduced the launcher by 360 B x86_64 and 56 B aarch64 relative to the pre-codec-sweep build; native macOS tied.
- `src/command/mcp/stdio.zig`: shared slot/fd/generation checks for client read/write completions; −40 B x86_64, aarch64 and macOS tied.
- `src/command/mcp/broker.zig`: write the JSON-RPC `id` field once for both result and error replies; −56 B x86_64, −24 B aarch64, macOS tied.

Current matched launcher sizes after all retained wins in this follow-up: **839,072 B x86_64-linux-musl**, **719,376 B aarch64-linux-musl**, **815,600 B native aarch64 macOS**. From the 840,296 B handoff baseline this is −1,224 B x86_64 and −1,240 B aarch64.

Measured/reverted trials (do not repeat without a changed hypothesis):
- `converse.Progress.keep`, `show`, `appendCallAsides`, `closeCall`, and `recordToolAnswers` noinline: tied.
- HTTP session dispatch noinline +40 B; `Owner.start`, `failClient`, `failSession`, `dispose`, `transferError`, `closeTransfer`, `closeClient`, and `cacheProfile` outlining tied or grew. A shared transfer lookup for message/terminal events grew 80 B and was reverted.
- Service `main` noinline +368 B; service connect/send combination +344 B; stop/send combination +32 B. `privateChild`, `mobRoots`, and other tested helpers tied. Earlier service send-only conditional noinline and prior subcommand measurements remain as recorded above.
- MCP client `collectParams`, `separator`, and public `run` noinline tied/grew; previous `saveEmbedded` win remains.
- `munge.read` estimate precomputation grew 320 B; directory marker linear scan saved 8 B x86 but grew 48 B aarch64, so reverted. `renderDirectoryPage` noinline grew 72 B.
- `munge.write` `append`, `replace`, and `match` outlining grew/tied; `finish` tied.
- URL `curlResponseHead` noinline grew 8 B; `spoolFile` noinline grew 112 B.
- `Riff.render` and `Riff.ask` noinline tied.
- `ledger.walk` and `appendExpanded` noinline tied; `agent.projectWithDiagnostic` noinline tied.
- Codec SSE `events` noinline: OpenAI Completions grew 32 B; OpenAI Responses grew 56 B; Anthropic all-target noinline saved x86 but grew aarch64, so retained only as a measured Linux-x86_64 never-inline call. Shared `wholeJson` and `responseStart` helper noinline trials tied.

Both `zig build test-compile` and `zig build test-compile -Dsmall=true` passed after the latest changes. `git diff --check` and `git diff --cached --check` passed. The user confirmed tests are good; no new unbounded full-suite run was performed during this pass.

At handoff, all project changes were staged on branch `sizetune`; no commit was made. Preserve staged work. The new handoff additions may be unstaged relative to the current index. Continue with a symbol-backed pass on remaining large linked contributions (service.run, HTTP/client paths) only where a concrete duplicate is found; most obvious noinline trials are listed above.

### Subsequent trial

Retained one target-specific inlining result in `src/command/mcp/http_session.zig`: `Owner.event` is called never-inline only on Linux x86_64. It saves 16 B on x86_64-linux-musl ReleaseSmall (839,072 -> 839,056 B), and ties on aarch64-linux-musl (719,376 B) and native aarch64 macOS (815,600 B). The all-target noinline version saved 16 B x86_64 but grew aarch64 by 312 B; the conditional call avoids that regression while preserving inlining elsewhere. Current measured x86_64-linux-musl ReleaseSmall launcher: **839,056 B**.

Rejected trials:

Tracking whether `LiveReply` had emitted a bot record, replacing the `reply.said.records` scan used to detect a provider no-response, grew the x86_64-linux-musl ReleaseSmall launcher by 8 B (839,072 -> 839,080 B); reverted.

Additional measured trials, all reverted:
- `http_session.transferLoop` never-inline: +168 B x86_64 ReleaseSmall.
- `service.endpointSocket` never-inline at all four call sites: tied x86_64 and aarch64 ReleaseSmall.
- MCP client `invoke` never-inline at its two direct call sites: +40 B x86_64 ReleaseSmall.
- `converse.appendTurnRecord` noinline: tied x86_64 and aarch64 ReleaseSmall.
- `converse.contextNotifications` noinline: +136 B x86_64 ReleaseSmall.
- `http_session.Owner.readClient` never-inline at its owner-loop call: +80 B x86_64 ReleaseSmall.
- `http_session.Owner.disconnectClient` noinline: tied x86_64 and aarch64 ReleaseSmall.
- `converse.Status.call` never-inline at its three runtime call sites: tied x86_64 ReleaseSmall.

### Symbol-guided parallel batch outlining

Built an unstripped, production-profile analysis launcher and confirmed `converse.parallelBatch` was inlined into `converse.runContinued` on the current x86_64 build (no linked `parallelBatch` symbol). A never-inline call at the one parallel-batch dispatch is not beneficial on x86_64 (+160 B), but saves 408 B on aarch64-linux-musl ReleaseSmall (719,376 -> 718,968 B). Retained the call boundary only for Linux aarch64; x86_64 and macOS preserve the inline path. Matched current sizes: x86_64-linux-musl **839,056 B** (tie), aarch64-linux-musl **718,968 B** (−408 B), native aarch64 macOS **815,600 B** (tie). An unstripped arm64 symbol view now shows a separate 0x129c-byte `converse.parallelBatch` and `converse.runContinued` at 0x304c bytes.

Both test-compile variants pass after this change. No full suite run was made; this changes only the call boundary, and earlier full-suite process-cleanup caveat remains.

A second ARM-only inlining result outlines `contextNotifications` at its call site only on Linux aarch64. It saves another 8 B (718,968 -> 718,960 B) and ties x86_64-linux-musl (839,056 B) and native aarch64 macOS (815,600 B); the all-target noinline version previously grew x86_64 by 136 B. The two configured context-reminder tests passed with the targeted `zig build test -Dsmall=true -- --test-filter 'context reminder'`, and both test-compile variants pass. Current matched sizes: x86_64-linux-musl **839,056 B**, aarch64-linux-musl **718,960 B**, native macOS **815,600 B**.

A third target-specific outline retains `Owner.dispatch` as never-inline only on Linux aarch64, at its runtime owner-loop call. It saves another 8 B (718,960 -> 718,952 B); x86_64 and macOS tie at their baselines. The unguarded noinline trial had grown x86_64 by 40 B. The focused `http session` test filter and both test-compile variants pass. Current matched sizes: x86_64-linux-musl **839,056 B**, aarch64-linux-musl **718,952 B**, native macOS **815,600 B**.

Additional ARM-specific checks, reverted: `service.main` never-inline from its wrapper grew aarch64-linux-musl ReleaseSmall by 24 B; `http_session.Owner.readClient` never-inline at the owner-loop call grew aarch64 by 32 B; `Owner.start`, `Owner.failClient`, `Owner.failSession`, `Owner.transferError`, `Owner.closeTransfer`, `Owner.closeClient`, and `dispose` noinline tied; `Owner.cacheProfile` noinline grew 96 B; `Owner.expired` noinline grew 64 B. `Status.call`, `Progress.keep`, `appendCallAsides`, `closeCall`, `closeUnstarted`, `recordToolAnswers`, and `show` noinline trials all tied on aarch64. No change retained from these trials.

### MCP broker outlining

Symbol inspection showed `command.mcp.run` as a 0x1574-byte ARM function with `broker.run` inlined. Outlining the broker branch only on Linux aarch64 leaves `command.mcp.run` at 0x138 bytes and `command.mcp.broker.run` as a separate 0x1384-byte function, saving 112 B on aarch64-linux-musl ReleaseSmall (718,952 -> 718,840 B); x86_64 and macOS tie at 839,056 and 815,600 B. Outlining `client.run` too grows ARM by 56 B, outlining `stdio.run` within the broker grows 56 B, and outlining `http.run` grows 16 B, so only the outer broker boundary is retained. Both test-compile variants pass after the retained change.

Current matched launcher sizes: x86_64-linux-musl **839,056 B**, aarch64-linux-musl **718,840 B**, native macOS **815,600 B**.

### Service connect branch outlining

Unstripped ARM symbols showed `service.main` was 0x3a50 bytes with `connectCommand` inlined; after the conditional outline, `service.main` is 0x1b08 and `connectCommand` is a separate 0x1c38 symbol. Outlining just the `connect` branch at its dispatch site only on Linux aarch64 saves 1,016 B (718,840 -> 717,824 B); x86_64 and native macOS tie. Outlining the `list` branch on ARM grows 424 B, `stop` grows 496 B, `connectOrStart` within `connectCommand` grows 832 B, `connectExisting` grows 240 B, `socketPath` grows 888 B, outlining `relayFd` from `connectCommand` grows 96 B, and outlining `process.launch` from `connectOrStart` grows 840 B, so those retain the inline path. Both test-compile variants pass with the connect-only conditional call. Current matched sizes: x86_64-linux-musl **839,056 B**, aarch64-linux-musl **717,824 B**, native macOS **815,600 B**.

Outlining `process.supervise` at the service `--supervise` branch on Linux saves 136 B on x86_64 (839,056 -> 838,920 B) and 80 B on aarch64 (717,824 -> 717,744 B); macOS ties. Widening this call boundary to Linux-only therefore helps both Linux architectures. Both test-compile variants pass. Current matched sizes: x86_64-linux-musl **838,920 B**, aarch64-linux-musl **717,744 B**, native macOS **815,600 B**.

### x86_64 URL retry hint outlining trial

Outlining the inlined `Retry-After` parser only on Linux x86_64 grew the launcher by 80 B (838,920 -> 839,000 B), so it was reverted. The pure delta-seconds and HTTP-date test filters passed. Current retained sizes remain x86_64-linux-musl **838,920 B**, aarch64-linux-musl **717,744 B**, native macOS **815,600 B**.

Both `zig build test-compile` and `zig build test-compile -Dsmall=true` passed with the retained changes. `git diff --check` and `git diff --cached --check` pass. The rejected trials left no other project source modifications.

### Context handoff / next-pass direction

The user committed their prior progress as `47dab63 Hones binary size`; do not rewrite or reset it. Current branch is `sizetune`. At the latest check, the user commit is still HEAD and these changes are uncommitted/unstaged: `dev/m8-size-hunt-further.md`, `src/command/mcp.zig`, `src/command/mcp/http_session.zig`, `src/command/service.zig`, and `src/converse.zig`. Preserve them.

Latest matched ReleaseSmall/full-LTO launcher sizes: x86_64-linux-musl **838,920 B**, aarch64-linux-musl **717,744 B**, native aarch64 macOS **815,600 B**. Retained recent source boundaries:
- `src/converse.zig`: `parallelBatch` and `contextNotifications` called never-inline only on Linux aarch64.
- `src/command/mcp/http_session.zig`: `Owner.dispatch` called never-inline only on Linux aarch64; prior committed `Owner.event` x86_64-only outlining remains.
- `src/command/mcp.zig`: broker run call never-inline only on Linux aarch64.
- `src/command/service.zig`: `connectCommand` call never-inline only on Linux aarch64; `process.supervise` call never-inline on Linux x86_64 and aarch64.
These produced the measured wins recorded above. The x86_64-only `Retry-After` parser outline was +80 B and reverted.

Both test-compile variants passed after the retained source changes. Focused `http session`, `context reminder`, and URL pure date/delta test filters passed. No full suite was run; retain the earlier process-cleanup caveat and do not launch an unbounded suite without a reliable cleanup plan.

**Next pass: focus x86_64-linux-musl ReleaseSmall, the primary target; do not spend time on ARM-only noinline sweeps unless a new symbol-backed hypothesis has a clear upside.** Latest unstripped x86_64 symbol view had `converse.runContinued` ~23.7 KB, `command.mcp.http_session.run` ~15.6 KB, `command.mcp.client.runInner` ~13.3 KB, `command.url-provider.runCurl` ~12.7 KB, and `command.service.run` ~16.3 KB after `process.supervise` outlining. Existing trials around many obvious helpers are recorded above. Find a concrete duplicated linked sequence by disassembling these functions and mapping repeated blocks/callsite expansions to source; do not infer duplication from source similarity alone. User asked to keep going and avoid pausing for routine progress reports. No user input is needed to continue.

### Resume after 47dab63 — service and parser wins

The user asked to continue the full measured hunt, putting updates only in `dev/PROGRESS_UPDATES.md` and requests for user input only in `dev/CONFIRM_LATER.md`. No input was needed. Existing uncommitted work from the prior handoff was preserved.

#### Retained service call boundary

In `src/command/service.zig`, `existingSocket` now calls `connectSocket` with `@call(.never_inline, ...)` only on Linux x86_64. The unstripped current-source analysis showed `connectSocket` had been inlined into `existingSocket`; making the boundary explicit reduced the matched x86_64 ReleaseSmall launcher from 838,920 to **838,824 B** (−96 B). On ARM Linux and native aarch64 macOS the guarded inline paths tie their baselines, **717,744 B** and **815,600 B** respectively.

With the `connectSocket` boundary retained, other x86_64 service outlines were tried and reverted: `stopCommand` +368 B, `relayFd` +432 B, `connectOrStart` +920 B, and `connectExisting` +560 B. These left no project-source changes.

#### Retained shared document parser state machine

`src/m8/doc.zig` now routes the public generic `Parser.feed`/`finish` handler API through a small type-erased `ParserSink`. The state machine and block parser are no longer separately specialized for each handler type; per-handler adapters preserve `beginLocated` when available and preserve the typed union of parser and callback errors using `@errorCast` at the public boundary. No input, ordering, error, or streaming behavior was intentionally changed.

The matched launcher reductions, measured after the x86_64-only service boundary, are:

| Target/profile | Before parser | After parser | Reduction |
|---|---:|---:|---:|
| x86_64-linux-musl ReleaseSmall | 838,824 B | **828,936 B** | **9,888 B** |
| aarch64-linux-musl ReleaseSmall | 717,744 B | **710,864 B** | **6,880 B** |
| native aarch64 macOS ReleaseSmall | 815,600 B | **799,184 B** | **16,416 B** |

Fresh unstripped x86_64 symbols show one shared `m8.doc.Parser.wholeBlock` (0x5ef) and `feedSink` (0x29b), with ~0x3d per-handler feed/finish wrappers. Before the refactor, multiple `wholeBlock` specializations were linked. A native 10.5 MB document through `m8 render` took about 0.47 s both before and after, with nearly identical retired instructions (~7.0 billion); this sample showed no measurable throughput regression.

Focused `document` and `packed` test filters passed. Both `zig build test -Dsmall=true` and `zig build test` passed with the retained source changes. Both test-compile variants also passed. The host's `pgrep` could not enumerate processes (`Cannot get process list`); the successful test commands returned normally.

#### Final symbol pass and diminishing returns

The current unstripped analysis still shows the major remaining named code paths as `converse.runContinued` (~23.7 KB), `command.service.run` (~16.3 KB), `command.mcp.http_session.run` (~15.6 KB), `command.mcp.client.runInner` (~13.3 KB), and `command.url-provider.runCurl` (~12.7 KB). These paths and their obvious helpers have already received the documented outlining/duplication trials. Read-only reviews of converse/MCP and config/ledger/agent/toolbox/codec did not identify a new linked duplicate. Suggestions to outline `service.exchange.relayOutput` and `drain` were rejected because the current symbol file already shows one standalone helper for each, used at both stream callsites.

At this point the concrete candidate queue is exhausted: dominant functions implement distinct behavior, the most plausible duplicated parser specialization has been removed, and the other current outlines mostly tie or grow. Further broad noinline sweeps would be low-signal and are considered diminishing returns. Current matched ReleaseSmall launcher sizes: **828,936 B** x86_64-linux-musl, **710,864 B** aarch64-linux-musl, **799,184 B** native aarch64 macOS. No commit was made.
