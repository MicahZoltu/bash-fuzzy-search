//! The parent's non-blocking relationship with the listing helper: starting it, draining its pipe, settling or abandoning it, and collecting it at the prompt's end.
//! A redisplay blocks only in `abandon`'s bounded poll, and submitting a line blocks in that same poll through `clear` and then in `collect`'s bounded poll when the prompt ends, roughly 14 ms together, so a slow or wedged directory delays only the hint.

const std = @import("std");
const child = @import("child.zig");
const frames = @import("frames.zig");
const ports = @import("ports.zig");

/// `int pipe2 (int pipefd[2], int flags)`, returning 0 on success.
extern "c" fn pipe2(fds: *[2]c_int, flags: std.posix.O) c_int;

extern "c" fn fork() c_int;

extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;

/// `int fcntl (int fd, int cmd, ...)`: clears the non-blocking flag on the child's end of the pipe and checks whether a descriptor is still open.
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;

/// Returns the child's pid, 0 when it has not exited yet under `WNOHANG`, or -1 with `errno` set.
extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;

extern "c" fn sigprocmask(how: c_int, set: ?*const std.posix.sigset_t, oldset: ?*std.posix.sigset_t) c_int;

/// The `O_NONBLOCK` bit as `fcntl` takes it.
const nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });

/// The yields and then the millisecond sleeps `abandon` spends waiting for a child that exits promptly once its read end closes.
const abandon_yields: usize = 8;
const abandon_sleeps: usize = 4;

/// The one-millisecond polls `collect` spends waiting for a child that has not exited yet, about 10ms in all: shorter than one frame at 60Hz, so a helper wedged in an uninterruptible mount cannot stall submitting a line, and long enough to collect a normally exiting helper.
const collect_sleeps: usize = 10;

const Ended = enum {
    running,
    ok,
    torn,
};

/// The real helper lifecycle the cache drives: there is no context to keep, so `ctx` is null and the five trampolines below drop it.
pub const lifecycle: ports.Lifecycle = .{
    .ctx = null,
    .start = &startIn,
    .drain = &drainIn,
    .settle = &settleIn,
    .abandon = &abandonIn,
    .collect = &collectIn,
};

fn startIn(ctx: ?*anyopaque, path: [*:0]const u8) ports.StartError!ports.Pipe {
    _ = ctx;
    return start(path);
}

fn drainIn(ctx: ?*anyopaque, fd: c_int, buf: []u8) ports.Drain {
    _ = ctx;
    return drain(fd, buf);
}

fn settleIn(ctx: ?*anyopaque, helper: ports.Helper) ports.Settled {
    _ = ctx;
    return settle(helper);
}

fn abandonIn(ctx: ?*anyopaque, helper: ports.Helper) ports.Helper {
    _ = ctx;
    return abandon(helper);
}

fn collectIn(ctx: ?*anyopaque, helper: ports.Helper) ports.Helper {
    _ = ctx;
    return collect(helper);
}

/// Starts a helper that lists `path` onto a pipe close-on-exec at both ends, so neither the shell's next fork nor the picker's exec inherits a listing descriptor.
/// Both ends are created non-blocking and the child's write end has the flag cleared before the fork, so the child's writes block and nothing after the fork can fail.
fn start(path: [*:0]const u8) ports.StartError!ports.Pipe {
    var fds: [2]c_int = undefined;
    if (pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true }) != 0) return error.PipeFailed;
    const flags = fcntl(fds[1], std.posix.F.GETFL, @as(c_int, 0));
    if (flags < 0 or fcntl(fds[1], std.posix.F.SETFL, flags & ~nonblock) != 0) {
        _ = std.posix.system.close(fds[0]);
        _ = std.posix.system.close(fds[1]);
        return error.ModeFailed;
    }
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
    return .{ .pid = pid, .fd = fds[0] };
}

/// One non-blocking read from the helper's pipe; a read that fails for no recoverable reason is `failed`, never the end of the stream.
fn drain(fd: c_int, buf: []u8) ports.Drain {
    std.debug.assert(buf.len > 0);
    while (true) {
        const rc = read(fd, buf.ptr, buf.len);
        if (rc > 0) return .{ .data = buf[0..@intCast(rc)] };
        if (rc == 0) return .end;
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return .would_block,
            else => return .failed,
        }
    }
}

/// Ends the parent's use of the helper: closes the read end and reaps the child if it has exited; `.ok` covers both a zero exit and a status already reaped away, as `reap` states below.
/// A `.none` helper has no pid to wait on and is handed back without a wait.
fn settle(helper: ports.Helper) ports.Settled {
    switch (helper) {
        .none => return .{ .uncollected = .none },
        .reading, .reaping => {},
    }
    const pid = pidToCollect(helper);
    return switch (reap(pid)) {
        .running => .{ .uncollected = .{ .reaping = .{ .pid = pid } } },
        .ok => .{ .collected = .ok },
        .torn => .{ .collected = .torn },
    };
}

/// Closes the read end if the helper still holds one and returns the pid of the child left to collect, or 0 when there is no pid to wait on.
fn pidToCollect(helper: ports.Helper) c_int {
    return switch (helper) {
        .none => 0,
        .reading => |pipe| blk: {
            _ = std.posix.system.close(pipe.fd);
            break :blk pipe.pid;
        },
        .reaping => |reaping| reaping.pid,
    };
}

/// The helper a settle leaves: none once the child is collected, and its pid standing otherwise.
fn remaining(settled: ports.Settled) ports.Helper {
    return switch (settled) {
        .collected => .none,
        .uncollected => |helper| helper,
    };
}

/// The pid of the child the parent still has to collect, or 0 when the helper holds none: the one form the poll loop takes.
fn uncollected(helper: ports.Helper) c_int {
    return switch (helper) {
        .reaping => |reaping| reaping.pid,
        .none, .reading => 0,
    };
}

/// Gives up on the helper: closes the read end, which ends a child blocked writing to it, and polls briefly for its exit.
/// It sends no signal: a retained pid might name an unrelated child that reused the number after bash reaped the helper, and the child's own alarm ends any helper the closed pipe does not.
/// A poll that gives up on a child that has not exited returns `.reaping` with its pid, so the slot stays occupied and a later non-blocking poll collects the child once it exits.
fn abandon(helper: ports.Helper) ports.Helper {
    switch (helper) {
        .none => return .none,
        .reading, .reaping => {},
    }
    // Blocking SIGCHLD around the poll keeps an interactive bash's handler from reaping the child before `settle`'s waitpid can see its exit.
    var chld = std.posix.sigemptyset();
    std.posix.sigaddset(&chld, .CHLD);
    var saved_mask: std.posix.sigset_t = undefined;
    const guarded = sigprocmask(std.posix.SIG.BLOCK, &chld, &saved_mask) == 0;
    var left = remaining(settle(helper));
    var polls: usize = 0;
    while (uncollected(left) != 0 and polls < abandon_yields + abandon_sleeps) : (polls += 1) {
        if (polls < abandon_yields) {
            std.Thread.yield() catch {};
        } else {
            sleepMs(1);
        }
        left = remaining(settle(left));
    }
    if (guarded) _ = sigprocmask(std.posix.SIG.SETMASK, &saved_mask, null);
    return left;
}

/// Collects the helper's child: closes the read end and waits for it for at most `collect_sleeps` milliseconds, so a helper wedged in an uninterruptible mount cannot block the prompt's end.
/// A poll that gives up on a child that has not exited returns `.reaping` with its pid, so the prompt's end returns within the bound and a later non-blocking poll collects the child once it exits.
fn collect(helper: ports.Helper) ports.Helper {
    switch (helper) {
        .none => return .none,
        .reading, .reaping => {},
    }
    const pid = pidToCollect(helper);
    var polls: usize = 0;
    while (true) {
        switch (reap(pid)) {
            .running => {
                if (polls >= collect_sleeps) return .{ .reaping = .{ .pid = pid } };
                polls += 1;
                sleepMs(1);
            },
            .ok, .torn => return .none,
        }
    }
}

fn sleepMs(ms: u32) void {
    const req = std.os.linux.timespec{ .sec = 0, .nsec = @as(isize, @intCast(ms)) * 1_000_000 };
    _ = std.os.linux.nanosleep(&req, null);
}

/// Whether the child is gone and how it ended, waiting with `WNOHANG` only so the prompt never stalls.
/// A child the parent reaps itself reports its own exit status, so a non-zero exit is `.torn`, the key it listed is marked failed and no hint is answered for it.
/// `ECHILD` counts as a clean end and is the usual outcome in an interactive bash, whose `SIGCHLD` handler is the first reaper: the status is gone, so `.ok` is reported and the key is marked complete, and a listing the helper tore can then answer with the complete, allowlisted, real entries it managed to send, never a partial or fabricated name, because a frame is NUL-terminated before it is fed and `Candidates.feed` filters every name through the allowlist; that is the README's documented large-directory caveat.
/// One failure therefore settles either way, `.torn` when the parent reaps the child first and `.ok` when the shell does.
fn reap(pid: c_int) Ended {
    var status: c_int = 0;
    while (true) {
        const rc = waitpid(pid, &status, std.posix.W.NOHANG);
        if (rc == 0) return .running;
        if (rc == pid) return if (exitedClean(status)) .ok else .torn;
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            else => return .ok,
        }
    }
}

fn exitedClean(status: c_int) bool {
    const bits: u32 = @bitCast(status);
    return std.posix.W.IFEXITED(bits) and std.posix.W.EXITSTATUS(bits) == 0;
}

const fixture = @import("../testing/real_child.zig");
const picker_child = @import("../testing/picker_child.zig");

fn drainToEnd(fd: c_int, buf: []u8) ![]u8 {
    var len: usize = 0;
    var polls: usize = 0;
    while (true) {
        if (polls >= 4000) return error.TestTimeout;
        if (len == buf.len) return error.TestBufferFull;
        polls += 1;
        switch (drain(fd, buf[len..])) {
            .data => |bytes| len += bytes.len,
            .end => return buf[0..len],
            .would_block => sleepMs(1),
            .failed => return error.TestReadFailed,
        }
    }
}

/// Polls `settle` until the child is collected, asserting its exit is `want`, and fails the test after `budget` polls.
fn settleWithin(helper: ports.Helper, budget: usize, want: ports.Exit) !void {
    var settled = settle(helper);
    var settles: usize = 0;
    while (true) {
        switch (settled) {
            .collected => |exit| {
                try std.testing.expectEqual(want, exit);
                return;
            },
            .uncollected => |left| {
                if (settles >= budget) return error.TestTimeout;
                settles += 1;
                sleepMs(1);
                settled = settle(left);
            },
        }
    }
}

/// Forks a child that sleeps `ms` milliseconds and then exits, so a test holds a live pid that is not a listing helper.
fn startSleeper(ms: u32) !c_int {
    const pid = fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        sleepMs(ms);
        std.os.linux.exit(0);
    }
    return pid;
}

/// Kills and reaps the sleeper a test started, so no child it made outlives the test.
fn killAndReap(pid: c_int) void {
    std.posix.kill(pid, .KILL) catch {};
    var status: c_int = 0;
    while (true) {
        const rc = waitpid(pid, &status, 0);
        if (rc >= 0) break;
        if (std.posix.errno(rc) != .INTR) break;
    }
}

/// Forks a child that exits at once with status 1, so a test holds a pid whose non-zero exit status is still unreaped.
fn startFailingChild() !c_int {
    const pid = fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) std.os.linux.exit(1);
    return pid;
}

test "the helper frames a directory's names and ends its stream" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "apple", std.Io.Dir.Permissions.fromMode(0o755));
    try tmp.dir.writeFile(io, .{ .sub_path = "banana.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "zebra", .data = "" });
    var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path = try fixture.tmpPath(&tmp, &path_buf);

    const helper = try start(path.ptr);

    var stream: [1024]u8 = undefined;
    const bytes = try drainToEnd(helper.fd, &stream);
    const len = bytes.len;

    var at: usize = 0;
    var saw_apple = false;
    var saw_banana = false;
    var saw_zebra = false;
    while (frames.nextName(stream[0..len], &at)) |frame| {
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

    try settleWithin(.{ .reading = helper }, 4000, .ok);
    try std.testing.expectEqual(@as(c_int, -1), fcntl(helper.fd, std.posix.F.GETFD, @as(c_int, 0)));
    try std.testing.expect(picker_child.collected(-1));
}

test "a missing directory yields no names and a helper its parent reaps is torn" {
    const helper = try start("/nonexistent/directory/for/the/listing/helper");

    var buf: [64]u8 = undefined;
    const bytes = try drainToEnd(helper.fd, &buf);
    try std.testing.expectEqual(@as(usize, 0), bytes.len);

    try settleWithin(.{ .reading = helper }, 4000, .torn);
    try std.testing.expect(picker_child.collected(-1));
}

test "a child whose status was already collected reaps as ok whatever its exit was" {
    const pid = try startFailingChild();
    var status: c_int = 0;
    while (true) {
        const rc = waitpid(pid, &status, 0);
        if (rc == pid) break;
        if (std.posix.errno(rc) != .INTR) return error.TestWaitFailed;
    }
    try std.testing.expect(!exitedClean(status));

    // The status is gone here as it is when an interactive bash's `SIGCHLD` handler reaps the helper first.
    try std.testing.expectEqual(Ended.ok, reap(pid));
    try fixture.expectNoChildren();
}

test "an abandoned helper ends without a signal and leaves no child to collect" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "apple", .data = "" });
    var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path = try fixture.tmpPath(&tmp, &path_buf);

    const helper = try start(path.ptr);
    var left = abandon(.{ .reading = helper });

    try std.testing.expectEqual(@as(c_int, -1), fcntl(helper.fd, std.posix.F.GETFD, @as(c_int, 0)));
    var polls: usize = 0;
    while (left != .none) {
        if (polls >= 4000) return error.TestTimeout;
        polls += 1;
        sleepMs(1);
        left = remaining(settle(left));
    }
    try std.testing.expect(picker_child.collected(helper.pid));
    try fixture.expectNoChildren();
}

test "abandoning a retained pid keeps it for a later poll without signalling the child that holds its number" {
    const pid = try startSleeper(500);
    defer killAndReap(pid);

    const left = abandon(.{ .reaping = .{ .pid = pid } });

    try std.testing.expectEqual(ports.Helper{ .reaping = .{ .pid = pid } }, left);
    var status: c_int = 0;
    try std.testing.expectEqual(@as(c_int, 0), waitpid(pid, &status, std.posix.W.NOHANG));
    killAndReap(pid);
    try fixture.expectNoChildren();
}

test "abandoning a helper hands the process back the SIGCHLD mask it found" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "apple", .data = "" });
    var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path = try fixture.tmpPath(&tmp, &path_buf);

    var chld = std.posix.sigemptyset();
    std.posix.sigaddset(&chld, .CHLD);
    var before: std.posix.sigset_t = undefined;
    var after: std.posix.sigset_t = undefined;
    for ([_]bool{ false, true }) |hold_blocked| {
        if (hold_blocked) _ = sigprocmask(std.posix.SIG.BLOCK, &chld, null);
        _ = sigprocmask(std.posix.SIG.BLOCK, null, &before);
        _ = abandon(.{ .reading = try start(path.ptr) });
        _ = sigprocmask(std.posix.SIG.BLOCK, null, &after);
        if (hold_blocked) _ = sigprocmask(std.posix.SIG.UNBLOCK, &chld, null);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&after));
    }
}

test "collecting a helper waits for its child and leaves none to collect" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "apple", .data = "" });
    var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path = try fixture.tmpPath(&tmp, &path_buf);

    const helper = try start(path.ptr);
    var left = collect(.{ .reading = helper });
    var polls: usize = 0;
    while (left != .none) {
        if (polls >= 100) return error.TestTimeout;
        polls += 1;
        left = collect(left);
    }
    try std.testing.expectEqual(ports.Helper.none, left);
    try std.testing.expect(picker_child.collected(helper.pid));
    try std.testing.expect(picker_child.collected(-1));
}

test "collecting a retained pid gives up on a child that has not exited rather than blocking" {
    const pid = try startSleeper(500);
    defer killAndReap(pid);

    const left = collect(.{ .reaping = .{ .pid = pid } });

    try std.testing.expectEqual(ports.Helper{ .reaping = .{ .pid = pid } }, left);
    var status: c_int = 0;
    try std.testing.expectEqual(@as(c_int, 0), waitpid(pid, &status, std.posix.W.NOHANG));
    killAndReap(pid);
    try fixture.expectNoChildren();
}

test "a read that fails for no recoverable reason is reported as a failure rather than as the end of the stream" {
    var buf: [64]u8 = undefined;

    // A descriptor that is not open fails every read with `EBADF`.
    try std.testing.expectEqual(ports.Drain.failed, drain(-1, &buf));
}
