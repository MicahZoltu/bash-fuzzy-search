//! The `cd`/`ls` path source's policy: which lines it owns, how the last word splits into a directory and a partial name, which name wins, how the candidate line is built, and when to give up on a listing.
//! Pure: a listing arrives as names fed one at a time, so the helper child, the pipe and the clock stay with the caller.

const std = @import("std");
const listing = @import("../dir/listing.zig");
const policy = @import("policy.zig");

/// The command the line starts with.
pub const Kind = enum { cd, ls };

/// The keystrokes a listing may go unanswered before the hint gives up on it, so a helper that never answers leaves no hint pending forever.
pub const give_up_keystrokes: usize = 3;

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

/// The bounded state of one listing: the best name seen so far, so a directory is never buffered whole and the fold allocates nothing.
/// `name_len == 0` means no admissible name has matched, because `admissible` rejects an empty name.
pub const Fold = struct {
    name: [policy.ghost_max_bytes]u8 = undefined,
    name_len: usize = 0,
    is_dir: bool = false,
    /// Set once the helper's stream has ended, which makes the name the fold holds final.
    ended: bool = false,
};

/// Folds one name of the helper's stream into `fold`, keeping it when it beats the name held; a null `frame` feeds no name, and `stream_ended` records that no name follows.
pub fn feed(fold: *Fold, req: Request, frame: ?listing.Frame, stream_ended: bool) void {
    if (frame) |f| keep(fold, req, f);
    fold.ended = fold.ended or stream_ended;
}

fn keep(fold: *Fold, req: Request, frame: listing.Frame) void {
    if (!listing.admissible(frame.name)) return;
    if (req.kind == .cd and !frame.is_dir) return;
    if (!std.mem.startsWith(u8, frame.name, req.typed_name)) return;
    const suffix_bytes = frame.name.len - req.typed_name.len + @as(usize, @intFromBool(frame.is_dir));
    if (suffix_bytes > policy.ghost_max_bytes) return;
    if (!beats(fold, req.kind, frame)) return;
    std.debug.assert(frame.name.len <= fold.name.len);
    @memcpy(fold.name[0..frame.name.len], frame.name);
    fold.name_len = frame.name.len;
    fold.is_dir = frame.is_dir;
}

/// Whether `frame` beats the name `fold` holds: for `ls` a directory beats a file, and bytewise order decides within a kind; `cd` keeps directories alone, so bytewise order decides there too.
fn beats(fold: *const Fold, kind: Kind, frame: listing.Frame) bool {
    if (fold.name_len == 0) return true;
    if (kind == .ls and frame.is_dir != fold.is_dir) return frame.is_dir;
    return std.mem.order(u8, frame.name, fold.name[0..fold.name_len]) == .lt;
}

/// The name the fold holds, or null while no admissible name has matched; the slice is valid until the next `feed`.
pub fn candidate(fold: *const Fold) ?listing.Frame {
    if (fold.name_len == 0) return null;
    return .{ .name = fold.name[0..fold.name_len], .is_dir = fold.is_dir };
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

/// Runs a typed line through the whole path: request, fold over `stream` name by name, then the assembled candidate line.
fn complete(buf: []u8, line: []const u8, home: []const u8, stream: []const u8) ?[:0]const u8 {
    const req = want(line, home) orelse return null;
    var fold: Fold = .{};
    var at: usize = 0;
    while (listing.nextName(stream, &at)) |frame| feed(&fold, req, frame, false);
    feed(&fold, req, null, true);
    return assemble(buf, line, req, candidate(&fold) orelse return null);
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
    const apple = "eggplant/\x00durian.txt\x00";
    var buf: [128]u8 = undefined;

    try std.testing.expectEqualStrings("cd apple/", complete(&buf, "cd ", home, top).?);
    try std.testing.expectEqualStrings("cd banana/", complete(&buf, "cd b", home, top).?);
    try std.testing.expectEqualStrings("cd apple/eggplant/", complete(&buf, "cd apple/", home, apple).?);
    try std.testing.expectEqualStrings("ls apple/", complete(&buf, "ls a", home, top).?);

    // No directory matches `aa`, so the first matching file in bytewise order wins, and a file gets no directory marker.
    try std.testing.expectEqualStrings("ls aardvark.txt", complete(&buf, "ls aa", home, top).?);

    // The hint draws what the candidate adds to the typed line.
    try std.testing.expectEqualStrings("anana/", policy.ghostSuffix("cd b", complete(&buf, "cd b", home, top).?).?);
    try std.testing.expectEqualStrings("pple/", policy.ghostSuffix("ls a", complete(&buf, "ls a", home, top).?).?);
    try std.testing.expectEqualStrings("rdvark.txt", policy.ghostSuffix("ls aa", complete(&buf, "ls aa", home, top).?).?);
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
    var fold: Fold = .{};
    for (rejected) |frame| {
        feed(&fold, req, frame, false);
        try std.testing.expect(candidate(&fold) == null);
    }
}

test "a candidate past the suffix cap is skipped and never clipped" {
    const req = want("ls ", "/home/u").?;
    var long_name: [policy.ghost_max_bytes]u8 = undefined;
    @memset(&long_name, 'a');

    // A directory name of exactly the cap contributes one byte more than the cap, so it is dropped whole.
    var dir_fold: Fold = .{};
    feed(&dir_fold, req, .{ .name = &long_name, .is_dir = true }, true);
    try std.testing.expect(candidate(&dir_fold) == null);

    // A directory name one byte shorter reaches the cap exactly and is offered whole.
    feed(&dir_fold, req, .{ .name = long_name[0 .. policy.ghost_max_bytes - 1], .is_dir = true }, true);
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes - 1), candidate(&dir_fold).?.name.len);
    try std.testing.expect(candidate(&dir_fold).?.is_dir);

    // A file name of the cap itself adds no marker, so it fits and is offered whole.
    var file_fold: Fold = .{};
    feed(&file_fold, req, .{ .name = &long_name, .is_dir = false }, true);
    try std.testing.expectEqual(@as(usize, policy.ghost_max_bytes), candidate(&file_fold).?.name.len);
    try std.testing.expect(!candidate(&file_fold).?.is_dir);
}

test "a listing folds in across the feeds as the helper's bytes arrive" {
    const req = want("ls ", "/home/u").?;
    const stream = "monkey.txt\x00aardvark.txt\x00apple/\x00banana/";
    var fold: Fold = .{};
    var at: usize = 0;

    feed(&fold, req, listing.nextName(stream, &at).?, false);
    try std.testing.expectEqualStrings("monkey.txt", candidate(&fold).?.name);
    try std.testing.expect(!fold.ended);

    feed(&fold, req, listing.nextName(stream, &at).?, false);
    try std.testing.expectEqualStrings("aardvark.txt", candidate(&fold).?.name);

    feed(&fold, req, listing.nextName(stream, &at).?, false);
    try std.testing.expectEqualStrings("apple", candidate(&fold).?.name);
    try std.testing.expect(candidate(&fold).?.is_dir);

    // The last frame is still split across two reads, so the fold sees no name for it and keeps the candidate it holds.
    try std.testing.expect(listing.nextName(stream, &at) == null);
    feed(&fold, req, null, false);
    try std.testing.expect(!fold.ended);
    try std.testing.expectEqualStrings("apple", candidate(&fold).?.name);

    // Once the helper's stream ends the fold reports it, and the ended mark is not cleared by a later feed.
    feed(&fold, req, null, true);
    try std.testing.expect(fold.ended);
    feed(&fold, req, null, false);
    try std.testing.expect(fold.ended);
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
    try std.testing.expect(give_up_keystrokes > 0);
    try std.testing.expect(!giveUp(0));
    try std.testing.expect(!giveUp(give_up_keystrokes - 1));
    try std.testing.expect(giveUp(give_up_keystrokes));
    try std.testing.expect(giveUp(give_up_keystrokes + 1));
}
