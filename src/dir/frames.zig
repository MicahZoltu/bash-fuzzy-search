//! The frame grammar of the listing helper's pipe: the `linux_dirent64` record decode and the NUL-framed name stream the helper writes.
//! Pure: no I/O, no libc and no bash or readline ABI.
//! A frame is the name with a trailing `/` when the entry is a directory, so a filesystem that reports `DT_UNKNOWN` for every entry frames them all as files and a `cd ` line offers nothing.

const std = @import("std");

/// The byte a directory frame's name ends with; no name a candidate line may print holds one, so a frame's last byte tells the two kinds apart.
pub const dir_marker: u8 = '/';

/// The longest frame the helper writes: `NAME_MAX` (255) bytes of name, a directory marker and the NUL.
pub const frame_max_bytes: usize = 255 + 2;

/// `d_type` for a directory, the only type a candidate's ranking and `cd` care about.
pub const dt_dir: u8 = 4;

/// The bytes `linux_dirent64` holds before `d_name`: `d_ino` (8), `d_off` (8), `d_reclen` (2), `d_type` (1).
const dirent_header_bytes: usize = 19;

/// One `linux_dirent64` record decoded from the buffer a `getdents64` call filled.
pub const Dirent = struct {
    name: []const u8,
    d_type: u8,
    /// The record's `d_reclen`: the offset of the next record in the buffer.
    size: usize,
};

/// Decodes one record from the head of `record`, or null when it is malformed, so a walk of the buffer stops instead of looping or reading past it.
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
/// This grammar is not `wire.parseEntries`': an empty frame holds an inadmissible empty name and a trailing fragment waits for the caller rather than failing the stream.
pub fn nextName(stream: []const u8, at: *usize) ?Frame {
    if (at.* >= stream.len) return null;
    const rest = stream[at.*..];
    const end = std.mem.indexOfScalar(u8, rest, 0) orelse return null;
    at.* += end + 1;
    const frame = rest[0..end];
    if (frame.len > 0 and frame[frame.len - 1] == dir_marker) return .{ .name = frame[0 .. frame.len - 1], .is_dir = true };
    return .{ .name = frame, .is_dir = false };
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

    try std.testing.expect(dirent(buf[0..18]) == null);

    const short = putDirent(&buf, "x", dt_dir, dirent_header_bytes);
    std.mem.writeInt(u16, short[16..][0..2], 8, .little);
    try std.testing.expect(dirent(short) == null);

    const past = putDirent(&buf, "x", dt_dir, 32);
    try std.testing.expect(dirent(past[0..31]) == null);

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

    try std.testing.expectEqual(@as(usize, 26), at);
    try std.testing.expect(nextName(stream, &at) == null);
    try std.testing.expectEqual(@as(usize, 26), at);
    try std.testing.expectEqualStrings("durian", stream[at..]);

    var empty: usize = 0;
    try std.testing.expect(nextName("", &empty) == null);
    var marker: usize = 0;
    const bare = nextName("/\x00", &marker).?;
    try std.testing.expectEqualStrings("", bare.name);
    try std.testing.expect(bare.is_dir);
}
