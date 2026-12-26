const std = @import("std");

const frames = @import("frames.zig");
const line_policy = @import("line_policy.zig");
const policy = @import("policy.zig");

const max_entries: usize = 2048;

const max_listing_bytes: usize = 32768;

const path_separator: u8 = '/';

fn admissibleByte(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-', '+', '@', ',', '%', ':' => true,
        else => false,
    };
}

fn admissible(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (name[0] == '-') return false;
    for (name) |c| {
        if (!admissibleByte(c)) return false;
    }
    return true;
}

pub fn admissibleDir(dir: []const u8) bool {
    for (dir) |c| {
        if (c == '/' or admissibleByte(c)) continue;
        return false;
    }
    return true;
}

fn ranksAhead(frame: frames.Frame, current: frames.Frame) bool {
    if (frame.is_dir != current.is_dir) return frame.is_dir;
    return std.mem.order(u8, frame.name, current.name) == .lt;
}

pub const Candidates = struct {
    bytes: [max_listing_bytes]u8 = undefined,
    ends: [max_entries]usize = undefined,
    dirs: [max_entries]bool = undefined,
    count: usize = 0,

    fn bytesAt(self: *const Candidates, count: usize) usize {
        return if (count == 0) 0 else self.ends[count - 1];
    }

    fn entryAt(self: *const Candidates, i: usize) frames.Frame {
        const start = if (i == 0) 0 else self.ends[i - 1];
        return .{ .name = self.bytes[start..self.ends[i]], .is_dir = self.dirs[i] };
    }

    pub fn feed(self: *Candidates, frame: frames.Frame) void {
        if (frame.name.len > policy.ghost_max_bytes) return;
        if (!admissible(frame.name)) return;

        var at: usize = 0;
        while (at < self.count and !ranksAhead(frame, self.entryAt(at))) at += 1;
        // Both caps drop the worst-ranked entries and never one that ranks ahead of the incoming frame: the count cap forces one out, then the byte budget as many more as it needs.
        var kept = self.count - @intFromBool(self.count >= max_entries);
        if (kept < at) return;
        while (self.bytesAt(kept) + frame.name.len > max_listing_bytes) {
            if (kept == at) return;
            kept -= 1;
        }

        const insert_off = if (at == 0) 0 else self.ends[at - 1];
        const tail_len = self.bytesAt(kept) - insert_off;
        if (tail_len > 0) std.mem.copyBackwards(u8, self.bytes[insert_off + frame.name.len ..][0..tail_len], self.bytes[insert_off..][0..tail_len]);
        @memcpy(self.bytes[insert_off..][0..frame.name.len], frame.name);
        var i = kept;
        while (i > at) : (i -= 1) {
            self.ends[i] = self.ends[i - 1] + frame.name.len;
            self.dirs[i] = self.dirs[i - 1];
        }
        self.ends[at] = insert_off + frame.name.len;
        self.dirs[at] = frame.is_dir;
        self.count = kept + 1;
    }

    pub fn select(self: *const Candidates, req: line_policy.Request) ?frames.Frame {
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const frame = self.entryAt(i);
            if (matches(req, frame)) return frame;
        }
        return null;
    }

    pub fn wipe(self: *Candidates) void {
        std.crypto.secureZero(u8, &self.bytes);
        std.crypto.secureZero(u8, std.mem.asBytes(&self.ends));
        std.crypto.secureZero(u8, std.mem.asBytes(&self.dirs));
        self.count = 0;
    }
};

pub fn assemble(buf: []u8, wanted: line_policy.Wanted, frame: frames.Frame) ?[:0]const u8 {
    // Re-asserted here as well as in `feed`, so a frame handed straight to this public entry point cannot put a byte string outside the allowlist on the prompt.
    if (!admissible(frame.name)) return null;
    const req = wanted.req;
    // Enforced here as well as in `select`, so a caller that assembles a frame it did not select still cannot put `cd <filename>` on the prompt.
    if (req.kind == .cd and !frame.is_dir) return null;
    if (!std.mem.startsWith(u8, frame.name, req.typed_name)) return null;
    const word_bytes = req.typed_dir.len + req.typed_name.len;
    if (wanted.line.len < word_bytes) return null;
    const keep_bytes = wanted.line.len - word_bytes;
    if (!std.mem.startsWith(u8, wanted.line[keep_bytes..], req.typed_dir)) return null;
    if (!std.mem.endsWith(u8, wanted.line, req.typed_name)) return null;
    const marker_bytes: usize = @intFromBool(frame.is_dir);
    const total = keep_bytes + req.typed_dir.len + frame.name.len + marker_bytes;
    if (total + 1 > buf.len) return null;

    @memcpy(buf[0..keep_bytes], wanted.line[0..keep_bytes]);
    var at = keep_bytes;
    @memcpy(buf[at..][0..req.typed_dir.len], req.typed_dir);
    at += req.typed_dir.len;
    @memcpy(buf[at..][0..frame.name.len], frame.name);
    at += frame.name.len;
    if (frame.is_dir) {
        buf[at] = path_separator;
        at += 1;
    }
    buf[at] = 0;
    return buf[0..at :0];
}

fn matches(req: line_policy.Request, frame: frames.Frame) bool {
    if (req.kind == .cd and !frame.is_dir) return false;
    if (!std.mem.startsWith(u8, frame.name, req.typed_name)) return false;
    const suffix_bytes = frame.name.len - req.typed_name.len + @as(usize, @intFromBool(frame.is_dir));
    return suffix_bytes <= policy.ghost_max_bytes;
}

const line_request = @import("../testing/line_request.zig");

fn listingOf(stream: []const u8) Candidates {
    var state: Candidates = .{};
    var at: usize = 0;
    while (frames.nextName(stream, &at)) |frame| state.feed(frame);
    return state;
}

fn complete(buf: []u8, line: []const u8, home: []const u8, stream: []const u8) ?[:0]const u8 {
    const state = listingOf(stream);
    return completeWith(buf, line, home, &state);
}

fn completeWith(buf: []u8, line: []const u8, home: []const u8, state: *const Candidates) ?[:0]const u8 {
    const pair = line_request.want(line, home) orelse return null;
    return assemble(buf, pair, state.select(pair.req) orelse return null);
}

test "the example directory completes each typed word to the name the user expects" {
    const home = "/home/u";
    const top = "apple/\x00banana/\x00cherry/\x00aardvark.txt\x00advanced.txt\x00monkey.txt\x00";
    const apple = "eggplant/\x00eat.txt\x00durian.txt\x00";
    var buf: [128]u8 = undefined;

    try std.testing.expectEqualStrings("cd apple/", complete(&buf, "cd ", home, top).?);
    try std.testing.expectEqualStrings("cd banana/", complete(&buf, "cd b", home, top).?);
    try std.testing.expectEqualStrings("cd apple/eggplant/", complete(&buf, "cd apple/", home, apple).?);
    try std.testing.expectEqualStrings("ls apple/", complete(&buf, "ls a", home, top).?);

    try std.testing.expectEqualStrings("ls aardvark.txt", complete(&buf, "ls aa", home, top).?);

    try std.testing.expectEqualStrings("ls apple/eggplant/", complete(&buf, "ls apple/e", home, apple).?);
    try std.testing.expectEqualStrings("ls apple/durian.txt", complete(&buf, "ls apple/du", home, apple).?);
    try std.testing.expect(complete(&buf, "cd apple/du", home, apple) == null);

    try std.testing.expectEqualStrings("anana/", policy.ghostSuffix("cd b", complete(&buf, "cd b", home, top).?).?);
    try std.testing.expectEqualStrings("pple/", policy.ghostSuffix("ls a", complete(&buf, "ls a", home, top).?).?);
    try std.testing.expectEqualStrings("rdvark.txt", policy.ghostSuffix("ls aa", complete(&buf, "ls aa", home, top).?).?);
}

test "one listing answers several successive prefixes" {
    const home = "/home/u";
    const top = "apple/\x00banana/\x00cherry/\x00aardvark.txt\x00advanced.txt\x00monkey.txt\x00";
    const state = listingOf(top);
    var buf: [128]u8 = undefined;

    try std.testing.expectEqualStrings("cd apple/", completeWith(&buf, "cd a", home, &state).?);
    try std.testing.expectEqualStrings("cd apple/", completeWith(&buf, "cd ap", home, &state).?);
    try std.testing.expectEqualStrings("cd apple/", completeWith(&buf, "cd app", home, &state).?);
    try std.testing.expectEqualStrings("ls apple/", completeWith(&buf, "ls a", home, &state).?);
    try std.testing.expectEqualStrings("ls aardvark.txt", completeWith(&buf, "ls aa", home, &state).?);
    try std.testing.expectEqualStrings("ls advanced.txt", completeWith(&buf, "ls adv", home, &state).?);
    try std.testing.expectEqualStrings("cd banana/", completeWith(&buf, "cd ban", home, &state).?);
    try std.testing.expectEqualStrings("ls cherry/", completeWith(&buf, "ls c", home, &state).?);
}

test "directories rank ahead of files and the rest is bytewise order whatever order the names arrive in" {
    const home = "/home/u";
    var buf: [128]u8 = undefined;

    const scrambled = "monkey.txt\x00aardvark.txt\x00advanced.txt\x00cherry/\x00apple/\x00";
    try std.testing.expectEqualStrings("ls apple/", complete(&buf, "ls ", home, scrambled).?);
    const files = "monkey.txt\x00advanced.txt\x00aardvark.txt\x00";
    try std.testing.expectEqualStrings("ls aardvark.txt", complete(&buf, "ls ", home, files).?);

    try std.testing.expect(complete(&buf, "cd ", home, files) == null);
    try std.testing.expectEqualStrings("cd apple/", complete(&buf, "cd ", home, "aardvark.txt\x00apple/\x00").?);
}

test "the allowlist accepts only safe name bytes and never a leading dash" {
    const cases = [_]struct { name: []const u8, admissible: bool }{
        .{ .name = "a-b_c.d", .admissible = true },
        .{ .name = "a", .admissible = true },
        .{ .name = "A1.txt", .admissible = true },
        .{ .name = "@x,y%z:w+v", .admissible = true },
        .{ .name = ".config", .admissible = true },
        .{ .name = "a..b", .admissible = true },
        .{ .name = "", .admissible = false },
        .{ .name = ".", .admissible = false },
        .{ .name = "..", .admissible = false },
        .{ .name = "-l", .admissible = false },
        .{ .name = "-", .admissible = false },
        .{ .name = "a b", .admissible = false },
        .{ .name = "a\tb", .admissible = false },
        .{ .name = "caf\xc3\xa9", .admissible = false },
        .{ .name = "a;b", .admissible = false },
        .{ .name = "a*b", .admissible = false },
        .{ .name = "a?b", .admissible = false },
        .{ .name = "a$b", .admissible = false },
        .{ .name = "a`b", .admissible = false },
        .{ .name = "a'b", .admissible = false },
        .{ .name = "a\"b", .admissible = false },
        .{ .name = "a|b", .admissible = false },
        .{ .name = "a&b", .admissible = false },
        .{ .name = "a<b", .admissible = false },
        .{ .name = "a>b", .admissible = false },
        .{ .name = "a(b", .admissible = false },
        .{ .name = "a{b", .admissible = false },
        .{ .name = "a[b", .admissible = false },
        .{ .name = "a#b", .admissible = false },
        .{ .name = "a~b", .admissible = false },
        .{ .name = "a!b", .admissible = false },
        .{ .name = "a=b", .admissible = false },
        .{ .name = "a\\b", .admissible = false },
        .{ .name = "a\nb", .admissible = false },
        .{ .name = "a/b", .admissible = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.admissible, admissible(case.name));
    }
}

test "the directory word allowlist accepts only admissible bytes and path separators" {
    const safe = [_][]const u8{ "", "foo/", "foo/bar/", "/usr/", "../", "./", "/", "..", ".", "a-b_c.d/" };
    for (safe) |dir| {
        try std.testing.expect(admissibleDir(dir));
    }
    const unsafe = [_][]const u8{ "$HOME/", "foo/$HOME/", "foo/${HOME}/", "a*/", "a?/", "a[0]/", "a{b}/", "a;b/", "a'b/", "a\"b/", "a\\b/", "a b/", "caf\xc3\xa9/", "foo/~bar/", "~/", "~", "a|b/", "a&b/", "a`b/", "a=b/", "a!b/" };
    for (unsafe) |dir| {
        try std.testing.expect(!admissibleDir(dir));
    }
}

test "a name the allowlist rejects is never offered" {
    const req = line_request.want("ls ", "/home/u").?.req;
    const rejected = [_]frames.Frame{
        .{ .name = "", .is_dir = true },
        .{ .name = ".", .is_dir = true },
        .{ .name = "..", .is_dir = true },
        .{ .name = "-l", .is_dir = false },
        .{ .name = "a b", .is_dir = true },
        .{ .name = "caf\xc3\xa9", .is_dir = true },
        .{ .name = "a;b", .is_dir = false },
        .{ .name = "a*b", .is_dir = false },
        .{ .name = "a$b", .is_dir = false },
    };
    var state: Candidates = .{};
    for (rejected) |frame| {
        state.feed(frame);
        try std.testing.expect(state.select(req) == null);
    }
}

test "a directory word bash would expand yields no candidate" {
    const home = "/home/u";
    const top = "apple/\x00$HOME/\x00";

    var buf: [128]u8 = undefined;
    try std.testing.expect(complete(&buf, "cd $HOME/", home, top) == null);
    try std.testing.expect(complete(&buf, "cd $", home, top) == null);
    try std.testing.expectEqualStrings("cd apple/", complete(&buf, "cd a", home, top).?);
    try std.testing.expectEqualStrings("cd ~/apple/", complete(&buf, "cd ~/a", home, "apple/\x00").?);
}

test "a candidate past the suffix cap is skipped and never clipped" {
    const req = line_request.want("ls ", "/home/u").?.req;
    var long_name: [policy.ghost_max_bytes]u8 = undefined;
    @memset(&long_name, 'a');

    var dir_state: Candidates = .{};
    dir_state.feed(.{ .name = &long_name, .is_dir = true });
    try std.testing.expect(dir_state.select(req) == null);

    dir_state.feed(.{ .name = long_name[0 .. policy.ghost_max_bytes - 1], .is_dir = true });
    const dir = dir_state.select(req).?;
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes - 1), dir.name.len);
    try std.testing.expect(dir.is_dir);

    var file_state: Candidates = .{};
    file_state.feed(.{ .name = &long_name, .is_dir = false });
    const file = file_state.select(req).?;
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes), file.name.len);
    try std.testing.expect(!file.is_dir);
}

test "a name over the hint cap is skipped at the listing and never half-copied" {
    const home = "/home/u";
    var state: Candidates = .{};
    var long_name: [policy.ghost_max_bytes + 1]u8 = @splat('a');
    state.feed(.{ .name = &long_name, .is_dir = false });
    var buf: [128]u8 = undefined;
    try std.testing.expect(completeWith(&buf, "ls a", home, &state) == null);

    state.feed(.{ .name = long_name[0..policy.ghost_max_bytes], .is_dir = false });
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes), state.select(line_request.want("ls a", home).?.req).?.name.len);
}

test "a listing past the entry cap still yields the matching name within it" {
    const home = "/home/u";
    var state: Candidates = .{};
    state.feed(.{ .name = "apple", .is_dir = true });
    for (0..max_entries - 1) |_| state.feed(.{ .name = "zzz.txt", .is_dir = false });

    state.feed(.{ .name = "aaaa", .is_dir = true });
    var buf: [128]u8 = undefined;
    try std.testing.expectEqual(@as(usize, max_entries), state.count);
    try std.testing.expectEqualStrings("ls aaaa/", completeWith(&buf, "ls a", home, &state).?);
    try std.testing.expectEqualStrings("ls apple/", completeWith(&buf, "ls ap", home, &state).?);
    try std.testing.expectEqualStrings("ls zzz.txt", completeWith(&buf, "ls z", home, &state).?);
    try std.testing.expect(completeWith(&buf, "ls xyz", home, &state) == null);
}

test "the entry cap keeps the best names whatever order they arrive in" {
    const home = "/home/u";
    const req = line_request.want("ls ", home).?.req;
    var late: Candidates = .{};
    var early: Candidates = .{};
    early.feed(.{ .name = "aardvark", .is_dir = false });
    var names: [max_entries - 1][5]u8 = undefined;
    for (0..max_entries - 1) |i| {
        const name = try std.fmt.bufPrint(&names[i], "z{d:0>4}", .{i});
        const frame = frames.Frame{ .name = name, .is_dir = false };
        early.feed(frame);
        late.feed(frame);
    }
    late.feed(.{ .name = "aardvark", .is_dir = false });
    try std.testing.expectEqualStrings("aardvark", late.select(req).?.name);
    try std.testing.expectEqualStrings("aardvark", early.select(req).?.name);
    try std.testing.expectEqual(@as(usize, max_entries), late.count);
    late.feed(.{ .name = "zzzz", .is_dir = false });
    try std.testing.expectEqualStrings("aardvark", late.select(req).?.name);
    try std.testing.expectEqual(@as(usize, max_entries), late.count);
}

test "the byte budget evicts the worst-ranked names to admit a better one that arrives last" {
    const home = "/home/u";
    const full = max_listing_bytes / policy.ghost_max_bytes;
    var state: Candidates = .{};
    var names: [full][policy.ghost_max_bytes]u8 = undefined;
    for (0..full) |i| {
        const name = try std.fmt.bufPrint(&names[i], "m{d:0>511}", .{i});
        state.feed(.{ .name = name, .is_dir = false });
    }
    var buf: [8 + policy.ghost_max_bytes]u8 = undefined;
    var line_buf: [8 + policy.ghost_max_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(usize, full), state.count);
    try std.testing.expect(completeWith(&buf, "ls a", home, &state) == null);

    state.feed(.{ .name = "apple", .is_dir = false });
    try std.testing.expectEqual(@as(usize, full), state.count);
    try std.testing.expectEqualStrings("ls apple", completeWith(&buf, "ls a", home, &state).?);

    const displaced = try std.fmt.bufPrint(&line_buf, "ls {s}", .{names[full - 1]});
    try std.testing.expect(completeWith(&buf, displaced, home, &state) == null);
    const kept = try std.fmt.bufPrint(&line_buf, "ls {s}", .{names[full - 2]});
    try std.testing.expectEqualStrings(kept, completeWith(&buf, kept, home, &state).?);
}

test "a directory is kept over a cap-full of files that sort before it" {
    const home = "/home/u";
    var state: Candidates = .{};
    var names: [max_entries][8]u8 = undefined;
    var tail: []const u8 = "";
    var before_tail: []const u8 = "";
    for (0..max_entries) |i| {
        const name = try std.fmt.bufPrint(&names[i], "a{d:0>4}", .{i});
        if (i == max_entries - 1) tail = name;
        if (i == max_entries - 2) before_tail = name;
        state.feed(.{ .name = name, .is_dir = false });
    }
    try std.testing.expectEqual(@as(usize, max_entries), state.count);

    state.feed(.{ .name = "zzz", .is_dir = true });
    var buf: [128]u8 = undefined;
    try std.testing.expectEqual(@as(usize, max_entries), state.count);
    try std.testing.expectEqualStrings("cd zzz/", completeWith(&buf, "cd z", home, &state).?);
    try std.testing.expectEqualStrings("ls zzz/", completeWith(&buf, "ls ", home, &state).?);

    var line_buf: [32]u8 = undefined;
    const evicted = try std.fmt.bufPrint(&line_buf, "ls {s}", .{tail});
    try std.testing.expect(completeWith(&buf, evicted, home, &state) == null);
    const kept = try std.fmt.bufPrint(&line_buf, "ls {s}", .{before_tail});
    try std.testing.expectEqualStrings(kept, completeWith(&buf, kept, home, &state).?);
}

test "a listing past the byte budget drops a name whole rather than clipping it" {
    const home = "/home/u";
    var state: Candidates = .{};
    var filler: [policy.ghost_max_bytes]u8 = @splat('a');
    const partial: usize = 250;
    const whole = (max_listing_bytes - partial) / policy.ghost_max_bytes;
    const remaining = max_listing_bytes - whole * policy.ghost_max_bytes - partial;
    if (whole == 0 or remaining <= 4 or remaining + 4 > policy.ghost_max_bytes) return error.BudgetTooSmall;
    for (0..whole) |_| state.feed(.{ .name = &filler, .is_dir = false });
    state.feed(.{ .name = filler[0..partial], .is_dir = false });

    var crossing: [policy.ghost_max_bytes]u8 = @splat('b');
    var fitting: [policy.ghost_max_bytes]u8 = @splat('c');
    state.feed(.{ .name = crossing[0 .. remaining + 4], .is_dir = false });
    state.feed(.{ .name = fitting[0..remaining], .is_dir = false });
    try std.testing.expectEqual(@as(usize, whole + 2), state.count);
    try std.testing.expect(state.select(line_request.want("ls b", home).?.req) == null);
    const kept = state.select(line_request.want("ls c", home).?.req) orelse return error.ExpectedMatch;
    try std.testing.expectEqual(remaining, kept.name.len);
    for (kept.name) |byte| try std.testing.expectEqual(@as(u8, 'c'), byte);
}

test "a directory of hundreds of subdirectories completes a late-alphabet name that arrives last" {
    const home = "/home/u";
    const subdirs = 300;
    var state: Candidates = .{};
    var names: [subdirs][6]u8 = undefined;
    for (0..subdirs) |i| {
        const name = try std.fmt.bufPrint(&names[i], "d{d:0>3}", .{i});
        state.feed(.{ .name = name, .is_dir = true });
    }
    var buf: [64]u8 = undefined;
    try std.testing.expect(completeWith(&buf, "cd zzz", home, &state) == null);

    // The listing fits both caps, so a store that truncated a directory of a few hundred names, or whose rank order put a late name last but dropped it, would fail this test.
    state.feed(.{ .name = "zzz", .is_dir = true });
    try std.testing.expectEqual(@as(usize, subdirs + 1), state.count);
    try std.testing.expectEqualStrings("cd zzz/", completeWith(&buf, "cd zzz", home, &state).?);
    try std.testing.expectEqualStrings("ls zzz/", completeWith(&buf, "ls zzz", home, &state).?);
    try std.testing.expectEqualStrings("cd d000/", completeWith(&buf, "cd d000", home, &state).?);
    try std.testing.expectEqualStrings("cd d299/", completeWith(&buf, "cd d299", home, &state).?);
}

test "a listing at the entry cap completes a late-alphabet name that arrives last" {
    const home = "/home/u";
    var state: Candidates = .{};
    var names: [max_entries - 1][6]u8 = undefined;
    for (0..max_entries - 1) |i| {
        const name = try std.fmt.bufPrint(&names[i], "d{d:0>4}", .{i});
        state.feed(.{ .name = name, .is_dir = true });
    }
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, max_entries - 1), state.count);
    try std.testing.expect(completeWith(&buf, "cd zzz", home, &state) == null);

    state.feed(.{ .name = "zzz", .is_dir = true });
    try std.testing.expectEqual(@as(usize, max_entries), state.count);
    try std.testing.expectEqualStrings("cd zzz/", completeWith(&buf, "cd zzz", home, &state).?);
    try std.testing.expectEqualStrings("cd d2046/", completeWith(&buf, "cd d2046", home, &state).?);
}

test "a listing accumulates across the feeds as the helper's bytes arrive" {
    const req = line_request.want("ls ", "/home/u").?.req;
    const stream = "monkey.txt\x00aardvark.txt\x00apple/\x00banana/";
    var state: Candidates = .{};
    var at: usize = 0;

    state.feed(frames.nextName(stream, &at).?);
    try std.testing.expectEqualStrings("monkey.txt", state.select(req).?.name);

    state.feed(frames.nextName(stream, &at).?);
    try std.testing.expectEqualStrings("aardvark.txt", state.select(req).?.name);

    state.feed(frames.nextName(stream, &at).?);
    const apple = state.select(req).?;
    try std.testing.expectEqualStrings("apple", apple.name);
    try std.testing.expect(apple.is_dir);

    try std.testing.expect(frames.nextName(stream, &at) == null);
    try std.testing.expectEqualStrings("apple", state.select(req).?.name);

    state.feed(.{ .name = "banana", .is_dir = true });
    try std.testing.expectEqualStrings("banana", state.select(line_request.want("ls ban", "/home/u").?.req).?.name);
}

test "the candidate line repeats the typed bytes and is never clipped to fit" {
    const home = "/home/u";
    const wanted = line_request.want("  ls src/ma", home).?;
    const frame = frames.Frame{ .name = "main.zig", .is_dir = false };
    var buf: [64]u8 = undefined;

    const line = assemble(&buf, wanted, frame).?;
    try std.testing.expectEqualStrings("  ls src/main.zig", line);
    try std.testing.expectEqualStrings("in.zig", policy.ghostSuffix("  ls src/ma", line).?);

    try std.testing.expect(assemble(buf[0..17], wanted, frame) == null);
    try std.testing.expectEqualStrings("  ls src/main.zig", assemble(buf[0..18], wanted, frame).?);

    const exact = frames.Frame{ .name = "apple", .is_dir = false };
    const listed = line_request.want("ls apple", home).?;
    try std.testing.expect(policy.ghostSuffix("ls apple", assemble(&buf, listed, exact).?) == null);
}

test "a name that does not extend the typed word and a line its request does not describe both offer nothing" {
    var buf: [64]u8 = undefined;

    const wanted = line_request.want("ls src/ma", "/home/u").?;
    try std.testing.expect(assemble(&buf, wanted, .{ .name = "other.zig", .is_dir = false }) == null);

    const mismatched = line_policy.Wanted{ .line = "ls src/ma", .req = line_request.want("ls /tmp/ma", "/home/u").?.req };
    try std.testing.expect(assemble(&buf, mismatched, .{ .name = "main.zig", .is_dir = false }) == null);

    const short = line_policy.Wanted{ .line = "ls", .req = wanted.req };
    try std.testing.expect(assemble(&buf, short, .{ .name = "main.zig", .is_dir = false }) == null);
}

test "a cd line is refused a file however the frame reached assemble" {
    const wanted = line_request.want("cd src/ma", "/home/u").?;
    var buf: [64]u8 = undefined;

    try std.testing.expect(assemble(&buf, wanted, .{ .name = "main.zig", .is_dir = false }) == null);
    try std.testing.expectEqualStrings("cd src/main/", assemble(&buf, wanted, .{ .name = "main", .is_dir = true }).?);

    const listed = line_request.want("ls src/ma", "/home/u").?;
    try std.testing.expectEqualStrings("ls src/main.zig", assemble(&buf, listed, .{ .name = "main.zig", .is_dir = false }).?);
}

test "a frame outside the allowlist is refused however it reached assemble" {
    var buf: [64]u8 = undefined;

    const listed = line_request.want("ls src/ma", "/home/u").?;
    try std.testing.expect(assemble(&buf, listed, .{ .name = "ma in.zig", .is_dir = false }) == null);
    try std.testing.expect(assemble(&buf, listed, .{ .name = "ma/in.zig", .is_dir = false }) == null);
    try std.testing.expectEqualStrings("ls src/main.zig", assemble(&buf, listed, .{ .name = "main.zig", .is_dir = false }).?);

    const blank = line_request.want("ls src/", "/home/u").?;
    try std.testing.expect(assemble(&buf, blank, .{ .name = "-l", .is_dir = false }) == null);
    try std.testing.expect(assemble(&buf, blank, .{ .name = ".", .is_dir = true }) == null);
    try std.testing.expect(assemble(&buf, blank, .{ .name = "..", .is_dir = true }) == null);
}
