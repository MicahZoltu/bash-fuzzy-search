//! The hint's policy: what the typed line, the prompt state and the executed key sequence have to be for a hint to be drawn and accepted.
//! No readline address and no allocation live here; the table of bindings stays in the plugin, which passes its rows in with the widgets already addressed.

const std = @import("std");
const abi = @import("../bash/abi.zig");

/// The longest suffix one redisplay draws, in bytes; only printable ASCII is hinted, so one byte is one column.
pub const ghost_max_bytes: usize = 512;

/// Only printable ASCII is hinted: a control byte or a multi-byte character would need display-width accounting the hint does not do, so it is left out of both the typed line and the candidates.
/// The rules stay separate on purpose from the picker's `sanitize`/`displayWidth` policy, which neutralises control bytes and measures wide characters: the hint paints inside the shell's own line, where it can afford neither, so no module is shared.
pub fn classifyLine(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c > 0x7e) return false;
    }
    return true;
}

/// The tail `cand` adds to `line`, or null unless `cand` is strictly longer than `line` and starts with it.
pub fn ghostSuffix(line: []const u8, cand: [:0]const u8) ?[:0]const u8 {
    if (cand.len <= line.len) return null;
    if (!std.mem.startsWith(u8, cand, line)) return null;
    return cand[line.len..];
}

/// The readline state that decides whether a hint may be drawn, copied into a plain value so the guard table is testable without readline.
/// `prep_depth` counts nested `read -e` readline sessions, `horizontal_scroll` means readline has scrolled the line so the cursor column no longer matches what the prompt shows, and `line_printable` is `classifyLine` over the typed line.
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

/// Whether the prompt is in a state a hint can be drawn in: the point sits at the end of a non-empty printable line, readline is idle, the outermost readline session is the one asking, and the terminal is one the hint measures correctly.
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

/// The readline command a widget runs when no hint is on the row and the plugin captured no command for the key it took over, named rather than addressed so the binding table holds no readline address.
pub const ReadlineDefault = enum {
    forward_char,
    end_of_line,
    complete,
    newline,
};

pub const Binding = struct {
    keyseq: [*:0]const u8,
    widget: abi.CommandFn,
    default: ReadlineDefault,
};

/// The number of keymaps the widgets go into; the plugin sizes its map array and its saved-binding rows with it, so a keymap added to one of them and not the other does not compile.
pub const keymap_count = 2;

/// The index in the row `table[map_index]` of the binding that holds `executing_keyseq`, or null when that map binds no such sequence.
/// The sequence decides rather than the widget the two aliases of a key share, so a binding the user put on one of them alone survives the plugin.
pub fn bindingIndex(table: []const []const Binding, map_index: usize, executing_keyseq: []const u8) ?usize {
    std.debug.assert(map_index < table.len);
    for (table[map_index], 0..) |binding, i| {
        if (std.mem.eql(u8, executing_keyseq, std.mem.span(binding.keyseq))) return i;
    }
    return null;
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

/// The readline state that allows a hint, with one input changed by each denial case below.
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
