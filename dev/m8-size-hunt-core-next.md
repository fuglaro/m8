# m8 size hunt — core runtime handoff

## Current source and measured state

Toolchain: Zig 0.17.1. Production-size comparison target: `x86_64-linux-musl`, `-Dsmall=true`, ReleaseSmall, full LTO + LLD. Native host: aarch64 macOS. All cross-target install prefixes must live under `$TMPDIR`, not the default `zig-out`.

The MCP pass made five behavior-preserving measured reductions in the launcher:
- shared JSON object lookup in MCP transport/client/tools: −312 B total;
- shared JSON-RPC reply/error writer: −200 B;
- explicit JSON writer for MCP client requests: −152 B;
- shared cancellation-notification writer: −312 B;
- shared forwarded-request ID rewrite/serialization: −64 B.

Matched workspace baseline: 857,960 B. Latest measured launcher: 856,920 B (−1,040 B). The handoff baseline from the earlier investigation was 857,944 B, so compare using the matched measured workspace baseline above; the 16-byte offset predates these changes.

Validation after the latest source change:
- `zig build test` passed;
- `zig build test -Dsmall=true` passed;
- `git diff --check` passed;
- latest matched small Linux-musl build was installed under `$TMPDIR/m8-size-hunt-mcp-forwarded` and measured 856,920 B.

The edits are in `src/command/mcp/{broker,client,envelope,http_response,http_session,stdio,tools}.zig`. They preserve JSON field order and transport behavior; exact-output tests cover the manual reply/request/cancellation/forwarding writers. Do not reset or stage files: some repository changes are already staged and some are not. Preserve all existing staged/unstaged user changes. `build.zig` was temporarily toggled to obtain unstripped analysis symbols and restored; it has no current edit.

## Completed and rejected leads

- `std.json.Value` parser/scanner is linked as shared code across codec/converse/MCP call sites; format-only artifact comparisons did not isolate a JSON-specific duplicated win.
- Repeated codec `field`/`str` helpers observed in source were test-only or not independently emitted.
- MCP lookup duplicates and JSON-RPC serializers were consolidated only after matched full-artifact measurements.
- Further MCP transport unification was avoided where semantics differ (e.g. HTTP roots forwarding vs stdio local roots, and cancellation notifications with an extra reason).
- Do not revisit unwind-table reductions or rewrite I/O/panic paths to eliminate `Progress.global_progress`; user is not interested in an I/O rewrite for that saving.

## Next pass

Move to the larger core runtime, beginning with `converse.runContinued` and adjacent orchestration paths. In an unstripped analysis build it was about `0x7120` bytes (~28.9 KiB); `converse.answerWithCapture` was about `0x2bca` (~11.2 KiB). These are analysis-symbol sizes, not measured removable savings. Look for duplicated linked logic, avoid treating source repetition as proof, and make only a narrowly scoped candidate with matched before/after production artifact sizes. Preserve behavior; report complexity and compatibility tradeoffs. If no concrete win appears, say so rather than refactoring for its own sake.

Other large symbols seen in that same analysis build included MCP stdio task session loop (`0x61de`, ~24.5 KiB), HTTP session run (`0x43cb`, ~17.4 KiB), and one-shot MCP run (`0x3eca`, ~16.0 KiB). MCP exact-duplicate lookup/serialization opportunities have already been tried; do not blindly revisit them.
