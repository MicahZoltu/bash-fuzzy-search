//! The value a `cd` or `ls` line makes, so a test names only the line it types.

const line_policy = @import("../hint/line_policy.zig");

/// The line and the request it makes for the directory under `home`, or null when the line is `not_mine` or `none`, so a test states only the line it expects.
pub fn want(line: []const u8, home: []const u8) ?line_policy.Wanted {
    return switch (line_policy.request(line, home)) {
        .want => |pair| pair,
        else => null,
    };
}

/// The line and the request it makes, for a test whose line names a directory this source would read; a line that names none panics here rather than at an unwrap in the test.
pub fn expectWanted(line: []const u8) line_policy.Wanted {
    return want(line, "") orelse @panic("the test line names no directory this source would read");
}

/// The request `line` makes, for a test that asks about the key a listing is held under rather than about a candidate line.
pub fn request(line: []const u8) line_policy.Request {
    return expectWanted(line).req;
}
