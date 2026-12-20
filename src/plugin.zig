const std = @import("std");

/// Resolves a readline symbol out of the shell that loaded the plugin, so the library links no readline symbol and every readline address arrives by name at load time.
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

/// `size_t fwrite (const void *, size_t, size_t, FILE *)` from libc: writing the hint through readline's own stream keeps it in the same buffered order as readline's redisplay.
extern "c" fn fwrite(ptr: [*]const u8, size: usize, count: usize, stream: *anyopaque) usize;

/// `int fflush (FILE *)` from libc, so the hint reaches the terminal before readline waits for the next key.
extern "c" fn fflush(stream: *anyopaque) c_int;

/// `char *getenv (const char *)` from libc, read on every redisplay so the hint follows a `TERM` the shell changed.
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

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

/// Only printable ASCII is hinted: a control byte or a multi-byte character would need display-width accounting the hint does not do, so it is left out of both the typed line and the candidates.
fn classifyLine(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c > 0x7e) return false;
    }
    return true;
}

/// The tail `cand` adds to `line`, or null when `cand` is not strictly longer than `line` and does not start with it.
fn ghostSuffix(line: []const u8, cand: []const u8) ?[]const u8 {
    if (cand.len <= line.len) return null;
    if (!std.mem.startsWith(u8, cand, line)) return null;
    return cand[line.len..];
}

/// Walks `candidates` in the order given, newest first, and returns the first suffix found; candidates that are not printable ASCII are skipped.
fn findGhost(line: []const u8, candidates: []const []const u8) ?[]const u8 {
    for (candidates) |cand| {
        if (!classifyLine(cand)) continue;
        if (ghostSuffix(line, cand)) |suffix| return suffix;
    }
    return null;
}

/// Bytes of `suffix` that fit in `avail` columns. Every byte reaching here is printable ASCII, so one byte is one column.
fn fitColumns(suffix: []const u8, avail: usize) usize {
    return @min(suffix.len, avail);
}

/// Builds the bytes that draw `suffix` dimmed from the cursor: `ESC 7` and `ESC[2m`, the longest prefix that fits `avail` columns and `buf`, then `ESC[0m` and `ESC 8` to restore the attribute and the cursor.
/// Returns an empty slice when no byte of `suffix` fits or `buf` cannot hold the surrounding sequences, so the caller has nothing to draw.
fn seqGhost(buf: []u8, suffix: []const u8, avail: usize) []const u8 {
    const open = "\x1b7\x1b[2m";
    const close = "\x1b[0m\x1b8";
    const overhead = open.len + close.len;
    if (buf.len < overhead) return buf[0..0];
    const text = suffix[0..@min(fitColumns(suffix, avail), buf.len - overhead)];
    if (text.len == 0) return buf[0..0];
    @memcpy(buf[0..open.len], open);
    @memcpy(buf[open.len..][0..text.len], text);
    @memcpy(buf[open.len + text.len ..][0..close.len], close);
    return buf[0 .. open.len + text.len + close.len];
}

/// Erases from the cursor to the end of the row, where a ghost drawn by the previous redisplay starts.
const seq_erase = "\x1b[K";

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

/// Names the first symbol that failed to resolve; `names` and `ptrs` are parallel slices, so a length mismatch is a coding error.
fn firstMissing(names: []const []const u8, ptrs: []const ?*anyopaque) ?[]const u8 {
    std.debug.assert(names.len == ptrs.len);
    for (names, ptrs) |name, ptr| {
        if (ptr == null) return name;
    }
    return null;
}

fn hintBuiltin(list: ?*WordList) callconv(.c) c_int {
    _ = list;
    return 0; // Bash's `EXECUTION_SUCCESS`.
}

fn trapPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = msg;
    _ = first_trace_addr;
    @trap();
}

/// The plugin runs inside the user's shell, so a panic traps instead of unwinding a stack trace, writing diagnostics, or exiting the process.
pub const panic = std.debug.FullPanic(trapPanic);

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

/// `RTLD_DEFAULT` as glibc defines it: the null handle makes `dlsym` search the symbols the shell and its dependencies already have.
const rtld_default: ?*anyopaque = null;

/// `void (*)(void)`, the shape `rl_redisplay_function` and `rl_deprep_term_function` declare.
const VoidFn = *const fn () callconv(.c) void;

/// `void (*)(int)`, the shape `rl_prep_term_function` declares.
const IntFn = *const fn (c_int) callconv(.c) void;

/// `rl_command_func_t`, the shape of every readline widget the plugin binds or calls.
const CommandFn = *const fn (c_int, c_int) callconv(.c) c_int;

/// A readline keymap. The plugin only compares one keymap with another and hands one back to readline, so the address is all it keeps.
const Keymap = *const anyopaque;

/// `HIST_ENTRY` from `readline/history.h`; `line` and `timestamp` are null in an entry the shell stored without one.
const HistEntry = extern struct {
    line: ?[*:0]u8,
    timestamp: ?[*:0]u8,
    data: ?*anyopaque,
};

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

/// Every readline and history symbol the plugin uses, exactly as `dlsym` returns it. Each field is named after the symbol it holds, so the resolution and the missing-symbol report share one list that cannot fall out of step.
const Raw = struct {
    rl_redisplay_function: ?*anyopaque,
    rl_prep_term_function: ?*anyopaque,
    rl_deprep_term_function: ?*anyopaque,
    rl_readline_state: ?*anyopaque,
    _rl_last_c_pos: ?*anyopaque,
    rl_get_screen_size: ?*anyopaque,
    history_list: ?*anyopaque,
    history_length: ?*anyopaque,
    rl_outstream: ?*anyopaque,
    rl_line_buffer: ?*anyopaque,
    rl_point: ?*anyopaque,
    rl_end: ?*anyopaque,
    rl_done: ?*anyopaque,
    rl_bind_keyseq_in_map: ?*anyopaque,
    rl_function_of_keyseq: ?*anyopaque,
    rl_insert_text: ?*anyopaque,
    rl_forward_char: ?*anyopaque,
    rl_end_of_line: ?*anyopaque,
    rl_newline: ?*anyopaque,
    rl_complete: ?*anyopaque,
    rl_executing_keymap: ?*anyopaque,
    rl_attempted_completion_function: ?*anyopaque,
    _rl_horizontal_scroll_mode: ?*anyopaque,
    emacs_standard_keymap: ?*anyopaque,
    vi_insertion_keymap: ?*anyopaque,
    vi_movement_keymap: ?*anyopaque,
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
};

/// Writes `bytes` to the shell's stderr; when the diagnostic itself cannot be written there is nowhere left to report it.
fn writeStderr(bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = std.posix.system.write(std.posix.STDERR_FILENO, bytes.ptr + off, bytes.len - off);
        switch (std.posix.errno(rc)) {
            .SUCCESS => off += @intCast(rc),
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

/// Gives a resolved address the type readline declares for it. `resolveSyms` proves every address non-null with `firstMissing` before any of these run, so the unwrap cannot fail.
fn resolved(comptime T: type, address: ?*anyopaque) T {
    return @ptrCast(@alignCast(address.?));
}

/// Resolves every readline and history symbol the plugin uses. A missing symbol is named on stderr and returns null, so the load fails before the plugin has changed any readline state.
fn resolveSyms() ?Syms {
    const symbol_names = @typeInfo(Raw).@"struct".field_names;

    var raw: Raw = undefined;
    inline for (symbol_names) |name| @field(raw, name) = dlsym(rtld_default, name.ptr);

    var names: [symbol_names.len][]const u8 = undefined;
    var addresses: [symbol_names.len]?*anyopaque = undefined;
    inline for (symbol_names, 0..) |name, i| {
        names[i] = name;
        addresses[i] = @field(raw, name);
    }
    if (firstMissing(&names, &addresses)) |missing| {
        reportMissing(missing);
        return null;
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
    };
}

/// The symbols a successful load resolved, or null until then. Bash re-runs `~/.bashrc`, which runs `enable -f` again on a shell that already has the plugin, so a second load finds these set and installs nothing twice.
var syms: ?Syms = null;

/// `RL_STATE_*` bits from `readline.h` (readline 8.2) for the states in which the cursor is not at the end of the visible line, so the hint cannot tell where a suffix would land. `RL_STATE_TERMPREPPED` needs no bit of its own: the redisplay hook is only installed between prep and deprep.
const rl_state_isearch: c_ulong = 0x0000080;
const rl_state_nsearch: c_ulong = 0x0000100;
const rl_state_search: c_ulong = 0x0000200;
const rl_state_numericarg: c_ulong = 0x0000400;
const rl_state_completing: c_ulong = 0x0004000;
const rl_state_sighandler: c_ulong = 0x0008000;
const rl_state_vimotion: c_ulong = 0x0100000;
const rl_state_charsearch: c_ulong = 0x0800000;

/// Non-zero while the previous redisplay left a ghost on the row, holding the number of bytes it wrote; the next redisplay erases it from the cursor, where `ESC 8` left it at the start of the ghost text.
var ghost_bytes: usize = 0;

/// Nested readline sessions: the outermost prep installs the redisplay hook and the outermost deprep takes it out again, so a nested session such as `read -e` inside a widget does not stack hooks.
var prep_depth: usize = 0;

/// The readline slots the plugin replaced for as long as it is loaded, with the pointers that were there before, so `restoreTermHooks` puts back exactly what it found.
var original_prep: ?IntFn = null;
var original_deprep: ?VoidFn = null;
var term_hooked: bool = false;

/// The redisplay and completion pointers the outermost prep displaced. Readline's completion pointer may be null, so `completion_hooked` records whether the saved one is there to restore at all.
var saved_redisplay: ?VoidFn = null;
var saved_completion: ?AttemptedCompletionFn = null;
var completion_hooked: bool = false;

/// Writes `bytes` to readline's own output stream and flushes it. Nothing is written when readline has no stream.
fn writeOut(s: *const Syms, bytes: []const u8) void {
    if (bytes.len == 0) return;
    const stream = s.outstream.* orelse return;
    _ = fwrite(bytes.ptr, 1, bytes.len, stream);
    _ = fflush(stream);
}

/// Erases the ghost the previous redisplay painted, from the cursor that `ESC 8` left at the start of the ghost text to the end of the row. A nested readline session never owns the row the ghost was painted on, so it leaves the record for the outermost session.
fn eraseGhost(s: *const Syms) void {
    if (ghost_bytes == 0 or prep_depth != 1) return;
    ghost_bytes = 0;
    writeOut(s, seq_erase);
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

/// Copies the live readline state into the plain guard value `ghostAllowed` decides on.
fn guards(s: *const Syms, line: []const u8) Guards {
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
        .prep_depth = prep_depth,
        .term_dumb = terminalDumb(),
        .horizontal_scroll = s.horizontal_scroll_mode.* != 0,
        .line_printable = classifyLine(line),
    };
}

/// Walks `entries` as `history_list` stores them, oldest first, backwards so the newest entry that starts with `line` and is longer supplies the hint; entries that are null, or that readline holds without a line, are skipped exactly as `findGhost` skips the candidates it cannot draw.
/// The suffix keeps the entry's own sentinel, so a widget can hand it straight back to readline without copying it.
fn findHistoryGhost(line: []const u8, entries: []const ?*HistEntry) ?[:0]const u8 {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = entries[i] orelse continue;
        const text = entry.line orelse continue;
        const cand = std.mem.span(text);
        if (!classifyLine(cand)) continue;
        if (ghostSuffix(line, cand) == null) continue;
        return cand[line.len..];
    }
    return null;
}

/// The suffix of the newest history entry that starts with `line`, or null when history holds none; `history_length` bounds the walk and the list itself may be absent.
fn historyGhost(s: *const Syms, line: []const u8) ?[:0]const u8 {
    const list = s.history_list() orelse return null;
    const length = s.history_length.*;
    if (length <= 0) return null;
    return findHistoryGhost(line, list[0..@intCast(length)]);
}

/// The longest suffix one redisplay draws, in bytes; only printable ASCII is hinted, so one byte is one column.
const ghost_max_bytes: usize = 512;

/// Space for one ghost: `seqGhost` wraps the suffix in 12 bytes of escape sequence, so this holds a full `ghost_max_bytes` suffix plus that wrap without allocating.
var ghost_buf: [ghost_max_bytes + 12]u8 = undefined;

/// Paints the ghost when the guards allow one, history has a match and the columns left on the row can hold part of it; the columns are counted from `_rl_last_c_pos`, the column readline has just left the cursor in.
fn drawGhost(s: *const Syms) void {
    const line = currentLine(s) orelse return;
    if (!ghostAllowed(guards(s, line))) return;
    const suffix = historyGhost(s, line) orelse return;
    var rows: c_int = 0;
    var cols: c_int = 0;
    s.get_screen_size(&rows, &cols);
    const room = @as(i64, cols) - @as(i64, @max(s.last_c_pos.*, 0)) - 1;
    if (room <= 0) return;
    const seq = seqGhost(&ghost_buf, suffix, @intCast(room));
    if (seq.len == 0) return;
    writeOut(s, seq);
    ghost_bytes = seq.len;
}

/// The ghost a widget accepts: the suffix the line as it stands now extends to, or null when no ghost is on the row.
/// It is recomputed from the buffer and the guard table rather than trusted from the bytes painted last, so a key that arrives while the row holds a ghost still accepts only what history matches and the guards allow.
fn visibleGhost(s: *const Syms) ?[:0]const u8 {
    if (ghost_bytes == 0) return null;
    const line = currentLine(s) orelse return null;
    if (!ghostAllowed(guards(s, line))) return null;
    return historyGhost(s, line);
}

/// Accepts the ghost on the row: the dim text comes off the row, the rest of the matched history entry goes into the line at the point, and the point ends at the end of the line, which is the whole entry because a ghost is only drawn at the end of the line.
/// With no ghost on the row `fallback` runs, so the key keeps the command readline already had on it.
fn acceptOr(s: *const Syms, fallback: CommandFn, count: c_int, key: c_int) c_int {
    const suffix = visibleGhost(s) orelse return fallback(count, key);
    eraseGhost(s);
    const status = s.insert_text(suffix);
    s.point.* = s.end.*;
    return status;
}

/// Right arrow: accepts the ghost on the row, and moves the point one character right through readline's `rl_forward_char` when there is none.
fn acceptForwardChar(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    return acceptOr(s, s.forward_char, count, key);
}

/// End: accepts the ghost on the row, and moves the point to the end of the line through readline's `rl_end_of_line` when there is none.
fn acceptEndOfLine(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    return acceptOr(s, s.end_of_line, count, key);
}

/// Tab: accepts the ghost on the row, and runs readline's `rl_complete` when there is none, so completion keeps working on a line with no hint.
fn acceptComplete(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    return acceptOr(s, s.complete, count, key);
}

/// Enter: erases the ghost off the row before readline submits, so the dim text is not left behind on the command line, and never accepts: the line runs as typed.
fn submitLine(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    eraseGhost(s);
    return s.newline(count, key);
}

/// One key sequence the plugin takes over, with the widget it binds on it.
const Binding = struct {
    keyseq: [*:0]const u8,
    widget: CommandFn,
};

/// The key sequences the widgets go on. Every sequence keeps readline's own command while no ghost is on the row, so binding them adds nothing but the accept.
const bindings = [_]Binding{
    .{ .keyseq = "\x1b[C", .widget = &acceptForwardChar }, // Right arrow.
    .{ .keyseq = "\x1bOC", .widget = &acceptForwardChar }, // Right arrow in application cursor mode.
    .{ .keyseq = "\x1b[F", .widget = &acceptEndOfLine }, // End.
    .{ .keyseq = "\x1bOF", .widget = &acceptEndOfLine }, // End in application cursor mode.
    .{ .keyseq = "\t", .widget = &acceptComplete }, // `\C-i`.
    .{ .keyseq = "\r", .widget = &submitLine }, // `\C-m`.
    .{ .keyseq = "\n", .widget = &submitLine }, // `\C-j`.
};

/// The keymaps the widgets go into: the emacs map for the default editing mode, and vi's insertion map so a vi-mode line accepts a ghost the same way.
fn bindingMaps(s: *const Syms) [2]Keymap {
    return .{ s.emacs_standard_keymap, s.vi_insertion_keymap };
}

/// The command readline had on each bound key sequence before the plugin replaced it, indexed by keymap and then by `bindings`.
/// A null entry means the plugin left that binding alone, so there is nothing to restore.
var saved_bindings: [2][bindings.len]?CommandFn = @splat(@splat(null));

/// `ISFUNC` from `keymaps.h`: the keymap entry holds a command function rather than a macro or a keymap of its own.
const keymap_isfunc: c_int = 0;

/// Binds `binding.widget` over `binding.keyseq` in `map` and returns the command that was there.
/// A key sequence readline holds as a macro or as another keymap has no command to fall back to, and one readline has not bound has nothing to restore, so both are left as readline has them.
fn replaceBinding(s: *const Syms, map: Keymap, binding: Binding) ?CommandFn {
    var kind: c_int = keymap_isfunc;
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
fn ourRedisplay() callconv(.c) void {
    const s = if (syms) |*v| v else return;
    const original = saved_redisplay orelse return;
    eraseGhost(s);
    original();
    drawGhost(s);
}

/// `rl_prep_term_function`: readline has just taken the terminal. The outermost prep installs the redisplay and completion hooks, binds the accept widgets and keeps the pointers it displaces; a nested prep only counts depth, so it cannot install over the outermost one.
fn ourPrep(meta_flag: c_int) callconv(.c) void {
    const s = if (syms) |*v| v else return;
    const original = original_prep orelse return;
    prep_depth += 1;
    original(meta_flag);
    if (prep_depth != 1) return;
    saved_redisplay = s.redisplay_function.*;
    s.redisplay_function.* = &ourRedisplay;
    saved_completion = s.attempted_completion_function.*;
    s.attempted_completion_function.* = &ourAttemptedCompletion;
    completion_hooked = true;
    installKeyBindings(s);
    ghost_bytes = 0;
}

/// `rl_deprep_term_function`: readline is giving the terminal back. The outermost deprep puts back the key bindings and the pointers the outermost prep displaced and forgets the ghost, since nothing of the redisplay that painted it runs again.
fn ourDeprep() callconv(.c) void {
    const s = if (syms) |*v| v else return;
    const original = original_deprep orelse return;
    if (prep_depth > 0) prep_depth -= 1;
    original();
    if (prep_depth == 0) restoreSessionHooks(s);
}

/// `rl_attempted_completion_function` while the plugin owns the redisplay: a completion listing is about to be written, so the ghost row is cleared before the shell's own completion function runs, and readline's default filename completion stands in when the shell installed none.
fn ourAttemptedCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    const s = if (syms) |*v| v else return null;
    eraseGhost(s);
    const original = saved_completion orelse return null;
    return original(text, start, end);
}

/// Restores the redisplay and completion pointers and the key bindings the outermost prep replaced and forgets the ghost, so nothing of the plugin is reachable once readline has let go of the terminal.
fn restoreSessionHooks(s: *Syms) void {
    if (saved_redisplay) |original| {
        if (s.redisplay_function.* == &ourRedisplay) s.redisplay_function.* = original;
        saved_redisplay = null;
    }
    if (completion_hooked) {
        if (s.attempted_completion_function.*) |current| {
            if (current == &ourAttemptedCompletion) s.attempted_completion_function.* = saved_completion;
        }
        saved_completion = null;
        completion_hooked = false;
    }
    restoreKeyBindings(s);
    ghost_bytes = 0;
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
fn restoreTermHooks(s: *Syms) void {
    if (term_hooked) {
        if (original_prep) |original| {
            if (s.prep_term_function.* == &ourPrep) s.prep_term_function.* = original;
        }
        if (original_deprep) |original| {
            if (s.deprep_term_function.* == &ourDeprep) s.deprep_term_function.* = original;
        }
        original_prep = null;
        original_deprep = null;
        term_hooked = false;
    }
    restoreSessionHooks(s);
}

/// Bash calls this after `dlopen`; a non-zero return means the builtin is ready to use, and zero makes `enable` report a load failure. The wrappers go in once, and the redisplay hook and the widget bindings are installed at the next prompt readline preps; a second load finds them already in place.
export fn fzhist_hint_builtin_load(name: [*:0]u8) c_int {
    _ = name;
    if (syms == null) syms = resolveSyms() orelse return 0;
    const s = if (syms) |*v| v else return 0;
    installTermHooks(s);
    return 1;
}

/// Bash calls this on `enable -d`; the ABI has no status return. Every readline slot the plugin replaced is put back, so the shell keeps a usable prompt after the plugin leaves.
export fn fzhist_hint_builtin_unload(name: [*:0]u8) void {
    _ = name;
    const s = if (syms) |*v| v else return;
    restoreTermHooks(s);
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

test "the newest candidate that starts with the line supplies the ghost" {
    const history = [_][]const u8{ "grep foo", "echo there", "echo hi" };
    try std.testing.expectEqualStrings("there", findGhost("echo ", &history).?);

    const duplicates = [_][]const u8{ "echo newer", "echo older" };
    try std.testing.expectEqualStrings("newer", findGhost("echo ", &duplicates).?);

    try std.testing.expect(findGhost("zzz", &duplicates) == null);
    try std.testing.expect(findGhost("echo newer", &duplicates) == null);
}

test "a candidate the hint cannot draw is skipped for an older one it can" {
    const candidates = [_][]const u8{ "echo \x1b[31mred", "echo 命令", "echo plain" };
    try std.testing.expectEqualStrings("plain", findGhost("echo ", &candidates).?);

    const none = [_][]const u8{"echo \x1b[31mred"};
    try std.testing.expect(findGhost("echo ", &none) == null);
}

test "the ghost is clipped to the columns available" {
    try std.testing.expectEqual(@as(usize, 5), fitColumns(" -la ", 10));
    try std.testing.expectEqual(@as(usize, 3), fitColumns(" -la ", 3));
    try std.testing.expectEqual(@as(usize, 4), fitColumns(" -la ", 4));
    try std.testing.expectEqual(@as(usize, 0), fitColumns(" -la", 0));
    try std.testing.expectEqual(@as(usize, 0), fitColumns("", 5));
}

test "the ghost sequence dims the clipped suffix between a cursor save and restore" {
    var buf: [32]u8 = undefined;

    try std.testing.expectEqualStrings("\x1b7\x1b[2m -la\x1b[0m\x1b8", seqGhost(&buf, " -la", 10));
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -\x1b[0m\x1b8", seqGhost(&buf, " -la", 2));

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

test "firstMissing names the earliest symbol that did not resolve" {
    const found: ?*anyopaque = @ptrFromInt(0x1000);
    const names = [_][]const u8{ "rl_redisplay_function", "history_list", "rl_get_screen_size" };

    const all = [_]?*anyopaque{ found, found, found };
    try std.testing.expect(firstMissing(&names, &all) == null);

    const last_missing = [_]?*anyopaque{ found, found, null };
    try std.testing.expectEqualStrings("rl_get_screen_size", firstMissing(&names, &last_missing).?);

    const first_two_missing = [_]?*anyopaque{ null, null, found };
    try std.testing.expectEqualStrings("rl_redisplay_function", firstMissing(&names, &first_two_missing).?);
}

test "the typed text stops at the point and nowhere past the end of the line" {
    var text = "ls -la".*;
    var buffer: ?[*:0]u8 = &text;
    var point: c_int = 4;
    var end: c_int = 6;

    // Only the fields `currentLine` reads are set: the rest of the value is never touched.
    var s: Syms = undefined;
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

    // Only the fields `guards` reads are set: the rest of the value is never touched.
    var s: Syms = undefined;
    s.readline_state = &state;
    s.point = &point;
    s.end = &end;
    s.done = &done;
    s.executing_keymap = &executing_keymap;
    s.vi_movement_keymap = @ptrFromInt(0x2000);
    s.horizontal_scroll_mode = &horizontal_scroll;

    const idle = guards(&s, "git c");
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
    try std.testing.expect(!guards(&s, "git \x7f").line_printable);

    state = rl_state_isearch;
    try std.testing.expect(guards(&s, "git c").searching);
    state = rl_state_nsearch;
    try std.testing.expect(guards(&s, "git c").searching);
    state = rl_state_search;
    try std.testing.expect(guards(&s, "git c").searching);
    state = rl_state_numericarg;
    try std.testing.expect(guards(&s, "git c").numeric_arg);
    state = rl_state_completing;
    const completing = guards(&s, "git c");
    try std.testing.expect(completing.completing);
    try std.testing.expect(!completing.searching);
    state = rl_state_sighandler;
    try std.testing.expect(guards(&s, "git c").in_signal_handler);
    state = rl_state_vimotion;
    try std.testing.expect(guards(&s, "git c").vi_motion);
    state = rl_state_charsearch;
    try std.testing.expect(guards(&s, "git c").char_search);
    state = 0;

    done = 1;
    try std.testing.expect(guards(&s, "git c").done);
    done = 0;

    point = 2;
    try std.testing.expectEqual(@as(usize, 2), guards(&s, "git c").point);
    point = 4;

    end = 0;
    try std.testing.expectEqual(@as(usize, 0), guards(&s, "git c").end);
    end = 4;

    horizontal_scroll = 1;
    try std.testing.expect(guards(&s, "git c").horizontal_scroll);
    horizontal_scroll = 0;

    executing_keymap = @ptrFromInt(0x2000);
    try std.testing.expect(guards(&s, "git c").vi_movement_keymap);
}

test "history entries are walked newest first with unusable entries skipped" {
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

    var long_text = "echo abcdef".*;
    var short_text = "echo abc".*;
    const long_line: [*:0]u8 = &long_text;
    const short_line: [*:0]u8 = &short_text;
    var long = HistEntry{ .line = long_line, .timestamp = null, .data = null };
    var short = HistEntry{ .line = short_line, .timestamp = null, .data = null };

    // The newest entry that matches the line without being longer is passed over for the older one that adds something.
    const nested = [_]?*HistEntry{ &long, &short };
    try std.testing.expectEqualStrings("def", findHistoryGhost("echo abc", &nested).?);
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
    // `guards` refuses a terminal it cannot measure, and the test runner's `TERM` is whatever it inherited.
    const setenv = @extern(*const fn ([*:0]const u8, [*:0]const u8, c_int) callconv(.c) c_int, .{ .name = "setenv" });
    try std.testing.expectEqual(@as(c_int, 0), setenv("TERM", "xterm-256color", 1));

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

    // Only the fields the accept path reads are set: the rest of the value is never touched.
    var s: Syms = undefined;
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

    ghost_bytes = 0;
    prep_depth = 1;
    defer {
        ghost_bytes = 0;
        prep_depth = 0;
    }

    // No ghost on the row: the key runs readline's own command and the line is left alone.
    try std.testing.expectEqual(@as(c_int, 42), acceptOr(&s, &fakeFallback, 1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);
    try std.testing.expectEqual(@as(usize, 0), fake_inserted_len);

    // A ghost on the row: the line grows by the rest of the history entry, the point ends after it and the ghost record is cleared.
    ghost_bytes = 16;
    try std.testing.expectEqual(@as(c_int, 0), acceptOr(&s, &fakeFallback, 1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);
    try std.testing.expectEqualStrings("llo world", fake_inserted[0..fake_inserted_len]);
    try std.testing.expectEqual(@as(c_int, 16), fake_end);
    try std.testing.expectEqual(@as(c_int, 16), fake_point);
    try std.testing.expectEqual(@as(usize, 0), ghost_bytes);
}

test "a process that exports no readline symbol fails the load instead of half-loading" {
    var name = "fzhist_hint".*;

    try std.testing.expectEqual(@as(c_int, 0), fzhist_hint_builtin_load(&name));
    try std.testing.expect(syms == null);
}
