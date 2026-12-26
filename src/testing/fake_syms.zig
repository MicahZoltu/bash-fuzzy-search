//! The readline symbol table a fake installs into.
//! Every field no fake supplied starts as zero, except the callable ones, which hold a trapping stub, so a path that reaches an unsupplied symbol faults at once.

const std = @import("std");
const symbols = @import("../bash/syms.zig");

/// Stands in for a function no fake supplied, since a `Syms` callable field cannot stay null: calling it panics with a message that says so.
fn unsupplied() callconv(.c) noreturn {
    @panic("a fake symbol table called a function no fake supplied");
}

/// A `Syms` holding no shell state, which a fake fills the fields of its own side into.
pub fn zeroed() symbols.Syms {
    var s: symbols.Syms = undefined;
    @memset(std.mem.asBytes(&s), 0);
    inline for (@typeInfo(symbols.Syms).@"struct".field_names, @typeInfo(symbols.Syms).@"struct".field_types) |name, field_type| {
        const callable = switch (@typeInfo(field_type)) {
            .pointer => |pointer| switch (@typeInfo(pointer.child)) {
                .@"fn" => true,
                else => false,
            },
            else => false,
        };
        if (callable) @field(s, name) = @ptrCast(&unsupplied);
    }
    return s;
}
