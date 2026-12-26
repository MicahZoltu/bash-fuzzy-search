const std = @import("std");

const ghost_open = "\x1b7\x1b[2m";

const ghost_close = "\x1b[0m\x1b8";

pub const seq_erase = "\x1b[K";

pub const ghost_overhead_bytes: usize = ghost_open.len + ghost_close.len;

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
