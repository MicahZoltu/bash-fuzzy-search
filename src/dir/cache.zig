//! One directory listing a prompt holds: a slot keyed by the directory the helper opens, and the helper building it.

const std = @import("std");
const candidates = @import("../hint/candidates.zig");
const frames = @import("../hint/frames.zig");
const line_policy = @import("../hint/line_policy.zig");
const ports = @import("ports.zig");

const candidate_bytes = 2048;

const key_bytes = candidate_bytes;

const read_bytes = 1024;

/// The bytes one redisplay drains from an in-flight helper before leaving the rest for the next redisplay, so a large directory cannot stall a keystroke.
const drain_budget_bytes = 16 * 1024;

/// The most the give-up redisplay reads from the listing it abandons: the budget itself bounds the read whatever the child still writes or the pipe still holds, and it exceeds the store's byte budget so the drain can reach a store's worth of names in one go.
const give_up_drain_bytes = 64 * 1024;

/// How long a listing may go unanswered before the hint gives up on it: longer than the child's own 2 s alarm, so a directory slower than the alarm answers only from the frames the child emitted before the kill.
const give_up_ns: u64 = 3 * std.time.ns_per_s;

/// How many abandoned children the cache tracks at once before it drops the oldest; bash's `SIGCHLD` handler reaps a child the cache has forgotten.
const retained_max = 4;

fn giveUp(elapsed_ns: u64) bool {
    return elapsed_ns >= give_up_ns;
}

pub const Query = union(enum) {
    /// A redisplay that may start a listing and gives up on one that has waited too long; `now` is this redisplay's monotonic reading.
    launching: u64,
    read_only,
};

pub const Answer = union(enum) {
    line: [:0]const u8,
    waiting,
    none,
    /// The cache holds no listing for this key, which is the one answer a caller may start a helper for.
    unlisted,
};

/// `listed` answers from the complete frames received, however early the stream ended (the child cut off mid-frame, or the redisplay giving up on the listing); `failed` answers nothing.
const Listing = enum { in_flight, listed, failed };

/// How a drain of the helper's pipe ended: the stream reached its end and the helper was settled, the drain stopped with the stream unfinished, or a read failed.
const Drained = enum { ended, stopped, failed };

const Held = struct {
    len: usize,
    state: Listing,
};

const Slot = union(enum) {
    empty,
    held: Held,
};

pub const Cache = struct {
    lifecycle: ports.Lifecycle,
    candidates: candidates.Candidates = .{},
    key: [key_bytes:0]u8 = @splat(0),
    slot: Slot = .empty,
    /// The helper building the slot's listing, or reaping its child once the stream has ended.
    helper: ports.Helper = .none,
    /// The monotonic reading the helper in flight was started at.
    requested: u64 = 0,
    /// Children this cache abandoned before they exited: they never delay a later helper and `refresh` reaps the ones that have gone.
    retained: [retained_max]c_int = undefined,
    retained_len: usize = 0,
    pending: [frames.frame_max_bytes]u8 = undefined,
    pending_len: usize = 0,
    scratch: [read_bytes]u8 = undefined,
    candidate_buf: [candidate_bytes:0]u8 = undefined,

    /// The candidate aliases `candidate_buf` until the next answer or `clear`.
    pub fn answer(self: *Cache, wanted: line_policy.Wanted, query: Query) Answer {
        const req = wanted.req;
        if (!req.keyFits(key_bytes)) return .none;
        const held = switch (self.slot) {
            .empty => return .unlisted,
            .held => |held| held,
        };
        if (!req.keyIs(self.key[0..held.len])) return .unlisted;
        return switch (held.state) {
            .failed => .none,
            .in_flight => self.pendingAnswer(wanted, query),
            .listed => self.listedAnswer(wanted),
        };
    }

    fn pendingAnswer(self: *Cache, wanted: line_policy.Wanted, query: Query) Answer {
        switch (query) {
            .read_only => return .waiting,
            .launching => |now| if (!giveUp(now -| self.requested)) return .waiting,
        }
        self.drainGiveUp();
        self.abandon();
        self.pending_len = 0;
        self.mark(.listed);
        return self.listedAnswer(wanted);
    }

    /// Takes the frames the helper already wrote before the listing is abandoned, so a directory the store can hold is not cut at one redisplay's budget; a read that fails here settles the key as the deadline does, from the frames received.
    fn drainGiveUp(self: *Cache) void {
        switch (self.helper) {
            .reading => |pipe| _ = self.pull(pipe, give_up_drain_bytes),
            .none, .reaping => {},
        }
    }

    fn listedAnswer(self: *Cache, wanted: line_policy.Wanted) Answer {
        const frame = self.candidates.select(wanted.req) orelse return .none;
        const candidate = candidates.assemble(&self.candidate_buf, wanted, frame) orelse return .none;
        return .{ .line = candidate };
    }

    /// Takes whatever the helper has ready and settles it once the stream ends.
    pub fn refresh(self: *Cache) void {
        self.sweepRetained();
        const reading = switch (self.helper) {
            .none => return,
            // A helper whose read end is closed has nothing left to give but its exit status, so it is settled whatever the slot holds, including a key that was given up on or wiped.
            .reaping => return self.settleHelper(),
            .reading => |pipe| pipe,
        };
        const held = switch (self.slot) {
            .empty => return,
            .held => |held| held,
        };
        if (held.state != .in_flight) return;
        switch (self.pull(reading, drain_budget_bytes)) {
            .failed => {
                self.abandon();
                self.mark(.failed);
            },
            .ended, .stopped => {},
        }
    }

    /// Reads up to `budget` bytes from the helper's pipe and feeds every complete frame, settling the helper when the stream ends.
    fn pull(self: *Cache, pipe: ports.Pipe, budget: usize) Drained {
        var left = budget;
        while (left > 0) {
            switch (self.lifecycle.drain(self.lifecycle.ctx, pipe.fd, &self.scratch)) {
                .data => |bytes| {
                    if (bytes.len == 0) return .stopped;
                    left -|= bytes.len;
                    self.feed(bytes);
                },
                .end => {
                    self.settleHelper();
                    return .ended;
                },
                .would_block => return .stopped,
                .failed => return .failed,
            }
        }
        return .stopped;
    }

    fn settleHelper(self: *Cache) void {
        switch (self.lifecycle.settle(self.lifecycle.ctx, self.helper)) {
            .collected => |exit| {
                self.helper = .none;
                self.pending_len = 0;
                // Both exits settle the key: a torn stream's complete frames are names the child framed and the allowlist filtered, a partial trailing frame is dropped with the ended stream, and a listing with no complete frame answers nothing.
                self.mark(switch (exit) {
                    .ok, .torn => .listed,
                });
            },
            .uncollected => |helper| self.helper = helper,
        }
    }

    /// An earlier helper whose child never exits does not stop this one: its pid is retained and reaped later.
    pub fn start(self: *Cache, req: line_policy.Request, now: u64) void {
        self.abandon();
        self.candidates.wipe();
        self.pending_len = 0;
        self.requested = now;
        const key = req.keyWrite(&self.key) orelse {
            self.slot = .empty;
            return;
        };
        self.slot = .{ .held = .{ .len = key.len, .state = .in_flight } };
        const pipe = self.lifecycle.start(self.lifecycle.ctx, key.ptr) catch {
            self.mark(.failed);
            return;
        };
        self.helper = .{ .reading = pipe };
    }

    pub fn clear(self: *Cache) void {
        self.abandon();
        self.candidates.wipe();
        std.crypto.secureZero(u8, &self.key);
        std.crypto.secureZero(u8, &self.pending);
        std.crypto.secureZero(u8, &self.scratch);
        std.crypto.secureZero(u8, &self.candidate_buf);
        self.slot = .empty;
        self.pending_len = 0;
        self.requested = 0;
    }

    /// Ends the prompt: collects the helper within the bounded poll so a child that exited is reaped and one that did not is retained for a later redisplay, then clears the listing and its buffers.
    pub fn close(self: *Cache) void {
        switch (self.helper) {
            .none => {},
            .reading, .reaping => {
                const left = self.lifecycle.collect(self.lifecycle.ctx, self.helper);
                self.helper = .none;
                if (left) |reaping| self.retain(reaping.pid);
            },
        }
        self.clear();
    }

    fn mark(self: *Cache, state: Listing) void {
        switch (self.slot) {
            .empty => {},
            .held => |*held| if (held.state == .in_flight) {
                held.state = state;
            },
        }
    }

    /// A fragment that fills the whole buffer is no frame the child can write, so it is dropped rather than allowed to grow.
    fn feed(self: *Cache, bytes: []const u8) void {
        var off: usize = 0;
        while (off < bytes.len) {
            if (self.pending_len == self.pending.len) self.pending_len = 0;
            const space = self.pending.len - self.pending_len;
            const take = @min(bytes.len - off, space);
            @memcpy(self.pending[self.pending_len..][0..take], bytes[off..][0..take]);
            self.pending_len += take;
            off += take;
            var at: usize = 0;
            while (frames.nextName(self.pending[0..self.pending_len], &at)) |frame| {
                self.candidates.feed(frame);
            }
            if (at > 0) {
                const rest = self.pending_len - at;
                std.mem.copyForwards(u8, self.pending[0..rest], self.pending[at..self.pending_len]);
                self.pending_len = rest;
            }
        }
    }

    fn abandon(self: *Cache) void {
        switch (self.helper) {
            .none => return,
            .reading, .reaping => {},
        }
        const left = self.lifecycle.abandon(self.lifecycle.ctx, self.helper);
        self.helper = .none;
        if (left) |reaping| self.retain(reaping.pid);
    }

    fn retain(self: *Cache, pid: c_int) void {
        if (self.retained_len == self.retained.len) {
            std.mem.copyForwards(c_int, self.retained[0 .. self.retained.len - 1], self.retained[1..self.retained.len]);
            self.retained_len -= 1;
        }
        self.retained[self.retained_len] = pid;
        self.retained_len += 1;
    }

    /// Reaps the retained children that have exited, without blocking and without signalling; one bash has already reaped reports ECHILD and is dropped here too.
    fn sweepRetained(self: *Cache) void {
        var i: usize = 0;
        while (i < self.retained_len) {
            switch (self.lifecycle.settle(self.lifecycle.ctx, .{ .reaping = .{ .pid = self.retained[i] } })) {
                .collected => {
                    const tail = self.retained_len - i - 1;
                    std.mem.copyForwards(c_int, self.retained[i..][0..tail], self.retained[i + 1 ..][0..tail]);
                    self.retained_len -= 1;
                },
                .uncollected => i += 1,
            }
        }
    }
};

const fake_helper = @import("../testing/fake_helper.zig");
const line_request = @import("../testing/line_request.zig");
const fixture = @import("../testing/real_child.zig");
const picker_child = @import("../testing/picker_child.zig");
const dir_spawn = @import("spawn.zig");

const launching = Query{ .launching = 0 };

test "a complete listing answers every prefix of its key without a second helper" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedListing(&cache, &fake, "cd a", "aardvark.txt\x00apple/\x00banana/\x00", 0);

    const first = cache.answer(line_request.expectWanted("cd a"), launching);
    try std.testing.expectEqualStrings("cd apple/", first.line);
    const second = cache.answer(line_request.expectWanted("cd ap"), launching);
    try std.testing.expectEqualStrings("cd apple/", second.line);
    try std.testing.expectEqual(@as(usize, 1), fake.count);
    try std.testing.expectEqualStrings(".", fake.at(0).path);
    try std.testing.expect(fake.at(0).settled);

    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd zzz"), launching));
    try std.testing.expectEqual(Answer.unlisted, cache.answer(line_request.expectWanted("cd src/ma"), launching));
    try std.testing.expectEqualStrings("ls apple/", cache.answer(line_request.expectWanted("ls a"), launching).line);
}

test "a key the buffer cannot hold answers nothing and starts no helper" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    var long_dir: [key_bytes]u8 = @splat('a');
    const req = line_policy.Request{ .kind = .ls, .typed_dir = &long_dir, .typed_name = "", .read_prefix = "", .read_dir = &long_dir };

    try std.testing.expectEqual(Answer.none, cache.answer(.{ .line = "ls ", .req = req }, launching));
    cache.start(req, 0);
    try std.testing.expectEqual(@as(usize, 0), fake.count);
    try std.testing.expectEqual(Answer.none, cache.answer(.{ .line = "ls ", .req = req }, launching));
    try std.testing.expectEqual(Answer.unlisted, cache.answer(line_request.expectWanted("ls "), launching));
}

test "a directory too long to assemble into a candidate starts no helper" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    var long_dir: [candidate_bytes]u8 = @splat('a');
    var line_buf: [3 + candidate_bytes]u8 = undefined;
    @memcpy(line_buf[0..3], "ls ");
    @memcpy(line_buf[3..], &long_dir);
    const typed_dir = line_buf[3..];
    const wanted = line_policy.Wanted{ .line = &line_buf, .req = .{ .kind = .ls, .typed_dir = typed_dir, .typed_name = "", .read_prefix = "", .read_dir = typed_dir } };

    try std.testing.expect(candidates.assemble(&cache.candidate_buf, wanted, .{ .name = "x", .is_dir = false }) == null);
    cache.start(wanted.req, 0);
    try std.testing.expectEqual(@as(usize, 0), fake.count);
    try std.testing.expectEqual(Answer.none, cache.answer(wanted, launching));
}

test "the helper's stream is drained without blocking and the helper collected at its end" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "apple", std.Io.Dir.Permissions.fromMode(0o755));
    try tmp.dir.writeFile(io, .{ .sub_path = "banana.txt", .data = "" });
    var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path = try fixture.tmpPath(&tmp, &path_buf);
    var line_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const line = try std.fmt.bufPrint(&line_buf, "ls {s}/", .{path});
    var typed_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const typed = try std.fmt.bufPrint(&typed_buf, "ls {s}/a", .{path});

    var cache: Cache = .{ .lifecycle = dir_spawn.lifecycle };
    cache.start(line_request.request(line), 0);
    try std.testing.expect(cache.helper != .none);

    var polls: usize = 0;
    while (true) {
        if (polls >= 2000) return error.TestTimeout;
        polls += 1;
        cache.refresh();
        switch (cache.answer(line_request.expectWanted(typed), launching)) {
            .line => |candidate| {
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(typed_buf[0..], "ls {s}/apple/", .{path}), candidate);
                break;
            },
            .waiting, .none, .unlisted => fixture.sleepMs(1),
        }
    }
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try fixture.expectNoChildren();
    cache.clear();
}

test "a torn stream answers from the complete frames it received and drops the partial trailing one" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake.exit = .torn;
    fake_helper.seedListing(&cache, &fake, "cd ", "aardvark.txt\x00apple/\x00ban", 0);

    try std.testing.expectEqualStrings("cd apple/", cache.answer(line_request.expectWanted("cd ap"), launching).line);
    try std.testing.expectEqualStrings("ls aardvark.txt", cache.answer(line_request.expectWanted("ls aa"), launching).line);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd ban"), launching));
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("ls b"), launching));
    try std.testing.expectEqual(@as(usize, 1), fake.count);
    try std.testing.expect(fake.at(0).settled);
}

test "a torn stream with no complete frame answers nothing" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake.exit = .torn;
    fake_helper.seedListing(&cache, &fake, "cd ", "apple", 0);

    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd a"), launching));
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd "), launching));
    try std.testing.expectEqual(@as(usize, 1), fake.count);
    try std.testing.expect(fake.at(0).settled);
}

test "a listing whose child is not collected yet stays in flight until its end is known" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake.alive_collects = 1;
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{ .{ .data = "apple/\x00" }, .end }, 0);

    cache.refresh();
    try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd a"), .read_only));
    try std.testing.expectEqual(ports.Helper{ .reaping = .{ .pid = fake.at(0).pid } }, cache.helper);

    cache.refresh();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expectEqualStrings("cd apple/", cache.answer(line_request.expectWanted("cd a"), launching).line);
    cache.clear();
}

test "a directory the helper cannot open answers nothing when its parent reaps the child itself" {
    const line = "cd /nonexistent/directory/for/the/listing/helper/";

    var cache: Cache = .{ .lifecycle = dir_spawn.lifecycle };
    cache.start(line_request.request(line), 0);
    var polls: usize = 0;
    while (cache.helper != .none) {
        if (polls >= 4000) return error.TestTimeout;
        polls += 1;
        cache.refresh();
        fixture.sleepMs(1);
    }

    const held = switch (cache.slot) {
        .empty => return error.ExpectedKey,
        .held => |held| held,
    };
    try std.testing.expectEqual(Listing.listed, held.state);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted(line), launching));
    try fixture.expectNoChildren();
}

test "the give-up deadline is elapsed time from the request, not a count of redisplays" {
    try std.testing.expect(!giveUp(0));
    try std.testing.expect(!giveUp(give_up_ns - 1));
    try std.testing.expect(giveUp(give_up_ns));
    try std.testing.expect(giveUp(give_up_ns * 4));

    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    const started: u64 = 7 * std.time.ns_per_s;
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{.would_block}, started);
    cache.refresh();

    for (0..200) |i| {
        const now = started + i * std.time.ns_per_ms;
        try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd "), .{ .launching = now }));
        try std.testing.expectEqual(ports.Helper{ .reading = .{ .pid = fake.at(0).pid, .fd = fake.at(0).fd } }, cache.helper);
        try std.testing.expect(!fake.at(0).abandoned);
    }

    const late = Query{ .launching = started + give_up_ns };
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd "), late));
    try std.testing.expect(fake.at(0).abandoned);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd "), late));
}

test "a listing the redisplay gives up on answers from the frames it received" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{ .{ .data = "apple/\x00plan" }, .would_block }, 0);
    cache.refresh();

    try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd a"), .{ .launching = give_up_ns - 1 }));
    try std.testing.expectEqualStrings("cd apple/", cache.answer(line_request.expectWanted("cd a"), .{ .launching = give_up_ns }).line);
    try std.testing.expect(fake.at(0).abandoned);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd pl"), .{ .launching = give_up_ns }));
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd pl"), launching));
}

test "a transition on a slot that is not in flight changes nothing" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };

    cache.mark(.failed);
    try std.testing.expectEqual(Answer.unlisted, cache.answer(line_request.expectWanted("cd "), launching));

    fake_helper.seedListing(&cache, &fake, "cd a", "apple/\x00", 0);
    for (0..8) |ms| {
        try std.testing.expectEqualStrings("cd apple/", cache.answer(line_request.expectWanted("cd a"), .{ .launching = ms * std.time.ns_per_ms }).line);
    }
}

test "a request for another directory abandons the helper in flight and starts one for its key" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd apple/", &.{.would_block}, 0);

    cache.start(line_request.request("cd beta/"), 0);
    try std.testing.expect(fake.at(0).abandoned);
    try std.testing.expectEqual(@as(usize, 2), fake.count);
    try std.testing.expectEqualStrings("beta/", fake.at(1).path);
    try std.testing.expectEqual(ports.Helper{ .reading = .{ .pid = fake.at(1).pid, .fd = fake.at(1).fd } }, cache.helper);
    try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd beta/ap"), .read_only));

    cache.clear();
    try std.testing.expect(fake.at(1).abandoned);
    try std.testing.expectEqual(Answer.unlisted, cache.answer(line_request.expectWanted("cd beta/ap"), launching));
}

test "a read that fails leaves the key failed rather than a listing completed on a partial stream" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{ .{ .data = "apple/\x00" }, .failed }, 0);

    cache.refresh();
    try std.testing.expect(fake.at(0).abandoned);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd "), launching));
}

test "an abandoned child that has not exited is retained and does not block the next helper" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd apple/", &.{.would_block}, 0);
    fake.alive_collects = 1;

    cache.clear();
    try std.testing.expect(fake.at(0).abandoned);
    try std.testing.expectEqual(@as(usize, 1), cache.retained_len);
    try std.testing.expectEqual(fake.at(0).pid, cache.retained[0]);

    cache.start(line_request.request("cd beta/"), 0);
    try std.testing.expectEqual(@as(usize, 2), fake.count);
    try std.testing.expectEqualStrings("beta/", fake.at(1).path);
    try std.testing.expectEqual(ports.Helper{ .reading = .{ .pid = fake.at(1).pid, .fd = fake.at(1).fd } }, cache.helper);
    try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd beta/ap"), .read_only));

    cache.refresh();
    try std.testing.expectEqual(@as(usize, 0), cache.retained_len);
    try std.testing.expect(fake.at(0).settled);
    cache.clear();
}

test "the retained pids stay bounded and the oldest is dropped" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake.alive_collects = 100;

    for (0..retained_max + 2) |_| {
        fake_helper.seedInFlight(&cache, &fake, "cd x/", &.{.would_block}, 0);
    }

    try std.testing.expectEqual(retained_max + 2, fake.count);
    try std.testing.expectEqual(@as(usize, retained_max), cache.retained_len);
    for (0..retained_max) |i| {
        try std.testing.expectEqual(fake.at(i + 1).pid, cache.retained[i]);
    }
    try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd x/a"), .read_only));
    cache.clear();
}

test "the prompt's end collects a helper whose child exits within the bounded poll" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{.would_block}, 0);

    cache.close();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expect(fake.at(0).collected);
    try std.testing.expectEqual(@as(usize, 0), cache.retained_len);
}

test "the prompt's end keeps a helper whose child has not exited for a later poll" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{.would_block}, 0);
    fake.collect_gives_up = true;
    fake.alive_collects = 1;

    cache.close();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expect(!fake.at(0).collected);
    try std.testing.expectEqual(@as(usize, 1), cache.retained_len);
    try std.testing.expectEqual(fake.at(0).pid, cache.retained[0]);

    cache.refresh();
    try std.testing.expectEqual(@as(usize, 1), cache.retained_len);
    cache.refresh();
    try std.testing.expectEqual(@as(usize, 0), cache.retained_len);
    try std.testing.expect(fake.at(0).settled);
    cache.start(line_request.request("cd beta/"), 0);
    try std.testing.expectEqual(@as(usize, 2), fake.count);
}

test "an abandoned real helper is collected before the prompt ends" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var name_buf: [16]u8 = undefined;
    for (0..512) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "entry{d:0>4}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path = try fixture.tmpPath(&tmp, &path_buf);
    var line_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const line = try std.fmt.bufPrint(&line_buf, "cd {s}/", .{path});

    var cache: Cache = .{ .lifecycle = dir_spawn.lifecycle };
    cache.start(line_request.request(line), 0);
    const started = switch (cache.helper) {
        .reading => |pipe| pipe,
        else => return error.ExpectedListing,
    };
    try std.testing.expect(started.pid > 0);
    cache.clear();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expectEqual(@as(usize, 0), cache.retained_len);
    try std.testing.expect(picker_child.collected(started.pid));
    try fixture.expectNoChildren();
}

test "the teardown of a real helper leaves no child behind" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "apple", .data = "" });
    var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path = try fixture.tmpPath(&tmp, &path_buf);
    var line_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const line = try std.fmt.bufPrint(&line_buf, "cd {s}/", .{path});

    var cache: Cache = .{ .lifecycle = dir_spawn.lifecycle };
    cache.start(line_request.request(line), 0);
    const started = switch (cache.helper) {
        .reading => |pipe| pipe,
        else => return error.ExpectedListing,
    };
    try std.testing.expect(started.pid > 0);
    cache.close();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expectEqual(@as(usize, 0), cache.retained_len);
    try std.testing.expect(picker_child.collected(started.pid));
    try fixture.expectNoChildren();
}

test "an empty drain answer ends the redisplay instead of spinning" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{ .{ .data = "" }, .end }, 0);

    cache.refresh();
    try std.testing.expectEqual(ports.Helper{ .reading = .{ .pid = fake.at(0).pid, .fd = fake.at(0).fd } }, cache.helper);
    try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd a"), .read_only));
    try std.testing.expect(!fake.at(0).settled);

    cache.refresh();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expect(fake.at(0).settled);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd a"), launching));
    cache.clear();
}

test "a listing filling the byte budget is drained in a bounded number of redisplays" {
    // 128 names of 255 bytes fill the 32 KiB listing budget; the 129th, a `b` name, is over it.
    const name_len = 255;
    const kept_entries = 128;
    var stream: [(kept_entries + 1) * (name_len + 2)]u8 = undefined;
    var at: usize = 0;
    for (0..kept_entries + 1) |i| {
        const byte: u8 = if (i == kept_entries) 'b' else 'a';
        @memset(stream[at..][0..name_len], byte);
        at += name_len;
        stream[at] = '/';
        at += 1;
        stream[at] = 0;
        at += 1;
    }

    var steps: [40]fake_helper.Step = undefined;
    var step_count: usize = 0;
    var off: usize = 0;
    while (off < stream.len) {
        const take = @min(read_bytes, stream.len - off);
        steps[step_count] = .{ .data = stream[off..][0..take] };
        step_count += 1;
        off += take;
    }
    steps[step_count] = .end;

    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "ls ", steps[0 .. step_count + 1], 0);

    const bound = (stream.len + drain_budget_bytes - 1) / drain_budget_bytes + 1;
    var redisplays: usize = 0;
    while (cache.helper != .none) {
        if (redisplays >= bound) return error.TestTimeout;
        redisplays += 1;
        cache.refresh();
    }
    try std.testing.expectEqual(@as(usize, kept_entries), cache.candidates.count);
    const line = cache.answer(line_request.expectWanted("ls a"), launching).line;
    try std.testing.expectEqual(@as(usize, 3 + name_len + 1), line.len);
    for (line[3..][0..name_len]) |byte| try std.testing.expectEqual(@as(u8, 'a'), byte);
    try std.testing.expectEqual(@as(u8, '/'), line[line.len - 1]);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("ls b"), launching));
    cache.clear();
}

test "the give-up redisplay drains the frames the helper wrote past one redisplay's budget" {
    const name_len = 40;
    const entries = 600;
    const frame_len = name_len + 2;
    const stream_len = entries * frame_len;
    var stream: [stream_len]u8 = undefined;
    var late_name: [name_len]u8 = undefined;
    var at: usize = 0;
    for (0..entries) |i| {
        var name_buf: [name_len]u8 = undefined;
        if (i == entries - 1) {
            @memcpy(&late_name, try std.fmt.bufPrint(&name_buf, "z{d:0>39}", .{i}));
        } else {
            _ = try std.fmt.bufPrint(&name_buf, "a{d:0>39}", .{i});
        }
        @memcpy(stream[at..][0..name_len], &name_buf);
        at += name_len;
        stream[at] = frames.dir_marker;
        at += 1;
        stream[at] = 0;
        at += 1;
    }
    try std.testing.expect(stream_len > drain_budget_bytes);

    var steps: [stream_len / read_bytes + 2]fake_helper.Step = undefined;
    var step_count: usize = 0;
    var off: usize = 0;
    while (off < stream_len) {
        const take = @min(read_bytes, stream_len - off);
        steps[step_count] = .{ .data = stream[off..][0..take] };
        step_count += 1;
        off += take;
    }
    steps[step_count] = .end;
    step_count += 1;

    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "ls ", steps[0..step_count], 0);
    cache.refresh();
    try std.testing.expect(cache.candidates.count < entries);
    try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("ls z"), .read_only));

    var line_buf: [8 + name_len]u8 = undefined;
    const expected = try std.fmt.bufPrint(&line_buf, "ls {s}/", .{&late_name});
    const answer = cache.answer(line_request.expectWanted("ls z"), .{ .launching = give_up_ns });
    try std.testing.expectEqualStrings(expected, answer.line);
    try std.testing.expectEqual(@as(usize, entries), cache.candidates.count);
}
