# MCP handoff

## Resume here — explicit handover triggered by user

* User requested **“trigger the handover”**. Resume by acknowledging restored
  context, then await/interpret full acceptance output; do not start a broad
  implementation rewrite. Most recent runner excerpt and fixes are below.
* **Index ownership update supersedes all older staging/count notes:** user or
  harness has staged the recovery/startup package. Index is now **36 files,
  18,701 insertions, 604 deletions**. Both `http_recovery_test.zig` and
  `http_spawn_test.zig` are staged additions, not untracked anymore.
* Remaining unstaged modifications: `dev/HANDOFF_MCP.md`, `service.zig`,
  `service/integration_test.py`, `tests/fixtures/mcp_http.py`, and
  `tests/mcp_http_fixture_test.py`. These include lock retry/diagnostics,
  socket-free lock stress and expected timeout-disconnect noise suppression.
  Read `git status --short` and both cached/unstaged diffs before edits.
* Assistant has not staged/reset/committed anything; preserve the newer index
  and user-owned staged `dev/debugthisledger.md` unchanged. Diff check is clean.
* Verification: latest Zig suites 654 pass/11 skip default and 651 pass/14 skip
  no-curl, each 665 total; service integration 20 pass/9 bind skips (29 total);
  HTTP fixture 8 pass after timeout-noise cleanup. Ordinary binary rebuilt after
  lock retry; last change affects Python fixture only, so needs no rebuild.
* User confirms focused macOS HTTP success after descriptor fix. Latest excerpt
  shows named-session, HTTP and resource `ok`; no final four-variant matrix
  completion line supplied. Linux runtime acceptance still outstanding.
* Next external command is `sh tests/mcp_acceptance.sh` on unrestricted macOS
  and Linux; if running already, let it finish and interpret logs. Full success
  ends `MCP acceptance matrix passed (optional resource omission, if any, noted above).`
* No delegates are running. Sandbox binds and tmux socket access remain denied;
  user has been executing live checks and sharing output. Do not claim assistant
  ran those live checks or infer full matrix conformity from partial excerpts.


## Latest runner excerpt — successful HTTP suite with expected timeout noise

* User supplied output showing named-session, HTTP end-to-end and resource
  checks each reporting `ok`, with a Python fixture BrokenPipeError traceback
  between them. Trace identifies the delayed reply in `fixture/timeout`: the
  client intentionally disconnects before the fixture's two-second sleep ends.
* Suppressed only BrokenPipeError/ConnectionResetError in that timeout branch;
  normal reply errors and unrelated timeout-handler exceptions still propagate.
  Added a socket-free test for those boundaries. All **8** fixture tests pass;
  whitespace check passes. No production code change in this cleanup.
* Excerpt does not identify the variant or include final matrix completion.
  Do not infer all four macOS variants or Linux pass. Await final acceptance
  result/log; earlier lock-fix live concurrency success is not separately reported.


## Newest checkpoint — concurrent startup lock open retry

* User's next full macOS acceptance attempt failed
  `test_concurrent_first_connectors_have_one_startup_owner` with `ServiceLockFailed`.
* Reproduced locally without binds by racing connectors that launch `/bin/sleep`
  instead of a socket server. Added targeted syscall diagnostics; observed
  `startup lock open failed: NOENT` from concurrent `openat(O_CREAT|O_NOFOLLOW)`.
  This identifies the failing operation; the underlying filesystem/kernel race
  was not independently established. Do not describe it as a proven flock bug.
* `service.zig` retries the identical no-follow open for NOENT/INTR, at most ten
  attempts with 20ms waits and interrupt checks. No lock unlink/replacement;
  ownership, regular-file, single-link checks and flock authority remain intact.
  Terminal open/chmod/flock failures and unsafe metadata retain useful diagnostics.
* Ten stress rounds × twelve connectors have no lock errors after the change.
  These deliberately never create a listener and fail launch, not live acceptance.
* Added socket-free integration stress case
  `test_concurrent_lock_creation_survives_failed_launches` (4 × 8 callers, each
  `/bin/false`), asserting launch failure rather than lock failure. It passes.
  It exercises the real race path but is not a deterministic injected-failure test.
* Full local service integration: **20 passed / 9 skipped** (29 total); live
  concurrent startup case still bind-skipped here. Zig suites: default 654/665
  passed with 11 skipped; no-curl 651/665 with 14 skipped. Ordinary build passes.
* Next action: user reruns focused concurrent-first-connectors test with rebuilt
  ordinary binary, then full macOS acceptance matrix; Linux matrix still needed.
  No external pass of the lock fix supplied yet. All new changes remain unstaged.


## Latest checkpoint — live HTTP startup fixed; user confirms focused test passes

This section supersedes older next-action and verification notes below.

* User ran acceptance outside the sandbox on macOS and reported a failure at
  the first `good("fixture/json")`: service exited before socket readiness.
  Do not infer a full matrix pass from the initial report of one failure.
* Added test-only launch stderr capture in `tests/mcp_http.py`: `/bin/sh` exec
  wrapper appends stream stderr to a private temporary file; failed calls include
  it in diagnostics with the fixture token redacted. Service behavior is unchanged.
* Captured failure was `InitializationFailed` / `UpstreamClosedDuringInitialize`.
  `http_driver.zig` lifecycle failure reporting now prints the underlying worker
  error name (not config, credentials or HTTP body) before the generic error.
* Reproduced the root cause without sockets using a fake curl executable on PATH:
  workerMain closes fd 0/1, then subprocess pipe setup reuses these descriptors;
  writing curl config fails with `BrokenPipe` before curl executes.
* Fixed workerMain to occupy fd 0/1 with `/dev/null` (O_RDWR + dup2), rather than
  closing them. Real curl-spawn offline reproduction succeeds after the fix.
* New `src/command/mcp/http_spawn_test.zig` runs a driver exchange spawning
  `/bin/cat` with piped stdin/stdout and ignored stderr. Verified red/green:
  old worker behavior fails this test; fixed behavior passes. Imported by driver.
* Latest verification: default **654 passed / 11 skipped**, no-curl **651 passed /
  14 skipped**, each **665 total**. Ordinary build and `git diff --check` pass.
* User reran `sh tests/mcp_http.sh "$PWD/zig-out/bin/m8" "$PWD/zig-out/bin/m8"`
  outside the sandbox and replied **“Works!”**. This is a user-reported focused
  macOS pass with the rebuilt ordinary binary, not a completed four-layout matrix
  or Linux runtime verification. No logs of a complete matrix were supplied.

### Remaining work / next action

* Run `sh tests/mcp_acceptance.sh` outside the sandbox on macOS again after the
  descriptor fix. It rebuilds temporary mono/split × curl/stdlib variants.
* Run the same full acceptance matrix on unrestricted Linux. Preserve truthful
  distinction between focused macOS success, fixture/unit tests and matrix results.
* Interpret runner logs and fix specific failures; avoid another broad rewrite.
* Review the unstaged recovery/startup package alongside the preserved index.
  Then reconcile latest acceptance status in plans/docs once results exist.
* Preserve staged work: index remains 34 files, 17,861 insertions, 550 deletions.
  Continuation changes remain unstaged; **both** `http_recovery_test.zig` and
  `http_spawn_test.zig` are untracked and must not be omitted when later staging.
  `dev/debugthisledger.md` is user-owned, staged and untouched. No staging,
  reset or commit requested or performed.
* No delegates remain running. Read-only review found no actionable recovery bugs;
  the startup bug required the real spawn path missing from fake-exchange tests.
* This sandbox still denies local binds and tmux socket access (`tmux -S ./.watch`
  returned Operation not permitted). User supplied external executions; do not
  claim direct unrestricted execution by the assistant.


## Resume here — user requested handover after acceptance-runner instructions

* The user asked how to run everything blocked by the sandbox. Pointed them to
  `sh tests/mcp_acceptance.sh`, the comprehensive MCP/service runner (not a
  repository-wide test-all script). No external acceptance results supplied yet.
* Run it outside the sandbox on both macOS and Linux, with Zig, Python 3, curl
  and local Unix/TCP binds available; jq includes the optional resource test.
  Bash logging: `set -o pipefail; sh tests/mcp_acceptance.sh 2>&1 | tee mcp-acceptance.log`.
* The runner preflights binds, runs both Zig suites and fixture checks, then
  monolithic/split × curl/stdlib builds with service/protocol/session/HTTP tests.
  Builds use temporary prefixes. Denied binds fail preflight, not pass acceptance.
* Next action is review of the recovery diff or interpreting the user's external
  runner log, not another broad implementation package. Live backend and platform
  results remain unverified until actually supplied/run.
* Final handover status check: original index remains 34 files, 17,861 insertions,
  550 deletions. Continuation changes are unstaged, including the untracked new
  `src/command/mcp/http_recovery_test.zig` (must not be omitted from future staging).
  `git diff --check` passes. Do not stage/reset/commit without instruction; leave
  the user-owned staged `dev/debugthisledger.md` untouched.
* No delegates are running. The latest implementation, counts and constraints
  are in the next section; historical sections below are superseded.

## Latest continuation — HTTP 404 recovery implemented

This section supersedes the prior next-task recommendation below.

* The original staged index is preserved; all continuation changes are unstaged.
  `dev/debugthisledger.md` remains untouched. No commit or staging was requested.
* Both HTTP backends distinguish session-bearing POST 404 from stateless 404 and
  other errors. The driver returns a matching failure, kills/reaps outstanding
  old-session workers and fails those calls as uncertain; no call is replayed.
* A single driver owner initializes with the original payload and no expired
  session/protocol headers, then sends a hidden initialized notification before
  dispatching later calls. Lifecycle polling forwards server-request responses
  (tested with a recovery initialization ping) while holding new calls.
* A failed recovery remains alive but unavailable, preserving queued broker
  replies and returning visible errors until explicit service restart. A newly
  created session receives best-effort DELETE if profile/barrier recovery fails.
* Broker-owned local initialize replies are a fixed snapshot. Recovery rejects
  changed protocol/capabilities rather than advertising stale metadata; capability
  comparison ignores object-key order and serverInfo changes do not invalidate it.
* New `src/command/mcp/http_recovery_test.zig` has four process-only cases:
  successful recovery/barrier/ping/metadata/no replay/old-worker result suppression,
  recovery initialize failure, initialized failure and changed-profile rejection.
  Driver coverage also checks capability comparison and status classification.
* The real HTTP fixture retires sessions and issues unique IDs; socket-free tests
  cover old-ID rejection and initialized gating. The live test queues a successful
  later call before checking recovery counters, avoiding a completion race.
* Verification: default 652 passed / 11 skipped; no-curl 649 passed / 14 skipped,
  each of 663 total. Seven HTTP fixture tests and nine protocol CLI tests pass.
  Ordinary and small split-all builds, Python compilation and diff checks pass.
* Real HTTP acceptance still explicitly skips on EPERM. No unrestricted macOS or
  Linux runtime result exists; do not claim full transport conformity.

### Next bounded work

* Review the unstaged recovery package alongside the preserved staged diff.
* Run `sh tests/mcp_acceptance.sh` on unrestricted Linux and macOS. This remains
  the main acceptance gap; do not bypass this runner's socket restrictions.
* Process-only tests do not establish actual curl/stdlib status parsing, live
  named-socket routing or DELETE behavior. The strengthened fixtures prepare those
  assertions but have not demonstrated them here.

## Current handoff — live fixtures prepared, HTTP expiry recovery next

This section supersedes the historical checkpoints below. The user asked
“what's next? handoff?” after the fixture/runner package. Acknowledge the
handoff and identify the bounded next task; do not launch another broad rewrite.

### Index and ownership

* HEAD is `b804ded`, branch `mcp`.
* Immediately before this handoff edit, **all work was staged**, including the
  new live fixtures, strict acceptance runner, docs and work plans. The user or
  harness staged these after the assistant's edits. Preserve the index.
* Only this handoff update is newly unstaged. No commit has been requested.
* `dev/debugthisledger.md` is user-owned and staged; do not edit/reset it.
* Read `git status --short` and `git diff --cached --stat` before edits. The
  staged diff is large (34 files, including the user ledger); inspect the index,
  not merely unstaged changes, when reviewing implementation.
* All delegates are finished; no tasks are running or need resumption.

### What the latest packages delivered

* `src/command/mcp/stdio.zig` has a shared initialization-handshake boundary,
  exercised with pipes: advertised capabilities, numeric/string server IDs,
  ping, URI-encoded roots, unsupported requests, retained coalesced frames and
  initialization rejection without sending `notifications/initialized`.
* `tests/mcp_protocol.py` has **9** CLI cases, including faithful flat-schema
  expansion/nested fallback and large request/response IO with concurrent stderr.
* The process-only HTTP driver fixture injects auth/expiry failures and verifies
  matching JSON-RPC errors and exactly one exchange attempt. These are simulated
  exchange errors, not actual HTTP backend status-handling evidence.
* `tests/mcp_session.py` and `tests/fixtures/mcp_session.py` prepare real named
  stdio broker assertions: one initialization, reversed duplicate numeric/string
  IDs, one reply then close, half-close vs disconnect, wrapped cancellation ID,
  late reply during a new caller with the same original ID, server requests,
  raw error envelopes/helper nonzero status and large broker request/response.
  **Live assertions have NOT run here**; only the peer self-check passes.
* HTTP fixtures add 401/403/404 cases, wrong SSE IDs, distinguishable concurrent
  results, initialization counters and actual ping-response gating. Corrected
  invalid non-JSON keepalive data in the positive SSE case to an SSE comment.
* `tests/mcp_http_fixture_test.py`: **6 socket-free tests**, using an in-memory
  HTTP handler harness. Tests statuses/header rejection, SSE, wrong IDs, ping
  success/failure, initialize/initialized and DELETE. Not backend integration.
* Live suites isolate harness/config environment and shorten Unix socket paths
  for ordinary macOS temporary directories.
* `tests/mcp_acceptance.sh`: strict unrestricted-host runner. It preflights Unix
  and loopback binds, runs both Zig suites, builds small monolithic (`-Dsplit=`)
  and split-all layouts with both HTTP backends into temporary prefixes, and
  runs service/protocol/session/HTTP suites. Optional jq resource test is noted
  if absent. No dependency installation or bind restriction bypasses.

### Actual verification

* Last noncached full runs: default **646 passed / 11 skipped**, no-curl
  **643 passed / 14 skipped**, each **657 total**. Latest reruns succeeded cached.
* Ordinary and small split-all builds passed after handshake extraction.
* Nine protocol CLI tests passed through rebuilt monolithic and split layouts;
  latest reruns passed through the existing split launcher/direct MCP binary.
* All six HTTP fixture tests and stdio peer self-check pass.
* Service CLI integration: **19 passed / 9 skipped** (28 total).
* Named stdio and real HTTP scripts explicitly skip on EPERM. The strict runner
  exits 1 at its bind preflight, correctly refusing an acceptance pass.
* Python compilation, shell syntax and owned unstaged whitespace checks pass.
* **No unrestricted macOS or Linux runtime results exist.** This runner is
  restricted aarch64 macOS with Zig 0.17.1. Cross-compilation is not runtime proof.

### Bounded next implementation task: HTTP 404 recovery without replay

Review `src/command/mcp/http.zig`, `http_driver.zig`, `stdio.zig`, the latest
transport plan and docs before changing behavior.

* The pinned 2025-03-26 transport specification says session-bearing HTTP 404
  requires a new InitializeRequest without the expired session ID.
* Current backend `checkStatus` maps non-200 statuses to `HttpStatusFailure`;
  the driver reports a request failure but retains the old session. Docs
  honestly require explicit service restart. This is a mandatory lifecycle gap,
  not an optional feature justified by the no-replay rule.
* Implement fresh-session initialization while **never resending the failed or
  uncertain tool call**. Distinguish lifecycle reinitialization from call replay.
* Decide consistent handling of other outstanding requests, stale worker replies,
  session/protocol metadata, initialized-notification ordering and failure of
  reinitialization. Keep one session owner; avoid parallel recovery storms.
* Extend process-only tests first, then real HTTP fixture expectations. The
  current fixture emits 404 for a method but does not actually retire the fixed
  session; strengthen it if asserting real lifecycle recovery.
* Watch broker EOF behavior if considering terminating the driver: queued local
  replies may be discarded by `failPending` closing all clients. This is a
  code-review concern, not a newly reproduced regression; test before relying on
  driver exit as a recovery strategy.
* Do not silently claim complete transport conformity after only error fixtures.

### Scope decision already resolved

* Re-read https://modelcontextprotocol.io/specification/2025-03-26/basic/transports.
* Client idle GET is MAY; resumption is conditional on wishing to resume.
* This profile deliberately uses POST streams for supported server requests,
  with no idle subscriptions or stream resumption. Servers requiring a standalone
  idle event stream are unsupported. Docs/plans explicitly state this limit.
* GET/resumption no longer needs an open-ended implementation package. The
  separate HTTP 404 fresh-initialization requirement remains open.

### Commands and remaining acceptance

```sh
zig build test --summary all 2>&1
zig build test -Dno-curl-dep=true --summary all 2>&1
python3 tests/mcp_http_fixture_test.py -v 2>&1
python3 tests/fixtures/mcp_session.py --self-check
python3 tests/mcp_protocol.py "$PWD/zig-out/bin/m8" -v 2>&1
# On unrestricted Linux AND macOS:
sh tests/mcp_acceptance.sh 2>&1
```

* Keep live named-socket routing/cancellation, real HTTP/DELETE/backend parsing,
  process cleanup and Linux peer/disconnect behavior unverified until run.
* Review `dev/PLAN_MCP.ms`, `dev/PLAN_MCP_PROTOCOL.md`, and
  `dev/PLAN_MCP_TRANSPORTS.md` latest sections; older progress notes are historical.
* Preserve service protocol-blindness, no fetched/vendored dependencies,
  process-based concurrency, credential secrecy and no silent call replay.

## Historical context-refresh instructions

The user explicitly requested this handoff after asking what comes next.
Continue with the next acceptance work package, without another broad rewrite.
On this restricted runner, prioritize offline session/failure/large-duplex
fixtures; do not bypass bind restrictions. Review the index before any edits.

At the latest refresh, `git status --short` shows **all prior follow-up changes
staged**, including protocol/HTTP fixes, plans, size report and
`tests/mcp_protocol.py`. This staging happened after the assistant's work; keep
it intact. The older descriptions of unstaged follow-up changes below are
historical, not the current index state. No commit has been requested.
Only this refresh addition to the handoff is newly unstaged.

For test summaries redirect stderr: `zig build test --summary all 2>&1`.
A successful tool invocation otherwise may show no output. The recorded final
suite counts are 644 passed / 11 skipped and 641 passed / 14 skipped (655 total).
No runtime checks on an unrestricted runner have occurred since those results.

Useful entry points:

* `tests/mcp_protocol.py`: seven direct-process CLI acceptance tests; run with
  an absolute monolithic/split launcher or direct `m8-mcp` binary path.
* `src/command/mcp/stdio.zig`: shared broker/session; existing named-socket test
  skips when binding is denied, and new pipe/socketpair tests do run here.
* `src/command/mcp/http_driver.zig`: process-only fake-exchange test covers
  multiplexing, timeout, cancellation forwarding, no replay and DELETE metadata.
* `tests/mcp_http.sh CLI SERVICE`: real HTTP integration, currently bind-skipped.
* `tests/mcp_resources.sh BINARY`: optional Bash/jq resource acceptance.
* `dev/PLAN_MCP_PROTOCOL.md` and `dev/PLAN_MCP_TRANSPORTS.md`: remaining matrix.

Previous delegates are finished; no tasks are running. Their reports are already
integrated into the files, so no delegate resumption is necessary.

## Protocol/transport follow-up checkpoint

The protocol/tool and transport review described below has started; its current
results are in `dev/PLAN_MCP.ms`, `dev/PLAN_MCP_PROTOCOL.md`, and
`dev/PLAN_MCP_TRANSPORTS.md`. Read these before interpreting the older service
checkpoint in this file.

* Additional fixes/tests/docs are **unstaged**; the original index is preserved.
  `build.zig` is staged at this checkpoint, unlike the older note at the end.
* Fixed reversed stdio initialization descriptors, premature close of queued
  routed/local responses, inconsistent persistent buffer allocators, idle buffered
  frames, broken upstream input handling and request-child descendant cleanup.
* HTTP adds strict visible-ASCII session IDs, ignores user curl configuration,
  and attempts bounded best-effort session DELETE on EOF/SIGINT. Protocol
  cancellation was already forwarded as a POST; new driver coverage verifies it.
* New `tests/mcp_protocol.py` supplies seven offline request/tool/process CLI
  tests, including unmodified generated connection commands through `call --no-wrap`.
* Full tests: 644 passed / 11 skipped default; 641 passed / 14 skipped no-curl
  (655 total). Ordinary, small and both split-all builds pass. Protocol CLI and
  resource shell checks pass through monolithic and split launchers.
* HTTP integration still explicitly skips on denied binds. Named-socket broker
  routing/cancellation and real HTTP/DELETE remain unverified, not passed.
* Optional idle GET/resumption remains unimplemented; supported server requests
  use POST response streams. Resolve this plan requirement before full acceptance.
* `dev/SIZE_REPORT.md` records measurements/import review. Additional session
  failure/late-response/large-duplex/schema acceptance remains in the work plans.
* No staging or commit was performed; `dev/debugthisledger.md` is untouched.

## Next useful work

* Review the follow-up diff and run named-socket/HTTP acceptance on unrestricted
  Linux and macOS rather than bypassing this runner's restrictions.
* Complete the remaining session/transport fixture matrix and reconcile optional
  GET scope explicitly; do not claim the whole MCP package is complete.

## Start here

* Read `git status` and `git diff --cached --stat` before editing.
* Read `dev/PLAN_MCP.ms`, `dev/IDEAS_MCP.md`, and `dev/STYLE_GUIDE.md`.
* Initial implementation already exists in commit `b804ded` (`mcp build pt1`).
  Do not interpret unchecked parent-plan items as absent code.
* Service follow-up implementation is complete; its detailed verification and
  remaining platform checks are in `dev/PLAN_MCP_SERVICE.md`.
* The next useful work is reviewing the existing protocol/tool and transport
  implementations against `dev/PLAN_MCP_PROTOCOL.md` and
  `dev/PLAN_MCP_TRANSPORTS.md`, then completing their acceptance checks and
  reconciling the parent plan. They have not been comprehensively reviewed in
  this service follow-up. Do not claim the whole MCP scope is finished.

## Working tree and ownership

At handoff preparation, HEAD is `b804ded` on branch `mcp`. The service follow-up
and documentation/test changes are staged but not committed. Inspect the index,
not just the unstaged diff, when reviewing them. Preserve existing staging and
any subsequent user changes; no commit has been requested.

`dev/debugthisledger.md` is user-owned, was not written or edited during this
work, and must not be reset, removed, or folded into unrelated changes.
This handoff is a separate newly created file.

## Service implementation

* `src/command/service.zig`: configuration layering, private directories,
  addressing, stable startup locks, conservative stale recovery, listing and
  native peer-based stop. Locks are `NAME/.locks/INSTANCE`; no PID files.
* `service/process.zig`: scoped signals, child-group cleanup, and a separate-
  session startup supervisor. Startup failure, timeout, interrupt or connector
  death stops the launched group. Successful readiness handoff reaps the
  supervisor and leaves the service independent of the connector.
* `service/pump.zig`: independent bounded request/response/diagnostic streams.
  EOF in one direction never truncates the other. Send preserves nonzero/signal
  status and fails on rejected input even when the child exits zero.
* `service/pump_test.zig` and `service/process_test.zig` are imported by the
  service module's tests; no build/test registry changes were necessary.
* MCP's shared `mcp/stdio.zig` broker uses `service.listenRestricted()` and its
  ownership-aware listener cleanup, also benefiting the HTTP adapter. Shutdown
  escalates for surviving descendants after the upstream group leader exits.
* Explicit launch argv replaces configured argv but retains configured env.
  A live endpoint is reused before evaluating replacement launch config.
* See `docs/services.md` and command help for lifecycle/authority details.
  Detached launch stdout/stderr are discarded, rather than keeping pipeline
  descriptors or temporary logs alive. Connector diagnostics stay on stderr.

## Verification already performed

Host: aarch64 macOS, Zig 0.17.1, restricted execution environment.

* `zig build` passed.
* `zig build test`: 639 passed, 11 skipped (650 total).
* `zig build test -Dno-curl-dep=true`: 636 passed, 14 skipped (650 total).
* Small, split-all, and no-curl split-all builds passed.
* `python3 src/command/service/integration_test.py -v`: 19 passed, 9 skipped
  (28 total), separately against monolithic and both split variants.
  Override the launcher with `M8_SERVICE_TEST_BINARY=/absolute/path/to/m8`.
* Unnamed-socket duplex/EOF tests, descriptor-flag restoration, process-group
  escalation, and detached handoff without inherited pipeline descriptors ran.
* CLI checks ran for early stdout closure, large/binary sends, concurrent stderr,
  status propagation, startup timeout, SIGINT, SIGKILL control-pipe cleanup,
  config layering, environment overrides, and directory symlink rejection.
* Command help, direct split `m8-service send`, real MCP request through
  `service send` to the offline fixture, and `tests/mcp_resources.sh` passed.
* `zig build -Dtarget=x86_64-linux-gnu` cross-compiled successfully, but the
  Linux executable was not run.
* Formatting, Python compilation, shell syntax and `git diff --check` passed.

## Remaining platform checks

This runner returns EPERM for named AF_UNIX binding. Nine CLI cases and the
shell lifecycle suite explicitly skip for that reason. Run on unrestricted
Linux and macOS runners:

```sh
zig build
python3 src/command/service/integration_test.py -v
sh tests/mcp_services.sh "$(pwd)/zig-out/bin/m8"
```

The pending cases cover real listener reuse, stale recovery, concurrent startup
ownership, socket permissions, active listing, name/instance/mob stop selection,
and native SO_PEERCRED/LOCAL_PEERPID signal delivery. These are implemented but
not runtime-verified here. Do not turn environment skips into passed checks or
attempt to bypass the runner's restrictions.

## Constraints for the next work package

* Keep service protocol-blind and MCP outside the harness/provider APIs.
* No fetched/vendored dependencies or in-process concurrency.
* Default HTTP uses curl; `-Dno-curl-dep=true` selects stdlib HTTP. Documentation
  that previously claimed MCP used stdlib HTTP in both branches was corrected.
* Preserve credentials and avoid logging them. Do not replay uncertain
  side-effecting requests automatically.
* Review existing code before expanding or replacing it. Follow each work
  package's acceptance matrix and record actual results in the parent plan.

## Build-version follow-up

After the handoff was prepared, the staged diff grew beyond 1 MB and exposed a
pre-existing build configurer limit: `Build.runAllowFail` captures at most
1,000,000 stdout bytes by default. `buildVersion()` used it for the full binary
Git diff, so even `zig build -Dsmall=true` panicked with `StreamTooLong`.

An additional **unstaged** change in `build.zig` now streams `git diff HEAD
--binary` into Wyhash using a bounded buffer. It preserves the existing hash
and clean-tree/failing-Git fallback semantics, without imposing a diff-size cap.
`zig test build.zig -lc` covers a diff over 2 MB and an empty diff. The exact
reported build command succeeded afterwards (`zig-out/bin/m8`: 793K as shown by
`ls -lh`). The ordinary `zig build test` also passed after this fix.

The staged user-owned `dev/debugthisledger.md` has trailing whitespace reported
by `git diff --cached --check`. It was intentionally left untouched. The new
build change passes the unstaged whitespace check; do not conflate user ledger
formatting with a source/build regression.
