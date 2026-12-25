//! The box: its geometry, the result rows the window shows, and the rows and frames drawn from them.
//! Pure code: no I/O, no libc, and only `wire.zig`'s entry type and the picker's `match.zig` and `text.zig` beyond the standard library.

const std = @import("std");
const wire = @import("../wire.zig");
const match = @import("match.zig");
const text = @import("text.zig");

const Entry = wire.Entry;
const Match = match.Match;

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
    const line = try text.sanitize(gpa, raw_line);
    defer gpa.free(line);

    const styles = try gpa.alloc(text.Style, line.len);
    defer gpa.free(styles);
    for (styles) |*s| s.* = .{};
    text.applySyntax(line, styles);

    if (opts.query.len > 0) text.markMatches(line, opts.query, styles);
    if (opts.selected) {
        for (styles) |*s| s.reverse = true;
    }

    var buf: [16]u8 = undefined;
    if (opts.prefix.len > 0) {
        try out.appendSlice(gpa, text.escapeStyle(.{ .reverse = opts.selected }, &buf));
        try out.appendSlice(gpa, opts.prefix);
    }

    const seg_start = @min(opts.start, line.len);
    var seg_end = @min(opts.end orelse line.len, line.len);
    if (seg_end < seg_start) seg_end = seg_start;

    var emit_end = seg_end;
    var show_ellipsis = false;
    if (opts.max_width) |mw| {
        const avail = if (mw > opts.prefix.len) mw - opts.prefix.len else 0;
        if (text.displayWidth(line[seg_start..seg_end]) > avail) {
            emit_end = seg_start + text.columnOffset(line[seg_start..seg_end], if (avail > 0) avail - 1 else 0);
            show_ellipsis = avail > 0;
        }
    }

    var cur: ?text.Style = null;
    var i: usize = seg_start;
    while (i < emit_end) {
        const seq_len = text.utf8SeqLen(line, i);
        var k: usize = 0;
        while (k < seq_len) : (k += 1) {
            const s = styles[i + k];
            const changed = if (cur) |c| !std.meta.eql(c, s) else true;
            if (changed) {
                try out.appendSlice(gpa, text.escapeStyle(s, &buf));
                cur = s;
            }
            try out.append(gpa, line[i + k]);
        }
        i += seq_len;
    }
    if (show_ellipsis) {
        const changed = if (cur) |c| !std.meta.eql(c, text.Style{}) else true;
        if (changed) try out.appendSlice(gpa, text.escapeStyle(.{}, &buf));
        try out.appendSlice(gpa, "…");
    }
    try out.appendSlice(gpa, text.escapeStyle(.{}, &buf));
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

/// Bytes one row's prefix buffer needs, sized for the widest rank a `usize` can carry: a match list holds at most `std.math.maxInt(usize)` matches, so no frame's prefix is wider and the buffer cannot be overrun whatever the history's size.
const max_prefix_bytes: usize = prefixWidth(std.math.maxInt(usize));

/// Writes one result row's prefix into `buf` and returns its `width + 2` columns: `>` or a space, the 1-based `rank` right-aligned in `width` columns, then one space.
/// A `null` rank writes spaces, blanking the marker as well as the rank field, which is what a wrapped continuation line of the selected row carries so the marker and the rank appear once per match.
/// The prefix holds only a space, `>` and digits, so its byte length is the display width it spends; the caller's preconditions on `width` and `buf` are asserted in safe builds only.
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

/// Index of the first match in the window of `list_rows` rows the results box can show that includes selection `sel` among `n` matches, where the selected match's text wraps into `wrapped_rows` lines.
/// The window aims to put the clamped selection `s = @min(sel, n - 1)` on its middle row `(list_rows - 1) / 2` and clamps at the first and last match; the selected block wins over the bottom clamp when it cannot fit at the end of the list, and a `sel` at or past `n` gets the last match's window.
/// An empty list or a zero `list_rows` yields 0.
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

/// Lays out the visible result rows for a `cols`-wide terminal with `list_rows` result lines: the selected match soft-wraps at character boundaries into the columns left after its prefix, other matches occupy one truncated line, and segments are measured on the sanitised text, because that is what the rows draw.
/// The guarantee that a row stays within `cols` display columns holds only while `prefixWidth(matches.len) + 2 <= cols`: below that the content width floors at one and a wide character can draw the selected row up to `prefixWidth(matches.len) + 2` columns wide.
/// That row overwrites the last columns instead of wrapping, because autowrap is disabled, and a clipped row above the floor draws only its prefix.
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
    const shown = try text.sanitize(gpa, entries[matches[s].index].text);
    defer gpa.free(shown);
    const ends = try text.wrapEnds(gpa, shown, content_width);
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

pub const BoxGeometry = struct {
    cols: usize,
    box_rows: usize,
    list_rows: usize,
};

/// Geometry of the box: its usable width, all of its rows including the query line, and the result rows below that line.
/// The box reserves its own rows below the prompt line, so the terminal's height only limits how tall it may be — `max_box_rows` rows, always leaving the prompt line above them on screen.
pub fn boxGeometry(rows: usize, cols: usize) BoxGeometry {
    const box_rows = @min(max_box_rows, @max(rows, 2) - 1);
    return .{ .cols = @max(cols, 8), .box_rows = box_rows, .list_rows = box_rows - 1 };
}

/// Appends a cursor-up move of `lines` rows; zero emits nothing, because a terminal reads `CSI 0 A` as one row.
fn appendCursorUp(gpa: std.mem.Allocator, out: *std.ArrayList(u8), lines: usize) !void {
    if (lines == 0) return;
    var buf: [24]u8 = undefined;
    try out.appendSlice(gpa, std.fmt.bufPrint(&buf, "\x1b[{d}A", .{lines}) catch unreachable);
}

/// Appends the sequence that opens the box: the cursor is hidden, autowrap is turned off so a row a terminal draws wider than it was measured overwrites its own last column instead of wrapping, and `box_rows` line feeds create fresh rows below the prompt line, scrolling the screen when it is full rather than overwriting what is already there.
/// The cursor ends on the box's last row in column 1, which is the anchor every later move is measured from.
pub fn appendBoxOpen(gpa: std.mem.Allocator, out: *std.ArrayList(u8), box_rows: usize) !void {
    try out.appendSlice(gpa, "\x1b[?25l\x1b[?7l");
    for (0..box_rows) |_| try out.appendSlice(gpa, "\r\n");
}

/// Appends the sequence that closes the box: from the box's last row it walks up to the box's first row and erases the reserved rows one at a time, so it never touches a row below the box, then steps onto the prompt line and restores autowrap and the cursor.
pub fn appendBoxClose(gpa: std.mem.Allocator, out: *std.ArrayList(u8), box_rows: usize) !void {
    try out.appendSlice(gpa, "\x1b[0m\r");
    try appendCursorUp(gpa, out, box_rows - 1);
    for (0..box_rows) |i| {
        if (i > 0) try out.appendSlice(gpa, "\x1b[1B");
        try out.appendSlice(gpa, "\x1b[2K");
    }
    try appendCursorUp(gpa, out, box_rows);
    try out.appendSlice(gpa, "\r\x1b[?7h\x1b[?25h");
}

/// How `renderFrame` renders one laid-out row: the segment, the rank `prefix` that `rowPrefix` built, and the width cap that clips a single-line match.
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

/// Renders one frame of the box into `out`, moving only relative to the cursor: it starts from the box's last row, walks the box's own rows with line feeds, clears each row before drawing it, and parks the cursor on the last row in column 1.
/// No absolute row is addressed, so the frame lands in the reserved rows wherever the screen has scrolled to.
pub fn renderFrame(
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

    const shown_query = try text.sanitize(gpa, query);
    defer gpa.free(shown_query);

    const prompt_label = "fuzzy history> ";
    const label_shown = @min(prompt_label.len, geo.cols);
    try out.appendSlice(gpa, "\x1b[0;1m");
    try out.appendSlice(gpa, prompt_label[0..label_shown]);
    try out.appendSlice(gpa, "\x1b[0m");
    // The label shares the query line, so a query wider than what is left drops its leading columns instead of wrapping.
    const remaining = geo.cols - label_shown;
    try out.appendSlice(gpa, shown_query[text.columnOffset(shown_query, text.displayWidth(shown_query) -| remaining)..]);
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

test "duplicate entries survive the wire and keep their own indices and rows" {
    const gpa = std.testing.allocator;

    // The same command run twice, as bash stores it, beside one entry that does not match.
    const sent = [_]wire.Entry{ .{ .text = "echo one" }, .{ .text = "echo one" }, .{ .text = "ls" } };
    const frame = try wire.marshalEntries(gpa, &sent);
    defer gpa.free(frame);
    const entries = try wire.parseEntries(gpa, frame);
    defer gpa.free(entries);

    // Both copies arrive as their own entries at indices 0 and 1, so neither is merged or dropped in the framing.
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("echo one", entries[0].text);
    try std.testing.expectEqualStrings("echo one", entries[1].text);
    try std.testing.expectEqualStrings("ls", entries[2].text);

    // The match list keeps both copies, newest first, each with its own history index: Delete removes every copy of the selected command, which needs a row for each copy.
    const matches = try match.computeMatches(gpa, entries, "echo");
    defer gpa.free(matches);
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqual(@as(usize, 1), matches[0].index);
    try std.testing.expectEqual(@as(usize, 0), matches[1].index);

    // Both copies are laid out as two rows with two ranks, so the box shows the duplicate instead of hiding the copy the selection cannot reach.
    const rows = try layoutRows(gpa, entries, matches, 0, 40, 9);
    defer gpa.free(rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(@as(usize, 1), rows[0].rank().?);
    try std.testing.expectEqual(@as(usize, 2), rows[1].rank().?);
    try std.testing.expect(rows[0].match != rows[1].match);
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
        const len = text.utf8SeqLen(rendered, i);
        n += text.charCols(rendered, i, len);
        i += len;
    }
    return n;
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

test "a multi-line entry renders on one row with a space for its newline" {
    const gpa = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);

    // sanitize turns the newline into one space, so the entry is one row and the newline never reaches the box.
    try renderRow(gpa, &out, "echo one\necho two", .{});
    try std.testing.expect(std.mem.indexOf(u8, out.items, "one echo two") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.items, '\n') == null);
    try std.testing.expectEqual(text.displayWidth("echo one echo two"), renderedWidth(out.items));

    const input = "echo one\x00echo one\necho two\x00";
    const entries = try wire.parseEntries(gpa, input);
    defer gpa.free(entries);
    const matches = try match.computeMatches(gpa, entries, "two");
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

test "wrapping measures the sanitised text so rows stay within the box" {
    const gpa = std.testing.allocator;
    const input = "\xc2\x9b\xc2\x9b\xc2\x9b\xc2\x9b\x00";
    const entries = try wire.parseEntries(gpa, input);
    defer gpa.free(entries);
    const matches = try match.computeMatches(gpa, entries, "");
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
    const input = "short\x000123456789abcdefghij\x00other\x00";
    const entries = try wire.parseEntries(gpa, input);
    defer gpa.free(entries);
    const matches = try match.computeMatches(gpa, entries, "");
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

    const empty_matches = try match.computeMatches(gpa, entries, "zzz");
    defer gpa.free(empty_matches);
    const rows4 = try layoutRows(gpa, entries, empty_matches, 0, 12, 9);
    defer gpa.free(rows4);
    try std.testing.expectEqual(@as(usize, 0), rows4.len);
}

test "the visible window follows the selection, scrolls to the ends, and shows short lists whole" {
    const gpa = std.testing.allocator;
    const cols: usize = 40;

    // Fifteen single-line entries at the box's tallest list height.
    const input = "a\x00b\x00c\x00d\x00e\x00f\x00g\x00h\x00i\x00j\x00k\x00l\x00m\x00n\x00o\x00";
    const entries = try wire.parseEntries(gpa, input);
    defer gpa.free(entries);
    const matches = try match.computeMatches(gpa, entries, "");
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

    const four = try wire.parseEntries(gpa, "a\x00b\x00c\x00d\x00");
    defer gpa.free(four);
    const four_matches = try match.computeMatches(gpa, four, "");
    defer gpa.free(four_matches);
    const short = try layoutRows(gpa, four, four_matches, 3, cols, 9);
    defer gpa.free(short);
    try std.testing.expectEqual(@as(usize, 4), short.len);
    try std.testing.expectEqual(@as(usize, 0), short[0].match);

    const nine = try wire.parseEntries(gpa, "a\x00b\x00c\x00d\x00e\x00f\x00g\x00h\x00i\x00");
    defer gpa.free(nine);
    const nine_matches = try match.computeMatches(gpa, nine, "");
    defer gpa.free(nine_matches);
    const exact = try layoutRows(gpa, nine, nine_matches, 8, cols, 9);
    defer gpa.free(exact);
    try std.testing.expectEqual(@as(usize, 9), exact.len);
    try std.testing.expectEqual(@as(usize, 0), exact[0].match);

    const none = try match.computeMatches(gpa, entries, "zzz");
    defer gpa.free(none);
    const empty = try layoutRows(gpa, entries, none, 0, cols, 9);
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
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

test "a box with no result rows lays out nothing and draws only its query line" {
    const gpa = std.testing.allocator;
    const entries = try wire.parseEntries(gpa, "short\x00other\x00");
    defer gpa.free(entries);
    const matches = try match.computeMatches(gpa, entries, "");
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
    const entries = try wire.parseEntries(gpa, "ls\x00pwd\x00");
    defer gpa.free(entries);
    const none = try match.computeMatches(gpa, entries, "zzz");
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
    const input = "0123456789abcdefghijklmnopqrstuvwxyz\x00a\x00b\x00";
    const entries = try wire.parseEntries(gpa, input);
    defer gpa.free(entries);
    const matches = try match.computeMatches(gpa, entries, "");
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
    const input = "0123456789abcdefghij\x00short\x00";
    const entries = try wire.parseEntries(gpa, input);
    defer gpa.free(entries);
    const matches = try match.computeMatches(gpa, entries, "");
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
    const input = "ls\x00pwd\x00echo a\x00echo b\x00echo c\x00echo d\x00echo e\x00echo f\x00echo g\x00echo h\x00echo i\x00echo j\x00";
    const entries = try wire.parseEntries(gpa, input);
    defer gpa.free(entries);
    const matches = try match.computeMatches(gpa, entries, "");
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

test "a frame addresses no absolute row and leaves the cursor on the box's last row" {
    const gpa = std.testing.allocator;
    const input = "short\x000123456789abcdefghij\x00other\x00";
    const entries = try wire.parseEntries(gpa, input);
    defer gpa.free(entries);
    const matches = try match.computeMatches(gpa, entries, "");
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

    try std.testing.expectEqual(@as(usize, 4), text.displayWidth("命令"));
    try std.testing.expectEqual(@as(usize, 3), text.displayWidth("a😀"));
    try std.testing.expectEqual(@as(usize, 6), text.columnOffset("命令名", 4));
    // A character wider than the whole budget yields the start of the text, and wrapping moves by that character itself.
    try std.testing.expectEqual(@as(usize, 0), text.columnOffset("命令名", 1));
    const narrow = try text.wrapEnds(gpa, "命令名", 1);
    defer gpa.free(narrow);
    try std.testing.expectEqualSlices(usize, &[_]usize{ 3, 6, 9 }, narrow);

    const entries = try wire.parseEntries(gpa, "echo 命令名 😀\x00");
    defer gpa.free(entries);
    const matches = try match.computeMatches(gpa, entries, "e");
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
