//! The helper lifecycle the directory cache drives: `src/dir/spawn.zig` supplies the real operations and `src/testing/fake_helper.zig` the in-memory one, so the cache's state machine runs with no child forked.

pub const Helper = union(enum) {
    none,
    reading: Pipe,
    reaping: Reaping,
};

pub const Pipe = struct {
    pid: c_int,
    fd: c_int,
};

pub const Reaping = struct {
    pid: c_int,
};

/// `torn` means the bytes read are not the whole listing, which only a child the parent reaps itself can report: a status an interactive bash's `SIGCHLD` handler took first reports `ok` (`reap` in `src/dir/spawn.zig`).
pub const Exit = enum { ok, torn };

pub const Settled = union(enum) {
    collected: Exit,
    uncollected: Helper,
};

pub const StartError = error{ PipeFailed, ModeFailed, ForkFailed };

pub const Drain = union(enum) {
    /// The real adapter never emits an empty slice.
    data: []const u8,
    end,
    would_block,
    /// A read that failed for no recoverable reason: the key fails and the frames already fed are dropped.
    failed,
};

pub const Lifecycle = struct {
    ctx: ?*anyopaque,

    start: *const fn (ctx: ?*anyopaque, path: [*:0]const u8) StartError!Pipe,

    drain: *const fn (ctx: ?*anyopaque, fd: c_int, buf: []u8) Drain,

    /// Closes the read end and reaps the child if it has exited; never signals and never blocks.
    settle: *const fn (ctx: ?*anyopaque, helper: Helper) Settled,

    /// Closes the read end, which ends a child blocked writing to it, and polls briefly for its exit within a bound the adapter tunes.
    /// It never signals: a pid retained after a reap might name an unrelated child that reused the number once bash reaped the helper. The pid of a child that has not exited comes back so the cache keeps it for a later non-blocking settle.
    abandon: *const fn (ctx: ?*anyopaque, helper: Helper) ?Reaping,

    /// Like `abandon`, with the longer poll a prompt's end can afford, so a helper wedged in an uninterruptible mount cannot block submitting a line.
    collect: *const fn (ctx: ?*anyopaque, helper: Helper) ?Reaping,
};
