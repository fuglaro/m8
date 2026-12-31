# Size hunt progress

- Resumed from `dev/m8-size-hunt-further.md`; preserved all existing user changes.
- Fresh matched primary build confirms the current x86_64-linux-musl ReleaseSmall launcher at 838,920 B.
- Both `zig build test-compile` variants passed. User confirms tests pass.
- Continuing with measured, symbol/source-guided candidates. Full-suite tests will be run after retained changes; no destructive cleanup or reset.
- Audited `service.exchange` `relayOutput` and `drain` outlining suggestions. Existing matched unstripped x86_64 symbols already show single standalone functions (`relayOutput` 0xb2 bytes, `drain` 0x166 bytes) used by both streams, so there is no duplicated inlined body to remove; no change made.
- Read-only review of `converse.runContinued`, MCP HTTP session, and MCP client found no new substantive duplicate beyond previously measured/rejected cases. Continuing outside those saturated paths.
- Built a fresh unstripped, production-profile x86_64 analysis copy (source + current uncommitted changes). Largest named code still matches the handoff scale: `converse.runContinued` 23,697 B, `service.run` 16,315 B, HTTP session `run` 15,625 B, MCP client `runInner` 13,281 B, URL `runCurl` 12,700 B. The biggest areas have already had their concrete helper/outline hypotheses tested; no additional semantics-preserving duplicate emerged from this symbol pass.
- The configured `zig build test -Dsmall=true` suite passed; the separate `pgrep` check is unavailable on this macOS host (`Cannot get process list`), so I have not claimed external child enumeration.
- New measured Linux-x86_64 service pass: outlining `connectSocket` only at `existingSocket` saves 96 B (838,920 → 838,824 B). ARM Linux and native macOS tie exactly at 717,744 B and 815,600 B with their inline paths, so the x86_64-only boundary is retained. The function had been inlined into `existingSocket` in the unstripped symbol view.
- Rejected with the connectSocket outline present: Linux-x86_64 `stopCommand` noinline +368 B; `relayFd` noinline +432 B; `connectOrStart` noinline +920 B; `connectExisting` noinline +560 B. All trials were reverted. Both test-compile variants and the focused service suite passed with the retained change. The full small suite passed before this latest call-boundary change and will be rerun before finalization.
- Retained the parser type-erased callback sink after matched tests and measurement. New launcher sizes are **828,936 B** x86_64-linux-musl (−9,888 B from the service-boundary baseline), **710,864 B** aarch64-linux-musl (−6,880 B), and **799,184 B** native aarch64 macOS (−16,416 B). The unstripped build now has one shared `m8.doc.Parser.wholeBlock` (0x5ef) and `feedSink` (0x29b), with small per-handler feed/finish wrappers (~0x3d), instead of multiple handler-specialized parser bodies.
- Checked parser runtime on a 10.5 MB document with native `m8 render`: before/after both took ~0.47 s and retired ~7.0 billion instructions; observed variance was noise-level. Focused `document` and `packed` filters passed, as did both full suites (`zig build test -Dsmall=true` and `zig build test`) after the retained source changes.
- A fresh current-source symbol pass shows the remaining largest named code paths are still the already-investigated `runContinued`, MCP HTTP/client, service, URL and codec functions. `json.static` parse paths share their linked parser instantiation. No further concrete duplicated body identified in config/ledger/agent/toolbox/codec review. Continuing one more evidence-backed pass before deciding the hunt has diminishing returns.

## Current status

- The measured hunt is paused at diminishing returns, not because of a test failure. Final matched ReleaseSmall launchers: **828,936 B** x86_64-linux-musl, **710,864 B** aarch64-linux-musl, **799,184 B** native aarch64 macOS.
- Retained wins this continuation: Linux-x86_64-only `connectSocket` outline (−96 B) and shared `doc.Parser` callback sink (−9,888 B x86_64, −6,880 B ARM Linux, −16,416 B macOS).
- Focused parser tests, both full test suites (`zig build test -Dsmall=true` and `zig build test`), and both test-compile variants passed with the retained changes. The native 10.5 MB parser runtime sample showed no measurable regression.
- Rejected measured service outlines and candidate reasoning are in `dev/m8-size-hunt-further.md`. No user confirmation is required; `dev/CONFIRM_LATER.md` was not changed.
- No commit was made. All prior user work remains intact.
