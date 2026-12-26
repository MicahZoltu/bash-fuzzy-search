//! The child-process fixture the picker and the plugin share: a `bash-fuzzy-history-search` script on a temporary `PATH`, and the check that this process has no child left to reap.

const std = @import("std");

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

/// Whether `pid` is already collected, which only an `ECHILD` report says, since `WNOHANG` reaps a zombie it finds and reports its pid.
/// A `pid` of -1 asks whether this process has any child left to reap at all.
pub fn collected(pid: c_int) bool {
    var status: c_int = 0;
    const rc = waitpid(pid, &status, 1); // `WNOHANG`.
    return rc == -1 and std.posix.errno(rc) == .CHILD;
}
