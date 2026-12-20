# Local byte-stream services

`m8 service` manages local Unix sockets and process lifetime. It does not parse
requests, delimit responses, or know MCP. Any command implementing the service
contract can be launched; [MCP adapters](mcp.md) are one example.

## Connection and lifetime

A connector first tries the existing endpoint at
`M8_MOB_DIR/.services/NAME/INSTANCE`. If it is absent or provably stale, one
connector owns startup under a filesystem lock. Other connectors reuse the
listener rather than launching a replacement. Startup waits up to five seconds
for a socket; lock contention has a separate ten-second deadline. A pending
socket connection has a one-second absolute deadline and shares the signal
wake descriptor, rather than probing periodically for interruption.

The launch command receives the absolute socket path followed by a newline on
stdin, then EOF. `M8_SERVICE_SOCKET` also contains that path. The service must
bind and listen at that endpoint, restrict the socket to mode `0600`, handle
SIGINT, close its listener, remove only its own endpoint, and stop/reap its
children on shutdown. `stop` delivers SIGINT to the native socket peer on Linux
or macOS; it neither trusts PID files nor deletes a possibly live endpoint.

Startup uses a fresh private supervisor with standard child control/report
pipes. The supervisor creates a session and starts the service in a separate
process group. An exited or interrupted launch is stopped and reaped; killing
the connector during startup closes its control pipe and also stops the group.
Once a connection is handed off, the connector reaps the supervisor and the
service survives. The service is not a session leader, cannot acquire a
controlling terminal, and inherits neither the connector's stdout nor stderr
pipeline descriptors. Its launch stdout and stderr are discarded rather than
retained in temporary logs; run an adapter directly when inspecting its own
diagnostics. Connector errors
are reported on stderr, never in response bytes.

Both byte directions use bounded streaming buffers. Stdin EOF shuts down only
the socket write side after pending input is sent, and delayed response bytes
continue until socket EOF. EOF in either direction does not truncate the other.
Signal interruption wakes pending relay I/O and child waits. Interrupted
operations are settled before buffers or descriptors are released. Child waits
retain pipe ownership in the caller; failure cleanup terminates the owned
process group and reaps its leader. Interrupting an established
connector closes that connection without killing
the shared service. Protocol adapters decide how a disconnected request is
cancelled.

## Configuration and authority

[Service configuration](configs.md#mcp-service) follows core directory
precedence: nearer entries replace farther entries with the same name as a
whole; other names remain available. An explicit launch command replaces the
configured argv while retaining the configured environment. Existing live
services are reused without evaluating a replacement launch configuration.

The mob directory must be absolute and cannot contain NUL or line breaks.
Names and instances use ASCII letters, digits, `-`, `_`, and `.`, and cannot
start with `.` or `-`. Endpoint paths must fit the Unix socket limit: at most
103 bytes on macOS or 107 on Linux. Overlong paths fail before startup.

Service directories belong to the current user and are restricted to `0700`.
Directory and endpoint symlinks are rejected. Internal `.locks/INSTANCE` files
are persistent synchronization objects, not PID metadata; they are not removed
on stop, because replacing a lock inode could permit competing owners. Active
listing ignores them. A refused connection permits stale-socket cleanup;
permission errors, a busy listener, and failed identity probes do not.

Socket access grants the server's authority. A connector's shield cannot
retroactively confine a running server, and user-only permissions do not
separate agents running under the same user.

## One-shot sends

`send` launches an arbitrary command directly, without a shell. Its request is
an argv value, including an explicitly empty value, or streamed stdin when
omitted. Input closes after the request; independently progressing `std.Io` tasks
forward stdout and stderr through fixed-size buffers without protocol
interpretation or changes to borrowed descriptor flags. All tasks settle before
child pipes are released. Closing stdout early does not discard remaining request
bytes. Nonzero and signal exit statuses are
preserved. Refusing unsent input is an error even when the child exits zero.
Interrupts and broken output pipes stop and reap the launched process group;
this does not stop an already established shared service behind a connector.

For command syntax, see `m8 service --help`.

## Verification

Service checks are Zig-owned; the former Python integration and shell harnesses
are retired. Compile before running the independently bounded roots:

```sh
zig build test-mcp-suite-service-inline-compile \
  test-mcp-suite-service-cli-compile test-mcp-suite-service-cli-lifecycle-compile \
  test-mcp-io-bounded-compile
zig build test-mcp-suite-service-inline test-mcp-suite-service-cli \
  test-mcp-suite-service-cli-lifecycle test-mcp-io-bounded
```

Each executed root has its own 15-second process deadline. The CLI roots contain
12 contract tests and six lifecycle tests. They cover literal and binary input,
EOF, diagnostics, exit/signal statuses, large simultaneous input/output,
configuration precedence, endpoint authority, startup failure and interruption,
concurrent launch/retry, detached reuse, stale recovery, listing and stop
selection, and stubborn process-group cleanup. The I/O root checks borrowed
source/destination lifetime, refused input, broken output, and cancellation/join.

Live checks require local Unix socket binding; denied binds fail rather than
successfully skip the lifecycle assertions. For installed monolithic/split and
curl/stdlib coverage, use `sh tests/mcp_acceptance.sh`; see
[MCP acceptance status](mcp.md#acceptance-status) for results and scope.
