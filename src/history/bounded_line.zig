const std = @import("std");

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
