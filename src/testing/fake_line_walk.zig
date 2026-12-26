//! The one test double for the history `Walk` port `src/hint/history.zig` declares: a plain array of lines walked newest entry first, so the hint and history tests both drive the port from the lines they mean and no readline list is touched.

const history = @import("../hint/history.zig");

/// A walk over `lines`, newest last.
pub const FakeLineWalk = struct {
    lines: []const [*:0]const u8,
    at: usize,

    fn next(ctx: *anyopaque) ?[*:0]const u8 {
        const self: *FakeLineWalk = @ptrCast(@alignCast(ctx));
        if (self.at == 0) return null;
        self.at -= 1;
        return self.lines[self.at];
    }

    fn port(self: *FakeLineWalk) history.Walk {
        return .{ .ctx = self, .next = &next };
    }
};

/// A fresh walk over `lines`, newest last, so one test can decide several lines against the same list.
pub fn loadFakeLineWalk(cursor: *FakeLineWalk, lines: []const [*:0]const u8) history.Walk {
    cursor.* = .{ .lines = lines, .at = lines.len };
    return cursor.port();
}
