//! One history entry's line read as a plain pointer: the bytes of it a caller can use, bounded to a limit the caller names.
//! Pure: the text arrives as a C string argument, so nothing importing this reaches the readline symbol table or the bash ABI.

const std = @import("std");

/// The line of a history entry over the first `limit` bytes of it, or null when its sentinel lies past them.
pub fn boundedLine(text: [*:0]const u8, limit: usize) ?[:0]const u8 {
    for (0..limit) |n| {
        if (text[n] == 0) return text[0..n :0];
    }
    return null;
}

test "a line is bounded to the bytes a caller can use and refused when its sentinel is past them" {
    var text = "echo one".*;

    try std.testing.expectEqualStrings("echo one", boundedLine(&text, text.len + 1).?);
    try std.testing.expectEqual(@as(usize, text.len), boundedLine(&text, 1 << 20).?.len);

    try std.testing.expect(boundedLine(&text, text.len) == null);
    try std.testing.expect(boundedLine(&text, 1) == null);
}
