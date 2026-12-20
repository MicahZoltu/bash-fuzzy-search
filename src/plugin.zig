const std = @import("std");

/// A word the bash parser hands to a builtin: the text plus the parser's `W_*` flags.
const WordDesc = extern struct {
    word: [*:0]u8,
    flags: c_int,
};

const WordList = extern struct {
    next: ?*WordList,
    word: *WordDesc,
};

/// The descriptor bash looks up as `fzhist_hint_struct` after `dlopen`. Bash rewrites `flags` and `handle` as it enables and disables the builtin, so the exported instance must stay in writable data.
const Builtin = extern struct {
    name: [*:0]const u8,
    function: *const fn (?*WordList) callconv(.c) c_int,
    flags: c_int,
    long_doc: ?[*]const ?[*:0]const u8,
    short_doc: ?[*:0]const u8,
    handle: ?*anyopaque,
};

/// Only printable ASCII is hinted: a control byte or a multi-byte character would need display-width accounting the hint does not do, so it is left out of both the typed line and the candidates.
fn classifyLine(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c > 0x7e) return false;
    }
    return true;
}

/// The tail `cand` adds to `line`, or null when `cand` is not strictly longer than `line` and does not start with it.
fn ghostSuffix(line: []const u8, cand: []const u8) ?[]const u8 {
    if (cand.len <= line.len) return null;
    if (!std.mem.startsWith(u8, cand, line)) return null;
    return cand[line.len..];
}

/// Walks `candidates` in the order given, newest first, and returns the first suffix found; candidates that are not printable ASCII are skipped.
fn findGhost(line: []const u8, candidates: []const []const u8) ?[]const u8 {
    for (candidates) |cand| {
        if (!classifyLine(cand)) continue;
        if (ghostSuffix(line, cand)) |suffix| return suffix;
    }
    return null;
}

/// Bytes of `suffix` that fit in `avail` columns. Every byte reaching here is printable ASCII, so one byte is one column.
fn fitColumns(suffix: []const u8, avail: usize) usize {
    return @min(suffix.len, avail);
}

/// Builds the bytes that draw `suffix` dimmed from the cursor: `ESC 7` and `ESC[2m`, the longest prefix that fits `avail` columns and `buf`, then `ESC[0m` and `ESC 8` to restore the attribute and the cursor.
/// Returns an empty slice when no byte of `suffix` fits or `buf` cannot hold the surrounding sequences, so the caller has nothing to draw.
fn seqGhost(buf: []u8, suffix: []const u8, avail: usize) []const u8 {
    const open = "\x1b7\x1b[2m";
    const close = "\x1b[0m\x1b8";
    const overhead = open.len + close.len;
    if (buf.len < overhead) return buf[0..0];
    const text = suffix[0..@min(fitColumns(suffix, avail), buf.len - overhead)];
    if (text.len == 0) return buf[0..0];
    @memcpy(buf[0..open.len], open);
    @memcpy(buf[open.len..][0..text.len], text);
    @memcpy(buf[open.len + text.len ..][0..close.len], close);
    return buf[0 .. open.len + text.len + close.len];
}

/// Erases from the cursor to the end of the row, where a ghost drawn by the previous redisplay starts.
const seq_erase = "\x1b[K";

/// The readline state that decides whether a ghost may be drawn, copied into a plain value so the guard table is testable without readline.
/// `prep_depth` counts nested `read -e` readline sessions, `horizontal_scroll` means readline has scrolled the line so the cursor column no longer matches what the prompt shows, and `line_printable` is `classifyLine` over the typed line.
const Guards = struct {
    done: bool,
    point: usize,
    end: usize,
    searching: bool,
    completing: bool,
    in_signal_handler: bool,
    char_search: bool,
    numeric_arg: bool,
    vi_motion: bool,
    vi_movement_keymap: bool,
    prep_depth: usize,
    term_dumb: bool,
    horizontal_scroll: bool,
    line_printable: bool,
};

/// Whether the prompt is in a state a ghost can be drawn in: the point sits at the end of a printable line, readline is idle, and the terminal is one the hint measures correctly.
fn ghostAllowed(g: Guards) bool {
    if (g.done) return false;
    if (g.end == 0 or g.point != g.end) return false;
    if (!g.line_printable) return false;
    if (g.searching or g.completing or g.in_signal_handler or g.char_search or g.numeric_arg) return false;
    if (g.vi_motion or g.vi_movement_keymap) return false;
    if (g.prep_depth != 1) return false;
    if (g.term_dumb or g.horizontal_scroll) return false;
    return true;
}

/// Names the first symbol that failed to resolve; `names` and `ptrs` are parallel slices, so a length mismatch is a coding error.
fn firstMissing(names: []const []const u8, ptrs: []const ?*anyopaque) ?[]const u8 {
    std.debug.assert(names.len == ptrs.len);
    for (names, ptrs) |name, ptr| {
        if (ptr == null) return name;
    }
    return null;
}

fn hintBuiltin(list: ?*WordList) callconv(.c) c_int {
    _ = list;
    return 0; // Bash's `EXECUTION_SUCCESS`.
}

fn trapPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = msg;
    _ = first_trace_addr;
    @trap();
}

/// The plugin runs inside the user's shell, so a panic traps instead of unwinding a stack trace, writing diagnostics, or exiting the process.
pub const panic = std.debug.FullPanic(trapPanic);

const fzhist_hint_long_doc = [_]?[*:0]const u8{
    "fzhist_hint draws the rest of the newest matching history line in dim text at the prompt.",
    null,
};

export var fzhist_hint_struct: Builtin = .{
    .name = "fzhist_hint",
    .function = hintBuiltin,
    .flags = 0x01, // `BUILTIN_ENABLED`.
    .long_doc = &fzhist_hint_long_doc,
    .short_doc = "Draw the rest of the newest matching history line in dim text at the prompt",
    .handle = null,
};

/// Bash calls this after `dlopen`; a non-zero return means the builtin is ready to use, and zero makes `enable` report a load failure.
export fn fzhist_hint_builtin_load(name: [*:0]u8) c_int {
    _ = name;
    return 1;
}

/// Bash calls this on `enable -d`; the ABI has no status return.
export fn fzhist_hint_builtin_unload(name: [*:0]u8) void {
    _ = name;
}

test "only printable ASCII is hintable" {
    try std.testing.expect(classifyLine("ls -la"));
    try std.testing.expect(classifyLine(""));
    try std.testing.expect(!classifyLine("ls\t-l"));
    try std.testing.expect(!classifyLine("ls\n"));
    try std.testing.expect(!classifyLine("ls\x7f"));
    try std.testing.expect(!classifyLine("echo \x1b[0m"));
    try std.testing.expect(!classifyLine("echo 命令"));
}

test "the suffix is the tail of a longer candidate that starts with the line" {
    try std.testing.expectEqualStrings(" -la", ghostSuffix("ls", "ls -la").?);
    try std.testing.expectEqualStrings("abc", ghostSuffix("", "abc").?);
    try std.testing.expect(ghostSuffix("ls", "ls") == null);
    try std.testing.expect(ghostSuffix("ls", "l") == null);
    try std.testing.expect(ghostSuffix("ls -la", "ls") == null);
    try std.testing.expect(ghostSuffix("-la", "ls -la") == null);
    try std.testing.expect(ghostSuffix("ls", "") == null);
    try std.testing.expect(ghostSuffix("ls -l", "ls -la") != null);
    try std.testing.expect(ghostSuffix("LS", "ls -la") == null);
}

test "the newest candidate that starts with the line supplies the ghost" {
    const history = [_][]const u8{ "grep foo", "echo there", "echo hi" };
    try std.testing.expectEqualStrings("there", findGhost("echo ", &history).?);

    const duplicates = [_][]const u8{ "echo newer", "echo older" };
    try std.testing.expectEqualStrings("newer", findGhost("echo ", &duplicates).?);

    try std.testing.expect(findGhost("zzz", &duplicates) == null);
    try std.testing.expect(findGhost("echo newer", &duplicates) == null);
}

test "a candidate the hint cannot draw is skipped for an older one it can" {
    const candidates = [_][]const u8{ "echo \x1b[31mred", "echo 命令", "echo plain" };
    try std.testing.expectEqualStrings("plain", findGhost("echo ", &candidates).?);

    const none = [_][]const u8{"echo \x1b[31mred"};
    try std.testing.expect(findGhost("echo ", &none) == null);
}

test "the ghost is clipped to the columns available" {
    try std.testing.expectEqual(@as(usize, 5), fitColumns(" -la ", 10));
    try std.testing.expectEqual(@as(usize, 3), fitColumns(" -la ", 3));
    try std.testing.expectEqual(@as(usize, 4), fitColumns(" -la ", 4));
    try std.testing.expectEqual(@as(usize, 0), fitColumns(" -la", 0));
    try std.testing.expectEqual(@as(usize, 0), fitColumns("", 5));
}

test "the ghost sequence dims the clipped suffix between a cursor save and restore" {
    var buf: [32]u8 = undefined;

    try std.testing.expectEqualStrings("\x1b7\x1b[2m -la\x1b[0m\x1b8", seqGhost(&buf, " -la", 10));
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -\x1b[0m\x1b8", seqGhost(&buf, " -la", 2));

    // No room for a single byte draws nothing rather than an empty dim run.
    try std.testing.expectEqual(@as(usize, 0), seqGhost(&buf, " -la", 0).len);
    try std.testing.expectEqual(@as(usize, 0), seqGhost(&buf, "", 10).len);

    // A buffer with room for the sequences and two bytes clips the text instead of overrunning it.
    var tight: [14]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b7\x1b[2m -\x1b[0m\x1b8", seqGhost(&tight, " -la", 10));

    var too_short: [12]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), seqGhost(&too_short, " -la", 10).len);
}

/// The readline state that allows a ghost, with one input changed by each denial case below.
fn allowAll() Guards {
    return .{
        .done = false,
        .point = 3,
        .end = 3,
        .searching = false,
        .completing = false,
        .in_signal_handler = false,
        .char_search = false,
        .numeric_arg = false,
        .vi_motion = false,
        .vi_movement_keymap = false,
        .prep_depth = 1,
        .term_dumb = false,
        .horizontal_scroll = false,
        .line_printable = true,
    };
}

test "a ghost needs the point at the end of a printable line and an idle prompt" {
    try std.testing.expect(ghostAllowed(allowAll()));

    var g = allowAll();
    g.done = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.point = 2;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.end = 0;
    g.point = 0;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.line_printable = false;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.searching = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.completing = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.in_signal_handler = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.char_search = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.numeric_arg = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.vi_motion = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.vi_movement_keymap = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.prep_depth = 2;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.prep_depth = 0;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.term_dumb = true;
    try std.testing.expect(!ghostAllowed(g));

    g = allowAll();
    g.horizontal_scroll = true;
    try std.testing.expect(!ghostAllowed(g));
}

test "firstMissing names the earliest symbol that did not resolve" {
    const found: ?*anyopaque = @ptrFromInt(0x1000);
    const names = [_][]const u8{ "rl_redisplay_function", "history_list", "rl_get_screen_size" };

    const all = [_]?*anyopaque{ found, found, found };
    try std.testing.expect(firstMissing(&names, &all) == null);

    const last_missing = [_]?*anyopaque{ found, found, null };
    try std.testing.expectEqualStrings("rl_get_screen_size", firstMissing(&names, &last_missing).?);

    const first_two_missing = [_]?*anyopaque{ null, null, found };
    try std.testing.expectEqualStrings("rl_redisplay_function", firstMissing(&names, &first_two_missing).?);
}
