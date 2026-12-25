//! The `pick` subcommand, its diagnostics, and the stderr writer the plugin root's own lines go through as well.
//! The picker child is `src/proc/spawn.zig` and the history reload, removal and rewrite are `src/history/store.zig`; this file decides what to do with the reply.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const symbols = @import("../bash/syms.zig");
const store = @import("../history/store.zig");
const outcome = @import("../proc/outcome.zig");
const spawn = @import("../proc/spawn.zig");
const wire = @import("../wire.zig");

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
    var text = "ls -la".*;
    var buffer: ?[*:0]u8 = &text;
    var point: c_int = 4;
    var end: c_int = 6;

    var s: Syms = undefined;
    s.line_buffer = &buffer;
    s.point = &point;
    s.end = &end;

    // The cursor mid-line leaves the whole buffer as the query, where the line left of the point would stop at the cursor.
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
    if (std.mem.eql(u8, key, "HISTFILESIZE")) return store.fake_histfilesize;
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
    store.resetDeleteFixture();
    store.resetHistoryFileFixture();
    resetFakePromptLine();
    fake_bind_count = 0;
    fake_pick_path = null;
}

/// A `Syms` whose history fields and file functions are the deletion and history-file fixtures, whose `get_string_value` also answers `HISTFILE` and `PATH`, whose `bind_variable` records the shell variables a reply sets, and whose prompt line is the fake line fixture.
fn pickerSyms() Syms {
    var s = store.historyFileSyms();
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
    store.setFakeHistoryLines(&.{ &echo_one, &multi, &echo_two });
    store.fake_lines_read_from_file = 4;
    fake_pick_path = accept_dir.ptr;
    var s = pickerSyms();
    var result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);
    try std.testing.expectEqual(@as(usize, 2), fake_bind_count);
    try std.testing.expectEqualStrings("READLINE_LINE", fakeBindName(0));
    try std.testing.expectEqualStrings("cat <<EOF\nhi\nEOF", fakeBindValue(0));
    try std.testing.expectEqualStrings("READLINE_POINT", fakeBindName(1));
    try std.testing.expectEqualStrings("16", fakeBindValue(1));
    try std.testing.expectEqual(@as(usize, 0), store.fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 3), store.fake_delete_length);
    try std.testing.expect(std.mem.indexOfScalar(store.FakeHistoryCall, store.fake_history_calls[0..store.fake_history_call_count], .write) == null);
    try std.testing.expect(noChildrenLeft());

    // Delete: index 1 goes, the list shrinks to two entries, and persistHistory writes the shortened list and sets the file offset to its two lines.
    resetPickFixture();
    store.setFakeHistoryLines(&.{ &echo_one, &multi, &echo_two });
    store.fake_lines_read_from_file = 4;
    fake_pick_path = delete_dir.ptr;
    result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);
    try std.testing.expectEqual(@as(usize, 0), fake_bind_count);
    try std.testing.expectEqual(@as(usize, 1), store.fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 1), store.fake_removed_indices[0]);
    try std.testing.expectEqual(@as(c_int, 2), store.fake_delete_length);
    try std.testing.expectEqualStrings("echo one", std.mem.span(store.fake_delete_history[0].?.line.?));
    try std.testing.expectEqualStrings("echo two", std.mem.span(store.fake_delete_history[1].?.line.?));
    try std.testing.expectEqualSlices(store.FakeHistoryCall, &.{ .clear, .read, .using, .read_range, .using, .write, .using }, store.fake_history_calls[0..store.fake_history_call_count]);
    try std.testing.expectEqual(@as(c_int, 2), store.fake_lines_in_file);
    try std.testing.expect(noChildrenLeft());

    // Cancel: no binding, no removal and no write, though the reload before the picker has already run.
    resetPickFixture();
    store.setFakeHistoryLines(&.{ &echo_one, &multi, &echo_two });
    store.fake_lines_read_from_file = 4;
    fake_pick_path = cancel_dir.ptr;
    result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("", result.message);
    try std.testing.expectEqual(@as(usize, 0), fake_bind_count);
    try std.testing.expectEqual(@as(usize, 0), store.fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 3), store.fake_delete_length);
    try std.testing.expectEqualSlices(store.FakeHistoryCall, &.{ .clear, .read, .using }, store.fake_history_calls[0..store.fake_history_call_count]);
    try std.testing.expectEqual(@as(c_int, 4), store.fake_lines_in_file);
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
    store.setFakeHistoryLines(&.{ &echo_one, &echo_two });
    fake_pick_path = accept_past_dir.ptr;
    var s = pickerSyms();

    // An accept index past the list, which only a picker that was never sent that index can answer with, writes the out-of-range line and touches no variable.
    var result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqual(@as(c_int, 0), result.status);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picker answered with an index outside the list it was sent\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), fake_bind_count);

    // The delete branch writes the same line for an index past the list.
    resetPickFixture();
    store.setFakeHistoryLines(&.{ &echo_one, &echo_two });
    fake_pick_path = delete_past_dir.ptr;
    result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picker answered with an index outside the list it was sent\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), store.fake_removed_count);

    // Deleting an entry whose stored text is empty reports it and leaves the list and the file untouched, so no write_history call is made.
    resetPickFixture();
    store.setFakeHistoryLines(&.{ &empty_text, &echo_one });
    fake_pick_path = delete_empty_dir.ptr;
    result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picked entry is empty, so there is nothing to delete\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), store.fake_removed_count);
    try std.testing.expectEqual(@as(c_int, 2), store.fake_delete_length);
    try std.testing.expectEqualSlices(store.FakeHistoryCall, &.{ .clear, .read, .using }, store.fake_history_calls[0..store.fake_history_call_count]);

    // A picker resolvePicker accepted but execve cannot run exits 127, which pick reports as the exec-failure line rather than as a missing reply.
    resetPickFixture();
    store.setFakeHistoryLines(&.{ &echo_one, &echo_two });
    fake_pick_path = broken_dir.ptr;
    result = pickCapturingStderr(&s, gpa, &out_buf);
    try std.testing.expectEqualStrings("bash_history_autocomplete: could not start the picker\n", result.message);
    try std.testing.expectEqual(@as(usize, 0), fake_bind_count);
    try std.testing.expectEqual(@as(usize, 0), store.fake_removed_count);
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
    store.setFakeHistoryLines(&.{ &echo_one, &echo_two });
    store.fake_lines_read_from_file = 2;

    const argv_dir = try makeRecordingPickerDir(gpa, &tmp, "argv");
    defer gpa.free(argv_dir);
    fake_pick_path = argv_dir.ptr;

    const line = "git\tsta\n\xff ";
    setFakePromptLine(line);

    var out_buf: [256]u8 = undefined;
    var s = pickerSyms();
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
    store.setFakeHistoryLines(&.{&echo_one});
    store.fake_lines_read_from_file = 1;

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
    store.setFakeHistoryLines(&.{&echo_one});
    store.fake_lines_read_from_file = 1;

    const empty_dir = try makeRecordingPickerDir(gpa, &tmp, "empty");
    defer gpa.free(empty_dir);
    fake_pick_path = empty_dir.ptr;
    setFakePromptLine("");

    var out_buf: [256]u8 = undefined;
    var s = pickerSyms();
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
    try std.testing.expect(noChildrenLeft());
}
