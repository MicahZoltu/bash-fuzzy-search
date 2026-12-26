const std = @import("std");
const line_policy = @import("line_policy.zig");
const history = @import("history.zig");
const policy = @import("policy.zig");

pub const PathAnswer = union(enum) {
    not_mine,
    none,
    launch: line_policy.Request,
    line: [:0]const u8,
};

pub const Decision = union(enum) {
    draw: [:0]const u8,
    launch: line_policy.Request,
    none,
};

pub const Inputs = struct {
    path: PathAnswer,
    history: ?history.Walk = null,
};

pub fn decide(line: []const u8, inputs: Inputs) Decision {
    return switch (inputs.path) {
        .not_mine => if (inputs.history) |walk| decideHistory(line, walk) else .none,
        .none => .none,
        .launch => |request| .{ .launch = request },
        .line => |candidate| drawn(line, candidate),
    };
}

fn decideHistory(line: []const u8, walk: history.Walk) Decision {
    const candidate = switch (history.findHistoryGhost(line, walk)) {
        .none => return .none,
        .line => |candidate_line| candidate_line,
    };
    return drawn(line, candidate);
}

fn drawn(line: []const u8, candidate: [:0]const u8) Decision {
    const suffix = policy.ghostSuffix(line, candidate) orelse return .none;
    return .{ .draw = suffix };
}

const fake_line_walk = @import("../testing/fake_line_walk.zig");

test "history answers a line the path source does not own" {
    const text = "echo hello world".*;
    const lines = [_][*:0]const u8{&text};
    var cursor: fake_line_walk.FakeLineWalk = undefined;

    const decided = decide("echo he", .{ .path = .not_mine, .history = fake_line_walk.loadFakeLineWalk(&cursor, &lines) });
    try std.testing.expectEqualStrings("llo world", decided.draw);
    try std.testing.expectEqual(Decision.none, decide("echo hello world", .{ .path = .not_mine, .history = fake_line_walk.loadFakeLineWalk(&cursor, &lines) }));
}

test "a line the path source owns is decided without the history walk" {
    const text = "cd /very/long/old/path".*;
    const lines = [_][*:0]const u8{&text};
    var cursor: fake_line_walk.FakeLineWalk = undefined;

    const owned = decide("cd ", .{ .path = .none, .history = fake_line_walk.loadFakeLineWalk(&cursor, &lines) });
    try std.testing.expectEqual(Decision.none, owned);

    const listed = decide("cd ", .{ .path = .{ .line = "cd /tmp/" } });
    try std.testing.expectEqualStrings("/tmp/", listed.draw);

    try std.testing.expectEqual(Decision.none, decide("cd /tmp", .{ .path = .{ .line = "cd /tmp" } }));

    try std.testing.expectEqual(Decision.none, decide("echo he", .{ .path = .not_mine }));

    const request = line_policy.Request{ .kind = .cd, .typed_dir = "src/", .typed_name = "ma", .read_prefix = "", .read_dir = "src/" };
    try std.testing.expectEqual(Decision{ .launch = request }, decide("cd src/ma", .{ .path = .{ .launch = request } }));
    try std.testing.expectEqual(Decision.none, decide("cd zzz", .{ .path = .none }));
}

test "a listing the path source wants is handed to the caller instead of started" {
    const request = line_policy.Request{ .kind = .cd, .typed_dir = "src/", .typed_name = "ma", .read_prefix = "", .read_dir = "src/" };

    const decided = decide("cd src/ma", .{ .path = .{ .launch = request } });
    const launch = switch (decided) {
        .launch => |r| r,
        else => return error.ExpectedLaunch,
    };
    try std.testing.expectEqual(line_policy.Kind.cd, launch.kind);
    try std.testing.expectEqualStrings("src/", launch.typed_dir);
    try std.testing.expectEqualStrings("ma", launch.typed_name);
    try std.testing.expectEqualStrings("src/", launch.read_dir);
}
