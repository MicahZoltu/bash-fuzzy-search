//! The picker child: finding `bash-fuzzy-history-search` on the shell's `PATH`, the two pipes, the fork and `execve`, the frame write, the reply read and the wait.
//! Nothing here allocates between `fork` and `exec`.

const std = @import("std");
const wire = @import("../wire.zig");
const envp = @import("envp.zig");
const outcome = @import("outcome.zig");

const PickOutcome = outcome.PickOutcome;

extern "c" fn pipe(fds: [*]c_int) c_int;

/// `int dup2 (int oldfd, int newfd)`, which moves the child's pipe ends onto stdin and stdout.
extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;

extern "c" fn close(fd: c_int) c_int;

extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;

extern "c" fn fork() c_int;

/// `int execve (const char *path, char *const argv[], char *const envp[])`: replaces the child with the picker, returning only on failure. Each array parameter carries its terminating null pointer in its type, so no caller can pass one that ends without it.
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;

/// `int access (const char *, int)`: checks whether a candidate on `PATH` is executable, walked here because libc's `execvp` reads the environment bash started with rather than the `PATH` the shell exports now.
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;

/// `int statx (int dirfd, const char *path, int flags, unsigned mask, struct statx *buf)`: asks for a candidate's file type, because `access (path, X_OK)` is also true for a directory.
/// The `statx` layout is the kernel's and the same on every architecture, so it comes from `std.os.linux.Statx` rather than a hand mirror.
extern "c" fn statx(dirfd: c_int, path: [*:0]const u8, flags: c_int, mask: c_uint, buf: *std.os.linux.Statx) c_int;

/// Returns the child's pid on success or -1 with `errno` set.
extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;

extern "c" fn sigprocmask(how: c_int, set: ?*const std.posix.sigset_t, oldset: ?*std.posix.sigset_t) c_int;

extern "c" fn _exit(status: c_int) noreturn;

/// The program `pick` resolves on the shell's `PATH` and `runPicker` execs.
const picker_name: [*:0]const u8 = "bash-fuzzy-history-search";

/// Whether `candidate` is a regular file the shell can execute: a candidate whose type cannot be read, or that is not a regular file, is passed over so the `PATH` walk goes on to the next entry as `execvp` would.
/// `statx` follows a symbolic link the way `access` and `execve` do, so a link to the picker resolves.
fn executableFile(candidate: [*:0]const u8) bool {
    if (access(candidate, std.posix.X_OK) != 0) return false;
    var buf: std.os.linux.Statx = undefined;
    if (statx(std.posix.AT.FDCWD, candidate, 0, @bitCast(std.os.linux.STATX{ .TYPE = true }), &buf) != 0) return false;
    return std.os.linux.S.ISREG(buf.mode);
}

/// The ways resolving the picker can fail: building a candidate path cannot be allocated.
const PickerPathError = error{OutOfMemory};

/// The path of the picker executable: the shell's `PATH` split on `:` with an empty part meaning the current directory, returning the first candidate `executableFile` accepts, or null when `path_value` is null or names none.
pub fn resolvePicker(gpa: std.mem.Allocator, path_value: ?[]const u8) PickerPathError!?[:0]u8 {
    const path = path_value orelse return null;
    const name = std.mem.span(picker_name);
    var parts = std.mem.splitScalar(u8, path, ':');
    while (parts.next()) |dir| {
        const element = if (dir.len == 0) "." else dir;
        const candidate = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ element, name }, 0);
        if (executableFile(candidate.ptr)) return candidate;
        gpa.free(candidate);
    }
    return null;
}

/// Replaces the `SIGPIPE` disposition with `act` and returns the disposition it replaced, so `runPicker` can ignore the signal around the frame write and put the shell's own disposition back afterwards.
fn replaceSigpipe(act: std.posix.Sigaction) std.posix.Sigaction {
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &act, &old);
    return old;
}

/// Writes all of `frames` to the picker's stdin pipe and returns whether every byte went out; the caller has `SIGPIPE` ignored, so a picker that has already exited turns the write into an `EPIPE` error return rather than a dead shell.
fn writeFrames(fd: c_int, frames: []const u8) bool {
    var off: usize = 0;
    while (off < frames.len) {
        const rc = write(fd, frames.ptr + off, frames.len - off);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc <= 0) return false;
                off += @intCast(rc);
            },
            .INTR => {},
            else => return false,
        }
    }
    return true;
}

/// Reads the picker's reply from `fd` into `buf`, stopping when `buf` is full or the child closes its end, and returns the bytes read or null when a read failed for a reason other than `EINTR`.
/// A reply longer than `buf` fills it and is cut off there rather than read whole, so a child that floods stdout is capped at `buf` and the over-long reply is rejected by `wire.parseReply`.
fn readReply(fd: c_int, buf: []u8) ?usize {
    var len: usize = 0;
    while (len < buf.len) {
        const n = read(fd, buf[len..].ptr, buf.len - len);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return null;
        }
        if (n == 0) break;
        len += @intCast(n);
    }
    return len;
}

/// Reaps the picker child, retrying `waitpid` on `EINTR`, and returns the raw wait status, or null when the wait itself failed.
fn waitChild(pid: c_int) ?c_int {
    var status: c_int = 0;
    while (true) {
        const rc = waitpid(pid, &status, 0);
        if (rc >= 0) return status;
        if (std.posix.errno(rc) != .INTR) return null;
    }
}

/// Runs the picker at `picker_path` over `frames`: it owns the two pipes and the child, writes the frames on the child's stdin, reads one bounded reply from its stdout, reaps the child and gives back the parsed reply, or the reason there is none.
/// A reply the child wrote is honored even when the frame write failed, so a wrapper script whose last command is not found is honored rather than reported as unstartable.
/// The child's argv is `[picker_path]` alone, because the prompt line travels in its environment instead, which `env` is the source of: the caller reads `environ` at the composition root and hands it in, so no ambient global is read here.
pub fn runPicker(gpa: std.mem.Allocator, env: envp.Environment, picker_path: [:0]const u8, frames: []const u8, query: ?[:0]const u8) PickOutcome {
    var fallback_envp: envp.PickerEnvpFallback = .{};
    const picker_env = envp.buildPickerEnvp(gpa, env, query, &fallback_envp);
    defer picker_env.deinit(gpa);
    var input_fds: [2]c_int = undefined;
    if (pipe(&input_fds) != 0) return .{ .failed = error.PickerPipeFailed };
    var output_fds: [2]c_int = undefined;
    if (pipe(&output_fds) != 0) {
        _ = close(input_fds[0]);
        _ = close(input_fds[1]);
        return .{ .failed = error.PickerPipeFailed };
    }

    // `SIGCHLD` is blocked from before the fork to after the wait: an interactive bash's handler reaps children, and a picker reaped there would leave `waitpid` with `ECHILD` and the exit status lost.
    var chld_set = std.posix.sigemptyset();
    std.posix.sigaddset(&chld_set, .CHLD);
    var saved_mask: std.posix.sigset_t = undefined;
    if (sigprocmask(std.posix.SIG.BLOCK, &chld_set, &saved_mask) != 0) {
        _ = close(input_fds[0]);
        _ = close(input_fds[1]);
        _ = close(output_fds[0]);
        _ = close(output_fds[1]);
        return .{ .failed = error.PickerSignalBlockFailed };
    }

    const child = fork();
    if (child < 0) {
        _ = sigprocmask(std.posix.SIG.SETMASK, &saved_mask, null);
        _ = close(input_fds[0]);
        _ = close(input_fds[1]);
        _ = close(output_fds[0]);
        _ = close(output_fds[1]);
        return .{ .failed = error.PickerForkFailed };
    }
    if (child == 0) {
        // The child restores the inherited mask first and then uses only async-signal-safe calls: a failed `dup2` or `execve` exits with `child_setup_failed_status`, because a forked child must not run an allocator's or atexit's cleanup.
        if (sigprocmask(std.posix.SIG.SETMASK, &saved_mask, null) != 0) _exit(outcome.child_setup_failed_status);
        // A crash before `execve` would still dump the shell's inherited memory, so the child drops its core limit before touching anything else.
        std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch _exit(outcome.child_setup_failed_status);
        _ = close(input_fds[1]);
        _ = close(output_fds[0]);
        if (dup2(input_fds[0], std.posix.STDIN_FILENO) < 0) _exit(outcome.child_setup_failed_status);
        // Each pipe end is closed only when its number is not the standard descriptor it was moved to: if the shell had descriptor 0 or 1 closed, `pipe` can hand back 0 or 1, and closing that number after the `dup2`s would close the child's new stdin or stdout.
        if (input_fds[0] != std.posix.STDIN_FILENO) _ = close(input_fds[0]);
        if (dup2(output_fds[1], std.posix.STDOUT_FILENO) < 0) _exit(outcome.child_setup_failed_status);
        if (output_fds[1] != std.posix.STDOUT_FILENO) _ = close(output_fds[1]);
        var argv_buf: [1:null]?[*:0]const u8 = .{picker_path.ptr};
        _ = execve(picker_path.ptr, &argv_buf, picker_env.envp);
        _exit(outcome.child_setup_failed_status);
    }

    _ = close(input_fds[0]);
    _ = close(output_fds[1]);
    const ignore = std.posix.Sigaction{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    const previous = replaceSigpipe(ignore);
    const wrote = writeFrames(input_fds[1], frames);
    _ = replaceSigpipe(previous);
    _ = close(input_fds[1]);
    if (!wrote) {
        var early_buf: [wire.max_reply_bytes]u8 = undefined;
        const early_len = readReply(output_fds[0], &early_buf);
        _ = close(output_fds[0]);
        const early_status = waitChild(child);
        _ = sigprocmask(std.posix.SIG.SETMASK, &saved_mask, null);
        const status = early_status orelse return .{ .failed = error.PickerWaitFailed };
        const len = early_len orelse return .{ .failed = error.PickerReplyReadFailed };
        if (len > 0) return .{ .reply = wire.parseReply(early_buf[0..len]) };
        if (outcome.execFailed(status)) return .{ .failed = error.PickerExecFailed };
        return .{ .failed = error.PickerFrameWriteFailed };
    }

    var reply_buf: [wire.max_reply_bytes]u8 = undefined;
    const reply_len = readReply(output_fds[0], &reply_buf);
    _ = close(output_fds[0]);
    const status = waitChild(child);
    _ = sigprocmask(std.posix.SIG.SETMASK, &saved_mask, null);
    // Both paths check the wait before the reply read, so a failed wait beside a failed read reports the same step whichever path the pick took.
    const wait_status = status orelse return .{ .failed = error.PickerWaitFailed };
    const len = reply_len orelse return .{ .failed = error.PickerReplyReadFailed };
    // A reply that arrived beside a setup-failure exit, from a wrapper script of its own, still counts, and a signalled death is its own outcome because its line names the signal number.
    if (len == 0) {
        if (outcome.execFailed(wait_status)) return .{ .failed = error.PickerExecFailed };
        if (outcome.killedBySignal(wait_status)) |killed_signal| return .{ .killed = killed_signal };
        return .{ .failed = error.PickerNoReply };
    }
    return .{ .reply = wire.parseReply(reply_buf[0..len]) };
}

const picker_child = @import("../testing/picker_child.zig");

/// The three `PATH` elements a resolve test walks, under one temporary directory: one holding the picker as an executable regular file, one holding a directory named like the picker, and one holding a file named like it with no execute bit.
const PathFixture = struct {
    executable: []u8,
    directory: []u8,
    not_executable: []u8,

    fn init(gpa: std.mem.Allocator, dir: *std.testing.TmpDir) !@This() {
        const io = std.testing.io;
        const dir_mode = std.Io.Dir.Permissions.fromMode(0o755);
        try dir.dir.createDir(io, "executable", dir_mode);
        try dir.dir.createDir(io, "directory", dir_mode);
        try dir.dir.createDir(io, "not_executable", dir_mode);
        try dir.dir.writeFile(io, .{ .sub_path = "executable/bash-fuzzy-history-search", .data = "" });
        try dir.dir.setFilePermissions(io, "executable/bash-fuzzy-history-search", std.Io.Dir.Permissions.fromMode(0o755), .{});
        try dir.dir.createDir(io, "directory/bash-fuzzy-history-search", dir_mode);
        // A file `writeFile` creates carries no execute bit for anyone, so this one is executable by nobody.
        try dir.dir.writeFile(io, .{ .sub_path = "not_executable/bash-fuzzy-history-search", .data = "" });

        var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try dir.dir.realPath(io, &root_buf);
        const root = root_buf[0..root_len];
        return .{
            .executable = try std.fmt.allocPrint(gpa, "{s}/executable", .{root}),
            .directory = try std.fmt.allocPrint(gpa, "{s}/directory", .{root}),
            .not_executable = try std.fmt.allocPrint(gpa, "{s}/not_executable", .{root}),
        };
    }
};

test "the picker is the first regular executable file on PATH" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixture = try PathFixture.init(gpa, &tmp);
    defer gpa.free(fixture.executable);
    defer gpa.free(fixture.directory);
    defer gpa.free(fixture.not_executable);
    var want_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "{s}/bash-fuzzy-history-search", .{fixture.executable});

    try std.testing.expect(try resolvePicker(gpa, null) == null);

    {
        const found = (try resolvePicker(gpa, fixture.executable)).?;
        defer gpa.free(found);
        try std.testing.expectEqualStrings(want, found);
    }

    // A directory named like the picker is passed over rather than resolved, which `execve` could not have done itself.
    {
        const path = try std.fmt.allocPrint(gpa, "{s}:{s}:{s}", .{ fixture.directory, fixture.not_executable, fixture.executable });
        defer gpa.free(path);
        const found = (try resolvePicker(gpa, path)).?;
        defer gpa.free(found);
        try std.testing.expectEqualStrings(want, found);
    }

    {
        const path = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ fixture.directory, fixture.not_executable });
        defer gpa.free(path);
        try std.testing.expect(try resolvePicker(gpa, path) == null);
    }

    {
        const path = try std.fmt.allocPrint(gpa, "{s}:", .{fixture.executable});
        defer gpa.free(path);
        const found = (try resolvePicker(gpa, path)).?;
        defer gpa.free(found);
        try std.testing.expectEqualStrings(want, found);
    }
}

test "an empty PATH element means the current directory" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "bash-fuzzy-history-search", .data = "" });
    try tmp.dir.setFilePermissions(io, "bash-fuzzy-history-search", std.Io.Dir.Permissions.fromMode(0o755), .{});
    try tmp.dir.createDir(io, "empty", std.Io.Dir.Permissions.fromMode(0o755));

    // `std.c.chdir` moves the working directory of the whole process, so this test is sound only while the test runner runs one test at a time.
    var here_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const here_len = try tmp.dir.realPath(io, &here_buf);
    here_buf[here_len] = 0;
    var saved_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const saved_len = try std.Io.Dir.cwd().realPath(io, &saved_buf);
    saved_buf[saved_len] = 0;
    try std.testing.expectEqual(@as(c_int, 0), std.c.chdir(here_buf[0..here_len :0].ptr));
    defer _ = std.c.chdir(saved_buf[0..saved_len :0].ptr);

    {
        const found = (try resolvePicker(gpa, "")).?;
        defer gpa.free(found);
        try std.testing.expectEqualStrings("./bash-fuzzy-history-search", found);
    }

    var empty_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const empty_len = try tmp.dir.realPathFile(io, "empty", &empty_buf);
    empty_buf[empty_len] = 0;
    try std.testing.expectEqual(@as(c_int, 0), std.c.chdir(empty_buf[0..empty_len :0].ptr));
    try std.testing.expect(try resolvePicker(gpa, ":") == null);
}

test "the frame writer sends every byte of the stream and reports a picker that has gone" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&fds));
    defer _ = close(fds[0]);
    defer _ = close(fds[1]);
    const frames = "echo one\x00cat <<EOF\nhi\nEOF\n\x00";
    try std.testing.expect(writeFrames(fds[1], frames));
    var got: [frames.len]u8 = undefined;
    var off: usize = 0;
    while (off < got.len) {
        const n = read(fds[0], got[off..].ptr, got.len - off);
        try std.testing.expect(n > 0);
        off += @intCast(n);
    }
    try std.testing.expectEqualStrings(frames, &got);

    // With the read end closed the write is an `EPIPE` error return rather than a dead shell, because the caller has `SIGPIPE` ignored.
    var dead: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&dead));
    defer _ = close(dead[1]);
    _ = close(dead[0]);
    const ignore = std.posix.Sigaction{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    const previous = replaceSigpipe(ignore);
    defer _ = replaceSigpipe(previous);
    try std.testing.expect(!writeFrames(dead[1], "ls\x00"));
}

test "the reply reader reads a whole reply and cuts off one longer than its buffer" {
    var ok_fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&ok_fds));
    defer _ = close(ok_fds[0]);
    const reply = "a12\n";
    try std.testing.expectEqual(@as(isize, reply.len), write(ok_fds[1], reply.ptr, reply.len));
    _ = close(ok_fds[1]);
    var ok_buf: [wire.max_reply_bytes]u8 = undefined;
    const ok_len = readReply(ok_fds[0], &ok_buf) orelse return error.TestUnexpectedOutput;
    try std.testing.expectEqualStrings(reply, ok_buf[0..ok_len]);
    try std.testing.expectEqual(wire.Reply{ .accept = 12 }, wire.parseReply(ok_buf[0..ok_len]));

    var long_fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&long_fds));
    defer _ = close(long_fds[0]);
    var long: [37]u8 = undefined;
    long[0] = 'a';
    @memset(long[1..31], '1');
    long[31] = '\n';
    @memcpy(long[32..], "extra");
    try std.testing.expectEqual(@as(isize, long.len), write(long_fds[1], &long, long.len));
    _ = close(long_fds[1]);
    var long_buf: [wire.max_reply_bytes]u8 = undefined;
    const long_len = readReply(long_fds[0], &long_buf) orelse return error.TestUnexpectedOutput;
    try std.testing.expectEqual(wire.max_reply_bytes, long_len);
    try std.testing.expectEqualStrings(long[0..wire.max_reply_bytes], long_buf[0..long_len]);
    try std.testing.expectEqual(wire.Reply.cancel, wire.parseReply(long_buf[0..long_len]));
    var rest: [long.len - wire.max_reply_bytes]u8 = undefined;
    const rest_len = read(long_fds[0], &rest, rest.len);
    try std.testing.expectEqual(@as(isize, rest.len), rest_len);
    try std.testing.expectEqualStrings(long[wire.max_reply_bytes..], &rest);

    var padded_fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&padded_fds));
    defer _ = close(padded_fds[0]);
    var padded: [wire.max_reply_bytes]u8 = undefined;
    padded[0] = 'a';
    @memset(padded[1..30], '0');
    padded[30] = '1';
    padded[31] = '\n';
    try std.testing.expectEqual(@as(isize, wire.max_reply_bytes), write(padded_fds[1], &padded, padded.len));
    _ = close(padded_fds[1]);
    var padded_buf: [wire.max_reply_bytes]u8 = undefined;
    const padded_len = readReply(padded_fds[0], &padded_buf) orelse return error.TestUnexpectedOutput;
    try std.testing.expectEqual(wire.max_reply_bytes, padded_len);
    try std.testing.expectEqual(wire.Reply.cancel, wire.parseReply(padded_buf[0..padded_len]));

    var empty_fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&empty_fds));
    defer _ = close(empty_fds[0]);
    _ = close(empty_fds[1]);
    var empty_buf: [wire.max_reply_bytes]u8 = undefined;
    const empty_len = readReply(empty_fds[0], &empty_buf) orelse return error.TestUnexpectedOutput;
    try std.testing.expectEqual(@as(usize, 0), empty_len);
    try std.testing.expectEqual(wire.Reply.cancel, wire.parseReply(empty_buf[0..empty_len]));
}

/// `char **environ`, the test process's own environment, which the tests hand `runPicker` as its `env` the way the composition root hands the shell's: the picker scripts below are shell scripts that need `PATH` to find `cat`.
extern "c" var environ: ?[*:null]const ?[*:0]const u8;

/// `runPicker` over the test process's own environment, so no test restates it.
fn runPickerHere(gpa: std.mem.Allocator, picker_path: [:0]const u8, frames: []const u8, query: ?[:0]const u8) PickOutcome {
    return runPicker(gpa, environ, picker_path, frames, query);
}

/// A custom `SIGPIPE` handler whose delivery count proves `runPicker` ignored the signal around the frame write.
var test_sigpipe_deliveries: usize = 0;

fn testSigpipeHandler(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    test_sigpipe_deliveries += 1;
}

/// A `SIGCHLD` handler that reaps every exited child as an interactive bash's does; `runPicker` must block `SIGCHLD` so it never runs between the fork and `waitChild`.
var test_sigchld_deliveries: usize = 0;

var test_sigchld_reaped_children: usize = 0;

fn testSigchldReaper(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    var status: c_int = 0;
    while (waitpid(-1, &status, 1) > 0) test_sigchld_reaped_children += 1; // `WNOHANG`.
    test_sigchld_deliveries += 1;
}

/// The absolute path of a picker script `script`, written as `bash-fuzzy-history-search` in a directory named `dir_name` under `tmp`, so a test names only the script its picker runs.
fn pickerPath(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir, dir_name: []const u8, script: []const u8) ![:0]u8 {
    const dir = try picker_child.makeDir(gpa, tmp, dir_name, script);
    defer gpa.free(dir);
    return std.fmt.allocPrintSentinel(gpa, "{s}/bash-fuzzy-history-search", .{dir}, 0);
}

test "runPicker returns the reply a picker writes and reaps the child" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ok_path = try pickerPath(gpa, &tmp, "ok", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'a1\\n'\n");
    defer gpa.free(ok_path);

    try std.testing.expectEqual(PickOutcome{ .reply = .{ .accept = 1 } }, runPickerHere(gpa, ok_path, "echo one\x00echo two\x00", ""));
    try std.testing.expect(picker_child.collected(-1));
}

test "runPicker reports a picker that stops before reading the frames and restores SIGPIPE and the SIGCHLD mask" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const early_path = try pickerPath(gpa, &tmp, "early", "#!/bin/sh\nexit 0\n");
    defer gpa.free(early_path);

    const big = try gpa.alloc(u8, 128 * 1024);
    defer gpa.free(big);
    @memset(big, 'x');

    // The `SIGCHLD` block is lifted on this path too: with the reaper installed the child's `SIGCHLD` sits pending until the mask stops blocking it, so a restore this path dropped would leave the counter at 0.
    const custom = std.posix.Sigaction{ .handler = .{ .handler = &testSigpipeHandler }, .mask = std.posix.sigemptyset(), .flags = 0 };
    const original = replaceSigpipe(custom);
    defer _ = replaceSigpipe(original);
    test_sigpipe_deliveries = 0;
    {
        const reaper = std.posix.Sigaction{ .handler = .{ .handler = &testSigchldReaper }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var previous_chld: std.posix.Sigaction = undefined;
        std.posix.sigaction(.CHLD, &reaper, &previous_chld);
        defer std.posix.sigaction(.CHLD, &previous_chld, null);
        test_sigchld_deliveries = 0;
        test_sigchld_reaped_children = 0;
        try std.testing.expectEqual(PickOutcome{ .failed = error.PickerFrameWriteFailed }, runPickerHere(gpa, early_path, big, ""));
        try std.testing.expect(test_sigchld_deliveries >= 1);
        try std.testing.expectEqual(@as(usize, 0), test_sigchld_reaped_children);
    }
    try std.testing.expectEqual(@as(usize, 0), test_sigpipe_deliveries);
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, null, &current);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, &testSigpipeHandler), current.handler.handler);
    try std.testing.expect(picker_child.collected(-1));
}

test "runPicker reports an exec failure and reaps the child" {
    const gpa = std.testing.allocator;

    try std.testing.expectEqual(PickOutcome{ .failed = error.PickerExecFailed }, runPickerHere(gpa, "/nonexistent/bash-fuzzy-history-search", "echo one\x00echo two\x00", ""));
    try std.testing.expect(picker_child.collected(-1));
}

test "runPicker reports a picker killed by a signal with its number" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const killed_path = try pickerPath(gpa, &tmp, "killed", "#!/bin/sh\ncat >/dev/null || exit 1\nkill -9 $$\n");
    defer gpa.free(killed_path);

    try std.testing.expectEqual(PickOutcome{ .killed = 9 }, runPickerHere(gpa, killed_path, "echo one\x00echo two\x00", ""));
    try std.testing.expect(picker_child.collected(-1));
}

test "runPicker honors the reply a picker wrote before it exited with the setup-failure status" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const answered_path = try pickerPath(gpa, &tmp, "answered", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'a1\\n'\nno-such-command\n");
    defer gpa.free(answered_path);

    // A foreign `bash-fuzzy-history-search` on PATH is such a wrapper when its last command is not found, so the reply it wrote is the answer it was asked for.
    try std.testing.expectEqual(PickOutcome{ .reply = .{ .accept = 1 } }, runPickerHere(gpa, answered_path, "echo one\x00echo two\x00", ""));
    try std.testing.expect(picker_child.collected(-1));
}

test "runPicker honors the reply a picker wrote before it closed its stdin" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const answered_early_path = try pickerPath(gpa, &tmp, "answered_early", "#!/bin/sh\nprintf 'd1\\n'\nexec 0<&-\\nexit 0\n");
    defer gpa.free(answered_early_path);
    const big = try gpa.alloc(u8, 128 * 1024);
    defer gpa.free(big);
    @memset(big, 'x');

    try std.testing.expectEqual(PickOutcome{ .reply = .{ .delete = 1 } }, runPickerHere(gpa, answered_early_path, big, ""));
    try std.testing.expect(picker_child.collected(-1));
}

test "runPicker keeps the child's own stdin and stdout open when descriptors 0 and 1 were closed" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ok_path = try pickerPath(gpa, &tmp, "ok", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'a1\\n'\n");
    defer gpa.free(ok_path);

    const saved_in = std.c.dup(std.posix.STDIN_FILENO);
    const saved_out = std.c.dup(std.posix.STDOUT_FILENO);
    std.debug.assert(saved_in >= 0 and saved_out >= 0);
    defer {
        _ = dup2(saved_in, std.posix.STDIN_FILENO);
        _ = dup2(saved_out, std.posix.STDOUT_FILENO);
        _ = close(saved_in);
        _ = close(saved_out);
    }
    _ = close(std.posix.STDIN_FILENO);
    _ = close(std.posix.STDOUT_FILENO);
    try std.testing.expectEqual(PickOutcome{ .reply = .{ .accept = 1 } }, runPickerHere(gpa, ok_path, "echo one\x00echo two\x00", ""));
    try std.testing.expect(picker_child.collected(-1));
}

test "runPicker honors the reply when a SIGCHLD handler in the process reaps children" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ok_path = try pickerPath(gpa, &tmp, "reaper_ok", "#!/bin/sh\ncat >/dev/null || exit 1\nprintf 'a1\\n'\n");
    defer gpa.free(ok_path);

    // An interactive bash's `SIGCHLD` handler reaps every exited child, so without the block across the fork and the wait it would reap the picker before `waitChild` runs.
    const reaper = std.posix.Sigaction{ .handler = .{ .handler = &testSigchldReaper }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.CHLD, &reaper, &previous);
    defer std.posix.sigaction(.CHLD, &previous, null);
    test_sigchld_deliveries = 0;
    test_sigchld_reaped_children = 0;

    try std.testing.expectEqual(PickOutcome{ .reply = .{ .accept = 1 } }, runPickerHere(gpa, ok_path, "echo one\x00", ""));
    try std.testing.expect(test_sigchld_deliveries >= 1);
    try std.testing.expectEqual(@as(usize, 0), test_sigchld_reaped_children);
    try std.testing.expect(picker_child.collected(-1));
}
