//! The history hint source: the newest line readline holds that extends the typed line.
//! Pure: the lines arrive through a `Walk` the caller supplies over its own entry list, so this module knows nothing of the mirrored bash ABI and a test walks a plain array of lines.

const std = @import("std");
const bounded_line = @import("../history/bounded_line.zig");
const policy = @import("policy.zig");

/// What the history source answers for the typed line: the line that extends it, or `none`.
pub const Answer = union(enum) {
    none,
    /// The whole line the typed line extends; `policy.ghostSuffix` cuts the tail a hint draws from it.
    line: [:0]const u8,
};

/// The history lines readline holds, walked newest entry first: `next` returns the next entry's line and null once the walk has ended, and an entry with no text is passed over by the walk itself, so every line it yields is one this source can read.
/// A line keeps the entry's own sentinel, so an answer is a suffix of it and no bytes are copied.
pub const Walk = struct {
    ctx: *anyopaque,
    next: *const fn (ctx: *anyopaque) ?[*:0]const u8,
};

/// The newest line `walk` yields that starts with `line` and is longer; an entry is read no further than `line.len + policy.ghost_max_bytes + 1` bytes, the longest suffix a hint draws plus its sentinel, and one with no sentinel inside them is passed over.
/// The answer's line keeps the entry's own sentinel, so a caller hands a suffix of it straight back to readline without copying it.
pub fn findHistoryGhost(line: []const u8, history: Walk) Answer {
    const limit = line.len + policy.ghost_max_bytes + 1;
    while (history.next(history.ctx)) |text| {
        const candidate = bounded_line.boundedLine(text, limit) orelse continue;
        if (policy.ghostSuffix(line, candidate) == null) continue;
        if (!policy.classifyLine(candidate)) continue;
        return .{ .line = candidate };
    }
    return .none;
}

const fake_line_walk = @import("../testing/fake_line_walk.zig");

fn answered(answer: Answer) ?[:0]const u8 {
    return switch (answer) {
        .none => null,
        .line => |line| line,
    };
}

test "history lines are walked newest first" {
    var cursor: fake_line_walk.FakeLineWalk = undefined;
    const older_text = "echo older".*;
    const wide_text = "echo \xe5\x91\xbd\xe4\xbb\xa4".*;
    const newest_text = "echo newest".*;
    const lines = [_][*:0]const u8{ &older_text, &wide_text, &newest_text };

    try std.testing.expectEqualStrings("echo newest", answered(findHistoryGhost("echo ", fake_line_walk.loadFakeLineWalk(&cursor, &lines))).?);
    try std.testing.expectEqualStrings("echo newest", answered(findHistoryGhost("echo n", fake_line_walk.loadFakeLineWalk(&cursor, &lines))).?);
    try std.testing.expect(answered(findHistoryGhost("echo newest", fake_line_walk.loadFakeLineWalk(&cursor, &lines))) == null);
    try std.testing.expect(answered(findHistoryGhost("zzz", fake_line_walk.loadFakeLineWalk(&cursor, &lines))) == null);

    const plain_text = "echo w".*;
    const with_wide = [_][*:0]const u8{ &plain_text, &wide_text };
    try std.testing.expectEqualStrings("echo w", answered(findHistoryGhost("echo ", fake_line_walk.loadFakeLineWalk(&cursor, &with_wide))).?);

    const short_text = "echo abc".*;
    const long_text = "echo abcdef".*;
    const nested = [_][*:0]const u8{ &long_text, &short_text };
    try std.testing.expectEqualStrings("echo abcdef", answered(findHistoryGhost("echo abc", fake_line_walk.loadFakeLineWalk(&cursor, &nested))).?);
    try std.testing.expect(answered(findHistoryGhost("echo ", fake_line_walk.loadFakeLineWalk(&cursor, &.{}))) == null);
}

test "a line an accepted hint extends can extend again from an older entry" {
    var cursor: fake_line_walk.FakeLineWalk = undefined;
    const oldest_text = "ls -la /tmp".*;
    const middle_text = "ls -la".*;
    const newest_text = "ls".*;
    const lines = [_][*:0]const u8{ &oldest_text, &middle_text, &newest_text };

    const first = answered(findHistoryGhost("ls", fake_line_walk.loadFakeLineWalk(&cursor, &lines))).?;
    try std.testing.expectEqualStrings("ls -la", first);
    try std.testing.expectEqualStrings(" -la", policy.ghostSuffix("ls", first).?);

    const second = answered(findHistoryGhost(first, fake_line_walk.loadFakeLineWalk(&cursor, &lines))).?;
    try std.testing.expectEqualStrings("ls -la /tmp", second);
    try std.testing.expectEqualStrings(" /tmp", policy.ghostSuffix(first, second).?);

    try std.testing.expect(answered(findHistoryGhost("ls -la /tmp", fake_line_walk.loadFakeLineWalk(&cursor, &lines))) == null);
}

test "a history entry is read no further than the bytes a hint can draw from" {
    var cursor: fake_line_walk.FakeLineWalk = undefined;

    var too_long: [policy.ghost_max_bytes + 3]u8 = @splat('a');
    too_long[policy.ghost_max_bytes + 2] = 0;
    const only_too_long = [_][*:0]const u8{too_long[0 .. policy.ghost_max_bytes + 2 :0]};
    try std.testing.expect(answered(findHistoryGhost("a", fake_line_walk.loadFakeLineWalk(&cursor, &only_too_long))) == null);

    var fits: [policy.ghost_max_bytes + 2]u8 = @splat('a');
    fits[policy.ghost_max_bytes + 1] = 0;
    const only_fits = [_][*:0]const u8{fits[0 .. policy.ghost_max_bytes + 1 :0]};
    const fit_line = answered(findHistoryGhost("a", fake_line_walk.loadFakeLineWalk(&cursor, &only_fits))).?;
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes + 1), fit_line.len);
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes), policy.ghostSuffix("a", fit_line).?.len);
}
