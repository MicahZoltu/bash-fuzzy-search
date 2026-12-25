//! The bash-history-autocomplete hint plugin, a bash loadable builtin that draws the rest of a matching history line or a `cd`/`ls` directory name in dim text at the prompt and provides the `pick` subcommand, which reloads the history file, runs `bash-fuzzy-history-search` over a NUL-framed entry stream, and applies its reply inside the shell.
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
//! - That the frame write to the picker, the reply read from it and the wait for it to exit have no timeout, so a picker that never reads its stdin, never writes a reply and never exits, including a different `bash-fuzzy-history-search` earlier on `PATH`, blocks the shell until it does; the hint's listing helper never blocks the prompt, since the parent drains its pipe non-blocking and abandons it after a few keystrokes, and the child's 2-second alarm ends a lister stuck on a wedged mount.
//! - That bash and readline keep the LP64 layouts mirrored above unchanged and readline only appends to its `RL_STATE_*` block, in every newer release the load accepts, so the offsets and the bit values taken from bash 5.2 and readline 8.2 stay valid.

const std = @import("std");
const abi = @import("bash/abi.zig");
const ports = @import("bash/ports.zig");
const symbols = @import("bash/syms.zig");
const readline = @import("plugin/session.zig");
const pick = @import("plugin/pick.zig");

const fake_history = @import("testing/fake_history.zig");
const fake_readline = @import("testing/fake_readline.zig");

const Session = readline.Session;
const Syms = symbols.Syms;

// The libc entry points each file calls, declared beside the code calling them: this file declares the `dlsym` the load resolves through, `src/bash/adapters.zig` the two the output port writes through, `src/proc/spawn.zig` the pipes, fork, execve and wait of the picker child, `src/dir/child.zig` the open, alarm, signal and write of the listing helper, `src/dir/spawn.zig` the pipe, fork, fcntl, read and wait that keep the parent non-blocking, `src/plugin/session.zig` `getenv`, `src/plugin/pick.zig` the stderr write and the two copies a reply is handed, `src/testing/fake_readline.zig` `ftell`, `src/testing/picker_child.zig` `waitpid`, and the tests of `src/plugin/pick.zig` the pipe, duplicate, close and read calls they make around one `pick`.
// `writeStderr` reads `std.posix.errno`, and the tests reach `dup`, `fmemopen`, `fclose` and `FILE` through `std.c`; all of them consult libc only because `build.zig` links libc, so the plugin's dependence on libc outlives these declarations.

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

/// The `callconv(.c)` thunks readline calls, in the table a session holds and compares its hook slots and key bindings against.
const entry_points: readline.EntryPoints = .{
    .prep = &ourPrep,
    .deprep = &ourDeprep,
    .redisplay = &ourRedisplay,
    .attempted_completion = &ourAttemptedCompletion,
    .accept_forward_char = &acceptForwardChar,
    .accept_end_of_line = &acceptEndOfLine,
    .accept_complete = &acceptComplete,
    .submit_line = &submitLine,
};

/// The plugin's whole mutable state, which the `callconv(.c)` thunks below forward readline's calls to.
var session: Session = .{ .entry_points = entry_points };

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

/// Puts the plugin's state back to what a freshly loaded plugin finds, and forgets the resolved symbols and the fake the load went through, so no test inherits the last one's hooks, depth, bindings or symbol table.
fn resetSession() void {
    session = .{ .entry_points = entry_points };
    shell_dlsym = real_dlsym;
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
    defer resetSession();
    var one_text = "echo one".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ &one_text, &one_text });
    session = .{ .entry_points = entry_points, .syms = h.syms() };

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
    try std.testing.expectEqual(@as(usize, 0), h.removed_count);
    try std.testing.expectEqual(@as(usize, 0), h.freed_count);
    try std.testing.expectEqual(@as(c_int, 2), h.length);
}

test "a node without a word takes the usage path" {
    defer resetSession();
    var one_text = "echo one".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ &one_text, &one_text });
    session = .{ .entry_points = entry_points, .syms = h.syms() };

    // No node at all is a bare `bash_history_autocomplete`, which succeeds and does nothing.
    try std.testing.expectEqual(@as(c_int, 0), builtinDispatch(null));

    // A subcommand node whose word is missing cannot be `pick`, so it fails with the usage status instead of dereferencing nothing.
    var wordless_subcommand = abi.WordList{ .next = null, .word = null };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&wordless_subcommand));

    var wordless_desc = abi.WordDesc{ .word = null, .flags = 0 };
    var desc_without_word = abi.WordList{ .next = null, .word = &wordless_desc };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&desc_without_word));

    // None of the malformed chains touched the history list.
    try std.testing.expectEqual(@as(usize, 0), h.removed_count);
    try std.testing.expectEqual(@as(usize, 0), h.freed_count);
    try std.testing.expectEqual(@as(c_int, 2), h.length);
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

test "a process that exports no readline symbol fails the load instead of half-loading" {
    defer resetSession();
    var name = "bash_history_autocomplete".*;

    // The last name the table asks the shell for is the one that goes missing, so the pass resolves every other symbol before it gives up.
    var fake: FakeDlsym = .{ .missing = "rl_readline_version" };
    shell_dlsym = .{ .ctx = @ptrCast(&fake), .f = fakeDlsym };

    try std.testing.expectEqual(@as(c_int, 0), bash_history_autocomplete_builtin_load(&name));
    try std.testing.expect(session.syms == null);
    try std.testing.expect(!session.term_hooked);
}

test "a shell whose readline is older than 8.2 fails the load and 8.2 or newer loads and installs the wrappers" {
    defer resetSession();
    var r: fake_readline.FakeReadline = .{};
    var name = "bash_history_autocomplete".*;

    // Readline 8.1 and older fail the load and leave the shell's hooks as it found them.
    for ([_]c_int{ 0x0801, 0x0800 }) |rejected| {
        r.reset();
        r.readline_version = rejected;
        session = .{ .entry_points = entry_points, .syms = r.syms() };
        try std.testing.expectEqual(@as(c_int, 0), bash_history_autocomplete_builtin_load(&name));
        try std.testing.expect(session.syms == null);
        try std.testing.expect(!session.term_hooked);
        try std.testing.expect(r.prep_slot == &fake_readline.originalPrep);
        try std.testing.expect(r.deprep_slot == &fake_readline.originalDeprep);
    }

    // Readline 8.2, later 8.x releases and a higher major all load and install the wrappers, since only the lower bound is checked.
    for ([_]c_int{ abi.readline_version_min, 0x0803, 0x0804, 0x0900, 0x0a00 }) |accepted| {
        r.reset();
        r.readline_version = accepted;
        session = .{ .entry_points = entry_points, .syms = r.syms() };
        try std.testing.expectEqual(@as(c_int, 1), bash_history_autocomplete_builtin_load(&name));
        try std.testing.expect(session.term_hooked);
        try std.testing.expect(r.prep_slot == &ourPrep);
        try std.testing.expect(r.deprep_slot == &ourDeprep);
    }
}

/// Puts the plugin's state back to a freshly loaded one over the fake readline `r`, with the plugin's term hooks in the slots a load puts them, standing for a shell that loaded the plugin and is about to reach its first prompt.
fn installLoadedPlugin(r: *fake_readline.FakeReadline) *Syms {
    resetSession();
    session = .{ .entry_points = entry_points, .syms = r.syms() };
    const s = if (session.syms) |*v| v else unreachable;
    session.installTermHooks(s);
    return s;
}

test "an unload during a live session resets the depth and restores the redisplay and completion slots" {
    defer resetSession();
    var r: fake_readline.FakeReadline = .{};
    _ = installLoadedPlugin(&r);

    session.prep(0);
    try std.testing.expectEqual(@as(usize, 1), session.prep_depth);

    // The live session reaches no deprep, so the unload itself has to leave the depth where the next load expects it and put back every slot the prep took.
    var name = "bash_history_autocomplete".*;
    bash_history_autocomplete_builtin_unload(&name);

    try std.testing.expectEqual(@as(usize, 0), session.prep_depth);
    try std.testing.expect(!session.term_hooked);
    try std.testing.expect(r.prep_slot == &fake_readline.originalPrep);
    try std.testing.expect(r.deprep_slot == &fake_readline.originalDeprep);
    try std.testing.expect(r.redisplay_slot == &fake_readline.originalRedisplay);
    try std.testing.expect(r.completion_slot == &fake_readline.originalCompletion);
}

test "a readline slot another party has written over is left alone and the restore reports it" {
    defer resetSession();

    // The normal path: the plugin's own hooks are still installed, so every slot goes back and the restore reports nothing.
    {
        var r: fake_readline.FakeReadline = .{};
        const s = installLoadedPlugin(&r);
        session.prep(0);
        try std.testing.expect(!session.restoreTermHooks(s));
        try std.testing.expect(r.prep_slot == &fake_readline.originalPrep);
        try std.testing.expect(r.deprep_slot == &fake_readline.originalDeprep);
        try std.testing.expect(r.redisplay_slot == &fake_readline.originalRedisplay);
        try std.testing.expect(r.completion_slot == &fake_readline.originalCompletion);
    }

    // A redisplay hook written over the plugin's stays where that party put it, and the restore reports that the plugin's hook is still reachable from it.
    {
        var r: fake_readline.FakeReadline = .{};
        const s = installLoadedPlugin(&r);
        session.prep(0);
        r.redisplay_slot = &fake_readline.otherRedisplay;
        try std.testing.expect(session.restoreTermHooks(s));
        try std.testing.expect(r.redisplay_slot == &fake_readline.otherRedisplay);
        try std.testing.expect(r.prep_slot == &fake_readline.originalPrep);
    }

    // The same for a prep hook written over the plugin's.
    {
        var r: fake_readline.FakeReadline = .{};
        const s = installLoadedPlugin(&r);
        session.prep(0);
        r.prep_slot = &fake_readline.otherPrep;
        try std.testing.expect(session.restoreTermHooks(s));
        try std.testing.expect(r.prep_slot == &fake_readline.otherPrep);
        try std.testing.expect(r.deprep_slot == &fake_readline.originalDeprep);
    }

    // And for a completion hook written over the plugin's.
    {
        var r: fake_readline.FakeReadline = .{};
        const s = installLoadedPlugin(&r);
        session.prep(0);
        r.completion_slot = &fake_readline.otherCompletion;
        try std.testing.expect(session.restoreTermHooks(s));
        try std.testing.expect(r.completion_slot == &fake_readline.otherCompletion);
    }

    // The same overwrite seen by the deprep of a session that then ends: the deprep forgets the pointers it saved and has nobody to tell, so the record it leaves is what makes the later unload warn instead of unloading under a wrapper that still calls into the library.
    {
        var r: fake_readline.FakeReadline = .{};
        _ = installLoadedPlugin(&r);
        session.prep(0);
        r.redisplay_slot = &fake_readline.otherRedisplay;
        session.deprep();
        try std.testing.expectEqual(@as(usize, 0), session.prep_depth);
        try std.testing.expect(r.redisplay_slot == &fake_readline.otherRedisplay);
        try std.testing.expect(session.saved_redisplay == null);
        var unload_name = "bash_history_autocomplete".*;
        bash_history_autocomplete_builtin_unload(&unload_name);
        try std.testing.expect(session.hook_written_over);
        try std.testing.expect(r.redisplay_slot == &fake_readline.otherRedisplay);
        try std.testing.expect(r.prep_slot == &fake_readline.originalPrep);
        try std.testing.expect(r.deprep_slot == &fake_readline.originalDeprep);
    }
}
