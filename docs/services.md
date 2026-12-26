# Local byte-stream services

`m8 service` starts and connects to local Unix socket services. It relays bytes
without interpreting requests or responses. [MCP adapters](mcp.md) are one
example of commands that implement the service contract.

## Connect, list, and stop

Use [service configuration](configs.md#service-configuration) to name a launch
command, then connect to an instance:

```sh
m8 service connect [--mob MOB] NAME INSTANCE
```

`connect` uses `--mob` first, then `M8_MOB_DIR`. With either selector, it starts
the service on demand or reuses the live instance, even if its launch
configuration has changed. Without a selector, it only connects to a unique
live match; it never starts a service. Concurrent connectors reuse the same
listener. `m8 service list` lists configured names; `m8 service list --active`
lists live endpoints. Endpoints live under `.services/NAME/INSTANCE` in the
selected mob directory.

Names and instances may contain ASCII letters, digits, `-`, `_`, and `.`, but
cannot start with `.` or `-`. The complete endpoint path is limited to 103 bytes
on macOS or 107 on Linux. Startup waits up to five seconds for the socket.

Stdin EOF closes only the socket's write side after pending input is sent.
Responses can still arrive until socket EOF. Interrupting a connector closes
that connection without stopping the shared service. `m8 service stop NAME
INSTANCE` sends SIGINT to the service.

Service directories are user-owned and restricted to `0700`; symlinks are not
accepted as directories or endpoints. Socket access lets a connector use the
server's authority. It does not confine the server, and user-only permissions
do not isolate agents running under the same user.

## Implement a service

At launch, the command receives the absolute socket path in `M8_SERVICE_SOCKET`
and as one line on stdin, followed by EOF. It must bind and listen at that
path, restrict the socket to `0600`, and on SIGINT close its listener, remove
only its own endpoint, and stop and reap its children.

On a cold start, `connect` creates the selected mob's `.mob-space` if needed
and sets the service's `TMPDIR` to its absolute path, overriding any inherited
or configured value. With `--mob MOB`, the launch also sets `M8_MOB_ST8_DIR`
to the selected mob's configuration root. Reconnecting to a live instance does
not change its environment.

Service stdout and stderr are discarded; run the adapter directly to inspect
its diagnostics. Connector errors go to stderr, not into the response stream.

## One-shot sends

`m8 service send` runs a command directly, without a shell. It sends the request
argument (which may be empty), or streams stdin if the argument is omitted.
It forwards stdout and stderr separately and preserves the child's exit status.
If the child refuses unsent input, the send fails even if the child exits zero.
Interrupting a send stops the launched command, not an already-running shared
service behind a connector.

Run `m8 service --help` for command syntax.
