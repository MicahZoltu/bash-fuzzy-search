const history = @import("../hint/history.zig");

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

pub fn loadFakeLineWalk(cursor: *FakeLineWalk, lines: []const [*:0]const u8) history.Walk {
    cursor.* = .{ .lines = lines, .at = lines.len };
    return cursor.port();
}
