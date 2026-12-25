//! `bash-fuzzy-history-search`: the picker's entry point, which hands the process to `run` in `src/picker/cli.zig`.

const std = @import("std");
const cli = @import("picker/cli.zig");
const dir_hint = @import("hint/dir.zig");

pub fn main(init: std.process.Init.Minimal) !void {
    return cli.run(init);
}

// A test build never analyzes `main`, so this reference is what makes the picker's modules and their tests reachable.
comptime {
    _ = cli;
    _ = dir_hint;
}
