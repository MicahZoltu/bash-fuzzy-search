//! The history list and history file operations `pick` runs: the delete loop, the reload, the rewrite and the picker's input stream, over the entries the readline history table holds.
//! Thin over `*const Syms`, so a test drives each one through a fake `Syms` and the library links no history symbol.

const std = @import("std");
const wire = @import("../wire.zig");
const abi = @import("../bash/abi.zig");
const counters = @import("counters.zig");
const bounded_line = @import("bounded_line.zig");
const symbols = @import("../bash/syms.zig");

const Syms = symbols.Syms;

/// The highest index in `entries` whose entry text matches `text` byte for byte, or null when none does; `text` must be non-empty, which `deleteHistoryText` meets by returning before it calls this, and an entry with no text is skipped.
/// Each entry is read at most `text.len + 1` bytes, so an entry longer than `text` is passed over without reading on.
fn lastMatchingIndex(entries: []const *abi.HistEntry, text: []const u8) ?usize {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const line = entries[i].line orelse continue;
        const candidate = bounded_line.boundedLine(line, text.len + 1) orelse continue;
        if (std.mem.eql(u8, candidate, text)) return i;
    }
    return null;
}

/// Deletes every history entry whose text matches `text` byte for byte and returns how many went, touching no file; `pick` rewrites the file afterwards when this returns non-zero.
/// `text` must be non-empty, or an entry that stores no text would be deleted by it.
pub fn deleteHistoryText(s: *const Syms, text: []const u8) usize {
    if (text.len == 0) return 0;
    var removed: usize = 0;
    while (true) {
        const history_list = s.history_list() orelse return removed;
        const length_before = s.history_length.*;
        const entries = symbols.historyEntries(history_list, length_before);
        const which = lastMatchingIndex(entries, text) orelse return removed;
        const entry = s.remove_history(@intCast(which));
        if (s.history_length.* >= length_before) return removed;
        clampHistoryPos(s);
        if (entry) |removed_entry| _ = s.free_history_entry(removed_entry);
        removed += 1;
    }
}

/// Moves readline's history position back inside the shortened list, as bash's own `history -d` does, so the next Up recalls an entry instead of ringing the bell.
fn clampHistoryPos(s: *const Syms) void {
    if (s.where_history() > s.history_length.*) _ = s.history_set_pos(s.history_length.*);
}

/// The ways building the picker's input stream can fail, each with its own diagnostic in `pick`, so an allocation failure is not reported as an entry without text and a history too large for the picker is not reported as either.
const HistoryMarshalError = error{ MissingEntryText, OutOfMemory, HistoryTooLarge };

/// Builds the picker's stdin from `entries` in list order, so frame `i` is history index `i`; an entry with no text fails the marshal, since a skipped frame would shift every later index.
/// The whole framed stream is measured against `wire.max_input_bytes`, NUL terminators included, before anything is allocated for it, so the plugin never writes a stream the picker is documented to refuse.
pub fn marshalHistoryEntries(gpa: std.mem.Allocator, entries: []const *abi.HistEntry) HistoryMarshalError![]u8 {
    var texts = std.ArrayList(wire.Entry).empty;
    defer texts.deinit(gpa);
    var framed: usize = 0;
    for (entries) |entry| {
        const line = entry.line orelse return error.MissingEntryText;
        const text = std.mem.span(line);
        framed = framed +| (text.len +| 1);
        if (framed > wire.max_input_bytes) return error.HistoryTooLarge;
        try texts.append(gpa, .{ .text = text });
    }
    return wire.marshalEntries(gpa, texts.items);
}

/// The text of the entry at `index` in the shell's history list, or null when the list is absent or `index` is past the end; the list is bounded by both its null terminator and `history_length`.
pub fn entryTextAt(s: *const Syms, index: usize) ?[:0]const u8 {
    const history_list = s.history_list() orelse return null;
    const entries = symbols.historyEntries(history_list, s.history_length.*);
    if (index >= entries.len) return null;
    const line = entries[index].line orelse return null;
    return std.mem.span(line);
}

/// Reloads the in-memory history list from `histfile` and resets `history_lines_this_session` so the next `history -a` writes nothing again.
pub fn refreshHistory(s: *const Syms, histfile: [*:0]const u8) void {
    s.clear_history();
    const read_ok = s.read_history(histfile) == 0;
    s.history_lines_in_file.* = counters.reloadOffset(read_ok, s.history_lines_read_from_file.*);
    s.history_lines_this_session.* = 0;
    s.using_history();
}

/// The ways `persistHistory` can fail: `write_history` returned non-zero, so the shortened list did not reach the file.
const HistoryPersistError = error{HistoryWriteFailed};

/// Writes the list back to `histfile` after a pull of what other shells appended, and leaves both line counters as the next prompt needs them.
/// The offset becomes `counters.EntryLines` over the entries written, and a failed write leaves the post-pull count instead.
pub fn persistHistory(s: *const Syms, histfile: [*:0]const u8) HistoryPersistError!void {
    const pulled = s.read_history_range(histfile, s.history_lines_in_file.*, -1) == 0;
    s.using_history();
    if (s.write_history(histfile) != 0) {
        if (pulled) s.history_lines_in_file.* = s.history_lines_read_from_file.*;
        return error.HistoryWriteFailed;
    }
    const entries = if (s.history_list()) |history_list| symbols.historyEntries(history_list, s.history_length.*) else &[_]*abi.HistEntry{};
    var tally = counters.EntryLines{};
    for (entries) |entry| tally.add(if (entry.line) |text| std.mem.span(text) else null);
    var lines = tally.total;
    if (s.get_string_value("HISTFILESIZE")) |value| {
        if (counters.histfilesizeLimit(std.mem.span(value))) |limit| {
            const truncate_ok = s.history_truncate_file(histfile, limit) == 0;
            lines = counters.truncatedLineCount(lines, truncate_ok, limit);
        }
    }
    s.history_lines_in_file.* = @intCast(lines);
    s.history_lines_this_session.* = 0;
    s.using_history();
}

const fake_history = @import("../testing/fake_history.zig");

test "the newest entry with exactly the requested text supplies the index" {
    var one_text = "echo one".*;
    var again_text = "echo one".*;
    var upper_text = "Echo one".*;
    var longer_text = "echo one more".*;
    var shorter_text = "echo on".*;
    var other_text = "echo two".*;
    var blank = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var again = abi.HistEntry{ .line = &again_text, .timestamp = null, .data = null };
    var upper = abi.HistEntry{ .line = &upper_text, .timestamp = null, .data = null };
    var longer = abi.HistEntry{ .line = &longer_text, .timestamp = null, .data = null };
    var shorter = abi.HistEntry{ .line = &shorter_text, .timestamp = null, .data = null };
    var other = abi.HistEntry{ .line = &other_text, .timestamp = null, .data = null };

    const copies = [_]*abi.HistEntry{ &one, &again };
    try std.testing.expectEqual(@as(?usize, 1), lastMatchingIndex(&copies, "echo one"));

    const with_null = [_]*abi.HistEntry{ &one, &blank };
    try std.testing.expectEqual(@as(?usize, 0), lastMatchingIndex(&with_null, "echo one"));

    const near = [_]*abi.HistEntry{ &upper, &longer, &shorter, &other };
    try std.testing.expectEqual(@as(?usize, null), lastMatchingIndex(&near, "echo one"));

    try std.testing.expectEqual(@as(?usize, null), lastMatchingIndex(&copies, "echo three"));
}

test "delete removes every exact copy newest first and frees each removed entry" {
    var one_text = "echo one".*;
    var one_again_text = "echo one".*;
    var ls_text = "ls ".*;
    var two_text = "echo two".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var one_again = abi.HistEntry{ .line = &one_again_text, .timestamp = null, .data = null };
    var ls = abi.HistEntry{ .line = &ls_text, .timestamp = null, .data = null };
    var two = abi.HistEntry{ .line = &two_text, .timestamp = null, .data = null };
    var h: fake_history.FakeHistory = .{};
    h.setEntries(&.{ &one, &ls, &one_again, &two });
    const s = h.syms();

    try std.testing.expectEqual(@as(usize, 2), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(c_int, 2), h.length);
    try std.testing.expectEqual(@as(usize, 2), h.removed_count);
    try std.testing.expectEqual(@as(c_int, 2), h.removed_indices[0]);
    try std.testing.expectEqual(@as(c_int, 0), h.removed_indices[1]);
    try std.testing.expectEqual(@as(usize, 2), h.freed_count);
    try std.testing.expect(h.list[0] == &ls);
    try std.testing.expect(h.list[1] == &two);
    try std.testing.expect(h.list[2] == null);

    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, "ls"));
    try std.testing.expectEqual(@as(usize, 2), h.removed_count);
    try std.testing.expectEqual(@as(c_int, 2), h.length);

    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, "echo three"));
    try std.testing.expectEqual(@as(usize, 2), h.removed_count);
}

test "delete moves readline's history position back inside the shortened list" {
    var one_text = "echo one".*;
    var one_again_text = "echo one".*;
    var ls_text = "ls ".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var one_again = abi.HistEntry{ .line = &one_again_text, .timestamp = null, .data = null };
    var ls = abi.HistEntry{ .line = &ls_text, .timestamp = null, .data = null };
    var h: fake_history.FakeHistory = .{ .offset = 3 };
    h.setEntries(&.{ &one, &ls, &one_again });
    const s = h.syms();

    try std.testing.expectEqual(@as(usize, 2), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(usize, 2), h.set_pos_calls);
    try std.testing.expectEqual(@as(c_int, 1), h.offset);
    try std.testing.expectEqual(@as(c_int, 1), h.length);

    h.reset();
    h.setEntries(&.{ &one, &one_again, &ls });
    try std.testing.expectEqual(@as(usize, 2), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(c_int, 0), h.offset);
    try std.testing.expectEqual(@as(usize, 0), h.set_pos_calls);
}

test "delete removes every copy across a reallocated history list" {
    var one_text = "echo one".*;
    var one_again_text = "echo one".*;
    var ls_text = "ls ".*;
    var two_text = "echo two".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var one_again = abi.HistEntry{ .line = &one_again_text, .timestamp = null, .data = null };
    var ls = abi.HistEntry{ .line = &ls_text, .timestamp = null, .data = null };
    var two = abi.HistEntry{ .line = &two_text, .timestamp = null, .data = null };
    var h: fake_history.FakeHistory = .{ .list_mode = .reallocating };
    h.setEntries(&.{ &one, &ls, &one_again, &two });
    const s = h.syms();

    try std.testing.expectEqual(@as(usize, 2), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(c_int, 2), h.length);
    try std.testing.expectEqual(@as(usize, 3), h.list_calls);
    try std.testing.expectEqual(@as(usize, 2), h.removed_count);
    try std.testing.expectEqual(@as(c_int, 2), h.removed_indices[0]);
    try std.testing.expectEqual(@as(c_int, 0), h.removed_indices[1]);
    try std.testing.expectEqual(@as(usize, 2), h.freed_count);
    try std.testing.expect(h.list[0] == &ls);
    try std.testing.expect(h.list[1] == &two);
    try std.testing.expect(h.list[2] == null);
}

test "an entry stored with leading whitespace stays unless the text carries it" {
    var padded_text = "  echo one".*;
    var exact_text = "echo one".*;
    var padded = abi.HistEntry{ .line = &padded_text, .timestamp = null, .data = null };
    var exact = abi.HistEntry{ .line = &exact_text, .timestamp = null, .data = null };
    var h: fake_history.FakeHistory = .{};
    h.setEntries(&.{ &padded, &exact });
    const s = h.syms();

    try std.testing.expectEqual(@as(usize, 1), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(usize, 1), h.removed_count);
    try std.testing.expectEqual(@as(c_int, 1), h.removed_indices[0]);
    try std.testing.expectEqual(@as(c_int, 1), h.length);
    try std.testing.expectEqual(@as(usize, 1), h.freed_count);
    try std.testing.expect(h.list[0] == &padded);

    try std.testing.expectEqual(@as(usize, 1), deleteHistoryText(&s, "  echo one"));
    try std.testing.expectEqual(@as(usize, 2), h.removed_count);
    try std.testing.expectEqual(@as(c_int, 0), h.length);
}

test "a removal that returns no entry ends the deletion loop after one call" {
    var one_text = "echo one".*;
    var h: fake_history.FakeHistory = .{ .remove_mode = .returns_null };
    h.setLines(&.{ &one_text, &one_text });
    const s = h.syms();

    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(usize, 1), h.remove_calls);
    try std.testing.expectEqual(@as(usize, 0), h.freed_count);
    try std.testing.expectEqual(@as(c_int, 2), h.length);
}

test "a removal that returns no entry after shortening the list is counted and the loop continues" {
    var one_text = "echo one".*;
    var h: fake_history.FakeHistory = .{ .remove_mode = .returns_null_after_shorten };
    h.setLines(&.{ &one_text, &one_text });
    const s = h.syms();

    try std.testing.expectEqual(@as(usize, 2), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(c_int, 0), h.length);
    try std.testing.expectEqual(@as(usize, 2), h.removed_count);
    try std.testing.expectEqual(@as(usize, 0), h.freed_count);
}

test "a removal that returns an entry without shortening the list ends the deletion loop after one call" {
    var one_text = "echo one".*;
    var h: fake_history.FakeHistory = .{ .remove_mode = .stuck };
    h.setLines(&.{ &one_text, &one_text });
    h.remove_stuck_entry = h.list[1];
    const s = h.syms();

    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(usize, 1), h.remove_calls);
    try std.testing.expectEqual(@as(usize, 0), h.freed_count);
    try std.testing.expectEqual(@as(c_int, 2), h.length);
}

test "an empty search text deletes nothing even when an entry stores no text" {
    var blank_text = "".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{&blank_text});
    const s = h.syms();

    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, ""));
    try std.testing.expectEqual(@as(usize, 0), h.removed_count);
    try std.testing.expectEqual(@as(c_int, 1), h.length);
}

test "an absent or empty history list deletes nothing and attempts no removal" {
    var one_text = "echo one".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var h: fake_history.FakeHistory = .{ .remove_mode = .returns_null, .list_mode = .absent };
    h.setEntries(&.{&one});
    const s = h.syms();

    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(usize, 0), h.remove_calls);

    h.list_mode = .present;
    h.length = 0;
    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(usize, 0), h.remove_calls);
    try std.testing.expectEqual(@as(c_int, 0), h.length);
    try std.testing.expect(h.list[0] == &one);
}

test "entries are framed NUL-terminated oldest first" {
    const gpa = std.testing.allocator;
    var first_text = "echo one".*;
    var second_text = "cat <<EOF\nhi\nEOF\n".*;
    var third_text = "pwd".*;
    var first = abi.HistEntry{ .line = &first_text, .timestamp = null, .data = null };
    var second = abi.HistEntry{ .line = &second_text, .timestamp = null, .data = null };
    var third = abi.HistEntry{ .line = &third_text, .timestamp = null, .data = null };
    const entries = [_]*abi.HistEntry{ &first, &second, &third };

    const frames = try marshalHistoryEntries(gpa, &entries);
    defer gpa.free(frames);

    try std.testing.expectEqualStrings("echo one\x00cat <<EOF\nhi\nEOF\n\x00pwd\x00", frames);
}

test "an empty entry is a zero-length frame in its own place" {
    const gpa = std.testing.allocator;
    var one_text = "echo one".*;
    var empty_text = "".*;
    var two_text = "echo two".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var empty = abi.HistEntry{ .line = &empty_text, .timestamp = null, .data = null };
    var two = abi.HistEntry{ .line = &two_text, .timestamp = null, .data = null };
    const entries = [_]*abi.HistEntry{ &one, &empty, &two };

    const frames = try marshalHistoryEntries(gpa, &entries);
    defer gpa.free(frames);

    try std.testing.expectEqualStrings("echo one\x00\x00echo two\x00", frames);
}

test "an entry with no text fails the marshal instead of shifting indices" {
    const gpa = std.testing.allocator;
    var one_text = "echo one".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var missing = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    const entries = [_]*abi.HistEntry{ &one, &missing };

    try std.testing.expectError(error.MissingEntryText, marshalHistoryEntries(gpa, &entries));
}

test "a history larger than the picker's input cap is refused before it is marshalled" {
    const gpa = std.testing.allocator;

    {
        const at_cap = try gpa.allocSentinel(u8, wire.max_input_bytes - 1, 0);
        defer gpa.free(at_cap);
        @memset(at_cap, 'x');
        var fits = abi.HistEntry{ .line = at_cap.ptr, .timestamp = null, .data = null };
        const fitting = [_]*abi.HistEntry{&fits};
        const frames = try marshalHistoryEntries(gpa, &fitting);
        defer gpa.free(frames);
        try std.testing.expectEqual(@as(usize, wire.max_input_bytes), frames.len);
    }

    {
        const over_cap = try gpa.allocSentinel(u8, wire.max_input_bytes, 0);
        defer gpa.free(over_cap);
        @memset(over_cap, 'y');
        var overflows = abi.HistEntry{ .line = over_cap.ptr, .timestamp = null, .data = null };
        const overflowing = [_]*abi.HistEntry{&overflows};
        try std.testing.expectError(error.HistoryTooLarge, marshalHistoryEntries(gpa, &overflowing));
    }

    {
        const half = try gpa.allocSentinel(u8, wire.max_input_bytes / 2, 0);
        defer gpa.free(half);
        @memset(half, 'z');
        var first = abi.HistEntry{ .line = half.ptr, .timestamp = null, .data = null };
        var second = abi.HistEntry{ .line = half.ptr, .timestamp = null, .data = null };
        const split = [_]*abi.HistEntry{ &first, &second };
        try std.testing.expectError(error.HistoryTooLarge, marshalHistoryEntries(gpa, &split));
    }
}

test "a reload reads the file, takes the lines just read as the file offset and resets the session count" {
    var h: fake_history.FakeHistory = .{ .lines_read_from_file = 10, .lines_in_file = 3, .lines_this_session = 4 };
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    refreshHistory(&s, &histfile);

    // The list is cleared and read before the position is reset, so the next submitted line appends to the reloaded list instead of blanking entry 1.
    try std.testing.expectEqualSlices(fake_history.Call, &.{ .clear, .read, .using }, h.calls[0..h.call_count]);
    try std.testing.expectEqualStrings("/tmp/hist", h.path.?);

    try std.testing.expectEqual(@as(c_int, 10), h.lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), h.lines_this_session);
}

test "a failed reload sets the file offset to zero rather than to a counter a readline left behind" {
    var h: fake_history.FakeHistory = .{ .read_rc = 2, .lines_read_from_file = 10, .lines_in_file = 3, .lines_this_session = 4 };
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    refreshHistory(&s, &histfile);

    try std.testing.expectEqualSlices(fake_history.Call, &.{ .clear, .read, .using }, h.calls[0..h.call_count]);
    // Readline 8.2 zeroes that counter before it opens the file, so a real failed read agrees with the 0 set here; the plugin sets it itself so the offset does not depend on that.
    try std.testing.expectEqual(@as(c_int, 0), h.lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), h.lines_this_session);
}

test "a rewrite sets the file offset to the lines the entries take, not to the timestamps or the entries" {
    var first = "echo one".*;
    var multi = "cat <<EOF\nhello\nEOF".*;
    var last = "echo last".*;
    var h: fake_history.FakeHistory = .{ .lines_in_file = 7, .lines_this_session = 2 };
    h.setLines(&.{ &first, &multi, &last });
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    try std.testing.expectEqualSlices(fake_history.Call, &.{ .read_range, .using, .write, .using }, h.calls[0..h.call_count]);
    try std.testing.expectEqual(@as(c_int, 7), h.range_from);
    try std.testing.expectEqual(@as(c_int, -1), h.range_to);

    // The three entries take 1, 3 and 1 lines, which is what readline counts for the file written with a `#<epoch>` line before each entry: the entries' own newlines are counted and the timestamp lines are not.
    try std.testing.expectEqual(@as(c_int, 5), h.lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), h.lines_this_session);

    try std.testing.expectEqual(@as(usize, 0), h.truncate_calls);
}

test "HISTFILESIZE cuts the file to a number of non-timestamp lines and the offset to them" {
    var first = "a".*;
    var multi = "b\nb2\nb3".*;
    var last = "c".*;
    const lines = [_][*:0]u8{ &first, &multi, &last };
    var h: fake_history.FakeHistory = .{ .histfilesize = "2" };
    h.setLines(&lines);
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    try std.testing.expectEqual(@as(usize, 1), h.truncate_calls);
    try std.testing.expectEqual(@as(c_int, 2), h.truncate_lines);
    try std.testing.expectEqual(@as(c_int, 2), h.lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), h.lines_this_session);

    h.reset();
    h.setLines(&lines);
    h.histfilesize = "10";
    try persistHistory(&s, &histfile);
    try std.testing.expectEqual(@as(usize, 1), h.truncate_calls);
    try std.testing.expectEqual(@as(c_int, 10), h.truncate_lines);
    try std.testing.expectEqual(@as(c_int, 5), h.lines_in_file);

    h.reset();
    h.setLines(&lines);
    h.histfilesize = "0";
    try persistHistory(&s, &histfile);
    try std.testing.expectEqual(@as(usize, 1), h.truncate_calls);
    try std.testing.expectEqual(@as(c_int, 0), h.truncate_lines);
    try std.testing.expectEqual(@as(c_int, 0), h.lines_in_file);
}

test "a failed HISTFILESIZE truncation leaves the offset at the lines written" {
    var first = "a".*;
    var multi = "b\nb2\nb3".*;
    var last = "c".*;
    var h: fake_history.FakeHistory = .{ .histfilesize = "2", .truncate_rc = -1 };
    h.setLines(&.{ &first, &multi, &last });
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    try std.testing.expectEqual(@as(usize, 1), h.truncate_calls);
    try std.testing.expectEqual(@as(c_int, 2), h.truncate_lines);
    try std.testing.expectEqual(@as(c_int, 5), h.lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), h.lines_this_session);
}

test "a rewrite sets history_lines_in_file, the offset history -n passes, and leaves history_lines_read_from_file to the pull" {
    var first = "echo one".*;
    var multi = "cat <<EOF\nhello\nEOF".*;
    var last = "echo last".*;
    // The pull starts at the offset the shell holds and scans a file of 11 non-timestamp lines, which readline records in history_lines_read_from_file; the rewritten file holds 1 + 3 + 1 = 5 lines.
    var h: fake_history.FakeHistory = .{ .lines_in_file = 7, .lines_read_from_file = 2, .range_lines_scanned = 11 };
    h.setLines(&.{ &first, &multi, &last });
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    try std.testing.expectEqual(@as(c_int, 7), h.range_from);
    // The offset must not be taken from history_lines_read_from_file, which only records the pull's scan and is overwritten by the next read.
    try std.testing.expectEqual(@as(c_int, 5), h.lines_in_file);
    try std.testing.expectEqual(@as(c_int, 11), h.lines_read_from_file);
}

test "a HISTFILESIZE that names no line limit truncates nothing" {
    var first = "echo one".*;
    var last = "echo two".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ &first, &last });
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    for ([_][*:0]const u8{ "many", "-3" }) |value| {
        h.reset();
        h.setLines(&.{ &first, &last });
        h.histfilesize = value;
        try persistHistory(&s, &histfile);
        try std.testing.expectEqual(@as(usize, 0), h.truncate_calls);
        try std.testing.expectEqual(@as(c_int, 2), h.lines_in_file);
        try std.testing.expectEqual(@as(c_int, 0), h.lines_this_session);
    }
}

test "an entry with no text adds no line to the count" {
    var first = "a".*;
    var last = "b\nb2".*;
    // A null entry counts no line, and `marshalHistoryEntries` would fail this list before `persistHistory` saw it.
    var first_entry = abi.HistEntry{ .line = &first, .timestamp = null, .data = null };
    var blank_entry = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    var last_entry = abi.HistEntry{ .line = &last, .timestamp = null, .data = null };
    var h: fake_history.FakeHistory = .{};
    h.setEntries(&.{ &first_entry, &blank_entry, &last_entry });
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    try std.testing.expectEqual(@as(c_int, 3), h.lines_in_file);
}

test "a failed write sets the offset to the post-pull count and still resets the position" {
    var first = "echo one".*;
    var last = "echo two".*;
    var h: fake_history.FakeHistory = .{ .lines_in_file = 9, .lines_this_session = 3, .range_lines_scanned = 12, .write_rc = -1 };
    h.setLines(&.{ &first, &last });
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    try std.testing.expectError(error.HistoryWriteFailed, persistHistory(&s, &histfile));

    try std.testing.expectEqualSlices(fake_history.Call, &.{ .read_range, .using, .write }, h.calls[0..h.call_count]);
    try std.testing.expectEqual(@as(c_int, 12), h.lines_in_file);
    try std.testing.expectEqual(@as(c_int, 12), h.lines_read_from_file);
    try std.testing.expectEqual(@as(c_int, 3), h.lines_this_session);
    try std.testing.expectEqual(@as(usize, 0), h.truncate_calls);
}

test "a pull that appends an entry is counted in the offset the rewrite sets" {
    var first = "echo one".*;
    var pulled = "echo pulled".*;
    var h: fake_history.FakeHistory = .{ .lines_in_file = 1, .range_pull_line = &pulled, .range_lines_scanned = 2 };
    h.setLines(&.{&first});
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    try std.testing.expectEqual(@as(c_int, 1), h.range_from);
    try std.testing.expectEqual(@as(c_int, 2), h.length);
    try std.testing.expectEqualStrings("echo one", std.mem.span(h.list[0].?.line.?));
    try std.testing.expectEqualStrings("echo pulled", std.mem.span(h.list[1].?.line.?));
    try std.testing.expectEqual(@as(c_int, 2), h.lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), h.lines_this_session);
}

test "a failed pull leaves the file offset where it was instead of taking a counter the pull never set" {
    var first = "echo one".*;
    var last = "echo two".*;
    // The pull fails as readline does when the file has gone missing, and the stale 12 it never set must not become the offset: a stale-low offset would make the next `history -n` re-read lines already in memory.
    var h: fake_history.FakeHistory = .{ .range_rc = 2, .lines_in_file = 9, .lines_read_from_file = 12, .lines_this_session = 3, .write_rc = -1 };
    h.setLines(&.{ &first, &last });
    const s = h.syms();
    var histfile = "/tmp/hist".*;

    try std.testing.expectError(error.HistoryWriteFailed, persistHistory(&s, &histfile));

    try std.testing.expectEqualSlices(fake_history.Call, &.{ .read_range, .using, .write }, h.calls[0..h.call_count]);
    try std.testing.expectEqual(@as(c_int, 9), h.range_from);
    try std.testing.expectEqual(@as(c_int, 9), h.lines_in_file);
    try std.testing.expectEqual(@as(c_int, 3), h.lines_this_session);
}

test "an index past the history list reads no entry" {
    var one_text = "echo one".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ &one_text, &one_text });
    const s = h.syms();

    // The fixture holds two entries, both "echo one", oldest first.
    try std.testing.expect(entryTextAt(&s, 0) != null);
    try std.testing.expectEqualStrings("echo one", entryTextAt(&s, 1).?);

    try std.testing.expect(entryTextAt(&s, 2) == null);
    try std.testing.expect(entryTextAt(&s, 99) == null);
    h.list_mode = .absent;
    try std.testing.expect(entryTextAt(&s, 0) == null);
}
