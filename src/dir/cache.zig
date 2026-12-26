//! The one directory listing a prompt holds: a single slot keyed by the directory the helper opens and at most one non-blocking helper for the life of the shell.
//! The helper's lifecycle arrives as `ports.Lifecycle`, so the state machine is exercised in memory and only the tests here that name a real directory fork a child.

const std = @import("std");
const candidates = @import("../hint/candidates.zig");
const frames = @import("frames.zig");
const line_policy = @import("../hint/line_policy.zig");
const ports = @import("ports.zig");

/// The longest line a path candidate is assembled into.
const candidate_bytes = 2048;

/// The byte length of the key buffer, NUL included: as long as the candidate buffer, because a key that long can never be answered.
const key_bytes = candidate_bytes;

/// The bytes one read of a helper's pipe takes, small enough that a redisplay stays cheap whatever the directory holds.
const read_bytes = 1024;

/// The bytes one redisplay drains from an in-flight helper before leaving the rest for the next redisplay, so a large directory cannot stall a keystroke.
const drain_budget_bytes = 16 * 1024;

/// The redisplays a listing may go unanswered before the hint gives up on it; redisplays are counted rather than time, so no clock is read.
const give_up_waits: usize = 32;

fn giveUp(waited: usize) bool {
    return waited >= give_up_waits;
}

/// Which of the cache's two queries is asking: a launching query counts the redisplay as a wait and can give up on a listing, a read-only query only reads.
pub const Query = enum {
    launching,
    read_only,
};

/// What the cache makes of a request.
pub const Answer = union(enum) {
    line: [:0]const u8,
    waiting,
    /// Nothing is drawn and no helper is started: no stored name fits the typed word, the key's listing failed, its directory is too long to key, or the candidate line does not fit `candidate_buf`.
    none,
    /// The cache holds no listing for this key, which is the one answer a caller may start a helper for.
    unlisted,
};

/// What the cache knows about listing the key the slot holds.
const Listing = enum {
    in_flight,
    complete,
    failed,
};

const Held = struct {
    /// How many bytes of `Cache.key` the key takes, without the NUL that ends it.
    len: usize,
    state: Listing,
};

const Slot = union(enum) {
    empty,
    held: Held,
};

/// The one directory listing a prompt holds: the directory the helper opens, the names listed, the helper in flight and the waits spent on it.
pub const Cache = struct {
    /// The helper's lifecycle, which the composition root supplies; an in-memory fake keeps its state in the port's context.
    lifecycle: ports.Lifecycle,
    candidates: candidates.Candidates = .{},
    /// The directory the helper opens, NUL-terminated; nothing here resolves a path.
    key: [key_bytes:0]u8 = @splat(0),
    slot: Slot = .empty,
    /// The listing helper slot: at most one helper exists for the life of the shell, so a helper still held in the slot, including a `.reaping` one a bounded poll gave up on, blocks the next one from starting.
    helper: ports.Helper = .none,
    /// How many redisplays have passed with the line waiting on the helper in flight.
    waits: usize = 0,
    /// The tail of a frame split across two reads, so a name is never fed in halves.
    pending: [frames.frame_max_bytes]u8 = undefined,
    pending_len: usize = 0,
    scratch: [read_bytes]u8 = undefined,
    /// Scratch for the candidate line of one redisplay, read before the next redisplay and zeroed when the prompt ends.
    candidate_buf: [candidate_bytes:0]u8 = undefined,

    /// The answer for `wanted`'s line, read from the listing the slot holds; the candidate line aliases `candidate_buf` until the next answer or `clear`.
    pub fn answer(self: *Cache, wanted: line_policy.Wanted, query: Query) Answer {
        const req = wanted.req;
        // Silent here rather than through a fork whose every listing answer is silent too.
        if (!req.keyFits(key_bytes)) return .none;
        const held = switch (self.slot) {
            .empty => return .unlisted,
            .held => |held| held,
        };
        if (!req.keyIs(self.key[0..held.len])) return .unlisted;
        return switch (held.state) {
            .failed => .none,
            .in_flight => blk: {
                if (query == .launching) self.countWait();
                break :blk .waiting;
            },
            .complete => self.listedAnswer(wanted),
        };
    }

    fn listedAnswer(self: *Cache, wanted: line_policy.Wanted) Answer {
        const frame = self.candidates.select(wanted.req) orelse return .none;
        const candidate = candidates.assemble(&self.candidate_buf, wanted, frame) orelse return .none;
        return .{ .line = candidate };
    }

    /// Drains the helper in flight into the listing without blocking and settles it at end of stream; whether a torn listing can still answer depends on who reaped the child, as `reap` in `spawn.zig` states.
    pub fn refresh(self: *Cache) void {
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
        var budget: usize = drain_budget_bytes;
        while (budget > 0) {
            switch (self.lifecycle.drain(self.lifecycle.ctx, reading.fd, &self.scratch)) {
                .data => |bytes| {
                    if (bytes.len == 0) return;
                    budget -|= bytes.len;
                    self.feed(bytes);
                },
                // The stream ended, so the bytes are everything the child wrote; whether they are the whole listing is what the status of the child that wrote them says.
                .end => return self.settleHelper(),
                .would_block => return,
                .failed => {
                    self.abandon();
                    self.mark(.failed);
                    return;
                },
            }
        }
    }

    /// Settles the helper and marks the key it listed complete on a zero exit and failed otherwise, which is the outcome the parent sees when it reaps the child itself; a status an interactive bash's `SIGCHLD` handler already reaped reports a zero exit, so that key completes (`reap` in `spawn.zig`).
    fn settleHelper(self: *Cache) void {
        switch (self.lifecycle.settle(self.lifecycle.ctx, self.helper)) {
            .collected => |exit| {
                self.helper = .none;
                self.mark(if (exit == .ok) .complete else .failed);
            },
            .uncollected => |helper| self.helper = helper,
        }
    }

    /// Starts the helper that lists `req`'s typed directory, abandoning any helper the slot held; a directory too long to key and a helper still held after `abandon` both leave the slot empty and fork nothing, and a helper that cannot start marks the key failed.
    pub fn start(self: *Cache, req: line_policy.Request) void {
        self.abandon();
        self.candidates.wipe();
        self.pending_len = 0;
        self.waits = 0;
        if (self.helper != .none) {
            self.slot = .empty;
            return;
        }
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

    /// One redisplay the line spent waiting on the helper in flight: counts it and, at `giveUp`, abandons the helper and marks the key failed.
    fn countWait(self: *Cache) void {
        self.waits += 1;
        if (!giveUp(self.waits)) return;
        self.abandon();
        self.mark(.failed);
    }

    /// Abandons the helper the slot holds and wipes the listing, the key and the name buffers at the start and the end of a prompt, so no directory name survives the line it was listed for; a helper whose child has not exited stays in the slot as `.reaping` with its pid.
    pub fn clear(self: *Cache) void {
        self.abandon();
        self.candidates.wipe();
        std.crypto.secureZero(u8, &self.key);
        std.crypto.secureZero(u8, &self.pending);
        std.crypto.secureZero(u8, &self.scratch);
        std.crypto.secureZero(u8, &self.candidate_buf);
        self.slot = .empty;
        self.pending_len = 0;
        self.waits = 0;
    }

    /// Ends the prompt: collects the helper with a bounded poll, so a child that exited is reaped and one that did not stays in the slot as `.reaping` for a later poll, then clears the listing and its buffers.
    pub fn close(self: *Cache) void {
        switch (self.helper) {
            .none => {},
            .reading, .reaping => self.helper = self.lifecycle.collect(self.lifecycle.ctx, self.helper),
        }
        self.clear();
    }

    /// Marks the slot the state a settle or a wait gives it, leaving a slot that is not in flight alone; `.complete` is what lets a hint answer, and it is reached for a zero exit as for a status the shell had already reaped (`reap` in `spawn.zig`).
    fn mark(self: *Cache, state: Listing) void {
        switch (self.slot) {
            .empty => {},
            .held => |*held| if (held.state == .in_flight) {
                held.state = state;
            },
        }
    }

    /// Appends `bytes` to the pending tail and feeds every complete frame it holds to the listing, leaving a trailing fragment for the next read.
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

    /// Abandons the helper the slot holds through the port and keeps the helper the port hands back, which is `.none` once the child is collected and `.reaping` with its pid while it is not.
    fn abandon(self: *Cache) void {
        switch (self.helper) {
            .none => return,
            .reading, .reaping => {},
        }
        self.helper = self.lifecycle.abandon(self.lifecycle.ctx, self.helper);
    }
};

const fake_helper = @import("../testing/fake_helper.zig");
const line_request = @import("../testing/line_request.zig");
const fixture = @import("../testing/real_child.zig");
const picker_child = @import("../testing/picker_child.zig");
const dir_spawn = @import("spawn.zig");

test "a complete listing answers every prefix of its key without a second helper" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedListing(&cache, &fake, "cd a", "aardvark.txt\x00apple/\x00banana/\x00");

    const first = cache.answer(line_request.expectWanted("cd a"), .launching);
    try std.testing.expectEqualStrings("cd apple/", first.line);
    const second = cache.answer(line_request.expectWanted("cd ap"), .launching);
    try std.testing.expectEqualStrings("cd apple/", second.line);
    try std.testing.expectEqual(@as(usize, 1), fake.count);
    try std.testing.expectEqualStrings(".", fake.at(0).path);
    try std.testing.expect(fake.at(0).settled);

    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd zzz"), .launching));
    try std.testing.expectEqual(Answer.unlisted, cache.answer(line_request.expectWanted("cd src/ma"), .launching));
    try std.testing.expectEqualStrings("ls apple/", cache.answer(line_request.expectWanted("ls a"), .launching).line);
}

test "a key the buffer cannot hold answers nothing and starts no helper" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    var long_dir: [key_bytes]u8 = @splat('a');
    const req = line_policy.Request{ .kind = .ls, .typed_dir = &long_dir, .typed_name = "", .read_prefix = "", .read_dir = &long_dir };

    try std.testing.expectEqual(Answer.none, cache.answer(.{ .line = "ls ", .req = req }, .launching));
    cache.start(req);
    try std.testing.expectEqual(@as(usize, 0), fake.count);
    try std.testing.expectEqual(Answer.none, cache.answer(.{ .line = "ls ", .req = req }, .launching));
    try std.testing.expectEqual(Answer.unlisted, cache.answer(line_request.expectWanted("ls "), .launching));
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
    cache.start(wanted.req);
    try std.testing.expectEqual(@as(usize, 0), fake.count);
    try std.testing.expectEqual(Answer.none, cache.answer(wanted, .launching));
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
    cache.start(line_request.request(line));
    try std.testing.expect(cache.helper != .none);

    var polls: usize = 0;
    while (true) {
        if (polls >= 2000) return error.TestTimeout;
        polls += 1;
        cache.refresh();
        switch (cache.answer(line_request.expectWanted(typed), .launching)) {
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

test "a listing the fake helper reports torn fails the key rather than completing it" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake.exit = .torn;
    fake_helper.seedListing(&cache, &fake, "cd ", "apple/\x00");

    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd a"), .launching));
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd ap"), .launching));
    try std.testing.expectEqual(@as(usize, 1), fake.count);
    try std.testing.expect(fake.at(0).settled);
}

test "a listing whose child is not collected yet stays in flight until its end is known" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake.alive_collects = 1;
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{ .{ .data = "apple/\x00" }, .end });

    cache.refresh();
    try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd a"), .read_only));
    try std.testing.expectEqual(ports.Helper{ .reaping = .{ .pid = fake.at(0).pid } }, cache.helper);

    cache.refresh();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expectEqualStrings("cd apple/", cache.answer(line_request.expectWanted("cd a"), .launching).line);
    cache.clear();
}

test "a directory the helper cannot open fails the key when its parent reaps the child itself" {
    const line = "cd /nonexistent/directory/for/the/listing/helper/";

    var cache: Cache = .{ .lifecycle = dir_spawn.lifecycle };
    cache.start(line_request.request(line));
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
    try std.testing.expectEqual(Listing.failed, held.state);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted(line), .launching));
    try fixture.expectNoChildren();
}

test "a listing that waits too many redisplays is abandoned and its key not tried again" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{.would_block});

    cache.refresh();
    try std.testing.expectEqual(ports.Helper{ .reading = .{ .pid = fake.at(0).pid, .fd = fake.at(0).fd } }, cache.helper);
    var waits: usize = 0;
    while (!giveUp(waits)) : (waits += 1) {
        try std.testing.expectEqual(ports.Helper{ .reading = .{ .pid = fake.at(0).pid, .fd = fake.at(0).fd } }, cache.helper);
        try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd "), .read_only));
        try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd "), .launching));
    }

    try std.testing.expect(fake.at(0).abandoned);
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd "), .launching));
    cache.refresh();
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd "), .launching));
}

test "a transition on a slot that is not in flight changes nothing" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };

    cache.mark(.failed);
    try std.testing.expectEqual(Answer.unlisted, cache.answer(line_request.expectWanted("cd "), .launching));

    fake_helper.seedListing(&cache, &fake, "cd a", "apple/\x00");
    for (0..give_up_waits + 4) |_| {
        try std.testing.expectEqualStrings("cd apple/", cache.answer(line_request.expectWanted("cd a"), .launching).line);
    }
}

test "a request for another directory abandons the helper in flight and starts one for its key" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd apple/", &.{.would_block});

    cache.start(line_request.request("cd beta/"));
    try std.testing.expect(fake.at(0).abandoned);
    try std.testing.expectEqual(@as(usize, 2), fake.count);
    try std.testing.expectEqualStrings("beta/", fake.at(1).path);
    try std.testing.expectEqual(ports.Helper{ .reading = .{ .pid = fake.at(1).pid, .fd = fake.at(1).fd } }, cache.helper);
    try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd beta/ap"), .read_only));

    cache.clear();
    try std.testing.expect(fake.at(1).abandoned);
    try std.testing.expectEqual(Answer.unlisted, cache.answer(line_request.expectWanted("cd beta/ap"), .launching));
}

test "a read that fails leaves the key failed rather than a listing completed on a partial stream" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{ .{ .data = "apple/\x00" }, .failed });

    cache.refresh();
    try std.testing.expect(fake.at(0).abandoned);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd "), .launching));
}

test "a bounded poll that gave up keeps the pid, blocks a second helper, and is collected by a later poll" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{.would_block});
    fake.alive_collects = 2;

    cache.clear();
    try std.testing.expect(fake.at(0).abandoned);
    try std.testing.expectEqual(ports.Helper{ .reaping = .{ .pid = fake.at(0).pid } }, cache.helper);

    cache.start(line_request.request("cd beta/"));
    try std.testing.expectEqual(@as(usize, 1), fake.count);
    try std.testing.expectEqual(ports.Helper{ .reaping = .{ .pid = fake.at(0).pid } }, cache.helper);
    try std.testing.expectEqual(Answer.unlisted, cache.answer(line_request.expectWanted("cd beta/ap"), .launching));

    // The child exits at last, so the next redisplay's non-blocking settle collects it and the slot forks again.
    cache.refresh();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expect(fake.at(0).settled);
    cache.start(line_request.request("cd beta/"));
    try std.testing.expectEqual(@as(usize, 2), fake.count);
}

test "the prompt's end collects a helper whose child exits within the bounded poll" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{.would_block});

    cache.close();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expect(fake.at(0).collected);
}

test "the prompt's end keeps a helper whose child has not exited for a later poll" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{.would_block});
    fake.collect_gives_up = true;
    fake.alive_collects = 1;

    cache.close();
    try std.testing.expectEqual(ports.Helper{ .reaping = .{ .pid = fake.at(0).pid } }, cache.helper);
    try std.testing.expect(!fake.at(0).collected);

    cache.refresh();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expect(fake.at(0).settled);
    cache.start(line_request.request("cd beta/"));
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
    cache.start(line_request.request(line));
    const started = switch (cache.helper) {
        .reading => |pipe| pipe,
        else => return error.ExpectedListing,
    };
    try std.testing.expect(started.pid > 0);
    cache.clear();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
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
    cache.start(line_request.request(line));
    const started = switch (cache.helper) {
        .reading => |pipe| pipe,
        else => return error.ExpectedListing,
    };
    try std.testing.expect(started.pid > 0);
    cache.close();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expect(picker_child.collected(started.pid));
    try fixture.expectNoChildren();
}

test "an empty drain answer ends the redisplay instead of spinning" {
    var fake: fake_helper.FakeHelper = .{};
    var cache: Cache = .{ .lifecycle = fake.port() };
    fake_helper.seedInFlight(&cache, &fake, "cd ", &.{ .{ .data = "" }, .end });

    cache.refresh();
    try std.testing.expectEqual(ports.Helper{ .reading = .{ .pid = fake.at(0).pid, .fd = fake.at(0).fd } }, cache.helper);
    try std.testing.expectEqual(Answer.waiting, cache.answer(line_request.expectWanted("cd a"), .read_only));
    try std.testing.expect(!fake.at(0).settled);

    cache.refresh();
    try std.testing.expectEqual(ports.Helper.none, cache.helper);
    try std.testing.expect(fake.at(0).settled);
    try std.testing.expectEqual(Answer.none, cache.answer(line_request.expectWanted("cd a"), .launching));
    cache.clear();
}
