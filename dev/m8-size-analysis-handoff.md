# m8 binary-size analysis handoff

## Goal
Continue a broader, measurement-driven size analysis of the `m8` project. The user wants to understand why `cast`'s incremental cost was larger than expected and what remaining general Zig/build-system size wins are plausible. Do not revisit unwind-table reductions: the user wants to keep the current cap on both macOS and Linux.

## Current worktree state
There are user-requested changes in the worktree (some may be staged):
- New `m8 card ADDRESS`, a still plain-terminal SVG renderer; help/command definition/tests live in `src/command/card.zig`.
- `m8 cast` is animated riff-only; removed `--static` and `--no-riff`.
- `-Dsmall=true` now keeps cast in `m8` and splits `card,z-machine` by default.
- Shared cast/card renderer is specialized as `Cast(comptime card: bool)`; card-specific still output and riff output paths are specialized/dead-stripped.
- Docs/examples updated.
- Linux optimized executable builds set `use_lld = true` and `lto = .full` via `tuneLinker`; applies to launcher, split commands, zrun, test executable and fixture. Debug builds intentionally omit LTO: in Zig 0.17.1, both full and thin LTO caused the x86_64-linux-musl Debug compiler invocation to segfault. Do not silently enable Debug LTO without reproducing/fixing that toolchain issue.
- No unwind configuration was changed.

## Validation
Passed:
- `zig build test`
- `zig build test -Dsmall=true`
- `zig build -Dsmall=true -Dtarget=x86_64-linux-musl`
- `zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseFast`
- `zig build -Dtarget=x86_64-linux-musl` (Debug, without LTO)
- `zig build test-compile -Dsmall=true -Dtarget=x86_64-linux-musl`
- `git diff --check`

## Measurements
Previous Darwin arm64 small build, before cast was put back in the launcher:
- launcher without cast: ~813 KB on disk
- launcher with cast: ~845 KB on disk, about +32 KB
- section delta: `__text` +23.7 KB, `__cstring` +3.2 KB, `__const` +2.4 KB, unwind/eh-frame about +2.7 KB. Thus not mostly help/SVG literals.
- current dedicated `m8-card` ~218 KB; `m8-cast` was ~235 KB before it was no longer split by default. Standalone file sizes are dominated by shared executable/runtime baseline and shouldn’t be treated as incremental costs.

Linux x86_64 musl A/B with ReleaseSmall and full LTO+LLD vs no LTO:
- `m8`: 917,736 -> 907,600 bytes (save 10,136; ~1.1%)
- `m8-card`: 197,728 -> 193,784 bytes (save 3,944; ~2.0%)
- `m8-z-machine`: 207,400 -> 204,456 bytes (save 2,944; ~1.4%)

LTO is unavailable for the native macOS target in the current Zig 0.17.1 toolchain (`using LLD to link macho files is unsupported`).

## Analysis avenues to pursue
1. Get a symbol-level / link-map attribution for Linux `m8` with and without cast, and for dedicated cast/card. Zig 0.17.1 `zig ld.lld --help` supports `--Map` and `--print-gc-sections`, but `zig build-exe` has no generic `-Wl` pass-through; a practical route may be an unstripped analysis build and `nm -S`, a temporary build-step/linker invocation change, or link snapshot tooling. Avoid changing production strip/unwind defaults just for analysis.
2. Broaden the LTO matrix beyond one x86_64-musl ReleaseSmall A/B: ReleaseSafe, ReleaseFast, native/other supported Linux targets, build duration and memory, then decide whether full LTO should remain default for all optimized Linux builds.
3. Compare the current incremental cast delta at this exact worktree state (current small default includes cast) against a same-source baseline `-Dsplit=card,cast,z-machine`, using separate prefixes. Earlier +32 KB baseline predated some refactors, so remeasure precisely.
4. Look for high-cost cast-specific routines in the map (SVG animation tracks, layout/highlight, formatting/error paths) before proposing code changes. Existing ReleaseSmall and strip settings are already active. User is not asking to remove features; prefer code consolidation/implementation-level improvements, backed by A/B size measurements.

## Relevant toolchain notes
- Zig installed: 0.17.1, native host aarch64 macOS.
- `zig build-exe --help` exposes `-flto`, `-fstrip`, section options, `--dead_strip`, and `--debug-link-snapshot`; full LTO needs LLD.
- Build config currently chooses LLD+full LTO for non-Debug Linux outputs. This is documented in `docs/building.md`.
