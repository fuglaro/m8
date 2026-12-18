# Building

`zig build` makes one binary with every command in it. Everything below is a
choice about what goes where, and none of it changes the command line or the
stored data. [dev/SIZE_REPORT.md](../dev/SIZE_REPORT.md) reads the result.

## One launcher, and programs beside it

Composable is a claim about the command line, and it is
cheap to make while every command is one binary calling
itself. So any command can be built as a program of its
own, and the sizes of those are the guardrail rather than
the optimisation.

* `m8 NAME` runs a command the binary holds by calling it.
* One it does not hold is `m8-NAME` beside it.
  * m8 becomes that program rather than waiting on it.
  * It looks beside itself and nowhere else, so an m8
    installed anywhere reaches its own commands and not
    whichever are on a `PATH`.
  * A command the binary holds wins over a program of the
    same name.
* `m8 --help` lists both.
  * A program beside it is asked for its page, and the first
    line of that says what it is: `m8 NAME - SUMMARY`.
  * So a program of your own named `m8-NAME` is a command,
    listed with the rest.
* `-Dsplit` chooses which commands are programs, as below.

A command that reaches into another command's module still
compiles. Built on its own, it is a program suddenly
carrying a stack it has no business carrying.

* `zig build -Dsmall=true -Dsplit=all` builds every command
  apart, and the sizes in `zig-out/bin` are a reading of the
  architecture.
* Most sit within a few kilobytes of a hello-world against
  this std, and the ones that do not say why: the codecs
  are in the ones that speak to a model.
* In the default build the command that posts to a url is
  not among them, because the posting is curl's.
  `-Dno-curl-dep=true` deliberately puts the
  standard-library HTTP client in that command instead.

Nothing about the command line changes with what is built
where. Symlink `m8-cat` to a binary that holds `cat` and
it *is* `m8-cat`, the way busybox is: same output, same
status.

The MCP Streamable HTTP adapter and `url-provider` use curl by default.
`-Dno-curl-dep=true` selects Zig's standard-library HTTP client for both.
Built apart, that client and its TLS support belong to `m8-mcp` and
`m8-url-provider`, not to the protocol-blind `m8-service`.

The build fetches no dependencies. Linux executables compile without libc;
macOS uses its system libSystem. A sandbox may deny Unix sockets or loopback
networking; compile success does not establish live transport behavior there.
The new I/O contract tests use Zig fixtures only. Legacy MCP acceptance scripts
still use Python and other tools and are being replaced; they are not part of
the new Zig-only test path below.

The url transport is another build-time choice:

```bash
# Small, stripped default: curl is required at runtime.
zig build -Dsmall=true

# Self-contained url provider: no curl executable is required.
zig build -Dsmall=true -Dno-curl-dep=true

# The choices apply to commands built apart too.
zig build -Dsmall=true -Dno-curl-dep=true -Dsplit=url-provider
```

Normal command and test artifacts enable in-process concurrency. Commands use
`std.Io` tasks where independent progress is required, with the application
selecting the I/O runtime. `small` selects `ReleaseSmall` and explicitly omits
debug symbols; on Darwin it also removes
the local symbols Mach-O retains after linking. Neither choice changes the
command line or stored data. `small` does narrow the wire formats and
builds the toy provider apart, as below.

`no-curl-dep` is comptime-selected in `url-provider`. Its unused transport is
not linked: the default url-provider does not carry the standard-library HTTP
client, and the self-contained build does not carry the curl launcher. The
latter is larger because TLS and certificate validation have to live somewhere,
but only commands that use it pay for it when built apart. MCP's HTTP adapter
makes the same transport choice independently inside `m8-mcp`.

The wire formats are a build-time choice too:

```bash
# Only the formats named, for `encode` and `parse` alike.
zig build -Dformats=anthropic-messages
zig build -Dformats=openai-completions,openai-responses
```

* With no `formats`, all of them are built in.
* `small` with no `formats` builds `openai-responses` alone.
  `-Dsmall=true -Dformats=...` says otherwise.
* `m8` is the language itself, so it is always there.
* A format left out is not compiled, and naming it at
  `m8 encode` or `m8 parse` says there is no such format.
* `m8 encode --help` lists what a build has.

Which commands the binary holds is one as well:

```bash
# `m8-toy-provider` beside `m8`, and out of it.
zig build -Dsplit=toy-provider
zig build -Dsplit=toy-provider,riff
zig build -Dsplit=all
```

* With no `split`, the binary holds every command.
* A command named is built as `m8-NAME` beside `m8`, and
  is not compiled into it.
  * Nothing is lost: `m8 NAME` reaches it there.
  * Leaving one out altogether is not installing its
    program.
* `small` with no `split` builds `cast` and `toy-provider`
  apart too.
  `-Dsmall=true -Dsplit=` says otherwise, and holds every command.
* The names are the files in `src/command`: one file is one
  command, and what it keeps to itself is in a folder
  beneath.

Two more name a small build with less in the binary:

```bash
zig build -Dminimal=true    # small, with munge and the shields apart
zig build -Dcore=true       # minimal, with riff apart
```

* Each only chooses what `small`, `formats` and `split`
  defaults to, so any of those can still be said.
* With `riff` nowhere, an address alone at a terminal says
  its one message the plain way.
* `zig build test` is of the sources: it is handed every
  command whatever is built apart.

## System config directory

The system configuration directory is `/etc/m8st8/` by default, but can be
configured at build time:

```bash
# Use a custom system config directory.
zig build -Dsystem-config-dir=/opt/m8-system
```

This is the directory where an administrator places shared agents and core
resources for all users on the system. It is searched last, after project
and user configuration. A project does not become trusted merely by existing
beneath this directory; it still needs to be registered with `m8 register`.

## Config and data paths

Build-time options set the names and locations used for project, user, and
system configuration and user data. These are the defaults:

```bash
zig build \
  -Dproject-config-dir-name=.m8st8 \
  -Duser-config-subpath=.config/m8st8 \
  -Duser-data-subpath=.local/share/m8st8 \
  -Dsystem-config-dir=/etc/m8st8 \
  -Dxdg=true
```

* XDG handling is enabled by default; `-Dxdg=false` disables it.
* A nonempty, absolute `XDG_CONFIG_HOME` or `XDG_DATA_HOME` takes precedence.
  * Its suffix is the last component of the corresponding user subpath.
  * For example, `.settings/custom` gives `$XDG_CONFIG_HOME/custom`.
* Otherwise, the complete user subpath is appended to an absolute `HOME`.
  * Empty or relative XDG values fall back to `HOME` too.
* User subpaths must be nonempty and relative, with normal directory components.
  * Empty, `.` and `..` components and trailing slashes are rejected.
  * The project directory name must be one component.
* `M8_ST8_*` environment names do not depend on the configured layout.


## MCP runtime acceptance

The in-progress consolidation has Zig-only contract steps:

```sh
zig build test                 # Includes real CLI and concurrent child-I/O tests
zig build test-mcp-io           # Focused queue/child-pipe contracts
zig build test-mcp-live-compile # Compile live HTTP/Unix cases without running
zig build test-mcp-live         # Requires loopback and named Unix sockets
```

The live step fails if socket creation is denied; it does not silently skip.
It uses a private Zig runner with a 15-second process deadline, independent of
in-task cancellation. Cold application-runtime cancellation fixtures have their
own two-second process deadlines. This currently exposes an intermittent nested
cancel/join hang on Zig 0.17.1/macOS; see the current evidence in
[the MCP approach](../dev/MCP_APPROACH.md#network-enabled-macos-evidence-and-reopened-cancellation-gate).
Use the build entry point rather than running the socket test binary unguarded.
These are focused contracts, not yet the complete replacement acceptance suite.
The legacy checks below remain during migration:

* [MCP acceptance checks](mcp.md#acceptance-checks) describe the local fixture matrix.
* `sh tests/mcp_acceptance.sh` checks both HTTP backends and command layouts.
* Run it on unrestricted Linux and macOS with the supported Zig toolchain.
* Its socket preflight fails on restricted runners; offline checks remain
  available separately without claiming live transport coverage.
