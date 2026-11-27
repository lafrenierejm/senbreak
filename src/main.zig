const std = @import("std");
const markz = @import("markz");
const clauses = @import("clauses.zig");
const reflow = @import("reflow.zig");
const args = @import("args.zig");
const files = @import("files.zig");

test {
    _ = clauses;
    _ = reflow;
    _ = args;
    _ = files;
}

const FileOutcome = union(enum) {
    err: anyerror,
    checked: usize,
    fixed: bool,
};

/// Group the indices of `paths` (in order, within and across groups) so
/// that paths sharing an inode number, e.g. hard links, a bind mount, or
/// names differing only in case on a case-insensitive file system, are in
/// the same group. Symlinks are followed. Standard input and paths that
/// can't be stat'd are each a group of their own; the latter's error is
/// reported when it's processed.
///
/// `std.Io.File.Stat` has no device ID, so two unrelated files on different
/// file systems can share a group. That's harmless: grouping only decides
/// what runs one after another, so they're just processed in turn.
fn groupBySameFile(io: std.Io, allocator: std.mem.Allocator, cwd: std.Io.Dir, paths: []const []const u8) ![]const []const usize {
    var by_inode: std.AutoHashMapUnmanaged(std.Io.File.INode, usize) = .empty;
    var groups: std.ArrayListUnmanaged(std.ArrayListUnmanaged(usize)) = .empty;
    for (paths, 0..) |path, i| {
        const stat: ?std.Io.File.Stat = if (std.mem.eql(u8, path, args.stdin_path)) null else cwd.statFile(io, path, .{}) catch null;
        if (stat) |st| {
            const entry = try by_inode.getOrPut(allocator, st.inode);
            if (entry.found_existing) {
                try groups.items[entry.value_ptr.*].append(allocator, i);
                continue;
            }
            entry.value_ptr.* = groups.items.len;
        }
        var group: std.ArrayListUnmanaged(usize) = .empty;
        try group.append(allocator, i);
        try groups.append(allocator, group);
    }
    const result = try allocator.alloc([]const usize, groups.items.len);
    for (groups.items, result) |group, *slot| slot.* = group.items;
    return result;
}

/// One group per index of a `len`-long list of paths.
fn singletonGroups(allocator: std.mem.Allocator, len: usize) ![]const []const usize {
    const indices = try allocator.alloc(usize, len);
    const groups = try allocator.alloc([]const usize, len);
    for (indices, groups, 0..) |*index, *group, i| {
        index.* = i;
        group.* = indices[i..][0..1];
    }
    return groups;
}

/// Process `paths[i]` for each index `i` in `group`, in order, storing its
/// outcome in `outcomes[i]`. Each index is in exactly one group, so
/// concurrent groups never write the same slot.
fn processGroup(
    io: std.Io,
    gpa: std.mem.Allocator,
    cwd: std.Io.Dir,
    paths: []const []const u8,
    group: []const usize,
    outcomes: []FileOutcome,
    fix: bool,
    in_place: bool,
    escape: bool,
    max_file_size: std.Io.Limit,
) void {
    for (group) |i| {
        outcomes[i] = processFile(io, gpa, cwd, paths[i], fix, in_place, escape, max_file_size);
    }
}

/// Read all of standard input, failing with `error.StreamTooLong` past
/// `limit` as `readFileAlloc` does for a file.
fn readStdin(io: std.Io, allocator: std.mem.Allocator, limit: std.Io.Limit) ![]u8 {
    var reader = std.Io.File.stdin().readerStreaming(io, &.{});
    return reader.interface.allocRemaining(allocator, limit) catch |err| switch (err) {
        error.ReadFailed => reader.err.?,
        else => |e| e,
    };
}

/// Check or fix the file at `path`, or standard input if it's `args.stdin_path`.
/// Standard input can't be rewritten, so with `fix` its fixed text, or the
/// unchanged text if nothing needed fixing, is written to standard output.
/// With `in_place`, a file is fixed by `writeFileInPlace` instead of
/// `writeFileAtomic`.
fn processFile(
    io: std.Io,
    gpa: std.mem.Allocator,
    cwd: std.Io.Dir,
    path: []const u8,
    fix: bool,
    in_place: bool,
    escape: bool,
    max_file_size: std.Io.Limit,
) FileOutcome {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const from_stdin = std.mem.eql(u8, path, args.stdin_path);
    const read = if (from_stdin) readStdin(io, arena, max_file_size) else cwd.readFileAlloc(io, path, arena, max_file_size);
    const source = read catch |err| return .{ .err = err };
    var doc = markz.parseWith(arena, source, .{ .gfm = true }) catch |err| return .{ .err = err };
    const result = reflow.analyze(arena, &doc, .{ .escape = escape }) catch |err| return .{ .err = err };

    if (fix and from_stdin) {
        const changed = result.insertions.len > 0;
        const output = if (changed) reflow.applyInsertions(arena, source, result.insertions) catch |err| return .{ .err = err } else source;
        std.Io.File.stdout().writeStreamingAll(io, output) catch |err| return .{ .err = err };
        return .{ .fixed = changed };
    }

    if (fix) {
        if (result.insertions.len == 0) return .{ .fixed = false };
        const fixed = reflow.applyInsertions(arena, source, result.insertions) catch |err| return .{ .err = err };
        if (in_place) {
            files.writeFileInPlace(io, cwd, path, fixed) catch |err| return .{ .err = err };
            return .{ .fixed = true };
        }
        const real_path = files.resolvePath(io, arena, cwd, path) catch |err| return .{ .err = err };
        const stat = cwd.statFile(io, real_path, .{}) catch |err| return .{ .err = err };
        files.writeFileAtomic(io, arena, cwd, real_path, fixed, stat.permissions) catch |err| return .{ .err = err };
        return .{ .fixed = true };
    }

    return .{ .checked = result.insertions.len };
}

/// Combine the per-file outcomes into a process exit code.
/// `any_failed` means a file couldn't be read, parsed, or written;
/// `any_found` means a file had errors (check) or was changed (`--fix`).
fn exitCode(exit_zero: bool, any_failed: bool, any_found: bool) u8 {
    if (any_failed) return 1;
    if (exit_zero) return 0;
    return if (any_found) 1 else 0;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var arg_iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer arg_iter.deinit();
    _ = arg_iter.next(); // skip argv[0]

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var raw_args: std.ArrayListUnmanaged([]const u8) = .empty;
    while (arg_iter.next()) |arg| try raw_args.append(arena, arg);

    const opts = switch (try args.parseArgs(arena, raw_args.items)) {
        .help => {
            args.printUsage();
            return 0;
        },
        .missing_paths => {
            args.printUsage();
            return 2;
        },
        .invalid => |msg| {
            std.debug.print("{s}\n", .{msg});
            return 2;
        },
        .ok => |o| o,
    };

    const max_file_size = std.math.mul(usize, opts.max_size_mib, 1024 * 1024) catch {
        std.debug.print("--max-size-mib: value too large: {d}\n", .{opts.max_size_mib});
        return 2;
    };

    const cwd = std.Io.Dir.cwd();
    const file_size_limit = std.Io.Limit.limited(max_file_size);

    const paths = try files.dedupeByFile(io, arena, cwd, opts.paths, args.stdin_path);
    const outcomes = try arena.alloc(FileOutcome, paths.len);

    // Fixed concurrently in place, two paths to one file could race: one
    // task could read the file while the other is rewriting it, and write
    // back a fix of the half-written text. Such paths are grouped and each
    // group's paths are processed in order, so the second just finds nothing
    // left to fix. Replacing files is safe concurrently, since each task
    // reads the original until its own rename, so then every path is its own
    // group.
    const groups = if (opts.fix and opts.in_place)
        try groupBySameFile(io, arena, cwd, paths)
    else
        try singletonGroups(arena, paths.len);

    // Each group is independent, so let the Io implementation overlap their
    // I/O instead of processing sequentially.
    const futures = try gpa.alloc(std.Io.Future(void), groups.len);
    defer gpa.free(futures);
    for (groups, futures) |group, *future| {
        future.* = std.Io.async(io, processGroup, .{ io, gpa, cwd, paths, group, outcomes, opts.fix, opts.in_place, opts.escape, file_size_limit });
    }
    for (futures) |*future| future.await(io);

    var any_failed = false;
    var any_found = false;
    for (paths, outcomes) |path, outcome| {
        switch (outcome) {
            .err => |err| {
                std.debug.print("{s}: {t}\n", .{ path, err });
                any_failed = true;
            },
            .checked => |error_count| {
                std.debug.print("{s}: {d} error(s)\n", .{ path, error_count });
                if (error_count > 0) any_found = true;
            },
            .fixed => |changed| {
                if (changed) any_found = true;
            },
        }
    }

    return exitCode(opts.exit_zero, any_failed, any_found);
}

test "exitCode: fails when a file has findings or changed" {
    try std.testing.expectEqual(@as(u8, 0), exitCode(false, false, false));
    try std.testing.expectEqual(@as(u8, 1), exitCode(false, false, true));
}

test "exitCode: a failed file always fails" {
    try std.testing.expectEqual(@as(u8, 1), exitCode(false, true, false));
    try std.testing.expectEqual(@as(u8, 1), exitCode(true, true, true));
}

test "exitCode: --exit-zero ignores findings and changes" {
    try std.testing.expectEqual(@as(u8, 0), exitCode(true, false, true));
}

test "groupBySameFile: hard links share a group; other paths get their own" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "x" });
    try tmp.dir.hardLink("a.md", tmp.dir, "b.md", io, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "c.md", .data = "x" });
    const groups = try groupBySameFile(io, arena.allocator(), tmp.dir, &.{ "a.md", "c.md", "b.md", "missing.md", "-" });
    try std.testing.expectEqual(@as(usize, 4), groups.len);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, groups[0]);
    try std.testing.expectEqualSlices(usize, &.{1}, groups[1]);
    try std.testing.expectEqualSlices(usize, &.{3}, groups[2]);
    try std.testing.expectEqualSlices(usize, &.{4}, groups[3]);
}

test "singletonGroups: one group per path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const groups = try singletonGroups(arena.allocator(), 3);
    try std.testing.expectEqual(@as(usize, 3), groups.len);
    for (groups, 0..) |group, i| try std.testing.expectEqualSlices(usize, &.{i}, group);
}
