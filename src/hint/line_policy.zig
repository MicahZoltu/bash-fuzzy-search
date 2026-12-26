//! The `cd`/`ls` path source's line policy: which lines it owns, how the last word splits into a directory and a partial name, and the key a listing for that word is held under.
//! Pure: a line arrives as plain bytes, so the cache, the helper child and the clock stay with the caller, and the names a listing offers live in `candidates.zig`.

const std = @import("std");
const candidates = @import("candidates.zig");

pub const Kind = enum {
    cd,
    ls,
};

pub const Request = struct {
    kind: Kind,
    /// The bytes of the typed word before its partial name, kept verbatim so the candidate line starts byte-for-byte with them.
    typed_dir: []const u8,
    /// The partial name a candidate must start with; empty when the line ends in a space.
    typed_name: []const u8,
    /// The first half of the directory the helper opens: `home` when the typed word starts with `~`, and empty otherwise.
    read_prefix: []const u8,
    /// The second half of the directory the helper opens, so it reads `read_prefix ++ read_dir`: the typed directory without its `~`, or `.` when the word names no directory.
    read_dir: []const u8,

    /// The two halves of the key a listing for this request is held under, `read_prefix ++ read_dir`, so the functions below are the only place that split is stated and the cache writes, bounds and compares a key without restating it.
    fn keyHalves(self: Request) [2][]const u8 {
        return .{ self.read_prefix, self.read_dir };
    }

    fn keyLen(self: Request) usize {
        const halves = self.keyHalves();
        return halves[0].len + halves[1].len;
    }

    /// Whether the key, NUL-terminated, fits a buffer of `buf_len` bytes: the one bound `keyWrite` refuses a buffer that fails.
    pub fn keyFits(self: Request, buf_len: usize) bool {
        return self.keyLen() < buf_len;
    }

    /// Writes the key into `buf` as a NUL-terminated text buffer and returns it, or null when the key and its NUL do not fit `buf`.
    pub fn keyWrite(self: Request, buf: []u8) ?[:0]u8 {
        if (!self.keyFits(buf.len)) return null;
        const halves = self.keyHalves();
        @memcpy(buf[0..halves[0].len], halves[0]);
        @memcpy(buf[halves[0].len..][0..halves[1].len], halves[1]);
        buf[halves[0].len + halves[1].len] = 0;
        return buf[0 .. halves[0].len + halves[1].len :0];
    }

    /// Whether `key` is this request's key byte for byte, without building it.
    pub fn keyIs(self: Request, key: []const u8) bool {
        const halves = self.keyHalves();
        if (key.len != halves[0].len + halves[1].len) return false;
        if (!std.mem.eql(u8, key[0..halves[0].len], halves[0])) return false;
        return std.mem.eql(u8, key[halves[0].len..], halves[1]);
    }
};

/// A line this source owns carried together with the request it makes, because a candidate is assembled from both.
/// `request` builds the pair with `line` ending in `typed_dir ++ typed_name`, but the type does not hold a caller to it, so `candidates.assemble` re-checks both halves and refuses a pair that disagrees rather than trusting it.
pub const Wanted = struct {
    line: []const u8,
    req: Request,
};

/// What `request` makes of a typed line.
pub const Outcome = union(enum) {
    /// The first word is neither `cd` nor `ls`, so the source owns nothing here.
    not_mine,
    /// A `cd` or `ls` line this source owns but will not answer, so no other source may answer it either.
    none,
    want: Wanted,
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
fn nextBlankWord(line: []const u8, at: *usize) ?[]const u8 {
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

/// What the typed line asks of the source: the last word is the typed word, and every word before it must be a short option, so a long option, a stray operand or a typed word starting with `-` is `none`.
/// A line whose first word is `cd` or `ls` is never `not_mine`, so no other source answers it; a bare `cd` or `ls`, with no word started, is `none`.
/// The typed directory reaches the kernel as typed, so a `..` component inside it resolves physically against the process's real cwd, while bash's `cd` resolves `..` logically against `$PWD`: when `$PWD` holds a symlinked component, a `cd ../` hint lists the physical parent's entries and bash would `cd` into the logical parent's.
/// The divergence needs that `..` component and that symlinked `$PWD`, and it changes only which directory the suggestion was drawn from, since the text put on the prompt is the same one bash runs; `cd -L ` takes the same logical path as plain `cd` and diverges the same way, while `ls ` and `cd -P ` resolve physically and match the hint.
/// A typed word with no `/` diverges the same way while `CDPATH` is set: the listing source is `.`, while bash's `cd` consults `CDPATH` first and may enter `$CDPATH_i/word` while the hint listed `./`, though `ls ` never consults `CDPATH` and matches the hint.
pub fn request(line: []const u8, home: []const u8) Outcome {
    var at: usize = 0;
    const command = nextBlankWord(line, &at) orelse return .not_mine;
    const kind: Kind = if (std.mem.eql(u8, command, "cd")) .cd else if (std.mem.eql(u8, command, "ls")) .ls else return .not_mine;

    const body = line[at..];
    if (body.len == 0) return .none;

    var target: []const u8 = "";
    var pending: ?[]const u8 = null;
    var word_at: usize = 0;
    while (nextBlankWord(body, &word_at)) |word| {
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
        return .{ .want = .{ .line = line, .req = .{ .kind = kind, .typed_dir = "", .typed_name = typed_name, .read_prefix = "", .read_dir = "." } } };
    }
    if (typed_dir[0] == '~') {
        // `~user/dir` is another account's home and an unset `HOME` leaves `~/dir` unresolved, so neither directory is opened.
        if (typed_dir[1] != '/' or home.len == 0) return .none;
        // The leading `~/` is the one expansion this source resolves itself, opening `home` as bash expands the tilde; every byte after it must still be literal, so no later byte can expand to a different directory.
        if (!candidates.admissibleDir(typed_dir[1..])) return .none;
        return .{ .want = .{ .line = line, .req = .{ .kind = kind, .typed_dir = typed_dir, .typed_name = typed_name, .read_prefix = home, .read_dir = typed_dir[1..] } } };
    }
    if (!candidates.admissibleDir(typed_dir)) return .none;
    return .{ .want = .{ .line = line, .req = .{ .kind = kind, .typed_dir = typed_dir, .typed_name = typed_name, .read_prefix = "", .read_dir = typed_dir } } };
}

const line_request = @import("../testing/line_request.zig");

test "only a cd or ls first word is this source's" {
    const home = "/home/u";
    try std.testing.expectEqual(Outcome.not_mine, request("", home));
    try std.testing.expectEqual(Outcome.not_mine, request("   ", home));
    try std.testing.expectEqual(Outcome.not_mine, request("echo cd ", home));
    try std.testing.expectEqual(Outcome.not_mine, request("cdx foo", home));
    try std.testing.expectEqual(Outcome.not_mine, request("lsof ", home));
    try std.testing.expectEqual(Outcome.not_mine, request("LS a", home));

    try std.testing.expectEqual(Outcome.none, request("cd", home));
    try std.testing.expectEqual(Outcome.none, request("  ls", home));

    try std.testing.expect(line_request.want("  cd foo", home) != null);
    try std.testing.expect(line_request.want("\tls a", home) != null);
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
        const wanted = line_request.want(case.line, home) orelse return error.NoRequest;
        const req = wanted.req;

        try std.testing.expectEqualStrings(case.line, wanted.line);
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
        const req = (line_request.want(case.line, home) orelse return error.NoRequest).req;
        try std.testing.expectEqualStrings(case.typed_dir, req.typed_dir);
        try std.testing.expectEqualStrings(case.typed_name, req.typed_name);
        try std.testing.expectEqualStrings(case.read_dir, req.read_dir);
    }
}

test "a long option, a stray operand and an unexpandable tilde are not handled" {
    const home = "/home/u";
    const cases = [_][]const u8{
        "ls --color=auto ",
        "ls -I pattern ",
        "ls -- ",
        "ls -",
        "cd foo bar ",
        "ls foo ",
        "ls -l",
        "cd -",
        "cd -P",
        "ls -la",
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

test "a directory word bash would expand or quote offers no hint" {
    const home = "/home/u";
    const cases = [_][]const u8{
        "cd $HOME/",
        "cd foo/$HOME/",
        "cd foo/${HOME}/",
        "cd foo/a*/",
        "cd foo/a?/",
        "cd foo/a[b]/",
        "cd foo/a{b,c}/",
        "cd foo/a;b/",
        "cd foo/a'b/",
        "cd foo/a\"b/",
        "cd foo/a\\b/",
        "cd foo/~bar/",
        "cd foo/`id`/",
        "cd foo/a|b/",
        "cd foo/a&b/",
        "cd foo/a=b/",
        "cd ~/$HOME/",
        "cd ~/a*/",
        "cd ~/foo/~bar/",
        "ls $HOME/",
        "ls foo/$(id)/",
    };
    for (cases) |line| {
        try std.testing.expectEqual(Outcome.none, request(line, home));
    }

    // Relative, absolute, parent and current-directory forms stay literal and are still handled.
    for ([_][]const u8{ "cd foo/bar", "cd /usr/lo", "cd ../", "cd ./", "ls ../x", "ls ./x" }) |line| {
        try std.testing.expect(line_request.want(line, home) != null);
    }

    // A leading `~/` stays handled because it resolves to the same HOME the helper opens; a tilde anywhere else is rejected.
    try std.testing.expect(line_request.want("cd ~/src/ma", home) != null);
    try std.testing.expectEqual(Outcome.none, request("cd foo/~bar/x", home));
}

test "the key a listing is held under is the directory the helper opens" {
    var buf: [16]u8 = undefined;

    const here = line_request.want("cd a", "/home/u").?.req;
    try std.testing.expectEqualStrings(".", here.keyWrite(&buf).?);
    try std.testing.expectEqual(@as(usize, 1), here.keyLen());
    try std.testing.expect(here.keyFits(2));
    try std.testing.expect(!here.keyFits(1));
    try std.testing.expect(here.keyIs("."));
    try std.testing.expect(!here.keyIs("src/"));

    const relative = line_request.want("cd src/x", "/home/u").?.req;
    try std.testing.expectEqualStrings("src/", relative.keyWrite(&buf).?);
    try std.testing.expect(relative.keyIs("src/"));
    try std.testing.expect(!relative.keyIs("./src/"));

    const tilde = line_request.want("cd ~/src/x", "/home/u").?.req;
    try std.testing.expectEqualStrings("/home/u/src/", tilde.keyWrite(&buf).?);
    try std.testing.expectEqual(@as(usize, 12), tilde.keyLen());
    try std.testing.expect(tilde.keyIs("/home/u/src/"));
    try std.testing.expect(!tilde.keyIs("/home/u//src/"));

    var small: [5]u8 = undefined;
    try std.testing.expectEqualStrings("src/", relative.keyWrite(&small).?);
    try std.testing.expect(relative.keyWrite(small[0..4]) == null);
    try std.testing.expect(!relative.keyFits(4));
    try std.testing.expect(relative.keyFits(5));
}
