//! The production side of the ports in `src/bash/ports.zig`: each function reads or writes the resolved readline symbols and returns a narrow value.
//! No policy lives here: a clamp, a message, a retry rule or a fallback belongs one level up, in the code that took the port.

const ports = @import("ports.zig");
const syms = @import("syms.zig");

/// `size_t fwrite (const void *, size_t, size_t, FILE *)`: writing the hint through readline's own stream keeps it in the same buffered order as readline's redisplay.
extern "c" fn fwrite(ptr: [*]const u8, size: usize, count: usize, stream: *anyopaque) usize;

/// `int fflush (FILE *)`, so the hint reaches the terminal before readline waits for the next key.
extern "c" fn fflush(stream: *anyopaque) c_int;

/// The `LineState` port over `Syms`: one read of readline's live state, carrying the raw line buffer and the lengths readline reports so the consumer bounds them into slices.
pub fn lineState(ctx: *const anyopaque) ports.LineState.Snapshot {
    const s: *const syms.Syms = @ptrCast(@alignCast(ctx));
    return .{
        .point = s.point.*,
        .end = s.end.*,
        .done = s.done.*,
        .state = s.readline_state.*,
        .keymap = s.keymap.*,
        .horizontal_scroll = s.horizontal_scroll_mode.*,
        .line = s.line_buffer.*,
        .executing_keyseq = s.executing_keyseq.*,
        .key_sequence_length = s.key_sequence_length.*,
    };
}

/// The `Screen` port over `Syms`: the columns readline last measured, with the rows the same call reports left out.
pub fn screenColumns(ctx: *const anyopaque) c_int {
    const s: *const syms.Syms = @ptrCast(@alignCast(ctx));
    var rows: c_int = undefined;
    var cols: c_int = undefined;
    s.get_screen_size(&rows, &cols);
    return cols;
}

/// The `Out` port over `Syms`: readline's own output stream, written and flushed in one go, and nothing written when readline has no stream.
/// The `fwrite` and `fflush` results are deliberately dropped, unlike `writeStderr`'s retry loop: a short write or a failed flush in the redisplay path has nothing to report to and nothing to retry, and readline repaints the row on the next line event regardless.
pub fn out(ctx: *const anyopaque, bytes: []const u8) void {
    const s: *const syms.Syms = @ptrCast(@alignCast(ctx));
    if (bytes.len == 0) return;
    const stream = s.outstream.* orelse return;
    _ = fwrite(bytes.ptr, 1, bytes.len, stream);
    _ = fflush(stream);
}

comptime {
    // The snapshot has no caller until the redisplay path takes the port, and this reference keeps the compiler checking it against `Syms`.
    _ = &lineState;
}
