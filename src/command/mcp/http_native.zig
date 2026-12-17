//! HTTP-specific std.Io adapter. Socket waits yield to the session owner;
//! HTTP, TLS and stream buffering remain stdlib code. No OS worker threads.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const c = std.c;
const linux = std.os.linux;
const Fiber = @import("http_fiber.zig").Fiber;
const response = @import("http_response.zig");
pub const Config = response.Config;
const stack_size = 1024 * 1024;

pub const Runtime = struct {
    threaded: Io.Threaded = .init_single_threaded,
    vtable: Io.VTable = undefined,
    active: ?*Exchange = null,
    cfg: Config = undefined,
    uri: std.Uri = undefined,
    host_buffer: [net.HostName.max_len]u8 = undefined,
    host: net.HostName = undefined,
    addresses: [16]net.IpAddress = undefined,
    address_count: usize = 0,
    client: std.http.Client = undefined,

    /// In-place: Io userdata and cached host slices point into this runtime.
    /// DNS and trust-root loading are startup-only, never hidden in a request.
    /// ca_file is for the regression fixture; production passes null (system roots).
    pub fn init(self: *Runtime, allocator: std.mem.Allocator, cfg: Config, ca_file: ?[]const u8) !void {
        self.cfg = cfg;
        self.uri = try std.Uri.parse(cfg.url);
        self.host = try net.HostName.fromUri(self.uri, &self.host_buffer);
        self.vtable = self.base().vtable.*;
        self.vtable.operate = operate;
        self.vtable.netConnectIp = connect;
        self.vtable.netLookup = lookup;
        self.client = .{ .allocator = allocator, .io = self.io(), .read_buffer_size = 64 * 1024 };
        errdefer self.client.deinit();
        var buffer: [16]net.HostName.LookupResult = undefined;
        var queue: Io.Queue(net.HostName.LookupResult) = .init(&buffer);
        try self.host.lookup(self.base(), &queue, .{ .port = self.uri.port orelse if (std.mem.eql(u8, self.uri.scheme, "https")) @as(u16, 443) else 80 });
        while (queue.getOne(self.base())) |item| {
            if (item == .address) {
                if (self.address_count == self.addresses.len) return error.TooManyAddresses;
                self.addresses[self.address_count] = item.address;
                self.address_count += 1;
            }
        } else |err| if (err != error.Closed) return err;
        if (self.address_count == 0) return error.UnknownHostName;
        if (std.mem.eql(u8, self.uri.scheme, "https")) {
            const stamp = Io.Clock.real.now(self.base());
            if (ca_file) |path| try self.client.ca_bundle.addCertsFromFilePathAbsolute(allocator, self.base(), stamp, path) else try self.client.ca_bundle.rescan(allocator, self.base(), stamp);
            self.client.now = stamp;
        }
    }

    pub fn deinit(self: *Runtime) void {
        self.client.deinit();
    }

    fn base(self: *Runtime) Io {
        return self.threaded.io();
    }
    fn io(self: *Runtime) Io {
        return .{ .userdata = &self.threaded, .vtable = &self.vtable };
    }
    fn from(ptr: ?*anyopaque) *Runtime {
        const threaded: *Io.Threaded = @ptrCast(@alignCast(ptr));
        return @alignCast(@fieldParentPtr("threaded", threaded));
    }
    fn lookup(ptr: ?*anyopaque, host: net.HostName, results: *Io.Queue(net.HostName.LookupResult), options: net.HostName.LookupOptions) net.HostName.LookupError!void {
        const self = from(ptr);
        const io_value = self.io();
        defer results.close(io_value);
        if (!host.eql(self.host)) return error.UnknownHostName;
        // No DNS syscall can occur on an exchange's stack.
        for (self.addresses[0..self.address_count]) |cached| {
            var address = cached;
            address.setPort(options.port);
            results.putOne(io_value, .{ .address = address }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Closed => unreachable,
            };
        }
    }

    fn connect(ptr: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!net.Socket {
        const self = from(ptr);
        const ex = self.active.?;
        try ex.check();
        if (options.mode != .stream or options.timeout != .none) return error.OptionUnsupported;
        var storage: Io.Threaded.PosixAddress = undefined;
        const len = Io.Threaded.addressToPosix(address, &storage);
        const fd: c_int = if (builtin.os.tag == .linux) blk: {
            const raw = linux.socket(@intCast(Io.Threaded.posixAddressFamily(address)), linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
            if (linux.errno(raw) != .SUCCESS) return error.SystemResources;
            break :blk @intCast(raw);
        } else c.socket(Io.Threaded.posixAddressFamily(address), c.SOCK.STREAM, c.IPPROTO.TCP);
        if (fd < 0) return error.SystemResources;
        errdefer Io.Threaded.closeFd(fd);
        if (builtin.os.tag != .linux) {
            const flags = c.fcntl(fd, c.F.GETFL);
            if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true }))) < 0 or
                c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.Unexpected;
        }
        while (true) {
            const err: std.posix.E = if (builtin.os.tag == .linux)
                linux.errno(linux.connect(fd, &storage.any, len))
            else blk: {
                const rc = c.connect(fd, &storage.any, len);
                break :blk c.errno(rc);
            };
            if (err == .SUCCESS) break;
            if (err == .INTR) continue;
            if (err != .INPROGRESS and err != .ALREADY) return connectError(err);
            try ex.wait(fd, c.POLL.OUT);
            var socket_error: c_int = 0;
            var error_len: std.posix.socklen_t = @sizeOf(c_int);
            if (builtin.os.tag == .linux) {
                const raw = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&socket_error), &error_len);
                if (linux.errno(raw) != .SUCCESS) return error.Unexpected;
            } else if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, @ptrCast(&socket_error), &error_len) != 0) return error.Unexpected;
            if (socket_error != 0) return connectError(@as(std.posix.E, @fromBackingInt(@intCast(socket_error))));
            break;
        }
        return .{ .handle = fd, .address = address.* };
    }

    fn operate(ptr: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const self = from(ptr);
        const ex = self.active.?;
        while (true) {
            try ex.check();
            switch (op) {
                .net_read => |read| {
                    if (read.control.len != 0) return .{ .net_read = error.Unexpected };
                    const result = try self.base().operate(.{ .file_read_streaming = .{ .file = .{ .handle = read.socket_handle, .flags = .{ .nonblocking = true } }, .data = read.data } });
                    const n = result.file_read_streaming catch |err| switch (err) {
                        error.WouldBlock => {
                            try ex.wait(read.socket_handle, c.POLL.IN);
                            continue;
                        },
                        error.EndOfStream => return .{ .net_read = .{ .data_len = 0 } },
                        error.ConnectionResetByPeer => return .{ .net_read = error.ConnectionResetByPeer },
                        error.SocketUnconnected => return .{ .net_read = error.SocketUnconnected },
                        error.SystemResources => return .{ .net_read = error.SystemResources },
                        error.AccessDenied => return .{ .net_read = error.AccessDenied },
                        else => return .{ .net_read = error.Unexpected },
                    };
                    return .{ .net_read = .{ .data_len = n } };
                },
                .net_write => |write| {
                    if (write.control.len != 0) return .{ .net_write = error.Unexpected };
                    // File.writev treats ECONNRESET as an impossible non-socket
                    // error. Send one prefix directly instead: partial writes
                    // are part of Io's contract, and reset peers stay errors.
                    const bytes = prefix(write);
                    const n, const err = if (builtin.os.tag == .linux) blk: {
                        const raw = linux.sendto(write.socket_handle, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
                        break :blk .{ raw, linux.errno(raw) };
                    } else blk: {
                        const flags = if (@hasDecl(std.posix.MSG, "NOSIGNAL")) std.posix.MSG.NOSIGNAL else 0;
                        const sent = c.send(write.socket_handle, bytes.ptr, bytes.len, flags);
                        break :blk .{ @as(usize, @intCast(@max(sent, 0))), c.errno(sent) };
                    };
                    if (err == .SUCCESS) return .{ .net_write = n };
                    switch (err) {
                        .INTR => continue,
                        .AGAIN => {
                            try ex.wait(write.socket_handle, c.POLL.OUT);
                            continue;
                        },
                        .PIPE, .NOTCONN => return .{ .net_write = error.SocketUnconnected },
                        .CONNRESET => return .{ .net_write = error.ConnectionResetByPeer },
                        .NOBUFS, .NOMEM => return .{ .net_write = error.SystemResources },
                        .TIMEDOUT => return .{ .net_write = error.ConnectionTimedOut },
                        else => return .{ .net_write = error.Unexpected },
                    }
                },
                else => return self.base().operate(op),
            }
        }
    }
};

// A network write may consume any prefix of header + vectors + final splat.
// Avoid copying vectors or buffers just to issue a bounded partial send.
fn prefix(write: Io.Operation.NetWrite) []const u8 {
    if (write.header.len != 0) return write.header;
    if (write.data.len == 0) return "";
    for (write.data[0 .. write.data.len - 1]) |bytes| if (bytes.len != 0) return bytes;
    return if (write.splat != 0) write.data[write.data.len - 1] else "";
}

fn connectError(err: std.posix.E) net.IpAddress.ConnectError {
    return switch (err) {
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .NETUNREACH => error.NetworkUnreachable,
        .HOSTUNREACH => error.HostUnreachable,
        .TIMEDOUT => error.Timeout,
        .ACCES, .PERM => error.AccessDenied,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        else => error.Unexpected,
    };
}

pub const Exchange = struct {
    runtime: *Runtime,
    payload: []const u8,
    uri: std.Uri,
    method: []const u8,
    headers: []const std.http.Header,
    reply: response.Reply,
    fiber: ?Fiber = null,
    fd: c_int = -1,
    events: i16 = 0,
    canceled: bool = false,
    timed_out: bool = false,
    err: ?anyerror = null,
    deadline: i96,

    pub fn init(runtime: *Runtime, allocator: std.mem.Allocator, payload: []const u8, session: ?[]const u8, protocol: ?[]const u8, method: []const u8) !Exchange {
        if ((!std.mem.eql(u8, method, "POST") and !std.mem.eql(u8, method, "DELETE")) or
            std.mem.indexOfAny(u8, protocol orelse "", "\r\n") != null) return error.InvalidSessionHeader;
        if (session) |sid| {
            if (sid.len == 0) return error.InvalidSessionHeader;
            for (sid) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidSessionHeader;
        }
        var headers: std.ArrayList(std.http.Header) = .empty;
        if (std.mem.eql(u8, method, "POST")) try headers.appendSlice(allocator, &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "application/json, text/event-stream" },
        });
        if (runtime.cfg.token) |token| try headers.append(allocator, .{ .name = "Authorization", .value = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token}) });
        if (session) |sid| try headers.append(allocator, .{ .name = "MCP-Session-Id", .value = sid });
        if (protocol) |version| try headers.append(allocator, .{ .name = "MCP-Protocol-Version", .value = version });
        return .{
            .runtime = runtime,
            .payload = payload,
            .uri = runtime.uri,
            .method = method,
            .headers = headers.items,
            .reply = try response.Reply.init(allocator, payload, method, session != null),
            .deadline = Io.Clock.awake.now(runtime.base()).nanoseconds + @as(i96, runtime.cfg.timeout) * std.time.ns_per_s,
        };
    }

    fn check(self: *Exchange) Io.Cancelable!void {
        if (self.canceled) return error.Canceled;
        if (Io.Clock.awake.now(self.runtime.base()).nanoseconds >= self.deadline) {
            self.timed_out = true;
            return error.Canceled;
        }
    }

    fn wait(self: *Exchange, fd: c_int, events: i16) Io.Cancelable!void {
        try self.check();
        self.fd = fd;
        self.events = events;
        self.fiber.?.pause();
        self.fd = -1;
        try self.check();
    }

    /// First call allocates the stack at the Exchange's final, stable address.
    /// fd=-1 on return means metadata/events are ready; call again after handling
    /// them. Otherwise the owner polls fd/events before advancing this exchange.
    pub fn advance(self: *Exchange) !void {
        if (self.fiber == null) self.fiber = try Fiber.init(stack_size, self, entry);
        self.runtime.active = self;
        self.fiber.?.enter();
        self.runtime.active = null;
        if (self.err) |err| return err;
    }

    pub fn deinit(self: *Exchange) void {
        if (self.fiber) |*fiber| {
            if (!fiber.done) {
                self.canceled = true;
                self.advance() catch {};
            }
            std.debug.assert(fiber.done);
            fiber.deinit();
        }
        self.reply.deinit();
    }

    pub fn stackCapacity(self: *const Exchange) usize {
        return if (self.fiber) |fiber| fiber.mapping.len else 0;
    }

    fn entry(ptr: *anyopaque) void {
        const self: *Exchange = @ptrCast(@alignCast(ptr));
        self.perform() catch |err| {
            self.err = if (self.canceled) error.Canceled else if (self.timed_out) error.Timeout else err;
        };
    }

    fn perform(self: *Exchange) !void {
        self.runtime.client.now = Io.Clock.real.now(self.runtime.base());
        var request = try self.runtime.client.request(if (std.mem.eql(u8, self.method, "POST")) .POST else .DELETE, self.uri, .{ .redirect_behavior = .not_allowed, .keep_alive = false, .extra_headers = self.headers });
        defer {
            if (request.connection) |conn| conn.closing = true;
            request.deinit();
        }
        request.transfer_encoding = .{ .content_length = self.payload.len };
        var send_buffer: [8192]u8 = undefined;
        var body_writer = try request.sendBodyUnflushed(&send_buffer);
        try body_writer.writer.writeAll(self.payload);
        try body_writer.end();
        var redirect: [0]u8 = .{};
        var incoming = try request.receiveHead(&redirect);
        var sid: ?[]const u8 = null;
        var iterator = incoming.head.iterateHeaders();
        while (iterator.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
            sid = header.value;
        };
        try self.reply.begin(@backingInt(incoming.head.status), sid, incoming.head.content_type);
        if (self.reply.complete) return;
        // Publish initialization headers before reading an SSE request whose
        // concurrent answer needs those same session headers.
        try self.wait(-1, 0);
        var storage: [8192]u8 = undefined;
        var data: [16384]u8 = undefined;
        const reader = incoming.reader(&storage);
        while (!self.reply.complete) {
            var vectors = [_][]u8{&data};
            const n = reader.readVec(&vectors) catch |err| switch (err) {
                error.EndOfStream => {
                    try self.reply.feed("", true);
                    return;
                },
                else => return err,
            };
            try self.reply.feed(data[0..n], false);
            // Return after each bounded chunk; the owner services events,
            // other clients and absolute deadlines before the next read.
            if (!self.reply.complete) try self.wait(-1, 0);
        }
    }
};

test "partial socket sends preserve vector order and final splat semantics" {
    const data = [_][]const u8{ "", "body", "tail" };
    var op: Io.Operation.NetWrite = .{ .socket_handle = -1, .header = "head", .data = &data, .splat = 0 };
    try std.testing.expectEqualStrings("head", prefix(op));
    op.header = "";
    try std.testing.expectEqualStrings("body", prefix(op));
    op.data = data[2..];
    try std.testing.expectEqualStrings("", prefix(op));
    op.splat = 3;
    try std.testing.expectEqualStrings("tail", prefix(op));
    op.data = &.{};
    try std.testing.expectEqualStrings("", prefix(op));
}
