//! The effect boundaries the bash-side modules take as ports: a context pointer and one function, so a test hands in a fake where production hands in the adapter over the resolved symbols.
//! Pure data: no libc call, no readline address and no allocation lives here.

const abi = @import("abi.zig");

/// `dlsym` over the shell that loaded the plugin: a null result means the shell exports no address for `name`.
pub const Dlsym = struct {
    ctx: *const anyopaque,
    f: *const fn (ctx: *const anyopaque, name: [*:0]const u8) ?*anyopaque,
};

/// Readline's live state, read in one snapshot so a fake supplies every field at once rather than one port per field.
pub const LineState = struct {
    /// The raw values the snapshot carries: the line buffer pointer and the executing key sequence with the lengths readline reports for them, which the consumer bounds into slices.
    pub const Snapshot = struct {
        point: c_int,
        end: c_int,
        done: c_int,
        state: c_ulong,
        keymap: abi.Keymap,
        horizontal_scroll: c_int,
        line: ?[*:0]u8,
        executing_keyseq: ?[*]const u8,
        key_sequence_length: c_int,
    };
    ctx: *const anyopaque,
    f: *const fn (ctx: *const anyopaque) Snapshot,
};

/// The terminal width readline last measured, in columns.
pub const Screen = struct {
    ctx: *const anyopaque,
    f: *const fn (ctx: *const anyopaque) c_int,
};

/// Bytes written to the prompt row, which readline's own output stream carries.
pub const Out = struct {
    ctx: *const anyopaque,
    f: *const fn (ctx: *const anyopaque, bytes: []const u8) void,
};
