const std = @import("std");
const cli = @import("picker/cli.zig");

pub fn main(init: std.process.Init.Minimal) !void {
    return cli.run(init);
}

test {
    _ = cli;
    _ = @import("picker/session.zig");
}
