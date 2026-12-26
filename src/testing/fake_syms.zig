//! The readline symbol table a fake installs into.
//! Every field no fake supplied starts as zero, except the callable ones, which hold a trapping stub, so a path that reaches an unsupplied symbol faults at once.

const std = @import("std");
const symbols = @import("../bash/syms.zig");

fn unsupplied() callconv(.c) noreturn {
    @panic("a fake symbol table called a function no fake supplied");
}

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
