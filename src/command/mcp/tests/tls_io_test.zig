//! Ordinary HTTP adapter TLS proofs. OpenSSL supplies only the TLS peer;
//! Zig owns requests, assertions and joined cleanup under the live process limit.
const std = @import("std");
const Io = std.Io;
const http = @import("../http_request.zig");
const assets = @import("tls_assets");
const allocator = std.testing.allocator;
const payload = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}";
const answer = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}";
const clock: Io.Timestamp = .fromNanoseconds(1_800_000_000 * std.time.ns_per_s);

fn readUntil(io: Io, file: Io.File, marker: []const u8) !void {
    var buffer: [32 * 1024]u8 = undefined;
    var used: usize = 0;
    while (used < buffer.len) {
        const n = file.readStreaming(io, &.{buffer[used..]}) catch |err| switch (err) {
            error.EndOfStream => return error.TlsPeerExited,
            else => return err,
        };
        if (n == 0) return error.TlsPeerExited;
        used += n;
        if (std.mem.indexOf(u8, buffer[0..used], marker) != null) return;
    }
    return error.TlsPeerOutputLimit;
}

fn respond(io: Io, output: Io.File, input: Io.File) !void {
    // A decrypted request is the handshake: never guess when TLS is ready.
    try readUntil(io, output, payload);
    const response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " ++
        std.fmt.comptimePrint("{d}", .{answer.len}) ++ "\r\nConnection: close\r\n\r\n" ++ answer;
    try input.writeStreamingAll(io, response);
}

const Case = enum { trusted, wrong_host, untrusted, system_trust };

fn openssl(io: Io) []const u8 {
    if (@import("test_options").openssl) |path| return path;
    if (@import("builtin").os.tag == .macos) {
        // Apple's LibreSSL cannot bind s_server to HOST:PORT.
        for ([_][]const u8{ "/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl" }) |path| {
            Io.Dir.accessAbsolute(io, path, .{ .execute = true }) catch continue;
            return path;
        }
    }
    return "openssl";
}

fn scenario(io: Io, case: Case) !void {
    const dir = try @import("../../../testing/test_tmp.zig").make(allocator, io, "mcp-tls");
    defer {
        Io.Dir.cwd().deleteTree(io, dir) catch {};
        allocator.free(dir);
    }
    var directory = try Io.Dir.openDirAbsolute(io, dir, .{});
    defer directory.close(io);
    try directory.writeFile(io, .{ .sub_path = "server.pem", .data = assets.certificate });
    try directory.writeFile(io, .{ .sub_path = "server.key", .data = assets.key });
    const certificate = try std.fs.path.join(allocator, &.{ dir, "server.pem" });
    defer allocator.free(certificate);
    const key = try std.fs.path.join(allocator, &.{ dir, "server.key" });
    defer allocator.free(key);

    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var reservation = try address.listen(io, .{});
    const port = reservation.socket.address.getPort();
    reservation.deinit(io);
    const endpoint = try std.fmt.allocPrint(allocator, "127.0.0.1:{d}", .{port});
    defer allocator.free(endpoint);
    const executable = openssl(io);
    const diagnostics = try directory.createFile(io, "openssl.stderr", .{});
    defer diagnostics.close(io);
    errdefer {
        std.debug.print("TLS test peer: {s}\n", .{executable});
        if (directory.readFileAlloc(io, "openssl.stderr", allocator, .limited(8192))) |text| {
            defer allocator.free(text);
            std.debug.print("{s}", .{text});
        } else |_| {}
    }
    var child = try std.process.spawn(io, .{
        .argv = &.{ executable, "s_server", "-accept", endpoint, "-cert", certificate, "-key", key, "-tls1_2" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .{ .file = diagnostics },
    });
    defer child.kill(io);
    // A port replacement race fails visibly at readiness, never passes or skips.
    try readUntil(io, child.stdout.?, "ACCEPT\n");
    const host = if (case == .wrong_host) "127.0.0.1" else "localhost";
    const url = try std.fmt.allocPrint(allocator, "https://{s}:{d}/", .{ host, port });
    defer allocator.free(url);
    const cfg: http.Config = .{ .url = url, .token = null, .timeout = 3 };
    const request: http.Request = .{ .payload = payload, .expected_id = 7 };
    if (case == .trusted) {
        var responder = try io.concurrent(respond, .{ io, child.stdout.?, child.stdin.? });
        defer _ = responder.cancel(io) catch {};
        const result = try http.testing.runWithTrust(allocator, io, cfg, request, .{ .der = assets.ca_der, .now = clock });
        defer result.deinit();
        const encoded = try std.json.Stringify.valueAlloc(allocator, result.reply.final.?, .{});
        defer allocator.free(encoded);
        try std.testing.expectEqualStrings(answer, encoded);
        try responder.await(io);
    } else if (case == .system_trust) {
        try std.testing.expectError(error.TlsInitializationFailed, http.run(allocator, io, cfg, request));
    } else {
        try std.testing.expectError(error.TlsInitializationFailed, http.testing.runWithTrust(allocator, io, cfg, request, .{
            .der = if (case == .untrusted) "" else assets.ca_der,
            .now = clock,
        }));
    }
}

fn run(case: Case) !void {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const Event = union(enum) { result: anyerror!void, deadline: Io.Cancelable!void };
    var storage: [2]Event = undefined;
    var tasks = Io.Select(Event).init(io, &storage);
    defer tasks.cancelDiscard();
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    try tasks.concurrent(.result, scenario, .{ io, case });
    try tasks.concurrent(.deadline, Io.Clock.Timestamp.wait, .{ deadline, io });
    switch (try tasks.await()) {
        .result => |result| try result,
        .deadline => return error.TestTimedOut,
    }
}

test "ordinary HTTPS accepts the trusted fixture and returns the exact RPC response" {
    try run(.trusted);
}

test "ordinary HTTPS rejects a trusted certificate for the wrong hostname" {
    try run(.wrong_host);
}

test "ordinary HTTPS rejects the fixture without its issuer in the private trust bundle" {
    try run(.untrusted);
}

test "ordinary HTTPS default system trust rejects the private fixture CA" {
    try run(.system_trust);
}
