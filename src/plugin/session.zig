//! The readline lifecycle the plugin drives: the prep and deprep depth, the hook slots it holds, the hint it paints and accepts, and the buffer it is drawn into.
//! The `callconv(.c)` entry points readline calls stay in `src/plugin.zig` and arrive here as `EntryPoints`, since a hook slot, a key binding and `rl_last_func` hold a thunk's address rather than a method's.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const symbols = @import("../bash/syms.zig");
const line_policy = @import("../hint/line_policy.zig");
const hint = @import("../hint/hint.zig");
const policy = @import("../hint/policy.zig");
const render = @import("../hint/render.zig");
const key_bindings = @import("bindings.zig");
const dir_cache = @import("../dir/cache.zig");
const ports = @import("../dir/ports.zig");
const displaced_keys = @import("displaced_keys.zig");
const history_source = @import("history_source.zig");

const Syms = symbols.Syms;

/// `size_t fwrite (const void *, size_t, size_t, FILE *)`: writing the hint through readline's own stream keeps it in the same buffered order as readline's redisplay.
extern "c" fn fwrite(ptr: [*]const u8, size: usize, count: usize, stream: *anyopaque) usize;

/// `int fflush (FILE *)`, so the hint reaches the terminal before readline waits for the next key.
extern "c" fn fflush(stream: *anyopaque) c_int;

const Query = dir_cache.Query;

pub const EntryPoints = struct {
    prep: abi.IntFn,
    deprep: abi.VoidFn,
    redisplay: abi.VoidFn,
    attempted_completion: abi.AttemptedCompletionFn,
    accept_forward_char: abi.CommandFn,
    accept_end_of_line: abi.CommandFn,
    accept_complete: abi.CommandFn,
    submit_line: abi.CommandFn,
};

/// What a widget did with its key: whether the hint went into the line, and the status of the insert that accepted it or of the fallback command that ran instead.
const Outcome = struct {
    accepted: bool,
    status: c_int,
};

/// The binding rows over this session's entry points, which `src/plugin/bindings.zig` owns.
fn bindings(e: EntryPoints) [key_bindings.binding_count]key_bindings.Binding {
    return key_bindings.rows(.{
        .accept_forward_char = e.accept_forward_char,
        .accept_end_of_line = e.accept_end_of_line,
        .accept_complete = e.accept_complete,
        .submit_line = e.submit_line,
    });
}

/// The emacs map for the default editing mode and vi's insertion map, so a vi-mode line accepts a hint the same way.
fn bindingMaps(s: *const Syms) [key_bindings.keymap_count]abi.Keymap {
    return .{ s.emacs_standard_keymap, s.vi_insertion_keymap };
}

/// Everything a loaded plugin holds while the shell runs.
pub const Session = struct {
    /// The table a successful load resolved; it survives an unload, so a second load installs nothing twice.
    syms: ?Syms = null,
    /// How many readline sessions the prep wrapper is inside, so one outermost prep installs the hooks and bindings and one outermost deprep takes them out.
    prep_depth: usize = 0,
    term_hooked: bool = false,
    original_prep: ?abi.IntFn = null,
    original_deprep: ?abi.VoidFn = null,
    saved_redisplay: ?abi.VoidFn = null,
    saved_completion: ?abi.AttemptedCompletionFn = null,
    completion_hooked: bool = false,
    /// The commands the plugin displaced on the keys it bound, which the outermost deprep and the unload put back.
    keys: displaced_keys.DisplacedKeys = .{},
    /// True once a slot the plugin installed into was found holding another function, so the unload warns.
    hook_written_over: bool = false,
    ghost_painted: bool = false,
    /// The completion command the previous Tab ran, or null when that Tab accepted a hint or no Tab has run.
    last_tab_command: ?abi.CommandFn = null,
    /// Scratch for one redisplay's escape sequence, zeroed when the hint leaves the row and when the hooks are restored, so no history text stays in the plugin's data.
    ghost_buf: [policy.ghost_seq_max_bytes]u8 = undefined,
    /// The single directory listing slot the prompt holds, emptied at the line's start and end.
    dir: dir_cache.Cache,
    /// The walk over the history lines a redisplay reads, filled in per decision so no entry list is copied; only a line the path source does not own asks for it.
    history_walk: history_source.HistoryWalk = .{ .entries = &.{}, .at = 0 },
    /// The `callconv(.c)` thunks the plugin root declares, which every hook and identity check compares against.
    entry_points: EntryPoints,

    /// `rl_prep_term_function`: readline has just taken the terminal. The outermost prep installs the hooks and the bindings, and a nested prep only counts depth.
    /// A hook the plugin already holds is left alone, so a prep that repeats cannot record the plugin's own widget as the pointer to call.
    pub fn prep(self: *Session, meta_flag: c_int) void {
        const s = if (self.syms) |*v| v else return;
        const original = self.original_prep orelse return;
        self.prep_depth += 1;
        original(meta_flag);
        if (self.prep_depth != 1) return;
        self.dir.clear();
        if (self.saved_redisplay == null) {
            self.saved_redisplay = s.redisplay_function.*;
            s.redisplay_function.* = self.entry_points.redisplay;
        }
        if (!self.completion_hooked) {
            self.saved_completion = s.attempted_completion_function.*;
            s.attempted_completion_function.* = self.entry_points.attempted_completion;
            self.completion_hooked = true;
        }
        self.installKeyBindings(s);
        self.ghost_painted = false;
    }

    /// `rl_deprep_term_function`: readline is giving the terminal back.
    /// The outermost deprep erases a hint still on the row while readline still owns the terminal, then puts back what the outermost prep displaced.
    pub fn deprep(self: *Session) void {
        const s = if (self.syms) |*v| v else return;
        const original = self.original_deprep orelse return;
        if (self.prep_depth == 1) self.eraseGhost(s);
        if (self.prep_depth > 0) self.prep_depth -= 1;
        original();
        if (self.prep_depth == 0) _ = self.restoreSessionHooks(s);
    }

    /// `rl_redisplay_function` while the plugin owns the redisplay.
    /// Readline calls the hook from its own signal handler, such as SIGWINCH on a resize, with `RL_STATE_SIGHANDLER` set, and the plugin writes nothing there because stdio is not async-signal-safe.
    pub fn redisplay(self: *Session) void {
        const s = if (self.syms) |*v| v else return;
        const original = self.saved_redisplay orelse return;
        if (s.readline_state.* & abi.rl_state_sighandler != 0) {
            original();
            return;
        }
        self.eraseGhost(s);
        original();
        self.drawGhost(s, terminalDumb(s));
    }

    /// `rl_attempted_completion_function` while the plugin owns the completion hook: the hint row comes off before the shell's completion function writes its listing.
    pub fn attemptedCompletion(self: *Session, text: [*:0]const u8, start: c_int, end: c_int) ?*anyopaque {
        const s = if (self.syms) |*v| v else return null;
        self.eraseGhost(s);
        const original = self.saved_completion orelse return null;
        return original(text, start, end);
    }

    pub fn acceptForwardChar(self: *Session, count: c_int, key: c_int) c_int {
        const s = if (self.syms) |*v| v else return 0;
        return self.acceptOr(s, self.keyFallback(s, s.forward_char), count, key, terminalDumb(s)).status;
    }

    pub fn acceptEndOfLine(self: *Session, count: c_int, key: c_int) c_int {
        const s = if (self.syms) |*v| v else return 0;
        return self.acceptOr(s, self.keyFallback(s, s.end_of_line), count, key, terminalDumb(s)).status;
    }

    /// Tab: the completion command is the fallback, so completion keeps working on a line with no hint.
    pub fn acceptComplete(self: *Session, count: c_int, key: c_int) c_int {
        const s = if (self.syms) |*v| v else return 0;
        const fallback = self.keyFallback(s, s.complete);
        // Readline writes the command it dispatches into `rl_last_func` on the next key, so a value an accept leaves here reaches nothing.
        if (s.last_func.* == self.entry_points.accept_complete and self.last_tab_command == fallback) s.last_func.* = fallback;
        const result = self.acceptOr(s, fallback, count, key, terminalDumb(s));
        self.last_tab_command = if (result.accepted) null else fallback;
        return result.status;
    }

    /// Enter: clears the hint off the row before readline submits, and never accepts: the line runs as typed.
    pub fn submitLine(self: *Session, count: c_int, key: c_int) c_int {
        const s = if (self.syms) |*v| v else return 0;
        self.eraseGhost(s);
        self.dir.clear();
        return self.keyFallback(s, s.newline)(count, key);
    }

    /// Accepts the hint on the row, or runs `fallback` when there is none, so the key keeps the command it held before the plugin took it over.
    /// The suffix goes in whole even where the row was too narrow to paint all of it: the paint is clipped to the columns left, and the accept is not.
    fn acceptOr(self: *Session, s: *const Syms, fallback: abi.CommandFn, count: c_int, key: c_int, term_dumb: bool) Outcome {
        const suffix = self.visibleGhost(s, term_dumb) orelse return .{ .accepted = false, .status = fallback(count, key) };
        self.eraseGhost(s);
        const status = s.insert_text(suffix);
        s.point.* = s.end.*;
        return .{ .accepted = true, .status = status };
    }

    /// Erases the hint the previous redisplay painted and clears the buffer it was drawn into.
    /// A nested readline session never owns the row the hint was painted on, so it leaves the record for the outermost session.
    fn eraseGhost(self: *Session, s: *const Syms) void {
        if (!self.ghost_painted or self.prep_depth != 1) return;
        self.ghost_painted = false;
        self.clearGhostBuf();
        _ = writeOut(s, render.seq_erase);
    }

    /// Paints the hint when the guards allow one and a source has a match; starts the listing the line needs when the path source asks for one.
    /// This is the only place a listing is harvested and started.
    fn drawGhost(self: *Session, s: *const Syms, term_dumb: bool) void {
        const line = currentLine(s) orelse return;
        if (!policy.ghostAllowed(guards(s, line, term_dumb, self.prep_depth))) return;
        self.dir.refresh();
        switch (hint.decide(line, self.hintInputs(s, line, .launching))) {
            .launch => |req| self.dir.start(req),
            .draw => |suffix| self.paintGhost(s, suffix),
            .none => {},
        }
    }

    /// Paints the hint and records it as painted only when the write reached readline's stream, because an accept reads that record and would otherwise insert a suffix the row never showed.
    fn paintGhost(self: *Session, s: *const Syms, suffix: [:0]const u8) void {
        const room = policy.ghostRoom(screenColumns(s), s.last_c_pos.*);
        if (room == 0) return;
        const seq = render.seqGhost(&self.ghost_buf, suffix, room);
        if (seq.len == 0) return;
        self.ghost_painted = writeOut(s, seq);
    }

    /// Zeroes the buffer the last hint was drawn into; `std.crypto.secureZero` zeroes through a `volatile` slice, so no later redisplay can optimise the clear away.
    fn clearGhostBuf(self: *Session) void {
        std.crypto.secureZero(u8, &self.ghost_buf);
    }

    /// Binds the widgets over the keys and records the commands they displaced, which `src/plugin/displaced_keys.zig` holds.
    fn installKeyBindings(self: *Session, s: *const Syms) void {
        const rows = bindings(self.entry_points);
        self.keys.install(s, bindingMaps(s), &rows);
    }

    /// Puts back the commands the plugin displaced on the keys it still holds.
    fn restoreKeyBindings(self: *Session, s: *const Syms) void {
        const rows = bindings(self.entry_points);
        self.keys.restore(s, &rows);
    }

    /// Restores the redisplay and completion pointers and the key bindings the outermost prep replaced, leaving the term wrappers for `restoreTermHooks`, and returns whether a slot the plugin wrote into now holds some other function.
    fn restoreSessionHooks(self: *Session, s: *Syms) bool {
        var stuck = false;
        if (self.saved_redisplay) |original| {
            if (s.redisplay_function.* == self.entry_points.redisplay) {
                s.redisplay_function.* = original;
            } else {
                stuck = true;
            }
            self.saved_redisplay = null;
        }
        if (self.completion_hooked) {
            if (s.attempted_completion_function.*) |current| {
                if (current == self.entry_points.attempted_completion) {
                    s.attempted_completion_function.* = self.saved_completion;
                } else {
                    stuck = true;
                }
            }
            self.saved_completion = null;
            self.completion_hooked = false;
        }
        self.restoreKeyBindings(s);
        self.ghost_painted = false;
        self.last_tab_command = null;
        self.clearGhostBuf();
        self.dir.close();
        if (stuck) self.hook_written_over = true;
        return stuck;
    }

    /// Installs the prep and deprep wrappers once.
    pub fn installTermHooks(self: *Session, s: *const Syms) void {
        if (self.term_hooked) return;
        self.original_prep = s.prep_term_function.*;
        self.original_deprep = s.deprep_term_function.*;
        s.prep_term_function.* = self.entry_points.prep;
        s.deprep_term_function.* = self.entry_points.deprep;
        self.term_hooked = true;
    }

    /// Puts the prep and deprep wrappers back and, through `restoreSessionHooks`, everything else the plugin displaced, so a disabled plugin leaves readline as it found it, and returns whether a slot now holds another function.
    /// The session depth is reset here because an unload during a live session leaves no deprep coming.
    pub fn restoreTermHooks(self: *Session, s: *Syms) bool {
        var stuck = false;
        if (self.term_hooked) {
            if (self.original_prep) |original| {
                if (s.prep_term_function.* == self.entry_points.prep) {
                    s.prep_term_function.* = original;
                } else {
                    stuck = true;
                }
            }
            if (self.original_deprep) |original| {
                if (s.deprep_term_function.* == self.entry_points.deprep) {
                    s.deprep_term_function.* = original;
                } else {
                    stuck = true;
                }
            }
            self.original_prep = null;
            self.original_deprep = null;
            self.term_hooked = false;
        }
        self.prep_depth = 0;
        return self.restoreSessionHooks(s) or stuck;
    }

    /// The hint a widget accepts: recomputed from the buffer and asked of the cache alone, so the accept path starts nothing and waits on nothing.
    fn visibleGhost(self: *Session, s: *const Syms, term_dumb: bool) ?[:0]const u8 {
        if (!self.ghost_painted) return null;
        const line = currentLine(s) orelse return null;
        if (!policy.ghostAllowed(guards(s, line, term_dumb, self.prep_depth))) return null;
        return switch (hint.decide(line, self.hintInputs(s, line, .read_only))) {
            .draw => |suffix| suffix,
            .launch, .none => null,
        };
    }

    /// The path source's answer for `line`, asked of the cache.
    fn pathAnswer(self: *Session, s: *const Syms, line: []const u8, query: Query) hint.PathAnswer {
        const wanted = switch (line_policy.request(line, homeValue(s))) {
            .not_mine => return .not_mine,
            .none => return .none,
            .want => |w| w,
        };
        return switch (self.dir.answer(wanted, query)) {
            .line => |candidate| .{ .line = candidate },
            .none => .none,
            .unlisted => if (query == .launching) .{ .launch = wanted.req } else .none,
            .waiting => .none,
        };
    }

    /// The hint's inputs for the line as it stands: the path source answers first, and readline's history list is walked only for a line the path source does not own.
    fn hintInputs(self: *Session, s: *const Syms, line: []const u8, query: Query) hint.Inputs {
        const path = self.pathAnswer(s, line, query);
        return .{ .path = path, .history = if (path == .not_mine) history_source.openWalk(s, &self.history_walk) else null };
    }

    /// The command a key runs when no hint is on the row: the one the plugin displaced for the key sequence readline executed.
    fn keyFallback(self: *const Session, s: *const Syms, default: abi.CommandFn) abi.CommandFn {
        const executing = executingKeyseq(s) orelse return default;
        const rows = bindings(self.entry_points);
        return self.keys.displaced(s.keymap.*, executing, &rows) orelse default;
    }
};

/// The session over the entry points and directory-cache lifecycle the caller supplies, so the plugin root and tests wire it the same way.
pub fn wired(entry_points: EntryPoints, syms: ?Syms, lifecycle: ports.Lifecycle) Session {
    return .{
        .entry_points = entry_points,
        .syms = syms,
        .dir = .{ .lifecycle = lifecycle },
    };
}

/// Writes `bytes` to readline's own output stream and flushes it, so the hint reaches the terminal before readline waits for the next key, and returns whether every byte reached the stream: a null stream or a short write leaves the row as it was, which the redisplay path has no other way to learn.
fn writeOut(s: *const Syms, bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    const stream = s.outstream.* orelse return false;
    if (fwrite(bytes.ptr, 1, bytes.len, stream) != bytes.len) return false;
    return fflush(stream) == 0;
}

fn screenColumns(s: *const Syms) c_int {
    var rows: c_int = undefined;
    var cols: c_int = undefined;
    s.get_screen_size(&rows, &cols);
    return cols;
}

/// Whether the terminal is dumb, read from the shell's own `TERM` on every redisplay; an unset `TERM` counts as dumb.
fn terminalDumb(s: *const Syms) bool {
    const term = s.get_string_value("TERM") orelse return true;
    return std.mem.eql(u8, std.mem.span(term), "dumb");
}

/// The shell's `HOME` value, or an empty slice when it is unset, so a `~` path is left unanswerable rather than guessed.
fn homeValue(s: *const Syms) []const u8 {
    const home = s.get_string_value("HOME") orelse return "";
    return std.mem.span(home);
}

/// The text left of the point, read straight out of `rl_line_buffer`; null when readline reports a point outside the line or the line is empty.
fn currentLine(s: *const Syms) ?[]const u8 {
    const point = s.point.*;
    const end = s.end.*;
    if (point <= 0 or end < point) return null;
    const buffer = s.line_buffer.* orelse return null;
    return buffer[0..@intCast(point)];
}

fn executingKeyseq(s: *const Syms) ?[]const u8 {
    const length = s.key_sequence_length.*;
    if (length <= 0) return null;
    const bytes = s.executing_keyseq.* orelse return null;
    return bytes[0..@intCast(length)];
}

/// Copies the live readline state into the plain guard value `ghostAllowed` decides on, so a test calls it with a `Syms` alone.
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

const fake_helper = @import("../testing/fake_helper.zig");
const fake_history = @import("../testing/fake_history.zig");
const fake_readline = @import("../testing/fake_readline.zig");
const fixture = @import("../testing/real_child.zig");
const line_request = @import("../testing/line_request.zig");
const picker_child = @import("../testing/picker_child.zig");
const dir_spawn = @import("../dir/spawn.zig");

test "the typed text stops at the point and nowhere past the end of the line" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    r.setLine("ls -la");
    r.point = 4;

    try std.testing.expectEqualStrings("ls -", currentLine(&s).?);

    r.point = 6;
    try std.testing.expectEqualStrings("ls -la", currentLine(&s).?);

    r.point = 0;
    try std.testing.expect(currentLine(&s) == null);

    r.point = 7;
    try std.testing.expect(currentLine(&s) == null);
    r.point = 4;
    r.end = 3;
    try std.testing.expect(currentLine(&s) == null);
    r.end = 6;

    r.line_buffer = null;
    try std.testing.expect(currentLine(&s) == null);
}

test "the guard table reads the readline state bits it is given" {
    var r: fake_readline.FakeReadline = .{ .point = 4, .end = 4 };
    var s = r.syms();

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

    r.state = abi.rl_state_isearch;
    try std.testing.expect(guards(&s, "git c", false, 1).searching);
    r.state = abi.rl_state_nsearch;
    try std.testing.expect(guards(&s, "git c", false, 1).searching);
    r.state = abi.rl_state_search;
    try std.testing.expect(guards(&s, "git c", false, 1).searching);
    r.state = abi.rl_state_numericarg;
    try std.testing.expect(guards(&s, "git c", false, 1).numeric_arg);
    r.state = abi.rl_state_completing;
    const completing = guards(&s, "git c", false, 1);
    try std.testing.expect(completing.completing);
    try std.testing.expect(!completing.searching);
    r.state = abi.rl_state_sighandler;
    try std.testing.expect(guards(&s, "git c", false, 1).in_signal_handler);
    r.state = abi.rl_state_vimotion;
    try std.testing.expect(guards(&s, "git c", false, 1).vi_motion);
    r.state = abi.rl_state_charsearch;
    try std.testing.expect(guards(&s, "git c", false, 1).char_search);
    r.state = 0;

    r.done = 1;
    try std.testing.expect(guards(&s, "git c", false, 1).done);
    r.done = 0;

    r.point = 2;
    try std.testing.expectEqual(@as(usize, 2), guards(&s, "git c", false, 1).point);
    r.point = 4;

    r.end = 0;
    try std.testing.expectEqual(@as(usize, 0), guards(&s, "git c", false, 1).end);
    r.end = 4;

    r.horizontal_scroll = 1;
    try std.testing.expect(guards(&s, "git c", false, 1).horizontal_scroll);
    r.horizontal_scroll = 0;

    r.keymap = fake_readline.vi_movement_map;
    try std.testing.expect(guards(&s, "git c", false, 1).vi_movement_keymap);

    try std.testing.expectEqual(@as(usize, 2), guards(&s, "git c", false, 2).prep_depth);
}

/// The `callconv(.c)` entry points a test session holds: each has its own address and none runs.
const test_entry_points: EntryPoints = .{
    .prep = &testPrep,
    .deprep = &testDeprep,
    .redisplay = &testRedisplay,
    .attempted_completion = &testAttemptedCompletion,
    .accept_forward_char = &testAcceptForwardChar,
    .accept_end_of_line = &testAcceptEndOfLine,
    .accept_complete = &testAcceptComplete,
    .submit_line = &testSubmitLine,
};

fn testPrep(meta_flag: c_int) callconv(.c) void {
    _ = meta_flag;
}

fn testDeprep() callconv(.c) void {}

fn testRedisplay() callconv(.c) void {}

fn testAttemptedCompletion(text: [*:0]const u8, start: c_int, end: c_int) callconv(.c) ?*anyopaque {
    _ = text;
    _ = start;
    _ = end;
    return null;
}

fn testAcceptForwardChar(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    return 0;
}

fn testAcceptEndOfLine(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    return 0;
}

fn testAcceptComplete(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    return 0;
}

fn testSubmitLine(count: c_int, key: c_int) callconv(.c) c_int {
    _ = count;
    _ = key;
    return 0;
}

fn testSession(syms: Syms, prep_depth: usize, lifecycle: ports.Lifecycle) Session {
    var session = wired(test_entry_points, syms, lifecycle);
    session.prep_depth = prep_depth;
    return session;
}

test "a key with a hint inserts the rest of the history line and a key without one runs its own command" {
    var entry_text = "echo hello world".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{&entry_text});
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    r.setLine("echo he");
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());

    const fellBack = session.acceptOr(&s, &fake_readline.fallback, 1, 'C', false);
    try std.testing.expect(!fellBack.accepted);
    try std.testing.expectEqual(@as(c_int, 42), fellBack.status);
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);
    try std.testing.expectEqual(@as(usize, 0), r.inserted_len);

    r.last_c_pos = 7;
    r.screen_cols = 80;
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    const accepted = session.acceptOr(&s, &fake_readline.fallback, 1, 'C', false);
    try std.testing.expect(accepted.accepted);
    try std.testing.expectEqual(@as(c_int, 0), accepted.status);
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);
    try std.testing.expectEqualStrings("llo world", r.inserted[0..r.inserted_len]);
    try std.testing.expectEqual(@as(c_int, 16), r.end);
    try std.testing.expectEqual(@as(c_int, 16), r.point);
    try std.testing.expect(!session.ghost_painted);
}

test "the hint is painted dimmed into the columns left on the row and nothing is painted without room" {
    var entry_text = "echo hello world".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{&entry_text});
    var r: fake_readline.FakeReadline = .{ .last_c_pos = 7, .screen_rows = 24, .screen_cols = 14 };
    var s = r.syms();
    h.install(&s);
    r.setLine("echo he");
    try r.openOutStream();
    defer r.closeOutStream();
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());

    var written: [fake_readline.out_buf_bytes + 16]u8 = undefined;

    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo wo\x1b[0m\x1b8", r.drainOut(&written));

    session.eraseGhost(&s);
    try std.testing.expectEqualStrings("\x1b[K", r.drainOut(&written));
    r.screen_cols = 80;
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo world\x1b[0m\x1b8", r.drainOut(&written));

    r.last_c_pos = 79;
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);

    r.last_c_pos = 7;
    session.drawGhost(&s, true);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
}

test "a hint that never reached readline's stream is not recorded as painted and cannot be accepted" {
    var entry_text = "echo hello world".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{&entry_text});
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80, .last_c_pos = 7 };
    var s = r.syms();
    h.install(&s);
    r.setLine("echo he");
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());

    // No output stream is open, as when `rl_outstream` is null, so the paint writes nothing and the row shows no hint.
    session.drawGhost(&s, false);
    try std.testing.expect(!session.ghost_painted);

    const missed = session.acceptOr(&s, &fake_readline.fallback, 1, 'C', false);
    try std.testing.expect(!missed.accepted);
    try std.testing.expectEqual(@as(c_int, 42), missed.status);
    try std.testing.expectEqual(@as(usize, 0), r.inserted_len);
}

test "a repeated prep keeps the pointers it saved and two depreps unwind the depth and restore them" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    const maps = bindingMaps(&s);
    const rows = bindings(test_entry_points);
    r.fillKeys(&maps, &rows);
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 0, fake.port());
    session.installTermHooks(&s);

    session.prep(0);
    try std.testing.expectEqual(@as(usize, 1), session.prep_depth);
    try std.testing.expect(r.redisplay_slot == &testRedisplay);
    try std.testing.expect(session.saved_redisplay.? == &fake_readline.originalRedisplay);
    try std.testing.expect(r.completion_slot == &testAttemptedCompletion);
    try std.testing.expect(session.saved_completion.? == &fake_readline.originalCompletion);
    for (maps) |map| {
        for (&rows) |*row| try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.boundWidget), session.keys.displaced(map, std.mem.span(row.keyseq), &rows));
    }

    session.prep(0);
    try std.testing.expectEqual(@as(usize, 2), session.prep_depth);
    try std.testing.expect(session.saved_redisplay.? == &fake_readline.originalRedisplay);
    try std.testing.expect(r.redisplay_slot == &testRedisplay);
    try std.testing.expect(session.saved_completion.? == &fake_readline.originalCompletion);
    try std.testing.expect(r.completion_slot == &testAttemptedCompletion);
    for (maps) |map| {
        for (&rows) |*row| try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.boundWidget), session.keys.displaced(map, std.mem.span(row.keyseq), &rows));
    }

    session.deprep();
    try std.testing.expectEqual(@as(usize, 1), session.prep_depth);
    try std.testing.expect(r.redisplay_slot == &testRedisplay);
    try std.testing.expect(r.completion_slot == &testAttemptedCompletion);

    session.deprep();
    try std.testing.expectEqual(@as(usize, 0), session.prep_depth);
    try std.testing.expect(r.redisplay_slot == &fake_readline.originalRedisplay);
    try std.testing.expect(r.completion_slot == &fake_readline.originalCompletion);
    try std.testing.expect(session.saved_redisplay == null);
    try std.testing.expect(session.saved_completion == null);
    for (r.keys[0..r.key_count]) |entry| try std.testing.expect(entry.widget == &fake_readline.boundWidget);
    for (maps) |map| {
        for (&rows) |*row| try std.testing.expect(session.keys.displaced(map, std.mem.span(row.keyseq), &rows) == null);
    }
}

test "a restore during a live session puts the depth back so the next load installs the hooks again" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    const maps = bindingMaps(&s);
    const rows = bindings(test_entry_points);
    r.fillKeys(&maps, &rows);
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 0, fake.port());
    session.installTermHooks(&s);

    session.prep(0);
    try std.testing.expectEqual(@as(usize, 1), session.prep_depth);
    try std.testing.expect(!session.restoreTermHooks(&s));
    try std.testing.expectEqual(@as(usize, 0), session.prep_depth);
    try std.testing.expect(!session.term_hooked);
    try std.testing.expect(r.prep_slot == &fake_readline.originalPrep);
    try std.testing.expect(r.deprep_slot == &fake_readline.originalDeprep);

    session.installTermHooks(&s);
    session.prep(0);
    try std.testing.expectEqual(@as(usize, 1), session.prep_depth);
    try std.testing.expect(r.redisplay_slot == &testRedisplay);
    session.deprep();
    try std.testing.expectEqual(@as(usize, 0), session.prep_depth);
}

test "a deprep that finds a hook written over clears what it saved and records the overwrite" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    const maps = bindingMaps(&s);
    const rows = bindings(test_entry_points);
    r.fillKeys(&maps, &rows);
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 0, fake.port());
    session.installTermHooks(&s);
    session.prep(0);

    r.redisplay_slot = &fake_readline.otherRedisplay;
    session.deprep();
    try std.testing.expect(r.redisplay_slot == &fake_readline.otherRedisplay);
    try std.testing.expect(session.saved_redisplay == null);
    try std.testing.expect(session.hook_written_over);

    // The unload's restore then finds no slot of its own left to report, so the record is what makes it warn instead of unloading under a wrapper that still calls into the library.
    try std.testing.expect(!session.restoreTermHooks(&s));
    try std.testing.expect(session.hook_written_over);
}

test "a key with no hint runs the command the plugin displaced over readline's default" {
    var r: fake_readline.FakeReadline = .{ .executing_keyseq = "\x1b[C", .key_sequence_length = 3 };
    var s = r.syms();
    var h: fake_history.FakeHistory = .{};
    h.install(&s);
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());

    try std.testing.expectEqual(@as(c_int, 0), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 0), r.fallback_calls);

    // The commands readline holds before the plugin binds its widgets: Right arrow in the emacs map, End in application cursor mode and the carriage return hold `fallback`, and every other key holds `boundWidget`.
    const maps = bindingMaps(&s);
    const rows = bindings(test_entry_points);
    r.fillKeys(&maps, &rows);
    r.keyEntry("\x1b[C", fake_readline.emacs_map).widget = &fake_readline.fallback;
    r.keyEntry("\x1bOF", fake_readline.emacs_map).widget = &fake_readline.fallback;
    r.keyEntry("\r", fake_readline.emacs_map).widget = &fake_readline.fallback;
    session.installKeyBindings(&s);

    try std.testing.expectEqual(@as(c_int, 42), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);

    r.keymap = fake_readline.vi_map;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);

    session.restoreKeyBindings(&s);
    r.keyEntry("\x1b[C", fake_readline.vi_map).widget = &fake_readline.fallback;
    session.installKeyBindings(&s);
    try std.testing.expectEqual(@as(c_int, 42), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 2), r.fallback_calls);

    r.keymap = fake_readline.emacs_map;
    r.executing_keyseq = "\x1bOC";
    try std.testing.expectEqual(@as(c_int, 0), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 2), r.fallback_calls);
    r.executing_keyseq = "\x1b[C";
    try std.testing.expectEqual(@as(c_int, 42), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 3), r.fallback_calls);

    r.executing_keyseq = "\x1b[F";
    try std.testing.expectEqual(@as(c_int, 0), session.acceptEndOfLine(1, 'F'));
    try std.testing.expectEqual(@as(usize, 3), r.fallback_calls);
    r.executing_keyseq = "\x1bOF";
    try std.testing.expectEqual(@as(c_int, 42), session.acceptEndOfLine(1, 'O'));
    try std.testing.expectEqual(@as(usize, 4), r.fallback_calls);

    r.executing_keyseq = "\x1b[D";
    try std.testing.expectEqual(@as(c_int, 0), session.acceptEndOfLine(1, 'D'));
    r.key_sequence_length = 0;
    r.executing_keyseq = "\x1bOF";
    try std.testing.expectEqual(@as(c_int, 0), session.acceptEndOfLine(1, 'O'));
    try std.testing.expectEqual(@as(usize, 4), r.fallback_calls);
    r.executing_keyseq = null;
    r.key_sequence_length = 3;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptEndOfLine(1, 'O'));
    try std.testing.expectEqual(@as(usize, 4), r.fallback_calls);

    r.executing_keyseq = "\r";
    r.key_sequence_length = 1;
    try std.testing.expectEqual(@as(c_int, 42), session.submitLine(1, 'm'));
    try std.testing.expectEqual(@as(usize, 5), r.fallback_calls);
    r.executing_keyseq = "\n";
    try std.testing.expectEqual(@as(c_int, 0), session.submitLine(1, 'j'));
    try std.testing.expectEqual(@as(usize, 5), r.fallback_calls);
}

test "a repeated Tab shows readline the completion command it runs as the last command" {
    var r: fake_readline.FakeReadline = .{ .executing_keyseq = "\t", .key_sequence_length = 1 };
    var s = r.syms();
    var h: fake_history.FakeHistory = .{};
    h.install(&s);
    s.complete = &fake_readline.menuComplete;
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());

    // The first Tab leaves the slot in place for readline itself to record the widget in once the widget returns.
    r.last_func_slot = &fake_readline.fallback;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.fallback), r.last_func_slot);

    // A second Tab follows this widget running the same command, so the plugin puts that command back in the slot, the value readline's completion code compares against.
    r.last_func_slot = test_entry_points.accept_complete;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.menuComplete), r.last_func_slot);

    r.last_func_slot = &fake_readline.fallback;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.fallback), r.last_func_slot);

    session.last_tab_command = &fake_readline.fallback;
    r.last_func_slot = test_entry_points.accept_complete;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, test_entry_points.accept_complete), r.last_func_slot);
}

test "the redisplay hook leaves the hint alone while readline runs it from a signal handler" {
    var r: fake_readline.FakeReadline = .{ .last_c_pos = 7, .screen_cols = 80 };
    var s = r.syms();
    var entry_text = "echo hello world".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{&entry_text});
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    const maps = bindingMaps(&s);
    const rows = bindings(test_entry_points);
    r.fillKeys(&maps, &rows);
    r.setLine("echo he");
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 0, fake.port());
    session.installTermHooks(&s);

    session.prep(0);
    try std.testing.expect(r.redisplay_slot == &testRedisplay);
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);

    // Readline calls the hook from its signal handler on a resize, where only its own redisplay may run.
    @memset(&session.ghost_buf, 'a');
    r.state = abi.rl_state_sighandler;
    session.redisplay();
    try std.testing.expectEqual(@as(usize, 1), r.redisplay_calls);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 'a'), session.ghost_buf[0]);

    r.state = 0;
    session.redisplay();
    try std.testing.expectEqual(@as(usize, 2), r.redisplay_calls);
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), session.ghost_buf[0]);
}

test "the hint scratch buffer is all zeroes after an erase and after the session's hooks are restored" {
    var r: fake_readline.FakeReadline = .{ .last_c_pos = 7, .screen_cols = 80 };
    var s = r.syms();
    var entry_text = "echo hello world".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{&entry_text});
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    const maps = bindingMaps(&s);
    const rows = bindings(test_entry_points);
    r.fillKeys(&maps, &rows);
    r.setLine("echo he");
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 0, fake.port());
    session.installTermHooks(&s);

    const zeros: [policy.ghost_seq_max_bytes]u8 = @splat(0);

    session.prep(0);
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    @memset(&session.ghost_buf, 'a');
    try std.testing.expect(!session.restoreTermHooks(&s));
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqualSlices(u8, &zeros, &session.ghost_buf);

    session.installTermHooks(&s);
    session.prep(0);
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    @memset(&session.ghost_buf, 'a');
    session.eraseGhost(&s);
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqualSlices(u8, &zeros, &session.ghost_buf);
    session.deprep();
}

test "the completion hook erases the hint before it runs the shell's completion function" {
    var r: fake_readline.FakeReadline = .{ .last_c_pos = 7, .screen_cols = 80 };
    var s = r.syms();
    var entry_text = "echo hello world".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{&entry_text});
    h.install(&s);
    r.setLine("echo he");
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());

    var written: [fake_readline.out_buf_bytes + 16]u8 = undefined;
    try r.openOutStream();
    defer r.closeOutStream();

    const painted = "\x1b7\x1b[2mllo world\x1b[0m\x1b8";

    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings(painted, r.drainOut(&written));

    // The stream holds the painted hint and then the erase, so the erase the hook writes is what the completion call adds to it.
    session.saved_completion = &fake_readline.recordingCompletion;
    @memset(&session.ghost_buf, 'a');
    const answer = session.attemptedCompletion("ls fooba", 3, 8);
    try std.testing.expectEqual(@as(c_long, painted.len + render.seq_erase.len), r.completion_written);
    try std.testing.expectEqualStrings("\x1b[K", r.drainOut(&written));
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), session.ghost_buf[0]);
    try std.testing.expectEqual(@as(usize, 1), r.completion_calls);
    try std.testing.expectEqualStrings("ls fooba", std.mem.span(r.completion_text));
    try std.testing.expectEqual(@as(c_int, 3), r.completion_start);
    try std.testing.expectEqual(@as(c_int, 8), r.completion_end);
    const expected: ?*anyopaque = @ptrCast(&r.completion_answer);
    try std.testing.expectEqual(expected, answer);

    r.setLine("zzz");
    session.drawGhost(&s, false);
    try std.testing.expect(!session.ghost_painted);
    @memset(&session.ghost_buf, 'a');
    _ = session.attemptedCompletion("ls fooba", 3, 8);
    try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
    try std.testing.expectEqual(@as(usize, 2), r.completion_calls);
    try std.testing.expectEqual(@as(u8, 'a'), session.ghost_buf[0]);

    session.saved_completion = null;
    r.setLine("echo he");
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    _ = r.drainOut(&written);
    @memset(&session.ghost_buf, 'a');
    try std.testing.expectEqual(@as(?*anyopaque, null), session.attemptedCompletion("ls fooba", 3, 8));
    try std.testing.expectEqualStrings("\x1b[K", r.drainOut(&written));
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), session.ghost_buf[0]);
    try std.testing.expectEqual(@as(usize, 2), r.completion_calls);
}

test "a cd or ls line paints no hint whatever history holds" {
    var cd_zzz = "cd zzz/old/path".*;
    var ls_zzz = "ls zzz/old/path".*;
    var cd_path = "cd /very/long/old/path".*;
    var ls_path = "ls /very/long/old/path".*;
    var h: fake_history.FakeHistory = .{};
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80, .last_c_pos = 3 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    h.setLines(&.{ &cd_zzz, &ls_zzz });
    fake_helper.seedListing(&session.dir, &fake, "cd zzz", "apple/\x00");
    for ([_][]const u8{ "cd zzz", "ls zzz" }) |line| {
        r.setLine(line);
        r.last_c_pos = 6;
        session.drawGhost(&s, false);
        try std.testing.expect(!session.ghost_painted);
        try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
    }

    h.setLines(&.{ &cd_path, &ls_path });
    fake_helper.seedInFlight(&session.dir, &fake, "cd ", &.{});
    for ([_][]const u8{ "cd ", "ls " }) |line| {
        r.setLine(line);
        r.last_c_pos = 3;
        session.drawGhost(&s, false);
        try std.testing.expect(!session.ghost_painted);
        try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
    }

    try std.testing.expectEqual(@as(usize, 2), fake.count);
    session.dir.clear();
    try std.testing.expect(fake.at(1).abandoned);
}

test "a cached listing answers a second prefix without starting another helper" {
    var h: fake_history.FakeHistory = .{};
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80, .last_c_pos = 4 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());
    fake_helper.seedListing(&session.dir, &fake, "cd a", "aardvark.txt\x00apple/\x00banana/\x00");
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    r.setLine("cd a");
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mpple/\x1b[0m\x1b8", r.drainOut(&written));

    session.eraseGhost(&s);
    try std.testing.expectEqualStrings("\x1b[K", r.drainOut(&written));
    r.setLine("cd ap");
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mple/\x1b[0m\x1b8", r.drainOut(&written));
    try std.testing.expectEqual(@as(usize, 1), fake.count);
}

test "the accept path reads the cache and starts no helper" {
    var h: fake_history.FakeHistory = .{};
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80, .last_c_pos = 5 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());
    r.setLine("cd ");

    // The redisplay cannot paint a hint for a key the cache holds no listing for, so the row's painted record is set here directly.
    session.ghost_painted = true;
    const missed = session.acceptOr(&s, &fake_readline.fallback, 1, 'C', false);
    try std.testing.expect(!missed.accepted);
    try std.testing.expectEqual(@as(c_int, 42), missed.status);
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);
    try std.testing.expectEqual(@as(usize, 0), fake.count);

    fake_helper.seedListing(&session.dir, &fake, "cd ap", "apple/\x00");
    r.setLine("cd ap");
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    const hit = session.acceptOr(&s, &fake_readline.fallback, 1, 'C', false);
    try std.testing.expect(hit.accepted);
    try std.testing.expectEqualStrings("ple/", r.inserted[0..r.inserted_len]);
    try std.testing.expectEqual(@as(c_int, 0), hit.status);
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.count);
}

test "a listing that ends completes the cache and paints the path hint" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "apple", std.Io.Dir.Permissions.fromMode(0o755));
    try tmp.dir.writeFile(io, .{ .sub_path = "banana.txt", .data = "" });
    var root_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const root = try fixture.tmpPath(&tmp, &root_buf);
    var line_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const line = try std.fmt.bufPrint(&line_buf, "cd {s}/", .{root});

    var h: fake_history.FakeHistory = .{};
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    // The cache is built over the real helper lifecycle, since the listing has to come from a real child reading the directory.
    var session: Session = testSession(s, 1, dir_spawn.lifecycle);
    r.setLine(line);
    r.last_c_pos = @intCast(line.len);

    session.drawGhost(&s, false);
    try std.testing.expect(!session.ghost_painted);

    var written: [fake_readline.out_buf_bytes]u8 = undefined;
    var painted = false;
    var polls: usize = 0;
    while (!painted) {
        if (polls >= 200) return error.TestTimeout;
        polls += 1;
        fixture.sleepMs(5);
        session.drawGhost(&s, false);
        painted = session.ghost_painted;
    }
    try std.testing.expectEqualStrings("\x1b7\x1b[2mapple/\x1b[0m\x1b8", r.drainOut(&written));

    session.dir.clear();
    try fixture.expectNoChildren();
}

test "a listing that arrives after a hint was painted changes nothing the accept inserts" {
    var entry_text = "echo hello world".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{&entry_text});
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80, .last_c_pos = 7 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());

    fake_helper.seedInFlight(&session.dir, &fake, "cd src/a", &.{ .would_block, .{ .data = "apple/\x00" }, .end });
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    r.setLine("echo he");
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo world\x1b[0m\x1b8", r.drainOut(&written));

    // The accept reads the cache without draining the pipe, so what goes into the line is what the row shows.
    const accepted = session.acceptOr(&s, &fake_readline.fallback, 1, 'C', false);
    try std.testing.expect(accepted.accepted);
    try std.testing.expectEqualStrings("llo world", r.inserted[0..r.inserted_len]);
    try std.testing.expectEqual(@as(usize, 1), fake.at(0).at);
    try std.testing.expectEqualStrings("\x1b[K", r.drainOut(&written));

    r.setLine("cd src/a");
    r.last_c_pos = 8;
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mpple/\x1b[0m\x1b8", r.drainOut(&written));
    try std.testing.expectEqual(@as(usize, 3), fake.at(0).at);
}

test "a cd or ls line waiting on its listing draws nothing even when history would answer" {
    var cd_text = "cd /very/long/old/path".*;
    var ls_text = "ls /very/long/old/path".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ &cd_text, &ls_text });
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());
    fake_helper.seedInFlight(&session.dir, &fake, "cd ", &.{});
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    const lines = [_][]const u8{ "cd ", "ls " };
    var draws: usize = 0;
    while (true) {
        if (draws >= 200) return error.TestTimeout;
        r.setLine(lines[draws % lines.len]);
        r.last_c_pos = 3;
        session.drawGhost(&s, false);
        try std.testing.expect(!session.ghost_painted);
        try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
        draws += 1;
        switch (session.dir.answer(line_request.expectWanted("cd "), .read_only)) {
            .waiting => {},
            .none => break,
            else => return error.ExpectedWait,
        }
    }

    session.drawGhost(&s, false);
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
    try std.testing.expectEqual(@as(usize, 1), fake.count);
}

test "a cd or ls line with no listing yet starts one and draws no history hint" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "apple", std.Io.Dir.Permissions.fromMode(0o755));
    var root_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const root = try fixture.tmpPath(&tmp, &root_buf);
    var cd_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const cd_line = try std.fmt.bufPrint(&cd_buf, "cd {s}/", .{root});
    var ls_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const ls_line = try std.fmt.bufPrint(&ls_buf, "ls {s}/", .{root});
    var cd_entry_buf: [std.Io.Dir.max_path_bytes + 32]u8 = undefined;
    const cd_entry = try std.fmt.bufPrintSentinel(&cd_entry_buf, "{s}old/path", .{cd_line}, 0);
    var ls_entry_buf: [std.Io.Dir.max_path_bytes + 32]u8 = undefined;
    const ls_entry = try std.fmt.bufPrintSentinel(&ls_entry_buf, "{s}old/path", .{ls_line}, 0);

    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ cd_entry.ptr, ls_entry.ptr });
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    // The cache here is built over the real helper lifecycle, since the point of the test is the helper a real `cd ` line forks.
    var session: Session = testSession(s, 1, dir_spawn.lifecycle);
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    for ([_][]const u8{ cd_line, ls_line }) |line| {
        r.setLine(line);
        r.last_c_pos = @intCast(line.len);
        session.drawGhost(&s, false);
        try std.testing.expect(!session.ghost_painted);
        try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
        try std.testing.expect(!picker_child.collected(-1));
        session.dir.clear();
        try fixture.expectNoChildren();
    }
}

test "a cd or ls line leaves the history list unread" {
    var cd_entry = "cd apple/".*;
    var echo_entry = "echo hello world".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ &echo_entry, &cd_entry });
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var fake: fake_helper.FakeHelper = .{};
    var session: Session = testSession(s, 1, fake.port());
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    fake_helper.seedListing(&session.dir, &fake, "cd ", "apple/\x00");
    r.setLine("cd a");
    r.last_c_pos = 4;
    session.drawGhost(&s, false);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mpple/\x1b[0m\x1b8", r.drainOut(&written));
    try std.testing.expectEqual(@as(usize, 0), h.list_calls);
    try std.testing.expectEqualStrings("pple/", session.visibleGhost(&s, false).?);
    try std.testing.expectEqual(@as(usize, 0), h.list_calls);

    r.setLine("echo he");
    r.last_c_pos = 7;
    session.drawGhost(&s, false);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo world\x1b[0m\x1b8", r.drainOut(&written));
    try std.testing.expect(h.list_calls > 0);
}
