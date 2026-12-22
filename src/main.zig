const std = @import("std");
const posix = std.posix;

const Fg = enum { default, cmd, flag, string, variable, comment, op };

const Style = struct {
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

fn escapeStyle(s: Style, buf: *[16]u8) []const u8 {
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

const Entry = struct {
    /// The row text the picker shows, matches the query against and puts on the prompt on Enter: the stored entry with its leading whitespace and a trailing `\r` trimmed. A command spanning several lines is still one row, because `sanitize` turns each newline byte into a space.
    text: []const u8,
    /// The entry as bash holds it, which Delete sends to the `delete` subcommand to match byte for byte; a command spanning several lines is handed over whole, newlines included.
    stored: []const u8,
};

/// One match: the index of its entry in the newest-first entry list, which is also its display order.
const Match = struct {
    index: usize,
};

/// Whether `s` is empty or holds only spaces, tabs, carriage returns and newlines, which is how a history entry whose whole text is blank is recognised in both plain and multi-line input.
fn isBlank(s: []const u8) bool {
    for (s) |c| {
        if (c != ' ' and c != '\t' and c != '\r' and c != '\n') return false;
    }
    return true;
}

/// The digits and stored start of a history-number prefix `blank* digit+ (space|tab)`, or null when the line carries no history number.
const HistoryPrefix = struct {
    digits: []const u8,
    stored_start: usize,
};

fn historyPrefix(line: []const u8) ?HistoryPrefix {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    var j = i;
    while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
    if (j == i) return null;
    if (j >= line.len or (line[j] != ' ' and line[j] != '\t')) return null;
    const sep = @min(j + 2, line.len);
    var k = j;
    while (k < sep and (line[k] == ' ' or line[k] == '\t')) k += 1;
    return .{ .digits = line[i..j], .stored_start = k };
}

/// The line bash stores for one line of `history` output: `line` after its history number and the whitespace that separates them, with every other byte kept, leading whitespace and a trailing `\r` included. `src/plugin.zig`'s `deleteHistoryText` matches this text byte for byte, so nothing past the number and its separator may go.
/// Bash prints the number in a five-column field followed by two spaces, so at most two whitespace bytes are dropped after the number and a command that begins with whitespace keeps it; a line with no history number, such as a further line of a command spanning several lines, comes back whole.
fn storedHistoryLine(line: []const u8) []const u8 {
    const prefix = historyPrefix(line) orelse return line;
    return line[prefix.stored_start..];
}

/// The text the picker shows for a stored entry: the entry with leading spaces and tabs and a trailing `\r` trimmed, which the screen cannot show and a prompt should not receive.
fn shownOf(stored: []const u8) []const u8 {
    var shown = stored;
    if (shown.len > 0 and shown[shown.len - 1] == '\r') shown = shown[0 .. shown.len - 1];
    var i: usize = 0;
    while (i < shown.len and (shown[i] == ' ' or shown[i] == '\t')) i += 1;
    return shown[i..];
}

/// One line of `history` output split into its history number, the line bash stores and the text the picker shows for it: `stored` comes from `storedHistoryLine` and `shown` from `shownOf`. `number` is set only when the line carries a `blank* digit+ (space|tab) text` prefix and its digits fit a `usize`; a line with no number, such as a further line of a command spanning several lines, has `number == null`.
const HistoryLine = struct {
    number: ?usize,
    stored: []const u8,
    shown: []const u8,
};

fn splitHistoryLine(line: []const u8) HistoryLine {
    const stored = storedHistoryLine(line);
    const number = if (historyPrefix(line)) |prefix| std.fmt.parseInt(usize, prefix.digits, 10) catch null else null;
    return .{ .number = number, .stored = stored, .shown = shownOf(stored) };
}

/// One line of `input` from `pos`: the maximal run between newlines, with a trailing newline ending the last line instead of starting an empty one, and `pos` moved past the newline that ended it.
const LineSpan = struct {
    start: usize,
    end: usize,
};

fn nextLine(input: []const u8, pos: *usize) ?LineSpan {
    if (pos.* >= input.len) return null;
    const start = pos.*;
    var end = start;
    while (end < input.len and input[end] != '\n') end += 1;
    pos.* = if (end < input.len) end + 1 else end;
    return .{ .start = start, .end = end };
}

/// The words of `query` are separated by spaces and empty tokens are dropped; this returns the next word from byte offset `at` and moves `at` past it, or null when no word remains. It is the one place the split lives, so `matchesQuery` and `markMatches` walk the query identically.
fn nextWord(query: []const u8, at: *usize) ?[]const u8 {
    while (at.* < query.len and query[at.*] == ' ') at.* += 1;
    if (at.* >= query.len) return null;
    const start = at.*;
    while (at.* < query.len and query[at.*] != ' ') at.* += 1;
    return query[start..at.*];
}

/// First byte offset at or after `from` where `word` occurs contiguously in `line`, comparing ASCII case-insensitively, or null when it does not occur. The search is greedy leftmost, so a word's run starts as early as it can and the next word starts after it ends, and `markMatches` highlights the same bytes `matchesQuery` matched.
fn findWord(line: []const u8, from: usize, word: []const u8) ?usize {
    if (word.len == 0) return from;
    if (from > line.len) return null;
    var i = from;
    while (i + word.len <= line.len) : (i += 1) {
        var k: usize = 0;
        while (k < word.len and std.ascii.toLower(line[i + k]) == std.ascii.toLower(word[k])) k += 1;
        if (k == word.len) return i;
    }
    return null;
}

/// A query is words separated by spaces, and `line` matches when every word occurs as one contiguous ASCII-case-insensitive run, each word starting at or after the end of the previous word's run so runs never overlap; an empty or all-space query matches every line. `markMatches` walks the same words with the same `findWord` rule, so a row highlights only bytes the matcher matched.
fn matchesQuery(line: []const u8, query: []const u8) bool {
    var at: usize = 0;
    var from: usize = 0;
    while (nextWord(query, &at)) |word| {
        const pos = findWord(line, from, word) orelse return false;
        from = pos + word.len;
    }
    return true;
}

/// Appends one finished entry to `candidates` unless its whole shown text is blank. `stored` is the entry's bytes from `stored_start` to `end`, newlines included, so a here-doc entry keeps its trailing newline and Delete hands bash the entry whole; `shown` is `shownOf(stored)` and keeps the entry's own newlines for matching and rendering.
fn appendCandidate(gpa: std.mem.Allocator, candidates: *std.ArrayList(Entry), input: []const u8, stored_start: usize, end: usize) !void {
    const stored = input[stored_start..end];
    const shown = shownOf(stored);
    if (isBlank(shown)) return;
    try candidates.append(gpa, .{ .text = shown, .stored = stored });
}

/// Splits `input` into history entries newest first, borrowing slices of `input`. Plain input, with no line carrying a history number, keeps one entry per non-blank line, newest first. Numbered input follows `history`'s print format, where a stored command spanning several lines prints as one numbered line followed by lines with no number: a numbered line starts an entry when no entry is open, the open entry has no number, or its number is the open entry's number plus one, and every other line, numbered or not, is a continuation whose bytes join the open entry with newlines, a fake number prefix kept raw. The consecutive-number check has two holes that the widget's full `HISTTIMEFORMAT= history` avoids: a continuation line whose fake number is exactly the previous number plus one splits the entry, and input whose numbers are not consecutive collapses into one entry. A blank line inside an entry stays in `stored`, which is what makes a here-doc entry's trailing newline survive, while an entry whose whole text is blank is dropped and blank lines before the first entry start none. The dedupe key is `stored`, the whole entry including its newlines, which is the delete payload `src/plugin.zig`'s `deleteHistoryText` matches byte for byte, so a multi-line entry and a line with leading whitespace or a trailing `\r` each keep their own row, and the newest occurrence wins. Both `text` and `stored` keep the entry's own newlines.
fn parseHistory(gpa: std.mem.Allocator, input: []const u8) ![]Entry {
    var list = std.ArrayList(Entry).empty;
    errdefer list.deinit(gpa);
    var seen = std.StringHashMap(void).init(gpa);
    defer seen.deinit();

    // Numbered input is any input with at least one line carrying a history number; plain input keeps the line-by-line walk below.
    var numbered = false;
    var scan: usize = 0;
    while (nextLine(input, &scan)) |span| {
        if (splitHistoryLine(input[span.start..span.end]).number != null) {
            numbered = true;
            break;
        }
    }

    if (!numbered) {
        // Walk newest line to oldest so the last occurrence of a duplicate wins. The key is the stored line rather than the rendered row text, so a line stored with leading whitespace or a trailing `\r` keeps its own row instead of hiding behind the row that renders the same: each row then corresponds to one stored value, and no row's deletion leaves another variant of its row text behind.
        var end = input.len;
        while (end > 0) {
            if (input[end - 1] == '\n') {
                end -= 1;
                continue;
            }
            var start = end;
            while (start > 0 and input[start - 1] != '\n') start -= 1;
            const line = splitHistoryLine(input[start..end]);
            end = start;
            if (isBlank(line.shown)) continue;
            if (seen.contains(line.stored)) continue;
            try seen.put(line.stored, {});
            try list.append(gpa, .{ .text = line.shown, .stored = line.stored });
        }
        return list.toOwnedSlice(gpa);
    }

    // Walk the numbered input forward, keeping the entry currently being built open: a numbered line starts a new entry only when no entry is open, the open one has no number, or its number is exactly one less, so a fake number inside an entry stays part of it.
    var candidates = std.ArrayList(Entry).empty;
    defer candidates.deinit(gpa);
    const OpenEntry = struct {
        stored_start: usize,
        end: usize,
        number: ?usize,
    };
    var open: ?OpenEntry = null;
    var pos: usize = 0;
    while (nextLine(input, &pos)) |span| {
        const hl = splitHistoryLine(input[span.start..span.end]);
        if (hl.number) |number| {
            const starts = if (open) |o| o.number == null or o.number.? + 1 == number else true;
            if (starts) {
                if (open) |o| try appendCandidate(gpa, &candidates, input, o.stored_start, o.end);
                open = .{ .stored_start = span.end - hl.stored.len, .end = span.end, .number = number };
            } else if (open) |*o| {
                o.end = span.end;
            }
        } else {
            if (open) |*o| {
                o.end = span.end;
            } else {
                open = .{ .stored_start = span.end - hl.stored.len, .end = span.end, .number = null };
            }
        }
    }
    if (open) |o| try appendCandidate(gpa, &candidates, input, o.stored_start, o.end);

    // The candidates are oldest first, so walk them in reverse: the newest copy of a duplicate wins and the result comes out newest first.
    var i = candidates.items.len;
    while (i > 0) {
        i -= 1;
        const entry = candidates.items[i];
        if (seen.contains(entry.stored)) continue;
        try seen.put(entry.stored, {});
        try list.append(gpa, entry);
    }
    return list.toOwnedSlice(gpa);
}

/// Matches come newest first: `parseHistory` already yields entries newest first, so entry order is recency order and no comparison or sort is needed.
fn computeMatches(gpa: std.mem.Allocator, entries: []const Entry, query: []const u8) ![]Match {
    var list = std.ArrayList(Match).empty;
    errdefer list.deinit(gpa);
    for (entries, 0..) |entry, i| {
        if (matchesQuery(entry.text, query)) try list.append(gpa, .{ .index = i });
    }
    return list.toOwnedSlice(gpa);
}

fn paint(styles: []Style, start: usize, end: usize, fg: Fg) void {
    var i = start;
    while (i < end and i < styles.len) : (i += 1) styles[i].fg = fg;
}

fn utf8SeqLen(s: []const u8, i: usize) usize {
    if (s[i] < 0x80) return 1;
    var n: usize = 1;
    while (n < 4 and i + n < s.len and (s[i + n] & 0xC0) == 0x80) n += 1;
    return n;
}

/// Whether the codepoint occupies two terminal columns: the East Asian Wide and Fullwidth blocks and the emoji planes. Zero-width forms are counted as one column, so the estimate may err wide, which the box's own wrapping and its disabled autowrap absorb.
fn isWideCodepoint(cp: u21) bool {
    return switch (cp) {
        0x1100...0x115f, 0x2e80...0x303e, 0x3041...0x33ff, 0x3400...0x4dbf, 0x4e00...0x9fff => true,
        0xa000...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe10...0xfe19, 0xfe30...0xfe6f => true,
        0xff00...0xff60, 0xffe0...0xffe6, 0x1f300...0x1f9ff, 0x1fa70...0x1faff, 0x20000...0x3fffd => true,
        else => false,
    };
}

/// Display columns of the UTF-8 character that starts at `s[i..]` and runs `len` bytes: two for a wide codepoint, one otherwise, and one for a sequence that decodes to nothing.
fn charCols(s: []const u8, i: usize, len: usize) usize {
    if (len == 1) return 1;
    const cp = std.unicode.utf8Decode(s[i..][0..len]) catch return 1;
    return if (isWideCodepoint(cp)) 2 else 1;
}

fn displayWidth(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = utf8SeqLen(s, i);
        n += charCols(s, i, len);
        i += len;
    }
    return n;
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

fn applySyntax(line: []const u8, styles: []Style) void {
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

/// Replaces control and bidi bytes with spaces: a valid UTF-8 character in a forbidden range, and any byte that starts no valid character and is a C0 control, DEL, or a raw 0x80-0x9F byte that an 8-bit terminal would read as a control such as CSI. The result keeps the byte length of `line`, so byte offsets into it still address the raw line, but a neutralised multi-byte character becomes several spaces and so gains display columns: code that measures what is drawn must measure the sanitised text.
fn sanitize(gpa: std.mem.Allocator, line: []const u8) ![]u8 {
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

/// Marks every byte of each query word's run in `styles`; a line that does not satisfy `matchesQuery` is marked not at all, so a later word failing never leaves earlier runs highlighted. The runs come from the same `nextWord` and `findWord` walk, so the highlight lands only on bytes the matcher matched.
fn markMatches(line: []const u8, query: []const u8, styles: []Style) void {
    if (!matchesQuery(line, query)) return;
    var at: usize = 0;
    var from: usize = 0;
    while (nextWord(query, &at)) |word| {
        const pos = findWord(line, from, word) orelse break;
        var i = pos;
        while (i < pos + word.len and i < styles.len) : (i += 1) {
            styles[i].bold = true;
            styles[i].underline = true;
        }
        from = pos + word.len;
    }
}

const RenderOptions = struct {
    query: []const u8 = "",
    selected: bool = false,
    /// Must be a prefix whose byte length is the display width it spends; `renderRow` budgets the row's width from that byte length.
    prefix: []const u8 = "",
    max_width: ?usize = null,
    start: usize = 0,
    end: ?usize = null,
};

fn renderRow(gpa: std.mem.Allocator, out: *std.ArrayList(u8), raw_line: []const u8, opts: RenderOptions) !void {
    const line = try sanitize(gpa, raw_line);
    defer gpa.free(line);

    const styles = try gpa.alloc(Style, line.len);
    defer gpa.free(styles);
    for (styles) |*s| s.* = .{};
    applySyntax(line, styles);

    if (opts.query.len > 0) markMatches(line, opts.query, styles);
    if (opts.selected) {
        for (styles) |*s| s.reverse = true;
    }

    var buf: [16]u8 = undefined;
    if (opts.prefix.len > 0) {
        try out.appendSlice(gpa, escapeStyle(.{ .reverse = opts.selected }, &buf));
        try out.appendSlice(gpa, opts.prefix);
    }

    const seg_start = @min(opts.start, line.len);
    var seg_end = @min(opts.end orelse line.len, line.len);
    if (seg_end < seg_start) seg_end = seg_start;

    var emit_end = seg_end;
    var show_ellipsis = false;
    if (opts.max_width) |mw| {
        const avail = if (mw > opts.prefix.len) mw - opts.prefix.len else 0;
        if (displayWidth(line[seg_start..seg_end]) > avail) {
            emit_end = seg_start + columnOffset(line[seg_start..seg_end], if (avail > 0) avail - 1 else 0);
            show_ellipsis = avail > 0;
        }
    }

    var cur: ?Style = null;
    var i: usize = seg_start;
    while (i < emit_end) {
        const seq_len = utf8SeqLen(line, i);
        var k: usize = 0;
        while (k < seq_len) : (k += 1) {
            const s = styles[i + k];
            const changed = if (cur) |c| !std.meta.eql(c, s) else true;
            if (changed) {
                try out.appendSlice(gpa, escapeStyle(s, &buf));
                cur = s;
            }
            try out.append(gpa, line[i + k]);
        }
        i += seq_len;
    }
    if (show_ellipsis) {
        const changed = if (cur) |c| !std.meta.eql(c, Style{}) else true;
        if (changed) try out.appendSlice(gpa, escapeStyle(.{}, &buf));
        try out.appendSlice(gpa, "…");
    }
    try out.appendSlice(gpa, escapeStyle(.{}, &buf));
}

/// Writes all of `bytes` to `fd`, treating a `write` that reports no progress as a failure, so a descriptor that accepts nothing cannot spin this loop forever. `emitChoice` rests on that: a payload is either written whole or reported as a cancel.
fn writeAll(fd: posix.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = posix.system.write(fd, bytes.ptr + off, bytes.len - off);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                // The raw syscall reports the byte count as a `usize`, so a successful write that made no progress is exactly zero.
                if (rc == 0) return error.WriteFailed;
                off += rc;
            },
            .INTR => {},
            else => return error.WriteFailed,
        }
    }
}

fn getWinsize(fd: posix.fd_t) posix.winsize {
    const fallback: posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    var ws: posix.winsize = fallback;
    const rc = posix.system.ioctl(fd, posix.T.IOCGWINSZ, @intFromPtr(&ws));
    if (posix.errno(rc) != .SUCCESS) return fallback;
    if (ws.row == 0 or ws.col == 0) return fallback;
    return ws;
}

/// Byte offset just past the first `max_cols` display columns of `text`, landing on a character boundary so a UTF-8 sequence is never split. A character wider than the whole budget yields 0, so a caller that must make progress advances by one character itself.
fn columnOffset(text: []const u8, max_cols: usize) usize {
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

const max_box_rows: usize = 10;

/// Decimal digits in `n`, at least 1, where `n` is a match count or a rank: a rank never exceeds the count, so every row of one frame spends the same columns on its rank and the ranks line up on their right edge whatever the window shows.
fn numberWidth(n: usize) usize {
    var width: usize = 1;
    var value = n;
    while (value >= 10) : (value /= 10) width += 1;
    return width;
}

/// Display columns a result row spends on its prefix — the selection marker, the rank right-aligned in `numberWidth` columns, and one space — for `n` given as either a match count or a rank.
fn prefixWidth(n: usize) usize {
    return numberWidth(n) + 2;
}

/// Bytes one row's prefix buffer needs, sized for the widest rank a `usize` can carry: a match list holds at most `std.math.maxInt(usize)` matches, so no frame's prefix is wider than `prefixWidth(std.math.maxInt(usize))` and the buffer cannot be overrun whatever the history's size.
const max_prefix_bytes: usize = prefixWidth(std.math.maxInt(usize));

/// Writes one result row's prefix into `buf` and returns its `width + 2` columns: `>` when `selected` is true and a space otherwise, then the 1-based `rank` right-aligned in `width` columns, then one space. A `null` rank writes `width + 2` spaces, blanking the marker as well as the rank field, which is what a wrapped continuation line of the selected row carries so the marker and the rank appear once per match. The prefix holds only a space, `>` and digits, so its byte length is the display width it spends. The caller's `width` is at least `numberWidth` of the rank it passes and its `buf` is at least `width + 2` bytes long; both preconditions are asserted in safe builds only.
fn rowPrefix(buf: []u8, width: usize, rank: ?usize, selected: bool) []const u8 {
    std.debug.assert(buf.len >= width + 2);
    @memset(buf[0 .. width + 2], ' ');
    var remaining = rank orelse return buf[0 .. width + 2];
    std.debug.assert(width >= numberWidth(remaining));
    buf[0] = if (selected) '>' else ' ';
    var i: usize = 1 + width;
    while (remaining > 0 and i > 1) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(remaining % 10));
        remaining /= 10;
    }
    return buf[0 .. width + 2];
}

/// Byte offsets where each wrapped display line of `text` ends, filling at most `width` display columns per line; a character wider than the whole width gets a line of its own. An empty text yields one empty segment.
fn wrapEnds(gpa: std.mem.Allocator, text: []const u8, width: usize) ![]usize {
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

const UiRow = struct {
    match: usize,
    start: usize,
    end: usize,
    selected: bool,
    clipped: bool,

    /// The 1-based absolute rank this row's prefix shows: the match's position in the newest-first match list on the match's first line, and `null` for a wrapped continuation line of the selected match, so the marker and the rank appear once per match.
    fn rank(r: UiRow) ?usize {
        if (r.start == 0) return r.match + 1;
        return null;
    }
};

/// Index of the first match in the window of `list_rows` rows the results box can show that includes selection `sel` among `n` matches, where the selected match's text wraps into `wrapped_rows` lines. The window aims to put the clamped selection `s = @min(sel, n - 1)` on its middle row `(list_rows - 1) / 2` and clamps at the first and last match; the selected block wins over the bottom clamp when it cannot fit at the end of the list, and a `sel` at or past `n` is a stale selection that gets the last match's window. An empty list or a zero `list_rows` yields 0.
fn windowTop(n: usize, sel: usize, wrapped_rows: usize, list_rows: usize) usize {
    if (n == 0 or list_rows == 0) return 0;
    const s = @min(sel, n - 1);
    const block_height = @min(wrapped_rows, list_rows);
    const mid_row = (list_rows - 1) / 2;
    // A selected block taller than the middle row's share of the window moves the target row up so the whole block still fits.
    const target_row = @min(mid_row, list_rows - block_height);
    const lo = (s + block_height) -| list_rows;
    const hi = @max(lo, n -| list_rows);
    return std.math.clamp(s -| target_row, lo, hi);
}

/// Lays out the visible result rows for a `cols`-wide terminal with `list_rows` result lines. The selected match soft-wraps at character boundaries into the columns left in the row after the `prefixWidth(matches.len)` columns its prefix spends; other matches occupy one truncated line. The window starts at the top `windowTop` picks, which aims to put the selected match on the window's middle row and clamps the window at the first and last match. When the selected match wraps to more lines than fit, its first `list_rows` visual lines are shown. Segments are measured on the sanitised text, because that is what the rows draw and sanitisation can widen a character.
/// The guarantee that a row stays within `cols` display columns holds only while `prefixWidth(matches.len) + 2 <= cols`: the content width must fit a two-column character, and `cols == prefixWidth(matches.len) + 1` already leaves it a single column.
/// Below that the content width is one column — `content_width` floors at one when `cols <= prefixWidth(matches.len)` — and at a one-column content width `wrapEnds` gives a wide character a line of its own while the selected row is drawn without a width cap, so the selected row draws wider than `cols`, overwriting the last columns rather than wrapping because autowrap is disabled, and can reach `prefixWidth(matches.len) + 2` columns.
/// A clipped row draws only its `prefixWidth(matches.len)` prefix columns when `cols <= prefixWidth(matches.len)`, because the cap leaves `renderRow` no content width; above that, `renderRow` truncates overflowing content and ends it with an ellipsis.
fn layoutRows(
    gpa: std.mem.Allocator,
    entries: []const Entry,
    matches: []const Match,
    sel: usize,
    cols: usize,
    list_rows: usize,
) ![]UiRow {
    if (matches.len == 0 or list_rows == 0) return gpa.alloc(UiRow, 0);
    const s = @min(sel, matches.len - 1);
    const content_width = if (cols > prefixWidth(matches.len)) cols - prefixWidth(matches.len) else 1;
    const shown = try sanitize(gpa, entries[matches[s].index].text);
    defer gpa.free(shown);
    const ends = try wrapEnds(gpa, shown, content_width);
    defer gpa.free(ends);

    const top = windowTop(matches.len, s, ends.len, list_rows);

    var rows = std.ArrayList(UiRow).empty;
    errdefer rows.deinit(gpa);
    var mi = top;
    while (mi < matches.len and rows.items.len < list_rows) : (mi += 1) {
        if (mi == s) {
            var start: usize = 0;
            for (ends) |end| {
                if (rows.items.len >= list_rows) break;
                try rows.append(gpa, .{ .match = mi, .start = start, .end = end, .selected = true, .clipped = false });
                start = end;
            }
        } else {
            try rows.append(gpa, .{ .match = mi, .start = 0, .end = entries[matches[mi].index].text.len, .selected = false, .clipped = true });
        }
    }
    return rows.toOwnedSlice(gpa);
}

/// The selection after Up or Down among `n` matches: it moves one match and clamps at the first and last, so a held arrow key stops at either end instead of wrapping. A `sel` at or past `n` is a stale selection that is clamped to the last match before the move, the way `windowTop` clamps it, so both directions start from the last match. An empty list has no selection to move.
fn moveSelection(sel: usize, n: usize, down: bool) usize {
    if (n == 0) return 0;
    const s = @min(sel, n - 1);
    if (down) return @min(s + 1, n - 1);
    return if (s == 0) 0 else s - 1;
}

const BoxGeometry = struct {
    cols: usize,
    box_rows: usize,
    list_rows: usize,
};

/// Geometry of the box: its usable width, all of its rows including the query line, and the result rows below that line. The box reserves its own rows below the prompt line, so the terminal's height only limits how tall it may be — `max_box_rows` rows, always leaving the prompt line above them on screen.
fn boxGeometry(rows: usize, cols: usize) BoxGeometry {
    const box_rows = @min(max_box_rows, @max(rows, 2) - 1);
    return .{ .cols = @max(cols, 8), .box_rows = box_rows, .list_rows = box_rows - 1 };
}

fn ttyBoxGeometry(tty: posix.fd_t) BoxGeometry {
    const ws = getWinsize(tty);
    return boxGeometry(ws.row, ws.col);
}

/// Appends a cursor-up move of `lines` rows. Zero emits nothing, because a terminal reads `CSI 0 A` as one row.
fn appendCursorUp(gpa: std.mem.Allocator, out: *std.ArrayList(u8), lines: usize) !void {
    if (lines == 0) return;
    var buf: [16]u8 = undefined;
    try out.appendSlice(gpa, try std.fmt.bufPrint(&buf, "\x1b[{d}A", .{lines}));
}

/// Appends the sequence that opens the box: the cursor is hidden, autowrap is turned off so a row a terminal draws wider than it was measured overwrites its own last column instead of wrapping onto a row the box never reserved, and `box_rows` line feeds create fresh rows below the prompt line, scrolling the screen when it is full rather than overwriting what is already there. The cursor ends on the box's last row in column 1, which is the anchor every later move is measured from.
fn appendBoxOpen(gpa: std.mem.Allocator, out: *std.ArrayList(u8), box_rows: usize) !void {
    try out.appendSlice(gpa, "\x1b[?25l\x1b[?7l");
    for (0..box_rows) |_| try out.appendSlice(gpa, "\r\n");
}

/// Appends the sequence that closes the box. From the box's last row it walks up to the box's first row and erases the reserved rows one at a time, so it never touches a row below the box; it then steps onto the prompt line above the box, where the shell redraws its prompt, and restores autowrap and the cursor.
fn appendBoxClose(gpa: std.mem.Allocator, out: *std.ArrayList(u8), box_rows: usize) !void {
    try out.appendSlice(gpa, "\x1b[0m\r");
    try appendCursorUp(gpa, out, box_rows - 1);
    for (0..box_rows) |i| {
        if (i > 0) try out.appendSlice(gpa, "\x1b[1B");
        try out.appendSlice(gpa, "\x1b[2K");
    }
    try appendCursorUp(gpa, out, box_rows);
    try out.appendSlice(gpa, "\r\x1b[?7h\x1b[?25h");
}

/// How `renderFrame` renders one laid-out row: the segment, the numbered `prefix` that `rowPrefix` built, and the width cap that clips a single-line match.
fn rowOptions(r: UiRow, query: []const u8, cols: usize, prefix: []const u8) RenderOptions {
    return .{
        .query = query,
        .selected = r.selected,
        .prefix = prefix,
        .max_width = if (r.clipped) cols else null,
        .start = r.start,
        .end = r.end,
    };
}

/// Renders one frame of the box into `out`, moving only relative to the cursor: it starts from the box's last row, walks the box's own rows with line feeds, clears each row before drawing it, and parks the cursor on the last row in column 1. No absolute row is addressed, so the frame lands in the reserved rows wherever the screen has scrolled to.
/// The query line shows the query.
fn renderFrame(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    geo: BoxGeometry,
    entries: []const Entry,
    matches: []const Match,
    query: []const u8,
    sel: usize,
) !void {
    const rows = try layoutRows(gpa, entries, matches, sel, geo.cols, geo.list_rows);
    defer gpa.free(rows);

    try out.appendSlice(gpa, "\r");
    try appendCursorUp(gpa, out, geo.box_rows - 1);
    try out.appendSlice(gpa, "\x1b[2K");

    const shown_query = try sanitize(gpa, query);
    defer gpa.free(shown_query);

    const prompt_label = "fuzzy history> ";
    const label_shown = @min(prompt_label.len, geo.cols);
    try out.appendSlice(gpa, "\x1b[0;1m");
    try out.appendSlice(gpa, prompt_label[0..label_shown]);
    try out.appendSlice(gpa, "\x1b[0m");
    // The label shares the query line, so a query wider than what is left drops its leading columns instead of wrapping.
    const remaining = geo.cols - label_shown;
    try out.appendSlice(gpa, shown_query[columnOffset(shown_query, displayWidth(shown_query) -| remaining)..]);
    try out.appendSlice(gpa, "\x1b[0m");

    const rank_width = numberWidth(matches.len);
    var j: usize = 0;
    while (j < geo.list_rows) : (j += 1) {
        try out.appendSlice(gpa, "\r\n\x1b[2K");
        if (j < rows.len) {
            const r = rows[j];
            var pbuf: [max_prefix_bytes]u8 = undefined;
            const prefix = rowPrefix(&pbuf, rank_width, r.rank(), r.selected);
            try renderRow(gpa, out, entries[matches[r.match].index].text, rowOptions(r, query, geo.cols, prefix));
        }
    }
    try out.appendSlice(gpa, "\r");
}

fn draw(
    gpa: std.mem.Allocator,
    tty: posix.fd_t,
    geo: BoxGeometry,
    entries: []const Entry,
    matches: []const Match,
    query: []const u8,
    sel: usize,
) !void {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try renderFrame(gpa, &out, geo, entries, matches, query, sel);
    try writeAll(tty, out.items);
}

/// Erases the rows the box reserved and leaves the cursor on the prompt line above them, so whatever was on screen before the picker opened stays there.
fn clearBox(gpa: std.mem.Allocator, tty: posix.fd_t, geo: BoxGeometry) void {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    appendBoxClose(gpa, &out, geo.box_rows) catch return;
    writeAll(tty, out.items) catch {};
}

/// Length of `query` after deleting one character, keeping a UTF-8 sequence whole.
fn backspaceLen(query: []const u8) usize {
    if (query.len == 0) return 0;
    var n = query.len - 1;
    while (n > 0 and (query[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

/// Length of `query` after deleting the last word, keeping a UTF-8 sequence whole. Spaces and tabs after the word go with it, so `git commit --amend -m wip` becomes `git commit --amend -m ` and the next call removes `-m`. An empty query, or one of spaces and tabs only, yields 0.
fn wordDeleteLen(query: []const u8) usize {
    var end = query.len;
    while (end > 0 and (query[end - 1] == ' ' or query[end - 1] == '\t')) end -= 1;
    while (end > 0 and query[end - 1] != ' ' and query[end - 1] != '\t') end -= 1;
    return end;
}

const Key = union(enum) {
    char: u8,
    backspace,
    delete_word,
    up,
    down,
    accept,
    cancel,
    delete,
    ignore,
    eof,
};

fn readByte(fd: posix.fd_t) !?u8 {
    var buf: [1]u8 = undefined;
    const n = try posix.read(fd, &buf);
    if (n == 0) return null;
    return buf[0];
}

fn pollReadable(fd: posix.fd_t, timeout_ms: i32) !bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const n = try posix.poll(&fds, timeout_ms);
    return n > 0;
}

/// CSI parameter strings that terminals send for Ctrl-Backspace or Alt-Backspace. Both the kitty keyboard protocol (`CSI key;mod u`) and xterm's `modifyOtherKeys` (`CSI 27;mod;key~`) report the deleted key as 3, 8 or 127 with the Ctrl (5) or Alt (3) modifier, so the table covers every combination of those keys and modifiers.
const word_delete_params = [_][]const u8{
    "3;5",
    "3;3",
    "8;5",
    "8;3",
    "127;5",
    "127;3",
    "27;5;3",
    "27;3;3",
    "27;5;8",
    "27;3;8",
    "27;5;127",
    "27;3;127",
};

/// A bare ESC cancels once no more bytes arrive within the timeout. ESC followed by an ordinary byte is an Alt-key sequence and is ignored, not treated as a cancel, except `ESC 0x7f` and `ESC 0x08`, which are Alt-Backspace.
/// `CSI 3 ~` is Delete: its parameter string is `3`, which no `word_delete_params` entry equals, so the modified Ctrl- and Alt-Backspace sequences stay word deletion.
/// `CSI 3 u` stays ignored: the kitty keyboard protocol's `u` form carries a codepoint, so it reports codepoint 3 and is no Delete report.
fn parseEscape(fd: posix.fd_t) !Key {
    if (!(try pollReadable(fd, 30))) return .cancel;
    const b = (try readByte(fd)) orelse return .cancel;
    if (b == 0x7f or b == 0x08) return .delete_word;
    if (b != '[' and b != 'O') return .ignore;
    var params: [16]u8 = undefined;
    var n: usize = 0;
    var final: u8 = 0;
    while (true) {
        if (!(try pollReadable(fd, 30))) return .ignore;
        const c = (try readByte(fd)) orelse return .ignore;
        if (c >= 0x40 and c <= 0x7e) {
            final = c;
            break;
        }
        if (c >= 0x30 and c <= 0x3f and n < params.len) {
            params[n] = c;
            n += 1;
        }
    }
    switch (final) {
        'A' => return .up,
        'B' => return .down,
        '~' => {
            if (std.mem.eql(u8, params[0..n], "3")) return .delete;
        },
        'u' => {},
        else => return .ignore,
    }
    for (word_delete_params) |p| {
        if (std.mem.eql(u8, params[0..n], p)) return .delete_word;
    }
    return .ignore;
}

fn readKey(fd: posix.fd_t) !Key {
    const b = (try readByte(fd)) orelse return .eof;
    switch (b) {
        0x03 => return .cancel,
        0x0d, 0x0a => return .accept,
        0x7f => return .backspace,
        0x08 => return .delete_word,
        0x1b => return parseEscape(fd),
        else => {
            if (b >= 0x20) return .{ .char = b };
            return .ignore;
        },
    }
}

/// Exit status 0: the shell puts the text written on stdout on the prompt as the selected command.
const exit_accept: u8 = 0;

/// Exit status 2: the shell leaves the prompt unchanged and deletes the text written on stdout from its history; whatever performs that deletion is outside this program.
const exit_delete: u8 = 2;

/// Exit status 1: the shell leaves the prompt unchanged; a cancel, a failure exit in `main` (an unreadable history, out of memory, an empty history, no `/dev/tty`, a terminal error) and a payload write that fails all exit with this code, so a partial payload is never taken for a command or a delete.
const exit_cancel: u8 = 1;

/// The outcome of a picker session: the text to accept onto the prompt, the stored history entry whose text the shell should delete, or a cancel with no text to act on.
const Choice = union(enum) {
    accept: []const u8,
    delete: []const u8,
    cancel,
};

/// The keys that close the picker with a payload: Enter accepts the selected match onto the prompt and Delete asks for it to be deleted. The set is closed, so no key that leaves the picker open is representable here.
const ClosingKey = enum { accept, delete };

/// The entry the selection `sel` points at, or null when no match is shown. A `sel` at or past `matches.len` is a stale selection that is clamped to the last match, the way `windowTop`, `moveSelection` and `layoutRows` clamp it, so no out-of-range index reaches the entry list.
fn selectedEntry(entries: []const Entry, matches: []const Match, sel: usize) ?Entry {
    if (matches.len == 0) return null;
    return entries[matches[@min(sel, matches.len - 1)].index];
}

/// The outcome `key` produces for the selected `entry`, and a cancel when no entry is selected, so neither key can act on a match that is not on screen.
/// Enter carries the entry's rendered text, the row text the prompt should receive; Delete carries the stored text bash holds for that entry, a multi-line entry whole with its newlines, because `src/plugin.zig`'s `deleteHistoryText` matches the text it is given byte for byte, so a rendering that drops leading whitespace, a trailing `\r` or a newline would leave that entry in place and could delete a different entry that stores the rendered text. `src/plugin.zig`'s `deleteHistoryText` states how the `delete` subcommand reports the outcome.
fn finishChoice(entry: ?Entry, key: ClosingKey) Choice {
    const e = entry orelse return .cancel;
    return switch (key) {
        .accept => .{ .accept = e.text },
        .delete => .{ .delete = e.stored },
    };
}

fn choiceExitCode(choice: Choice) u8 {
    return switch (choice) {
        .accept => exit_accept,
        .delete => exit_delete,
        .cancel => exit_cancel,
    };
}

/// Writes the payload `choice` calls for on `fd` — the selected text and a newline for accept and delete, nothing at all for cancel — and returns the exit status `choiceExitCode` names for that choice. A failed write returns `exit_cancel`, for the reason that constant's doc states.
fn emitChoice(fd: posix.fd_t, choice: Choice) u8 {
    const payload: ?[]const u8 = switch (choice) {
        .accept => |text| text,
        .delete => |text| text,
        .cancel => null,
    };
    if (payload) |text| {
        writeAll(fd, text) catch return exit_cancel;
        writeAll(fd, "\n") catch return exit_cancel;
    }
    return choiceExitCode(choice);
}

fn runInteractive(gpa: std.mem.Allocator, entries: []const Entry) !Choice {
    const tty = posix.openat(posix.AT.FDCWD, "/dev/tty", .{ .ACCMODE = .RDWR }, 0) catch return error.NoTerminal;
    const orig = posix.tcgetattr(tty) catch {
        _ = posix.system.close(tty);
        return error.NoTerminal;
    };
    var raw = orig;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.iflag.IXON = false;
    raw.iflag.ICRNL = false;
    raw.cc[@intCast(@backingInt(posix.V.MIN))] = 1;
    raw.cc[@intCast(@backingInt(posix.V.TIME))] = 0;
    posix.tcsetattr(tty, .FLUSH, raw) catch {
        _ = posix.system.close(tty);
        return error.NoTerminal;
    };

    const geo = ttyBoxGeometry(tty);

    defer {
        clearBox(gpa, tty, geo);
        posix.tcsetattr(tty, .FLUSH, orig) catch {};
        _ = posix.system.close(tty);
    }

    var open = std.ArrayList(u8).empty;
    defer open.deinit(gpa);
    try appendBoxOpen(gpa, &open, geo.box_rows);
    try writeAll(tty, open.items);

    var query = std.ArrayList(u8).empty;
    defer query.deinit(gpa);
    var matches = std.ArrayList(Match).empty;
    defer matches.deinit(gpa);
    var sel: usize = 0;
    var dirty_rank = true;
    var dirty_draw = true;

    while (true) {
        if (dirty_rank) {
            const fresh = try computeMatches(gpa, entries, query.items);
            defer gpa.free(fresh);
            matches.clearRetainingCapacity();
            try matches.appendSlice(gpa, fresh);
            sel = 0;
            dirty_rank = false;
            dirty_draw = true;
        }
        if (dirty_draw) {
            try draw(gpa, tty, geo, entries, matches.items, query.items, sel);
            dirty_draw = false;
        }

        const key = try readKey(tty);
        switch (key) {
            .eof, .cancel => return .cancel,
            .accept => return finishChoice(selectedEntry(entries, matches.items, sel), .accept),
            // Delete closes the picker at once with the selected entry's stored line; an empty match list cancels instead.
            .delete => return finishChoice(selectedEntry(entries, matches.items, sel), .delete),
            .char => |c| {
                try query.append(gpa, c);
                dirty_rank = true;
            },
            .backspace => {
                const n = backspaceLen(query.items);
                if (n < query.items.len) {
                    query.shrinkRetainingCapacity(n);
                    dirty_rank = true;
                }
            },
            .delete_word => {
                const n = wordDeleteLen(query.items);
                if (n < query.items.len) {
                    query.shrinkRetainingCapacity(n);
                    dirty_rank = true;
                }
            },
            .up => {
                const next = moveSelection(sel, matches.items.len, false);
                if (next != sel) {
                    sel = next;
                    dirty_draw = true;
                }
            },
            .down => {
                const next = moveSelection(sel, matches.items.len, true);
                if (next != sel) {
                    sel = next;
                    dirty_draw = true;
                }
            },
            .ignore => {},
        }
    }
}

const max_input_bytes: usize = 64 * 1024 * 1024;

/// Reads `fd` to end of file, refusing input larger than `max_bytes`.
fn readAllBounded(gpa: std.mem.Allocator, fd: posix.fd_t, max_bytes: usize) ![]u8 {
    var list = std.ArrayList(u8).empty;
    errdefer list.deinit(gpa);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = posix.read(fd, &buf) catch return error.ReadFailed;
        if (n == 0) break;
        if (n > max_bytes - list.items.len) return error.InputTooLarge;
        try list.appendSlice(gpa, buf[0..n]);
    }
    return list.toOwnedSlice(gpa);
}

/// A terminal on standard input carries no piped history, so it is refused instead of blocking.
fn readInput(gpa: std.mem.Allocator) ![]u8 {
    if (posix.tcgetattr(posix.STDIN_FILENO)) |_| {
        return error.IsTerminal;
    } else |_| {}

    return readAllBounded(gpa, posix.STDIN_FILENO, max_input_bytes);
}

pub fn main() !void {
    const gpa = std.heap.smp_allocator;

    const input = readInput(gpa) catch |err| {
        const msg = switch (err) {
            error.IsTerminal => "bash-fuzzy-history-search: no history on stdin; pipe history (e.g. history | bash-fuzzy-history-search)\n",
            else => "bash-fuzzy-history-search: cannot read history\n",
        };
        writeAll(posix.STDERR_FILENO, msg) catch {};
        std.process.exit(exit_cancel);
    };
    defer gpa.free(input);

    const entries = parseHistory(gpa, input) catch {
        writeAll(posix.STDERR_FILENO, "bash-fuzzy-history-search: out of memory\n") catch {};
        std.process.exit(exit_cancel);
    };
    defer gpa.free(entries);

    if (entries.len == 0) {
        writeAll(posix.STDERR_FILENO, "bash-fuzzy-history-search: history is empty\n") catch {};
        std.process.exit(exit_cancel);
    }

    const choice = runInteractive(gpa, entries) catch |err| {
        const msg = switch (err) {
            error.NoTerminal => "bash-fuzzy-history-search: cannot open /dev/tty; run this from a terminal\n",
            else => "bash-fuzzy-history-search: terminal error\n",
        };
        writeAll(posix.STDERR_FILENO, msg) catch {};
        std.process.exit(exit_cancel);
    };

    std.process.exit(emitChoice(posix.STDOUT_FILENO, choice));
}

test "a history line keeps its stored bytes while its row text is trimmed" {
    // The row text drops the number, the whitespace after it and a trailing carriage return, and the number is set only for a line whose prefix is stripped.
    try std.testing.expectEqualStrings("ls -la", splitHistoryLine("  123  ls -la").shown);
    try std.testing.expectEqual(@as(?usize, 123), splitHistoryLine("  123  ls -la").number);
    try std.testing.expectEqualStrings("ls", splitHistoryLine("42 ls").shown);
    try std.testing.expectEqual(@as(?usize, 42), splitHistoryLine("42 ls").number);
    try std.testing.expectEqualStrings("42", splitHistoryLine("42").shown);
    try std.testing.expectEqual(@as(?usize, null), splitHistoryLine("42").number);
    try std.testing.expectEqualStrings("echo 42", splitHistoryLine("echo 42").shown);
    try std.testing.expectEqual(@as(?usize, null), splitHistoryLine("echo 42").number);

    // The stored line drops only the number and bash's two-space separator, so a command that begins with whitespace or ends with a carriage return keeps it, while a tab in the separator's place goes too.
    try std.testing.expectEqualStrings("ls -la", splitHistoryLine("  123  ls -la").stored);
    try std.testing.expectEqualStrings("ls", splitHistoryLine("42 ls").stored);
    try std.testing.expectEqualStrings("42", splitHistoryLine("42").stored);
    try std.testing.expectEqualStrings("echo 42", splitHistoryLine("echo 42").stored);
    try std.testing.expectEqualStrings("  echo lead", splitHistoryLine("    1    echo lead").stored);
    try std.testing.expectEqual(@as(?usize, 1), splitHistoryLine("    1    echo lead").number);
    try std.testing.expectEqualStrings("echo lead", splitHistoryLine("    1    echo lead").shown);
    try std.testing.expectEqualStrings("echo cr\r", splitHistoryLine("    2  echo cr\r").stored);
    try std.testing.expectEqualStrings("echo cr", splitHistoryLine("    2  echo cr\r").shown);
    try std.testing.expectEqualStrings("tabbed", splitHistoryLine("  7\ttabbed").stored);
    try std.testing.expectEqual(@as(?usize, 7), splitHistoryLine("  7\ttabbed").number);

    // A digit run too large for a usize carries no number, so the line is treated as a continuation, while its prefix is still stripped from the stored line.
    const huge = splitHistoryLine("  999999999999999999999999999999  echo big");
    try std.testing.expectEqual(@as(?usize, null), huge.number);
    try std.testing.expectEqualStrings("echo big", huge.stored);
}

test "parse history dedupes keeping the most recent entry" {
    const input = "  1  ls\n  2  echo hi\n  3  ls\n  4  pwd\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("pwd", entries[0].text);
    try std.testing.expectEqualStrings("ls", entries[1].text);
    try std.testing.expectEqualStrings("echo hi", entries[2].text);
}

test "query words must each appear in order as one contiguous run" {
    // A word is a contiguous run: skipped letters no longer match, while the same letters typed as separate words do.
    try std.testing.expect(!matchesQuery("docker", "dckr"));
    try std.testing.expect(matchesQuery("docker", "d c k r"));
    try std.testing.expect(matchesQuery("apple", "appl"));

    // Words must appear in query order, each as a contiguous run of the line.
    try std.testing.expect(matchesQuery("apple pie", "apple pie"));
    try std.testing.expect(!matchesQuery("pie apple", "apple pie"));

    // Matching ignores ASCII case in both directions.
    try std.testing.expect(matchesQuery("APPLE", "apple"));
    try std.testing.expect(matchesQuery("apple", "APPLE"));

    // An empty or all-space query matches every line, and a word may not reuse the previous run's bytes.
    try std.testing.expect(matchesQuery("anything", ""));
    try std.testing.expect(matchesQuery("anything", "   "));
    try std.testing.expect(!matchesQuery("ab", "ab b"));
}

test "matches come newest first with no ranking" {
    const input = "apple\napple hello\nhello apple world\napp hello\nmany words before apple and after it\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);
    const matches = try computeMatches(std.testing.allocator, entries, "apple");
    defer std.testing.allocator.free(matches);

    // Newest first: the order equals entry order even though the newest match is the longest and has the word later in its line, and "app hello" is absent because "apple" is one run.
    const expected = [_][]const u8{ "many words before apple and after it", "hello apple world", "apple hello", "apple" };
    try std.testing.expectEqual(expected.len, matches.len);
    for (expected, matches) |want, m| {
        try std.testing.expectEqualStrings(want, entries[m.index].text);
    }
    for (matches) |m| {
        try std.testing.expect(!std.mem.eql(u8, entries[m.index].text, "app hello"));
    }
}

test "matching is always case-insensitive" {
    const input = "APPLE PIE\napple pie\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);

    // Both entries come back for the lowercase query, newest first, with no case-sensitive-first pass.
    const matches = try computeMatches(std.testing.allocator, entries, "apple");
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqualStrings("apple pie", entries[matches[0].index].text);
    try std.testing.expectEqualStrings("APPLE PIE", entries[matches[1].index].text);

    // The uppercase query matches both entries too.
    const upper = try computeMatches(std.testing.allocator, entries, "APPLE");
    defer std.testing.allocator.free(upper);
    try std.testing.expectEqual(@as(usize, 2), upper.len);
    try std.testing.expectEqualStrings("apple pie", entries[upper[0].index].text);
    try std.testing.expectEqualStrings("APPLE PIE", entries[upper[1].index].text);
}

test "a multi-line entry is one entry built from its continuation lines" {
    const input = "    1  echo one\n    2  echo start\ncontinued here\n    3  pwd\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("pwd", entries[0].text);
    try std.testing.expectEqualStrings("echo start\ncontinued here", entries[1].text);
    try std.testing.expectEqualStrings("echo start\ncontinued here", entries[1].stored);
    try std.testing.expectEqualStrings("echo one", entries[2].text);
}

test "a fake numbered continuation does not start an entry and the next real number does" {
    const input = "    6  ls\n    7  echo one\n    9  echo fake\necho three\n    8  pwd\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);

    // The fake 9 joins entry 7 raw, prefix included, and leaves entry 7's number alone, so the real 8 still starts its own entry.
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("pwd", entries[0].text);
    try std.testing.expectEqualStrings("echo one\n    9  echo fake\necho three", entries[1].text);
    try std.testing.expectEqualStrings("echo one\n    9  echo fake\necho three", entries[1].stored);
    try std.testing.expectEqualStrings("ls", entries[2].text);
}

test "a blank line inside an entry is kept and plain input still drops blanks" {
    const numbered = try parseHistory(std.testing.allocator, "    1  echo a\n\n    2  pwd\n");
    defer std.testing.allocator.free(numbered);
    try std.testing.expectEqual(@as(usize, 2), numbered.len);
    try std.testing.expectEqualStrings("pwd", numbered[0].text);
    // The blank line after entry 1 is its trailing newline, so the entry keeps it and Delete removes it whole.
    try std.testing.expectEqualStrings("echo a\n", numbered[1].text);
    try std.testing.expectEqualStrings("echo a\n", numbered[1].stored);

    const plain = try parseHistory(std.testing.allocator, "a\n\nb\n");
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqual(@as(usize, 2), plain.len);
    try std.testing.expectEqualStrings("b", plain[0].text);
    try std.testing.expectEqualStrings("a", plain[1].text);
}

test "a here-doc entry keeps its trailing newline" {
    const input = "    5  cat <<EOF\nhi\nEOF\n\n    6  next\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("next", entries[0].text);
    try std.testing.expectEqualStrings("cat <<EOF\nhi\nEOF\n", entries[1].stored);
    try std.testing.expectEqualStrings("cat <<EOF\nhi\nEOF\n", entries[1].text);

    // The same input ending right after the here-doc's blank line keeps the same stored text.
    const ending = try parseHistory(std.testing.allocator, "    5  cat <<EOF\nhi\nEOF\n\n");
    defer std.testing.allocator.free(ending);
    try std.testing.expectEqual(@as(usize, 1), ending.len);
    try std.testing.expectEqualStrings("cat <<EOF\nhi\nEOF\n", ending[0].stored);
}

test "duplicate multi-line entries dedupe keeping the newest" {
    const input = "    1  echo a\necho b\n    2  ls\n    3  echo a\necho b\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("echo a\necho b", entries[0].text);
    try std.testing.expectEqualStrings("ls", entries[1].text);
}

test "syntax and match highlighting escape runs" {
    const gpa = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);

    try renderRow(gpa, &out, "echo \"hi $USER\" # x", .{});
    try std.testing.expectEqualStrings(
        "\x1b[0;1;32mecho\x1b[0m \x1b[0;33m\"hi \x1b[0;36m$USER\x1b[0;33m\"\x1b[0m \x1b[0;90m# x\x1b[0m",
        out.items,
    );

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "ls hi", .{ .query = "hi" });
    try std.testing.expectEqualStrings(
        "\x1b[0;1;32mls\x1b[0m \x1b[0;1;4mhi\x1b[0m",
        out.items,
    );

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "echo hi", .{ .query = "hi" });
    try std.testing.expectEqualStrings(
        "\x1b[0;1;32mecho\x1b[0m \x1b[0;1;4mhi\x1b[0m",
        out.items,
    );

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "ls -la | grep 'foo' && $HOME", .{});
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[0;34m-la") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[0;35m|") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[0;33m'foo'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[0;36m$HOME") != null);
}

test "render truncates with an ellipsis and strips control bytes" {
    const gpa = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);

    try renderRow(gpa, &out, "ls hello world", .{ .max_width = 5 });
    try std.testing.expectEqualStrings("\x1b[0;1;32mls\x1b[0m h…\x1b[0m", out.items);

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "ls hello", .{ .max_width = 9 });
    try std.testing.expectEqualStrings("\x1b[0;1;32mls\x1b[0m hello\x1b[0m", out.items);

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "ls \x1b[31mred", .{});
    try std.testing.expect(std.mem.indexOf(u8, out.items, "  [31mred") != null);

    // Truncation budgets the sanitised width, so a bidi override that widens to two columns still fits the cap.
    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "\xe2\x80\xae\xe2\x80\xae\xe2\x80\xae", .{ .max_width = 5 });
    try std.testing.expect(renderedWidth(out.items) <= 5);
    try std.testing.expect(std.mem.endsWith(u8, out.items, "…\x1b[0m"));
}

test "a multi-line entry renders on one row with a space for its newline" {
    const gpa = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);

    // sanitize turns the newline into one space, so the entry is one row and the newline never reaches the box.
    try renderRow(gpa, &out, "echo one\necho two", .{});
    try std.testing.expect(std.mem.indexOf(u8, out.items, "one echo two") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.items, '\n') == null);
    try std.testing.expectEqual(displayWidth("echo one echo two"), renderedWidth(out.items));

    const input = "    1  echo one\n    2  echo one\necho two\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "two");
    defer gpa.free(matches);
    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqualStrings("echo one\necho two", entries[matches[0].index].text);

    const geo = boxGeometry(12, 40);
    out.clearRetainingCapacity();
    try renderFrame(gpa, &out, geo, entries, matches, "two", 0);
    try std.testing.expectEqual(@as(usize, geo.box_rows - 1), std.mem.count(u8, out.items, "\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "one echo ") != null);

    const rows = try layoutRows(gpa, entries, matches, 0, geo.cols, geo.list_rows);
    defer gpa.free(rows);
    try expectRowsFitColumns(gpa, entries, matches, rows, geo.cols, "two");
}

/// Display columns of `rendered`, a row with SGR escape sequences removed.
fn renderedWidth(rendered: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < rendered.len) {
        if (rendered[i] == 0x1b and i + 1 < rendered.len and rendered[i + 1] == '[') {
            i += 2;
            while (i < rendered.len and rendered[i] != 'm') i += 1;
            i += 1;
            continue;
        }
        const len = utf8SeqLen(rendered, i);
        n += charCols(rendered, i, len);
        i += len;
    }
    return n;
}

/// Renders each laid-out row the way `renderFrame` does, with the rank prefix `rowPrefix` builds for that row and the query the frame was drawn with, and asserts each one stays within `cols` display columns.
fn expectRowsFitColumns(gpa: std.mem.Allocator, entries: []const Entry, matches: []const Match, rows: []const UiRow, cols: usize, query: []const u8) !void {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    var pbuf: [max_prefix_bytes]u8 = undefined;
    const rank_width = numberWidth(matches.len);
    for (rows) |r| {
        out.clearRetainingCapacity();
        const prefix = rowPrefix(&pbuf, rank_width, r.rank(), r.selected);
        try renderRow(gpa, &out, entries[matches[r.match].index].text, rowOptions(r, query, cols, prefix));
        try std.testing.expect(renderedWidth(out.items) <= cols);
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

test "wrapping measures the sanitised text so rows stay within the box" {
    const gpa = std.testing.allocator;
    const input = "\xc2\x9b\xc2\x9b\xc2\x9b\xc2\x9b\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "");
    defer gpa.free(matches);
    try std.testing.expectEqual(@as(usize, 1), matches.len);

    // Four C1 controls are four characters raw but eight spaces once sanitised, so a 6-column box leaves three content columns after the prefix and needs three lines.
    const cols: usize = 6;
    const rows = try layoutRows(gpa, entries, matches, 0, cols, 4);
    defer gpa.free(rows);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqual(@as(usize, 3), rows[0].end);
    try std.testing.expectEqual(@as(usize, 6), rows[1].end);
    try std.testing.expectEqual(@as(usize, 8), rows[2].end);

    try expectRowsFitColumns(gpa, entries, matches, rows, cols, "");
}

test "reading input refuses more than the byte cap" {
    const gpa = std.testing.allocator;

    var over: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&over)) != .SUCCESS) return error.PipeFailed;
    defer _ = posix.system.close(over[0]);
    try writeAll(over[1], "01234567");
    _ = posix.system.close(over[1]);
    try std.testing.expectError(error.InputTooLarge, readAllBounded(gpa, over[0], 4));

    var exact: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&exact)) != .SUCCESS) return error.PipeFailed;
    defer _ = posix.system.close(exact[0]);
    try writeAll(exact[1], "0123");
    _ = posix.system.close(exact[1]);
    const ok = try readAllBounded(gpa, exact[0], 4);
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("0123", ok);
}

test "highlighting carries across wrapped segments" {
    const gpa = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);

    // Query "ec wo" matches the command's "ec" (indices 0 and 1) and its "wo" (indices 11 and 12).
    try renderRow(gpa, &out, "echo hello world", .{ .query = "ec wo", .start = 0, .end = 8 });
    try std.testing.expectEqualStrings(
        "\x1b[0;1;4;32mec\x1b[0;1;32mho\x1b[0m hel\x1b[0m",
        out.items,
    );

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "echo hello world", .{ .query = "ec wo", .start = 8, .end = 16 });
    try std.testing.expectEqualStrings("\x1b[0mlo \x1b[0;1;4mwo\x1b[0mrld\x1b[0m", out.items);

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "abcabc", .{ .selected = true, .start = 3, .end = 6, .prefix = "  " });
    try std.testing.expectEqualStrings("\x1b[0;7m  \x1b[0;1;7;32mabc\x1b[0m", out.items);

    // An inverted segment renders as an empty segment instead of panicking.
    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "abc", .{ .start = 2, .end = 1 });
    try std.testing.expectEqualStrings("\x1b[0m", out.items);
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

test "the window anchors the selection at the middle and clamps at both ends" {
    try std.testing.expectEqual(@as(usize, 0), windowTop(0, 0, 1, 9));
    try std.testing.expectEqual(@as(usize, 0), windowTop(5, 2, 1, 0));
    try std.testing.expectEqual(@as(usize, 0), windowTop(5, 4, 3, 0));

    try std.testing.expectEqual(@as(usize, 0), windowTop(4, 3, 1, 9));

    try std.testing.expectEqual(@as(usize, 0), windowTop(9, 0, 1, 9));
    try std.testing.expectEqual(@as(usize, 0), windowTop(9, 8, 1, 9));

    // The selection aims for the window's middle row, its 5th row of 10, so rank 6 is the first that scrolls.
    try std.testing.expectEqual(@as(usize, 0), windowTop(20, 0, 1, 10));
    try std.testing.expectEqual(@as(usize, 1), windowTop(20, 5, 1, 10));
    try std.testing.expectEqual(@as(usize, 2), windowTop(20, 6, 1, 10));

    try std.testing.expectEqual(@as(usize, 5), windowTop(15, 9, 1, 10));
    try std.testing.expectEqual(@as(usize, 5), windowTop(15, 10, 1, 10));
    try std.testing.expectEqual(@as(usize, 5), windowTop(15, 14, 1, 10));

    try std.testing.expectEqual(@as(usize, 5), windowTop(15, 20, 1, 10));
    try std.testing.expectEqual(@as(usize, 10), windowTop(20, 99, 1, 10));

    // The box's list height is at most max_box_rows - 1, so these assertions pass list_rows 9.
    try std.testing.expectEqual(@as(usize, 5), windowTop(15, 9, 1, 9));
    try std.testing.expectEqual(@as(usize, 6), windowTop(15, 14, 1, 9));

    // A wrapped selection at the end of the list wins over the bottom clamp so the whole block stays visible.
    try std.testing.expectEqual(@as(usize, 8), windowTop(15, 14, 3, 9));

    for (1..26) |n| {
        for (1..11) |list_rows| {
            for (1..list_rows + 1) |wrapped| {
                for (0..n) |s| {
                    const top = windowTop(n, s, wrapped, list_rows);
                    try std.testing.expect(top <= s);
                    try std.testing.expect((s - top) + @min(wrapped, list_rows) <= list_rows);
                    // The window fills every row it has and leaves none blank past the last match, unless a wrapped selection at the end of the list cannot fit.
                    if (n >= list_rows and s + @min(wrapped, list_rows) <= n) {
                        try std.testing.expect(top + list_rows <= n);
                    }
                }
            }
        }
    }
}

test "layout wraps only the selected row and scrolls it into view" {
    const gpa = std.testing.allocator;
    const input = "short\n0123456789abcdefghij\nother\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "");
    defer gpa.free(matches);
    // Newest first: matches[0]="other", matches[1]=long line, matches[2]="short".

    // cols 12 leaves 9 columns of content after the prefix; the 20-char line wraps into three lines, two of which fit.
    const rows1 = try layoutRows(gpa, entries, matches, 1, 12, 2);
    defer gpa.free(rows1);
    try std.testing.expectEqual(@as(usize, 2), rows1.len);
    try std.testing.expectEqual(@as(usize, 1), rows1[0].match);
    try std.testing.expectEqual(@as(usize, 0), rows1[0].start);
    try std.testing.expectEqual(@as(usize, 9), rows1[0].end);
    try std.testing.expect(rows1[0].selected);
    try std.testing.expectEqual(@as(usize, 9), rows1[1].start);
    try std.testing.expectEqual(@as(usize, 18), rows1[1].end);
    try std.testing.expect(rows1[1].selected);

    try std.testing.expectEqual(@as(?usize, 2), rows1[0].rank());
    try std.testing.expectEqual(@as(?usize, null), rows1[1].rank());

    // Selecting the last row scrolls down just enough to fit it after the long entry.
    const rows2 = try layoutRows(gpa, entries, matches, 2, 12, 2);
    defer gpa.free(rows2);
    try std.testing.expectEqual(@as(usize, 2), rows2.len);
    try std.testing.expect(!rows2[0].selected);
    try std.testing.expectEqual(@as(usize, 1), rows2[0].match);
    try std.testing.expect(rows2[0].clipped);
    try std.testing.expectEqual(@as(usize, 2), rows2[1].match);
    try std.testing.expect(rows2[1].selected);
    try std.testing.expect(!rows2[1].clipped);

    // A selected row taller than the list shows its first lines only: at cols 6 the content is 3 columns wide.
    const rows3 = try layoutRows(gpa, entries, matches, 1, 6, 2);
    defer gpa.free(rows3);
    try std.testing.expectEqual(@as(usize, 2), rows3.len);
    try std.testing.expectEqual(@as(usize, 1), rows3[0].match);
    try std.testing.expectEqual(@as(usize, 3), rows3[0].end);
    try std.testing.expectEqual(@as(usize, 6), rows3[1].end);

    const empty_matches = try computeMatches(gpa, entries, "zzz");
    defer gpa.free(empty_matches);
    const rows4 = try layoutRows(gpa, entries, empty_matches, 0, 12, 9);
    defer gpa.free(rows4);
    try std.testing.expectEqual(@as(usize, 0), rows4.len);
}

test "the visible window follows the selection, scrolls to the ends, and shows short lists whole" {
    const gpa = std.testing.allocator;
    const cols: usize = 40;

    // Fifteen single-line entries at the box's tallest list height.
    const input = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\nn\no\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "");
    defer gpa.free(matches);
    try std.testing.expectEqual(@as(usize, 15), matches.len);

    const first = try layoutRows(gpa, entries, matches, 0, cols, 9);
    defer gpa.free(first);
    try std.testing.expectEqual(@as(usize, 9), first.len);
    try std.testing.expectEqual(@as(usize, 0), first[0].match);
    try std.testing.expectEqual(@as(usize, 8), first[8].match);

    // Rank 10 sits on the window's middle row, so the window starts at rank 6, the match at index 5.
    const middle = try layoutRows(gpa, entries, matches, 9, cols, 9);
    defer gpa.free(middle);
    try std.testing.expectEqual(@as(usize, 9), middle.len);
    try std.testing.expectEqual(@as(usize, 5), middle[0].match);

    const last = try layoutRows(gpa, entries, matches, 14, cols, 9);
    defer gpa.free(last);
    try std.testing.expectEqual(@as(usize, 9), last.len);
    try std.testing.expectEqual(@as(usize, 6), last[0].match);
    try std.testing.expectEqual(@as(usize, 14), last[8].match);

    const four = try parseHistory(gpa, "a\nb\nc\nd\n");
    defer gpa.free(four);
    const four_matches = try computeMatches(gpa, four, "");
    defer gpa.free(four_matches);
    const short = try layoutRows(gpa, four, four_matches, 3, cols, 9);
    defer gpa.free(short);
    try std.testing.expectEqual(@as(usize, 4), short.len);
    try std.testing.expectEqual(@as(usize, 0), short[0].match);

    const nine = try parseHistory(gpa, "a\nb\nc\nd\ne\nf\ng\nh\ni\n");
    defer gpa.free(nine);
    const nine_matches = try computeMatches(gpa, nine, "");
    defer gpa.free(nine_matches);
    const exact = try layoutRows(gpa, nine, nine_matches, 8, cols, 9);
    defer gpa.free(exact);
    try std.testing.expectEqual(@as(usize, 9), exact.len);
    try std.testing.expectEqual(@as(usize, 0), exact[0].match);

    const none = try computeMatches(gpa, entries, "zzz");
    defer gpa.free(none);
    const empty = try layoutRows(gpa, entries, none, 0, cols, 9);
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "a box with no result rows lays out nothing and draws only its query line" {
    const gpa = std.testing.allocator;
    const entries = try parseHistory(gpa, "short\nother\n");
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "");
    defer gpa.free(matches);

    // A two-row terminal leaves the box its own row and no result row at all.
    const geo = boxGeometry(2, 40);
    try std.testing.expectEqual(@as(usize, 0), geo.list_rows);

    const rows = try layoutRows(gpa, entries, matches, 1, geo.cols, geo.list_rows);
    defer gpa.free(rows);
    try std.testing.expectEqual(@as(usize, 0), rows.len);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try renderFrame(gpa, &out, geo, entries, matches, "sh", 1);

    try std.testing.expect(!hasAbsoluteRow(out.items));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[0msh\x1b[0m") != null);
    // Only the box's own row is cleared: no result row is drawn and no line feed is emitted for one.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "\x1b[2K"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.items, "\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\r"));
}

test "a search with no matches draws no result row and clears every box row" {
    const gpa = std.testing.allocator;
    const entries = try parseHistory(gpa, "ls\npwd\n");
    defer gpa.free(entries);
    const none = try computeMatches(gpa, entries, "zzz");
    defer gpa.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const geo = boxGeometry(12, 40);
    const rows = try layoutRows(gpa, entries, none, 0, geo.cols, geo.list_rows);
    defer gpa.free(rows);
    try std.testing.expectEqual(@as(usize, 0), rows.len);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try renderFrame(gpa, &out, geo, entries, none, "zzz", 0);

    try std.testing.expect(!hasAbsoluteRow(out.items));
    // Nothing follows the query line but the clears of the box's own rows.
    var tail = std.ArrayList(u8).empty;
    defer tail.deinit(gpa);
    for (0..geo.list_rows) |_| try tail.appendSlice(gpa, "\r\n\x1b[2K");
    try tail.append(gpa, '\r');
    try std.testing.expect(std.mem.endsWith(u8, out.items, tail.items));
}

test "a wrapped selection exactly as tall as the window at the end of the list fills it with its own lines" {
    const gpa = std.testing.allocator;
    const input = "0123456789abcdefghijklmnopqrstuvwxyz\na\nb\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "");
    defer gpa.free(matches);
    try std.testing.expectEqual(@as(usize, 3), matches.len);
    // The oldest line is the last match, so the tall entry sits at the end of the list.
    try std.testing.expectEqualStrings("0123456789abcdefghijklmnopqrstuvwxyz", entries[matches[2].index].text);

    // Twelve columns leave nine of content after the prefix, so the thirty-six-column entry is four lines for the four the box has.
    const geo = boxGeometry(6, 12);
    try std.testing.expectEqual(@as(usize, 4), geo.list_rows);
    const rows = try layoutRows(gpa, entries, matches, 2, geo.cols, geo.list_rows);
    defer gpa.free(rows);
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    for (rows) |r| {
        try std.testing.expectEqual(@as(usize, 2), r.match);
        try std.testing.expect(r.selected);
    }
    try std.testing.expectEqual(@as(usize, 0), rows[0].start);
    try std.testing.expectEqual(@as(usize, 27), rows[3].start);
    try std.testing.expectEqual(@as(usize, 36), rows[3].end);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try renderFrame(gpa, &out, geo, entries, matches, "", 2);

    try std.testing.expect(!hasAbsoluteRow(out.items));
    // The rank 3 marker and both the first and the last segment reach the frame, so the window has no blank row.
    try std.testing.expect(std.mem.indexOf(u8, out.items, ">3 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "012345678") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "rstuvwxyz") != null);
    try std.testing.expect(!std.mem.endsWith(u8, out.items, "\x1b[2K\r"));
}

test "a one-row window shows only the selected row of a wrapped selection" {
    const gpa = std.testing.allocator;
    const input = "0123456789abcdefghij\nshort\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "");
    defer gpa.free(matches);
    // Newest first, so the long line is the last match and has to fit in the window's only row.
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqualStrings("0123456789abcdefghij", entries[matches[1].index].text);

    // Twelve columns leave nine of content after the prefix, so the twenty-column line wraps into three lines for the single row the box has.
    const geo = boxGeometry(3, 12);
    try std.testing.expectEqual(@as(usize, 1), geo.list_rows);
    const rows = try layoutRows(gpa, entries, matches, 1, geo.cols, geo.list_rows);
    defer gpa.free(rows);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqual(@as(usize, 1), rows[0].match);
    try std.testing.expect(rows[0].selected);
    try std.testing.expectEqual(@as(usize, 0), rows[0].start);
    try std.testing.expectEqual(@as(usize, 9), rows[0].end);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try renderFrame(gpa, &out, geo, entries, matches, "", 1);

    try std.testing.expect(!hasAbsoluteRow(out.items));
    // The one row below the query line is the selected match's first segment, so the reserved row is filled and not left blank.
    try std.testing.expect(std.mem.indexOf(u8, out.items, ">2 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "012345678") != null);
    try std.testing.expect(!std.mem.endsWith(u8, out.items, "\x1b[2K\r"));
    try std.testing.expectEqual(@as(usize, geo.list_rows), std.mem.count(u8, out.items, "\r\n"));
}

test "each row carries its rank" {
    const gpa = std.testing.allocator;

    try std.testing.expectEqual(@as(usize, 1), numberWidth(0));
    try std.testing.expectEqual(@as(usize, 1), numberWidth(9));
    try std.testing.expectEqual(@as(usize, 2), numberWidth(10));
    try std.testing.expectEqual(@as(usize, 3), numberWidth(100));

    var buf: [max_prefix_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("> 1 ", rowPrefix(&buf, 2, 1, true));
    try std.testing.expectEqualStrings(">10 ", rowPrefix(&buf, 2, 10, true));

    // The buffer is sized for the widest rank a usize can carry, so the longest possible number fits in it.
    const widest_rank = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(usize, max_prefix_bytes), rowPrefix(&buf, numberWidth(widest_rank), widest_rank, true).len);
    try std.testing.expectEqualStrings(" 10 ", rowPrefix(&buf, 2, 10, false));
    // A wrapped continuation line has no rank, so it blanks the marker and the number but keeps the field's width.
    try std.testing.expectEqualStrings("    ", rowPrefix(&buf, 2, null, true));

    // Twelve results with the last one selected: the window shows ranks 4 to 12, which stay absolute ranks rather than row positions.
    const input = "ls\npwd\necho a\necho b\necho c\necho d\necho e\necho f\necho g\necho h\necho i\necho j\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "");
    defer gpa.free(matches);
    try std.testing.expectEqual(@as(usize, 12), matches.len);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    const geo = boxGeometry(12, 40);
    try renderFrame(gpa, &out, geo, entries, matches, "", 11);

    try std.testing.expect(std.mem.indexOf(u8, out.items, " 4 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, " 10 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, " 11 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ">12 ") != null);
}

test "prefix width covers the marker, the rank field, and a space" {
    try std.testing.expectEqual(@as(usize, 3), prefixWidth(0));
    try std.testing.expectEqual(@as(usize, 3), prefixWidth(9));
    try std.testing.expectEqual(@as(usize, 4), prefixWidth(10));
    try std.testing.expectEqual(@as(usize, 5), prefixWidth(100));
}

test "selection clamps at the first and last match" {
    try std.testing.expectEqual(@as(usize, 1), moveSelection(0, 3, true));
    try std.testing.expectEqual(@as(usize, 2), moveSelection(1, 3, true));
    try std.testing.expectEqual(@as(usize, 2), moveSelection(2, 3, true));

    try std.testing.expectEqual(@as(usize, 1), moveSelection(2, 3, false));
    try std.testing.expectEqual(@as(usize, 0), moveSelection(1, 3, false));
    try std.testing.expectEqual(@as(usize, 0), moveSelection(0, 3, false));

    try std.testing.expectEqual(@as(usize, 0), moveSelection(0, 0, true));
    try std.testing.expectEqual(@as(usize, 0), moveSelection(0, 0, false));

    // A stale selection past the end is clamped to the last match before the move, so down stays there and up steps to the match before it.
    try std.testing.expectEqual(@as(usize, 2), moveSelection(5, 3, true));
    try std.testing.expectEqual(@as(usize, 1), moveSelection(5, 3, false));
}

fn expectKey(want: Key, got: Key) !void {
    try std.testing.expect(std.meta.eql(want, got));
}

/// A pipe opened for a test, with both ends open until `closeTestPipe` or `closePipeWriteEnd` closes them.
const TestPipe = struct {
    read_fd: posix.fd_t,
    write_fd: posix.fd_t,
    write_open: bool = true,
};

/// Opens a pipe for a test and returns its read and write ends; the caller closes them with `closeTestPipe`.
fn openTestPipe() !TestPipe {
    var fds: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&fds)) != .SUCCESS) return error.PipeFailed;
    return .{ .read_fd = fds[0], .write_fd = fds[1] };
}

/// Closes `pipe`'s write end if it is still open, so a reader on the read end sees end-of-file.
fn closePipeWriteEnd(pipe: *TestPipe) void {
    if (!pipe.write_open) return;
    _ = posix.system.close(pipe.write_fd);
    pipe.write_open = false;
}

/// Closes both ends of `pipe`, leaving an already-closed write end alone.
fn closeTestPipe(pipe: *TestPipe) void {
    _ = posix.system.close(pipe.read_fd);
    closePipeWriteEnd(pipe);
}

/// Feeds `bytes` to a pipe and reads one key per slot of `keys` back through `readKey`, leaving the write end open so a trailing ESC runs into the read timeout exactly as it does on a terminal.
fn readKeysFromBytes(bytes: []const u8, keys: []Key) !void {
    var pipe = try openTestPipe();
    defer closeTestPipe(&pipe);
    if (bytes.len > 0) try writeAll(pipe.write_fd, bytes);
    for (keys) |*k| k.* = try readKey(pipe.read_fd);
}

test "backspace deletes one character" {
    try std.testing.expectEqualStrings("git commit --amend -m wi", "git commit --amend -m wip"[0..backspaceLen("git commit --amend -m wip")]);
    try std.testing.expectEqualStrings("é", "éx"[0..backspaceLen("éx")]);
    try std.testing.expectEqualStrings("", "x"[0..backspaceLen("x")]);
    try std.testing.expectEqualStrings("", ""[0..backspaceLen("")]);
}

test "typing, backspace, arrows, enter, Esc and Ctrl-C" {
    var keys: [7]Key = undefined;
    try readKeysFromBytes("a\x7f\x1b[A\x1b[B\x0d\x0a\x03", &keys);
    try expectKey(.{ .char = 'a' }, keys[0]);
    try expectKey(.backspace, keys[1]);
    try expectKey(.up, keys[2]);
    try expectKey(.down, keys[3]);
    try expectKey(.accept, keys[4]);
    try expectKey(.accept, keys[5]);
    try expectKey(.cancel, keys[6]);

    var app: [2]Key = undefined;
    try readKeysFromBytes("\x1bOA\x1bOB", &app);
    try expectKey(.up, app[0]);
    try expectKey(.down, app[1]);
}

test "removed keys are ignored" {
    var keys: [10]Key = undefined;
    try readKeysFromBytes("\t\x17\x15\x0c\x13\x12\x07\x1b[Z\x1b[5~\x1b[6~", &keys);
    for (keys) |k| try expectKey(.ignore, k);

    var seqs: [2]Key = undefined;
    try readKeysFromBytes("\x1b[1;5~\x1b[3;2~", &seqs);
    for (seqs) |k| try expectKey(.ignore, k);
}

test "bare Esc cancels after the timeout while Esc plus a byte is not a cancel" {
    var keys: [1]Key = undefined;
    try readKeysFromBytes("\x1b", &keys);
    try expectKey(.cancel, keys[0]);

    try readKeysFromBytes("\x1ba", &keys);
    try expectKey(.ignore, keys[0]);

    try readKeysFromBytes("\x1b\x1b", &keys);
    try expectKey(.ignore, keys[0]);
}

test "word deletion removes the last word and its trailing whitespace" {
    const query = "git commit --amend -m wip";
    const one = query[0..wordDeleteLen(query)];
    try std.testing.expectEqualStrings("git commit --amend -m ", one);
    const two = one[0..wordDeleteLen(one)];
    try std.testing.expectEqualStrings("git commit --amend ", two);
    const three = two[0..wordDeleteLen(two)];
    try std.testing.expectEqualStrings("git commit ", three);
    const four = three[0..wordDeleteLen(three)];
    try std.testing.expectEqualStrings("git ", four);
    try std.testing.expectEqualStrings("", four[0..wordDeleteLen(four)]);

    try std.testing.expectEqualStrings("echo hi ", "echo hi there   "[0..wordDeleteLen("echo hi there   ")]);
    try std.testing.expectEqualStrings("ls\t", "ls\t\xc3\xa9"[0..wordDeleteLen("ls\t\xc3\xa9")]);
    try std.testing.expectEqualStrings("", "  \t "[0..wordDeleteLen("  \t ")]);
    try std.testing.expectEqual(@as(usize, 0), wordDeleteLen(""));
}

test "word deletion keys" {
    var keys: [4]Key = undefined;
    try readKeysFromBytes("\x08\x1b\x7f\x1b\x08\x1b\x08", &keys);
    for (keys) |k| try expectKey(.delete_word, k);

    // Plain 0x7f is still a one-character delete.
    try readKeysFromBytes("\x7f", keys[0..1]);
    try expectKey(.backspace, keys[0]);

    // Every encoding in the table is a word delete in both the CSI-u and the modifyOtherKeys form.
    for (word_delete_params) |param| {
        const csi_u = try std.fmt.allocPrint(std.testing.allocator, "\x1b[{s}u", .{param});
        defer std.testing.allocator.free(csi_u);
        try readKeysFromBytes(csi_u, keys[0..1]);
        try expectKey(.delete_word, keys[0]);

        const other_keys = try std.fmt.allocPrint(std.testing.allocator, "\x1b[{s}~", .{param});
        defer std.testing.allocator.free(other_keys);
        try readKeysFromBytes(other_keys, keys[0..1]);
        try expectKey(.delete_word, keys[0]);
    }
}

test "the Delete key reads as delete and other CSI sequences are ignored" {
    var keys: [2]Key = undefined;

    // Plain Delete is the only sequence that asks for a history deletion.
    try readKeysFromBytes("\x1b[3~", keys[0..1]);
    try expectKey(.delete, keys[0]);

    // Other CSI sequences are still ignored, and so is `CSI 3 u`: only the `CSI 3 ~` form of key 3 asks for a deletion.
    try readKeysFromBytes("\x1b[1~\x1b[3u", &keys);
    for (keys) |k| try expectKey(.ignore, k);
}

test "Enter carries the row text and Delete the stored line of the selected match" {
    const entries = [_]Entry{
        .{ .text = "echo one", .stored = "echo one" },
        .{ .text = "echo two", .stored = "  echo two" },
        .{ .text = "echo three", .stored = "echo three\r" },
    };
    const matches = [_]Match{
        .{ .index = 0 },
        .{ .index = 1 },
        .{ .index = 2 },
    };

    // The selection points at the second match, so Enter takes that row's text and Delete takes the stored line bash holds for it, leading whitespace included.
    const accepted = finishChoice(selectedEntry(&entries, &matches, 1), .accept);
    try std.testing.expectEqualStrings("echo two", accepted.accept);

    const deleted = finishChoice(selectedEntry(&entries, &matches, 1), .delete);
    try std.testing.expectEqualStrings("  echo two", deleted.delete);

    // A trailing carriage return stays on the delete payload although the row that showed the entry dropped it.
    const cr_deleted = finishChoice(selectedEntry(&entries, &matches, 2), .delete);
    try std.testing.expectEqualStrings("echo three\r", cr_deleted.delete);
    const cr_accepted = finishChoice(selectedEntry(&entries, &matches, 2), .accept);
    try std.testing.expectEqualStrings("echo three", cr_accepted.accept);

    // An empty match list turns both keys into a cancel, so neither can act on a match that is not on screen.
    const no_matches = [_]Match{};
    try std.testing.expectEqual(Choice.cancel, finishChoice(selectedEntry(&entries, &no_matches, 0), .accept));
    try std.testing.expectEqual(Choice.cancel, finishChoice(selectedEntry(&entries, &no_matches, 0), .delete));
}

test "the row of a padded or carriage-returned entry deletes that entry and no other" {
    const gpa = std.testing.allocator;
    // A padded or carriage-returned line is a row of its own beside the plain line that renders the same, and each row deletes its own stored text, so no row hides a variant that a deletion leaves behind and a payload taken from the row text would delete the wrong entry.
    const input = "    1  echo lead\n    2    echo lead\n    3  echo cr\n    4  echo cr\r\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    try std.testing.expectEqual(@as(usize, 4), entries.len);

    // Entries run newest first, and each carries the stored line of its own row as the delete payload.
    try std.testing.expectEqualStrings("echo cr", entries[0].text);
    try std.testing.expectEqualStrings("echo cr\r", finishChoice(entries[0], .delete).delete);
    try std.testing.expectEqualStrings("echo cr", entries[1].text);
    try std.testing.expectEqualStrings("echo cr", finishChoice(entries[1], .delete).delete);
    try std.testing.expectEqualStrings("echo lead", entries[2].text);
    try std.testing.expectEqualStrings("  echo lead", finishChoice(entries[2], .delete).delete);
    try std.testing.expectEqualStrings("echo lead", entries[3].text);
    try std.testing.expectEqualStrings("echo lead", finishChoice(entries[3], .delete).delete);
}

test "the delete payload of a multi-line entry is its whole stored text" {
    const gpa = std.testing.allocator;
    const input = "    1  echo one\necho two\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "two");
    defer gpa.free(matches);
    try std.testing.expectEqual(@as(usize, 1), matches.len);

    // Delete hands bash the whole stored entry, newlines included, so the plugin's byte-for-byte comparison removes the one entry.
    const choice = finishChoice(selectedEntry(entries, matches, 0), .delete);
    try std.testing.expectEqualStrings("echo one\necho two", choice.delete);
}

test "a selection past the last match clamps to that match" {
    const entries = [_]Entry{
        .{ .text = "echo one", .stored = "echo one" },
        .{ .text = "echo two", .stored = "echo two" },
    };
    const matches = [_]Match{.{ .index = 1 }};

    // A stale selection past the one match clamps to it, so both keys carry that match's text rather than indexing the match list out of range.
    const accepted = finishChoice(selectedEntry(&entries, &matches, 5), .accept);
    try std.testing.expectEqualStrings("echo two", accepted.accept);

    const deleted = finishChoice(selectedEntry(&entries, &matches, 5), .delete);
    try std.testing.expectEqualStrings("echo two", deleted.delete);
}

/// Which end of a test pipe `emitChoice` writes to: the write end captures the payload on the pipe's read end, while the read end forces the payload write to fail with `EBADF`.
const EmitTarget = enum { write_end, read_end };

/// What one `emitThroughPipe` run produced: the status `emitChoice` returned and everything that reached the pipe's read end.
const Emitted = struct {
    status: u8,
    out: []u8,
};

/// Runs `emitChoice` for `choice` on a fresh pipe's `target` end, closes the write end, and returns the status together with everything that reached the read end; the caller frees `out`.
fn emitThroughPipe(choice: Choice, target: EmitTarget) !Emitted {
    var pipe = try openTestPipe();
    defer closeTestPipe(&pipe);

    const status = emitChoice(if (target == .write_end) pipe.write_fd else pipe.read_fd, choice);
    closePipeWriteEnd(&pipe);
    const out = try readAllBounded(std.testing.allocator, pipe.read_fd, max_input_bytes);
    return .{ .status = status, .out = out };
}

/// The choices `emitChoice` is asked to write to a pipe's write end and the payload and exit status each one carries, so the write path is exercised with every outcome.
const emit_cases = [_]struct { choice: Choice, want_out: []const u8, want_status: u8 }{
    .{ .choice = .{ .accept = "echo one" }, .want_out = "echo one\n", .want_status = exit_accept },
    .{ .choice = .{ .delete = "echo two" }, .want_out = "echo two\n", .want_status = exit_delete },
    .{ .choice = .{ .delete = "echo one\necho two" }, .want_out = "echo one\necho two\n", .want_status = exit_delete },
    .{ .choice = .{ .delete = "cat <<EOF\nhi\nEOF\n" }, .want_out = "cat <<EOF\nhi\nEOF\n\n", .want_status = exit_delete },
    .{ .choice = .cancel, .want_out = "", .want_status = exit_cancel },
};

/// The choices whose payload write goes to a pipe's read end, where the write cannot reach its target.
const emit_unwritable_cases = [_]Choice{
    .{ .accept = "echo one" },
    .{ .delete = "echo two" },
};

test "the payload is written only for accept and delete" {
    // The write end delivers the payload to the read end.
    for (emit_cases) |case| {
        const emitted = try emitThroughPipe(case.choice, .write_end);
        defer std.testing.allocator.free(emitted.out);

        try std.testing.expectEqualStrings(case.want_out, emitted.out);
        try std.testing.expectEqual(case.want_status, emitted.status);
    }

    // The read end cannot be written and fails with `EBADF`, so the status is `exit_cancel` rather than `0` or `2`.
    for (emit_unwritable_cases) |choice| {
        const emitted = try emitThroughPipe(choice, .read_end);
        defer std.testing.allocator.free(emitted.out);

        try std.testing.expectEqualStrings("", emitted.out);
        try std.testing.expectEqual(exit_cancel, emitted.status);
    }
}

test "box geometry clamps to the terminal and leaves the prompt line above the box" {
    const full = boxGeometry(24, 80);
    try std.testing.expectEqual(@as(usize, 10), full.box_rows);
    try std.testing.expectEqual(@as(usize, 9), full.list_rows);
    try std.testing.expectEqual(@as(usize, 80), full.cols);

    // A short terminal loses result rows, never the prompt line above the box.
    const short = boxGeometry(5, 40);
    try std.testing.expectEqual(@as(usize, 4), short.box_rows);
    try std.testing.expectEqual(@as(usize, 3), short.list_rows);

    const two = boxGeometry(2, 40);
    try std.testing.expectEqual(@as(usize, 1), two.box_rows);
    try std.testing.expectEqual(@as(usize, 0), two.list_rows);

    const one = boxGeometry(1, 40);
    try std.testing.expectEqual(@as(usize, 1), one.box_rows);
    try std.testing.expectEqual(@as(usize, 0), one.list_rows);

    const narrow = boxGeometry(24, 3);
    try std.testing.expectEqual(@as(usize, 8), narrow.cols);
}

test "opening reserves rows with line feeds and closing erases only the reserved rows" {
    const gpa = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);

    try appendBoxOpen(gpa, &out, 4);
    try std.testing.expectEqualStrings("\x1b[?25l\x1b[?7l\r\n\r\n\r\n\r\n", out.items);

    // From the box's last row: up to its first row, erase each reserved row on its own, then up onto the prompt line.
    out.clearRetainingCapacity();
    try appendBoxClose(gpa, &out, 4);
    try std.testing.expectEqualStrings(
        "\x1b[0m\r\x1b[3A\x1b[2K\x1b[1B\x1b[2K\x1b[1B\x1b[2K\x1b[1B\x1b[2K\x1b[4A\r\x1b[?7h\x1b[?25h",
        out.items,
    );
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[J") == null);

    // A one-row box emits no cursor-up count, because a terminal reads `CSI 0 A` as one row up.
    out.clearRetainingCapacity();
    try appendBoxClose(gpa, &out, 1);
    try std.testing.expectEqualStrings("\x1b[0m\r\x1b[2K\x1b[1A\r\x1b[?7h\x1b[?25h", out.items);
}

/// Whether `rendered` contains a CSI sequence ending in a cursor-position final byte, which would place the box at an absolute screen row instead of in its own reserved rows.
fn hasAbsoluteRow(rendered: []const u8) bool {
    var i: usize = 0;
    while (i < rendered.len) {
        if (rendered[i] == 0x1b and i + 1 < rendered.len and rendered[i + 1] == '[') {
            i += 2;
            while (i < rendered.len and !(rendered[i] >= 0x40 and rendered[i] <= 0x7e)) i += 1;
            if (i < rendered.len and (rendered[i] == 'H' or rendered[i] == 'f')) return true;
            i += 1;
            continue;
        }
        i += 1;
    }
    return false;
}

test "a frame addresses no absolute row and leaves the cursor on the box's last row" {
    const gpa = std.testing.allocator;
    const input = "short\n0123456789abcdefghij\nother\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "");
    defer gpa.free(matches);

    const geo = boxGeometry(12, 20);
    try std.testing.expectEqual(@as(usize, 10), geo.box_rows);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try renderFrame(gpa, &out, geo, entries, matches, "", 1);

    try std.testing.expect(!hasAbsoluteRow(out.items));
    // The frame rises from the box's last row to its first, then walks the box's own rows with line feeds.
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\r\x1b[9A\x1b[2K"));
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\r"));
    try std.testing.expectEqual(@as(usize, geo.box_rows - 1), std.mem.count(u8, out.items, "\r\n"));
    try std.testing.expectEqual(@as(usize, geo.box_rows), std.mem.count(u8, out.items, "\x1b[2K"));
    // The long selected row wraps inside the box: 17 content columns per line after the prefix at this width.
    try std.testing.expect(std.mem.indexOf(u8, out.items, "0123456789abcdefg") != null);

    // Closing the box erases each reserved row on its own, so a row below the box survives.
    out.clearRetainingCapacity();
    try appendBoxClose(gpa, &out, geo.box_rows);
    try std.testing.expect(!hasAbsoluteRow(out.items));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[J") == null);
    try std.testing.expectEqual(@as(usize, geo.box_rows), std.mem.count(u8, out.items, "\x1b[2K"));
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b[0m\r\x1b[9A\x1b[2K"));
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\x1b[10A\r\x1b[?7h\x1b[?25h"));
}

test "wide characters are measured at two columns so rows stay inside the box" {
    const gpa = std.testing.allocator;

    try std.testing.expectEqual(@as(usize, 4), displayWidth("命令"));
    try std.testing.expectEqual(@as(usize, 3), displayWidth("a😀"));
    try std.testing.expectEqual(@as(usize, 6), columnOffset("命令名", 4));
    // A character wider than the whole budget yields the start of the text, and wrapping moves by that character itself.
    try std.testing.expectEqual(@as(usize, 0), columnOffset("命令名", 1));
    const narrow = try wrapEnds(gpa, "命令名", 1);
    defer gpa.free(narrow);
    try std.testing.expectEqualSlices(usize, &[_]usize{ 3, 6, 9 }, narrow);

    const entries = try parseHistory(gpa, "echo 命令名 😀\n");
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "e");
    defer gpa.free(matches);

    // Ten columns leave seven of content after the prefix, so the fourteen-column entry needs two rows of the four the box has.
    const geo = boxGeometry(6, 10);
    try std.testing.expectEqual(@as(usize, 5), geo.box_rows);
    try std.testing.expectEqual(@as(usize, 4), geo.list_rows);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try renderFrame(gpa, &out, geo, entries, matches, "e", 0);

    try std.testing.expect(!hasAbsoluteRow(out.items));
    // The frame still walks exactly the box's own rows and parks the cursor on the last one.
    try std.testing.expectEqual(@as(usize, geo.box_rows - 1), std.mem.count(u8, out.items, "\r\n"));
    try std.testing.expectEqual(@as(usize, geo.box_rows), std.mem.count(u8, out.items, "\x1b[2K"));
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\r"));

    const rows = try layoutRows(gpa, entries, matches, 0, geo.cols, geo.list_rows);
    defer gpa.free(rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try expectRowsFitColumns(gpa, entries, matches, rows, geo.cols, "e");
}
