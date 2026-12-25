//! What one pick produced and the diagnostic lines the shell writes for the ways it can fail: the wait-status decoding, the error set `runPicker` reports and the message each failure gets.
//! Pure: plain wait statuses and error values in, an outcome or a message out, so both tables test without a child process.

const std = @import("std");
const wire = @import("../wire.zig");

const Reply = wire.Reply;

/// The exit status `runPicker`'s child takes when it cannot start the picker, and the status `execFailed` recognizes: 127 is the shell's conventional "command not found", so a picker is told never to exit 127 itself (`wire.Reply`'s doc states that precondition where a picker author reads the protocol).
pub const child_setup_failed_status: c_int = 127;

/// Whether a wait status reports the child's own `_exit` with `child_setup_failed_status`, which it takes both when `execve` fails and when either `dup2` fails, because no reply can exist then and a failed `dup2` shares the exec-failure diagnostic.
/// Only a normal exit has an exit status at all: the low seven bits hold the signal number for a signalled death and 0x7f for a stopped child, so 127 there is not this status.
pub fn execFailed(status: c_int) bool {
    return (status & 0x7f) == 0 and ((status >> 8) & 0xff) == child_setup_failed_status;
}

/// The signal that killed the child when the wait status reports a signalled death, or null when it reports something else: the low seven bits hold the signal number there, 0 marks a normal exit, and 0x7f marks a stopped child rather than a signalled one.
pub fn killedBySignal(status: c_int) ?u8 {
    const low: u8 = @intCast(status & 0x7f);
    if (low == 0 or low == 0x7f) return null;
    return low;
}

/// The distinct ways a pick can fail, each with its own line in `pickerFailureMessage`, so a fork failure under descriptor pressure is not reported as a picker problem and a picker that exits without answering is not reported as a cancel.
/// A child the wait reports as killed by a signal is not one of these: its line names the signal number, which no error value can carry, so `PickOutcome.killed` carries that outcome instead.
pub const PickerError = error{
    PickerPipeFailed,
    PickerSignalBlockFailed,
    PickerForkFailed,
    PickerFrameWriteFailed,
    PickerReplyReadFailed,
    PickerWaitFailed,
    PickerExecFailed,
    PickerNoReply,
};

/// The one diagnostic line `pick` writes for a `PickerError`.
/// The frame-write line does not claim the picker never ran, because a picker that exited early may have printed its own diagnosis, and the no-reply line covers a picker that exited normally without answering, whose empty reply would otherwise read as a cancel.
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

/// What one pick produced: the picker's reply, or why there is none; a child killed by a signal carries the signal number, because no `PickerError` value can carry it and the line names it.
pub const PickOutcome = union(enum) {
    reply: Reply,
    failed: PickerError,
    killed: u8,
};

/// The one diagnostic line `pick` writes for a picker child the wait reports as killed by `killed_signal`, which is the number in the wait status; `buf` holds the longest line the message can be, a three-digit number and a newline included.
pub fn pickerKilledMessage(buf: *[96]u8, killed_signal: u8) []const u8 {
    return std.fmt.bufPrint(buf, "bash_history_autocomplete: the picker was killed by signal {d}\n", .{killed_signal}) catch unreachable;
}

test "only a child that exited 127 counts as a failed exec" {
    // The child takes `_exit(127)` itself when `execve` fails, so a normal exit with status 127 is the one status the exit path claims.
    try std.testing.expect(execFailed(127 << 8));

    // Every other status carries whatever the reply channel already said: the child's own exit codes, and a child killed by a signal, whose low seven bits hold the signal number rather than a status.
    try std.testing.expect(!execFailed(0));
    try std.testing.expect(!execFailed(1 << 8));
    try std.testing.expect(!execFailed(126 << 8));
    try std.testing.expect(!execFailed(9));
    try std.testing.expect(!execFailed(127));

    // Both bytes are read independently: a signal in the low byte leaves the status not an exit, and an exit status beside it is still judged by the exit status alone.
    try std.testing.expect(!execFailed((127 << 8) | 1));
}

test "a wait status reports a signal only for a signalled death" {
    // The low seven bits hold the signal number for a signalled death and 0 for a normal exit, and only that byte is read, so an exit status in the byte above leaves a normal exit a normal exit.
    try std.testing.expectEqual(@as(?u8, null), killedBySignal(0));
    try std.testing.expectEqual(@as(?u8, null), killedBySignal(1 << 8));
    try std.testing.expectEqual(@as(?u8, null), killedBySignal(127 << 8));

    // 0x7f in those bits marks a stopped child rather than a signalled one, and no signal carries that number.
    try std.testing.expectEqual(@as(?u8, null), killedBySignal(0x7f));

    try std.testing.expectEqual(@as(?u8, 9), killedBySignal(9));
    try std.testing.expectEqual(@as(?u8, 15), killedBySignal(15));
}

test "every runPicker failure has its own diagnostic line" {
    // The pipe, signal-block, fork, reply-read and wait failures cannot be provoked without exhausting or corrupting the process's resources, so their mapping is pinned here while the real-child tests drive the exec, frame-write, signalled-child and reply paths.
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

    // A child killed by a signal is no `PickerError` at all: its line names the signal number the wait status carried, so a signalled death never reads as a picker that exited without a reply.
    var killed_buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("bash_history_autocomplete: the picker was killed by signal 9\n", pickerKilledMessage(&killed_buf, 9));

    // Every variant of `PickerError` appears in the table, iterated from the error set itself, so a variant added without a line fails here rather than reaching a user as silence.
    inline for (@typeInfo(PickerError).error_set.error_names.?) |name| {
        var listed = false;
        for (cases) |case| {
            if (std.mem.eql(u8, @errorName(case.err), name)) listed = true;
        }
        try std.testing.expect(listed);
    }

    // The lines are pairwise distinct, so no two failures read the same to a user trying to tell them apart.
    for (cases, 0..) |case, i| {
        for (cases[i + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, pickerFailureMessage(case.err), pickerFailureMessage(other.err)));
        }
    }
}
