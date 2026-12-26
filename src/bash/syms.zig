//! The readline, history and bash symbols the plugin uses: the names it asks the shell for, the typed addresses it gets back, and the load diagnostics its caller writes.
//! Resolution is all-or-nothing over the names in `Raw`, and nothing in the resolved table is dereferenced before the readline version gate passes.

const std = @import("std");
const abi = @import("abi.zig");
const ports = @import("ports.zig");

/// Every symbol the plugin looks up, each named exactly as `dlsym` is asked for it; the field names are the lookup list `resolveSyms` walks.
const Raw = struct {
    rl_redisplay_function: *anyopaque,
    rl_prep_term_function: *anyopaque,
    rl_deprep_term_function: *anyopaque,
    rl_readline_state: *anyopaque,
    _rl_last_c_pos: *anyopaque,
    rl_get_screen_size: *anyopaque,
    history_list: *anyopaque,
    history_length: *anyopaque,
    remove_history: *anyopaque,
    free_history_entry: *anyopaque,
    where_history: *anyopaque,
    history_set_pos: *anyopaque,
    clear_history: *anyopaque,
    read_history: *anyopaque,
    read_history_range: *anyopaque,
    using_history: *anyopaque,
    write_history: *anyopaque,
    history_truncate_file: *anyopaque,
    get_string_value: *anyopaque,
    bind_variable: *anyopaque,
    history_lines_in_file: *anyopaque,
    history_lines_read_from_file: *anyopaque,
    history_lines_this_session: *anyopaque,
    rl_outstream: *anyopaque,
    rl_line_buffer: *anyopaque,
    rl_point: *anyopaque,
    rl_end: *anyopaque,
    rl_done: *anyopaque,
    rl_bind_keyseq_in_map: *anyopaque,
    rl_function_of_keyseq: *anyopaque,
    rl_insert_text: *anyopaque,
    rl_forward_char: *anyopaque,
    rl_end_of_line: *anyopaque,
    rl_newline: *anyopaque,
    rl_complete: *anyopaque,
    rl_last_func: *anyopaque,
    _rl_keymap: *anyopaque,
    rl_executing_keyseq: *anyopaque,
    rl_key_sequence_length: *anyopaque,
    rl_attempted_completion_function: *anyopaque,
    _rl_horizontal_scroll_mode: *anyopaque,
    emacs_standard_keymap: *anyopaque,
    vi_insertion_keymap: *anyopaque,
    vi_movement_keymap: *anyopaque,
    rl_readline_version: *anyopaque,
};

/// The same symbols once they carry their declared types; a field named after a readline or bash variable points at that variable, so the plugin reads and writes the live value.
pub const Syms = struct {
    redisplay_function: *abi.VoidFn,
    prep_term_function: *abi.IntFn,
    deprep_term_function: *abi.VoidFn,
    readline_state: *c_ulong,
    last_c_pos: *c_int,
    get_screen_size: abi.ScreenSizeFn,
    history_list: abi.HistoryListFn,
    history_length: *c_int,
    remove_history: abi.RemoveHistoryFn,
    free_history_entry: abi.FreeHistoryEntryFn,
    where_history: abi.WhereHistoryFn,
    history_set_pos: abi.HistorySetPosFn,
    clear_history: abi.ClearHistoryFn,
    read_history: abi.ReadHistoryFn,
    read_history_range: abi.ReadHistoryRangeFn,
    using_history: abi.UsingHistoryFn,
    write_history: abi.WriteHistoryFn,
    history_truncate_file: abi.HistoryTruncateFileFn,
    get_string_value: abi.GetStringValueFn,
    bind_variable: abi.BindVariableFn,
    history_lines_in_file: *c_int,
    history_lines_read_from_file: *c_int,
    history_lines_this_session: *c_int,
    outstream: *?*anyopaque,
    line_buffer: *?[*:0]u8,
    point: *c_int,
    end: *c_int,
    done: *c_int,
    bind_keyseq_in_map: abi.BindKeyseqFn,
    function_of_keyseq: abi.FunctionOfKeyseqFn,
    insert_text: abi.InsertTextFn,
    forward_char: abi.CommandFn,
    end_of_line: abi.CommandFn,
    newline: abi.CommandFn,
    complete: abi.CommandFn,
    last_func: *?abi.CommandFn,
    keymap: *abi.Keymap,
    executing_keyseq: *?[*]const u8,
    key_sequence_length: *c_int,
    attempted_completion_function: *?abi.AttemptedCompletionFn,
    horizontal_scroll_mode: *c_int,
    emacs_standard_keymap: abi.Keymap,
    vi_insertion_keymap: abi.Keymap,
    vi_movement_keymap: abi.Keymap,
    readline_version: *c_int,
};

/// What a pass over `Raw` yields: the table, or the name of the first symbol the shell exports no address for, in which case no table is handed back and the load installs nothing.
pub const Resolved = union(enum) {
    ok: Syms,
    missing: []const u8,
};

/// The entries `history_list` stores up to `length`, stopping at the first null entry so a `history_length` that does not match the array cannot walk past its terminator.
/// The element type carries that bound, so every entry inside the slice is a real one and a walk of it needs no null check of its own.
pub fn historyEntries(list: [*]const ?*abi.HistEntry, length: c_int) []const *abi.HistEntry {
    if (length <= 0) return &[_]*abi.HistEntry{};
    const max: usize = @intCast(length);
    var count: usize = 0;
    while (count < max and list[count] != null) : (count += 1) {}
    return @as([*]const *abi.HistEntry, @ptrCast(list))[0..count];
}

/// Gives a resolved address the type readline declares for it; a `Raw` field holds only an address that resolved, so the cast needs no check of its own.
fn resolved(comptime T: type, address: *anyopaque) T {
    return @ptrCast(@alignCast(address));
}

/// Resolves every symbol through the lookup port, ending the pass at the first one the shell exports no address for and naming it in the result.
pub fn resolveSyms(dlsym: ports.Dlsym) Resolved {
    var raw: Raw = undefined;
    inline for (@typeInfo(Raw).@"struct".field_names) |name| {
        @field(raw, name) = dlsym.f(dlsym.ctx, name.ptr) orelse return .{ .missing = name };
    }

    return .{ .ok = .{
        .redisplay_function = resolved(*abi.VoidFn, raw.rl_redisplay_function),
        .prep_term_function = resolved(*abi.IntFn, raw.rl_prep_term_function),
        .deprep_term_function = resolved(*abi.VoidFn, raw.rl_deprep_term_function),
        .readline_state = resolved(*c_ulong, raw.rl_readline_state),
        .last_c_pos = resolved(*c_int, raw._rl_last_c_pos),
        .get_screen_size = resolved(abi.ScreenSizeFn, raw.rl_get_screen_size),
        .history_list = resolved(abi.HistoryListFn, raw.history_list),
        .history_length = resolved(*c_int, raw.history_length),
        .remove_history = resolved(abi.RemoveHistoryFn, raw.remove_history),
        .free_history_entry = resolved(abi.FreeHistoryEntryFn, raw.free_history_entry),
        .where_history = resolved(abi.WhereHistoryFn, raw.where_history),
        .history_set_pos = resolved(abi.HistorySetPosFn, raw.history_set_pos),
        .clear_history = resolved(abi.ClearHistoryFn, raw.clear_history),
        .read_history = resolved(abi.ReadHistoryFn, raw.read_history),
        .read_history_range = resolved(abi.ReadHistoryRangeFn, raw.read_history_range),
        .using_history = resolved(abi.UsingHistoryFn, raw.using_history),
        .write_history = resolved(abi.WriteHistoryFn, raw.write_history),
        .history_truncate_file = resolved(abi.HistoryTruncateFileFn, raw.history_truncate_file),
        .get_string_value = resolved(abi.GetStringValueFn, raw.get_string_value),
        .bind_variable = resolved(abi.BindVariableFn, raw.bind_variable),
        .history_lines_in_file = resolved(*c_int, raw.history_lines_in_file),
        .history_lines_read_from_file = resolved(*c_int, raw.history_lines_read_from_file),
        .history_lines_this_session = resolved(*c_int, raw.history_lines_this_session),
        .outstream = resolved(*?*anyopaque, raw.rl_outstream),
        .line_buffer = resolved(*?[*:0]u8, raw.rl_line_buffer),
        .point = resolved(*c_int, raw.rl_point),
        .end = resolved(*c_int, raw.rl_end),
        .done = resolved(*c_int, raw.rl_done),
        .bind_keyseq_in_map = resolved(abi.BindKeyseqFn, raw.rl_bind_keyseq_in_map),
        .function_of_keyseq = resolved(abi.FunctionOfKeyseqFn, raw.rl_function_of_keyseq),
        .insert_text = resolved(abi.InsertTextFn, raw.rl_insert_text),
        .forward_char = resolved(abi.CommandFn, raw.rl_forward_char),
        .end_of_line = resolved(abi.CommandFn, raw.rl_end_of_line),
        .newline = resolved(abi.CommandFn, raw.rl_newline),
        .complete = resolved(abi.CommandFn, raw.rl_complete),
        .last_func = resolved(*?abi.CommandFn, raw.rl_last_func),
        .keymap = resolved(*abi.Keymap, raw._rl_keymap),
        .executing_keyseq = resolved(*?[*]const u8, raw.rl_executing_keyseq),
        .key_sequence_length = resolved(*c_int, raw.rl_key_sequence_length),
        .attempted_completion_function = resolved(*?abi.AttemptedCompletionFn, raw.rl_attempted_completion_function),
        .horizontal_scroll_mode = resolved(*c_int, raw._rl_horizontal_scroll_mode),
        .emacs_standard_keymap = resolved(abi.Keymap, raw.emacs_standard_keymap),
        .vi_insertion_keymap = resolved(abi.Keymap, raw.vi_insertion_keymap),
        .vi_movement_keymap = resolved(abi.Keymap, raw.vi_movement_keymap),
        .readline_version = resolved(*c_int, raw.rl_readline_version),
    } };
}

/// The buffer `missingSymbolMessage` formats into, which holds its longest line: the longest name `Raw` is asked for plus the message around it, so a missing-symbol line is never dropped for want of room.
pub const missing_symbol_buf_bytes: usize = blk: {
    var longest: usize = 0;
    for (@typeInfo(Raw).@"struct".field_names) |name| longest = @max(longest, name.len);
    break :blk "bash_history_autocomplete: missing symbol \n".len + longest;
};

/// The one diagnostic line for a symbol the shell exports no address for, or null when `buf` cannot hold the whole line, so a buffer too short writes nothing rather than a truncated message.
pub fn missingSymbolMessage(buf: []u8, name: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "bash_history_autocomplete: missing symbol {s}\n", .{name}) catch null;
}

/// The buffer `unsupportedVersionMessage` formats the refusal line into, sized the way `missing_symbol_buf_bytes` is: the message around the widest values it can print, which are the widest `c_int` as eight hex digits and the floor's own numbers.
pub const unsupported_version_buf_bytes: usize = blk: {
    const low: u32 = @intCast(abi.readline_version_min);
    const widest: c_int = -1;
    break :blk std.fmt.count("bash_history_autocomplete: shell readline is 0x{x:0>4}, but this plugin needs readline {d}.{d} or newer (0x{x:0>4})\n", .{ @as(u32, @bitCast(widest)), low >> 8, low & 0xff, low });
};

/// The one diagnostic line for a shell whose `rl_readline_version` is `found`, or null when `buf` cannot hold the whole line, so a buffer too short writes nothing rather than a truncated message.
pub fn unsupportedVersionMessage(buf: []u8, found: c_int) ?[]const u8 {
    const low: u32 = @intCast(abi.readline_version_min);
    return std.fmt.bufPrint(buf, "bash_history_autocomplete: shell readline is 0x{x:0>4}, but this plugin needs readline {d}.{d} or newer (0x{x:0>4})\n", .{ @as(u32, @bitCast(found)), low >> 8, low & 0xff, low }) catch null;
}

/// Whether `version`, as `rl_readline_version` reports it, reaches the 8.2 floor the mirrored layouts come from; only the lower bound is checked, so a newer readline loads with its layouts unverified.
pub fn versionSupported(version: c_int) bool {
    return version >= abi.readline_version_min;
}

test "the bound stops at the length readline reports and at the list's own null entry" {
    var one = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    var two = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    var stale = abi.HistEntry{ .line = null, .timestamp = null, .data = null };

    const whole = [_]?*abi.HistEntry{ &one, &two };
    const both = historyEntries(&whole, 2);
    try std.testing.expectEqual(@as(usize, 2), both.len);
    try std.testing.expect(both[0] == &one and both[1] == &two);

    try std.testing.expectEqual(@as(usize, 1), historyEntries(&whole, 1).len);
    const desynced = [_]?*abi.HistEntry{ &one, null, &stale };
    const bounded = historyEntries(&desynced, 3);
    try std.testing.expectEqual(@as(usize, 1), bounded.len);
    try std.testing.expect(bounded[0] == &one);

    try std.testing.expectEqual(@as(usize, 0), historyEntries(&whole, 0).len);
    try std.testing.expectEqual(@as(usize, 0), historyEntries(&whole, -1).len);
}

test "the load refusal line names the readline version found and the 8.2 floor" {
    var buf: [unsupported_version_buf_bytes]u8 = undefined;

    try std.testing.expectEqualStrings("bash_history_autocomplete: shell readline is 0x0801, but this plugin needs readline 8.2 or newer (0x0802)\n", unsupportedVersionMessage(&buf, 0x0801).?);
    try std.testing.expectEqualStrings("bash_history_autocomplete: shell readline is 0x0603, but this plugin needs readline 8.2 or newer (0x0802)\n", unsupportedVersionMessage(&buf, 0x0603).?);
    try std.testing.expectEqualStrings("bash_history_autocomplete: shell readline is 0xffffffff, but this plugin needs readline 8.2 or newer (0x0802)\n", unsupportedVersionMessage(&buf, -1).?);

    const line = unsupportedVersionMessage(&buf, 0x0801).?;
    var exact: [unsupported_version_buf_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(line, unsupportedVersionMessage(exact[0..line.len], 0x0801).?);
    try std.testing.expect(unsupportedVersionMessage(exact[0 .. line.len - 1], 0x0801) == null);
}

test "a missing symbol line is built whole or not at all" {
    var buf: [missing_symbol_buf_bytes]u8 = undefined;

    const line = missingSymbolMessage(&buf, "rl_redisplay_function").?;
    try std.testing.expectEqualStrings("bash_history_autocomplete: missing symbol rl_redisplay_function\n", line);

    var exact: [missing_symbol_buf_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("bash_history_autocomplete: missing symbol rl_redisplay_function\n", missingSymbolMessage(exact[0..line.len], "rl_redisplay_function").?);
    try std.testing.expect(missingSymbolMessage(exact[0 .. line.len - 1], "rl_redisplay_function") == null);

    inline for (@typeInfo(Raw).@"struct".field_names) |name| {
        try std.testing.expect(missingSymbolMessage(&buf, name) != null);
    }
}
