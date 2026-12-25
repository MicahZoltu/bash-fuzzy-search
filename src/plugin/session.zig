//! The readline lifecycle the plugin drives: the prep and deprep depth, the hook and key-binding slots it holds, the ghost row it paints and accepts, and the buffer the hint is drawn into.
//! The `callconv(.c)` entry points readline calls stay in `src/plugin.zig` and arrive here as `EntryPoints`, since a hook slot, a key binding and `rl_last_func` hold a thunk's address rather than a method's.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const adapters = @import("../bash/adapters.zig");
const symbols = @import("../bash/syms.zig");
const policy = @import("../hint/policy.zig");
const render = @import("../hint/render.zig");
const store = @import("../history/store.zig");

const Syms = symbols.Syms;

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
pub const Outcome = struct {
    accepted: bool,
    status: c_int,
};

/// The rows of `bindings`, which sizes `saved_bindings` here and the fake keymap a test fills with the same key sequences.
pub const binding_count = 7;

/// The buffer one redisplay builds its escape sequence in: the longest suffix a hint draws between the opening and closing sequences.
pub const ghost_buf_bytes = policy.ghost_max_bytes + render.ghost_open.len + render.ghost_close.len;

/// The key sequences the widgets go on. Every sequence keeps the command it held before the plugin took it over while no hint is on the row, so binding them adds nothing but the accept.
pub fn bindings(e: EntryPoints) [binding_count]policy.Binding {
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
pub fn bindingMaps(s: *const Syms) [policy.keymap_count]abi.Keymap {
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
    pub fn acceptOr(self: *Session, s: *const Syms, fallback: abi.CommandFn, count: c_int, key: c_int, term_dumb: bool) Outcome {
        const suffix = self.visibleGhost(s, term_dumb) orelse return .{ .accepted = false, .status = fallback(count, key) };
        self.eraseGhost(s);
        const status = s.insert_text(suffix);
        s.point.* = s.end.*;
        return .{ .accepted = true, .status = status };
    }

    /// Erases the hint the previous redisplay painted, from the cursor that `ghost_close` left at the start of the hint text to the end of the row, and clears the buffer the hint was drawn into. A nested readline session never owns the row the hint was painted on, so it leaves the record for the outermost session.
    pub fn eraseGhost(self: *Session, s: *const Syms) void {
        if (!self.ghost_painted or self.prep_depth != 1) return;
        self.ghost_painted = false;
        self.clearGhostBuf();
        adapters.out(s, render.seq_erase);
    }

    /// Paints the hint when the guards allow one, history has a match and the columns left on the row can hold part of it; the columns are counted from `_rl_last_c_pos`, the column readline has just left the cursor in.
    pub fn drawGhost(self: *Session, s: *const Syms, term_dumb: bool) void {
        const line = currentLine(s) orelse return;
        if (!policy.ghostAllowed(guards(s, line, term_dumb, self.prep_depth))) return;
        const suffix = historyGhost(s, line) orelse return;
        const cols = adapters.screenColumns(s);
        const room = @as(i64, cols) - @as(i64, @max(s.last_c_pos.*, 0)) - 1;
        if (room <= 0) return;
        const seq = render.seqGhost(&self.ghost_buf, suffix, @intCast(room));
        if (seq.len == 0) return;
        adapters.out(s, seq);
        self.ghost_painted = true;
    }

    /// Zeroes the buffer the last hint was drawn into; `std.crypto.secureZero` zeroes through a `volatile` slice, so no later redisplay can optimise the clear away.
    pub fn clearGhostBuf(self: *Session) void {
        std.crypto.secureZero(u8, &self.ghost_buf);
    }

    /// A binding the plugin already holds is left alone, so a prep that repeats cannot record the plugin's own widget as its predecessor.
    pub fn installKeyBindings(self: *Session, s: *const Syms) void {
        for (bindingMaps(s), 0..) |map, map_index| {
            for (bindings(self.entry_points), 0..) |binding, i| {
                if (self.saved_bindings[map_index][i] != null) continue;
                self.saved_bindings[map_index][i] = replaceBinding(s, map, binding);
            }
        }
    }

    /// Puts back the command the plugin displaced for a key it still holds, and leaves alone a key that holds some other command now, such as a `bind` of the user's made while the plugin held the key.
    /// The record of what the plugin displaced is cleared either way, so the next prompt binds the widget over the key again and records the command the key holds then, the user's included, as the command the widget runs while no hint is on the row.
    pub fn restoreKeyBindings(self: *Session, s: *const Syms) void {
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
    /// It is recomputed from the buffer and the guard table rather than trusted from the bytes painted last, so a key that arrives while the row holds a hint still accepts only what history matches and the guards allow.
    fn visibleGhost(self: *const Session, s: *const Syms, term_dumb: bool) ?[:0]const u8 {
        if (!self.ghost_painted) return null;
        const line = currentLine(s) orelse return null;
        if (!policy.ghostAllowed(guards(s, line, term_dumb, self.prep_depth))) return null;
        return historyGhost(s, line);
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
pub fn currentLine(s: *const Syms) ?[]const u8 {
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
pub fn guards(s: *const Syms, line: []const u8, term_dumb: bool, depth: usize) policy.Guards {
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

/// The suffix of the newest history entry that starts with `line`, or null when history holds none; `history_length` bounds the walk, the array's own null entry ends it, and the list itself may be absent.
fn historyGhost(s: *const Syms, line: []const u8) ?[:0]const u8 {
    const list = s.history_list() orelse return null;
    return findHistoryGhost(line, store.historyEntries(list, s.history_length.*));
}

/// Walks `entries` as `history_list` stores them, oldest first, backwards so the newest entry that starts with `line` and is longer supplies the hint; a null entry ends the walk, and an entry readline holds without a line is skipped.
/// A candidate is rejected on its length and prefix before `classifyLine` looks at a byte of it, so a keystroke that matches nothing classifies nothing, and the entry is read no further than `line.len + ghost_max_bytes + 1` bytes, the longest suffix a hint can draw plus its sentinel; an entry with no sentinel inside those bytes is passed over.
/// The suffix keeps the entry's own sentinel, so a widget can hand it straight back to readline without copying it.
fn findHistoryGhost(line: []const u8, entries: []const ?*abi.HistEntry) ?[:0]const u8 {
    const limit = line.len + policy.ghost_max_bytes + 1;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = entries[i] orelse break;
        const text = entry.line orelse continue;
        const cand = store.boundedLine(text, limit) orelse continue;
        const suffix = policy.ghostSuffix(line, cand) orelse continue;
        if (!policy.classifyLine(cand)) continue;
        return suffix;
    }
    return null;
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
    try std.testing.expectEqual(@as(usize, 1), store.historyEntries(&desynced, 3).len);
    try std.testing.expectEqualStrings("ghost", findHistoryGhost("echo ", store.historyEntries(&desynced, 3)).?);
    try std.testing.expectEqual(@as(usize, 0), store.historyEntries(&desynced, -1).len);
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
