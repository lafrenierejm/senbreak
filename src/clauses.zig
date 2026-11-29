const std = @import("std");

/// A run of whitespace within a text node that should become a line break.
/// `start`/`end` are byte offsets into the text that was scanned.
pub const Boundary = struct {
    start: usize,
    end: usize,
};

// All abbreviations are copied from pySBD under terms of its MIT license.
// https://github.com/nipunsadvilkar/pySBD/blob/5905f13be4fc95f407b98392e0ec303617a33d86/pysbd/lang/common/standard.py#L26-L28 // editorconfig-checker-disable-line
//
// The general list: a trailing period after any of these is always treated
// as part of the abbreviation, never a sentence end.
const abbreviations = [_][]const u8{
    "adj",
    "adm",
    "adv",
    "al",
    "ala",
    "alta",
    "apr",
    "arc",
    "ariz",
    "ark",
    "art",
    "assn",
    "asst",
    "attys",
    "aug",
    "ave",
    "bart",
    "bld",
    "bldg",
    "blvd",
    "brig",
    "bros",
    "btw",
    "cal",
    "calif",
    "capt",
    "cl",
    "cmdr",
    "co",
    "col",
    "colo",
    "comdr",
    "con",
    "conn",
    "corp",
    "cpl",
    "cres",
    "ct",
    "d.phil",
    "dak",
    "dec",
    "del",
    "dept",
    "det",
    "dist",
    "dr",
    "dr.phil",
    "dr.philos",
    "drs",
    "e.g",
    "ens",
    "esp",
    "esq",
    "etc",
    "exp",
    "expy",
    "ext",
    "feb",
    "fed",
    "fla",
    "ft",
    "fwy",
    "fy",
    "ga",
    "gen",
    "gov",
    "hon",
    "hosp",
    "hr",
    "hway",
    "hwy",
    "i.e",
    "ia",
    "id",
    "ida",
    "ill",
    "inc",
    "ind",
    "ing",
    "insp",
    "is",
    "jan",
    "jr",
    "jul",
    "jun",
    "kan",
    "kans",
    "ken",
    "ky",
    "la",
    "lt",
    "ltd",
    "maj",
    "man",
    "mar",
    "mass",
    "may",
    "md",
    "me",
    "med",
    "messrs",
    "mex",
    "mfg",
    "mich",
    "min",
    "minn",
    "miss",
    "mlle",
    "mm",
    "mme",
    "mo",
    "mont",
    "mr",
    "mrs",
    "ms",
    "msgr",
    "mssrs",
    "mt",
    "mtn",
    "neb",
    "nebr",
    "nev",
    "no",
    "nos",
    "nov",
    "nr",
    "oct",
    "ok",
    "okla",
    "ont",
    "op",
    "ord",
    "ore",
    "p",
    "pa",
    "pd",
    "pde",
    "penn",
    "penna",
    "pfc",
    "ph",
    "ph.d",
    "pl",
    "plz",
    "pp",
    "prof",
    "pvt",
    "que",
    "rd",
    "rs",
    "ref",
    "rep",
    "reps",
    "res",
    "rev",
    "rt",
    "sask",
    "sec",
    "sen",
    "sens",
    "sep",
    "sept",
    "sfc",
    "sgt",
    "sr",
    "st",
    "supt",
    "surg",
    "tce",
    "tenn",
    "tex",
    "univ",
    "usafa",
    "u.s",
    "ut",
    "va",
    "v",
    "ver",
    "viz",
    "vs",
    "vt",
    "wash",
    "wis",
    "wisc",
    "wy",
    "wyo",
    "yuk",
    "fig",
};
// Titles that always precede a name ("Mr.", "Gen.", "Dr.", ...), so a
// following capitalized word never signals a new sentence. Currently a
// subset of `abbreviations`; kept separate so the two lists can diverge and
// so this list's entries are exempt from the digit requirement below.
const prepositive_abbreviations = [_][]const u8{
    "adm",
    "attys",
    "brig",
    "capt",
    "cmdr",
    "col",
    "cpl",
    "det",
    "dr",
    "gen",
    "gov",
    "ing",
    "lt",
    "maj",
    "mr",
    "mrs",
    "ms",
    "mt",
    "messrs",
    "mssrs",
    "prof",
    "ph",
    "rep",
    "reps",
    "rev",
    "sen",
    "sens",
    "sgt",
    "st",
    "supt",
    "v",
    "vs",
    "fig",
};
// Short tokens ("no", "p", "art", ...) that are too common as ordinary
// words or sentence-final abbreviations to suppress unconditionally; a
// trailing period only counts as part of the abbreviation when a number
// follows (e.g. "No. 5"), so this list is checked separately from, and
// takes priority over, `abbreviations`.
const number_abbreviations = [_][]const u8{
    "art",
    "ext",
    "no",
    "nos",
    "p",
    "pp",
};

fn listContains(list: []const []const u8, word: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, word, entry)) return true;
    }
    return false;
}

/// Walk backward from `end` (exclusive) collecting a run of ASCII letters and
/// interior '.' characters (e.g. "e.g" or "U.S"), lowercase it, and check it
/// against the abbreviation lists (case-insensitive). `next` is the first
/// non-space byte after the punctuation at `end`, if any.
///
/// `number_abbreviations` ("no", "p", "art", ...) only count when a number
/// follows (e.g. "No. 5"). `prepositive_abbreviations` (titles like "Mr.",
/// "Gen.") and dotted abbreviations ("e.g.", "U.S.") always count. Other
/// `abbreviations` include ordinary words ("is", "me", "may"), so, as in
/// pySBD, they only count when the next word doesn't look like a new
/// sentence: a lowercase letter, digit, or '(' follows, or nothing does.
fn endsWithAbbreviation(text: []const u8, end: usize, next: ?u8) bool {
    var start = end;
    while (start > 0) {
        const c = text[start - 1];
        if (std.ascii.isAlphanumeric(c) or c == '.') {
            start -= 1;
        } else {
            break;
        }
    }
    if (start == end) return false;

    var buf: [16]u8 = undefined;
    var len: usize = 0;
    for (text[start..end]) |c| {
        if (len >= buf.len) return false;
        buf[len] = std.ascii.toLower(c);
        len += 1;
    }
    const word = buf[0..len];

    if (listContains(&number_abbreviations, word)) {
        return if (next) |n| std.ascii.isDigit(n) else false;
    }
    if (listContains(&prepositive_abbreviations, word)) return true;
    if (!listContains(&abbreviations, word)) return false;
    if (std.mem.indexOfScalar(u8, word, '.') != null) return true;
    const n = next orelse return true;
    return std.ascii.isLower(n) or std.ascii.isDigit(n) or n == '(';
}

/// Skip closing quote/paren characters that commonly trail sentence-ending
/// punctuation, e.g. `He said "stop." Then left.`
fn skipClosers(text: []const u8, pos: usize) usize {
    var i = pos;
    while (i < text.len) {
        switch (text[i]) {
            '"', '\'', ')', ']' => i += 1,
            else => {
                const rest = text[i..];
                const right_double_quote = std.mem.startsWith(u8, rest, "\u{201D}"); // ” // editorconfig-checker-disable-line
                const right_single_quote = std.mem.startsWith(u8, rest, "\u{2019}"); // ’ // editorconfig-checker-disable-line
                if (right_double_quote or right_single_quote) {
                    i += 3;
                } else return i;
            },
        }
    }
    return i;
}

/// Scan `text` for independent-clause boundaries and append the whitespace
/// run that should become a line break to `out`. A boundary reported with
/// `end == text.len` means the break candidate sits at the end of this text
/// node; the caller must decide (based on what follows in the tree) whether
/// there is more content on the same logical line before acting on it.
pub fn findBoundaries(
    allocator: std.mem.Allocator,
    text: []const u8,
    out: *std.ArrayListUnmanaged(Boundary),
) !void {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        switch (c) {
            '.', '!', '?' => {
                const next: ?u8 = blk: {
                    var j = i + 1;
                    while (j < text.len and text[j] == ' ') : (j += 1) {}
                    break :blk if (j < text.len) text[j] else null;
                };
                // Only a period can belong to an abbreviation; "Dr?" or
                // "prof!" still ends a sentence.
                if (c == '.' and endsWithAbbreviation(text, i, next)) {
                    i += 1;
                    continue;
                }
                const after_closers = skipClosers(text, i + 1);
                if (after_closers < text.len and text[after_closers] == ' ') {
                    var end = after_closers;
                    while (end < text.len and text[end] == ' ') end += 1;
                    try out.append(allocator, .{ .start = after_closers, .end = end });
                    i = end;
                    continue;
                }
            },
            ';' => {
                if (i + 1 < text.len and text[i + 1] == ' ') {
                    var end = i + 1;
                    while (end < text.len and text[end] == ' ') end += 1;
                    try out.append(allocator, .{ .start = i + 1, .end = end });
                    i = end;
                    continue;
                }
            },
            ':' => {
                const prev_is_digit = i > 0 and std.ascii.isDigit(text[i - 1]);
                const next_is_digit =
                    i + 1 < text.len and std.ascii.isDigit(text[i + 1]);
                if (!prev_is_digit and !next_is_digit and
                    i + 1 < text.len and text[i + 1] == ' ')
                {
                    var end = i + 1;
                    while (end < text.len and text[end] == ' ') end += 1;
                    try out.append(allocator, .{ .start = i + 1, .end = end });
                    i = end;
                    continue;
                }
            },
            else => {},
        }
        i += 1;
    }
}

fn expectBoundaries(text: []const u8, expected: []const Boundary) !void {
    var out: std.ArrayListUnmanaged(Boundary) = .empty;
    defer out.deinit(std.testing.allocator);
    try findBoundaries(std.testing.allocator, text, &out);
    try std.testing.expectEqualSlices(Boundary, expected, out.items);
}

test "sentence end splits" {
    try expectBoundaries(
        "First clause. Second clause.",
        &.{.{ .start = 13, .end = 14 }},
    );
}

test "no split without following content" {
    try expectBoundaries("Ends here.", &.{});
}

test "semicolon splits" {
    try expectBoundaries("One thing; another thing.", &.{.{ .start = 10, .end = 11 }});
}

test "colon splits but not a time" {
    try expectBoundaries("Consider this: an example.", &.{.{ .start = 14, .end = 15 }});
    try expectBoundaries("It is 3:00 now.", &.{});
}

test "comma before a coordinating conjunction does not split (Oxford commas)" {
    try expectBoundaries("This is one clause, and this is another.", &.{});
}

test "plain list comma does not split" {
    try expectBoundaries("apples, oranges, and bananas", &.{});
}

test "abbreviation does not split" {
    try expectBoundaries("Dr. Smith arrived.", &.{});
}

test "e.g. does not split" {
    try expectBoundaries("Bring snacks, e.g. chips.", &.{});
}

test "prepositive abbreviation does not split" {
    try expectBoundaries("Gen. Smith arrived.", &.{});
}

test "number abbreviation only suppresses when followed by a number" {
    try expectBoundaries("See p. 5 for details.", &.{});
    try expectBoundaries(
        "This ends on p. Nothing follows.",
        &.{.{ .start = 15, .end = 16 }},
    );
}

test "question or exclamation mark after an abbreviation still splits" {
    try expectBoundaries(
        "Did you meet the prof? He was great.",
        &.{.{ .start = 22, .end = 23 }},
    );
    try expectBoundaries("Ask Dr! She knows.", &.{.{ .start = 7, .end = 8 }});
    try expectBoundaries("Is it No? 5 people said so.", &.{.{ .start = 9, .end = 10 }});
}

test "decimal number does not split" {
    try expectBoundaries("Pi is 3.14 approximately.", &.{});
}

test "quoted sentence end splits" {
    try expectBoundaries(
        "He said \"stop.\" Then left.",
        &.{.{ .start = 15, .end = 16 }},
    );
}

test "common word in the abbreviation list ends a sentence before a capital" {
    try expectBoundaries(
        "It is what it is. Next sentence.",
        &.{.{ .start = 17, .end = 18 }},
    );
    try expectBoundaries("Give it to me. Then leave.", &.{.{ .start = 14, .end = 15 }});
}

test "em dash and ellipsis after a period are not treated as closing quotes" {
    try expectBoundaries("Wait.\u{2014} then go.", &.{});
    try expectBoundaries("Wait.\u{2026} then go.", &.{});
}

test "smart closing quote after sentence end splits" {
    try expectBoundaries(
        "He said \u{201C}stop.\u{201D} Then left.",
        &.{.{ .start = 19, .end = 20 }},
    );
}

test "multiple boundaries" {
    try expectBoundaries(
        "One. Two; three four.",
        &.{
            .{ .start = 4, .end = 5 },
            .{ .start = 9, .end = 10 },
        },
    );
}
