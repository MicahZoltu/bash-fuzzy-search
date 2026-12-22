//! The bash-history-autocomplete hint plugin, a bash loadable builtin that draws the rest of the newest matching history line in dim text at the prompt and provides the `delete` subcommand that deletes every history entry whose text matches the text it is given byte for byte.
//!
//! It assumes Linux on LP64 with glibc 2.34 or newer, where `dlsym` lives in libc and needs no `libdl`, and bash 5.2 or 5.3 with readline 8.2 or 8.3, whose LP64 C struct layouts it mirrors by hand in `WordDesc`, `WordList`, `Builtin` and `HistEntry`; only readline's version is checked at load, so the bash-side layouts are assumed.
//! A load under a readline whose `rl_readline_version` reports anything other than 8.2 or 8.3 fails, naming the version it found, and a load also fails, naming the symbol, when the shell exports no address for any symbol in `Raw`: those include `remove_history`, `free_history_entry`, `where_history` and `history_set_pos`, which only the `delete` subcommand uses, so a shell whose readline does not export them loses the hint as well.
//! `rl_point`, `rl_end`, `rl_key_sequence_length` and `history_length` are read from readline's live state and checked as far as those values allow: `currentLine` returns null when `point <= 0` or `end < point`, `guards` clamps both non-negative, `keyFallback` reads the key sequence readline reports only when its length matches the binding's, and the history walk stops at the array's null entry as well as at `history_length`, so a desynced length cannot walk past the terminator.
//! What stays taken on trust, none of which a check inside the process can verify:
//! - That readline's `remove_history`, `free_history_entry`, `where_history` and `history_set_pos` act on the list `history_list` reports and on the position readline keeps for it, and that calling them from a builtin, including from inside a `bind -x` widget while readline is mid-dispatch, is safe because bash's own `history -d` makes the same calls.
//! - That `history_length` agrees with that list at the instant of the call and that every entry's `line` is a NUL-terminated string, so a comparison that reads no further than the byte after the text it looks for stays inside the entry.
//! - That `rl_line_buffer` holds the `rl_point` bytes readline reports there and `rl_executing_keyseq` holds the `rl_key_sequence_length` bytes it reports.

const std = @import("std");

comptime {
    if (@import("builtin").os.tag != .linux) @compileError("bash_history_autocomplete only builds for Linux: it mirrors the Linux bash and readline LP64 ABI and loads as a Linux shared object");
    if (@sizeOf(usize) != 8) @compileError("bash_history_autocomplete only builds for 64-bit targets: it mirrors the LP64 Linux bash and readline ABI");
}

// The plugin's whole libc surface, so an auditor reads every libc entry point in one place.
// `writeStderr` reads `std.posix.errno` as well, which consults libc's `errno` only because `build.zig` links libc, so the plugin's dependence on libc outlives these declarations.

/// `void *dlsym (void *handle, const char *name)`: resolves a readline symbol out of the shell that loaded the plugin, so the library links no readline symbol and every readline address arrives by name at load time.
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

/// `size_t fwrite (const void *, size_t, size_t, FILE *)`: writing the hint through readline's own stream keeps it in the same buffered order as readline's redisplay.
extern "c" fn fwrite(ptr: [*]const u8, size: usize, count: usize, stream: *anyopaque) usize;

/// `int fflush (FILE *)`, so the hint reaches the terminal before readline waits for the next key.
extern "c" fn fflush(stream: *anyopaque) c_int;

/// `char *getenv (const char *)`, read on every redisplay so the hint follows a `TERM` the shell changed.
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// A word the bash parser hands to a builtin: the text plus the parser's `W_*` flags.
/// The text is mirrored as an optional pointer, the same size and layout as bash's `char *word`: bash's parser never hands over a null one, and the guard in `builtinDispatch` keeps a node that did from crashing the user's shell.
const WordDesc = extern struct {
    word: ?[*:0]u8,
    flags: c_int,
};

/// One node of the argument chain bash hands a builtin; `word` is optional for the same reason `WordDesc.word` is.
const WordList = extern struct {
    next: ?*WordList,
    word: ?*WordDesc,
};

/// The descriptor bash looks up as `bash_history_autocomplete_struct` after `dlopen`. Bash rewrites `flags` and `handle` as it enables and disables the builtin, so the exported instance must stay in writable data.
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

const VoidFn = *const fn () callconv(.c) void;

const IntFn = *const fn (c_int) callconv(.c) void;

/// `rl_command_func_t`, the shape of every readline widget the plugin binds or calls.
const CommandFn = *const fn (c_int, c_int) callconv(.c) c_int;

/// A readline keymap. The plugin only compares one keymap with another and hands one back to readline, so the address is all it keeps.
/// `emacs_standard_keymap`, `vi_insertion_keymap` and `vi_movement_keymap` are `KEYMAP_ENTRY_ARRAY` objects, so the address `dlsym` returns for each is the keymap itself, while `_rl_keymap` is a `Keymap` pointer variable, so its address is dereferenced.
const Keymap = *const anyopaque;

const ScreenSizeFn = *const fn (*c_int, *c_int) callconv(.c) void;

/// `history_list ()`, which returns a null-terminated array of entries, or null when the history list is empty.
const HistoryListFn = *const fn () callconv(.c) ?[*]?*HistEntry;

/// `remove_history (int which)`: removes one entry by index, shifts the later entries down by one, decrements `history_length` and hands the removed entry back unfreed.
const RemoveHistoryFn = *const fn (c_int) callconv(.c) ?*HistEntry;

/// `histdata_t free_history_entry (HIST_ENTRY *)`: frees an entry `remove_history` handed back, as bash's own `history -d` does with the entry it removes. Readline declares the result as `histdata_t`, which is `void *` rather than an entry pointer, and the plugin discards it.
const FreeHistoryEntryFn = *const fn (*HistEntry) callconv(.c) ?*anyopaque;

/// `int where_history (void)`: readline's current position in the history list, which equals `history_length` at a prompt that is not browsing history.
const WhereHistoryFn = *const fn () callconv(.c) c_int;

/// `int history_set_pos (int pos)`: moves readline's position in the history list, and returns 0 without moving it when the position lies outside the list.
const HistorySetPosFn = *const fn (c_int) callconv(.c) c_int;

const BindKeyseqFn = *const fn ([*:0]const u8, CommandFn, Keymap) callconv(.c) c_int;

/// `rl_function_of_keyseq (const char *keyseq, Keymap map, int *type)`: the command a key sequence runs, and through `type` whether the entry holds a command at all.
const FunctionOfKeyseqFn = *const fn ([*:0]const u8, Keymap, ?*c_int) callconv(.c) ?CommandFn;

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
    remove_history: *anyopaque,
    free_history_entry: *anyopaque,
    where_history: *anyopaque,
    history_set_pos: *anyopaque,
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

/// The same symbols once they carry the types readline declares them with: a field named after a readline variable points at that variable, so the plugin reads and writes the live value, and a field named after a readline function holds a callable address. The three keymap fields hold the keymap itself rather than a pointer to it, as `Keymap` describes.
const Syms = struct {
    redisplay_function: *VoidFn,
    prep_term_function: *IntFn,
    deprep_term_function: *VoidFn,
    readline_state: *c_ulong,
    last_c_pos: *c_int,
    get_screen_size: ScreenSizeFn,
    history_list: HistoryListFn,
    history_length: *c_int,
    remove_history: RemoveHistoryFn,
    free_history_entry: FreeHistoryEntryFn,
    where_history: WhereHistoryFn,
    history_set_pos: HistorySetPosFn,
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
    last_func: *?CommandFn,
    keymap: *Keymap,
    executing_keyseq: *?[*]const u8,
    key_sequence_length: *c_int,
    attempted_completion_function: *?AttemptedCompletionFn,
    horizontal_scroll_mode: *c_int,
    emacs_standard_keymap: Keymap,
    vi_insertion_keymap: Keymap,
    vi_movement_keymap: Keymap,
    readline_version: *c_int,
};

/// The readline range this file mirrors, as `rl_readline_version` reports it: readline encodes 8.2 as `0x0802` and 8.3 as `0x0803`, the two releases the mirrors were copied from together. A load accepts the shell's value only inside this range and refuses any other readline (8.1 or older, 8.4, a newer major, or an unknown value), naming the version it found, so the readline layouts above and the `RL_STATE_*` bits that follow meet only a readline the mirrors were checked against.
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

/// Only printable ASCII is hinted: a control byte or a multi-byte character would need display-width accounting the hint does not do, so it is left out of both the typed line and the candidates.
/// This is deliberately stricter than `src/main.zig`'s `sanitize`/`displayWidth` policy, which neutralises control bytes and measures wide characters so the picker can show them: the hint paints inside the shell's own line, where it can afford neither, so the two files keep one policy each and share no module.
fn classifyLine(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c > 0x7e) return false;
    }
    return true;
}

/// The tail `cand` adds to `line`, or null unless `cand` is strictly longer than `line` and starts with it.
fn ghostSuffix(line: []const u8, cand: [:0]const u8) ?[:0]const u8 {
    if (cand.len <= line.len) return null;
    if (!std.mem.startsWith(u8, cand, line)) return null;
    return cand[line.len..];
}

/// The escape vocabulary the hint draws with: `ghost_open` saves the cursor and dims, `ghost_close` restores the attribute and returns the cursor to the start of the hint, and `seq_erase` erases a hint the previous redisplay left from the cursor to the end of the row.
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

/// The readline state that decides whether a hint may be drawn, copied into a plain value so the guard table is testable without readline.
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

/// Whether the prompt is in a state a hint can be drawn in: the point sits at the end of a non-empty printable line, readline is idle, the outermost readline session is the one asking, and the terminal is one the hint measures correctly.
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

/// The line of a history entry over the first `limit` bytes of it, or null when no sentinel lies inside those bytes, so a hint never reads further into an entry than the bytes it could draw from and a matcher never reads further than the byte that decides its comparison.
fn boundedLine(text: [*:0]const u8, limit: usize) ?[:0]const u8 {
    for (0..limit) |n| {
        if (text[n] == 0) return text[0..n :0];
    }
    return null;
}

/// Walks `entries` as `history_list` stores them, oldest first, backwards so the newest entry that starts with `line` and is longer supplies the hint; a null entry ends the walk, and an entry readline holds without a line is skipped.
/// A candidate is rejected on its length and prefix before `classifyLine` looks at a byte of it, so a keystroke that matches nothing classifies nothing, and the entry is read no further than `line.len + ghost_max_bytes + 1` bytes, the longest suffix a hint can draw plus its sentinel; an entry with no sentinel inside those bytes is passed over, so history holds no hint for it.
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

/// The readline command a widget runs when no hint is on the row and the plugin captured no command for the key it took over, named rather than addressed so the binding table holds no readline address.
const ReadlineDefault = enum {
    forward_char,
    end_of_line,
    complete,
    newline,
};

const Binding = struct {
    keyseq: [*:0]const u8,
    widget: CommandFn,
    default: ReadlineDefault,
};

/// The key sequences the widgets go on. Every sequence keeps the command it held before the plugin took it over while no hint is on the row, so binding them adds nothing but the accept.
const bindings = [_]Binding{
    .{ .keyseq = "\x1b[C", .widget = &acceptForwardChar, .default = .forward_char }, // Right arrow.
    .{ .keyseq = "\x1bOC", .widget = &acceptForwardChar, .default = .forward_char }, // Right arrow in application cursor mode.
    .{ .keyseq = "\x1b[F", .widget = &acceptEndOfLine, .default = .end_of_line }, // End.
    .{ .keyseq = "\x1bOF", .widget = &acceptEndOfLine, .default = .end_of_line }, // End in application cursor mode.
    .{ .keyseq = "\t", .widget = &acceptComplete, .default = .complete }, // Tab (`\C-i`).
    .{ .keyseq = "\r", .widget = &submitLine, .default = .newline }, // Enter (`\C-m`).
    .{ .keyseq = "\n", .widget = &submitLine, .default = .newline }, // Line feed (`\C-j`).
};

/// The number of keymaps the widgets go into: `bindingMaps` returns exactly this many, and `saved_bindings` holds one row per map, so a keymap added to either without the other does not compile.
const keymap_count = 2;

/// The emacs map for the default editing mode and vi's insertion map, so a vi-mode line accepts a hint the same way.
fn bindingMaps(s: *const Syms) [keymap_count]Keymap {
    return .{ s.emacs_standard_keymap, s.vi_insertion_keymap };
}

/// `ISFUNC` from `keymaps.h`: the keymap entry holds a command function rather than a macro or a keymap of its own.
const keymap_isfunc: c_int = 0;

/// The fail-closed initialiser `replaceBinding` hands `rl_function_of_keyseq` as its `type` argument: whatever readline does or does not write through it, a value left here is neither `ISFUNC` nor anything else the plugin may bind over, so the key is skipped rather than bound over an entry of unknown kind.
const keymap_kind_unknown: c_int = -1;

// The plugin's mutable global state. Each of these is shared by at least two of load, prep, deprep, unload and accept, and these invariants hold across all of them.
// `syms` holds the table a successful load resolved until the process exits, so a second load installs nothing twice and the widgets still have a table to read after an unload; a load whose readline version check fails clears it again, so a refused shell keeps no table, and the test-only `resetHookState` clears it between fixtures.
// `prep_depth` counts the readline sessions the prep wrapper is inside, so exactly one outermost prep installs the redisplay and completion hooks and the key bindings, and exactly one outermost deprep takes them out again.
// `term_hooked` with `original_prep` and `original_deprep`, `saved_redisplay`, `saved_completion` with `completion_hooked`, and `saved_bindings` record only what the plugin itself displaced: each is set only while the plugin holds that slot and cleared only once the outermost deprep or the unload has put it back, so no prep can record the plugin's own widget as its predecessor.
// A saved original slot that is null is a state these invariants forbid, and the wrappers read that slot before forwarding: with a null one they return early, so readline's own prep, deprep or redisplay is skipped rather than called through nothing.
// `hook_written_over` records that a slot the plugin installed into holds another function now: the deprep path observes that but has no one to report it to, so the record outlives the saved pointers it was seen with and the unload warns on it as well.
// `ghost_painted` is true while a hint of this plugin is on the row and false once it is erased, so a key that arrives with no hint leaves the line to readline.
// `last_tab_command` holds the command the Tab widget ran on the previous key, or null when that key accepted a hint or no Tab has run, so a repeated Tab knows which completion command readline would have seen twice.
// `ghost_buf` is scratch for one redisplay's escape sequence: it is zeroed when the hint leaves the row and when the session's hooks are restored, so no history text stays in the plugin's data once the hint is off screen.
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
var last_tab_command: ?CommandFn = null;

/// The longest suffix one redisplay draws, in bytes; only printable ASCII is hinted, so one byte is one column.
const ghost_max_bytes: usize = 512;
var ghost_buf: [ghost_max_bytes + ghost_open.len + ghost_close.len]u8 = undefined;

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

/// Writes the one line naming the symbol the shell does not export, so a failed `enable -f` says which readline symbol the plugin could not resolve.
fn reportMissing(name: []const u8) void {
    writeStderr("bash_history_autocomplete: missing readline symbol ");
    writeStderr(name);
    writeStderr("\n");
}

/// Names the readline version the shell exports, so a failed `enable -f` says which readline the plugin cannot work with.
fn reportUnsupportedVersion(found: c_int) void {
    var buf: [128]u8 = undefined;
    const low: u32 = @intCast(readline_version_min);
    const high: u32 = @intCast(readline_version_max);
    const line = std.fmt.bufPrint(&buf, "bash_history_autocomplete: shell readline is 0x{x:0>4}, but this plugin mirrors readline {d}.{d} through {d}.{d} (0x{x:0>4} through 0x{x:0>4})\n", .{ @as(u32, @bitCast(found)), low >> 8, low & 0xff, high >> 8, high & 0xff, low, high }) catch return;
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
        .remove_history = resolved(RemoveHistoryFn, raw.remove_history),
        .free_history_entry = resolved(FreeHistoryEntryFn, raw.free_history_entry),
        .where_history = resolved(WhereHistoryFn, raw.where_history),
        .history_set_pos = resolved(HistorySetPosFn, raw.history_set_pos),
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
        .last_func = resolved(*?CommandFn, raw.rl_last_func),
        .keymap = resolved(*Keymap, raw._rl_keymap),
        .executing_keyseq = resolved(*?[*]const u8, raw.rl_executing_keyseq),
        .key_sequence_length = resolved(*c_int, raw.rl_key_sequence_length),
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

/// The key sequence readline is executing, or null when readline reports none or reports a negative length.
fn executingKeyseq(s: *const Syms) ?[]const u8 {
    const length = s.key_sequence_length.*;
    if (length <= 0) return null;
    const bytes = s.executing_keyseq.* orelse return null;
    return bytes[0..@intCast(length)];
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
        .vi_movement_keymap = s.keymap.* == s.vi_movement_keymap,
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

/// The highest index in `entries` whose entry text matches `text` byte for byte, or null when none does; an entry whose `line` is null is skipped, and a null entry ends the walk as in `historyEntries`. The comparison is case-sensitive with no trimming and no pattern matching, so an entry differing in any byte stays. `text` must be non-empty, a precondition `deleteHistoryText` meets by returning before it calls this function, since an empty `text` would match an entry whose stored text is empty.
/// Each entry is read at most `text.len + 1` bytes: `boundedLine` looks for the sentinel inside those bytes, so an entry longer than `text` is passed over without reading on and an entry shorter than it yields a shorter slice that cannot compare equal.
fn lastMatchingIndex(entries: []const ?*HistEntry, text: []const u8) ?usize {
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

/// Deletes every history entry whose text matches `text` byte for byte and returns how many were removed, touching no file; the shell's `history -w` writes the shortened list to `$HISTFILE`. `text` must be non-empty, which the builtin's dispatcher enforces and this function returns early on without reading the list, so no entry whose stored text is empty can be deleted.
/// The text arrives as the history line as bash stores it, which `src/main.zig`'s `finishChoice` carries out of the picker, and it matches byte for byte with no adjustment either side, so the entry the user selected is the entry that goes; a command spanning several lines of `history` output is one stored entry, so the text of one of its rows matches no entry on its own.
/// The builtin returns 1 when this function deletes nothing, whether no entry stores the text or the removal did not shorten the list, the safe direction, and returns 2 for a usage error before this function runs.
/// Every index is computed against the list as it stands, re-read from `history_list` and `history_length` on each pass, so no index outlives the list it was computed from. The returned count is the number of passes that shortened the list, and the entry `remove_history` hands back is freed only once its removal has been seen to shorten the list, so an entry handed back without a shortening stays unfreed because the list may still hold it.
/// Each removal that shortened the list also moves readline's history position back inside the shorter list through `clampHistoryPos`, as bash's own `history -d` does, so the position a prompt stands at keeps pointing at the end of the list.
fn deleteHistoryText(s: *const Syms, text: []const u8) usize {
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

/// Moves readline's history position back inside the shortened list: `remove_history` decrements `history_length` and leaves readline's position where it was, so a position that sat at the end of the list ends up one past the last entry, and readline's next Up rings the bell before it recalls anything. This is the adjustment bash's own `history -d` makes after each removal, and like that one it moves the position only when it has left the list, so a user browsing history keeps the entry they stand on.
fn clampHistoryPos(s: *const Syms) void {
    if (s.where_history() > s.history_length.*) _ = s.history_set_pos(s.history_length.*);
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

/// Zeroes the buffer the last hint was drawn into; `std.crypto.secureZero` zeroes through a `volatile` slice, so no later redisplay can optimise the clear away.
fn clearGhostBuf() void {
    std.crypto.secureZero(u8, &ghost_buf);
}

/// Erases the hint the previous redisplay painted, from the cursor that `ghost_close` left at the start of the hint text to the end of the row, and clears the buffer the hint was drawn into. A nested readline session never owns the row the hint was painted on, so it leaves the record for the outermost session.
fn eraseGhost(s: *const Syms) void {
    if (!ghost_painted or prep_depth != 1) return;
    ghost_painted = false;
    clearGhostBuf();
    writeOut(s, seq_erase);
}

/// Paints the hint when the guards allow one, history has a match and the columns left on the row can hold part of it; the columns are counted from `_rl_last_c_pos`, the column readline has just left the cursor in.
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

/// The hint a widget accepts: the suffix the line as it stands now extends to, or null when no hint is on the row.
/// It is recomputed from the buffer and the guard table rather than trusted from the bytes painted last, so a key that arrives while the row holds a hint still accepts only what history matches and the guards allow.
fn visibleGhost(s: *const Syms, term_dumb: bool) ?[:0]const u8 {
    if (!ghost_painted) return null;
    const line = currentLine(s) orelse return null;
    if (!ghostAllowed(guards(s, line, term_dumb, prep_depth))) return null;
    return historyGhost(s, line);
}

/// The command a key runs when no hint is on the row: the one `installKeyBindings` displaced for the key sequence readline executed, in the keymap readline is executing.
/// The key sequence decides rather than the widget the two aliases of a key share, so a binding the user put on one of them alone survives the plugin, and a key the plugin captured no command for gets readline's own.
/// The keymap is `_rl_keymap`, the base keymap readline dispatches a key sequence from; `rl_executing_keymap` would not do, since for a multi-key sequence such as `\x1b[F` it holds the last submap instead of the emacs map or vi insertion map the plugin bound the sequence in.
/// With no executed key sequence, or one that matches no binding the plugin took over, the answer is readline's own default.
fn keyFallback(s: *const Syms, default: ReadlineDefault) CommandFn {
    if (executingKeyseq(s)) |executing| {
        const map = s.keymap.*;
        for (bindingMaps(s), 0..) |bound_map, map_index| {
            if (map != bound_map) continue;
            for (bindings, 0..) |binding, i| {
                if (!std.mem.eql(u8, executing, std.mem.span(binding.keyseq))) continue;
                if (saved_bindings[map_index][i]) |displaced| return displaced;
            }
        }
    }
    return switch (default) {
        .forward_char => s.forward_char,
        .end_of_line => s.end_of_line,
        .complete => s.complete,
        .newline => s.newline,
    };
}

/// What a widget did with its key: `accepted` is true when the hint on the row went into the line and `status` is what that insert returned, and false when no hint was on the row, where `status` is what the fallback command returned.
const Outcome = struct {
    accepted: bool,
    status: c_int,
};

/// Accepts the hint on the row: the dim text comes off the row, the rest of the matched history entry goes into the line at the point, and the point ends at the end of the line, which is the whole entry because a hint is only drawn at the end of the line.
/// With no hint on the row `fallback` runs, so the key keeps the command it held before the plugin took it over.
fn acceptOr(s: *const Syms, fallback: CommandFn, count: c_int, key: c_int, term_dumb: bool) Outcome {
    const suffix = visibleGhost(s, term_dumb) orelse return .{ .accepted = false, .status = fallback(count, key) };
    eraseGhost(s);
    const status = s.insert_text(suffix);
    s.point.* = s.end.*;
    return .{ .accepted = true, .status = status };
}

/// Right arrow: the fallback moves the point one character right.
fn acceptForwardChar(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    return acceptOr(s, keyFallback(s, .forward_char), count, key, terminalDumb()).status;
}

/// End: the fallback moves the point to the end of the line.
fn acceptEndOfLine(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    return acceptOr(s, keyFallback(s, .end_of_line), count, key, terminalDumb()).status;
}

/// Tab: the fallback completes, so completion keeps working on a line with no hint.
/// Readline recognises a second consecutive completion attempt by comparing `rl_last_func` with the completion command, and it records the command it dispatched in `rl_last_func` once that command returns, so a Tab that runs the completion command through this widget leaves the widget itself in the slot and never matches.
/// A Tab whose predecessor was this same widget running the same fallback therefore puts that fallback back in `rl_last_func` before calling it, which is the value the completion command would have found had Tab stayed bound to it; a first Tab, a Tab after any other command and a Tab that accepted a hint all leave the slot alone, so the first attempt stays a first attempt.
fn acceptComplete(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    const fallback = keyFallback(s, .complete);
    // The write lands before `acceptOr` runs, so a Tab that accepts a hint instead leaves a completion command in the slot; that reaches nothing, because readline writes the command it dispatches into `rl_last_func` on the next key and an accept clears `last_tab_command`, so no later Tab reads the value.
    if (s.last_func.* == &acceptComplete and last_tab_command == fallback) s.last_func.* = fallback;
    const outcome = acceptOr(s, fallback, count, key, terminalDumb());
    last_tab_command = if (outcome.accepted) null else fallback;
    return outcome.status;
}

/// Enter: clears the hint off the row before readline submits, so the dim text is not left behind on the command line, and never accepts: the line runs as typed.
fn submitLine(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    eraseGhost(s);
    return keyFallback(s, .newline)(count, key);
}

/// Binds `binding.widget` over `binding.keyseq` in `map` and returns the command that was there.
/// A key sequence readline holds as a macro or as another keymap has no command to fall back to, and one readline has not bound has nothing to restore, so both are left as readline has them.
fn replaceBinding(s: *const Syms, map: Keymap, binding: Binding) ?CommandFn {
    var kind: c_int = keymap_kind_unknown;
    const previous = s.function_of_keyseq(binding.keyseq, map, &kind) orelse return null;
    if (kind != keymap_isfunc) return null;
    if (s.bind_keyseq_in_map(binding.keyseq, binding.widget, map) != 0) return null;
    return previous;
}

/// A binding the plugin already holds is left alone, so a prep that repeats cannot record the plugin's own widget as its predecessor.
fn installKeyBindings(s: *const Syms) void {
    for (bindingMaps(s), 0..) |map, map_index| {
        for (bindings, 0..) |binding, i| {
            if (saved_bindings[map_index][i] != null) continue;
            saved_bindings[map_index][i] = replaceBinding(s, map, binding);
        }
    }
}

/// Puts back the command the plugin displaced for a key it still holds, and leaves alone a key that holds some other command now, such as a `bind` of the user's made while the plugin held the key.
/// The record of what the plugin displaced is cleared either way, so the next prompt binds the widget over the key again and records the command the key holds then, the user's included, as the command the widget runs while no hint is on the row: that is what keeps a `bind 'TAB: menu-complete'` made while the plugin holds Tab cycling its matches.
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

/// `rl_redisplay_function` while the plugin owns the redisplay: erase the hint the previous redisplay painted, let readline draw the line and place the cursor, then paint the hint for the line as it now stands.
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

/// `rl_deprep_term_function`: readline is giving the terminal back. The outermost deprep erases a hint that is still on the row while readline still owns the terminal and the cursor is where readline left it, which is the hint's own first column on the paths that end the session without a redisplay or a press of the plugin's Enter key, such as a SIGINT; then it puts back the key bindings and the pointers the outermost prep displaced and forgets the hint, since nothing of the redisplay that painted it runs again.
fn ourDeprep() callconv(.c) void {
    const s = if (syms) |*v| v else return;
    const original = original_deprep orelse return;
    if (prep_depth == 1) eraseGhost(s);
    if (prep_depth > 0) prep_depth -= 1;
    original();
    if (prep_depth == 0) _ = restoreSessionHooks(s);
}

/// `rl_attempted_completion_function` while the plugin owns the completion hook: a completion listing is about to be written, so the hint row is cleared before the shell's own completion function runs. Returns what the shell's own completion function returns, or null when the shell installed none, which tells readline to use its own default filename completion.
fn ourAttemptedCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    const s = if (syms) |*v| v else return null;
    eraseGhost(s);
    const original = saved_completion orelse return null;
    return original(text, start, end);
}

/// Restores the redisplay and completion pointers and the key bindings the outermost prep replaced and forgets the hint, so readline's own redisplay, completion function and key commands are back in those slots; the prep and deprep wrappers stay installed here, and `restoreTermHooks` is what takes them out on unload.
/// The hint record is cleared without erasing the row: the erase belongs to `ourDeprep`, which writes it before readline gives the terminal back, so this path writes nothing to a terminal the plugin no longer owns.
/// Returns whether a slot the plugin wrote into holds some other function now: the plugin's own hook is then still reachable from that function, so unloading the library would leave it calling into freed code. `bash_history_autocomplete_builtin_unload` reports that, and `hook_written_over` keeps the case for it when the deprep path, which has no one to report it to, saw it first.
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
    last_tab_command = null;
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

fn trapPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = msg;
    _ = first_trace_addr;
    @trap();
}

/// The plugin runs inside the user's shell, so a panic traps instead of letting `std.debug` write a stack trace and diagnostics into the user's live prompt; the shell process still dies.
/// A test build keeps the default handler, where a panic in the suite reports its message and trace instead of trapping with nothing to read.
pub const panic = if (@import("builtin").is_test) std.debug.FullPanic(std.debug.defaultPanic) else std.debug.FullPanic(trapPanic);

/// The one-line usage message for a `bash_history_autocomplete` invocation the builtin does not accept.
const usage_message = "bash_history_autocomplete: usage: bash_history_autocomplete delete <text>\n";

/// The notice the builtin writes when `delete` removed nothing, so a row whose text matches no stored history line, or a deletion that did not shorten the list, fails loud instead of looking like a successful deletion. It is a fixed string: it carries no address and none of the history text it was given.
const delete_no_match_note = "bash_history_autocomplete: delete removed no history entry, so your history is unchanged\n";

/// Writes `usage_message` to stderr and returns the status for a usage error, 2.
fn usageError() c_int {
    writeStderr(usage_message);
    return 2; // Bash's `EX_BADUSAGE`.
}

/// The `bash_history_autocomplete` builtin: with no arguments it succeeds and does nothing, since the hint is drawn by the redisplay hook; `delete <text>` deletes every history entry whose text matches `<text>` byte for byte, and writes `delete_no_match_note` to stderr when it deleted nothing; anything else prints the usage message and fails.
/// Bash hands a builtin only its argument words, with the builtin name left out of the `WordList`, so the first word is the subcommand; `enable -f` under bash 5.2.37 was observed to pass no list at all for a bare `bash_history_autocomplete` and `delete` as the first word for `bash_history_autocomplete delete 'echo one'`.
/// A node whose word is missing, which bash's parser never builds, takes the usage path rather than being dereferenced, so a malformed chain can neither crash the shell nor report a `delete` as successful.
fn builtinDispatch(list: ?*WordList) callconv(.c) c_int {
    const subcommand_node = list orelse return 0; // Bash's `EXECUTION_SUCCESS`.
    const subcommand_desc = subcommand_node.word orelse return usageError();
    const subcommand = subcommand_desc.word orelse return usageError();
    if (!std.mem.eql(u8, std.mem.span(subcommand), "delete")) return usageError();
    const text_word = subcommand_node.next orelse return usageError();
    if (text_word.next != null) return usageError();
    const text_desc = text_word.word orelse return usageError();
    const text_word_ptr = text_desc.word orelse return usageError();
    const text = std.mem.span(text_word_ptr);
    if (text.len == 0) return usageError();
    // Unreachable while the builtin is enabled: `bash_history_autocomplete_builtin_load` returns 0, so bash discards the builtin, when `syms` is null.
    const s = if (syms) |*v| v else return 1; // Bash's `EXECUTION_FAILURE`.
    if (deleteHistoryText(s, text) > 0) return 0; // Bash's `EXECUTION_SUCCESS`.
    writeStderr(delete_no_match_note);
    return 1; // Bash's `EXECUTION_FAILURE`.
}

const bash_history_autocomplete_long_doc = [_]?[*:0]const u8{
    "bash_history_autocomplete draws the rest of the newest matching history line in dim text at the prompt and returns 0 when run with no arguments.",
    "bash_history_autocomplete delete <text> deletes every history entry whose text matches <text> byte for byte from the shell's in-memory history without writing any file, and returns 0 when it deleted at least one entry, 1 when it deleted nothing (either no entry matched or a removal did not shorten the list), and 2 for a usage error; when it deleted nothing it also writes a one-line notice to stderr saying so.",
    null,
};

export var bash_history_autocomplete_struct: Builtin = .{
    .name = "bash_history_autocomplete",
    .function = builtinDispatch,
    .flags = 0x01, // `BUILTIN_ENABLED`.
    .long_doc = &bash_history_autocomplete_long_doc,
    .short_doc = "Draw the rest of the newest matching history line in dim text at the prompt",
    .handle = null,
};

/// Bash calls this after `dlopen`; a non-zero return means the builtin is ready to use, and zero makes `enable` report a load failure. A shell whose readline falls outside the 8.2 to 8.3 range this file mirrors fails the load, naming the version it found, before the plugin has touched any readline state; otherwise the wrappers go in once, and the redisplay hook and the widget bindings are installed at the next prompt readline preps, so a second load finds them already in place.
export fn bash_history_autocomplete_builtin_load(name: [*:0]u8) c_int {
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
const unload_unsafe_note = "bash_history_autocomplete: a readline hook this plugin installed has since been replaced, so the replacement still calls into this library once it is unloaded; exit this shell instead of unloading the plugin\n";

/// Bash calls this on `enable -d`; the ABI has no status return. Every readline slot the plugin replaced is put back, so the shell keeps a usable prompt after the plugin leaves.
/// A slot another party has written over since cannot be put back, and the shell's `dlclose` cannot be taken back once it runs, so the unload leaves that slot as it is and says so on stderr, whether the overwrite was seen now or recorded by an earlier deprep.
export fn bash_history_autocomplete_builtin_unload(name: [*:0]u8) void {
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

test "the hint sequence dims the clipped suffix between a cursor save and restore" {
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
    var keymap: Keymap = @ptrFromInt(0x1000);

    var s = zeroedSyms();
    s.readline_state = &state;
    s.point = &point;
    s.end = &end;
    s.done = &done;
    s.keymap = &keymap;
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

    keymap = @ptrFromInt(0x2000);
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

test "a line an accepted hint extends can extend again from an older entry" {
    var oldest_text = "ls -la /tmp".*;
    var middle_text = "ls -la".*;
    var newest_text = "ls".*;
    var oldest = HistEntry{ .line = &oldest_text, .timestamp = null, .data = null };
    var middle = HistEntry{ .line = &middle_text, .timestamp = null, .data = null };
    var newest = HistEntry{ .line = &newest_text, .timestamp = null, .data = null };
    const entries = [_]?*HistEntry{ &oldest, &middle, &newest };

    // The newest entry that is longer than the typed line supplies the hint.
    const first = findHistoryGhost("ls", &entries).?;
    try std.testing.expectEqualStrings(" -la", first);

    // The line the accept inserts into is the typed line plus that suffix, and an older entry extending it supplies a hint again, so an accept key that runs twice takes both hints rather than completing.
    var extended: [16]u8 = undefined;
    const typed = "ls";
    @memcpy(extended[0..typed.len], typed);
    @memcpy(extended[typed.len..][0..first.len], first);
    try std.testing.expectEqualStrings("ls -la", extended[0 .. typed.len + first.len]);
    try std.testing.expectEqualStrings(" /tmp", findHistoryGhost(extended[0 .. typed.len + first.len], &entries).?);

    // The longest line of the three has nothing longer behind it, so the next accept key finds no hint and runs the command it displaced.
    try std.testing.expect(findHistoryGhost("ls -la /tmp", &entries) == null);
}

test "a history entry is read no further than the bytes a hint can draw from" {
    // A sentinel just past the bound is never reached, so the entry is passed over instead of scanned to its end: the suffix it holds is longer than a hint can draw.
    var too_long: [ghost_max_bytes + 3]u8 = @splat('a');
    too_long[ghost_max_bytes + 2] = 0;
    var too_long_entry = HistEntry{ .line = too_long[0 .. ghost_max_bytes + 2 :0], .timestamp = null, .data = null };
    const only_too_long = [_]?*HistEntry{&too_long_entry};
    try std.testing.expect(findHistoryGhost("a", &only_too_long) == null);

    // One byte shorter puts the sentinel inside the bound and the suffix is the longest one a hint draws.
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

/// The history array the deletion tests walk, oldest first with a null terminator, as `history_list` hands it back.
var fake_delete_history: [8]?*HistEntry = @splat(null);

/// The fake `history_length` the deletion tests' `Syms` points at; the fake `remove_history` updates it as readline updates the real one.
var fake_delete_length: c_int = 0;

/// Stands in for `history_list` in the deletion tests.
fn fakeDeleteHistoryList() callconv(.c) ?[*]?*HistEntry {
    return &fake_delete_history;
}

/// Stands in for a `history_list` that hands back no array at all, as a shell with no history list does.
fn fakeAbsentHistoryList() callconv(.c) ?[*]?*HistEntry {
    return null;
}

/// The indices the fake `remove_history` functions were given, in call order, so a test can see that deletions run newest first; `fakeRemoveHistory` and `fakeAltRemoveHistory` both write into it.
var fake_removed_indices: [8]c_int = undefined;

/// How many of `fake_removed_indices` hold an index, so a test can see how many deletions were asked for.
var fake_removed_count: usize = 0;

/// Stands in for `remove_history`: it records the index, shifts the entries after it down by one, decrements the fake `history_length`, null-terminates the shortened array and returns the removed entry unfreed, as readline does.
fn fakeRemoveHistory(which: c_int) callconv(.c) ?*HistEntry {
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
fn fakeRemoveHistoryNull(which: c_int) callconv(.c) ?*HistEntry {
    _ = which;
    fake_remove_null_calls += 1;
    return null;
}

/// Stands in for a `remove_history` that shortens the list but returns no entry: it removes and counts the entry as readline does, then hands back null, so a deletion loop that stopped on a null return would end without counting the removal that pass made.
fn fakeRemoveHistoryNullAfterShorten(which: c_int) callconv(.c) ?*HistEntry {
    _ = fakeRemoveHistory(which);
    return null;
}

/// Counts the calls `fakeRemoveHistoryStuck` received, so a test can see the deletion loop stopped after one pass.
var fake_remove_stuck_calls: usize = 0;

/// The entry the stuck `remove_history` fixture hands back on every call, which a test sets to an entry its list still holds so a free of it would show in `fake_freed_count`.
var fake_remove_stuck_entry: ?*HistEntry = null;

/// Stands in for a `remove_history` that hands an entry back without shortening the list: it counts its calls and returns the same entry every time, so a deletion loop that rested on `remove_history` alone would run forever and free that entry on every pass.
fn fakeRemoveHistoryStuck(which: c_int) callconv(.c) ?*HistEntry {
    _ = which;
    fake_remove_stuck_calls += 1;
    return fake_remove_stuck_entry;
}

/// Counts the entries the fake `free_history_entry` was handed, so a test can see each removed entry freed once.
var fake_freed_count: usize = 0;

/// Stands in for `free_history_entry`: it counts the entry and returns null, since the plugin discards the `histdata_t` readline hands back.
fn fakeFreeHistoryEntry(entry: *HistEntry) callconv(.c) ?*anyopaque {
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
var fake_alt_array_a: [8]?*HistEntry = @splat(null);

/// The second of the two arrays the reallocating fake `history_list` hands out in turn, so a deletion loop that kept the pointer from the first call would read a list the next pass never handed it.
var fake_alt_array_b: [8]?*HistEntry = @splat(null);

/// The entries the reallocating fixture currently holds; its `remove_history` shifts this list, so an array handed out on an earlier pass keeps the entry a later removal took.
var fake_alt_entries: [8]?*HistEntry = @splat(null);

/// The fake `history_length` the reallocating fixture's `Syms` points at; the fake `remove_history` decrements it as readline decrements the real one.
var fake_alt_length: c_int = 0;

/// Which of the two arrays the next reallocating `history_list` call fills and hands back.
var fake_alt_next: usize = 0;

/// How many times the reallocating fake `history_list` was called, so a test can see it was re-read on every pass.
var fake_alt_list_calls: usize = 0;

/// Stands in for `history_list` in the reallocating test: it fills the next of two arrays from the current entries, terminates it at the current length and hands that array back, so every pass sees a different address and a fresh copy of the list.
fn fakeAltHistoryList() callconv(.c) ?[*]?*HistEntry {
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
fn fakeAltRemoveHistory(which: c_int) callconv(.c) ?*HistEntry {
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
var fake_reset_entries: [2]HistEntry = undefined;

/// Resets the deletion fixture to two identical copies of `echo one` and clears its call records, so a deletion-loop test starts with a list that has two matching entries.
fn resetDeleteFixture() void {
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

/// A `Syms` whose history fields point at the deletion fixture, so a test drives `deleteHistoryText` without readline.
fn deletionSyms() Syms {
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
    var blank = HistEntry{ .line = null, .timestamp = null, .data = null };
    var one = HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var again = HistEntry{ .line = &again_text, .timestamp = null, .data = null };
    var upper = HistEntry{ .line = &upper_text, .timestamp = null, .data = null };
    var longer = HistEntry{ .line = &longer_text, .timestamp = null, .data = null };
    var shorter = HistEntry{ .line = &shorter_text, .timestamp = null, .data = null };
    var other = HistEntry{ .line = &other_text, .timestamp = null, .data = null };

    // The newest identical entry wins over the older copy.
    const copies = [_]?*HistEntry{ &one, &again };
    try std.testing.expectEqual(@as(?usize, 1), lastMatchingIndex(&copies, "echo one"));

    // A null line is skipped, so an older exact match is still found.
    const with_null = [_]?*HistEntry{ &one, &blank };
    try std.testing.expectEqual(@as(?usize, 0), lastMatchingIndex(&with_null, "echo one"));

    // Case, length and content all have to match exactly.
    const near = [_]?*HistEntry{ &upper, &longer, &shorter, &other };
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
    var one = HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var one_again = HistEntry{ .line = &one_again_text, .timestamp = null, .data = null };
    var ls = HistEntry{ .line = &ls_text, .timestamp = null, .data = null };
    var two = HistEntry{ .line = &two_text, .timestamp = null, .data = null };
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
    var one = HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var one_again = HistEntry{ .line = &one_again_text, .timestamp = null, .data = null };
    var ls = HistEntry{ .line = &ls_text, .timestamp = null, .data = null };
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
    var one = HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var one_again = HistEntry{ .line = &one_again_text, .timestamp = null, .data = null };
    var ls = HistEntry{ .line = &ls_text, .timestamp = null, .data = null };
    var two = HistEntry{ .line = &two_text, .timestamp = null, .data = null };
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
    var padded = HistEntry{ .line = &padded_text, .timestamp = null, .data = null };
    var exact = HistEntry{ .line = &exact_text, .timestamp = null, .data = null };
    fake_delete_history[0] = &padded;
    fake_delete_history[1] = &exact;
    fake_delete_length = 2;
    const s = deletionSyms();

    // A text without the leading whitespace matches only the entry that stores those bytes, so the padded entry stays and the unpadded one goes; a text carrying the padded bytes, as `src/main.zig`'s `finishChoice` sends for that entry's row, removes the padded entry alone.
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
    var blank = HistEntry{ .line = &blank_text, .timestamp = null, .data = null };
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
    var one = HistEntry{ .line = &one_text, .timestamp = null, .data = null };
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

/// Builds the argument `WordList` chain bash hands a builtin over `words`, with the builtin name left out: node `i` holds word `i`, and the last node's `next` is null, so an empty `words` yields null as bash passes no node.
/// This chain is the shape `builtinDispatch`'s doc states `enable -f` under bash 5.2.37 was observed to pass.
fn argList(words: []const [*:0]u8, nodes: []WordList, descs: []WordDesc) ?*WordList {
    if (words.len == 0) return null;
    for (words, 0..) |word, i| {
        descs[i] = .{ .word = word, .flags = 0 };
        nodes[i] = .{ .next = if (i + 1 < words.len) &nodes[i + 1] else null, .word = &descs[i] };
    }
    return &nodes[0];
}

test "bare bash_history_autocomplete succeeds and delete removes every matching entry" {
    resetHookState();
    defer resetHookState();
    resetDeleteFixture();
    defer resetDeleteFixture();

    var sub = "delete".*;
    var one_text = "echo one".*;
    var one_again_text = "echo one".*;
    var two_text = "echo two".*;
    var one = HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    var one_again = HistEntry{ .line = &one_again_text, .timestamp = null, .data = null };
    var two = HistEntry{ .line = &two_text, .timestamp = null, .data = null };
    fake_delete_history[0] = &one;
    fake_delete_history[1] = &one_again;
    fake_delete_history[2] = &two;
    fake_delete_length = 3;
    syms = deletionSyms();

    var nodes: [2]WordList = undefined;
    var descs: [2]WordDesc = undefined;

    // With no arguments the builtin succeeds and leaves the history list alone.
    try std.testing.expectEqual(@as(c_int, 0), builtinDispatch(null));
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 3), fake_delete_length);

    // `delete <text>` removes every identical entry and succeeds.
    var text_word = "echo one".*;
    var args = [_][*:0]u8{ &sub, &text_word };
    try std.testing.expectEqual(@as(c_int, 0), builtinDispatch(argList(&args, &nodes, &descs)));
    try std.testing.expectEqual(@as(c_int, 1), fake_delete_length);
    try std.testing.expectEqual(@as(usize, 2), fake_removed_count);
    try std.testing.expectEqual(@as(usize, 2), fake_freed_count);

    // `delete <text>` for text no entry holds fails with 1 and removes nothing.
    var absent_word = "echo three".*;
    var absent_args = [_][*:0]u8{ &sub, &absent_word };
    try std.testing.expectEqual(@as(c_int, 1), builtinDispatch(argList(&absent_args, &nodes, &descs)));
    try std.testing.expectEqual(@as(usize, 2), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 1), fake_delete_length);
}

test "a malformed delete and an unknown subcommand fail with usage and delete nothing" {
    resetHookState();
    defer resetHookState();
    resetDeleteFixture();
    defer resetDeleteFixture();

    var sub = "delete".*;
    var unknown = "hint".*;
    var empty = "".*;
    var one_text = "echo one".*;
    var one = HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    fake_delete_history[0] = &one;
    fake_delete_length = 1;
    syms = deletionSyms();

    var nodes: [4]WordList = undefined;
    var descs: [4]WordDesc = undefined;

    // `delete` with no text is a usage error.
    var missing = [_][*:0]u8{&sub};
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(argList(&missing, &nodes, &descs)));

    // `delete ""` is a usage error too: empty text can never be a stored command.
    var empty_args = [_][*:0]u8{ &sub, &empty };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(argList(&empty_args, &nodes, &descs)));

    // A second word after the text is a usage error.
    var extra_args = [_][*:0]u8{ &sub, &one_text, &one_text };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(argList(&extra_args, &nodes, &descs)));

    // An unknown subcommand is a usage error.
    var unknown_args = [_][*:0]u8{&unknown};
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(argList(&unknown_args, &nodes, &descs)));

    // None of the malformed calls touched the history list.
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);
    try std.testing.expectEqual(@as(usize, 0), fake_freed_count);
    try std.testing.expectEqual(@as(c_int, 1), fake_delete_length);
}

test "a node without a word takes the usage path and deletes nothing" {
    resetHookState();
    defer resetHookState();
    resetDeleteFixture();
    defer resetDeleteFixture();

    var sub = "delete".*;
    var one_text = "echo one".*;
    var one = HistEntry{ .line = &one_text, .timestamp = null, .data = null };
    fake_delete_history[0] = &one;
    fake_delete_length = 1;
    syms = deletionSyms();

    // No node at all is a bare `bash_history_autocomplete`, which succeeds and does nothing.
    try std.testing.expectEqual(@as(c_int, 0), builtinDispatch(null));

    // A subcommand node whose word is missing cannot be a `delete`, so it fails with the usage status instead of dereferencing nothing.
    var wordless_subcommand = WordList{ .next = null, .word = null };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&wordless_subcommand));

    var wordless_desc = WordDesc{ .word = null, .flags = 0 };
    var desc_without_word = WordList{ .next = null, .word = &wordless_desc };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&desc_without_word));

    // `delete` with a text node that carries no word is a usage error too, so the walk reads no null word on either hop.
    var sub_desc = WordDesc{ .word = &sub, .flags = 0 };
    var text_desc = WordDesc{ .word = null, .flags = 0 };
    var text_without_word = WordList{ .next = null, .word = &text_desc };
    var delete_without_text = WordList{ .next = &text_without_word, .word = &sub_desc };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&delete_without_text));

    // A text node that holds no descriptor fails the same way.
    var text_desc_missing = WordList{ .next = null, .word = null };
    var delete_without_desc = WordList{ .next = &text_desc_missing, .word = &sub_desc };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&delete_without_desc));

    // None of the malformed chains deleted the one entry the fixture holds.
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);
    try std.testing.expectEqual(@as(usize, 0), fake_freed_count);
    try std.testing.expectEqual(@as(c_int, 1), fake_delete_length);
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

/// Stands in for the readline command a key keeps when no hint is on the row; `fake_fallbacks` counts the calls and the return value shows the caller the fallback ran.
var fake_fallbacks: usize = 0;

fn fakeFallback(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    fake_fallbacks += 1;
    return 42;
}

/// Stands in for `history_list`, handing out the single entry the accept and paint tests match against.
var fake_history = [_]?*HistEntry{null};

fn fakeHistoryList() callconv(.c) ?[*]?*HistEntry {
    return &fake_history;
}

/// Stands in for `rl_get_screen_size`, handing out the terminal size the paint test arranged.
var fake_rows: c_int = 0;
var fake_cols: c_int = 0;

fn fakeGetScreenSize(rows: *c_int, cols: *c_int) callconv(.c) void {
    rows.* = fake_rows;
    cols.* = fake_cols;
}

/// `long ftell (FILE *)`: the paint test's stream reports how many bytes `writeOut` gave it, which is the length the fixture used to read back out of its file.
extern "c" fn ftell(stream: *anyopaque) c_long;

/// The bytes the paint test's stream holds: `writeOut` goes through `fwrite`, so the fixture needs a real `FILE *`, and `fmemopen` keeps what it writes in memory instead of in a file the test would have to create somewhere writable.
var fake_out_buf: [ghost_buf.len + seq_erase.len]u8 = undefined;

/// The in-memory stream the paint test opens as the shell's `stdout`, which is what `rl_outstream` holds.
var fake_out_stream: ?*std.c.FILE = null;

/// How far into that buffer the test has already looked, so each drain hands back only what `writeOut` wrote since the last one.
var fake_out_drained: usize = 0;

/// The bytes `writeOut` has written to the fake stream since the last drain; `writeOut` flushes after every write, so the buffer and the stream's position agree and readline's buffering cannot hide a write.
fn fakeOutDrain(buf: []u8) []const u8 {
    const stream = fake_out_stream orelse return buf[0..0];
    const written = std.math.cast(usize, ftell(stream)) orelse return buf[0..0];
    if (written <= fake_out_drained) return buf[0..0];
    const fresh = fake_out_buf[fake_out_drained..written];
    @memcpy(buf[0..fresh.len], fresh);
    fake_out_drained = written;
    return buf[0..fresh.len];
}

test "a key with a hint inserts the rest of the history line and a key without one runs its own command" {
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
    s.keymap = &keymap;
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

    // No hint on the row: the key runs readline's own command and the line is left alone.
    const fellBack = acceptOr(&s, &fakeFallback, 1, 'C', false);
    try std.testing.expect(!fellBack.accepted);
    try std.testing.expectEqual(@as(c_int, 42), fellBack.status);
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);
    try std.testing.expectEqual(@as(usize, 0), fake_inserted_len);

    // A hint on the row: the line grows by the rest of the history entry, the point ends after it and the hint record is cleared.
    ghost_painted = true;
    const accepted = acceptOr(&s, &fakeFallback, 1, 'C', false);
    try std.testing.expect(accepted.accepted);
    try std.testing.expectEqual(@as(c_int, 0), accepted.status);
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);
    try std.testing.expectEqualStrings("llo world", fake_inserted[0..fake_inserted_len]);
    try std.testing.expectEqual(@as(c_int, 16), fake_end);
    try std.testing.expectEqual(@as(c_int, 16), fake_point);
    try std.testing.expect(!ghost_painted);
}

test "the hint is painted dimmed into the columns left on the row and nothing is painted without room" {
    var line = "echo he".*;
    var buffer: ?[*:0]u8 = &line;
    var entry_text = "echo hello world".*;
    var entry = HistEntry{ .line = &entry_text, .timestamp = null, .data = null };
    var history_length: c_int = 1;
    var state: c_ulong = 0;
    var done: c_int = 0;
    var horizontal_scroll: c_int = 0;
    var keymap: Keymap = @ptrFromInt(0x1000);
    var last_c_pos: c_int = 7;
    var outstream: ?*anyopaque = null;
    fake_history[0] = &entry;
    fake_point = 7;
    fake_end = 7;

    const stream = std.c.fmemopen(&fake_out_buf, fake_out_buf.len, "wb") orelse return error.TestExpectedOutStream;
    outstream = @ptrCast(stream);
    fake_out_stream = stream;

    var s = zeroedSyms();
    s.line_buffer = &buffer;
    s.point = &fake_point;
    s.end = &fake_end;
    s.readline_state = &state;
    s.done = &done;
    s.last_c_pos = &last_c_pos;
    s.keymap = &keymap;
    s.vi_movement_keymap = @ptrFromInt(0x2000);
    s.horizontal_scroll_mode = &horizontal_scroll;
    s.get_screen_size = &fakeGetScreenSize;
    s.history_list = &fakeHistoryList;
    s.history_length = &history_length;
    s.outstream = &outstream;

    ghost_painted = false;
    prep_depth = 1;
    defer {
        ghost_painted = false;
        prep_depth = 0;
        clearGhostBuf();
        _ = std.c.fclose(stream);
        fake_out_stream = null;
    }

    fake_out_drained = 0;
    var written: [ghost_buf.len + 16]u8 = undefined;

    // Six columns are left after the cursor column, one short of the right edge: the seven byte suffix is cut to six, and the hint is dimmed between the cursor save and restore.
    fake_rows = 24;
    fake_cols = 14;
    drawGhost(&s, false);
    try std.testing.expect(ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo wo\x1b[0m\x1b8", fakeOutDrain(&written));

    // Erasing the hint takes it off the row, and the whole suffix fits when the row is wide enough.
    eraseGhost(&s);
    try std.testing.expectEqualStrings("\x1b[K", fakeOutDrain(&written));
    fake_cols = 80;
    drawGhost(&s, false);
    try std.testing.expect(ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo world\x1b[0m\x1b8", fakeOutDrain(&written));

    // The last column on the row is left for the cursor, so nothing is drawn there: the previous hint stays on the row and nothing reaches the stream.
    last_c_pos = 79;
    drawGhost(&s, false);
    try std.testing.expect(ghost_painted);
    try std.testing.expectEqual(@as(usize, 0), fakeOutDrain(&written).len);

    // A dumb terminal draws nothing either, and the record of the hint on the row stays as it was.
    last_c_pos = 7;
    drawGhost(&s, true);
    try std.testing.expect(ghost_painted);
    try std.testing.expectEqual(@as(usize, 0), fakeOutDrain(&written).len);
}

test "a process that exports no readline symbol fails the load instead of half-loading" {
    resetHookState();
    var name = "bash_history_autocomplete".*;

    try std.testing.expectEqual(@as(c_int, 0), bash_history_autocomplete_builtin_load(&name));
    try std.testing.expect(syms == null);
}

test "a shell whose readline is outside 8.2 to 8.3 fails the load and one inside the range loads and installs the wrappers" {
    resetHookState();
    defer resetHookState();

    var version: c_int = 0x0801;
    var fake = fakeHookedSyms();
    fake.readline_version = &version;
    var name = "bash_history_autocomplete".*;

    // An 8.1 or older readline, an 8.4 readline and an unknown major all fail the load and leave the shell's hooks as it found them.
    for ([_]c_int{ 0x0801, 0x0804, 0x0900 }) |rejected| {
        version = rejected;
        syms = fake;
        try std.testing.expectEqual(@as(c_int, 0), bash_history_autocomplete_builtin_load(&name));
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
        try std.testing.expectEqual(@as(c_int, 1), bash_history_autocomplete_builtin_load(&name));
        try std.testing.expect(term_hooked);
        try std.testing.expect(fake_prep_slot == &ourPrep);
        try std.testing.expect(fake_deprep_slot == &ourDeprep);
    }
}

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

/// Stands in for a shell completion function that answers with matches: it records the arguments it was given and how many bytes of the plugin's own output were already on the shell's stream, and answers with an address of its own, so a test can tell the plugin's hook forwarded the call rather than answering for the shell.
var fake_completion_calls: usize = 0;
var fake_completion_text: [*:0]const u8 = "";
var fake_completion_start: c_int = 0;
var fake_completion_end: c_int = 0;
var fake_completion_written: c_long = 0;
var fake_completion_answer: u8 = 0;

fn fakeCompletionRecording(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    fake_completion_calls += 1;
    fake_completion_text = text;
    fake_completion_start = start;
    fake_completion_end = end;
    fake_completion_written = if (fake_out_stream) |stream| ftell(stream) else 0;
    const answer: *anyopaque = @ptrCast(&fake_completion_answer);
    return answer;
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

/// Stands in for readline's `rl_last_func`: readline writes the command it dispatched there once that command returns, and a test reads it back to see what the plugin left for the next command.
var fake_last_func_slot: ?CommandFn = &fakeBoundWidget;

/// The keymap addresses the fake `Syms` hands out; only their distinctness matters.
const fake_emacs_map: Keymap = @ptrFromInt(0x1000);
const fake_vi_map: Keymap = @ptrFromInt(0x2000);
const fake_vi_movement_map: Keymap = @ptrFromInt(0x3000);

/// `ISKMAP` and `ISMACR` from `keymaps.h`: a keymap entry holding another keymap or a macro, neither of which is a command the plugin can put back.
const keymap_iskmap: c_int = 1;
const keymap_ismacr: c_int = 2;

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
    s.last_func = &fake_last_func_slot;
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
    last_tab_command = null;
    fake_prep_slot = &fakePrepOriginal;
    fake_deprep_slot = &fakeDeprepOriginal;
    fake_redisplay_slot = &fakeRedisplayOriginal;
    fake_completion_slot = &fakeCompletionOriginal;
    fake_redisplay_calls = 0;
    fake_last_func_slot = &fakeBoundWidget;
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

test "a repeated prep keeps the pointers it saved and two depreps unwind the depth and restore them" {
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
    var name = "bash_history_autocomplete".*;
    bash_history_autocomplete_builtin_unload(&name);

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

test "a key with no hint runs the command the plugin displaced over readline's default" {
    resetHookState();
    defer resetHookState();
    const s = loadFakePlugin();
    var keymap: Keymap = fake_emacs_map;
    var executing_keyseq: ?[*]const u8 = null;
    var key_sequence_length: c_int = 0;
    s.keymap = &keymap;
    s.executing_keyseq = &executing_keyseq;
    s.key_sequence_length = &key_sequence_length;
    s.forward_char = &fakeBoundWidget;
    s.end_of_line = &fakeBoundWidget;
    s.complete = &fakeBoundWidget;
    s.newline = &fakeBoundWidget;
    fake_fallbacks = 0;
    ghost_painted = false;
    prep_depth = 1;
    defer prep_depth = 0;

    // With nothing captured for Right arrow the key runs readline's own command, `fakeBoundWidget`, which returns 0.
    executing_keyseq = "\x1b[C";
    key_sequence_length = 3;
    try std.testing.expectEqual(@as(c_int, 0), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 0), fake_fallbacks);

    // A command the plugin displaced on Right arrow in the emacs map is the one the key runs instead.
    saved_bindings[0][0] = &fakeFallback;
    try std.testing.expectEqual(@as(c_int, 42), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);

    // The matching key in the vi insertion map carries its own displaced command, so a key readline is executing there runs that one rather than the emacs map's.
    saved_bindings[1][0] = &fakeBoundWidget;
    keymap = fake_vi_map;
    try std.testing.expectEqual(@as(c_int, 0), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);

    saved_bindings[1][0] = &fakeFallback;
    try std.testing.expectEqual(@as(c_int, 42), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 2), fake_fallbacks);

    // The alias the plugin captured nothing for keeps readline's own command for that key rather than the command saved for the alias the same widget holds, and the other alias keeps its own saved command.
    keymap = fake_emacs_map;
    saved_bindings[0][0] = &fakeFallback;
    executing_keyseq = "\x1bOC";
    try std.testing.expectEqual(@as(c_int, 0), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 2), fake_fallbacks);
    executing_keyseq = "\x1b[C";
    try std.testing.expectEqual(@as(c_int, 42), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 3), fake_fallbacks);

    // Two aliases that had different commands before the plugin took them each keep their own: End in application cursor mode runs the command the user put there, while `\x1b[F` runs the one it had.
    saved_bindings[0][2] = &fakeBoundWidget;
    saved_bindings[0][3] = &fakeFallback;
    executing_keyseq = "\x1b[F";
    try std.testing.expectEqual(@as(c_int, 0), acceptEndOfLine(1, 'F'));
    try std.testing.expectEqual(@as(usize, 3), fake_fallbacks);
    executing_keyseq = "\x1bOF";
    try std.testing.expectEqual(@as(c_int, 42), acceptEndOfLine(1, 'O'));
    try std.testing.expectEqual(@as(usize, 4), fake_fallbacks);

    // A key sequence that matches no binding of the plugin, and a length readline reports as zero, both fall through to readline's own command instead of a saved one.
    executing_keyseq = "\x1b[D";
    try std.testing.expectEqual(@as(c_int, 0), acceptEndOfLine(1, 'D'));
    key_sequence_length = 0;
    executing_keyseq = "\x1bOF";
    try std.testing.expectEqual(@as(c_int, 0), acceptEndOfLine(1, 'O'));
    try std.testing.expectEqual(@as(usize, 4), fake_fallbacks);
    executing_keyseq = null;
    key_sequence_length = 3;
    try std.testing.expectEqual(@as(c_int, 0), acceptEndOfLine(1, 'O'));
    try std.testing.expectEqual(@as(usize, 4), fake_fallbacks);

    // Enter runs the command its own key displaced as well, so a binding of the user's on either newline sequence survives the plugin.
    executing_keyseq = "\r";
    key_sequence_length = 1;
    saved_bindings[0][5] = &fakeFallback;
    saved_bindings[0][6] = &fakeBoundWidget;
    try std.testing.expectEqual(@as(c_int, 42), submitLine(1, 'm'));
    try std.testing.expectEqual(@as(usize, 5), fake_fallbacks);
    executing_keyseq = "\n";
    try std.testing.expectEqual(@as(c_int, 0), submitLine(1, 'j'));
    try std.testing.expectEqual(@as(usize, 5), fake_fallbacks);
}

/// Readline's own completion command the Tab fallback stands in for; distinct from `fakeBoundWidget` and `fakeFallback` so the test can tell which one the plugin put in the last-command slot.
fn fakeMenuComplete(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    return 0;
}

test "a repeated Tab shows readline the completion command it runs as the last command" {
    resetHookState();
    defer resetHookState();
    const s = loadFakePlugin();
    var keymap: Keymap = fake_emacs_map;
    var executing_keyseq: ?[*]const u8 = "\t";
    var key_sequence_length: c_int = 1;
    s.keymap = &keymap;
    s.executing_keyseq = &executing_keyseq;
    s.key_sequence_length = &key_sequence_length;
    s.complete = &fakeMenuComplete;
    ghost_painted = false;
    prep_depth = 1;
    defer prep_depth = 0;

    // The first Tab follows another command, so it stays a first completion attempt and leaves the slot in place for readline itself to record the widget in once the widget returns.
    fake_last_func_slot = &fakeFallback;
    try std.testing.expectEqual(@as(c_int, 0), acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?CommandFn, &fakeFallback), fake_last_func_slot);

    // The second Tab follows this same widget running the same completion command, so the plugin puts that command back in the slot before calling it, which is the value readline's completion code compares against.
    fake_last_func_slot = &acceptComplete;
    try std.testing.expectEqual(@as(c_int, 0), acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?CommandFn, &fakeMenuComplete), fake_last_func_slot);

    // A Tab after any other command is a first attempt again, even though the Tab before that one was this widget.
    fake_last_func_slot = &fakeFallback;
    try std.testing.expectEqual(@as(c_int, 0), acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?CommandFn, &fakeFallback), fake_last_func_slot);

    // A Tab whose predecessor ran a different command does not repeat it: the plugin compares the command it is about to run, so a fallback that changed between two Tabs starts a first attempt.
    last_tab_command = &fakeFallback;
    fake_last_func_slot = &acceptComplete;
    try std.testing.expectEqual(@as(c_int, 0), acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?CommandFn, &acceptComplete), fake_last_func_slot);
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
    var unload_name = "bash_history_autocomplete".*;
    bash_history_autocomplete_builtin_unload(&unload_name);
    try std.testing.expect(hook_written_over);
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOther);
    try std.testing.expect(fake_prep_slot == &fakePrepOriginal);
    try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);
}

test "the redisplay hook leaves the hint alone while readline runs it from a signal handler" {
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

    // Readline calls the hook from its signal handler on a resize: only readline's own redraw runs, and the hint record and scratch buffer stay untouched.
    @memset(&ghost_buf, 'a');
    ghost_painted = true;
    state = rl_state_sighandler;
    fake_redisplay_slot();
    try std.testing.expectEqual(@as(usize, 1), fake_redisplay_calls);
    try std.testing.expect(ghost_painted);
    try std.testing.expectEqual(@as(u8, 'a'), ghost_buf[0]);

    // The normal redisplay erases the hint and clears the scratch buffer before readline redraws.
    state = 0;
    fake_redisplay_slot();
    try std.testing.expectEqual(@as(usize, 2), fake_redisplay_calls);
    try std.testing.expect(!ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), ghost_buf[0]);
}

test "the hint scratch buffer is all zeroes after an erase and after the session's hooks are restored" {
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

test "the completion hook erases the hint before it runs the shell's completion function" {
    resetHookState();
    defer resetHookState();
    const s = loadFakePlugin();
    var outstream: ?*anyopaque = null;
    s.outstream = &outstream;
    fake_completion_calls = 0;
    fake_completion_written = -1;

    const stream = std.c.fmemopen(&fake_out_buf, fake_out_buf.len, "wb") orelse return error.TestExpectedOutStream;
    outstream = @ptrCast(stream);
    fake_out_stream = stream;
    defer {
        ghost_painted = false;
        prep_depth = 0;
        clearGhostBuf();
        _ = std.c.fclose(stream);
        fake_out_stream = null;
    }
    fake_out_drained = 0;
    var written: [ghost_buf.len + 16]u8 = undefined;

    // A completion attempt arrives while a hint is on the row: the erase is on the shell's stream by the time the shell's function looks for matches, that function gets the arguments readline gave the hook, and its answer goes back to readline untouched.
    saved_completion = &fakeCompletionRecording;
    @memset(&ghost_buf, 'a');
    ghost_painted = true;
    prep_depth = 1;
    const answer = ourAttemptedCompletion("ls fooba", 3, 8);
    try std.testing.expectEqual(@as(c_long, seq_erase.len), fake_completion_written);
    try std.testing.expectEqualStrings("\x1b[K", fakeOutDrain(&written));
    try std.testing.expect(!ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), ghost_buf[0]);
    try std.testing.expectEqual(@as(usize, 1), fake_completion_calls);
    try std.testing.expectEqualStrings("ls fooba", std.mem.span(fake_completion_text));
    try std.testing.expectEqual(@as(c_int, 3), fake_completion_start);
    try std.testing.expectEqual(@as(c_int, 8), fake_completion_end);
    const expected: ?*anyopaque = @ptrCast(&fake_completion_answer);
    try std.testing.expectEqual(expected, answer);

    // No hint of this plugin is on the row: nothing goes to the stream and the scratch buffer is left alone, while the shell's function still runs.
    ghost_painted = false;
    @memset(&ghost_buf, 'a');
    _ = ourAttemptedCompletion("ls fooba", 3, 8);
    try std.testing.expectEqual(@as(usize, 0), fakeOutDrain(&written).len);
    try std.testing.expectEqual(@as(usize, 2), fake_completion_calls);
    try std.testing.expectEqual(@as(u8, 'a'), ghost_buf[0]);

    // The shell had no completion function of its own: readline is told so, which is what makes it fall back to its own filename completion, and the hint still went off the row first.
    saved_completion = null;
    ghost_painted = true;
    @memset(&ghost_buf, 'a');
    try std.testing.expectEqual(@as(?*anyopaque, null), ourAttemptedCompletion("ls fooba", 3, 8));
    try std.testing.expectEqualStrings("\x1b[K", fakeOutDrain(&written));
    try std.testing.expect(!ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), ghost_buf[0]);
    try std.testing.expectEqual(@as(usize, 2), fake_completion_calls);
}
