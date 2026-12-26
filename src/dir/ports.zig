//! The helper lifecycle the directory cache drives, so the cache's state machine runs in memory with no child forked: `src/dir/spawn.zig` supplies the real operations and `src/testing/fake_helper.zig` the in-memory one.
//! Pure: no I/O, no libc and no bash or readline ABI.

pub const Helper = union(enum) {
    none,
    reading: Pipe,
    /// The read end is closed and the child is not collected yet; its pid stands for the next non-blocking settle, whether that comes from this prompt or, after a bounded poll gave up, from a later one.
    reaping: Reaping,
};

pub const Pipe = struct {
    pid: c_int,
    fd: c_int,
};

pub const Reaping = struct {
    pid: c_int,
};

/// How a collected child ended: `torn` means the bytes the parent read are not the whole listing, which is reported only when the parent reaps the child itself, because a status an interactive bash's `SIGCHLD` handler took first reports `ok` (`reap` in `src/dir/spawn.zig`).
pub const Exit = enum { ok, torn };

pub const Settled = union(enum) {
    collected: Exit,
    /// The helper the cache still has to collect, `.none` when it held no child; a helper whose child has not exited is handed back with its pid.
    uncollected: Helper,
};

/// The ways starting a helper can fail: the pipe and its flags before the fork, and the fork itself.
pub const StartError = error{ PipeFailed, ModeFailed, ForkFailed };

pub const Drain = union(enum) {
    /// Bytes the pipe held; the real adapter never emits an empty slice, and the cache returns from the redisplay on one without settling the helper.
    data: []const u8,
    /// The stream ended; `settle` is what says whether the child exited having written the whole listing.
    end,
    would_block,
    /// A read that failed for no recoverable reason: the bytes already fed are not the whole listing.
    failed,
};

/// The helper's lifecycle: the five operations the cache may do with a helper, `ctx` being whatever the implementation keeps its state in.
pub const Lifecycle = struct {
    /// Null when the implementation keeps no state, as the real fork adapter does.
    ctx: ?*anyopaque,

    /// Starts a helper that lists `path` onto a pipe whose read end is non-blocking, and never fails once the child exists.
    start: *const fn (ctx: ?*anyopaque, path: [*:0]const u8) StartError!Pipe,

    drain: *const fn (ctx: ?*anyopaque, fd: c_int, buf: []u8) Drain,

    /// Ends the cache's use of the helper: closes the read end and reaps the child if it has exited; it never signals and never blocks.
    settle: *const fn (ctx: ?*anyopaque, helper: Helper) Settled,

    /// Gives up on the helper: closes the read end, which ends a child blocked writing to it, and polls briefly for its exit within a bound the adapter tunes; it never signals, so a pid retained after a reap cannot be signalled after the number was reused.
    /// A poll that gives up on a child that has not exited returns `.reaping` with its pid, so the slot stays occupied and a later non-blocking poll collects the child once it exits.
    abandon: *const fn (ctx: ?*anyopaque, helper: Helper) Helper,

    /// Collects the helper's child at the prompt's end: closes the read end and waits for it only within a bounded poll, so a helper wedged in an uninterruptible mount cannot block the prompt's end; a poll that gives up returns `.reaping` with its pid, which a later non-blocking poll collects.
    collect: *const fn (ctx: ?*anyopaque, helper: Helper) Helper,
};
