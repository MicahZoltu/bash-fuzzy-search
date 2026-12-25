//! The `pick` subcommand, its diagnostics, and the stderr writer the plugin root's own lines go through as well.
//! The picker child is `src/proc/spawn.zig` and the history reload, removal and rewrite are `src/history/store.zig`; this file decides what to do with the reply.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const symbols = @import("../bash/syms.zig");
const store = @import("../history/store.zig");
const outcome = @import("../proc/outcome.zig");
const spawn = @import("../proc/spawn.zig");
const wire = @import("../wire.zig");

const fake_history = @import("../testing/fake_history.zig");
const fake_readline = @import("../testing/fake_readline.zig");
const picker_child = @import("../testing/picker_child.zig");

const Reply = wire.Reply;
const Syms = symbols.Syms;

/// `ssize_t write (int fd, const void *buf, size_t count)`: returns the byte count, or -1 with `errno` set.
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

/// `char *strdup (const char *)`: `bind_variable` copies the value it is handed, so the copy is freed once the call returns.
extern "c" fn strdup(text: [*:0]const u8) ?[*:0]u8;

extern "c" fn free(ptr: ?*anyopaque) void;

/// The one line `pick` writes when the reload left nothing to pick, whether the shell handed back no history list at all or an empty one.
const empty_history_message = "bash_history_autocomplete: history is empty\n";

/// The most prompt-line bytes `pick` passes the picker in the `wire.query_env_name` environment entry, comfortably below Linux's 128 KiB `MAX_ARG_STRLEN` per-string limit, so an over-long prompt line still starts the picker instead of making `execve` fail with `E2BIG` over that one string; the cut is at a byte boundary and can split a multibyte character.
const query_max_bytes: usize = 65536;

/// Writes `bytes` to the shell's stderr; when the diagnostic itself cannot be written there is nowhere left to report it.
/// A `write` that reports no progress ends the attempt, so a descriptor that accepts nothing cannot spin this loop forever.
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

/// The whole prompt line, read straight out of `rl_line_buffer` to the `rl_end` bytes readline reports, regardless of where the point is: null when readline reports a null buffer even with `end == 0`, or a negative end, and `""` when `end == 0` over a non-null buffer.
/// The slice aliases readline's live line buffer, so it is valid only until readline next mutates that buffer, and no caller holds it across a readline call.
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
    const entries = if (s.history_list()) |list| store.historyEntries(list, s.history_length.*) else &[_]?*abi.HistEntry{};
    if (entries.len == 0) {
        writeStderr(empty_history_message);
        return 0;
    }
    const frames = store.marshalHistoryEntries(gpa, entries) catch |err| {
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
            const text = store.entryTextAt(s, index) orelse {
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
            const text = store.entryTextAt(s, index) orelse {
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

test "the whole prompt line is read from the buffer regardless of the point" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    r.setLine("ls -la");
    r.point = 4;

    // The cursor mid-line leaves the whole buffer as the query, where the line left of the point would stop at the cursor.
    try std.testing.expectEqualStrings("ls -la", wholeLine(&s).?);

    // An empty line is an empty line, while a negative end and a null buffer give no line at all and `pick` passes the picker no query for either.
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

/// Puts both fakes back to what a pick test starts from: no recorded calls, no bindings, no prompt line and no picker on `PATH`.
fn resetPickFixture(h: *fake_history.FakeHistory, r: *fake_readline.FakeReadline) void {
    h.reset();
    h.histfile = pick_histfile;
    r.reset();
}

/// Writes a `#!/bin/sh` picker into `dir_name` under `tmp` that drains the history stream and records, under the same directory, its argument count in `count`, its first argument verbatim in `arg` and the query its environment carries verbatim in `query`, then replies with a cancel; returns the directory as a `PATH` element. The variable is spelled out in the script rather than taken from this module, so the test fails if the name the plugin sets ever stops being the one the picker reads.
fn makeRecordingPickerDir(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir, dir_name: []const u8) ![:0]u8 {
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];
    const script = try std.fmt.allocPrint(gpa, "#!/bin/sh\ncat >/dev/null || exit 1\nprintf '%s\\n' \"$#\" > '{s}/{s}/count'\nprintf '%s' \"$1\" > '{s}/{s}/arg'\nprintf '%s' \"$BASH_HISTORY_AUTOCOMPLETE_QUERY\" > '{s}/{s}/query'\nprintf 'c\\n'\n", .{ root, dir_name, root, dir_name, root, dir_name });
    defer gpa.free(script);
    return picker_child.makeDir(gpa, tmp, dir_name, script);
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

test "pick maps accept, delete and cancel replies from a real child" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const accept_dir = try picker_child.makeDir(gpa, &tmp, "accept", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'a1\\n'\n");
    defer gpa.free(accept_dir);
    const delete_dir = try picker_child.makeDir(gpa, &tmp, "delete", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'd1\\n'\n");
    defer gpa.free(delete_dir);
    const cancel_dir = try picker_child.makeDir(gpa, &tmp, "cancel", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'c\\n'\n");
    defer gpa.free(cancel_dir);

    var echo_one = "echo one".*;
    var multi = "cat <<EOF\nhi\nEOF".*;
    var echo_two = "echo two".*;
    var out_buf: [256]u8 = undefined;

    var h: fake_history.FakeHistory = .{ .histfile = pick_histfile };
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    h.install(&s);

    // Accept: index 1 is the multi-line entry, and its exact bytes go to READLINE_LINE while READLINE_POINT gets its byte length.
    h.setLines(&.{ &echo_one, &multi, &echo_two });
    h.lines_read_from_file = 4;
    h.picker_path = accept_dir.ptr;
    var result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);
    try std.testing.expectEqual(@as(usize, 2), r.bind_count);
    try std.testing.expectEqualStrings("READLINE_LINE", r.bindName(0));
    try std.testing.expectEqualStrings("cat <<EOF\nhi\nEOF", r.bindValue(0));
    try std.testing.expectEqualStrings("READLINE_POINT", r.bindName(1));
    try std.testing.expectEqualStrings("16", r.bindValue(1));
    try std.testing.expectEqual(@as(usize, 0), h.removed_count);
    try std.testing.expectEqual(@as(c_int, 3), h.length);
    try std.testing.expect(std.mem.indexOfScalar(fake_history.Call, h.calls[0..h.call_count], .write) == null);
    try std.testing.expect(picker_child.noChildrenLeft());

    // Delete: index 1 goes, the list shrinks to two entries, and persistHistory writes the shortened list and sets the file offset to its two lines.
    resetPickFixture(&h, &r);
    h.setLines(&.{ &echo_one, &multi, &echo_two });
    h.lines_read_from_file = 4;
    h.picker_path = delete_dir.ptr;
    result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);
    try std.testing.expectEqual(@as(usize, 0), r.bind_count);
    try std.testing.expectEqual(@as(usize, 1), h.removed_count);
    try std.testing.expectEqual(@as(c_int, 1), h.removed_indices[0]);
    try std.testing.expectEqual(@as(c_int, 2), h.length);
    try std.testing.expectEqualStrings("echo one", std.mem.span(h.list[0].?.line.?));
    try std.testing.expectEqualStrings("echo two", std.mem.span(h.list[1].?.line.?));
    try std.testing.expectEqualSlices(fake_history.Call, &.{ .clear, .read, .using, .read_range, .using, .write, .using }, h.calls[0..h.call_count]);
    try std.testing.expectEqual(@as(c_int, 2), h.lines_in_file);
    try std.testing.expect(picker_child.noChildrenLeft());

    // Cancel: no binding, no removal and no write, though the reload before the picker has already run.
    resetPickFixture(&h, &r);
    h.setLines(&.{ &echo_one, &multi, &echo_two });
    h.lines_read_from_file = 4;
    h.picker_path = cancel_dir.ptr;
    result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);
    try std.testing.expectEqual(@as(usize, 0), r.bind_count);
    try std.testing.expectEqual(@as(usize, 0), h.removed_count);
    try std.testing.expectEqual(@as(c_int, 3), h.length);
    try std.testing.expectEqualSlices(fake_history.Call, &.{ .clear, .read, .using }, h.calls[0..h.call_count]);
    try std.testing.expectEqual(@as(c_int, 4), h.lines_in_file);
    try std.testing.expect(picker_child.noChildrenLeft());
}

test "pick reports an out-of-range index, an empty entry delete and a picker that cannot execute" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const accept_past_dir = try picker_child.makeDir(gpa, &tmp, "accept_past", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'a99\\n'\n");
    defer gpa.free(accept_past_dir);
    const delete_past_dir = try picker_child.makeDir(gpa, &tmp, "delete_past", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'd99\\n'\n");
    defer gpa.free(delete_past_dir);
    const delete_empty_dir = try picker_child.makeDir(gpa, &tmp, "delete_empty", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'd0\\n'\n");
    defer gpa.free(delete_empty_dir);
    const broken_dir = try picker_child.makeDir(gpa, &tmp, "broken", "not an executable image\n");
    defer gpa.free(broken_dir);

    var echo_one = "echo one".*;
    var empty_text = "".*;
    var echo_two = "echo two".*;
    var out_buf: [256]u8 = undefined;

    var h: fake_history.FakeHistory = .{ .histfile = pick_histfile };
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    h.install(&s);

    // An accept index past the list, which only a picker that was never sent that index can answer with, writes the out-of-range line and touches no variable.
    h.setLines(&.{ &echo_one, &echo_two });
    h.picker_path = accept_past_dir.ptr;
    var result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picker answered with an index outside the list it was sent\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), r.bind_count);

    // The delete branch writes the same line for an index past the list.
    resetPickFixture(&h, &r);
    h.setLines(&.{ &echo_one, &echo_two });
    h.picker_path = delete_past_dir.ptr;
    result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picker answered with an index outside the list it was sent\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), h.removed_count);

    // Deleting an entry whose stored text is empty reports it and leaves the list and the file untouched, so no write_history call is made.
    resetPickFixture(&h, &r);
    h.setLines(&.{ &empty_text, &echo_one });
    h.picker_path = delete_empty_dir.ptr;
    result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picked entry is empty, so there is nothing to delete\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), h.removed_count);
    try std.testing.expectEqual(@as(c_int, 2), h.length);
    try std.testing.expectEqualSlices(fake_history.Call, &.{ .clear, .read, .using }, h.calls[0..h.call_count]);

    // A picker resolvePicker accepted but execve cannot run exits 127, which pick reports as the exec-failure line rather than as a missing reply.
    resetPickFixture(&h, &r);
    h.setLines(&.{ &echo_one, &echo_two });
    h.picker_path = broken_dir.ptr;
    result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: could not start the picker\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), r.bind_count);
    try std.testing.expectEqual(@as(usize, 0), h.removed_count);
    try std.testing.expect(picker_child.noChildrenLeft());
}

test "pick hands the prompt line to a real child in its environment, not in its arguments" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var echo_one = "echo one".*;
    var echo_two = "echo two".*;
    var h: fake_history.FakeHistory = .{ .histfile = pick_histfile };
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    h.install(&s);
    h.setLines(&.{ &echo_one, &echo_two });
    h.lines_read_from_file = 2;

    const argv_dir = try makeRecordingPickerDir(gpa, &tmp, "argv");
    defer gpa.free(argv_dir);
    h.picker_path = argv_dir.ptr;

    const line = "git\tsta\n\xff ";
    r.setLine(line);

    var out_buf: [256]u8 = undefined;
    const result = pickCapturingStderr(&s, gpa, &out_buf);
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
    try std.testing.expect(picker_child.noChildrenLeft());
}

test "pick cuts a prompt line longer than the bound to it and still starts the picker" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var echo_one = "echo one".*;
    var h: fake_history.FakeHistory = .{ .histfile = pick_histfile };
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    h.install(&s);
    h.setLines(&.{&echo_one});
    h.lines_read_from_file = 1;

    const over_dir = try makeRecordingPickerDir(gpa, &tmp, "over");
    defer gpa.free(over_dir);
    h.picker_path = over_dir.ptr;

    // A line twice the bound, cycling through the alphabet so a cut anywhere but the bound shows in the query the child reads.
    const over_long = try gpa.allocSentinel(u8, query_max_bytes * 2, 0);
    defer gpa.free(over_long);
    for (over_long, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 26));
    r.line_buffer = over_long.ptr;
    r.end = @intCast(over_long.len);

    var out_buf: [256]u8 = undefined;
    const result = pickCapturingStderr(&s, gpa, &out_buf);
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
    try std.testing.expect(picker_child.noChildrenLeft());
}

test "pick leaves the picker's environment without a query when the prompt line is empty" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var echo_one = "echo one".*;
    var h: fake_history.FakeHistory = .{ .histfile = pick_histfile };
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    h.install(&s);
    h.setLines(&.{&echo_one});
    h.lines_read_from_file = 1;

    const empty_dir = try makeRecordingPickerDir(gpa, &tmp, "empty");
    defer gpa.free(empty_dir);
    h.picker_path = empty_dir.ptr;
    r.setLine("");

    var out_buf: [256]u8 = undefined;
    const result = pickCapturingStderr(&s, gpa, &out_buf);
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
    try std.testing.expect(picker_child.noChildrenLeft());
}
