//! The history file's line accounting, in the two units readline disagrees on: its read side counts the file's non-timestamp physical lines and its write side counts entries.
//! Pure: every rule takes plain values, so no fake `Syms` is needed to test one and the entries themselves stay with the caller that reads them out of readline.

const std = @import("std");

/// The lines an entry text occupies when `write_history` writes it followed by a newline: one plus each newline inside the text.
/// It is the unit readline's read side counts, so the `#<epoch>` line a timestamped write puts before each entry adds nothing, and a text line that looks like a timestamp counts like any other line.
pub fn countLines(bytes: []const u8) usize {
    return 1 + std.mem.count(u8, bytes, "\n");
}

/// The lines the entries take once `write_history` writes them, accumulated one entry at a time: an entry with no text adds nothing, since `write_history` writes nothing for it.
/// On readline 8.2 under bash 5.2.37 a file of 7 timestamped entries, six one-line and one three lines long, reports 9, and a `read_history_range` from 9 reads nothing there while a `from` of 6 reads the three-line entry whole.
pub const EntryLines = struct {
    total: usize = 0,

    /// Counts the entry whose text is `text`, which is null for an entry readline holds with no line.
    pub fn add(self: *EntryLines, text: ?[]const u8) void {
        const line = text orelse return;
        self.total += countLines(line);
    }
};

/// The file offset a reload leaves in `history_lines_in_file`, 0 when the read failed so a counter left at an earlier read's value cannot hide what other shells append.
pub fn reloadOffset(read_ok: bool, lines_read_from_file: c_int) c_int {
    return if (read_ok) lines_read_from_file else 0;
}

/// The `HISTFILESIZE` limit the shell's value names, or null when the value is not a number or names a negative count, which are both limits the shell did not set and so truncate nothing.
pub fn histfilesizeLimit(value: []const u8) ?c_int {
    const limit = std.fmt.parseInt(c_int, value, 10) catch return null;
    if (limit < 0) return null;
    return limit;
}

/// The line count a rewrite leaves after `history_truncate_file`: a truncation that succeeded kept the last `limit` of the file's lines, so the count becomes the smaller of the lines written and the limit.
/// A failed truncation keeps the full count, because a clamp below the file's real line count would let the next `history -n` re-read the tail. `limit` is non-negative, as `histfilesizeLimit` hands it out.
pub fn truncatedLineCount(lines: usize, truncate_ok: bool, limit: c_int) usize {
    if (!truncate_ok) return lines;
    return @min(lines, @as(usize, @intCast(limit)));
}

test "count lines counts the lines an entry text is written as, timestamp lines excluded" {
    try std.testing.expectEqual(@as(usize, 1), countLines("echo one"));
    try std.testing.expectEqual(@as(usize, 2), countLines("echo one\necho two"));
    try std.testing.expectEqual(@as(usize, 4), countLines("cat <<EOF\nhi\nEOF\n"));
    // A text line that looks like a `#<epoch>` timestamp is still text: nothing here parses one.
    try std.testing.expectEqual(@as(usize, 2), countLines("#1700000000\necho one"));
}

test "the rewrite counts the lines the entries take and none for an entry with no text" {
    var lines = EntryLines{};
    lines.add("echo one");
    lines.add(null);
    lines.add("cat <<EOF\nhi\nEOF\n");
    try std.testing.expectEqual(@as(usize, 5), lines.total);

    const empty = EntryLines{};
    try std.testing.expectEqual(@as(usize, 0), empty.total);
}

test "a failed read leaves the file offset at zero" {
    try std.testing.expectEqual(@as(c_int, 10), reloadOffset(true, 10));
    try std.testing.expectEqual(@as(c_int, 0), reloadOffset(false, 10));
}

test "a truncation clamps the line count only when the truncation succeeded" {
    try std.testing.expectEqual(@as(usize, 2), truncatedLineCount(5, true, 2));
    try std.testing.expectEqual(@as(usize, 5), truncatedLineCount(5, true, 10));
    try std.testing.expectEqual(@as(usize, 0), truncatedLineCount(5, true, 0));
    try std.testing.expectEqual(@as(usize, 5), truncatedLineCount(5, false, 2));
}

test "a HISTFILESIZE that names no line count sets no limit" {
    try std.testing.expectEqual(@as(?c_int, 2), histfilesizeLimit("2"));
    try std.testing.expectEqual(@as(?c_int, 0), histfilesizeLimit("0"));
    try std.testing.expect(histfilesizeLimit("many") == null);
    try std.testing.expect(histfilesizeLimit("-3") == null);
}
