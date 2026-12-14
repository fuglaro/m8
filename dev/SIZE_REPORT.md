# Command size reading

MCP follow-up snapshot on aarch64 macOS with Zig 0.17.1. Sizes are bytes from
`wc -c`, not rounded `ls` output. This is an architectural reading, not a budget.

## Measurement

* `zig build -Dsmall=true`
  * `m8`: 812,928.
* `zig build -Dsmall=true -Dsplit=all`
  * Launcher `m8`: 274,960.
  * `m8-mcp`: 351,288.
  * `m8-service`: 275,816.
* `zig build -Dsmall=true -Dsplit=all -Dno-curl-dep=true`
  * Launcher `m8`: 275,824.
  * `m8-mcp`: 660,232.
  * `m8-service`: 276,232.
* Measurements precede the final help-text expansion; later builds can differ
  with help text and the dirty-tree version hash.

## Reading

* Service stays near launcher weight; it contains Unix lifecycle/configuration
  and streaming IO, not a JSON-RPC session or HTTP client.
* MCP's curl build carries JSON parsing, schema/toolbox generation, m8 projection,
  persistent request routing and child-process IO.
* The no-curl MCP artifact adds approximately 309 KB for stdlib HTTP/TLS and its
  supporting code. Curl is an external runtime dependency in the default build,
  not hidden inside that smaller artifact.
* The transport selection is compile-time; the curl branch returns the stdlib
  backend only under `no_curl_dep`, rather than linking both implementations.
* Import review found no MCP dependency on the harness, agent assembly, ledger
  grammar or provider APIs. Schema generation uses toolbox/doc utilities;
  argline imports in the tools module are exercised by tests. The shared broker
  uses the service module only for restricted-listener ownership.

## Stdlib cleanup follow-up

Zig 0.17.1, aarch64 macOS, `-Dsmall=true -Dsplit=all`. Measurements early
in the cleanup versus after the stdlib/signal cleanup, in bytes:

| Artifact | curl early | curl after | stdlib early | stdlib after |
| --- | ---: | ---: | ---: | ---: |
| `m8` | 274,928 | 274,960 | 275,360 | 275,824 |
| `m8-mcp` | 351,832 | 351,704 | 660,888 | 660,984 |
| `m8-service` | 276,008 | 275,816 | 276,440 | 276,392 |

These are effectively unchanged sizes, not a meaningful binary-size win.
Dirty-tree version strings, alignment and code generation affect small deltas.
The approximately 309 KB HTTP/TLS increment remains isolated to the optional
stdlib MCP transport; the curl path does not acquire that implementation.

The cleanup removes handwritten production libc declarations and duplicated
signal/group teardown, uses stdlib ABI types/constants, streaming writes,
file locking and sleeping. It does **not** remove libc from MCP/service:
nonblocking descriptor multiplexing, fork supervision and peer identity still
use the POSIX boundary. Replacing those event/process models is not mechanical.
Command-name lookup now avoids resolving these runtime implementations in
unrelated split artifacts; curl and stdlib split builds both cross-compile for
x86_64-linux-musl without adding libc linkage to the launcher.

Both native unit-test configurations pass. Native mono/split builds and both
Linux split cross-builds compile. The full live acceptance matrix cannot run
in this environment: its initial socket-bind probe fails with `EPERM`.

## Typed listener / startup-lock pass

Zig 0.17.1, aarch64 macOS, `-Dsmall=true -Dsplit=all`, temporary install
prefixes under `$TMPDIR`. Curl baseline was remeasured before editing; the
stdlib baseline is the previous checkpoint above.

| Artifact | curl before | curl after | stdlib before | stdlib after |
| --- | ---: | ---: | ---: | ---: |
| `m8` | 274,960 | 274,960 | 275,824 | 275,824 |
| `m8-mcp` | 351,704 | 351,512 | 660,984 | 660,824 |
| `m8-service` | 275,816 | 276,088 | 276,392 | 276,472 |

Again effectively unchanged, not a size win. No HTTP/provider selection or
libc linkage settings changed.

* Restricted listeners now use `std.Io.net.UnixAddress.listen` and own a
  `std.Io.net.Server`; `ctx.io` reaches creation and destruction. Native path
  validation, restrictive creation umask, permission checks and inode-guarded
  endpoint cleanup remain. The umask and ownership/device metadata boundary
  remains OS-specific: stdlib does not expose all the needed information.
* Startup lock files use exclusive `Dir.createFile`, falling back to
  `Dir.openFile` with `follow_symlinks = false`, plus `File.close` and
  `File.setPermissions`. No truncation, unlinking or replacement. Existing
  owner/type/link-count validation remains. Directory permission narrowing
  uses `Dir.setPermissions`. The unused raw sequential accept helper is gone.
* Regression tests exercise lock inode reuse/non-truncation, lock release on
  failure, symlink rejection, and hard-link rejection without modifying the
  target. A socket lifecycle test checks permissions, CLOEXEC on listener and
  stdlib-accepted streams, and preservation of a replaced pathname; it skips
  when socket binds are forbidden.

Deliberately not migrated: production broker accept, connect and the poll
pumps. `Threaded`'s Unix connect is blocking and has no deadline option;
accept retries EINTR using Io cancellation, not the service's interruption
flag. A mechanical substitution would weaken bounded connection/shutdown
behavior. `File.MultiReader` handles output drains, not simultaneous stdin
writes. `Io.Batch.awaitConcurrent` requires concurrency support (the test
module is single-threaded); `awaitAsync` does not guarantee simultaneous
progress for blocked pipes. These need an explicit cancellation/backend/size
plan, not another wrapper or a silent behavioral change.

Both unit-test transports pass. Native small mono/split builds and Linux musl
cross-builds pass for both transports. Live acceptance still stops at the
socket-bind probe with `EPERM`; filesystem lock tests run without that socket
permission. Cross-compilation is not Linux runtime acceptance. Production
MCP/service still link libc; this pass does not claim otherwise.

## One-shot client Batch pass

The isolated MCP CLI exchange now uses `std.Io.Batch` with fixed storage for
three streaming file operations, rather than application-level poll/read/write
and descriptor-close calls. One stdin write and two independent output reads
are rearmed on completion. Writes remain at most 4096 bytes; reads have two
16 KiB buffers. Output/diagnostic collection remains unbounded, as before.
Timed 100 ms waits preserve the service signal checks; this is not an overall
request deadline. Batch cancellation precedes pipe closure and buffer teardown
on every error path, including allocation failure and early stdin closure.

Source inspection and native tests resolved the previous concurrency concern:
Zig 0.17.1's POSIX Threaded Batch backend multiplexes these file operations
using poll, even in the single-threaded test build. It needs neither worker
threads nor a custom fallback event loop. This is backend-specific evidence,
not a claim that every Io backend supports concurrent file operations.

The client also uses shared `process.waitTerm` after pipe EOF, preserving its
exit/signal result mapping while remaining interruptible. That helper factors
the existing service wait loop; waitpid and process-group signal handling remain
an explicit POSIX boundary. The new closed-pipes interruption test fails with
an eight-second timeout against the previous checkpoint and passes now.

Native small split bytes (aarch64 macOS / Zig 0.17.1):

| Artifact | curl before | curl after | stdlib before | stdlib after |
| --- | ---: | ---: | ---: | ---: |
| `m8` | 274,960 | 274,960 | 275,824 | 275,824 |
| `m8-mcp` | 351,512 | 351,784 | 660,824 | 661,016 |
| `m8-service` | 276,088 | 276,088 | 276,472 | 276,472 |

Curl baseline was remeasured before this pass; stdlib baseline is the previous
checkpoint. The small MCP increases (+272 / +192 bytes) are not a size win,
but no substantial concurrency runtime or HTTP/TLS implementation was added
to curl. Transport selection and libc linkage settings are unchanged.

Validation:
* Both unit-test transports pass, including empty input, independent output
  EOF during large input, large full-duplex traffic, exit/signal status and
  early broken stdin.
* Offline `tests/mcp_protocol.py` passes all 11 tests in native mono/split,
  curl/stdlib (four configurations). It verifies large concurrent stdout and
  stderr, interruption after the leader exits with a stubborn descendant
  retaining pipes, interruption after all pipe EOFs with a still-live child,
  and group cleanup before test teardown sends any fallback kill.
* Native small and x86_64-linux-musl mono/split builds pass, both transports.
  Linux results are cross-compilation only, not runtime acceptance.
* Full socket/service/HTTP acceptance remains a separate outstanding check in
  an unrestricted environment; offline process tests do not establish it.

Next architectural candidate: the bounded service pump, using the verified
Batch backend and explicit cancellation/ownership model. Persistent brokers
and forked launcher/HTTP worker architecture are still unmigrated.
