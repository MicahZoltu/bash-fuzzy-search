//! An instance-based stand-in for readline: the live state the redisplay reads, the hook slots the plugin installs its hooks into, the keymap it binds, the prompt line and the output stream.
//! Every byte of mutable state lives in the instance a test creates and the symbol table it installs holds pointers into it, so no two tests share a fake and none inherits the state of the test before it.
//! Readline's callbacks are plain C function pointers with no context argument, so an instance registers itself as the active one when it installs and the callbacks act on that; the tests run one at a time, so the active instance is the one the test just installed.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const symbols = @import("../bash/syms.zig");
const policy = @import("../hint/policy.zig");
const render = @import("../hint/render.zig");
const fake_syms = @import("fake_syms.zig");

const Syms = symbols.Syms;

/// `long ftell (FILE *)`: the fake output stream reports how many bytes `adapters.out` has written to it.
extern "c" fn ftell(stream: *anyopaque) c_long;

/// The longest prompt line a fake holds, sentinel included.
const line_max_bytes = 256;

/// The bytes the fake output stream holds: one redisplay writes at most the hint scratch buffer and one erase, and `fmemopen` writes into this buffer instead of a file the test would have to create somewhere writable.
pub const out_buf_bytes = policy.ghost_max_bytes + render.ghost_open.len + render.ghost_close.len + render.seq_erase.len;

/// How many keymap entries a fake holds: more than the key sequences the plugin binds in both keymaps, and `fillKeys` fails the test rather than the fake keymap growing quietly.
const key_capacity = 32;

/// A keymap entry the fake holds: the command readline reports for a key sequence in one keymap, and the type it reports for that entry.
pub const KeyEntry = struct {
    keyseq: [*:0]const u8,
    map: abi.Keymap,
    widget: abi.CommandFn,
    kind: c_int,
};

/// `ISKMAP` and `ISMACR` from `keymaps.h`: a keymap entry holding another keymap or a macro, neither of which is a command the plugin can put back.
pub const keymap_iskmap: c_int = 1;
pub const keymap_ismacr: c_int = 2;

/// The keymap addresses a fake hands out as `emacs_standard_keymap`, `vi_insertion_keymap` and `vi_movement_keymap`; only their distinctness matters.
pub const emacs_map: abi.Keymap = @ptrFromInt(0x1000);
pub const vi_map: abi.Keymap = @ptrFromInt(0x2000);
pub const vi_movement_map: abi.Keymap = @ptrFromInt(0x3000);

/// A `bind_variable` call the fake recorded, so a test can check the shell variables a reply set.
pub const BindCall = struct {
    name: [32]u8 = undefined,
    name_len: usize = 0,
    value: [256]u8 = undefined,
    value_len: usize = 0,
};

/// Stands in for the command a key runs before the plugin binds its widget over it: it accepts nothing and reports success.
pub fn boundWidget(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    return 0;
}

/// Stands in for the readline command a key keeps when no hint is on the row; `fallback_calls` counts the calls and the return value shows the caller the fallback ran.
pub fn fallback(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    activeInstance().fallback_calls += 1;
    return 42;
}

/// Readline's own completion command the Tab fallback stands in for; distinct from `boundWidget` and `fallback` so a test can tell which one the plugin put in the last-command slot.
pub fn menuComplete(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    return 0;
}

/// Stands in for a redisplay hook another party has written over the plugin's, so a test can see the plugin leave that slot as it found it.
pub fn otherRedisplay() callconv(.c) void {}

/// Stands in for a prep hook another party has written over the plugin's.
pub fn otherPrep(meta_flag: c_int) callconv(.c) void {
    _ = meta_flag;
}

/// Stands in for a completion hook another party has written over the plugin's.
pub fn otherCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    _ = text;
    _ = start;
    _ = end;
    return null;
}

/// Stands in for `rl_prep_term_function`, the pointer the plugin displaces and calls through on its way in.
pub fn originalPrep(meta_flag: c_int) callconv(.c) void {
    _ = meta_flag;
}

/// Stands in for `rl_deprep_term_function`, the pointer the plugin displaces on its way out.
pub fn originalDeprep() callconv(.c) void {}

/// Stands in for `rl_redisplay_function`, so a test can tell the plugin's own redisplay from the one readline had, and counts the calls readline's own redraw ran.
pub fn originalRedisplay() callconv(.c) void {
    activeInstance().redisplay_calls += 1;
}

/// Stands in for `rl_attempted_completion_function`, so a test can tell the plugin's completion hook from the shell's.
pub fn originalCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    _ = text;
    _ = start;
    _ = end;
    return null;
}

/// The instance the fake callbacks act on: readline's callbacks are plain C function pointers with no context argument, so the fake a test installs registers itself here, and the tests run one at a time.
var active: ?*FakeReadline = null;

/// The instance the callbacks act on, or a panic naming the fixture that was never installed.
fn activeInstance() *FakeReadline {
    return active orelse @panic("a fake readline callback ran with no fake installed");
}

/// Stands in for `rl_insert_text`: it records the text it was given and moves the fake line's end and point past it, as readline does.
fn insertText(text: [*:0]const u8) callconv(.c) c_int {
    const self = activeInstance();
    const bytes = std.mem.span(text);
    @memcpy(self.inserted[0..bytes.len], bytes);
    self.inserted_len = bytes.len;
    self.end = self.point + @as(c_int, @intCast(bytes.len));
    self.point = self.end;
    return 0;
}

/// Stands in for `rl_get_screen_size`, handing out the terminal size the test arranged.
fn getScreenSize(rows: *c_int, cols: *c_int) callconv(.c) void {
    const self = activeInstance();
    rows.* = self.screen_rows;
    cols.* = self.screen_cols;
}

/// Stands in for `rl_function_of_keyseq`: it reports the entry the key sequence and keymap name, with the type readline would report for it.
fn functionOfKeyseq(keyseq: [*:0]const u8, map: abi.Keymap, kind: ?*c_int) callconv(.c) ?abi.CommandFn {
    const self = activeInstance();
    for (self.keys[0..self.key_count]) |entry| {
        if (entry.keyseq != keyseq or entry.map != map) continue;
        if (kind) |slot| slot.* = entry.kind;
        return entry.widget;
    }
    return null;
}

/// Stands in for `rl_bind_keyseq_in_map`: it rebinds the entry as a command and ends at 0 for success as readline does.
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

/// Stands in for a shell completion function that answers with matches: it records the arguments it was given and how many bytes of the plugin's own output were already on the shell's stream, and answers with an address of its own, so a test can tell the plugin's hook forwarded the call rather than answering for the shell.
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

/// Stands in for `bind_variable`: it records the shell variable and the value it was handed and answers with an address of its own, so a binding reports success.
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

/// A stand-in readline: its fields are the live state, the slots and the recordings readline would hold, and `syms` hands the plugin a symbol table pointing at them.
pub const FakeReadline = struct {
    /// The prompt line `line_buffer` points at, sentinel-terminated, and the pointer readline's `rl_line_buffer` holds; null until `setLine` puts a line there, as readline reports no buffer before its first read.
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

    /// The slots the plugin writes its hooks into: each starts as the function readline had before the plugin loaded and holds what the shell would call afterwards.
    prep_slot: abi.IntFn = &originalPrep,
    deprep_slot: abi.VoidFn = &originalDeprep,
    redisplay_slot: abi.VoidFn = &originalRedisplay,
    completion_slot: ?abi.AttemptedCompletionFn = &originalCompletion,
    /// `rl_last_func`: readline writes the command it dispatched there once that command returns, and a test reads it back to see what the plugin left for the next command.
    last_func_slot: ?abi.CommandFn = &boundWidget,

    /// The entries `function_of_keyseq` reads and `bind_keyseq_in_map` writes, and how many of them hold an entry.
    keys: [key_capacity]KeyEntry = undefined,
    key_count: usize = 0,

    /// The text `insert_text` was last given and how many bytes of it there are; the insert moves `end` and `point` past that text, as readline does.
    inserted: [64]u8 = undefined,
    inserted_len: usize = 0,

    /// How many times the fallback ran and how many times readline's own redisplay ran.
    fallback_calls: usize = 0,
    redisplay_calls: usize = 0,

    /// The `bind_variable` calls a reply made, how many there are, and a non-null address the fake hands back so the binding reports success.
    bind_calls: [4]BindCall = undefined,
    bind_count: usize = 0,
    bind_answer: u8 = 0,

    /// What the shell's own completion function recorded: the arguments it was given, how many bytes of the plugin's output were already on the stream, and an answer address of its own so a test can tell the hook forwarded the call rather than answering itself.
    completion_calls: usize = 0,
    completion_text: [*:0]const u8 = "",
    completion_start: c_int = 0,
    completion_end: c_int = 0,
    completion_written: c_long = 0,
    completion_answer: u8 = 0,

    /// The in-memory stream `openOutStream` opened as the shell's `stdout`, its buffer, and how far into that buffer a test has already looked, so each drain hands back only what the port wrote since the last one.
    out_file: ?*std.c.FILE = null,
    out_buf: [out_buf_bytes]u8 = undefined,
    out_drained: usize = 0,

    /// Resets this instance to a freshly created one, closing an output stream the previous scenario opened, so a test can run a second scenario in the same function; the symbol table `install` filled holds pointers into this instance, whose address does not change.
    pub fn reset(self: *FakeReadline) void {
        self.closeOutStream();
        self.* = .{};
    }

    /// Puts `text` in the fake prompt line, sentinel-terminated, with the point and the end at its end, as readline leaves them after a line is typed.
    pub fn setLine(self: *FakeReadline, text: []const u8) void {
        std.debug.assert(text.len < self.line_buf.len);
        @memcpy(self.line_buf[0..text.len], text);
        self.line_buf[text.len] = 0;
        self.line_buffer = &self.line_buf;
        self.point = @intCast(text.len);
        self.end = @intCast(text.len);
    }

    /// Fills the fake keymap with every key sequence `rows` binds, in every keymap of `maps`, each holding `boundWidget` as its command and reporting a command rather than a macro or a nested keymap.
    pub fn fillKeys(self: *FakeReadline, maps: []const abi.Keymap, rows: []const policy.Binding) void {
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

    /// The fake keymap entry for `keyseq` in `map`.
    pub fn keyEntry(self: *FakeReadline, keyseq: [*:0]const u8, map: abi.Keymap) *KeyEntry {
        for (self.keys[0..self.key_count]) |*entry| {
            if (entry.keyseq == keyseq and entry.map == map) return entry;
        }
        @panic("the fake keymap holds no such key sequence");
    }

    /// The name of the `bind_variable` call at `index`, so a test can check the shell variables a reply set.
    pub fn bindName(self: *const FakeReadline, index: usize) []const u8 {
        return self.bind_calls[index].name[0..self.bind_calls[index].name_len];
    }

    /// The value of the `bind_variable` call at `index`.
    pub fn bindValue(self: *const FakeReadline, index: usize) []const u8 {
        return self.bind_calls[index].value[0..self.bind_calls[index].value_len];
    }

    /// Opens the in-memory stream `adapters.out` writes to as the shell's `stdout`, so a test can read back what the plugin painted; `fmemopen` keeps the bytes in `out_buf`, and the stream is flushed after every write, so its position and the buffer agree.
    pub fn openOutStream(self: *FakeReadline) !void {
        const stream = std.c.fmemopen(&self.out_buf, self.out_buf.len, "wb") orelse return error.TestExpectedOutStream;
        self.out_file = stream;
        self.outstream = @ptrCast(stream);
        self.out_drained = 0;
    }

    /// Closes the stream `openOutStream` opened, leaving readline with no output stream rather than a closed one.
    pub fn closeOutStream(self: *FakeReadline) void {
        if (self.out_file) |stream| _ = std.c.fclose(stream);
        self.out_file = null;
        self.outstream = null;
    }

    /// The bytes the port has written to the fake stream since the last drain.
    pub fn drainOut(self: *FakeReadline, buf: []u8) []const u8 {
        const stream = self.out_file orelse return buf[0..0];
        const written = std.math.cast(usize, ftell(stream)) orelse return buf[0..0];
        if (written <= self.out_drained) return buf[0..0];
        const fresh = self.out_buf[self.out_drained..written];
        @memcpy(buf[0..fresh.len], fresh);
        self.out_drained = written;
        return buf[0..fresh.len];
    }

    /// Installs this instance's readline fields into `s` and makes it the instance the fake callbacks act on.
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

    /// A symbol table holding this instance's readline fields and nothing else, so a path that reads a field of another fake fails on a null pointer.
    pub fn syms(self: *FakeReadline) Syms {
        var s = fake_syms.zeroed();
        self.install(&s);
        return s;
    }
};
