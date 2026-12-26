//! The forked directory helper: opens the directory, walks its `getdents64` records and writes one NUL-framed entry per name to the pipe.
//! It runs in a child forked from inside readline, so it allocates nothing, touches no readline state and ends only through `_exit`.

const std = @import("std");
const frames = @import("frames.zig");

/// The bytes one `getdents64` call fills; a page holds many records and keeps the child's stack small.
const scratch_bytes = 4096;

/// The seconds the child may run before its alarm kills it, so a directory slow to read cannot keep the helper alive.
const alarm_seconds: c_uint = 2;

const SigHandler = *const fn (c_int) callconv(.c) void;

/// `sighandler_t signal (int sig, sighandler_t handler)`: the child sets every disposition itself rather than inheriting bash's and readline's handlers.
extern "c" fn signal(sig: c_int, handler: ?SigHandler) ?SigHandler;

extern "c" fn sigemptyset(set: *std.posix.sigset_t) c_int;

/// `int sigprocmask (int how, const sigset_t *set, sigset_t *oldset)`: the child replaces the inherited mask with an empty one, so no signal stays blocked and `alarm_seconds` can fire.
extern "c" fn sigprocmask(how: c_int, set: ?*const std.posix.sigset_t, oldset: ?*std.posix.sigset_t) c_int;

extern "c" fn alarm(seconds: c_uint) c_uint;

/// `int openat (int dirfd, const char *path, int oflag, ...)`: `std.posix.O` mirrors the C `oflag` bits.
extern "c" fn openat(dirfd: c_int, path: [*:0]const u8, oflag: std.posix.O, ...) c_int;

extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

extern "c" fn fork() c_int;

extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;

extern "c" fn _exit(status: c_int) noreturn;

/// `SIG_IGN` as `signal` takes it.
const sig_ign: SigHandler = @ptrFromInt(1);

fn signalNumber(sig: std.posix.SIG) c_int {
    return @intCast(@backingInt(sig));
}

/// The signals the child ignores: a default `SIGTSTP` would stop the helper and leave it alive as a leak the parent's poll must keep waiting on, and a default `SIGQUIT` would dump the shell's inherited memory to a core file.
const ignored_signals = [_]c_int{
    signalNumber(std.posix.SIG.TSTP),
    signalNumber(std.posix.SIG.TTIN),
    signalNumber(std.posix.SIG.TTOU),
    signalNumber(std.posix.SIG.QUIT),
};

fn isIgnoredSignal(sig: c_int) bool {
    for (ignored_signals) |ignored| {
        if (sig == ignored) return true;
    }
    return false;
}

/// Gives the child its own signal state before any filesystem work: every signal that can be changed gets `SIG_DFL` or, for the job-control stop signals, `SIG_IGN`, so no bash or readline handler runs here, and the inherited mask is replaced with an empty one.
/// `SIGALRM` stays at `SIG_DFL` so `alarm` still terminates the child.
fn resetSignals() void {
    const kill_signal = signalNumber(std.posix.SIG.KILL);
    const stop_signal = signalNumber(std.posix.SIG.STOP);
    const max_signal: c_int = @intCast(std.posix.NSIG - 1);
    var sig: c_int = 1;
    while (sig <= max_signal) : (sig += 1) {
        if (sig == kill_signal or sig == stop_signal) continue;
        const handler: ?SigHandler = if (isIgnoredSignal(sig)) sig_ign else null;
        _ = signal(sig, handler);
    }
    _ = signal(signalNumber(std.posix.SIG.ALRM), null);
    var empty: std.posix.sigset_t = undefined;
    if (sigemptyset(&empty) == 0) _ = sigprocmask(std.posix.SIG.SETMASK, &empty, null);
}

/// Whether `name` is `.` or `..`: an early drop only, since the parent's allowlist rejects both anyway, so a frame it skips is one the listing never holds and the child keeps two frames off the pipe.
fn isDotEntry(name: []const u8) bool {
    return std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
}

/// Writes `name` to `fd` as one frame: the name, a `/` when the entry is a directory, and the NUL `frames.nextName` splits on.
/// A short write is retried and a signal interrupt resumes; any other failure ends the child, because a parent that closed the read end wants it gone.
fn writeFrame(fd: c_int, name: []const u8, is_dir: bool) void {
    if (name.len + 2 > frames.frame_max_bytes) _exit(1);
    var frame: [frames.frame_max_bytes]u8 = undefined;
    @memcpy(frame[0..name.len], name);
    var len = name.len;
    if (is_dir) {
        frame[len] = frames.dir_marker;
        len += 1;
    }
    frame[len] = 0;
    len += 1;
    var off: usize = 0;
    while (off < len) {
        const rc = write(fd, frame[off..].ptr, len - off);
        if (rc < 0 and std.posix.errno(rc) == .INTR) continue;
        if (rc <= 0) _exit(1);
        off += @intCast(rc);
    }
}

/// Lists the directory at `path` onto `write_fd` and ends the process: `0` once the directory is read to its end, non-zero on an open, read or write failure.
pub fn run(write_fd: c_int, path: [*:0]const u8) noreturn {
    // SIGSEGV, SIGABRT and SIGBUS keep their default dispositions, so without a zero core limit a crash would write the shell's inherited memory, environment credentials included, to a core file or a crash reporter.
    std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch _exit(1);
    resetSignals();
    _ = alarm(alarm_seconds);
    const dir_fd = openat(std.posix.AT.FDCWD, path, .{ .DIRECTORY = true, .CLOEXEC = true }, @as(c_int, 0));
    if (dir_fd < 0) _exit(1);
    var scratch: [scratch_bytes]u8 = undefined;
    while (true) {
        const rc = std.os.linux.getdents64(dir_fd, &scratch, scratch.len);
        if (std.os.linux.errno(rc) != .SUCCESS) _exit(1);
        if (rc == 0) break;
        var off: usize = 0;
        while (off < rc) {
            const record = frames.dirent(scratch[off..rc]) orelse _exit(1);
            if (!isDotEntry(record.name)) writeFrame(write_fd, record.name, record.d_type == frames.dt_dir);
            off += record.size;
        }
    }
    _exit(0);
}

var parent_handler_calls: usize = 0;

fn testParentHandler(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    parent_handler_calls += 1;
}

test "the child replaces inherited dispositions and its signal mask before any filesystem work" {
    const custom = std.posix.Sigaction{ .handler = .{ .handler = &testParentHandler }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var previous_usr1: std.posix.Sigaction = undefined;
    var previous_winch: std.posix.Sigaction = undefined;
    std.posix.sigaction(.USR1, &custom, &previous_usr1);
    defer std.posix.sigaction(.USR1, &previous_usr1, null);
    std.posix.sigaction(.WINCH, &custom, &previous_winch);
    defer std.posix.sigaction(.WINCH, &previous_winch, null);
    var blocked = std.posix.sigemptyset();
    std.posix.sigaddset(&blocked, .USR2);
    var saved_mask: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &blocked, &saved_mask);
    defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &saved_mask, null);

    const pid = fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        resetSignals();
        var act: std.posix.Sigaction = undefined;
        std.posix.sigaction(.USR1, null, &act);
        if (act.handler.handler != std.posix.SIG.DFL) std.os.linux.exit(10);
        std.posix.sigaction(.WINCH, null, &act);
        if (act.handler.handler != std.posix.SIG.DFL) std.os.linux.exit(11);
        std.posix.sigaction(.TSTP, null, &act);
        if (act.handler.handler != std.posix.SIG.IGN) std.os.linux.exit(12);
        std.posix.sigaction(.ALRM, null, &act);
        if (act.handler.handler != std.posix.SIG.DFL) std.os.linux.exit(13);
        std.posix.sigaction(.QUIT, null, &act);
        if (act.handler.handler != std.posix.SIG.IGN) std.os.linux.exit(15);
        var mask: std.posix.sigset_t = undefined;
        std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &mask);
        if (std.posix.sigismember(&mask, .USR2)) std.os.linux.exit(14);
        _exit(0);
    }

    var status: c_int = 0;
    while (true) {
        const waited = waitpid(pid, &status, 0);
        if (waited >= 0) break;
        if (std.posix.errno(waited) != .INTR) return error.TestWaitFailed;
    }
    const bits: u32 = @bitCast(status);
    try std.testing.expect(std.posix.W.IFEXITED(bits));
    try std.testing.expect(std.posix.W.EXITSTATUS(bits) == 0);
    try std.testing.expectEqual(@as(usize, 0), parent_handler_calls);
}
