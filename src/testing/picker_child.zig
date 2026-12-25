//! The picker-child fixture `src/plugin/pick.zig` and `src/proc/spawn.zig` share: a `bash-fuzzy-history-search` script on a temporary `PATH`, and the check that the plugin reaped the child it forked.

const std = @import("std");

/// `pid_t waitpid (pid_t pid, int *wstatus, int options)`.
extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;

/// Writes an executable `bash-fuzzy-history-search` script into an absolute directory under `tmp` and returns its absolute path as a `PATH` element.
pub fn makeDir(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir, dir_name: []const u8, script: []const u8) ![:0]u8 {
    const io = std.testing.io;
    const mode = std.Io.Dir.Permissions.fromMode(0o755);
    try tmp.dir.createDir(io, dir_name, mode);
    const sub_path = try std.fmt.allocPrint(gpa, "{s}/bash-fuzzy-history-search", .{dir_name});
    defer gpa.free(sub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = script });
    try tmp.dir.setFilePermissions(io, sub_path, mode, .{});
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    return try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ root_buf[0..root_len], dir_name }, 0);
}

/// Whether this test process has no child left to reap, so a `runPicker` path that forgot its `waitChild` fails the test.
pub fn noChildrenLeft() bool {
    var status: c_int = 0;
    const rc = waitpid(-1, &status, 1); // `WNOHANG`.
    return rc == -1 and std.posix.errno(rc) == .CHILD;
}
