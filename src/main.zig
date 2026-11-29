const std = @import("std");
const markz = @import("markz");
const clauses = @import("clauses.zig");
const reflow = @import("reflow.zig");
const args = @import("args.zig");

test {
    _ = clauses;
    _ = reflow;
    _ = args;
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

const FileOutcome = union(enum) {
    err: anyerror,
    checked: usize,
    fixed: bool,
};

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
fn writeFileAtomic(io: std.Io, allocator: std.mem.Allocator, cwd: std.Io.Dir, path: []const u8, data: []const u8) !void {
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
    try cwd.rename(tmp_path, cwd, path, io);
}

fn processFile(
    io: std.Io,
    gpa: std.mem.Allocator,
    cwd: std.Io.Dir,
    path: []const u8,
    fix: bool,
    escape: bool,
    max_file_size: std.Io.Limit,
) FileOutcome {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = cwd.readFileAlloc(io, path, arena, max_file_size) catch |err| return .{ .err = err };
    var doc = markz.parseWith(arena, source, .{ .gfm = true }) catch |err| return .{ .err = err };
    const result = reflow.analyze(arena, &doc, .{ .escape = escape }) catch |err| return .{ .err = err };

    if (fix) {
        if (result.insertions.len == 0) return .{ .fixed = false };
        const fixed = reflow.applyInsertions(arena, source, result.insertions) catch |err| return .{ .err = err };
        writeFileAtomic(io, arena, cwd, path, fixed) catch |err| return .{ .err = err };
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

    const futures = try gpa.alloc(std.Io.Future(FileOutcome), opts.paths.len);
    defer gpa.free(futures);

    // Each file is read, parsed, and analyzed independently, so let the Io
    // implementation overlap their I/O instead of processing sequentially.
    for (opts.paths, futures) |path, *future| {
        future.* = std.Io.async(io, processFile, .{ io, gpa, cwd, path, opts.fix, opts.escape, file_size_limit });
    }

    var any_failed = false;
    var any_found = false;
    for (opts.paths, futures) |path, *future| {
        switch (future.await(io)) {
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
