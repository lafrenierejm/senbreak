//! Reading, writing, and identifying the files `senbreak` processes: the
//! two ways of writing a fix (`writeFileAtomic` and `writeFileInPlace`),
//! telling when two paths reach the same file, and deduplicating paths
//! by it. All of the platform-specific code is here.

const std = @import("std");

const max_tmp_name_attempts = 8;

/// Replace `path`'s contents with `data` by writing a sibling temp file and
/// renaming it over `path`, instead of truncating `path` in place. The
/// rename is atomic, so a write error or crash partway through leaves the
/// original file intact instead of truncated or corrupt; the errdefer
/// cleans up the orphaned temp file on any failure.
///
/// The temp file is created with a random name and `exclusive = true`, so
/// an unrelated file that happens to already sit at that name (e.g. a
/// leftover `foo.md.tmp` of the user's own) is never overwritten; a name
/// collision is retried with a fresh random suffix, up to
/// `max_tmp_name_attempts` times.
///
/// The temp file is given `permissions` (normally the original file's)
/// before the rename. Otherwise it would get the default mode, so e.g. a
/// private `0600` file would become world-readable.
///
/// `path` must not be a symlink, or the rename would replace the link
/// itself with a regular file; pass the resolved path (see `resolvePath`).
pub fn writeFileAtomic(
    io: std.Io,
    allocator: std.mem.Allocator,
    cwd: std.Io.Dir,
    path: []const u8,
    data: []const u8,
    permissions: std.Io.File.Permissions,
) !void {
    var attempt: usize = 0;
    const tmp_path = while (attempt < max_tmp_name_attempts) : (attempt += 1) {
        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const suffix = std.fmt.bytesToHex(random_bytes, .lower);
        const candidate = try std.fmt.allocPrint(allocator, "{s}.{s}.tmp", .{ path, suffix });
        cwd.writeFile(io, .{
            .sub_path = candidate,
            .data = data,
            .flags = .{ .exclusive = true },
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        break candidate;
    } else return error.PathAlreadyExists;

    errdefer cwd.deleteFile(io, tmp_path) catch {};
    try cwd.setFilePermissions(io, tmp_path, permissions, .{});
    try cwd.rename(tmp_path, cwd, path, io);
}

/// Resolve symlinks in `path`, so a fix is written to the file a link
/// points to instead of replacing the link. Falls back to `path` itself
/// where the platform can't resolve paths.
pub fn resolvePath(io: std.Io, allocator: std.mem.Allocator, cwd: std.Io.Dir, path: []const u8) ![]const u8 {
    return cwd.realPathFileAlloc(io, path, allocator) catch |err| switch (err) {
        error.OperationUnsupported => path,
        else => err,
    };
}

test "writeFileAtomic: keeps the given permissions instead of the default mode" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "old" });
    const private: std.Io.File.Permissions = .fromMode(0o600);
    try writeFileAtomic(io, arena.allocator(), tmp.dir, "a.md", "new", private);

    const stat = try tmp.dir.statFile(io, "a.md", .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
}

test "resolvePath: a symlink resolves to its target" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "target.md", .data = "x" });
    try tmp.dir.symLink(io, "target.md", "link.md", .{});
    const resolved = try resolvePath(io, arena.allocator(), tmp.dir, "link.md");
    try std.testing.expectEqualStrings("target.md", std.fs.path.basename(resolved));
}
