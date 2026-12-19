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

fn displayWidth(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        i += utf8SeqLen(s, i);
        n += 1;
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

fn sanitize(gpa: std.mem.Allocator, line: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, line.len);
    for (line, 0..) |c, i| {
        out[i] = if (c < 0x20 or c == 0x7f) ' ' else c;
    }
    return out;
}

fn markMatches(line: []const u8, query: []const u8, fold: bool, styles: []Style, positions: []usize) bool {
    if (query.len == 0) return false;
    if (findMatch(line, query, fold, positions) == null) return false;
    for (positions) |pos| {
        if (pos < styles.len) {
            styles[pos].bold = true;
            styles[pos].underline = true;
        }
    }
    return true;
}

const RenderOptions = struct {
    query: []const u8 = "",
    fold: bool = false,
    matched: bool = false,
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

    if (opts.matched and opts.query.len > 0) {
        const positions = try gpa.alloc(usize, opts.query.len);
        defer gpa.free(positions);
        _ = markMatches(line, opts.query, opts.fold, styles, positions);
    }
    if (opts.selected) {
        for (styles) |*s| s.reverse = true;
    }

    var buf: [16]u8 = undefined;
    const pfx = if (opts.max_width) |mw| opts.prefix[0..@min(opts.prefix.len, mw)] else opts.prefix;
    if (pfx.len > 0) {
        try out.appendSlice(gpa, escapeStyle(.{ .reverse = opts.selected }, &buf));
        try out.appendSlice(gpa, pfx);
    }

    const seg_start = @min(opts.start, line.len);
    const seg_end = @min(opts.end orelse line.len, line.len);
    const content_width = displayWidth(line[seg_start..seg_end]);

    var max_chars: ?usize = null;
    var show_ellipsis = false;
    if (opts.max_width) |mw| {
        const pfx_width = displayWidth(pfx);
        const avail = if (mw > pfx_width) mw - pfx_width else 0;
        if (content_width > avail) {
            max_chars = if (avail > 0) avail - 1 else 0;
            show_ellipsis = avail > 0;
        } else {
            max_chars = avail;
        }
    }

    var cur: ?Style = null;
    var emitted: usize = 0;
    var i: usize = seg_start;
    while (i < seg_end) {
        if (max_chars) |mc| {
            if (emitted >= mc) break;
        }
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
        emitted += 1;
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

fn appendClipped(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, max_cols: usize) !void {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len and width < max_cols) {
        const len = utf8SeqLen(text, i);
        try out.appendSlice(gpa, text[i..][0..len]);
        width += 1;
        i += len;
    }
}

const max_box_rows: usize = 10;
const selection_prefix = "> ";
const plain_prefix = "  ";

/// Byte offsets where each wrapped display line of `text` ends, filling at most `width` characters per line. An empty text yields one empty segment.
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
        var i = start;
        var n: usize = 0;
        while (i < text.len and n < w) {
            i += utf8SeqLen(text, i);
            n += 1;
        }
        try ends.append(gpa, i);
        start = i;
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

/// Lays out the visible result rows for a `cols`-wide terminal with `list_rows` result lines. The selected match soft-wraps at character boundaries to `cols - 2` characters per line; other matches occupy one truncated line. `scroll_in` is the previous top match index and the returned `scroll` keeps the selected match in view. When the selected match wraps to more lines than fit, its first `list_rows` visual lines are shown.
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
    const ends = try wrapEnds(gpa, entries[matches[s].index].text, content_width);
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

fn draw(
    gpa: std.mem.Allocator,
    tty: posix.fd_t,
    entries: []const Entry,
    matches: []const Match,
    query: []const u8,
    sel: usize,
    scroll: *usize,
) !void {
    const ws = getWinsize(tty);
    const rows: usize = @max(ws.row, 2);
    const cols: usize = @max(ws.col, 8);
    const box_rows = @min(max_box_rows, rows);
    const list_rows = box_rows - 1;
    const top_row = rows - box_rows + 1;

    const layout = try layoutRows(gpa, entries, matches, sel, scroll.*, cols, list_rows);
    defer gpa.free(layout.rows);
    scroll.* = layout.scroll;

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    var line_buf: [32]u8 = undefined;

    const shown_query = try sanitize(gpa, query);
    defer gpa.free(shown_query);

    const prompt_label = "fuzzy history> ";
    try out.appendSlice(gpa, try std.fmt.bufPrint(&line_buf, "\x1b[{d};1H", .{top_row}));
    const label_shown = @min(prompt_label.len, cols);
    try out.appendSlice(gpa, "\x1b[0;1m");
    try out.appendSlice(gpa, prompt_label[0..label_shown]);
    try out.appendSlice(gpa, "\x1b[0m");
    const remaining = cols - label_shown;
    var q_start: usize = 0;
    var q_width = displayWidth(shown_query);
    while (q_width > remaining and q_start < shown_query.len) {
        q_start += utf8SeqLen(shown_query, q_start);
        q_width -= 1;
    }
    try appendClipped(gpa, &out, shown_query[q_start..], remaining);
    try out.appendSlice(gpa, "\x1b[0m\x1b[K");

    var j: usize = 0;
    while (j < list_rows) : (j += 1) {
        try out.appendSlice(gpa, try std.fmt.bufPrint(&line_buf, "\x1b[{d};1H", .{top_row + 1 + j}));
        if (j < layout.rows.len) {
            const r = layout.rows[j];
            const m = matches[r.match];
            try renderRow(gpa, &out, entries[m.index].text, .{
                .query = query,
                .fold = m.fold,
                .matched = true,
                .selected = r.selected,
                .prefix = if (r.selected and r.start == 0) selection_prefix else plain_prefix,
                .max_width = if (r.clipped) cols else null,
                .start = r.start,
                .end = r.end,
            });
        }
        try out.appendSlice(gpa, "\x1b[K");
    }
    try writeAll(tty, out.items);
}

/// Erases the bottom box and restores the cursor saved by the startup sequence, leaving the screen above untouched.
fn clearBox(tty: posix.fd_t) void {
    const ws = getWinsize(tty);
    const rows: usize = @max(ws.row, 2);
    const box_rows = @min(max_box_rows, rows);
    const top_row = rows - box_rows + 1;
    var buf: [48]u8 = undefined;
    const seq = std.fmt.bufPrint(&buf, "\x1b[0m\x1b[{d};1H\x1b[J\x1b8\x1b[?25h", .{top_row}) catch return;
    writeAll(tty, seq) catch {};
}

/// Length of `query` after deleting one character, keeping a UTF-8 sequence whole.
fn backspaceLen(query: []const u8) usize {
    if (query.len == 0) return 0;
    var n = query.len - 1;
    while (n > 0 and (query[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

const Key = union(enum) {
    char: u8,
    backspace,
    up,
    down,
    accept,
    cancel,
    ignore,
    eof,
};

fn readByte(fd: posix.fd_t) !?u8 {
    var buf: [1]u8 = undefined;
    const n = posix.read(fd, &buf) catch |err| switch (err) {
        error.WouldBlock => return null,
        else => return err,
    };
    if (n == 0) return null;
    return buf[0];
}

fn pollReadable(fd: posix.fd_t, timeout_ms: i32) !bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const n = try posix.poll(&fds, timeout_ms);
    return n > 0;
}

/// A bare ESC cancels once no more bytes arrive within the timeout. ESC followed by a non-CSI byte is an Alt-key sequence and is ignored, not treated as a cancel.
fn parseEscape(fd: posix.fd_t) !Key {
    if (!(try pollReadable(fd, 30))) return .cancel;
    const b = (try readByte(fd)) orelse return .cancel;
    if (b != '[' and b != 'O') return .ignore;
    var final: u8 = 0;
    while (true) {
        if (!(try pollReadable(fd, 30))) return .ignore;
        const c = (try readByte(fd)) orelse return .ignore;
        if (c >= 0x40 and c <= 0x7e) {
            final = c;
            break;
        }
    }
    return switch (final) {
        'A' => .up,
        'B' => .down,
        else => .ignore,
    };
}

fn readKey(fd: posix.fd_t) !Key {
    const b = (try readByte(fd)) orelse return .eof;
    switch (b) {
        0x03 => return .cancel,
        0x0d, 0x0a => return .accept,
        0x7f, 0x08 => return .backspace,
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

    defer {
        clearBox(tty);
        posix.tcsetattr(tty, .FLUSH, orig) catch {};
        _ = posix.system.close(tty);
    }

    try writeAll(tty, "\x1b7\x1b[?25l");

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
            try draw(gpa, tty, entries, matches.items, query.items, sel, &scroll);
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
            .matched = true,
            .selected = false,
            .prefix = "",
            .max_width = null,
        });
        try out.append(gpa, '\n');
        try writeAll(posix.STDOUT_FILENO, out.items);
    }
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

    var list = std.ArrayList(u8).empty;
    errdefer list.deinit(gpa);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = posix.read(fd, &buf) catch return error.ReadFailed;
        if (n == 0) break;
        try list.appendSlice(gpa, buf[0..n]);
    }
    return list.toOwnedSlice(gpa);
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
        \\Keys: type to edit the query, Backspace deletes, Up/Down select, Enter picks, Esc or Ctrl-C cancels.
        \\The picker draws in a 10-line box at the bottom of the terminal and soft-wraps the selected command.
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
    try renderRow(gpa, &out, "ls hi", .{ .query = "hi", .matched = true });
    try std.testing.expectEqualStrings(
        "\x1b[0;1;32mls\x1b[0m \x1b[0;1;4mhi\x1b[0m",
        out.items,
    );

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "echo hi", .{ .query = "hi", .matched = true });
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
}

test "highlighting carries across wrapped segments" {
    const gpa = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);

    // Query "hw" matches the command's "h" (index 2) and the "w" (index 11).
    try renderRow(gpa, &out, "echo hello world", .{ .query = "hw", .matched = true, .start = 0, .end = 8 });
    try std.testing.expectEqualStrings(
        "\x1b[0;1;32mec\x1b[0;1;4;32mh\x1b[0;1;32mo\x1b[0m hel\x1b[0m",
        out.items,
    );

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "echo hello world", .{ .query = "hw", .matched = true, .start = 8, .end = 16 });
    try std.testing.expectEqualStrings("\x1b[0mlo \x1b[0;1;4mw\x1b[0morld\x1b[0m", out.items);

    out.clearRetainingCapacity();
    try renderRow(gpa, &out, "abcabc", .{ .selected = true, .start = 3, .end = 6, .prefix = plain_prefix });
    try std.testing.expectEqualStrings("\x1b[0;7m  \x1b[0;1;7;32mabc\x1b[0m", out.items);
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
    var keys: [8]Key = undefined;
    try readKeysFromBytes("a\x7f\x08\x1b[A\x1b[B\x0d\x0a\x03", &keys);
    try expectKey(.{ .char = 'a' }, keys[0]);
    try expectKey(.backspace, keys[1]);
    try expectKey(.backspace, keys[2]);
    try expectKey(.up, keys[3]);
    try expectKey(.down, keys[4]);
    try expectKey(.accept, keys[5]);
    try expectKey(.accept, keys[6]);
    try expectKey(.cancel, keys[7]);

    var app: [2]Key = undefined;
    try readKeysFromBytes("\x1bOA\x1bOB", &app);
    try expectKey(.up, app[0]);
    try expectKey(.down, app[1]);
}

test "removed keys are ignored" {
    var keys: [10]Key = undefined;
    try readKeysFromBytes("\t\x17\x15\x0c\x13\x12\x07\x1b[Z\x1b[5~\x1b[6~", &keys);
    for (keys) |k| try expectKey(.ignore, k);

    var seqs: [4]Key = undefined;
    try readKeysFromBytes("\x1b[3~\x1b[127;5u\x1b\x7f\x1b\x08", &seqs);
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
