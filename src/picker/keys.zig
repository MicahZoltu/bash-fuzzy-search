const std = @import("std");

pub const Key = union(enum) {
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

pub const word_delete_params = [_][]const u8{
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

pub fn escapeIntro(b: u8) ?Key {
    if (b == 0x7f or b == 0x08) return .delete_word;
    if (b != '[' and b != 'O') return .ignore;
    return null;
}

/// `CSI 3 ~` is Delete: its parameter string is `3`, which no `word_delete_params` entry equals, so the modified Ctrl- and Alt-Backspace sequences stay word deletion.
/// `CSI 3 u` stays ignored: the kitty keyboard protocol's `u` form carries a codepoint, so it reports codepoint 3 and is no Delete report.
pub fn escapeKey(final: u8, params: []const u8) Key {
    switch (final) {
        'A' => return .up,
        'B' => return .down,
        '~' => {
            if (std.mem.eql(u8, params, "3")) return .delete;
        },
        'u' => {},
        else => return .ignore,
    }
    for (word_delete_params) |p| {
        if (std.mem.eql(u8, params, p)) return .delete_word;
    }
    return .ignore;
}

pub fn backspaceLen(query: []const u8) usize {
    if (query.len == 0) return 0;
    var n = query.len - 1;
    while (n > 0 and (query[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

pub fn wordDeleteLen(query: []const u8) usize {
    var end = query.len;
    while (end > 0 and (query[end - 1] == ' ' or query[end - 1] == '\t')) end -= 1;
    while (end > 0 and query[end - 1] != ' ' and query[end - 1] != '\t') end -= 1;
    return end;
}

pub fn isTypedQueryByte(b: u8) bool {
    return b >= 0x20 and b != 0x7f;
}

test "backspace deletes one character" {
    try std.testing.expectEqualStrings("git commit --amend -m wi", "git commit --amend -m wip"[0..backspaceLen("git commit --amend -m wip")]);
    try std.testing.expectEqualStrings("é", "éx"[0..backspaceLen("éx")]);
    try std.testing.expectEqualStrings("", "x"[0..backspaceLen("x")]);
    try std.testing.expectEqualStrings("", ""[0..backspaceLen("")]);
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
