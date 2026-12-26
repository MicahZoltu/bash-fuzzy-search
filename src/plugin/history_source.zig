const std = @import("std");
const abi = @import("../bash/abi.zig");
const symbols = @import("../bash/syms.zig");
const hint = @import("../hint/hint.zig");
const history = @import("../hint/history.zig");

const Syms = symbols.Syms;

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
