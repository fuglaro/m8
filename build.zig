const std = @import("std");
pub fn build(b: *std.Build) void {
    const version = buildVersion(b);
    const target = b.standardTargetOptions(.{});
    const requested_optimize = b.standardOptimizeOption(.{});
    // Two namings of a small build with less in it. Each only chooses what
    // the options below default to, so any of them can still be said.
    const core = b.option(
        bool,
        "core",
        "A minimal build, with riff apart as well",
    ) orelse false;
    const said_minimal = b.option(
        bool,
        "minimal",
        "A small build, with munge and the shields apart as well",
    ) orelse false;
    const said_small = b.option(
        bool,
        "small",
        "Build ReleaseSmall artifacts with debug symbols omitted; -Dformats then defaults to openai-responses,openai-completions and -Dsplit to cast,toy-provider",
    ) orelse false;
    const minimal = core or said_minimal;
    const small = minimal or said_small;
    const optimize: std.builtin.OptimizeMode = if (small) .ReleaseSmall else requested_optimize;
    const output_margin = b.option(usize, "output-margin", "Output margin in columns (default: 2)") orelse 2;
    const no_curl_dep = b.option(
        bool,
        "no-curl-dep",
        "Use Zig's stdlib HTTP client instead of requiring curl at runtime",
    ) orelse false;
    const layout = Layout{
        .system_config_dir = b.option([]const u8, "system-config-dir", "System config directory (default: /etc/m8st8)") orelse "/etc/m8st8",
        .project_config_dir_name = b.option([]const u8, "project-config-dir-name", "Project config directory name (default: .m8st8)") orelse ".m8st8",
        .user_config_subpath = b.option([]const u8, "user-config-subpath", "HOME-relative config path (default: .config/m8st8)") orelse ".config/m8st8",
        .user_data_subpath = b.option([]const u8, "user-data-subpath", "HOME-relative data path (default: .local/share/m8st8)") orelse ".local/share/m8st8",
        .xdg = b.option(bool, "xdg", "Honor XDG_CONFIG_HOME and XDG_DATA_HOME (default: true)") orelse true,
    };
    validateSubpath("project-config-dir-name", layout.project_config_dir_name, true);
    validateSubpath("user-config-subpath", layout.user_config_subpath, false);
    validateSubpath("user-data-subpath", layout.user_data_subpath, false);
    const formats = wireFormats(b, small);
    const every = commands(b);
    const said_split = b.option(
        []const u8,
        "split",
        "Commands to build as programs of their own, comma-separated, or `all` (default: none, or what -Dsmall, -Dminimal or -Dcore name)",
    ) orelse if (core)
        "cast,toy-provider,munge,secure-shield,ask-shield,riff"
    else if (minimal)
        "cast,toy-provider,munge,secure-shield,ask-shield"
    else if (small)
        "cast,toy-provider"
    else
        "";
    const split = if (std.mem.eql(u8, said_split, "all")) every else said_split;

    // The launcher: every command but the ones named apart, reached by
    // calling it.
    const exe = command(b, target, optimize, small, output_margin, "m8", "src/main.zig", "", every, no_curl_dep, formats, split, layout, version);
    b.getInstallStep().dependOn(install(b, exe));

    const run = b.addRunArtifact(exe);
    b.step("run", "Run m8").dependOn(&run.step);

    // The ones named apart: a program each, installed beside the launcher,
    // which reaches one by becoming it.
    var apart = std.mem.tokenizeAny(u8, split, ", ");
    while (apart.next()) |name| {
        if (!among(every, name)) std.process.fatal("-Dsplit: no command named '{s}'", .{name});
        const leaf = command(b, target, optimize, small, output_margin, b.fmt("m8-{s}", .{name}), "src/leaf.zig", name, every, no_curl_dep, formats, split, layout, version);
        b.getInstallStep().dependOn(install(b, leaf));
    }

    // Private fixture shared by CLI and concurrent I/O tests, never installed.
    const fixture = b.addExecutable(.{ .name = "mcp-test-fixture", .root_module = b.createModule(.{
        .root_source_file = b.path("src/mcp_fixture.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // The tests are of the sources, so they are handed every command.
    const test_build_options = options(b, "", every, no_curl_dep, formats, "", layout, version, output_margin);
    tests.root_module.addOptions("build_options", test_build_options);
    const test_launcher = command(b, target, optimize, small, output_margin, "m8-test-launcher", "src/main.zig", "", every, no_curl_dep, formats, "", layout, version);
    const test_options = b.addOptions();
    if (b.option([]const u8, "test-launcher", "Executable used by CLI tests (absolute path); defaults to a private mono launcher")) |path| {
        if (!std.fs.path.isAbsolute(path)) std.process.fatal("-Dtest-launcher must be an absolute path", .{});
        test_options.addOptionPath("launcher", .{ .cwd_relative = path });
    } else {
        test_options.addOptionPath("launcher", test_launcher.getEmittedBin());
    }
    test_options.addOptionPath("fixture", fixture.getEmittedBin());
    tests.root_module.addOptions("test_options", test_options);
    b.step("test-compile", "Compile tests without running them").dependOn(&tests.step);
    b.step("test-mcp-suite-compile", "Compile the full CLI/unit suite without running it").dependOn(&tests.step);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const test_runner = b.addExecutable(.{
        .name = "mcp-bounded-test-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mcp_live_runner.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    // Compile-filtered roots keep each public/inline MCP suite independently
    // bounded, while the unfiltered complete root remains compile-only here.
    inline for (.{
        .{ .name = "service-inline", .filters = &.{"command.service."} },
        .{ .name = "service-cli", .filters = &.{
            "service_cli_test.test.service send CLI preserves streaming, EOF, diagnostics, interruption, and status",
            "service_cli_test.test.service CLI connection drains large response while sending binary input",
            "service_cli_test.test.service send relays through a nested service connect command",
            "service_cli_test.test.service CLI config precedence preserves configured environment and empty argv",
            "service_cli_test.test.service CLI rejects symlink service roots without touching targets",
            "service_cli_test.test.service CLI rejects endpoint symlinks without connecting to their targets",
            "service_cli_test.test.service CLI reports overlong socket endpoints",
            "service_cli_test.test.service CLI rejects invalid components without filesystem changes",
            "service_cli_test.test.service CLI coexists named instances and isolates live service stops",
            "service_cli_test.test.service CLI resolves mob-selected stop without stopping current-mob service",
            "service_cli_test.test.service CLI concurrent failed launches share safe startup locks",
            "service_cli_test.test.service CLI retries successfully after a failed startup",
        } },
        .{ .name = "service-cli-lifecycle", .filters = &.{
            "service_cli_test.test.service CLI startup failure and connector signal lifetimes",
            "service_cli_test.test.service CLI startup interruption reaps a stubborn group descendant",
            "service_cli_test.test.service CLI startup timeout reaps a stubborn group descendant",
            "service_cli_test.test.service CLI connector SIGKILL closes control and reaps group descendant",
            "service_cli_test.test.service send broken output pipe reaps a stubborn group descendant",
            "service_cli_test.test.service CLI concurrent startup, detached reuse, peer stop, and stale recovery",
        } },
        .{ .name = "mcp-inline", .filters = &.{"command.mcp."} },
        .{ .name = "stdio-cli", .filters = &.{"mcp_stdio_owner_test."} },
        .{ .name = "protocol-cli", .filters = &.{"mcp_protocol_cli_test."} },
        .{ .name = "http-owner", .filters = &.{"mcp_http_owner_test."} },
        .{ .name = "resource", .filters = &.{"mcp_resource_test."} },
    }) |suite| {
        const filtered = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }), .filters = suite.filters });
        filtered.root_module.addOptions("build_options", test_build_options);
        filtered.root_module.addOptions("test_options", test_options);
        b.step(b.fmt("test-mcp-suite-{s}-compile", .{suite.name}), "Compile filtered MCP suite without running").dependOn(&filtered.step);
        const run_filtered = b.addRunArtifact(test_runner);
        run_filtered.addArtifactArg(filtered);
        b.step(b.fmt("test-mcp-suite-{s}", .{suite.name}), "Run filtered MCP suite under a 15-second process deadline").dependOn(&run_filtered.step);
    }
    b.step("test-mcp-suite-bounded-compile", "Compile the bounded CLI/unit test runner").dependOn(&test_runner.step);

    // Keep a focused I/O-contract target as well as the complete project suite.
    // Both enable the same concurrency that production commands require.
    const io_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/mcp_io_test.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const io_options = b.addOptions();
    io_options.addOptionPath("fixture", fixture.getEmittedBin());
    io_options.addOption([]const u8, "openssl", b.option([]const u8, "test-openssl", "OpenSSL s_server executable for live TLS tests") orelse "openssl");
    io_tests.root_module.addOptions("test_options", io_options);
    const run_io_tests = b.addRunArtifact(io_tests);
    b.step("test-mcp-io", "Run stdlib-only concurrent MCP I/O contracts").dependOn(&run_io_tests.step);
    const bounded_io = b.step("test-mcp-io-bounded", "Run concurrent MCP I/O contracts under a 15-second process deadline");
    const run_io_bounded = b.addRunArtifact(test_runner);
    run_io_bounded.addArtifactArg(io_tests);
    bounded_io.dependOn(&run_io_bounded.step);
    test_step.dependOn(&run_io_tests.step);
    b.step("test-mcp-io-compile", "Compile concurrent MCP I/O tests without running").dependOn(&io_tests.step);
    b.step("test-mcp-io-bounded-compile", "Compile concurrent MCP I/O tests for bounded execution").dependOn(&io_tests.step);

    const live_io_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/mcp_http_io_test.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    live_io_tests.root_module.addOptions("test_options", io_options);
    live_io_tests.root_module.addOptions("build_options", options(b, "", every, no_curl_dep, formats, "", layout, version, output_margin));
    live_io_tests.root_module.addAnonymousImport("tls_assets", .{
        .root_source_file = b.path("tests/fixtures/tls/assets.zig"),
    });
    // The live contracts test cancellation itself. A process-level deadline
    // must remain effective even when an in-task cancel/join proof wedges.
    const run_live = b.addRunArtifact(test_runner);
    run_live.addArtifactArg(live_io_tests);
    b.step("test-mcp-live", "Run bounded live I/O contracts (requires Unix/loopback sockets and openssl s_server)").dependOn(&run_live.step);
    const live_compile_step = b.step("test-mcp-live-compile", "Compile live stdlib I/O contracts without running");
    live_compile_step.dependOn(&live_io_tests.step);
    live_compile_step.dependOn(&test_runner.step);

    // A story file run straight through the machine, for working on the
    // machine itself rather than on m8 around it.
    const zrun = b.addExecutable(.{
        .name = "zrun",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zmachine/cli.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
        }),
    });
    const zrun_step = b.addRunArtifact(zrun);
    b.step("zrun", "Play a story file").dependOn(&zrun_step.step);
}

fn command(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    small: bool,
    output_margin: usize,
    name: []const u8,
    root: []const u8,
    which: []const u8,
    every: []const u8,
    no_curl_dep: bool,
    formats: Formats,
    split: []const u8,
    layout: Layout,
    version: []const u8,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
            // m8(parallelthreads) dispatches independent tool calls on threads.
            .strip = if (small) true else null,
        }),
    });
    // Mach-O retains local symbols with .strip alone. Drop them at link time
    // without requiring a host strip tool or removing unwind tables.
    exe.discard_local_symbols = small and target.result.os.tag == .macos;
    exe.root_module.addOptions("build_options", options(b, which, every, no_curl_dep, formats, split, layout, version, output_margin));
    return exe;
}

fn install(b: *std.Build, artifact: *std.Build.Step.Compile) *std.Build.Step {
    return &b.addInstallArtifact(artifact, .{}).step;
}

/// What a binary is told about its build: the one command it is, when it is a
/// command built on its own, the commands a launcher leaves to programs
/// beside it, and every command the sources hold.
fn options(
    b: *std.Build,
    which: []const u8,
    every: []const u8,
    no_curl_dep: bool,
    formats: Formats,
    split: []const u8,
    layout: Layout,
    version: []const u8,
    output_margin: usize,
) *std.Build.Step.Options {
    const o = b.addOptions();
    o.addOption(usize, "output_margin", output_margin);
    o.addOption([]const u8, "command", which);
    o.addOption([]const u8, "version", version);
    o.addOption([]const u8, "split", split);
    o.addOption([]const u8, "commands", every);
    o.addOption(bool, "no_curl_dep", no_curl_dep);
    o.addOption(bool, "format_openai_completions", formats.openai_completions);
    o.addOption(bool, "format_anthropic_messages", formats.anthropic_messages);
    o.addOption(bool, "format_openai_responses", formats.openai_responses);
    inline for (@typeInfo(Layout).@"struct".field_names, @typeInfo(Layout).@"struct".field_types) |name, field_type| {
        o.addOption(field_type, name, @field(layout, name));
    }
    return o;
}

/// The wire formats `encode` and `parse` are built with. `m8` is the language
/// itself, so it is not among the choices.
const Formats = struct {
    openai_completions: bool = false,
    anthropic_messages: bool = false,
    openai_responses: bool = false,
};

/// A small build that names none carries Responses and Chat Completions.
fn wireFormats(b: *std.Build, small: bool) Formats {
    const said = b.option(
        []const u8,
        "formats",
        "Wire formats to build in, comma-separated (default: all, or openai-responses,openai-completions with -Dsmall; m8 is always included)",
    ) orelse return if (small)
        .{ .openai_responses = true, .openai_completions = true }
    else
        .{ .openai_completions = true, .anthropic_messages = true, .openai_responses = true };

    var out: Formats = .{};
    var it = std.mem.tokenizeScalar(u8, said, ',');
    while (it.next()) |word| {
        const name = std.mem.trim(u8, word, " \t");
        if (name.len == 0 or std.mem.eql(u8, name, "m8")) continue;
        if (std.mem.eql(u8, name, "openai-completions")) {
            out.openai_completions = true;
        } else if (std.mem.eql(u8, name, "anthropic-messages")) {
            out.anthropic_messages = true;
        } else if (std.mem.eql(u8, name, "openai-responses")) {
            out.openai_responses = true;
        } else std.process.fatal(
            "-Dformats: no format named '{s}'; " ++
                "there are openai-completions, anthropic-messages and openai-responses",
            .{name},
        );
    }
    return out;
}

/// Every command there is, comma-separated: a file directly in `src/command`
/// is a command and is named for it, and whatever a command keeps to itself
/// is in a folder beneath. So this is read off the sources rather than kept,
/// and the registry's own test holds the two to each other.
fn commands(b: *std.Build) []const u8 {
    var dir = b.root.root_dir.handle.openDir(b.graph.io, "src/command", .{ .iterate = true }) catch
        @panic("src/command is missing");
    defer dir.close(b.graph.io);

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(b.graph.io) catch @panic("src/command could not be read")) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        names.append(b.allocator, b.dupe(entry.name[0 .. entry.name.len - ".zig".len])) catch @panic("OOM");
    }
    // A directory hands its entries back in no order, and a build option
    // that changed between two builds of the same sources would rebuild both.
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lessThan);
    return std.mem.join(b.allocator, ",", names.items) catch @panic("OOM");
}

fn among(names: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, names, ',');
    while (it.next()) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}

const Layout = struct {
    system_config_dir: []const u8,
    project_config_dir_name: []const u8,
    user_config_subpath: []const u8,
    user_data_subpath: []const u8,
    xdg: bool,
};

/// A build's date and source identity, embedded in every executable.
fn buildVersion(b: *std.Build) []const u8 {
    const date_raw = b.run(&.{ "date", "+%m.%d" });
    const date = std.mem.trim(u8, date_raw, "\r\n");

    var exit_code: u8 = undefined;
    const revision_raw = b.runAllowFail(&.{ "git", "rev-parse", "--short", "HEAD" }, &exit_code, .ignore) catch
        return b.fmt("{s}.unknown", .{date});
    const revision = std.mem.trim(u8, revision_raw, "\r\n");
    const revision_number = std.fmt.parseInt(u64, revision, 16) catch
        return b.fmt("{s}.{s}", .{ date, revision });
    const short_revision = base62(b, revision_number);

    const hash = dirtyHash(b) catch null;
    return if (hash) |value|
        b.fmt("{s}.{s}.{s}", .{ date, short_revision, base62(b, value) })
    else
        b.fmt("{s}.{s}", .{ date, short_revision });
}

/// Source changes can exceed Build.runAllowFail's capture limit. Hash the diff
/// as it arrives rather than gathering a potentially large patch in memory.
fn dirtyHash(b: *std.Build) !?u64 {
    const io = b.graph.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "git", "diff", "HEAD", "--binary" },
        .environ_map = &b.graph.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var reader = child.stdout.?.readerStreaming(io, &.{});
    const hash = try hashDiff(&reader.interface);
    const term = try child.wait(io);
    return if (term.success()) hash else null;
}

fn hashDiff(reader: *std.Io.Reader) !?u64 {
    var hash = std.hash.Wyhash.init(0);
    var buffer: [16384]u8 = undefined;
    var dirty = false;
    while (true) {
        const n = try reader.readSliceShort(&buffer);
        if (n == 0) break;
        dirty = true;
        hash.update(buffer[0..n]);
    }
    return if (dirty) hash.final() else null;
}

test "build version hashes large diffs without a child-output capture limit" {
    const bytes = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024 + 17);
    defer std.testing.allocator.free(bytes);
    for (bytes, 0..) |*byte, i| byte.* = @truncate(i * 37);
    var reader = std.Io.Reader.fixed(bytes);
    try std.testing.expectEqual(std.hash.Wyhash.hash(0, bytes), (try hashDiff(&reader)).?);
    var empty = std.Io.Reader.fixed("");
    try std.testing.expectEqual(@as(?u64, null), try hashDiff(&empty));
}

fn base62(b: *std.Build, value: u64) []const u8 {
    const alphabet = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    var buf: [11]u8 = undefined;
    var n = value;
    var start = buf.len;
    while (n != 0) {
        start -= 1;
        buf[start] = alphabet[@intCast(n % alphabet.len)];
        n /= alphabet.len;
    }
    if (start == buf.len) {
        start -= 1;
        buf[start] = alphabet[0];
    }
    return b.dupe(buf[start..]);
}

/// Home subpaths cannot escape HOME; the project name is one component.
fn validateSubpath(option: []const u8, path: []const u8, single: bool) void {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or
        std.mem.indexOfAny(u8, path, "\\:\x00") != null or path[path.len - 1] == '/')
        std.process.fatal("-D{s}: expected a relative directory path", .{option});
    var parts = std.mem.splitScalar(u8, path, '/');
    var count: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            std.process.fatal("-D{s}: expected normal directory components", .{option});
        count += 1;
    }
    if (single and count != 1)
        std.process.fatal("-D{s}: expected one directory name", .{option});
}
