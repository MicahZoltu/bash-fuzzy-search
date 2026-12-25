//! The seam the hint is decided behind: each source answers for the typed line and `decide` turns the answers into a plan.
//! Pure: a listing the path source needs is only reported in a `Decision`, so no child is started here.
//! The path source answers first, so no code path asks history about a line the path source owns.

const std = @import("std");
const abi = @import("../bash/abi.zig");
const dir = @import("dir.zig");
const history = @import("history.zig");
const policy = @import("policy.zig");

/// What the path source answers for the typed line.
pub const PathAnswer = union(enum) {
    /// The line is another source's, so history answers it.
    not_mine,
    /// The line is the path source's and it has no answer now; a request asks the caller to start the listing that would give it one.
    nothing: ?dir.Request,
    /// The line is the path source's and a listing is in flight, so the hint waits rather than falling back to history.
    pending,
    /// The line is the path source's and `line` is the whole candidate line the hint draws the tail of.
    line: [:0]const u8,
};

/// What the redisplay does with the row: paint a suffix after the typed line, wait for a listing the path source owns, or show nothing.
pub const Plan = union(enum) {
    draw: [:0]const u8,
    wait,
    none,
};

/// What the caller does for the line as it stands: the plan the redisplay follows and the listing it starts for the path source, if any.
pub const Decision = struct {
    plan: Plan = .none,
    launch: ?dir.Request = null,
};

/// Everything `decide` reads besides the line: the path source's answer and the history list as readline holds it.
pub const Inputs = struct {
    path: PathAnswer,
    history: []const ?*abi.HistEntry,
};

/// The plan for `line` and any listing the caller starts for it; a line the path source owns is answered by that source alone.
pub fn decide(line: []const u8, inputs: Inputs) Decision {
    return switch (inputs.path) {
        .not_mine => decideHistory(line, inputs.history),
        .nothing => |request| .{ .launch = request },
        .pending => .{ .plan = .wait },
        .line => |candidate| .{ .plan = drawn(line, candidate) },
    };
}

/// The plan the history source's answer gives the line.
fn decideHistory(line: []const u8, entries: []const ?*abi.HistEntry) Decision {
    return switch (history.findHistoryGhost(line, entries)) {
        .nothing => .{},
        .line => |candidate| .{ .plan = drawn(line, candidate) },
    };
}

/// The plan a source's candidate line gives the typed line: the tail it adds, or nothing when it adds none.
fn drawn(line: []const u8, candidate: [:0]const u8) Plan {
    const suffix = policy.ghostSuffix(line, candidate) orelse return .none;
    return .{ .draw = suffix };
}

test "history answers a line the path source does not own" {
    var text = "echo hello world".*;
    var entry = abi.HistEntry{ .line = &text, .timestamp = null, .data = null };
    const entries = [_]?*abi.HistEntry{&entry};
    const inputs = Inputs{ .path = .not_mine, .history = &entries };

    // The tail the history entry adds is what the redisplay draws, and no listing is started for the line.
    const decided = decide("echo he", inputs);
    try std.testing.expectEqualStrings("llo world", decided.plan.draw);
    try std.testing.expect(decided.launch == null);

    // A line no entry extends draws nothing.
    try std.testing.expectEqual(Plan.none, decide("echo hello world", inputs).plan);
}

test "a line the path source owns is never answered by history" {
    var text = "cd /very/long/old/path".*;
    var entry = abi.HistEntry{ .line = &text, .timestamp = null, .data = null };
    const entries = [_]?*abi.HistEntry{&entry};

    // A `cd ` line the path source owns draws nothing and starts nothing, even though a history entry extends it.
    const owned = decide("cd ", .{ .path = .{ .nothing = null }, .history = &entries });
    try std.testing.expectEqual(Plan.none, owned.plan);
    try std.testing.expect(owned.launch == null);

    // The candidate line the path source answers with is the only thing such a line draws the tail of.
    const listed = decide("cd ", .{ .path = .{ .line = "cd /tmp/" }, .history = &entries });
    try std.testing.expectEqualStrings("/tmp/", listed.plan.draw);

    // A candidate the typed line already spells adds nothing, so nothing is drawn.
    try std.testing.expectEqual(Plan.none, decide("cd /tmp", .{ .path = .{ .line = "cd /tmp" }, .history = &entries }).plan);
}

test "an in-flight listing waits rather than falling back to history" {
    var text = "cd /very/long/old/path".*;
    var entry = abi.HistEntry{ .line = &text, .timestamp = null, .data = null };
    const entries = [_]?*abi.HistEntry{&entry};

    const decided = decide("cd ", .{ .path = .pending, .history = &entries });
    try std.testing.expectEqual(Plan.wait, decided.plan);
    try std.testing.expect(decided.launch == null);
}

test "a listing the path source wants is handed to the caller instead of started" {
    const request = dir.Request{ .kind = .cd, .typed_dir = "src/", .typed_name = "ma", .read_prefix = "", .read_dir = "src/" };

    const decided = decide("cd src/ma", .{ .path = .{ .nothing = request }, .history = &.{} });
    try std.testing.expectEqual(Plan.none, decided.plan);
    const launch = decided.launch orelse return error.ExpectedLaunch;
    try std.testing.expectEqual(dir.Kind.cd, launch.kind);
    try std.testing.expectEqualStrings("src/", launch.typed_dir);
    try std.testing.expectEqualStrings("ma", launch.typed_name);
    try std.testing.expectEqualStrings("src/", launch.read_dir);
}
