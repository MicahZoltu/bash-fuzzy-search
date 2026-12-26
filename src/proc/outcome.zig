const std = @import("std");
const wire = @import("../wire.zig");

const Reply = wire.Reply;

/// The exit status `runPicker`'s child takes when it cannot start the picker; 127 is the shell's "command not found", so `wire.Reply` tells a picker never to exit 127.
pub const child_setup_failed_status: c_int = 127;

/// Whether a wait status reports the child's own `_exit` with `child_setup_failed_status`, which it takes both when `execve` fails and when either `dup2` fails, because no reply can exist then and a failed `dup2` shares the exec-failure diagnostic.
/// Only a normal exit has an exit status at all: the low seven bits hold the signal number for a signalled death and 0x7f for a stopped child, so 127 there is not this status.
pub fn execFailed(status: c_int) bool {
    return (status & 0x7f) == 0 and ((status >> 8) & 0xff) == child_setup_failed_status;
}

pub fn killedBySignal(status: c_int) ?u8 {
    const low: u8 = @intCast(status & 0x7f);
    if (low == 0 or low == 0x7f) return null;
    return low;
}

const PickerError = error{
    PickerPipeFailed,
    PickerSignalBlockFailed,
    PickerForkFailed,
    PickerFrameWriteFailed,
    PickerReplyReadFailed,
    PickerWaitFailed,
    PickerExecFailed,
    PickerNoReply,
};

pub fn pickerFailureMessage(err: PickerError) []const u8 {
    return switch (err) {
        error.PickerPipeFailed => "bash_history_autocomplete: could not create the pipes for the picker\n",
        error.PickerSignalBlockFailed => "bash_history_autocomplete: could not block SIGCHLD before running the picker\n",
        error.PickerForkFailed => "bash_history_autocomplete: could not fork to run the picker\n",
        error.PickerFrameWriteFailed => "bash_history_autocomplete: the picker stopped before the history was sent\n",
        error.PickerReplyReadFailed => "bash_history_autocomplete: could not read the picker's reply\n",
        error.PickerWaitFailed => "bash_history_autocomplete: could not wait for the picker\n",
        error.PickerExecFailed => "bash_history_autocomplete: could not start the picker\n",
        error.PickerNoReply => "bash_history_autocomplete: the picker exited without a reply\n",
    };
}

pub const PickOutcome = union(enum) {
    reply: Reply,
    failed: PickerError,
    killed: u8,
};

pub const killed_message_buf_bytes: usize = blk: {
    const widest: u8 = 255;
    break :blk std.fmt.count("bash_history_autocomplete: the picker was killed by signal {d}\n", .{widest});
};

pub fn pickerKilledMessage(buf: *[killed_message_buf_bytes]u8, killed_signal: u8) []const u8 {
    return std.fmt.bufPrint(buf, "bash_history_autocomplete: the picker was killed by signal {d}\n", .{killed_signal}) catch unreachable;
}

test "only a child that exited 127 counts as a failed exec" {
    try std.testing.expect(execFailed(127 << 8));

    try std.testing.expect(!execFailed(0));
    try std.testing.expect(!execFailed(1 << 8));
    try std.testing.expect(!execFailed(126 << 8));
    try std.testing.expect(!execFailed(9));
    try std.testing.expect(!execFailed(127));

    try std.testing.expect(!execFailed((127 << 8) | 1));
}

test "a wait status reports a signal only for a signalled death" {
    try std.testing.expectEqual(@as(?u8, null), killedBySignal(0));
    try std.testing.expectEqual(@as(?u8, null), killedBySignal(1 << 8));
    try std.testing.expectEqual(@as(?u8, null), killedBySignal(127 << 8));

    try std.testing.expectEqual(@as(?u8, null), killedBySignal(0x7f));

    try std.testing.expectEqual(@as(?u8, 9), killedBySignal(9));
    try std.testing.expectEqual(@as(?u8, 15), killedBySignal(15));
}

test "every runPicker failure has its own diagnostic line" {
    const cases = [_]struct { err: PickerError, want: []const u8 }{
        .{ .err = error.PickerPipeFailed, .want = "bash_history_autocomplete: could not create the pipes for the picker\n" },
        .{ .err = error.PickerSignalBlockFailed, .want = "bash_history_autocomplete: could not block SIGCHLD before running the picker\n" },
        .{ .err = error.PickerForkFailed, .want = "bash_history_autocomplete: could not fork to run the picker\n" },
        .{ .err = error.PickerFrameWriteFailed, .want = "bash_history_autocomplete: the picker stopped before the history was sent\n" },
        .{ .err = error.PickerReplyReadFailed, .want = "bash_history_autocomplete: could not read the picker's reply\n" },
        .{ .err = error.PickerWaitFailed, .want = "bash_history_autocomplete: could not wait for the picker\n" },
        .{ .err = error.PickerExecFailed, .want = "bash_history_autocomplete: could not start the picker\n" },
        .{ .err = error.PickerNoReply, .want = "bash_history_autocomplete: the picker exited without a reply\n" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.want, pickerFailureMessage(case.err));
    }

    var killed_buf: [killed_message_buf_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picker was killed by signal 9\n", pickerKilledMessage(&killed_buf, 9));

    inline for (@typeInfo(PickerError).error_set.error_names.?) |name| {
        var listed = false;
        for (cases) |case| {
            if (std.mem.eql(u8, @errorName(case.err), name)) listed = true;
        }
        try std.testing.expect(listed);
    }

    for (cases, 0..) |case, i| {
        for (cases[i + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, pickerFailureMessage(case.err), pickerFailureMessage(other.err)));
        }
    }
}
