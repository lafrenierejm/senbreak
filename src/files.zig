//! Reading, writing, and identifying the files `senbreak` processes: the
//! two ways of writing a fix (`writeFileAtomic` and `writeFileInPlace`),
//! telling when two paths reach the same file, and deduplicating paths
//! by it. All of the platform-specific code is here.

const std = @import("std");
const builtin = @import("builtin");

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

/// What makes a file the same file however a path reaches it: the device
/// (or volume) it's on and its inode (or file ID) there.
pub const FileId = struct {
    dev: u64,
    ino: u128,
};

/// Whether `fileId` can identify files on this platform. Elsewhere,
/// `dedupeByFile` falls back to comparing resolved paths, which misses hard
/// links and other aliases, so `main` fixes files in place one at a time.
pub const file_ids_supported = switch (builtin.os.tag) {
    .linux, .windows => true,
    else => builtin.link_libc,
};

/// Identify the file at `path`, following symlinks, or return null if it
/// can't be (e.g. it doesn't exist; its error is reported when it's
/// processed). `std.Io.File.Stat` has an inode number but drops the device
/// ID the OS reports with it, and an inode number alone is only unique
/// within one file system, so the OS is asked directly.
pub fn fileId(io: std.Io, allocator: std.mem.Allocator, cwd: std.Io.Dir, path: []const u8) !?FileId {
    comptime std.debug.assert(file_ids_supported);
    switch (builtin.os.tag) {
        .windows => {
            const windows = std.os.windows;
            const file = cwd.openFile(io, path, .{}) catch return null;
            defer file.close(io);
            // FILE_ID_INFORMATION, for `FILE.INFORMATION_CLASS.Id`.
            var info: extern struct { VolumeSerialNumber: u64, FileId: [16]u8 } = undefined;
            var io_status_block: windows.IO_STATUS_BLOCK = undefined;
            const status = windows.ntdll.NtQueryInformationFile(file.handle, &io_status_block, &info, @sizeOf(@TypeOf(info)), .Id);
            if (status != .SUCCESS) return null;
            return .{ .dev = info.VolumeSerialNumber, .ino = std.mem.readInt(u128, &info.FileId, .little) };
        },
        .linux => {
            const linux = std.os.linux;
            const path_z = try allocator.dupeSentinel(u8, path, 0);
            var stx: linux.Statx = undefined;
            const rc = linux.statx(cwd.handle, path_z, 0, .{ .INO = true }, &stx);
            if (linux.errno(rc) != .SUCCESS or !stx.mask.INO) return null;
            return .{ .dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor, .ino = stx.ino };
        },
        else => {
            const path_z = try allocator.dupeSentinel(u8, path, 0);
            var st: std.c.Stat = undefined;
            if (std.c.fstatat(cwd.handle, path_z, &st, 0) != 0) return null;
            return .{ .dev = asUnsigned(st.dev), .ino = asUnsigned(st.ino) };
        },
    }
}

/// `x`, an integer of any signedness, reinterpreted as unsigned and widened.
fn asUnsigned(x: anytype) u64 {
    const bits = @typeInfo(@TypeOf(x)).int.bits;
    return @as(@Int(.unsigned, bits), @bitCast(x));
}

/// What makes a later path redundant with an earlier one in `dedupeByFile`.
pub const Sameness = enum {
    /// The paths resolve to the same location (`./a.md` and `a.md`, or a
    /// symlink and its target). Replacing the file at one location doesn't
    /// change a hard link to it elsewhere, so that link still needs its own
    /// fix, and checking reports it as `--fix` would treat it.
    location,
    /// The paths reach the same file by any means (see `fileId`), including
    /// hard links, bind mounts, and case variants on a case-insensitive file
    /// system. Fixing one in place fixes them all.
    file,
};

/// Drop every path that is the same as an earlier one by `sameness` (first
/// occurrence wins, order preserved). Files are processed concurrently, so
/// processing one twice could race a read against a write to it; with
/// `--in-place`, one task could fix the text another is halfway through
/// rewriting.
///
/// A path that can't be resolved or identified is kept, so its error is
/// still reported when it's processed. `not_a_file`, if given, is a path
/// that names no file (e.g. `-` for standard input): it's kept once, as
/// given, and never matched against a file of that name. Where
/// `file_ids_supported` is false, `.file` falls back to `.location`.
pub fn dedupeByFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    cwd: std.Io.Dir,
    paths: []const []const u8,
    sameness: Sameness,
    not_a_file: ?[]const u8,
) ![]const []const u8 {
    var seen_ids: std.AutoHashMapUnmanaged(FileId, void) = .empty;
    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;
    var unique: std.ArrayListUnmanaged([]const u8) = .empty;
    for (paths) |path| {
        const found_existing = if (not_a_file != null and std.mem.eql(u8, path, not_a_file.?))
            (try seen_paths.getOrPut(allocator, path)).found_existing
        else if (sameness == .location or !file_ids_supported)
            (try seen_paths.getOrPut(allocator, resolvePath(io, allocator, cwd, path) catch path)).found_existing
        else if (try fileId(io, allocator, cwd, path)) |id|
            (try seen_ids.getOrPut(allocator, id)).found_existing
        else
            false;
        if (found_existing) continue;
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
    if (builtin.os.tag == .windows) return error.SkipZigTest;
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
    if (builtin.os.tag == .windows) return error.SkipZigTest;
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

/// Check that the file at `path` in `dir` holds `expected`.
pub fn expectContents(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try dir.readFile(std.testing.io, path, &buf));
}

test "fileId: the same for one file's paths, different for other files" {
    if (!file_ids_supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "x" });

    const a = (try fileId(io, allocator, tmp.dir, "a.md")).?;
    try std.testing.expectEqual(a, (try fileId(io, allocator, tmp.dir, "./a.md")).?);
    try std.testing.expect(!std.meta.eql(a, (try fileId(io, allocator, tmp.dir, "b.md")).?));
    try std.testing.expectEqual(@as(?FileId, null), try fileId(io, allocator, tmp.dir, "missing.md"));
}

/// Checks that a link to a file, made by `makeLink`, has the file's ID.
/// Skipped where the link can't be made, e.g. hard links on Windows, which
/// std doesn't implement there.
fn expectLinkSameFileId(comptime makeLink: fn (std.Io, std.Io.Dir) anyerror!void) !void {
    if (!file_ids_supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "x" });
    makeLink(io, tmp.dir) catch |err| switch (err) {
        error.OperationUnsupported => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectEqual(
        (try fileId(io, allocator, tmp.dir, "a.md")).?,
        (try fileId(io, allocator, tmp.dir, "link.md")).?,
    );
}

test "fileId: the same for a hard link" {
    try expectLinkSameFileId(struct {
        fn f(io: std.Io, dir: std.Io.Dir) anyerror!void {
            try dir.hardLink("a.md", dir, "link.md", io, .{});
        }
    }.f);
}

test "fileId: the same for a symlink" {
    try expectLinkSameFileId(struct {
        fn f(io: std.Io, dir: std.Io.Dir) anyerror!void {
            try dir.symLink(io, "a.md", "link.md", .{});
        }
    }.f);
}

test "resolvePath: a symlink resolves to its target" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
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

fn expectDeduped(sameness: Sameness, paths: []const []const u8, expected: []const []const u8) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "x" });
    try tmp.dir.symLink(io, "a.md", "sym.md", .{});
    try tmp.dir.hardLink("a.md", tmp.dir, "hard.md", io, .{});
    const unique = try dedupeByFile(io, arena.allocator(), tmp.dir, paths, sameness, null);
    try std.testing.expectEqual(expected.len, unique.len);
    for (expected, unique) |e, u| try std.testing.expectEqualStrings(e, u);
}

test "dedupeByFile: by location, merges spellings and symlinks but keeps hard links" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try expectDeduped(
        .location,
        &.{ "a.md", "./a.md", "b.md", "sym.md", "hard.md", "missing.md" },
        &.{ "a.md", "b.md", "hard.md", "missing.md" },
    );
}

test "dedupeByFile: by file, merges hard links too" {
    if (builtin.os.tag == .windows or !file_ids_supported) return error.SkipZigTest;
    try expectDeduped(
        .file,
        &.{ "hard.md", "a.md", "./a.md", "b.md", "sym.md", "missing.md" },
        &.{ "hard.md", "b.md", "missing.md" },
    );
}

test "dedupeByFile: not_a_file is kept once, not matched to a file of that name" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "-", .data = "x" });
    for ([_]Sameness{ .location, .file }) |sameness| {
        const unique = try dedupeByFile(io, arena.allocator(), tmp.dir, &.{ "-", "./-", "-" }, sameness, "-");
        try std.testing.expectEqual(@as(usize, 2), unique.len);
        try std.testing.expectEqualStrings("-", unique[0]);
        try std.testing.expectEqualStrings("./-", unique[1]);
        // Without it, `-` is just another spelling of `./-`.
        const merged = try dedupeByFile(io, arena.allocator(), tmp.dir, &.{ "-", "./-" }, sameness, null);
        try std.testing.expectEqual(@as(usize, 1), merged.len);
    }
}
