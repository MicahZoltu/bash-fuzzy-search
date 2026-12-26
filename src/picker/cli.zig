//! The picker's entry point: the query from the environment, the entry stream from stdin, the raw-mode terminal, one interactive pick and the reply on stdout.
//! It owns the diagnostics: every failure writes one line naming the program and exits 1, and a written reply exits 0.

const std = @import("std");
const posix = std.posix;
const wire = @import("../wire.zig");
const keys = @import("keys.zig");
const layout = @import("layout.zig");
const match = @import("match.zig");
const session = @import("session.zig");
const tty = @import("tty.zig");

/// The one line the picker writes when an allocation fails.
const out_of_memory_message = "bash-fuzzy-history-search: out of memory\n";

/// The ways reading the picker's input can fail, each with its own diagnostic in `run`, so an allocation failure is not reported as a read failure.
const ReadError = error{ ReadFailed, InputTooLarge, OutOfMemory };

fn readAllBounded(gpa: std.mem.Allocator, fd: posix.fd_t, max_bytes: usize) ReadError![]u8 {
    var list = std.ArrayList(u8).empty;
    errdefer list.deinit(gpa);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = posix.read(fd, &buf) catch return error.ReadFailed;
        if (n == 0) break;
        if (n > max_bytes - list.items.len) return error.InputTooLarge;
        try list.appendSlice(gpa, buf[0..n]);
    }
    return list.toOwnedSlice(gpa);
}

/// The ways `readInput` fails: `ReadError`'s three, plus `IsTerminal` for a terminal on stdin.
const InputError = error{ IsTerminal, ReadFailed, InputTooLarge, OutOfMemory };

/// A terminal on standard input carries no piped entries, so it is refused instead of blocking.
fn readInput(gpa: std.mem.Allocator) InputError![]u8 {
    if (posix.tcgetattr(posix.STDIN_FILENO)) |_| {
        return error.IsTerminal;
    } else |_| {}

    return readAllBounded(gpa, posix.STDIN_FILENO, wire.max_input_bytes);
}

/// The query the picker starts with, read from `wire.query_env_name`, or empty when the variable is unset.
fn queryFromEnvironment(environ: std.process.Environ) []const u8 {
    return std.process.Environ.getPosix(environ, wire.query_env_name) orelse "";
}

/// The ways `initialQuery` fails: `OutOfMemory` when the query buffer cannot be allocated, which `run` reports as an out-of-memory diagnostic.
const InitialQueryError = error{OutOfMemory};

/// Trailing spaces are kept, not trimmed, because the query is what was typed, Backspace deletes one as usual, and matching already ignores empty words.
fn initialQuery(gpa: std.mem.Allocator, line: []const u8) InitialQueryError![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(gpa);
    for (line) |c| {
        if (keys.isTypedQueryByte(c)) {
            try out.append(gpa, c);
        } else if (std.ascii.isWhitespace(c)) {
            try out.append(gpa, ' ');
        }
    }
    return out.toOwnedSlice(gpa);
}

/// The terminal the pick loop drives: `tty.zig` over the raw-mode `/dev/tty` this root opens and closes, so the pick loop holds no descriptor and no terminal of its own.
fn terminalOver(raw: *tty.RawTty) session.Terminal {
    return .{ .ctx = raw, .size = &terminalSize, .write = &terminalWrite, .read_key = &terminalReadKey };
}

fn terminalSize(ctx: *anyopaque) session.TerminalSize {
    const raw: *tty.RawTty = @ptrCast(@alignCast(ctx));
    const ws = tty.getWinsize(raw.fd);
    return .{ .rows = ws.row, .cols = ws.col };
}

fn terminalWrite(ctx: *anyopaque, bytes: []const u8) error{WriteFailed}!void {
    const raw: *tty.RawTty = @ptrCast(@alignCast(ctx));
    return tty.writeAll(raw.fd, bytes);
}

fn terminalReadKey(ctx: *anyopaque) error{ReadFailed}!keys.Key {
    const raw: *tty.RawTty = @ptrCast(@alignCast(ctx));
    return tty.readKey(raw.fd);
}

/// Writes `msg` to stderr and exits 1: the one way out of `run` when no reply was written.
fn fail(msg: []const u8) noreturn {
    tty.writeAll(posix.STDERR_FILENO, msg) catch {};
    std.process.exit(1);
}

/// Runs one pick: the query from the environment, the entries from stdin, the box on `/dev/tty` and the reply on stdout.
/// Exits 0 when a reply was written and 1 when none was.
pub fn run(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.smp_allocator;

    const query = queryFromEnvironment(init.environ);
    const initial_query = initialQuery(gpa, query) catch |err| {
        const msg = switch (err) {
            error.OutOfMemory => out_of_memory_message,
        };
        fail(msg);
    };
    defer gpa.free(initial_query);

    const input = readInput(gpa) catch |err| {
        const msg = switch (err) {
            error.IsTerminal => "bash-fuzzy-history-search: no entries on stdin; this picker is run by bash_history_autocomplete pick\n",
            error.InputTooLarge => "bash-fuzzy-history-search: history stream on stdin is too large\n",
            error.ReadFailed => "bash-fuzzy-history-search: cannot read history\n",
            error.OutOfMemory => out_of_memory_message,
        };
        fail(msg);
    };
    defer gpa.free(input);

    const entries = wire.parseEntries(gpa, input) catch |err| {
        const msg = switch (err) {
            error.BadFraming => "bash-fuzzy-history-search: malformed entry stream on stdin\n",
            error.OutOfMemory => out_of_memory_message,
        };
        fail(msg);
    };
    defer gpa.free(entries);

    var raw = tty.openRaw() catch fail("bash-fuzzy-history-search: cannot open /dev/tty; run this from a terminal\n");
    const picked = session.runInteractive(gpa, terminalOver(&raw), entries, initial_query);
    // The pick erases the box before it returns and `close` restores the terminal, so the terminal closes here, before either the diagnostic or the reply.
    raw.close();
    const reply = picked catch |err| {
        const msg = switch (err) {
            error.ReadFailed => "bash-fuzzy-history-search: cannot read the terminal\n",
            error.WriteFailed => "bash-fuzzy-history-search: cannot write to the terminal\n",
            error.OutOfMemory => out_of_memory_message,
        };
        fail(msg);
    };

    var buf: [wire.max_reply_bytes]u8 = undefined;
    tty.writeAll(posix.STDOUT_FILENO, wire.replyBytes(&buf, reply)) catch std.process.exit(1);
    std.process.exit(0);
}

const test_pipe = @import("../testing/test_pipe.zig");

/// A pipe holding `bytes` with its write end closed, so a reader sees end-of-file after them.
fn pipeWith(bytes: []const u8) !test_pipe.Pipe {
    var pipe = try test_pipe.open();
    errdefer test_pipe.close(&pipe);
    try tty.writeAll(pipe.write_fd, bytes);
    test_pipe.closeWriteEnd(&pipe);
    return pipe;
}

test "reading input refuses more than the byte cap" {
    const gpa = std.testing.allocator;

    var over = try pipeWith("01234567");
    defer test_pipe.close(&over);
    try std.testing.expectError(error.InputTooLarge, readAllBounded(gpa, over.read_fd, 4));

    var exact = try pipeWith("0123");
    defer test_pipe.close(&exact);
    const ok = try readAllBounded(gpa, exact.read_fd, 4);
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("0123", ok);
}

test "the picker reads its query from the environment variable the plugin names" {
    const gpa = std.testing.allocator;

    const with_query = [_:null]?[*:0]const u8{ "HOME=/home/u", "BASH_HISTORY_AUTOCOMPLETE_QUERY_EXTRA=no", "BASH_HISTORY_AUTOCOMPLETE_QUERY=git\tsta\n ", "PATH=/usr/bin" };
    const environ: std.process.Environ = .{ .block = .{ .slice = &with_query } };
    const query = queryFromEnvironment(environ);
    try std.testing.expectEqualStrings("git\tsta\n ", query);

    const initial = try initialQuery(gpa, query);
    defer gpa.free(initial);
    try std.testing.expectEqualStrings("git sta  ", initial);

    const without_query = [_:null]?[*:0]const u8{ "HOME=/home/u", "PATH=/usr/bin" };
    const bare: std.process.Environ = .{ .block = .{ .slice = &without_query } };
    try std.testing.expectEqualStrings("", queryFromEnvironment(bare));
}

test "the initial query keeps typed bytes, turns prompt whitespace into spaces and drops the rest" {
    const gpa = std.testing.allocator;

    const multi = try initialQuery(gpa, "cat <<EOF\nhi\nEOF");
    defer gpa.free(multi);
    try std.testing.expectEqualStrings("cat <<EOF hi EOF", multi);

    const tab = try initialQuery(gpa, "git\tsta");
    defer gpa.free(tab);
    try std.testing.expectEqualStrings("git sta", tab);
    const cr = try initialQuery(gpa, "git\rsta");
    defer gpa.free(cr);
    try std.testing.expectEqualStrings("git sta", cr);

    const controls = try initialQuery(gpa, "a\x01b\x7fc");
    defer gpa.free(controls);
    try std.testing.expectEqualStrings("abc", controls);

    const trailing = try initialQuery(gpa, "git ");
    defer gpa.free(trailing);
    try std.testing.expectEqualStrings("git ", trailing);

    const high = try initialQuery(gpa, "é\xff");
    defer gpa.free(high);
    try std.testing.expectEqualStrings("é\xff", high);

    const empty = try initialQuery(gpa, "");
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("", empty);
    const only_controls = try initialQuery(gpa, "\x01\x02\x7f");
    defer gpa.free(only_controls);
    try std.testing.expectEqualStrings("", only_controls);
}

test "an initial query filters the history and shows on the box's first line" {
    const gpa = std.testing.allocator;
    const input = "cat <<EOF\nhi\nEOF\x00cat <<EOF\nhi EO\x00";
    const entries = try wire.parseEntries(gpa, input);
    defer gpa.free(entries);
    const query = try initialQuery(gpa, "cat <<EOF\nhi\nEOF");
    defer gpa.free(query);

    const matches = try match.computeMatches(gpa, entries, query);
    defer gpa.free(matches);
    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqual(@as(usize, 0), matches[0].index);

    const geo = layout.boxGeometry(12, 40);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try layout.renderFrame(gpa, &out, geo, entries, matches, query, 0);
    const first_line = out.items[0 .. std.mem.indexOf(u8, out.items, "\r\n") orelse out.items.len];
    try std.testing.expect(std.mem.endsWith(u8, first_line, "\x1b[0mcat <<EOF hi EOF\x1b[0m"));

    const shortened = query[0..keys.backspaceLen(query)];
    try std.testing.expectEqualStrings("cat <<EOF hi EO", shortened);
    const widened = try match.computeMatches(gpa, entries, shortened);
    defer gpa.free(widened);
    try std.testing.expectEqual(@as(usize, 2), widened.len);
    try std.testing.expectEqual(@as(usize, 1), widened[0].index);
}
