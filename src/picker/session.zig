//! The interactive pick: `runInteractive` holds the query list, the match list and the selection, and draws and reads until a key ends the pick.
//! The key vocabulary and the layout stay in the picker's `keys.zig` and `layout.zig` and the terminal arrives as the `Terminal` port below; this file decides what each key does and what reaches the terminal for it.

const std = @import("std");
const wire = @import("../wire.zig");
const keys = @import("keys.zig");
const layout = @import("layout.zig");
const match = @import("match.zig");

/// The ways `runInteractive` can fail, each with its own diagnostic in `cli.zig`: `ReadFailed` when a read or poll of the terminal fails, `WriteFailed` when a write to it fails, and `OutOfMemory` when a match, layout or render buffer cannot be allocated.
const InteractiveError = error{ ReadFailed, WriteFailed, OutOfMemory };

/// The terminal the pick loop draws on and reads keys from, which the composition root opens and a test fakes.
pub const Terminal = struct {
    ctx: *anyopaque,

    /// The terminal's room in character cells, asked once as the pick opens; the box's geometry is `layout.boxGeometry` of it.
    size: *const fn (ctx: *anyopaque) TerminalSize,

    /// Writes `bytes` to the terminal: the box's open, each frame drawn and the erase that closes it all reach the terminal here.
    write: *const fn (ctx: *anyopaque, bytes: []const u8) error{WriteFailed}!void,

    /// The next key the terminal sent, with the end of its input reported as `.eof`.
    read_key: *const fn (ctx: *anyopaque) error{ReadFailed}!keys.Key,
};

/// The terminal's room in character cells as the terminal reports it, before `layout.boxGeometry` clamps it to the box.
pub const TerminalSize = struct {
    rows: usize,
    cols: usize,
};

/// Draws the results box on `term` and reads keys from it until a key ends the pick, the query list starting from `initial_query`.
/// `initial_query` must hold only bytes `isTypedQueryByte` accepts, because `nextSpaceWord` splits query words on 0x20 alone, so a tab, newline or other control byte would stay inside a word instead of separating words.
pub fn runInteractive(gpa: std.mem.Allocator, term: Terminal, entries: []const wire.Entry, initial_query: []const u8) InteractiveError!wire.Reply {
    const size = term.size(term.ctx);
    const geo = layout.boxGeometry(size.rows, size.cols);
    defer eraseBox(gpa, term, geo);

    var open = std.ArrayList(u8).empty;
    defer open.deinit(gpa);
    try layout.appendBoxOpen(gpa, &open, geo.box_rows);
    try term.write(term.ctx, open.items);

    var query = std.ArrayList(u8).empty;
    defer query.deinit(gpa);
    try query.appendSlice(gpa, initial_query);
    var matches = std.ArrayList(match.Match).empty;
    defer matches.deinit(gpa);
    var sel: usize = 0;
    var dirty_rank = true;
    var dirty_draw = true;

    while (true) {
        if (dirty_rank) {
            const fresh = try match.computeMatches(gpa, entries, query.items);
            defer gpa.free(fresh);
            matches.clearRetainingCapacity();
            try matches.appendSlice(gpa, fresh);
            sel = 0;
            dirty_rank = false;
            dirty_draw = true;
        }
        if (dirty_draw) {
            var out = std.ArrayList(u8).empty;
            defer out.deinit(gpa);
            try layout.renderFrame(gpa, &out, geo, entries, matches.items, query.items, sel);
            try term.write(term.ctx, out.items);
            dirty_draw = false;
        }

        const key = try term.read_key(term.ctx);
        switch (key) {
            .eof, .cancel => return .cancel,
            .accept => return if (match.selectedIndex(matches.items, sel)) |index| .{ .accept = index } else .cancel,
            .delete => return if (match.selectedIndex(matches.items, sel)) |index| .{ .delete = index } else .cancel,
            .char => |c| {
                try query.append(gpa, c);
                dirty_rank = true;
            },
            .backspace => {
                const n = keys.backspaceLen(query.items);
                if (n < query.items.len) {
                    query.shrinkRetainingCapacity(n);
                    dirty_rank = true;
                }
            },
            .delete_word => {
                const n = keys.wordDeleteLen(query.items);
                if (n < query.items.len) {
                    query.shrinkRetainingCapacity(n);
                    dirty_rank = true;
                }
            },
            .up => {
                const next = match.moveSelection(sel, matches.items.len, false);
                if (next != sel) {
                    sel = next;
                    dirty_draw = true;
                }
            },
            .down => {
                const next = match.moveSelection(sel, matches.items.len, true);
                if (next != sel) {
                    sel = next;
                    dirty_draw = true;
                }
            },
            .ignore => {},
        }
    }
}

/// Erases the rows the box reserved and leaves the cursor on the prompt line above them, so whatever was on screen before the picker opened stays there.
fn eraseBox(gpa: std.mem.Allocator, term: Terminal, geo: layout.BoxGeometry) void {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    layout.appendBoxClose(gpa, &out, geo.box_rows) catch return;
    term.write(term.ctx, out.items) catch {};
}

/// How many bytes the fake holds: one pick over a short history writes a box open, a frame per redraw and a box close, well inside this, and a longer write is a bug in the code under test rather than a test that needs a bigger buffer.
const max_written = 8192;

/// A terminal a test drives: the keys it presses in order and the box it reports, with everything the pick loop wrote collected.
const FakeTerminal = struct {
    /// The keys `read_key` answers with, in order.
    pressed: []const keys.Key,
    /// How many of `pressed` the pick loop has taken.
    at: usize = 0,
    /// The terminal's room in character cells the fake reports, defaulting to a 24-row 80-column terminal.
    size: TerminalSize = .{ .rows = 24, .cols = 80 },
    written: [max_written]u8 = undefined,
    written_len: usize = 0,

    /// The terminal the pick loop drives, which holds a pointer to this fake: the fake must not move once the port has been taken.
    fn port(self: *FakeTerminal) Terminal {
        return .{ .ctx = self, .size = &terminalSize, .write = &write, .read_key = &readKey };
    }

    /// Everything the pick loop wrote, in the order it wrote it.
    fn out(self: *const FakeTerminal) []const u8 {
        return self.written[0..self.written_len];
    }

    fn fromCtx(ctx: *anyopaque) *FakeTerminal {
        return @ptrCast(@alignCast(ctx));
    }

    fn terminalSize(ctx: *anyopaque) TerminalSize {
        return fromCtx(ctx).size;
    }

    fn write(ctx: *anyopaque, bytes: []const u8) error{WriteFailed}!void {
        const self = fromCtx(ctx);
        if (bytes.len > self.written.len - self.written_len) @panic("the pick loop wrote past the bytes the fake terminal holds");
        @memcpy(self.written[self.written_len..][0..bytes.len], bytes);
        self.written_len += bytes.len;
    }

    /// A pick loop that reads past the keys the test pressed is a bug in the loop, so it fails loudly instead of answering a key the test never pressed.
    fn readKey(ctx: *anyopaque) error{ReadFailed}!keys.Key {
        const self = fromCtx(ctx);
        if (self.at >= self.pressed.len) @panic("the pick loop read a key the fake terminal does not hold");
        const key = self.pressed[self.at];
        self.at += 1;
        return key;
    }
};

test "Enter and Delete reply with the history index of the selected match" {
    const gpa = std.testing.allocator;
    const entries = try wire.parseEntries(gpa, "ls\x00pwd\x00");
    defer gpa.free(entries);

    var pressed = [_]keys.Key{.accept};
    var terminal: FakeTerminal = .{ .pressed = &pressed };
    try std.testing.expectEqual(wire.Reply{ .accept = 1 }, try runInteractive(gpa, terminal.port(), entries, ""));

    pressed = .{.delete};
    terminal = .{ .pressed = &pressed };
    try std.testing.expectEqual(wire.Reply{ .delete = 1 }, try runInteractive(gpa, terminal.port(), entries, ""));
}

test "with no matches Enter and Delete close the way Esc does" {
    const gpa = std.testing.allocator;
    const entries = try wire.parseEntries(gpa, "ls\x00pwd\x00");
    defer gpa.free(entries);

    for ([_]keys.Key{ .accept, .delete, .cancel, .eof }) |key| {
        var pressed = [_]keys.Key{key};
        var terminal: FakeTerminal = .{ .pressed = &pressed };
        try std.testing.expectEqual(wire.Reply.cancel, try runInteractive(gpa, terminal.port(), entries, "zzz"));
    }
}

test "a typed character extends the query the next frame draws" {
    const gpa = std.testing.allocator;
    const entries = try wire.parseEntries(gpa, "ls\x00pwd\x00");
    defer gpa.free(entries);

    var pressed = [_]keys.Key{ .{ .char = 'l' }, .cancel };
    var terminal: FakeTerminal = .{ .pressed = &pressed };
    try std.testing.expectEqual(wire.Reply.cancel, try runInteractive(gpa, terminal.port(), entries, ""));
    const written = terminal.out();
    try std.testing.expect(std.mem.startsWith(u8, written, "\x1b[?25l\x1b[?7l"));
    try std.testing.expect(std.mem.indexOf(u8, written, "fuzzy history> \x1b[0m\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "fuzzy history> \x1b[0ml\x1b[0m") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\x1b[?7h\x1b[?25h"));
}
