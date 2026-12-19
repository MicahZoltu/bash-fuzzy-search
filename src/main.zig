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
    text: []const u8,
    recency: usize,
};

const Match = struct {
    index: usize,
    cost: usize,
    fold: bool,
};

fn isBlank(s: []const u8) bool {
    for (s) |c| {
        if (c != ' ' and c != '\t' and c != '\r') return false;
    }
    return true;
}

fn stripHistoryNumber(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    var j = i;
    while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
    if (j == i) return line;
    if (j >= line.len or (line[j] != ' ' and line[j] != '\t')) return line;
    while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
    return line[j..];
}

fn parseHistory(gpa: std.mem.Allocator, input: []const u8) ![]Entry {
    var list = std.ArrayList(Entry).empty;
    errdefer list.deinit(gpa);
    var seen = std.StringHashMap(void).init(gpa);
    defer seen.deinit();

    // Walk newest line to oldest so the last occurrence of a duplicate wins.
    var end = input.len;
    while (end > 0) {
        if (input[end - 1] == '\n') {
            end -= 1;
            continue;
        }
        var start = end;
        while (start > 0 and input[start - 1] != '\n') start -= 1;
        var line = input[start..end];
        end = start;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        line = stripHistoryNumber(line);
        if (isBlank(line)) continue;
        if (seen.contains(line)) continue;
        try seen.put(line, {});
        try list.append(gpa, .{ .text = line, .recency = list.items.len });
    }
    return list.toOwnedSlice(gpa);
}

fn charsEqual(a: u8, b: u8, fold: bool) bool {
    if (!fold) return a == b;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

/// Greedy leftmost subsequence match. The cost is the number of unmatched characters before and between matched characters; that sum telescopes to `last_matched_index - (query.len - 1)`, so the leftmost match is also the unique lowest-cost end position.
fn findMatch(line: []const u8, query: []const u8, fold: bool, positions: ?[]usize) ?usize {
    if (query.len == 0) return 0;
    var qi: usize = 0;
    var last: usize = 0;
    for (line, 0..) |c, idx| {
        if (charsEqual(c, query[qi], fold)) {
            if (positions) |p| p[qi] = idx;
            last = idx;
            qi += 1;
            if (qi == query.len) return last - (query.len - 1);
        }
    }
    return null;
}

fn hasUpperAscii(s: []const u8) bool {
    for (s) |c| {
        if (c >= 'A' and c <= 'Z') return true;
    }
    return false;
}

fn matchLessThan(entries: []const Entry, a: Match, b: Match) bool {
    if (a.cost != b.cost) return a.cost < b.cost;
    const la = entries[a.index].text.len;
    const lb = entries[b.index].text.len;
    if (la != lb) return la < lb;
    return entries[a.index].recency < entries[b.index].recency;
}

fn computeMatches(gpa: std.mem.Allocator, entries: []const Entry, query: []const u8) ![]Match {
    var list = std.ArrayList(Match).empty;
    errdefer list.deinit(gpa);
    if (query.len == 0) {
        for (entries, 0..) |_, i| try list.append(gpa, .{ .index = i, .cost = 0, .fold = false });
        return list.toOwnedSlice(gpa);
    }
    for (entries, 0..) |entry, i| {
        if (findMatch(entry.text, query, false, null)) |cost| {
            try list.append(gpa, .{ .index = i, .cost = cost, .fold = false });
        }
    }
    if (list.items.len == 0 and !hasUpperAscii(query)) {
        for (entries, 0..) |entry, i| {
            if (findMatch(entry.text, query, true, null)) |cost| {
                try list.append(gpa, .{ .index = i, .cost = cost, .fold = true });
            }
        }
    }
    std.mem.sort(Match, list.items, entries, matchLessThan);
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

fn markMatches(line: []const u8, query: []const u8, fold: bool, styles: []Style, positions: []usize) void {
    if (findMatch(line, query, fold, positions) == null) return;
    for (positions) |pos| {
        if (pos < styles.len) {
            styles[pos].bold = true;
            styles[pos].underline = true;
        }
    }
}

const RenderOptions = struct {
    query: []const u8 = "",
    fold: bool = false,
    selected: bool = false,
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

    if (opts.query.len > 0) {
        const positions = try gpa.alloc(usize, opts.query.len);
        defer gpa.free(positions);
        markMatches(line, opts.query, opts.fold, styles, positions);
    }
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
        const pfx_width = displayWidth(opts.prefix);
        const avail = if (mw > pfx_width) mw - pfx_width else 0;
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

fn writeAll(fd: posix.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = posix.system.write(fd, bytes.ptr + off, bytes.len - off);
        switch (posix.errno(rc)) {
            .SUCCESS => off += rc,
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
const selection_prefix = "> ";
const plain_prefix = "  ";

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
};

const Layout = struct {
    scroll: usize,
    rows: []UiRow,
};

/// Lays out the visible result rows for a `cols`-wide terminal with `list_rows` result lines. The selected match soft-wraps at character boundaries to `cols - 2` characters per line; other matches occupy one truncated line. `scroll_in` is the previous top match index and the returned `scroll` keeps the selected match in view. When the selected match wraps to more lines than fit, its first `list_rows` visual lines are shown. Segments are measured on the sanitised text, because that is what the rows draw and sanitisation can widen a character.
fn layoutRows(
    gpa: std.mem.Allocator,
    entries: []const Entry,
    matches: []const Match,
    sel: usize,
    scroll_in: usize,
    cols: usize,
    list_rows: usize,
) !Layout {
    if (matches.len == 0 or list_rows == 0) {
        return .{ .scroll = 0, .rows = try gpa.alloc(UiRow, 0) };
    }
    const s = @min(sel, matches.len - 1);
    const content_width = if (cols > 2) cols - 2 else 1;
    const shown = try sanitize(gpa, entries[matches[s].index].text);
    defer gpa.free(shown);
    const ends = try wrapEnds(gpa, shown, content_width);
    defer gpa.free(ends);

    var top = @min(scroll_in, s);
    while (top < s) {
        if ((s - top) + ends.len <= list_rows) break;
        top += 1;
    }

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
    return .{ .scroll = top, .rows = try rows.toOwnedSlice(gpa) };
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

/// How `renderFrame` renders one laid-out row: the segment, the prefix, and the width cap that clips a single-line match.
fn rowOptions(r: UiRow, m: Match, query: []const u8, cols: usize) RenderOptions {
    return .{
        .query = query,
        .fold = m.fold,
        .selected = r.selected,
        .prefix = if (r.selected and r.start == 0) selection_prefix else plain_prefix,
        .max_width = if (r.clipped) cols else null,
        .start = r.start,
        .end = r.end,
    };
}

/// Renders one frame of the box into `out`, moving only relative to the cursor: it starts from the box's last row, walks the box's own rows with line feeds, clears each row before drawing it, and parks the cursor on the last row in column 1. No absolute row is addressed, so the frame lands in the reserved rows wherever the screen has scrolled to.
fn renderFrame(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    geo: BoxGeometry,
    entries: []const Entry,
    matches: []const Match,
    query: []const u8,
    sel: usize,
    scroll: *usize,
) !void {
    const layout = try layoutRows(gpa, entries, matches, sel, scroll.*, geo.cols, geo.list_rows);
    defer gpa.free(layout.rows);
    scroll.* = layout.scroll;

    const shown_query = try sanitize(gpa, query);
    defer gpa.free(shown_query);

    try out.appendSlice(gpa, "\r");
    try appendCursorUp(gpa, out, geo.box_rows - 1);
    try out.appendSlice(gpa, "\x1b[2K");

    const prompt_label = "fuzzy history> ";
    const label_shown = @min(prompt_label.len, geo.cols);
    try out.appendSlice(gpa, "\x1b[0;1m");
    try out.appendSlice(gpa, prompt_label[0..label_shown]);
    try out.appendSlice(gpa, "\x1b[0m");
    // The label shares the query line, so a query wider than what is left drops its leading columns instead of wrapping.
    const remaining = geo.cols - label_shown;
    try out.appendSlice(gpa, shown_query[columnOffset(shown_query, displayWidth(shown_query) -| remaining)..]);
    try out.appendSlice(gpa, "\x1b[0m");

    var j: usize = 0;
    while (j < geo.list_rows) : (j += 1) {
        try out.appendSlice(gpa, "\r\n\x1b[2K");
        if (j < layout.rows.len) {
            const r = layout.rows[j];
            try renderRow(gpa, out, entries[matches[r.match].index].text, rowOptions(r, matches[r.match], query, geo.cols));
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
    scroll: *usize,
) !void {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try renderFrame(gpa, &out, geo, entries, matches, query, sel, scroll);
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
    if (final != '~' and final != 'u') return switch (final) {
        'A' => .up,
        'B' => .down,
        else => .ignore,
    };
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

fn runInteractive(gpa: std.mem.Allocator, entries: []const Entry, initial_query: []const u8) !?[]const u8 {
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
    try query.appendSlice(gpa, initial_query);
    var matches = std.ArrayList(Match).empty;
    defer matches.deinit(gpa);
    var sel: usize = 0;
    var scroll: usize = 0;
    var dirty_rank = true;
    var dirty_draw = true;

    while (true) {
        if (dirty_rank) {
            const fresh = try computeMatches(gpa, entries, query.items);
            defer gpa.free(fresh);
            matches.clearRetainingCapacity();
            try matches.appendSlice(gpa, fresh);
            sel = 0;
            scroll = 0;
            dirty_rank = false;
            dirty_draw = true;
        }
        if (dirty_draw) {
            try draw(gpa, tty, geo, entries, matches.items, query.items, sel, &scroll);
            dirty_draw = false;
        }

        const key = try readKey(tty);
        switch (key) {
            .eof, .cancel => return null,
            .accept => {
                if (matches.items.len == 0) return null;
                return entries[matches.items[sel].index].text;
            },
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
                if (matches.items.len > 0) {
                    sel = if (sel == 0) matches.items.len - 1 else sel - 1;
                    dirty_draw = true;
                }
            },
            .down => {
                if (matches.items.len > 0) {
                    sel = (sel + 1) % matches.items.len;
                    dirty_draw = true;
                }
            },
            .ignore => {},
        }
    }
}

fn runDump(gpa: std.mem.Allocator, entries: []const Entry, query: []const u8) !void {
    const matches = try computeMatches(gpa, entries, query);
    defer gpa.free(matches);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    for (matches) |m| {
        out.clearRetainingCapacity();
        try renderRow(gpa, &out, entries[m.index].text, .{
            .query = query,
            .fold = m.fold,
            .selected = false,
            .prefix = "",
            .max_width = null,
        });
        try out.append(gpa, '\n');
        try writeAll(posix.STDOUT_FILENO, out.items);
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

fn readInput(gpa: std.mem.Allocator, file: ?[]const u8) ![]u8 {
    var fd: posix.fd_t = posix.STDIN_FILENO;
    var close_fd = false;
    if (file) |path| {
        fd = posix.openat(posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0) catch return error.OpenFailed;
        close_fd = true;
    } else {
        if (posix.tcgetattr(posix.STDIN_FILENO)) |_| {
            return error.IsTerminal;
        } else |_| {}
    }
    defer if (close_fd) {
        _ = posix.system.close(fd);
    };

    return readAllBounded(gpa, fd, max_input_bytes);
}

fn printUsage() !void {
    try writeAll(posix.STDOUT_FILENO,
        \\Usage:
        \\  history | fzhist [--query TEXT]       interactive fuzzy history picker
        \\  fzhist [--query TEXT] FILE            pick from a file of history lines
        \\  fzhist --dump [QUERY] [FILE]          print ranked, highlighted matches and exit
        \\  fzhist --dump --query TEXT [FILE]     dump matches for TEXT
        \\
        \\Options:
        \\  --query TEXT   start with TEXT in the search box
        \\
        \\Keys: type to edit the query, Backspace deletes a character, Ctrl-Backspace or Alt-Backspace deletes a word, Up/Down select, Enter picks, Esc or Ctrl-C cancels.
        \\The picker opens a box of at most 10 rows below the prompt (fewer if the terminal is shorter), scrolling the screen if it must, and soft-wraps the selected command. On exit it erases only the box's rows, leaving earlier output intact.
        \\
    );
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.smp_allocator;

    var dump = false;
    var query: []const u8 = "";
    var query_set = false;
    var pos_count: usize = 0;
    var pos: [2][]const u8 = undefined;
    var it = init.args.iterate();
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--dump")) {
            dump = true;
        } else if (std.mem.eql(u8, arg, "--query")) {
            query = it.next() orelse {
                writeAll(posix.STDERR_FILENO, "fzhist: --query needs a value\n") catch {};
                std.process.exit(2);
            };
            query_set = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printUsage() catch {};
            std.process.exit(0);
        } else if (arg.len > 1 and arg[0] == '-') {
            writeAll(posix.STDERR_FILENO, "fzhist: unknown option\n") catch {};
            std.process.exit(2);
        } else if (pos_count < pos.len) {
            pos[pos_count] = arg;
            pos_count += 1;
        } else {
            writeAll(posix.STDERR_FILENO, "fzhist: too many arguments\n") catch {};
            std.process.exit(2);
        }
    }

    var history_file: ?[]const u8 = null;
    if (dump) {
        if (query_set) {
            if (pos_count > 1) {
                writeAll(posix.STDERR_FILENO, "fzhist: too many arguments\n") catch {};
                std.process.exit(2);
            }
            if (pos_count == 1) history_file = pos[0];
        } else {
            if (pos_count >= 1) query = pos[0];
            if (pos_count >= 2) history_file = pos[1];
        }
    } else {
        if (pos_count > 1) {
            writeAll(posix.STDERR_FILENO, "fzhist: too many arguments\n") catch {};
            std.process.exit(2);
        }
        if (pos_count == 1) history_file = pos[0];
    }

    const input = readInput(gpa, history_file) catch |err| {
        const msg = switch (err) {
            error.IsTerminal => "fzhist: no history on stdin; pipe history (e.g. history | fzhist) or pass a file\n",
            error.OpenFailed => "fzhist: cannot open history file\n",
            else => "fzhist: cannot read history\n",
        };
        writeAll(posix.STDERR_FILENO, msg) catch {};
        std.process.exit(1);
    };
    defer gpa.free(input);

    const entries = parseHistory(gpa, input) catch {
        writeAll(posix.STDERR_FILENO, "fzhist: out of memory\n") catch {};
        std.process.exit(1);
    };
    defer gpa.free(entries);

    if (entries.len == 0) {
        writeAll(posix.STDERR_FILENO, "fzhist: history is empty\n") catch {};
        std.process.exit(1);
    }

    if (dump) {
        runDump(gpa, entries, query) catch {
            writeAll(posix.STDERR_FILENO, "fzhist: dump failed\n") catch {};
            std.process.exit(1);
        };
        return;
    }

    const chosen = runInteractive(gpa, entries, query) catch |err| {
        const msg = switch (err) {
            error.NoTerminal => "fzhist: cannot open /dev/tty; run this from a terminal\n",
            else => "fzhist: terminal error\n",
        };
        writeAll(posix.STDERR_FILENO, msg) catch {};
        std.process.exit(1);
    };
    if (chosen) |text| {
        writeAll(posix.STDOUT_FILENO, text) catch std.process.exit(1);
        writeAll(posix.STDOUT_FILENO, "\n") catch std.process.exit(1);
    } else {
        std.process.exit(1);
    }
}

test "strip history number prefix" {
    try std.testing.expectEqualStrings("ls -la", stripHistoryNumber("  123  ls -la"));
    try std.testing.expectEqualStrings("ls", stripHistoryNumber("42 ls"));
    try std.testing.expectEqualStrings("42", stripHistoryNumber("42"));
    try std.testing.expectEqualStrings("echo 42", stripHistoryNumber("echo 42"));
}

test "parse history dedupes keeping most recent and skips blanks" {
    const input = "  1  ls\n  2  echo hi\n\n  3  ls\n  4  pwd\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("pwd", entries[0].text);
    try std.testing.expectEqualStrings("ls", entries[1].text);
    try std.testing.expectEqualStrings("echo hi", entries[2].text);
    try std.testing.expectEqual(@as(usize, 0), entries[0].recency);
    try std.testing.expectEqual(@as(usize, 1), entries[1].recency);
    try std.testing.expectEqual(@as(usize, 2), entries[2].recency);
}

test "subsequence rejection and ordering" {
    try std.testing.expect(findMatch("app hello", "apple", false, null) == null);
    try std.testing.expect(findMatch("hello", "apple", false, null) == null);
    try std.testing.expect(findMatch("elppa", "apple", false, null) == null);
    try std.testing.expect(findMatch("apple", "apple", false, null) != null);
    try std.testing.expect(findMatch("apple", "Apple", false, null) == null);
}

test "apple ranking example" {
    const input = "apple\napple hello\nhello apple world\napp hello\napp hello weird world\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);
    const matches = try computeMatches(std.testing.allocator, entries, "apple");
    defer std.testing.allocator.free(matches);
    const expected = [_][]const u8{ "apple", "apple hello", "hello apple world", "app hello weird world" };
    try std.testing.expectEqual(expected.len, matches.len);
    for (expected, matches) |want, m| {
        try std.testing.expectEqualStrings(want, entries[m.index].text);
    }
    for (matches) |m| {
        try std.testing.expect(!std.mem.eql(u8, entries[m.index].text, "app hello"));
    }
    try std.testing.expectEqual(@as(usize, 0), matches[0].cost);
    try std.testing.expectEqual(@as(usize, 0), matches[1].cost);
    try std.testing.expectEqual(@as(usize, 6), matches[2].cost);
    try std.testing.expectEqual(@as(usize, 7), matches[3].cost);
}

test "tie breaks by length then recency" {
    const input = "xax\nyay\nb a\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);
    const matches = try computeMatches(std.testing.allocator, entries, "a");
    defer std.testing.allocator.free(matches);
    // "yay" and "xax" tie at cost 1 and length 3, so the newer "yay" wins; "b a" costs 2.
    try std.testing.expectEqualStrings("yay", entries[matches[0].index].text);
    try std.testing.expectEqualStrings("xax", entries[matches[1].index].text);
    try std.testing.expectEqualStrings("b a", entries[matches[2].index].text);
}

test "case-insensitive fallback only when lowercase query has no match" {
    const input = "APPLE PIE\napple pie\n";
    const entries = try parseHistory(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);
    const matches = try computeMatches(std.testing.allocator, entries, "apple");
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expect(!matches[0].fold);
    try std.testing.expectEqualStrings("apple pie", entries[matches[0].index].text);

    const upper = try computeMatches(std.testing.allocator, entries, "APPLE");
    defer std.testing.allocator.free(upper);
    try std.testing.expectEqual(@as(usize, 1), upper.len);
    try std.testing.expectEqualStrings("APPLE PIE", entries[upper[0].index].text);
    try std.testing.expect(!upper[0].fold);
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
        "\x1b[0;1;32mec\x1b[0;1;4;32mh\x1b[0;1;32mo\x1b[0m h\x1b[0;1;4mi\x1b[0m",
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

    // Four C1 controls are four characters raw but eight spaces once sanitised, so a 6-column box needs two lines of 4 content columns.
    const cols: usize = 6;
    const layout = try layoutRows(gpa, entries, matches, 0, 0, cols, 4);
    defer gpa.free(layout.rows);
    try std.testing.expectEqual(@as(usize, 2), layout.rows.len);
    try std.testing.expectEqual(@as(usize, 4), layout.rows[0].end);
    try std.testing.expectEqual(@as(usize, 8), layout.rows[1].end);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    for (layout.rows) |r| {
        out.clearRetainingCapacity();
        try renderRow(gpa, &out, entries[matches[r.match].index].text, rowOptions(r, matches[r.match], "", cols));
        try std.testing.expect(renderedWidth(out.items) <= cols);
    }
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

    // Query "hw" matches the command's "h" (index 2) and the "w" (index 11).
    try renderRow(gpa, &out, "echo hello world", .{ .query = "hw", .start = 0, .end = 8 });
    try std.testing.expectEqualStrings(
        "\x1b[0;1;32mec\x1b[0;1;4;32mh\x1b[0;1;32mo\x1b[0m hel\x1b[0m",
        out.items,
    );

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "echo hello world", .{ .query = "hw", .start = 8, .end = 16 });
    try std.testing.expectEqualStrings("\x1b[0mlo \x1b[0;1;4mw\x1b[0morld\x1b[0m", out.items);

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "abcabc", .{ .selected = true, .start = 3, .end = 6, .prefix = plain_prefix });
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

test "layout wraps only the selected row and scrolls it into view" {
    const gpa = std.testing.allocator;
    const input = "short\n0123456789abcdefghij\nother\n";
    const entries = try parseHistory(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "");
    defer gpa.free(matches);
    // Newest first: matches[0]="other", matches[1]=long line, matches[2]="short".

    // cols 12 leaves 10 columns of content; the 20-char line wraps into two lines.
    const layout1 = try layoutRows(gpa, entries, matches, 1, 0, 12, 2);
    defer gpa.free(layout1.rows);
    try std.testing.expectEqual(@as(usize, 1), layout1.scroll);
    try std.testing.expectEqual(@as(usize, 2), layout1.rows.len);
    try std.testing.expectEqual(@as(usize, 0), layout1.rows[0].start);
    try std.testing.expectEqual(@as(usize, 10), layout1.rows[0].end);
    try std.testing.expect(layout1.rows[0].selected);
    try std.testing.expectEqual(@as(usize, 10), layout1.rows[1].start);
    try std.testing.expectEqual(@as(usize, 20), layout1.rows[1].end);
    try std.testing.expect(layout1.rows[1].selected);

    // Selecting the last row scrolls down just enough to fit it after the long entry.
    const layout2 = try layoutRows(gpa, entries, matches, 2, 0, 12, 2);
    defer gpa.free(layout2.rows);
    try std.testing.expectEqual(@as(usize, 1), layout2.scroll);
    try std.testing.expectEqual(@as(usize, 2), layout2.rows.len);
    try std.testing.expect(!layout2.rows[0].selected);
    try std.testing.expectEqual(@as(usize, 1), layout2.rows[0].match);
    try std.testing.expect(layout2.rows[0].clipped);
    try std.testing.expectEqual(@as(usize, 2), layout2.rows[1].match);
    try std.testing.expect(layout2.rows[1].selected);
    try std.testing.expect(!layout2.rows[1].clipped);

    // A selected row taller than the list shows its first lines only.
    const layout3 = try layoutRows(gpa, entries, matches, 1, 0, 6, 2);
    defer gpa.free(layout3.rows);
    try std.testing.expectEqual(@as(usize, 1), layout3.scroll);
    try std.testing.expectEqual(@as(usize, 2), layout3.rows.len);
    try std.testing.expectEqual(@as(usize, 4), layout3.rows[0].end);
    try std.testing.expectEqual(@as(usize, 8), layout3.rows[1].end);

    // No matches produces no rows.
    const empty_matches = try computeMatches(gpa, entries, "zzz");
    defer gpa.free(empty_matches);
    const layout4 = try layoutRows(gpa, entries, empty_matches, 0, 0, 12, 9);
    defer gpa.free(layout4.rows);
    try std.testing.expectEqual(@as(usize, 0), layout4.rows.len);
}

fn expectKey(want: Key, got: Key) !void {
    try std.testing.expect(std.meta.eql(want, got));
}

/// Feeds `bytes` to a pipe and reads one key per slot of `keys` back through `readKey`, leaving the write end open so a trailing ESC runs into the read timeout exactly as it does on a terminal.
fn readKeysFromBytes(bytes: []const u8, keys: []Key) !void {
    var fds: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&fds)) != .SUCCESS) return error.PipeFailed;
    defer _ = posix.system.close(fds[0]);
    defer _ = posix.system.close(fds[1]);
    if (bytes.len > 0) try writeAll(fds[1], bytes);
    for (keys) |*k| k.* = try readKey(fds[0]);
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

    var seqs: [3]Key = undefined;
    try readKeysFromBytes("\x1b[3~\x1b[1;5~\x1b[3;2~", &seqs);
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
    var scroll: usize = 0;
    try renderFrame(gpa, &out, geo, entries, matches, "", 1, &scroll);

    try std.testing.expect(!hasAbsoluteRow(out.items));
    // The frame rises from the box's last row to its first, then walks the box's own rows with line feeds.
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\r\x1b[9A\x1b[2K"));
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\r"));
    try std.testing.expectEqual(@as(usize, geo.box_rows - 1), std.mem.count(u8, out.items, "\r\n"));
    try std.testing.expectEqual(@as(usize, geo.box_rows), std.mem.count(u8, out.items, "\x1b[2K"));
    // The long selected row wraps inside the box: 18 content columns per line at this width.
    try std.testing.expect(std.mem.indexOf(u8, out.items, "0123456789abcdefgh") != null);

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
    const matches = try computeMatches(gpa, entries, "");
    defer gpa.free(matches);

    // Ten columns leave eight of content, so the fourteen-column entry needs two rows of the four the box has.
    const geo = boxGeometry(6, 10);
    try std.testing.expectEqual(@as(usize, 5), geo.box_rows);
    try std.testing.expectEqual(@as(usize, 4), geo.list_rows);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    var scroll: usize = 0;
    try renderFrame(gpa, &out, geo, entries, matches, "", 0, &scroll);

    try std.testing.expect(!hasAbsoluteRow(out.items));
    // The frame still walks exactly the box's own rows and parks the cursor on the last one.
    try std.testing.expectEqual(@as(usize, geo.box_rows - 1), std.mem.count(u8, out.items, "\r\n"));
    try std.testing.expectEqual(@as(usize, geo.box_rows), std.mem.count(u8, out.items, "\x1b[2K"));
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\r"));

    const layout = try layoutRows(gpa, entries, matches, 0, 0, geo.cols, geo.list_rows);
    defer gpa.free(layout.rows);
    try std.testing.expectEqual(@as(usize, 2), layout.rows.len);
    for (layout.rows) |r| {
        out.clearRetainingCapacity();
        try renderRow(gpa, &out, entries[matches[r.match].index].text, rowOptions(r, matches[r.match], "", geo.cols));
        try std.testing.expect(renderedWidth(out.items) <= geo.cols);
    }
}
