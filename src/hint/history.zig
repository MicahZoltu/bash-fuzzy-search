//! The history hint source: the newest entry readline holds that extends the typed line.
//! Pure: the entries arrive as a slice and nothing here touches readline, so a test walks a plain array of entries.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const store = @import("../history/store.zig");
const policy = @import("policy.zig");

/// What the history source answers for the typed line: the entry that extends it, or nothing.
pub const Answer = union(enum) {
    nothing,
    /// The whole entry the typed line extends; `policy.ghostSuffix` cuts the tail a hint draws from it.
    line: [:0]const u8,
};

/// The newest entry in `entries` that starts with `line` and is longer, walked newest first; a null entry ends the walk and an entry with no line is skipped.
/// An entry is read no further than `line.len + policy.ghost_max_bytes + 1` bytes, the longest suffix a hint draws plus its sentinel, and one with no sentinel inside them is passed over.
/// The answer's line keeps the entry's own sentinel, so a caller hands a suffix of it straight back to readline without copying it.
pub fn findHistoryGhost(line: []const u8, entries: []const ?*abi.HistEntry) Answer {
    const limit = line.len + policy.ghost_max_bytes + 1;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = entries[i] orelse break;
        const text = entry.line orelse continue;
        const candidate = store.boundedLine(text, limit) orelse continue;
        if (policy.ghostSuffix(line, candidate) == null) continue;
        if (!policy.classifyLine(candidate)) continue;
        return .{ .line = candidate };
    }
    return .nothing;
}

/// The entry an answer holds, or null when history answered nothing, so a test names only the line it expects.
fn answered(answer: Answer) ?[:0]const u8 {
    return switch (answer) {
        .nothing => null,
        .line => |line| line,
    };
}

test "history entries are walked newest first and a null entry ends the walk" {
    var older_text = "echo older".*;
    var wide_text = "echo 命令".*;
    var newest_text = "echo newest".*;
    const older_line: [*:0]u8 = &older_text;
    const wide_line: [*:0]u8 = &wide_text;
    const newest_line: [*:0]u8 = &newest_text;

    var without_line = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    var older = abi.HistEntry{ .line = older_line, .timestamp = null, .data = null };
    var wide = abi.HistEntry{ .line = wide_line, .timestamp = null, .data = null };
    var newest = abi.HistEntry{ .line = newest_line, .timestamp = null, .data = null };

    // Oldest first, the order `history_list` stores the entries in, with a null entry where the list has a hole.
    const entries = [_]?*abi.HistEntry{ &without_line, &older, null, &wide, &newest };
    try std.testing.expectEqualStrings("echo newest", answered(findHistoryGhost("echo ", &entries)).?);
    try std.testing.expectEqualStrings("echo newest", answered(findHistoryGhost("echo n", &entries)).?);
    try std.testing.expect(answered(findHistoryGhost("echo newest", &entries)) == null);
    try std.testing.expect(answered(findHistoryGhost("zzz", &entries)) == null);
    try std.testing.expect(answered(findHistoryGhost("echo old", &entries)) == null);

    var long_text = "echo abcdef".*;
    var short_text = "echo abc".*;
    const long_line: [*:0]u8 = &long_text;
    const short_line: [*:0]u8 = &short_text;
    var long = abi.HistEntry{ .line = long_line, .timestamp = null, .data = null };
    var short = abi.HistEntry{ .line = short_line, .timestamp = null, .data = null };

    // The newest entry that matches the line without being longer is passed over for the older one that adds something.
    const nested = [_]?*abi.HistEntry{ &long, &short };
    try std.testing.expectEqualStrings("echo abcdef", answered(findHistoryGhost("echo abc", &nested)).?);

    // A `history_length` past the array's terminator stops at the null entry instead of reading an entry stored past it.
    var ghost_text = "echo ghost".*;
    var stale_text = "echo stale".*;
    var ghost = abi.HistEntry{ .line = &ghost_text, .timestamp = null, .data = null };
    var stale = abi.HistEntry{ .line = &stale_text, .timestamp = null, .data = null };
    const desynced = [_]?*abi.HistEntry{ &ghost, null, &stale };
    try std.testing.expectEqual(@as(usize, 1), store.historyEntries(&desynced, 3).len);
    try std.testing.expectEqualStrings("echo ghost", answered(findHistoryGhost("echo ", store.historyEntries(&desynced, 3))).?);
    try std.testing.expectEqual(@as(usize, 0), store.historyEntries(&desynced, -1).len);
}

test "a line an accepted hint extends can extend again from an older entry" {
    var oldest_text = "ls -la /tmp".*;
    var middle_text = "ls -la".*;
    var newest_text = "ls".*;
    var oldest = abi.HistEntry{ .line = &oldest_text, .timestamp = null, .data = null };
    var middle = abi.HistEntry{ .line = &middle_text, .timestamp = null, .data = null };
    var newest = abi.HistEntry{ .line = &newest_text, .timestamp = null, .data = null };
    const entries = [_]?*abi.HistEntry{ &oldest, &middle, &newest };

    // The newest entry that is longer than the typed line answers, and the tail of it is the hint.
    const first = answered(findHistoryGhost("ls", &entries)).?;
    try std.testing.expectEqualStrings("ls -la", first);
    try std.testing.expectEqualStrings(" -la", policy.ghostSuffix("ls", first).?);

    // The line the accept inserts into is the typed line plus that suffix, and an older entry extending it answers again, so an accept key that runs twice takes both hints rather than completing.
    const second = answered(findHistoryGhost(first, &entries)).?;
    try std.testing.expectEqualStrings("ls -la /tmp", second);
    try std.testing.expectEqualStrings(" /tmp", policy.ghostSuffix(first, second).?);

    // The longest line of the three has nothing longer behind it, so the next accept key finds no hint and runs the command it displaced.
    try std.testing.expect(answered(findHistoryGhost("ls -la /tmp", &entries)) == null);
}

test "a history entry is read no further than the bytes a hint can draw from" {
    // A sentinel just past the bound is never reached, so the entry is passed over instead of scanned to its end: the suffix it holds is longer than a hint can draw.
    var too_long: [policy.ghost_max_bytes + 3]u8 = @splat('a');
    too_long[policy.ghost_max_bytes + 2] = 0;
    var too_long_entry = abi.HistEntry{ .line = too_long[0 .. policy.ghost_max_bytes + 2 :0], .timestamp = null, .data = null };
    const only_too_long = [_]?*abi.HistEntry{&too_long_entry};
    try std.testing.expect(answered(findHistoryGhost("a", &only_too_long)) == null);

    // One byte shorter puts the sentinel inside the bound, so the entry answers whole and the suffix it leaves is the longest one a hint draws.
    var fits: [policy.ghost_max_bytes + 2]u8 = @splat('a');
    fits[policy.ghost_max_bytes + 1] = 0;
    var fits_entry = abi.HistEntry{ .line = fits[0 .. policy.ghost_max_bytes + 1 :0], .timestamp = null, .data = null };
    const only_fits = [_]?*abi.HistEntry{&fits_entry};
    const fit_line = answered(findHistoryGhost("a", &only_fits)).?;
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes + 1), fit_line.len);
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes), policy.ghostSuffix("a", fit_line).?.len);

    // A candidate that starts with the typed line but is not printable ASCII is passed over for the older entry that is.
    var wide_text = "echo 命令".*;
    var plain_text = "echo w".*;
    var wide = abi.HistEntry{ .line = &wide_text, .timestamp = null, .data = null };
    var plain = abi.HistEntry{ .line = &plain_text, .timestamp = null, .data = null };
    const non_printable_newest = [_]?*abi.HistEntry{ &plain, &wide };
    try std.testing.expectEqualStrings("echo w", answered(findHistoryGhost("echo ", &non_printable_newest)).?);
}
