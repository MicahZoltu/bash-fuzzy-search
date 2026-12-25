//! The picker's text layer: the styled runs a row is drawn from, and the width, wrapping and sanitisation the box measures with.
//! Pure code: no I/O, no libc and no dependency beyond the standard library and the picker's `match.zig`.

const std = @import("std");
const match = @import("match.zig");

const Fg = enum { default, cmd, flag, string, variable, comment, op };

pub const Style = struct {
    fg: Fg = .default,
    bold: bool = false,
    underline: bool = false,
    reverse: bool = false,
};

fn fgCode(fg: Fg) []const u8 {
    return switch (fg) {
        .default => "",
        .cmd => ";32",
        .flag => ";34",
        .string => ";33",
        .variable => ";36",
        .comment => ";90",
        .op => ";35",
    };
}

pub fn escapeStyle(s: Style, buf: *[16]u8) []const u8 {
    @memcpy(buf[0..3], "\x1b[0");
    var n: usize = 3;
    if (s.bold) {
        @memcpy(buf[n..][0..2], ";1");
        n += 2;
    }
    if (s.underline) {
        @memcpy(buf[n..][0..2], ";4");
        n += 2;
    }
    if (s.reverse) {
        @memcpy(buf[n..][0..2], ";7");
        n += 2;
    }
    const fg = fgCode(s.fg);
    @memcpy(buf[n..][0..fg.len], fg);
    n += fg.len;
    buf[n] = 'm';
    n += 1;
    return buf[0..n];
}

fn paint(styles: []Style, start: usize, end: usize, fg: Fg) void {
    var i = start;
    while (i < end and i < styles.len) : (i += 1) styles[i].fg = fg;
}

pub fn utf8SeqLen(s: []const u8, i: usize) usize {
    if (s[i] < 0x80) return 1;
    var n: usize = 1;
    while (n < 4 and i + n < s.len and (s[i + n] & 0xC0) == 0x80) n += 1;
    return n;
}

/// Whether the codepoint takes two terminal columns: the East Asian Wide and Fullwidth blocks and the emoji planes.
/// Zero-width forms count as one column, so the estimate errs wide, which the box's own wrapping and its disabled autowrap absorb.
fn isWideCodepoint(cp: u21) bool {
    return switch (cp) {
        0x1100...0x115f, 0x2e80...0x303e, 0x3041...0x33ff, 0x3400...0x4dbf, 0x4e00...0x9fff => true,
        0xa000...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe10...0xfe19, 0xfe30...0xfe6f => true,
        0xff00...0xff60, 0xffe0...0xffe6, 0x1f300...0x1f9ff, 0x1fa70...0x1faff, 0x20000...0x3fffd => true,
        else => false,
    };
}

/// Display columns of the UTF-8 character that starts at `s[i..]` and runs `len` bytes: two for a wide codepoint, and one otherwise or for a sequence that decodes to nothing.
pub fn charCols(s: []const u8, i: usize, len: usize) usize {
    if (len == 1) return 1;
    const cp = std.unicode.utf8Decode(s[i..][0..len]) catch return 1;
    return if (isWideCodepoint(cp)) 2 else 1;
}

pub fn displayWidth(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = utf8SeqLen(s, i);
        n += charCols(s, i, len);
        i += len;
    }
    return n;
}

/// Byte offset just past the first `max_cols` display columns of `text`, landing on a character boundary so a UTF-8 sequence is never split.
/// A character wider than the whole budget yields 0, so a caller that must make progress advances by one character itself.
pub fn columnOffset(text: []const u8, max_cols: usize) usize {
    var i: usize = 0;
    var width: usize = 0;
    while (i < text.len) {
        const len = utf8SeqLen(text, i);
        const w = charCols(text, i, len);
        if (width + w > max_cols) break;
        width += w;
        i += len;
    }
    return i;
}

/// Byte offsets where each wrapped display line of `text` ends, filling at most `width` display columns per line; a character wider than the whole width gets a line of its own.
/// An empty text yields one empty segment.
pub fn wrapEnds(gpa: std.mem.Allocator, text: []const u8, width: usize) ![]usize {
    var ends = std.ArrayList(usize).empty;
    errdefer ends.deinit(gpa);
    if (text.len == 0) {
        try ends.append(gpa, 0);
        return ends.toOwnedSlice(gpa);
    }
    const w = @max(width, 1);
    var start: usize = 0;
    while (start < text.len) {
        const step = columnOffset(text[start..], w);
        start += if (step > 0) step else utf8SeqLen(text, start);
        try ends.append(gpa, start);
    }
    return ends.toOwnedSlice(gpa);
}

fn templateEnd(line: []const u8, start: usize) ?usize {
    if (line[start] == '`') {
        var j = start + 1;
        while (j < line.len and line[j] != '`') j += 1;
        return if (j < line.len) j + 1 else j;
    }
    if (start + 1 >= line.len) return null;
    const n = line[start + 1];
    if (n == '{') {
        var j = start + 2;
        while (j < line.len and line[j] != '}') j += 1;
        return if (j < line.len) j + 1 else j;
    }
    if (n == '(') {
        var j = start + 2;
        var depth: usize = 1;
        while (j < line.len and depth > 0) : (j += 1) {
            if (line[j] == '(') depth += 1 else if (line[j] == ')') depth -= 1;
        }
        return j;
    }
    if (std.ascii.isAlphanumeric(n) or n == '_') {
        var j = start + 1;
        while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_')) j += 1;
        return j;
    }
    return null;
}

fn isWordDelimiter(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\'', '"', '`', '$', '|', '&', ';', '>', '<', '=' => true,
        else => false,
    };
}

fn isOperator(c: u8) bool {
    return c == '|' or c == '&' or c == ';' or c == '>' or c == '<' or c == '=';
}

pub fn applySyntax(line: []const u8, styles: []Style) void {
    var i: usize = 0;
    var word_start = true;
    var cmd_done = false;

    while (i < line.len) {
        const c = line[i];

        if (c == ' ' or c == '\t') {
            word_start = true;
            i += 1;
            continue;
        }

        if (word_start and c == '#') {
            paint(styles, i, line.len, .comment);
            return;
        }

        if (c == '\'') {
            const start = i;
            i += 1;
            while (i < line.len and line[i] != '\'') i += 1;
            if (i < line.len) i += 1;
            paint(styles, start, i, .string);
            word_start = false;
            continue;
        }

        if (c == '"') {
            paint(styles, i, i + 1, .string);
            i += 1;
            var seg = i;
            while (i < line.len and line[i] != '"') {
                if (line[i] == '\\' and i + 1 < line.len) {
                    i += 2;
                    continue;
                }
                if (line[i] == '$' or line[i] == '`') {
                    if (templateEnd(line, i)) |t_end| {
                        paint(styles, seg, i, .string);
                        paint(styles, i, t_end, .variable);
                        i = t_end;
                        seg = i;
                        continue;
                    }
                }
                i += 1;
            }
            paint(styles, seg, i, .string);
            if (i < line.len) {
                paint(styles, i, i + 1, .string);
                i += 1;
            }
            word_start = false;
            continue;
        }

        if (c == '$' or c == '`') {
            if (templateEnd(line, i)) |t_end| {
                paint(styles, i, t_end, .variable);
                i = t_end;
                word_start = false;
                continue;
            }
        }

        if (isOperator(c)) {
            const start = i;
            i += 1;
            if (c != ';' and c != '=') {
                while (i < line.len and line[i] == c) i += 1;
            }
            paint(styles, start, i, .op);
            word_start = true;
            continue;
        }

        if (word_start and !cmd_done) {
            const start = i;
            while (i < line.len and !isWordDelimiter(line[i])) i += 1;
            if (i == start) {
                i += 1;
                continue;
            }
            for (styles[start..i]) |*s| {
                s.fg = .cmd;
                s.bold = true;
            }
            cmd_done = true;
            word_start = false;
            continue;
        }

        if (word_start and c == '-' and i + 1 < line.len and line[i + 1] != ' ' and line[i + 1] != '\t') {
            const start = i;
            i += 1;
            while (i < line.len and !isWordDelimiter(line[i])) i += 1;
            paint(styles, start, i, .flag);
            word_start = false;
            continue;
        }

        i += 1;
        word_start = false;
    }
}

/// Byte length of the valid UTF-8 character starting at `s[i..]`, or null when no valid character starts there.
fn utf8SeqAt(s: []const u8, i: usize) ?usize {
    const n: usize = std.unicode.utf8ByteSequenceLength(s[i]) catch return null;
    if (i + n > s.len) return null;
    _ = std.unicode.utf8Decode(s[i..][0..n]) catch return null;
    return n;
}

/// Whether the valid UTF-8 character at `s[i..][0..n]` must not reach the terminal: the 8-bit C1 controls (U+0080-U+009F) and the bidirectional overrides and isolates (U+202A-U+202E, U+2066-U+2069).
fn isUnsafeChar(s: []const u8, i: usize, n: usize) bool {
    if (n == 2) return s[i] == 0xc2 and s[i + 1] >= 0x80 and s[i + 1] <= 0x9f;
    if (n == 3 and s[i] == 0xe2) {
        if (s[i + 1] == 0x80 and s[i + 2] >= 0xaa and s[i + 2] <= 0xae) return true;
        return s[i + 1] == 0x81 and s[i + 2] >= 0xa6 and s[i + 2] <= 0xa9;
    }
    return false;
}

/// Replaces control and bidi bytes with spaces and keeps the byte length of `line`, so byte offsets into it still address the raw line.
/// A neutralised multi-byte character becomes several spaces and so gains display columns: code that measures what is drawn measures the sanitised text.
pub fn sanitize(gpa: std.mem.Allocator, line: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, line.len);
    var i: usize = 0;
    while (i < line.len) {
        const n = utf8SeqAt(line, i) orelse 1;
        const unsafe = if (n > 1) isUnsafeChar(line, i, n) else line[i] < 0x20 or line[i] == 0x7f or (line[i] >= 0x80 and line[i] <= 0x9f);
        if (unsafe) {
            for (out[i..][0..n]) |*b| b.* = ' ';
        } else {
            @memcpy(out[i..][0..n], line[i..][0..n]);
        }
        i += n;
    }
    return out;
}

/// Marks every byte of each query word's run in `styles`, leaving a line `matchesQuery` rejects marked not at all.
/// The runs come from the same `nextWord` and `findWord` walk, so the highlight lands only on bytes the matcher matched.
pub fn markMatches(line: []const u8, query: []const u8, styles: []Style) void {
    if (!match.matchesQuery(line, query)) return;
    var at: usize = 0;
    var from: usize = 0;
    while (match.nextWord(query, &at)) |word| {
        const pos = match.findWord(line, from, word) orelse break;
        var i = pos;
        while (i < pos + word.len and i < styles.len) : (i += 1) {
            styles[i].bold = true;
            styles[i].underline = true;
        }
        from = pos + word.len;
    }
}

test "sanitize neutralises C1 controls and bidi overrides" {
    const gpa = std.testing.allocator;

    const c1_raw = "ls \xc2\x9b" ++ "31mred\xc2\x9d0;title";
    const c1 = try sanitize(gpa, c1_raw);
    defer gpa.free(c1);
    try std.testing.expectEqual(c1_raw.len, c1.len);
    try std.testing.expectEqualStrings("ls   31mred  0;title", c1);

    const bidi_raw = "a\xe2\x80\xaeb\xe2\x80\xacc\xe2\x81\xa6d\xe2\x81\xa9e";
    const bidi = try sanitize(gpa, bidi_raw);
    defer gpa.free(bidi);
    try std.testing.expectEqual(bidi_raw.len, bidi.len);
    try std.testing.expectEqualStrings("a   b   c   d   e", bidi);

    // A raw C1 byte that starts no valid sequence is neutralised on its own.
    const raw_c1 = try sanitize(gpa, "ls \x9b" ++ "31m\x9dred");
    defer gpa.free(raw_c1);
    try std.testing.expectEqualStrings("ls  31m red", raw_c1);
    try std.testing.expectEqual(@as(usize, ("ls \x9b" ++ "31m\x9dred").len), raw_c1.len);

    // Continuation bytes in the same range belong to legitimate characters, such as U+2013, U+201B and U+00E9.
    const keep_raw = "\xe2\x80\x93 \xe2\x80\x9b \xc3\xa9";
    const keep = try sanitize(gpa, keep_raw);
    defer gpa.free(keep);
    try std.testing.expectEqualStrings(keep_raw, keep);

    // A truncated sequence leaves the lead byte alone and neutralises the orphaned continuation byte.
    const trunc_raw = "a\xe2\x80";
    const trunc = try sanitize(gpa, trunc_raw);
    defer gpa.free(trunc);
    try std.testing.expectEqualStrings("a\xe2 ", trunc);
    try std.testing.expectEqual(trunc_raw.len, trunc.len);
    const trunc_again = try sanitize(gpa, trunc);
    defer gpa.free(trunc_again);
    try std.testing.expectEqualStrings(trunc, trunc_again);

    // Sanitising an already sanitised line changes nothing.
    const again = try sanitize(gpa, c1);
    defer gpa.free(again);
    try std.testing.expectEqualStrings(c1, again);
}

test "wrapEnds splits at character boundaries" {
    const gpa = std.testing.allocator;

    const empty = try wrapEnds(gpa, "", 5);
    defer gpa.free(empty);
    try std.testing.expectEqualSlices(usize, &[_]usize{0}, empty);

    const exact = try wrapEnds(gpa, "abcdefgh", 4);
    defer gpa.free(exact);
    try std.testing.expectEqualSlices(usize, &[_]usize{ 4, 8 }, exact);

    const short = try wrapEnds(gpa, "abc", 5);
    defer gpa.free(short);
    try std.testing.expectEqualSlices(usize, &[_]usize{3}, short);

    const utf8 = try wrapEnds(gpa, "éxé", 2);
    defer gpa.free(utf8);
    try std.testing.expectEqualSlices(usize, &[_]usize{ 3, 5 }, utf8);

    const zero_width = try wrapEnds(gpa, "abc", 0);
    defer gpa.free(zero_width);
    try std.testing.expectEqualSlices(usize, &[_]usize{ 1, 2, 3 }, zero_width);
}

test "column budget stops at character boundaries" {
    try std.testing.expectEqual(@as(usize, 4), columnOffset("abcdef", 4));
    try std.testing.expectEqual(@as(usize, 6), columnOffset("abcdef", 9));
    try std.testing.expectEqual(@as(usize, 0), columnOffset("abcdef", 0));
    try std.testing.expectEqual(@as(usize, 3), columnOffset("éxé", 2));
}
