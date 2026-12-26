const std = @import("std");
const render = @import("render.zig");

pub const ghost_max_bytes: usize = 512;

pub const ghost_seq_max_bytes: usize = ghost_max_bytes + render.ghost_overhead_bytes;

pub fn ghostRoom(cols: i64, cursor_col: i64) usize {
    const room = cols - @max(cursor_col, 0) - 1;
    if (room <= 0) return 0;
    return @intCast(room);
}

/// Only printable ASCII is hinted: a control byte or a multi-byte character would need display-width accounting the hint does not do, so it is left out of both the typed line and the candidates.
pub fn classifyLine(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c > 0x7e) return false;
    }
    return true;
}

pub fn ghostSuffix(line: []const u8, cand: [:0]const u8) ?[:0]const u8 {
    if (cand.len <= line.len) return null;
    if (!std.mem.startsWith(u8, cand, line)) return null;
    return cand[line.len..];
}

pub const Guards = struct {
    done: bool,
    point: usize,
    end: usize,
    searching: bool,
    completing: bool,
    in_signal_handler: bool,
    char_search: bool,
    numeric_arg: bool,
    vi_motion: bool,
    vi_movement_keymap: bool,
    prep_depth: usize,
    term_dumb: bool,
    horizontal_scroll: bool,
    line_printable: bool,
};

pub fn ghostAllowed(g: Guards) bool {
    if (g.done) return false;
    if (g.end == 0 or g.point != g.end) return false;
    if (!g.line_printable) return false;
    if (g.searching or g.completing or g.in_signal_handler or g.char_search or g.numeric_arg) return false;
    if (g.vi_motion or g.vi_movement_keymap) return false;
    if (g.prep_depth != 1) return false;
    if (g.term_dumb or g.horizontal_scroll) return false;
    return true;
}

test "the row's last column is left for the cursor and a cursor past the edge leaves no room" {
    try std.testing.expectEqual(@as(usize, 72), ghostRoom(80, 7));

    try std.testing.expectEqual(@as(usize, 0), ghostRoom(80, 79));
    try std.testing.expectEqual(@as(usize, 0), ghostRoom(80, 90));

    try std.testing.expectEqual(@as(usize, 79), ghostRoom(80, -1));
    try std.testing.expectEqual(@as(usize, 0), ghostRoom(0, 0));
}

test "only printable ASCII is hintable" {
    try std.testing.expect(classifyLine("ls -la"));
    try std.testing.expect(classifyLine(""));
    try std.testing.expect(!classifyLine("ls\t-l"));
    try std.testing.expect(!classifyLine("ls\n"));
    try std.testing.expect(!classifyLine("ls\x7f"));
    try std.testing.expect(!classifyLine("echo \x1b[0m"));
    try std.testing.expect(!classifyLine("echo 命令"));
}

test "the suffix is the tail of a longer candidate that starts with the line" {
    try std.testing.expectEqualStrings(" -la", ghostSuffix("ls", "ls -la").?);
    try std.testing.expectEqualStrings("abc", ghostSuffix("", "abc").?);
    try std.testing.expect(ghostSuffix("ls", "ls") == null);
    try std.testing.expect(ghostSuffix("ls", "l") == null);
    try std.testing.expect(ghostSuffix("ls -la", "ls") == null);
    try std.testing.expect(ghostSuffix("-la", "ls -la") == null);
    try std.testing.expect(ghostSuffix("ls", "") == null);
    try std.testing.expect(ghostSuffix("ls -l", "ls -la") != null);
    try std.testing.expect(ghostSuffix("LS", "ls -la") == null);
}

fn allowAll() Guards {
    return .{
        .done = false,
        .point = 3,
        .end = 3,
        .searching = false,
        .completing = false,
        .in_signal_handler = false,
        .char_search = false,
        .numeric_arg = false,
        .vi_motion = false,
        .vi_movement_keymap = false,
        .prep_depth = 1,
        .term_dumb = false,
        .horizontal_scroll = false,
        .line_printable = true,
    };
}

test "a hint needs the point at the end of a printable line and an idle prompt" {
    try std.testing.expect(ghostAllowed(allowAll()));

    var g = allowAll();
    g.done = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.point = 2;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.end = 0;
    g.point = 0;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.line_printable = false;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.searching = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.completing = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.in_signal_handler = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.char_search = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.numeric_arg = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.vi_motion = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.vi_movement_keymap = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.prep_depth = 2;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.prep_depth = 0;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.term_dumb = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.horizontal_scroll = true;
    try std.testing.expect(!ghostAllowed(g));
}
