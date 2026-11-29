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
    const read = if (from_stdin)
        readStdin(io, arena, max_file_size)
    else
        cwd.readFileAlloc(io, path, arena, max_file_size);
    const source = read catch |err| return .{ .err = err };
    var doc = markz.parseWith(arena, source, .{ .gfm = true }) catch |err|
        return .{ .err = err };
    const result = reflow.analyze(arena, &doc, .{ .escape = escape }) catch |err|
        return .{ .err = err };

    if (fix and from_stdin) {
        const changed = result.insertions.len > 0;
        const output = if (changed)
            reflow.applyInsertions(arena, source, result.insertions) catch |err|
                return .{ .err = err }
        else
            source;
        std.Io.File.stdout().writeStreamingAll(io, output) catch |err|
            return .{ .err = err };
        return .{ .fixed = changed };
    }

    if (fix) {
        if (result.insertions.len == 0) return .{ .fixed = false };
        const fixed =
            reflow.applyInsertions(arena, source, result.insertions) catch |err|
                return .{ .err = err };
        if (in_place) {
            files.writeFileInPlace(io, cwd, path, fixed) catch |err|
                return .{ .err = err };
            return .{ .fixed = true };
        }
        const real_path = files.resolvePath(io, arena, cwd, path) catch |err|
            return .{ .err = err };
        const stat = cwd.statFile(io, real_path, .{}) catch |err|
            return .{ .err = err };
        files.writeFileAtomic(
            io,
            arena,
            cwd,
            real_path,
            fixed,
            stat.permissions,
        ) catch |err|
            return .{ .err = err };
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

    const in_place = opts.fix and opts.in_place;
    const paths = try files.dedupeByFile(
        io,
        arena,
        cwd,
        opts.paths,
        if (in_place) .file else .location,
        args.stdin_path,
    );
    const outcomes = try arena.alloc(FileOutcome, paths.len);

    if (in_place and !files.file_ids_supported) {
        // Without file IDs, `dedupeByFile` can't merge hard links, so two
        // paths to one file could be fixed in place at once. One at a time,
        // the second just finds nothing left to fix.
        for (paths, outcomes) |path, *outcome| {
            outcome.* = processFile(
                io,
                gpa,
                cwd,
                path,
                opts.fix,
                opts.in_place,
                opts.escape,
                file_size_limit,
            );
        }
    } else {
        const futures = try gpa.alloc(std.Io.Future(FileOutcome), paths.len);
        defer gpa.free(futures);

        // No two paths are written through to the same file (see
        // `dedupeByFile`); each is read, parsed, and analyzed independently,
        // so let the Io implementation overlap their I/O instead of
        // processing sequentially.
        for (paths, futures) |path, *future| {
            future.* = std.Io.async(
                io,
                processFile,
                .{
                    io,
                    gpa,
                    cwd,
                    path,
                    opts.fix,
                    opts.in_place,
                    opts.escape,
                    file_size_limit,
                },
            );
        }
        for (futures, outcomes) |*future, *outcome| outcome.* = future.await(io);
    }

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

/// Run `processFile` on `path` in `dir` with escaping on.
fn processTmp(
    dir: std.Io.Dir,
    path: []const u8,
    fix: bool,
    in_place: bool,
    limit: std.Io.Limit,
) FileOutcome {
    return processFile(
        std.testing.io,
        std.testing.allocator,
        dir,
        path,
        fix,
        in_place,
        true,
        limit,
    );
}

test "processFile: checking counts each missing line break and changes nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "a.md", .data = "A. B. C.\n" },
    );

    try std.testing.expectEqual(
        FileOutcome{ .checked = 2 },
        processTmp(tmp.dir, "a.md", false, false, .unlimited),
    );
    try files.expectContents(tmp.dir, "a.md", "A. B. C.\n");
}

test "processFile: --fix replaces the file and leaves no temp file behind" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A. B.\n" });

    try std.testing.expectEqual(
        FileOutcome{ .fixed = true },
        processTmp(tmp.dir, "a.md", true, false, .unlimited),
    );
    try files.expectContents(tmp.dir, "a.md", "A.\nB.\n");

    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| try std.testing.expectEqualStrings(
        "a.md",
        entry.name,
    );
}

test "processFile: --fix with nothing to fix leaves the file alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A.\nB.\n" });
    const before = if (files.file_ids_supported)
        try files.fileId(io, arena.allocator(), tmp.dir, "a.md")
    else
        null;

    for ([_]bool{ false, true }) |in_place| {
        try std.testing.expectEqual(
            FileOutcome{ .fixed = false },
            processTmp(tmp.dir, "a.md", true, in_place, .unlimited),
        );
    }
    try files.expectContents(tmp.dir, "a.md", "A.\nB.\n");
    // Not replaced by an identical copy either.
    if (files.file_ids_supported) try std.testing.expectEqual(
        before,
        try files.fileId(io, arena.allocator(), tmp.dir, "a.md"),
    );
}

test "processFile: --fix --in-place rewrites the same file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A.   B.\n" });
    const before = if (files.file_ids_supported)
        try files.fileId(io, arena.allocator(), tmp.dir, "a.md")
    else
        null;

    try std.testing.expectEqual(
        FileOutcome{ .fixed = true },
        processTmp(tmp.dir, "a.md", true, true, .unlimited),
    );
    try files.expectContents(tmp.dir, "a.md", "A.\nB.\n");
    if (files.file_ids_supported) try std.testing.expectEqual(
        before,
        try files.fileId(io, arena.allocator(), tmp.dir, "a.md"),
    );
}

test "processFile: --fix through a symlink fixes its target and keeps the link" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A. B.\n" });
    try files.symLinkOrSkip(tmp.dir, "a.md", "link.md");

    try std.testing.expectEqual(
        FileOutcome{ .fixed = true },
        processTmp(tmp.dir, "link.md", true, false, .unlimited),
    );
    try files.expectContents(tmp.dir, "a.md", "A.\nB.\n");
    var buf: [64]u8 = undefined;
    const len = try tmp.dir.readLink(io, "link.md", &buf);
    try std.testing.expectEqualStrings("a.md", buf[0..len]);
}

test "processFile: a file over the size limit is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.md", .data = "A. B.\n" });

    for ([_]bool{ false, true }) |fix| {
        try std.testing.expectEqual(
            FileOutcome{ .err = error.StreamTooLong },
            processTmp(tmp.dir, "a.md", fix, false, .limited(4)),
        );
    }
    try files.expectContents(tmp.dir, "a.md", "A. B.\n");
}

test "processFile: a missing file is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ false, true }) |fix| {
        try std.testing.expectEqual(
            FileOutcome{ .err = error.FileNotFound },
            processTmp(tmp.dir, "missing.md", fix, false, .unlimited),
        );
    }
}
