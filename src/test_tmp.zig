//! Temporary directories shared by tests.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Make a uniquely named test directory beneath TMPDIR, or /tmp when unset,
/// and return its resolved path. Resolving matters on macOS, where /tmp is a
/// symlink and sandbox profiles match the path after resolution.
pub fn make(gpa: Allocator, io: std.Io, name: []const u8) ![]const u8 {
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    const base = env.get("TMPDIR") orelse "/tmp";
    const path = try randomPath(gpa, io, base, name);
    defer gpa.free(path);
    try std.Io.Dir.cwd().createDirPath(io, path);
    return resolve(gpa, io, path);
}

/// Use a short base for Unix sockets: macOS's default TMPDIR can leave too
/// little room in sockaddr_un.sun_path for a fixture directory and socket.
pub fn makeSocketDir(gpa: Allocator, io: std.Io, name: []const u8) ![]const u8 {
    const path = try randomPath(gpa, io, "/tmp", name);
    defer gpa.free(path);
    try std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700));
    return resolve(gpa, io, path);
}

fn randomPath(gpa: Allocator, io: std.Io, base: []const u8, name: []const u8) ![]u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    const leaf = try std.fmt.allocPrint(gpa, "{s}-{x}", .{ name, &random });
    defer gpa.free(leaf);
    return std.fs.path.join(gpa, &.{ base, leaf });
}

fn resolve(gpa: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    errdefer std.Io.Dir.cwd().deleteTree(io, path) catch {};
    var resolved: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.cwd().realPathFile(io, path, &resolved);
    return gpa.dupe(u8, resolved[0..len]);
}
