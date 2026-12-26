//! An instance-based stand-in for the shell's history: the in-memory list, the history-file functions, the counters `refreshHistory` and `persistHistory` keep, and the shell variables those paths read.
//! Every byte of mutable state lives in the instance a test creates and the symbol table it installs holds pointers into it, so no two tests share a fake and none inherits the state of the test before it.
//! Readline's history functions take no context argument, so an instance registers itself as active when it installs and they act on it.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const symbols = @import("../bash/syms.zig");
const fake_syms = @import("fake_syms.zig");

const Syms = symbols.Syms;

pub const RemoveMode = enum {
    /// Records the index, shifts the later entries down, decrements `length` and returns the removed entry unfreed, as readline does.
    normal,
    /// Removes nothing and returns null.
    returns_null,
    /// Removes and shortens as readline does, then hands back null.
    returns_null_after_shorten,
    /// Hands `remove_stuck_entry` back on every call without shortening the list.
    stuck,
};

pub const ListMode = enum {
    present,
    absent,
    /// The next of two arrays filled from the current entries, so every pass sees a different address and a fresh copy of the list.
    reallocating,
};

pub const Call = enum {
    clear,
    read,
    read_range,
    using,
    write,
    truncate,
};

pub const FakeHistory = struct {
    list: [8]?*abi.HistEntry = @splat(null),
    length: c_int = 0,
    /// The entries `setLines` installs, kept in the instance so the list's pointers outlive one call.
    storage: [8]abi.HistEntry = undefined,
    list_mode: ListMode = .present,
    list_calls: usize = 0,
    /// The two arrays the reallocating `history_list` hands out in turn, and which of them the next call fills.
    alt_array_a: [8]?*abi.HistEntry = @splat(null),
    alt_array_b: [8]?*abi.HistEntry = @splat(null),
    alt_next: usize = 0,

    remove_mode: RemoveMode = .normal,
    remove_calls: usize = 0,
    remove_stuck_entry: ?*abi.HistEntry = null,
    removed_indices: [8]c_int = undefined,
    removed_count: usize = 0,
    freed_count: usize = 0,
    /// The position readline's history pointer stands at: `history_set_pos` moves it and no removal touches it, as readline's own `remove_history` leaves it alone.
    offset: c_int = 0,
    set_pos_calls: usize = 0,

    calls: [16]Call = undefined,
    call_count: usize = 0,
    path: ?[]const u8 = null,
    range_from: c_int = 0,
    range_to: c_int = 0,
    /// The line count the fake `read_history_range` leaves in `lines_read_from_file`, as readline sets it to the non-timestamp physical lines it scanned from the file's start.
    range_lines_scanned: c_int = 0,
    truncate_lines: c_int = 0,
    truncate_calls: usize = 0,
    truncate_rc: c_int = 0,
    read_rc: c_int = 0,
    range_rc: c_int = 0,
    range_pull_line: ?[*:0]u8 = null,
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

    /// Resets this instance in place, because the symbol table `install` filled holds pointers into it, so a test can run a second scenario in the same function.
    pub fn reset(self: *FakeHistory) void {
        self.* = .{};
    }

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

    /// A symbol table holding this instance's history fields and nothing else, so a path that reaches a field of another fake faults there rather than reading whatever the stack held.
    pub fn syms(self: *FakeHistory) Syms {
        var s = fake_syms.zeroed();
        self.install(&s);
        return s;
    }

    fn record(self: *FakeHistory, call: Call) void {
        std.debug.assert(self.call_count < self.calls.len);
        self.calls[self.call_count] = call;
        self.call_count += 1;
    }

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

var active: ?*FakeHistory = null;

fn activeInstance() *FakeHistory {
    return active orelse @panic("a fake history callback ran with no fake installed");
}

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

fn freeHistoryEntry(entry: *abi.HistEntry) callconv(.c) ?*anyopaque {
    _ = entry;
    activeInstance().freed_count += 1;
    return null;
}

fn whereHistory() callconv(.c) c_int {
    return activeInstance().offset;
}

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

fn getStringValue(name: [*:0]const u8) callconv(.c) ?[*:0]const u8 {
    const self = activeInstance();
    const key = std.mem.span(name);
    if (std.mem.eql(u8, key, "HISTFILE")) return self.histfile;
    if (std.mem.eql(u8, key, "HISTFILESIZE")) return self.histfilesize;
    if (std.mem.eql(u8, key, "PATH")) return self.picker_path;
    if (std.mem.eql(u8, key, "HOME")) return self.home;
    return null;
}
