const std = @import("std");
const posix = std.posix;

pub const Pipe = struct {
    read_fd: posix.fd_t,
    write_fd: posix.fd_t,
    write_open: bool = true,
};

pub fn open() !Pipe {
    var fds: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&fds)) != .SUCCESS) return error.PipeFailed;
    return .{ .read_fd = fds[0], .write_fd = fds[1] };
}

pub fn closeWriteEnd(pipe: *Pipe) void {
    if (!pipe.write_open) return;
    _ = posix.system.close(pipe.write_fd);
    pipe.write_open = false;
}

pub fn close(pipe: *Pipe) void {
    _ = posix.system.close(pipe.read_fd);
    closeWriteEnd(pipe);
}
