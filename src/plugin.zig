const std = @import("std");
const abi = @import("bash/abi.zig");
const ports = @import("bash/ports.zig");
const symbols = @import("bash/syms.zig");
const dir_spawn = @import("dir/spawn.zig");
const plugin_session = @import("plugin/session.zig");
const pick = @import("plugin/pick.zig");

const Session = plugin_session.Session;
const Syms = symbols.Syms;

extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

var shell_handle: ?*anyopaque = abi.rtld_default;

fn dlsymInShell(ctx: *anyopaque, name: [*:0]const u8) ?*anyopaque {
    const handle: *const ?*anyopaque = @ptrCast(@alignCast(ctx));
    return dlsym(handle.*, name);
}

const real_dlsym: ports.Dlsym = .{ .ctx = @ptrCast(&shell_handle), .f = dlsymInShell };

var shell_dlsym: ports.Dlsym = real_dlsym;

const entry_points: plugin_session.EntryPoints = .{
    .prep = &ourPrep,
    .deprep = &ourDeprep,
    .redisplay = &ourRedisplay,
    .attempted_completion = &ourAttemptedCompletion,
    .accept_forward_char = &acceptForwardChar,
    .accept_end_of_line = &acceptEndOfLine,
    .accept_complete = &acceptComplete,
    .submit_line = &submitLine,
};

const fresh_session: Session = plugin_session.wired(entry_points, null, dir_spawn.lifecycle);

var session: Session = fresh_session;

fn ourPrep(meta_flag: c_int) callconv(.c) void {
    session.prep(meta_flag);
}

fn ourDeprep() callconv(.c) void {
    session.deprep();
}

fn ourRedisplay() callconv(.c) void {
    session.redisplay();
}

fn ourAttemptedCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    return session.attemptedCompletion(text, start, end);
}

fn acceptForwardChar(count: c_int, key: c_int) callconv(.c) c_int {
    return session.acceptForwardChar(count, key);
}

fn acceptEndOfLine(count: c_int, key: c_int) callconv(.c) c_int {
    return session.acceptEndOfLine(count, key);
}

fn acceptComplete(count: c_int, key: c_int) callconv(.c) c_int {
    return session.acceptComplete(count, key);
}

fn submitLine(count: c_int, key: c_int) callconv(.c) c_int {
    return session.submitLine(count, key);
}

fn reportMissing(symbol: []const u8) void {
    var buf: [symbols.missing_symbol_buf_bytes]u8 = undefined;
    if (symbols.missingSymbolMessage(&buf, symbol)) |line| pick.writeStderr(line);
}

fn reportUnsupportedVersion(found: c_int) void {
    var buf: [symbols.unsupported_version_buf_bytes]u8 = undefined;
    if (symbols.unsupportedVersionMessage(&buf, found)) |line| pick.writeStderr(line);
}

fn trapPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = msg;
    _ = first_trace_addr;
    @trap();
}

/// The plugin runs inside the shell, so a panic traps instead of letting `std.debug` write a stack trace and diagnostics into a live prompt; the shell process still dies.
/// A test build keeps the default handler, where a panic in the suite reports its message and trace instead of trapping with nothing to read.
pub const panic = if (@import("builtin").is_test) std.debug.FullPanic(std.debug.defaultPanic) else std.debug.FullPanic(trapPanic);

const usage_message = "bash_history_autocomplete: usage: bash_history_autocomplete pick\n";

fn usageError() c_int {
    pick.writeStderr(usage_message);
    return 2; // Bash's `EX_BADUSAGE`.
}

/// The `bash_history_autocomplete` builtin: no arguments succeeds and does nothing, since the redisplay hook draws the hint; `pick` runs the picker, anything else prints the usage message and fails.
/// Bash hands a builtin only its argument words, with the builtin name left out, so the first word is the subcommand; `enable -f` under bash 5.2.37 passes no list at all for a bare invocation.
/// A node whose word is missing, which bash's parser never builds, takes the usage path rather than being dereferenced, so a malformed chain can neither crash the shell nor report a `pick` as successful.
fn builtinDispatch(list: ?*abi.WordList) callconv(.c) c_int {
    const subcommand_node = list orelse return 0; // Bash's `EXECUTION_SUCCESS`.
    const subcommand_desc = subcommand_node.word orelse return usageError();
    const subcommand = subcommand_desc.word orelse return usageError();
    if (!std.mem.eql(u8, std.mem.span(subcommand), "pick")) return usageError();
    if (subcommand_node.next != null) return usageError();
    const s = if (session.syms) |*v| v else return 1; // Bash's `EXECUTION_FAILURE`.
    return pick.pick(s, std.heap.c_allocator);
}

const bash_history_autocomplete_long_doc = [_]?[*:0]const u8{
    "bash_history_autocomplete with no arguments returns 0 and does nothing; the dim hint at the prompt is drawn by the redisplay hook, not by the builtin.",
    "bash_history_autocomplete pick reloads the history file, runs bash-fuzzy-history-search over the history, starts the picker's search with the text on the prompt and applies its reply: Enter puts the selected command on the prompt, Delete deletes every copy of it from the history and rewrites the history file, and cancel leaves the prompt unchanged; the reload replaces the in-memory history list with the history file's contents, so a command this shell has not appended with history -a is dropped from the list by any pick. Every failure writes one diagnostic line to stderr and returns 0.",
    null,
};

export var bash_history_autocomplete_struct: abi.Builtin = .{
    .name = "bash_history_autocomplete",
    .function = builtinDispatch,
    .flags = 0x01, // `BUILTIN_ENABLED`.
    .long_doc = &bash_history_autocomplete_long_doc,
    .short_doc = "Draw the rest of a matching history line or directory name in dim text at the prompt",
    .handle = null,
};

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

const unload_unsafe_note = "bash_history_autocomplete: a readline hook this plugin installed has since been replaced, so the replacement still calls into this library once it is unloaded; exit this shell instead of unloading the plugin\n";

export fn bash_history_autocomplete_builtin_unload(name: [*:0]u8) void {
    _ = name;
    const s = if (session.syms) |*v| v else return;
    const stuck = session.restoreTermHooks(s);
    if (stuck or session.hook_written_over) pick.writeStderr(unload_unsafe_note);
}

const fake_readline = @import("testing/fake_readline.zig");
const fake_history = @import("testing/fake_history.zig");

const DispatchFixture = struct {
    history: fake_history.FakeHistory = .{},
    text: [8:0]u8 = "echo one".*,

    fn init(self: *@This()) void {
        resetSession();
        self.history.setLines(&.{ &self.text, &self.text });
        session = plugin_session.wired(entry_points, self.history.syms(), dir_spawn.lifecycle);
    }

    fn expectUntouched(self: *@This()) !void {
        try std.testing.expectEqual(@as(usize, 0), self.history.removed_count);
        try std.testing.expectEqual(@as(usize, 0), self.history.freed_count);
        try std.testing.expectEqual(@as(c_int, 2), self.history.length);
    }
};

fn resetSession() void {
    session = fresh_session;
    shell_dlsym = real_dlsym;
}

fn argList(words: []const [*:0]u8, nodes: []abi.WordList, descs: []abi.WordDesc) ?*abi.WordList {
    if (words.len == 0) return null;
    for (words, 0..) |word, i| {
        descs[i] = .{ .word = word, .flags = 0 };
        nodes[i] = .{ .next = if (i + 1 < words.len) &nodes[i + 1] else null, .word = &descs[i] };
    }
    return &nodes[0];
}

test "bare bash_history_autocomplete succeeds and pick with extra arguments is a usage error" {
    var fixture: DispatchFixture = .{};
    defer resetSession();
    fixture.init();

    var pick_word = "pick".*;
    var extra = "extra".*;
    var bogus_word = "bogus".*;
    var nodes: [2]abi.WordList = undefined;
    var descs: [2]abi.WordDesc = undefined;

    try std.testing.expectEqual(@as(c_int, 0), builtinDispatch(null));

    var extra_args = [_][*:0]u8{ &pick_word, &extra };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(argList(&extra_args, &nodes, &descs)));

    var bogus_args = [_][*:0]u8{&bogus_word};
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(argList(&bogus_args, &nodes, &descs)));

    try fixture.expectUntouched();
}

test "a node without a word takes the usage path" {
    var fixture: DispatchFixture = .{};
    defer resetSession();
    fixture.init();

    try std.testing.expectEqual(@as(c_int, 0), builtinDispatch(null));

    var wordless_subcommand = abi.WordList{ .next = null, .word = null };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&wordless_subcommand));

    var wordless_desc = abi.WordDesc{ .word = null, .flags = 0 };
    var desc_without_word = abi.WordList{ .next = null, .word = &wordless_desc };
    try std.testing.expectEqual(@as(c_int, 2), builtinDispatch(&desc_without_word));

    try fixture.expectUntouched();
}

const FakeDlsym = struct {
    missing: [*:0]const u8,
};

var fake_symbol_cell: u64 = 0;

fn fakeDlsym(ctx: *anyopaque, name: [*:0]const u8) ?*anyopaque {
    const fake: *const FakeDlsym = @ptrCast(@alignCast(ctx));
    if (std.mem.eql(u8, std.mem.span(name), std.mem.span(fake.missing))) return null;
    return @ptrCast(&fake_symbol_cell);
}

test "a process that exports no readline symbol fails the load instead of half-loading" {
    defer resetSession();
    var name = "bash_history_autocomplete".*;

    var fake: FakeDlsym = .{ .missing = "rl_readline_version" };
    shell_dlsym = .{ .ctx = @ptrCast(&fake), .f = fakeDlsym };

    try std.testing.expectEqual(@as(c_int, 0), bash_history_autocomplete_builtin_load(&name));
    try std.testing.expect(session.syms == null);
}

test "a shell whose readline is older than 8.2 fails the load and 8.2 or newer loads and installs the wrappers" {
    defer resetSession();
    var r: fake_readline.FakeReadline = .{};
    var name = "bash_history_autocomplete".*;

    for ([_]c_int{ 0x0801, 0x0800 }) |rejected| {
        r.reset();
        r.readline_version = rejected;
        session = plugin_session.wired(entry_points, r.syms(), dir_spawn.lifecycle);
        try std.testing.expectEqual(@as(c_int, 0), bash_history_autocomplete_builtin_load(&name));
        try std.testing.expect(session.syms == null);
        try std.testing.expect(r.prep_slot == &fake_readline.originalPrep);
        try std.testing.expect(r.deprep_slot == &fake_readline.originalDeprep);
    }

    for ([_]c_int{ abi.readline_version_min, 0x0803, 0x0804, 0x0900, 0x0a00 }) |accepted| {
        r.reset();
        r.readline_version = accepted;
        session = plugin_session.wired(entry_points, r.syms(), dir_spawn.lifecycle);
        try std.testing.expectEqual(@as(c_int, 1), bash_history_autocomplete_builtin_load(&name));
        try std.testing.expect(r.prep_slot == &ourPrep);
        try std.testing.expect(r.deprep_slot == &ourDeprep);
    }
}

fn installLoadedPlugin(r: anytype) *Syms {
    resetSession();
    session = plugin_session.wired(entry_points, r.syms(), dir_spawn.lifecycle);
    const s = if (session.syms) |*v| v else unreachable;
    session.installTermHooks(s);
    return s;
}

test "an unload during a live session restores the hooks readline holds" {
    defer resetSession();
    var r: fake_readline.FakeReadline = .{};
    _ = installLoadedPlugin(&r);

    session.prep(0);

    var name = "bash_history_autocomplete".*;
    bash_history_autocomplete_builtin_unload(&name);

    try std.testing.expect(r.prep_slot == &fake_readline.originalPrep);
    try std.testing.expect(r.deprep_slot == &fake_readline.originalDeprep);
    try std.testing.expect(r.redisplay_slot == &fake_readline.originalRedisplay);
    try std.testing.expect(r.completion_slot == &fake_readline.originalCompletion);
}

test "a readline slot another party has written over is left alone and the restore reports it" {
    defer resetSession();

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

    {
        var r: fake_readline.FakeReadline = .{};
        const s = installLoadedPlugin(&r);
        session.prep(0);
        r.redisplay_slot = &fake_readline.otherRedisplay;
        try std.testing.expect(session.restoreTermHooks(s));
        try std.testing.expect(r.redisplay_slot == &fake_readline.otherRedisplay);
        try std.testing.expect(r.prep_slot == &fake_readline.originalPrep);
    }

    {
        var r: fake_readline.FakeReadline = .{};
        const s = installLoadedPlugin(&r);
        session.prep(0);
        r.prep_slot = &fake_readline.otherPrep;
        try std.testing.expect(session.restoreTermHooks(s));
        try std.testing.expect(r.prep_slot == &fake_readline.otherPrep);
        try std.testing.expect(r.deprep_slot == &fake_readline.originalDeprep);
    }

    {
        var r: fake_readline.FakeReadline = .{};
        const s = installLoadedPlugin(&r);
        session.prep(0);
        r.completion_slot = &fake_readline.otherCompletion;
        try std.testing.expect(session.restoreTermHooks(s));
        try std.testing.expect(r.completion_slot == &fake_readline.otherCompletion);
    }

    {
        var r: fake_readline.FakeReadline = .{};
        _ = installLoadedPlugin(&r);
        session.prep(0);
        r.redisplay_slot = &fake_readline.otherRedisplay;
        session.deprep();
        var unload_name = "bash_history_autocomplete".*;
        bash_history_autocomplete_builtin_unload(&unload_name);
        try std.testing.expect(r.redisplay_slot == &fake_readline.otherRedisplay);
        try std.testing.expect(r.prep_slot == &fake_readline.originalPrep);
        try std.testing.expect(r.deprep_slot == &fake_readline.originalDeprep);
    }
}
