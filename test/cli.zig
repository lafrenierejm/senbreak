//! End-to-end tests: run the built `senbreak` binary on files in a temporary
//! directory and check its exit code, standard output, and standard error.
//! These cover what the unit tests in src/ can't reach: argument handling
//! in `main`, reading standard input and writing standard output, the
//! per-file report, and exit codes.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const io = std.testing.io;

const Result = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

/// Run `senbreak` with `args` in `dir`, feeding it `stdin` (or nothing).
fn senbreak(
    arena: std.mem.Allocator,
    dir: std.Io.Dir,
    args: []const []const u8,
    stdin: []const u8,
) !Result {
    const exe = if (std.fs.path.isAbsolute(build_options.senbreak))
        build_options.senbreak
    else
        try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.senbreak, arena);

    const argv = try std.mem.concat(arena, []const u8, &.{ &.{exe}, args });

    // Standard input comes from a file outside `dir`, so `dir` holds only
    // what the test put there.
    var stdin_dir = std.testing.tmpDir(.{});
    defer stdin_dir.cleanup();
    try stdin_dir.dir.writeFile(io, .{ .sub_path = "stdin", .data = stdin });
    const stdin_file = try stdin_dir.dir.openFile(io, "stdin", .{});
    defer stdin_file.close(io);

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .stdin = .{ .file = stdin_file },
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(
        arena,
        io,
        multi_reader_buffer.toStreams(),
        &.{ child.stdout.?, child.stderr.? },
    );
    defer multi_reader.deinit();
    while (multi_reader.fill(64, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    const term = try child.wait(io);
    const code = switch (term) {
        .exited => |code| code,
        else => {
            std.debug.print("senbreak terminated abnormally: {any}\n", .{term});
            return error.TestUnexpectedResult;
        },
    };
    return .{
        .code = code,
        .stdout = try multi_reader.toOwnedSlice(0),
        .stderr = try multi_reader.toOwnedSlice(1),
    };
}

/// Run `senbreak` and check everything it returned.
fn expectRun(
    dir: std.Io.Dir,
    args: []const []const u8,
    stdin: []const u8,
    expected: Result,
) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try senbreak(arena.allocator(), dir, args, stdin);
    try std.testing.expectEqualStrings(expected.stderr, result.stderr);
    try std.testing.expectEqualStrings(expected.stdout, result.stdout);
    try std.testing.expectEqual(expected.code, result.code);
}

/// Run `senbreak`, checking its exit code and that its standard error
/// starts with `stderr_prefix`.
fn expectRunPrefix(
    dir: std.Io.Dir,
    args: []const []const u8,
    code: u8,
    stderr_prefix: []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try senbreak(arena.allocator(), dir, args, "");
    try std.testing.expectStringStartsWith(result.stderr, stderr_prefix);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqual(code, result.code);
}

fn expectContents(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try dir.readFile(io, path, &buf));
}

test "checking reports each file's errors on stderr, in argument order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A. B. C.\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "A.\nB.\n" });

    try expectRun(tmp.dir, &.{ "b.md", "a.md" }, "", .{
        .code = 1,
        .stdout = "",
        .stderr = "b.md: 0 error(s)\na.md: 2 error(s)\n",
    });
    try expectContents(tmp.dir, "a.md", "A. B. C.\n");
}

test "checking exits 0 when no file has errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A.\nB.\n" });

    try expectRun(
        tmp.dir,
        &.{"a.md"},
        "",
        .{ .code = 0, .stdout = "", .stderr = "a.md: 0 error(s)\n" },
    );
}

test "--exit-zero exits 0 despite errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A. B.\n" });

    try expectRun(
        tmp.dir,
        &.{ "--exit-zero", "a.md" },
        "",
        .{ .code = 0, .stdout = "", .stderr = "a.md: 1 error(s)\n" },
    );
    try expectRun(
        tmp.dir,
        &.{ "--exit-zero", "--fix", "a.md" },
        "",
        .{ .code = 0, .stdout = "", .stderr = "" },
    );
    try expectContents(tmp.dir, "a.md", "A.\nB.\n");
}

test "--fix rewrites files silently, exiting 1 only if one changed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A. B.\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "A.\nB.\n" });

    try expectRun(
        tmp.dir,
        &.{ "--fix", "a.md", "b.md" },
        "",
        .{ .code = 1, .stdout = "", .stderr = "" },
    );
    try expectContents(tmp.dir, "a.md", "A.\nB.\n");
    try expectContents(tmp.dir, "b.md", "A.\nB.\n");
    try expectRun(
        tmp.dir,
        &.{ "--fix", "a.md", "b.md" },
        "",
        .{ .code = 0, .stdout = "", .stderr = "" },
    );
}

test "--fix --in-place rewrites a file once through each of its hard links" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A. B.\n" });
    tmp.dir.hardLink("a.md", tmp.dir, "b.md", io, .{}) catch |err| switch (err) {
        // std doesn't implement hard links on Windows.
        error.OperationUnsupported => return error.SkipZigTest,
        else => return err,
    };

    try expectRun(
        tmp.dir,
        &.{ "--fix", "--in-place", "a.md", "b.md" },
        "",
        .{ .code = 1, .stdout = "", .stderr = "" },
    );
    try expectContents(tmp.dir, "b.md", "A.\nB.\n");
}

test "a path repeated under another spelling is reported once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A. B.\n" });

    try expectRun(
        tmp.dir,
        &.{ "a.md", "./a.md", "a.md" },
        "",
        .{ .code = 1, .stdout = "", .stderr = "a.md: 1 error(s)\n" },
    );
}

test "- checks standard input, reported as -" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try expectRun(
        tmp.dir,
        &.{"-"},
        "A. B.\n",
        .{ .code = 1, .stdout = "", .stderr = "-: 1 error(s)\n" },
    );
}

test "--fix - writes the fixed text to stdout" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try expectRun(
        tmp.dir,
        &.{ "--fix", "-" },
        "A. B.\r\n",
        .{ .code = 1, .stdout = "A.\r\nB.\r\n", .stderr = "" },
    );
    // Unchanged text is still written, so the output is always the whole file.
    try expectRun(
        tmp.dir,
        &.{ "--fix", "-" },
        "A.\nB.\n",
        .{ .code = 0, .stdout = "A.\nB.\n", .stderr = "" },
    );
    try expectRun(
        tmp.dir,
        &.{ "--fix", "--in-place", "-" },
        "A. B.\n",
        .{ .code = 1, .stdout = "A.\nB.\n", .stderr = "" },
    );
}

test "./- is a file named -, not standard input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "-", .data = "A. B.\n" });

    try expectRun(tmp.dir, &.{ "./-", "-" }, "A.\nB.\n", .{
        .code = 1,
        .stdout = "",
        .stderr = "./-: 1 error(s)\n-: 0 error(s)\n",
    });
    try expectRun(
        tmp.dir,
        &.{ "--fix", "./-" },
        "",
        .{ .code = 1, .stdout = "", .stderr = "" },
    );
    try expectContents(tmp.dir, "-", "A.\nB.\n");
}

test "a file that can't be read fails, even with --exit-zero" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A.\nB.\n" });

    for ([_][]const u8{ "--fix", "--exit-zero" }) |flag| {
        try expectRun(tmp.dir, &.{ flag, "missing.md", "a.md" }, "", .{
            .code = 1,
            .stdout = "",
            .stderr = if (std.mem.eql(u8, flag, "--fix"))
                "missing.md: FileNotFound\n"
            else
                "missing.md: FileNotFound\na.md: 0 error(s)\n",
        });
    }
}

test "--max-size-mib rejects a larger file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.md", .data = "A. B.\n" });

    try expectRun(
        tmp.dir,
        &.{ "--max-size-mib", "0", "a.md" },
        "",
        .{ .code = 1, .stdout = "", .stderr = "a.md: StreamTooLong\n" },
    );
    try expectRun(
        tmp.dir,
        &.{ "--max-size-mib", "0", "--fix", "-" },
        "A. B.\n",
        .{ .code = 1, .stdout = "", .stderr = "-: StreamTooLong\n" },
    );
}

test "invalid arguments exit 2" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try expectRun(
        tmp.dir,
        &.{ "--bogus", "a.md" },
        "",
        .{ .code = 2, .stdout = "", .stderr = "unknown flag: --bogus\n" },
    );
    try expectRun(
        tmp.dir,
        &.{ "--in-place", "a.md" },
        "",
        .{ .code = 2, .stdout = "", .stderr = "--in-place requires --fix\n" },
    );
    try expectRun(
        tmp.dir,
        &.{ "a.md", "--max-size-mib" },
        "",
        .{ .code = 2, .stdout = "", .stderr = "--max-size-mib requires a value\n" },
    );
    try expectRun(tmp.dir, &.{
        "--max-size-mib",
        "18446744073709551615",
        "a.md",
    }, "", .{
        .code = 2,
        .stdout = "",
        .stderr = "--max-size-mib: value too large: 18446744073709551615\n",
    });
    try expectRunPrefix(tmp.dir, &.{}, 2, "usage: senbreak ");
    try expectRunPrefix(tmp.dir, &.{"--fix"}, 2, "usage: senbreak ");
}

test "--help prints usage and exits 0" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try expectRunPrefix(tmp.dir, &.{"--help"}, 0, "usage: senbreak ");
    try expectRunPrefix(tmp.dir, &.{ "-h", "--bogus" }, 0, "usage: senbreak ");
}
