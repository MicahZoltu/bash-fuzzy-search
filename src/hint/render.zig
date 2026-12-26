//! The escape sequences the hint draws with, and the bytes one redisplay writes for a suffix clipped to the columns left on the row.
//! Pure: no I/O, no libc and no bash or readline ABI.

const std = @import("std");

/// Saves the cursor and dims, so the hint is painted over the row rather than into the line.
const ghost_open = "\x1b7\x1b[2m";

/// Restores the attribute and returns the cursor to the start of the hint.
const ghost_close = "\x1b[0m\x1b8";

/// Erases a hint a previous redisplay left, from the cursor to the end of the row.
pub const seq_erase = "\x1b[K";

/// The bytes `seqGhost` writes around the suffix it is given: `ghost_open` and `ghost_close`, which every buffer `seqGhost` writes into has to hold besides the text.
pub const ghost_overhead_bytes: usize = ghost_open.len + ghost_close.len;

/// Builds the bytes that draw `suffix` dimmed from the cursor: `ghost_open`, the longest prefix that fits `avail` columns and `buf`, then `ghost_close`.
/// Every byte reaching here is printable ASCII, so one byte is one column.
/// Returns an empty slice when no byte of `suffix` fits or `buf` cannot hold the surrounding sequences, so the caller has nothing to draw.
pub fn seqGhost(buf: []u8, suffix: []const u8, avail: usize) []const u8 {
    if (buf.len < ghost_overhead_bytes) return buf[0..0];
    const text = suffix[0..@min(@min(suffix.len, avail), buf.len - ghost_overhead_bytes)];
    if (text.len == 0) return buf[0..0];
    @memcpy(buf[0..ghost_open.len], ghost_open);
    @memcpy(buf[ghost_open.len..][0..text.len], text);
    @memcpy(buf[ghost_open.len + text.len ..][0..ghost_close.len], ghost_close);
    return buf[0 .. ghost_open.len + text.len + ghost_close.len];
}

test "the hint sequence dims the clipped suffix between a cursor save and restore" {
    var buf: [32]u8 = undefined;

    try std.testing.expectEqualStrings("\x1b7\x1b[2m -la\x1b[0m\x1b8", seqGhost(&buf, " -la", 10));
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -l\x1b[0m\x1b8", seqGhost(&buf, " -la", 3));
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -\x1b[0m\x1b8", seqGhost(&buf, " -la", 2));
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -la \x1b[0m\x1b8", seqGhost(&buf, " -la ", 10));

    try std.testing.expectEqual(@as(usize, 0), seqGhost(&buf, " -la", 0).len);
    try std.testing.expectEqual(@as(usize, 0), seqGhost(&buf, "", 10).len);

    var tight: [14]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -\x1b[0m\x1b8", seqGhost(&tight, " -la", 10));

    var too_short: [12]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), seqGhost(&too_short, " -la", 10).len);
}
