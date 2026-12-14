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
