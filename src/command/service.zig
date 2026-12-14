//! Generic, protocol-blind local services.
//!
//! The service boundary is a Unix stream socket. This module deliberately
//! knows nothing about JSON-RPC: consumers provide the accepted-connection
//! handler, while the MCP adapter owns protocol/session behavior.

const std = @import("std");
const builtin = @import("builtin");
const api = @import("../api.zig");
const config = @import("../config.zig");
const Ctx = api.Ctx;

pub const command: api.Command = .{
    .name = "service",
    .summary = "connect to and manage local byte-stream services",
    .takes = .nothing,
    .run = run,
    .help = help,
};

// POSIX ABI used only at the OS boundary. AF_UNIX/SOCK_STREAM are stable on
// Linux and Darwin; sockaddr_un.sun_path is intentionally sized generously.
const SockAddrUn = if (builtin.os.tag == .macos) extern struct {
    len: u8,
    family: u8,
    path: [104]u8,
} else extern struct {
    family: u16,
    path: [108]u8,
};
const linux = std.os.linux;
const Darwin = struct {
    extern "c" fn socket(c_int, c_int, c_int) c_int;
    extern "c" fn bind(c_int, *const anyopaque, u32) c_int;
    extern "c" fn listen(c_int, c_int) c_int;
    extern "c" fn accept(c_int, ?*anyopaque, ?*u32) c_int;
    extern "c" fn connect(c_int, *const anyopaque, u32) c_int;
    extern "c" fn chmod([*:0]const u8, c_uint) c_int;
    extern "c" fn unlink([*:0]const u8) c_int;
    extern "c" fn close(c_int) c_int;
    extern "c" fn read(c_int, [*]u8, usize) isize;
    extern "c" fn write(c_int, [*]const u8, usize) isize;
    extern "c" fn shutdown(c_int, c_int) c_int;
    extern "c" fn poll([*]PollFd, c_uint, c_int) c_int;
    extern "c" fn mkdir([*:0]const u8, c_uint) c_int;
    extern "c" fn rmdir([*:0]const u8) c_int;
    extern "c" fn kill(c_int, c_int) c_int;
    extern "c" fn nanosleep(*const Timespec, ?*Timespec) c_int;
    extern "c" fn getsockopt(c_int, c_int, c_int, *anyopaque, *u32) c_int;
    extern "c" fn open([*:0]const u8, c_int, ...) c_int;
    extern "c" fn flock(c_int, c_int) c_int;
    extern "c" fn fchmod(c_int, c_uint) c_int;
    extern "c" fn fcntl(c_int, c_int, ...) c_int;
};
const Timespec = extern struct { sec: isize, nsec: isize };

const PollFd = extern struct { fd: c_int, events: i16, revents: i16 };
const poll_in: i16 = 1;
const poll_hup: i16 = 16;
const poll_err: i16 = 8;
const poll_out: i16 = 4;
const f_getfl: c_int = 3;
const f_setfl: c_int = 4;
const o_nonblock: c_int = if (builtin.os.tag == .linux) 0x800 else 4;
fn setNonblocking(fd: c_int) !c_int {
    const flags = Darwin.fcntl(fd, f_getfl);
    if (flags < 0 or Darwin.fcntl(fd, f_setfl, flags | o_nonblock) < 0) return error.FcntlFailed;
    return flags;
}
fn retryable() bool {
    const e = std.c.errno(@as(c_int, -1));
    return e == .AGAIN or e == .INTR;
}

fn linuxError(result: usize) bool {
    return result >= std.math.maxInt(usize) - 4094;
}
fn linuxInt(result: usize) c_int {
    return if (linuxError(result)) -1 else @intCast(result);
}
fn linuxCount(result: usize) isize {
    return if (linuxError(result)) -1 else @intCast(result);
}
fn osSocket(domain: c_int, kind: c_int, protocol: c_int) c_int {
    const fd = if (builtin.os.tag == .linux) linuxInt(linux.socket(@intCast(domain), @intCast(kind), @intCast(protocol))) else Darwin.socket(domain, kind, protocol);
    if (fd >= 0 and Darwin.fcntl(fd, @as(c_int, 2), @as(c_int, 1)) != 0) {
        _ = if (builtin.os.tag == .linux) linuxInt(linux.close(fd)) else Darwin.close(fd);
        return -1;
    }
    return fd;
}
fn osBind(fd: c_int, addr: *const anyopaque, len: u32) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.bind(fd, @ptrCast(@alignCast(addr)), len));
    return Darwin.bind(fd, addr, len);
}
fn osListen(fd: c_int, backlog: c_int) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.listen(fd, @intCast(backlog)));
    return Darwin.listen(fd, backlog);
}
fn osAccept(fd: c_int) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.accept(fd, null, null));
    return Darwin.accept(fd, null, null);
}
fn osConnect(fd: c_int, addr: *const anyopaque, len: u32) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.connect(fd, addr, len));
    return Darwin.connect(fd, addr, len);
}
fn osChmod(path: [*:0]const u8, mode: c_uint) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.chmod(path, mode));
    return Darwin.chmod(path, mode);
}
fn osUnlink(path: [*:0]const u8) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.unlink(path));
    return Darwin.unlink(path);
}
fn osClose(fd: c_int) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.close(fd));
    return Darwin.close(fd);
}
fn osRead(fd: c_int, buf: [*]u8, len: usize) isize {
    if (builtin.os.tag == .linux) return linuxCount(linux.read(fd, buf, len));
    return Darwin.read(fd, buf, len);
}
fn osWrite(fd: c_int, buf: [*]const u8, len: usize) isize {
    if (builtin.os.tag == .linux) return linuxCount(linux.write(fd, buf, len));
    return Darwin.write(fd, buf, len);
}
fn osShutdown(fd: c_int, how: c_int) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.shutdown(fd, how));
    return Darwin.shutdown(fd, how);
}
fn osPoll(fds: [*]PollFd, count: c_uint, timeout: c_int) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.poll(@ptrCast(fds), count, timeout));
    return Darwin.poll(fds, count, timeout);
}
fn osMkdir(path: [*:0]const u8, mode: c_uint) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.mkdir(path, mode));
    return Darwin.mkdir(path, mode);
}
fn osRmdir(path: [*:0]const u8) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.rmdir(path));
    return Darwin.rmdir(path);
}
fn osKill(pid: c_int, sig: c_int) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.kill(pid, @enumFromInt(sig)));
    return Darwin.kill(pid, sig);
}
fn osNanosleep(ts: *const Timespec) c_int {
    if (builtin.os.tag == .linux) {
        const req = linux.timespec{ .sec = ts.sec, .nsec = ts.nsec };
        return linuxInt(linux.nanosleep(&req, null));
    }
    return Darwin.nanosleep(ts, null);
}
fn osGetSockOpt(fd: c_int, level: c_int, option: c_int, value: *anyopaque, len: *u32) c_int {
    if (builtin.os.tag == .linux) return linuxInt(linux.getsockopt(fd, level, @intCast(option), @ptrCast(value), len));
    return Darwin.getsockopt(fd, level, option, value, len);
}

const af_unix = 1;
const sock_stream = 1;
const shut_wr = 1;
const path_capacity: usize = if (builtin.os.tag == .macos) 104 else 108;
/// Validate a single filesystem component (service name or instance).
pub fn validComponent(value: []const u8) bool {
    if (value.len == 0 or value.len > 128 or value[0] == '.') return false;
    for (value) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return false;
    }
    return true;
}

/// Construct the endpoint while rejecting path traversal and ambiguous names.
pub fn socketPath(allocator: std.mem.Allocator, mob_dir: []const u8, name: []const u8, instance: []const u8) ![]const u8 {
    if (!validComponent(name) or !validComponent(instance)) return error.InvalidComponent;
    const path = try std.fs.path.join(allocator, &.{ mob_dir, ".services", name, instance });
    errdefer allocator.free(path);
    if (path.len >= path_capacity) return error.SocketPathTooLong;
    return path;
}

fn socketAddressLength(path: []const u8) u32 {
    // Darwin's SUN_LEN macro excludes the terminating NUL; Linux's pathname
    // sockaddr length convention includes it.
    const terminator: usize = if (builtin.os.tag == .macos) 0 else 1;
    return @intCast(@offsetOf(SockAddrUn, "path") + path.len + terminator);
}

fn address(path: []const u8) !SockAddrUn {
    if (path.len == 0 or path.len >= path_capacity) return error.SocketPathTooLong;
    var addr: SockAddrUn = undefined;
    addr.family = af_unix;
    if (builtin.os.tag == .macos) addr.len = @intCast(socketAddressLength(path));
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

/// Bind a user-only Unix listener. Existing endpoints are never unlinked here:
/// caller must first establish that an endpoint is stale and owns cleanup.
pub fn bindRestricted(path: []const u8) !c_int {
    const addr = try address(path);
    const fd = osSocket(af_unix, sock_stream, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = osClose(fd);
    const nul = try std.heap.page_allocator.dupeSentinel(u8, path, 0);
    defer std.heap.page_allocator.free(nul);
    if (osBind(fd, &addr, socketAddressLength(path)) != 0) {
        if (builtin.os.tag == .macos and std.c.errno(@as(c_int, -1)) == .PERM) return error.SocketsUnavailable;
        return error.BindFailed;
    }
    if (osChmod(nul, 0o600) != 0) {
        _ = osUnlink(nul);
        return error.PermissionFailed;
    }
    if (osListen(fd, 64) != 0) {
        _ = osUnlink(nul);
        return error.ListenFailed;
    }
    return fd;
}

/// Read the one-shot endpoint supplied by the launcher on stdin, then bind it.
/// The launcher closes stdin after writing the path; an optional final newline
/// is accepted for shell-friendly implementations of the contract.
pub fn bindFromStdin(reader: *std.Io.Reader, allocator: std.mem.Allocator) !c_int {
    const bytes = try reader.allocRemaining(allocator, .limited(path_capacity));
    const path = std.mem.trimEnd(u8, bytes, "\r\n");
    if (path.len == 0 or std.mem.indexOfAny(u8, path, "\r\n") != null) return error.InvalidSocketPath;
    return bindRestricted(path);
}

/// Connect to a service and carry arbitrary bytes in both directions using
/// bounded buffers. EOF on stdin half-closes only the socket's write side.
pub fn connectSocket(path: []const u8) !c_int {
    const addr = try address(path);
    const fd = osSocket(af_unix, sock_stream, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = osClose(fd);
    if (osConnect(fd, &addr, socketAddressLength(path)) != 0) return error.ConnectFailed;
    return fd;
}

pub fn relayFd(fd: c_int, input_fd: c_int, output_fd: c_int) !void {
    defer _ = osClose(fd);
    var to_socket: [16384]u8 = undefined;
    var to_stdout: [16384]u8 = undefined;
    var in_start: usize = 0;
    var in_end: usize = 0;
    var out_start: usize = 0;
    var out_end: usize = 0;
    var input_open = true;
    var socket_open = true;
    const socket_flags = try setNonblocking(fd);
    const output_flags = try setNonblocking(output_fd);
    defer _ = Darwin.fcntl(output_fd, f_setfl, output_flags);
    defer _ = Darwin.fcntl(fd, f_setfl, socket_flags);
    var write_open = true;
    while (socket_open or out_start < out_end) {
        if (in_start == in_end) { in_start = 0; in_end = 0; }
        if (out_start == out_end) { out_start = 0; out_end = 0; }
        if (in_start > 0 and in_end == to_socket.len) {
            std.mem.copyForwards(u8, to_socket[0 .. in_end - in_start], to_socket[in_start..in_end]);
            in_end -= in_start;
            in_start = 0;
        }
        if (out_start > 0 and out_end == to_stdout.len) {
            std.mem.copyForwards(u8, to_stdout[0 .. out_end - out_start], to_stdout[out_start..out_end]);
            out_end -= out_start;
            out_start = 0;
        }
        const socket_events = (if (write_open and in_start < in_end) poll_out else 0) | (if (socket_open and out_end < to_stdout.len) poll_in else 0);
        const output_events: i16 = if (out_start < out_end) poll_out else 0;
        var fds = [_]PollFd{
            .{ .fd = if (input_open and in_end < to_socket.len) input_fd else -1, .events = if (input_open and in_end < to_socket.len) poll_in else 0, .revents = 0 },
            .{ .fd = if (socket_events != 0) fd else -1, .events = socket_events, .revents = 0 },
            .{ .fd = if (output_events != 0) output_fd else -1, .events = output_events, .revents = 0 },
        };
        if (osPoll(&fds, fds.len, -1) < 0) {
            if (retryable()) continue;
            return error.PollFailed;
        }
        if (input_open and in_end < to_socket.len and (fds[0].revents & (poll_in | poll_hup | poll_err)) != 0) {
            const n = osRead(input_fd, to_socket[in_end..].ptr, to_socket.len - in_end);
            if (n == 0) {
                input_open = false;
                if (in_start == in_end and write_open) { _ = osShutdown(fd, shut_wr); write_open = false; }
            } else if (n < 0) { if (!retryable()) return error.ReadFailed; } else in_end += @intCast(n);
        }
        if (write_open and in_start < in_end and (fds[1].revents & poll_out) != 0) {
            const n = osWrite(fd, to_socket[in_start..].ptr, in_end - in_start);
            if (n < 0) { if (!retryable()) return error.WriteFailed; } else {
                if (n == 0) return error.WriteFailed;
                in_start += @intCast(n);
                if (in_start == in_end) {
                    in_start = 0;
                    in_end = 0;
                    if (!input_open and write_open) { _ = osShutdown(fd, shut_wr); write_open = false; }
                }
            }
        }
        if (socket_open and out_end < to_stdout.len and (fds[1].revents & (poll_in | poll_hup | poll_err)) != 0) {
            const n = osRead(fd, to_stdout[out_end..].ptr, to_stdout.len - out_end);
            if (n == 0) socket_open = false else if (n < 0) { if (!retryable()) return error.ReadFailed; } else out_end += @intCast(n);
        }
        if (out_start < out_end and (fds[2].revents & (poll_out | poll_err | poll_hup)) != 0) {
            const n = osWrite(output_fd, to_stdout[out_start..].ptr, out_end - out_start);
            if (n < 0) { if (!retryable()) return error.WriteFailed; } else {
                if (n == 0) return error.WriteFailed;
                out_start += @intCast(n);
                if (out_start == out_end) { out_start = 0; out_end = 0; }
            }
        }
        if (in_start == in_end and in_end == to_socket.len) { in_start = 0; in_end = 0; }
        if (out_start == out_end and out_end == to_stdout.len) { out_start = 0; out_end = 0; }
    }
}

fn sentinel(allocator: std.mem.Allocator, bytes: []const u8) ![*:0]const u8 {
    const out = try allocator.alloc(u8, bytes.len + 1);
    @memcpy(out[0..bytes.len], bytes);
    out[bytes.len] = 0;
    return @ptrCast(out.ptr);
}

fn writeAll(fd: c_int, bytes: []const u8) !void {
    var at: usize = 0;
    while (at < bytes.len) {
        const n = osWrite(fd, bytes[at..].ptr, bytes.len - at);
        if (n <= 0) return error.WriteFailed;
        at += @intCast(n);
    }
}

/// Accept and dispatch connections sequentially. Protocol adapters can use
/// this primitive and own their per-connection/session semantics.
pub fn acceptLoop(listener: c_int, comptime handler: anytype, context: anytype) !void {
    while (true) {
        const client = osAccept(listener);
        if (client < 0) return error.AcceptFailed;
        defer _ = osClose(client);
        try handler(context, client);
    }
}

fn help(ctx: Ctx, w: *std.Io.Writer) !void {
    _ = ctx;
    try w.writeAll(
        \\  m8 service connect NAME INSTANCE [-- CMD ...]
        \\  m8 service send [REQUEST] -- CMD ...
        \\  m8 service list [--active]
        \\  m8 service stop [--mob MOB] [NAME [INSTANCE]]
        \\
        \\Services are protocol-blind restricted Unix stream sockets. A connector
        \\passes the endpoint path on the service process's stdin. Stdin/stdout
        \\bytes are relayed unchanged; EOF half-closes only the socket write side.
        \\
        \\`connect` starts a service on demand using CMD or core/services.json.
        \\Configured entries have a `command` argv array and optional string
        \\`environment` object. Explicit CMD overrides the configured launch.
        \\
        \\Endpoints live below M8_MOB_DIR/.services/NAME/INSTANCE. Names and
        \\instances are safe path components; the mob directory must be absolute.
        \\
        \\`list` shows configured names; `list --active` shows live endpoints.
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
    if (std.mem.eql(u8, op, "connect")) return connectCommand(ctx, ctx.args[1..]);
    if (std.mem.eql(u8, op, "send")) return sendCommand(ctx, ctx.args[1..]);
    if (std.mem.eql(u8, op, "list")) return listCommand(ctx, ctx.args[1..]);
    if (std.mem.eql(u8, op, "stop")) return stopCommand(ctx, ctx.args[1..]);
    try ctx.err.print("m8 service: unknown operation '{s}' (expected connect, send, list, or stop)\n", .{op});
    return 2;
}

fn run(ctx: Ctx) !u8 { return main(ctx); }

fn mobDir(ctx: Ctx) ![]const u8 {
    if (ctx.env.get("M8_MOB_DIR")) |dir| if (dir.len > 0 and std.fs.path.isAbsolute(dir)) return dir;
    return error.MissingMobDirectory;
}

fn serviceRoot(ctx: Ctx) ![]const u8 {
    const mob = try mobDir(ctx);
    return try std.fs.path.join(ctx.arena, &.{ mob, ".services" });
}

fn makePrivateDirs(ctx: Ctx, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(ctx.io, path);
    const z = try sentinel(ctx.arena, path);
    if (osChmod(z, 0o700) != 0) return error.PermissionFailed;
}

fn tryConnectRelay(path: []const u8) !bool {
    const fd = connectSocket(path) catch |err| {
        if (err == error.ConnectFailed) return false;
        return err;
    };
    try relayFd(fd, 0, 1);
    return true;
}

fn connectCommand(ctx: Ctx, args: []const []const u8) !u8 {
    if (args.len < 2) return usage(ctx, "service connect NAME INSTANCE [-- SERVICE_CMD ...]");
    const name = args[0];
    const instance = args[1];
    var command_at: ?usize = null;
    if (args.len > 2) {
        if (!std.mem.eql(u8, args[2], "--") or args.len < 4) return usage(ctx, "service connect NAME INSTANCE [-- SERVICE_CMD ...]");
        command_at = 3;
    }
    const path = try socketPath(ctx.arena, try mobDir(ctx), name, instance);
    if (try tryConnectRelay(path)) return 0;
    const dir = std.fs.path.dirname(path).?;
    try makePrivateDirs(ctx, try serviceRoot(ctx));
    try makePrivateDirs(ctx, dir);
    // Keep a stable lock inode and use an advisory kernel lock; unlike mkdir,
    // process exit releases it without a stale-owner race.
    const lock_path = try std.fmt.allocPrint(ctx.arena, "{s}.starting", .{path});
    const lock_z = try sentinel(ctx.arena, lock_path);
    const lock_flags: c_int = if (builtin.os.tag == .linux) 0x40 | 0x20000 | 2 else 0x200 | 0x100 | 2;
    const lock_fd = Darwin.open(lock_z, lock_flags, @as(c_uint, 0o600));
    if (lock_fd < 0) return error.ServiceLockFailed;
    defer _ = osClose(lock_fd);
    if (Darwin.fchmod(lock_fd, 0o600) != 0) return error.ServiceLockFailed;
    if (Darwin.fcntl(lock_fd, @as(c_int, 2), @as(c_int, 1)) != 0) return error.ServiceLockFailed;
    var owns_lock = false;
    for (0..500) |_| {
        if (Darwin.flock(lock_fd, 2 | 4) == 0) { owns_lock = true; break; }
        if (try tryConnectRelay(path)) return 0;
        sleepMs(20);
    }
    if (!owns_lock) {
        if (try tryConnectRelay(path)) return 0;
        return error.ServiceStartupTimedOut;
    }
    defer _ = Darwin.flock(lock_fd, 8);
    // Another process may have won immediately before this lock was acquired.
    if (try tryConnectRelay(path)) return 0;
    const configured = if (command_at == null) try configuredService(ctx, name) else null;
    if (command_at == null and configured == null) {
        try ctx.err.print("m8 service: no launch command configured for '{s}'\n", .{name});
        return 1;
    }
    // Recover a stale endpoint only after a real connect attempt and a failed
    // peer-identity probe. A live listener is never unlinked.
    if (std.Io.Dir.cwd().statFile(ctx.io, path, .{})) |st| {
        if (st.kind == .unix_domain_socket and peerPid(path) == null) {
            const endpoint_z = try sentinel(ctx.arena, path);
            _ = osUnlink(endpoint_z);
        }
    } else |_| {}
    const argv = if (command_at) |cmd| args[cmd..] else configured.?.argv;
    var overlays: std.ArrayList(api.EnvVar) = .empty;
    if (configured) |service_config| if (service_config.environment) |environment| {
        var it = environment.iterator();
        while (it.next()) |entry| try overlays.append(ctx.arena, .{ .key = entry.key_ptr.*, .value = entry.value_ptr.string });
    };
    try overlays.append(ctx.arena, .{ .key = "M8_SERVICE_SOCKET", .value = path });
    const base_env = try api.childEnvironment(ctx.arena, ctx, overlays.items);
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .environ_map = base_env,
        .stdin = .pipe,
        .stdout = .ignore,
        // A long-lived service must not keep the initiating pipeline's stderr
        // descriptor alive. Its own command diagnostics remain on its stderr
        // when launched directly; daemon launch output is deliberately detached.
        .stderr = .ignore,
        .pgid = 0,
    });
    if (child.stdin) |*input| {
        try writeAll(@intCast(input.handle), path);
        try writeAll(@intCast(input.handle), "\n");
        input.close(ctx.io);
        child.stdin = null;
    }
    // Do not wait: this process is a client, and service lifetime is independent.
    for (0..250) |_| {
        if (try tryConnectRelay(path)) return 0;
        sleepMs(20);
    }
    child.kill(ctx.io);
    try ctx.err.print("m8 service: service did not create its socket at {s}\n", .{path});
    return 1;
}

fn sendCommand(ctx: Ctx, args: []const []const u8) !u8 {
    const sep = blk: {
        var found: ?usize = null;
        for (args, 0..) |arg, i| if (std.mem.eql(u8, arg, "--")) { found = i; break; };
        break :blk found orelse return usage(ctx, "service send [REQUEST] -- CMD ...");
    };
    if (args.len <= sep + 1 or sep > 1) return usage(ctx, "service send [REQUEST] -- CMD ...");
    const has_request = sep == 1;
    const request: []const u8 = if (has_request) args[0] else "";
    const child_env = try api.childEnvironment(ctx.arena, ctx, &.{});
    var child = try std.process.spawn(ctx.io, .{
        .argv = args[sep + 1 ..],
        .environ_map = child_env,
        .stdin = if (has_request) .pipe else .inherit,
        .stdout = .pipe,
        .stderr = .inherit,
        .pgid = 0,
    });
    defer child.kill(ctx.io);
    const output_fd = if (child.stdout) |out| @as(c_int, @intCast(out.handle)) else return error.MissingChildStdout;
    var input_fd: c_int = -1;
    if (has_request) {
        input_fd = if (child.stdin) |input| @intCast(input.handle) else return error.MissingChildStdin;
        _ = try setNonblocking(input_fd);
    }
    var sent: usize = 0;
    if (has_request and request.len == 0) {
        if (child.stdin) |*input| { input.close(ctx.io); child.stdin = null; }
    }
    var output_open = true;
    var buf: [16384]u8 = undefined;
    while (output_open) {
        const write_len = @min(request.len - sent, 4096);
        var fds = [_]PollFd{
            .{ .fd = if (has_request and sent < request.len) input_fd else -1, .events = if (has_request and sent < request.len) poll_out else 0, .revents = 0 },
            .{ .fd = output_fd, .events = poll_in, .revents = 0 },
        };
        if (osPoll(&fds, fds.len, -1) < 0) { if (retryable()) continue; return error.PollFailed; }
        if (has_request and sent < request.len and (fds[0].revents & (poll_out | poll_err | poll_hup)) != 0) {
            const n = osWrite(input_fd, request[sent..][0..write_len].ptr, write_len);
            if (n < 0) { if (!retryable()) return error.WriteFailed; } else {
                if (n == 0) return error.WriteFailed;
                sent += @intCast(n);
            }
        }
        if (has_request and sent == request.len) {
            if (child.stdin) |*input| { input.close(ctx.io); child.stdin = null; }
        }
        if ((fds[1].revents & (poll_in | poll_hup | poll_err)) != 0) {
            const n = osRead(output_fd, &buf, buf.len);
            if (n == 0) output_open = false else if (n < 0) { if (!retryable()) return error.ReadFailed; } else try ctx.out.writeAll(buf[0..@intCast(n)]);
        }
    }
    if (child.stdin) |*input| { input.close(ctx.io); child.stdin = null; }
    if (child.stdout) |*output| { output.close(ctx.io); child.stdout = null; }
    const term = try child.wait(ctx.io);
    return switch (term) { .exited => |code| code, .signal => |sig| 128 + @as(u8, @truncate(@intFromEnum(sig))), else => 1 };
}

const ConfiguredService = struct {
    argv: []const []const u8,
    environment: ?std.json.ObjectMap,
};

/// `core/services.json` uses named objects with `command` (or `argv`) and an
/// optional string-valued `environment` object. The nearest core file wins,
/// matching other core config discovery.
fn servicesConfig(ctx: Ctx) !?std.json.ObjectMap {
    const cores = try config.coreDirs(ctx.arena, ctx.io, ctx.env);
    var merged: std.json.ObjectMap = .empty;
    var found = false;
    var i = cores.len;
    while (i > 0) {
        i -= 1;
        const file = try std.fs.path.join(ctx.arena, &.{ cores[i], "services.json" });
        const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, file, ctx.arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, bytes, .{});
        if (parsed != .object) return error.InvalidServicesConfig;
        found = true;
        var it = parsed.object.iterator();
        while (it.next()) |entry| try merged.put(ctx.arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    return if (found) merged else null;
}

fn configuredService(ctx: Ctx, name: []const u8) !?ConfiguredService {
    const services = (try servicesConfig(ctx)) orelse return null;
    const entry = services.get(name) orelse return null;
    if (entry != .object) return error.InvalidServicesConfig;
    const command_value = entry.object.get("command") orelse entry.object.get("argv") orelse return error.InvalidServicesConfig;
    if (command_value != .array or command_value.array.items.len == 0) return error.InvalidServicesConfig;
    const argv = try ctx.arena.alloc([]const u8, command_value.array.items.len);
    for (command_value.array.items, argv) |item, *word| {
        if (item != .string or item.string.len == 0) return error.InvalidServicesConfig;
        word.* = item.string;
    }
    var environment: ?std.json.ObjectMap = null;
    if (entry.object.get("environment") orelse entry.object.get("env")) |env_value| {
        if (env_value != .object) return error.InvalidServicesConfig;
        environment = env_value.object;
        var it = env_value.object.iterator();
        while (it.next()) |pair| if (pair.value_ptr.* != .string) return error.InvalidServicesConfig;
    }
    return .{ .argv = argv, .environment = environment };
}

fn listCommand(ctx: Ctx, args: []const []const u8) !u8 {
    if (args.len > 1 or (args.len == 1 and !std.mem.eql(u8, args[0], "--active"))) return usage(ctx, "service list [--active]");
    if (args.len == 0) {
        const configured = (try servicesConfig(ctx)) orelse return 0;
        var configured_names: std.ArrayList([]const u8) = .empty;
        var ci = configured.iterator();
        while (ci.next()) |entry| try configured_names.append(ctx.arena, entry.key_ptr.*);
        std.mem.sort([]const u8, configured_names.items, {}, lessThan);
        for (configured_names.items) |name| try ctx.out.print("{s}\n", .{name});
        try ctx.out.flush();
        return 0;
    }
    const root = try serviceRoot(ctx);
    var dir = std.Io.Dir.cwd().openDir(ctx.io, root, .{ .iterate = true }) catch |e| switch (e) { error.FileNotFound => return 0, else => return e };
    defer dir.close(ctx.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| if (entry.kind == .directory) try names.append(ctx.arena, try ctx.arena.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, lessThan);
    var active: std.ArrayList([]const u8) = .empty;
    for (names.items) |name| {
        const service_dir = try std.fs.path.join(ctx.arena, &.{ root, name });
        var sub = std.Io.Dir.cwd().openDir(ctx.io, service_dir, .{ .iterate = true }) catch continue;
        var si = sub.iterate();
        while (try si.next(ctx.io)) |entry| {
            if (entry.kind != .unix_domain_socket) continue;
            const endpoint = try std.fs.path.join(ctx.arena, &.{ service_dir, entry.name });
            if (peerPid(endpoint) != null) try active.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s} {s}", .{ name, entry.name }));
        }
        sub.close(ctx.io);
    }
    std.mem.sort([]const u8, active.items, {}, lessThan);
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
    const root = if (mob) |which| blk: {
        const dirs = try config.discover(ctx.arena, ctx.io, ctx.env);
        const name = try std.fmt.allocPrint(ctx.arena, "{s}/lookup", .{which});
        break :blk (try config.mobDir(ctx.arena, ctx.io, dirs, name)) orelse return error.UnknownMob;
    } else try mobDir(ctx);
    const services = try std.fs.path.join(ctx.arena, &.{ root, ".services" });
    var dir = std.Io.Dir.cwd().openDir(ctx.io, services, .{ .iterate = true }) catch |e| switch (e) { error.FileNotFound => return 0, else => return e };
    defer dir.close(ctx.io);
    var stopped: usize = 0;
    var names = dir.iterate();
    while (try names.next(ctx.io)) |name_entry| {
        if (name_entry.kind != .directory) continue;
        if (positional.items.len > 0 and !std.mem.eql(u8, name_entry.name, positional.items[0])) continue;
        const service_dir = try std.fs.path.join(ctx.arena, &.{ services, name_entry.name });
        var instances = std.Io.Dir.cwd().openDir(ctx.io, service_dir, .{ .iterate = true }) catch continue;
        var it = instances.iterate();
        while (try it.next(ctx.io)) |entry| {
            if (entry.kind != .unix_domain_socket) continue;
            if (positional.items.len > 1 and !std.mem.eql(u8, entry.name, positional.items[1])) continue;
            const path = try std.fs.path.join(ctx.arena, &.{ service_dir, entry.name });
            if (peerPid(path)) |pid| {
                if (osKill(pid, 2) == 0) stopped += 1;
            }
        }
        instances.close(ctx.io);
    }
    if (stopped == 0 and positional.items.len > 0) {
        try ctx.err.writeAll("m8 service stop: no matching live service\n");
        return 1;
    }
    return 0;
}

fn peerPid(path: []const u8) ?c_int {
    const addr = address(path) catch return null;
    const fd = osSocket(af_unix, sock_stream, 0);
    if (fd < 0) return null;
    defer _ = osClose(fd);
    if (osConnect(fd, &addr, socketAddressLength(path)) != 0) return null;
    var pid: c_int = -1;
    var length: u32 = @sizeOf(c_int);
    if (builtin.os.tag == .linux) {
        const Cred = extern struct { pid: c_int, uid: u32, gid: u32 };
        var cred: Cred = undefined;
        length = @sizeOf(Cred);
        if (osGetSockOpt(fd, 1, 17, &cred, &length) != 0 or cred.pid <= 0) return null;
        pid = cred.pid;
    } else if (builtin.os.tag == .macos) {
        if (osGetSockOpt(fd, 0, 2, &pid, &length) != 0 or pid <= 0) return null;
    } else return null;
    return pid;
}

fn usage(ctx: Ctx, text: []const u8) !u8 {
    try ctx.err.print("usage: m8 {s}\n", .{text});
    return 2;
}
fn lessThan(_: void, a: []const u8, b: []const u8) bool { return std.mem.lessThan(u8, a, b); }
fn sleepMs(ms: u64) void {
    const ts = Timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = osNanosleep(&ts);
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
}

test "socket path is bounded and joins expected endpoint" {
    const path = try socketPath(std.testing.allocator, "/mob", "demo", "0");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/mob/.services/demo/0", path);
    try std.testing.expectError(error.InvalidComponent, socketPath(std.testing.allocator, "/mob", "..", "0"));
    const long = try std.testing.allocator.alloc(u8, 100);
    defer std.testing.allocator.free(long);
    @memset(long, '/');
    try std.testing.expectError(error.SocketPathTooLong, socketPath(std.testing.allocator, long, "demo", "0"));
}
