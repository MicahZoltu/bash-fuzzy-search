//! `bash-fuzzy-history-search`: the picker's entry point, which hands the process to `run` in `src/picker/cli.zig`.

const std = @import("std");
const cli = @import("picker/cli.zig");

pub fn main(init: std.process.Init.Minimal) !void {
    return cli.run(init);
}

// A test build never analyzes `main`, so this test block is what collects the picker's tests: `cli`, already imported above, and `picker/session.zig`, which nothing else in a test build names because the pick loop reaches the terminal only through the port `cli.zig` hands it.
test {
    _ = cli;
    _ = @import("picker/session.zig");
}
