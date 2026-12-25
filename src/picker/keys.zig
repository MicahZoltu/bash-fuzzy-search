//! The picker's key vocabulary: the key a terminal's bytes decode to, the CSI sequences the modifier keys arrive as, and the query lengths Backspace and word deletion cut to.
//! Pure code: no I/O, no libc and no dependency beyond the standard library.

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

/// CSI parameter strings that terminals send for Ctrl-Backspace or Alt-Backspace: both the kitty keyboard protocol (`CSI key;mod u`) and xterm's `modifyOtherKeys` (`CSI 27;mod;key~`) report the deleted key as 3, 8 or 127 with the Ctrl (5) or Alt (3) modifier, so the table covers every combination of those keys and modifiers.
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

/// The key `ESC` followed by `b` is, or null when `b` opens a CSI sequence whose final byte and parameters decide.
pub fn escapeIntro(b: u8) ?Key {
    if (b == 0x7f or b == 0x08) return .delete_word;
    if (b != '[' and b != 'O') return .ignore;
    return null;
}

/// The key a CSI sequence is, from its final byte and parameter bytes.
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

/// Length of `query` after deleting one character, keeping a UTF-8 sequence whole.
pub fn backspaceLen(query: []const u8) usize {
    if (query.len == 0) return 0;
    var n = query.len - 1;
    while (n > 0 and (query[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

/// Length of `query` after deleting the last word, keeping a UTF-8 sequence whole: spaces and tabs after it go with it, so `git commit --amend -m wip` becomes `git commit --amend -m ` and the next call removes `-m`.
/// An empty query, or one of spaces and tabs only, yields 0.
pub fn wordDeleteLen(query: []const u8) usize {
    var end = query.len;
    while (end > 0 and (query[end - 1] == ' ' or query[end - 1] == '\t')) end -= 1;
    while (end > 0 and query[end - 1] != ' ' and query[end - 1] != '\t') end -= 1;
    return end;
}

/// Whether `b` is a byte a typed query holds: `readKey` turns each such byte into `.char` and `initialQuery` keeps each one, while `0x7f` is Backspace and every byte below `0x20` is a key or ignored.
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
