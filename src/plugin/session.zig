//! The readline lifecycle the plugin drives: the prep and deprep depth, the hook and key-binding slots it holds, the ghost row it paints and accepts, and the buffer the hint is drawn into.
//! The `callconv(.c)` entry points readline calls stay in `src/plugin.zig` and arrive here as `EntryPoints`, since a hook slot, a key binding and `rl_last_func` hold a thunk's address rather than a method's.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const adapters = @import("../bash/adapters.zig");
const symbols = @import("../bash/syms.zig");
const hint = @import("../hint/hint.zig");
const policy = @import("../hint/policy.zig");
const render = @import("../hint/render.zig");
const store = @import("../history/store.zig");

const Syms = symbols.Syms;

const fake_history = @import("../testing/fake_history.zig");
const fake_readline = @import("../testing/fake_readline.zig");

/// `char *getenv (const char *)`, read on every redisplay so the hint follows a `TERM` the shell changed.
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// The `callconv(.c)` entry points the plugin root declares and readline calls: the four hook slots and the four key widgets, whose addresses a hook slot, a key binding and `rl_last_func` all hold rather than a method's.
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

/// What a widget did with its key: `accepted` is true when the hint on the row went into the line and `status` is what that insert returned, and false when no hint was on the row, where `status` is what the fallback command returned.
const Outcome = struct {
    accepted: bool,
    status: c_int,
};

/// The rows of `bindings`, which sizes `saved_bindings` here and the fake keymap a test fills with the same key sequences.
const binding_count = 7;

/// The buffer one redisplay builds its escape sequence in: the longest suffix a hint draws between the opening and closing sequences.
const ghost_buf_bytes = policy.ghost_max_bytes + render.ghost_open.len + render.ghost_close.len;

/// The key sequences the widgets go on. Every sequence keeps the command it held before the plugin took it over while no hint is on the row, so binding them adds nothing but the accept.
fn bindings(e: EntryPoints) [binding_count]policy.Binding {
    return .{
        .{ .keyseq = "\x1b[C", .widget = e.accept_forward_char, .default = .forward_char }, // Right arrow.
        .{ .keyseq = "\x1bOC", .widget = e.accept_forward_char, .default = .forward_char }, // Right arrow in application cursor mode.
        .{ .keyseq = "\x1b[F", .widget = e.accept_end_of_line, .default = .end_of_line }, // End.
        .{ .keyseq = "\x1bOF", .widget = e.accept_end_of_line, .default = .end_of_line }, // End in application cursor mode.
        .{ .keyseq = "\t", .widget = e.accept_complete, .default = .complete }, // Tab (`\C-i`).
        .{ .keyseq = "\r", .widget = e.submit_line, .default = .newline }, // Enter (`\C-m`).
        .{ .keyseq = "\n", .widget = e.submit_line, .default = .newline }, // Line feed (`\C-j`).
    };
}

/// The emacs map for the default editing mode and vi's insertion map, so a vi-mode line accepts a hint the same way.
fn bindingMaps(s: *const Syms) [policy.keymap_count]abi.Keymap {
    return .{ s.emacs_standard_keymap, s.vi_insertion_keymap };
}

/// Everything a loaded plugin holds while the shell runs: what a load resolved, how deep the prep wrapper is, the slots the plugin displaced, the hint on the row and the buffer it was drawn into.
pub const Session = struct {
    /// The table a successful load resolved: it survives an unload, so a second load installs nothing twice and the widgets still have a table to read.
    syms: ?Syms = null,
    /// How many readline sessions the prep wrapper is inside, so exactly one outermost prep installs the hooks and the key bindings and one outermost deprep takes them out.
    prep_depth: usize = 0,
    term_hooked: bool = false,
    original_prep: ?abi.IntFn = null,
    original_deprep: ?abi.VoidFn = null,
    saved_redisplay: ?abi.VoidFn = null,
    saved_completion: ?abi.AttemptedCompletionFn = null,
    completion_hooked: bool = false,
    /// The command each bound key sequence held before the plugin bound its widget, filled only while the plugin holds that key, so a repeated prep records readline's command rather than the plugin's own widget.
    saved_bindings: [policy.keymap_count][binding_count]?abi.CommandFn = @splat(@splat(null)),
    /// True once a slot the plugin installed into was found holding another function: the deprep that sees that has no one to report it to, so the record is what the unload warns on afterwards.
    hook_written_over: bool = false,
    ghost_painted: bool = false,
    /// The command the Tab widget ran on the previous key, or null when that key accepted a hint or no Tab has run, so a repeated Tab knows which completion command readline would have seen twice.
    last_tab_command: ?abi.CommandFn = null,
    /// Scratch for one redisplay's escape sequence, zeroed when the hint leaves the row and when the session's hooks are restored, so no history text stays in the plugin's data once the hint is off screen.
    ghost_buf: [ghost_buf_bytes]u8 = undefined,
    /// The `callconv(.c)` thunks the plugin root declares, which every hook the plugin installs and every identity check it makes compares against.
    entry_points: EntryPoints,

    /// `rl_prep_term_function`: readline has just taken the terminal. The outermost prep installs the redisplay and completion hooks, binds the accept widgets and keeps the pointers it displaces; a nested prep only counts depth, so it cannot install over the outermost one.
    /// A hook the plugin already holds is left alone, exactly as `installKeyBindings` leaves a binding it already holds, so a prep that repeats cannot record the plugin's own widget as the pointer to call.
    pub fn prep(self: *Session, meta_flag: c_int) void {
        const s = if (self.syms) |*v| v else return;
        const original = self.original_prep orelse return;
        self.prep_depth += 1;
        original(meta_flag);
        if (self.prep_depth != 1) return;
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

    /// `rl_deprep_term_function`: readline is giving the terminal back. The outermost deprep erases a hint that is still on the row while readline still owns the terminal, which is the case on a session that ends without a redisplay or a press of the plugin's Enter key, such as a SIGINT; then it puts back the key bindings and the pointers the outermost prep displaced and forgets the hint, since nothing of the redisplay that painted it runs again.
    pub fn deprep(self: *Session) void {
        const s = if (self.syms) |*v| v else return;
        const original = self.original_deprep orelse return;
        if (self.prep_depth == 1) self.eraseGhost(s);
        if (self.prep_depth > 0) self.prep_depth -= 1;
        original();
        if (self.prep_depth == 0) _ = self.restoreSessionHooks(s);
    }

    /// `rl_redisplay_function` while the plugin owns the redisplay: erase the hint the previous redisplay painted, let readline draw the line and place the cursor, then paint the hint for the line as it now stands.
    /// Readline calls the hook from its own signal handler, such as SIGWINCH on a resize, with `RL_STATE_SIGHANDLER` set; the plugin writes nothing there and only readline's own redraw runs, since stdio is not async-signal-safe.
    pub fn redisplay(self: *Session) void {
        const s = if (self.syms) |*v| v else return;
        const original = self.saved_redisplay orelse return;
        if (s.readline_state.* & abi.rl_state_sighandler != 0) {
            original();
            return;
        }
        self.eraseGhost(s);
        original();
        self.drawGhost(s, terminalDumb());
    }

    /// `rl_attempted_completion_function` while the plugin owns the completion hook: a completion listing is about to be written, so the hint row is cleared before the shell's own completion function runs. Returns what the shell's own completion function returns, or null when the shell installed none, which tells readline to use its own default filename completion.
    pub fn attemptedCompletion(self: *Session, text: [*:0]const u8, start: c_int, end: c_int) ?*anyopaque {
        const s = if (self.syms) |*v| v else return null;
        self.eraseGhost(s);
        const original = self.saved_completion orelse return null;
        return original(text, start, end);
    }

    /// Right arrow: the fallback moves the point one character right.
    pub fn acceptForwardChar(self: *Session, count: c_int, key: c_int) c_int {
        const s = if (self.syms) |*v| v else return 0;
        return self.acceptOr(s, self.keyFallback(s, .forward_char), count, key, terminalDumb()).status;
    }

    /// End: the fallback moves the point to the end of the line.
    pub fn acceptEndOfLine(self: *Session, count: c_int, key: c_int) c_int {
        const s = if (self.syms) |*v| v else return 0;
        return self.acceptOr(s, self.keyFallback(s, .end_of_line), count, key, terminalDumb()).status;
    }

    /// Tab: the fallback completes, so completion keeps working on a line with no hint.
    /// Readline recognises a second consecutive completion attempt by comparing `rl_last_func` with the completion command, and records the command it dispatched in `rl_last_func` once that command returns, so a Tab running the command through this widget leaves the widget itself in the slot and never matches; a Tab whose predecessor was this widget running the same fallback puts that fallback back in the slot first, which is what the completion command would have found.
    pub fn acceptComplete(self: *Session, count: c_int, key: c_int) c_int {
        const s = if (self.syms) |*v| v else return 0;
        const fallback = self.keyFallback(s, .complete);
        // Readline writes the command it dispatches into `rl_last_func` on the next key, so a value an accept leaves here reaches nothing.
        if (s.last_func.* == self.entry_points.accept_complete and self.last_tab_command == fallback) s.last_func.* = fallback;
        const result = self.acceptOr(s, fallback, count, key, terminalDumb());
        self.last_tab_command = if (result.accepted) null else fallback;
        return result.status;
    }

    /// Enter: clears the hint off the row before readline submits, so the dim text is not left behind on the command line, and never accepts: the line runs as typed.
    pub fn submitLine(self: *Session, count: c_int, key: c_int) c_int {
        const s = if (self.syms) |*v| v else return 0;
        self.eraseGhost(s);
        return self.keyFallback(s, .newline)(count, key);
    }

    /// Accepts the hint on the row: the dim text comes off the row, the rest of the matched history entry goes into the line at the point, and the point ends at the end of the line, which is the whole entry because a hint is only drawn at the end of the line.
    /// With no hint on the row `fallback` runs, so the key keeps the command it held before the plugin took it over.
    fn acceptOr(self: *Session, s: *const Syms, fallback: abi.CommandFn, count: c_int, key: c_int, term_dumb: bool) Outcome {
        const suffix = self.visibleGhost(s, term_dumb) orelse return .{ .accepted = false, .status = fallback(count, key) };
        self.eraseGhost(s);
        const status = s.insert_text(suffix);
        s.point.* = s.end.*;
        return .{ .accepted = true, .status = status };
    }

    /// Erases the hint the previous redisplay painted, from the cursor that `ghost_close` left at the start of the hint text to the end of the row, and clears the buffer the hint was drawn into. A nested readline session never owns the row the hint was painted on, so it leaves the record for the outermost session.
    fn eraseGhost(self: *Session, s: *const Syms) void {
        if (!self.ghost_painted or self.prep_depth != 1) return;
        self.ghost_painted = false;
        self.clearGhostBuf();
        adapters.out(s, render.seq_erase);
    }

    /// Paints the hint when the guards allow one, a source has a match and the columns left on the row can hold part of it; the columns are counted from `_rl_last_c_pos`, the column readline has just left the cursor in.
    fn drawGhost(self: *Session, s: *const Syms, term_dumb: bool) void {
        const line = currentLine(s) orelse return;
        if (!policy.ghostAllowed(guards(s, line, term_dumb, self.prep_depth))) return;
        const suffix = switch (hint.decide(line, hintInputs(s)).plan) {
            .draw => |suffix| suffix,
            .wait, .none => return,
        };
        const cols = adapters.screenColumns(s);
        const room = @as(i64, cols) - @as(i64, @max(s.last_c_pos.*, 0)) - 1;
        if (room <= 0) return;
        const seq = render.seqGhost(&self.ghost_buf, suffix, @intCast(room));
        if (seq.len == 0) return;
        adapters.out(s, seq);
        self.ghost_painted = true;
    }

    /// Zeroes the buffer the last hint was drawn into; `std.crypto.secureZero` zeroes through a `volatile` slice, so no later redisplay can optimise the clear away.
    fn clearGhostBuf(self: *Session) void {
        std.crypto.secureZero(u8, &self.ghost_buf);
    }

    /// A binding the plugin already holds is left alone, so a prep that repeats cannot record the plugin's own widget as its predecessor.
    fn installKeyBindings(self: *Session, s: *const Syms) void {
        for (bindingMaps(s), 0..) |map, map_index| {
            for (bindings(self.entry_points), 0..) |binding, i| {
                if (self.saved_bindings[map_index][i] != null) continue;
                self.saved_bindings[map_index][i] = replaceBinding(s, map, binding);
            }
        }
    }

    /// Puts back the command the plugin displaced for a key it still holds, and leaves alone a key that holds some other command now, such as a `bind` of the user's made while the plugin held the key.
    /// The record of what the plugin displaced is cleared either way, so the next prompt binds the widget over the key again and records the command the key holds then, the user's included, as the command the widget runs while no hint is on the row.
    fn restoreKeyBindings(self: *Session, s: *const Syms) void {
        for (bindingMaps(s), 0..) |map, map_index| {
            for (bindings(self.entry_points), 0..) |binding, i| {
                const previous = self.saved_bindings[map_index][i] orelse continue;
                self.saved_bindings[map_index][i] = null;
                if (s.function_of_keyseq(binding.keyseq, map, null) != binding.widget) continue;
                _ = s.bind_keyseq_in_map(binding.keyseq, previous, map);
            }
        }
    }

    /// Restores the redisplay and completion pointers and the key bindings the outermost prep replaced and forgets the hint, so readline's own redisplay, completion function and key commands are back in those slots; the prep and deprep wrappers stay installed here, and `restoreTermHooks` is what takes them out on unload.
    /// The hint record is cleared without erasing the row: the erase belongs to `deprep`, which writes it before readline gives the terminal back, so this path writes nothing to a terminal the plugin no longer owns.
    /// Returns whether a slot the plugin wrote into holds some other function now: the plugin's own hook is then still reachable from that function, so unloading the library would leave it calling into freed code.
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
        if (stuck) self.hook_written_over = true;
        return stuck;
    }

    /// Installs the prep and deprep wrappers once; the pointers found in those two slots are the ones `restoreTermHooks` puts back.
    pub fn installTermHooks(self: *Session, s: *const Syms) void {
        if (self.term_hooked) return;
        self.original_prep = s.prep_term_function.*;
        self.original_deprep = s.deprep_term_function.*;
        s.prep_term_function.* = self.entry_points.prep;
        s.deprep_term_function.* = self.entry_points.deprep;
        self.term_hooked = true;
    }

    /// Puts the prep and deprep wrappers back and, through `restoreSessionHooks`, any redisplay, completion or key binding the plugin displaced, so a disabled plugin leaves readline as it found it.
    /// The session depth is reset here as well: an unload while a readline session is live, such as `enable -d` from a `bind -x` widget, leaves no deprep coming, and a counter stuck at one would make the plugin inert from then on.
    /// Returns whether a slot the plugin wrote into holds some other function now, as `restoreSessionHooks` does for the slots it restores.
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

    /// The hint a widget accepts: the suffix the line as it stands now extends to, or null when no hint is on the row.
    /// It is recomputed from the buffer and the guard table rather than trusted from the bytes painted last, so a key that arrives while the row holds a hint still accepts only what a source answers and the guards allow.
    fn visibleGhost(self: *const Session, s: *const Syms, term_dumb: bool) ?[:0]const u8 {
        if (!self.ghost_painted) return null;
        const line = currentLine(s) orelse return null;
        if (!policy.ghostAllowed(guards(s, line, term_dumb, self.prep_depth))) return null;
        return switch (hint.decide(line, hintInputs(s)).plan) {
            .draw => |suffix| suffix,
            .wait, .none => null,
        };
    }

    /// The command a key runs when no hint is on the row: the one `installKeyBindings` displaced for the key sequence readline executed, in the keymap `_rl_keymap` names, which is where the plugin bound that sequence, since `rl_executing_keymap` holds the last submap of a multi-key sequence instead.
    /// With no executed key sequence, or one that matches no binding the plugin took over, the answer is readline's own default.
    fn keyFallback(self: *const Session, s: *const Syms, default: policy.ReadlineDefault) abi.CommandFn {
        if (executingKeyseq(s)) |executing| {
            const map = s.keymap.*;
            const rows = bindings(self.entry_points);
            const table: [policy.keymap_count][]const policy.Binding = @splat(&rows);
            for (bindingMaps(s), 0..) |bound_map, map_index| {
                if (map != bound_map) continue;
                if (policy.bindingIndex(&table, map_index, executing)) |i| {
                    if (self.saved_bindings[map_index][i]) |displaced| return displaced;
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
};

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

/// Copies the live readline state into the plain guard value `ghostAllowed` decides on. `term_dumb` and `depth` arrive from the caller, so the only state the function reads is the `Syms` it is given and a test can call it without touching the plugin's own state.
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

/// The hint's inputs for the line as it stands: the path source owns no line, so the history list readline holds is the one source that answers.
fn hintInputs(s: *const Syms) hint.Inputs {
    return .{ .path = .not_mine, .history = historyEntries(s) };
}

/// The history list as readline holds it, bounded by both `history_length` and the list's own null entry, or an empty slice when the shell holds no list.
fn historyEntries(s: *const Syms) []const ?*abi.HistEntry {
    const list = s.history_list() orelse return &.{};
    return store.historyEntries(list, s.history_length.*);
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

/// The `callconv(.c)` entry points a test session holds. Each has an address of its own, so a hook slot, a key binding and `rl_last_func` can be compared against the one the session installed, and none of them runs: a test drives the session's methods directly.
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

/// Fills the fake keymap with every key sequence the plugin binds, in both keymaps it binds them into, each holding the command readline has before the plugin takes the key over.
fn fillKeys(r: *fake_readline.FakeReadline, s: *const Syms, e: EntryPoints) void {
    const maps = bindingMaps(s);
    const rows = bindings(e);
    r.fillKeys(&maps, &rows);
}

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

    // The session depth is an argument of the table, not something it reads out of the plugin's own state.
    try std.testing.expectEqual(@as(usize, 2), guards(&s, "git c", false, 2).prep_depth);
}

test "a key with a hint inserts the rest of the history line and a key without one runs its own command" {
    var entry_text = "echo hello world".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{&entry_text});
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    h.install(&s);
    r.setLine("echo he");
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };

    // No hint on the row: the key runs readline's own command and the line is left alone.
    const fellBack = session.acceptOr(&s, &fake_readline.fallback, 1, 'C', false);
    try std.testing.expect(!fellBack.accepted);
    try std.testing.expectEqual(@as(c_int, 42), fellBack.status);
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);
    try std.testing.expectEqual(@as(usize, 0), r.inserted_len);

    // A hint on the row: the line grows by the rest of the history entry, the point ends after it and the hint record is cleared.
    session.ghost_painted = true;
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
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };

    var written: [fake_readline.out_buf_bytes + 16]u8 = undefined;

    // Six columns are left after the cursor column, one short of the right edge: the seven byte suffix is cut to six, and the hint is dimmed between the cursor save and restore.
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo wo\x1b[0m\x1b8", r.drainOut(&written));

    // Erasing the hint takes it off the row, and the whole suffix fits when the row is wide enough.
    session.eraseGhost(&s);
    try std.testing.expectEqualStrings("\x1b[K", r.drainOut(&written));
    r.screen_cols = 80;
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo world\x1b[0m\x1b8", r.drainOut(&written));

    // The last column on the row is left for the cursor, so nothing is drawn there: the previous hint stays on the row and nothing reaches the stream.
    r.last_c_pos = 79;
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);

    // A dumb terminal draws nothing either, and the record of the hint on the row stays as it was.
    r.last_c_pos = 7;
    session.drawGhost(&s, true);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
}

test "a repeated prep keeps the pointers it saved and two depreps unwind the depth and restore them" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    fillKeys(&r, &s, test_entry_points);
    var session: Session = .{ .entry_points = test_entry_points, .syms = s };
    session.installTermHooks(&s);

    // The outermost prep displaces the pointers readline had, saves them and binds the widgets.
    session.prep(0);
    try std.testing.expectEqual(@as(usize, 1), session.prep_depth);
    try std.testing.expect(r.redisplay_slot == &testRedisplay);
    try std.testing.expect(session.saved_redisplay.? == &fake_readline.originalRedisplay);
    try std.testing.expect(r.completion_slot == &testAttemptedCompletion);
    try std.testing.expect(session.saved_completion.? == &fake_readline.originalCompletion);
    for (session.saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell.? == &fake_readline.boundWidget);
    }

    // A prep that repeats inside the outermost session only counts depth: the saved pointers stay the ones readline had rather than the plugin's own hooks, and the recorded bindings stay readline's commands.
    session.prep(0);
    try std.testing.expectEqual(@as(usize, 2), session.prep_depth);
    try std.testing.expect(session.saved_redisplay.? == &fake_readline.originalRedisplay);
    try std.testing.expect(r.redisplay_slot == &testRedisplay);
    try std.testing.expect(session.saved_completion.? == &fake_readline.originalCompletion);
    try std.testing.expect(r.completion_slot == &testAttemptedCompletion);
    for (session.saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell.? == &fake_readline.boundWidget);
    }

    // The inner deprep ends only the nested session: the outermost one is still live, so its hooks stay in place.
    session.deprep();
    try std.testing.expectEqual(@as(usize, 1), session.prep_depth);
    try std.testing.expect(r.redisplay_slot == &testRedisplay);
    try std.testing.expect(r.completion_slot == &testAttemptedCompletion);

    // The outermost deprep puts every pointer and every binding back and forgets what it saved.
    session.deprep();
    try std.testing.expectEqual(@as(usize, 0), session.prep_depth);
    try std.testing.expect(r.redisplay_slot == &fake_readline.originalRedisplay);
    try std.testing.expect(r.completion_slot == &fake_readline.originalCompletion);
    try std.testing.expect(session.saved_redisplay == null);
    try std.testing.expect(session.saved_completion == null);
    for (r.keys[0..r.key_count]) |entry| try std.testing.expect(entry.widget == &fake_readline.boundWidget);
    for (session.saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell == null);
    }
}

test "a binding round trip puts the original commands back and leaves a macro or a nested keymap alone" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    fillKeys(&r, &s, test_entry_points);
    var session: Session = .{ .entry_points = test_entry_points, .syms = s };

    // Tab in the emacs map readline holds as a macro and Right arrow in the vi insertion map it holds as another keymap: neither is a command to put back, so the plugin skips both.
    var macro_binding: ?[*:0]const u8 = null;
    var keymap_binding: ?[*:0]const u8 = null;
    for (bindings(test_entry_points)) |binding| {
        if (std.mem.eql(u8, std.mem.span(binding.keyseq), "\t")) macro_binding = binding.keyseq;
        if (std.mem.eql(u8, std.mem.span(binding.keyseq), "\x1b[C")) keymap_binding = binding.keyseq;
    }
    const macro_keyseq = macro_binding orelse return error.TestExpectedBinding;
    const keymap_keyseq = keymap_binding orelse return error.TestExpectedBinding;
    r.keyEntry(macro_keyseq, fake_readline.emacs_map).kind = fake_readline.keymap_ismacr;
    r.keyEntry(keymap_keyseq, fake_readline.vi_map).kind = fake_readline.keymap_iskmap;

    // The second install stands for a prep that repeats: it leaves the recorded commands where the outermost install put them.
    session.installKeyBindings(&s);
    session.installKeyBindings(&s);

    for (bindingMaps(&s), 0..) |map, map_index| {
        for (bindings(test_entry_points), 0..) |binding, i| {
            const entry = r.keyEntry(binding.keyseq, map);
            const skipped = (map == fake_readline.emacs_map and binding.keyseq == macro_keyseq) or (map == fake_readline.vi_map and binding.keyseq == keymap_keyseq);
            if (skipped) {
                try std.testing.expect(entry.widget == &fake_readline.boundWidget);
                try std.testing.expect(session.saved_bindings[map_index][i] == null);
                continue;
            }
            try std.testing.expect(entry.widget == binding.widget);
            try std.testing.expect(session.saved_bindings[map_index][i].? == &fake_readline.boundWidget);
        }
    }

    session.restoreKeyBindings(&s);
    for (r.keys[0..r.key_count]) |entry| try std.testing.expect(entry.widget == &fake_readline.boundWidget);
    for (session.saved_bindings) |row| {
        for (row) |cell| try std.testing.expect(cell == null);
    }
}

test "a key with no hint runs the command the plugin displaced over readline's default" {
    var r: fake_readline.FakeReadline = .{ .executing_keyseq = "\x1b[C", .key_sequence_length = 3 };
    const s = r.syms();
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };

    // With nothing captured for Right arrow the key runs readline's own command, `boundWidget`, which returns 0.
    try std.testing.expectEqual(@as(c_int, 0), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 0), r.fallback_calls);

    // A command the plugin displaced on Right arrow in the emacs map is the one the key runs instead.
    session.saved_bindings[0][0] = &fake_readline.fallback;
    try std.testing.expectEqual(@as(c_int, 42), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);

    // The matching key in the vi insertion map carries its own displaced command, so a key readline is executing there runs that one rather than the emacs map's.
    session.saved_bindings[1][0] = &fake_readline.boundWidget;
    r.keymap = fake_readline.vi_map;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);

    session.saved_bindings[1][0] = &fake_readline.fallback;
    try std.testing.expectEqual(@as(c_int, 42), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 2), r.fallback_calls);

    // The alias the plugin captured nothing for keeps readline's own command for that key rather than the command saved for the alias the same widget holds, and the other alias keeps its own saved command.
    r.keymap = fake_readline.emacs_map;
    session.saved_bindings[0][0] = &fake_readline.fallback;
    r.executing_keyseq = "\x1bOC";
    try std.testing.expectEqual(@as(c_int, 0), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 2), r.fallback_calls);
    r.executing_keyseq = "\x1b[C";
    try std.testing.expectEqual(@as(c_int, 42), session.acceptForwardChar(1, 'C'));
    try std.testing.expectEqual(@as(usize, 3), r.fallback_calls);

    // Two aliases that had different commands before the plugin took them each keep their own: End in application cursor mode runs the command the user put there, while `\x1b[F` runs the one it had.
    session.saved_bindings[0][2] = &fake_readline.boundWidget;
    session.saved_bindings[0][3] = &fake_readline.fallback;
    r.executing_keyseq = "\x1b[F";
    try std.testing.expectEqual(@as(c_int, 0), session.acceptEndOfLine(1, 'F'));
    try std.testing.expectEqual(@as(usize, 3), r.fallback_calls);
    r.executing_keyseq = "\x1bOF";
    try std.testing.expectEqual(@as(c_int, 42), session.acceptEndOfLine(1, 'O'));
    try std.testing.expectEqual(@as(usize, 4), r.fallback_calls);

    // A key sequence that matches no binding of the plugin, and a length readline reports as zero, both fall through to readline's own command instead of a saved one.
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

    // Enter runs the command its own key displaced as well, so a binding of the user's on either newline sequence survives the plugin.
    r.executing_keyseq = "\r";
    r.key_sequence_length = 1;
    session.saved_bindings[0][5] = &fake_readline.fallback;
    session.saved_bindings[0][6] = &fake_readline.boundWidget;
    try std.testing.expectEqual(@as(c_int, 42), session.submitLine(1, 'm'));
    try std.testing.expectEqual(@as(usize, 5), r.fallback_calls);
    r.executing_keyseq = "\n";
    try std.testing.expectEqual(@as(c_int, 0), session.submitLine(1, 'j'));
    try std.testing.expectEqual(@as(usize, 5), r.fallback_calls);
}

test "a repeated Tab shows readline the completion command it runs as the last command" {
    var r: fake_readline.FakeReadline = .{ .executing_keyseq = "\t", .key_sequence_length = 1 };
    var s = r.syms();
    s.complete = &fake_readline.menuComplete;
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };

    // The first Tab follows another command, so it stays a first completion attempt and leaves the slot in place for readline itself to record the widget in once the widget returns.
    r.last_func_slot = &fake_readline.fallback;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.fallback), r.last_func_slot);

    // The second Tab follows this same widget running the same completion command, so the plugin puts that command back in the slot before calling it, which is the value readline's completion code compares against.
    r.last_func_slot = test_entry_points.accept_complete;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.menuComplete), r.last_func_slot);

    // A Tab after any other command is a first attempt again, even though the Tab before that one was this widget.
    r.last_func_slot = &fake_readline.fallback;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.fallback), r.last_func_slot);

    // A Tab whose predecessor ran a different command does not repeat it: the plugin compares the command it is about to run, so a fallback that changed between two Tabs starts a first attempt.
    session.last_tab_command = &fake_readline.fallback;
    r.last_func_slot = test_entry_points.accept_complete;
    try std.testing.expectEqual(@as(c_int, 0), session.acceptComplete(1, '\t'));
    try std.testing.expectEqual(@as(?abi.CommandFn, test_entry_points.accept_complete), r.last_func_slot);
}

test "the redisplay hook leaves the hint alone while readline runs it from a signal handler" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    fillKeys(&r, &s, test_entry_points);
    r.setLine("");
    var session: Session = .{ .entry_points = test_entry_points, .syms = s };
    session.installTermHooks(&s);

    session.prep(0);
    try std.testing.expect(r.redisplay_slot == &testRedisplay);

    // Readline calls the hook from its signal handler on a resize: only readline's own redraw runs, and the hint record and scratch buffer stay untouched.
    @memset(&session.ghost_buf, 'a');
    session.ghost_painted = true;
    r.state = abi.rl_state_sighandler;
    session.redisplay();
    try std.testing.expectEqual(@as(usize, 1), r.redisplay_calls);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 'a'), session.ghost_buf[0]);

    // The normal redisplay erases the hint and clears the scratch buffer before readline redraws.
    r.state = 0;
    session.redisplay();
    try std.testing.expectEqual(@as(usize, 2), r.redisplay_calls);
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), session.ghost_buf[0]);
}

test "the hint scratch buffer is all zeroes after an erase and after the session's hooks are restored" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    fillKeys(&r, &s, test_entry_points);
    var session: Session = .{ .entry_points = test_entry_points, .syms = s };

    const zeros: [ghost_buf_bytes]u8 = @splat(0);

    // A session that ends while a hint is still on the row clears the buffer as it restores the hooks.
    @memset(&session.ghost_buf, 'a');
    session.ghost_painted = true;
    session.prep_depth = 1;
    try std.testing.expect(!session.restoreTermHooks(&s));
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqualSlices(u8, &zeros, &session.ghost_buf);

    // Erasing the hint off the row clears it as well.
    @memset(&session.ghost_buf, 'a');
    session.ghost_painted = true;
    session.prep_depth = 1;
    session.eraseGhost(&s);
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqualSlices(u8, &zeros, &session.ghost_buf);
    session.prep_depth = 0;
}

test "the completion hook erases the hint before it runs the shell's completion function" {
    var r: fake_readline.FakeReadline = .{};
    const s = r.syms();
    try r.openOutStream();
    defer r.closeOutStream();
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };

    var written: [fake_readline.out_buf_bytes + 16]u8 = undefined;

    // A completion attempt arrives while a hint is on the row: the erase is on the shell's stream by the time the shell's function looks for matches, that function gets the arguments readline gave the hook, and its answer goes back to readline untouched.
    session.saved_completion = &fake_readline.recordingCompletion;
    @memset(&session.ghost_buf, 'a');
    session.ghost_painted = true;
    const answer = session.attemptedCompletion("ls fooba", 3, 8);
    try std.testing.expectEqual(@as(c_long, render.seq_erase.len), r.completion_written);
    try std.testing.expectEqualStrings("\x1b[K", r.drainOut(&written));
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), session.ghost_buf[0]);
    try std.testing.expectEqual(@as(usize, 1), r.completion_calls);
    try std.testing.expectEqualStrings("ls fooba", std.mem.span(r.completion_text));
    try std.testing.expectEqual(@as(c_int, 3), r.completion_start);
    try std.testing.expectEqual(@as(c_int, 8), r.completion_end);
    const expected: ?*anyopaque = @ptrCast(&r.completion_answer);
    try std.testing.expectEqual(expected, answer);

    // No hint of this plugin is on the row: nothing goes to the stream and the scratch buffer is left alone, while the shell's function still runs.
    session.ghost_painted = false;
    @memset(&session.ghost_buf, 'a');
    _ = session.attemptedCompletion("ls fooba", 3, 8);
    try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
    try std.testing.expectEqual(@as(usize, 2), r.completion_calls);
    try std.testing.expectEqual(@as(u8, 'a'), session.ghost_buf[0]);

    // The shell had no completion function of its own: readline is told so, which is what makes it fall back to its own filename completion, and the hint still went off the row first.
    session.saved_completion = null;
    session.ghost_painted = true;
    @memset(&session.ghost_buf, 'a');
    try std.testing.expectEqual(@as(?*anyopaque, null), session.attemptedCompletion("ls fooba", 3, 8));
    try std.testing.expectEqualStrings("\x1b[K", r.drainOut(&written));
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(u8, 0), session.ghost_buf[0]);
    try std.testing.expectEqual(@as(usize, 2), r.completion_calls);
}
