//! The history list and history file operations `pick` runs: the walk over `history_list`, the delete loop, the reload, the rewrite and the picker's input stream.
//! Thin over `*const Syms`, so a test drives each one through a fake `Syms` and the library links no history symbol.

const std = @import("std");
const wire = @import("../wire.zig");
const abi = @import("../bash/abi.zig");
const counters = @import("counters.zig");
const symbols = @import("../bash/syms.zig");

const Syms = symbols.Syms;

/// The line of a history entry over the first `limit` bytes of it, or null when no sentinel lies inside those bytes, so a hint never reads further into an entry than the bytes it could draw from and a matcher never reads further than the byte that decides its comparison.
pub fn boundedLine(text: [*:0]const u8, limit: usize) ?[:0]const u8 {
    for (0..limit) |n| {
        if (text[n] == 0) return text[0..n :0];
    }
    return null;
}

/// The entries `history_list` stores up to `length`, stopping at the first null entry as well, so a `history_length` that does not match the array cannot walk past its terminator.
pub fn historyEntries(list: [*]const ?*abi.HistEntry, length: c_int) []const ?*abi.HistEntry {
    if (length <= 0) return list[0..0];
    const max: usize = @intCast(length);
    var count: usize = 0;
    while (count < max and list[count] != null) : (count += 1) {}
    return list[0..count];
}

/// The highest index in `entries` whose entry text matches `text` byte for byte, or null when none does; `text` must be non-empty, which `deleteHistoryText` meets by returning before it calls this, and an entry with no text is skipped.
/// Each entry is read at most `text.len + 1` bytes, so an entry longer than `text` is passed over without reading on.
fn lastMatchingIndex(entries: []const ?*abi.HistEntry, text: []const u8) ?usize {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = entries[i] orelse break;
        const line = entry.line orelse continue;
        const candidate = boundedLine(line, text.len + 1) orelse continue;
        if (std.mem.eql(u8, candidate, text)) return i;
    }
    return null;
}

/// Deletes every history entry whose text matches `text` byte for byte and returns how many went, touching no file; `pick` rewrites the file afterwards when this returns non-zero.
/// `text` must be non-empty, and the early return on an empty one keeps an entry that stores no text from being deleted by it; every pass re-reads `history_list` and `history_length`, so no index outlives the list it came from, and an entry is freed only once its removal was seen to shorten the list.
pub fn deleteHistoryText(s: *const Syms, text: []const u8) usize {
    if (text.len == 0) return 0;
    var removed: usize = 0;
    while (true) {
        const list = s.history_list() orelse return removed;
        const length_before = s.history_length.*;
        const entries = historyEntries(list, length_before);
        const which = lastMatchingIndex(entries, text) orelse return removed;
        const entry = s.remove_history(@intCast(which));
        if (s.history_length.* >= length_before) return removed;
        clampHistoryPos(s);
        if (entry) |removed_entry| _ = s.free_history_entry(removed_entry);
        removed += 1;
    }
}

/// Moves readline's history position back inside the shortened list, as bash's own `history -d` does: `remove_history` leaves the position where it was, so one that sat at the end of the list lands past the last entry and readline's next Up rings the bell before it recalls anything.
fn clampHistoryPos(s: *const Syms) void {
    if (s.where_history() > s.history_length.*) _ = s.history_set_pos(s.history_length.*);
}

/// The ways building the picker's input stream can fail, each with its own diagnostic in `pick`, so an allocation failure is not reported as an entry without text and a history too large for the picker is not reported as either.
pub const HistoryMarshalError = error{ MissingEntryText, OutOfMemory, HistoryTooLarge };

/// Builds the picker's stdin from `entries` in list order, framed as `wire.parseEntries` reads it, so frame `i` is history index `i`; an entry with no text fails the marshal rather than becoming a skipped frame that would shift every later index, while an entry whose text is empty is a zero-length frame `parseEntries` keeps in its own place.
/// The whole framed stream is measured against `wire.max_input_bytes`, NUL terminators included, before anything is allocated for it, so the plugin never writes a stream the picker is documented to refuse.
pub fn marshalHistoryEntries(gpa: std.mem.Allocator, entries: []const ?*abi.HistEntry) HistoryMarshalError![]u8 {
    var texts = std.ArrayList(wire.Entry).empty;
    defer texts.deinit(gpa);
    var framed: usize = 0;
    for (entries) |maybe| {
        const entry = maybe orelse break;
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
    const list = s.history_list() orelse return null;
    const entries = historyEntries(list, s.history_length.*);
    if (index >= entries.len) return null;
    const entry = entries[index] orelse return null;
    const line = entry.line orelse return null;
    return std.mem.span(line);
}

/// Reloads the in-memory history list from `histfile` and leaves `history_lines_in_file` as the offset the next `history -n` passes as `read_history_range`'s `from`.
/// A failed read sets that offset to 0 rather than taking a counter a readline left behind, and `history_lines_this_session` resets so the next `history -a` writes nothing again.
pub fn refreshHistory(s: *const Syms, histfile: [*:0]const u8) void {
    s.clear_history();
    const read_ok = s.read_history(histfile) == 0;
    s.history_lines_in_file.* = counters.reloadOffset(read_ok, s.history_lines_read_from_file.*);
    s.history_lines_this_session.* = 0;
    s.using_history();
}

/// The ways `persistHistory` can fail: `write_history` returned non-zero, so the shortened list did not reach the file.
pub const HistoryPersistError = error{HistoryWriteFailed};

/// Writes the list back to `histfile` after a pull of what other shells appended, and leaves `history_lines_in_file` and `history_lines_this_session` as the next prompt's `history -a` and `history -n` need them.
/// Readline's read side counts the file's non-timestamp physical lines while its write side counts entries, so the offset becomes `counters.historyLineCount` over the entries written, and a failed write leaves the post-pull count instead.
/// A failed `history_truncate_file` leaves the count at the lines written, because clamping a failed truncation would sit below the file's real line count and let the next `history -n` re-read the tail.
pub fn persistHistory(s: *const Syms, histfile: [*:0]const u8) HistoryPersistError!void {
    const pulled = s.read_history_range(histfile, s.history_lines_in_file.*, -1) == 0;
    s.using_history();
    if (s.write_history(histfile) != 0) {
        if (pulled) s.history_lines_in_file.* = s.history_lines_read_from_file.*;
        return error.HistoryWriteFailed;
    }
    const entries = if (s.history_list()) |list| historyEntries(list, s.history_length.*) else &[_]?*abi.HistEntry{};
    var lines = counters.historyLineCount(entries);
    if (s.get_string_value("HISTFILESIZE")) |value| {
        if (counters.histfilesizeLimit(std.mem.span(value))) |limit| {
            const truncate_ok = s.history_truncate_file(histfile, limit) == 0;
            lines = counters.truncatedLineCount(lines, truncate_ok, limit);
        }
    }
    // `history_truncate_file` counts non-timestamp lines and keeps the last `limit` of them, so a limit that falls inside a multi-line command cuts it into a fragment that the file's next reload splits, which is a limit of bash's history file format.
    s.history_lines_in_file.* = @intCast(lines);
    s.history_lines_this_session.* = 0;
    s.using_history();
}

/// The history array the deletion tests walk, oldest first with a null terminator, as `history_list` hands it back.
pub var fake_delete_history: [8]?*abi.HistEntry = @splat(null);

/// The fake `history_length` the deletion tests' `Syms` points at; the fake `remove_history` updates it as readline updates the real one.
pub var fake_delete_length: c_int = 0;

/// Stands in for `history_list` in the deletion tests.
fn fakeDeleteHistoryList() callconv(.c) ?[*]?*abi.HistEntry {
    return &fake_delete_history;
}

/// Stands in for a `history_list` that hands back no array at all, as a shell with no history list does.
fn fakeAbsentHistoryList() callconv(.c) ?[*]?*abi.HistEntry {
    return null;
}

/// The indices the fake `remove_history` functions were given, in call order, so a test can see that deletions run newest first; `fakeRemoveHistory` and `fakeAltRemoveHistory` both write into it.
pub var fake_removed_indices: [8]c_int = undefined;

/// How many of `fake_removed_indices` hold an index, so a test can see how many deletions were asked for.
pub var fake_removed_count: usize = 0;

/// Stands in for `remove_history`: it records the index, shifts the entries after it down by one, decrements the fake `history_length`, null-terminates the shortened array and returns the removed entry unfreed, as readline does.
fn fakeRemoveHistory(which: c_int) callconv(.c) ?*abi.HistEntry {
    if (which < 0 or which >= fake_delete_length) return null;
    fake_removed_indices[fake_removed_count] = which;
    fake_removed_count += 1;
    const index: usize = @intCast(which);
    const removed = fake_delete_history[index];
    const length: usize = @intCast(fake_delete_length);
    var i = index;
    while (i + 1 < length) : (i += 1) fake_delete_history[i] = fake_delete_history[i + 1];
    fake_delete_length -= 1;
    fake_delete_history[@intCast(fake_delete_length)] = null;
    return removed;
}

/// Counts the calls `fakeRemoveHistoryNull` received, so a test can see how many passes the deletion loop made.
var fake_remove_null_calls: usize = 0;

/// Stands in for a `remove_history` that removes nothing: it counts its calls and returns null, so a deletion loop it feeds ends on the first call.
fn fakeRemoveHistoryNull(which: c_int) callconv(.c) ?*abi.HistEntry {
    _ = which;
    fake_remove_null_calls += 1;
    return null;
}

/// Stands in for a `remove_history` that shortens the list but returns no entry: it removes and counts the entry as readline does, then hands back null, so a deletion loop that stopped on a null return would end without counting the removal that pass made.
fn fakeRemoveHistoryNullAfterShorten(which: c_int) callconv(.c) ?*abi.HistEntry {
    _ = fakeRemoveHistory(which);
    return null;
}

/// Counts the calls `fakeRemoveHistoryStuck` received, so a test can see the deletion loop stopped after one pass.
var fake_remove_stuck_calls: usize = 0;

/// The entry the stuck `remove_history` fixture hands back on every call, which a test sets to an entry its list still holds so a free of it would show in `fake_freed_count`.
var fake_remove_stuck_entry: ?*abi.HistEntry = null;

/// Stands in for a `remove_history` that hands an entry back without shortening the list: it counts its calls and returns the same entry every time, so a deletion loop that rested on `remove_history` alone would run forever and free that entry on every pass.
fn fakeRemoveHistoryStuck(which: c_int) callconv(.c) ?*abi.HistEntry {
    _ = which;
    fake_remove_stuck_calls += 1;
    return fake_remove_stuck_entry;
}

/// Counts the entries the fake `free_history_entry` was handed, so a test can see each removed entry freed once.
pub var fake_freed_count: usize = 0;

/// Stands in for `free_history_entry`: it counts the entry and returns null, since the plugin discards the `histdata_t` readline hands back.
fn fakeFreeHistoryEntry(entry: *abi.HistEntry) callconv(.c) ?*anyopaque {
    _ = entry;
    fake_freed_count += 1;
    return null;
}

/// The position readline's history pointer stands at in the deletion tests: the fake `history_set_pos` moves it, and no removal touches it, as readline's own `remove_history` leaves `history_offset` alone.
var fake_history_offset: c_int = 0;

/// Counts the calls the fake `history_set_pos` received, so a test can see a deletion that adjusted the position and one that left it alone.
var fake_set_pos_calls: usize = 0;

/// Stands in for `where_history`: the history pointer as the fixture last set it.
fn fakeWhereHistory() callconv(.c) c_int {
    return fake_history_offset;
}

/// Stands in for `history_set_pos`: it counts the call and moves the pointer the fake `where_history` reports, as readline does.
fn fakeHistorySetPos(pos: c_int) callconv(.c) c_int {
    fake_set_pos_calls += 1;
    fake_history_offset = pos;
    return 1;
}

/// The first of the two arrays the reallocating fake `history_list` hands out in turn, so consecutive calls return different addresses.
var fake_alt_array_a: [8]?*abi.HistEntry = @splat(null);

/// The second of the two arrays the reallocating fake `history_list` hands out in turn, so a deletion loop that kept the pointer from the first call would read a list the next pass never handed it.
var fake_alt_array_b: [8]?*abi.HistEntry = @splat(null);

/// The entries the reallocating fixture currently holds; its `remove_history` shifts this list, so an array handed out on an earlier pass keeps the entry a later removal took.
var fake_alt_entries: [8]?*abi.HistEntry = @splat(null);

/// The fake `history_length` the reallocating fixture's `Syms` points at; the fake `remove_history` decrements it as readline decrements the real one.
var fake_alt_length: c_int = 0;

/// Which of the two arrays the next reallocating `history_list` call fills and hands back.
var fake_alt_next: usize = 0;

/// How many times the reallocating fake `history_list` was called, so a test can see it was re-read on every pass.
var fake_alt_list_calls: usize = 0;

/// Stands in for `history_list` in the reallocating test: it fills the next of two arrays from the current entries, terminates it at the current length and hands that array back, so every pass sees a different address and a fresh copy of the list.
fn fakeAltHistoryList() callconv(.c) ?[*]?*abi.HistEntry {
    const out = if (fake_alt_next == 0) &fake_alt_array_a else &fake_alt_array_b;
    fake_alt_next = 1 - fake_alt_next;
    fake_alt_list_calls += 1;
    const length: usize = if (fake_alt_length > 0) @intCast(fake_alt_length) else 0;
    var i: usize = 0;
    while (i < length) : (i += 1) out[i] = fake_alt_entries[i];
    out[length] = null;
    return out;
}

/// Stands in for `remove_history` in the reallocating test: it records the index, shifts the current entries down by one, decrements the fake `history_length`, null-terminates the shortened backing list and returns the removed entry unfreed, as readline does.
fn fakeAltRemoveHistory(which: c_int) callconv(.c) ?*abi.HistEntry {
    if (which < 0 or which >= fake_alt_length) return null;
    fake_removed_indices[fake_removed_count] = which;
    fake_removed_count += 1;
    const index: usize = @intCast(which);
    const removed = fake_alt_entries[index];
    const length: usize = @intCast(fake_alt_length);
    var i = index;
    while (i + 1 < length) : (i += 1) fake_alt_entries[i] = fake_alt_entries[i + 1];
    fake_alt_length -= 1;
    fake_alt_entries[@intCast(fake_alt_length)] = null;
    return removed;
}

/// The text of each of the two identical entries `resetDeleteFixture` installs, kept at file scope so the entries' line pointers outlive one test.
var fake_reset_line_a = "echo one".*;
var fake_reset_line_b = "echo one".*;

/// The two identical entries `resetDeleteFixture` installs in `fake_delete_history`, oldest first, so a deletion-loop test starts with two copies of one command.
var fake_reset_entries: [2]abi.HistEntry = undefined;

/// Resets the deletion fixture to two identical copies of `echo one` and clears its call records, so a deletion-loop test starts with a list that has two matching entries.
pub fn resetDeleteFixture() void {
    fake_delete_history = @splat(null);
    fake_reset_entries[0] = .{ .line = &fake_reset_line_a, .timestamp = null, .data = null };
    fake_reset_entries[1] = .{ .line = &fake_reset_line_b, .timestamp = null, .data = null };
    fake_delete_history[0] = &fake_reset_entries[0];
    fake_delete_history[1] = &fake_reset_entries[1];
    fake_delete_length = 2;
    fake_removed_count = 0;
    fake_freed_count = 0;
    fake_remove_null_calls = 0;
    fake_remove_stuck_calls = 0;
    fake_remove_stuck_entry = null;
    fake_alt_array_a = @splat(null);
    fake_alt_array_b = @splat(null);
    fake_alt_entries = @splat(null);
    fake_alt_length = 0;
    fake_alt_next = 0;
    fake_alt_list_calls = 0;
    fake_history_offset = 0;
    fake_set_pos_calls = 0;
}

/// A `Syms` whose bytes are all zero, so a fixture that sets only the fields its path reads fails on a null pointer if the path starts reading one more field, instead of reading whatever the stack held.
fn zeroedSyms() Syms {
    var s: Syms = undefined;
    @memset(std.mem.asBytes(&s), 0);
    return s;
}

/// A `Syms` whose history fields point at the deletion fixture, so a test drives `deleteHistoryText` without readline.
pub fn deletionSyms() Syms {
    var s = zeroedSyms();
    s.history_list = &fakeDeleteHistoryList;
    s.history_length = &fake_delete_length;
    s.remove_history = &fakeRemoveHistory;
    s.free_history_entry = &fakeFreeHistoryEntry;
    s.where_history = &fakeWhereHistory;
    s.history_set_pos = &fakeHistorySetPos;
    return s;
}

/// A `Syms` whose history fields point at the reallocating deletion fixture, so a test drives `deleteHistoryText` across a `history_list` that hands back a different array on each call.
fn reallocatingDeletionSyms() Syms {
    var s = zeroedSyms();
    s.history_list = &fakeAltHistoryList;
    s.history_length = &fake_alt_length;
    s.remove_history = &fakeAltRemoveHistory;
    s.free_history_entry = &fakeFreeHistoryEntry;
    s.where_history = &fakeWhereHistory;
    s.history_set_pos = &fakeHistorySetPos;
    return s;
}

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

    // The newest identical entry wins over the older copy.
    const copies = [_]?*abi.HistEntry{ &one, &again };
    try std.testing.expectEqual(@as(?usize, 1), lastMatchingIndex(&copies, "echo one"));

    // A null line is skipped, so an older exact match is still found.
    const with_null = [_]?*abi.HistEntry{ &one, &blank };
    try std.testing.expectEqual(@as(?usize, 0), lastMatchingIndex(&with_null, "echo one"));

    // Case, length and content all have to match exactly.
    const near = [_]?*abi.HistEntry{ &upper, &longer, &shorter, &other };
    try std.testing.expectEqual(@as(?usize, null), lastMatchingIndex(&near, "echo one"));

    // Absent text finds nothing.
    try std.testing.expectEqual(@as(?usize, null), lastMatchingIndex(&copies, "echo three"));
}

test "delete removes every exact copy newest first and frees each removed entry" {
    resetDeleteFixture();
    defer resetDeleteFixture();

    var one_text = "echo one".*;
    var one_again_text = "echo one".*;
    var ls_text = "ls ".*;
    var two_text = "echo two".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var one_again = abi.HistEntry{ .line = &one_again_text, .timestamp = null, .data = null };
    var ls = abi.HistEntry{ .line = &ls_text, .timestamp = null, .data = null };
    var two = abi.HistEntry{ .line = &two_text, .timestamp = null, .data = null };
    fake_delete_history[0] = &one;
    fake_delete_history[1] = &ls;
    fake_delete_history[2] = &one_again;
    fake_delete_history[3] = &two;
    fake_delete_length = 4;
    const s = deletionSyms();

    // Both copies of the duplicated text go, newest first, and each removed entry is freed once; the unrelated entries stay and `history_length` matches the array.
    try std.testing.expectEqual(@as(usize, 2), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(c_int, 2), fake_delete_length);
    try std.testing.expectEqual(@as(usize, 2), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 2), fake_removed_indices[0]);
    try std.testing.expectEqual(@as(c_int, 0), fake_removed_indices[1]);
    try std.testing.expectEqual(@as(usize, 2), fake_freed_count);
    try std.testing.expect(fake_delete_history[0] == &ls);
    try std.testing.expect(fake_delete_history[1] == &two);
    try std.testing.expect(fake_delete_history[2] == null);

    // A text that differs by a trailing space does not match, so the `ls ` entry stays and no removal is attempted.
    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, "ls"));
    try std.testing.expectEqual(@as(usize, 2), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 2), fake_delete_length);

    // Absent text removes nothing and does not call `remove_history`.
    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, "echo three"));
    try std.testing.expectEqual(@as(usize, 2), fake_removed_count);
}

test "delete moves readline's history position back inside the shortened list" {
    resetDeleteFixture();
    defer resetDeleteFixture();

    var one_text = "echo one".*;
    var one_again_text = "echo one".*;
    var ls_text = "ls ".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var one_again = abi.HistEntry{ .line = &one_again_text, .timestamp = null, .data = null };
    var ls = abi.HistEntry{ .line = &ls_text, .timestamp = null, .data = null };
    fake_delete_history[0] = &one;
    fake_delete_history[1] = &ls;
    fake_delete_history[2] = &one_again;
    fake_delete_length = 3;
    const s = deletionSyms();

    // A prompt that is not browsing history stands at the end of the list, and every removal leaves the position past the last entry, so each of the two removals moves it back to the length that stands then.
    fake_history_offset = 3;
    try std.testing.expectEqual(@as(usize, 2), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(usize, 2), fake_set_pos_calls);
    try std.testing.expectEqual(@as(c_int, 1), fake_history_offset);
    try std.testing.expectEqual(@as(c_int, 1), fake_delete_length);

    // A position inside the list is left where it is: a user browsing history keeps the entry they stand on.
    resetDeleteFixture();
    fake_delete_history[0] = &one;
    fake_delete_history[1] = &one_again;
    fake_delete_history[2] = &ls;
    fake_delete_length = 3;
    fake_history_offset = 0;
    try std.testing.expectEqual(@as(usize, 2), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(c_int, 0), fake_history_offset);
    try std.testing.expectEqual(@as(usize, 0), fake_set_pos_calls);
}

test "delete removes every copy across a reallocated history list" {
    resetDeleteFixture();
    defer resetDeleteFixture();

    var one_text = "echo one".*;
    var one_again_text = "echo one".*;
    var ls_text = "ls ".*;
    var two_text = "echo two".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var one_again = abi.HistEntry{ .line = &one_again_text, .timestamp = null, .data = null };
    var ls = abi.HistEntry{ .line = &ls_text, .timestamp = null, .data = null };
    var two = abi.HistEntry{ .line = &two_text, .timestamp = null, .data = null };
    fake_alt_entries[0] = &one;
    fake_alt_entries[1] = &ls;
    fake_alt_entries[2] = &one_again;
    fake_alt_entries[3] = &two;
    fake_alt_length = 4;
    const s = reallocatingDeletionSyms();

    // Every pass gets a different array with its own matching length; both copies go newest first and the third call is the pass that finds no match, so `history_list` and `history_length` are read again each pass rather than once before the loop.
    try std.testing.expectEqual(@as(usize, 2), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(c_int, 2), fake_alt_length);
    try std.testing.expectEqual(@as(usize, 3), fake_alt_list_calls);
    try std.testing.expectEqual(@as(usize, 2), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 2), fake_removed_indices[0]);
    try std.testing.expectEqual(@as(c_int, 0), fake_removed_indices[1]);
    try std.testing.expectEqual(@as(usize, 2), fake_freed_count);
    try std.testing.expect(fake_alt_entries[0] == &ls);
    try std.testing.expect(fake_alt_entries[1] == &two);
    try std.testing.expect(fake_alt_entries[2] == null);
}

test "an entry stored with leading whitespace stays unless the text carries it" {
    resetDeleteFixture();
    defer resetDeleteFixture();

    var padded_text = "  echo one".*;
    var exact_text = "echo one".*;
    var padded = abi.HistEntry{ .line = &padded_text, .timestamp = null, .data = null };
    var exact = abi.HistEntry{ .line = &exact_text, .timestamp = null, .data = null };
    fake_delete_history[0] = &padded;
    fake_delete_history[1] = &exact;
    fake_delete_length = 2;
    const s = deletionSyms();

    // A text without the leading whitespace matches only the entry that stores those bytes, so the padded entry stays and the unpadded one goes; a text carrying the padded bytes, as `pick` hands over for that entry, removes the padded entry alone.
    try std.testing.expectEqual(@as(usize, 1), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(usize, 1), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 1), fake_removed_indices[0]);
    try std.testing.expectEqual(@as(c_int, 1), fake_delete_length);
    try std.testing.expectEqual(@as(usize, 1), fake_freed_count);
    try std.testing.expect(fake_delete_history[0] == &padded);

    // The stored bytes themselves, leading whitespace included, do match the padded entry.
    try std.testing.expectEqual(@as(usize, 1), deleteHistoryText(&s, "  echo one"));
    try std.testing.expectEqual(@as(usize, 2), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 0), fake_delete_length);
}

test "a removal that returns no entry ends the deletion loop after one call" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    var s = deletionSyms();
    s.remove_history = &fakeRemoveHistoryNull;

    // Nothing was removed, so the count stays zero, and the loop stops rather than retrying forever on a list that still matches.
    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(usize, 1), fake_remove_null_calls);
    try std.testing.expectEqual(@as(usize, 0), fake_freed_count);
    try std.testing.expectEqual(@as(c_int, 2), fake_delete_length);
}

test "a removal that returns no entry after shortening the list is counted and the loop continues" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    var s = deletionSyms();
    s.remove_history = &fakeRemoveHistoryNullAfterShorten;

    // Each call shortens the list and hands nothing back: both copies go, both shortenings count, and nothing is freed because there was no entry to free.
    try std.testing.expectEqual(@as(usize, 2), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(c_int, 0), fake_delete_length);
    try std.testing.expectEqual(@as(usize, 2), fake_removed_count);
    try std.testing.expectEqual(@as(usize, 0), fake_freed_count);
}

test "a removal that returns an entry without shortening the list ends the deletion loop after one call" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    fake_remove_stuck_entry = fake_delete_history[1];
    var s = deletionSyms();
    s.remove_history = &fakeRemoveHistoryStuck;

    // Both copies still match after the call, so a loop that rested on `remove_history` alone would call it again and again; the call count proves the loop stopped after one pass, the zero return proves an entry the list was not shortened by is not counted as removed, and the free count proves the entry that pass handed back was left unfreed, since the list still holds it.
    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, "echo one"));
    try std.testing.expectEqual(@as(usize, 1), fake_remove_stuck_calls);
    try std.testing.expectEqual(@as(usize, 0), fake_freed_count);
    try std.testing.expectEqual(@as(c_int, 2), fake_delete_length);
}

test "an empty search text deletes nothing even when an entry stores no text" {
    resetDeleteFixture();
    defer resetDeleteFixture();

    var blank_text = "".*;
    var blank = abi.HistEntry{ .line = &blank_text, .timestamp = null, .data = null };
    fake_delete_history[0] = &blank;
    fake_delete_length = 1;
    var s = deletionSyms();

    // The empty entry would match an empty search text byte for byte, so `deleteHistoryText` refuses the text before it reads the list.
    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&s, ""));
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 1), fake_delete_length);
}

test "an absent or empty history list deletes nothing and attempts no removal" {
    resetDeleteFixture();
    defer resetDeleteFixture();

    var one_text = "echo one".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    fake_delete_history[0] = &one;
    fake_delete_length = 1;

    // `history_list` hands back null while the array would still match, so there is no list to walk: nothing is removed and `remove_history` is not called.
    var absent = deletionSyms();
    absent.history_list = &fakeAbsentHistoryList;
    absent.remove_history = &fakeRemoveHistoryNull;
    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&absent, "echo one"));
    try std.testing.expectEqual(@as(usize, 0), fake_remove_null_calls);

    // `history_length` is zero while the array still holds a matching entry, so the walk ends at the length: nothing is removed and `remove_history` is not called.
    fake_delete_length = 0;
    var empty = deletionSyms();
    empty.remove_history = &fakeRemoveHistoryNull;
    try std.testing.expectEqual(@as(usize, 0), deleteHistoryText(&empty, "echo one"));
    try std.testing.expectEqual(@as(usize, 0), fake_remove_null_calls);
    try std.testing.expectEqual(@as(c_int, 0), fake_delete_length);
    try std.testing.expect(fake_delete_history[0] == &one);
}

test "entries are framed NUL-terminated oldest first" {
    const gpa = std.testing.allocator;
    var first_text = "echo one".*;
    var second_text = "cat <<EOF\nhi\nEOF\n".*;
    var third_text = "pwd".*;
    var first = abi.HistEntry{ .line = &first_text, .timestamp = null, .data = null };
    var second = abi.HistEntry{ .line = &second_text, .timestamp = null, .data = null };
    var third = abi.HistEntry{ .line = &third_text, .timestamp = null, .data = null };
    const entries = [_]?*abi.HistEntry{ &first, &second, &third };

    const frames = try marshalHistoryEntries(gpa, &entries);
    defer gpa.free(frames);

    // Oldest first, each entry's exact bytes and a NUL: frame i is history index i.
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
    const entries = [_]?*abi.HistEntry{ &one, &empty, &two };

    const frames = try marshalHistoryEntries(gpa, &entries);
    defer gpa.free(frames);

    // Frame 1 is empty and still occupies its place, so the picker's frame 2 is history index 2 and no later index shifts.
    try std.testing.expectEqualStrings("echo one\x00\x00echo two\x00", frames);
}

test "an entry with no text fails the marshal instead of shifting indices" {
    const gpa = std.testing.allocator;
    var one_text = "echo one".*;
    var one = abi.HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var missing = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    const entries = [_]?*abi.HistEntry{ &one, &missing };

    // Skipping the entry would make the next one frame 1, so the whole marshal fails instead.
    try std.testing.expectError(error.MissingEntryText, marshalHistoryEntries(gpa, &entries));
}

test "a history larger than the picker's input cap is refused before it is marshalled" {
    const gpa = std.testing.allocator;

    // The cap counts the whole framed stream, the NUL after each entry included: an entry of `max_input_bytes - 1` bytes frames to exactly the cap, which the picker's `readAllBounded` accepts, so it marshals.
    {
        const at_cap = try gpa.allocSentinel(u8, wire.max_input_bytes - 1, 0);
        defer gpa.free(at_cap);
        @memset(at_cap, 'x');
        var fits = abi.HistEntry{ .line = at_cap.ptr, .timestamp = null, .data = null };
        const fitting = [_]?*abi.HistEntry{&fits};
        const frames = try marshalHistoryEntries(gpa, &fitting);
        defer gpa.free(frames);
        try std.testing.expectEqual(@as(usize, wire.max_input_bytes), frames.len);
    }

    // One byte more would frame to `max_input_bytes + 1`, which the picker rejects, so the plugin refuses it before allocating anything for the stream.
    {
        const over_cap = try gpa.allocSentinel(u8, wire.max_input_bytes, 0);
        defer gpa.free(over_cap);
        @memset(over_cap, 'y');
        var overflows = abi.HistEntry{ .line = over_cap.ptr, .timestamp = null, .data = null };
        const overflowing = [_]?*abi.HistEntry{&overflows};
        try std.testing.expectError(error.HistoryTooLarge, marshalHistoryEntries(gpa, &overflowing));
    }

    // The cap is on the sum over the entries: two entries of half the cap each frame to two bytes past it and are refused just the same.
    {
        const half = try gpa.allocSentinel(u8, wire.max_input_bytes / 2, 0);
        defer gpa.free(half);
        @memset(half, 'z');
        var first = abi.HistEntry{ .line = half.ptr, .timestamp = null, .data = null };
        var second = abi.HistEntry{ .line = half.ptr, .timestamp = null, .data = null };
        const split = [_]?*abi.HistEntry{ &first, &second };
        try std.testing.expectError(error.HistoryTooLarge, marshalHistoryEntries(gpa, &split));
    }
}

/// The calls the fake history functions record, in call order, so a test can see that a step ran and where in the sequence it ran.
pub const FakeHistoryCall = enum { clear, read, read_range, using, write, truncate };

/// The call log the `refreshHistory` and `persistHistory` tests fill.
pub var fake_history_calls: [16]FakeHistoryCall = undefined;

/// How many entries of `fake_history_calls` hold a call.
pub var fake_history_call_count: usize = 0;

/// Appends one call to the log the `refreshHistory` and `persistHistory` tests read.
fn recordFakeHistoryCall(call: FakeHistoryCall) void {
    fake_history_calls[fake_history_call_count] = call;
    fake_history_call_count += 1;
}

/// The history file path the fake `read_history`, `read_history_range`, `write_history` and `history_truncate_file` were last handed.
var fake_history_path: ?[]const u8 = null;

/// The range the fake `read_history_range` was given, so a test can see the offset the pull started at.
var fake_range_from: c_int = 0;
var fake_range_to: c_int = 0;

/// The line count the fake `read_history_range` leaves in `history_lines_read_from_file`, as readline sets it to the non-timestamp physical lines it scanned from the file's start.
var fake_range_lines_scanned: c_int = 0;

/// The line limit the fake `history_truncate_file` was last given, how often it was called, and the return code it reports.
var fake_truncate_lines: c_int = 0;
var fake_truncate_calls: usize = 0;
var fake_truncate_rc: c_int = 0;

/// The value the fake `read_history` returns, so a test can fail a reload.
var fake_read_rc: c_int = 0;

/// The value the fake `read_history_range` returns, so a test can fail the pull `persistHistory` makes; a failed pull leaves the read counter alone and appends nothing, as a pull that could not open the file does.
var fake_range_rc: c_int = 0;

/// The entry text the fake `read_history_range` appends to the fake history list when it succeeds, so a test can see the pull change the list the count is taken over; null leaves the list as it was.
var fake_range_pull_line: ?[*:0]u8 = null;

/// The value the fake `write_history` returns, so a test can fail a write.
var fake_write_rc: c_int = 0;

/// The value the fake `get_string_value` reports for `HISTFILESIZE`, or null when the shell has not set it.
pub var fake_histfilesize: ?[*:0]const u8 = null;

/// The counters a reload or a rewrite reads and sets, held where the shell's readline holds them.
pub var fake_lines_in_file: c_int = 0;
pub var fake_lines_read_from_file: c_int = 0;
var fake_lines_this_session: c_int = 0;

fn fakeClearHistory() callconv(.c) void {
    recordFakeHistoryCall(.clear);
}

fn fakeReadHistory(path: [*:0]const u8) callconv(.c) c_int {
    recordFakeHistoryCall(.read);
    fake_history_path = std.mem.span(path);
    return fake_read_rc;
}

fn fakeReadHistoryRange(path: [*:0]const u8, from: c_int, to: c_int) callconv(.c) c_int {
    recordFakeHistoryCall(.read_range);
    fake_history_path = std.mem.span(path);
    fake_range_from = from;
    fake_range_to = to;
    if (fake_range_rc != 0) return fake_range_rc;
    fake_lines_read_from_file = fake_range_lines_scanned;
    if (fake_range_pull_line) |line| {
        std.debug.assert(fake_delete_length < fake_delete_history.len - 1);
        fake_history_entry_storage[@intCast(fake_delete_length)] = .{ .line = line, .timestamp = null, .data = null };
        fake_delete_history[@intCast(fake_delete_length)] = &fake_history_entry_storage[@intCast(fake_delete_length)];
        fake_delete_length += 1;
    }
    return 0;
}

fn fakeUsingHistory() callconv(.c) void {
    recordFakeHistoryCall(.using);
}

fn fakeWriteHistory(path: [*:0]const u8) callconv(.c) c_int {
    recordFakeHistoryCall(.write);
    fake_history_path = std.mem.span(path);
    return fake_write_rc;
}

fn fakeHistoryTruncateFile(path: [*:0]const u8, nlines: c_int) callconv(.c) c_int {
    recordFakeHistoryCall(.truncate);
    fake_history_path = std.mem.span(path);
    fake_truncate_lines = nlines;
    fake_truncate_calls += 1;
    return fake_truncate_rc;
}

fn fakeGetStringValue(name: [*:0]const u8) callconv(.c) ?[*:0]const u8 {
    if (!std.mem.eql(u8, std.mem.span(name), "HISTFILESIZE")) return null;
    return fake_histfilesize;
}

/// Clears the call log, the recorded arguments and the three counters of the history file fixture, so a test starts from a shell whose counters and `HISTFILESIZE` are whatever it sets next.
pub fn resetHistoryFileFixture() void {
    fake_history_call_count = 0;
    fake_history_path = null;
    fake_range_from = 0;
    fake_range_to = 0;
    fake_range_lines_scanned = 0;
    fake_read_rc = 0;
    fake_range_rc = 0;
    fake_range_pull_line = null;
    fake_truncate_lines = 0;
    fake_truncate_calls = 0;
    fake_truncate_rc = 0;
    fake_write_rc = 0;
    fake_histfilesize = null;
    fake_lines_in_file = 0;
    fake_lines_read_from_file = 0;
    fake_lines_this_session = 0;
}

/// A `Syms` whose history file functions and counters are the fakes above and whose history list is the deletion fixture's, so a test drives `refreshHistory` and `persistHistory` without readline.
pub fn historyFileSyms() Syms {
    var s = deletionSyms();
    s.clear_history = &fakeClearHistory;
    s.read_history = &fakeReadHistory;
    s.read_history_range = &fakeReadHistoryRange;
    s.using_history = &fakeUsingHistory;
    s.write_history = &fakeWriteHistory;
    s.history_truncate_file = &fakeHistoryTruncateFile;
    s.get_string_value = &fakeGetStringValue;
    s.history_lines_in_file = &fake_lines_in_file;
    s.history_lines_read_from_file = &fake_lines_read_from_file;
    s.history_lines_this_session = &fake_lines_this_session;
    return s;
}

/// Installs `lines` as the fake history list, oldest first, so a `refreshHistory` or `persistHistory` test counts the entries it means to; an empty slice leaves the list empty.
pub fn setFakeHistoryLines(lines: []const [*:0]u8) void {
    fake_delete_history = @splat(null);
    for (lines, 0..) |line, i| {
        fake_history_entry_storage[i] = .{ .line = line, .timestamp = null, .data = null };
        fake_delete_history[i] = &fake_history_entry_storage[i];
    }
    fake_delete_length = @intCast(lines.len);
}

/// The entries `setFakeHistoryLines` installs, kept at file scope so their addresses outlive one test.
var fake_history_entry_storage: [8]abi.HistEntry = undefined;

test "a reload reads the file, takes the lines just read as the file offset and resets the session count" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    fake_lines_read_from_file = 10;
    fake_lines_in_file = 3;
    fake_lines_this_session = 4;
    var histfile = "/tmp/hist".*;

    refreshHistory(&s, &histfile);

    // The list is cleared and read before the position is reset, so the next submitted line appends to the reloaded list instead of blanking entry 1.
    try std.testing.expectEqualSlices(FakeHistoryCall, &.{ .clear, .read, .using }, fake_history_calls[0..fake_history_call_count]);
    try std.testing.expectEqualStrings("/tmp/hist", fake_history_path.?);

    // The file offset becomes what readline counted from the file's start, the unit `read_history_range`'s `from` takes, and the session count resets so `history -a` re-appends nothing.
    try std.testing.expectEqual(@as(c_int, 10), fake_lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), fake_lines_this_session);
}

test "a failed reload sets the file offset to zero rather than to a counter a readline left behind" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    // The fake read fails, as readline does on a missing or unreadable HISTFILE, and it leaves history_lines_read_from_file at a previous read's 10, which is the value the reload must not take: an offset above the file's start would hide every line other shells append until the file grew past it.
    fake_read_rc = 2;
    fake_lines_read_from_file = 10;
    fake_lines_in_file = 3;
    fake_lines_this_session = 4;
    var histfile = "/tmp/hist".*;

    refreshHistory(&s, &histfile);

    try std.testing.expectEqualSlices(FakeHistoryCall, &.{ .clear, .read, .using }, fake_history_calls[0..fake_history_call_count]);
    // Readline 8.2 zeroes that counter before it opens the file, so a real failed read agrees with the 0 set here; the plugin sets it itself so the offset does not depend on that.
    try std.testing.expectEqual(@as(c_int, 0), fake_lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), fake_lines_this_session);
}

test "a rewrite sets the file offset to the lines the entries take, not to the timestamps or the entries" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    var first = "echo one".*;
    var multi = "cat <<EOF\nhello\nEOF".*;
    var last = "echo last".*;
    setFakeHistoryLines(&.{ &first, &multi, &last });
    fake_lines_in_file = 7;
    fake_lines_this_session = 2;
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    // The pull comes first, from the offset the shell holds, then the position reset it needs, then the write, and the position is reset again after the counters are set.
    try std.testing.expectEqualSlices(FakeHistoryCall, &.{ .read_range, .using, .write, .using }, fake_history_calls[0..fake_history_call_count]);
    try std.testing.expectEqual(@as(c_int, 7), fake_range_from);
    try std.testing.expectEqual(@as(c_int, -1), fake_range_to);

    // The three entries take 1, 3 and 1 lines, which is what readline counts for the file written with a `#<epoch>` line before each entry: the entries' own newlines are counted and the timestamp lines are not.
    try std.testing.expectEqual(@as(c_int, 5), fake_lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), fake_lines_this_session);

    // An unset HISTFILESIZE truncates nothing, so the file keeps every entry the shell holds.
    try std.testing.expectEqual(@as(usize, 0), fake_truncate_calls);
}

test "HISTFILESIZE cuts the file to a number of non-timestamp lines and the offset to them" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    var first = "a".*;
    var multi = "b\nb2\nb3".*;
    var last = "c".*;
    setFakeHistoryLines(&.{ &first, &multi, &last });
    fake_histfilesize = "2";
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    // readline's `history_truncate_file` counts the file's non-timestamp physical lines, not entries, so a limit of 2 on the five lines these entries write leaves 2 lines, cutting the three-line entry to its last line. The fake records only the argument, so this pins the plugin's recomputation, not readline's truncation.
    try std.testing.expectEqual(@as(usize, 1), fake_truncate_calls);
    try std.testing.expectEqual(@as(c_int, 2), fake_truncate_lines);
    try std.testing.expectEqual(@as(c_int, 2), fake_lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), fake_lines_this_session);

    // A limit larger than the file's line count truncates nothing, so the count stays the lines the file holds.
    resetHistoryFileFixture();
    fake_histfilesize = "10";
    try persistHistory(&s, &histfile);
    try std.testing.expectEqual(@as(usize, 1), fake_truncate_calls);
    try std.testing.expectEqual(@as(c_int, 10), fake_truncate_lines);
    try std.testing.expectEqual(@as(c_int, 5), fake_lines_in_file);

    // A limit of zero empties the file, so no entry is left to count.
    resetHistoryFileFixture();
    fake_histfilesize = "0";
    try persistHistory(&s, &histfile);
    try std.testing.expectEqual(@as(usize, 1), fake_truncate_calls);
    try std.testing.expectEqual(@as(c_int, 0), fake_truncate_lines);
    try std.testing.expectEqual(@as(c_int, 0), fake_lines_in_file);
}

test "a failed HISTFILESIZE truncation leaves the offset at the lines written" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    var first = "a".*;
    var multi = "b\nb2\nb3".*;
    var last = "c".*;
    setFakeHistoryLines(&.{ &first, &multi, &last });
    fake_histfilesize = "2";
    fake_truncate_rc = -1;
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    // The truncation failed, so the file still holds every line write_history wrote; clamping the offset to 2 would sit below the file's real line count, so the offset stays at the full 1 + 3 + 1 = 5 lines.
    try std.testing.expectEqual(@as(usize, 1), fake_truncate_calls);
    try std.testing.expectEqual(@as(c_int, 2), fake_truncate_lines);
    try std.testing.expectEqual(@as(c_int, 5), fake_lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), fake_lines_this_session);
}

test "a rewrite sets history_lines_in_file, the offset history -n passes, and leaves history_lines_read_from_file to the pull" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    var first = "echo one".*;
    var multi = "cat <<EOF\nhello\nEOF".*;
    var last = "echo last".*;
    setFakeHistoryLines(&.{ &first, &multi, &last });
    // The pull starts at the offset the shell holds and scans a file of 11 non-timestamp lines, which readline records in history_lines_read_from_file; the rewritten file holds 1 + 3 + 1 = 5 lines.
    fake_lines_in_file = 7;
    fake_lines_read_from_file = 2;
    fake_range_lines_scanned = 11;
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    try std.testing.expectEqual(@as(c_int, 7), fake_range_from);
    // history -n passes history_lines_in_file as `from`, so that is the counter the rewrite must set, and it must not be taken from history_lines_read_from_file, which only records the pull's scan and is overwritten by the next read.
    try std.testing.expectEqual(@as(c_int, 5), fake_lines_in_file);
    try std.testing.expectEqual(@as(c_int, 11), fake_lines_read_from_file);
}

test "a HISTFILESIZE that names no line limit truncates nothing" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    var first = "echo one".*;
    var last = "echo two".*;
    setFakeHistoryLines(&.{ &first, &last });
    var histfile = "/tmp/hist".*;

    // A value that is not a number and a negative one are both limits the shell did not set, and the whole line count stands.
    for ([_][*:0]const u8{ "many", "-3" }) |value| {
        resetHistoryFileFixture();
        fake_histfilesize = value;
        try persistHistory(&s, &histfile);
        try std.testing.expectEqual(@as(usize, 0), fake_truncate_calls);
        try std.testing.expectEqual(@as(c_int, 2), fake_lines_in_file);
        try std.testing.expectEqual(@as(c_int, 0), fake_lines_this_session);
    }
}

test "an entry with no text adds no line to the count" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    var first = "a".*;
    var last = "b\nb2".*;
    // The middle entry holds no text, which the count skips rather than counting a line write_history never writes; marshalHistoryEntries would fail this list before persistHistory counted it, so the two never see the same list in one pick.
    var first_entry = abi.HistEntry{ .line = &first, .timestamp = null, .data = null };
    var blank_entry = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    var last_entry = abi.HistEntry{ .line = &last, .timestamp = null, .data = null };
    fake_delete_history = @splat(null);
    fake_delete_history[0] = &first_entry;
    fake_delete_history[1] = &blank_entry;
    fake_delete_history[2] = &last_entry;
    fake_delete_length = 3;
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    try std.testing.expectEqual(@as(c_int, 3), fake_lines_in_file);
}

test "a failed write sets the offset to the post-pull count and still resets the position" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    var first = "echo one".*;
    var last = "echo two".*;
    setFakeHistoryLines(&.{ &first, &last });
    fake_lines_in_file = 9;
    fake_lines_this_session = 3;
    fake_range_lines_scanned = 12;
    fake_write_rc = -1;
    var histfile = "/tmp/hist".*;

    try std.testing.expectError(error.HistoryWriteFailed, persistHistory(&s, &histfile));

    // The pull ran and advanced history_lines_read_from_file to the 12 lines it scanned; because the write failed after that pull, history_lines_in_file takes the post-pull offset instead of the stale 9, so the next history -n does not re-read the lines the pull appended. No truncation is asked for after a failed write.
    try std.testing.expectEqualSlices(FakeHistoryCall, &.{ .read_range, .using, .write }, fake_history_calls[0..fake_history_call_count]);
    try std.testing.expectEqual(@as(c_int, 12), fake_lines_in_file);
    try std.testing.expectEqual(@as(c_int, 12), fake_lines_read_from_file);
    try std.testing.expectEqual(@as(c_int, 3), fake_lines_this_session);
    try std.testing.expectEqual(@as(usize, 0), fake_truncate_calls);
}

test "a pull that appends an entry is counted in the offset the rewrite sets" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    var first = "echo one".*;
    var pulled = "echo pulled".*;
    setFakeHistoryLines(&.{&first});
    fake_lines_in_file = 1;
    // The pull appends the entry another shell wrote, so the list the rewrite counts holds it too, and the offset has to cover its line as well as the line already in memory.
    fake_range_pull_line = &pulled;
    fake_range_lines_scanned = 2;
    var histfile = "/tmp/hist".*;

    try persistHistory(&s, &histfile);

    try std.testing.expectEqual(@as(c_int, 1), fake_range_from);
    try std.testing.expectEqual(@as(c_int, 2), fake_delete_length);
    try std.testing.expectEqualStrings("echo one", std.mem.span(fake_delete_history[0].?.line.?));
    try std.testing.expectEqualStrings("echo pulled", std.mem.span(fake_delete_history[1].?.line.?));
    // Two entries of one line each are two lines once write_history writes them, which is the file's content after the pull, not the one line the list held before it.
    try std.testing.expectEqual(@as(c_int, 2), fake_lines_in_file);
    try std.testing.expectEqual(@as(c_int, 0), fake_lines_this_session);
}

test "a failed pull leaves the file offset where it was instead of taking a counter the pull never set" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    resetHistoryFileFixture();
    defer resetHistoryFileFixture();
    const s = historyFileSyms();
    var first = "echo one".*;
    var last = "echo two".*;
    setFakeHistoryLines(&.{ &first, &last });
    // The pull fails, as readline does when the history file has gone missing, and history_lines_read_from_file holds a stale 12 that the pull never set; the offset must stay at the 9 the shell held, because a stale-low offset would make the next history -n re-read lines already in memory and duplicate them.
    fake_range_rc = 2;
    fake_lines_in_file = 9;
    fake_lines_read_from_file = 12;
    fake_lines_this_session = 3;
    fake_write_rc = -1;
    var histfile = "/tmp/hist".*;

    try std.testing.expectError(error.HistoryWriteFailed, persistHistory(&s, &histfile));

    try std.testing.expectEqualSlices(FakeHistoryCall, &.{ .read_range, .using, .write }, fake_history_calls[0..fake_history_call_count]);
    try std.testing.expectEqual(@as(c_int, 9), fake_range_from);
    try std.testing.expectEqual(@as(c_int, 9), fake_lines_in_file);
    try std.testing.expectEqual(@as(c_int, 3), fake_lines_this_session);
}

test "an index past the history list reads no entry" {
    resetDeleteFixture();
    defer resetDeleteFixture();
    const s = deletionSyms();

    // The fixture holds two entries, both "echo one", oldest first.
    try std.testing.expect(entryTextAt(&s, 0) != null);
    try std.testing.expectEqualStrings("echo one", entryTextAt(&s, 1).?);

    // An index at or past the list, and a list that is absent, read nothing.
    try std.testing.expect(entryTextAt(&s, 2) == null);
    try std.testing.expect(entryTextAt(&s, 99) == null);
    var absent = deletionSyms();
    absent.history_list = &fakeAbsentHistoryList;
    try std.testing.expect(entryTextAt(&absent, 0) == null);
}
