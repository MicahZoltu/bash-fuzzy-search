const std = @import("std");
const picker_child = @import("picker_child.zig");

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

pub fn tmpPath(tmp: *std.testing.TmpDir, buf: *[std.Io.Dir.max_path_bytes + 1]u8) ![:0]const u8 {
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    @memcpy(buf[0..root_len], root_buf[0..root_len]);
    buf[root_len] = 0;
    return buf[0..root_len :0];
}
