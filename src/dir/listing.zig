//! What a directory listing yields: the allowlist a candidate name must pass, the `linux_dirent64` record decode, and the NUL-framed name stream the listing helper writes.
//! Pure: the helper holds every syscall, and each rule here is a decision a test can call with plain bytes.
//! A frame is the name with a trailing `/` when the entry is a directory, so the stream carries the one fact ranking a candidate needs.

const std = @import("std");

/// The byte a directory frame's name ends with; no admissible name holds one, so a frame's last byte tells the two kinds apart.
pub const dir_marker: u8 = '/';

/// `d_type` for a directory, the only type a candidate's ranking and `cd` care about.
pub const dt_dir: u8 = 4;

/// The bytes `linux_dirent64` holds before `d_name`: `d_ino` (8), `d_off` (8), `d_reclen` (2), `d_type` (1).
const dirent_header_bytes = 19;

/// Whether `name` may be offered as a candidate: a positive allowlist of bytes, so a name is dropped whole rather than escaped.
/// That is why quoting needs no case here — a name holding a space, a non-ASCII byte, a quote, `$`, a backtick, `;`, `|`, `&`, `<`, `>`, `*`, `?`, a bracket, a parenthesis, a brace, `#`, `~`, `!`, `\` or `=`, or an empty name, `.`, `..` or a leading `-`, is never a candidate.
pub fn admissible(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (name[0] == '-') return false;
    for (name) |c| {
        const allowed = switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-', '+', '@', ',', '%', ':' => true,
            else => false,
        };
        if (!allowed) return false;
    }
    return true;
}

/// One `linux_dirent64` record decoded from the buffer a `getdents64` call filled.
pub const Dirent = struct {
    name: []const u8,
    d_type: u8,
    /// The record's `d_reclen`: the offset of the next record in the buffer.
    size: usize,
};

/// Decodes one record from the head of `record`, or null when it is malformed — shorter than the fixed header, a `d_reclen` below the header or past the buffer, or a `d_name` with no NUL inside the record — so a walk of the buffer stops instead of looping or reading past it.
pub fn dirent(record: []const u8) ?Dirent {
    if (record.len < dirent_header_bytes) return null;
    const size = std.mem.readInt(u16, record[16..][0..2], .little);
    if (size < dirent_header_bytes or size > record.len) return null;
    const name_field = record[dirent_header_bytes..size];
    const end = std.mem.indexOfScalar(u8, name_field, 0) orelse return null;
    return .{ .name = name_field[0..end], .d_type = record[18], .size = size };
}

/// One name from the helper's stream: `name` without its directory marker, and whether the entry is a directory.
pub const Frame = struct {
    name: []const u8,
    is_dir: bool,
};

/// Decodes the next NUL-framed name from `stream` at `at` and moves `at` past its NUL, or null when the bytes left hold no complete frame, which leaves `at` on the fragment so the caller either appends more bytes or drops it.
pub fn nextName(stream: []const u8, at: *usize) ?Frame {
    if (at.* >= stream.len) return null;
    const rest = stream[at.*..];
    const end = std.mem.indexOfScalar(u8, rest, 0) orelse return null;
    at.* += end + 1;
    const frame = rest[0..end];
    if (frame.len > 0 and frame[frame.len - 1] == dir_marker) return .{ .name = frame[0 .. frame.len - 1], .is_dir = true };
    return .{ .name = frame, .is_dir = false };
}

test "the allowlist accepts only safe name bytes and never a leading dash" {
    const cases = [_]struct { name: []const u8, admissible: bool }{
        .{ .name = "a-b_c.d", .admissible = true },
        .{ .name = "a", .admissible = true },
        .{ .name = "A1.txt", .admissible = true },
        .{ .name = "@x,y%z:w+v", .admissible = true },
        .{ .name = ".config", .admissible = true },
        .{ .name = "a..b", .admissible = true },
        // The allowlist is positive, so every byte outside it drops the name whole whichever metacharacter it is.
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

/// Writes a `linux_dirent64` record naming `name` into the head of `buf` and returns it padded to `reclen` bytes, as the kernel does.
fn putDirent(buf: []u8, name: []const u8, d_type: u8, reclen: usize) []u8 {
    @memset(buf[0..reclen], 0);
    std.mem.writeInt(u16, buf[16..][0..2], @intCast(reclen), .little);
    buf[18] = d_type;
    @memcpy(buf[dirent_header_bytes..][0..name.len], name);
    return buf[0..reclen];
}

test "a dirent record carries its name, type and the offset of the next one" {
    var buf: [64]u8 = undefined;
    const first = putDirent(&buf, "apple", dt_dir, 32);
    const second = putDirent(buf[32..], "durian.txt", 8, 32);

    // A walk of the two records in one buffer steps by `size` and finds each name inside the record it came from.
    const a = dirent(first).?;
    try std.testing.expectEqualStrings("apple", a.name);
    try std.testing.expectEqual(dt_dir, a.d_type);
    try std.testing.expectEqual(@as(usize, 32), a.size);
    const b = dirent(second).?;
    try std.testing.expectEqualStrings("durian.txt", b.name);
    try std.testing.expectEqual(@as(usize, 32), b.size);
}

test "a malformed dirent record ends the walk instead of running past the buffer" {
    var buf: [64]u8 = undefined;

    // Shorter than the fixed header.
    try std.testing.expect(dirent(buf[0..18]) == null);

    // A `d_reclen` below the header would never advance the walk.
    const short = putDirent(&buf, "x", dt_dir, dirent_header_bytes);
    std.mem.writeInt(u16, short[16..][0..2], 8, .little);
    try std.testing.expect(dirent(short) == null);

    // A `d_reclen` past the bytes the call filled covers another record.
    const past = putDirent(&buf, "x", dt_dir, 32);
    try std.testing.expect(dirent(past[0..31]) == null);

    // A name that fills the record with no NUL keeps reading into the next record, so it is no name.
    const full = putDirent(&buf, "abcdef", dt_dir, dirent_header_bytes + 5);
    @memset(full[dirent_header_bytes..], 'a');
    try std.testing.expect(dirent(full) == null);
}

test "the name stream decodes NUL-framed names and drops a trailing fragment" {
    const stream = "apple/\x00banana/\x00monkey.txt\x00durian";
    var at: usize = 0;

    const apple = nextName(stream, &at).?;
    try std.testing.expectEqualStrings("apple", apple.name);
    try std.testing.expect(apple.is_dir);
    const banana = nextName(stream, &at).?;
    try std.testing.expectEqualStrings("banana", banana.name);
    try std.testing.expect(banana.is_dir);
    const monkey = nextName(stream, &at).?;
    try std.testing.expectEqualStrings("monkey.txt", monkey.name);
    try std.testing.expect(!monkey.is_dir);

    // The tail has no NUL, so it is not a frame yet and the offset stays on it until the caller appends the rest.
    try std.testing.expectEqual(@as(usize, 26), at);
    try std.testing.expect(nextName(stream, &at) == null);
    try std.testing.expectEqual(@as(usize, 26), at);
    try std.testing.expectEqualStrings("durian", stream[at..]);

    // An empty stream and a bare marker hold no name to offer.
    var empty: usize = 0;
    try std.testing.expect(nextName("", &empty) == null);
    var marker: usize = 0;
    const bare = nextName("/\x00", &marker).?;
    try std.testing.expectEqualStrings("", bare.name);
    try std.testing.expect(bare.is_dir);
    try std.testing.expect(!admissible(bare.name));
}
