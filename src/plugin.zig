//! The bash-history-autocomplete hint plugin, a bash loadable builtin that draws the rest of the newest matching history line in dim text at the prompt and provides the `pick` subcommand, which reloads the history file, runs `bash-fuzzy-history-search` over a NUL-framed entry stream, and applies its reply inside the shell.
//!
//! The contract this file rests on: a load verifies readline's version and the symbols `Raw` in `src/bash/syms.zig` resolves, and every other property of bash and readline named below is taken on trust.
//! It assumes Linux on LP64 with glibc 2.34 or newer, where `dlsym` lives in libc and needs no `libdl`, and bash 5.2 or newer with readline 8.2 or newer, whose LP64 C struct layouts it mirrors by hand in `src/bash/abi.zig`; only readline's version is checked at load, and only against the 8.2 lower bound, so the bash-side layouts and readline's internals are assumed and a newer readline loads with its layouts unverified.
//! It also assumes `HISTTIMEFORMAT` is set, so bash marks each entry's boundary in the history file and a command spanning several lines reloads as one entry.
//! A load under a readline older than 8.2, as `rl_readline_version` reports it, fails, naming the version it found, and a load also fails, naming the symbol, when the shell exports no address for any symbol in `Raw`: those include the readline history functions `clear_history`, `read_history`, `read_history_range`, `using_history`, `write_history`, `history_truncate_file`, `remove_history`, `free_history_entry`, `history_list`, `where_history` and `history_set_pos`, bash's `get_string_value` and `bind_variable`, and the counters `history_lines_in_file`, `history_lines_read_from_file` and `history_lines_this_session`, so a shell that exports no address for any one of them loses the hint as well. `history_lines_in_file` and `history_lines_this_session` are bash's alone, where libreadline 8.2 exports neither, while `history_lines_read_from_file` lives in readline and libreadline 8.2 exports it: the bash measured here links readline statically (`ldd /bin/bash` lists only libtinfo and libc), so `nm -D /bin/bash` lists all three counters and `RTLD_DEFAULT` resolves its own copies.
//! `pick` allocates its frame buffer and the copies it hands to `bind_variable` and `deleteHistoryText` with the C allocator, the pointer array and entry string that carry the query to the picker in its environment are allocated in `buildPickerEnvp` and freed in `runPicker` unless that allocation fails, when the query entry goes into a small buffer in `runPicker`'s own frame, or is left out when it does not fit there, and nothing is owned, and every buffer the plugin owns is freed before it returns.
//! `rl_point`, `rl_end`, `rl_key_sequence_length` and `history_length` are read from readline's live state and checked as far as those values allow: `currentLine` returns null when `point <= 0` or `end < point`, `wholeLine` returns null when readline reports a null buffer, whatever `end` is, or `end < 0`, and `""` when `end == 0` over a non-null buffer, `guards` clamps both non-negative, `keyFallback` reads the key sequence readline reports only when its length matches the binding's, and the history walk stops at the array's null entry as well as at `history_length`, so a desynced length cannot walk past the terminator.
//! What stays taken on trust, none of which a check inside the process can verify:
//! - That readline's history functions act on the list `history_list` reports and on the position readline keeps for it, and that calling them from a builtin, including from inside a `bind -x` widget while readline is mid-dispatch, is safe because bash's own `history -r`, `history -d`, `history -a` and `history -w` make the same calls.
//! - That `history_length` agrees with that list at the instant of the call and that every entry's `line` is a NUL-terminated string, so a comparison that reads no further than the byte after the text it looks for stays inside the entry and no entry text holds a NUL byte that would blur a frame boundary.
//! - That `history_lines_in_file` is the offset `history -n` passes as `from`, and that `history_lines_read_from_file` is the non-timestamp physical line count readline sets from the file's start on each read, which `history -n` copies into `history_lines_in_file` after that read, so that unit is the read side's while `history -a` advances the same counter one per appended entry and leaves it below the file's physical line count after a multi-line command, as `persistHistory`'s doc describes, and that the counters `refreshHistory` and `persistHistory` set are the ones `history -a` and `history -n` read.
//! - That `bind_variable ("READLINE_LINE", ...)` and `bind_variable ("READLINE_POINT", ...)` inside `bind -x` replace the prompt line and place the cursor at the point.
//! - That `rl_line_buffer` holds the `rl_end` bytes readline reports there and `rl_executing_keyseq` holds the `rl_key_sequence_length` bytes it reports.
//! - That the prompt line `pick` passes to the picker is readline's C string, so no NUL byte appears in it and the environment entry `execve` carries cannot be truncated at one; `pick` cuts it at `query_max_bytes` bytes, well inside Linux's per-string limit, though `argv` and `envp` together are bounded by a quarter of `RLIMIT_STACK` that the shell's own environment also consumes, so under a low stack limit `execve` can still fail with `E2BIG`.
//! - That the frame write to the picker, the reply read from it and the wait for it to exit have no timeout, so a picker that never reads its stdin, never writes a reply and never exits, including a different `bash-fuzzy-history-search` earlier on `PATH`, blocks the shell until it does.
//! - That bash and readline keep the LP64 layouts mirrored above unchanged and readline only appends to its `RL_STATE_*` block, in every newer release the load accepts, so the offsets and the bit values taken from bash 5.2 and readline 8.2 stay valid.

const std = @import("std");
const wire = @import("wire.zig");
const abi = @import("bash/abi.zig");
const adapters = @import("bash/adapters.zig");
const ports = @import("bash/ports.zig");
const symbols = @import("bash/syms.zig");
const policy = @import("hint/policy.zig");
const render = @import("hint/render.zig");
const outcome = @import("proc/outcome.zig");
const spawn = @import("proc/spawn.zig");

const Reply = wire.Reply;
const Syms = symbols.Syms;

// The libc entry points this file calls, each declared beside the code calling it: `src/bash/adapters.zig` declares the two the output port writes through, `src/proc/spawn.zig` the pipes, fork, execve and wait of the picker child, and the tests below the five their fixtures call themselves.
// `writeStderr` reads `std.posix.errno`, and the tests reach `dup`, `fmemopen`, `fclose` and `FILE` through `std.c` and declare `ftell` beside the paint fixture; all of them consult libc only because `build.zig` links libc, so the plugin's dependence on libc outlives these declarations.

/// `void *dlsym (void *handle, const char *name)`: resolves a readline symbol out of the shell that loaded the plugin, so the library links no readline symbol and every readline address arrives by name at load time.
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

/// `RTLD_DEFAULT` held in memory, because a port's context is a pointer and this is the one handle the plugin resolves out of.
const shell_handle: ?*anyopaque = abi.rtld_default;

/// The real `dlsym` over `shell_handle`: the load resolves the symbol table through this port.
fn dlsymInShell(ctx: *const anyopaque, name: [*:0]const u8) ?*anyopaque {
    const handle: *const ?*anyopaque = @ptrCast(@alignCast(ctx));
    return dlsym(handle.*, name);
}

/// The production symbol-lookup port, which the reset a test starts with puts back in place.
const real_dlsym: ports.Dlsym = .{ .ctx = @ptrCast(&shell_handle), .f = dlsymInShell };

/// The symbol-lookup port the load resolves through, which a test replaces with a fake that makes one symbol go missing.
var shell_dlsym: ports.Dlsym = real_dlsym;

extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

/// `char *getenv (const char *)`, read on every redisplay so the hint follows a `TERM` the shell changed.
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// `char *strdup (const char *)`: copies an entry's text and the decimal point for `bind_variable`, which copies the value again, so each copy is freed once the call returns.
extern "c" fn strdup(text: [*:0]const u8) ?[*:0]u8;

/// `void free (void *)`: releases a `strdup`ed copy.
extern "c" fn free(ptr: ?*anyopaque) void;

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
fn findHistoryGhost(line: []const u8, entries: []const ?*abi.HistEntry) ?[:0]const u8 {
    const limit = line.len + policy.ghost_max_bytes + 1;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = entries[i] orelse break;
        const text = entry.line orelse continue;
        const cand = boundedLine(text, limit) orelse continue;
        const suffix = policy.ghostSuffix(line, cand) orelse continue;
        if (!policy.classifyLine(cand)) continue;
        return suffix;
    }
    return null;
}

/// The key sequences the widgets go on. Every sequence keeps the command it held before the plugin took it over while no hint is on the row, so binding them adds nothing but the accept.
const bindings = [_]policy.Binding{
    .{ .keyseq = "\x1b[C", .widget = &acceptForwardChar, .default = .forward_char }, // Right arrow.
    .{ .keyseq = "\x1bOC", .widget = &acceptForwardChar, .default = .forward_char }, // Right arrow in application cursor mode.
    .{ .keyseq = "\x1b[F", .widget = &acceptEndOfLine, .default = .end_of_line }, // End.
    .{ .keyseq = "\x1bOF", .widget = &acceptEndOfLine, .default = .end_of_line }, // End in application cursor mode.
    .{ .keyseq = "\t", .widget = &acceptComplete, .default = .complete }, // Tab (`\C-i`).
    .{ .keyseq = "\r", .widget = &submitLine, .default = .newline }, // Enter (`\C-m`).
    .{ .keyseq = "\n", .widget = &submitLine, .default = .newline }, // Line feed (`\C-j`).
};

/// One row per keymap the widgets go into, each holding the same table, so a lookup goes through the row of the map readline is executing in.
const bindings_by_map: [policy.keymap_count][]const policy.Binding = @splat(&bindings);

/// The emacs map for the default editing mode and vi's insertion map, so a vi-mode line accepts a hint the same way.
fn bindingMaps(s: *const Syms) [policy.keymap_count]abi.Keymap {
    return .{ s.emacs_standard_keymap, s.vi_insertion_keymap };
}

// The plugin's mutable global state, each slot shared by at least two of load, prep, deprep, unload and accept, and every invariant below holding across all of them:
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
var original_prep: ?abi.IntFn = null;
var original_deprep: ?abi.VoidFn = null;
var saved_redisplay: ?abi.VoidFn = null;
var saved_completion: ?abi.AttemptedCompletionFn = null;
var completion_hooked: bool = false;
var saved_bindings: [policy.keymap_count][bindings.len]?abi.CommandFn = @splat(@splat(null));
var hook_written_over: bool = false;
var ghost_painted: bool = false;
var last_tab_command: ?abi.CommandFn = null;

var ghost_buf: [policy.ghost_max_bytes + render.ghost_open.len + render.ghost_close.len]u8 = undefined;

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
fn reportMissing(symbol: []const u8) void {
    var buf: [symbols.missing_symbol_buf_bytes]u8 = undefined;
    if (symbols.missingSymbolMessage(&buf, symbol)) |line| writeStderr(line);
}

/// Names the readline version the shell exports, so a failed `enable -f` says which readline the plugin cannot work with.
fn reportUnsupportedVersion(found: c_int) void {
    var buf: [symbols.unsupported_version_buf_bytes]u8 = undefined;
    if (symbols.unsupportedVersionMessage(&buf, found)) |line| writeStderr(line);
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

/// The whole prompt line, read straight out of `rl_line_buffer` to the `rl_end` bytes readline reports, regardless of where the point is. It is null when readline reports a null buffer, even when `end == 0`, or a negative end, and `""` when `end == 0` over a non-null buffer; the slice aliases readline's live line buffer, so it is valid only until readline next mutates that buffer, and no caller holds it across a readline call. `currentLine` deliberately stops at the point instead.
fn wholeLine(s: *const Syms) ?[]const u8 {
    const buffer = s.line_buffer.* orelse return null;
    const end = s.end.*;
    if (end < 0) return null;
    if (end == 0) return "";
    return buffer[0..@intCast(end)];
}

/// The key sequence readline is executing, or null when readline reports none or reports a negative length.
fn executingKeyseq(s: *const Syms) ?[]const u8 {
    const length = s.key_sequence_length.*;
    if (length <= 0) return null;
    const bytes = s.executing_keyseq.* orelse return null;
    return bytes[0..@intCast(length)];
}

/// Copies the live readline state into the plain guard value `ghostAllowed` decides on. `term_dumb` and `depth` arrive from the caller, so the only state the function reads is the `Syms` it is given and a test can call it without touching the plugin's own globals.
fn guards(s: *const Syms, line: []const u8, term_dumb: bool, depth: usize) policy.Guards {
    const state = s.readline_state.*;
    const point = s.point.*;
    const end = s.end.*;
    return .{
        .done = s.done.* != 0,
        .point = if (point > 0) @intCast(point) else 0,
        .end = if (end > 0) @intCast(end) else 0,
        .searching = state & (abi.rl_state_isearch | abi.rl_state_nsearch | abi.rl_state_search) != 0,
        .completing = state & abi.rl_state_completing != 0,
        .in_signal_handler = state & abi.rl_state_sighandler != 0,
        .char_search = state & abi.rl_state_charsearch != 0,
        .numeric_arg = state & abi.rl_state_numericarg != 0,
        .vi_motion = state & abi.rl_state_vimotion != 0,
        .vi_movement_keymap = s.keymap.* == s.vi_movement_keymap,
        .prep_depth = depth,
        .term_dumb = term_dumb,
        .horizontal_scroll = s.horizontal_scroll_mode.* != 0,
        .line_printable = policy.classifyLine(line),
    };
}

/// The entries `history_list` stores up to `length`, stopping at the first null entry as well, so a `history_length` that does not match the array cannot walk past its terminator.
fn historyEntries(list: [*]const ?*abi.HistEntry, length: c_int) []const ?*abi.HistEntry {
    if (length <= 0) return list[0..0];
    const max: usize = @intCast(length);
    var count: usize = 0;
    while (count < max and list[count] != null) : (count += 1) {}
    return list[0..count];
}

/// The highest index in `entries` whose entry text matches `text` byte for byte, or null when none does; an entry whose `line` is null is skipped, and a null entry ends the walk as in `historyEntries`. The comparison is case-sensitive with no trimming and no pattern matching, so an entry differing in any byte stays. `text` must be non-empty, a precondition `deleteHistoryText` meets by returning before it calls this function, since an empty `text` would match an entry whose stored text is empty.
/// Each entry is read at most `text.len + 1` bytes: `boundedLine` looks for the sentinel inside those bytes, so an entry longer than `text` is passed over without reading on and an entry shorter than it yields a shorter slice that cannot compare equal.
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

/// Deletes every history entry whose text matches `text` byte for byte and returns how many were removed, touching no file; `pick` calls `persistHistory` afterwards when this returns non-zero to write the shortened list out. `text` must be non-empty, which `pick` meets by deriving it from a stored entry, and this function returns early on without reading the list, so no entry whose stored text is empty can be deleted.
/// The text arrives as the picked entry's stored text, which `pick` copies out of the history list, and it matches byte for byte with no adjustment either side, so the entry the user selected is the entry that goes; a command spanning several lines is one stored entry, so the copy matches it whole.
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

/// The ways building the picker's input stream can fail, each with its own diagnostic in `pick`, so an allocation failure is not reported as an entry without text and a history too large for the picker is not reported as either.
const HistoryMarshalError = error{ MissingEntryText, OutOfMemory, HistoryTooLarge };

/// Builds the picker's stdin from `entries` in list order, framed as `wire.parseEntries` reads it, so frame `i` is history index `i`.
/// A null entry ends the list, and an entry with no text is `error.MissingEntryText` rather than a skipped frame, because skipping it would shift every later index; an entry whose text is empty is a zero-length frame, which `parseEntries` keeps as an empty entry, so one blank entry in the history does not break the pick.
/// The whole framed stream is measured before anything is marshalled, NUL terminators included, so a stream larger than `wire.max_input_bytes` is `error.HistoryTooLarge` here: the plugin neither allocates nor writes a stream the picker is documented to refuse, and `pick` names the size rather than leaving a picker that exited without a reply to explain it.
fn marshalHistoryEntries(gpa: std.mem.Allocator, entries: []const ?*abi.HistEntry) HistoryMarshalError![]u8 {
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

/// The lines an entry text occupies when `write_history` writes it followed by a newline: one plus each newline inside the text.
/// It is the unit readline's read side counts — `history_lines_read_from_file` holds the file's non-timestamp physical lines, and `history_lines_in_file` and `read_history_range`'s `from` are offsets in those lines — so the `#<epoch>` lines a timestamped write puts before each entry add nothing, and a text line that looks like a timestamp counts like any other line.
fn countLines(bytes: []const u8) usize {
    return 1 + std.mem.count(u8, bytes, "\n");
}

/// The text of the entry at `index` in the shell's history list, or null when the list is absent or `index` is past the end; the list is bounded by both its null terminator and `history_length`.
fn entryTextAt(s: *const Syms, index: usize) ?[:0]const u8 {
    const list = s.history_list() orelse return null;
    const entries = historyEntries(list, s.history_length.*);
    if (index >= entries.len) return null;
    const entry = entries[index] orelse return null;
    const line = entry.line orelse return null;
    return std.mem.span(line);
}

/// Reloads the in-memory history list from `histfile`, and leaves `history_lines_in_file` as the offset the next `history -n` passes as `read_history_range`'s `from`: the non-timestamp physical lines the read scanned, which is what `history_lines_read_from_file` counts, and 0 when the read failed.
/// The failed read takes 0 rather than the counter, because that counter is read only after a successful read, so a readline that left it at a previous read's value cannot put the offset above the file's start and hide what other shells append; `history_lines_this_session` resets to 0 so the next `history -a` writes nothing again, and `using_history` runs because a read leaves the history position at 0, where the next submitted line would blank entry 1.
fn refreshHistory(s: *const Syms, histfile: [*:0]const u8) void {
    s.clear_history();
    const read_ok = s.read_history(histfile) == 0;
    s.history_lines_in_file.* = if (read_ok) s.history_lines_read_from_file.* else 0;
    s.history_lines_this_session.* = 0;
    s.using_history();
}

/// The line count `history_lines_in_file` has to hold after a rewrite: `countLines` over each entry's text, and nothing for an entry with no text, which `write_history` writes nothing for.
/// `marshalHistoryEntries` fails the whole pick on such an entry, so the skip only covers an entry that loses its line after the marshal, and the `#<epoch>` lines a timestamped write adds count as none because readline counts none of them: on readline 8.2 under bash 5.2.37 a file of 7 timestamped entries, six one-line and one three lines long, reports 9, and a `read_history_range` from 9 reads nothing there while a `from` of 6 reads the three-line entry whole.
fn historyLineCount(entries: []const ?*abi.HistEntry) usize {
    var lines: usize = 0;
    for (entries) |maybe| {
        const entry = maybe orelse break;
        const line = entry.line orelse continue;
        lines += countLines(std.mem.span(line));
    }
    return lines;
}

/// The ways `persistHistory` can fail: `write_history` returned non-zero, so the shortened list did not reach the file.
const HistoryPersistError = error{HistoryWriteFailed};

/// Writes the shortened history list back to `histfile` after a delete and leaves `history_lines_in_file` and `history_lines_this_session` as the next prompt's `history -a` and `history -n` need them, or reports `HistoryWriteFailed` when `write_history` could not write the file.
/// `read_history_range` first pulls what other shells appended since this shell last read the file, starting at `history_lines_in_file`, the offset `history -n` passes as `from`; a missing or unreadable file returns non-zero, which makes the pull best-effort, and `using_history` runs because the pull does not move the history position.
/// The pull sets `history_lines_read_from_file` to the non-timestamp physical lines it scanned from the file's start — readline's read-side count, which bash's own `history -n` copies into `history_lines_in_file` — so a failed pull's counter is not taken and `history_lines_in_file` keeps the offset it held, while a failed `write_history` after a successful pull sets it to the post-pull count so the next `history -n` reads from where the pull left off rather than re-reading what it added.
/// On success `history_lines_in_file` takes `historyLineCount` over the entries written, because readline's read side counts the file's non-timestamp physical lines while its write side counts entries, and that count holds only until the next `history -a` advances the counter one per appended entry: after a multi-line command the counter sits below the file's line count, so a later `history -n` can re-read that command's remaining lines and duplicate them in memory, which is upstream readline behavior the plugin cannot fix.
/// `history_truncate_file` then cuts the file to `HISTFILESIZE` whenever the variable parses to zero or more, keeping the last `limit` of the file's non-timestamp physical lines — the unit of the count it sets, because the resolved symbol is bash's own function of that name and not libreadline's, which counts `#<epoch>` lines too — so the count becomes the smaller of the limit and the lines written; a non-zero return leaves the file at the lines `write_history` wrote and the counter at their full count, because clamping a failed truncation would sit below the file's real line count and let the next `history -n` re-read the tail.
/// `history_lines_this_session` resets to 0 so the next `history -a` appends nothing again.
fn persistHistory(s: *const Syms, histfile: [*:0]const u8) HistoryPersistError!void {
    const pulled = s.read_history_range(histfile, s.history_lines_in_file.*, -1) == 0;
    s.using_history();
    if (s.write_history(histfile) != 0) {
        if (pulled) s.history_lines_in_file.* = s.history_lines_read_from_file.*;
        return error.HistoryWriteFailed;
    }
    const entries = if (s.history_list()) |list| historyEntries(list, s.history_length.*) else &[_]?*abi.HistEntry{};
    var lines = historyLineCount(entries);
    if (s.get_string_value("HISTFILESIZE")) |value| {
        if (std.fmt.parseInt(c_int, std.mem.span(value), 10)) |limit| {
            if (limit >= 0) {
                if (s.history_truncate_file(histfile, limit) == 0) {
                    const keep: usize = @intCast(limit);
                    lines = @min(lines, keep);
                }
            }
        } else |_| {}
    }
    // `history_truncate_file` counts non-timestamp lines and keeps the last `limit` of them, so a limit that falls inside a multi-line command cuts it into a fragment that the file's next reload splits, which is a limit of bash's history file format.
    s.history_lines_in_file.* = @intCast(lines);
    s.history_lines_this_session.* = 0;
    s.using_history();
}

/// The one line `pick` writes when the reload left nothing to pick, whether the shell handed back no history list at all or an empty one.
const empty_history_message = "bash_history_autocomplete: history is empty\n";

/// The most prompt-line bytes `pick` passes the picker in the `wire.query_env_name` environment entry, comfortably below Linux's 128 KiB `MAX_ARG_STRLEN` per-string limit, so an over-long prompt line still starts the picker instead of making `execve` fail with `E2BIG` over that one string. That limit is per string: `argv` and `envp` together are bounded by a quarter of `RLIMIT_STACK`, which the shell's own exported environment also consumes, so under a low stack limit `execve` can still fail with `E2BIG`, and `pick` then writes its start-failure line and leaves the prompt unchanged.
const query_max_bytes: usize = 65536;

/// The `pick` subcommand: reloads the history file, hands every entry to the picker over a NUL-framed stream, and applies the reply; every failure writes at most one diagnostic line naming no history text and returns 0, so a `bind -x` widget never errors the prompt.
/// Accept puts the picked entry on the prompt through `READLINE_LINE` and `READLINE_POINT`, delete removes the picked entry and every byte-equal copy from the history list and rewrites the history file when it removed at least one, so a delete that matches nothing leaves the file untouched, and cancel leaves the prompt alone; every reply follows the reload `refreshHistory` does before the picker runs, which replaces the in-memory list with the history file's contents and so drops any command this shell had not yet appended with `history -a`. A delete of an entry whose stored text is empty writes a diagnostic instead of silently doing nothing, and cancel writes nothing. The prompt is unchanged on every failure except a `READLINE_POINT` that fails after `READLINE_LINE` took, whose message says the line has the picked command.
/// The query is the prompt line, carried to the picker in its environment under `wire.query_env_name` when the prompt line is not empty and left out of that environment when it is empty or readline reports none, cut at `query_max_bytes` bytes, a cut at a byte boundary that can split a multibyte character; a cancel touches no variable and an accept still sets `READLINE_LINE` and `READLINE_POINT` exactly as before.
fn pick(s: *const Syms) c_int {
    const gpa = std.heap.c_allocator;
    const histfile = s.get_string_value("HISTFILE") orelse {
        writeStderr("bash_history_autocomplete: no HISTFILE is set, so there is no history file to read\n");
        return 0;
    };
    refreshHistory(s, histfile);
    const entries = if (s.history_list()) |list| historyEntries(list, s.history_length.*) else &[_]?*abi.HistEntry{};
    if (entries.len == 0) {
        writeStderr(empty_history_message);
        return 0;
    }
    const frames = marshalHistoryEntries(gpa, entries) catch |err| {
        const msg = switch (err) {
            error.MissingEntryText => "bash_history_autocomplete: a history entry has no text\n",
            error.OutOfMemory => "bash_history_autocomplete: out of memory\n",
            error.HistoryTooLarge => "bash_history_autocomplete: the history is larger than the picker accepts\n",
        };
        writeStderr(msg);
        return 0;
    };
    defer gpa.free(frames);
    const picker = spawn.resolvePicker(gpa, if (s.get_string_value("PATH")) |value| std.mem.span(value) else null) catch |err| {
        switch (err) {
            error.OutOfMemory => writeStderr("bash_history_autocomplete: out of memory\n"),
        }
        return 0;
    };
    const picker_path = picker orelse {
        writeStderr("bash_history_autocomplete: bash-fuzzy-history-search is not on PATH\n");
        return 0;
    };
    defer gpa.free(picker_path);
    const line = wholeLine(s) orelse "";
    const query_line = line[0..@min(line.len, query_max_bytes)];
    const owned_query: ?[:0]u8 = if (query_line.len == 0) null else gpa.dupeSentinel(u8, query_line, 0) catch {
        writeStderr("bash_history_autocomplete: out of memory\n");
        return 0;
    };
    defer if (owned_query) |text| gpa.free(text);
    const reply: Reply = switch (spawn.runPicker(picker_path, frames, owned_query)) {
        .reply => |parsed| parsed,
        .failed => |err| {
            writeStderr(outcome.pickerFailureMessage(err));
            return 0;
        },
        .killed => |killed_signal| {
            var line_buf: [96]u8 = undefined;
            writeStderr(outcome.pickerKilledMessage(&line_buf, killed_signal));
            return 0;
        },
    };
    // The shell is blocked inside `pick`, so the history list cannot change between the marshal and this reply: an index past that list can only be one the picker was never sent, which only a foreign or wrapper `bash-fuzzy-history-search` on `PATH` answers with.
    switch (reply) {
        .accept => |index| {
            const text = entryTextAt(s, index) orelse {
                writeStderr("bash_history_autocomplete: the picker answered with an index outside the list it was sent\n");
                return 0;
            };
            const line_copy = strdup(text.ptr) orelse {
                writeStderr("bash_history_autocomplete: out of memory\n");
                return 0;
            };
            defer free(line_copy);
            if (s.bind_variable("READLINE_LINE", line_copy, 0) == null) {
                writeStderr("bash_history_autocomplete: cannot set READLINE_LINE, so the prompt is unchanged\n");
                return 0;
            }
            var point_buf: [32]u8 = undefined;
            // A usize in decimal is at most 20 digits, which with the sentinel fits the 32-byte buffer, so the formatter cannot fail here.
            const point_text = std.mem.printSentinel(&point_buf, "{d}", .{text.len}, 0) catch unreachable;
            const point_copy = strdup(point_text.ptr) orelse {
                writeStderr("bash_history_autocomplete: out of memory\n");
                return 0;
            };
            defer free(point_copy);
            if (s.bind_variable("READLINE_POINT", point_copy, 0) == null) {
                writeStderr("bash_history_autocomplete: cannot set READLINE_POINT, so the prompt line has the picked command and the cursor keeps its old position\n");
                return 0;
            }
        },
        .delete => |index| {
            const text = entryTextAt(s, index) orelse {
                writeStderr("bash_history_autocomplete: the picker answered with an index outside the list it was sent\n");
                return 0;
            };
            if (text.len == 0) {
                writeStderr("bash_history_autocomplete: the picked entry is empty, so there is nothing to delete\n");
                return 0;
            }
            const copy = strdup(text.ptr) orelse {
                writeStderr("bash_history_autocomplete: out of memory\n");
                return 0;
            };
            defer free(copy);
            if (deleteHistoryText(s, std.mem.span(copy)) == 0) return 0;
            persistHistory(s, histfile) catch |err| switch (err) {
                error.HistoryWriteFailed => {
                    writeStderr("bash_history_autocomplete: could not write the history file\n");
                    return 0;
                },
            };
        },
        .cancel => {},
    }
    return 0;
}

/// The suffix of the newest history entry that starts with `line`, or null when history holds none; `history_length` bounds the walk, the array's own null entry ends it, and the list itself may be absent.
fn historyGhost(s: *const Syms, line: []const u8) ?[:0]const u8 {
    const list = s.history_list() orelse return null;
    return findHistoryGhost(line, historyEntries(list, s.history_length.*));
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
    adapters.out(s, render.seq_erase);
}

/// Paints the hint when the guards allow one, history has a match and the columns left on the row can hold part of it; the columns are counted from `_rl_last_c_pos`, the column readline has just left the cursor in.
fn drawGhost(s: *const Syms, term_dumb: bool) void {
    const line = currentLine(s) orelse return;
    if (!policy.ghostAllowed(guards(s, line, term_dumb, prep_depth))) return;
    const suffix = historyGhost(s, line) orelse return;
    const cols = adapters.screenColumns(s);
    const room = @as(i64, cols) - @as(i64, @max(s.last_c_pos.*, 0)) - 1;
    if (room <= 0) return;
    const seq = render.seqGhost(&ghost_buf, suffix, @intCast(room));
    if (seq.len == 0) return;
    adapters.out(s, seq);
    ghost_painted = true;
}

/// The hint a widget accepts: the suffix the line as it stands now extends to, or null when no hint is on the row.
/// It is recomputed from the buffer and the guard table rather than trusted from the bytes painted last, so a key that arrives while the row holds a hint still accepts only what history matches and the guards allow.
fn visibleGhost(s: *const Syms, term_dumb: bool) ?[:0]const u8 {
    if (!ghost_painted) return null;
    const line = currentLine(s) orelse return null;
    if (!policy.ghostAllowed(guards(s, line, term_dumb, prep_depth))) return null;
    return historyGhost(s, line);
}

/// The command a key runs when no hint is on the row: the one `installKeyBindings` displaced for the key sequence readline executed, in the keymap readline is executing.
/// The key sequence decides rather than the widget the two aliases of a key share, so a binding the user put on one of them alone survives the plugin, and a key the plugin captured no command for gets readline's own.
/// The keymap is `_rl_keymap`, the base keymap readline dispatches a key sequence from; `rl_executing_keymap` would not do, since for a multi-key sequence such as `\x1b[F` it holds the last submap instead of the emacs map or vi insertion map the plugin bound the sequence in.
/// With no executed key sequence, or one that matches no binding the plugin took over, the answer is readline's own default.
fn keyFallback(s: *const Syms, default: policy.ReadlineDefault) abi.CommandFn {
    if (executingKeyseq(s)) |executing| {
        const map = s.keymap.*;
        for (bindingMaps(s), 0..) |bound_map, map_index| {
            if (map != bound_map) continue;
            if (policy.bindingIndex(&bindings_by_map, map_index, executing)) |i| {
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
fn acceptOr(s: *const Syms, fallback: abi.CommandFn, count: c_int, key: c_int, term_dumb: bool) Outcome {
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
    const result = acceptOr(s, fallback, count, key, terminalDumb());
    last_tab_command = if (result.accepted) null else fallback;
    return result.status;
}

/// Enter: clears the hint off the row before readline submits, so the dim text is not left behind on the command line, and never accepts: the line runs as typed.
fn submitLine(count: c_int, key: c_int) callconv(.c) c_int {
    const s = if (syms) |*v| v else return 0;
    eraseGhost(s);
    return keyFallback(s, .newline)(count, key);
}

/// Binds `binding.widget` over `binding.keyseq` in `map` and returns the command that was there.
/// A key sequence readline holds as a macro or as another keymap has no command to fall back to, and one readline has not bound has nothing to restore, so both are left as readline has them.
fn replaceBinding(s: *const Syms, map: abi.Keymap, binding: policy.Binding) ?abi.CommandFn {
    var kind: c_int = abi.keymap_kind_unknown;
    const previous = s.function_of_keyseq(binding.keyseq, map, &kind) orelse return null;
    if (kind != abi.keymap_isfunc) return null;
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
    if (s.readline_state.* & abi.rl_state_sighandler != 0) {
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
const usage_message = "bash_history_autocomplete: usage: bash_history_autocomplete pick\n";

/// Writes `usage_message` to stderr and returns the status for a usage error, 2.
fn usageError() c_int {
    writeStderr(usage_message);
    return 2; // Bash's `EX_BADUSAGE`.
}

/// The `bash_history_autocomplete` builtin: with no arguments it succeeds and does nothing, since the hint is drawn by the redisplay hook; `pick` reloads the history file, runs the picker and applies its reply; anything else prints the usage message and fails.
/// Bash hands a builtin only its argument words, with the builtin name left out of the `WordList`, so the first word is the subcommand; `enable -f` under bash 5.2.37 was observed to pass no list at all for a bare `bash_history_autocomplete` and `pick` as the first word for `bash_history_autocomplete pick`.
/// A node whose word is missing, which bash's parser never builds, takes the usage path rather than being dereferenced, so a malformed chain can neither crash the shell nor report a `pick` as successful.
fn builtinDispatch(list: ?*abi.WordList) callconv(.c) c_int {
    const subcommand_node = list orelse return 0; // Bash's `EXECUTION_SUCCESS`.
    const subcommand_desc = subcommand_node.word orelse return usageError();
    const subcommand = subcommand_desc.word orelse return usageError();
    if (!std.mem.eql(u8, std.mem.span(subcommand), "pick")) return usageError();
    if (subcommand_node.next != null) return usageError();
    // Unreachable while the builtin is enabled: `bash_history_autocomplete_builtin_load` returns 0, so bash discards the builtin, when `syms` is null.
    const s = if (syms) |*v| v else return 1; // Bash's `EXECUTION_FAILURE`.
    return pick(s);
}

const bash_history_autocomplete_long_doc = [_]?[*:0]const u8{
    "bash_history_autocomplete with no arguments returns 0 and does nothing; the dim hint at the prompt is drawn by the redisplay hook, not by the builtin.",
    "bash_history_autocomplete pick reloads the history file, runs bash-fuzzy-history-search over the history, starts the picker's search with the text on the prompt and applies its reply: Enter puts the selected command on the prompt, Delete deletes every copy of it from the history and rewrites the history file, and cancel leaves the prompt unchanged; the reload pick does first replaces the in-memory history list with the history file's contents, so a command this shell has not appended with history -a is dropped from the list by any pick. It writes one diagnostic line to stderr and returns 0 when it cannot run the picker, cannot write the history file, or is asked to delete an entry stored with empty text.",
    null,
};

export var bash_history_autocomplete_struct: abi.Builtin = .{
    .name = "bash_history_autocomplete",
    .function = builtinDispatch,
    .flags = 0x01, // `BUILTIN_ENABLED`.
    .long_doc = &bash_history_autocomplete_long_doc,
    .short_doc = "Draw the rest of the newest matching history line in dim text at the prompt",
    .handle = null,
};

/// Bash calls this after `dlopen`; a non-zero return means the builtin is ready to use, and zero makes `enable` report a load failure. A shell whose readline is older than 8.2 fails the load, naming the version it found, before the plugin has touched any readline state; otherwise the wrappers go in once, and the redisplay hook and the widget bindings are installed at the next prompt readline preps, so a second load finds them already in place.
export fn bash_history_autocomplete_builtin_load(name: [*:0]u8) c_int {
    _ = name;
    if (syms == null) {
        switch (symbols.resolveSyms(shell_dlsym)) {
            .ok => |table| syms = table,
            .missing => |symbol| {
                reportMissing(symbol);
                return 0;
            },
        }
    }
    const s = if (syms) |*v| v else return 0;
    const version = s.readline_version.*;
    if (!symbols.versionSupported(version)) {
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

test "the whole prompt line is read from the buffer regardless of the point" {
    var text = "ls -la".*;
    var buffer: ?[*:0]u8 = &text;
    var point: c_int = 4;
    var end: c_int = 6;

    var s = zeroedSyms();
    s.line_buffer = &buffer;
    s.point = &point;
    s.end = &end;

    // The cursor mid-line leaves the whole buffer as the query, where `currentLine` would stop at the point.
    try std.testing.expectEqualStrings("ls -la", wholeLine(&s).?);

    // An empty line is an empty line, while a negative end and a null buffer give no line at all and `pick` passes the picker no query for either.
    end = 0;
    try std.testing.expectEqualStrings("", wholeLine(&s).?);
    end = -1;
    try std.testing.expect(wholeLine(&s) == null);
    end = 6;
    buffer = null;
    try std.testing.expect(wholeLine(&s) == null);
}

test "the guard table reads the readline state bits it is given" {
    var state: c_ulong = 0;
    var point: c_int = 4;
    var end: c_int = 4;
    var done: c_int = 0;
    var horizontal_scroll: c_int = 0;
    var keymap: abi.Keymap = @ptrFromInt(0x1000);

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

    state = abi.rl_state_isearch;
    try std.testing.expect(guards(&s, "git c", false, 1).searching);
    state = abi.rl_state_nsearch;
    try std.testing.expect(guards(&s, "git c", false, 1).searching);
    state = abi.rl_state_search;
    try std.testing.expect(guards(&s, "git c", false, 1).searching);
    state = abi.rl_state_numericarg;
    try std.testing.expect(guards(&s, "git c", false, 1).numeric_arg);
    state = abi.rl_state_completing;
    const completing = guards(&s, "git c", false, 1);
    try std.testing.expect(completing.completing);
    try std.testing.expect(!completing.searching);
    state = abi.rl_state_sighandler;
    try std.testing.expect(guards(&s, "git c", false, 1).in_signal_handler);
    state = abi.rl_state_vimotion;
    try std.testing.expect(guards(&s, "git c", false, 1).vi_motion);
    state = abi.rl_state_charsearch;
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

    var without_line = abi.HistEntry{ .line = null, .timestamp = null, .data = null };
    var older = abi.HistEntry{ .line = older_line, .timestamp = null, .data = null };
    var wide = abi.HistEntry{ .line = wide_line, .timestamp = null, .data = null };
    var newest = abi.HistEntry{ .line = newest_line, .timestamp = null, .data = null };

    // Oldest first, the order `history_list` stores the entries in, with a null entry where the list has a hole.
    const entries = [_]?*abi.HistEntry{ &without_line, &older, null, &wide, &newest };
    try std.testing.expectEqualStrings("newest", findHistoryGhost("echo ", &entries).?);
    try std.testing.expectEqualStrings("ewest", findHistoryGhost("echo n", &entries).?);
    try std.testing.expect(findHistoryGhost("echo newest", &entries) == null);
    try std.testing.expect(findHistoryGhost("zzz", &entries) == null);
    try std.testing.expect(findHistoryGhost("echo old", &entries) == null);

    var long_text = "echo abcdef".*;
    var short_text = "echo abc".*;
    const long_line: [*:0]u8 = &long_text;
    const short_line: [*:0]u8 = &short_text;
    var long = abi.HistEntry{ .line = long_line, .timestamp = null, .data = null };
    var short = abi.HistEntry{ .line = short_line, .timestamp = null, .data = null };

    // The newest entry that matches the line without being longer is passed over for the older one that adds something.
    const nested = [_]?*abi.HistEntry{ &long, &short };
    try std.testing.expectEqualStrings("def", findHistoryGhost("echo abc", &nested).?);

    // A `history_length` past the array's terminator stops at the null entry instead of reading an entry stored past it.
    var ghost_text = "echo ghost".*;
    var stale_text = "echo stale".*;
    var ghost = abi.HistEntry{ .line = &ghost_text, .timestamp = null, .data = null };
    var stale = abi.HistEntry{ .line = &stale_text, .timestamp = null, .data = null };
    const desynced = [_]?*abi.HistEntry{ &ghost, null, &stale };
    try std.testing.expectEqual(@as(usize, 1), historyEntries(&desynced, 3).len);
    try std.testing.expectEqualStrings("ghost", findHistoryGhost("echo ", historyEntries(&desynced, 3)).?);
    try std.testing.expectEqual(@as(usize, 0), historyEntries(&desynced, -1).len);
}

test "a line an accepted hint extends can extend again from an older entry" {
    var oldest_text = "ls -la /tmp".*;
    var middle_text = "ls -la".*;
    var newest_text = "ls".*;
    var oldest = abi.HistEntry{ .line = &oldest_text, .timestamp = null, .data = null };
    var middle = abi.HistEntry{ .line = &middle_text, .timestamp = null, .data = null };
    var newest = abi.HistEntry{ .line = &newest_text, .timestamp = null, .data = null };
    const entries = [_]?*abi.HistEntry{ &oldest, &middle, &newest };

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
    var too_long: [policy.ghost_max_bytes + 3]u8 = @splat('a');
    too_long[policy.ghost_max_bytes + 2] = 0;
    var too_long_entry = abi.HistEntry{ .line = too_long[0 .. policy.ghost_max_bytes + 2 :0], .timestamp = null, .data = null };
    const only_too_long = [_]?*abi.HistEntry{&too_long_entry};
    try std.testing.expect(findHistoryGhost("a", &only_too_long) == null);

    // One byte shorter puts the sentinel inside the bound and the suffix is the longest one a hint draws.
    var fits: [policy.ghost_max_bytes + 2]u8 = @splat('a');
    fits[policy.ghost_max_bytes + 1] = 0;
    var fits_entry = abi.HistEntry{ .line = fits[0 .. policy.ghost_max_bytes + 1 :0], .timestamp = null, .data = null };
    const only_fits = [_]?*abi.HistEntry{&fits_entry};
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes), findHistoryGhost("a", &only_fits).?.len);

    // A candidate that starts with the typed line but is not printable ASCII is passed over for the older entry that is.
    var wide_text = "echo 命令".*;
    var plain_text = "echo w".*;
    var wide = abi.HistEntry{ .line = &wide_text, .timestamp = null, .data = null };
    var plain = abi.HistEntry{ .line = &plain_text, .timestamp = null, .data = null };
    const non_printable_newest = [_]?*abi.HistEntry{ &plain, &wide };
    try std.testing.expectEqualStrings("w", findHistoryGhost("echo ", &non_printable_newest).?);
}

/// The history array the deletion tests walk, oldest first with a null terminator, as `history_list` hands it back.
var fake_delete_history: [8]?*abi.HistEntry = @splat(null);

/// The fake `history_length` the deletion tests' `Syms` points at; the fake `remove_history` updates it as readline updates the real one.
var fake_delete_length: c_int = 0;

/// Stands in for `history_list` in the deletion tests.
fn fakeDeleteHistoryList() callconv(.c) ?[*]?*abi.HistEntry {
    return &fake_delete_history;
}

/// Stands in for a `history_list` that hands back no array at all, as a shell with no history list does.
fn fakeAbsentHistoryList() callconv(.c) ?[*]?*abi.HistEntry {
    return null;
}

/// The indices the fake `remove_history` functions were given, in call order, so a test can see that deletions run newest first; `fakeRemoveHistory` and `fakeAltRemoveHistory` both write into it.
var fake_removed_indices: [8]c_int = undefined;

/// How many of `fake_removed_indices` hold an index, so a test can see how many deletions were asked for.
var fake_removed_count: usize = 0;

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
var fake_freed_count: usize = 0;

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

test "count lines counts the lines an entry text is written as, timestamp lines excluded" {
    // A single-line entry takes one line and each newline inside the text adds one, including a trailing newline: these are the non-timestamp physical lines `read_history_range` counts.
    try std.testing.expectEqual(@as(usize, 1), countLines("echo one"));
    try std.testing.expectEqual(@as(usize, 2), countLines("echo one\necho two"));
    try std.testing.expectEqual(@as(usize, 4), countLines("cat <<EOF\nhi\nEOF\n"));
    // The `#<epoch>` line bash writes before an entry is no entry's text, so nothing here counts one; a text line that itself looks like a timestamp is text, and the function reads no further into the meaning of a line than that.
    try std.testing.expectEqual(@as(usize, 2), countLines("#1700000000\necho one"));
}

/// The calls the fake history functions record, in call order, so a test can see that a step ran and where in the sequence it ran.
const FakeHistoryCall = enum { clear, read, read_range, using, write, truncate };

/// The call log the `refreshHistory` and `persistHistory` tests fill.
var fake_history_calls: [16]FakeHistoryCall = undefined;

/// How many entries of `fake_history_calls` hold a call.
var fake_history_call_count: usize = 0;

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
var fake_histfilesize: ?[*:0]const u8 = null;

/// The counters a reload or a rewrite reads and sets, held where the shell's readline holds them.
var fake_lines_in_file: c_int = 0;
var fake_lines_read_from_file: c_int = 0;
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
fn resetHistoryFileFixture() void {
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
fn historyFileSyms() Syms {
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
fn setFakeHistoryLines(lines: []const [*:0]u8) void {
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

/// A fake `bind_variable` call recorded in order, so a pick test can check the shell variables a reply set.
const FakeBindCall = struct {
    name: [32]u8 = undefined,
    name_len: usize = 0,
    value: [256]u8 = undefined,
    value_len: usize = 0,
};

/// The `bind_variable` calls the last pick recorded, and how many.
var fake_bind_calls: [4]FakeBindCall = undefined;
var fake_bind_count: usize = 0;

/// A non-null address `fakeBindVariable` returns so the binding reports success.
var fake_bind_var: u8 = 0;

fn fakeBindVariable(name: [*:0]const u8, value: [*:0]u8, flags: c_int) callconv(.c) ?*anyopaque {
    _ = flags;
    const n = std.mem.span(name);
    const v = std.mem.span(value);
    std.debug.assert(fake_bind_count < fake_bind_calls.len);
    std.debug.assert(n.len <= fake_bind_calls[0].name.len);
    std.debug.assert(v.len <= fake_bind_calls[0].value.len);
    var call = FakeBindCall{};
    @memcpy(call.name[0..n.len], n);
    call.name_len = n.len;
    @memcpy(call.value[0..v.len], v);
    call.value_len = v.len;
    fake_bind_calls[fake_bind_count] = call;
    fake_bind_count += 1;
    return &fake_bind_var;
}

fn fakeBindName(index: usize) []const u8 {
    return fake_bind_calls[index].name[0..fake_bind_calls[index].name_len];
}

fn fakeBindValue(index: usize) []const u8 {
    return fake_bind_calls[index].value[0..fake_bind_calls[index].value_len];
}

/// The `HISTFILE` and `PATH` the pick fixture's `get_string_value` reports, and the `HISTFILESIZE` it reports through the history file fixture.
var fake_pick_histfile: [*:0]const u8 = "/tmp/pick-hist";
var fake_pick_path: ?[*:0]const u8 = null;

fn fakePickGetStringValue(name: [*:0]const u8) callconv(.c) ?[*:0]const u8 {
    const key = std.mem.span(name);
    if (std.mem.eql(u8, key, "HISTFILE")) return fake_pick_histfile;
    if (std.mem.eql(u8, key, "PATH")) return fake_pick_path;
    if (std.mem.eql(u8, key, "HISTFILESIZE")) return fake_histfilesize;
    return null;
}

/// The prompt line `pickerSyms` reports through `rl_line_buffer` and `rl_end`, with the pointer variable readline's `rl_line_buffer` field points at; a pick test sets it with `setFakePromptLine` and `resetPickFixture` empties it.
var fake_prompt_line_buf: [256:0]u8 = @splat(0);
var fake_prompt_line_ptr: ?[*:0]u8 = &fake_prompt_line_buf;
var fake_prompt_line_end: c_int = 0;

/// Sets the prompt line `pickerSyms` reports to `line`, sentinel-terminated in the file-scope buffer.
fn setFakePromptLine(line: []const u8) void {
    std.debug.assert(line.len < fake_prompt_line_buf.len);
    @memcpy(fake_prompt_line_buf[0..line.len], line);
    fake_prompt_line_buf[line.len] = 0;
    fake_prompt_line_ptr = &fake_prompt_line_buf;
    fake_prompt_line_end = @intCast(line.len);
}

/// Empties the prompt line `pickerSyms` reports, so a pick test that sets no line leaves the picker with no query.
fn resetFakePromptLine() void {
    fake_prompt_line_buf[0] = 0;
    fake_prompt_line_ptr = &fake_prompt_line_buf;
    fake_prompt_line_end = 0;
}

/// Resets the deletion, history-file and binding fixtures so a pick test starts with no recorded calls, no prompt line and no picker path.
fn resetPickFixture() void {
    resetDeleteFixture();
    resetHistoryFileFixture();
    resetFakePromptLine();
    fake_bind_count = 0;
    fake_pick_path = null;
}

/// A `Syms` whose history fields and file functions are the deletion and history-file fixtures, whose `get_string_value` also answers `HISTFILE` and `PATH`, whose `bind_variable` records the shell variables a reply sets, and whose prompt line is the fake line fixture.
fn pickerSyms() Syms {
    var s = historyFileSyms();
    s.get_string_value = &fakePickGetStringValue;
    s.bind_variable = &fakeBindVariable;
    s.line_buffer = &fake_prompt_line_ptr;
    s.end = &fake_prompt_line_end;
    return s;
}

/// Writes an executable `bash-fuzzy-history-search` script into an absolute directory under `tmp` and returns its absolute path as a `PATH` element.
fn makePickerDir(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir, dir_name: []const u8, script: []const u8) ![:0]u8 {
    const io = std.testing.io;
    const mode = std.Io.Dir.Permissions.fromMode(0o755);
    try tmp.dir.createDir(io, dir_name, mode);
    const sub_path = try std.fmt.allocPrint(gpa, "{s}/bash-fuzzy-history-search", .{dir_name});
    defer gpa.free(sub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = script });
    try tmp.dir.setFilePermissions(io, sub_path, mode, .{});
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    return try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ root_buf[0..root_len], dir_name }, 0);
}

/// Writes a `#!/bin/sh` picker into `dir_name` under `tmp` that drains the history stream and records, under the same directory, its argument count in `count`, its first argument verbatim in `arg` and the query its environment carries verbatim in `query`, then replies with a cancel; returns the directory as a `PATH` element. The variable is spelled out in the script rather than taken from this module, so the test fails if the name the plugin sets ever stops being the one the picker reads.
fn makeRecordingPickerDir(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir, dir_name: []const u8) ![:0]u8 {
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];
    const script = try std.fmt.allocPrint(gpa, "#!/bin/sh\ncat >/dev/null || exit 1\nprintf '%s\\n' \"$#\" > '{s}/{s}/count'\nprintf '%s' \"$1\" > '{s}/{s}/arg'\nprintf '%s' \"$BASH_HISTORY_AUTOCOMPLETE_QUERY\" > '{s}/{s}/query'\nprintf 'c\\n'\n", .{ root, dir_name, root, dir_name, root, dir_name });
    defer gpa.free(script);
    return makePickerDir(gpa, tmp, dir_name, script);
}

/// A `pick` call's status and the diagnostic bytes it wrote to stderr.
const PickResult = struct {
    status: c_int,
    message: []const u8,
};

// The pipe, duplicate, close and read calls a pick test makes around one `pick` call.
extern "c" fn pipe(fds: [*]c_int) c_int;
extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;

/// Redirects stderr to a pipe around one `pick` call, restores it, and returns the status and the diagnostic bytes read into `buf`.
fn pickCapturingStderr(s: *const Syms, buf: []u8) PickResult {
    var fds: [2]c_int = undefined;
    std.debug.assert(pipe(&fds) == 0);
    const saved = std.c.dup(std.posix.STDERR_FILENO);
    std.debug.assert(saved >= 0);
    std.debug.assert(dup2(fds[1], std.posix.STDERR_FILENO) >= 0);
    _ = close(fds[1]);
    const status = pick(s);
    _ = dup2(saved, std.posix.STDERR_FILENO);
    _ = close(saved);
    var len: usize = 0;
    while (len < buf.len) {
        const n = read(fds[0], buf[len..].ptr, buf.len - len);
        if (n <= 0) break;
        len += @intCast(n);
    }
    _ = close(fds[0]);
    return .{ .status = status, .message = buf[0..len] };
}

extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;

/// Whether this test process has no child left to reap, so a `runPicker` path that forgot its `waitChild` fails the test.
fn noChildrenLeft() bool {
    var status: c_int = 0;
    const rc = waitpid(-1, &status, 1); // `WNOHANG`.
    return rc == -1 and std.posix.errno(rc) == .CHILD;
}

test "pick maps accept, delete and cancel replies from a real child" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const accept_dir = try makePickerDir(gpa, &tmp, "accept", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'a1\\n'\n");
    defer gpa.free(accept_dir);
    const delete_dir = try makePickerDir(gpa, &tmp, "delete", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'd1\\n'\n");
    defer gpa.free(delete_dir);
    const cancel_dir = try makePickerDir(gpa, &tmp, "cancel", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'c\\n'\n");
    defer gpa.free(cancel_dir);

    var echo_one = "echo one".*;
    var multi = "cat <<EOF\nhi\nEOF".*;
    var echo_two = "echo two".*;
    var out_buf: [256]u8 = undefined;

    // Accept: index 1 is the multi-line entry, and its exact bytes go to READLINE_LINE while READLINE_POINT gets its byte length.
    resetPickFixture();
    defer resetPickFixture();
    setFakeHistoryLines(&.{ &echo_one, &multi, &echo_two });
    fake_lines_read_from_file = 4;
    fake_pick_path = accept_dir.ptr;
    var s = pickerSyms();
    var result = pickCapturingStderr(&s, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);
    try std.testing.expectEqual(@as(usize, 2), fake_bind_count);
    try std.testing.expectEqualStrings("READLINE_LINE", fakeBindName(0));
    try std.testing.expectEqualStrings("cat <<EOF\nhi\nEOF", fakeBindValue(0));
    try std.testing.expectEqualStrings("READLINE_POINT", fakeBindName(1));
    try std.testing.expectEqualStrings("16", fakeBindValue(1));
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 3), fake_delete_length);
    try std.testing.expect(std.mem.indexOfScalar(FakeHistoryCall, fake_history_calls[0..fake_history_call_count], .write) == null);
    try std.testing.expect(noChildrenLeft());

    // Delete: index 1 goes, the list shrinks to two entries, and persistHistory writes the shortened list and sets the file offset to its two lines.
    resetPickFixture();
    setFakeHistoryLines(&.{ &echo_one, &multi, &echo_two });
    fake_lines_read_from_file = 4;
    fake_pick_path = delete_dir.ptr;
    result = pickCapturingStderr(&s, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);
    try std.testing.expectEqual(@as(usize, 0), fake_bind_count);
    try std.testing.expectEqual(@as(usize, 1), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 1), fake_removed_indices[0]);
    try std.testing.expectEqual(@as(c_int, 2), fake_delete_length);
    try std.testing.expectEqualStrings("echo one", std.mem.span(fake_delete_history[0].?.line.?));
    try std.testing.expectEqualStrings("echo two", std.mem.span(fake_delete_history[1].?.line.?));
    try std.testing.expectEqualSlices(FakeHistoryCall, &.{ .clear, .read, .using, .read_range, .using, .write, .using }, fake_history_calls[0..fake_history_call_count]);
    try std.testing.expectEqual(@as(c_int, 2), fake_lines_in_file);
    try std.testing.expect(noChildrenLeft());

    // Cancel: no binding, no removal and no write, though the reload before the picker has already run.
    resetPickFixture();
    setFakeHistoryLines(&.{ &echo_one, &multi, &echo_two });
    fake_lines_read_from_file = 4;
    fake_pick_path = cancel_dir.ptr;
    result = pickCapturingStderr(&s, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);
    try std.testing.expectEqual(@as(usize, 0), fake_bind_count);
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 3), fake_delete_length);
    try std.testing.expectEqualSlices(FakeHistoryCall, &.{ .clear, .read, .using }, fake_history_calls[0..fake_history_call_count]);
    try std.testing.expectEqual(@as(c_int, 4), fake_lines_in_file);
    try std.testing.expect(noChildrenLeft());
}

test "pick reports an out-of-range index, an empty entry delete and a picker that cannot execute" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const accept_past_dir = try makePickerDir(gpa, &tmp, "accept_past", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'a99\\n'\n");
    defer gpa.free(accept_past_dir);
    const delete_past_dir = try makePickerDir(gpa, &tmp, "delete_past", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'd99\\n'\n");
    defer gpa.free(delete_past_dir);
    const delete_empty_dir = try makePickerDir(gpa, &tmp, "delete_empty", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'd0\\n'\n");
    defer gpa.free(delete_empty_dir);
    const broken_dir = try makePickerDir(gpa, &tmp, "broken", "not an executable image\n");
    defer gpa.free(broken_dir);

    var echo_one = "echo one".*;
    var empty_text = "".*;
    var echo_two = "echo two".*;
    var out_buf: [256]u8 = undefined;

    resetPickFixture();
    defer resetPickFixture();
    setFakeHistoryLines(&.{ &echo_one, &echo_two });
    fake_pick_path = accept_past_dir.ptr;
    var s = pickerSyms();

    // An accept index past the list, which only a picker that was never sent that index can answer with, writes the out-of-range line and touches no variable.
    var result = pickCapturingStderr(&s, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picker answered with an index outside the list it was sent\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), fake_bind_count);

    // The delete branch writes the same line for an index past the list.
    resetPickFixture();
    setFakeHistoryLines(&.{ &echo_one, &echo_two });
    fake_pick_path = delete_past_dir.ptr;
    result = pickCapturingStderr(&s, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picker answered with an index outside the list it was sent\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);

    // Deleting an entry whose stored text is empty reports it and leaves the list and the file untouched, so no write_history call is made.
    resetPickFixture();
    setFakeHistoryLines(&.{ &empty_text, &echo_one });
    fake_pick_path = delete_empty_dir.ptr;
    result = pickCapturingStderr(&s, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picked entry is empty, so there is nothing to delete\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 2), fake_delete_length);
    try std.testing.expectEqualSlices(FakeHistoryCall, &.{ .clear, .read, .using }, fake_history_calls[0..fake_history_call_count]);

    // A picker resolvePicker accepted but execve cannot run exits 127, which pick reports as the exec-failure line rather than as a missing reply.
    resetPickFixture();
    setFakeHistoryLines(&.{ &echo_one, &echo_two });
    fake_pick_path = broken_dir.ptr;
    result = pickCapturingStderr(&s, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: could not start the picker\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), fake_bind_count);
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);
    try std.testing.expect(noChildrenLeft());
}

test "pick hands the prompt line to a real child in its environment, not in its arguments" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    resetPickFixture();
    defer resetPickFixture();
    var echo_one = "echo one".*;
    var echo_two = "echo two".*;
    setFakeHistoryLines(&.{ &echo_one, &echo_two });
    fake_lines_read_from_file = 2;

    const argv_dir = try makeRecordingPickerDir(gpa, &tmp, "argv");
    defer gpa.free(argv_dir);
    fake_pick_path = argv_dir.ptr;

    const line = "git\tsta\n\xff ";
    setFakePromptLine(line);

    var out_buf: [256]u8 = undefined;
    var s = pickerSyms();
    const result = pickCapturingStderr(&s, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);

    // The picker receives the whole line byte for byte in the variable the plugin sets in its environment, with the newline, tab, trailing space and non-UTF-8 byte intact.
    const query = try tmp.dir.readFileAlloc(io, "argv/query", gpa, .limited(1024));
    defer gpa.free(query);
    try std.testing.expectEqualStrings(line, query);
    // Its argv carries no query at all, so the prompt line appears nowhere in its command line.
    const count = try tmp.dir.readFileAlloc(io, "argv/count", gpa, .limited(16));
    defer gpa.free(count);
    try std.testing.expectEqualStrings("0\n", count);
    const arg = try tmp.dir.readFileAlloc(io, "argv/arg", gpa, .limited(1024));
    defer gpa.free(arg);
    try std.testing.expectEqualStrings("", arg);
    try std.testing.expect(noChildrenLeft());
}

test "pick cuts a prompt line longer than the bound to it and still starts the picker" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    resetPickFixture();
    defer resetPickFixture();
    var echo_one = "echo one".*;
    setFakeHistoryLines(&.{&echo_one});
    fake_lines_read_from_file = 1;

    const over_dir = try makeRecordingPickerDir(gpa, &tmp, "over");
    defer gpa.free(over_dir);
    fake_pick_path = over_dir.ptr;

    // A line twice the bound, cycling through the alphabet so a cut anywhere but the bound shows in the query the child reads.
    const over_long = try gpa.allocSentinel(u8, query_max_bytes * 2, 0);
    defer gpa.free(over_long);
    for (over_long, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 26));
    fake_prompt_line_ptr = over_long.ptr;
    fake_prompt_line_end = @intCast(over_long.len);

    var out_buf: [256]u8 = undefined;
    var s = pickerSyms();
    const result = pickCapturingStderr(&s, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);

    // The picker starts with no argument, the variable in its environment holds the first `query_max_bytes` bytes of the line, and `execve` does not fail with `E2BIG`.
    const count = try tmp.dir.readFileAlloc(io, "over/count", gpa, .limited(16));
    defer gpa.free(count);
    try std.testing.expectEqualStrings("0\n", count);
    const arg = try tmp.dir.readFileAlloc(io, "over/arg", gpa, .limited(16));
    defer gpa.free(arg);
    try std.testing.expectEqualStrings("", arg);
    // The read is capped one byte above the bound, so a query carrying the whole line would be a read failure rather than a mismatch.
    const query = try tmp.dir.readFileAlloc(io, "over/query", gpa, .limited(query_max_bytes + 1));
    defer gpa.free(query);
    try std.testing.expectEqualStrings(over_long[0..query_max_bytes], query);
    try std.testing.expect(noChildrenLeft());
}

test "pick leaves the picker's environment without a query when the prompt line is empty" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    resetPickFixture();
    defer resetPickFixture();
    var echo_one = "echo one".*;
    setFakeHistoryLines(&.{&echo_one});
    fake_lines_read_from_file = 1;

    const empty_dir = try makeRecordingPickerDir(gpa, &tmp, "empty");
    defer gpa.free(empty_dir);
    fake_pick_path = empty_dir.ptr;
    setFakePromptLine("");

    var out_buf: [256]u8 = undefined;
    var s = pickerSyms();
    const result = pickCapturingStderr(&s, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);

    // The picker receives no argument and no query: `$#` is 0, `$1` expands to nothing and the variable is unset.
    const count = try tmp.dir.readFileAlloc(io, "empty/count", gpa, .limited(16));
    defer gpa.free(count);
    try std.testing.expectEqualStrings("0\n", count);
    const arg = try tmp.dir.readFileAlloc(io, "empty/arg", gpa, .limited(16));
    defer gpa.free(arg);
    try std.testing.expectEqualStrings("", arg);
    const query = try tmp.dir.readFileAlloc(io, "empty/query", gpa, .limited(16));
    defer gpa.free(query);
    try std.testing.expectEqualStrings("", query);
    try std.testing.expect(noChildrenLeft());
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

/// Builds the argument `WordList` chain bash hands a builtin over `words`, with the builtin name left out: node `i` holds word `i`, and the last node's `next` is null, so an empty `words` yields null as bash passes no node.
/// This chain is the shape `builtinDispatch`'s doc states `enable -f` under bash 5.2.37 was observed to pass.
fn argList(words: []const [*:0]u8, nodes: []abi.WordList, descs: []abi.WordDesc) ?*abi.WordList {
    if (words.len == 0) return null;
    for (words, 0..) |word, i| {
        descs[i] = .{ .word = word, .flags = 0 };
        nodes[i] = .{ .next = if (i + 1 < words.len) &nodes[i + 1] else null, .word = &descs[i] };
    }
    return &nodes[0];
}

test "bare bash_history_autocomplete succeeds and pick with extra arguments is a usage error" {
    resetHookState();
    defer resetHookState();
    resetDeleteFixture();
    defer resetDeleteFixture();
    syms = deletionSyms();

    var pick_word = "pick".*;
    var extra = "extra".*;
    var bogus_word = "bogus".*;
    var nodes: [2]abi.WordList = undefined;
    var descs: [2]abi.WordDesc = undefined;

    // No node at all is a bare `bash_history_autocomplete`, which succeeds and does nothing.
    try std.testing.expectEqual(@as(c_int, 0), builtinDispatch(null));

    // `pick` takes no arguments, so a second word is a usage error.
    var extra_args = [_][*:0]u8{ &pick_word, &extra };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(argList(&extra_args, &nodes, &descs)));

    // A word that is not `pick` is a usage error on its own, with no second word to blame.
    var bogus_args = [_][*:0]u8{&bogus_word};
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(argList(&bogus_args, &nodes, &descs)));

    // None of them touched the history list.
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);
    try std.testing.expectEqual(@as(usize, 0), fake_freed_count);
    try std.testing.expectEqual(@as(c_int, 2), fake_delete_length);
}

test "a node without a word takes the usage path" {
    resetHookState();
    defer resetHookState();
    resetDeleteFixture();
    defer resetDeleteFixture();
    syms = deletionSyms();

    // No node at all is a bare `bash_history_autocomplete`, which succeeds and does nothing.
    try std.testing.expectEqual(@as(c_int, 0), builtinDispatch(null));

    // A subcommand node whose word is missing cannot be `pick`, so it fails with the usage status instead of dereferencing nothing.
    var wordless_subcommand = abi.WordList{ .next = null, .word = null };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&wordless_subcommand));

    var wordless_desc = abi.WordDesc{ .word = null, .flags = 0 };
    var desc_without_word = abi.WordList{ .next = null, .word = &wordless_desc };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&desc_without_word));

    // None of the malformed chains touched the history list.
    try std.testing.expectEqual(@as(usize, 0), fake_removed_count);
    try std.testing.expectEqual(@as(usize, 0), fake_freed_count);
    try std.testing.expectEqual(@as(c_int, 2), fake_delete_length);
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
var fake_history = [_]?*abi.HistEntry{null};

fn fakeHistoryList() callconv(.c) ?[*]?*abi.HistEntry {
    return &fake_history;
}

/// Stands in for `rl_get_screen_size`, handing out the terminal size the paint test arranged.
var fake_rows: c_int = 0;
var fake_cols: c_int = 0;

fn fakeGetScreenSize(rows: *c_int, cols: *c_int) callconv(.c) void {
    rows.* = fake_rows;
    cols.* = fake_cols;
}

/// `long ftell (FILE *)`: the paint test's in-memory stream reports how many bytes `adapters.out` has written to it.
extern "c" fn ftell(stream: *anyopaque) c_long;

/// The bytes the paint test's stream holds: the port writes through `fwrite`, so the fixture needs a real `FILE *`, and `fmemopen` keeps what it writes in memory instead of in a file the test would have to create somewhere writable.
var fake_out_buf: [ghost_buf.len + render.seq_erase.len]u8 = undefined;

/// The in-memory stream the paint test opens as the shell's `stdout`, which is what `rl_outstream` holds.
var fake_out_stream: ?*std.c.FILE = null;

/// How far into that buffer the test has already looked, so each drain hands back only what the port wrote since the last one.
var fake_out_drained: usize = 0;

/// The bytes the port has written to the fake stream since the last drain; it flushes after every write, so the buffer and the stream's position agree and readline's buffering cannot hide a write.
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
    var entry = abi.HistEntry{ .line = &entry_text, .timestamp = null, .data = null };
    var history_length: c_int = 1;
    var state: c_ulong = 0;
    var done: c_int = 0;
    var horizontal_scroll: c_int = 0;
    var keymap: abi.Keymap = @ptrFromInt(0x1000);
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
    var entry = abi.HistEntry{ .line = &entry_text, .timestamp = null, .data = null };
    var history_length: c_int = 1;
    var state: c_ulong = 0;
    var done: c_int = 0;
    var horizontal_scroll: c_int = 0;
    var keymap: abi.Keymap = @ptrFromInt(0x1000);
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

    // The last name the table asks the shell for is the one that goes missing, so the pass resolves every other symbol before it gives up.
    var fake: FakeDlsym = .{ .missing = "rl_readline_version" };
    shell_dlsym = .{ .ctx = @ptrCast(&fake), .f = fakeDlsym };

    try std.testing.expectEqual(@as(c_int, 0), bash_history_autocomplete_builtin_load(&name));
    try std.testing.expect(syms == null);
    try std.testing.expect(!term_hooked);
}

test "a shell whose readline is older than 8.2 fails the load and 8.2 or newer loads and installs the wrappers" {
    resetHookState();
    defer resetHookState();

    var version: c_int = 0x0801;
    var fake = fakeHookedSyms();
    fake.readline_version = &version;
    var name = "bash_history_autocomplete".*;

    // Readline 8.1 and older fail the load and leave the shell's hooks as it found them.
    for ([_]c_int{ 0x0801, 0x0800 }) |rejected| {
        version = rejected;
        syms = fake;
        try std.testing.expectEqual(@as(c_int, 0), bash_history_autocomplete_builtin_load(&name));
        try std.testing.expect(syms == null);
        try std.testing.expect(!term_hooked);
        try std.testing.expect(fake_prep_slot == &fakePrepOriginal);
        try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);
    }

    // Readline 8.2, later 8.x releases and a higher major all load and install the wrappers, since only the lower bound is checked.
    for ([_]c_int{ abi.readline_version_min, 0x0803, 0x0804, 0x0900, 0x0a00 }) |accepted| {
        resetHookState();
        version = accepted;
        syms = fake;
        try std.testing.expectEqual(@as(c_int, 1), bash_history_autocomplete_builtin_load(&name));
        try std.testing.expect(term_hooked);
        try std.testing.expect(fake_prep_slot == &ourPrep);
        try std.testing.expect(fake_deprep_slot == &ourDeprep);
    }
}

/// Stands in for the shell's exported symbol table: every name resolves to the same address except `missing`, which resolves to nothing.
const FakeDlsym = struct {
    missing: [*:0]const u8,
};

/// A cell whose address every other symbol resolves to; the load casts a resolved address and never dereferences one before the version gate.
var fake_symbol_cell: u64 = 0;

fn fakeDlsym(ctx: *const anyopaque, name: [*:0]const u8) ?*anyopaque {
    const fake: *const FakeDlsym = @ptrCast(@alignCast(ctx));
    if (std.mem.eql(u8, std.mem.span(name), std.mem.span(fake.missing))) return null;
    return @ptrCast(&fake_symbol_cell);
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
var fake_redisplay_slot: abi.VoidFn = &fakeRedisplayOriginal;
var fake_completion_slot: ?abi.AttemptedCompletionFn = &fakeCompletionOriginal;
var fake_prep_slot: abi.IntFn = &fakePrepOriginal;
var fake_deprep_slot: abi.VoidFn = &fakeDeprepOriginal;

/// Stands in for readline's `rl_last_func`: readline writes the command it dispatched there once that command returns, and a test reads it back to see what the plugin left for the next command.
var fake_last_func_slot: ?abi.CommandFn = &fakeBoundWidget;

/// The keymap addresses the fake `Syms` hands out; only their distinctness matters.
const fake_emacs_map: abi.Keymap = @ptrFromInt(0x1000);
const fake_vi_map: abi.Keymap = @ptrFromInt(0x2000);
const fake_vi_movement_map: abi.Keymap = @ptrFromInt(0x3000);

/// `ISKMAP` and `ISMACR` from `keymaps.h`: a keymap entry holding another keymap or a macro, neither of which is a command the plugin can put back.
const keymap_iskmap: c_int = 1;
const keymap_ismacr: c_int = 2;

const FakeKey = struct {
    keyseq: [*:0]const u8,
    map: abi.Keymap,
    widget: abi.CommandFn,
    kind: c_int,
};

var fake_keys: [policy.keymap_count * bindings.len]FakeKey = undefined;
var fake_keys_len: usize = 0;

/// Stands in for `rl_function_of_keyseq`: it reports the entry the key sequence and keymap name, with the type readline would report for it.
fn fakeFunctionOfKeyseq(keyseq: [*:0]const u8, map: abi.Keymap, kind: ?*c_int) callconv(.c) ?abi.CommandFn {
    for (fake_keys[0..fake_keys_len]) |entry| {
        if (entry.keyseq != keyseq or entry.map != map) continue;
        if (kind) |slot| slot.* = entry.kind;
        return entry.widget;
    }
    return null;
}

/// Stands in for `rl_bind_keyseq_in_map`: it rebinds the entry as a command and ends at 0 for success as readline does.
fn fakeBindKeyseqInMap(keyseq: [*:0]const u8, widget: abi.CommandFn, map: abi.Keymap) callconv(.c) c_int {
    for (fake_keys[0..fake_keys_len]) |*entry| {
        if (entry.keyseq != keyseq or entry.map != map) continue;
        entry.widget = widget;
        entry.kind = abi.keymap_isfunc;
        return 0;
    }
    return -1;
}

/// The fake keymap entry for `keyseq` in `map`.
fn fakeKey(keyseq: [*:0]const u8, map: abi.Keymap) *FakeKey {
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
                .kind = abi.keymap_isfunc,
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
    shell_dlsym = real_dlsym;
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
    var keymap: abi.Keymap = fake_emacs_map;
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
    var keymap: abi.Keymap = fake_emacs_map;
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
    try std.testing.expectEqual(@as(?abi.CommandFn, &fakeFallback), fake_last_func_slot);

    // The second Tab follows this same widget running the same completion command, so the plugin puts that command back in the slot before calling it, which is the value readline's completion code compares against.
    fake_last_func_slot = &acceptComplete;
    try std.testing.expectEqual(@as(c_int, 0), acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, &fakeMenuComplete), fake_last_func_slot);

    // A Tab after any other command is a first attempt again, even though the Tab before that one was this widget.
    fake_last_func_slot = &fakeFallback;
    try std.testing.expectEqual(@as(c_int, 0), acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, &fakeFallback), fake_last_func_slot);

    // A Tab whose predecessor ran a different command does not repeat it: the plugin compares the command it is about to run, so a fallback that changed between two Tabs starts a first attempt.
    last_tab_command = &fakeFallback;
    fake_last_func_slot = &acceptComplete;
    try std.testing.expectEqual(@as(c_int, 0), acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, &acceptComplete), fake_last_func_slot);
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
    state = abi.rl_state_sighandler;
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
    try std.testing.expectEqual(@as(c_long, render.seq_erase.len), fake_completion_written);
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
