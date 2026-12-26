const std = @import("std");
const posix = std.posix;
const keys = @import("keys.zig");

const Key = keys.Key;

pub fn writeAll(fd: posix.fd_t, bytes: []const u8) error{WriteFailed}!void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = posix.system.write(fd, bytes.ptr + off, bytes.len - off);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                // The raw syscall reports the byte count as a `usize`, so a successful write that made no progress is exactly zero.
                if (rc == 0) return error.WriteFailed;
                off += rc;
            },
            .INTR => {},
            else => return error.WriteFailed,
        }
    }
}

pub fn getWinsize(fd: posix.fd_t) posix.winsize {
    const fallback: posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    var ws: posix.winsize = fallback;
    const rc = posix.system.ioctl(fd, posix.T.IOCGWINSZ, @intFromPtr(&ws));
    if (posix.errno(rc) != .SUCCESS) return fallback;
    if (ws.row == 0 or ws.col == 0) return fallback;
    return ws;
}

fn readByte(fd: posix.fd_t) error{ReadFailed}!?u8 {
    var buf: [1]u8 = undefined;
    const n = posix.read(fd, &buf) catch return error.ReadFailed;
    if (n == 0) return null;
    return buf[0];
}

fn pollReadable(fd: posix.fd_t, timeout_ms: i32) error{ReadFailed}!bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const n = posix.poll(&fds, timeout_ms) catch return error.ReadFailed;
    return n > 0;
}

fn parseEscape(fd: posix.fd_t) !Key {
    if (!(try pollReadable(fd, 30))) return .cancel;
    const b = (try readByte(fd)) orelse return .cancel;
    if (keys.escapeIntro(b)) |k| return k;
    var params: [16]u8 = undefined;
    var n: usize = 0;
    var final: u8 = 0;
    while (true) {
        if (!(try pollReadable(fd, 30))) return .ignore;
        const c = (try readByte(fd)) orelse return .ignore;
        if (c >= 0x40 and c <= 0x7e) {
            final = c;
            break;
        }
        if (c >= 0x30 and c <= 0x3f and n < params.len) {
            params[n] = c;
            n += 1;
        }
    }
    return keys.escapeKey(final, params[0..n]);
}

pub fn readKey(fd: posix.fd_t) !Key {
    const b = (try readByte(fd)) orelse return .eof;
    switch (b) {
        0x03 => return .cancel,
        0x0d, 0x0a => return .accept,
        0x7f => return .backspace,
        0x08 => return .delete_word,
        0x1b => return parseEscape(fd),
        else => {
            if (keys.isTypedQueryByte(b)) return .{ .char = b };
            return .ignore;
        },
    }
}

pub const RawTty = struct {
    fd: posix.fd_t,
    orig: posix.termios,

    pub fn close(self: RawTty) void {
        posix.tcsetattr(self.fd, .FLUSH, self.orig) catch {};
        _ = posix.system.close(self.fd);
    }
};

pub fn openRaw() error{NoTerminal}!RawTty {
    const fd = posix.openat(posix.AT.FDCWD, "/dev/tty", .{ .ACCMODE = .RDWR }, 0) catch return error.NoTerminal;
    const orig = posix.tcgetattr(fd) catch {
        _ = posix.system.close(fd);
        return error.NoTerminal;
    };
    var raw = orig;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.iflag.IXON = false;
    raw.iflag.ICRNL = false;
    raw.cc[@intCast(@backingInt(posix.V.MIN))] = 1;
    raw.cc[@intCast(@backingInt(posix.V.TIME))] = 0;
    posix.tcsetattr(fd, .FLUSH, raw) catch {
        _ = posix.system.close(fd);
        return error.NoTerminal;
    };
    return .{ .fd = fd, .orig = orig };
}

const test_pipe = @import("../testing/test_pipe.zig");

fn expectKey(want: Key, got: Key) !void {
    try std.testing.expect(std.meta.eql(want, got));
}

fn readKeysFromBytes(bytes: []const u8, pressed: []Key) !void {
    var pipe = try test_pipe.open();
    defer test_pipe.close(&pipe);
    if (bytes.len > 0) try writeAll(pipe.write_fd, bytes);
    for (pressed) |*k| k.* = try readKey(pipe.read_fd);
}

test "typing, backspace, the arrow keys, Enter and Ctrl-C each decode to their key" {
    var pressed: [7]Key = undefined;
    try readKeysFromBytes("a\x7f\x1b[A\x1b[B\x0d\x0a\x03", &pressed);
    try expectKey(.{ .char = 'a' }, pressed[0]);
    try expectKey(.backspace, pressed[1]);
    try expectKey(.up, pressed[2]);
    try expectKey(.down, pressed[3]);
    try expectKey(.accept, pressed[4]);
    try expectKey(.accept, pressed[5]);
    try expectKey(.cancel, pressed[6]);

    var app: [2]Key = undefined;
    try readKeysFromBytes("\x1bOA\x1bOB", &app);
    try expectKey(.up, app[0]);
    try expectKey(.down, app[1]);
}

test "keys the picker does not act on decode as ignore" {
    var pressed: [10]Key = undefined;
    try readKeysFromBytes("\t\x17\x15\x0c\x13\x12\x07\x1b[Z\x1b[5~\x1b[6~", &pressed);
    for (pressed) |k| try expectKey(.ignore, k);

    var seqs: [2]Key = undefined;
    try readKeysFromBytes("\x1b[1;5~\x1b[3;2~", &seqs);
    for (seqs) |k| try expectKey(.ignore, k);
}

test "bare Esc cancels after the timeout while Esc plus a byte is not a cancel" {
    var pressed: [1]Key = undefined;
    try readKeysFromBytes("\x1b", &pressed);
    try expectKey(.cancel, pressed[0]);

    try readKeysFromBytes("\x1ba", &pressed);
    try expectKey(.ignore, pressed[0]);

    try readKeysFromBytes("\x1b\x1b", &pressed);
    try expectKey(.ignore, pressed[0]);
}

test "every word deletion encoding decodes as delete_word" {
    var pressed: [4]Key = undefined;
    try readKeysFromBytes("\x08\x1b\x7f\x1b\x08\x1b\x08", &pressed);
    for (pressed) |k| try expectKey(.delete_word, k);

    try readKeysFromBytes("\x7f", pressed[0..1]);
    try expectKey(.backspace, pressed[0]);

    for (keys.word_delete_params) |param| {
        const csi_u = try std.fmt.allocPrint(std.testing.allocator, "\x1b[{s}u", .{param});
        defer std.testing.allocator.free(csi_u);
        try readKeysFromBytes(csi_u, pressed[0..1]);
        try expectKey(.delete_word, pressed[0]);

        const other_keys = try std.fmt.allocPrint(std.testing.allocator, "\x1b[{s}~", .{param});
        defer std.testing.allocator.free(other_keys);
        try readKeysFromBytes(other_keys, pressed[0..1]);
        try expectKey(.delete_word, pressed[0]);
    }
}

test "the Delete key reads as delete and other CSI sequences are ignored" {
    var pressed: [2]Key = undefined;

    try readKeysFromBytes("\x1b[3~", pressed[0..1]);
    try expectKey(.delete, pressed[0]);

    try readKeysFromBytes("\x1b[1~\x1b[3u", &pressed);
    for (pressed) |k| try expectKey(.ignore, k);
}
