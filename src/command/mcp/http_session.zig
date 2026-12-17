//! Direct HTTP session owner: local sockets and curl pipes share one poll loop.
const std = @import("std");
const api = @import("../../api.zig");
const service = @import("../service.zig");
const process = @import("../service/process.zig");
const native_http = @import("build_options").no_curl_dep;
const backend = if (native_http) @import("http_native.zig") else @import("http_exchange.zig");
const Exchange = backend.Exchange;
const Config = @import("http_response.zig").Config;
const Disconnect = @import("disconnect.zig").Watcher;
const broker = @import("broker.zig");
const c = std.c;
const posix = std.posix;
const linux = std.os.linux;
const is_linux = @import("builtin").os.tag == .linux;
const frame_limit = 64 * 1024 * 1024;
const aggregate_limit = 256 * 1024 * 1024;
const max_clients = 64;
const protocol = "2025-03-26";
const init_payload = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"roots\":{\"listChanged\":false}},\"clientInfo\":{\"name\":\"m8\",\"version\":\"1\"}}}";
const initialized_payload = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
const Client = struct {
    fd: c_int = -1,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    input: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,
    sent: usize = 0,
    half_closed: bool = false,
    request: ?std.json.Value = null,
    dispatched: bool = false,
    done: bool = false,
    deadline: i96 = 0,
};
const Kind = enum { call, initialize, initialized, answer, cancel, delete };
const Transfer = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    exchange: ?Exchange = null,
    kind: Kind = .call,
    client: ?usize = null,
    deadline: i96 = 0,
};
const Phase = enum { initializing, barrier, ready, failed, stopping };
fn now(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}
fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(key) else null;
}
fn json(a: std.mem.Allocator, v: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, v, .{});
}
// Listeners and spawned pipes are already close-on-exec. Raw Darwin accepts
// acquire that descriptor flag at acceptance; only status flags change here.
fn nonblock(fd: c_int) !void {
    if (is_linux) {
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS or
            linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | @as(u32, @bitCast(linux.O{ .NONBLOCK = true })))) != .SUCCESS) return error.FcntlFailed;
    } else {
        const flags = c.fcntl(fd, c.F.GETFL);
        if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true }))) < 0) return error.FcntlFailed;
    }
}

fn socketWrite(fd: c_int, bytes: []const u8) !usize {
    if (is_linux) {
        const raw = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(raw)) {
            .SUCCESS => return @intCast(raw),
            .INTR => return error.Interrupted,
            .AGAIN => return error.WouldBlock,
            .PIPE => return error.BrokenPipe,
            .CONNRESET => return error.ConnectionResetByPeer,
            else => return error.WriteFailed,
        }
    }
    const n = c.write(fd, bytes.ptr, bytes.len);
    if (n >= 0) return @intCast(n);
    return switch (c.errno(-1)) {
        .INTR => error.Interrupted,
        .AGAIN => error.WouldBlock,
        .PIPE => error.BrokenPipe,
        .CONNRESET => error.ConnectionResetByPeer,
        else => error.WriteFailed,
    };
}

fn wouldBlockError(err: anyerror) bool {
    return err == error.WouldBlock or err == error.Interrupted;
}

const Owner = struct {
    ctx: api.Ctx,
    cfg: Config,
    watcher: Disconnect,
    native: if (native_http) backend.Runtime else void = if (native_http) .{} else {},
    clients: [max_clients]Client = @splat(.{}),
    transfers: [max_clients + 16]Transfer = @splat(.{}),
    session_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    profile_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    session: ?[]const u8 = null,
    profile: ?std.json.Value = null,
    root_result: std.json.Value,
    phase: Phase = .initializing,
    recovering: bool = false,

    fn deadline(self: *Owner) i96 {
        return now(self.ctx.io) + @as(i96, self.cfg.timeout) * std.time.ns_per_s;
    }

    fn closeClient(self: *Owner, i: usize) void {
        const cl = &self.clients[i];
        if (cl.fd < 0) return;
        for (&self.transfers) |*t| if (t.exchange != null and t.client == i) self.closeTransfer(t);
        self.watcher.remove(cl.fd) catch {};
        std.Io.Threaded.closeFd(cl.fd);
        cl.arena.deinit();
        cl.* = .{};
    }

    fn disconnectClient(self: *Owner, i: usize) void {
        const cl = &self.clients[i];
        if (cl.dispatched and !cl.done and self.phase == .ready) {
            if (cl.request) |request| if (get(request, "id")) |id| {
                const payload = json(cl.arena.allocator(), .{ .jsonrpc = "2.0", .method = "notifications/cancelled", .params = .{ .requestId = id } }) catch {
                    self.closeClient(i);
                    return;
                };
                self.start(.cancel, null, payload) catch {};
            };
        }
        self.closeClient(i);
    }

    fn closeTransfer(self: *Owner, t: *Transfer) void {
        if (t.exchange) |*ex| {
            if (comptime native_http) ex.deinit() else ex.deinit(self.ctx.io);
        }
        t.arena.deinit();
        t.* = .{};
    }

    fn start(self: *Owner, kind: Kind, client: ?usize, payload: []const u8) !void {
        for (&self.transfers) |*t| if (t.exchange == null) {
            errdefer self.closeTransfer(t);
            const a = t.arena.allocator();
            t.kind = kind;
            t.client = client;
            t.deadline = self.deadline();
            const body = try a.dupe(u8, payload);
            const version: ?[]const u8 = if (kind == .initialize) null else protocol;
            const method: []const u8 = if (kind == .delete) "DELETE" else "POST";
            if (comptime native_http) {
                t.exchange = try Exchange.init(&self.native, a, body, self.session, version, method);
            } else {
                t.exchange = try Exchange.init(self.ctx, a, self.cfg, body, self.session, version, method);
                try nonblock(@intCast(t.exchange.?.child.stdin.?.handle));
                try nonblock(@intCast(t.exchange.?.child.stdout.?.handle));
            }
            return;
        };
        return error.TooManyExchanges;
    }

    fn queue(self: *Owner, i: usize, bytes: []const u8, final: bool) !void {
        const cl = &self.clients[i];
        if (bytes.len + 1 > frame_limit -| cl.output.items.len) return error.FrameLimit;
        try cl.output.appendSlice(cl.arena.allocator(), bytes);
        try cl.output.append(cl.arena.allocator(), '\n');
        cl.done = final;
    }

    fn failClient(self: *Owner, i: usize, text: []const u8) !void {
        const cl = &self.clients[i];
        if (cl.request) |request| {
            if (get(request, "id")) |id| {
                try self.queue(i, try broker.rpcError(cl.arena.allocator(), id, -32603, text), true);
                return;
            }
        }
        self.closeClient(i);
    }

    fn failSession(self: *Owner) !void {
        self.phase = .failed;
        for (&self.transfers) |*t| if (t.exchange != null) self.closeTransfer(t);
        for (&self.clients, 0..) |*cl, i| if (cl.fd >= 0 and !cl.done) try self.failClient(i, "upstream session unavailable");
    }

    fn expired(self: *Owner) !void {
        // Nothing in flight is replayed: its application outcome is unknown.
        for (&self.transfers) |*t| if (t.exchange != null) {
            if (t.client) |i| try self.failClient(i, "upstream session expired; call outcome uncertain");
            self.closeTransfer(t);
        };
        if (self.recovering or self.phase != .ready) return self.failSession();
        self.recovering = true;
        self.phase = .initializing;
        _ = self.session_arena.reset(.free_all);
        self.session = null;
        self.start(.initialize, null, init_payload) catch {
            try self.failSession();
        };
    }

    fn dispatch(self: *Owner, i: usize) !void {
        const cl = &self.clients[i];
        const request = cl.request orelse return;
        if (cl.dispatched or cl.done) return;
        const method = get(request, "method") orelse {
            self.closeClient(i);
            return;
        };
        if (method != .string) {
            self.closeClient(i);
            return;
        }
        if (std.mem.eql(u8, method.string, "notifications/initialized")) {
            self.closeClient(i);
            return;
        }
        if (self.phase == .failed) return self.failClient(i, "upstream session unavailable");
        if (self.phase != .ready) return;
        cl.dispatched = true;
        const a = cl.arena.allocator();
        if (std.mem.eql(u8, method.string, "initialize")) {
            const id = get(request, "id") orelse {
                self.closeClient(i);
                return;
            };
            try self.queue(i, try broker.response(a, id, self.profile.?), true);
        } else if (std.mem.eql(u8, method.string, "ping")) {
            if (get(request, "id")) |id| try self.queue(i, try broker.response(a, id, .{ .object = .empty }), true) else self.closeClient(i);
        } else {
            self.start(.call, i, try json(a, request)) catch {
                try self.failClient(i, "cannot start upstream exchange");
            };
        }
    }

    fn event(self: *Owner, t: *Transfer, bytes: []const u8) !void {
        const a = t.arena.allocator();
        const msg = try broker.validEnvelope(a, bytes);
        const method = get(msg, "method") orelse return;
        if (get(msg, "id")) |id| {
            const reply = if (method == .string and std.mem.eql(u8, method.string, "ping"))
                try broker.response(a, id, .{ .object = .empty })
            else if (method == .string and std.mem.eql(u8, method.string, "roots/list"))
                try broker.response(a, id, self.root_result)
            else
                try broker.rpcError(a, id, -32601, "method not found");
            try self.start(.answer, null, reply);
        } else if (t.client) |i| try self.queue(i, bytes, false);
    }

    fn cacheProfile(self: *Owner, result: std.json.Value) !void {
        const version = get(result, "protocolVersion") orelse return error.InvalidInitReply;
        const caps = get(result, "capabilities") orelse return error.InvalidInitReply;
        if (version != .string or !std.mem.eql(u8, version.string, protocol) or caps != .object) return error.IncompatibleUpstreamProfile;
        if (self.profile) |original| {
            if (!sameValue(get(original, "capabilities").?, caps)) return error.IncompatibleUpstreamProfile;
        } else {
            const a = self.profile_arena.allocator();
            self.profile = try std.json.parseFromSliceLeaky(std.json.Value, a, try json(a, result), .{ .allocate = .alloc_always });
        }
    }

    fn finished(self: *Owner, t: *Transfer) !void {
        const ex = &t.exchange.?.reply;
        switch (t.kind) {
            .initialize => {
                const bytes = ex.final orelse return error.InvalidInitReply;
                const msg = try broker.validEnvelope(t.arena.allocator(), bytes);
                const result = get(msg, "result") orelse return error.InvalidInitReply;
                try self.cacheProfile(result);
                self.closeTransfer(t);
                self.phase = .barrier;
                self.start(.initialized, null, initialized_payload) catch {
                    try self.failSession();
                };
            },
            .initialized => {
                self.closeTransfer(t);
                self.phase = .ready;
                self.recovering = false;
            },
            .call => {
                if (t.client) |i| {
                    if (ex.final) |bytes| try self.queue(i, bytes, true) else self.closeClient(i);
                }
                self.closeTransfer(t);
            },
            .answer, .cancel, .delete => self.closeTransfer(t),
        }
    }

    fn advance(self: *Owner, t: *Transfer, input: bool, revents: i16) !void {
        const ex = &t.exchange.?;
        if (comptime native_http) {
            try ex.advance();
        } else {
            if (input) {
                if (revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL) != 0) return error.UpstreamClosed;
                const bytes = ex.inputSlice();
                const pipe: std.Io.File = .{ .handle = ex.child.stdin.?.handle, .flags = .{ .nonblocking = true } };
                const n = pipe.writeStreaming(self.ctx.io, "", &.{bytes}, 1) catch |err| {
                    if (!wouldBlockError(err)) return error.WriteFailed;
                    return;
                };
                if (n > 0) ex.wrote(n);
                if (ex.offset == ex.input.len) ex.closeInput(self.ctx.io);
                return;
            }
            var buf: [16384]u8 = undefined;
            const n = posix.read(@intCast(ex.child.stdout.?.handle), &buf) catch |err| {
                if (wouldBlockError(err)) return;
                return error.ReadFailed;
            };
            try ex.feed(buf[0..n], n == 0);
        }
        const reply = &ex.reply;
        if (t.kind == .initialize and reply.session != null and self.session == null)
            self.session = try self.session_arena.allocator().dupe(u8, reply.session.?);
        for (reply.events.items) |bytes| try self.event(t, bytes);
        reply.events.clearRetainingCapacity();
        if (reply.complete) try self.finished(t);
    }

    fn transferError(self: *Owner, t: *Transfer, err: anyerror) !void {
        if (err == error.SessionExpired) return self.expired();
        switch (t.kind) {
            .initialize, .initialized, .answer => try self.failSession(),
            .call => {
                if (t.client) |i| try self.failClient(i, "upstream exchange failed; call outcome uncertain");
                self.closeTransfer(t);
            },
            .cancel, .delete => self.closeTransfer(t),
        }
    }

    fn readClient(self: *Owner, i: usize) !void {
        const cl = &self.clients[i];
        var buf: [8192]u8 = undefined;
        const n = posix.read(cl.fd, &buf) catch |err| {
            if (!wouldBlockError(err)) self.disconnectClient(i);
            return;
        };
        if (n == 0) {
            cl.half_closed = true;
            try self.watcher.add(cl.fd);
        } else if (cl.request == null) {
            if (@as(usize, @intCast(n)) > frame_limit -| cl.input.items.len) {
                self.closeClient(i);
                return;
            }
            try cl.input.appendSlice(cl.arena.allocator(), buf[0..@intCast(n)]);
        }
        if (cl.request != null) return;
        const end = std.mem.indexOfScalar(u8, cl.input.items, '\n') orelse if (cl.half_closed) cl.input.items.len else return;
        const raw = std.mem.trimEnd(u8, cl.input.items[0..end], "\r");
        cl.request = broker.validEnvelope(cl.arena.allocator(), raw) catch {
            self.closeClient(i);
            return;
        };
    }

    fn memory(self: *Owner) usize {
        var total = self.session_arena.queryCapacity() + self.profile_arena.queryCapacity();
        for (&self.clients) |*cl| total += cl.arena.queryCapacity();
        for (&self.transfers) |*t| {
            total += t.arena.queryCapacity();
            if (comptime native_http) if (t.exchange) |*ex| {
                total += ex.stackCapacity();
            };
        }
        return total;
    }
};

fn sameValue(lhs: std.json.Value, rhs: std.json.Value) bool {
    if (std.meta.activeTag(lhs) != std.meta.activeTag(rhs)) return false;
    return switch (lhs) {
        .null => true,
        .bool => |v| v == rhs.bool,
        .integer => |v| v == rhs.integer,
        .float => |v| v == rhs.float,
        .number_string => |v| std.mem.eql(u8, v, rhs.number_string),
        .string => |v| std.mem.eql(u8, v, rhs.string),
        .array => |v| blk: {
            if (v.items.len != rhs.array.items.len) break :blk false;
            for (v.items, rhs.array.items) |x, y| if (!sameValue(x, y)) break :blk false;
            break :blk true;
        },
        .object => |v| blk: {
            if (v.count() != rhs.object.count()) break :blk false;
            var it = v.iterator();
            while (it.next()) |entry| if (!sameValue(entry.value_ptr.*, rhs.object.get(entry.key_ptr.*) orelse break :blk false)) break :blk false;
            break :blk true;
        },
    };
}

/// One endpoint owner, one upstream session, and no transport/worker m8 children.
pub fn run(ctx: api.Ctx, cfg: Config) !u8 {
    const signals = process.Signals.init();
    defer signals.deinit();
    if (process.wakeFd() < 0) return error.WakeUnavailable;
    const stdin = ctx.stdin orelse return error.MissingEndpointStdin;
    const raw = try stdin.allocRemaining(ctx.arena, .limited(256));
    const endpoint = std.mem.trimEnd(u8, raw, "\r\n");
    if (endpoint.len == 0 or std.mem.indexOfAny(u8, endpoint, "\r\n\x00") != null) return error.InvalidSocketPath;
    var listener = try service.listenRestricted(ctx.io, ctx.arena, endpoint);
    defer listener.deinit(ctx.io);
    const listen_fd: c_int = @intCast(listener.server.socket.handle);
    try nonblock(listen_fd);
    var owner: Owner = .{ .ctx = ctx, .cfg = cfg, .watcher = try Disconnect.init(), .root_result = try broker.roots(ctx) };
    defer owner.watcher.deinit();
    if (comptime native_http) try owner.native.init(std.heap.page_allocator, cfg, null);
    defer if (native_http) owner.native.deinit();
    defer owner.session_arena.deinit();
    defer owner.profile_arena.deinit();
    defer for (0..max_clients) |i| owner.closeClient(i);
    defer for (&owner.transfers) |*t| if (t.exchange != null) owner.closeTransfer(t);
    try owner.start(.initialize, null, init_payload);
    const Ref = union(enum) { listener, wake, disconnect, client: usize, pipe_in: usize, pipe_out: usize, native: usize };
    const poll_capacity = 3 + max_clients + 2 * (max_clients + 16);
    while (true) {
        const stamp = now(ctx.io);
        for (&owner.transfers) |*t| if (t.exchange != null and stamp >= t.deadline) try owner.transferError(t, error.Timeout);
        if (comptime native_http) for (&owner.transfers) |*t| if (t.exchange) |*ex| {
            if (ex.fd < 0) owner.advance(t, false, 0) catch |err| {
                try owner.transferError(t, err);
                break;
            };
        };
        for (&owner.clients, 0..) |*cl, i| if (cl.fd >= 0) {
            if (stamp >= cl.deadline) owner.disconnectClient(i) else try owner.dispatch(i);
        };
        if (owner.memory() > aggregate_limit) return error.AggregateLimit;
        var active = false;
        var until: ?i96 = null;
        for (&owner.transfers) |*t| if (t.exchange != null) {
            active = true;
            until = @min(until orelse t.deadline, t.deadline);
        };
        if (owner.phase == .stopping and !active) break;
        for (&owner.clients) |*cl| if (cl.fd >= 0) {
            until = @min(until orelse cl.deadline, cl.deadline);
        };
        var fds: [poll_capacity]std.posix.pollfd = undefined;
        var refs: [poll_capacity]Ref = undefined;
        var count: usize = 0;
        const add = struct {
            fn fd(f: []std.posix.pollfd, r: []Ref, n: *usize, handle: c_int, events: i16, ref: Ref) void {
                f[n.*] = .{ .fd = handle, .events = events, .revents = 0 };
                r[n.*] = ref;
                n.* += 1;
            }
        }.fd;
        if (owner.phase != .stopping) add(&fds, &refs, &count, listen_fd, posix.POLL.IN, .listener);
        add(&fds, &refs, &count, process.wakeFd(), posix.POLL.IN, .wake);
        add(&fds, &refs, &count, owner.watcher.waitableFd(), posix.POLL.IN, .disconnect);
        for (&owner.clients, 0..) |*cl, i| if (cl.fd >= 0) {
            add(&fds, &refs, &count, cl.fd, (if (!cl.half_closed) posix.POLL.IN else @as(i16, 0)) | (if (cl.sent < cl.output.items.len) posix.POLL.OUT else @as(i16, 0)), .{ .client = i });
        };
        var runnable = false;
        for (&owner.transfers, 0..) |*t, i| if (t.exchange) |*ex| {
            if (comptime native_http) {
                if (ex.fd >= 0) add(&fds, &refs, &count, ex.fd, ex.events, .{ .native = i }) else runnable = true;
            } else {
                if (ex.child.stdin) |pipe| add(&fds, &refs, &count, @intCast(pipe.handle), posix.POLL.OUT, .{ .pipe_in = i });
                add(&fds, &refs, &count, @intCast(ex.child.stdout.?.handle), posix.POLL.IN, .{ .pipe_out = i });
            }
        };
        const wait: c_int = if (runnable) 0 else if (until) |end| @intCast(@min(std.math.maxInt(c_int), @max(0, @divTrunc(end - now(ctx.io) + std.time.ns_per_ms - 1, std.time.ns_per_ms)))) else -1;
        _ = posix.poll(fds[0..count], wait) catch |err| {
            if (err == error.Interrupted) continue;
            return error.PollFailed;
        };
        for (fds[0..count], refs[0..count]) |p, ref| {
            if (p.revents == 0) continue;
            switch (ref) {
                .wake => {
                    process.drainWake();
                    if (!process.isInterrupted()) continue;
                    if (owner.phase == .stopping) continue;
                    for (0..max_clients) |i| owner.closeClient(i);
                    for (&owner.transfers) |*t| if (t.exchange != null) owner.closeTransfer(t);
                    owner.phase = .stopping;
                    if (owner.session != null) owner.start(.delete, null, "") catch {};
                    // Rebuild the poll set; closed descriptors may be reused by DELETE.
                    break;
                },
                .listener => {
                    while (true) {
                        const accepted: c_int = if (is_linux) blk: {
                            const accepted_raw = linux.accept4(listen_fd, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
                            switch (linux.errno(accepted_raw)) {
                                .SUCCESS => break :blk @intCast(accepted_raw),
                                .AGAIN, .INTR => break,
                                else => return error.AcceptFailed,
                            }
                        } else blk: {
                            const fd = c.accept(listen_fd, null, null);
                            if (fd < 0) {
                                if (c.errno(-1) == .AGAIN or c.errno(-1) == .INTR) break;
                                return error.AcceptFailed;
                            }
                            if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) {
                                std.Io.Threaded.closeFd(fd);
                                continue;
                            }
                            nonblock(@intCast(fd)) catch {
                                std.Io.Threaded.closeFd(fd);
                                continue;
                            };
                            break :blk @intCast(fd);
                        };
                        const fd = accepted;
                        var found = false;
                        for (&owner.clients) |*cl| if (cl.fd < 0) {
                            cl.fd = @intCast(fd);
                            cl.deadline = owner.deadline();
                            found = true;
                            break;
                        };
                        if (!found) std.Io.Threaded.closeFd(fd);
                    }
                },
                .disconnect => {
                    var dead: [max_clients]c.fd_t = undefined;
                    const n = try owner.watcher.drain(&dead);
                    for (dead[0..n]) |fd| for (&owner.clients, 0..) |*cl, i| if (cl.fd == fd) {
                        owner.disconnectClient(i);
                        break;
                    };
                    // Cancellation may reuse a pipe descriptor from this poll set.
                    break;
                },
                .client => |i| {
                    const cl = &owner.clients[i];
                    if (cl.fd != p.fd) continue;
                    if (p.revents & (posix.POLL.ERR | posix.POLL.NVAL) != 0) {
                        owner.disconnectClient(i);
                        break;
                    }
                    if (!cl.half_closed and p.revents & (posix.POLL.IN | posix.POLL.HUP) != 0) try owner.readClient(i);
                    if (cl.fd < 0) break;
                    if (p.revents & posix.POLL.OUT != 0 and cl.sent < cl.output.items.len) {
                        const bytes = cl.output.items[cl.sent..@min(cl.output.items.len, cl.sent + process.pipe_write_limit)];
                        const n = socketWrite(cl.fd, bytes) catch |err| {
                            if (wouldBlockError(err)) continue;
                            owner.disconnectClient(i);
                            break;
                        };
                        if (n == 0) {
                            owner.disconnectClient(i);
                            break;
                        }
                        cl.sent += n;
                    }
                    if (cl.done and cl.sent == cl.output.items.len) owner.closeClient(i);
                },
                .native => |i| {
                    if (comptime native_http) {
                        const t = &owner.transfers[i];
                        const ex = if (t.exchange) |*ex| ex else continue;
                        if (ex.fd != p.fd) continue;
                        owner.advance(t, false, p.revents) catch |err| {
                            try owner.transferError(t, err);
                            break;
                        };
                    }
                },
                .pipe_in, .pipe_out => |i| {
                    if (comptime !native_http) {
                        const t = &owner.transfers[i];
                        const ex = if (t.exchange) |*ex| ex else continue;
                        const input = ref == .pipe_in;
                        const pipe = (if (input) ex.child.stdin else ex.child.stdout) orelse continue;
                        if (pipe.handle != p.fd) continue;
                        owner.advance(t, input, p.revents) catch |err| {
                            try owner.transferError(t, err);
                            // Recovery can replace every transfer and reuse pipe descriptors.
                            break;
                        };
                    }
                },
            }
        }
    }
    return process.interruptStatus();
}

test "direct local initialize preserves independent client IDs and cached profile" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    const a = ctx.arena;
    const profile = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{}}", .{});
    var owner: Owner = .{ .ctx = ctx, .cfg = .{ .url = "http://fixture.invalid", .token = null, .timeout = 1 }, .watcher = undefined, .root_result = .null, .phase = .ready, .profile = profile };
    defer for (&owner.clients) |*cl| cl.arena.deinit();
    for (0..2) |i| {
        owner.clients[i].request = try broker.validEnvelope(a, "{\"jsonrpc\":\"2.0\",\"id\":\"same-id\",\"method\":\"initialize\"}");
        try owner.dispatch(i);
        try std.testing.expect(owner.clients[i].done);
        const reply = try broker.validEnvelope(a, std.mem.trimEnd(u8, owner.clients[i].output.items, "\n"));
        try std.testing.expectEqualStrings("same-id", get(reply, "id").?.string);
        try std.testing.expect(sameValue(profile, get(reply, "result").?));
    }
}

test "recovery capabilities compare structurally rather than JSON key order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tools\":{},\"resources\":{\"subscribe\":false}}", .{});
    const two = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"resources\":{\"subscribe\":false},\"tools\":{}}", .{});
    const different = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tools\":{}}", .{});
    try std.testing.expect(sameValue(one, two));
    try std.testing.expect(!sameValue(one, different));
}

test "initialization cache rejects recovery changes and retains original identity" {
    var invocation = try @import("../../command_input_test.zig").Invocation.init();
    defer invocation.deinit();
    const ctx = invocation.ctx(&.{}, null);
    var owner: Owner = .{ .ctx = ctx, .cfg = .{ .url = "http://fixture.invalid", .token = null, .timeout = 1 }, .watcher = undefined, .root_result = .null };
    defer owner.profile_arena.deinit();
    const original = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, "{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{},\"resources\":{}},\"serverInfo\":{\"name\":\"original\"}}", .{});
    try owner.cacheProfile(original);
    const reordered = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, "{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"resources\":{},\"tools\":{}},\"serverInfo\":{\"name\":\"replacement\"}}", .{});
    try owner.cacheProfile(reordered);
    try std.testing.expectEqualStrings("original", get(get(owner.profile.?, "serverInfo").?, "name").?.string);
    const incompatible = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, "{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{}}", .{});
    try std.testing.expectError(error.IncompatibleUpstreamProfile, owner.cacheProfile(incompatible));
    const wrong_version = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, "{\"protocolVersion\":\"unknown\",\"capabilities\":{}}", .{});
    try std.testing.expectError(error.IncompatibleUpstreamProfile, owner.cacheProfile(wrong_version));
}

test "HTTP child pipes retain close-on-exec while enabling nonblocking" {
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    for ([_]std.Io.File{ child.stdin.?, child.stdout.? }) |pipe| {
        const fd = pipe.handle;
        try nonblock(fd);
        if (is_linux) {
            const descriptor_flags = linux.fcntl(fd, linux.F.GETFD, 0);
            const status_flags = linux.fcntl(fd, linux.F.GETFL, 0);
            try std.testing.expect(linux.errno(descriptor_flags) == .SUCCESS);
            try std.testing.expect(linux.errno(status_flags) == .SUCCESS);
            try std.testing.expect(descriptor_flags & linux.FD_CLOEXEC != 0);
            try std.testing.expect(status_flags & @as(u32, @bitCast(linux.O{ .NONBLOCK = true })) != 0);
        } else {
            const descriptor_flags = c.fcntl(fd, c.F.GETFD);
            const status_flags = c.fcntl(fd, c.F.GETFL);
            try std.testing.expect(descriptor_flags >= 0 and descriptor_flags & @as(c_int, c.FD_CLOEXEC) != 0);
            try std.testing.expect(status_flags >= 0 and status_flags & @as(c_int, @bitCast(c.O{ .NONBLOCK = true })) != 0);
        }
    }
}
