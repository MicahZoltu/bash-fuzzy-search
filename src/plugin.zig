const std = @import("std");

/// A word the bash parser hands to a builtin: the text plus the parser's `W_*` flags.
const WordDesc = extern struct {
    word: [*:0]u8,
    flags: c_int,
};

const WordList = extern struct {
    next: ?*WordList,
    word: *WordDesc,
};

/// The descriptor bash looks up as `fzhist_hint_struct` after `dlopen`. Bash rewrites `flags` and `handle` as it enables and disables the builtin, so the exported instance must stay in writable data.
const Builtin = extern struct {
    name: [*:0]const u8,
    function: *const fn (?*WordList) callconv(.c) c_int,
    flags: c_int,
    long_doc: ?[*]const ?[*:0]const u8,
    short_doc: ?[*:0]const u8,
    handle: ?*anyopaque,
};

fn hintBuiltin(list: ?*WordList) callconv(.c) c_int {
    _ = list;
    return 0; // Bash's `EXECUTION_SUCCESS`.
}

fn trapPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = msg;
    _ = first_trace_addr;
    @trap();
}

/// The plugin runs inside the user's shell, so a panic traps instead of unwinding a stack trace, writing diagnostics, or exiting the process.
pub const panic = std.debug.FullPanic(trapPanic);

const fzhist_hint_long_doc = [_]?[*:0]const u8{
    "fzhist_hint draws the rest of the newest matching history line in dim text at the prompt.",
    null,
};

export var fzhist_hint_struct: Builtin = .{
    .name = "fzhist_hint",
    .function = hintBuiltin,
    .flags = 0x01, // `BUILTIN_ENABLED`.
    .long_doc = &fzhist_hint_long_doc,
    .short_doc = "Draw the rest of the newest matching history line in dim text at the prompt",
    .handle = null,
};

/// Bash calls this after `dlopen`; a non-zero return means the builtin is ready to use, and zero makes `enable` report a load failure.
export fn fzhist_hint_builtin_load(name: [*:0]u8) c_int {
    _ = name;
    return 1;
}

/// Bash calls this on `enable -d`; the ABI has no status return.
export fn fzhist_hint_builtin_unload(name: [*:0]u8) void {
    _ = name;
}
