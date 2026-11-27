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
///
/// The result is a new inode, so two things are knowingly not preserved:
/// - Ownership: the file belongs to the current user (and the group new
///   files in that directory get). `std.Io.File.Stat` doesn't report the
///   original owner, and only root could restore another user's anyway.
/// - Hard links: only `path` gets the new contents; any other link to the
///   original inode keeps the old ones.
/// Both are documented in the README. `--in-place` (`writeFileInPlace`)
/// keeps them instead, at the cost of the atomic replacement.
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

/// Overwrite the file at `path` with `data` in place, instead of replacing
/// it the way `writeFileAtomic` does. The file keeps its inode, so its
/// owner, hard links, extended attributes, and ACLs are all kept, and a
/// symlink is followed by opening it.
///
/// This isn't atomic. The new contents are written over the old ones before
/// the file is cut to their length (the fixed text can be shorter, when a
/// run of spaces becomes a single newline), so the file is never empty or
/// truncated, but an interruption can leave new text followed by the tail
/// of the old.
pub fn writeFileInPlace(io: std.Io, cwd: std.Io.Dir, path: []const u8, data: []const u8) !void {
    const file = try cwd.openFile(io, path, .{ .mode = .write_only, .allow_directory = false });
    defer file.close(io);
    try file.writePositionalAll(io, data, 0);
    try file.setLength(io, data.len);
}

/// Drop every path that names the same file as an earlier one, e.g.
/// `./a.md` after `a.md`, or a symlink after its target (first occurrence
/// wins, order preserved). `--fix` reads and rewrites each path from its own
/// concurrently running task, so processing one file twice would race a
/// read against a write to it. A path that can't be resolved is kept as is,
/// so its error is still reported when it's processed. `not_a_file`, if
/// given, is a path that names no file (e.g. `-` for standard input): it's
/// kept once, as given, and never matched against a file of that name.
pub fn dedupeByFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    cwd: std.Io.Dir,
    paths: []const []const u8,
    not_a_file: ?[]const u8,
) ![]const []const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var unique: std.ArrayListUnmanaged([]const u8) = .empty;
    for (paths) |path| {
        // `not_a_file` is kept as given, even if a file of that name exists.
        const key = if (not_a_file != null and std.mem.eql(u8, path, not_a_file.?)) path else resolvePath(io, allocator, cwd, path) catch path;
        const entry = try seen.getOrPut(allocator, key);
        if (entry.found_existing) continue;
        try unique.append(allocator, path);
    }
    return unique.toOwnedSlice(allocator);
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

test "writeFileInPlace: keeps hard links and truncates shorter contents" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A.   B.\n" });
    try tmp.dir.hardLink("a.md", tmp.dir, "b.md", io, .{});
    try writeFileInPlace(io, tmp.dir, "a.md", "A.\nB.\n");

    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("A.\nB.\n", try tmp.dir.readFile(io, "a.md", &buf));
    try std.testing.expectEqualStrings("A.\nB.\n", try tmp.dir.readFile(io, "b.md", &buf));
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

test "dedupeByFile: different spellings of one file are processed once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "x" });
    try tmp.dir.symLink(io, "a.md", "link.md", .{});
    const unique = try dedupeByFile(io, arena.allocator(), tmp.dir, &.{ "a.md", "./a.md", "b.md", "link.md", "missing.md" }, null);
    try std.testing.expectEqual(@as(usize, 3), unique.len);
    try std.testing.expectEqualStrings("a.md", unique[0]);
    try std.testing.expectEqualStrings("b.md", unique[1]);
    try std.testing.expectEqualStrings("missing.md", unique[2]);
}

test "dedupeByFile: not_a_file is kept once, not matched to a file of that name" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "-", .data = "x" });
    const unique = try dedupeByFile(io, arena.allocator(), tmp.dir, &.{ "-", "./-", "-" }, "-");
    try std.testing.expectEqual(@as(usize, 2), unique.len);
    try std.testing.expectEqualStrings("-", unique[0]);
    try std.testing.expectEqualStrings("./-", unique[1]);
    // Without it, `-` is just another spelling of `./-`.
    const merged = try dedupeByFile(io, arena.allocator(), tmp.dir, &.{ "-", "./-" }, null);
    try std.testing.expectEqual(@as(usize, 1), merged.len);
}
