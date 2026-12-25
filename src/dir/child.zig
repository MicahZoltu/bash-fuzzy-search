//! The forked directory lister: opens the directory, walks its `getdents64` records and writes one NUL-framed entry per name to the pipe.
//! It runs in a child forked from inside readline, so it allocates nothing, touches no readline state and ends only through `_exit`.

const std = @import("std");
const listing = @import("listing.zig");

/// The longest frame the lister writes: `NAME_MAX` (255) bytes of name, a directory marker and the NUL.
const frame_max_bytes = 255 + 2;

/// The bytes one `getdents64` call fills; a page holds many records and keeps the child's stack small.
const scratch_bytes = 4096;

/// The seconds the child may run before its alarm kills it, so a directory on a wedged mount cannot keep the helper alive.
const alarm_seconds: c_uint = 2;

/// `sighandler_t signal (int sig, sighandler_t handler)`: resetting `SIGALRM` to `SIG_DFL` clears the handler or ignore bash may have left for `read -t`.
extern "c" fn signal(sig: c_int, handler: ?*const fn (c_int) callconv(.c) void) ?*const fn (c_int) callconv(.c) void;

/// `unsigned int alarm (unsigned int seconds)`.
extern "c" fn alarm(seconds: c_uint) c_uint;

/// `int openat (int dirfd, const char *path, int oflag, ...)`: `std.posix.O` mirrors the C `oflag` bits.
extern "c" fn openat(dirfd: c_int, path: [*:0]const u8, oflag: std.posix.O, ...) c_int;

/// `ssize_t write (int fd, const void *buf, size_t count)`: returns the byte count, or -1 with `errno` set.
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

/// `void _exit (int status)`: ends the child without running an allocator's or atexit's cleanup.
extern "c" fn _exit(status: c_int) noreturn;

/// Whether `name` is `.` or `..`, which no candidate can be, so the child never frames them.
fn isDotEntry(name: []const u8) bool {
    return std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
}

/// Writes `name` to `fd` as one frame: the name, a `/` when the entry is a directory, and the NUL `listing.nextName` splits on.
/// A short write is retried and a signal interrupt resumes; any other failure ends the child, because a parent that closed the read end wants it gone.
fn writeFrame(fd: c_int, name: []const u8, is_dir: bool) void {
    if (name.len + 2 > frame_max_bytes) _exit(1);
    var frame: [frame_max_bytes]u8 = undefined;
    @memcpy(frame[0..name.len], name);
    var len = name.len;
    if (is_dir) {
        frame[len] = listing.dir_marker;
        len += 1;
    }
    frame[len] = 0;
    len += 1;
    var off: usize = 0;
    while (off < len) {
        const rc = write(fd, frame[off..].ptr, len - off);
        if (rc < 0 and std.posix.errno(rc) == .INTR) continue;
        if (rc <= 0) _exit(1);
        off += @intCast(rc);
    }
}

/// Lists the directory at `path` onto `write_fd` and ends the process: `0` once the directory is read to its end, non-zero on an open, read or write failure.
pub fn run(write_fd: c_int, path: [*:0]const u8) noreturn {
    _ = signal(@intCast(@backingInt(std.posix.SIG.ALRM)), null);
    _ = alarm(alarm_seconds);
    const dir_fd = openat(std.posix.AT.FDCWD, path, .{ .DIRECTORY = true, .CLOEXEC = true }, @as(c_int, 0));
    if (dir_fd < 0) _exit(1);
    var scratch: [scratch_bytes]u8 = undefined;
    while (true) {
        const rc = std.os.linux.getdents64(dir_fd, &scratch, scratch.len);
        if (std.os.linux.errno(rc) != .SUCCESS) _exit(1);
        if (rc == 0) break;
        var off: usize = 0;
        while (off < rc) {
            const record = listing.dirent(scratch[off..rc]) orelse _exit(1);
            if (!isDotEntry(record.name)) writeFrame(write_fd, record.name, record.d_type == listing.dt_dir);
            off += record.size;
        }
    }
    _exit(0);
}
