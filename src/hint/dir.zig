//! The `cd`/`ls` path source's policy: which lines it owns, how the last word splits into a directory and a partial name, which name wins, how the candidate line is built, and when to give up on a listing.
//! Pure: a listing arrives as decoded frames, so the helper child, the pipe and the clock stay with the caller.

const std = @import("std");
const listing = @import("../dir/listing.zig");
const policy = @import("policy.zig");

/// The command the line starts with.
pub const Kind = enum { cd, ls };

/// The keystrokes a listing may go unanswered before the hint gives up on it, so a helper that never answers leaves no hint pending forever while slow typing stays covered.
pub const give_up_keystrokes: usize = 32;

/// The word the source is completing.
pub const Request = struct {
    kind: Kind,
    /// The typed bytes of the target word before its partial name, kept verbatim so the candidate line starts byte-for-byte with what the user typed.
    typed_dir: []const u8,
    /// The partial name a candidate must start with; empty when the line ends in a space.
    typed_name: []const u8,
    /// The first half of the directory the helper opens: `home` when the target word starts with `~`, and empty otherwise.
    read_prefix: []const u8,
    /// The second half of the directory the helper opens, so it reads `read_prefix ++ read_dir`: the typed directory without its `~`, or `.` when the word names no directory.
    read_dir: []const u8,
};

/// What `request` makes of a typed line.
pub const Outcome = union(enum) {
    /// The first word is neither `cd` nor `ls`, so the source owns nothing here.
    not_mine,
    /// A `cd` or `ls` line this source owns but will not answer, so no other source may answer it either.
    none,
    want: Request,
};

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// The offset of the first byte at or after `at` that is neither a space nor a tab.
fn skipBlank(line: []const u8, at: usize) usize {
    var i = at;
    while (i < line.len and isBlank(line[i])) i += 1;
    return i;
}

/// The next space-or-tab separated word of `line` from `at`, or null when no word remains.
fn nextWord(line: []const u8, at: *usize) ?[]const u8 {
    at.* = skipBlank(line, at.*);
    if (at.* >= line.len) return null;
    const start = at.*;
    while (at.* < line.len and !isBlank(line[at.*])) at.* += 1;
    return line[start..at.*];
}

/// Whether `word` holds nothing but alphanumeric short options: a leading `-` and at least one byte after it, so `-l` and `-la` are skipped while `-`, `--`, `--color=auto` and a path argument are not.
fn shortOption(word: []const u8) bool {
    if (word.len < 2 or word[0] != '-') return false;
    for (word[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

/// What the typed line asks of the source: the last word is the completion target and every word before it must be a short option, so a long option, a stray operand or a target starting with `-` is `none`.
/// A line whose first word is `cd` or `ls` is never `not_mine`, so no other source answers it; a bare `cd` or `ls`, with no word started, is `none`.
pub fn request(line: []const u8, home: []const u8) Outcome {
    var at: usize = 0;
    const command = nextWord(line, &at) orelse return .not_mine;
    const kind: Kind = if (std.mem.eql(u8, command, "cd")) .cd else if (std.mem.eql(u8, command, "ls")) .ls else return .not_mine;

    const body = line[at..];
    if (body.len == 0) return .none;

    var target: []const u8 = "";
    var pending: ?[]const u8 = null;
    var word_at: usize = 0;
    while (nextWord(body, &word_at)) |word| {
        if (pending) |earlier| {
            if (!shortOption(earlier)) return .none;
        }
        pending = word;
    }
    if (pending) |last| {
        if (isBlank(body[body.len - 1])) {
            if (!shortOption(last)) return .none;
        } else {
            target = last;
        }
    }

    if (target.len > 0 and target[0] == '-') return .none;
    const slash = std.mem.lastIndexOfScalar(u8, target, '/');
    const typed_dir = if (slash) |i| target[0 .. i + 1] else "";
    const typed_name = if (slash) |i| target[i + 1 ..] else target;
    if (slash == null) {
        // A word with no `/` names an entry of the current directory, so a leading `~` is a home this source cannot expand without one.
        if (typed_name.len > 0 and typed_name[0] == '~') return .none;
        return .{ .want = .{ .kind = kind, .typed_dir = "", .typed_name = typed_name, .read_prefix = "", .read_dir = "." } };
    }
    if (typed_dir[0] == '~') {
        // `~user/dir` is another account's home and an unset `HOME` leaves `~/dir` unresolved, so neither directory is opened.
        if (typed_dir[1] != '/' or home.len == 0) return .none;
        return .{ .want = .{ .kind = kind, .typed_dir = typed_dir, .typed_name = typed_name, .read_prefix = home, .read_dir = typed_dir[1..] } };
    }
    return .{ .want = .{ .kind = kind, .typed_dir = typed_dir, .typed_name = typed_name, .read_prefix = "", .read_dir = typed_dir } };
}

/// The most names one listing keeps; at the cap a name that sorts before the largest kept name replaces it, so the kept set is the bytewise-smallest seen whatever order the directory returned.
pub const max_entries: usize = 64;

/// The byte budget for the kept names, so a directory of long names cannot grow the listing past it; a name that does not fit is dropped whole.
pub const max_listing_bytes: usize = 4096;

/// The bounded accumulator for one directory listing: admissible frames are kept in bytewise order, up to `max_entries` names within `max_listing_bytes` bytes, so a directory is never buffered whole and a full listing is deterministic.
/// A name longer than `policy.ghost_max_bytes` is skipped, never clipped; entry slices stay valid until the next `feed`.
pub const Listing = struct {
    bytes: [max_listing_bytes]u8 = undefined,
    ends: [max_entries]usize = undefined,
    dirs: [max_entries]bool = undefined,
    count: usize = 0,
    /// Set once the helper's stream has ended, which makes the listing final.
    ended: bool = false,
};

fn usedBytes(l: *const Listing) usize {
    return if (l.count == 0) 0 else l.ends[l.count - 1];
}

fn add(l: *Listing, frame: listing.Frame) void {
    if (frame.name.len > policy.ghost_max_bytes) return;
    if (!listing.admissible(frame.name)) return;

    // Entries stay in bytewise order, so the last one is the largest and the one a smaller name displaces at the cap.
    var at: usize = 0;
    while (at < l.count and std.mem.order(u8, entryAt(l, at).name, frame.name) != .gt) at += 1;
    const evict = l.count >= max_entries;
    if (evict and at == l.count) return;
    const used = usedBytes(l);
    const freed = if (evict) entryAt(l, l.count - 1).name.len else 0;
    if (used - freed + frame.name.len > max_listing_bytes) return;

    const count = if (evict) l.count - 1 else l.count;
    const insert_off = if (at == 0) 0 else l.ends[at - 1];
    var i = count;
    while (i > at) : (i -= 1) {
        l.ends[i] = l.ends[i - 1] + frame.name.len;
        l.dirs[i] = l.dirs[i - 1];
    }
    const tail_len = used - freed - insert_off;
    if (tail_len > 0) std.mem.copyBackwards(u8, l.bytes[insert_off + frame.name.len ..][0..tail_len], l.bytes[insert_off..][0..tail_len]);
    @memcpy(l.bytes[insert_off..][0..frame.name.len], frame.name);
    l.ends[at] = insert_off + frame.name.len;
    l.dirs[at] = frame.is_dir;
    l.count = count + 1;
}

/// Adds one name of the helper's stream to `l`; a null `frame` adds no name, and `stream_ended` records that no name follows.
pub fn feed(l: *Listing, frame: ?listing.Frame, stream_ended: bool) void {
    if (frame) |f| add(l, f);
    l.ended = l.ended or stream_ended;
}

fn entryAt(l: *const Listing, i: usize) listing.Frame {
    const start = if (i == 0) 0 else l.ends[i - 1];
    return .{ .name = l.bytes[start..l.ends[i]], .is_dir = l.dirs[i] };
}

/// The best stored entry for `req`: `cd` accepts directories only, `ls` ranks directories ahead of files, bytewise order decides within each group, and an entry whose added suffix would exceed `policy.ghost_max_bytes` is passed over.
/// Null when no stored entry matches; the slice is valid until the next `feed`.
pub fn select(l: *const Listing, req: Request) ?listing.Frame {
    var best: ?listing.Frame = null;
    var i: usize = 0;
    while (i < l.count) : (i += 1) {
        const frame = entryAt(l, i);
        if (!matches(req, frame)) continue;
        if (best) |current| {
            if (beats(current, req.kind, frame)) best = frame;
        } else {
            best = frame;
        }
    }
    return best;
}

fn matches(req: Request, frame: listing.Frame) bool {
    if (req.kind == .cd and !frame.is_dir) return false;
    if (!std.mem.startsWith(u8, frame.name, req.typed_name)) return false;
    const suffix_bytes = frame.name.len - req.typed_name.len + @as(usize, @intFromBool(frame.is_dir));
    return suffix_bytes <= policy.ghost_max_bytes;
}

/// Whether `frame` beats `current`: for `ls` a directory beats a file, and bytewise order decides within a kind; `cd` keeps directories alone, so bytewise order decides there too.
fn beats(current: listing.Frame, kind: Kind, frame: listing.Frame) bool {
    if (kind == .ls and frame.is_dir != current.is_dir) return frame.is_dir;
    return std.mem.order(u8, frame.name, current.name) == .lt;
}

/// The whole candidate line, written into `buf`: the typed line's bytes before the target word, the typed directory, the name and a `/` for a directory, so the candidate starts byte-for-byte with what the user typed.
/// Null when the candidate and its sentinel do not fit `buf`, because a clipped candidate would put a wrong path on the prompt.
pub fn assemble(buf: []u8, line: []const u8, req: Request, frame: listing.Frame) ?[:0]const u8 {
    std.debug.assert(std.mem.startsWith(u8, frame.name, req.typed_name));
    const word_bytes = req.typed_dir.len + req.typed_name.len;
    std.debug.assert(line.len >= word_bytes);
    const keep_bytes = line.len - word_bytes;
    std.debug.assert(std.mem.startsWith(u8, line[keep_bytes..], req.typed_dir) and std.mem.endsWith(u8, line, req.typed_name));
    const marker_bytes: usize = @intFromBool(frame.is_dir);
    const total = keep_bytes + req.typed_dir.len + frame.name.len + marker_bytes;
    if (total + 1 > buf.len) return null;

    @memcpy(buf[0..keep_bytes], line[0..keep_bytes]);
    var at = keep_bytes;
    @memcpy(buf[at..][0..req.typed_dir.len], req.typed_dir);
    at += req.typed_dir.len;
    @memcpy(buf[at..][0..frame.name.len], frame.name);
    at += frame.name.len;
    if (frame.is_dir) {
        buf[at] = listing.dir_marker;
        at += 1;
    }
    buf[at] = 0;
    return buf[0..at :0];
}

/// Whether a listing that has waited `waited` keystrokes without an answer is abandoned; the count is keystrokes rather than time, so no clock is read.
pub fn giveUp(waited: usize) bool {
    return waited >= give_up_keystrokes;
}

/// The request `line` makes, or null when it is `not_mine` or `none`, so a test states only the request it expects.
fn want(line: []const u8, home: []const u8) ?Request {
    return switch (request(line, home)) {
        .want => |r| r,
        else => null,
    };
}

/// Runs a typed line through the whole path: request, a listing over `stream` name by name, then the assembled candidate line.
fn complete(buf: []u8, line: []const u8, home: []const u8, stream: []const u8) ?[:0]const u8 {
    const req = want(line, home) orelse return null;
    var state: Listing = .{};
    var at: usize = 0;
    while (listing.nextName(stream, &at)) |frame| feed(&state, frame, false);
    feed(&state, null, true);
    return assemble(buf, line, req, select(&state, req) orelse return null);
}

/// Selects and assembles against an existing listing, so a test reuses one listing for several typed lines.
fn completeWith(buf: []u8, line: []const u8, home: []const u8, state: *const Listing) ?[:0]const u8 {
    const req = want(line, home) orelse return null;
    return assemble(buf, line, req, select(state, req) orelse return null);
}

test "only a cd or ls first word is this source's" {
    const home = "/home/u";
    try std.testing.expectEqual(Outcome.not_mine, request("", home));
    try std.testing.expectEqual(Outcome.not_mine, request("   ", home));
    try std.testing.expectEqual(Outcome.not_mine, request("echo cd ", home));
    try std.testing.expectEqual(Outcome.not_mine, request("cdx foo", home));
    try std.testing.expectEqual(Outcome.not_mine, request("lsof ", home));
    try std.testing.expectEqual(Outcome.not_mine, request("LS a", home));

    // A bare `cd` or `ls` is still this source's line, so no other source answers it, and it has no word to complete yet.
    try std.testing.expectEqual(Outcome.none, request("cd", home));
    try std.testing.expectEqual(Outcome.none, request("  ls", home));

    // Leading whitespace before the first word is bash's to allow, so the source skips it.
    try std.testing.expect(want("  cd foo", home) != null);
    try std.testing.expect(want("\tls a", home) != null);
}

test "a request keeps the typed directory and names the directory to read" {
    const home = "/home/u";
    const cases = [_]struct { line: []const u8, kind: Kind, typed_dir: []const u8, typed_name: []const u8, read_prefix: []const u8, read_dir: []const u8 }{
        .{ .line = "cd ", .kind = .cd, .typed_dir = "", .typed_name = "", .read_prefix = "", .read_dir = "." },
        .{ .line = "  cd   ", .kind = .cd, .typed_dir = "", .typed_name = "", .read_prefix = "", .read_dir = "." },
        .{ .line = "cd b", .kind = .cd, .typed_dir = "", .typed_name = "b", .read_prefix = "", .read_dir = "." },
        .{ .line = "cd\tb", .kind = .cd, .typed_dir = "", .typed_name = "b", .read_prefix = "", .read_dir = "." },
        .{ .line = "cd apple/", .kind = .cd, .typed_dir = "apple/", .typed_name = "", .read_prefix = "", .read_dir = "apple/" },
        .{ .line = "cd src/ma", .kind = .cd, .typed_dir = "src/", .typed_name = "ma", .read_prefix = "", .read_dir = "src/" },
        .{ .line = "cd ./x", .kind = .cd, .typed_dir = "./", .typed_name = "x", .read_prefix = "", .read_dir = "./" },
        .{ .line = "cd ../x", .kind = .cd, .typed_dir = "../", .typed_name = "x", .read_prefix = "", .read_dir = "../" },
        .{ .line = "cd /tmp/a", .kind = .cd, .typed_dir = "/tmp/", .typed_name = "a", .read_prefix = "", .read_dir = "/tmp/" },
        .{ .line = "cd ~/d", .kind = .cd, .typed_dir = "~/", .typed_name = "d", .read_prefix = home, .read_dir = "/" },
        .{ .line = "cd ~/src/ma", .kind = .cd, .typed_dir = "~/src/", .typed_name = "ma", .read_prefix = home, .read_dir = "/src/" },
        .{ .line = "ls a", .kind = .ls, .typed_dir = "", .typed_name = "a", .read_prefix = "", .read_dir = "." },
        .{ .line = "ls src/ma", .kind = .ls, .typed_dir = "src/", .typed_name = "ma", .read_prefix = "", .read_dir = "src/" },
    };
    for (cases) |case| {
        const req = want(case.line, home) orelse return error.NoRequest;
        try std.testing.expectEqual(case.kind, req.kind);
        try std.testing.expectEqualStrings(case.typed_dir, req.typed_dir);
        try std.testing.expectEqualStrings(case.typed_name, req.typed_name);
        try std.testing.expectEqualStrings(case.read_prefix, req.read_prefix);
        try std.testing.expectEqualStrings(case.read_dir, req.read_dir);
    }
}

test "short option words are skipped and only the last word is completed" {
    const home = "/home/u";
    const cases = [_]struct { line: []const u8, typed_dir: []const u8, typed_name: []const u8, read_dir: []const u8 }{
        .{ .line = "ls -l ", .typed_dir = "", .typed_name = "", .read_dir = "." },
        .{ .line = "ls -la ", .typed_dir = "", .typed_name = "", .read_dir = "." },
        .{ .line = "ls -l -a ", .typed_dir = "", .typed_name = "", .read_dir = "." },
        .{ .line = "ls -l a", .typed_dir = "", .typed_name = "a", .read_dir = "." },
        .{ .line = "ls -l src/ma", .typed_dir = "src/", .typed_name = "ma", .read_dir = "src/" },
        .{ .line = "cd -P ", .typed_dir = "", .typed_name = "", .read_dir = "." },
    };
    for (cases) |case| {
        const req = want(case.line, home) orelse return error.NoRequest;
        try std.testing.expectEqualStrings(case.typed_dir, req.typed_dir);
        try std.testing.expectEqualStrings(case.typed_name, req.typed_name);
        try std.testing.expectEqualStrings(case.read_dir, req.read_dir);
    }
}

test "a long option, a stray operand and an unexpandable tilde are not handled" {
    const home = "/home/u";
    const cases = [_][]const u8{
        // A long option and the argument of a short one are words the source cannot account for.
        "ls --color=auto ",
        "ls -I pattern ",
        "ls -- ",
        "ls -",
        // `cd` takes one operand, so a second operand word is a line the source will not guess at.
        "cd foo bar ",
        "ls foo ",
        // A target word that is an option is not a path.
        "ls -l",
        "cd -",
        "cd -P",
        "ls -la",
        // `~`, `~user` and a `~` with no `HOME` name a directory a word alone does not spell.
        "cd ~",
        "cd ~user/",
        "cd ~user/x",
        "ls ~",
    };
    for (cases) |line| {
        try std.testing.expectEqual(Outcome.none, request(line, home));
    }
    try std.testing.expectEqual(Outcome.none, request("cd ~/x", ""));
    try std.testing.expectEqual(Outcome.none, request("ls ~/x", ""));
}

test "the example directory completes each typed word to the name the operator expects" {
    const home = "/home/u";
    const top = "apple/\x00banana/\x00cherry/\x00aardvark.txt\x00advanced.txt\x00monkey.txt\x00";
    const apple = "eggplant/\x00eat.txt\x00durian.txt\x00";
    var buf: [128]u8 = undefined;

    try std.testing.expectEqualStrings("cd apple/", complete(&buf, "cd ", home, top).?);
    try std.testing.expectEqualStrings("cd banana/", complete(&buf, "cd b", home, top).?);
    try std.testing.expectEqualStrings("cd apple/eggplant/", complete(&buf, "cd apple/", home, apple).?);
    try std.testing.expectEqualStrings("ls apple/", complete(&buf, "ls a", home, top).?);

    // No directory matches `aa`, so the first matching file in bytewise order wins, and a file gets no directory marker.
    try std.testing.expectEqualStrings("ls aardvark.txt", complete(&buf, "ls aa", home, top).?);

    // Inside `apple/`, a directory still ranks ahead of a file, and `cd` offers no file at all.
    try std.testing.expectEqualStrings("ls apple/eggplant/", complete(&buf, "ls apple/e", home, apple).?);
    try std.testing.expectEqualStrings("ls apple/durian.txt", complete(&buf, "ls apple/du", home, apple).?);
    try std.testing.expect(complete(&buf, "cd apple/du", home, apple) == null);

    // The hint draws what the candidate adds to the typed line.
    try std.testing.expectEqualStrings("anana/", policy.ghostSuffix("cd b", complete(&buf, "cd b", home, top).?).?);
    try std.testing.expectEqualStrings("pple/", policy.ghostSuffix("ls a", complete(&buf, "ls a", home, top).?).?);
    try std.testing.expectEqualStrings("rdvark.txt", policy.ghostSuffix("ls aa", complete(&buf, "ls aa", home, top).?).?);
}

test "one listing answers several successive prefixes" {
    const home = "/home/u";
    const top = "apple/\x00banana/\x00cherry/\x00aardvark.txt\x00advanced.txt\x00monkey.txt\x00";
    var state: Listing = .{};
    var at: usize = 0;
    while (listing.nextName(top, &at)) |frame| feed(&state, frame, false);
    feed(&state, null, true);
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

    // The directory arrives last and still beats both files, and bytewise order decides between the two files.
    const scrambled = "monkey.txt\x00aardvark.txt\x00advanced.txt\x00cherry/\x00apple/\x00";
    try std.testing.expectEqualStrings("ls apple/", complete(&buf, "ls ", home, scrambled).?);
    const files = "monkey.txt\x00advanced.txt\x00aardvark.txt\x00";
    try std.testing.expectEqualStrings("ls aardvark.txt", complete(&buf, "ls ", home, files).?);

    // `cd` offers no file at all, so a listing of files alone yields nothing.
    try std.testing.expect(complete(&buf, "cd ", home, files) == null);
    try std.testing.expectEqualStrings("cd apple/", complete(&buf, "cd ", home, "aardvark.txt\x00apple/\x00").?);
}

test "a name the allowlist rejects is never offered" {
    const req = want("ls ", "/home/u").?;
    const rejected = [_]listing.Frame{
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
    var state: Listing = .{};
    for (rejected) |frame| {
        feed(&state, frame, false);
        try std.testing.expect(select(&state, req) == null);
    }
}

test "a candidate past the suffix cap is skipped and never clipped" {
    const req = want("ls ", "/home/u").?;
    var long_name: [policy.ghost_max_bytes]u8 = undefined;
    @memset(&long_name, 'a');

    // A directory name of exactly the cap contributes one byte more than the cap, so it is dropped whole.
    var dir_state: Listing = .{};
    feed(&dir_state, .{ .name = &long_name, .is_dir = true }, true);
    try std.testing.expect(select(&dir_state, req) == null);

    // A directory name one byte shorter reaches the cap exactly and is offered whole.
    feed(&dir_state, .{ .name = long_name[0 .. policy.ghost_max_bytes - 1], .is_dir = true }, false);
    const dir = select(&dir_state, req).?;
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes - 1), dir.name.len);
    try std.testing.expect(dir.is_dir);

    // A file name of the cap itself adds no marker, so it fits and is offered whole.
    var file_state: Listing = .{};
    feed(&file_state, .{ .name = &long_name, .is_dir = false }, true);
    const file = select(&file_state, req).?;
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes), file.name.len);
    try std.testing.expect(!file.is_dir);
}

test "a name over the hint cap is skipped at the listing and never half-copied" {
    const home = "/home/u";
    var state: Listing = .{};
    var long_name: [policy.ghost_max_bytes + 1]u8 = @splat('a');
    feed(&state, .{ .name = &long_name, .is_dir = false }, true);
    var buf: [128]u8 = undefined;
    try std.testing.expect(completeWith(&buf, "ls a", home, &state) == null);

    feed(&state, .{ .name = long_name[0..policy.ghost_max_bytes], .is_dir = false }, false);
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes), select(&state, want("ls a", home).?).?.name.len);
}

test "a listing past the entry cap still yields the matching name within it" {
    const home = "/home/u";
    var state: Listing = .{};
    feed(&state, .{ .name = "apple", .is_dir = true }, false);
    for (0..max_entries - 1) |_| feed(&state, .{ .name = "zzz.txt", .is_dir = false }, false);

    // A smaller name arriving at the cap displaces the largest kept entry rather than being dropped, so `apple` remains and `aaaa` now outranks it.
    feed(&state, .{ .name = "aaaa", .is_dir = true }, false);
    feed(&state, null, true);
    var buf: [128]u8 = undefined;
    try std.testing.expectEqual(@as(usize, max_entries), state.count);
    try std.testing.expectEqualStrings("ls aaaa/", completeWith(&buf, "ls a", home, &state).?);
    try std.testing.expectEqualStrings("ls apple/", completeWith(&buf, "ls ap", home, &state).?);
    try std.testing.expectEqualStrings("ls zzz.txt", completeWith(&buf, "ls z", home, &state).?);
    try std.testing.expect(completeWith(&buf, "ls xyz", home, &state) == null);
}

test "the entry cap keeps the bytewise-smallest names whatever order they arrive in" {
    const home = "/home/u";
    const req = want("ls ", home).?;
    var late: Listing = .{};
    var early: Listing = .{};
    feed(&early, .{ .name = "aardvark", .is_dir = false }, false);
    var names: [max_entries - 1][4]u8 = undefined;
    for (0..max_entries - 1) |i| {
        names[i] = .{ 'z', @intCast('0' + i / 10), @intCast('0' + i % 10), 'z' };
        const frame = listing.Frame{ .name = &names[i], .is_dir = false };
        feed(&early, frame, false);
        feed(&late, frame, false);
    }
    // One listing saw the smallest name first and the other met it only after the cap was full: both keep it, and a larger name after the cap changes nothing.
    feed(&late, .{ .name = "aardvark", .is_dir = false }, true);
    feed(&early, null, true);
    try std.testing.expectEqualStrings("aardvark", select(&late, req).?.name);
    try std.testing.expectEqualStrings("aardvark", select(&early, req).?.name);
    try std.testing.expectEqual(@as(usize, max_entries), late.count);
    feed(&late, .{ .name = "zzzz", .is_dir = false }, false);
    try std.testing.expectEqualStrings("aardvark", select(&late, req).?.name);
    try std.testing.expectEqual(@as(usize, max_entries), late.count);
}

test "a listing past the byte budget drops a name whole rather than clipping it" {
    const home = "/home/u";
    var state: Listing = .{};
    var filler: [policy.ghost_max_bytes]u8 = @splat('a');
    const whole: usize = 7;
    const partial: usize = 506;
    for (0..whole) |_| feed(&state, .{ .name = &filler, .is_dir = false }, false);
    feed(&state, .{ .name = filler[0..partial], .is_dir = false }, false);
    const remaining = max_listing_bytes - whole * policy.ghost_max_bytes - partial;

    // A name longer than the budget left cannot straddle it, so no prefix of it is stored, while one that fits is kept whole.
    var crossing: [policy.ghost_max_bytes]u8 = @splat('b');
    var fitting: [policy.ghost_max_bytes]u8 = @splat('c');
    if (remaining <= 4) return error.BudgetTooSmall;
    feed(&state, .{ .name = crossing[0 .. remaining + 4], .is_dir = false }, false);
    feed(&state, .{ .name = fitting[0..remaining], .is_dir = false }, true);
    try std.testing.expect(select(&state, want("ls b", home).?) == null);
    const kept = select(&state, want("ls c", home).?) orelse return error.ExpectedMatch;
    try std.testing.expectEqual(remaining, kept.name.len);
    for (kept.name) |byte| try std.testing.expectEqual(@as(u8, 'c'), byte);
}

test "a listing accumulates across the feeds as the helper's bytes arrive" {
    const req = want("ls ", "/home/u").?;
    const stream = "monkey.txt\x00aardvark.txt\x00apple/\x00banana/";
    var state: Listing = .{};
    var at: usize = 0;

    feed(&state, listing.nextName(stream, &at).?, false);
    try std.testing.expectEqualStrings("monkey.txt", select(&state, req).?.name);
    try std.testing.expect(!state.ended);

    feed(&state, listing.nextName(stream, &at).?, false);
    try std.testing.expectEqualStrings("aardvark.txt", select(&state, req).?.name);

    feed(&state, listing.nextName(stream, &at).?, false);
    const apple = select(&state, req).?;
    try std.testing.expectEqualStrings("apple", apple.name);
    try std.testing.expect(apple.is_dir);

    // The last frame is still split across two reads, so the listing sees no name for it and keeps the best it holds.
    try std.testing.expect(listing.nextName(stream, &at) == null);
    feed(&state, null, false);
    try std.testing.expect(!state.ended);
    try std.testing.expectEqualStrings("apple", select(&state, req).?.name);

    // Once the helper's stream ends the listing reports it, and the ended mark is not cleared by a later feed.
    feed(&state, null, true);
    try std.testing.expect(state.ended);
    feed(&state, null, false);
    try std.testing.expect(state.ended);
}

test "the candidate line repeats the typed bytes and is never clipped to fit" {
    const home = "/home/u";
    const req = want("  cd src/ma", home).?;
    const frame = listing.Frame{ .name = "main.zig", .is_dir = false };
    var buf: [64]u8 = undefined;

    // The leading spaces, the command and the typed directory come through byte for byte, and the sentinel leaves the hint a suffix to draw.
    const line = assemble(&buf, "  cd src/ma", req, frame).?;
    try std.testing.expectEqualStrings("  cd src/main.zig", line);
    try std.testing.expectEqualStrings("in.zig", policy.ghostSuffix("  cd src/ma", line).?);

    // The candidate takes 17 bytes plus its sentinel, so one byte short refuses rather than clips.
    try std.testing.expect(assemble(buf[0..17], "  cd src/ma", req, frame) == null);
    try std.testing.expectEqualStrings("  cd src/main.zig", assemble(buf[0..18], "  cd src/ma", req, frame).?);

    // A file whose name the typed word already spells adds nothing to the line, so the hint has no suffix to draw.
    const exact = listing.Frame{ .name = "apple", .is_dir = false };
    const listed = want("ls apple", home).?;
    try std.testing.expect(policy.ghostSuffix("ls apple", assemble(&buf, "ls apple", listed, exact).?) == null);
}

test "a listing that waits too many keystrokes is abandoned" {
    try std.testing.expectEqual(@as(usize, 32), give_up_keystrokes);
    try std.testing.expect(!giveUp(0));
    try std.testing.expect(!giveUp(give_up_keystrokes - 1));
    try std.testing.expect(giveUp(give_up_keystrokes));
    try std.testing.expect(giveUp(give_up_keystrokes + 1));
}
