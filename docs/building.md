# Building

`zig build` makes the small build by default: a `ReleaseSmall` launcher with
`card` beside it and the reduced default wire formats. Use
`zig build -Dsmall=false` for the previous default build: the requested optimization mode,
every wire format, and every command in the launcher. Everything below is a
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

Nothing about the command line changes with what is built
where. Symlink `m8-cat` to a binary that holds `cat` and
it *is* `m8-cat`, the way busybox is: same output, same
status.

The build fetches no dependencies. Linux executables compile without libc;
macOS uses its system libSystem.

`-Dsmall=true` selects `ReleaseSmall` and strips debug symbols. On Darwin it
also removes local symbols Mach-O retains after linking. Optimized Linux
executables use LLD. `ReleaseSmall` uses full LTO, which reduces the measured
small launcher; `ReleaseSafe` and `ReleaseFast` leave LTO off because it grew
the matched launcher in those modes. Debug builds use the ordinary linker;
LTO crashes in the supported Zig toolchain. `small` also changes the default
wire formats and split commands, as described below.

### HTTP transport

`m8 mcp stream` and `url-provider` use curl by default. Build with
`-Dno-curl-dep=true` to use Zig's HTTP client and TLS instead; those commands
then no longer need the curl executable. In a split build, only the commands
that use the HTTP client carry it, not `m8-service`.

```bash
zig build -Dsmall=true -Dno-curl-dep=true
zig build -Dsmall=true -Dno-curl-dep=true -Dsplit=url-provider
```

### Wire formats and split commands

Select which wire formats to build:

```bash
# Only the formats named, for `encode` and `parse` alike.
zig build -Dformats=anthropic-messages
zig build -Dformats=openai-completions,openai-responses
```

* With no `formats`, all of them are built in.
* `small` with no `formats` builds `openai-responses`,
  `anthropic-messages` and `openai-completions`.
  `-Dsmall=true -Dformats=...` says otherwise.
* `m8` is the language itself, so it is always there.
* A format left out is not compiled, and naming it at
  `m8 encode` or `m8 parse` says there is no such format.
* `m8 encode --help` lists what a build has.

Choose which commands to build separately:

```bash
# `m8-z-machine` beside `m8`, and out of it.
zig build -Dsplit=z-machine
zig build -Dsplit=z-machine,riff
zig build -Dsplit=all
```

* With no `split`, the binary holds every command.
* A command named is built as `m8-NAME` beside `m8`, and
  is not compiled into it.
  * Nothing is lost: `m8 NAME` reaches it there.
  * Leaving one out altogether is not installing its
    program.
* `small` with no `split` builds `card` apart. `z-machine`, `cast`,
  and the `demo-provider` stay in `m8`. `-Dsplit=z-machine` can still
  build z-machine apart explicitly.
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


## Tests

```sh
zig build test                            # Run the full suite in the default configuration
zig build test -Dno-curl-dep=true         # Exercise the stdlib HTTP backend instead
zig build test-compile                    # Compile the same suite without running it
```

The suite needs local Unix sockets, loopback networking, and OpenSSL;
the default HTTP backend also needs `curl`. Denied local socket binds fail
rather than skip. On macOS, the TLS fixture looks for Homebrew OpenSSL before
falling back to `openssl` on `PATH`, because Apple's bundled LibreSSL cannot
bind the fixture to loopback using `-accept HOST:PORT`. Pass
`-Dtest-openssl=/path/to/openssl` to select another executable.

The CLI tests use a private monolithic launcher by default. To exercise an
installed split build, run `zig build -Dsplit=all`, then
`zig build test -Dsplit=all -Dtest-launcher="$PWD/zig-out/bin/m8"`. Use the same
backend and optimization options for both commands. Zig's `--test-timeout 15s`
can bound each test individually when investigating hangs.
