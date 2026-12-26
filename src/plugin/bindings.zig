//! The plugin's key-binding table: every key sequence the plugin takes over, the widget it binds there and the keymaps those widgets go into, so "which keys does this plugin take over" has one owner here.

const std = @import("std");
const abi = @import("../bash/abi.zig");

pub const Binding = struct {
    keyseq: [*:0]const u8,
    widget: abi.CommandFn,
};

pub const Widgets = struct {
    accept_forward_char: abi.CommandFn,
    accept_end_of_line: abi.CommandFn,
    accept_complete: abi.CommandFn,
    submit_line: abi.CommandFn,
};

/// The number of key sequences the plugin binds, one per key `src/plugin/displaced_keys.zig` holds a displaced command for.
pub const binding_count = 7;

/// The rows the plugin binds: every sequence keeps the command it held before the plugin took it over while no hint is on the row, so binding them adds nothing but the accept.
pub fn rows(widgets: Widgets) [binding_count]Binding {
    return .{
        .{ .keyseq = "\x1b[C", .widget = widgets.accept_forward_char }, // Right arrow.
        .{ .keyseq = "\x1bOC", .widget = widgets.accept_forward_char }, // Right arrow in application cursor mode.
        .{ .keyseq = "\x1b[F", .widget = widgets.accept_end_of_line }, // End.
        .{ .keyseq = "\x1bOF", .widget = widgets.accept_end_of_line }, // End in application cursor mode.
        .{ .keyseq = "\t", .widget = widgets.accept_complete }, // Tab (`\C-i`).
        .{ .keyseq = "\r", .widget = widgets.submit_line }, // Enter (`\C-m`).
        .{ .keyseq = "\n", .widget = widgets.submit_line }, // Line feed (`\C-j`).
    };
}

/// The number of keymaps the widgets go into; the plugin sizes its map array and its saved-binding rows with it, so a keymap added to one of them and not the other does not compile.
pub const keymap_count = 2;

/// The index in `row` of the binding that holds `executing_keyseq`, or null when the row binds no such sequence.
/// The sequence decides rather than the widget the two aliases of a key share, so a binding put on one of them alone survives the plugin.
pub fn bindingIndex(row: []const Binding, executing_keyseq: []const u8) ?usize {
    for (row, 0..) |binding, i| {
        if (std.mem.eql(u8, executing_keyseq, std.mem.span(binding.keyseq))) return i;
    }
    return null;
}

const fake_readline = @import("../testing/fake_readline.zig");

test "a row is found by the key sequence readline executed and not by the widget two aliases share" {
    const rows_of = [_]Binding{
        .{ .keyseq = "\x1b[C", .widget = &fake_readline.boundWidget },
        .{ .keyseq = "\x1bOC", .widget = &fake_readline.boundWidget },
        .{ .keyseq = "\t", .widget = &fake_readline.fallback },
    };

    try std.testing.expectEqual(@as(?usize, 0), bindingIndex(&rows_of, "\x1b[C"));
    try std.testing.expectEqual(@as(?usize, 1), bindingIndex(&rows_of, "\x1bOC"));
    try std.testing.expectEqual(@as(?usize, 2), bindingIndex(&rows_of, "\t"));

    try std.testing.expect(bindingIndex(&rows_of, "\x1b[D") == null);
    try std.testing.expect(bindingIndex(&rows_of, "\x1b[") == null);
    try std.testing.expect(bindingIndex(&rows_of, "") == null);
}

test "the table binds Right, End, Tab and Enter in both their key sequences" {
    const built = rows(.{ .accept_forward_char = &fake_readline.boundWidget, .accept_end_of_line = &fake_readline.boundWidget, .accept_complete = &fake_readline.fallback, .submit_line = &fake_readline.fallback });

    try std.testing.expectEqual(@as(usize, binding_count), built.len);
    for (built, 0..) |row, i| {
        try std.testing.expectEqual(@as(?usize, i), bindingIndex(&built, std.mem.span(row.keyseq)));
    }
    try std.testing.expectEqual(@as(?usize, 0), bindingIndex(&built, "\x1b[C"));
    try std.testing.expectEqual(@as(?usize, 3), bindingIndex(&built, "\x1bOF"));
    try std.testing.expectEqual(@as(?usize, 5), bindingIndex(&built, "\r"));
    try std.testing.expectEqual(@as(?usize, 6), bindingIndex(&built, "\n"));
}
