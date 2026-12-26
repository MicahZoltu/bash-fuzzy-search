const std = @import("std");
const ports = @import("../dir/ports.zig");
const line_request = @import("line_request.zig");
const Cache = @import("../dir/cache.zig").Cache;

pub const Step = union(enum) {
    data: []const u8,
    end,
    would_block,
    failed,
};

pub const Started = struct {
    pid: c_int,
    fd: c_int,
    path: []const u8,
    steps: []const Step = &.{},
    at: usize = 0,
    exit: ports.Exit = .ok,
    settled: bool = false,
    abandoned: bool = false,
    collected: bool = false,
};

const max_started = 8;

pub const FakeHelper = struct {
    steps: []const Step = &.{},
    exit: ports.Exit = .ok,
    /// How many `settle` or `abandon` calls still find the child alive: each keeps the helper `.reaping` with its pid, and at zero both report it collected as a fake that holds no child does.
    alive_collects: usize = 0,
    /// Whether `collect`'s bounded poll gives up on the child, returning the pid a real poll that timed out returns.
    collect_gives_up: bool = false,
    started: [max_started]Started = undefined,
    count: usize = 0,
    next_pid: c_int = 900,
    next_fd: c_int = 40,

    pub fn port(self: *FakeHelper) ports.Lifecycle {
        return .{ .ctx = self, .start = &start, .drain = &drain, .settle = &settle, .abandon = &abandon, .collect = &collect };
    }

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

    fn abandon(ctx: ?*anyopaque, helper: ports.Helper) ?ports.Reaping {
        const self = fromCtx(ctx);
        switch (helper) {
            .none => return null,
            .reading, .reaping => {},
        }
        const started = self.record(pidOf(helper));
        started.abandoned = true;
        if (self.alive_collects == 0) return null;
        self.alive_collects -= 1;
        return .{ .pid = started.pid };
    }

    /// A collect waits the child out, so the fake reports it collected however many collects were scripted to find it alive, and ends the count; `collect_gives_up` returns the pid a bounded poll that timed out does.
    fn collect(ctx: ?*anyopaque, helper: ports.Helper) ?ports.Reaping {
        const self = fromCtx(ctx);
        switch (helper) {
            .none => return null,
            .reading, .reaping => {},
        }
        const started = self.record(pidOf(helper));
        if (self.collect_gives_up) return .{ .pid = started.pid };
        started.collected = true;
        self.alive_collects = 0;
        return null;
    }
};

fn pidOf(helper: ports.Helper) c_int {
    return switch (helper) {
        .reading => |pipe| pipe.pid,
        .reaping => |reaping| reaping.pid,
        .none => @panic("a helper operation on a helper the fake never started"),
    };
}

pub fn seedListing(cache: *Cache, fake: *FakeHelper, line: []const u8, stream: []const u8, now: u64) void {
    const steps: []const Step = if (stream.len == 0) &.{.end} else &.{ .{ .data = stream }, .end };
    seedInFlight(cache, fake, line, steps, now);
    cache.refresh();
}

pub fn seedInFlight(cache: *Cache, fake: *FakeHelper, line: []const u8, steps: []const Step, now: u64) void {
    fake.steps = steps;
    cache.start(line_request.request(line), now);
}
