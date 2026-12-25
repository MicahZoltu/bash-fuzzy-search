//! The bash-history-autocomplete hint plugin, a bash loadable builtin that draws the rest of the newest matching history line in dim text at the prompt and provides the `pick` subcommand, which reloads the history file, runs `bash-fuzzy-history-search` over a NUL-framed entry stream, and applies its reply inside the shell.
//!
//! The contract this file rests on: a load verifies readline's version and the symbols `Raw` in `src/bash/syms.zig` resolves, and every other property of bash and readline named below is taken on trust.
//! It assumes Linux on LP64 with glibc 2.34 or newer, where `dlsym` lives in libc and needs no `libdl`, and bash 5.2 or newer with readline 8.2 or newer, whose LP64 C struct layouts it mirrors by hand in `src/bash/abi.zig`; only readline's version is checked at load, and only against the 8.2 lower bound, so the bash-side layouts and readline's internals are assumed and a newer readline loads with its layouts unverified.
//! It also assumes `HISTTIMEFORMAT` is set, so bash marks each entry's boundary in the history file and a command spanning several lines reloads as one entry.
//! A load under a readline older than 8.2, as `rl_readline_version` reports it, fails, naming the version it found, and a load also fails, naming the symbol, when the shell exports no address for any symbol in `Raw`: those include the readline history functions `clear_history`, `read_history`, `read_history_range`, `using_history`, `write_history`, `history_truncate_file`, `remove_history`, `free_history_entry`, `history_list`, `where_history` and `history_set_pos`, bash's `get_string_value` and `bind_variable`, and the counters `history_lines_in_file`, `history_lines_read_from_file` and `history_lines_this_session`, so a shell that exports no address for any one of them loses the hint as well. `history_lines_in_file` and `history_lines_this_session` are bash's alone, where libreadline 8.2 exports neither, while `history_lines_read_from_file` lives in readline and libreadline 8.2 exports it: the bash measured here links readline statically (`ldd /bin/bash` lists only libtinfo and libc), so `nm -D /bin/bash` lists all three counters and `RTLD_DEFAULT` resolves its own copies.
//! `pick` allocates its frame buffer, the picker path and the query copy with the allocator the builtin hands it, the C allocator, and the copies it hands to `bind_variable` and `deleteHistoryText` with `strdup`, each freed once its call returns; the pointer array and entry string that carry the query to the picker in its environment are allocated in `buildPickerEnvp` and freed in `runPicker` unless that allocation fails, when the query entry goes into a small buffer in `runPicker`'s own frame, or is left out when it does not fit there, and nothing is owned, and every buffer the plugin owns is freed before it returns.
//! `rl_point`, `rl_end`, `rl_key_sequence_length` and `history_length` are read from readline's live state and checked as far as those values allow: `currentLine` returns null when `point <= 0` or `end < point`, `wholeLine` returns null when readline reports a null buffer, whatever `end` is, or `end < 0`, and `""` when `end == 0` over a non-null buffer, `guards` clamps both non-negative, `keyFallback` reads the key sequence readline reports only when its length matches the binding's, and the history walk stops at the array's null entry as well as at `history_length`, so a desynced length cannot walk past the terminator.
//! What stays taken on trust, none of which a check inside the process can verify:
//! - That readline's history functions act on the list `history_list` reports and on the position readline keeps for it, and that calling them from a builtin, including from inside a `bind -x` widget while readline is mid-dispatch, is safe because bash's own `history -r`, `history -d`, `history -a` and `history -w` make the same calls.
//! - That `history_length` agrees with that list at the instant of the call and that every entry's `line` is a NUL-terminated string, so a comparison that reads no further than the byte after the text it looks for stays inside the entry and no entry text holds a NUL byte that would blur a frame boundary.
//! - That `history_lines_in_file` is the offset `history -n` passes as `from`, and that `history_lines_read_from_file` is the non-timestamp physical line count readline sets from the file's start on each read, which `history -n` copies into `history_lines_in_file` after that read, so that unit is the read side's while `history -a` advances the same counter one per appended entry and leaves it below the file's physical line count after a multi-line command, and that the counters `refreshHistory` and `persistHistory` set are the ones `history -a` and `history -n` read.
//! - That `bind_variable ("READLINE_LINE", ...)` and `bind_variable ("READLINE_POINT", ...)` inside `bind -x` replace the prompt line and place the cursor at the point.
//! - That `rl_line_buffer` holds the `rl_end` bytes readline reports there and `rl_executing_keyseq` holds the `rl_key_sequence_length` bytes it reports.
//! - That the prompt line `pick` passes to the picker is readline's C string, so no NUL byte appears in it and the environment entry `execve` carries cannot be truncated at one; `pick` cuts it at `query_max_bytes` bytes, well inside Linux's per-string limit, though `argv` and `envp` together are bounded by a quarter of `RLIMIT_STACK` that the shell's own environment also consumes, so under a low stack limit `execve` can still fail with `E2BIG`.
//! - That the frame write to the picker, the reply read from it and the wait for it to exit have no timeout, so a picker that never reads its stdin, never writes a reply and never exits, including a different `bash-fuzzy-history-search` earlier on `PATH`, blocks the shell until it does.
//! - That bash and readline keep the LP64 layouts mirrored above unchanged and readline only appends to its `RL_STATE_*` block, in every newer release the load accepts, so the offsets and the bit values taken from bash 5.2 and readline 8.2 stay valid.

const std = @import("std");
const abi = @import("bash/abi.zig");
const ports = @import("bash/ports.zig");
const symbols = @import("bash/syms.zig");
const policy = @import("hint/policy.zig");
const render = @import("hint/render.zig");
const readline = @import("plugin/session.zig");
const pick = @import("plugin/pick.zig");
const store = @import("history/store.zig");

const Session = readline.Session;
const Syms = symbols.Syms;

// The libc entry points each file calls, declared beside the code calling them: this file declares the `dlsym` the load resolves through, `src/bash/adapters.zig` the two the output port writes through, `src/proc/spawn.zig` the pipes, fork, execve and wait of the picker child, `src/plugin/session.zig` `getenv`, `src/plugin/pick.zig` the stderr write and the two copies a reply is handed, and the tests of each file the ones their fixtures call themselves.
// `writeStderr` reads `std.posix.errno`, and the tests reach `dup`, `fmemopen`, `fclose` and `FILE` through `std.c` and declare `ftell`, `pipe`, `dup2`, `close`, `read` and `waitpid` beside their fixtures; all of them consult libc only because `build.zig` links libc, so the plugin's dependence on libc outlives these declarations.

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

/// The plugin's whole mutable state, which the `callconv(.c)` thunks below forward readline's calls to.
var session: Session = .{ .entry_points = .{
    .prep = &ourPrep,
    .deprep = &ourDeprep,
    .redisplay = &ourRedisplay,
    .attempted_completion = &ourAttemptedCompletion,
    .accept_forward_char = &acceptForwardChar,
    .accept_end_of_line = &acceptEndOfLine,
    .accept_complete = &acceptComplete,
    .submit_line = &submitLine,
} };

/// `rl_prep_term_function`: readline has just taken the terminal.
fn ourPrep(meta_flag: c_int) callconv(.c) void {
    session.prep(meta_flag);
}

/// `rl_deprep_term_function`: readline is giving the terminal back.
fn ourDeprep() callconv(.c) void {
    session.deprep();
}

/// `rl_redisplay_function` while the plugin owns the redisplay.
fn ourRedisplay() callconv(.c) void {
    session.redisplay();
}

/// `rl_attempted_completion_function` while the plugin owns the completion hook.
fn ourAttemptedCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    return session.attemptedCompletion(text, start, end);
}

/// Right arrow: the widget the plugin binds over the key.
fn acceptForwardChar(count: c_int, key: c_int) callconv(.c) c_int {
    return session.acceptForwardChar(count, key);
}

/// End: the widget the plugin binds over the key.
fn acceptEndOfLine(count: c_int, key: c_int) callconv(.c) c_int {
    return session.acceptEndOfLine(count, key);
}

/// Tab: the widget the plugin binds over the key.
fn acceptComplete(count: c_int, key: c_int) callconv(.c) c_int {
    return session.acceptComplete(count, key);
}

/// Enter: the widget the plugin binds over the key.
fn submitLine(count: c_int, key: c_int) callconv(.c) c_int {
    return session.submitLine(count, key);
}

/// Writes the one line naming the symbol the shell does not export, so a failed `enable -f` says which readline symbol the plugin could not resolve.
fn reportMissing(symbol: []const u8) void {
    var buf: [symbols.missing_symbol_buf_bytes]u8 = undefined;
    if (symbols.missingSymbolMessage(&buf, symbol)) |line| pick.writeStderr(line);
}

/// Names the readline version the shell exports, so a failed `enable -f` says which readline the plugin cannot work with.
fn reportUnsupportedVersion(found: c_int) void {
    var buf: [symbols.unsupported_version_buf_bytes]u8 = undefined;
    if (symbols.unsupportedVersionMessage(&buf, found)) |line| pick.writeStderr(line);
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
    pick.writeStderr(usage_message);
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
    // Unreachable while the builtin is enabled: `bash_history_autocomplete_builtin_load` returns 0, so bash discards the builtin, when `session.syms` is null.
    const s = if (session.syms) |*v| v else return 1; // Bash's `EXECUTION_FAILURE`.
    return pick.pick(s, std.heap.c_allocator);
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
    if (session.syms == null) {
        switch (symbols.resolveSyms(shell_dlsym)) {
            .ok => |table| session.syms = table,
            .missing => |symbol| {
                reportMissing(symbol);
                return 0;
            },
        }
    }
    const s = if (session.syms) |*v| v else return 0;
    const version = s.readline_version.*;
    if (!symbols.versionSupported(version)) {
        reportUnsupportedVersion(version);
        session.syms = null;
        return 0;
    }
    session.installTermHooks(s);
    return 1;
}

/// The one line the unload writes when a readline slot it installed into holds another function now; it names no address, so the diagnostic carries nothing of the shell's layout.
const unload_unsafe_note = "bash_history_autocomplete: a readline hook this plugin installed has since been replaced, so the replacement still calls into this library once it is unloaded; exit this shell instead of unloading the plugin\n";

/// Bash calls this on `enable -d`; the ABI has no status return. Every readline slot the plugin replaced is put back, so the shell keeps a usable prompt after the plugin leaves.
/// A slot another party has written over since cannot be put back, and the shell's `dlclose` cannot be taken back once it runs, so the unload leaves that slot as it is and says so on stderr, whether the overwrite was seen now or recorded by an earlier deprep.
export fn bash_history_autocomplete_builtin_unload(name: [*:0]u8) void {
    _ = name;
    const s = if (session.syms) |*v| v else return;
    const stuck = session.restoreTermHooks(s);
    if (stuck or session.hook_written_over) pick.writeStderr(unload_unsafe_note);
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

    try std.testing.expectEqualStrings("ls -", readline.currentLine(&s).?);

    point = 6;
    try std.testing.expectEqualStrings("ls -la", readline.currentLine(&s).?);

    point = 0;
    try std.testing.expect(readline.currentLine(&s) == null);

    point = 7;
    try std.testing.expect(readline.currentLine(&s) == null);
    point = 4;
    end = 3;
    try std.testing.expect(readline.currentLine(&s) == null);
    end = 6;

    buffer = null;
    try std.testing.expect(readline.currentLine(&s) == null);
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

    const idle = readline.guards(&s, "git c", false, 1);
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
    try std.testing.expect(readline.guards(&s, "git c", true, 1).term_dumb);
    try std.testing.expect(!readline.guards(&s, "git \x7f", false, 1).line_printable);

    state = abi.rl_state_isearch;
    try std.testing.expect(readline.guards(&s, "git c", false, 1).searching);
    state = abi.rl_state_nsearch;
    try std.testing.expect(readline.guards(&s, "git c", false, 1).searching);
    state = abi.rl_state_search;
    try std.testing.expect(readline.guards(&s, "git c", false, 1).searching);
    state = abi.rl_state_numericarg;
    try std.testing.expect(readline.guards(&s, "git c", false, 1).numeric_arg);
    state = abi.rl_state_completing;
    const completing = readline.guards(&s, "git c", false, 1);
    try std.testing.expect(completing.completing);
    try std.testing.expect(!completing.searching);
    state = abi.rl_state_sighandler;
    try std.testing.expect(readline.guards(&s, "git c", false, 1).in_signal_handler);
    state = abi.rl_state_vimotion;
    try std.testing.expect(readline.guards(&s, "git c", false, 1).vi_motion);
    state = abi.rl_state_charsearch;
    try std.testing.expect(readline.guards(&s, "git c", false, 1).char_search);
    state = 0;

    done = 1;
    try std.testing.expect(readline.guards(&s, "git c", false, 1).done);
    done = 0;

    point = 2;
    try std.testing.expectEqual(@as(usize, 2), readline.guards(&s, "git c", false, 1).point);
    point = 4;

    end = 0;
    try std.testing.expectEqual(@as(usize, 0), readline.guards(&s, "git c", false, 1).end);
    end = 4;

    horizontal_scroll = 1;
    try std.testing.expect(readline.guards(&s, "git c", false, 1).horizontal_scroll);
    horizontal_scroll = 0;

    keymap = @ptrFromInt(0x2000);
    try std.testing.expect(readline.guards(&s, "git c", false, 1).vi_movement_keymap);

    // The session depth is an argument of the table, not something it reads out of the plugin's own state.
    try std.testing.expectEqual(@as(usize, 2), readline.guards(&s, "git c", false, 2).prep_depth);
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
    store.resetDeleteFixture();
    defer store.resetDeleteFixture();
    session.syms = store.deletionSyms();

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
    try std.testing.expectEqual(@as(usize, 0), store.fake_removed_count);
    try std.testing.expectEqual(@as(usize, 0), store.fake_freed_count);
    try std.testing.expectEqual(@as(c_int, 2), store.fake_delete_length);
}

test "a node without a word takes the usage path" {
    resetHookState();
    defer resetHookState();
    store.resetDeleteFixture();
    defer store.resetDeleteFixture();
    session.syms = store.deletionSyms();

    // No node at all is a bare `bash_history_autocomplete`, which succeeds and does nothing.
    try std.testing.expectEqual(@as(c_int, 0), builtinDispatch(null));

    // A subcommand node whose word is missing cannot be `pick`, so it fails with the usage status instead of dereferencing nothing.
    var wordless_subcommand = abi.WordList{ .next = null, .word = null };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&wordless_subcommand));

    var wordless_desc = abi.WordDesc{ .word = null, .flags = 0 };
    var desc_without_word = abi.WordList{ .next = null, .word = &wordless_desc };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&desc_without_word));

    // None of the malformed chains touched the history list.
    try std.testing.expectEqual(@as(usize, 0), store.fake_removed_count);
    try std.testing.expectEqual(@as(usize, 0), store.fake_freed_count);
    try std.testing.expectEqual(@as(c_int, 2), store.fake_delete_length);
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
var fake_out_buf: [readline.ghost_buf_bytes + render.seq_erase.len]u8 = undefined;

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

    session.ghost_painted = false;
    session.prep_depth = 1;
    defer {
        session.ghost_painted = false;
        session.prep_depth = 0;
    }

    // No hint on the row: the key runs readline's own command and the line is left alone.
    const fellBack = session.acceptOr(&s, &fakeFallback, 1, 'C', false);
    try std.testing.expect(!fellBack.accepted);
    try std.testing.expectEqual(@as(c_int, 42), fellBack.status);
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);
    try std.testing.expectEqual(@as(usize, 0), fake_inserted_len);

    // A hint on the row: the line grows by the rest of the history entry, the point ends after it and the hint record is cleared.
    session.ghost_painted = true;
    const accepted = session.acceptOr(&s, &fakeFallback, 1, 'C', false);
    try std.testing.expect(accepted.accepted);
    try std.testing.expectEqual(@as(c_int, 0), accepted.status);
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);
    try std.testing.expectEqualStrings("llo world", fake_inserted[0..fake_inserted_len]);
    try std.testing.expectEqual(@as(c_int, 16), fake_end);
    try std.testing.expectEqual(@as(c_int, 16), fake_point);
    try std.testing.expect(!session.ghost_painted);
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

    session.ghost_painted = false;
    session.prep_depth = 1;
    defer {
        session.ghost_painted = false;
        session.prep_depth = 0;
        session.clearGhostBuf();
        _ = std.c.fclose(stream);
        fake_out_stream = null;
    }

    fake_out_drained = 0;
    var written: [readline.ghost_buf_bytes + 16]u8 = undefined;

    // Six columns are left after the cursor column, one short of the right edge: the seven byte suffix is cut to six, and the hint is dimmed between the cursor save and restore.
    fake_rows = 24;
    fake_cols = 14;
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo wo\x1b[0m\x1b8", fakeOutDrain(&written));

    // Erasing the hint takes it off the row, and the whole suffix fits when the row is wide enough.
    session.eraseGhost(&s);
    try std.testing.expectEqualStrings("\x1b[K", fakeOutDrain(&written));
    fake_cols = 80;
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo world\x1b[0m\x1b8", fakeOutDrain(&written));

    // The last column on the row is left for the cursor, so nothing is drawn there: the previous hint stays on the row and nothing reaches the stream.
    last_c_pos = 79;
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqual(@as(usize, 0), fakeOutDrain(&written).len);

    // A dumb terminal draws nothing either, and the record of the hint on the row stays as it was.
    last_c_pos = 7;
    session.drawGhost(&s, true);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqual(@as(usize, 0), fakeOutDrain(&written).len);
}

test "a process that exports no readline symbol fails the load instead of half-loading" {
    resetHookState();
    var name = "bash_history_autocomplete".*;

    // The last name the table asks the shell for is the one that goes missing, so the pass resolves every other symbol before it gives up.
    var fake: FakeDlsym = .{ .missing = "rl_readline_version" };
    shell_dlsym = .{ .ctx = @ptrCast(&fake), .f = fakeDlsym };

    try std.testing.expectEqual(@as(c_int, 0), bash_history_autocomplete_builtin_load(&name));
    try std.testing.expect(session.syms == null);
    try std.testing.expect(!session.term_hooked);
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
        session.syms = fake;
        try std.testing.expectEqual(@as(c_int, 0), bash_history_autocomplete_builtin_load(&name));
        try std.testing.expect(session.syms == null);
        try std.testing.expect(!session.term_hooked);
        try std.testing.expect(fake_prep_slot == &fakePrepOriginal);
        try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);
    }

    // Readline 8.2, later 8.x releases and a higher major all load and install the wrappers, since only the lower bound is checked.
    for ([_]c_int{ abi.readline_version_min, 0x0803, 0x0804, 0x0900, 0x0a00 }) |accepted| {
        resetHookState();
        version = accepted;
        session.syms = fake;
        try std.testing.expectEqual(@as(c_int, 1), bash_history_autocomplete_builtin_load(&name));
        try std.testing.expect(session.term_hooked);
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

var fake_keys: [policy.keymap_count * readline.binding_count]FakeKey = undefined;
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
    for (readline.bindingMaps(s)) |map| {
        for (readline.bindings(session.entry_points)) |binding| {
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
    session.syms = null;
    shell_dlsym = real_dlsym;
    session.prep_depth = 0;
    session.term_hooked = false;
    session.original_prep = null;
    session.original_deprep = null;
    session.saved_redisplay = null;
    session.saved_completion = null;
    session.completion_hooked = false;
    session.saved_bindings = @splat(@splat(null));
    session.hook_written_over = false;
    session.ghost_painted = false;
    session.last_tab_command = null;
    fake_prep_slot = &fakePrepOriginal;
    fake_deprep_slot = &fakeDeprepOriginal;
    fake_redisplay_slot = &fakeRedisplayOriginal;
    fake_completion_slot = &fakeCompletionOriginal;
    fake_redisplay_calls = 0;
    fake_last_func_slot = &fakeBoundWidget;
}

/// Installs the plugin's terminal hooks into a fake readline and points `session.syms` at it, standing for a shell that loaded the plugin and is about to reach its first prompt.
fn loadFakePlugin() *Syms {
    resetHookState();
    session.syms = fakeHookedSyms();
    const s = if (session.syms) |*v| v else unreachable;
    fillFakeKeys(s);
    session.installTermHooks(s);
    return s;
}

test "a repeated prep keeps the pointers it saved and two depreps unwind the depth and restore them" {
    resetHookState();
    defer resetHookState();
    _ = loadFakePlugin();

    // The outermost prep displaces the pointers readline had, saves them and binds the widgets.
    fake_prep_slot(0);
    try std.testing.expectEqual(@as(usize, 1), session.prep_depth);
    try std.testing.expect(fake_redisplay_slot == &ourRedisplay);
    try std.testing.expect(session.saved_redisplay.? == &fakeRedisplayOriginal);
    try std.testing.expect(fake_completion_slot == &ourAttemptedCompletion);
    try std.testing.expect(session.saved_completion.? == &fakeCompletionOriginal);
    for (session.saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell.? == &fakeBoundWidget);
    }

    // A prep that repeats inside the outermost session only counts depth: the saved pointers stay the ones readline had rather than the plugin's own hooks, and the recorded bindings stay readline's commands.
    fake_prep_slot(0);
    try std.testing.expectEqual(@as(usize, 2), session.prep_depth);
    try std.testing.expect(session.saved_redisplay.? == &fakeRedisplayOriginal);
    try std.testing.expect(fake_redisplay_slot == &ourRedisplay);
    try std.testing.expect(session.saved_completion.? == &fakeCompletionOriginal);
    try std.testing.expect(fake_completion_slot == &ourAttemptedCompletion);
    for (session.saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell.? == &fakeBoundWidget);
    }

    // The inner deprep ends only the nested session: the outermost one is still live, so its hooks stay in place.
    fake_deprep_slot();
    try std.testing.expectEqual(@as(usize, 1), session.prep_depth);
    try std.testing.expect(fake_redisplay_slot == &ourRedisplay);
    try std.testing.expect(fake_completion_slot == &ourAttemptedCompletion);

    // The outermost deprep puts every pointer and every binding back and forgets what it saved.
    fake_deprep_slot();
    try std.testing.expectEqual(@as(usize, 0), session.prep_depth);
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOriginal);
    try std.testing.expect(fake_completion_slot == &fakeCompletionOriginal);
    try std.testing.expect(session.saved_redisplay == null);
    try std.testing.expect(session.saved_completion == null);
    for (fake_keys[0..fake_keys_len]) |entry| try std.testing.expect(entry.widget == &fakeBoundWidget);
    for (session.saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell == null);
    }
}

test "an unload during a live session resets the depth and restores the redisplay and completion slots" {
    resetHookState();
    defer resetHookState();
    _ = loadFakePlugin();

    fake_prep_slot(0);
    try std.testing.expectEqual(@as(usize, 1), session.prep_depth);

    // The live session reaches no deprep, so the unload itself has to leave the depth where the next load expects it and put back every slot the prep took.
    var name = "bash_history_autocomplete".*;
    bash_history_autocomplete_builtin_unload(&name);

    try std.testing.expectEqual(@as(usize, 0), session.prep_depth);
    try std.testing.expect(!session.term_hooked);
    try std.testing.expect(fake_prep_slot == &fakePrepOriginal);
    try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOriginal);
    try std.testing.expect(fake_completion_slot == &fakeCompletionOriginal);
    for (fake_keys[0..fake_keys_len]) |entry| try std.testing.expect(entry.widget == &fakeBoundWidget);
    for (session.saved_bindings) |row| {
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
    for (readline.bindings(session.entry_points)) |binding| {
        if (std.mem.eql(u8, std.mem.span(binding.keyseq), "\t")) macro_binding = binding.keyseq;
        if (std.mem.eql(u8, std.mem.span(binding.keyseq), "\x1b[C")) keymap_binding = binding.keyseq;
    }
    const macro_keyseq = macro_binding orelse return error.TestExpectedBinding;
    const keymap_keyseq = keymap_binding orelse return error.TestExpectedBinding;
    fakeKey(macro_keyseq, fake_emacs_map).kind = keymap_ismacr;
    fakeKey(keymap_keyseq, fake_vi_map).kind = keymap_iskmap;

    // The second install stands for a prep that repeats: it leaves the recorded commands where the outermost install put them.
    session.installKeyBindings(s);
    session.installKeyBindings(s);

    for (readline.bindingMaps(s), 0..) |map, map_index| {
        for (readline.bindings(session.entry_points), 0..) |binding, i| {
            const entry = fakeKey(binding.keyseq, map);
            const skipped = (map == fake_emacs_map and binding.keyseq == macro_keyseq) or (map == fake_vi_map and binding.keyseq == keymap_keyseq);
            if (skipped) {
                try std.testing.expect(entry.widget == &fakeBoundWidget);
                try std.testing.expect(session.saved_bindings[map_index][i] == null);
                continue;
            }
            try std.testing.expect(entry.widget == binding.widget);
            try std.testing.expect(session.saved_bindings[map_index][i].? == &fakeBoundWidget);
        }
    }

    session.restoreKeyBindings(s);
    for (fake_keys[0..fake_keys_len]) |entry| try std.testing.expect(entry.widget == &fakeBoundWidget);
    for (session.saved_bindings) |row| {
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
    session.ghost_painted = false;
    session.prep_depth = 1;
    defer session.prep_depth = 0;

    // With nothing captured for Right arrow the key runs readline's own command, `fakeBoundWidget`, which returns 0.
    executing_keyseq = "\x1b[C";
    key_sequence_length = 3;
    try std.testing.expectEqual(@as(c_int, 0), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 0), fake_fallbacks);

    // A command the plugin displaced on Right arrow in the emacs map is the one the key runs instead.
    session.saved_bindings[0][0] = &fakeFallback;
    try std.testing.expectEqual(@as(c_int, 42), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);

    // The matching key in the vi insertion map carries its own displaced command, so a key readline is executing there runs that one rather than the emacs map's.
    session.saved_bindings[1][0] = &fakeBoundWidget;
    keymap = fake_vi_map;
    try std.testing.expectEqual(@as(c_int, 0), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), fake_fallbacks);

    session.saved_bindings[1][0] = &fakeFallback;
    try std.testing.expectEqual(@as(c_int, 42), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 2), fake_fallbacks);

    // The alias the plugin captured nothing for keeps readline's own command for that key rather than the command saved for the alias the same widget holds, and the other alias keeps its own saved command.
    keymap = fake_emacs_map;
    session.saved_bindings[0][0] = &fakeFallback;
    executing_keyseq = "\x1bOC";
    try std.testing.expectEqual(@as(c_int, 0), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 2), fake_fallbacks);
    executing_keyseq = "\x1b[C";
    try std.testing.expectEqual(@as(c_int, 42), acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 3), fake_fallbacks);

    // Two aliases that had different commands before the plugin took them each keep their own: End in application cursor mode runs the command the user put there, while `\x1b[F` runs the one it had.
    session.saved_bindings[0][2] = &fakeBoundWidget;
    session.saved_bindings[0][3] = &fakeFallback;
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
    session.saved_bindings[0][5] = &fakeFallback;
    session.saved_bindings[0][6] = &fakeBoundWidget;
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
    session.ghost_painted = false;
    session.prep_depth = 1;
    defer session.prep_depth = 0;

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
    session.last_tab_command = &fakeFallback;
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
    try std.testing.expect(!session.restoreTermHooks(s));
    try std.testing.expect(fake_prep_slot == &fakePrepOriginal);
    try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOriginal);
    try std.testing.expect(fake_completion_slot == &fakeCompletionOriginal);

    // A redisplay hook written over the plugin's stays where that party put it, and the restore reports that the plugin's hook is still reachable from it.
    resetHookState();
    const redisplay_syms = loadFakePlugin();
    fake_prep_slot(0);
    fake_redisplay_slot = &fakeRedisplayOther;
    try std.testing.expect(session.restoreTermHooks(redisplay_syms));
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOther);
    try std.testing.expect(fake_prep_slot == &fakePrepOriginal);

    // The same for a prep hook written over the plugin's.
    resetHookState();
    const prep_syms = loadFakePlugin();
    fake_prep_slot(0);
    fake_prep_slot = &fakePrepOther;
    try std.testing.expect(session.restoreTermHooks(prep_syms));
    try std.testing.expect(fake_prep_slot == &fakePrepOther);
    try std.testing.expect(fake_deprep_slot == &fakeDeprepOriginal);

    // And for a completion hook written over the plugin's.
    resetHookState();
    const completion_syms = loadFakePlugin();
    fake_prep_slot(0);
    fake_completion_slot = &fakeCompletionOther;
    try std.testing.expect(session.restoreTermHooks(completion_syms));
    try std.testing.expect(fake_completion_slot == &fakeCompletionOther);

    // The same overwrite seen by the deprep of a session that then ends: the deprep forgets the pointers it saved and has nobody to tell, so the record it leaves is what makes the later unload warn instead of unloading under a wrapper that still calls into the library.
    resetHookState();
    _ = loadFakePlugin();
    fake_prep_slot(0);
    fake_redisplay_slot = &fakeRedisplayOther;
    fake_deprep_slot();
    try std.testing.expectEqual(@as(usize, 0), session.prep_depth);
    try std.testing.expect(fake_redisplay_slot == &fakeRedisplayOther);
    try std.testing.expect(session.saved_redisplay == null);
    var unload_name = "bash_history_autocomplete".*;
    bash_history_autocomplete_builtin_unload(&unload_name);
    try std.testing.expect(session.hook_written_over);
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
    @memset(&session.ghost_buf, 'a');
    session.ghost_painted = true;
    state = abi.rl_state_sighandler;
    fake_redisplay_slot();
    try std.testing.expectEqual(@as(usize, 1), fake_redisplay_calls);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 'a'), session.ghost_buf[0]);

    // The normal redisplay erases the hint and clears the scratch buffer before readline redraws.
    state = 0;
    fake_redisplay_slot();
    try std.testing.expectEqual(@as(usize, 2), fake_redisplay_calls);
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), session.ghost_buf[0]);
}

test "the hint scratch buffer is all zeroes after an erase and after the session's hooks are restored" {
    resetHookState();
    defer resetHookState();
    const s = loadFakePlugin();
    var outstream: ?*anyopaque = null;
    s.outstream = &outstream;

    const zeros: [readline.ghost_buf_bytes]u8 = @splat(0);

    // A session that ends while a hint is still on the row clears the buffer as it restores the hooks.
    @memset(&session.ghost_buf, 'a');
    session.ghost_painted = true;
    session.prep_depth = 1;
    try std.testing.expect(!session.restoreTermHooks(s));
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqualSlices(u8, &zeros, &session.ghost_buf);

    // Erasing the hint off the row clears it as well.
    @memset(&session.ghost_buf, 'a');
    session.ghost_painted = true;
    session.prep_depth = 1;
    session.eraseGhost(s);
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqualSlices(u8, &zeros, &session.ghost_buf);
    session.prep_depth = 0;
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
        session.ghost_painted = false;
        session.prep_depth = 0;
        session.clearGhostBuf();
        _ = std.c.fclose(stream);
        fake_out_stream = null;
    }
    fake_out_drained = 0;
    var written: [readline.ghost_buf_bytes + 16]u8 = undefined;

    // A completion attempt arrives while a hint is on the row: the erase is on the shell's stream by the time the shell's function looks for matches, that function gets the arguments readline gave the hook, and its answer goes back to readline untouched.
    session.saved_completion = &fakeCompletionRecording;
    @memset(&session.ghost_buf, 'a');
    session.ghost_painted = true;
    session.prep_depth = 1;
    const answer = ourAttemptedCompletion("ls fooba", 3, 8);
    try std.testing.expectEqual(@as(c_long, render.seq_erase.len), fake_completion_written);
    try std.testing.expectEqualStrings("\x1b[K", fakeOutDrain(&written));
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), session.ghost_buf[0]);
    try std.testing.expectEqual(@as(usize, 1), fake_completion_calls);
    try std.testing.expectEqualStrings("ls fooba", std.mem.span(fake_completion_text));
    try std.testing.expectEqual(@as(c_int, 3), fake_completion_start);
    try std.testing.expectEqual(@as(c_int, 8), fake_completion_end);
    const expected: ?*anyopaque = @ptrCast(&fake_completion_answer);
    try std.testing.expectEqual(expected, answer);

    // No hint of this plugin is on the row: nothing goes to the stream and the scratch buffer is left alone, while the shell's function still runs.
    session.ghost_painted = false;
    @memset(&session.ghost_buf, 'a');
    _ = ourAttemptedCompletion("ls fooba", 3, 8);
    try std.testing.expectEqual(@as(usize, 0), fakeOutDrain(&written).len);
    try std.testing.expectEqual(@as(usize, 2), fake_completion_calls);
    try std.testing.expectEqual(@as(u8, 'a'), session.ghost_buf[0]);

    // The shell had no completion function of its own: readline is told so, which is what makes it fall back to its own filename completion, and the hint still went off the row first.
    session.saved_completion = null;
    session.ghost_painted = true;
    @memset(&session.ghost_buf, 'a');
    try std.testing.expectEqual(@as(?*anyopaque, null), ourAttemptedCompletion("ls fooba", 3, 8));
    try std.testing.expectEqualStrings("\x1b[K", fakeOutDrain(&written));
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), session.ghost_buf[0]);
    try std.testing.expectEqual(@as(usize, 2), fake_completion_calls);
}
