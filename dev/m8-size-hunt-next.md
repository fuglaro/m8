# m8 size hunt — next handoff

## Current baseline and completed work

Toolchain: Zig 0.17.1. Main size comparison target: `x86_64-linux-musl`, `-Dsmall=true`, ReleaseSmall, full LTO + LLD. Native host: aarch64 macOS, where Mach-O LTO is unavailable.

All `std.mem.sort` calls under `src` have been replaced:
- tiny help/story sibling lists: insertion sort;
- arbitrary name, chat, and directory-entry lists: shared `src/small_sort.zig` out-of-line O(n log n) heapsort.

Both `zig build test` and `zig build test -Dsmall=true` passed before the current investigation. No production source edits remain from it; `git diff --check` passed after cleanup.

From the pre-sort, post-fixed-point baseline, the default small launcher is down 49,248 bytes on both measured targets:
- Linux musl: 907,192 → 857,944 bytes;
- native macOS: 864,848 → 815,600 bytes.

Current default small install totals are 1,246,632 bytes (Linux) and 1,262,968 bytes (macOS), including `m8-card` and `m8-z-machine`.

## Progress-state investigation — investigated, no production change

Corrected unstripped analysis builds matching production’s `allow_stack_tracing = false` showed `Progress.global_progress` as an **18,152-byte `.data` symbol** (`0x46e8`) in `m8`; it also appeared in `m8-card` and `m8-z-machine`. Linux launcher `.data` was 19,088 bytes. Disassembly showed a live reference from `Io.Threaded.processSpawnPosix`.

Minimal x86_64-linux-musl ReleaseSmall + LTO probes established several distinct retention paths:
- empty program, raw `std.c.write`, and direct `std.process.spawn` with literal `.progress_node = .none`: no `Progress.global_progress` symbol;
- `std.process.run`: symbol present, 18,152 bytes;
- `std.Io.File.MultiReader` setup and streaming `File.Reader` use: symbol also present, even without explicit progress API calls;
- `std.debug.print` and default `std.log.info`: symbol present too (same general stderr/progress coordination route).

The app source has production `std.process.run` sites (main sibling listing, URL-provider, MCP HTTP value command, models, and macOS sandbox temp lookup), but found no app `std.log` sites; debug-print matches found were test-only or the separate `zrun` executable. More importantly, a temporary m8 experiment replacing run sites with raw POSIX poll/read capture only changed Linux `m8` from 857,944 to 857,264 bytes (−680 B); it did not remove the state. That experiment and all related edits were reverted. Do not assume that replacing `std.process.run` alone is a win. A broader I/O/panic-path rewrite would risk stream-drain, cancellation, and panic behavior; the user is not interested in changing I/O for this saving.

Community diligence:
- [ziglang/zig#20468](https://github.com/ziglang/zig/issues/20468), still open when checked, reports Progress-related state in a tiny ReleaseSmall macOS binary and discusses stderr/debug logging. Related precedent, not an exact explanation of m8’s full buffer.
- [ziglang/zig#20059](https://github.com/ziglang/zig/pull/20059) explains the intentional fixed node storage and child-progress IPC design.

Conclusion: no supported Zig 0.17.1 per-artifact opt-out was found. Do not patch the installed stdlib, binary-rewrite executables, or undertake an I/O rewrite for this. Keep the measured Linux no-IPC experiment as attribution evidence only, not as a production proposal.

## Next size hunt

Return to the original next area: inspect concrete large/duplicated runtime contributions in JSON dynamic-value parsing/serialization and formatting paths in `codec`, `converse`, and MCP. Use linked symbols/section evidence and test a narrowly scoped candidate with matched before/after artifact sizes. Search for duplicated runtime code, not merely repeated source. For each proposal, report runtime complexity and compatibility tradeoffs. Preserve behavior unless an explicit feature tradeoff is accepted.

Do not revisit unwind-table reductions. Do not trim features to improve a number unless the tradeoff is made explicit. Be careful to distinguish source-grep findings, minimal probes, analysis-build evidence, and full-artifact measurements; don’t generalize from one to another.
