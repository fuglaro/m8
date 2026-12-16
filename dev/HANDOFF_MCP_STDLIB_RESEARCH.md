# Fresh research and plan: MCP must earn its complexity

## Immediate task and authority

The user requests a fresh run to **research and plan**, not continue implementing
small API substitutions. Start that research after reading this handoff. Do not
merely offer to begin, and do not launch a large implementation before presenting
the resulting plan and tradeoffs.

Latest user request:
> Sounds like you should handover the goal to let a new run reasarch and plan.

The decisive correction before that:
> No. I'm never going to merge in this MCP branch if it links in std.c directly.
> ABsolutely not. Feel free to read up on the README. but you are clearly missing
> the whole point of justifiable complexity in this product

Previously the user said:
> I'm happy to target std.posix...

The assistant incorrectly interpreted that as permission to keep a bespoke
std.c layer wherever convenient. **Do not repeat that interpretation.**

The user owns test execution:
> I'm running the tests don't worry. Trust me to flag if anything needs fixing there.

Do not burn the run repeatedly executing validation matrices. Research API
semantics and source; small compile-only probes can be appropriate if needed to
resolve an actual design uncertainty, but clearly distinguish probes from tests.

## Product constraints: read primary sources first

1. `README.md`, especially mission and getting started.
2. `dev/STYLE_GUIDE.md` in full.
3. `docs/why.md` for product intent.
4. `build.zig` and `src/command/url-provider.zig`.

Key doctrine:
* Small enough for a distribution to carry for thirty years.
* Nothing is a dependency that is not the toolchain.
* Size is a reading of architecture, not an afterthought.
* Keep detail local; a helper must name a real boundary, not merely help tests.
* Processes are the stated concurrency model; style guide explicitly says
  single-threaded artifacts and no Zig in-process concurrency. Current build
  and implementation may conflict with this; investigate, don't silently pick
  whichever source licenses the existing design.
* Curl is the lean default external shell tool. Stdlib HTTP/TLS is opt-in via
  `-Dno-curl-dep=true`; do not turn this into forced libcurl or stdlib TLS growth.

**Merge constraint: eliminate direct application std.c usage/dependency in this
branch.** Research a coherent Zig-stdlib-owned design (`std.Io`, `std.process`,
`std.posix`) and removal of the explicit libc-link requirement introduced for
MCP/service. Do not hide std.c behind aliases, handwritten extern declarations,
a generic POSIX compatibility layer, or per-platform copied syscall machinery.
Distinguish direct bindings / explicit link requirements from platform libc used
internally by Zig (notably macOS libSystem). Be technically precise: importing
std.posix neither statically bundles libc nor guarantees absence of libc beneath
it. If a literal requirement proves incompatible with a target or necessary
feature, explain that concrete conflict instead of declaring success by renaming.

The previous assistant acknowledged its 'refinement is done' assessment was
premature: tests and ownership fixes do not justify an oversized bespoke OS layer.
Current architecture is evidence to investigate, **not a contract to defend**.
Be willing to propose feature subtraction / narrower supported behavior where
it meaningfully reduces complexity. Make those tradeoffs explicit for the user;
do not silently remove established protocol/security behavior.

## Repository state: protect staged work

HEAD: `4be4036 Pass 4 cleanup towards stdlib`.
Latest status: all tracked changes are staged, including previous review edits
and the unrelated `.m8st8/core/providers/deepseek.json`. This staging occurred
externally. Do not unstage, reset, commit or alter the index. Leave provider file
alone. Use `git diff HEAD` / `git diff --cached`, not plain diff, for review.
This handoff is initially untracked, unless externally staged.

Current staged changes include:
* build-independent source edits under MCP/service;
* `dev/MCP_ARCHITECTURE_AUDIT.md`, RESULTS, SIZE_REPORT and older handoffs;
* `docs/mcp.md`, `docs/services.md`.

No active delegates remain. Older history is available through the previous
handoff chain; do not need to carry that whole implementation discussion.

## Current implementation and useful evidence

Read `dev/MCP_ARCHITECTURE_RESULTS.md` for current source behavior and honest
measurement boundaries. `dev/MCP_ARCHITECTURE_AUDIT.md` contains preservation
contracts and earlier design analysis, but **its architecture recommendations
are subordinate to this newly clarified product/merge requirement**.
`dev/HANDOFF_MCP_REPAIR_REVIEW.md` is an earlier checkpoint, not the new goal.

Current production C bindings are concentrated in:
* `src/command/service.zig`: Unix socket lifecycle, fd flags, peer credentials,
  filesystem metadata/endpoint security, connect waits.
* `src/command/service/process.zig`: process-global nested signal scope with
  nonblocking wake pipe, raw fork launcher, waitpid, owned process groups.
* `src/command/service/pump.zig`: bounded Batch relay plus descriptor flags /
  shutdown calls.
* `src/command/mcp/stdio.zig`: native persistent readiness loop, raw accept,
  nonblocking client/upstream reads/writes, cancellation/routing.
* `src/command/mcp/disconnect.zig`: macOS kqueue write-EOF versus Linux epoll HUP
  watcher to distinguish full disconnect from write-half EOF without idle ticks.
* `src/command/mcp/http_driver.zig`: raw-fork workers, native poll, bounded owning
  output queue, absolute deadlines, session recovery and DELETE cleanup.
* Tests in those areas also bind C; broker.zig's direct std.c calls are tests.

`build.zig`: unit tests explicitly link libc; command artifacts explicitly link
libc for mcp/service and launcher if either is not split out. These requirements
were introduced for this work and must be examined, not accepted as unavoidable.

Other project OS-facing stdlib usage (not direct std.c source):
* riff.zig: std.posix terminal control, signals, process groups and poll; several
  `std.posix.system` calls.
* converse.zig: std.posix signal handling.
* m8/highlight.zig: terminal width through std.posix.system.ioctl.
* session.zig: log open through std.posix.system.open.
These demonstrate existing project practice but require semantic investigation,
not a blind std.posix.system alias substitution for the MCP layer.

Latest tiny edit (already externally staged): two stdio nonblocking read sites
now use `std.posix.read` with WouldBlock handling and no signed-length casts.
Signal-handler reads and blocking HTTP pipes were untouched. fmt/diff checks
passed; tests deliberately left to the user for this tiny change. The previous
large validation matrix predates that final tiny read edit.

## What the preceding review established (not a justification to keep design)

Source fixes preserved:
* HTTP stdin EOF drains admitted/buffered work and output before exit.
* Stdio accept/adoption happens after consuming old poll flags, so disconnect
  releases cannot cause same-turn readiness to target replacement clients.
* Complete read-ahead server frames make the owner runnable before another OS
  edge; no periodic idle polling introduced.
* Pending client failure cancels upstream before release, including output faults.
* One adoption/cleanup owner; duplicate control newlines removed.

Socketpair seam runs the production shared loop (no listener), checking queued
server ping, coalesced call+ping, half/full close, single cancellation, late reply
discard and continued second-client operation. Terminal-read failure uses a
broken pipe write end, not an actual socket-reset reproduction. Process tests
have watchdog/cleanup. HTTP EOF and read-ahead bugs were demonstrated failing
under their prior conditions. Accept-slot reuse and output-write-failure fixes
were source-reviewed, not directly faulted in the new seam.

Do not discard bounded duplex drains, cancellation, private-ID routing,
late-response handling, whole-group shutdown, endpoint no-follow / inode /
permission / peer checks, or reserved control progress as incidental machinery.
If redesign changes one, explicitly state the feature and consequences.

## Installed Zig: investigate real APIs, not assumed gaps

Installed Zig is 0.17.1 at `/opt/homebrew/Cellar/zig/0.17.1`.
`which zig` -> `/opt/homebrew/bin/zig`.

Primary stdlib source directory:
`/opt/homebrew/Cellar/zig/0.17.1/lib/zig/std/`.

Prior research confirmed std.Io.Select is a generic function, not a `pub const`;
Batch, Group/Future and cancelable Threaded POSIX accept exist. Installed
Dispatch/Uring/Kqueue implementations have specific gaps; investigate exact
versions before recommending them. No blanket assertion 'Zig cannot do accept /
wake / signals / process waits' without source evidence.

But do not casually introduce Threaded tasks into a raw-fork parent: inherited
allocator/backend lock state matters, and the product's concurrency doctrine is
processes. Spawn/exec composition or a simpler process model may be preferable.
Select toy probes from the earlier run were not fair throughput comparisons and
must not become an argument to violate product constraints.

std.posix.read exists and retries EINTR internally; std.posix.poll exists and
also retries EINTR, potentially restarting a relative timeout. Many familiar
older std.posix APIs no longer exist in installed Zig. Read implementation, not
just signatures. Merely replacing all raw poll calls can break deadline logic.

## Desired research deliverable

Produce one focused planning document and a concise recommendation to the user:
* Map direct C operations to actual installed stdlib facilities and ownership.
* Separate straightforward migrations from architectural blockers.
* Compare a small number of coherent designs, including subtraction where useful.
* Account for signal cancellation, half/full close, process lifetime, security,
  output backpressure and session recovery without bespoke fallback schedulers.
* Identify explicit behavior/portability tradeoffs and questions requiring user
  decisions; don't invent a framework or promise libc removal by API-name swaps.
* Give bounded implementation phases, expected code/size implications as
  hypotheses, and what evidence would justify proceeding. No unmeasured wins.

Don't execute the whole plan yet. The user's latest authorization is fresh
**research and planning**. End with the recommendation and concrete choices,
not another claim that the existing branch is merge-ready.

## Existing measured evidence and environment limits

Before the latest two-read-site edit:
* Native tests: 684 pass/12 skip curl, 681 pass/15 skip stdlib, 696 total each.
* Native small mono/split-all builds and 11 offline protocol tests per config
  passed both transports.
* Service integration: 20 pass/9 bind skips of 29 for both split transports.
* Four x86_64-linux-musl mono/split curl/stdlib builds passed COMPILATION ONLY.
* Latest split-all sizes: m8 274960/275824; m8-mcp 368584/677928;
  m8-service 276696/277080 (curl/stdlib).
* MCP remains +16800/+16912 bytes over pass4; review reduced 1824/1968 bytes
  relative to the earlier repair checkpoint. No overall size-win claim.
* Named Unix/inet socket bind and process/thread inspection were denied EPERM.
  Linux runtime, idle syscall tracing, steady-state RSS/process plateau and full
  live acceptance are not established. The user is now running tests themselves.

Temporary builds/logs/probes live under `$TMPDIR/mcp-review-*` and older
`$TMPDIR/mcp-repair-*`. Use `$TMPDIR`, not `/tmp`; don't install into zig-out.

## Communication

Be concise and candid. Do not repeatedly explain why the existing architecture
is unavoidable or tell the user to settle for std.c after their explicit refusal.
Do not conflate toolchain-only stdlib calls with a homemade OS compatibility
layer. Research the product-fit design from first principles, then present a plan.
