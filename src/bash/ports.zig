pub const Dlsym = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, name: [*:0]const u8) ?*anyopaque,
};
