//! The readline symbol table a fake installs into.
//! Every field starts as null, so a path that reads a field no fake supplied fails on a null pointer instead of reading whatever the stack held.

const std = @import("std");
const symbols = @import("../bash/syms.zig");

/// A `Syms` whose bytes are all zero, which a fake fills the fields of its own side into.
pub fn zeroed() symbols.Syms {
    var s: symbols.Syms = undefined;
    @memset(std.mem.asBytes(&s), 0);
    return s;
}
