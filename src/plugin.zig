//! The fzhist hint plugin, a bash loadable builtin that draws the rest of the newest matching history line in dim text at the prompt.
//!
//! It assumes Linux on LP64 with glibc 2.34 or newer, where `dlsym` lives in libc and needs no `libdl`, bash 5.2 or 5.3 with readline 8.2 or 8.3 whose LP64 C struct layouts it mirrors by hand in `WordDesc`, `WordList`, `Builtin` and `HistEntry`, and a load that fails, naming the version it found, unless `rl_readline_version` reports 8.2 or 8.3.
//! Reading `rl_point`, `rl_end` and `history_length` trusts readline's own in-process invariants instead of validating them, which is the one place in this file where data arriving from outside the plugin is taken on trust; the history walk stops at a null entry as well as at `history_length`, so a desynced length cannot walk past the array's terminator.

const std = @import("std");

comptime {
    if (@import("builtin").os.tag != .linux) @compileError("fzhist_hint only builds for Linux: it mirrors the Linux bash and readline LP64 ABI and loads as a Linux shared object");
    if (@sizeOf(usize) != 8) @compileError("fzhist_hint only builds for 64-bit targets: it mirrors the LP64 Linux bash and readline ABI");
}

// The plugin's whole libc surface, so an auditor reads every libc entry point in one place.
// `writeStderr` reads `std.posix.errno` as well, which consults libc's `errno` only because `build.zig` links libc, so the plugin's dependence on libc outlives these declarations.

/// `void *dlsym (void *handle, const char *name)`: resolves a readline symbol out of the shell that loaded the plugin, so the library links no readline symbol and every readline address arrives by name at load time.
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

/// `ssize_t write (int fd, const void *buf, size_t count)`, which carries the one diagnostic a failed load writes to stderr.
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

/// `size_t fwrite (const void *, size_t, size_t, FILE *)`: writing the hint through readline's own stream keeps it in the same buffered order as readline's redisplay.
extern "c" fn fwrite(ptr: [*]const u8, size: usize, count: usize, stream: *anyopaque) usize;

/// `int fflush (FILE *)`, so the hint reaches the terminal before readline waits for the next key.
extern "c" fn fflush(stream: *anyopaque) c_int;

/// `char *getenv (const char *)`, read on every redisplay so the hint follows a `TERM` the shell changed.
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

// The bash and readline ABI the plugin mirrors by hand.

/// A word the bash parser hands to a builtin: the text plus the parser's `W_*` flags.
const WordDesc = extern struct {
    word: [*:0]u8,
    flags: c_int,
};

const WordList = extern struct {
    next: ?*WordList,
    word: *WordDesc,
};

/// The descriptor bash looks up as `fzhist_hint_struct` after `dlopen`. Bash rewrites `flags` and `handle` as it enables and disables the builtin, so the exported instance must stay in writable data.
const Builtin = extern struct {
    name: [*:0]const u8,
    function: *const fn (?*WordList) callconv(.c) c_int,
    flags: c_int,
    long_doc: ?[*]const ?[*:0]const u8,
    short_doc: ?[*:0]const u8,
    handle: ?*anyopaque,
};

/// `HIST_ENTRY` from `readline/history.h`; `line` and `timestamp` are null in an entry the shell stored without one.
const HistEntry = extern struct {
    line: ?[*:0]u8,
    timestamp: ?[*:0]u8,
    data: ?*anyopaque,
};

/// `RTLD_DEFAULT` as glibc defines it: the null handle makes `dlsym` search the symbols the shell and its dependencies already have.
const rtld_default: ?*anyopaque = null;

/// `void (*)(void)`, the shape `rl_redisplay_function` and `rl_deprep_term_function` declare.
const VoidFn = *const fn () callconv(.c) void;

/// `void (*)(int)`, the shape `rl_prep_term_function` declares.
const IntFn = *const fn (c_int) callconv(.c) void;

/// `rl_command_func_t`, the shape of every readline widget the plugin binds or calls.
const CommandFn = *const fn (c_int, c_int) callconv(.c) c_int;

/// A readline keymap. The plugin only compares one keymap with another and hands one back to readline, so the address is all it keeps.
/// `emacs_standard_keymap`, `vi_insertion_keymap` and `vi_movement_keymap` are `KEYMAP_ENTRY_ARRAY` objects, so the address `dlsym` returns for each is the keymap itself, while `rl_executing_keymap` is a `Keymap` pointer variable, so its address is dereferenced.
const Keymap = *const anyopaque;

/// `rl_get_screen_size (int *rows, int *cols)`.
const ScreenSizeFn = *const fn (*c_int, *c_int) callconv(.c) void;

/// `history_list ()`, which returns a null-terminated array of entries, or null when the history list is empty.
const HistoryListFn = *const fn () callconv(.c) ?[*]?*HistEntry;

/// `rl_bind_keyseq_in_map (const char *keyseq, rl_command_func_t *function, Keymap map)`.
const BindKeyseqFn = *const fn ([*:0]const u8, CommandFn, Keymap) callconv(.c) c_int;

/// `rl_function_of_keyseq (const char *keyseq, Keymap map, int *type)`: the command a key sequence runs, and through `type` whether the entry holds a command at all.
const FunctionOfKeyseqFn = *const fn ([*:0]const u8, Keymap, ?*c_int) callconv(.c) ?CommandFn;

/// `rl_insert_text (const char *text)`.
const InsertTextFn = *const fn ([*:0]const u8) callconv(.c) c_int;

/// `char **(*)(const char *, int, int)`, the shape `rl_attempted_completion_function` declares; the match array it returns is forwarded to readline untouched, so only the pointer itself matters here.
const AttemptedCompletionFn = *const fn ([*:0]const u8, c_int, c_int) callconv(.c) ?*anyopaque;

/// Every readline and history symbol the plugin uses, named exactly as `dlsym` is asked for it and holding only an address that resolved: `resolveSyms` resolves each field in one inline pass and fails the load naming the first symbol that came back null, so the names, the resolution and the missing-symbol report share one list that cannot fall out of step.
const Raw = struct {
    rl_redisplay_function: *anyopaque,
    rl_prep_term_function: *anyopaque,
    rl_deprep_term_function: *anyopaque,
    rl_readline_state: *anyopaque,
    _rl_last_c_pos: *anyopaque,
    rl_get_screen_size: *anyopaque,
    history_list: *anyopaque,
    history_length: *anyopaque,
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
    rl_executing_keymap: *anyopaque,
    rl_attempted_completion_function: *anyopaque,
    _rl_horizontal_scroll_mode: *anyopaque,
    emacs_standard_keymap: *anyopaque,
    vi_insertion_keymap: *anyopaque,
    vi_movement_keymap: *anyopaque,
    rl_readline_version: *anyopaque,
};

/// The same symbols once they carry the types readline declares them with. A field named after a readline variable points at that variable, so the plugin reads and writes the live value; the rest are callable addresses.
const Syms = struct {
    redisplay_function: *VoidFn,
    prep_term_function: *IntFn,
    deprep_term_function: *VoidFn,
    readline_state: *c_ulong,
    last_c_pos: *c_int,
    get_screen_size: ScreenSizeFn,
    history_list: HistoryListFn,
    history_length: *c_int,
    outstream: *?*anyopaque,
    line_buffer: *?[*:0]u8,
    point: *c_int,
    end: *c_int,
    done: *c_int,
    bind_keyseq_in_map: BindKeyseqFn,
    function_of_keyseq: FunctionOfKeyseqFn,
    insert_text: InsertTextFn,
    forward_char: CommandFn,
    end_of_line: CommandFn,
    newline: CommandFn,
    complete: CommandFn,
    executing_keymap: *Keymap,
    attempted_completion_function: *?AttemptedCompletionFn,
    horizontal_scroll_mode: *c_int,
    emacs_standard_keymap: Keymap,
    vi_insertion_keymap: Keymap,
    vi_movement_keymap: Keymap,
    readline_version: *c_int,
};

/// The readline range this file mirrors, as `rl_readline_version` reports it: readline encodes 8.2 as `0x0802` and 8.3 as `0x0803`. A load accepts the shell's value only inside this range and refuses any other readline before the plugin touches readline state, so the layouts above and the `RL_STATE_*` bits that follow meet only a readline the mirrors were checked against. The range stops at the two releases the mirrors were copied from together: an 8.1 or older readline, and an 8.4, newer major or unknown one, is refused rather than assumed compatible.
const readline_version_min: c_int = 0x0802;
const readline_version_max: c_int = 0x0803;

/// `RL_STATE_*` bits from the `RL_STATE_*` block of readline 8.2's `readline.h`, which is where readline defines them (there is no `rlstate.h`), for the states in which the cursor is not at the end of the visible line, so the hint cannot tell where a suffix would land. `RL_STATE_TERMPREPPED` needs no bit of its own: the redisplay hook is only installed between prep and deprep.
/// Readline only appends to that block, so the bit values readline 8.2 defines are the ones 8.3 defines too, and the LP64 struct mirrors above hold across 8.2 and 8.3 the same way.
/// The bit positions are macros rather than symbols, so a load cannot compare them directly and gates on `rl_readline_version` instead.
const rl_state_isearch: c_ulong = 0x0000080;
const rl_state_nsearch: c_ulong = 0x0000100;
const rl_state_search: c_ulong = 0x0000200;
const rl_state_numericarg: c_ulong = 0x0000400;
const rl_state_completing: c_ulong = 0x0004000;
const rl_state_sighandler: c_ulong = 0x0008000;
const rl_state_vimotion: c_ulong = 0x0100000;
const rl_state_charsearch: c_ulong = 0x0800000;

// The pure logic: what is hintable, what the ghost says, and how a redisplay may paint it. None of it touches readline, the environment or a stream.

/// Only printable ASCII is hinted: a control byte or a multi-byte character would need display-width accounting the hint does not do, so it is left out of both the typed line and the candidates.
/// This is deliberately stricter than `src/main.zig`'s `sanitize`/`displayWidth` policy, which neutralises control bytes and measures wide characters so the picker can show them: the hint paints inside the shell's own line, where it can afford neither, so the two files keep one policy each and share no module.
fn classifyLine(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c > 0x7e) return false;
    }
    return true;
}

/// The tail `cand` adds to `line`, or null when `cand` is not strictly longer than `line` and does not start with it.
fn ghostSuffix(line: []const u8, cand: [:0]const u8) ?[:0]const u8 {
    if (cand.len <= line.len) return null;
    if (!std.mem.startsWith(u8, cand, line)) return null;
    return cand[line.len..];
}

/// The escape vocabulary the hint draws with: `ghost_open` saves the cursor and dims, `ghost_close` restores the attribute and returns the cursor to the start of the hint, and `seq_erase` erases a previous hint from the cursor to the end of the row.
const ghost_open = "\x1b7\x1b[2m";
const ghost_close = "\x1b[0m\x1b8";
const seq_erase = "\x1b[K";

/// Builds the bytes that draw `suffix` dimmed from the cursor: `ghost_open`, the longest prefix that fits `avail` columns and `buf`, then `ghost_close`.
/// Every byte reaching here is printable ASCII, so one byte is one column.
/// Returns an empty slice when no byte of `suffix` fits or `buf` cannot hold the surrounding sequences, so the caller has nothing to draw.
fn seqGhost(buf: []u8, suffix: []const u8, avail: usize) []const u8 {
    const overhead = ghost_open.len + ghost_close.len;
    if (buf.len < overhead) return buf[0..0];
    const text = suffix[0..@min(@min(suffix.len, avail), buf.len - overhead)];
    if (text.len == 0) return buf[0..0];
    @memcpy(buf[0..ghost_open.len], ghost_open);
    @memcpy(buf[ghost_open.len..][0..text.len], text);
    @memcpy(buf[ghost_open.len + text.len ..][0..ghost_close.len], ghost_close);
    return buf[0 .. ghost_open.len + text.len + ghost_close.len];
}

/// The readline state that decides whether a ghost may be drawn, copied into a plain value so the guard table is testable without readline.
/// `prep_depth` counts nested `read -e` readline sessions, `horizontal_scroll` means readline has scrolled the line so the cursor column no longer matches what the prompt shows, and `line_printable` is `classifyLine` over the typed line.
const Guards = struct {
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

/// Whether the prompt is in a state a ghost can be drawn in: the point sits at the end of a printable line, readline is idle, and the terminal is one the hint measures correctly.
fn ghostAllowed(g: Guards) bool {
    if (g.done) return false;
    if (g.end == 0 or g.point != g.end) return false;
    if (!g.line_printable) return false;
    if (g.searching or g.completing or g.in_signal_handler or g.char_search or g.numeric_arg) return false;
    if (g.vi_motion or g.vi_movement_keymap) return false;
    if (g.prep_depth != 1) return false;
    if (g.term_dumb or g.horizontal_scroll) return false;
    return true;
}

/// The line of a history entry over the first `limit` bytes of it, or null when no sentinel lies inside those bytes, so a hint never reads further into an entry than the bytes it could draw from.
fn boundedLine(text: [*:0]const u8, limit: usize) ?[:0]const u8 {
    for (0..limit) |n| {
        if (text[n] == 0) return text[0..n :0];
    }
    return null;
}

/// Walks `entries` as `history_list` stores them, oldest first, backwards so the newest entry that starts with `line` and is longer supplies the hint; a null entry ends the walk, and an entry readline holds without a line is skipped.
/// A candidate is rejected on its length and prefix before `classifyLine` looks at a byte of it, so a keystroke that matches nothing classifies nothing, and the entry is read no further than `line.len + ghost_max_bytes + 1` bytes, the longest suffix a ghost can draw plus its sentinel.
/// The suffix keeps the entry's own sentinel, so a widget can hand it straight back to readline without copying it.
fn findHistoryGhost(line: []const u8, entries: []const ?*HistEntry) ?[:0]const u8 {
    const limit = line.len + ghost_max_bytes + 1;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = entries[i] orelse break;
        const text = entry.line orelse continue;
        const cand = boundedLine(text, limit) orelse continue;
        const suffix = ghostSuffix(line, cand) orelse continue;
        if (!classifyLine(cand)) continue;
        return suffix;
    }
    return null;
}

/// The readline command a widget runs when no ghost is on the row and the plugin captured no command for the key it took over, named rather than addressed so the binding table holds no readline address.
const ReadlineDefault = enum {
    forward_char,
    end_of_line,
    complete,
    newline,
};

/// One key sequence the plugin takes over, with the widget it binds on it and readline's own command for that key.
const Binding = struct {
    keyseq: [*:0]const u8,
    widget: CommandFn,
    default: ReadlineDefault,
};

/// The key sequences the widgets go on. Every sequence keeps the command it held before the plugin took it over while no ghost is on the row, so binding them adds nothing but the accept.
const bindings = [_]Binding{
    .{ .keyseq = "\x1b[C", .widget = &acceptForwardChar, .default = .forward_char }, // Right arrow.
    .{ .keyseq = "\x1bOC", .widget = &acceptForwardChar, .default = .forward_char }, // Right arrow in application cursor mode.
    .{ .keyseq = "\x1b[F", .widget = &acceptEndOfLine, .default = .end_of_line }, // End.
    .{ .keyseq = "\x1bOF", .widget = &acceptEndOfLine, .default = .end_of_line }, // End in application cursor mode.
    .{ .keyseq = "\t", .widget = &acceptComplete, .default = .complete }, // `\C-i`.
    .{ .keyseq = "\r", .widget = &submitLine, .default = .newline }, // `\C-m`.
    .{ .keyseq = "\n", .widget = &submitLine, .default = .newline }, // `\C-j`.
};

/// The number of keymaps the widgets go into: `bindingMaps` returns exactly this many, and `saved_bindings` holds one row per map, so a keymap added to either without the other does not compile.
const keymap_count = 2;

/// The keymaps the widgets go into: the emacs map for the default editing mode, and vi's insertion map so a vi-mode line accepts a ghost the same way.
fn bindingMaps(s: *const Syms) [keymap_count]Keymap {
    return .{ s.emacs_standard_keymap, s.vi_insertion_keymap };
}

/// `ISFUNC` from `keymaps.h`: the keymap entry holds a command function rather than a macro or a keymap of its own.
const keymap_isfunc: c_int = 0;

/// The fail-closed initialiser `replaceBinding` hands `rl_function_of_keyseq` as its `type` argument: whatever readline does or does not write through it, a value left here is neither `ISFUNC` nor anything else the plugin may bind over, so the key is skipped rather than bound over an entry of unknown kind.
const keymap_kind_unknown: c_int = -1;

// The plugin's mutable global state. Each of these is shared by at least two of load, prep, deprep, unload and accept, and these invariants hold across all of them.
// `syms` is resolved once by a successful load and never cleared, so a second load installs nothing twice and the widgets still have a table to read after an unload.
// `prep_depth` counts the readline sessions the prep wrapper is inside, so exactly one outermost prep installs the redisplay and completion hooks and the key bindings, and exactly one outermost deprep takes them out again.
// `term_hooked` with `original_prep` and `original_deprep`, `saved_redisplay`, `saved_completion` with `completion_hooked`, and `saved_bindings` record only what the plugin itself displaced: each is set only while the plugin holds that slot and cleared only once the outermost deprep or the unload has put it back, so no prep can record the plugin's own widget as its predecessor.
// A saved original slot that is null is a state these invariants forbid, and the wrappers read that slot before forwarding: with a null one they return early, so readline's own prep, deprep or redisplay is skipped rather than called through nothing.
// `hook_written_over` records that a slot the plugin installed into holds another function now: the deprep path observes that but has no one to report it to, so the record outlives the saved pointers it was seen with and the unload warns on it as well.
// `ghost_painted` is true while a ghost of this plugin is on the row and false once it is erased, so a key that arrives with no ghost leaves the line to readline.
// `ghost_buf` is scratch for one redisplay's escape sequence: it is zeroed when the ghost leaves the row and when the session's hooks are restored, so no history text stays in the plugin's data once the hint is off screen.
var syms: ?Syms = null;
var prep_depth: usize = 0;
var term_hooked: bool = false;
var original_prep: ?IntFn = null;
var original_deprep: ?VoidFn = null;
var saved_redisplay: ?VoidFn = null;
var saved_completion: ?AttemptedCompletionFn = null;
var completion_hooked: bool = false;
var saved_bindings: [keymap_count][bindings.len]?CommandFn = @splat(@splat(null));
var hook_written_over: bool = false;
var ghost_painted: bool = false;

/// The longest suffix one redisplay draws, in bytes; only printable ASCII is hinted, so one byte is one column.
const ghost_max_bytes: usize = 512;
var ghost_buf: [ghost_max_bytes + ghost_open.len + ghost_close.len]u8 = undefined;

// Diagnostics and symbol resolution: the one line a failed load writes to stderr, and turning the addresses `dlsym` returns into the typed table the plugin reads.

/// Writes `bytes` to the shell's stderr; when the diagnostic itself cannot be written there is nowhere left to report it.
/// A `write` that reports no progress ends the attempt, so a descriptor that accepts nothing cannot spin this loop forever.
fn writeStderr(bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = write(std.posix.STDERR_FILENO, bytes.ptr + off, bytes.len - off);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc <= 0) return;
                off += @intCast(rc);
            },
            .INTR => {},
            else => return,
        }
    }
}

/// Writes the one line naming the symbol the shell does not export, so a failed `enable -f` says which readline the plugin cannot work with.
fn reportMissing(name: []const u8) void {
    writeStderr("fzhist_hint: missing readline symbol ");
    writeStderr(name);
    writeStderr("\n");
}

/// Names the readline version the shell exports, so a failed `enable -f` says which readline the plugin cannot work with.
fn reportUnsupportedVersion(found: c_int) void {
    var buf: [128]u8 = undefined;
    const low: u32 = @intCast(readline_version_min);
    const high: u32 = @intCast(readline_version_max);
    const line = std.fmt.bufPrint(&buf, "fzhist_hint: shell readline is 0x{x:0>4}, but this plugin mirrors readline {d}.{d} through {d}.{d} (0x{x:0>4} through 0x{x:0>4})\n", .{ @as(u32, @bitCast(found)), low >> 8, low & 0xff, high >> 8, high & 0xff, low, high }) catch return;
    writeStderr(line);
}

/// Gives a resolved address the type readline declares for it; a `Raw` field holds only an address that resolved, so the cast needs no check of its own.
fn resolved(comptime T: type, address: *anyopaque) T {
    return @ptrCast(@alignCast(address));
}

/// Resolves every readline and history symbol the plugin uses. A missing symbol is named on stderr and returns null, so the load fails before the plugin has changed any readline state.
fn resolveSyms() ?Syms {
    var raw: Raw = undefined;
    inline for (@typeInfo(Raw).@"struct".field_names) |name| {
        @field(raw, name) = dlsym(rtld_default, name.ptr) orelse {
            reportMissing(name);
            return null;
        };
    }

    return .{
        .redisplay_function = resolved(*VoidFn, raw.rl_redisplay_function),
        .prep_term_function = resolved(*IntFn, raw.rl_prep_term_function),
        .deprep_term_function = resolved(*VoidFn, raw.rl_deprep_term_function),
        .readline_state = resolved(*c_ulong, raw.rl_readline_state),
        .last_c_pos = resolved(*c_int, raw._rl_last_c_pos),
        .get_screen_size = resolved(ScreenSizeFn, raw.rl_get_screen_size),
        .history_list = resolved(HistoryListFn, raw.history_list),
        .history_length = resolved(*c_int, raw.history_length),
        .outstream = resolved(*?*anyopaque, raw.rl_outstream),
        .line_buffer = resolved(*?[*:0]u8, raw.rl_line_buffer),
        .point = resolved(*c_int, raw.rl_point),
        .end = resolved(*c_int, raw.rl_end),
        .done = resolved(*c_int, raw.rl_done),
        .bind_keyseq_in_map = resolved(BindKeyseqFn, raw.rl_bind_keyseq_in_map),
        .function_of_keyseq = resolved(FunctionOfKeyseqFn, raw.rl_function_of_keyseq),
        .insert_text = resolved(InsertTextFn, raw.rl_insert_text),
        .forward_char = resolved(CommandFn, raw.rl_forward_char),
        .end_of_line = resolved(CommandFn, raw.rl_end_of_line),
        .newline = resolved(CommandFn, raw.rl_newline),
        .complete = resolved(CommandFn, raw.rl_complete),
        .executing_keymap = resolved(*Keymap, raw.rl_executing_keymap),
        .attempted_completion_function = resolved(*?AttemptedCompletionFn, raw.rl_attempted_completion_function),
        .horizontal_scroll_mode = resolved(*c_int, raw._rl_horizontal_scroll_mode),
        .emacs_standard_keymap = resolved(Keymap, raw.emacs_standard_keymap),
        .vi_insertion_keymap = resolved(Keymap, raw.vi_insertion_keymap),
        .vi_movement_keymap = resolved(Keymap, raw.vi_movement_keymap),
        .readline_version = resolved(*c_int, raw.rl_readline_version),
    };
}

/// Whether the terminal is the one readline offers no cursor control for; an unset `TERM` counts as dumb, since nothing is known about what the escape sequences would do there.
fn terminalDumb() bool {
    const term = getenv("TERM") orelse return true;
    return std.mem.eql(u8, std.mem.span(term), "dumb");
}

/// The text left of the point, read straight out of `rl_line_buffer`; null when readline reports a point outside the line, which no redisplay should, but the hook does not rely on it.
fn currentLine(s: *const Syms) ?[]const u8 {
    const point = s.point.*;
    const end = s.end.*;
    if (point <= 0 or end < point) return null;
    const buffer = s.line_buffer.* orelse return null;
    return buffer[0..@intCast(point)];
}

/// Copies the live readline state into the plain guard value `ghostAllowed` decides on. `term_dumb` and `depth` arrive from the caller, so the only state the function reads is the `Syms` it is given and a test can call it without touching the plugin's own globals.
fn guards(s: *const Syms, line: []const u8, term_dumb: bool, depth: usize) Guards {
    const state = s.readline_state.*;
    const point = s.point.*;
    const end = s.end.*;
    return .{
        .done = s.done.* != 0,
        .point = if (point > 0) @intCast(point) else 0,
        .end = if (end > 0) @intCast(end) else 0,
        .searching = state & (rl_state_isearch | rl_state_nsearch | rl_state_search) != 0,
        .completing = state & rl_state_completing != 0,
        .in_signal_handler = state & rl_state_sighandler != 0,
        .char_search = state & rl_state_charsearch != 0,
        .numeric_arg = state & rl_state_numericarg != 0,
        .vi_motion = state & rl_state_vimotion != 0,
        .vi_movement_keymap = s.executing_keymap.* == s.vi_movement_keymap,
        .prep_depth = depth,
        .term_dumb = term_dumb,
        .horizontal_scroll = s.horizontal_scroll_mode.* != 0,
        .line_printable = classifyLine(line),
    };
}

/// The entries `history_list` stores up to `length`, stopping at the first null entry as well, so a `history_length` that does not match the array cannot walk past its terminator.
fn historyEntries(list: [*]const ?*HistEntry, length: c_int) []const ?*HistEntry {
    if (length <= 0) return list[0..0];
    const max: usize = @intCast(length);
    var count: usize = 0;
    while (count < max and list[count] != null) : (count += 1) {}
    return list[0..count];
}

/// The suffix of the newest history entry that starts with `line`, or null when history holds none; `history_length` bounds the walk, the array's own null entry ends it, and the list itself may be absent.
fn historyGhost(s: *const Syms, line: []const u8) ?[:0]const u8 {
    const list = s.history_list() orelse return null;
    return findHistoryGhost(line, historyEntries(list, s.history_length.*));
}

/// Writes `bytes` to readline's own output stream and flushes it. Nothing is written when readline has no stream.
/// The `fwrite` and `fflush` results are deliberately dropped, unlike `writeStderr`'s retry loop: a short write or a failed flush in the redisplay path has nothing to report to and nothing to retry, and readline repaints the row on the next line event regardless.
fn writeOut(s: *const Syms, bytes: []const u8) void {
    if (bytes.len == 0) return;
    const stream = s.outstream.* orelse return;
    _ = fwrite(bytes.ptr, 1, bytes.len, stream);
    _ = fflush(stream);
}

/// Zeroes the buffer the last hint was drawn into, so no history text stays in the plugin's data once the hint is off the row; the store is volatile so no later redisplay can optimise the clear away.
fn clearGhostBuf() void {
    std.crypto.secureZero(u8, &ghost_buf);
}

/// Erases the ghost the previous redisplay painted, from the cursor that `ghost_close` left at the start of the ghost text to the end of the row, and clears the buffer the hint was drawn into. A nested readline session never owns the row the ghost was painted on, so it leaves the record for the outermost session.
fn eraseGhost(s: *const Syms) void {
    if (!ghost_painted or prep_depth != 1) return;
    ghost_painted = false;
    clearGhostBuf();
    writeOut(s, seq_erase);
}

/// Paints the ghost when the guards allow one, history has a match and the columns left on the row can hold part of it; the columns are counted from `_rl_last_c_pos`, the column readline has just left the cursor in.
fn drawGhost(s: *const Syms, term_dumb: bool) void {
    const line = currentLine(s) orelse return;
    if (!ghostAllowed(guards(s, line, term_dumb, prep_depth))) return;
    const suffix = historyGhost(s, line) orelse return;
    var rows: c_int = 0;
    var cols: c_int = 0;
    s.get_screen_size(&rows, &cols);
    const room = @as(i64, cols) - @as(i64, @max(s.last_c_pos.*, 0)) - 1;
    if (room <= 0) return;
    const seq = seqGhost(&ghost_buf, suffix, @intCast(room));
    if (seq.len == 0) return;
    writeOut(s, seq);
    ghost_painted = true;
}

/// The ghost a widget accepts: the suffix the line as it stands now extends to, or null when no ghost is on the row.
/// It is recomputed from the buffer and the guard table rather than trusted from the bytes painted last, so a key that arrives while the row holds a ghost still accepts only what history matches and the guards allow.
fn visibleGhost(s: *const Syms, term_dumb: bool) ?[:0]const u8 {
    if (!ghost_painted) return null;
    const line = currentLine(s) orelse return null;
    if (!ghostAllowed(guards(s, line, term_dumb, prep_depth))) return null;
    return historyGhost(s, line);
}

/// The command a key runs when no ghost is on the row: the one `installKeyBindings` displaced for the key the widget holds in the keymap readline is executing, so a key the user bound to another readline function keeps that function while the plugin is loaded, or readline's own command for the key when the plugin captured none.
fn keyFallback(s: *const Syms, widget: CommandFn, default: ReadlineDefault) CommandFn {
    const executing = s.executing_keymap.*;
    for (bindingMaps(s), 0..) |map, map_index| {
        if (map != executing) continue;
        for (bindings, 0..) |binding, i| {
            if (binding.widget != widget) continue;
            if (saved_bindings[map_index][i]) |displaced| return displaced;
        }
    }
    return switch (default) {
        .forward_char => s.forward_char,
        .end_of_line => s.end_of_line,
        .complete => s.complete,
        .newline => s.newline,
    };
}

/// Accepts the ghost on the row: the dim text comes off the row, the rest of the matched history entry goes into the line at the point, and the point ends at the end of the line, which is the whole entry because a ghost is only drawn at the end of the line.
/// With no ghost on the row `fallback` runs, so the key keeps the command it held before the plugin took it over.
fn acceptOr(s: *const Syms, fallback: CommandFn, count: c_int, key: c_int, term_dumb: bool) c_int {
    const suffix = visibleGhost(s, term_dumb) orelse return fallback(count, key);
    eraseGhost(s);
    const status = s.insert_text(suffix);
    s.point.* = s.end.*;
    return status;
}

/// Right arrow: accepts the ghost on the row, and with none moves the point one character right through the command the key held before the plugin took it over, readline's `rl_forward_char` by default.
fn acceptForwardChar(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    return acceptOr(s, keyFallback(s, &acceptForwardChar, .forward_char), count, key, terminalDumb());
}

/// End: accepts the ghost on the row, and with none moves the point to the end of the line through the command the key held before the plugin took it over, readline's `rl_end_of_line` by default.
fn acceptEndOfLine(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    return acceptOr(s, keyFallback(s, &acceptEndOfLine, .end_of_line), count, key, terminalDumb());
}

/// Tab: accepts the ghost on the row, and with none runs the command the key held before the plugin took it over, readline's `rl_complete` by default, so completion keeps working on a line with no hint.
fn acceptComplete(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    return acceptOr(s, keyFallback(s, &acceptComplete, .complete), count, key, terminalDumb());
}

/// Enter: erases the ghost off the row before readline submits, so the dim text is not left behind on the command line, and never accepts: the line runs as typed, submitted by the command the key held before the plugin took it over, readline's `rl_newline` by default.
fn submitLine(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    eraseGhost(s);
    return keyFallback(s, &submitLine, .newline)(count, key);
}

// Hook glue: the wrappers the plugin puts in readline's prep, deprep, redisplay and completion slots and the key bindings it takes over, with the state machine that installs and restores each of them.

/// Binds `binding.widget` over `binding.keyseq` in `map` and returns the command that was there.
/// A key sequence readline holds as a macro or as another keymap has no command to fall back to, and one readline has not bound has nothing to restore, so both are left as readline has them.
fn replaceBinding(s: *const Syms, map: Keymap, binding: Binding) ?CommandFn {
    var kind: c_int = keymap_kind_unknown;
    const previous = s.function_of_keyseq(binding.keyseq, map, &kind) orelse return null;
    if (kind != keymap_isfunc) return null;
    if (s.bind_keyseq_in_map(binding.keyseq, binding.widget, map) != 0) return null;
    return previous;
}

/// Binds every widget in both keymaps.
/// A binding the plugin already holds is left alone, so a prep that repeats cannot record the plugin's own widget as its predecessor.
fn installKeyBindings(s: *const Syms) void {
    for (bindingMaps(s), 0..) |map, map_index| {
        for (bindings, 0..) |binding, i| {
            if (saved_bindings[map_index][i] != null) continue;
            saved_bindings[map_index][i] = replaceBinding(s, map, binding);
        }
    }
}

/// Puts back every command `installKeyBindings` replaced.
/// A key the user rebound while the plugin held it keeps the binding they gave it.
fn restoreKeyBindings(s: *const Syms) void {
    for (bindingMaps(s), 0..) |map, map_index| {
        for (bindings, 0..) |binding, i| {
            const previous = saved_bindings[map_index][i] orelse continue;
            saved_bindings[map_index][i] = null;
            if (s.function_of_keyseq(binding.keyseq, map, null) != binding.widget) continue;
            _ = s.bind_keyseq_in_map(binding.keyseq, previous, map);
        }
    }
}

/// `rl_redisplay_function` while the plugin owns the redisplay: erase the ghost the previous redisplay painted, let readline draw the line and place the cursor, then paint the ghost for the line as it now stands.
/// Readline calls the hook from its own signal handler, such as SIGWINCH on a resize, with `RL_STATE_SIGHANDLER` set; the plugin writes nothing there and only readline's own redraw runs, since stdio is not async-signal-safe.
fn ourRedisplay() callconv(.c) void {
    const s = if (syms) |*v| v else return;
    const original = saved_redisplay orelse return;
    if (s.readline_state.* & rl_state_sighandler != 0) {
        original();
        return;
    }
    eraseGhost(s);
    original();
    drawGhost(s, terminalDumb());
}

/// `rl_prep_term_function`: readline has just taken the terminal. The outermost prep installs the redisplay and completion hooks, binds the accept widgets and keeps the pointers it displaces; a nested prep only counts depth, so it cannot install over the outermost one.
/// A hook the plugin already holds is left alone, exactly as `installKeyBindings` leaves a binding it already holds, so a prep that repeats cannot record the plugin's own widget as the pointer to call.
fn ourPrep(meta_flag: c_int) callconv(.c) void {
    const s = if (syms) |*v| v else return;
    const original = original_prep orelse return;
    prep_depth += 1;
    original(meta_flag);
    if (prep_depth != 1) return;
    if (saved_redisplay == null) {
        saved_redisplay = s.redisplay_function.*;
        s.redisplay_function.* = &ourRedisplay;
    }
    if (!completion_hooked) {
        saved_completion = s.attempted_completion_function.*;
        s.attempted_completion_function.* = &ourAttemptedCompletion;
        completion_hooked = true;
    }
    installKeyBindings(s);
    ghost_painted = false;
}

/// `rl_deprep_term_function`: readline is giving the terminal back. The outermost deprep puts back the key bindings and the pointers the outermost prep displaced and forgets the ghost, since nothing of the redisplay that painted it runs again.
fn ourDeprep() callconv(.c) void {
    const s = if (syms) |*v| v else return;
    const original = original_deprep orelse return;
    if (prep_depth > 0) prep_depth -= 1;
    original();
    if (prep_depth == 0) _ = restoreSessionHooks(s);
}

/// `rl_attempted_completion_function` while the plugin owns the redisplay: a completion listing is about to be written, so the ghost row is cleared before the shell's own completion function runs, and readline's default filename completion stands in when the shell installed none.
fn ourAttemptedCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    const s = if (syms) |*v| v else return null;
    eraseGhost(s);
    const original = saved_completion orelse return null;
    return original(text, start, end);
}

/// Restores the redisplay and completion pointers and the key bindings the outermost prep replaced and forgets the ghost, so nothing of the plugin is reachable once readline has let go of the terminal.
/// The ghost record is cleared without erasing the row because the deprep path reaches here after readline has already given the terminal back, where an erase sequence would be written to a terminal the shell has taken over.
/// Returns whether a slot the plugin wrote into holds some other function now: the plugin's own hook is then still reachable from that function, so unloading the library would leave it calling into freed code. `fzhist_hint_builtin_unload` reports that, and `hook_written_over` keeps the case for it when the deprep path, which has no one to report it to, saw it first.
fn restoreSessionHooks(s: *Syms) bool {
    var stuck = false;
    if (saved_redisplay) |original| {
        if (s.redisplay_function.* == &ourRedisplay) {
            s.redisplay_function.* = original;
        } else {
            stuck = true;
        }
        saved_redisplay = null;
    }
    if (completion_hooked) {
        if (s.attempted_completion_function.*) |current| {
            if (current == &ourAttemptedCompletion) {
                s.attempted_completion_function.* = saved_completion;
            } else {
                stuck = true;
            }
        }
        saved_completion = null;
        completion_hooked = false;
    }
    restoreKeyBindings(s);
    ghost_painted = false;
    clearGhostBuf();
    if (stuck) hook_written_over = true;
    return stuck;
}

/// Installs the prep and deprep wrappers once; the pointers found in those two slots are the ones `restoreTermHooks` puts back.
fn installTermHooks(s: *Syms) void {
    if (term_hooked) return;
    original_prep = s.prep_term_function.*;
    original_deprep = s.deprep_term_function.*;
    s.prep_term_function.* = &ourPrep;
    s.deprep_term_function.* = &ourDeprep;
    term_hooked = true;
}

/// Puts the prep and deprep wrappers back and, through `restoreSessionHooks`, any redisplay, completion or key binding the plugin displaced, so a disabled plugin leaves readline as it found it.
/// The session depth is reset here as well: an unload while a readline session is live, such as `enable -d` from a `bind -x` widget, leaves no deprep coming, and a counter stuck at one would make the plugin inert from then on.
/// Returns whether a slot the plugin wrote into holds some other function now, as `restoreSessionHooks` does for the slots it restores.
fn restoreTermHooks(s: *Syms) bool {
    var stuck = false;
    if (term_hooked) {
        if (original_prep) |original| {
            if (s.prep_term_function.* == &ourPrep) {
                s.prep_term_function.* = original;
            } else {
                stuck = true;
            }
        }
        if (original_deprep) |original| {
            if (s.deprep_term_function.* == &ourDeprep) {
                s.deprep_term_function.* = original;
            } else {
                stuck = true;
            }
        }
        original_prep = null;
        original_deprep = null;
        term_hooked = false;
    }
    prep_depth = 0;
    return restoreSessionHooks(s) or stuck;
}

// The library's public surface: the `fzhist_hint` builtin bash looks up, and the two entry points it calls through `dlopen` and `enable -f`.

fn trapPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = msg;
    _ = first_trace_addr;
    @trap();
}

/// The plugin runs inside the user's shell, so a panic traps instead of letting `std.debug` write a stack trace and diagnostics into the user's live prompt; the shell process still dies.
/// A test build keeps the default handler, where a panic in the suite reports its message and trace instead of trapping with nothing to read.
pub const panic = if (@import("builtin").is_test) std.debug.FullPanic(std.debug.defaultPanic) else std.debug.FullPanic(trapPanic);

/// The builtin itself does nothing beyond existing: the hint is drawn by the redisplay hook.
fn hintBuiltin(list: ?*WordList) callconv(.c) c_int {
    _ = list;
    return 0; // Bash's `EXECUTION_SUCCESS`.
}

const fzhist_hint_long_doc = [_]?[*:0]const u8{
    "fzhist_hint draws the rest of the newest matching history line in dim text at the prompt.",
    null,
};

export var fzhist_hint_struct: Builtin = .{
    .name = "fzhist_hint",
    .function = hintBuiltin,
    .flags = 0x01, // `BUILTIN_ENABLED`.
    .long_doc = &fzhist_hint_long_doc,
    .short_doc = "Draw the rest of the newest matching history line in dim text at the prompt",
    .handle = null,
};

/// Bash calls this after `dlopen`; a non-zero return means the builtin is ready to use, and zero makes `enable` report a load failure. A shell whose readline falls outside the 8.2 to 8.3 range this file mirrors fails the load, naming the version it found, before the plugin has touched any readline state; otherwise the wrappers go in once, and the redisplay hook and the widget bindings are installed at the next prompt readline preps, so a second load finds them already in place.
export fn fzhist_hint_builtin_load(name: [*:0]u8) c_int {
    _ = name;
    if (syms == null) syms = resolveSyms() orelse return 0;
    const s = if (syms) |*v| v else return 0;
    const version = s.readline_version.*;
    if (version < readline_version_min or version > readline_version_max) {
        reportUnsupportedVersion(version);
        syms = null;
        return 0;
    }
    installTermHooks(s);
    return 1;
}

/// The one line the unload writes when a readline slot it installed into holds another function now; it names no address, so the diagnostic carries nothing of the shell's layout.
const unload_unsafe_note = "fzhist_hint: a readline hook this plugin installed has since been replaced, so the replacement still calls into this library once it is unloaded; exit this shell instead of unloading the plugin\n";

/// Bash calls this on `enable -d`; the ABI has no status return. Every readline slot the plugin replaced is put back, so the shell keeps a usable prompt after the plugin leaves.
/// A slot another party has written over since cannot be put back, and the shell's `dlclose` cannot be taken back once it runs, so the unload leaves that slot as it is and says so on stderr, whether the overwrite was seen now or recorded by an earlier deprep.
export fn fzhist_hint_builtin_unload(name: [*:0]u8) void {
    _ = name;
    const s = if (syms) |*v| v else return;
    const stuck = restoreTermHooks(s);
    if (stuck or hook_written_over) writeStderr(unload_unsafe_note);
}

/// A `Syms` whose bytes are all zero, so a test fixture that sets only the fields its path reads fails on a null pointer if the path starts reading one more field, instead of reading whatever the stack held.
fn zeroedSyms() Syms {
    var s: Syms = undefined;
    @memset(std.mem.asBytes(&s), 0);
    return s;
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

test "the ghost sequence dims the clipped suffix between a cursor save and restore" {
    var buf: [32]u8 = undefined;

    try std.testing.expectEqualStrings("\x1b7\x1b[2m -la\x1b[0m\x1b8", seqGhost(&buf, " -la", 10));
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -l\x1b[0m\x1b8", seqGhost(&buf, " -la", 3));
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -\x1b[0m\x1b8", seqGhost(&buf, " -la", 2));
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -la \x1b[0m\x1b8", seqGhost(&buf, " -la ", 10));

    // No room for a single byte draws nothing rather than an empty dim run.
    try std.testing.expectEqual(@as(usize, 0), seqGhost(&buf, " -la", 0).len);
    try std.testing.expectEqual(@as(usize, 0), seqGhost(&buf, "", 10).len);

    // A buffer with room for the sequences and two bytes clips the text instead of overrunning it.
    var tight: [14]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -\x1b[0m\x1b8", seqGhost(&tight, " -la", 10));

    var too_short: [12]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), seqGhost(&too_short, " -la", 10).len);
}

/// The readline state that allows a ghost, with one input changed by each denial case below.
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

test "a ghost needs the point at the end of a printable line and an idle prompt" {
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

test "the typed text stops at the point and nowhere past the end of the line" {
    var text = "ls -la".*;
    var buffer: ?[*:0]u8 = &text;
    var point: c_int = 4;
    var end: c_int = 6;

    var s = zeroedSyms();
    s.line_buffer = &buffer;
    s.point = &point;
    s.end = &end;

    try std.testing.expectEqualStrings("ls -", currentLine(&s).?);

    point = 6;
    try std.testing.expectEqualStrings("ls -la", currentLine(&s).?);

    point = 0;
    try std.testing.expect(currentLine(&s) == null);

    point = 7;
    try std.testing.expect(currentLine(&s) == null);
    point = 4;
    end = 3;
    try std.testing.expect(currentLine(&s) == null);
    end = 6;

    buffer = null;
    try std.testing.expect(currentLine(&s) == null);
}

test "the guard table reads the readline state bits it is given" {
    var state: c_ulong = 0;
    var point: c_int = 4;
    var end: c_int = 4;
    var done: c_int = 0;
    var horizontal_scroll: c_int = 0;
    var executing_keymap: Keymap = @ptrFromInt(0x1000);

    var s = zeroedSyms();
    s.readline_state = &state;
    s.point = &point;
    s.end = &end;
    s.done = &done;
    s.executing_keymap = &executing_keymap;
    s.vi_movement_keymap = @ptrFromInt(0x2000);
    s.horizontal_scroll_mode = &horizontal_scroll;

    const idle = guards(&s, "git c", false, 1);
    try std.testing.expectEqual(@as(usize, 1), idle.prep_depth);
    try std.testing.expect(!idle.done);
    try std.testing.expectEqual(@as(usize, 4), idle.point);
    try std.testing.expectEqual(@as(usize, 4), idle.end);
    try std.testing.expect(idle.line_printable);
    try std.testing.expect(!idle.horizontal_scroll);
    try std.testing.expect(!idle.vi_movement_keymap);
    try std.testing.expect(!idle.searching);
    try std.testing.expect(!idle.completing);
    try std.testing.expect(!idle.in_signal_handler);
    try std.testing.expect(!idle.char_search);
    try std.testing.expect(!idle.numeric_arg);
    try std.testing.expect(!idle.vi_motion);
    try std.testing.expect(!idle.term_dumb);
    try std.testing.expect(guards(&s, "git c", true, 1).term_dumb);
    try std.testing.expect(!guards(&s, "git \x7f", false, 1).line_printable);

    state = rl_state_isearch;
    try std.testing.expect(guards(&s, "git c", false, 1).searching);
    state = rl_state_nsearch;
    try std.testing.expect(guards(&s, "git c", false, 1).searching);
    state = rl_state_search;
    try std.testing.expect(guards(&s, "git c", false, 1).searching);
    state = rl_state_numericarg;
    try std.testing.expect(guards(&s, "git c", false, 1).numeric_arg);
    state = rl_state_completing;
    const completing = guards(&s, "git c", false, 1);
    try std.testing.expect(completing.completing);
    try std.testing.expect(!completing.searching);
    state = rl_state_sighandler;
    try std.testing.expect(guards(&s, "git c", false, 1).in_signal_handler);
    state = rl_state_vimotion;
    try std.testing.expect(guards(&s, "git c", false, 1).vi_motion);
    state = rl_state_charsearch;
    try std.testing.expect(guards(&s, "git c", false, 1).char_search);
    state = 0;

    done = 1;
    try std.testing.expect(guards(&s, "git c", false, 1).done);
    done = 0;

    point = 2;
    try std.testing.expectEqual(@as(usize, 2), guards(&s, "git c", false, 1).point);
    point = 4;

    end = 0;
    try std.testing.expectEqual(@as(usize, 0), guards(&s, "git c", false, 1).end);
    end = 4;

    horizontal_scroll = 1;
    try std.testing.expect(guards(&s, "git c", false, 1).horizontal_scroll);
    horizontal_scroll = 0;

    executing_keymap = @ptrFromInt(0x2000);
    try std.testing.expect(guards(&s, "git c", false, 1).vi_movement_keymap);

    // The session depth is an argument of the table, not something it reads out of the plugin's own state.
    try std.testing.expectEqual(@as(usize, 2), guards(&s, "git c", false, 2).prep_depth);
}

test "history entries are walked newest first and a null entry ends the walk" {
    var older_text = "echo older".*;
    var wide_text = "echo 命令".*;
    var newest_text = "echo newest".*;
    const older_line: [*:0]u8 = &older_text;
    const wide_line: [*:0]u8 = &wide_text;
    const newest_line: [*:0]u8 = &newest_text;

    var without_line = HistEntry{ .line = null, .timestamp = null, .data = null };
    var older = HistEntry{ .line = older_line, .timestamp = null, .data = null };
    var wide = HistEntry{ .line = wide_line, .timestamp = null, .data = null };
    var newest = HistEntry{ .line = newest_line, .timestamp = null, .data = null };

    // Oldest first, the order `history_list` stores the entries in, with a null entry where the list has a hole.
    const entries = [_]?*HistEntry{ &without_line, &older, null, &wide, &newest };
    try std.testing.expectEqualStrings("newest", findHistoryGhost("echo ", &entries).?);
    try std.testing.expectEqualStrings("ewest", findHistoryGhost("echo n", &entries).?);
    try std.testing.expect(findHistoryGhost("echo newest", &entries) == null);
    try std.testing.expect(findHistoryGhost("zzz", &entries) == null);
    try std.testing.expect(findHistoryGhost("echo old", &entries) == null);

    var long_text = "echo abcdef".*;
    var short_text = "echo abc".*;
    const long_line: [*:0]u8 = &long_text;
    const short_line: [*:0]u8 = &short_text;
    var long = HistEntry{ .line = long_line, .timestamp = null, .data = null };
    var short = HistEntry{ .line = short_line, .timestamp = null, .data = null };

    // The newest entry that matches the line without being longer is passed over for the older one that adds something.
    const nested = [_]?*HistEntry{ &long, &short };
    try std.testing.expectEqualStrings("def", findHistoryGhost("echo abc", &nested).?);

    // A `history_length` past the array's terminator stops at the null entry instead of reading an entry stored past it.
    var ghost_text = "echo ghost".*;
    var stale_text = "echo stale".*;
    var ghost = HistEntry{ .line = &ghost_text, .timestamp = null, .data = null };
    var stale = HistEntry{ .line = &stale_text, .timestamp = null, .data = null };
    const desynced = [_]?*HistEntry{ &ghost, null, &stale };
    try std.testing.expectEqual(@as(usize, 1), historyEntries(&desynced, 3).len);
    try std.testing.expectEqualStrings("ghost", findHistoryGhost("echo ", historyEntries(&desynced, 3)).?);
    try std.testing.expectEqual(@as(usize, 0), historyEntries(&desynced, -1).len);
}

test "a history entry is read no further than the bytes a ghost can draw from" {
    // A sentinel just past the bound is never reached, so the entry is passed over instead of scanned to its end: the suffix it holds is longer than a ghost can draw.
    var too_long: [ghost_max_bytes + 3]u8 = @splat('a');
    too_long[ghost_max_bytes + 2] = 0;
    var too_long_entry = HistEntry{ .line = too_long[0 .. ghost_max_bytes + 2 :0], .timestamp = null, .data = null };
    const only_too_long = [_]?*HistEntry{&too_long_entry};
    try std.testing.expect(findHistoryGhost("a", &only_too_long) == null);

    // One byte shorter puts the sentinel inside the bound and the suffix is the longest one a ghost draws.
    var fits: [ghost_max_bytes + 2]u8 = @splat('a');
    fits[ghost_max_bytes + 1] = 0;
    var fits_entry = HistEntry{ .line = fits[0 .. ghost_max_bytes + 1 :0], .timestamp = null, .data = null };
    const only_fits = [_]?*HistEntry{&fits_entry};
    try std.testing.expectEqual(@as(usize, ghost_max_bytes), findHistoryGhost("a", &only_fits).?.len);

    // A candidate that starts with the typed line but is not printable ASCII is passed over for the older entry that is.
    var wide_text = "echo 命令".*;
    var plain_text = "echo w".*;
    var wide = HistEntry{ .line = &wide_text, .timestamp = null, .data = null };
    var plain = HistEntry{ .line = &plain_text, .timestamp = null, .data = null };
    const non_printable_newest = [_]?*HistEntry{ &plain, &wide };
    try std.testing.expectEqualStrings("w", findHistoryGhost("echo ", &non_printable_newest).?);
}

/// Stands in for readline's `rl_insert_text`: it records the text it was given and moves the fake line's end and point past it, as readline does.
var fake_inserted: [64]u8 = undefined;
var fake_inserted_len: usize = 0;
var fake_point: c_int = 0;
var fake_end: c_int = 0;

fn fakeInsertText(text: [*:0]const u8) callconv(.c) c_int {
    const bytes = std.mem.span(text);
    @memcpy(fake_inserted[0..bytes.len], bytes);
    fake_inserted_len = bytes.len;
    fake_end = fake_point + @as(c_int, @intCast(bytes.len));
    fake_point = fake_end;
    return 0;
}

/// Stands in for the readline command a key keeps when no ghost is on the row; `fake_fallbacks` counts the calls and the return value shows the caller the fallback ran.
var fake_fallbacks: usize = 0;

fn fakeFallback(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    fake_fallbacks += 1;
    return 42;
}

/// Stands in for `history_list`, handing out the single entry the accept test matches against.
var fake_history = [_]?*HistEntry{null};

fn fakeHistoryList() callconv(.c) ?[*]?*HistEntry {
    return &fake_history;
}

test "a key with a ghost inserts the rest of the history line and a key without one runs its own command" {
    var line = "echo he".*;
    var buffer: ?[*:0]u8 = &line;
    var entry_text = "echo hello world".*;
    var entry = HistEntry{ .line = &entry_text, .timestamp = null, .data = null };
    var history_length: c_int = 1;
    var state: c_ulong = 0;
    var done: c_int = 0;
    var horizontal_scroll: c_int = 0;
    var keymap: Keymap = @ptrFromInt(0x1000);
    var outstream: ?*anyopaque = null;
    fake_history[0] = &entry;
    fake_inserted_len = 0;
    fake_fallbacks = 0;
    fake_point = 7;
    fake_end = 7;

    var s = zeroedSyms();
    s.line_buffer = &buffer;
    s.point = &fake_point;
    s.end = &fake_end;
    s.readline_state = &state;
    s.done = &done;
    s.executing_keymap = &keymap;
    s.vi_movement_keymap = @ptrFromInt(0x2000);
    s.horizontal_scroll_mode = &horizontal_scroll;
    s.history_list = &fakeHistoryList;
    s.history_length = &history_length;
    s.outstream = &outstream;
    s.insert_text = &fakeInsertText;

    ghost_painted = false;
    prep_depth = 1;
    defer {
        ghost_painted = false;
        prep_depth = 0;
    }

    // No ghost on the row: the key runs readline's own command and the line is left alone.
    try std.testing.expectEqual(@as(c_int, 42), acceptOr(&s, &fakeFallback, 1, 'C', false));
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);
    try std.testing.expectEqual(@as(usize, 0), fake_inserted_len);

    // A ghost on the row: the line grows by the rest of the history entry, the point ends after it and the ghost record is cleared.
    ghost_painted = true;
    try std.testing.expectEqual(@as(c_int, 0), acceptOr(&s, &fakeFallback, 1, 'C', false));
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);
    try std.testing.expectEqualStrings("llo world", fake_inserted[0..fake_inserted_len]);
    try std.testing.expectEqual(@as(c_int, 16), fake_end);
    try std.testing.expectEqual(@as(c_int, 16), fake_point);
    try std.testing.expect(!ghost_painted);
}

test "a process that exports no readline symbol fails the load instead of half-loading" {
    resetHookState();
    var name = "fzhist_hint".*;

    try std.testing.expectEqual(@as(c_int, 0), fzhist_hint_builtin_load(&name));
    try std.testing.expect(syms == null);
}

test "a shell whose readline is outside 8.2 to 8.3 fails the load before the plugin touches readline" {
    resetHookState();
    defer resetHookState();

    var version: c_int = 0x0801;
    var fake = fakeHookedSyms();
    fake.readline_version = &version;
    var name = "fzhist_hint".*;

    // An 8.1 or older readline, an 8.4 readline and an unknown major all fail the load and leave the shell's hooks as it found them.
    for ([_]c_int{ 0x0801, 0x0804, 0x0900 }) |rejected| {
        version = rejected;
        syms = fake;
        try std.testing.expectEqual(@as(c_int, 0), fzhist_hint_builtin_load(&name));
        try std.testing.expect(syms == null);
        try std.testing.expect(!term_hooked);
        try std.testing.expect(fake_prep_slot == &fakePrepOriginal);
        try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);
    }

    // Readline 8.2 and 8.3 both load and install the wrappers.
    for ([_]c_int{ readline_version_min, readline_version_max }) |accepted| {
        resetHookState();
        version = accepted;
        syms = fake;
        try std.testing.expectEqual(@as(c_int, 1), fzhist_hint_builtin_load(&name));
        try std.testing.expect(term_hooked);
        try std.testing.expect(fake_prep_slot == &ourPrep);
        try std.testing.expect(fake_deprep_slot == &ourDeprep);
    }
}

// The hook state machine against a fake readline: the slots the plugin writes into are plain variables here, so a test can see exactly what the shell would be left holding.

/// Stands in for the command a key runs before the plugin binds its widget over it.
fn fakeBoundWidget(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    return 0;
}

/// Stands in for `rl_prep_term_function`, the pointer the plugin displaces and calls through on its way in.
fn fakePrepOriginal(meta_flag: c_int) callconv(.c) void {
    _ = meta_flag;
}

/// Stands in for `rl_deprep_term_function`, the pointer the plugin displaces on its way out.
fn fakeDeprepOriginal() callconv(.c) void {}

/// Counts calls to the fake original redisplay, so a test can tell readline's own redraw ran while the plugin skipped its own.
var fake_redisplay_calls: usize = 0;

/// Stands in for `rl_redisplay_function`, so a test can tell the plugin's own redisplay from the one readline had.
fn fakeRedisplayOriginal() callconv(.c) void {
    fake_redisplay_calls += 1;
}

/// Stands in for `rl_attempted_completion_function`, so a test can tell the plugin's completion hook from the shell's.
fn fakeCompletionOriginal(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    _ = text;
    _ = start;
    _ = end;
    return null;
}

/// Stands in for a redisplay hook another party has written over the plugin's, so a test can see the plugin leave that slot as it found it.
fn fakeRedisplayOther() callconv(.c) void {}

/// Stands in for a prep hook another party has written over the plugin's.
fn fakePrepOther(meta_flag: c_int) callconv(.c) void {
    _ = meta_flag;
}

/// Stands in for a completion hook another party has written over the plugin's.
fn fakeCompletionOther(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    _ = text;
    _ = start;
    _ = end;
    return null;
}

/// The readline slots the fake `Syms` points at: the plugin writes its hooks into these, and a test reads back what the shell would call.
var fake_redisplay_slot: VoidFn = &fakeRedisplayOriginal;
var fake_completion_slot: ?AttemptedCompletionFn = &fakeCompletionOriginal;
var fake_prep_slot: IntFn = &fakePrepOriginal;
var fake_deprep_slot: VoidFn = &fakeDeprepOriginal;

/// The keymap addresses the fake `Syms` hands out; only their distinctness matters.
const fake_emacs_map: Keymap = @ptrFromInt(0x1000);
const fake_vi_map: Keymap = @ptrFromInt(0x2000);
const fake_vi_movement_map: Keymap = @ptrFromInt(0x3000);

/// `ISKMAP` and `ISMACR` from `keymaps.h`: a keymap entry holding another keymap or a macro, neither of which is a command the plugin can put back.
const keymap_iskmap: c_int = 1;
const keymap_ismacr: c_int = 2;

/// One entry of the fake readline keymap: the key sequence, the map it is bound in, the command it holds and the type readline reports for it.
const FakeKey = struct {
    keyseq: [*:0]const u8,
    map: Keymap,
    widget: CommandFn,
    kind: c_int,
};

var fake_keys: [keymap_count * bindings.len]FakeKey = undefined;
var fake_keys_len: usize = 0;

/// Stands in for `rl_function_of_keyseq`: it reports the entry the key sequence and keymap name, with the type readline would report for it.
fn fakeFunctionOfKeyseq(keyseq: [*:0]const u8, map: Keymap, kind: ?*c_int) callconv(.c) ?CommandFn {
    for (fake_keys[0..fake_keys_len]) |entry| {
        if (entry.keyseq != keyseq or entry.map != map) continue;
        if (kind) |slot| slot.* = entry.kind;
        return entry.widget;
    }
    return null;
}

/// Stands in for `rl_bind_keyseq_in_map`: it rebinds the entry as a command and ends at 0 for success as readline does.
fn fakeBindKeyseqInMap(keyseq: [*:0]const u8, widget: CommandFn, map: Keymap) callconv(.c) c_int {
    for (fake_keys[0..fake_keys_len]) |*entry| {
        if (entry.keyseq != keyseq or entry.map != map) continue;
        entry.widget = widget;
        entry.kind = keymap_isfunc;
        return 0;
    }
    return -1;
}

/// The fake keymap entry for `keyseq` in `map`.
fn fakeKey(keyseq: [*:0]const u8, map: Keymap) *FakeKey {
    for (fake_keys[0..fake_keys_len]) |*entry| {
        if (entry.keyseq == keyseq and entry.map == map) return entry;
    }
    unreachable;
}

/// Fills the fake keymap with every key sequence the plugin binds, in every keymap it binds them in, each holding `fakeBoundWidget` as its command.
fn fillFakeKeys(s: *const Syms) void {
    fake_keys_len = 0;
    for (bindingMaps(s)) |map| {
        for (bindings) |binding| {
            fake_keys[fake_keys_len] = .{
                .keyseq = binding.keyseq,
                .map = map,
                .widget = &fakeBoundWidget,
                .kind = keymap_isfunc,
            };
            fake_keys_len += 1;
        }
    }
}

/// A fake readline whose hook slots and keymap are the fakes above.
fn fakeHookedSyms() Syms {
    var s = zeroedSyms();
    s.prep_term_function = &fake_prep_slot;
    s.deprep_term_function = &fake_deprep_slot;
    s.redisplay_function = &fake_redisplay_slot;
    s.attempted_completion_function = &fake_completion_slot;
    s.bind_keyseq_in_map = &fakeBindKeyseqInMap;
    s.function_of_keyseq = &fakeFunctionOfKeyseq;
    s.emacs_standard_keymap = fake_emacs_map;
    s.vi_insertion_keymap = fake_vi_map;
    s.vi_movement_keymap = fake_vi_movement_map;
    return s;
}

/// Puts the plugin's hook state and the fake readline slots back to what a freshly loaded plugin finds, and forgets the resolved symbols, so no test inherits the last one's hooks, depth or bindings.
fn resetHookState() void {
    syms = null;
    prep_depth = 0;
    term_hooked = false;
    original_prep = null;
    original_deprep = null;
    saved_redisplay = null;
    saved_completion = null;
    completion_hooked = false;
    saved_bindings = @splat(@splat(null));
    hook_written_over = false;
    ghost_painted = false;
    fake_prep_slot = &fakePrepOriginal;
    fake_deprep_slot = &fakeDeprepOriginal;
    fake_redisplay_slot = &fakeRedisplayOriginal;
    fake_completion_slot = &fakeCompletionOriginal;
    fake_redisplay_calls = 0;
}

/// Installs the plugin's terminal hooks into a fake readline and points `syms` at it, standing for a shell that loaded the plugin and is about to reach its first prompt.
fn loadFakePlugin() *Syms {
    resetHookState();
    syms = fakeHookedSyms();
    const s = if (syms) |*v| v else unreachable;
    fillFakeKeys(s);
    installTermHooks(s);
    return s;
}

test "a repeated prep keeps the pointers it saved and a nested deprep pair leaves the depth balanced" {
    resetHookState();
    defer resetHookState();
    _ = loadFakePlugin();

    // The outermost prep displaces the pointers readline had, saves them and binds the widgets.
    fake_prep_slot(0);
    try std.testing.expectEqual(@as(usize, 1), prep_depth);
    try std.testing.expect(fake_redisplay_slot == &ourRedisplay);
    try std.testing.expect(saved_redisplay.? == &fakeRedisplayOriginal);
    try std.testing.expect(fake_completion_slot == &ourAttemptedCompletion);
    try std.testing.expect(saved_completion.? == &fakeCompletionOriginal);
    for (saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell.? == &fakeBoundWidget);
    }

    // A prep that repeats inside the outermost session only counts depth: the saved pointers stay the ones readline had rather than the plugin's own hooks, and the recorded bindings stay readline's commands.
    fake_prep_slot(0);
    try std.testing.expectEqual(@as(usize, 2), prep_depth);
    try std.testing.expect(saved_redisplay.? == &fakeRedisplayOriginal);
    try std.testing.expect(fake_redisplay_slot == &ourRedisplay);
    try std.testing.expect(saved_completion.? == &fakeCompletionOriginal);
    try std.testing.expect(fake_completion_slot == &ourAttemptedCompletion);
    for (saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell.? == &fakeBoundWidget);
    }

    // The inner deprep ends only the nested session: the outermost one is still live, so its hooks stay in place.
    fake_deprep_slot();
    try std.testing.expectEqual(@as(usize, 1), prep_depth);
    try std.testing.expect(fake_redisplay_slot == &ourRedisplay);
    try std.testing.expect(fake_completion_slot == &ourAttemptedCompletion);

    // The outermost deprep puts every pointer and every binding back and forgets what it saved.
    fake_deprep_slot();
    try std.testing.expectEqual(@as(usize, 0), prep_depth);
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOriginal);
    try std.testing.expect(fake_completion_slot == &fakeCompletionOriginal);
    try std.testing.expect(saved_redisplay == null);
    try std.testing.expect(saved_completion == null);
    for (fake_keys[0..fake_keys_len]) |entry| try std.testing.expect(entry.widget == &fakeBoundWidget);
    for (saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell == null);
    }
}

test "an unload during a live session resets the depth and restores the redisplay and completion slots" {
    resetHookState();
    defer resetHookState();
    _ = loadFakePlugin();

    fake_prep_slot(0);
    try std.testing.expectEqual(@as(usize, 1), prep_depth);

    // The live session reaches no deprep, so the unload itself has to leave the depth where the next load expects it and put back every slot the prep took.
    var name = "fzhist_hint".*;
    fzhist_hint_builtin_unload(&name);

    try std.testing.expectEqual(@as(usize, 0), prep_depth);
    try std.testing.expect(!term_hooked);
    try std.testing.expect(fake_prep_slot == &fakePrepOriginal);
    try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOriginal);
    try std.testing.expect(fake_completion_slot == &fakeCompletionOriginal);
    for (fake_keys[0..fake_keys_len]) |entry| try std.testing.expect(entry.widget == &fakeBoundWidget);
    for (saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell == null);
    }
}

test "a binding round trip puts the original commands back and leaves a macro or a nested keymap alone" {
    resetHookState();
    defer resetHookState();
    const s = loadFakePlugin();

    // Tab in the emacs map readline holds as a macro and Right arrow in the vi insertion map it holds as another keymap: neither is a command to put back, so the plugin skips both.
    var macro_binding: ?[*:0]const u8 = null;
    var keymap_binding: ?[*:0]const u8 = null;
    for (bindings) |binding| {
        if (std.mem.eql(u8, std.mem.span(binding.keyseq), "\t")) macro_binding = binding.keyseq;
        if (std.mem.eql(u8, std.mem.span(binding.keyseq), "\x1b[C")) keymap_binding = binding.keyseq;
    }
    const macro_keyseq = macro_binding orelse return error.TestExpectedBinding;
    const keymap_keyseq = keymap_binding orelse return error.TestExpectedBinding;
    fakeKey(macro_keyseq, fake_emacs_map).kind = keymap_ismacr;
    fakeKey(keymap_keyseq, fake_vi_map).kind = keymap_iskmap;

    // The second install stands for a prep that repeats: it leaves the recorded commands where the outermost install put them.
    installKeyBindings(s);
    installKeyBindings(s);

    for (bindingMaps(s), 0..) |map, map_index| {
        for (bindings, 0..) |binding, i| {
            const entry = fakeKey(binding.keyseq, map);
            const skipped = (map == fake_emacs_map and binding.keyseq == macro_keyseq) or (map == fake_vi_map and binding.keyseq == keymap_keyseq);
            if (skipped) {
                try std.testing.expect(entry.widget == &fakeBoundWidget);
                try std.testing.expect(saved_bindings[map_index][i] == null);
                continue;
            }
            try std.testing.expect(entry.widget == binding.widget);
            try std.testing.expect(saved_bindings[map_index][i].? == &fakeBoundWidget);
        }
    }

    restoreKeyBindings(s);
    for (fake_keys[0..fake_keys_len]) |entry| try std.testing.expect(entry.widget == &fakeBoundWidget);
    for (saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell == null);
    }
}

test "a key with no ghost runs the command the plugin displaced over readline's default" {
    resetHookState();
    defer resetHookState();
    const s = loadFakePlugin();
    var executing_keymap: Keymap = fake_emacs_map;
    s.executing_keymap = &executing_keymap;
    s.forward_char = &fakeBoundWidget;
    s.end_of_line = &fakeBoundWidget;
    s.complete = &fakeBoundWidget;
    s.newline = &fakeBoundWidget;
    fake_fallbacks = 0;
    ghost_painted = false;
    prep_depth = 1;
    defer prep_depth = 0;

    // With nothing captured for Right arrow the key runs readline's own command, `fakeBoundWidget`, which returns 0.
    try std.testing.expectEqual(@as(c_int, 0), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 0), fake_fallbacks);

    // A command the plugin displaced on Right arrow in the emacs map is the one the key runs instead.
    saved_bindings[0][0] = &fakeFallback;
    try std.testing.expectEqual(@as(c_int, 42), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);

    // The matching key in the vi insertion map carries its own displaced command, so a key readline is executing there runs that one rather than the emacs map's.
    saved_bindings[1][0] = &fakeBoundWidget;
    executing_keymap = fake_vi_map;
    try std.testing.expectEqual(@as(c_int, 0), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);

    saved_bindings[1][0] = &fakeFallback;
    try std.testing.expectEqual(@as(c_int, 42), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 2), fake_fallbacks);

    // Enter runs the command its own key displaced as well, so a binding of the user's on either newline sequence survives the plugin.
    executing_keymap = fake_emacs_map;
    saved_bindings[0][5] = &fakeFallback;
    try std.testing.expectEqual(@as(c_int, 42), submitLine(1, 'm'));
    try std.testing.expectEqual(@as(usize, 3), fake_fallbacks);
}

test "a readline slot another party has written over is left alone and the restore reports it" {
    resetHookState();
    defer resetHookState();

    // The normal path: the plugin's own hooks are still installed, so every slot goes back and the restore reports nothing.
    const s = loadFakePlugin();
    fake_prep_slot(0);
    try std.testing.expect(!restoreTermHooks(s));
    try std.testing.expect(fake_prep_slot == &fakePrepOriginal);
    try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOriginal);
    try std.testing.expect(fake_completion_slot == &fakeCompletionOriginal);

    // A redisplay hook written over the plugin's stays where that party put it, and the restore reports that the plugin's hook is still reachable from it.
    resetHookState();
    const redisplay_syms = loadFakePlugin();
    fake_prep_slot(0);
    fake_redisplay_slot = &fakeRedisplayOther;
    try std.testing.expect(restoreTermHooks(redisplay_syms));
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOther);
    try std.testing.expect(fake_prep_slot == &fakePrepOriginal);

    // The same for a prep hook written over the plugin's.
    resetHookState();
    const prep_syms = loadFakePlugin();
    fake_prep_slot(0);
    fake_prep_slot = &fakePrepOther;
    try std.testing.expect(restoreTermHooks(prep_syms));
    try std.testing.expect(fake_prep_slot == &fakePrepOther);
    try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);

    // And for a completion hook written over the plugin's.
    resetHookState();
    const completion_syms = loadFakePlugin();
    fake_prep_slot(0);
    fake_completion_slot = &fakeCompletionOther;
    try std.testing.expect(restoreTermHooks(completion_syms));
    try std.testing.expect(fake_completion_slot == &fakeCompletionOther);

    // The same overwrite seen by the deprep of a session that then ends: the deprep forgets the pointers it saved and has nobody to tell, so the record it leaves is what makes the later unload warn instead of unloading under a wrapper that still calls into the library.
    resetHookState();
    _ = loadFakePlugin();
    fake_prep_slot(0);
    fake_redisplay_slot = &fakeRedisplayOther;
    fake_deprep_slot();
    try std.testing.expectEqual(@as(usize, 0), prep_depth);
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOther);
    try std.testing.expect(saved_redisplay == null);
    var unload_name = "fzhist_hint".*;
    fzhist_hint_builtin_unload(&unload_name);
    try std.testing.expect(hook_written_over);
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOther);
    try std.testing.expect(fake_prep_slot == &fakePrepOriginal);
    try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);
}

test "the redisplay hook leaves the ghost alone while readline runs it from a signal handler" {
    resetHookState();
    defer resetHookState();
    const s = loadFakePlugin();
    var state: c_ulong = 0;
    var point: c_int = 0;
    var end: c_int = 0;
    var buffer: ?[*:0]u8 = null;
    var outstream: ?*anyopaque = null;
    s.readline_state = &state;
    s.point = &point;
    s.end = &end;
    s.line_buffer = &buffer;
    s.outstream = &outstream;

    fake_prep_slot(0);
    try std.testing.expect(fake_redisplay_slot == &ourRedisplay);

    // Readline calls the hook from its signal handler on a resize: only readline's own redraw runs, and the ghost record and scratch buffer stay untouched.
    @memset(&ghost_buf, 'a');
    ghost_painted = true;
    state = rl_state_sighandler;
    fake_redisplay_slot();
    try std.testing.expectEqual(@as(usize, 1), fake_redisplay_calls);
    try std.testing.expect(ghost_painted);
    try std.testing.expectEqual(@as(u8, 'a'), ghost_buf[0]);

    // The normal redisplay erases the ghost and clears the scratch buffer before readline redraws.
    state = 0;
    fake_redisplay_slot();
    try std.testing.expectEqual(@as(usize, 2), fake_redisplay_calls);
    try std.testing.expect(!ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), ghost_buf[0]);
}

test "the ghost scratch buffer holds no history text once the hint is off the row" {
    resetHookState();
    defer resetHookState();
    const s = loadFakePlugin();
    var outstream: ?*anyopaque = null;
    s.outstream = &outstream;

    const zeros: [ghost_buf.len]u8 = @splat(0);

    // A session that ends while a hint is still on the row clears the buffer as it restores the hooks.
    @memset(&ghost_buf, 'a');
    ghost_painted = true;
    prep_depth = 1;
    try std.testing.expect(!restoreTermHooks(s));
    try std.testing.expect(!ghost_painted);
    try std.testing.expectEqualSlices(u8, &zeros, &ghost_buf);

    // Erasing the hint off the row clears it as well.
    @memset(&ghost_buf, 'a');
    ghost_painted = true;
    prep_depth = 1;
    eraseGhost(s);
    try std.testing.expect(!ghost_painted);
    try std.testing.expectEqualSlices(u8, &zeros, &ghost_buf);
    prep_depth = 0;
}
