//! Live stdlib HTTP concurrency contract. A denied bind fails, never skips.
//! Connection/task shape follows the community std.Io examples recorded in
//! dev/MCP_APPROACH.md; no external fixture runtime or network service is used.
const std = @import("std");
const Io = std.Io;
const http_request = @import("command/mcp/http_request.zig");
const payload = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}";
const answer = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}";

fn expectReplyJson(expected: []const u8, actual: std.json.Value) !void {
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, actual, .{});
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings(expected, encoded);
}

comptime {
    _ = @import("mcp_disconnect_test.zig");
    _ = @import("mcp_socket_io_test.zig");
    _ = @import("mcp_runtime_test.zig");
    _ = @import("mcp_tls_io_test.zig");
}

const Peer = struct {
    io: Io,
    server: *Io.net.Server,
    entered: Io.Queue(u8),
    hold: Io.Queue(u8),

    fn handle(self: *Peer, stream: Io.net.Stream) !void {
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http.receiveHead() catch |err| switch (err) {
            error.ReadFailed => return reader.err orelse err,
            else => return err,
        };
        if (std.mem.eql(u8, request.head.target, "/slow")) {
            // A handshake, not a timing assumption: the owner knows headers
            // arrived before starting the independent request and canceling.
            try self.entered.putOne(self.io, 1);
            _ = try self.hold.getOne(self.io);
            return error.SlowRequestShouldNotBeReleased;
        }
        if (!std.mem.eql(u8, request.head.target, "/fast")) return error.UnexpectedTarget;
        try request.respond(answer, .{
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "MCP-Session-Id", .value = "fixture-session" },
            },
        });
    }

    fn serve(self: *Peer) !void {
        const Completion = union(enum) { first: anyerror!void, second: anyerror!void, third: anyerror!void };
        var storage: [3]Completion = undefined;
        var tasks = Io.Select(Completion).init(self.io, &storage);
        defer tasks.cancelDiscard();
        inline for (.{ .first, .second, .third }) |tag| {
            const stream = try self.server.accept(self.io);
            tasks.concurrent(tag, handle, .{ self, stream }) catch |err| {
                stream.close(self.io);
                return err;
            };
        }
        // Keep handler failures visible rather than swallowing them in a Group.
        while (true) switch (try tasks.await()) {
            inline else => |result| try result,
        };
    }
};

fn fetch(io: Io, url: []const u8) !void {
    const result = try http_request.run(std.testing.allocator, io, .{ .url = url, .token = null, .timeout = 4 }, .{ .expected_id = 7, .payload = payload });
    defer result.deinit();
    try expectReplyJson(answer, result.reply.final.?);
    try std.testing.expectEqualStrings("fixture-session", result.reply.session.?);
}

fn scenario(io: Io, server: *Io.net.Server) !void {
    var entered_storage: [1]u8 = undefined;
    var hold_storage: [1]u8 = undefined;
    var peer: Peer = .{ .io = io, .server = server, .entered = .init(&entered_storage), .hold = .init(&hold_storage) };
    defer peer.entered.close(io);
    defer peer.hold.close(io);
    var server_task = try io.concurrent(Peer.serve, .{&peer});
    defer _ = server_task.cancel(io) catch {};
    const slow_url = try std.fmt.allocPrint(std.heap.page_allocator, "http://{f}/slow", .{server.socket.address});
    defer std.heap.page_allocator.free(slow_url);
    const fast_url = try std.fmt.allocPrint(std.heap.page_allocator, "http://{f}/fast", .{server.socket.address});
    defer std.heap.page_allocator.free(fast_url);
    var slow = try io.concurrent(fetch, .{ io, slow_url });
    defer _ = slow.cancel(io) catch {};
    _ = try peer.entered.getOne(io);
    // This must complete while /slow is blocked in receiveHead, not afterwards.
    try fetch(io, fast_url);
    try std.testing.expectError(error.Canceled, slow.cancel(io));
    // Independent work also succeeds after the cancellation has settled.
    try fetch(io, fast_url);
    // A failed peer task is not a successful proof. All normal fast handlers
    // finish; only the deliberately held handler remains for cancellation.
    try std.testing.expectError(error.Canceled, server_task.cancel(io));
}

fn timer(io: Io) Io.Cancelable!void {
    try io.sleep(.fromSeconds(5), .awake);
}

fn runLive(comptime run: fn (Io, *Io.net.Server) anyerror!void) !void {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = address.listen(io, .{}) catch |err| {
        std.debug.print("\nlive MCP I/O requires loopback bind permission: {s}; no runtime pass claimed\n", .{@errorName(err)});
        return err;
    };
    defer server.deinit(io);
    const Completion = union(enum) { scenario: anyerror!void, timeout: Io.Cancelable!void };
    var storage: [2]Completion = undefined;
    var tasks = Io.Select(Completion).init(io, &storage);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.scenario, run, .{ io, &server });
    try tasks.concurrent(.timeout, timer, .{io});
    switch (try tasks.await()) {
        .scenario => |result| try result,
        .timeout => return error.TestTimedOut,
    }
}

const StreamCase = struct {
    io: Io,
    server: *Io.net.Server,
    mode: enum { complete, cancel_body, timeout_body, timeout_headers },
    events: Io.Queue(http_request.Message),
    headers: Io.Queue(u8),
    hold: Io.Queue(u8),

    const server_call = "{\"jsonrpc\":\"2.0\",\"id\":\"peer-ping\",\"method\":\"ping\"}";
    const server_answer = "{\"jsonrpc\":\"2.0\",\"id\":\"peer-ping\",\"result\":{}}";

    fn serve(self: *StreamCase) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/events")) return error.UnexpectedRequest;
        // Check actual outgoing transport metadata rather than using the
        // production header builder to define fixture expectations.
        var headers = request.iterateHeaders();
        var checked: u8 = 0;
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "Authorization")) {
                try std.testing.expectEqualStrings("Bearer fixture-token", header.value);
                checked |= 1;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Session-Id")) {
                try std.testing.expectEqualStrings("fixture-session", header.value);
                checked |= 2;
            } else if (std.ascii.eqlIgnoreCase(header.name, "MCP-Protocol-Version")) {
                try std.testing.expectEqualStrings("2025-03-26", header.value);
                checked |= 4;
            } else if (std.ascii.eqlIgnoreCase(header.name, "Accept")) {
                try std.testing.expectEqualStrings("application/json, text/event-stream", header.value);
                checked |= 8;
            }
        }
        try std.testing.expectEqual(@as(u8, 15), checked);
        // Signal only after the fixture has parsed the request headers. The
        // owner races this handshake against exchange completion.
        try self.headers.putOne(self.io, 1);
        if (self.mode == .timeout_headers) {
            _ = try self.hold.getOne(self.io);
            return error.HeadersShouldRemainPending;
        }
        var body_buffer: [128]u8 = undefined;
        var body = try request.respondStreaming(&body_buffer, .{
            .respond_options = .{
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/event-stream" },
                    .{ .name = "MCP-Session-Id", .value = "fixture-session" },
                },
            },
        });
        // Split within the JSON object and flush both the body and the socket
        // writer. BodyWriter.flush alone does not drain its body buffer.
        try body.writer.writeAll("data: {");
        try body.writer.flush();
        try body.flush();
        try body.writer.writeAll(server_call[1..]);
        try body.writer.writeAll("\n\n");
        try body.writer.flush();
        try body.flush();
        if (self.mode == .complete) {
            // The initial exchange cannot finish before a separate POST answers
            // this server request. This exercises event delivery while pending,
            // not just collection of events at response EOF.
            try self.receiveAnswer();
            try body.writer.writeAll("data: {");
            try body.writer.flush();
            try body.flush();
            try body.writer.writeAll(answer[1..]);
            try body.writer.writeAll("\n\n");
            try body.writer.flush();
            try body.flush();
        }
        // No terminating chunk or stream EOF: completion must be driven by the
        // matching SSE reply, or cancellation/deadline, not allocRemaining.
        _ = try self.hold.getOne(self.io);
        return error.StreamShouldRemainOpen;
    }

    fn receiveAnswer(self: *StreamCase) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/answer")) return error.UnexpectedAnswer;
        var transfer_buffer: [128]u8 = undefined;
        const body = request.readerExpectNone(&transfer_buffer);
        const bytes = try body.allocRemaining(std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(server_answer, bytes);
        try request.respond("", .{ .status = .accepted, .keep_alive = false });
    }

    fn expectExchangeError(result: anyerror!*http_request.Result, expected: anyerror) !void {
        if (result) |value| {
            value.deinit();
            return error.UnexpectedExchangeSuccess;
        } else |err| {
            try std.testing.expectEqual(expected, err);
        }
    }

    fn run(io: Io, server: *Io.net.Server, mode: @FieldType(StreamCase, "mode")) !void {
        var event_storage: [1]http_request.Message = undefined;
        var header_storage: [1]u8 = undefined;
        var hold_storage: [1]u8 = undefined;
        var self: StreamCase = .{
            .io = io,
            .server = server,
            .mode = mode,
            .events = .init(&event_storage),
            .headers = .init(&header_storage),
            .hold = .init(&hold_storage),
        };
        const url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/events", .{server.socket.address});
        defer std.testing.allocator.free(url);
        const cfg: http_request.Config = .{ .url = url, .token = "fixture-token", .timeout = 4 };
        const deadline: ?Io.Clock.Timestamp = if (mode == .timeout_body or mode == .timeout_headers)
            Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake })
        else
            null;
        const Completion = union(enum) {
            exchange: anyerror!*http_request.Result,
            message: anyerror!http_request.Message,
            headers: anyerror!u8,
        };
        var storage: [3]Completion = undefined;
        var tasks = Io.Select(Completion).init(io, &storage);
        var peer = try io.concurrent(serve, .{&self});
        // Join every producer and consumer before closing queues. Dispose any
        // completion not explicitly consumed below, then reclaim queued messages.
        defer {
            _ = peer.cancel(io) catch {};
            while (tasks.cancel()) |completion| switch (completion) {
                .exchange => |result| if (result) |value| value.deinit() else |_| {},
                .message => |result| if (result) |value| value.deinit() else |_| {},
                .headers => {},
            };
            self.events.close(io);
            self.headers.close(io);
            self.hold.close(io);
            while (self.events.getOne(io)) |message| message.deinit() else |_| {}
        }
        try tasks.concurrent(.exchange, http_request.run, .{ std.testing.allocator, io, cfg, http_request.Request{
            .expected_id = 7,
            .payload = payload,
            .session = "fixture-session",
            .protocol = "2025-03-26",
            .exchange_id = 73,
            .deadline = deadline,
            .events = &self.events,
        } });
        try tasks.concurrent(.headers, Io.Queue(u8).getOne, .{ &self.headers, io });
        switch (try tasks.await()) {
            .headers => |result| {
                _ = try result;
            },
            .exchange => |result| {
                const value = try result;
                value.deinit();
                return error.ExchangeCompletedBeforeHeaders;
            },
            .message => unreachable,
        }
        if (mode == .timeout_headers) {
            const now = Io.Clock.awake.now(io);
            try std.testing.expect(now.nanoseconds < deadline.?.raw.nanoseconds);
        } else {
            try tasks.concurrent(.message, Io.Queue(http_request.Message).getOne, .{ &self.events, io });
            switch (try tasks.await()) {
                .message => |result| {
                    const message = try result;
                    defer message.deinit();
                    try std.testing.expectEqual(@as(u64, 73), message.exchange_id);
                    try std.testing.expectEqualStrings(server_call, message.json);
                    if (mode == .timeout_body) {
                        const now = Io.Clock.awake.now(io);
                        try std.testing.expect(now.nanoseconds < deadline.?.raw.nanoseconds);
                    }
                },
                .exchange => |result| {
                    const value = try result;
                    value.deinit();
                    return error.ExchangeCompletedBeforeServerRequest;
                },
                .headers => unreachable,
            }
        }
        if (mode == .complete) {
            const answer_url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/answer", .{server.socket.address});
            defer std.testing.allocator.free(answer_url);
            var answer_cfg = cfg;
            answer_cfg.url = answer_url;
            const ack = try http_request.run(std.testing.allocator, io, answer_cfg, .{ .expected_id = null, .payload = server_answer });
            defer ack.deinit();
            try std.testing.expectEqual(@as(u16, 202), ack.reply.status);
        }
        const completion = if (mode == .cancel_body) tasks.cancel().? else try tasks.await();
        switch (completion) {
            .message => |result| {
                const message = try result;
                message.deinit();
                return error.UnexpectedMessage;
            },
            .headers => unreachable,
            .exchange => |result| switch (mode) {
                .cancel_body => try expectExchangeError(result, error.Canceled),
                .timeout_body, .timeout_headers => try expectExchangeError(result, error.Timeout),
                .complete => {
                    const value = try result;
                    defer value.deinit();
                    try expectReplyJson(answer, value.reply.final.?);
                    try std.testing.expectEqualStrings("fixture-session", value.reply.session.?);
                    try std.testing.expectEqual(@as(usize, 0), value.reply.events.items.len);
                },
            },
        }
        try std.testing.expectError(error.Canceled, peer.cancel(io));
    }

    fn complete(io: Io, server: *Io.net.Server) !void {
        try run(io, server, .complete);
    }
    fn cancelBody(io: Io, server: *Io.net.Server) !void {
        try run(io, server, .cancel_body);
    }
    fn timeoutBody(io: Io, server: *Io.net.Server) !void {
        try run(io, server, .timeout_body);
    }
    fn timeoutHeaders(io: Io, server: *Io.net.Server) !void {
        try run(io, server, .timeout_headers);
    }
};

test "ordinary stdlib HTTP overlaps requests and isolates canceled receiveHead" {
    try runLive(scenario);
}

test "ordinary stdlib HTTP cancels unfinished SSE after a parsed server request" {
    try runLive(StreamCase.cancelBody);
}

test "ordinary stdlib HTTP answers a server request then matches fragmented SSE before EOF" {
    try runLive(StreamCase.complete);
}

test "ordinary stdlib HTTP absolute exchange deadline covers pending response headers" {
    try runLive(StreamCase.timeoutHeaders);
}

test "ordinary stdlib HTTP absolute exchange deadline covers unfinished response body" {
    try runLive(StreamCase.timeoutBody);
}

const PolicyCase = struct {
    io: Io,
    server: *Io.net.Server,
    mode: enum { redirect, expired, bad_content, duplicate_session, wrong_id, rpc_error, accepted_notification, missing_response, delete },
    hold: Io.Queue(u8),

    const notification = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
    const rpc_error = "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32601,\"message\":\"no such method\"}}";

    fn serve(self: *PolicyCase) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        const method: std.http.Method = if (self.mode == .delete) .DELETE else .POST;
        if (request.head.method != method or !std.mem.eql(u8, request.head.target, "/policy")) return error.UnexpectedRequest;
        var transfer_buffer: [128]u8 = undefined;
        const body_reader = request.readerExpectNone(&transfer_buffer);
        const bytes = try body_reader.allocRemaining(std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(if (self.mode == .accepted_notification) notification else if (self.mode == .delete) "" else payload, bytes);
        switch (self.mode) {
            .wrong_id, .rpc_error, .accepted_notification, .missing_response, .delete => try request.respond(switch (self.mode) {
                .wrong_id => "{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{}}",
                .rpc_error => rpc_error,
                else => "",
            }, .{
                .status = if (self.mode == .delete) .method_not_allowed else if (self.mode == .accepted_notification or self.mode == .missing_response) .accepted else .ok,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            }),
            else => {
                var buffer: [0]u8 = .{};
                var body = try request.respondStreaming(&buffer, .{
                    .respond_options = .{
                        .status = switch (self.mode) {
                            .redirect => .temporary_redirect,
                            .expired => .not_found,
                            else => .ok,
                        },
                        .keep_alive = false,
                        .extra_headers = switch (self.mode) {
                            .redirect => &.{.{ .name = "location", .value = "/must-not-replay" }},
                            .bad_content => &.{.{ .name = "content-type", .value = "text/plain" }},
                            .duplicate_session => &.{
                                .{ .name = "content-type", .value = "application/json" },
                                .{ .name = "MCP-Session-Id", .value = "one" },
                                .{ .name = "MCP-Session-Id", .value = "two" },
                            },
                            else => &.{},
                        },
                    },
                });
                // Send only the headers: policy failure must not try to drain
                // this unfinished body. Any redirect/replay also gets stuck
                // without a second accept, producing Timeout rather than the
                // required original policy error.
                try body.flush();
            },
        }
        _ = try self.hold.getOne(self.io);
        return error.PolicyPeerShouldRemainHeld;
    }

    fn run(io: Io, server: *Io.net.Server) !void {
        const url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/policy", .{server.socket.address});
        defer std.testing.allocator.free(url);
        inline for (std.meta.tags(@FieldType(PolicyCase, "mode"))) |mode| {
            var hold_storage: [1]u8 = undefined;
            var self: PolicyCase = .{ .io = io, .server = server, .mode = mode, .hold = .init(&hold_storage) };
            defer self.hold.close(io);
            var peer = try io.concurrent(serve, .{&self});
            defer _ = peer.cancel(io) catch {};
            const result = http_request.run(std.testing.allocator, io, .{ .url = url, .token = null, .timeout = 1 }, .{
                .expected_id = if (mode == .accepted_notification or mode == .delete) null else 7,
                .payload = if (mode == .accepted_notification) notification else if (mode == .delete) "" else payload,
                .method = if (mode == .delete) .DELETE else .POST,
                .session = "fixture-session",
            });
            defer if (result) |value| value.deinit() else |_| {};
            switch (mode) {
                .redirect => try std.testing.expectError(error.HttpStatusFailure, result),
                .expired => try std.testing.expectError(error.SessionExpired, result),
                .bad_content => try std.testing.expectError(error.InvalidContentType, result),
                .duplicate_session => try std.testing.expectError(error.InvalidSessionHeader, result),
                .wrong_id => try std.testing.expectError(error.ResponseIdMismatch, result),
                .missing_response => try std.testing.expectError(error.MissingHttpResponse, result),
                .rpc_error => try expectReplyJson(rpc_error, (try result).reply.final.?),
                .accepted_notification, .delete => {
                    const value = try result;
                    try std.testing.expectEqual(@as(u16, if (mode == .delete) 405 else 202), value.reply.status);
                    try std.testing.expect(value.reply.complete);
                    try std.testing.expect(value.reply.final == null);
                },
            }
            try std.testing.expectError(error.Canceled, peer.cancel(io));
        }
    }
};

test "ordinary stdlib HTTP enforces shared response policy without draining or replay" {
    try runLive(PolicyCase.run);
}

// Curl-runner integration fixtures are deliberately separate from the ordinary
// stdlib-client cases above: they exercise the scoped process-backed runner.
const curl_exchange = @import("command/mcp/http_exchange.zig");
const api = @import("api.zig");
const curl_payload = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}";
const curl_answer = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}";

fn curlContext(arena: std.mem.Allocator, env: *std.process.Environ.Map, out: *std.Io.Writer, err: *std.Io.Writer, io: Io) api.Ctx {
    return .{ .arena = arena, .io = io, .mode = .md, .env = env, .args = &.{}, .in = "", .out = out, .err = err, .tty = null };
}

// Test-local deterministic clock race: actual response bytes matching `marker`
// advance the observed clock beyond the explicit deadline. The real timer is
// held in a cancelable long sleep, so a successful worker completion must
// enforce the absolute deadline itself rather than win via the deadline task.
const LateResponseIo = struct {
    var original: Io = undefined;
    var marker: []const u8 = "";
    var matched: std.atomic.Value(bool) = .init(false);
    var expired: std.atomic.Value(bool) = .init(false);
    var deadline_ns: i96 = 0;
    var history: [128]u8 = undefined;
    var history_len: usize = 0;

    fn wrap(io: Io, vtable: *Io.VTable, expected: []const u8, deadline: Io.Clock.Timestamp) Io {
        original = io;
        marker = expected;
        matched.store(false, .seq_cst);
        expired.store(false, .seq_cst);
        deadline_ns = deadline.raw.nanoseconds;
        history_len = 0;
        vtable.* = io.vtable.*;
        vtable.operate = operate;
        vtable.now = now;
        vtable.sleep = sleep;
        return .{ .userdata = io.userdata, .vtable = vtable };
    }

    fn now(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
        if (expired.load(.seq_cst)) return .{ .nanoseconds = deadline_ns + 1 };
        return original.vtable.now(userdata, clock);
    }

    fn sleep(_: ?*anyopaque, _: Io.Timeout) Io.Cancelable!void {
        try original.sleep(.fromSeconds(30), .awake);
    }

    fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const result = try original.vtable.operate(userdata, operation);
        switch (operation) {
            .net_read => |read| if (result.net_read) |bytes| consume(read.data, bytes.data_len) else |_| {},
            .file_read_streaming => |read| if (result.file_read_streaming) |count| consume(read.data, count) else |_| {},
            .net_receive => |read| {
                const received = result.net_receive;
                if (received[0] == null) consume(&.{read.data_buffer}, received[1]);
            },
            else => {},
        }
        return result;
    }

    fn consume(vectors: []const []u8, count: usize) void {
        var remaining = count;
        for (vectors) |vector| {
            const n = @min(remaining, vector.len);
            for (vector[0..n]) |byte| {
                if (history_len == marker.len) {
                    std.mem.copyForwards(u8, history[0 .. marker.len - 1], history[1..marker.len]);
                    history_len -= 1;
                }
                history[history_len] = byte;
                history_len += 1;
                if (history_len == marker.len and std.mem.eql(u8, history[0..history_len], marker)) {
                    matched.store(true, .seq_cst);
                    expired.store(true, .seq_cst);
                }
            }
            remaining -= n;
            if (remaining == 0) break;
        }
    }
};

const CurlJsonPeer = struct {
    io: Io,
    server: *Io.net.Server,
    response_body: []const u8,

    fn serve(self: *CurlJsonPeer) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var rb: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &rb);
        var wb: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &wb);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/curl-json")) return error.UnexpectedRequest;
        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(body);
        try std.testing.expectEqualStrings(curl_payload, body);
        try request.respond(self.response_body, .{
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "MCP-Session-Id", .value = "curl-session" },
            },
        });
    }
};

const CurlMalformedPeer = struct {
    io: Io,
    server: *Io.net.Server,

    fn serve(self: *CurlMalformedPeer) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var rb: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &rb);
        var wb: [128]u8 = undefined;
        var writer = stream.writer(self.io, &wb);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        try request.respond("{not-json", .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
    }
};

test "ordinary HTTP worker completion enforces late absolute deadline with timer held" {
    try runCurlLive(lateOrdinaryDeadlineScenario);
}

test "curl worker completion enforces late absolute deadline with timer held" {
    if (comptime @import("build_options").no_curl_dep) return error.SkipZigTest;
    try runCurlLive(lateCurlDeadlineScenario);
}

test "curl parser error after absolute deadline reports Timeout" {
    if (comptime @import("build_options").no_curl_dep) return error.SkipZigTest;
    try runCurlLive(lateCurlParseErrorScenario);
}

fn lateCurlParseErrorScenario(io: Io, server: *Io.net.Server) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var peer: CurlMalformedPeer = .{ .io = io, .server = server };
    var peer_task = try io.concurrent(CurlMalformedPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/curl-malformed", .{server.socket.address});
    defer std.testing.allocator.free(url);
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake });
    var io_vtable = io.vtable.*;
    const observed_io = LateResponseIo.wrap(io, &io_vtable, "{not-json", deadline);
    const ctx = curlContext(arena.allocator(), &env, &out.writer, &err.writer, observed_io);
    try std.testing.expectError(error.Timeout, curl_exchange.run(ctx, std.testing.allocator, .{ .url = url, .token = null, .timeout = 6 }, .{ .expected_id = 7, .payload = curl_payload, .deadline = deadline }));
    try std.testing.expect(LateResponseIo.matched.load(.seq_cst));
    try std.testing.expect(LateResponseIo.expired.load(.seq_cst));
}

fn lateOrdinaryDeadlineScenario(io: Io, server: *Io.net.Server) !void {
    var peer: CurlJsonPeer = .{ .io = io, .server = server, .response_body = curl_answer };
    var peer_task = try io.concurrent(CurlJsonPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/curl-json", .{server.socket.address});
    defer std.testing.allocator.free(url);
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake });
    var io_vtable = io.vtable.*;
    const observed_io = LateResponseIo.wrap(io, &io_vtable, curl_answer, deadline);
    try std.testing.expectError(error.Timeout, http_request.run(std.testing.allocator, observed_io, .{ .url = url, .token = null, .timeout = 6 }, .{ .expected_id = 7, .payload = curl_payload, .deadline = deadline }));
    try std.testing.expect(LateResponseIo.matched.load(.seq_cst));
    try std.testing.expect(LateResponseIo.expired.load(.seq_cst));
    _ = peer_task.cancel(io) catch {};
}

fn lateCurlDeadlineScenario(io: Io, server: *Io.net.Server) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var peer: CurlJsonPeer = .{ .io = io, .server = server, .response_body = curl_answer };
    var peer_task = try io.concurrent(CurlJsonPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/curl-json", .{server.socket.address});
    defer std.testing.allocator.free(url);
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake });
    var io_vtable = io.vtable.*;
    const observed_io = LateResponseIo.wrap(io, &io_vtable, curl_answer, deadline);
    const ctx = curlContext(arena.allocator(), &env, &out.writer, &err.writer, observed_io);
    try std.testing.expectError(error.Timeout, curl_exchange.run(ctx, std.testing.allocator, .{ .url = url, .token = null, .timeout = 6 }, .{ .expected_id = 7, .payload = curl_payload, .deadline = deadline }));
    try std.testing.expect(LateResponseIo.matched.load(.seq_cst));
    try std.testing.expect(LateResponseIo.expired.load(.seq_cst));
    _ = peer_task.cancel(io) catch {};
}

test "curl runner drains stdout after child exit and preserves large JSON status and body" {
    if (comptime @import("build_options").no_curl_dep) return error.SkipZigTest;
    try runCurlLive(curlJsonScenario);
}

fn curlJsonScenario(io: Io, server: *Io.net.Server) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    const blob = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer std.testing.allocator.free(blob);
    @memset(blob, 'x');
    const large_body = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{{\"blob\":\"{s}\"}}}}", .{blob});
    defer std.testing.allocator.free(large_body);
    var peer: CurlJsonPeer = .{ .io = io, .server = server, .response_body = large_body };
    var task = try io.concurrent(CurlJsonPeer.serve, .{&peer});
    defer _ = task.cancel(io) catch {};
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/curl-json", .{server.socket.address});
    defer std.testing.allocator.free(url);
    const ctx = curlContext(arena.allocator(), &env, &output.writer, &diagnostics.writer, io);
    var result = try curl_exchange.run(ctx, std.testing.allocator, .{ .url = url, .token = null, .timeout = 4 }, .{ .expected_id = 7, .payload = curl_payload });
    defer result.deinit();
    try std.testing.expectEqual(@as(u16, 200), result.reply.status);
    try expectReplyJson(large_body, result.reply.final.?);
    try std.testing.expectEqual(@as(usize, 2 * 1024 * 1024), result.reply.final.?.object.get("result").?.object.get("blob").?.string.len);
    try std.testing.expectEqualStrings("curl-session", result.reply.session.?);
    _ = task.cancel(io) catch {};
}

const CurlCancelPeer = struct {
    io: Io,
    server: *Io.net.Server,
    headers: Io.Queue(u8),
    release: Io.Queue(u8),

    fn serve(self: *CurlCancelPeer) !void {
        const stalled = try self.server.accept(self.io);
        var rb: [4096]u8 = undefined;
        var reader = stalled.reader(self.io, &rb);
        var wb: [1024]u8 = undefined;
        var writer = stalled.writer(self.io, &wb);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        _ = try http.receiveHead();
        try self.headers.putOne(self.io, 1);
        _ = try self.release.getOne(self.io);
        stalled.close(self.io);

        const timed = try self.server.accept(self.io);
        var timed_rb: [4096]u8 = undefined;
        var timed_reader = timed.reader(self.io, &timed_rb);
        var timed_wb: [1024]u8 = undefined;
        var timed_writer = timed.writer(self.io, &timed_wb);
        var timed_http = std.http.Server.init(&timed_reader.interface, &timed_writer.interface);
        _ = try timed_http.receiveHead();
        try self.headers.putOne(self.io, 2);
        _ = try self.release.getOne(self.io);
        timed.close(self.io);

        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var next_rb: [4096]u8 = undefined;
        var next_reader = stream.reader(self.io, &next_rb);
        var next_wb: [1024]u8 = undefined;
        var next_writer = stream.writer(self.io, &next_wb);
        var next_http = std.http.Server.init(&next_reader.interface, &next_writer.interface);
        var request = try next_http.receiveHead();
        if (!std.mem.eql(u8, request.head.target, "/curl-json")) return error.UnexpectedTarget;
        var body_buffer: [256]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(body);
        try std.testing.expectEqualStrings(curl_payload, body);
        try request.respond(curl_answer, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
    }
};

test "curl runner cancellation cleans child before subsequent exchange" {
    if (comptime @import("build_options").no_curl_dep) return error.SkipZigTest;
    try runCurlLive(curlCancellationScenario);
}

fn curlCancellationScenario(io: Io, server: *Io.net.Server) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var headers_storage: [1]u8 = undefined;
    var release_storage: [1]u8 = undefined;
    var peer: CurlCancelPeer = .{ .io = io, .server = server, .headers = .init(&headers_storage), .release = .init(&release_storage) };
    defer {
        peer.headers.close(io);
        peer.release.close(io);
    }
    var peer_task = try io.concurrent(CurlCancelPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/curl-stall", .{server.socket.address});
    defer std.testing.allocator.free(url);
    const next_url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/curl-json", .{server.socket.address});
    defer std.testing.allocator.free(next_url);
    const ctx = curlContext(arena.allocator(), &env, &out.writer, &err.writer, io);
    const CallResult = union(enum) { result: anyerror!*http_request.Result, headers: anyerror!u8 };
    var storage: [2]CallResult = undefined;
    var tasks = Io.Select(CallResult).init(io, &storage);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.result, curlCall, .{CurlCall{ .ctx = ctx, .cfg = .{ .url = url, .token = null, .timeout = 6 }, .request = .{ .expected_id = 7, .payload = curl_payload } }});
    try tasks.concurrent(.headers, Io.Queue(u8).getOne, .{ &peer.headers, io });
    switch (try tasks.await()) {
        .headers => |value| _ = try value,
        .result => |value| {
            const result = try value;
            result.deinit();
            return error.ExchangeCompletedBeforeHeaders;
        },
    }
    const completed = tasks.cancel().?;
    switch (completed) {
        .result => |value| try std.testing.expectError(error.Canceled, value),
        .headers => unreachable,
    }
    try peer.release.putOne(io, 1);
    try std.testing.expectError(error.Timeout, curl_exchange.run(ctx, std.testing.allocator, .{ .url = url, .token = null, .timeout = 1 }, .{ .expected_id = 7, .payload = curl_payload }));
    _ = try peer.headers.getOne(io);
    try peer.release.putOne(io, 1);
    var next = try curl_exchange.run(ctx, std.testing.allocator, .{ .url = next_url, .token = null, .timeout = 4 }, .{ .expected_id = 7, .payload = curl_payload });
    defer next.deinit();
    try expectReplyJson(curl_answer, next.reply.final.?);
    _ = peer_task.cancel(io) catch {};
}

const CurlStreamPeer = struct {
    io: Io,
    server: *Io.net.Server,
    arrived: Io.Queue(u8),
    release: Io.Queue(u8),

    const call = "{\"jsonrpc\":\"2.0\",\"id\":\"queued-call\",\"method\":\"ping\"}";
    const call_answer = "{\"jsonrpc\":\"2.0\",\"id\":\"queued-call\",\"result\":{}}";

    fn serve(self: *CurlStreamPeer) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var rb: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &rb);
        var wb: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &wb);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        if (request.head.method != .POST or !std.mem.eql(u8, request.head.target, "/curl-events")) return error.UnexpectedRequest;
        var body_buf: [256]u8 = undefined;
        const body = request.readerExpectNone(&body_buf);
        const payload_bytes = try body.allocRemaining(std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(payload_bytes);
        try std.testing.expectEqualStrings(curl_payload, payload_bytes);
        var stream_buf: [256]u8 = undefined;
        var response = try request.respondStreaming(&stream_buf, .{ .respond_options = .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
        } });
        try response.writer.writeAll("data: ");
        try response.writer.writeAll(call);
        try response.writer.writeAll("\n\n");
        try response.writer.flush();
        try response.flush();
        try self.arrived.putOne(self.io, 1);

        // The original SSE response remains open while a completely separate
        // curl exchange answers the server-originated request.
        const answer_stream = try self.server.accept(self.io);
        defer answer_stream.close(self.io);
        var answer_rb: [4096]u8 = undefined;
        var answer_reader = answer_stream.reader(self.io, &answer_rb);
        var answer_wb: [1024]u8 = undefined;
        var answer_writer = answer_stream.writer(self.io, &answer_wb);
        var answer_http = std.http.Server.init(&answer_reader.interface, &answer_writer.interface);
        var answer_request = try answer_http.receiveHead();
        if (answer_request.head.method != .POST or !std.mem.eql(u8, answer_request.head.target, "/curl-answer")) return error.UnexpectedAnswer;
        var answer_body_buf: [256]u8 = undefined;
        const answer_body = answer_request.readerExpectNone(&answer_body_buf);
        const answer_bytes = try answer_body.allocRemaining(std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(answer_bytes);
        try std.testing.expectEqualStrings(call_answer, answer_bytes);
        try answer_request.respond("", .{ .status = .accepted, .keep_alive = false });

        // Deliberately split the matching event and never send a terminating
        // chunk. Completion must occur on the match, before EOF.
        try response.writer.writeAll("data: {\"jsonrpc\":\"2.0\",\"id\":7,");
        try response.writer.flush();
        try response.flush();
        try response.writer.writeAll("\"result\":{}}\n\n");
        try response.writer.flush();
        try response.flush();
        _ = try self.release.getOne(self.io);
        return error.StreamMustStayOpen;
    }
};

test "curl runner answers queued server request and completes fragmented SSE before EOF" {
    if (comptime @import("build_options").no_curl_dep) return error.SkipZigTest;
    try runCurlLive(curlStreamScenario);
}

const CurlCall = struct {
    ctx: api.Ctx,
    cfg: curl_exchange.Config,
    request: http_request.Request,
};
fn curlCall(call: CurlCall) !*http_request.Result {
    return curl_exchange.run(call.ctx, std.testing.allocator, call.cfg, call.request);
}

fn curlStreamScenario(io: Io, server: *Io.net.Server) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var arrived_storage: [1]u8 = undefined;
    var release_storage: [1]u8 = undefined;
    var events_storage: [1]http_request.Message = undefined;
    var peer: CurlStreamPeer = .{ .io = io, .server = server, .arrived = .init(&arrived_storage), .release = .init(&release_storage) };
    var events: Io.Queue(http_request.Message) = .init(&events_storage);
    defer {
        peer.arrived.close(io);
        peer.release.close(io);
        events.close(io);
        while (events.getOne(io)) |message| message.deinit() else |_| {}
    }
    var peer_task = try io.concurrent(CurlStreamPeer.serve, .{&peer});
    defer _ = peer_task.cancel(io) catch {};
    const event_url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/curl-events", .{server.socket.address});
    defer std.testing.allocator.free(event_url);
    const answer_url = try std.fmt.allocPrint(std.testing.allocator, "http://{f}/curl-answer", .{server.socket.address});
    defer std.testing.allocator.free(answer_url);
    const ctx = curlContext(arena.allocator(), &env, &out.writer, &err.writer, io);
    const Completion = union(enum) { result: anyerror!*http_request.Result, event: anyerror!http_request.Message, arrived: anyerror!u8 };
    var storage: [3]Completion = undefined;
    var tasks = Io.Select(Completion).init(io, &storage);
    defer while (tasks.cancel()) |completion| switch (completion) {
        .result => |value| if (value) |result| result.deinit() else |_| {},
        .event => |value| if (value) |message| message.deinit() else |_| {},
        .arrived => {},
    };
    try tasks.concurrent(.result, curlCall, .{CurlCall{ .ctx = ctx, .cfg = .{ .url = event_url, .token = null, .timeout = 6 }, .request = .{ .expected_id = 7, .payload = curl_payload, .events = &events, .exchange_id = 29 } }});
    try tasks.concurrent(.event, Io.Queue(http_request.Message).getOne, .{ &events, io });
    try tasks.concurrent(.arrived, Io.Queue(u8).getOne, .{ &peer.arrived, io });
    var got_event = false;
    var got_arrival = false;
    while (!got_event or !got_arrival) switch (try tasks.await()) {
        .event => |message_result| {
            const message = try message_result;
            try std.testing.expectEqual(@as(u64, 29), message.exchange_id);
            try std.testing.expectEqualStrings(CurlStreamPeer.call, message.json);
            message.deinit();
            got_event = true;
        },
        .arrived => |arrived_result| {
            _ = try arrived_result;
            got_arrival = true;
        },
        .result => |result| {
            const value = try result;
            value.deinit();
            return error.CompletedBeforeQueuedRequest;
        },
    };
    var ack = try curl_exchange.run(ctx, std.testing.allocator, .{ .url = answer_url, .token = null, .timeout = 4 }, .{ .expected_id = null, .payload = CurlStreamPeer.call_answer });
    defer ack.deinit();
    try std.testing.expectEqual(@as(u16, 202), ack.reply.status);
    switch (try tasks.await()) {
        .result => |result| {
            var value = try result;
            defer value.deinit();
            try std.testing.expectEqual(@as(u16, 200), value.reply.status);
            try expectReplyJson(curl_answer, value.reply.final.?);
        },
        .event => unreachable,
        .arrived => unreachable,
    }
    try peer.release.putOne(io, 1);
    _ = peer_task.cancel(io) catch |cancel_err| {
        try std.testing.expectEqual(error.StreamMustStayOpen, cancel_err);
    };
}

fn runCurlLive(comptime scenario_fn: fn (Io, *Io.net.Server) anyerror!void) !void {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = address.listen(io, .{}) catch |err| {
        std.debug.print("\\ncurl live test requires loopback bind permission: {s}; no runtime pass claimed\\n", .{@errorName(err)});
        return err;
    };
    defer server.deinit(io);
    const Completion = union(enum) { scenario: anyerror!void, timeout: Io.Cancelable!void };
    var storage: [2]Completion = undefined;
    var tasks = Io.Select(Completion).init(io, &storage);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.scenario, scenario_fn, .{ io, &server });
    try tasks.concurrent(.timeout, timer, .{io});
    switch (try tasks.await()) {
        .scenario => |result| try result,
        .timeout => return error.TestTimedOut,
    }
}
