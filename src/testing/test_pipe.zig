//! A pipe for a test, with both ends open until `closeWriteEnd` or `close` closes them.

const std = @import("std");
const posix = std.posix;

/// A pipe opened for a test, with its write end tracked so closing it twice is safe.
pub const Pipe = struct {
    read_fd: posix.fd_t,
    write_fd: posix.fd_t,
    write_open: bool = true,
};

/// Opens a pipe for a test; the caller closes both ends with `close`.
pub fn open() !Pipe {
    var fds: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&fds)) != .SUCCESS) return error.PipeFailed;
    return .{ .read_fd = fds[0], .write_fd = fds[1] };
}

/// Closes `pipe`'s write end if it is still open, so a reader on the read end sees end-of-file.
pub fn closeWriteEnd(pipe: *Pipe) void {
    if (!pipe.write_open) return;
    _ = posix.system.close(pipe.write_fd);
    pipe.write_open = false;
}

/// Closes both ends of `pipe`, leaving an already-closed write end alone.
pub fn close(pipe: *Pipe) void {
    _ = posix.system.close(pipe.read_fd);
    closeWriteEnd(pipe);
}
