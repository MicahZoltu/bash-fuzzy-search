//! The hint sources and the decision: `decide` turns the sources' answers into what the row gets.
//! Pure: no I/O, no libc and no bash or readline ABI; a listing the path source needs is only reported in a `Decision`, so no child is started here.

const std = @import("std");
const line_policy = @import("line_policy.zig");
const history = @import("history.zig");
const policy = @import("policy.zig");

/// What the path source answers for the typed line.
pub const PathAnswer = union(enum) {
    /// The line is another source's, so history answers it.
    not_mine,
    /// The line is the path source's and nothing is drawn for it as it stands, nor is any listing started.
    none,
    /// The line is the path source's and the listing that would answer it is not started yet; nothing is drawn on this redisplay.
    launch: line_policy.Request,
    /// The line is the path source's and `line` is the whole candidate line the hint draws the tail of.
    line: [:0]const u8,
};

/// What the caller does for the line as it stands.
pub const Decision = union(enum) {
    /// The suffix to draw after the typed line: it aliases its source, so it lives no longer than one redisplay.
    draw: [:0]const u8,
    /// The listing to start for a line the path source owns and has no answer for yet; nothing is drawn on this redisplay.
    launch: line_policy.Request,
    /// Nothing to draw and nothing to start.
    none,
};

/// Everything `decide` reads besides the line: the path source's answer and, for a line the path source does not own, the history lines readline holds.
pub const Inputs = struct {
    path: PathAnswer,
    /// The lines to walk; a line the path source owns carries no walk, so no history list is read for it.
    history: ?history.Walk = null,
};

/// What the caller does for `line`: a line the path source owns is answered by that source alone, and a line it does not own with no walk to read answers nothing.
pub fn decide(line: []const u8, inputs: Inputs) Decision {
    return switch (inputs.path) {
        .not_mine => if (inputs.history) |walk| decideHistory(line, walk) else .none,
        .none => .none,
        .launch => |request| .{ .launch = request },
        .line => |candidate| drawn(line, candidate),
    };
}

/// The decision the history source's answer gives the line.
fn decideHistory(line: []const u8, walk: history.Walk) Decision {
    const candidate = switch (history.findHistoryGhost(line, walk)) {
        .none => return .none,
        .line => |candidate_line| candidate_line,
    };
    return drawn(line, candidate);
}

/// The decision a source's candidate line gives the typed line: the tail it adds, or nothing when it adds none.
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
