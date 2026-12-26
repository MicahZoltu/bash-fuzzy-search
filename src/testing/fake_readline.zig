//! An instance-based stand-in for readline: the live state the redisplay reads, the hook slots the plugin installs its hooks into, the keymap it binds, the prompt line and the output stream.
//! Every mutable byte lives in the instance a test creates, and the installed symbol table points into it, so no test inherits another's readline state.
//! Readline's callbacks take no context argument, so an instance registers itself as active when it installs and they act on it.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const symbols = @import("../bash/syms.zig");
const policy = @import("../hint/policy.zig");
const key_bindings = @import("../plugin/bindings.zig");
const render = @import("../hint/render.zig");
const fake_syms = @import("fake_syms.zig");

const Syms = symbols.Syms;

extern "c" fn ftell(stream: *anyopaque) c_long;

const line_max_bytes = 256;

pub const out_buf_bytes = policy.ghost_seq_max_bytes + render.seq_erase.len;

const key_capacity = 32;

pub const KeyEntry = struct {
    keyseq: [*:0]const u8,
    map: abi.Keymap,
    widget: abi.CommandFn,
    kind: c_int,
};

pub const emacs_map: abi.Keymap = @ptrFromInt(0x1000);
pub const vi_map: abi.Keymap = @ptrFromInt(0x2000);
pub const vi_movement_map: abi.Keymap = @ptrFromInt(0x3000);

pub const BindCall = struct {
    name: [32]u8 = undefined,
    name_len: usize = 0,
    value: [256]u8 = undefined,
    value_len: usize = 0,
};

pub fn boundWidget(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    return 0;
}

pub fn fallback(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    activeInstance().fallback_calls += 1;
    return 42;
}

pub fn menuComplete(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    return 0;
}

pub fn otherRedisplay() callconv(.c) void {}

pub fn otherPrep(meta_flag: c_int) callconv(.c) void {
    _ = meta_flag;
}

pub fn otherCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    _ = text;
    _ = start;
    _ = end;
    return null;
}

pub fn originalPrep(meta_flag: c_int) callconv(.c) void {
    _ = meta_flag;
}

pub fn originalDeprep() callconv(.c) void {}

pub fn originalRedisplay() callconv(.c) void {
    activeInstance().redisplay_calls += 1;
}

pub fn originalCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    _ = text;
    _ = start;
    _ = end;
    return null;
}

var active: ?*FakeReadline = null;

fn activeInstance() *FakeReadline {
    return active orelse @panic("a fake readline callback ran with no fake installed");
}

fn insertText(text: [*:0]const u8) callconv(.c) c_int {
    const self = activeInstance();
    const bytes = std.mem.span(text);
    @memcpy(self.inserted[0..bytes.len], bytes);
    self.inserted_len = bytes.len;
    self.end = self.point + @as(c_int, @intCast(bytes.len));
    self.point = self.end;
    return 0;
}

fn getScreenSize(rows: *c_int, cols: *c_int) callconv(.c) void {
    const self = activeInstance();
    rows.* = self.screen_rows;
    cols.* = self.screen_cols;
}

fn functionOfKeyseq(keyseq: [*:0]const u8, map: abi.Keymap, kind: ?*c_int) callconv(.c) ?abi.CommandFn {
    const self = activeInstance();
    for (self.keys[0..self.key_count]) |entry| {
        if (entry.keyseq != keyseq or entry.map != map) continue;
        if (kind) |slot| slot.* = entry.kind;
        return entry.widget;
    }
    return null;
}

fn bindKeyseqInMap(keyseq: [*:0]const u8, widget: abi.CommandFn, map: abi.Keymap) callconv(.c) c_int {
    const self = activeInstance();
    for (self.keys[0..self.key_count]) |*entry| {
        if (entry.keyseq != keyseq or entry.map != map) continue;
        entry.widget = widget;
        entry.kind = abi.keymap_isfunc;
        return 0;
    }
    return -1;
}

pub fn recordingCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    const self = activeInstance();
    self.completion_calls += 1;
    self.completion_text = text;
    self.completion_start = start;
    self.completion_end = end;
    self.completion_written = if (self.out_file) |stream| ftell(stream) else 0;
    const answer: *anyopaque = @ptrCast(&self.completion_answer);
    return answer;
}

fn bindVariable(name: [*:0]const u8, value: [*:0]u8, flags: c_int) callconv(.c) ?*anyopaque {
    _ = flags;
    const self = activeInstance();
    const key = std.mem.span(name);
    const text = std.mem.span(value);
    std.debug.assert(self.bind_count < self.bind_calls.len);
    std.debug.assert(key.len <= self.bind_calls[0].name.len);
    std.debug.assert(text.len <= self.bind_calls[0].value.len);
    var call = BindCall{};
    @memcpy(call.name[0..key.len], key);
    call.name_len = key.len;
    @memcpy(call.value[0..text.len], text);
    call.value_len = text.len;
    self.bind_calls[self.bind_count] = call;
    self.bind_count += 1;
    return @ptrCast(&self.bind_answer);
}

pub const FakeReadline = struct {
    line_buf: [line_max_bytes:0]u8 = @splat(0),
    line_buffer: ?[*:0]u8 = null,
    point: c_int = 0,
    end: c_int = 0,
    done: c_int = 0,
    state: c_ulong = 0,
    keymap: abi.Keymap = emacs_map,
    last_c_pos: c_int = 0,
    horizontal_scroll: c_int = 0,
    outstream: ?*anyopaque = null,
    executing_keyseq: ?[*]const u8 = null,
    key_sequence_length: c_int = 0,
    readline_version: c_int = abi.readline_version_min,
    screen_rows: c_int = 0,
    screen_cols: c_int = 0,

    prep_slot: abi.IntFn = &originalPrep,
    deprep_slot: abi.VoidFn = &originalDeprep,
    redisplay_slot: abi.VoidFn = &originalRedisplay,
    completion_slot: ?abi.AttemptedCompletionFn = &originalCompletion,
    /// `rl_last_func`: readline writes the command it dispatched there once that command returns, and a test reads it back to see what the plugin left for the next command.
    last_func_slot: ?abi.CommandFn = &boundWidget,

    keys: [key_capacity]KeyEntry = undefined,
    key_count: usize = 0,

    inserted: [64]u8 = undefined,
    inserted_len: usize = 0,

    fallback_calls: usize = 0,
    redisplay_calls: usize = 0,

    bind_calls: [4]BindCall = undefined,
    bind_count: usize = 0,
    bind_answer: u8 = 0,

    completion_calls: usize = 0,
    completion_text: [*:0]const u8 = "",
    completion_start: c_int = 0,
    completion_end: c_int = 0,
    completion_written: c_long = 0,
    completion_answer: u8 = 0,

    out_file: ?*std.c.FILE = null,
    out_buf: [out_buf_bytes]u8 = undefined,
    out_drained: usize = 0,

    pub fn reset(self: *FakeReadline) void {
        self.closeOutStream();
        self.* = .{};
    }

    pub fn setLine(self: *FakeReadline, text: []const u8) void {
        std.debug.assert(text.len < self.line_buf.len);
        @memcpy(self.line_buf[0..text.len], text);
        self.line_buf[text.len] = 0;
        self.line_buffer = &self.line_buf;
        self.point = @intCast(text.len);
        self.end = @intCast(text.len);
    }

    pub fn fillKeys(self: *FakeReadline, maps: []const abi.Keymap, rows: []const key_bindings.Binding) void {
        std.debug.assert(maps.len * rows.len <= self.keys.len);
        self.key_count = 0;
        for (maps) |map| {
            for (rows) |row| {
                self.keys[self.key_count] = .{
                    .keyseq = row.keyseq,
                    .map = map,
                    .widget = &boundWidget,
                    .kind = abi.keymap_isfunc,
                };
                self.key_count += 1;
            }
        }
    }

    pub fn keyEntry(self: *FakeReadline, keyseq: [*:0]const u8, map: abi.Keymap) *KeyEntry {
        for (self.keys[0..self.key_count]) |*entry| {
            if (entry.keyseq == keyseq and entry.map == map) return entry;
        }
        @panic("the fake keymap holds no such key sequence");
    }

    pub fn bindName(self: *const FakeReadline, index: usize) []const u8 {
        return self.bind_calls[index].name[0..self.bind_calls[index].name_len];
    }

    pub fn bindValue(self: *const FakeReadline, index: usize) []const u8 {
        return self.bind_calls[index].value[0..self.bind_calls[index].value_len];
    }

    pub fn openOutStream(self: *FakeReadline) !void {
        const stream = std.c.fmemopen(&self.out_buf, self.out_buf.len, "wb") orelse return error.TestExpectedOutStream;
        self.out_file = stream;
        self.outstream = @ptrCast(stream);
        self.out_drained = 0;
    }

    pub fn closeOutStream(self: *FakeReadline) void {
        if (self.out_file) |stream| _ = std.c.fclose(stream);
        self.out_file = null;
        self.outstream = null;
    }

    pub fn drainOut(self: *FakeReadline, buf: []u8) []const u8 {
        const stream = self.out_file orelse return buf[0..0];
        const written = std.math.cast(usize, ftell(stream)) orelse return buf[0..0];
        if (written <= self.out_drained) return buf[0..0];
        const fresh = self.out_buf[self.out_drained..written];
        @memcpy(buf[0..fresh.len], fresh);
        self.out_drained = written;
        return buf[0..fresh.len];
    }

    pub fn install(self: *FakeReadline, s: *Syms) void {
        active = self;
        s.redisplay_function = &self.redisplay_slot;
        s.prep_term_function = &self.prep_slot;
        s.deprep_term_function = &self.deprep_slot;
        s.attempted_completion_function = &self.completion_slot;
        s.readline_state = &self.state;
        s.last_c_pos = &self.last_c_pos;
        s.get_screen_size = &getScreenSize;
        s.outstream = &self.outstream;
        s.line_buffer = &self.line_buffer;
        s.point = &self.point;
        s.end = &self.end;
        s.done = &self.done;
        s.bind_keyseq_in_map = &bindKeyseqInMap;
        s.function_of_keyseq = &functionOfKeyseq;
        s.insert_text = &insertText;
        s.forward_char = &boundWidget;
        s.end_of_line = &boundWidget;
        s.newline = &boundWidget;
        s.complete = &boundWidget;
        s.last_func = &self.last_func_slot;
        s.keymap = &self.keymap;
        s.executing_keyseq = &self.executing_keyseq;
        s.key_sequence_length = &self.key_sequence_length;
        s.horizontal_scroll_mode = &self.horizontal_scroll;
        s.emacs_standard_keymap = emacs_map;
        s.vi_insertion_keymap = vi_map;
        s.vi_movement_keymap = vi_movement_map;
        s.readline_version = &self.readline_version;
        s.bind_variable = &bindVariable;
    }

    pub fn syms(self: *FakeReadline) Syms {
        var s = fake_syms.zeroed();
        self.install(&s);
        return s;
    }
};
