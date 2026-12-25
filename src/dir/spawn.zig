//! The parent's non-blocking relationship with the listing helper: starting it, draining its pipe a read at a time, reaping it without waiting, and abandoning it.
//! No call blocks the parent, so a slow or wedged directory can only delay the ghost, never typing.

const std = @import("std");
const child = @import("child.zig");
const listing = @import("listing.zig");

const picker_child = @import("../testing/picker_child.zig");

/// `int pipe2 (int pipefd[2], int flags)`, returning 0 on success.
extern "c" fn pipe2(fds: *[2]c_int, flags: std.posix.O) c_int;

/// `pid_t fork (void)`: returns the child's pid to the parent, 0 in the child and -1 on failure.
extern "c" fn fork() c_int;

/// `ssize_t read (int fd, void *buf, size_t count)`: returns the byte count, 0 at end of file, or -1 with `errno` set.
extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;

/// `int fcntl (int fd, int cmd, ...)`: sets the read end non-blocking and checks whether a descriptor is still open.
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;

/// `pid_t waitpid (pid_t pid, int *wstatus, int options)`: returns the child's pid, 0 when it has not exited yet, or -1 with `errno` set.
extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;

/// The helper's pid and the read end of the pipe it writes its listing to.
pub const Helper = struct {
    pid: c_int,
    fd: c_int,
};

/// The ways starting a helper can fail: the pipe, the fork or the non-blocking flag on the read end.
pub const StartError = error{ PipeFailed, ForkFailed, NonBlockFailed };

/// What one non-blocking read of the helper's pipe yielded: the bytes it returned, end of stream, or nothing yet.
pub const Drain = union(enum) {
    data: []const u8,
    end,
    would_block,
};

/// The `O_NONBLOCK` bit as `fcntl` takes it.
const nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });

/// Starts a helper that lists `path` onto a pipe with close-on-exec on both ends, so neither the shell's next fork nor the picker's exec inherits a listing descriptor.
/// The read end alone is non-blocking, so the child's writes stay blocking; `SIGCHLD` is deliberately not blocked the way `src/proc/spawn.zig` blocks it, because the helper's exit status carries nothing and bash's own `SIGCHLD` handler reaping it first is harmless.
pub fn start(path: [*:0]const u8) StartError!Helper {
    var fds: [2]c_int = undefined;
    if (pipe2(&fds, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    const pid = fork();
    if (pid < 0) {
        _ = std.posix.system.close(fds[0]);
        _ = std.posix.system.close(fds[1]);
        return error.ForkFailed;
    }
    if (pid == 0) {
        _ = std.posix.system.close(fds[0]);
        child.run(fds[1], path);
    }
    _ = std.posix.system.close(fds[1]);
    const flags = fcntl(fds[0], std.posix.F.GETFL, @as(c_int, 0));
    if (flags < 0 or fcntl(fds[0], std.posix.F.SETFL, flags | nonblock) != 0) {
        _ = std.posix.system.close(fds[0]);
        kill(pid);
        _ = reap(pid);
        return error.NonBlockFailed;
    }
    return .{ .pid = pid, .fd = fds[0] };
}

/// One non-blocking read from the helper's pipe; a failed read that is neither `EINTR` nor `EAGAIN` ends the stream with the bytes already fed, since the parent has nowhere to report it.
pub fn drain(fd: c_int, buf: []u8) Drain {
    std.debug.assert(buf.len > 0);
    while (true) {
        const rc = read(fd, buf.ptr, buf.len);
        if (rc > 0) return .{ .data = buf[0..@intCast(rc)] };
        if (rc == 0) return .end;
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return .would_block,
            else => return .end,
        }
    }
}

/// Whether the helper is gone, waiting with `WNOHANG` only so the prompt never stalls.
/// `ECHILD` is success, because an interactive bash's `SIGCHLD` handler reaps children before this can and there is then nothing left to wait for; only a returned 0 reports the helper still running.
pub fn reap(pid: c_int) bool {
    var status: c_int = 0;
    while (true) {
        const rc = waitpid(pid, &status, std.posix.W.NOHANG);
        if (rc == 0) return false;
        if (rc == pid) return true;
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            else => return true,
        }
    }
}

/// Sends `SIGKILL` to the helper, best effort: the caller kills only a helper `reap` reports still alive, so the pid cannot belong to another process.
pub fn kill(pid: c_int) void {
    std.posix.kill(pid, .KILL) catch {};
}

/// Closes the helper's read end, which makes the child's next write fail so it exits.
pub fn close(fd: c_int) void {
    _ = std.posix.system.close(fd);
}

/// Sleeps `ms` milliseconds, so a test polling a real child waits without spinning.
fn sleepMs(ms: u32) void {
    const req = std.os.linux.timespec{ .sec = 0, .nsec = @as(isize, @intCast(ms)) * 1_000_000 };
    _ = std.os.linux.nanosleep(&req, null);
}

/// The absolute path of `tmp` in a sentinel-terminated buffer the caller owns, so a test can hand it to `start` without leaving the buffer's lifetime to chance.
fn tmpPath(tmp: *std.testing.TmpDir, buf: *[std.Io.Dir.max_path_bytes + 1]u8) ![:0]const u8 {
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    @memcpy(buf[0..root_len], root_buf[0..root_len]);
    buf[root_len] = 0;
    return buf[0..root_len :0];
}

test "the lister frames a directory's names and ends its stream" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "apple", std.Io.Dir.Permissions.fromMode(0o755));
    try tmp.dir.writeFile(io, .{ .sub_path = "banana.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "zebra", .data = "" });
    var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf);

    const helper = try start(path.ptr);
    defer close(helper.fd);

    // Every name arrives as a NUL-terminated frame, a directory with its trailing marker, and the stream ends when the child exits.
    var stream: [1024]u8 = undefined;
    var len: usize = 0;
    var ended = false;
    var polls: usize = 0;
    while (!ended) {
        if (polls >= 4000) return error.TestTimeout;
        if (len == stream.len) return error.TestBufferFull;
        polls += 1;
        switch (drain(helper.fd, stream[len..])) {
            .data => |bytes| len += bytes.len,
            .end => ended = true,
            .would_block => sleepMs(1),
        }
    }

    var at: usize = 0;
    var saw_apple = false;
    var saw_banana = false;
    var saw_zebra = false;
    while (listing.nextName(stream[0..len], &at)) |frame| {
        try std.testing.expect(!std.mem.eql(u8, frame.name, ".") and !std.mem.eql(u8, frame.name, ".."));
        if (std.mem.eql(u8, frame.name, "apple")) {
            saw_apple = true;
            try std.testing.expect(frame.is_dir);
        } else if (std.mem.eql(u8, frame.name, "banana.txt")) {
            saw_banana = true;
            try std.testing.expect(!frame.is_dir);
        } else if (std.mem.eql(u8, frame.name, "zebra")) {
            saw_zebra = true;
            try std.testing.expect(!frame.is_dir);
        } else {
            return error.UnexpectedName;
        }
    }
    try std.testing.expectEqual(len, at);
    try std.testing.expect(saw_apple and saw_banana and saw_zebra);

    var reaped = false;
    polls = 0;
    while (!reaped) {
        if (polls >= 4000) return error.TestTimeout;
        polls += 1;
        reaped = reap(helper.pid);
        if (!reaped) sleepMs(1);
    }
    try std.testing.expect(picker_child.noChildrenLeft());
}

test "a missing directory yields no names and an ended stream" {
    const helper = try start("/nonexistent/directory/for/the/listing/helper");
    defer close(helper.fd);

    var buf: [64]u8 = undefined;
    var len: usize = 0;
    var ended = false;
    var polls: usize = 0;
    while (!ended) {
        if (polls >= 4000) return error.TestTimeout;
        if (len == buf.len) return error.TestBufferFull;
        polls += 1;
        switch (drain(helper.fd, buf[len..])) {
            .data => |bytes| len += bytes.len,
            .end => ended = true,
            .would_block => sleepMs(1),
        }
    }
    try std.testing.expectEqual(@as(usize, 0), len);

    var reaped = false;
    polls = 0;
    while (!reaped) {
        if (polls >= 4000) return error.TestTimeout;
        polls += 1;
        reaped = reap(helper.pid);
        if (!reaped) sleepMs(1);
    }
    try std.testing.expect(picker_child.noChildrenLeft());
}

test "an abandoned helper is reaped and its read end is closed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "apple", .data = "" });
    var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path = try tmpPath(&tmp, &path_buf);

    const helper = try start(path.ptr);
    close(helper.fd);
    kill(helper.pid);

    var reaped = false;
    var polls: usize = 0;
    while (!reaped) {
        if (polls >= 4000) return error.TestTimeout;
        polls += 1;
        reaped = reap(helper.pid);
        if (!reaped) sleepMs(1);
    }
    try std.testing.expectEqual(@as(c_int, -1), fcntl(helper.fd, std.posix.F.GETFD, @as(c_int, 0)));
    try std.testing.expect(picker_child.noChildrenLeft());
}
