//! Direct, single-threaded curl exchange for the Streamable HTTP transport.
const std = @import("std");
const api = @import("../../api.zig");
const process = @import("../service/process.zig");
const response = @import("http_response.zig");

pub const Config = response.Config;
pub const Reply = response.Reply;
const header_limit = 64 * 1024;

pub const Exchange = struct {
    child: std.process.Child,
    input: []const u8,
    offset: usize = 0,
    allocator: std.mem.Allocator,
    reply: Reply,
    response: std.ArrayList(u8) = .empty,
    headers_done: bool = false,

    pub fn init(ctx: api.Ctx, allocator: std.mem.Allocator, cfg: Config, payload: []const u8, session: ?[]const u8, protocol: ?[]const u8, method: []const u8) !Exchange {
        if (cfg.timeout == 0 or (!std.mem.eql(u8, method, "POST") and !std.mem.eql(u8, method, "DELETE")) or
            (session != null and !response.validSession(session.?)) or std.mem.indexOfAny(u8, protocol orelse "", "\r\n") != null or
            std.mem.indexOfAny(u8, cfg.token orelse "", "\r\n") != null) return error.InvalidConfiguration;
        var input: std.ArrayList(u8) = .empty;
        errdefer input.deinit(allocator);
        try line(allocator, &input, "url", cfg.url);
        try line(allocator, &input, "request", method);
        if (std.mem.eql(u8, method, "POST")) {
            try line(allocator, &input, "header", "Content-Type: application/json");
            try line(allocator, &input, "header", "Accept: application/json, text/event-stream");
            try line(allocator, &input, "data-binary", payload);
        }
        if (cfg.token) |token| try line(allocator, &input, "header", try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{token}));
        if (session) |sid| try line(allocator, &input, "header", try std.fmt.allocPrint(allocator, "MCP-Session-Id: {s}", .{sid}));
        if (protocol) |version| try line(allocator, &input, "header", try std.fmt.allocPrint(allocator, "MCP-Protocol-Version: {s}", .{version}));
        if (input.items.len > response.limit) return error.FrameLimit;

        var reply = try Reply.init(allocator, payload, method, session != null);
        errdefer reply.deinit();
        const owned_input = try input.toOwnedSlice(allocator);
        errdefer allocator.free(owned_input);
        var exchange: Exchange = .{
            .child = undefined,
            .input = owned_input,
            .allocator = allocator,
            .reply = reply,
        };
        const timeout = try std.fmt.allocPrint(allocator, "{d}", .{cfg.timeout});
        const environment = try api.childEnvironment(allocator, ctx, ctx.extra_env);
        exchange.child = try std.process.spawn(ctx.io, .{
            .argv = &.{ "curl", "--disable", "--silent", "--no-buffer", "--include", "--suppress-connect-headers", "--max-time", timeout, "--config", "-" },
            .environ_map = environment,
            .pgid = 0,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        return exchange;
    }

    pub fn inputSlice(self: *const Exchange) []const u8 {
        return self.input[self.offset..][0..@min(self.input.len - self.offset, process.pipe_write_limit)];
    }
    pub fn wrote(self: *Exchange, n: usize) void {
        self.offset += @min(n, self.input.len - self.offset);
    }
    pub fn closeInput(self: *Exchange, io: std.Io) void {
        if (self.child.stdin) |pipe| pipe.close(io);
        self.child.stdin = null;
    }

    /// Feed raw curl stdout bytes; parsing and response policy live in Reply.
    pub fn feed(self: *Exchange, bytes: []const u8, eof: bool) !void {
        if (self.reply.complete) return;
        if (!self.headers_done) {
            try self.response.appendSlice(self.allocator, bytes);
            try self.parseHeaders();
            if (self.headers_done) {
                try self.reply.feed(self.response.items, eof);
                self.response.clearRetainingCapacity();
            } else if (eof) return error.InvalidHttpResponse;
        } else try self.reply.feed(bytes, eof);
    }

    fn parseHeaders(self: *Exchange) !void {
        while (true) {
            const end = std.mem.indexOf(u8, self.response.items, "\r\n\r\n") orelse std.mem.indexOf(u8, self.response.items, "\n\n") orelse {
                if (self.response.items.len > header_limit) return error.HeaderLimit;
                return;
            };
            if (end > header_limit) return error.HeaderLimit;
            const sep: usize = if (std.mem.startsWith(u8, self.response.items[end..], "\r\n\r\n")) 4 else 2;
            const block = self.response.items[0..end];
            var it = std.mem.splitScalar(u8, block, '\n');
            const status_line = std.mem.trimEnd(u8, it.next() orelse return error.InvalidHttpResponse, "\r");
            var words = std.mem.tokenizeScalar(u8, status_line, ' ');
            const version = words.next() orelse return error.InvalidHttpResponse;
            if (!std.mem.startsWith(u8, version, "HTTP/")) return error.InvalidHttpResponse;
            const status = try std.fmt.parseInt(u16, words.next() orelse return error.InvalidHttpResponse, 10);
            if (status < 200) {
                consumePrefix(&self.response, end + sep);
                continue;
            }
            var session: ?[]const u8 = null;
            var content_type: ?[]const u8 = null;
            while (it.next()) |raw| {
                const head = std.mem.trimEnd(u8, raw, "\r");
                if (head.len == 0) continue;
                const colon = std.mem.indexOfScalar(u8, head, ':') orelse return error.InvalidHttpResponse;
                const key = head[0..colon];
                const value = std.mem.trim(u8, head[colon + 1 ..], " \t");
                if (std.ascii.eqlIgnoreCase(key, "MCP-Session-Id")) session = value else if (std.ascii.eqlIgnoreCase(key, "Content-Type")) content_type = value;
            }
            try self.reply.begin(status, session, content_type);
            consumePrefix(&self.response, end + sep);
            self.headers_done = true;
            return;
        }
    }

    pub fn deinit(self: *Exchange, io: std.Io) void {
        self.child.kill(io);
        if (self.child.stdin) |pipe| pipe.close(io);
        if (self.child.stdout) |pipe| pipe.close(io);
        if (self.child.stderr) |pipe| pipe.close(io);
        self.response.deinit(self.allocator);
        self.reply.deinit();
        self.allocator.free(self.input);
    }
};

fn line(a: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    try out.appendSlice(a, key);
    try out.appendSlice(a, " = ");
    try out.appendSlice(a, try std.json.Stringify.valueAlloc(a, value, .{}));
    try out.append(a, '\n');
}
fn consumePrefix(buffer: *std.ArrayList(u8), count: usize) void {
    std.mem.copyForwards(u8, buffer.items[0 .. buffer.items.len - count], buffer.items[count..]);
    buffer.items.len -= count;
}
