//! Generic, protocol-blind local services.
//!
//! The service boundary is a Unix stream socket. This module deliberately
//! knows nothing about JSON-RPC: consumers provide the accepted-connection
//! handler, while the MCP adapter owns protocol/session behavior.

const std = @import("std");
const builtin = @import("builtin");
const api = @import("../api.zig");
const config = @import("../config.zig");
const small_sort = @import("../small_sort.zig");
const Ctx = api.Ctx;
const process = @import("service/process.zig");
const connection = @import("service/connection.zig");
const child_exchange = @import("service/exchange.zig");

pub const command_name = "service";

pub const command: api.Command = .{
    .name = command_name,
    .summary = "connect to and manage local byte-stream services",
    .takes = .nothing,
    .run = run,
    .help = help,
};

const SockAddrUn = std.posix.sockaddr.un;
const path_capacity: usize = @typeInfo(@FieldType(SockAddrUn, "path")).array.len;
/// Validate a single filesystem component (service name or instance).
pub fn validComponent(value: []const u8) bool {
    if (value.len == 0 or value.len > 128 or (value[0] == '.' or value[0] == '-')) return false;
    for (value) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return false;
    }
    return true;
}

/// Construct the endpoint while rejecting path traversal and ambiguous names.
pub fn socketPath(allocator: std.mem.Allocator, mob_dir: []const u8, name: []const u8, instance: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(mob_dir) or std.mem.indexOfAny(u8, mob_dir, "\x00\r\n") != null) return error.InvalidMobDirectory;
    if (!validComponent(name) or !validComponent(instance)) return error.InvalidComponent;
    const path = try std.fs.path.join(allocator, &.{ mob_dir, ".services", name, instance });
    errdefer allocator.free(path);
    if (path.len >= path_capacity) return error.SocketPathTooLong;
    return path;
}

fn validateSocketPath(path: []const u8) !void {
    if (path.len == 0 or path.len >= path_capacity) return error.SocketPathTooLong;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidSocketPath;
}

/// A listener keeps its filesystem identity alive until guarded cleanup runs.
pub const Listener = struct {
    server: std.Io.net.Server,
    endpoint: Endpoint,

    pub fn deinit(self: *Listener, io: std.Io) void {
        self.endpoint.deinit(io);
        self.server.deinit(io);
    }
};

/// Bind a user-only Unix listener with ownership-aware cleanup. Existing
/// endpoints are never unlinked: the launcher must first prove staleness.
pub fn listenRestricted(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !Listener {
    // UnixAddress.init uses a platform-independent maximum. Keep the native
    // pathname/NUL checks before passing it to the backend (Darwin is shorter).
    try validateSocketPath(path);
    const addr = try std.Io.net.UnixAddress.init(path);
    // Allocate before bind, so allocation failure cannot leave an endpoint.
    const z = try allocator.dupeSentinel(u8, path, 0);
    errdefer allocator.free(z);
    // Io has no per-listener filesystem permissions option. Restrict creation
    // itself, not just the later chmod, so there is no world-accessible window.
    var server = blk: {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const old_mask = linux.syscall1(.umask, 0o077);
            defer _ = linux.syscall1(.umask, old_mask);
            break :blk addr.listen(io, .{}) catch |err| {
                if (err == error.PermissionDenied or err == error.AccessDenied) return error.SocketsUnavailable;
                return err;
            };
        }
        const old_mask = std.posix.system.umask(0o077);
        defer _ = std.posix.system.umask(old_mask);
        break :blk addr.listen(io, .{}) catch |err| {
            if (err == error.PermissionDenied or err == error.AccessDenied) return error.SocketsUnavailable;
            return err;
        };
    };
    errdefer server.deinit(io);
    // If metadata cannot be established, leave the pathname alone rather than
    // guessing which endpoint to delete. A later launcher can recover staleness.
    const at_fdcwd = std.posix.AT.FDCWD;
    const stat = try metadata(at_fdcwd, z.ptr);
    const euid: u32 = std.posix.system.geteuid();
    if (stat.mode & 0o170000 != 0o140000 or stat.uid != euid) return error.InvalidSocketEndpoint;
    const endpoint: Endpoint = .{ .path = z, .allocator = allocator, .stat = stat };
    errdefer endpoint.remove(io);
    std.Io.Dir.cwd().setFilePermissions(io, z, .fromMode(0o600), .{}) catch return error.PermissionFailed;
    return .{ .server = server, .endpoint = endpoint };
}

const Metadata = struct { dev: u64, ino: u64, mode: u32, uid: u32, nlink: u64 };

fn metadata(fd: c_int, path: ?[*:0]const u8) !Metadata {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        const wanted: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .INO = true, .NLINK = true };
        const flags: u32 = if (path != null) linux.AT.SYMLINK_NOFOLLOW else linux.AT.EMPTY_PATH;
        if (linux.errno(linux.statx(fd, path orelse "", flags, wanted, &stat)) != .SUCCESS) return error.FileMetadataFailed;
        const mask: u32 = @bitCast(wanted);
        if (@as(u32, @bitCast(stat.mask)) & mask != mask) return error.FileMetadataFailed;
        return .{ .dev = (@as(u64, stat.dev_major) << 32) | stat.dev_minor, .ino = stat.ino, .mode = stat.mode, .uid = stat.uid, .nlink = stat.nlink };
    } else {
        var stat: std.posix.system.Stat = undefined;
        const result = if (path) |p| std.posix.system.fstatat(fd, p, &stat, std.posix.AT.SYMLINK_NOFOLLOW) else std.posix.system.fstat(fd, &stat);
        if (std.posix.errno(result) != .SUCCESS) return error.FileMetadataFailed;
        return .{ .dev = @as(u32, @bitCast(stat.dev)), .ino = stat.ino, .mode = stat.mode, .uid = stat.uid, .nlink = stat.nlink };
    }
}

/// Endpoint cleanup belongs to the server that bound it, not a later stop
/// command. A replaced socket or symlink must survive an older owner's exit.
pub const Endpoint = struct {
    path: [:0]const u8,
    allocator: std.mem.Allocator,
    stat: Metadata,

    pub fn deinit(self: Endpoint, io: std.Io) void {
        defer self.allocator.free(self.path);
        self.remove(io);
    }

    fn remove(self: Endpoint, io: std.Io) void {
        // Cleanup must still attempt removal after an I/O cancellation.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        const at_fdcwd = std.posix.AT.FDCWD;
        const current = metadata(at_fdcwd, self.path.ptr) catch return;
        if (current.dev == self.stat.dev and current.ino == self.stat.ino and current.mode & 0o170000 == 0o140000) {
            std.Io.Dir.cwd().deleteFile(io, self.path) catch {};
        }
    }
};

/// Connect before the existing one-second deadline or interruption. The returned
/// socket is blocking and close-on-exec; the caller owns it until relay or close.
pub fn connectSocket(io: std.Io, path: []const u8) !c_int {
    try validateSocketPath(path);
    const addr = try std.Io.net.UnixAddress.init(path);
    const signals = process.Signals.init();
    defer signals.deinit();
    try process.check();
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake });
    const stream = connected: {
        const Event = union(enum) { stream: anyerror!std.Io.net.Stream, interrupt: anyerror!void };
        var storage: [2]Event = undefined;
        var tasks = std.Io.Select(Event).init(io, &storage);
        // An interrupt can win after connect has already acquired its socket.
        // Join before returning and close any unclaimed successful completion.
        defer while (tasks.cancel()) |completion| switch (completion) {
            .stream => |result| if (result) |late| late.close(io) else |_| {},
            .interrupt => {},
        };
        try tasks.concurrent(.stream, connection.connect, .{ io, addr, deadline });
        try tasks.concurrent(.interrupt, process.awaitInterrupt, .{io});
        break :connected switch (try tasks.await()) {
            .stream => |result| result catch |err| switch (err) {
                error.FileNotFound, error.ConnectionRefused => return error.ConnectFailed,
                error.Timeout, error.WouldBlock => return error.ServiceBusy,
                error.AccessDenied, error.PermissionDenied => return error.PermissionDenied,
                else => return err,
            },
            .interrupt => |result| {
                try result;
                return error.Interrupted;
            },
        };
    };
    errdefer stream.close(io);
    try process.check();
    return stream.socket.handle;
}

/// Takes ownership of the connected socket; input/output remain borrowed.
/// The connector hands off a blocking socket. Like UnixAddress.connect,
/// the stdlib stream carries a placeholder IP address for its Unix handle.
pub fn relayFd(io: std.Io, fd: c_int, input_fd: c_int, output_fd: c_int) !void {
    const stream: std.Io.net.Stream = .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .loopback(0) } } };
    defer stream.close(io);
    const signals = process.Signals.init();
    defer signals.deinit();
    try process.check();
    const Event = union(enum) { relay: anyerror!void, interrupt: anyerror!void };
    var storage: [2]Event = undefined;
    var tasks = std.Io.Select(Event).init(io, &storage);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.relay, connection.relay, .{
        io,                                                                    stream,
        std.Io.File{ .handle = input_fd, .flags = .{ .nonblocking = false } }, std.Io.File{ .handle = output_fd, .flags = .{ .nonblocking = false } },
    });
    try tasks.concurrent(.interrupt, process.awaitInterrupt, .{io});
    switch (try tasks.await()) {
        .relay => |result| {
            try result;
            try process.check();
        },
        .interrupt => |result| {
            try result;
            return error.Interrupted;
        },
    }
}

fn help(ctx: Ctx, w: *std.Io.Writer) !void {
    _ = ctx;
    try w.writeAll(
        \\  m8 service connect [--mob MOB] NAME INSTANCE [-- CMD ...]
        \\  m8 service send [REQUEST] -- CMD ...
        \\  m8 service list [--active] [--mob MOB]
        \\  m8 service stop [--mob MOB] [NAME [INSTANCE]]
        \\
        \\Services are protocol-blind restricted Unix stream sockets. A connector
        \\passes the endpoint path on the service process's stdin. Stdin/stdout
        \\bytes are relayed unchanged; EOF half-closes only the socket write side.
        \\
        \\`connect` starts a service on demand using CMD or core/services/NAME.json.
        \\Each config file has a `command` argv array and optional string
        \\`environment` object. Explicit CMD replaces configured argv while keeping
        \\the configured environment. New services get TMPDIR from the selected mob's
        \\.mob-space directory; --mob also sets M8_MOB_ST8_DIR to the mob's config root.
        \\Existing live services are always reused.
        \\
        \\Endpoints live below M8_MOB_DIR/.services/NAME/INSTANCE. Names and
        \\instances use ASCII letters/digits, '-', '_', '.' and cannot start with
        \\'.' or '-'. The mob directory must be absolute. Directory/endpoint
        \\symlinks are rejected; sockets must fit the native Unix path limit.
        \\
        \\Startup has a five-second socket deadline and a ten-second lock deadline.
        \\Launch output is detached; connector diagnostics go only to stderr.
        \\Once connected, interruption closes the connection, not the service.
        \\`send` drains stdout/stderr independently and forwards interruptions
        \\to its child process group. Nonzero/signal exit statuses are preserved.
        \\
        \\`list` shows configured names; `list --active` shows live endpoints as MOB NAME INSTANCE.
        \\Active listing and stop use M8_MOB_DIR when set, otherwise all discovered mobs;
        \\pass `--mob MOB` to select one mob.
        \\`connect` uses `--mob MOB` when given, otherwise M8_MOB_DIR. Without either,
        \\it can only connect to a unique live endpoint, as shown by `list --active`.
        \\`stop` identifies the socket peer and sends SIGINT on Linux/macOS.
        \\
    );
}

/// Command entry point. Generic service management is intentionally byte-only;
/// no wire protocol is interpreted here.
pub fn main(ctx: Ctx) !u8 {
    if (ctx.args.len == 0 or std.mem.eql(u8, ctx.args[0], "--help")) {
        try help(ctx, ctx.out);
        return 0;
    }
    const op = ctx.args[0];
    if (std.mem.eql(u8, op, "--supervise")) {
        if (ctx.args.len < 3) return error.InvalidServiceLaunch;
        try validateSocketPath(ctx.args[1]);
        if (std.mem.indexOfAny(u8, ctx.args[1], "\r\n") != null) return error.InvalidSocketPath;
        return if (comptime builtin.os.tag == .linux)
            @call(.never_inline, process.supervise, .{ ctx, ctx.args[2..], ctx.args[1] })
        else
            process.supervise(ctx, ctx.args[2..], ctx.args[1]);
    }
    if (std.mem.eql(u8, op, "connect")) return if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .aarch64)
        @call(.never_inline, connectCommand, .{ ctx, ctx.args[1..] })
    else
        connectCommand(ctx, ctx.args[1..]);
    if (std.mem.eql(u8, op, "send")) {
        const args = ctx.args[1..];
        if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .x86_64)
            return @call(.never_inline, sendCommand, .{ ctx, args });
        return sendCommand(ctx, args);
    }
    if (std.mem.eql(u8, op, "list")) return listCommand(ctx, ctx.args[1..]);
    if (std.mem.eql(u8, op, "stop")) return stopCommand(ctx, ctx.args[1..]);
    try ctx.err.print("m8 service: unknown operation '{s}' (expected connect, send, list, or stop)\n", .{op});
    return 2;
}

fn run(ctx: Ctx) !u8 {
    const signals = process.Signals.init();
    defer signals.deinit();
    return main(ctx) catch |err| {
        if (err == error.Interrupted) return process.interruptStatus();
        if (err == error.ServiceLaunchFailed) {
            try ctx.err.writeAll("m8 service: launch failed or service exited before its socket was ready\n");
            return 1;
        }
        try ctx.err.print("m8 service: {s}\n", .{@errorName(err)});
        return 1;
    };
}

fn mobDir(ctx: Ctx) ![]const u8 {
    const dir = ctx.env.get("M8_MOB_DIR") orelse return error.MissingMobDirectory;
    if (!std.fs.path.isAbsolute(dir) or std.mem.indexOfAny(u8, dir, "\x00\r\n") != null) return error.InvalidMobDirectory;
    return dir;
}

/// Open below an already trusted mob directory without following a service
/// directory symlink. Permissions are narrowed on the owned inode, never on a
/// pathname supplied by a symlink, and never widened by cleanup or listing.
fn privateChild(ctx: Ctx, parent: std.Io.Dir, name: []const u8, create: bool, iterate: bool) !std.Io.Dir {
    if (create) parent.createDir(ctx.io, name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    // Permission narrowing needs a chmod-capable handle, not Linux O_PATH.
    const dir = try parent.openDir(ctx.io, name, .{ .follow_symlinks = false, .iterate = iterate or create });
    errdefer dir.close(ctx.io);
    const stat = try metadata(dir.handle, null);
    const euid: u32 = std.posix.system.geteuid();
    if (stat.uid != euid) return error.UnsafeServiceDirectory;
    if (stat.mode & 0o700 != 0o700) return error.UnsafeServiceDirectory;
    if (stat.mode & 0o7777 != 0o700) {
        if (!create) return error.UnsafeServiceDirectory;
        dir.setPermissions(ctx.io, .fromMode(0o700)) catch return error.UnsafeServiceDirectory;
    }
    return dir;
}

fn servicesDir(ctx: Ctx, mob: []const u8, create: bool) !std.Io.Dir {
    const dir = try std.Io.Dir.cwd().openDir(ctx.io, mob, .{});
    defer dir.close(ctx.io);
    return privateChild(ctx, dir, ".services", create, true);
}

/// Keep the connection used to identify the live endpoint. Inferred mobs
/// never go through startup, even if the listener closes during discovery.
fn connectExisting(ctx: Ctx, name: []const u8, instance: []const u8) !c_int {
    if (!validComponent(name) or !validComponent(instance)) return error.InvalidComponent;
    var chosen: ?c_int = null;
    errdefer if (chosen) |fd| std.Io.Threaded.closeFd(fd);
    for (try mobRoots(ctx, null)) |target| {
        var root = servicesDir(ctx, target.path, false) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer root.close(ctx.io);
        var dir = privateChild(ctx, root, name, false, true) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer dir.close(ctx.io);
        const path = try std.fs.path.join(ctx.arena, &.{ target.path, ".services", name, instance });
        const fd = (endpointSocket(ctx, dir, instance, path) catch |err| switch (err) {
            error.EndpointIsNotSocket => continue,
            else => return err,
        }) orelse continue;
        if (chosen != null) {
            std.Io.Threaded.closeFd(fd);
            return error.AmbiguousMobDirectory;
        }
        chosen = fd;
    }
    return chosen orelse error.MissingMobDirectory;
}

fn connectCommand(ctx: Ctx, args: []const []const u8) !u8 {
    var rest = args;
    var mob: ?[]const u8 = null;
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "--mob")) {
        if (rest.len < 2) return usage(ctx, "service connect [--mob MOB] NAME INSTANCE [-- SERVICE_CMD ...]");
        mob = rest[1];
        rest = rest[2..];
    }
    if (rest.len < 2) return usage(ctx, "service connect [--mob MOB] NAME INSTANCE [-- SERVICE_CMD ...]");
    const name = rest[0];
    const instance = rest[1];
    var override: ?[]const []const u8 = null;
    if (rest.len > 2) {
        if (!std.mem.eql(u8, rest[2], "--") or rest.len < 4) return usage(ctx, "service connect [--mob MOB] NAME INSTANCE [-- SERVICE_CMD ...]");
        override = rest[3..];
    }
    const fd = selected: {
        const target = if (mob) |selected|
            try namedMob(ctx, selected)
        else if (ctx.env.get("M8_MOB_DIR") != null)
            try ambientMob(ctx)
        else
            break :selected try connectExisting(ctx, name, instance);
        const path = socketPath(ctx.arena, target.path, name, instance) catch |err| {
            if (err == error.SocketPathTooLong) {
                try ctx.err.print("m8 service: Unix socket path is too long (maximum {d} bytes): {s}/.services/{s}/{s}\n", .{ path_capacity - 1, target.path, name, instance });
                return 1;
            }
            return err;
        };
        var root = try servicesDir(ctx, target.path, true);
        defer root.close(ctx.io);
        var dir = try privateChild(ctx, root, name, true, false);
        defer dir.close(ctx.io);
        break :selected try connectOrStart(ctx, dir, target, path, name, instance, override);
    };
    // Startup lock and launcher are gone before relaying the first request.
    try relayFd(ctx.io, fd, 0, 1);
    return 0;
}

fn existingSocket(io: std.Io, path: []const u8) !?c_int {
    return (if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .x86_64)
        @call(.never_inline, connectSocket, .{ io, path })
    else
        connectSocket(io, path)) catch |err| {
        if (err == error.ConnectFailed) return null;
        return err;
    };
}

fn endpointSocket(ctx: Ctx, dir: std.Io.Dir, instance: []const u8, path: []const u8) !?c_int {
    const stat = dir.statFile(ctx.io, instance, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .unix_domain_socket) return error.EndpointIsNotSocket;
    return existingSocket(ctx.io, path);
}

fn connectOrStart(ctx: Ctx, dir: std.Io.Dir, target: MobRoot, path: []const u8, name: []const u8, instance: []const u8, override: ?[]const []const u8) !c_int {
    if (try endpointSocket(ctx, dir, instance, path)) |fd| return fd;
    // Locks have a reserved directory, not a suffix that can collide with a
    // legitimate instance name (for example an instance named "0.starting").
    var locks = try privateChild(ctx, dir, ".locks", true, false);
    defer locks.close(ctx.io);
    const lock_file = lock_open: for (0..10) |attempt| {
        try process.check();
        // Exclusive creation is non-truncating and cannot replace/follow an
        // existing symlink. If the name already exists, open that inode with
        // symlink following explicitly disabled.
        const file = locks.createFile(ctx.io, instance, .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        }) catch |create_err| switch (create_err) {
            error.PathAlreadyExists => locks.openFile(ctx.io, instance, .{
                .mode = .read_write,
                .follow_symlinks = false,
            }) catch |open_err| {
                if (open_err == error.FileNotFound and attempt < 9) {
                    try std.Io.sleep(ctx.io, .fromMilliseconds(20), .awake);
                    continue;
                }
                try ctx.err.print("m8 service: startup lock open failed: {s}\n", .{@errorName(open_err)});
                return error.ServiceLockFailed;
            },
            error.FileNotFound => {
                if (attempt < 9) {
                    try std.Io.sleep(ctx.io, .fromMilliseconds(20), .awake);
                    continue;
                }
                try ctx.err.print("m8 service: startup lock open failed: {s}\n", .{@errorName(create_err)});
                return error.ServiceLockFailed;
            },
            else => {
                try ctx.err.print("m8 service: startup lock open failed: {s}\n", .{@errorName(create_err)});
                return error.ServiceLockFailed;
            },
        };
        break :lock_open file;
    } else return error.ServiceLockFailed;
    defer lock_file.close(ctx.io);
    const lock_fd = lock_file.handle;
    const lock_stat = try metadata(lock_fd, null);
    const euid: u32 = std.posix.system.geteuid();
    if (lock_stat.uid != euid or lock_stat.mode & 0o170000 != 0o100000 or lock_stat.nlink != 1) {
        try ctx.err.print("m8 service: unsafe startup lock: uid={d} mode={o} links={d}\n", .{ lock_stat.uid, lock_stat.mode, lock_stat.nlink });
        return error.ServiceLockFailed;
    }
    lock_file.setPermissions(ctx.io, .fromMode(0o600)) catch |err| {
        try ctx.err.print("m8 service: startup lock chmod failed: {s}\n", .{@errorName(err)});
        return error.ServiceLockFailed;
    };
    for (0..500) |_| {
        try process.check();
        if (try lock_file.tryLock(ctx.io, .exclusive)) break;
        if (try endpointSocket(ctx, dir, instance, path)) |fd| return fd;
        try std.Io.sleep(ctx.io, .fromMilliseconds(20), .awake);
    } else return error.ServiceStartupTimedOut;
    defer lock_file.unlock(ctx.io);
    if (try endpointSocket(ctx, dir, instance, path)) |fd| return fd;
    const configured = try configuredService(ctx, name);
    const argv = override orelse if (configured) |entry| entry.argv else {
        try ctx.err.print("m8 service: no launch command configured for '{s}'\n", .{name});
        return error.MissingServiceCommand;
    };
    // A refused connect is evidence of a stale listener; failure to identify a
    // peer is not. Check the inode again before removing only this endpoint.
    try removeStale(ctx, dir, instance, path);
    var overlays: std.ArrayList(api.EnvVar) = .empty;
    try overlays.appendSlice(ctx.arena, ctx.extra_env);
    if (configured) |entry| if (entry.environment) |environment| {
        var it = environment.iterator();
        while (it.next()) |pair| try overlays.append(ctx.arena, .{ .key = pair.key_ptr.*, .value = pair.value_ptr.string });
    };
    try overlays.append(ctx.arena, .{ .key = "TMPDIR", .value = try config.mobHomeTmp(ctx.arena, ctx.io, target.path) });
    if (target.config_root) |root| try overlays.append(ctx.arena, .{ .key = "M8_MOB_ST8_DIR", .value = root });
    try overlays.append(ctx.arena, .{ .key = "M8_SERVICE_SOCKET", .value = path });
    const env = try api.childEnvironment(ctx.arena, ctx, overlays.items);
    var startup = try process.launch(ctx, argv, env, path);
    defer _ = startup.finish(false);
    const fd: ?c_int = ready: for (0..250) |_| {
        try startup.checkAlive();
        const connected = endpointSocket(ctx, dir, instance, path) catch |err| {
            // A full backlog is a live listener. Release its supervisor rather
            // than stopping a service that other callers are already using.
            if (err == error.ServiceBusy) break :ready null;
            return err;
        };
        if (connected) |socket| break :ready socket;
        try std.Io.sleep(ctx.io, .fromMilliseconds(20), .awake);
    } else {
        try ctx.err.print("m8 service: service did not create its socket at {s}\n", .{path});
        return error.ServiceStartupTimedOut;
    };
    if (!startup.finish(true)) {
        if (fd) |socket| (std.Io.File{ .handle = socket, .flags = .{ .nonblocking = false } }).close(ctx.io);
        return error.ServiceLaunchFailed;
    }
    return fd orelse error.ServiceBusy;
}

fn removeStale(ctx: Ctx, dir: std.Io.Dir, instance: []const u8, path: []const u8) !void {
    const before = dir.statFile(ctx.io, instance, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (before.kind != .unix_domain_socket) return error.EndpointIsNotSocket;
    if (try existingSocket(ctx.io, path)) |fd| {
        std.Io.Threaded.closeFd(fd);
        return error.ServiceAlreadyRunning;
    }
    const after = try dir.statFile(ctx.io, instance, .{ .follow_symlinks = false });
    if (before.inode != after.inode or after.kind != .unix_domain_socket) return error.EndpointChanged;
    try dir.deleteFile(ctx.io, instance);
}

fn sendCommand(ctx: Ctx, args: []const []const u8) !u8 {
    // Positions, not a scan, distinguish an explicitly supplied "--" request
    // from the separator in `send -- -- CMD ...`.
    const sep: usize = if (args.len > 1 and std.mem.eql(u8, args[1], "--")) 1 else if (args.len > 0 and std.mem.eql(u8, args[0], "--")) 0 else return usage(ctx, "service send [REQUEST] -- CMD ...");
    if (args.len <= sep + 1) return usage(ctx, "service send [REQUEST] -- CMD ...");
    const env = try api.childEnvironment(ctx.arena, ctx, ctx.extra_env);
    const signals = process.Signals.init();
    defer signals.deinit();
    if (process.wakeFd() < 0) return error.WakeUnavailable;
    // Ignored signals survive exec, unlike our interrupt handlers.
    process.defaultPipeSignal();
    var child = std.process.spawn(ctx.io, .{
        .argv = args[sep + 1 ..],
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| {
        process.ignorePipeSignal();
        return err;
    };
    // Reinstall SIGPIPE protection after the child has inherited the default.
    process.ignorePipeSignal();
    const pid = child.id.?;
    var succeeded = false;
    defer {
        if (!succeeded) {
            process.stopGroup(ctx.io, pid, child.id != null);
            child.id = null;
        }
        if (child.stdin) |input| input.close(ctx.io);
        if (child.stdout) |output| output.close(ctx.io);
        if (child.stderr) |diagnostics| diagnostics.close(ctx.io);
    }
    try ctx.out.flush();
    try ctx.err.flush();
    const Event = union(enum) { relay: anyerror!bool, interrupt: anyerror!void };
    var storage: [2]Event = undefined;
    var tasks = std.Io.Select(Event).init(ctx.io, &storage);
    // Settle relay tasks before child/group cleanup, including when interruption
    // wins. The child exchange transfers and closes only child-owned pipes.
    defer tasks.cancelDiscard();
    const input: child_exchange.RelayInput = if (sep == 1) .{ .bytes = args[0] } else .{ .file = .stdin() };
    try tasks.concurrent(.relay, child_exchange.relay, .{ ctx.io, &child, input, std.Io.File.stdout(), std.Io.File.stderr() });
    try tasks.concurrent(.interrupt, process.awaitInterrupt, .{ctx.io});
    const rejected = switch (try tasks.await()) {
        .relay => |result| try result,
        .interrupt => |result| {
            try result;
            return error.Interrupted;
        },
    };
    tasks.cancelDiscard();
    const status = try process.wait(ctx.io, &child);
    if (status == 0 and rejected) return error.WriteFailed;
    succeeded = true;
    return status;
}

const ConfiguredService = struct {
    argv: []const []const u8,
    environment: ?std.json.ObjectMap,
};

/// `core/services/NAME.json` uses one named object per file with `command`
/// (or `argv`) and an optional string-valued `environment` object. A nearer
/// file of the same name replaces a farther one, matching core config
/// discovery precedence; names from different layers are never merged.
fn servicesNames(ctx: Ctx) ![][]const u8 {
    const cores = try config.coreDirs(ctx.arena, ctx.io, ctx.env);
    var names: std.ArrayList([]const u8) = .empty;
    var i = cores.len;
    while (i > 0) {
        i -= 1;
        const dir = try std.fs.path.join(ctx.arena, &.{ cores[i], "services" });
        var handle = std.Io.Dir.cwd().openDir(ctx.io, dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer handle.close(ctx.io);
        var it = handle.iterate();
        while (try it.next(ctx.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const name = try ctx.arena.dupe(u8, entry.name[0 .. entry.name.len - ".json".len]);
            if (!validComponent(name)) return error.InvalidServicesConfig;
            var duplicate = false;
            for (names.items) |existing| if (std.mem.eql(u8, existing, name)) {
                duplicate = true;
                break;
            };
            if (!duplicate) try names.append(ctx.arena, name);
        }
    }
    return names.toOwnedSlice(ctx.arena);
}

fn configuredService(ctx: Ctx, name: []const u8) !?ConfiguredService {
    if (!validComponent(name)) return error.InvalidServicesConfig;
    const cores = try config.coreDirs(ctx.arena, ctx.io, ctx.env);
    var entry: ?std.json.Value = null;
    var i = cores.len;
    while (i > 0) {
        i -= 1;
        const dir = try std.fs.path.join(ctx.arena, &.{ cores[i], "services" });
        const file = try std.fmt.allocPrint(ctx.arena, "{s}/{s}.json", .{ dir, name });
        const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, file, ctx.arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound, error.IsDir => continue,
            else => return err,
        };
        entry = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, bytes, .{});
    }
    const value = entry orelse return null;
    if (value != .object) return error.InvalidServicesConfig;
    const object = value.object;
    const command_value = object.get("command") orelse object.get("argv") orelse return error.InvalidServicesConfig;
    if (command_value != .array or command_value.array.items.len == 0) return error.InvalidServicesConfig;
    const argv = try ctx.arena.alloc([]const u8, command_value.array.items.len);
    for (command_value.array.items, argv) |item, *word| {
        if (item != .string) return error.InvalidServicesConfig;
        word.* = item.string;
    }
    if (argv[0].len == 0) return error.InvalidServicesConfig;
    var environment: ?std.json.ObjectMap = null;
    if (object.get("environment") orelse object.get("env")) |env_value| {
        if (env_value != .object) return error.InvalidServicesConfig;
        environment = env_value.object;
        var it = env_value.object.iterator();
        while (it.next()) |pair| if (pair.value_ptr.* != .string) return error.InvalidServicesConfig;
    }
    return .{ .argv = argv, .environment = environment };
}

const MobRoot = struct { name: []const u8, path: []const u8, config_root: ?[]const u8 = null };

fn namedMob(ctx: Ctx, name: []const u8) !MobRoot {
    const lookup = try std.fmt.allocPrint(ctx.arena, "{s}/lookup", .{name});
    const parsed = config.mobName(lookup) orelse return error.InvalidMob;
    if (!std.mem.eql(u8, parsed, name)) return error.InvalidMob;
    const dirs = try config.discover(ctx.arena, ctx.io, ctx.env);
    const paths = (try config.mobPaths(ctx.arena, ctx.io, dirs, lookup)) orelse return error.UnknownMob;
    return .{ .name = name, .path = paths.home, .config_root = paths.config_root };
}

fn ambientMob(ctx: Ctx) !MobRoot {
    const path = try mobDir(ctx);
    return .{ .name = std.fs.path.basename(std.fs.path.dirname(path) orelse path), .path = path };
}

fn mobRoots(ctx: Ctx, requested: ?[]const u8) ![]const MobRoot {
    if (requested) |name| return ctx.arena.dupe(MobRoot, &.{try namedMob(ctx, name)});
    if (ctx.env.get("M8_MOB_DIR") != null) return ctx.arena.dupe(MobRoot, &.{try ambientMob(ctx)});
    var roots: std.ArrayList(MobRoot) = .empty;
    const dirs = try config.discover(ctx.arena, ctx.io, ctx.env);
    if (dirs.data_root) |data_root| {
        const mobs = try std.fs.path.join(ctx.arena, &.{ data_root, "mobs" });
        var maybe_dir: ?std.Io.Dir = std.Io.Dir.cwd().openDir(ctx.io, mobs, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (maybe_dir) |*dir| {
            defer dir.close(ctx.io);
            var it = dir.iterate();
            while (try it.next(ctx.io)) |entry| if (entry.kind == .directory and validComponent(entry.name)) try roots.append(ctx.arena, .{ .name = try ctx.arena.dupe(u8, entry.name), .path = try std.fs.path.join(ctx.arena, &.{ mobs, entry.name }) });
        }
    }
    for (dirs.roots) |config_root| {
        const authored = try std.fs.path.join(ctx.arena, &.{ config_root, "mobs" });
        var dir = std.Io.Dir.cwd().openDir(ctx.io, authored, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(ctx.io);
        var it = dir.iterate();
        while (try it.next(ctx.io)) |entry| {
            if (entry.kind != .directory or !validComponent(entry.name)) continue;
            const lookup = try std.fmt.allocPrint(ctx.arena, "{s}/lookup", .{entry.name});
            const path = (try config.mobHome(ctx.arena, ctx.io, dirs, lookup)) orelse continue;
            var duplicate = false;
            for (roots.items) |existing| if (std.mem.eql(u8, existing.path, path)) {
                duplicate = true;
                break;
            };
            if (!duplicate) try roots.append(ctx.arena, .{ .name = try ctx.arena.dupe(u8, entry.name), .path = path });
        }
    }
    return roots.toOwnedSlice(ctx.arena);
}

fn listCommand(ctx: Ctx, args: []const []const u8) !u8 {
    var active_only = false;
    var mob: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--active")) {
            if (active_only) return usage(ctx, "service list [--active] [--mob MOB]");
            active_only = true;
        } else if (std.mem.eql(u8, args[i], "--mob")) {
            i += 1;
            if (i == args.len or mob != null) return usage(ctx, "service list [--active] [--mob MOB]");
            mob = args[i];
        } else return usage(ctx, "service list [--active] [--mob MOB]");
    }
    if (!active_only) {
        if (mob != null) return usage(ctx, "service list [--active] [--mob MOB]");
        const configured_names = try servicesNames(ctx);
        if (configured_names.len == 0) return 0;
        small_sort.names(configured_names);
        for (configured_names) |name| try ctx.out.print("{s}\n", .{name});
        try ctx.out.flush();
        return 0;
    }
    const roots = try mobRoots(ctx, mob);
    var active: std.ArrayList([]const u8) = .empty;
    for (roots) |target| {
        const service_root = try std.fs.path.join(ctx.arena, &.{ target.path, ".services" });
        var dir = servicesDir(ctx, target.path, false) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        };
        defer dir.close(ctx.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(ctx.io)) |entry| if (entry.kind == .directory and validComponent(entry.name)) try names.append(ctx.arena, try ctx.arena.dupe(u8, entry.name));
        for (names.items) |name| {
            const service_dir = try std.fs.path.join(ctx.arena, &.{ service_root, name });
            var sub = try privateChild(ctx, dir, name, false, true);
            defer sub.close(ctx.io);
            var si = sub.iterate();
            while (try si.next(ctx.io)) |entry| {
                if (entry.kind != .unix_domain_socket or !validComponent(entry.name)) continue;
                const endpoint = try std.fs.path.join(ctx.arena, &.{ service_dir, entry.name });
                if ((try peerPid(ctx.io, endpoint)) != null) try active.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s} {s} {s}", .{ target.name, name, entry.name }));
            }
        }
    }
    small_sort.names(active.items);
    for (active.items) |item| try ctx.out.print("{s}\n", .{item});
    try ctx.out.flush();
    return 0;
}

fn stopCommand(ctx: Ctx, args: []const []const u8) !u8 {
    var mob: ?[]const u8 = null;
    var positional: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--mob")) {
            i += 1;
            if (i == args.len or mob != null) return usage(ctx, "service stop [--mob MOB] [NAME [INSTANCE]]");
            mob = args[i];
        } else if (std.mem.startsWith(u8, args[i], "-")) return usage(ctx, "service stop [--mob MOB] [NAME [INSTANCE]]") else try positional.append(ctx.arena, args[i]);
    }
    if (positional.items.len > 2) return usage(ctx, "service stop [--mob MOB] [NAME [INSTANCE]]");
    for (positional.items) |component| if (!validComponent(component)) return error.InvalidComponent;
    const roots = try mobRoots(ctx, mob);
    var stopped: usize = 0;
    for (roots) |target| {
        const services = try std.fs.path.join(ctx.arena, &.{ target.path, ".services" });
        var dir = servicesDir(ctx, target.path, false) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        };
        defer dir.close(ctx.io);
        var names = dir.iterate();
        while (try names.next(ctx.io)) |name_entry| {
            if (name_entry.kind != .directory or !validComponent(name_entry.name)) continue;
            if (positional.items.len > 0 and !std.mem.eql(u8, name_entry.name, positional.items[0])) continue;
            const service_dir = try std.fs.path.join(ctx.arena, &.{ services, name_entry.name });
            var instances = try privateChild(ctx, dir, name_entry.name, false, true);
            defer instances.close(ctx.io);
            var it = instances.iterate();
            while (try it.next(ctx.io)) |entry| {
                if (entry.kind != .unix_domain_socket or !validComponent(entry.name)) continue;
                if (positional.items.len > 1 and !std.mem.eql(u8, entry.name, positional.items[1])) continue;
                const path = try std.fs.path.join(ctx.arena, &.{ service_dir, entry.name });
                if (try peerPid(ctx.io, path)) |pid| {
                    std.posix.kill(pid, .INT) catch return error.ServiceSignalFailed;
                    stopped += 1;
                }
            }
        }
    }
    if (stopped == 0 and positional.items.len > 0) {
        try ctx.err.writeAll("m8 service stop: no matching live service\n");
        return 1;
    }
    return 0;
}

fn peerPid(io: std.Io, path: []const u8) !?c_int {
    const fd = (try existingSocket(io, path)) orelse return null;
    defer std.Io.Threaded.closeFd(fd);
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return null;
    return try @import("service/connection.zig").peerPid(fd);
}

fn usage(ctx: Ctx, text: []const u8) !u8 {
    try ctx.err.print("usage: m8 {s}\n", .{text});
    return 2;
}
test "Unix socket address matches the native sockaddr_un layout" {
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(SockAddrUn, "path"));
    if (builtin.os.tag == .macos) {
        try std.testing.expectEqual(@as(usize, 106), @sizeOf(SockAddrUn));
        try std.testing.expectEqual(@as(usize, 104), path_capacity);
    } else if (builtin.os.tag == .linux) {
        try std.testing.expectEqual(@as(usize, 110), @sizeOf(SockAddrUn));
        try std.testing.expectEqual(@as(usize, 108), path_capacity);
    }
}

test "service path components reject traversal and ambiguous components" {
    try std.testing.expect(validComponent("my-service_2.v1"));
    try std.testing.expect(!validComponent(""));
    try std.testing.expect(!validComponent(".."));
    try std.testing.expect(!validComponent("../outside"));
    try std.testing.expect(!validComponent("a/b"));
    try std.testing.expect(!validComponent("--help"));
    try std.testing.expect(validComponent("0.starting"));
}

test "socket path is bounded and joins expected endpoint" {
    const path = try socketPath(std.testing.allocator, "/mob", "demo", "0");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/mob/.services/demo/0", path);
    try std.testing.expectError(error.InvalidComponent, socketPath(std.testing.allocator, "/mob", "..", "0"));
    try std.testing.expectError(error.InvalidMobDirectory, socketPath(std.testing.allocator, "relative", "demo", "0"));
    try std.testing.expectError(error.InvalidMobDirectory, socketPath(std.testing.allocator, "/mob\n", "demo", "0"));
    try std.testing.expectError(error.InvalidMobDirectory, socketPath(std.testing.allocator, "/mob\x00outside", "demo", "0"));
    const long = try std.testing.allocator.alloc(u8, 100);
    defer std.testing.allocator.free(long);
    @memset(long, '/');
    try std.testing.expectError(error.SocketPathTooLong, socketPath(std.testing.allocator, long, "demo", "0"));
}

test {
    _ = @import("service/tests/process_test.zig");
}

test "startup lock reuses its inode without truncation and closes on failure" {
    var invocation = try @import("../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var locks = try privateChild(ctx, tmp.dir, ".locks", true, false);
    defer locks.close(ctx.io);
    const file = try locks.createFile(ctx.io, "0", .{ .read = true });
    defer file.close(ctx.io);
    try file.writeStreamingAll(ctx.io, "keep this lock inode");
    const before = try file.stat(ctx.io);
    for (0..2) |_| {
        // No endpoint and no configured command: acquire/release the lock,
        // but never reach process launch or require local socket permission.
        try std.testing.expectError(error.MissingServiceCommand, connectOrStart(ctx, tmp.dir, .{ .name = "test", .path = "/unused-home" }, "/unused", "demo", "0", null));
        const after = try locks.statFile(ctx.io, "0", .{ .follow_symlinks = false });
        try std.testing.expectEqual(before.inode, after.inode);
        try std.testing.expectEqual(before.size, after.size);
        try std.testing.expect(try file.tryLock(ctx.io, .exclusive));
        file.unlock(ctx.io);
    }
}

test "startup lock rejects symlinks and multiply linked files without modifying them" {
    var invocation = try @import("../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var locks = try privateChild(ctx, tmp.dir, ".locks", true, false);
    defer locks.close(ctx.io);
    const file = try locks.createFile(ctx.io, "target", .{ .read = true });
    defer file.close(ctx.io);
    try file.writeStreamingAll(ctx.io, "untouched");
    const before = try file.stat(ctx.io);
    try locks.symLink(ctx.io, "target", "symlink", .{});
    try locks.hardLink("target", locks, "hardlink", ctx.io, .{});
    for ([_][]const u8{ "symlink", "hardlink" }) |name| {
        try std.testing.expectError(error.ServiceLockFailed, connectOrStart(ctx, tmp.dir, .{ .name = "test", .path = "/unused-home" }, "/unused", "demo", name, null));
    }
    const after = try file.stat(ctx.io);
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectEqual(before.size, after.size);
    try std.testing.expectEqual(before.permissions, after.permissions);
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try locks.statFile(ctx.io, "symlink", .{ .follow_symlinks = false })).kind);
    try std.testing.expectEqual(@as(std.Io.File.NLink, 2), after.nlink);
}

test "typed Unix listener restricts access, accepts streams, and preserves a replacement" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "socket" });
    defer a.free(path);
    var listener = listenRestricted(io, a, path) catch |err| switch (err) {
        error.SocketsUnavailable => return error.SkipZigTest,
        else => return err,
    };
    var closed = false;
    defer if (!closed) listener.deinit(io);
    const at_fdcwd = std.posix.AT.FDCWD;
    const stat = try metadata(at_fdcwd, listener.endpoint.path.ptr);
    try std.testing.expectEqual(@as(u32, 0o600), stat.mode & 0o7777);
    // Exercise both the typed std.Io socket path and the service connector.
    // Descriptor flags are backend implementation details. Successful
    // accept/connect and scoped close exercise the resource lifetime here;
    // byte-stream behavior is covered by service/connection.zig's relay tests.
    const addr = try std.Io.net.UnixAddress.init(path);
    const client = try addr.connect(io);
    defer client.close(io);
    const accepted = try listener.server.accept(io);
    defer accepted.close(io);
    const connected = try connectSocket(io, path);
    defer (std.Io.File{ .handle = connected, .flags = .{ .nonblocking = false } }).close(io);
    const native_accepted = try listener.server.accept(io);
    defer native_accepted.close(io);
    // Closing each side releases its owned connection without affecting the
    // listener or the endpoint cleanup obligation.
    const absent = try std.fs.path.join(a, &.{ root, "absent" });
    defer a.free(absent);
    try std.testing.expectError(error.ConnectFailed, connectSocket(io, absent));
    // Cleanup owns the bound inode, not any later replacement at its pathname.
    try tmp.dir.rename("socket", tmp.dir, "old-socket", io);
    const replacement = try tmp.dir.createFile(io, "socket", .{});
    replacement.close(io);
    listener.deinit(io);
    closed = true;
    try std.testing.expectEqual(std.Io.File.Kind.file, (try tmp.dir.statFile(io, "socket", .{})).kind);
}

test "listener cleanup removes only its owned socket, not socket or symlink replacements" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    for ([_]enum { owned, socket, symlink }{ .owned, .socket, .symlink }) |kind| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(root);
        const path = try std.fs.path.join(a, &.{ root, "socket" });
        defer a.free(path);
        var listener = listenRestricted(io, a, path) catch |err| switch (err) {
            error.SocketsUnavailable => return error.SkipZigTest,
            else => return err,
        };
        var closed = false;
        defer if (!closed) listener.deinit(io);
        var replacement: ?Listener = null;
        defer if (replacement) |*other| other.deinit(io);
        if (kind != .owned) {
            try tmp.dir.rename("socket", tmp.dir, "old-socket", io);
            switch (kind) {
                .socket => replacement = try listenRestricted(io, a, path),
                .symlink => {
                    const target = try tmp.dir.createFile(io, "target", .{});
                    target.close(io);
                    try tmp.dir.symLink(io, "target", "socket", .{});
                },
                .owned => unreachable,
            }
        }
        listener.deinit(io);
        closed = true;
        switch (kind) {
            .owned => try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "socket", .{ .follow_symlinks = false })),
            .socket => {
                const other = replacement.?;
                const at_fdcwd = std.posix.AT.FDCWD;
                const current = try metadata(at_fdcwd, other.endpoint.path.ptr);
                try std.testing.expectEqual(other.endpoint.stat.dev, current.dev);
                try std.testing.expectEqual(other.endpoint.stat.ino, current.ino);
                try std.testing.expectEqual(@as(u32, 0o140000), current.mode & 0o170000);
            },
            .symlink => {
                try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try tmp.dir.statFile(io, "socket", .{ .follow_symlinks = false })).kind);
                try std.testing.expectEqual(std.Io.File.Kind.file, (try tmp.dir.statFile(io, "target", .{})).kind);
            },
        }
    }
}

test "endpoint metadata distinguishes handles and no-follow paths" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "target", .{ .read = true });
    defer file.close(io);
    try tmp.dir.symLink(io, "target", "link", .{});
    const opened = try metadata(file.handle, null);
    const named = try metadata(tmp.dir.handle, "target");
    const link = try metadata(tmp.dir.handle, "link");
    try std.testing.expectEqual(opened, named);
    try std.testing.expectEqual(std.posix.system.geteuid(), opened.uid);
    try std.testing.expectEqual(@as(u32, 0o100000), opened.mode & 0o170000);
    try std.testing.expectEqual(@as(u32, 0o120000), link.mode & 0o170000);
    try std.testing.expect(link.ino != opened.ino);
    try std.testing.expectError(error.FileMetadataFailed, metadata(-1, null));
}

test "private service directory narrows its owned inode and refuses symlinks" {
    var invocation = try @import("../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var owned = try privateChild(ctx, tmp.dir, "owned", true, false);
    defer owned.close(ctx.io);
    const initial = try metadata(owned.handle, null);
    try std.testing.expectEqual(std.posix.system.geteuid(), initial.uid);
    try std.testing.expectEqual(@as(u32, 0o700), initial.mode & 0o7777);
    try owned.setPermissions(ctx.io, .fromMode(0o755));
    try std.testing.expectError(error.UnsafeServiceDirectory, privateChild(ctx, tmp.dir, "owned", false, false));
    var narrowed = try privateChild(ctx, tmp.dir, "owned", true, false);
    defer narrowed.close(ctx.io);
    const after = try metadata(narrowed.handle, null);
    try std.testing.expectEqual(initial.dev, after.dev);
    try std.testing.expectEqual(initial.ino, after.ino);
    try std.testing.expectEqual(@as(u32, 0o700), after.mode & 0o7777);

    try owned.setPermissions(ctx.io, .fromMode(0o755));
    try tmp.dir.symLink(ctx.io, "owned", "alias", .{ .is_directory = true });
    if (privateChild(ctx, tmp.dir, "alias", true, false)) |followed| {
        followed.close(ctx.io);
        return error.FollowedServiceSymlink;
    } else |_| {}
    try std.testing.expectEqual(@as(u32, 0o755), (try metadata(owned.handle, null)).mode & 0o7777);
}

test "restricted listener is private at bind and restores creation mask on success and failure" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "socket" });
    defer a.free(path);
    const Observation = struct {
        var original: @FieldType(std.Io.VTable, "netListenUnix") = undefined;
        var at_bind: anyerror!Metadata = error.NoBindObserved;

        fn listen(userdata: ?*anyopaque, addr: *const std.Io.net.UnixAddress, options: std.Io.net.UnixAddress.ListenOptions) std.Io.net.UnixAddress.ListenError!std.Io.net.Socket.Handle {
            const handle = try original(userdata, addr, options);
            var z: [std.Io.net.UnixAddress.max_len + 1]u8 = undefined;
            @memcpy(z[0..addr.path.len], addr.path);
            z[addr.path.len] = 0;
            // Observe the real backend result before listenRestricted can chmod.
            at_bind = metadata(std.posix.AT.FDCWD, z[0..addr.path.len :0].ptr);
            return handle;
        }

        fn mask(value: u32) u32 {
            if (builtin.os.tag == .linux) return @intCast(std.os.linux.syscall1(.umask, value));
            return std.posix.system.umask(@intCast(value));
        }
    };
    const previous = Observation.mask(0);
    defer _ = Observation.mask(previous);
    // Copy just the bind entry; all other operations retain the real userdata.
    var vtable = io.vtable.*;
    Observation.original = vtable.netListenUnix;
    Observation.at_bind = error.NoBindObserved;
    vtable.netListenUnix = Observation.listen;
    const observed_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var listener = try listenRestricted(observed_io, a, path);
    defer listener.deinit(io);
    const created = try Observation.at_bind;
    try std.testing.expectEqual(@as(u32, 0o700), created.mode & 0o7777);
    try std.testing.expectEqual(std.posix.system.geteuid(), created.uid);
    try std.testing.expectEqual(@as(u32, 0o600), (try metadata(std.posix.AT.FDCWD, listener.endpoint.path.ptr)).mode & 0o7777);
    try std.testing.expectEqual(@as(u32, 0), Observation.mask(0o027));
    if (listenRestricted(observed_io, a, path)) |extra| {
        var unexpected = extra;
        unexpected.deinit(io);
        return error.ReplacedLiveEndpoint;
    } else |err| try std.testing.expectEqual(error.AddressInUse, err);
    try std.testing.expectEqual(@as(u32, 0o027), Observation.mask(0o027));
    const remaining = try metadata(std.posix.AT.FDCWD, listener.endpoint.path.ptr);
    try std.testing.expectEqual(created.dev, remaining.dev);
    try std.testing.expectEqual(created.ino, remaining.ino);
}

test "typed service connect preserves absent busy permission and unrelated failures" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const Failure = struct {
        var value: std.Io.net.UnixAddress.ConnectError = error.FileNotFound;
        fn connect(_: ?*anyopaque, _: *const std.Io.net.UnixAddress) std.Io.net.UnixAddress.ConnectError!std.Io.net.Socket.Handle {
            return value;
        }
    };
    var vtable = io.vtable.*;
    vtable.netConnectUnix = Failure.connect;
    const observed_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    const Case = struct { source: std.Io.net.UnixAddress.ConnectError, result: anyerror };
    for ([_]Case{
        .{ .source = error.FileNotFound, .result = error.ConnectFailed },
        .{ .source = error.ConnectionRefused, .result = error.ConnectFailed },
        .{ .source = error.WouldBlock, .result = error.ServiceBusy },
        .{ .source = error.AccessDenied, .result = error.PermissionDenied },
        .{ .source = error.PermissionDenied, .result = error.PermissionDenied },
        .{ .source = error.NotDir, .result = error.NotDir },
        .{ .source = error.SystemResources, .result = error.SystemResources },
        .{ .source = error.Canceled, .result = error.Canceled },
    }) |case| {
        Failure.value = case.source;
        try std.testing.expectError(case.result, connectSocket(observed_io, "/unused"));
    }
}

test "typed service connect joins and closes late streams on deadline and interruption" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "socket" });
    defer std.testing.allocator.free(path);
    const addr = try std.Io.net.UnixAddress.init(path);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const Late = struct {
        var original: std.Io = undefined;
        var ready: std.Io.Queue(u8) = undefined;
        var closed: std.atomic.Value(usize) = .init(0);
        fn connect(userdata: ?*anyopaque, address_: *const std.Io.net.UnixAddress) std.Io.net.UnixAddress.ConnectError!std.Io.net.Socket.Handle {
            const handle = try original.vtable.netConnectUnix(userdata, address_);
            // Return a real acquired socket only after cancellation, simulating
            // a successful syscall that races its caller's deadline/interrupt.
            ready.putOneUncancelable(original, 1) catch unreachable;
            original.sleep(.fromSeconds(30), .awake) catch |err| switch (err) {
                error.Canceled => return handle,
            };
            std.Io.Threaded.closeFd(handle);
            return error.Unexpected;
        }
        fn close(userdata: ?*anyopaque, sockets: []const std.Io.net.Socket) void {
            _ = closed.fetchAdd(sockets.len, .seq_cst);
            original.vtable.netClose(userdata, sockets);
        }
    };
    var ready_storage: [1]u8 = undefined;
    Late.original = io;
    Late.ready = .init(&ready_storage);
    Late.closed = .init(0);
    var vtable = io.vtable.*;
    vtable.netConnectUnix = Late.connect;
    vtable.netClose = Late.close;
    const observed_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    const signals = process.Signals.init();
    defer signals.deinit();
    for ([_]bool{ false, true }, 1..) |interrupt, expected_closed| {
        var task = try io.concurrent(connectSocket, .{ observed_io, path });
        defer if (task.cancel(io)) |fd| std.Io.Threaded.closeFd(fd) else |_| {};
        _ = try Late.ready.getOne(io);
        if (interrupt) try std.posix.kill(std.posix.system.getpid(), .INT);
        try std.testing.expectError(if (interrupt) error.Interrupted else error.ServiceBusy, task.await(io));
        try std.testing.expectEqual(expected_closed, Late.closed.load(.seq_cst));
        const peer = try server.accept(io);
        defer peer.close(io);
        var byte: [1]u8 = undefined;
        var vectors: [1][]u8 = .{&byte};
        try std.testing.expectEqual(@as(usize, 0), try peer.read(io, &vectors));
    }
}
