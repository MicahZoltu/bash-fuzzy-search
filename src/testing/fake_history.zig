//! An instance-based stand-in for the shell's history: the in-memory list, the history-file functions, the counters `refreshHistory` and `persistHistory` keep, and the shell variables those paths read.
//! Every byte of mutable state lives in the instance a test creates and the symbol table it installs holds pointers into it, so no two tests share a fake and none inherits the state of the test before it.
//! Readline's history functions are plain C function pointers with no context argument, so an instance registers itself as the active one when it installs and the callbacks act on that; the tests run one at a time, so the active instance is the one the test just installed.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const symbols = @import("../bash/syms.zig");
const fake_syms = @import("fake_syms.zig");

const Syms = symbols.Syms;

/// How the fake `remove_history` behaves, so a test can drive the deletion loop across a removal that reports nothing and one that removes nothing.
pub const RemoveMode = enum {
    /// Records the index, shifts the later entries down, decrements `length` and returns the removed entry unfreed, as readline does.
    normal,
    /// Removes nothing and returns null, so a deletion loop that feeds on it ends on the first call.
    returns_null,
    /// Removes and shortens as readline does and then hands back null, so a deletion loop that stopped on a null return would end without counting the removal that pass made.
    returns_null_after_shorten,
    /// Hands `remove_stuck_entry` back on every call without shortening the list, so a deletion loop that rested on `remove_history` alone would run forever.
    stuck,
};

/// What the fake `history_list` hands back.
pub const ListMode = enum {
    /// The instance's own list.
    present,
    /// Nothing, as a shell with no history list at all does.
    absent,
    /// The next of two arrays filled from the current entries, so every pass sees a different address and a fresh copy of the list, and a deletion loop that kept the first call's pointer would read a list the next pass never handed it.
    reallocating,
};

/// The calls the fake history-file functions record, in call order, so a test can see that a step ran and where in the sequence it ran.
pub const Call = enum { clear, read, read_range, using, write, truncate };

/// A stand-in shell history: its fields are the list, the counters and the recorded calls, and `syms` hands the plugin a symbol table pointing at them.
pub const FakeHistory = struct {
    /// The history array the fake `history_list` hands back, oldest first with a null terminator, and the fake `history_length` that bounds it.
    list: [8]?*abi.HistEntry = @splat(null),
    length: c_int = 0,
    /// The entries `setLines` installs, kept in the instance so the line pointers in the list outlive one call.
    storage: [8]abi.HistEntry = undefined,
    list_mode: ListMode = .present,
    /// How many times `history_list` was called, so a test can see the list was read again on every pass.
    list_calls: usize = 0,
    /// The two arrays the reallocating `history_list` hands out in turn, and which of them the next call fills.
    alt_array_a: [8]?*abi.HistEntry = @splat(null),
    alt_array_b: [8]?*abi.HistEntry = @splat(null),
    alt_next: usize = 0,

    remove_mode: RemoveMode = .normal,
    /// How many times `remove_history` was called, so a test can see the deletion loop stopped after one pass.
    remove_calls: usize = 0,
    /// The entry the stuck `remove_history` hands back on every call, which a test sets to an entry the list still holds so a free of it would show in `freed_count`.
    remove_stuck_entry: ?*abi.HistEntry = null,
    /// The indices the fake `remove_history` recorded, in call order, so a test can see that deletions run newest first; `removed_count` is how many of them hold an index.
    removed_indices: [8]c_int = undefined,
    removed_count: usize = 0,
    /// How many entries the fake `free_history_entry` was handed, so a test can see each removed entry freed once.
    freed_count: usize = 0,
    /// The position readline's history pointer stands at: the fake `history_set_pos` moves it and no removal touches it, as readline's own `remove_history` leaves `history_offset` alone.
    offset: c_int = 0,
    /// How many calls the fake `history_set_pos` received, so a test can see a deletion that adjusted the position and one that left it alone.
    set_pos_calls: usize = 0,

    /// The history-file calls this instance recorded, in order, and how many of them there are.
    calls: [16]Call = undefined,
    call_count: usize = 0,
    /// The history file path the fake `read_history`, `read_history_range`, `write_history` and `history_truncate_file` were last handed.
    path: ?[]const u8 = null,
    /// The range the fake `read_history_range` was given, so a test can see the offset the pull started at.
    range_from: c_int = 0,
    range_to: c_int = 0,
    /// The line count the fake `read_history_range` leaves in `lines_read_from_file`, as readline sets it to the non-timestamp physical lines it scanned from the file's start.
    range_lines_scanned: c_int = 0,
    /// The line limit the fake `history_truncate_file` was last given, how often it was called, and the return code it reports.
    truncate_lines: c_int = 0,
    truncate_calls: usize = 0,
    truncate_rc: c_int = 0,
    /// The value the fake `read_history` returns, so a test can fail a reload.
    read_rc: c_int = 0,
    /// The value the fake `read_history_range` returns, so a test can fail the pull; a failed pull leaves the read counter alone and appends nothing, as a pull that could not open the file does.
    range_rc: c_int = 0,
    /// The entry text the fake `read_history_range` appends to the list when it succeeds, so a test can see the pull change the list the count is taken over; null leaves the list as it was.
    range_pull_line: ?[*:0]u8 = null,
    /// The value the fake `write_history` returns, so a test can fail a write.
    write_rc: c_int = 0,
    /// The counters a reload or a rewrite reads and sets, held where the shell's readline holds them.
    lines_in_file: c_int = 0,
    lines_read_from_file: c_int = 0,
    lines_this_session: c_int = 0,

    /// The shell variables the history, pick and hint paths read: `HISTFILE`, `HISTFILESIZE`, the `PATH` the picker is resolved on and the `HOME` a `~` path is expanded against.
    histfile: ?[*:0]const u8 = null,
    histfilesize: ?[*:0]const u8 = null,
    picker_path: ?[*:0]const u8 = null,
    home: ?[*:0]const u8 = null,

    /// Resets this instance to a freshly created one, so a test can run a second scenario in the same function; the symbol table `install` filled holds pointers into this instance, whose address does not change.
    pub fn reset(self: *FakeHistory) void {
        self.* = .{};
    }

    /// Installs `lines` as the history list, oldest first, so a test counts the entries it means to; an empty slice leaves the list empty.
    pub fn setLines(self: *FakeHistory, lines: []const [*:0]u8) void {
        std.debug.assert(lines.len < self.storage.len);
        self.list = @splat(null);
        for (lines, 0..) |line, i| {
            self.storage[i] = .{ .line = line, .timestamp = null, .data = null };
            self.list[i] = &self.storage[i];
        }
        self.length = @intCast(lines.len);
    }

    /// Installs entries the test built itself as the history list, oldest first, so a test can include an entry readline holds without a line.
    pub fn setEntries(self: *FakeHistory, entries: []const *abi.HistEntry) void {
        std.debug.assert(entries.len < self.list.len);
        self.list = @splat(null);
        for (entries, 0..) |entry, i| self.list[i] = entry;
        self.length = @intCast(entries.len);
    }

    /// Installs this instance's history fields into `s` and makes it the instance the fake callbacks act on.
    pub fn install(self: *FakeHistory, s: *Syms) void {
        active = self;
        s.history_list = &historyList;
        s.history_length = &self.length;
        s.remove_history = &removeHistory;
        s.free_history_entry = &freeHistoryEntry;
        s.where_history = &whereHistory;
        s.history_set_pos = &historySetPos;
        s.clear_history = &clearHistory;
        s.read_history = &readHistory;
        s.read_history_range = &readHistoryRange;
        s.using_history = &usingHistory;
        s.write_history = &writeHistory;
        s.history_truncate_file = &historyTruncateFile;
        s.get_string_value = &getStringValue;
        s.history_lines_in_file = &self.lines_in_file;
        s.history_lines_read_from_file = &self.lines_read_from_file;
        s.history_lines_this_session = &self.lines_this_session;
    }

    /// A symbol table holding this instance's history fields and nothing else, so a path that reads a field of another fake fails on a null pointer.
    pub fn syms(self: *FakeHistory) Syms {
        var s = fake_syms.zeroed();
        self.install(&s);
        return s;
    }

    /// Records one history-file call in the log a test reads.
    fn record(self: *FakeHistory, call: Call) void {
        std.debug.assert(self.call_count < self.calls.len);
        self.calls[self.call_count] = call;
        self.call_count += 1;
    }

    /// Records the index, shifts the entries after it down by one, decrements the fake `length`, null-terminates the shortened list and returns the removed entry unfreed, as readline does.
    fn remove(self: *FakeHistory, which: c_int) ?*abi.HistEntry {
        if (which < 0 or which >= self.length) return null;
        std.debug.assert(self.removed_count < self.removed_indices.len);
        self.removed_indices[self.removed_count] = which;
        self.removed_count += 1;
        const index: usize = @intCast(which);
        const removed = self.list[index];
        const length: usize = @intCast(self.length);
        var i = index;
        while (i + 1 < length) : (i += 1) self.list[i] = self.list[i + 1];
        self.length -= 1;
        self.list[@intCast(self.length)] = null;
        return removed;
    }
};

/// The instance the fake callbacks act on: readline's history functions are plain C function pointers with no context argument, so the fake a test installs registers itself here, and the tests run one at a time.
var active: ?*FakeHistory = null;

/// The instance the callbacks act on, or a panic naming the fixture that was never installed.
fn activeInstance() *FakeHistory {
    return active orelse @panic("a fake history callback ran with no fake installed");
}

/// Stands in for `history_list`: it hands back the instance's list, nothing, or one of two arrays alternating between calls.
fn historyList() callconv(.c) ?[*]?*abi.HistEntry {
    const self = activeInstance();
    self.list_calls += 1;
    switch (self.list_mode) {
        .present => return &self.list,
        .absent => return null,
        .reallocating => {
            const out = if (self.alt_next == 0) &self.alt_array_a else &self.alt_array_b;
            self.alt_next = 1 - self.alt_next;
            const length: usize = if (self.length > 0) @intCast(self.length) else 0;
            var i: usize = 0;
            while (i < length) : (i += 1) out[i] = self.list[i];
            out[length] = null;
            return out;
        },
    }
}

/// Stands in for `remove_history`: it behaves as the instance's `remove_mode` says.
fn removeHistory(which: c_int) callconv(.c) ?*abi.HistEntry {
    const self = activeInstance();
    self.remove_calls += 1;
    return switch (self.remove_mode) {
        .normal => self.remove(which),
        .returns_null => null,
        .returns_null_after_shorten => blk: {
            _ = self.remove(which);
            break :blk null;
        },
        .stuck => self.remove_stuck_entry,
    };
}

/// Stands in for `free_history_entry`: it counts the entry and returns null, since the plugin discards the `histdata_t` readline hands back.
fn freeHistoryEntry(entry: *abi.HistEntry) callconv(.c) ?*anyopaque {
    _ = entry;
    activeInstance().freed_count += 1;
    return null;
}

/// Stands in for `where_history`: the history pointer as the fixture last set it.
fn whereHistory() callconv(.c) c_int {
    return activeInstance().offset;
}

/// Stands in for `history_set_pos`: it counts the call and moves the pointer the fake `where_history` reports, as readline does.
fn historySetPos(pos: c_int) callconv(.c) c_int {
    const self = activeInstance();
    self.set_pos_calls += 1;
    self.offset = pos;
    return 1;
}

fn clearHistory() callconv(.c) void {
    activeInstance().record(.clear);
}

fn readHistory(path: [*:0]const u8) callconv(.c) c_int {
    const self = activeInstance();
    self.record(.read);
    self.path = std.mem.span(path);
    return self.read_rc;
}

fn readHistoryRange(path: [*:0]const u8, from: c_int, to: c_int) callconv(.c) c_int {
    const self = activeInstance();
    self.record(.read_range);
    self.path = std.mem.span(path);
    self.range_from = from;
    self.range_to = to;
    if (self.range_rc != 0) return self.range_rc;
    self.lines_read_from_file = self.range_lines_scanned;
    if (self.range_pull_line) |line| {
        const at: usize = @intCast(self.length);
        std.debug.assert(at < self.storage.len - 1);
        self.storage[at] = .{ .line = line, .timestamp = null, .data = null };
        self.list[at] = &self.storage[at];
        self.length += 1;
    }
    return 0;
}

fn usingHistory() callconv(.c) void {
    activeInstance().record(.using);
}

fn writeHistory(path: [*:0]const u8) callconv(.c) c_int {
    const self = activeInstance();
    self.record(.write);
    self.path = std.mem.span(path);
    return self.write_rc;
}

fn historyTruncateFile(path: [*:0]const u8, nlines: c_int) callconv(.c) c_int {
    const self = activeInstance();
    self.record(.truncate);
    self.path = std.mem.span(path);
    self.truncate_lines = nlines;
    self.truncate_calls += 1;
    return self.truncate_rc;
}

/// Answers the shell variables the history, pick and hint paths read, and null for anything else, as a shell with the variable unset does.
fn getStringValue(name: [*:0]const u8) callconv(.c) ?[*:0]const u8 {
    const self = activeInstance();
    const key = std.mem.span(name);
    if (std.mem.eql(u8, key, "HISTFILE")) return self.histfile;
    if (std.mem.eql(u8, key, "HISTFILESIZE")) return self.histfilesize;
    if (std.mem.eql(u8, key, "PATH")) return self.picker_path;
    if (std.mem.eql(u8, key, "HOME")) return self.home;
    return null;
}
