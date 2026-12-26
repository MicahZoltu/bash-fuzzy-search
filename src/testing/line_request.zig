const line_policy = @import("../hint/line_policy.zig");

pub fn want(line: []const u8, home: []const u8) ?line_policy.Wanted {
    return switch (line_policy.request(line, home)) {
        .want => |pair| pair,
        else => null,
    };
}

pub fn expectWanted(line: []const u8) line_policy.Wanted {
    return want(line, "") orelse @panic("the test line names no directory this source would read");
}

pub fn request(line: []const u8) line_policy.Request {
    return expectWanted(line).req;
}
