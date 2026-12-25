//! The history file's line accounting, in the two units readline disagrees on: its read side counts the file's non-timestamp physical lines and its write side counts entries.
//! Pure: every rule takes plain values, so no fake `Syms` is needed to test one.

const std = @import("std");
const abi = @import("../bash/abi.zig");

/// The lines an entry text occupies when `write_history` writes it followed by a newline: one plus each newline inside the text.
/// It is the unit readline's read side counts, so the `#<epoch>` line a timestamped write puts before each entry adds nothing, and a text line that looks like a timestamp counts like any other line.
pub fn countLines(bytes: []const u8) usize {
    return 1 + std.mem.count(u8, bytes, "\n");
}

/// The lines the entries take once `write_history` writes them, and nothing for an entry with no text, which `write_history` writes nothing for; a null entry ends the list, as it does in `historyEntries`.
/// On readline 8.2 under bash 5.2.37 a file of 7 timestamped entries, six one-line and one three lines long, reports 9, and a `read_history_range` from 9 reads nothing there while a `from` of 6 reads the three-line entry whole.
pub fn historyLineCount(entries: []const ?*abi.HistEntry) usize {
    var lines: usize = 0;
    for (entries) |maybe| {
        const entry = maybe orelse break;
        const line = entry.line orelse continue;
        lines += countLines(std.mem.span(line));
    }
    return lines;
}

/// The file offset a reload leaves for the next `history -n`: the lines the read scanned, or 0 when the read failed, because a counter a readline left at an earlier read's value would sit above the file's start and hide what other shells append.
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
    // A single-line entry takes one line and each newline inside the text adds one, including a trailing newline: these are the non-timestamp physical lines `read_history_range` counts.
    try std.testing.expectEqual(@as(usize, 1), countLines("echo one"));
    try std.testing.expectEqual(@as(usize, 2), countLines("echo one\necho two"));
    try std.testing.expectEqual(@as(usize, 4), countLines("cat <<EOF\nhi\nEOF\n"));
    // The `#<epoch>` line bash writes before an entry is no entry's text, so nothing here counts one; a text line that itself looks like a timestamp is text, and the function reads no further into the meaning of a line than that.
    try std.testing.expectEqual(@as(usize, 2), countLines("#1700000000\necho one"));
}

test "the rewrite counts the lines the entries take and none for an entry with no text" {
    var one = "echo one".*;
    var multi = "cat <<EOF\nhi\nEOF\n".*;
    var hidden = "echo hidden".*;
    var one_entry = abi.HistEntry{ .line = &one, .timestamp = null, .data = null };
    var blank_entry = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    var multi_entry = abi.HistEntry{ .line = &multi, .timestamp = null, .data = null };
    var hidden_entry = abi.HistEntry{ .line = &hidden, .timestamp = null, .data = null };

    // The entries take 1, none and 4 lines: an entry with no text is skipped rather than counted as the line `write_history` never writes.
    const entries = [_]?*abi.HistEntry{ &one_entry, &blank_entry, &multi_entry };
    try std.testing.expectEqual(@as(usize, 5), historyLineCount(&entries));

    // A null entry ends the list, so an entry stored past it adds nothing even though it holds text.
    const terminated = [_]?*abi.HistEntry{ &one_entry, null, &hidden_entry };
    try std.testing.expectEqual(@as(usize, 1), historyLineCount(&terminated));
}

test "a failed read leaves the file offset at zero" {
    // A read that succeeded hands the next `history -n` the lines readline counted; one that failed hands it 0 rather than the counter a readline left behind.
    try std.testing.expectEqual(@as(c_int, 10), reloadOffset(true, 10));
    try std.testing.expectEqual(@as(c_int, 0), reloadOffset(false, 10));
}

test "a truncation clamps the line count only when the truncation succeeded" {
    // A truncation that succeeded keeps the last `limit` lines, so the count becomes the limit where that is the smaller; a failed one leaves every line that was written.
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
