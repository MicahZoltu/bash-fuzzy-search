//! The picker's matching: the query words a line is searched for, the newest-first match list, and the selection arithmetic over it.
//! Pure code: no I/O, no libc, and only `wire.zig`'s entry type beyond the standard library.

const std = @import("std");
const wire = @import("../wire.zig");

const Entry = wire.Entry;

/// One match: `index` is the entry's bash history index, the value the reply carries.
pub const Match = struct {
    index: usize,
};

/// Returns the next space-separated word of `query` from byte offset `at` and moves `at` past it, or null when no word remains.
/// It is the one place the split lives, so `matchesQuery` and `markMatches` walk the query identically.
pub fn nextWord(query: []const u8, at: *usize) ?[]const u8 {
    while (at.* < query.len and query[at.*] == ' ') at.* += 1;
    if (at.* >= query.len) return null;
    const start = at.*;
    while (at.* < query.len and query[at.*] != ' ') at.* += 1;
    return query[start..at.*];
}

/// First byte offset at or after `from` where `word` occurs contiguously in `line`, comparing ASCII case-insensitively, or null when it does not occur.
/// The search is greedy leftmost, so a word's run starts as early as it can and `markMatches` highlights the same bytes `matchesQuery` matched.
pub fn findWord(line: []const u8, from: usize, word: []const u8) ?usize {
    if (word.len == 0) return from;
    if (from > line.len) return null;
    var i = from;
    while (i + word.len <= line.len) : (i += 1) {
        var k: usize = 0;
        while (k < word.len and std.ascii.toLower(line[i + k]) == std.ascii.toLower(word[k])) k += 1;
        if (k == word.len) return i;
    }
    return null;
}

/// Whether every space-separated word of `query` occurs in `line` as one contiguous ASCII-case-insensitive run, each starting at or after the end of the previous word's run so runs never overlap; an empty or all-space query matches every line.
pub fn matchesQuery(line: []const u8, query: []const u8) bool {
    var at: usize = 0;
    var from: usize = 0;
    while (nextWord(query, &at)) |word| {
        const pos = findWord(line, from, word) orelse return false;
        from = pos + word.len;
    }
    return true;
}

/// Walks `entries` backwards so matches come newest first while `Match.index` stays the history index, which needs no mapping table because the shell is blocked inside the plugin's `pick` for the whole pick.
pub fn computeMatches(gpa: std.mem.Allocator, entries: []const Entry, query: []const u8) ![]Match {
    var list = std.ArrayList(Match).empty;
    errdefer list.deinit(gpa);
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        if (matchesQuery(entries[i].text, query)) try list.append(gpa, .{ .index = i });
    }
    return list.toOwnedSlice(gpa);
}

/// Null when no match is shown; a stale `sel` clamps the way `windowTop` clamps it.
pub fn selectedIndex(matches: []const Match, sel: usize) ?usize {
    if (matches.len == 0) return null;
    return matches[@min(sel, matches.len - 1)].index;
}

/// The selection after Up or Down among `n` matches: it moves one match and clamps at the first and last, so a held arrow key stops at either end instead of wrapping.
/// A `sel` at or past `n` clamps to the last match before the move, the way `windowTop` clamps it, so both directions start from the last match; an empty list has no selection to move.
pub fn moveSelection(sel: usize, n: usize, down: bool) usize {
    if (n == 0) return 0;
    const s = @min(sel, n - 1);
    if (down) return @min(s + 1, n - 1);
    return if (s == 0) 0 else s - 1;
}

test "query words must each appear in order as one contiguous run" {
    try std.testing.expect(!matchesQuery("docker", "dckr"));
    try std.testing.expect(matchesQuery("docker", "d c k r"));
    try std.testing.expect(matchesQuery("apple", "appl"));

    // Words must appear in query order, each as a contiguous run of the line.
    try std.testing.expect(matchesQuery("apple pie", "apple pie"));
    try std.testing.expect(!matchesQuery("pie apple", "apple pie"));

    // Matching ignores ASCII case in both directions.
    try std.testing.expect(matchesQuery("APPLE", "apple"));
    try std.testing.expect(matchesQuery("apple", "APPLE"));

    // An empty or all-space query matches every line, and a word may not reuse the previous run's bytes.
    try std.testing.expect(matchesQuery("anything", ""));
    try std.testing.expect(matchesQuery("anything", "   "));
    try std.testing.expect(!matchesQuery("ab", "ab b"));
}

test "matches come newest first and carry the history index" {
    const gpa = std.testing.allocator;
    const input = "apple\x00hello apple world\x00apple hello\x00app hello\x00";
    const entries = try wire.parseEntries(gpa, input);
    defer gpa.free(entries);
    const matches = try computeMatches(gpa, entries, "apple");
    defer gpa.free(matches);

    // Newest first: the newest match is reported first with its wire index, and "app hello" is absent because "apple" is one contiguous run.
    const expected = [_]usize{ 2, 1, 0 };
    try std.testing.expectEqual(expected.len, matches.len);
    for (expected, matches) |want, m| try std.testing.expectEqual(want, m.index);
    try std.testing.expectEqualStrings("apple hello", entries[matches[0].index].text);
    for (matches) |m| try std.testing.expect(!std.mem.eql(u8, entries[m.index].text, "app hello"));
}

test "matching is always case-insensitive" {
    const input = "APPLE PIE\x00apple pie\x00";
    const entries = try wire.parseEntries(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);

    // Both entries come back for the lowercase query, newest first, with no case-sensitive-first pass.
    const matches = try computeMatches(std.testing.allocator, entries, "apple");
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqualStrings("apple pie", entries[matches[0].index].text);
    try std.testing.expectEqualStrings("APPLE PIE", entries[matches[1].index].text);

    // The uppercase query matches both entries too.
    const upper = try computeMatches(std.testing.allocator, entries, "APPLE");
    defer std.testing.allocator.free(upper);
    try std.testing.expectEqual(@as(usize, 2), upper.len);
    try std.testing.expectEqualStrings("apple pie", entries[upper[0].index].text);
    try std.testing.expectEqualStrings("APPLE PIE", entries[upper[1].index].text);
}

test "selection clamps at the first and last match" {
    try std.testing.expectEqual(@as(usize, 1), moveSelection(0, 3, true));
    try std.testing.expectEqual(@as(usize, 2), moveSelection(1, 3, true));
    try std.testing.expectEqual(@as(usize, 2), moveSelection(2, 3, true));

    try std.testing.expectEqual(@as(usize, 1), moveSelection(2, 3, false));
    try std.testing.expectEqual(@as(usize, 0), moveSelection(1, 3, false));
    try std.testing.expectEqual(@as(usize, 0), moveSelection(0, 3, false));

    try std.testing.expectEqual(@as(usize, 0), moveSelection(0, 0, true));
    try std.testing.expectEqual(@as(usize, 0), moveSelection(0, 0, false));

    // A stale selection past the end is clamped to the last match before the move, so down stays there and up steps to the match before it.
    try std.testing.expectEqual(@as(usize, 2), moveSelection(5, 3, true));
    try std.testing.expectEqual(@as(usize, 1), moveSelection(5, 3, false));
}

test "a selection past the last match clamps to the last match's index" {
    const matches = [_]Match{ .{ .index = 7 }, .{ .index = 3 } };

    // The selection points at the second match, and a stale selection past the end clamps to it, so no out-of-range index reaches the reply.
    try std.testing.expectEqual(@as(?usize, 7), selectedIndex(&matches, 0));
    try std.testing.expectEqual(@as(?usize, 3), selectedIndex(&matches, 1));
    try std.testing.expectEqual(@as(?usize, 3), selectedIndex(&matches, 5));

    // An empty match list selects nothing.
    try std.testing.expect(selectedIndex(&[_]Match{}, 0) == null);
}
