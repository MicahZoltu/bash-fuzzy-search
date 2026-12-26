//! The fixture the tests that drive a real child or name a real directory share: the poll that fails a test whose helper leaked and the absolute path of a temporary directory.

const std = @import("std");
const picker_child = @import("picker_child.zig");

/// Polls until this process has no child left to reap, so a test whose helper leaked fails here.
pub fn expectNoChildren() !void {
    var polls: usize = 0;
    while (polls < 4000) : (polls += 1) {
        if (picker_child.collected(-1)) return;
        sleepMs(1);
    }
    return error.TestChildrenLeft;
}

pub fn sleepMs(ms: u32) void {
    const req = std.os.linux.timespec{ .sec = 0, .nsec = @as(isize, @intCast(ms)) * 1_000_000 };
    _ = std.os.linux.nanosleep(&req, null);
}

/// The absolute path of `tmp` in a sentinel-terminated buffer the caller owns, so a test writes a `cd` line naming it or hands it to a helper `start` without leaving the buffer's lifetime to chance.
pub fn tmpPath(tmp: *std.testing.TmpDir, buf: *[std.Io.Dir.max_path_bytes + 1]u8) ![:0]const u8 {
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    @memcpy(buf[0..root_len], root_buf[0..root_len]);
    buf[root_len] = 0;
    return buf[0..root_len :0];
}
