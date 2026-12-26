//! The history source's adapter: the walk over the history lines readline holds, which the hint decision reads newest entry first.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const symbols = @import("../bash/syms.zig");
const hint = @import("../hint/hint.zig");
const history = @import("../hint/history.zig");

const Syms = symbols.Syms;

/// The history lines one hint decision reads, walked newest entry first; an entry with no text is passed over and the lines keep the entries' own sentinels.
/// The walk is filled per decision and read before the next one, so no entry list is copied.
pub const HistoryWalk = struct {
    entries: []const *abi.HistEntry,
    at: usize,

    pub fn port(self: *HistoryWalk) history.Walk {
        return .{ .ctx = self, .next = &next };
    }

    fn next(ctx: *anyopaque) ?[*:0]const u8 {
        const self: *HistoryWalk = @ptrCast(@alignCast(ctx));
        while (self.at > 0) {
            self.at -= 1;
            if (self.entries[self.at].line) |line| return line;
        }
        return null;
    }
};

/// Opens the walk `into` over readline's history list as it stands now and returns its port, which the session asks on every decision, since readline hands out an array that changes as the history mutates.
pub fn openWalk(s: *const Syms, into: *HistoryWalk) history.Walk {
    const entries = historyEntries(s);
    into.* = .{ .entries = entries, .at = entries.len };
    return into.port();
}

fn historyEntries(s: *const Syms) []const *abi.HistEntry {
    const entries = s.history_list() orelse return &.{};
    return symbols.historyEntries(entries, s.history_length.*);
}

const fake_history = @import("../testing/fake_history.zig");

test "the walk yields the history lines newest first and passes over an entry with no text" {
    var older = "echo older".*;
    var newer = "echo newer".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ &older, &newer });
    var s = h.syms();
    var walk: HistoryWalk = .{ .entries = &.{}, .at = 0 };

    const walked = openWalk(&s, &walk);
    try std.testing.expectEqualStrings("echo newer", std.mem.span(walked.next(walked.ctx).?));
    try std.testing.expectEqualStrings("echo older", std.mem.span(walked.next(walked.ctx).?));
    try std.testing.expect(walked.next(walked.ctx) == null);

    var blank = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    var one = "echo one".*;
    var one_entry = abi.HistEntry{ .line = &one, .timestamp = null, .data = null };
    h.setEntries(&.{ &one_entry, &blank });
    const kept = openWalk(&s, &walk);
    try std.testing.expectEqualStrings("echo one", std.mem.span(kept.next(kept.ctx).?));
    try std.testing.expect(kept.next(kept.ctx) == null);
}
