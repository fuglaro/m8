# MCP stdio owner — continuation

## Direction and authority
- Continue autonomously until a genuine pivotal decision. No staging, commits,
  reverting, dependencies, shims, frameworks, or policy/tuning expansion.
- Read README.md and dev/STYLE_GUIDE.md. Approved std.Io.Threaded concurrency
  supersedes the style guide's old single-threaded claim.
- Full prior authority/history:
  `.m8st8/mobs/crew/.mob-space/HANDOFF_MCP_NEXT.md`.
- Keep existing refusal/stale recovery and default listener backlog. All other
  tuning/caps were explicitly deferred by user; do not reopen them.
- Latest user asks for this mini handover because chat is getting stuck.

## Current work
- `src/command/mcp/stdio.zig`: production `run` calls `taskSessionLoop`.
  One coordinator owns IDs, routing, clients and state; scoped std.Io.Select
  accept/upstream/client read/write tasks, serialized upstream writer snapshots,
  bounded queued/inflight bytes. Initialization read races typed read/interrupt;
  initialization writes retain existing wake-aware pump. Session pipe writer
  also uses existing pump.run (bounded PIPE_BUF writes), not blocking large
  writeStreamingAll. No new transport framework.
- Production listener no longer set nonblocking. Accepted typed sockets blocking.
- EOF preserves pending response; connection.waitForFullClose only pending EOF.
  Watchers use per-slot groups + bounded peer event queue and generation checks.
  **Group.cancel DOES join**, installed std/Io.zig documents await equivalence.
- Retirement shuts down both directions, clears pending after cancellation,
  retains slot until both read/write completions settle before close/reuse.
  Snapshots allocated/freed with page_allocator (NOT session arena).
- `legacySessionLoop` remains test-only (assert builtin.is_test), used by one old
  deterministic pipe-read-fault test. Normal shared-loop branch uses new owner.
  Old fork/session tests remain WIP. Do not call all migration finished.
- Added direct inline retirement/inflight typed writer test.
- New `src/mcp_stdio_owner_test.zig` (untracked, preserve!) imported in
  `src/tests.zig`. Public spawned CLI tests, real Zig fixture upstream, 2 tests.
- `src/mcp_fixture.zig`: mcp-upstream modes, EOF/invalid modes, large response,
  cancellation+late replies, marker for fullclose receipt. Earlier approved
  startup-control-closed fixture change remains; don't lose it.

## IMMEDIATE ISSUE: intermittent NEW TEST fixture ordering assumptions
- Linux validation found intermittent failures in new CLI test:
  expected first got second at line172; expected survivor got second at line207.
- Strong diagnosis from latest source inspection (NOT YET FIXED): fixture assigns
  first/second labels by upstream arrival order, but two client read tasks can
  complete in either order even though test sends sequentially. Both concurrent
  requests currently params:{} and same original id. Thus assertion expects an
  order production does not promise. Likewise survivor can arrive before cancel
  notification because independent clients are scheduled independently.
- Fix tests/fixture with explicit request identity params and deterministic
  observable barriers/marker acknowledgments; do NOT serialize production or
  weaken routing assertions. Test reversed responses by identified request, not
  assumed connect/read scheduling order. For canceled pair, wait fixture observed
  cancellation before sending survivor (marker or other explicit handshake).
  Fullclose test already waits request marker, but not cancellation marker.
  Slow pair also assumes slow arrives first; needs identity/order handshake.
- Need independently review actual owner correctness too; ordering diagnosis is
  plausible, not proven acceptance. Report initial failures honestly.
- Initialization fixture only sleeps120ms then emits init result, checks initialized
  next. It currently DOES NOT send server ping/roots/unsupported during init;
  old inline tests cover those, but strengthen real fixture proof if feasible.
- `send` helper always adds newline: the supposed unterminated test currently
  calls send(...,true), so isn't actually unterminated. Fix direct writer.

## Validation so far (not final acceptance)
- Delegate implementation ran zig build test/build repeatedly, reports passes;
  **don't repeat unbounded `zig build test`**: live tests must have independent
  process deadline. Compile-only test-compile is fine.
- Parent earlier CLI root passed105 including unrelated imports, then focused
  delegate latest 2/2 passed macDebug through runner. Needs fresh final builds.
- Linux delegate compile aarch64-linux-musl Debug+ReleaseFast passed.
  Runtime20 scheduled repeats:18passed2failed +initial Debug CLI failed.
  DebugCLI5/5, FastCLI4/5; Debugstdio-filter5/5, Faststdio-filter4/5. Failures above.
- Logs `$TMPDIR/m8-stdio-linux-compile.log`, `m8-stdio-linux-runtime.log`.
- Parent latest compile-only macDebug log `$TMPDIR/m8-stdio-owner-build-debug.log`:
  buildopts `.zig-cache/o/a5ea76337de81c131ef9e76fd91eea74/options.zig`
  testopts `.zig-cache/o/fbc4e2f6433ca817af37e7b8e3fdf115/options.zig`.
  Options/embedded launcher+fixture hashes MUST refresh after edits.
- Parent root runtime older log `m8-stdio-owner-parent-debug.log` passed105.
- One stray launcher/fixture from early test removed by parent TERM93543/93544.
  Scan again after new runtime. Test uses owner.kill cleanup, failures may leave
  child group; don't kill unrelated processes, match exact artifacts/PIDs.

## Runtime and commands
- Repo `/Users/jvl/dev/m8`, Zig0.17.1 `/opt/homebrew/bin/zig`.
- TMPDIR `/Users/jvl/dev/m8/.m8st8/mobs/crew/.mob-space/`; use it not /tmp.
- Independent15sec runner `$TMPDIR/mcp-live-test-runner` (also cached runner
  `.zig-cache/o/63207b31277750d2f9cecc58d9f938f4/mcp-live-test-runner`).
- Compile options: `zig build test-compile --verbose` (add
  `-Doptimize=ReleaseFast`; Linux `-Dtarget=aarch64-linux-musl -Dno-curl-dep=true`).
  **flag is no-curl-dep, NOT no-curl**.
- Focus compile:
  `zig test --dep build_options --dep test_options -Mroot=src/mcp_stdio_owner_test.zig -Mbuild_options=PATH/options.zig -Mtest_options=PATH/options.zig --test-filter 'mcp stdio CLI' --test-no-exec -femit-bin=$TMPDIR/mcp-stdio-owner-test`
  Add target/optimization matching generated options. For inline tests root
  src/tests.zig filter stdio (also includes CLI tests).
- Run only `$TMPDIR/mcp-live-test-runner BINARY` and capture logs; repeat5 each
  mac/Linux Debug/Fast final. Run existing focused CLI/endpoint/live regression
  roots per prior handoff after final code; general compile both platforms.
- Linux guest ssh/scp `-F ~/.lima/m8-bwrap-test/ssh.config lima-m8-bwrap-test`.
  Work `~/m8-mcp-proof`, existing `./mcp-live-test-runner`. Copy test binaries AND
  launcher/fixture at EXACT relative .zig-cache paths embedded options.zig.
  No Zig in guest. Host crosscompile static aarch64-linux-musl.

## Delegates (resumable)
- Implementation stdio only: `221d38aa70`.
- Review: `7741661ad2` (initial incorrect Group.cancel finding withdrawn;
  caught real arena snapshot accumulation, fixed).
- Fixture/new CLI root only: `740841e309` (can ask to fix ordering assumptions).
- Linux validation: `0db9bf3413` (artifacts guest and logs available).

## Remaining
- Fix/prove test ordering, deterministic cancellation and init read-ahead coverage.
- Fresh cross-platform repeated bounded validation; investigate any actual bugs.
- Review/error cleanup and caps; no new guards/skips casually (prior handoff
  lists3existing macDebug SafeAllocator stack-trace guards).
- Update dev/MCP_APPROACH.md and dev/PLAN_ROUGHOUT_MCP_CONSOLIDATION.md for this
  slice honestly, not done yet. Their current unstaged edits are previous work.
- Preserve ALL staged/unstaged edits: external staging occurs; git status first.
  No commits/staging/revert. `http_session` owner follows stdio later.
