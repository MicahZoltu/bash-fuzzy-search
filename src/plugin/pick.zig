//! The `pick` subcommand, its diagnostics, and the stderr writer the plugin root's own lines go through as well.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const symbols = @import("../bash/syms.zig");
const store = @import("../history/store.zig");
const envp = @import("../proc/envp.zig");
const outcome = @import("../proc/outcome.zig");
const proc_spawn = @import("../proc/spawn.zig");
const wire = @import("../wire.zig");

const Reply = wire.Reply;
const Syms = symbols.Syms;

extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

/// `char *strdup (const char *)`: `bind_variable` copies the value it is handed, so the copy is freed once the call returns.
extern "c" fn strdup(text: [*:0]const u8) ?[*:0]u8;

extern "c" fn free(ptr: ?*anyopaque) void;

/// `char **environ`, the environment the shell was started with: read here, at the composition root, and handed to the picker child rather than read again inside the adapter.
extern "c" var environ: envp.Environment;

/// The one line `pick` writes when the reload left nothing to pick, whether the shell handed back no history list at all or an empty one, so an empty history never reaches the wire.
const empty_history_message = "bash_history_autocomplete: history is empty\n";

/// The one line `pick` writes when an allocation fails.
const out_of_memory_message = "bash_history_autocomplete: out of memory\n";

/// The one line `pick` writes when the reply names an index past the list the picker was sent.
const out_of_range_message = "bash_history_autocomplete: the picker answered with an index outside the list it was sent\n";

/// The most prompt-line bytes `pick` passes the picker, well below Linux's 128 KiB `MAX_ARG_STRLEN` so `execve` cannot fail with `E2BIG` over the query; the cut can split a multibyte character.
const query_max_bytes: usize = 65536;

/// Writes `bytes` to the shell's stderr, the plugin's one diagnostic channel: `pick`'s own lines, the root's load, missing-symbol, version, usage and unload lines, and everything `outcome` formats go through here.
/// A failure of this write has nowhere left to be reported and a write that reports no progress ends the attempt, so a descriptor that accepts nothing cannot spin the loop forever.
pub fn writeStderr(bytes: []const u8) void {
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

/// The whole prompt line, read straight out of `rl_line_buffer` to the `rl_end` bytes readline reports, regardless of where the point is: null on a null buffer or a negative end, and `""` when `end == 0` over a non-null buffer.
/// The slice aliases readline's live buffer, so it is valid only until readline next mutates it.
fn wholeLine(s: *const Syms) ?[]const u8 {
    const buffer = s.line_buffer.* orelse return null;
    const end = s.end.*;
    if (end < 0) return null;
    if (end == 0) return "";
    return buffer[0..@intCast(end)];
}

/// The `pick` subcommand: reloads the history, runs the picker, applies its reply.
/// Every failure writes one diagnostic line and returns 0, so a `bind -x` widget never errors the prompt.
/// The reload replaces the in-memory list with the history file, so a command not yet appended with `history -a` is dropped.
pub fn pick(s: *const Syms, gpa: std.mem.Allocator) c_int {
    const histfile = s.get_string_value("HISTFILE") orelse {
        writeStderr("bash_history_autocomplete: no HISTFILE is set, so there is no history file to read\n");
        return 0;
    };
    store.refreshHistory(s, histfile);
    const entries = if (s.history_list()) |history_list| symbols.historyEntries(history_list, s.history_length.*) else &[_]*abi.HistEntry{};
    if (entries.len == 0) {
        writeStderr(empty_history_message);
        return 0;
    }
    const frames = store.marshalHistoryEntries(gpa, entries) catch |err| {
        const msg = switch (err) {
            error.MissingEntryText => "bash_history_autocomplete: a history entry has no text\n",
            error.OutOfMemory => out_of_memory_message,
            error.HistoryTooLarge => "bash_history_autocomplete: the history is larger than the picker accepts\n",
        };
        writeStderr(msg);
        return 0;
    };
    defer gpa.free(frames);
    const picker = proc_spawn.resolvePicker(gpa, if (s.get_string_value("PATH")) |value| std.mem.span(value) else null) catch |err| {
        switch (err) {
            error.OutOfMemory => writeStderr(out_of_memory_message),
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
        writeStderr(out_of_memory_message);
        return 0;
    };
    defer if (owned_query) |text| gpa.free(text);
    const reply: Reply = switch (proc_spawn.runPicker(gpa, environ, picker_path, frames, owned_query)) {
        .reply => |parsed| parsed,
        .failed => |err| {
            writeStderr(outcome.pickerFailureMessage(err));
            return 0;
        },
        .killed => |killed_signal| {
            var line_buf: [outcome.killed_message_buf_bytes]u8 = undefined;
            writeStderr(outcome.pickerKilledMessage(&line_buf, killed_signal));
            return 0;
        },
    };
    // The shell is blocked inside `pick`, so the history list cannot change between the marshal and this reply: an index past that list can only be one the picker was never sent, which only a foreign or wrapper `bash-fuzzy-history-search` on `PATH` answers with.
    switch (reply) {
        .accept => |index| {
            const text = store.entryTextAt(s, index) orelse {
                writeStderr(out_of_range_message);
                return 0;
            };
            const line_copy = strdup(text.ptr) orelse {
                writeStderr(out_of_memory_message);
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
                writeStderr(out_of_memory_message);
                return 0;
            };
            defer free(point_copy);
            if (s.bind_variable("READLINE_POINT", point_copy, 0) == null) {
                writeStderr("bash_history_autocomplete: cannot set READLINE_POINT, so the prompt line has the picked command and the cursor keeps its old position\n");
                return 0;
            }
        },
        .delete => |index| {
            const text = store.entryTextAt(s, index) orelse {
                writeStderr(out_of_range_message);
                return 0;
            };
            if (text.len == 0) {
                writeStderr("bash_history_autocomplete: the picked entry is empty, so there is nothing to delete\n");
                return 0;
            }
            const copy = strdup(text.ptr) orelse {
                writeStderr(out_of_memory_message);
                return 0;
            };
            defer free(copy);
            if (store.deleteHistoryText(s, std.mem.span(copy)) == 0) return 0;
            store.persistHistory(s, histfile) catch |err| switch (err) {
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

const fake_history = @import("../testing/fake_history.zig");
const fake_readline = @import("../testing/fake_readline.zig");
const picker_child = @import("../testing/picker_child.zig");

test "the whole prompt line is read from the buffer regardless of the point" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    r.setLine("ls -la");
    r.point = 4;

    try std.testing.expectEqualStrings("ls -la", wholeLine(&s).?);

    r.end = 0;
    try std.testing.expectEqualStrings("", wholeLine(&s).?);
    r.end = -1;
    try std.testing.expect(wholeLine(&s) == null);
    r.end = 6;
    r.line_buffer = null;
    try std.testing.expect(wholeLine(&s) == null);
}

/// The `HISTFILE` a pick test's fake history reports, so `pick` has a history file to reload.
const pick_histfile: [*:0]const u8 = "/tmp/pick-hist";

/// Spells the query variable's name out in the script rather than importing it, so the test fails if the name the plugin sets stops being the one the picker reads.
fn recordingPickerScript(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir, dir_name: []const u8) ![:0]u8 {
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];
    return std.fmt.allocPrintSentinel(gpa, "#!/bin/sh\ncat >/dev/null || exit 1\nprintf '%s\\n' \"$#\" > '{s}/{s}/count'\nprintf '%s' \"$1\" > '{s}/{s}/arg'\nprintf '%s' \"$BASH_HISTORY_AUTOCOMPLETE_QUERY\" > '{s}/{s}/query'\nprintf 'c\\n'\n", .{ root, dir_name, root, dir_name, root, dir_name }, 0);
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

fn pickCapturingStderr(s: *const Syms, gpa: std.mem.Allocator, buf: []u8) PickResult {
    var fds: [2]c_int = undefined;
    std.debug.assert(pipe(&fds) == 0);
    const saved = std.c.dup(std.posix.STDERR_FILENO);
    std.debug.assert(saved >= 0);
    std.debug.assert(dup2(fds[1], std.posix.STDERR_FILENO) >= 0);
    _ = close(fds[1]);
    const status = pick(s, gpa);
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

/// One `pick` run over a fake history and readline: the fake history the plugin reads and the `PATH` element holding the picker script it runs.
const PickFixture = struct {
    gpa: std.mem.Allocator,
    history: fake_history.FakeHistory = .{ .histfile = pick_histfile },
    readline: fake_readline.FakeReadline = .{},
    picker_dir: [:0]u8,

    /// Writes `script` as `bash-fuzzy-history-search` in a directory named `dir_name` under `tmp`, so `pick` resolves it through the shell's `PATH`.
    fn init(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir, dir_name: []const u8, script: []const u8) !PickFixture {
        return .{ .gpa = gpa, .picker_dir = try picker_child.makeDir(gpa, tmp, dir_name, script) };
    }

    fn deinit(self: *PickFixture) void {
        self.gpa.free(self.picker_dir);
    }

    /// Runs one `pick` over a history holding `lines` with the fixture's picker script, and returns the status and the diagnostic bytes it wrote into `buf`.
    fn run(self: *PickFixture, lines: []const [*:0]u8, buf: []u8) PickResult {
        var s = self.readline.syms();
        self.history.install(&s);
        self.history.setLines(lines);
        self.history.picker_path = self.picker_dir.ptr;
        return pickCapturingStderr(&s, self.gpa, buf);
    }
};

test "pick maps accept, delete and cancel replies from a real child" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var accept_fixture = try PickFixture.init(gpa, &tmp, "accept", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'a1\\n'\n");
    defer accept_fixture.deinit();
    var delete_fixture = try PickFixture.init(gpa, &tmp, "delete", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'd1\\n'\n");
    defer delete_fixture.deinit();
    var cancel_fixture = try PickFixture.init(gpa, &tmp, "cancel", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'c\\n'\n");
    defer cancel_fixture.deinit();

    var echo_one = "echo one".*;
    var multi = "cat <<EOF\nhi\nEOF".*;
    var echo_two = "echo two".*;
    var out_buf: [256]u8 = undefined;
    const lines_held = [_][*:0]u8{ &echo_one, &multi, &echo_two };

    accept_fixture.history.lines_read_from_file = 4;
    const accepted = accept_fixture.run(&lines_held, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), accepted.status);
    try std.testing.expectEqualStrings("", accepted.message);
    try std.testing.expectEqual(@as(usize, 2), accept_fixture.readline.bind_count);
    try std.testing.expectEqualStrings("READLINE_LINE", accept_fixture.readline.bindName(0));
    try std.testing.expectEqualStrings("cat <<EOF\nhi\nEOF", accept_fixture.readline.bindValue(0));
    try std.testing.expectEqualStrings("READLINE_POINT", accept_fixture.readline.bindName(1));
    try std.testing.expectEqualStrings("16", accept_fixture.readline.bindValue(1));
    try std.testing.expectEqual(@as(usize, 0), accept_fixture.history.removed_count);
    try std.testing.expectEqual(@as(c_int, 3), accept_fixture.history.length);
    try std.testing.expect(std.mem.indexOfScalar(fake_history.Call, accept_fixture.history.calls[0..accept_fixture.history.call_count], .write) == null);
    try std.testing.expect(picker_child.collected(-1));

    delete_fixture.history.lines_read_from_file = 4;
    const deleted = delete_fixture.run(&lines_held, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), deleted.status);
    try std.testing.expectEqualStrings("", deleted.message);
    try std.testing.expectEqual(@as(usize, 0), delete_fixture.readline.bind_count);
    try std.testing.expectEqual(@as(usize, 1), delete_fixture.history.removed_count);
    try std.testing.expectEqual(@as(c_int, 1), delete_fixture.history.removed_indices[0]);
    try std.testing.expectEqual(@as(c_int, 2), delete_fixture.history.length);
    try std.testing.expectEqualStrings("echo one", std.mem.span(delete_fixture.history.list[0].?.line.?));
    try std.testing.expectEqualStrings("echo two", std.mem.span(delete_fixture.history.list[1].?.line.?));
    try std.testing.expectEqualSlices(fake_history.Call, &.{ .clear, .read, .using, .read_range, .using, .write, .using }, delete_fixture.history.calls[0..delete_fixture.history.call_count]);
    try std.testing.expectEqual(@as(c_int, 2), delete_fixture.history.lines_in_file);
    try std.testing.expect(picker_child.collected(-1));

    cancel_fixture.history.lines_read_from_file = 4;
    const cancelled = cancel_fixture.run(&lines_held, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), cancelled.status);
    try std.testing.expectEqualStrings("", cancelled.message);
    try std.testing.expectEqual(@as(usize, 0), cancel_fixture.readline.bind_count);
    try std.testing.expectEqual(@as(usize, 0), cancel_fixture.history.removed_count);
    try std.testing.expectEqual(@as(c_int, 3), cancel_fixture.history.length);
    try std.testing.expectEqualSlices(fake_history.Call, &.{ .clear, .read, .using }, cancel_fixture.history.calls[0..cancel_fixture.history.call_count]);
    try std.testing.expectEqual(@as(c_int, 4), cancel_fixture.history.lines_in_file);
    try std.testing.expect(picker_child.collected(-1));
}

test "pick reports a reply whose accept index is past the list the picker was sent" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try PickFixture.init(gpa, &tmp, "accept_past", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'a99\\n'\n");
    defer fixture.deinit();
    var echo_one = "echo one".*;
    var echo_two = "echo two".*;
    var out_buf: [256]u8 = undefined;

    const result = fixture.run(&.{ &echo_one, &echo_two }, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picker answered with an index outside the list it was sent\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), fixture.readline.bind_count);
}

test "pick reports a reply whose delete index is past the list the picker was sent" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try PickFixture.init(gpa, &tmp, "delete_past", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'd99\\n'\n");
    defer fixture.deinit();
    var echo_one = "echo one".*;
    var echo_two = "echo two".*;
    var out_buf: [256]u8 = undefined;

    const result = fixture.run(&.{ &echo_one, &echo_two }, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picker answered with an index outside the list it was sent\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), fixture.history.removed_count);
}

test "pick reports a delete of an entry whose stored text is empty" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try PickFixture.init(gpa, &tmp, "delete_empty", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'd0\\n'\n");
    defer fixture.deinit();
    var empty_text = "".*;
    var echo_one = "echo one".*;
    var out_buf: [256]u8 = undefined;

    const result = fixture.run(&.{ &empty_text, &echo_one }, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picked entry is empty, so there is nothing to delete\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), fixture.history.removed_count);
    try std.testing.expectEqual(@as(c_int, 2), fixture.history.length);
    try std.testing.expectEqualSlices(fake_history.Call, &.{ .clear, .read, .using }, fixture.history.calls[0..fixture.history.call_count]);
}

test "pick reports a picker it resolved but cannot execute" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try PickFixture.init(gpa, &tmp, "broken", "not an executable image\n");
    defer fixture.deinit();
    var echo_one = "echo one".*;
    var echo_two = "echo two".*;
    var out_buf: [256]u8 = undefined;

    const result = fixture.run(&.{ &echo_one, &echo_two }, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: could not start the picker\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), fixture.readline.bind_count);
    try std.testing.expectEqual(@as(usize, 0), fixture.history.removed_count);
    try std.testing.expect(picker_child.collected(-1));
}

test "pick hands the prompt line to a real child in its environment, not in its arguments" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var echo_one = "echo one".*;
    var echo_two = "echo two".*;
    const argv_script = try recordingPickerScript(gpa, &tmp, "argv");
    defer gpa.free(argv_script);
    var fixture = try PickFixture.init(gpa, &tmp, "argv", argv_script);
    defer fixture.deinit();
    fixture.history.lines_read_from_file = 2;

    const line = "git\tsta\n\xff ";
    fixture.readline.setLine(line);

    var out_buf: [256]u8 = undefined;
    const result = fixture.run(&.{ &echo_one, &echo_two }, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);

    const query = try tmp.dir.readFileAlloc(io, "argv/query", gpa, .limited(1024));
    defer gpa.free(query);
    try std.testing.expectEqualStrings(line, query);
    const count = try tmp.dir.readFileAlloc(io, "argv/count", gpa, .limited(16));
    defer gpa.free(count);
    try std.testing.expectEqualStrings("0\n", count);
    const arg = try tmp.dir.readFileAlloc(io, "argv/arg", gpa, .limited(1024));
    defer gpa.free(arg);
    try std.testing.expectEqualStrings("", arg);
    try std.testing.expect(picker_child.collected(-1));
}

test "pick cuts a prompt line longer than the bound to it and still starts the picker" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var echo_one = "echo one".*;
    const over_script = try recordingPickerScript(gpa, &tmp, "over");
    defer gpa.free(over_script);
    var fixture = try PickFixture.init(gpa, &tmp, "over", over_script);
    defer fixture.deinit();
    fixture.history.lines_read_from_file = 1;

    // A line twice the bound, cycling through the alphabet so a cut anywhere but the bound shows in the query the child reads.
    const over_long = try gpa.allocSentinel(u8, query_max_bytes * 2, 0);
    defer gpa.free(over_long);
    for (over_long, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 26));
    fixture.readline.line_buffer = over_long.ptr;
    fixture.readline.end = @intCast(over_long.len);

    var out_buf: [256]u8 = undefined;
    const result = fixture.run(&.{&echo_one}, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);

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
    try std.testing.expect(picker_child.collected(-1));
}

test "pick leaves the picker's environment without a query when the prompt line is empty" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var echo_one = "echo one".*;
    const empty_script = try recordingPickerScript(gpa, &tmp, "empty");
    defer gpa.free(empty_script);
    var fixture = try PickFixture.init(gpa, &tmp, "empty", empty_script);
    defer fixture.deinit();
    fixture.history.lines_read_from_file = 1;
    fixture.readline.setLine("");

    var out_buf: [256]u8 = undefined;
    const result = fixture.run(&.{&echo_one}, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);

    const count = try tmp.dir.readFileAlloc(io, "empty/count", gpa, .limited(16));
    defer gpa.free(count);
    try std.testing.expectEqualStrings("0\n", count);
    const arg = try tmp.dir.readFileAlloc(io, "empty/arg", gpa, .limited(16));
    defer gpa.free(arg);
    try std.testing.expectEqualStrings("", arg);
    const query = try tmp.dir.readFileAlloc(io, "empty/query", gpa, .limited(16));
    defer gpa.free(query);
    try std.testing.expectEqualStrings("", query);
    try std.testing.expect(picker_child.collected(-1));
}
