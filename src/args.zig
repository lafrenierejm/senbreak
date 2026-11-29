//! Command-line arguments: the flags `senbreak` takes, parsing them into
//! `Options`, and the usage message.

const std = @import("std");

const default_max_size_mib: usize = 16;

const program_name = "senbreak";
const positional_usage = "<file>...";

/// The path that stands for standard input instead of a file, as in many
/// other CLIs. A file actually named `-` can be given as `./-`.
///
/// Standard input is reported by this path too, as every input is reported
/// by the argument that named it. No file can be reported as `-`, since
/// that argument always means standard input, whereas a label like
/// `<stdin>` could also be the name of a real file.
pub const stdin_path = "-";

const FlagId = enum { fix, in_place, exit_zero, no_escape, max_size_mib, help };

const Flag = struct {
    id: FlagId,
    long: []const u8,
    short: ?[]const u8 = null,
    help: []const u8,
};

const flags = [_]Flag{
    .{
        .id = .fix,
        .long = "--fix",
        .help = "Apply fixes to the given files instead of only reporting errors. " ++
            "Standard input's fixed text is written to standard output.",
    },
    .{
        .id = .in_place,
        .long = "--in-place",
        .help = "With --fix, rewrite each file in place instead of replacing it, " ++
            "keeping its owner, hard links, and other metadata. Not crash-safe.",
    },
    .{
        .id = .exit_zero,
        .long = "--exit-zero",
        .help = "Exit nonzero only if a file cannot be read or parsed, " ++
            "not because of errors found or changes made.",
    },
    .{
        .id = .no_escape,
        .long = "--no-escape",
        .help = "Leave a clause on its line instead of " ++
            "backslash-escaping block syntax it starts with.",
    },
    .{
        .id = .max_size_mib,
        .long = "--max-size-mib",
        .help = std.fmt.comptimePrint(
            "Maximum file size to read, in MiB (default: {d}).",
            .{default_max_size_mib},
        ),
    },
    .{
        .id = .help,
        .long = "--help",
        .short = "-h",
        .help = "Print this help message and exit.",
    },
};

/// Find the `flags` entry whose long or short form matches `arg`, if any.
fn matchFlag(arg: []const u8) ?Flag {
    for (flags) |flag| {
        if (std.mem.eql(u8, arg, flag.long)) return flag;
        if (flag.short) |short| {
            if (std.mem.eql(u8, arg, short)) return flag;
        }
    }
    return null;
}

pub fn printUsage() void {
    std.debug.print(
        "usage: {s} [options] {s}\n\n" ++
            "A <file> of {s} reads standard input.\n\noptions:\n",
        .{ program_name, positional_usage, stdin_path },
    );
    for (flags) |flag| {
        if (flag.short) |short| {
            var buf: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, "{s}, {s}", .{ short, flag.long }) catch
                unreachable;
            std.debug.print("  {s: <16} {s}\n", .{ name, flag.help });
        } else {
            std.debug.print("  {s: <16} {s}\n", .{ flag.long, flag.help });
        }
    }
}

pub const Options = struct {
    fix: bool = false,
    exit_zero: bool = false,
    escape: bool = true,
    /// With `fix`, write each file in place (see `writeFileInPlace`)
    /// instead of replacing it (see `writeFileAtomic`).
    in_place: bool = false,
    max_size_mib: usize = default_max_size_mib,
    paths: []const []const u8 = &.{},
};

/// Result of parsing argv.
/// `invalid` carries a ready-to-print message (no trailing newline).
/// `help` and `missing_paths` are handled by printing the usage banner.
pub const ParseOutcome = union(enum) {
    help,
    missing_paths,
    invalid: []const u8,
    ok: Options,
};

/// Parse `args` (argv without argv[0]). Every string/slice in the result is
/// allocated from `allocator`; pass an arena so the caller doesn't need to
/// free anything piecemeal.
///
/// A `--` argument ends flag parsing: every argument after it is taken as a
/// literal path, even one starting with `-` (e.g. `-weird.md`). Before
/// `--`, an argument starting with `-` that isn't a recognized flag is
/// rejected rather than silently read as a path. A lone `-` is always a
/// path, `stdin_path`, before or after `--`.
///
/// A path repeated verbatim in `args` is silently deduplicated (first
/// occurrence wins, order preserved). Different spellings of one file are
/// deduplicated later, by `dedupeByFile`.
pub fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) !ParseOutcome {
    var fix = false;
    var exit_zero = false;
    var escape = true;
    var in_place = false;
    var max_size_mib: usize = default_max_size_mib;
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;

    var only_paths = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (!only_paths) {
            if (std.mem.eql(u8, arg, "--")) {
                only_paths = true;
                continue;
            }
            if (matchFlag(arg)) |flag| {
                switch (flag.id) {
                    .fix => fix = true,
                    .exit_zero => exit_zero = true,
                    .no_escape => escape = false,
                    .in_place => in_place = true,
                    .max_size_mib => {
                        i += 1;
                        if (i >= args.len) {
                            return .{ .invalid = try std.fmt.allocPrint(
                                allocator,
                                "{s} requires a value",
                                .{flag.long},
                            ) };
                        }
                        const value = args[i];
                        max_size_mib = std.fmt.parseInt(usize, value, 10) catch {
                            return .{ .invalid = try std.fmt.allocPrint(
                                allocator,
                                "{s}: invalid MiB count: {s}",
                                .{ flag.long, value },
                            ) };
                        };
                    },
                    .help => return .help,
                }
                continue;
            }
            if (arg.len >= 2 and arg[0] == '-') {
                return .{ .invalid = try std.fmt.allocPrint(
                    allocator,
                    "unknown flag: {s}",
                    .{arg},
                ) };
            }
        }

        var already_seen = false;
        for (paths.items) |seen| {
            if (std.mem.eql(u8, seen, arg)) {
                already_seen = true;
                break;
            }
        }
        if (already_seen) continue;
        try paths.append(allocator, arg);
    }

    if (paths.items.len == 0) return .missing_paths;
    // Rather than fixing files the user may only have meant to check.
    if (in_place and !fix) return .{ .invalid = "--in-place requires --fix" };

    return .{ .ok = .{
        .fix = fix,
        .exit_zero = exit_zero,
        .escape = escape,
        .in_place = in_place,
        .max_size_mib = max_size_mib,
        .paths = try paths.toOwnedSlice(allocator),
    } };
}

fn expectOk(args: []const []const u8, expected: Options) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const outcome = try parseArgs(arena.allocator(), args);
    const opts = switch (outcome) {
        .ok => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(expected.fix, opts.fix);
    try std.testing.expectEqual(expected.exit_zero, opts.exit_zero);
    try std.testing.expectEqual(expected.escape, opts.escape);
    try std.testing.expectEqual(expected.in_place, opts.in_place);
    try std.testing.expectEqual(expected.max_size_mib, opts.max_size_mib);
    try std.testing.expectEqual(expected.paths.len, opts.paths.len);
    for (expected.paths, opts.paths) |e, a| try std.testing.expectEqualStrings(e, a);
}

fn expectInvalid(args: []const []const u8, expected_msg: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const outcome = try parseArgs(arena.allocator(), args);
    switch (outcome) {
        .invalid => |msg| try std.testing.expectEqualStrings(expected_msg, msg),
        else => return error.TestUnexpectedResult,
    }
}

test "parseArgs: defaults with a single path" {
    try expectOk(&.{"a.md"}, .{ .paths = &.{"a.md"} });
}

test "parseArgs: --fix and --max-size-mib" {
    try expectOk(
        &.{ "--fix", "--max-size-mib", "4", "a.md" },
        .{ .fix = true, .max_size_mib = 4, .paths = &.{"a.md"} },
    );
}

test "parseArgs: --exit-zero" {
    try expectOk(
        &.{ "--exit-zero", "a.md" },
        .{ .exit_zero = true, .paths = &.{"a.md"} },
    );
}

test "parseArgs: --no-escape turns escaping off" {
    try expectOk(
        &.{ "--no-escape", "a.md" },
        .{ .escape = false, .paths = &.{"a.md"} },
    );
}

test "parseArgs: --help and -h short-circuit before paths are required" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try parseArgs(arena.allocator(), &.{"--help"})) == .help);
    try std.testing.expect((try parseArgs(arena.allocator(), &.{"-h"})) == .help);
}

test "parseArgs: no paths is reported separately from a bad flag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try parseArgs(arena.allocator(), &.{})) == .missing_paths);
    try std.testing.expect(
        (try parseArgs(arena.allocator(), &.{"--fix"})) == .missing_paths,
    );
}

test "parseArgs: --max-size-mib requires a value" {
    try expectInvalid(&.{"--max-size-mib"}, "--max-size-mib requires a value");
}

test "parseArgs: --max-size-mib rejects a non-numeric value" {
    try expectInvalid(
        &.{ "--max-size-mib", "abc" },
        "--max-size-mib: invalid MiB count: abc",
    );
}

test "parseArgs: unknown flag is rejected instead of read as a path" {
    try expectInvalid(&.{ "--fixx", "a.md" }, "unknown flag: --fixx");
}

test "parseArgs: duplicate path is deduplicated" {
    try expectOk(&.{ "a.md", "b.md", "a.md" }, .{ .paths = &.{ "a.md", "b.md" } });
}

test "parseArgs: -- ends flag parsing so a leading-dash path is accepted literally" {
    try expectOk(&.{ "--", "-weird.md" }, .{ .paths = &.{"-weird.md"} });
}

test "parseArgs: -- must have following arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(
        (try parseArgs(arena.allocator(), &.{"--"})) == .missing_paths,
    );
}

test "parseArgs: --in-place with --fix" {
    try expectOk(
        &.{ "--in-place", "--fix", "a.md" },
        .{ .fix = true, .in_place = true, .paths = &.{"a.md"} },
    );
}

test "parseArgs: --in-place without --fix is rejected" {
    try expectInvalid(&.{ "--in-place", "a.md" }, "--in-place requires --fix");
}

test "parseArgs: a lone - is a path, before or after --" {
    try expectOk(&.{"-"}, .{ .paths = &.{"-"} });
    try expectOk(
        &.{ "--fix", "--", "-", "a.md" },
        .{ .fix = true, .paths = &.{ "-", "a.md" } },
    );
}
