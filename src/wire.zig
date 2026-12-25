//! The wire contract both sides of one pick speak: the entry stream `parseEntries` and `marshalEntries` frame, and the reply `Reply` names, written by `src/main.zig`'s picker on stdout and parsed by `pick` in `src/plugin/pick.zig`.
//! It holds both encoders and both decoders, the reply type, the two size caps and the name of the environment variable the query travels in, so one set of tests pins the contract on both sides: a change to the framing, to the reply grammar or to that name fails here instead of in a picker that no longer matches its plugin.
//! Pure code: no I/O, no libc and no dependency beyond the standard library.

const std = @import("std");

/// The byte cap on the framed history stream the picker reads from stdin: `readAllBounded` in `src/picker/cli.zig` refuses a stream larger than this, and `marshalHistoryEntries` in `src/history/store.zig` measures the framed stream before it marshals and refuses a larger one there, so a stream the picker would reject never leaves the plugin either.
pub const max_input_bytes: usize = 64 * 1024 * 1024;

/// The byte cap on the picker's reply, the counterpart of `max_input_bytes`: `readReply` in `src/proc/spawn.zig` cuts a child that writes more off at 32 bytes, and `parseReply`'s doc explains why a full buffer cannot satisfy the grammar.
pub const max_reply_bytes: usize = 32;

/// The name of the environment variable the plugin sets in the picker child's environment and the picker reads as the query it starts with: the prompt line travels in the child's environment rather than in its arguments, because `/proc/<pid>/cmdline` is world-readable while `/proc/<pid>/environ` is readable only by processes with ptrace-read access to the picker (the same user, root or a process with `CAP_SYS_PTRACE`), and the picker runs with a filtered copy of libc's `environ`, the environment bash started with, for the pick's lifetime. Both sides name it here, so a plugin and an installed picker cannot disagree about the channel.
pub const query_env_name = "BASH_HISTORY_AUTOCOMPLETE_QUERY";

/// One entry of the framed stream.
/// `text` is the entry's exact bytes as the plugin sent them, and it always aliases the slice it came from rather than copying it: `parseEntries` points it into the `input` slice it was given, and `marshalHistoryEntries` points it into readline's history string, so it lives no longer than that slice and the caller keeps it alive for as long as it uses the entry.
/// The picker shows, matches and accepts the same bytes and never re-derives them, so accepting an entry whose stored text keeps leading whitespace puts that whitespace on the prompt, as bash's own history recall does. An entry bash stored as empty text is an empty slice.
pub const Entry = struct {
    text: []const u8,
};

/// The failures `parseEntries` reports: `BadFraming` for an empty stream or one that does not end on a frame boundary, and `OutOfMemory` when the entry array cannot be allocated.
pub const ParseError = error{ BadFraming, OutOfMemory };

pub const MarshalError = error{OutOfMemory};

/// Encodes `entries` into the stream `parseEntries` reads, with the entries in the order given, so slice `i` is bash's history index `i`.
/// An entry whose text is empty is a zero-length frame, which keeps its place; an empty `entries` yields an empty stream, which `parseEntries` rejects as `error.BadFraming`, and the plugin never marshals one because `pick` reports an empty history before it marshals.
pub fn marshalEntries(gpa: std.mem.Allocator, entries: []const Entry) MarshalError![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(gpa);
    for (entries) |entry| {
        try out.appendSlice(gpa, entry.text);
        try out.append(gpa, 0);
    }
    return out.toOwnedSlice(gpa);
}

/// Splits `input` into entries in the wire order `marshalEntries` writes them: each entry's exact bytes followed by one `0x00`, oldest first, so slice `i` is bash's history index `i`. Every returned `Entry.text` aliases `input`.
/// A NUL cannot occur inside an entry because bash stores a C string, so frames need no escaping; the bytes are kept byte-exact (newlines, leading whitespace and a trailing newline included), and the picker's `sanitize` renders each C0 byte as a space, so a multi-line entry is still one row.
/// An entry whose text is empty is a zero-length frame, which the framing makes unambiguous: every NUL ends a frame and nothing else does, so the empty entry keeps its place instead of shifting the indices after it, and one blank entry in the history does not fail the pick.
/// A stream with no final NUL, and an empty stream, have no frame the picker can trust and are `error.BadFraming`.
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
/// The reply is the one failure channel: the plugin reads the reply line and never the picker's exit status, which is 0 once the picker has written a reply and 1 when it writes none.
/// The picker must still never exit 127, because the plugin reads a normal exit of 127 with no reply as its own failed `execve` of the picker and reports "could not start the picker" instead of a reply that never came.
pub const Reply = union(enum) {
    accept: usize,
    delete: usize,
    cancel,
};

/// The bytes one reply writes on stdout, in the grammar `Reply` names.
/// `buf` holds `max_reply_bytes` bytes because a `usize` has at most 20 decimal digits, so the longest reply is 22 bytes including its letter and newline.
pub fn replyBytes(buf: *[max_reply_bytes]u8, reply: Reply) []const u8 {
    return switch (reply) {
        .accept => |index| std.fmt.bufPrint(buf, "a{d}\n", .{index}) catch unreachable,
        .delete => |index| std.fmt.bufPrint(buf, "d{d}\n", .{index}) catch unreachable,
        .cancel => "c\n",
    };
}

/// Parses the picker's reply, accepting only the exact grammar `Reply` names: a short read, junk, an index with more than 20 digits, a redundant leading zero, an index that overflows `usize`, trailing bytes or an empty reply is `.cancel`, so a picker that failed or wrote nothing applies no accept or delete, leaving the prompt unchanged and the history list as the reload before it left it.
/// A `usize` holds at most 20 decimal digits, so rejecting a digit run longer than that keeps "no padding" true and makes a full `max_reply_bytes` reply — a letter, 30 digits and a newline — unable to satisfy the grammar, while `a0\n` stays a valid accept of index 0.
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

    // Frames keep their exact bytes, newlines and a trailing newline included, in wire order, so entries[i] is bash's history index i.
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("ls -la", entries[0].text);
    try std.testing.expectEqualStrings("echo one\necho two", entries[1].text);
    try std.testing.expectEqualStrings("cat <<EOF\nhi\nEOF\n", entries[2].text);

    // The encoder writes those same bytes back from the decoded entries, so the two sides of the framing are one contract.
    const frame = try marshalEntries(gpa, entries);
    defer gpa.free(frame);
    try std.testing.expectEqualStrings(input, frame);

    // A decoded text aliases the input it was cut from rather than a copy of it.
    try std.testing.expectEqual(input.ptr, entries[0].text.ptr);
    try std.testing.expectEqual(input.ptr + 7, entries[1].text.ptr);
}

test "a stream without a final NUL is rejected and an empty frame is an empty entry" {
    const gpa = std.testing.allocator;

    // A frame that runs to the end of the stream with no NUL has no end the picker can trust, and an empty stream has no frames at all.
    try std.testing.expectError(error.BadFraming, parseEntries(gpa, "ls"));
    try std.testing.expectError(error.BadFraming, parseEntries(gpa, ""));

    // A zero-length frame is an entry whose text is empty, at the head of the stream or at its end, and it keeps its place so no later index shifts.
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

    // An empty entry list encodes to an empty stream, which is the one stream the decoder rejects as bad framing: a pick with no entries never reaches the wire, because the plugin reports an empty history before it marshals.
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
        // Every reply the encoder writes is a reply the decoder reads back, so the two sides of the grammar cannot drift apart.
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
        // The 20-digit boundaries: the largest usize parses, one more overflows, and 21 digits are rejected before the overflow check.
        .{ .bytes = "a18446744073709551615\n", .want = .{ .accept = std.math.maxInt(usize) } },
        .{ .bytes = "a18446744073709551616\n", .want = .cancel },
        .{ .bytes = "a100000000000000000000\n", .want = .cancel },
        // Anything outside the grammar is a cancel: an empty reply, a missing newline, trailing bytes, junk, a redundant leading zero (keeping `a0` valid) and an index too large for usize.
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
