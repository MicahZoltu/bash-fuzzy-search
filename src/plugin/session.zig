//! The readline lifecycle the plugin drives: the prep and deprep depth, the hook and key-binding slots it holds, the ghost row it paints and accepts, the directory listing slot it caches per prompt, and the buffer the hint is drawn into.
//! The `callconv(.c)` entry points readline calls stay in `src/plugin.zig` and arrive here as `EntryPoints`, since a hook slot, a key binding and `rl_last_func` hold a thunk's address rather than a method's.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const adapters = @import("../bash/adapters.zig");
const symbols = @import("../bash/syms.zig");
const listing = @import("../dir/listing.zig");
const spawn = @import("../dir/spawn.zig");
const dir = @import("../hint/dir.zig");
const hint = @import("../hint/hint.zig");
const policy = @import("../hint/policy.zig");
const render = @import("../hint/render.zig");
const store = @import("../history/store.zig");

const Syms = symbols.Syms;

const fake_history = @import("../testing/fake_history.zig");
const fake_readline = @import("../testing/fake_readline.zig");
const picker_child = @import("../testing/picker_child.zig");

/// `char *getenv (const char *)`, read on every redisplay so the hint follows a `TERM` the shell changed.
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// The `callconv(.c)` entry points the plugin root declares and readline calls.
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

/// The bytes one read of a helper's pipe takes, small enough that a redraw stays cheap whatever the directory holds.
const dir_read_bytes = 1024;

/// The bytes one redraw drains from an in-flight helper before leaving the rest for the next redraw, so a large directory cannot stall a keystroke.
const dir_drain_budget_bytes = 16 * 1024;

/// The longest frame the helper writes: `NAME_MAX` (255), a directory marker and the NUL.
const dir_frame_bytes = 255 + 2;

/// The longest line a path candidate is assembled into; a longer typed line is left without a path hint.
const dir_candidate_bytes = 2048;

/// What the one listing slot knows about the directory it holds: nothing yet, a helper in flight, a complete listing, or a request abandoned and not to be tried again for that directory.
const DirState = enum { idle, in_flight, complete, failed };

/// The one directory listing a prompt holds: the directory it is for, the listing itself, the helper in flight for it and the redraw count that bounds how long the hint waits.
const DirSlot = struct {
    listing: dir.Listing = .{},
    /// The resolved directory the listing is for, sentinel-terminated for the helper's `openat`.
    key: [std.Io.Dir.max_path_bytes:0]u8 = @splat(0),
    key_len: usize = 0,
    state: DirState = .idle,
    pid: c_int = 0,
    fd: c_int = -1,
    /// How many redraws have passed with a helper in flight for the key, which bounds how long the hint waits.
    keystrokes: usize = 0,
    /// The tail of a frame split across two reads, so a name is never fed in halves.
    pending: [dir_frame_bytes]u8 = undefined,
    pending_len: usize = 0,
    /// The bytes one drain reads from the helper.
    scratch: [dir_read_bytes]u8 = undefined,
};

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
    /// Scratch for one redisplay's assembled path candidate, read before the next redraw and zeroed when the prompt ends.
    candidate_buf: [dir_candidate_bytes:0]u8 = undefined,
    /// The single directory listing slot the prompt holds, emptied at the line's start and end so no listing survives a prompt.
    dir: DirSlot = .{},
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
        self.clearDir();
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
    /// The outermost deprep erases a hint still on the row while readline still owns the terminal, which is what a session ending without a redisplay, such as a SIGINT, needs, and then puts back what the outermost prep displaced.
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
        self.drawGhost(s, terminalDumb());
    }

    /// `rl_attempted_completion_function` while the plugin owns the completion hook: the hint row comes off before the shell's completion function writes its listing, and that function's answer, a null included, goes back to readline unchanged.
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
        self.clearDir();
        return self.keyFallback(s, .newline)(count, key);
    }

    /// Accepts the hint on the row by inserting the suffix a source answers and ending the point at the end of the line, which is the whole candidate because a hint is only drawn at the end of the line.
    /// With no hint on the row `fallback` runs, so the key keeps the command it held before the plugin took it over.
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
        adapters.out(s, render.seq_erase);
    }

    /// Paints the hint when the guards allow one, a source has a match and the columns left on the row, counted from `_rl_last_c_pos` where readline has just left the cursor, can hold part of it.
    /// This is the only place a listing is harvested and started, so the accept path never sees a cache the row was not painted from.
    fn drawGhost(self: *Session, s: *const Syms, term_dumb: bool) void {
        const line = currentLine(s) orelse return;
        if (!policy.ghostAllowed(guards(s, line, term_dumb, self.prep_depth))) return;
        self.refreshDir();
        const decision = hint.decide(line, self.hintInputs(s, line, true));
        if (decision.launch) |req| self.startDirListing(req);
        const suffix = switch (decision.plan) {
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

    /// Restores the redisplay and completion pointers and the key bindings the outermost prep replaced, leaving the prep and deprep wrappers installed for `restoreTermHooks` to take out on unload.
    /// The hint record is cleared without erasing the row, since `deprep` has already erased it while readline still owns the terminal.
    /// Returns whether a slot the plugin wrote into holds some other function now, which leaves the plugin's own hook reachable from it and the library unloadable.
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
        self.clearDir();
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

    /// Puts the prep and deprep wrappers back and, through `restoreSessionHooks`, everything else the plugin displaced, so a disabled plugin leaves readline as it found it.
    /// The session depth is reset here because an unload during a live session, such as `enable -d` from a `bind -x` widget, leaves no deprep coming and a depth stuck at one would make the plugin inert.
    /// Returns whether a slot the plugin wrote into holds some other function now, as `restoreSessionHooks` does.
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

    /// The hint a widget accepts: what a source answers and the guards allow for the line as it stands now, or null when no hint is on the row.
    /// It is recomputed from the buffer rather than trusted from the bytes painted last, and it reads the cache alone: the accept path never drains a pipe, starts a helper or waits on anything.
    fn visibleGhost(self: *Session, s: *const Syms, term_dumb: bool) ?[:0]const u8 {
        if (!self.ghost_painted) return null;
        const line = currentLine(s) orelse return null;
        if (!policy.ghostAllowed(guards(s, line, term_dumb, self.prep_depth))) return null;
        return switch (hint.decide(line, self.hintInputs(s, line, false)).plan) {
            .draw => |suffix| suffix,
            .wait, .none => null,
        };
    }

    /// Drains the helper in flight into the listing slot without blocking, a read at a time until the pipe would block or the redraw's budget runs out, and closes the helper and marks the listing complete at end of stream.
    /// A helper that closed its stream but has not exited yet is reaped on a later redraw, so no zombie outlives the prompt.
    fn refreshDir(self: *Session) void {
        if (self.dir.pid > 0 and self.dir.state == .complete) {
            if (spawn.reap(self.dir.pid)) self.dir.pid = 0;
        }
        if (self.dir.state != .in_flight) return;
        var budget: usize = dir_drain_budget_bytes;
        while (budget > 0) {
            switch (spawn.drain(self.dir.fd, &self.dir.scratch)) {
                .data => |bytes| {
                    budget -|= bytes.len;
                    self.feedDir(bytes);
                },
                .end => {
                    spawn.close(self.dir.fd);
                    self.dir.fd = -1;
                    dir.feed(&self.dir.listing, null, true);
                    self.dir.state = .complete;
                    if (spawn.reap(self.dir.pid)) self.dir.pid = 0;
                    return;
                },
                .would_block => return,
            }
        }
    }

    /// Appends `bytes` to the pending tail and feeds every complete frame it holds to the listing, leaving a trailing fragment for the next read.
    /// A fragment that fills the whole buffer is no frame the child can write, so it is dropped rather than allowed to grow.
    fn feedDir(self: *Session, bytes: []const u8) void {
        var off: usize = 0;
        while (off < bytes.len) {
            if (self.dir.pending_len == self.dir.pending.len) self.dir.pending_len = 0;
            const space = self.dir.pending.len - self.dir.pending_len;
            const take = @min(bytes.len - off, space);
            @memcpy(self.dir.pending[self.dir.pending_len..][0..take], bytes[off..][0..take]);
            self.dir.pending_len += take;
            off += take;
            var at: usize = 0;
            while (listing.nextName(self.dir.pending[0..self.dir.pending_len], &at)) |frame| {
                dir.feed(&self.dir.listing, frame, false);
            }
            if (at > 0) {
                const rest = self.dir.pending_len - at;
                std.mem.copyForwards(u8, self.dir.pending[0..rest], self.dir.pending[at..self.dir.pending_len]);
                self.dir.pending_len = rest;
            }
        }
    }

    /// Abandons the helper the slot holds: closes the read end so the child's next write fails, kills it best effort while it is still alive, reaps it without waiting and forgets it, so at most one helper is ever outstanding.
    fn abandonDir(self: *Session) void {
        if (self.dir.fd >= 0) {
            spawn.close(self.dir.fd);
            self.dir.fd = -1;
        }
        if (self.dir.pid > 0) {
            // Reaped first, so a helper bash's `SIGCHLD` handler already collected is never sent a signal after its pid is free to reuse.
            if (!spawn.reap(self.dir.pid)) {
                spawn.kill(self.dir.pid);
                _ = spawn.reap(self.dir.pid);
            }
            self.dir.pid = 0;
        }
    }

    /// Starts the helper that lists `req`'s directory, abandoning any helper the slot held and writing the resolved directory into the key.
    /// A helper that cannot start marks the key failed, so the line answers nothing and the directory is not retried until the key changes.
    fn startDirListing(self: *Session, req: dir.Request) void {
        const key_len = req.read_prefix.len + req.read_dir.len;
        std.debug.assert(key_len + 1 <= self.dir.key.len);
        self.abandonDir();
        @memcpy(self.dir.key[0..req.read_prefix.len], req.read_prefix);
        @memcpy(self.dir.key[req.read_prefix.len..][0..req.read_dir.len], req.read_dir);
        self.dir.key[key_len] = 0;
        self.dir.key_len = key_len;
        self.dir.listing = .{};
        self.dir.pending_len = 0;
        self.dir.keystrokes = 0;
        self.dir.state = .idle;
        const helper = spawn.start(self.dir.key[0..key_len :0].ptr) catch {
            self.dir.state = .failed;
            return;
        };
        self.dir.pid = helper.pid;
        self.dir.fd = helper.fd;
        self.dir.state = .in_flight;
    }

    /// Abandons the helper a listing slot holds and wipes the listing and the name buffers at the end of a prompt, so no directory name survives the line it was listed for.
    fn clearDir(self: *Session) void {
        self.abandonDir();
        std.crypto.secureZero(u8, std.mem.asBytes(&self.dir.listing));
        std.crypto.secureZero(u8, &self.dir.pending);
        std.crypto.secureZero(u8, &self.dir.scratch);
        std.crypto.secureZero(u8, &self.candidate_buf);
        self.dir.state = .idle;
        self.dir.key_len = 0;
        self.dir.pending_len = 0;
        self.dir.keystrokes = 0;
    }

    /// The path source's answer for `line`, computed from the cache alone; `launch_allowed` is true only on the redraw path, which starts a helper for a request the cache holds nothing for, and false on the accept path, which starts nothing.
    /// A line the source owns but cannot answer is `nothing` with no request, so no other source answers it either.
    fn pathAnswer(self: *Session, s: *const Syms, line: []const u8, launch_allowed: bool) hint.PathAnswer {
        const req = switch (dir.request(line, homeValue(s))) {
            .not_mine => return .not_mine,
            .none => return .{ .nothing = null },
            .want => |r| r,
        };
        const key_len = req.read_prefix.len + req.read_dir.len;
        if (key_len + 1 > self.dir.key.len) return .{ .nothing = null };
        if (!self.keyMatches(req, key_len)) {
            return .{ .nothing = if (launch_allowed) req else null };
        }
        switch (self.dir.state) {
            .idle => return .{ .nothing = if (launch_allowed) req else null },
            .in_flight => {
                if (launch_allowed) {
                    self.dir.keystrokes += 1;
                    if (dir.giveUp(self.dir.keystrokes)) {
                        self.abandonDir();
                        self.dir.state = .failed;
                        return .{ .nothing = null };
                    }
                }
                return .pending;
            },
            .complete => return self.pathFromListing(req, line),
            .failed => return .{ .nothing = null },
        }
    }

    /// Whether the slot's key is `req`'s resolved directory, both halves of which the caller already bounded to the key buffer.
    fn keyMatches(self: *const Session, req: dir.Request, key_len: usize) bool {
        if (key_len != self.dir.key_len) return false;
        if (!std.mem.eql(u8, self.dir.key[0..req.read_prefix.len], req.read_prefix)) return false;
        return std.mem.eql(u8, self.dir.key[req.read_prefix.len..key_len], req.read_dir);
    }

    /// The path source's answer from a complete listing: the assembled candidate line, or `nothing` when no name matches or the typed line is too long for the candidate buffer.
    fn pathFromListing(self: *Session, req: dir.Request, line: []const u8) hint.PathAnswer {
        const frame = dir.select(&self.dir.listing, req) orelse return .{ .nothing = null };
        const candidate = dir.assemble(&self.candidate_buf, line, req, frame) orelse return .{ .nothing = null };
        return .{ .line = candidate };
    }

    /// The hint's inputs for the line as it stands: the path source's answer from the cache and the history list readline holds, in that order so no code path asks history about a line the path source owns.
    fn hintInputs(self: *Session, s: *const Syms, line: []const u8, launch_allowed: bool) hint.Inputs {
        return .{ .path = self.pathAnswer(s, line, launch_allowed), .history = historyEntries(s) };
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

/// The shell's `HOME` value, or an empty slice when it is unset; `dir.request` expands no tilde against an empty `HOME`, so a `~` path is left unanswerable rather than guessed.
fn homeValue(s: *const Syms) []const u8 {
    const home = s.get_string_value("HOME") orelse return "";
    return std.mem.span(home);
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

/// Sleeps `ms` milliseconds, so a test polling a real helper waits without spinning.
fn sleepMs(ms: u32) void {
    const req = std.os.linux.timespec{ .sec = 0, .nsec = @as(isize, @intCast(ms)) * 1_000_000 };
    _ = std.os.linux.nanosleep(&req, null);
}

/// Polls `spawn.reap` until the helper at `pid` is gone, so a test never leaves a live child behind.
fn waitReaped(pid: c_int) !void {
    var polls: usize = 0;
    while (polls < 4000) : (polls += 1) {
        if (spawn.reap(pid)) return;
        sleepMs(1);
    }
    return error.TestTimeout;
}

/// Polls until this process has no child left to reap, so a test whose helper leaked fails here.
fn expectNoChildren() !void {
    var polls: usize = 0;
    while (polls < 4000) : (polls += 1) {
        if (picker_child.noChildrenLeft()) return;
        sleepMs(1);
    }
    return error.TestChildrenLeft;
}

/// `int pipe (int pipefd[2])`, `pid_t fork (void)`, `int fcntl (int, int, ...)`, `int pause (void)` and `ssize_t write (int, const void *, size_t)`, declared for the fixtures below.
extern "c" fn pipe(fds: [*]c_int) c_int;
extern "c" fn fork() c_int;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern "c" fn pause() c_int;
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

/// A helper stand-in that never answers: a forked child blocked in `pause`, writing nothing into a pipe whose read end is non-blocking and whose write end the test keeps open, so a listing stays in flight until the session abandons it.
const BlockedHelper = struct {
    pid: c_int,
    read_fd: c_int,
    write_fd: c_int,
};

fn startBlockedHelper() !BlockedHelper {
    var fds: [2]c_int = undefined;
    if (pipe(&fds) != 0) return error.TestPipeFailed;
    const flags = fcntl(fds[0], std.posix.F.GETFL, @as(c_int, 0));
    const nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
    if (flags < 0 or fcntl(fds[0], std.posix.F.SETFL, flags | nonblock) != 0) return error.TestPipeFailed;
    const pid = fork();
    if (pid < 0) return error.TestForkFailed;
    if (pid == 0) {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
        while (true) _ = pause();
    }
    return .{ .pid = pid, .read_fd = fds[0], .write_fd = fds[1] };
}

/// Writes `cd <root>/<sub>/` into `buf`, so a test can name a real temporary directory on the prompt line.
fn dirLine(buf: []u8, root: []const u8, sub: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "cd {s}/{s}/", .{ root, sub });
}

/// Puts `key` in the directory slot with `frames` as its complete listing, so a test drives the redraw and accept paths from the cache without a helper.
fn seedDirListing(session: *Session, key: []const u8, frames: []const listing.Frame) void {
    @memcpy(session.dir.key[0..key.len], key);
    session.dir.key[key.len] = 0;
    session.dir.key_len = key.len;
    session.dir.listing = .{};
    for (frames) |frame| dir.feed(&session.dir.listing, frame, false);
    dir.feed(&session.dir.listing, null, true);
    session.dir.state = .complete;
}

/// Puts `key` in the directory slot as failed, so a line for that directory answers nothing and launches no helper until the key changes.
fn seedDirFailed(session: *Session, key: []const u8) void {
    @memcpy(session.dir.key[0..key.len], key);
    session.dir.key[key.len] = 0;
    session.dir.key_len = key.len;
    session.dir.state = .failed;
}

/// Puts a blocked helper in the directory slot as in flight for `key`, so a test controls when the listing answers.
fn seedDirInFlight(session: *Session, key: []const u8, helper: BlockedHelper) void {
    @memcpy(session.dir.key[0..key.len], key);
    session.dir.key[key.len] = 0;
    session.dir.key_len = key.len;
    session.dir.pid = helper.pid;
    session.dir.fd = helper.read_fd;
    session.dir.state = .in_flight;
    session.dir.listing = .{};
    session.dir.keystrokes = 0;
    session.dir.pending_len = 0;
}

test "a cd or ls line is never answered by history" {
    var cd_text = "cd /very/long/old/path".*;
    var ls_text = "ls /very/long/old/path".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ &cd_text, &ls_text });
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80, .last_c_pos = 3 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    // A history entry extends both lines and neither draws it: the path source owns each line, and its failed slot for the current directory answers nothing.
    for ([_][]const u8{ "cd ", "ls " }) |line| {
        r.setLine(line);
        seedDirFailed(&session, ".");
        session.drawGhost(&s, false);
        try std.testing.expect(!session.ghost_painted);
        try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
        try std.testing.expectEqual(DirState.failed, session.dir.state);
        try std.testing.expectEqual(@as(c_int, 0), session.dir.pid);
        try std.testing.expectEqual(@as(c_int, -1), session.dir.fd);
    }
    try std.testing.expect(picker_child.noChildrenLeft());
}

test "a cached listing answers a second prefix without starting another helper" {
    var h: fake_history.FakeHistory = .{};
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80, .last_c_pos = 4 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };
    seedDirListing(&session, ".", &.{
        .{ .name = "aardvark.txt", .is_dir = false },
        .{ .name = "apple", .is_dir = true },
        .{ .name = "banana", .is_dir = true },
    });
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    // The first prefix is answered from the cached listing with no helper started.
    r.setLine("cd a");
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mpple/\x1b[0m\x1b8", r.drainOut(&written));

    // A second prefix is answered from the same listing, still with no helper started and the cache left complete.
    session.eraseGhost(&s);
    try std.testing.expectEqualStrings("\x1b[K", r.drainOut(&written));
    r.setLine("cd ap");
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mple/\x1b[0m\x1b8", r.drainOut(&written));
    try std.testing.expectEqual(DirState.complete, session.dir.state);
    try std.testing.expectEqual(@as(c_int, 0), session.dir.pid);
    try std.testing.expectEqual(@as(c_int, -1), session.dir.fd);
    try std.testing.expect(picker_child.noChildrenLeft());
}

test "a different key abandons the in-flight helper and starts the one for the new directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "beta", std.Io.Dir.Permissions.fromMode(0o755));
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    var line_buf: [128]u8 = undefined;
    const beta_line = try dirLine(&line_buf, root_buf[0..root_len], "beta");

    var h: fake_history.FakeHistory = .{};
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80, .last_c_pos = 3 };
    var s = r.syms();
    h.install(&s);
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };
    const blocked = try startBlockedHelper();
    defer {
        _ = std.c.close(blocked.write_fd);
        if (!spawn.reap(blocked.pid)) {
            spawn.kill(blocked.pid);
            _ = spawn.reap(blocked.pid);
        }
    }
    seedDirInFlight(&session, ".", blocked);

    // The line for the current directory stays pending on the blocked helper.
    r.setLine("cd ");
    session.drawGhost(&s, false);
    try std.testing.expectEqual(DirState.in_flight, session.dir.state);
    try std.testing.expectEqual(@as(usize, 1), session.dir.keystrokes);

    // A line naming another directory abandons that helper and launches the listing for the new key.
    r.setLine(beta_line);
    session.drawGhost(&s, false);
    try std.testing.expectEqual(DirState.in_flight, session.dir.state);
    try std.testing.expectEqualStrings(beta_line[3..], session.dir.key[0..session.dir.key_len]);
    const launched_pid = session.dir.pid;
    const launched_fd = session.dir.fd;
    try std.testing.expect(launched_pid > 0 and launched_pid != blocked.pid);
    try waitReaped(blocked.pid);

    // The helper launched for the new key is abandoned at the prompt end and collected, leaving no child behind.
    session.clearDir();
    try std.testing.expectEqual(@as(c_int, -1), fcntl(launched_fd, std.posix.F.GETFD, @as(c_int, 0)));
    try waitReaped(launched_pid);
    try expectNoChildren();
}

test "a listing that waits too many redraws is abandoned and not relaunched for the same key" {
    var h: fake_history.FakeHistory = .{};
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80, .last_c_pos = 4 };
    var s = r.syms();
    h.install(&s);
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };
    const blocked = try startBlockedHelper();
    defer {
        _ = std.c.close(blocked.write_fd);
        if (!spawn.reap(blocked.pid)) {
            spawn.kill(blocked.pid);
            _ = spawn.reap(blocked.pid);
        }
    }
    seedDirInFlight(&session, ".", blocked);
    r.setLine("cd x");

    // Every redraw short of the bound leaves the helper in flight and draws nothing.
    for (0..dir.give_up_keystrokes - 1) |_| {
        session.drawGhost(&s, false);
        try std.testing.expectEqual(DirState.in_flight, session.dir.state);
        try std.testing.expect(!session.ghost_painted);
    }

    // The last redraw abandons it: the read end is closed, the helper is killed and collected, and the key is marked failed.
    session.drawGhost(&s, false);
    try std.testing.expectEqual(DirState.failed, session.dir.state);
    try std.testing.expectEqual(@as(c_int, 0), session.dir.pid);
    try std.testing.expectEqual(@as(c_int, -1), session.dir.fd);
    try std.testing.expect(!session.ghost_painted);
    try std.testing.expectEqual(@as(c_int, -1), fcntl(blocked.read_fd, std.posix.F.GETFD, @as(c_int, 0)));
    try waitReaped(blocked.pid);

    // Another redraw for the same key launches nothing and draws nothing.
    session.drawGhost(&s, false);
    try std.testing.expectEqual(DirState.failed, session.dir.state);
    try std.testing.expectEqual(@as(c_int, 0), session.dir.pid);
    try std.testing.expect(!session.ghost_painted);
    try expectNoChildren();
}

test "the accept path reads the cache and starts no helper" {
    var h: fake_history.FakeHistory = .{};
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80, .last_c_pos = 5 };
    var s = r.syms();
    h.install(&s);
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };
    r.setLine("cd ");

    // No cached answer: the accept runs readline's own command and starts no helper even though the line asks for a listing.
    session.ghost_painted = true;
    const missed = session.acceptOr(&s, &fake_readline.fallback, 1, 'C', false);
    try std.testing.expect(!missed.accepted);
    try std.testing.expectEqual(@as(c_int, 42), missed.status);
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);
    try std.testing.expectEqual(DirState.idle, session.dir.state);
    try std.testing.expectEqual(@as(c_int, 0), session.dir.pid);
    try std.testing.expectEqual(@as(c_int, -1), session.dir.fd);

    // A cached listing answers the accept from the cache, still with no helper started.
    seedDirListing(&session, ".", &.{.{ .name = "apple", .is_dir = true }});
    r.setLine("cd ap");
    session.ghost_painted = true;
    const hit = session.acceptOr(&s, &fake_readline.fallback, 1, 'C', false);
    try std.testing.expect(hit.accepted);
    try std.testing.expectEqualStrings("ple/", r.inserted[0..r.inserted_len]);
    try std.testing.expectEqual(@as(c_int, 0), hit.status);
    try std.testing.expectEqual(@as(usize, 1), r.fallback_calls);
    try std.testing.expectEqual(DirState.complete, session.dir.state);
    try std.testing.expectEqual(@as(c_int, 0), session.dir.pid);
    try std.testing.expectEqual(@as(c_int, -1), session.dir.fd);
    try std.testing.expect(picker_child.noChildrenLeft());
}

test "a listing that ends completes the cache and paints the path hint" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "apple", std.Io.Dir.Permissions.fromMode(0o755));
    try tmp.dir.writeFile(io, .{ .sub_path = "banana.txt", .data = "" });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    var line_buf: [128]u8 = undefined;
    const line = try std.fmt.bufPrint(&line_buf, "cd {s}/", .{root_buf[0..root_len]});

    var h: fake_history.FakeHistory = .{};
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };
    r.setLine(line);
    r.last_c_pos = @intCast(line.len);
    session.drawGhost(&s, false);
    try std.testing.expectEqual(DirState.in_flight, session.dir.state);
    const helper_pid = session.dir.pid;

    // The helper's stream ends within a few redraws, completing the listing and painting the alphabetically-first directory.
    var written: [fake_readline.out_buf_bytes]u8 = undefined;
    var painted = false;
    var polls: usize = 0;
    while (!painted) {
        if (polls >= 10) return error.TestTimeout;
        polls += 1;
        sleepMs(5);
        session.drawGhost(&s, false);
        painted = session.ghost_painted;
    }
    try std.testing.expectEqual(DirState.complete, session.dir.state);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mapple/\x1b[0m\x1b8", r.drainOut(&written));

    session.clearDir();
    try waitReaped(helper_pid);
    try expectNoChildren();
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
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };
    const blocked = try startBlockedHelper();
    defer {
        _ = std.c.close(blocked.write_fd);
        if (!spawn.reap(blocked.pid)) {
            spawn.kill(blocked.pid);
            _ = spawn.reap(blocked.pid);
        }
    }

    // A listing still in flight for a directory the line no longer names, so the redraw harvests nothing from it.
    seedDirInFlight(&session, "src/", blocked);
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    r.setLine("echo he");
    session.drawGhost(&s, false);
    try std.testing.expect(session.ghost_painted);
    try std.testing.expectEqualStrings("\x1b7\x1b[2mllo world\x1b[0m\x1b8", r.drainOut(&written));
    try std.testing.expectEqual(DirState.in_flight, session.dir.state);
    try std.testing.expectEqual(@as(usize, 0), session.dir.listing.count);

    // The helper's listing arrives in the pipe after that paint: the accept reads the cache without draining it, so what goes into the line is what the row shows, and no keystroke counts towards giving up.
    const arrived = "apple/\x00";
    try std.testing.expectEqual(@as(isize, arrived.len), write(blocked.write_fd, arrived.ptr, arrived.len));
    const accepted = session.acceptOr(&s, &fake_readline.fallback, 1, 'C', false);
    try std.testing.expect(accepted.accepted);
    try std.testing.expectEqualStrings("llo world", r.inserted[0..r.inserted_len]);
    try std.testing.expectEqual(DirState.in_flight, session.dir.state);
    try std.testing.expectEqual(@as(usize, 0), session.dir.listing.count);
    try std.testing.expectEqual(@as(usize, 0), session.dir.keystrokes);

    // The next redraw is what harvests it into the cache.
    r.setLine("echo he");
    session.drawGhost(&s, false);
    try std.testing.expectEqual(DirState.in_flight, session.dir.state);
    try std.testing.expectEqual(@as(usize, 1), session.dir.listing.count);
    try std.testing.expectEqualStrings("apple", session.dir.listing.bytes[0..session.dir.listing.ends[0]]);

    session.clearDir();
    try waitReaped(blocked.pid);
    try expectNoChildren();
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
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };
    const blocked = try startBlockedHelper();
    defer {
        _ = std.c.close(blocked.write_fd);
        if (!spawn.reap(blocked.pid)) {
            spawn.kill(blocked.pid);
            _ = spawn.reap(blocked.pid);
        }
    }
    seedDirInFlight(&session, ".", blocked);
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    // Both lines wait on the same in-flight listing: the history entries that extend them are not drawn, the silent helper is not drained, and the wait is counted per redraw.
    for ([_][]const u8{ "cd ", "ls " }) |line| {
        r.setLine(line);
        r.last_c_pos = 3;
        session.drawGhost(&s, false);
        try std.testing.expect(!session.ghost_painted);
        try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
        try std.testing.expectEqual(DirState.in_flight, session.dir.state);
        try std.testing.expectEqual(@as(c_int, blocked.pid), session.dir.pid);
    }
    try std.testing.expectEqual(@as(usize, 2), session.dir.keystrokes);

    session.clearDir();
    try waitReaped(blocked.pid);
    try expectNoChildren();
}

test "a cd or ls line with no listing yet starts one and draws no history hint" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "apple", std.Io.Dir.Permissions.fromMode(0o755));
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    var cd_buf: [200]u8 = undefined;
    const cd_line = try std.fmt.bufPrint(&cd_buf, "cd {s}/", .{root_buf[0..root_len]});
    var ls_buf: [200]u8 = undefined;
    const ls_line = try std.fmt.bufPrint(&ls_buf, "ls {s}/", .{root_buf[0..root_len]});
    var cd_entry_buf: [220]u8 = undefined;
    const cd_entry = try std.fmt.bufPrintSentinel(&cd_entry_buf, "{s}old/path", .{cd_line}, 0);
    var ls_entry_buf: [220]u8 = undefined;
    const ls_entry = try std.fmt.bufPrintSentinel(&ls_entry_buf, "{s}old/path", .{ls_line}, 0);

    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ cd_entry.ptr, ls_entry.ptr });
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    // Neither line has a listing yet: each starts one and draws nothing, though a history entry extends it.
    for ([_][]const u8{ cd_line, ls_line }) |line| {
        try std.testing.expectEqual(DirState.idle, session.dir.state);
        r.setLine(line);
        r.last_c_pos = @intCast(line.len);
        session.drawGhost(&s, false);
        try std.testing.expectEqual(DirState.in_flight, session.dir.state);
        try std.testing.expect(!session.ghost_painted);
        try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
        const pid = session.dir.pid;
        try std.testing.expect(pid > 0);
        session.clearDir();
        try waitReaped(pid);
    }
    try expectNoChildren();
}

test "a cd or ls line whose cached listing has no match draws no history hint" {
    var cd_text = "cd zzzzz/old/path".*;
    var ls_text = "ls zzzzz/old/path".*;
    var h: fake_history.FakeHistory = .{};
    h.setLines(&.{ &cd_text, &ls_text });
    var r: fake_readline.FakeReadline = .{ .screen_cols = 80 };
    var s = r.syms();
    h.install(&s);
    try r.openOutStream();
    defer r.closeOutStream();
    var session: Session = .{ .entry_points = test_entry_points, .syms = s, .prep_depth = 1 };
    seedDirListing(&session, ".", &.{.{ .name = "apple", .is_dir = true }});
    var written: [fake_readline.out_buf_bytes]u8 = undefined;

    // Nothing in the cached listing starts with the typed word, so both lines draw nothing although a history entry extends them, and the directory already listed is not read again.
    for ([_][]const u8{ "cd zzz", "ls zzz" }) |line| {
        r.setLine(line);
        r.last_c_pos = 6;
        session.drawGhost(&s, false);
        try std.testing.expect(!session.ghost_painted);
        try std.testing.expectEqual(@as(usize, 0), r.drainOut(&written).len);
        try std.testing.expectEqual(DirState.complete, session.dir.state);
        try std.testing.expectEqual(@as(c_int, 0), session.dir.pid);
    }
    try std.testing.expect(picker_child.noChildrenLeft());
}
