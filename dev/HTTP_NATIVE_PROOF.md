# Native HTTP proof → production integration

Regression setup and native continuation rationale. Current status and remaining
work are in [GAPS.md](GAPS.md).

## Used for

The surviving regression exercises the **actual** `http_native.zig` exchange:

```sh
zig build mcp-http-native-probe -Dsmall=true
python3 tests/mcp_http_native.py "$PWD/zig-out/bin/mcp-http-native-probe"
```

The small client in `src/mcp_http_native_probe.zig` drives two production
exchanges. The Python fixture checks HTTP/HTTPS overlap with identical RPC IDs,
large UTF-8 bodies and hashes, chunked framing, cancellation while another call
finishes, exactly one OS thread, and TLS hostname mismatch rejection. It needs
OpenSSL and unrestricted loopback binds. No certificate checks are disabled.

## Integration

- Both build selections use `http_session.zig` and `http_response.zig`.
- Default curl keeps direct pipes; `-Dno-curl-dep=true` uses `std.http.Client`,
  standard TLS and a narrow `std.Io` adapter. No external runtime or OS threads.
- Native waits resume private 1 MiB stacks, now protected by guard pages. The
  existing owner supplies readiness, deadlines, signal wakes and cleanup.
- Request bytes remain immutable; each exchange has its own body-writer scratch
  buffer. `sendBodyComplete(@constCast(shared_payload))` is specifically avoided:
  partial drains can shift that buffer and corrupt another request.
- The legacy HTTP driver, m8 worker modes and worker-specific tests are deleted.
- Startup-only native DNS remains an explicit limitation: addresses are retained
  until restart; synchronous DNS/CA setup has no serving-loop timeout. Live
  refresh/startup timeout policy is still outstanding. Bootstrap targets are
  Linux/macOS, x86_64/aarch64.

## Optimized ARM64 continuation fix

The first integrated run crashed with SIGSEGV. The matching macOS crash report
and disassembly located it just after a context switch: a live Exchange pointer
had been kept in LR and resumed as a code address; it was not a stack guard fault
or evidence of a chunked HTTP decoder failure. All stdlib context switches now
pass through one noinline, frame-retained wrapper. Generated ReleaseSmall code
was checked for stack saves/restores of the callee-saved registers and LR, and
for the ordinary call boundary at Exchange.advance. An alternating-continuation
regression exercises live locals/pointers.
