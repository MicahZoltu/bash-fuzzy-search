//! The wire contract both sides of one pick speak: the entry stream `parseEntries` and `marshalEntries` frame, and the reply `Reply` names.
//! Both encoders, both decoders and the two size caps live here, so one set of tests pins the contract on both sides.
//! Pure: no I/O, no libc and no bash or readline ABI.

const std = @import("std");

/// The byte cap on the framed history stream the picker reads: a larger stream is refused whole rather than read part way.
pub const max_input_bytes: usize = 64 * 1024 * 1024;

/// The byte cap on the picker's reply, the counterpart of `max_input_bytes`: the reader stops at the cap, so a longer reply fills the buffer, is left unread past it and cancels in `parseReply`.
pub const max_reply_bytes: usize = 32;

/// The name of the environment variable the prompt line travels in: the arguments would put the line in `/proc/<pid>/cmdline`, which is world-readable, while `/proc/<pid>/environ` is readable only with ptrace-read access to the picker.
pub const query_env_name = "BASH_HISTORY_AUTOCOMPLETE_QUERY";

/// One entry of the framed stream, where slice `i` is bash's history index `i`; `text` is the entry's exact bytes and always aliases the slice it was parsed out of or read from, so it lives no longer than that slice.
pub const Entry = struct {
    text: []const u8,
};

/// The failures `parseEntries` reports: `BadFraming` for an empty stream or one that does not end on a frame boundary, and `OutOfMemory` when the entry array cannot be allocated.
const ParseError = error{ BadFraming, OutOfMemory };

/// The failure `marshalEntries` reports: `OutOfMemory` when the framed stream cannot be allocated.
const MarshalError = error{OutOfMemory};

/// Encodes `entries` into the stream `parseEntries` reads.
pub fn marshalEntries(gpa: std.mem.Allocator, entries: []const Entry) MarshalError![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(gpa);
    for (entries) |entry| {
        try out.appendSlice(gpa, entry.text);
        try out.append(gpa, 0);
    }
    return out.toOwnedSlice(gpa);
}

/// Splits `input` into entries in the wire order `marshalEntries` writes: each entry's exact bytes followed by one `0x00`, oldest first.
/// Every returned `Entry.text` aliases `input`, an empty frame is an empty entry that keeps its place, and a stream with no final NUL is `error.BadFraming`.
pub fn parseEntries(gpa: std.mem.Allocator, input: []const u8) ParseError![]Entry {
    if (input.len == 0 or input[input.len - 1] != 0) return error.BadFraming;
    var list = std.ArrayList(Entry).empty;
    errdefer list.deinit(gpa);
    var start: usize = 0;
    for (input, 0..) |c, i| {
        if (c != 0) continue;
        try list.append(gpa, .{ .text = input[start..i] });
        start = i + 1;
    }
    return list.toOwnedSlice(gpa);
}

/// The picker's one-line reply on stdout, written by `replyBytes` and read by `parseReply`: `a<dec>\n` accepts the history index, `d<dec>\n` deletes it, and `c\n` cancels, with the index in decimal and no padding.
/// The reply is the one failure channel, so the plugin never reads the picker's exit status, and the picker must never exit 127, which the plugin reads as its own failed `execve` of the picker.
pub const Reply = union(enum) {
    accept: usize,
    delete: usize,
    cancel,
};

/// The bytes one reply writes on stdout, in the grammar `Reply` names; the longest reply is 22 bytes, so `buf` at `max_reply_bytes` always holds it.
pub fn replyBytes(buf: *[max_reply_bytes]u8, reply: Reply) []const u8 {
    return switch (reply) {
        .accept => |index| std.fmt.bufPrint(buf, "a{d}\n", .{index}) catch unreachable,
        .delete => |index| std.fmt.bufPrint(buf, "d{d}\n", .{index}) catch unreachable,
        .cancel => "c\n",
    };
}

/// Parses the picker's reply by the exact grammar `Reply` names; anything else is `.cancel`, so a picker that failed or wrote nothing applies no accept or delete.
/// A `usize` holds at most 20 decimal digits, so a reply that fills `max_reply_bytes` cannot satisfy the grammar and cancels too, while `a0\n` stays a valid accept of index 0.
pub fn parseReply(bytes: []const u8) Reply {
    if (std.mem.eql(u8, bytes, "c\n")) return .cancel;
    if (bytes.len < 3 or bytes[bytes.len - 1] != '\n') return .cancel;
    const digits = bytes[1 .. bytes.len - 1];
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return .cancel;
    }
    if (digits.len > 20) return .cancel;
    if (digits.len > 1 and digits[0] == '0') return .cancel;
    const index = std.fmt.parseInt(usize, digits, 10) catch return .cancel;
    return switch (bytes[0]) {
        'a' => .{ .accept = index },
        'd' => .{ .delete = index },
        else => .cancel,
    };
}

test "entries are NUL-framed in the order the plugin sent them" {
    const gpa = std.testing.allocator;
    const input = "ls -la\x00echo one\necho two\x00cat <<EOF\nhi\nEOF\n\x00";
    const entries = try parseEntries(gpa, input);
    defer gpa.free(entries);

    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("ls -la", entries[0].text);
    try std.testing.expectEqualStrings("echo one\necho two", entries[1].text);
    try std.testing.expectEqualStrings("cat <<EOF\nhi\nEOF\n", entries[2].text);

    const frame = try marshalEntries(gpa, entries);
    defer gpa.free(frame);
    try std.testing.expectEqualStrings(input, frame);

    try std.testing.expectEqual(input.ptr, entries[0].text.ptr);
    try std.testing.expectEqual(input.ptr + 7, entries[1].text.ptr);
}

test "a stream without a final NUL is rejected and an empty frame is an empty entry" {
    const gpa = std.testing.allocator;

    try std.testing.expectError(error.BadFraming, parseEntries(gpa, "ls"));
    try std.testing.expectError(error.BadFraming, parseEntries(gpa, ""));

    const leading = try parseEntries(gpa, "\x00ls\x00");
    defer gpa.free(leading);
    try std.testing.expectEqual(@as(usize, 2), leading.len);
    try std.testing.expectEqualStrings("", leading[0].text);
    try std.testing.expectEqualStrings("ls", leading[1].text);

    const trailing = try parseEntries(gpa, "ls\x00\x00");
    defer gpa.free(trailing);
    try std.testing.expectEqual(@as(usize, 2), trailing.len);
    try std.testing.expectEqualStrings("ls", trailing[0].text);
    try std.testing.expectEqualStrings("", trailing[1].text);
}

test "the encoder writes one zero-length frame per empty entry and the decoder keeps it" {
    const gpa = std.testing.allocator;
    const entries = [_]Entry{ .{ .text = "echo one" }, .{ .text = "" }, .{ .text = "echo two" } };

    const frame = try marshalEntries(gpa, &entries);
    defer gpa.free(frame);
    try std.testing.expectEqualStrings("echo one\x00\x00echo two\x00", frame);

    const decoded = try parseEntries(gpa, frame);
    defer gpa.free(decoded);
    try std.testing.expectEqual(@as(usize, 3), decoded.len);
    try std.testing.expectEqualStrings("echo one", decoded[0].text);
    try std.testing.expectEqualStrings("", decoded[1].text);
    try std.testing.expectEqualStrings("echo two", decoded[2].text);

    const none = try marshalEntries(gpa, &[_]Entry{});
    defer gpa.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
    try std.testing.expectError(error.BadFraming, parseEntries(gpa, none));
}

test "the reply names the picked index" {
    const cases = [_]struct { reply: Reply, want: []const u8 }{
        .{ .reply = .{ .accept = 0 }, .want = "a0\n" },
        .{ .reply = .{ .accept = 4294967295 }, .want = "a4294967295\n" },
        .{ .reply = .{ .delete = 12 }, .want = "d12\n" },
        .{ .reply = .cancel, .want = "c\n" },
        // The widest index a usize carries takes the longest reply: a letter, 20 digits and a newline, 22 bytes of the 32-byte buffer.
        .{ .reply = .{ .accept = std.math.maxInt(usize) }, .want = "a18446744073709551615\n" },
        .{ .reply = .{ .delete = std.math.maxInt(usize) }, .want = "d18446744073709551615\n" },
    };
    for (cases) |case| {
        var buf: [max_reply_bytes]u8 = undefined;
        const written = replyBytes(&buf, case.reply);
        try std.testing.expectEqualStrings(case.want, written);
        try std.testing.expect(written.len <= max_reply_bytes);
        try std.testing.expectEqual(case.reply, parseReply(written));
    }
}

test "a reply names an index, a delete or a cancel and nothing else" {
    const cases = [_]struct { bytes: []const u8, want: Reply }{
        .{ .bytes = "a0\n", .want = .{ .accept = 0 } },
        .{ .bytes = "a12\n", .want = .{ .accept = 12 } },
        .{ .bytes = "d0\n", .want = .{ .delete = 0 } },
        .{ .bytes = "d42\n", .want = .{ .delete = 42 } },
        .{ .bytes = "c\n", .want = .cancel },
        .{ .bytes = "a18446744073709551615\n", .want = .{ .accept = std.math.maxInt(usize) } },
        .{ .bytes = "a18446744073709551616\n", .want = .cancel },
        .{ .bytes = "a100000000000000000000\n", .want = .cancel },
        .{ .bytes = "", .want = .cancel },
        .{ .bytes = "a1", .want = .cancel },
        .{ .bytes = "a1\nx", .want = .cancel },
        .{ .bytes = "x1\n", .want = .cancel },
        .{ .bytes = "a\n", .want = .cancel },
        .{ .bytes = "a-1\n", .want = .cancel },
        .{ .bytes = "a 1\n", .want = .cancel },
        .{ .bytes = "a01\n", .want = .cancel },
        .{ .bytes = "a00\n", .want = .cancel },
        .{ .bytes = "c\r\n", .want = .cancel },
        .{ .bytes = "a999999999999999999999999999999999999999999\n", .want = .cancel },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.want, parseReply(case.bytes));
    }

    // A 32-byte padded reply at the cap still cancels for the reason `parseReply`'s doc gives: `a` + 29 zeros + `1` + newline is exactly the cap.
    var padded: [max_reply_bytes]u8 = undefined;
    padded[0] = 'a';
    @memset(padded[1..30], '0');
    padded[30] = '1';
    padded[31] = '\n';
    try std.testing.expectEqual(Reply.cancel, parseReply(&padded));
}
