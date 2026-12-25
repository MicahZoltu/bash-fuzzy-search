//! The interactive pick: `runInteractive` holds the query list, the match list and the selection, and draws and reads until a key ends the pick.
//! The terminal, the key vocabulary and the layout stay in the picker's `tty.zig`, `keys.zig` and `layout.zig`; this file decides what each key does.

const std = @import("std");
const wire = @import("../wire.zig");
const keys = @import("keys.zig");
const layout = @import("layout.zig");
const match = @import("match.zig");
const tty = @import("tty.zig");

/// The ways `runInteractive` can fail, each with its own diagnostic in `cli.zig`: `NoTerminal` when `/dev/tty` cannot be opened or put into raw mode, `ReadFailed` when a read or poll of it fails, `WriteFailed` when a write to it fails, and `OutOfMemory` when a match, layout or render buffer cannot be allocated.
const InteractiveError = error{ NoTerminal, ReadFailed, WriteFailed, OutOfMemory };

/// Draws the results box on `/dev/tty` and reads keys from it until a key ends the pick, the query list starting from `initial_query`.
/// `initial_query` must hold only bytes `isTypedQueryByte` accepts, because `nextWord` splits query words on 0x20 alone, so a tab, newline or other control byte would stay inside a word instead of separating words.
pub fn runInteractive(gpa: std.mem.Allocator, entries: []const wire.Entry, initial_query: []const u8) InteractiveError!wire.Reply {
    const raw = try tty.openRaw();
    const geo = tty.ttyBoxGeometry(raw.fd);
    defer raw.close(gpa, geo);

    var open = std.ArrayList(u8).empty;
    defer open.deinit(gpa);
    try layout.appendBoxOpen(gpa, &open, geo.box_rows);
    try tty.writeAll(raw.fd, open.items);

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
            try tty.draw(gpa, raw.fd, geo, entries, matches.items, query.items, sel);
            dirty_draw = false;
        }

        const key = try tty.readKey(raw.fd);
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
