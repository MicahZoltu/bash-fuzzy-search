//! An in-memory stand-in for the listing helper `src/dir/spawn.zig` forks: the directory cache is driven through its own port with no child forked and no pipe opened, so its state machine is exercised in memory and answers at the moment the test says.
//! `seedListing` and `seedInFlight` drive a cache through its own API over this fake, so a test seeds a listing without reaching into the cache's representation.

const std = @import("std");
const ports = @import("../dir/ports.zig");
const line_request = @import("line_request.zig");
const Cache = @import("../dir/cache.zig").Cache;

/// What one `drain` of a fake helper hands the cache.
pub const Step = union(enum) {
    /// Bytes of the helper's stream, copied into the caller's buffer, which must hold them all.
    data: []const u8,
    end,
    would_block,
    failed,
};

/// One helper the fake started: the path it lists, the steps its drains answer with, and what the cache did with it.
pub const Started = struct {
    pid: c_int,
    fd: c_int,
    /// The path the cache handed `start`, which aliases the cache's key buffer and lives as long as that key stands.
    path: []const u8,
    /// The steps this helper's drains answer with, and how many of them the cache has taken.
    steps: []const Step = &.{},
    at: usize = 0,
    /// How this helper's child ends, which the settle that collects it reports.
    exit: ports.Exit = .ok,
    settled: bool = false,
    abandoned: bool = false,
    /// Whether the cache collected this helper's child at the prompt's end, which the fake does whatever `alive_collects` still counts.
    collected: bool = false,
};

/// How many helpers one fake records: enough for a test that starts a second helper over an abandoned first.
const max_started = 8;

/// A fake listing helper over plain memory: every operation of the port is recorded in `started` instead of touching a process or a pipe.
pub const FakeHelper = struct {
    /// The steps the next helper a `start` makes answers its drains with; a helper whose steps run out writes nothing more, so an empty list is a helper that never answers.
    steps: []const Step = &.{},
    /// How the children the next `start` makes end, so a test drives a listing a child tore or abandoned partway.
    exit: ports.Exit = .ok,
    /// How many `settle` or `abandon` calls still find the child alive, so a test drives the cache's handling of a child the kernel has not finished collecting: each keeps the helper in the slot as `.reaping` with its pid, and at zero both report it collected as a fake that holds no child does.
    alive_collects: usize = 0,
    /// Whether `collect`'s bounded poll gives up on the child, returning the `.reaping` helper a real poll that timed out does, so a test drives what the cache keeps after the prompt's end while the child it polls for has not exited.
    collect_gives_up: bool = false,
    started: [max_started]Started = undefined,
    count: usize = 0,
    next_pid: c_int = 900,
    next_fd: c_int = 40,

    /// The port the cache drives, which holds a pointer to this fake: the fake must not move once the port has been taken.
    pub fn port(self: *FakeHelper) ports.Lifecycle {
        return .{ .ctx = self, .start = &start, .drain = &drain, .settle = &settle, .abandon = &abandon, .collect = &collect };
    }

    /// The record of the helper a `start` made at `index`, so a test names the one it means.
    pub fn at(self: *const FakeHelper, index: usize) *const Started {
        std.debug.assert(index < self.count);
        return &self.started[index];
    }

    fn fromCtx(ctx: ?*anyopaque) *FakeHelper {
        const ptr = ctx orelse @panic("the fake helper ran with no context");
        return @ptrCast(@alignCast(ptr));
    }

    fn record(self: *FakeHelper, pid: c_int) *Started {
        for (self.started[0..self.count]) |*helper| {
            if (helper.pid == pid) return helper;
        }
        @panic("a helper no fake helper started");
    }

    fn start(ctx: ?*anyopaque, path: [*:0]const u8) ports.StartError!ports.Pipe {
        const self = fromCtx(ctx);
        if (self.count == self.started.len) @panic("the fake helper recorded more helpers than it holds");
        const pipe = ports.Pipe{ .pid = self.next_pid, .fd = self.next_fd };
        self.started[self.count] = .{
            .pid = pipe.pid,
            .fd = pipe.fd,
            .path = std.mem.span(path),
            .steps = self.steps,
            .exit = self.exit,
        };
        self.count += 1;
        self.next_pid += 1;
        self.next_fd += 1;
        return pipe;
    }

    fn drain(ctx: ?*anyopaque, fd: c_int, buf: []u8) ports.Drain {
        const self = fromCtx(ctx);
        for (self.started[0..self.count]) |*helper| {
            if (helper.fd != fd) continue;
            if (helper.at >= helper.steps.len) return .would_block;
            const step = helper.steps[helper.at];
            helper.at += 1;
            return switch (step) {
                .data => |bytes| blk: {
                    std.debug.assert(bytes.len <= buf.len);
                    @memcpy(buf[0..bytes.len], bytes);
                    break :blk .{ .data = buf[0..bytes.len] };
                },
                .end => .end,
                .would_block => .would_block,
                .failed => .failed,
            };
        }
        @panic("a drain of a descriptor no fake helper opened");
    }

    fn settle(ctx: ?*anyopaque, helper: ports.Helper) ports.Settled {
        const self = fromCtx(ctx);
        switch (helper) {
            .none => return .{ .uncollected = .none },
            .reading, .reaping => {},
        }
        const started = self.record(pidOf(helper));
        started.settled = true;
        if (self.alive_collects == 0) return .{ .collected = started.exit };
        self.alive_collects -= 1;
        return .{ .uncollected = .{ .reaping = .{ .pid = started.pid } } };
    }

    fn abandon(ctx: ?*anyopaque, helper: ports.Helper) ports.Helper {
        const self = fromCtx(ctx);
        switch (helper) {
            .none => return .none,
            .reading, .reaping => {},
        }
        const started = self.record(pidOf(helper));
        started.abandoned = true;
        if (self.alive_collects == 0) return .none;
        self.alive_collects -= 1;
        return .{ .reaping = .{ .pid = started.pid } };
    }

    /// A collect waits the child out, so the fake reports it collected however many collects were scripted to find it alive, and ends the count; `collect_gives_up` returns the `.reaping` helper a bounded poll that timed out does.
    fn collect(ctx: ?*anyopaque, helper: ports.Helper) ports.Helper {
        const self = fromCtx(ctx);
        switch (helper) {
            .none => return .none,
            .reading, .reaping => {},
        }
        const started = self.record(pidOf(helper));
        if (self.collect_gives_up) return .{ .reaping = .{ .pid = started.pid } };
        started.collected = true;
        self.alive_collects = 0;
        return .none;
    }
};

/// The pid of a helper the cache handed to one of the fake's operations, which is always one the fake started.
fn pidOf(helper: ports.Helper) c_int {
    return switch (helper) {
        .reading => |pipe| pipe.pid,
        .reaping => |reaping| reaping.pid,
        .none => @panic("a helper operation on a helper the fake never started"),
    };
}

/// Starts a listing for the directory `line` names and drains `stream` to its end, so the cache holds a complete listing for that line with no child forked.
pub fn seedListing(cache: *Cache, fake: *FakeHelper, line: []const u8, stream: []const u8) void {
    const steps: []const Step = if (stream.len == 0) &.{.end} else &.{ .{ .data = stream }, .end };
    seedInFlight(cache, fake, line, steps);
    cache.refresh();
}

/// Starts a listing for the directory `line` names and leaves it in flight, answering the cache's drains with `steps`, so a test decides when the listing answers.
pub fn seedInFlight(cache: *Cache, fake: *FakeHelper, line: []const u8, steps: []const Step) void {
    fake.steps = steps;
    cache.start(line_request.request(line));
}
