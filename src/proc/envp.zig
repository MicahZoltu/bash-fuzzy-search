//! The environment the picker child is `execve`d with: the inherited environment minus every entry named `wire.query_env_name`, plus the prompt line as that entry.
//! Pure: the inherited environment and the allocator arrive as parameters, and the fallback buffer lives in the caller's frame.

const std = @import("std");
const wire = @import("../wire.zig");

/// The environment `execve` is handed: the pointer array and the entry string are allocated before the fork and freed by `deinit` once the child is reaped, because nothing may be allocated between `fork` and `exec`.
pub const PickerEnvp = struct {
    envp: [*:null]const ?[*:0]const u8,
    pointers: ?[:null]?[*:0]const u8 = null,
    entry: ?[:0]u8 = null,

    pub fn deinit(e: PickerEnvp, gpa: std.mem.Allocator) void {
        if (e.entry) |entry| gpa.free(entry);
        if (e.pointers) |pointers| gpa.free(pointers);
    }
};

/// The longest query the heap-less fallback entry carries, small enough that `PickerEnvpFallback` costs the caller's frame 4 KiB instead of the 64 KiB `query_max_bytes` allows: a longer prompt line reaches the picker only through the heap copy.
const picker_fallback_query_max_bytes: usize = 4096;

/// The longest `wire.query_env_name=<query>` entry the plugin builds without the heap: the name, the `=`, and `picker_fallback_query_max_bytes` of query.
const picker_query_entry_max_bytes = wire.query_env_name.len + 1 + picker_fallback_query_max_bytes;

/// The storage `runPicker` keeps in its own frame for the environment `buildPickerEnvp` hands back when it cannot allocate the copy: `entries` holds the plugin's own query entry alone and `entry` holds that entry's bytes, so the fallback outlives the fork with nothing allocated or freed.
pub const PickerEnvpFallback = struct {
    entries: [2:null]?[*:0]const u8 = .{ null, null },
    entry: [picker_query_entry_max_bytes + 1]u8 = undefined,

    /// Clears `entries`, fills in the `wire.query_env_name=<query>` entry for `query` and returns the array for `execve`: that entry and then a null pointer, or no entry when there is no query.
    /// A prompt line longer than `entry` is left out rather than truncated, so under the allocation-failure path a line longer than `picker_fallback_query_max_bytes` reaches the picker without a query.
    pub fn fill(self: *PickerEnvpFallback, query: ?[:0]const u8) [*:null]const ?[*:0]const u8 {
        self.entries[0] = null;
        const text = query orelse return &self.entries;
        const len = wire.query_env_name.len + 1 + text.len;
        if (len > picker_query_entry_max_bytes) return &self.entries;
        @memcpy(self.entry[0..wire.query_env_name.len], wire.query_env_name);
        self.entry[wire.query_env_name.len] = '=';
        @memcpy(self.entry[wire.query_env_name.len + 1 .. len], text);
        self.entry[len] = 0;
        self.entries[0] = self.entry[0..len :0].ptr;
        return &self.entries;
    }
};

/// Whether an inherited environment entry names `wire.query_env_name` at all: either the `name=value` entry a shell exported under that name or the bare name, both of which would leave the picker an entry of that name when the plugin means it to have none, and the picker reads the first match.
fn carriesQueryName(entry: [*:0]const u8) bool {
    const bytes = std.mem.span(entry);
    if (bytes.len < wire.query_env_name.len) return false;
    if (!std.mem.eql(u8, bytes[0..wire.query_env_name.len], wire.query_env_name)) return false;
    return bytes.len == wire.query_env_name.len or bytes[wire.query_env_name.len] == '=';
}

/// Builds the picker child's environment from `env`, libc's `environ`, which holds the environment bash started with rather than the shell's current exports: every entry `carriesQueryName` does not claim is copied into a fresh pointer array, and one `wire.query_env_name=<query>` entry is appended when there is a query.
/// That entry is where the prompt line travels, because `/proc/<pid>/cmdline` is world-readable while `/proc/<pid>/environ` is readable only by a process with ptrace-read access to the picker.
/// The copy is made even with no query, and a failed allocation hands `execve` the array `fallback` fills, which copies none of `env` and carries the plugin's own query entry alone.
pub fn buildPickerEnvp(gpa: std.mem.Allocator, env: ?[*:null]const ?[*:0]const u8, query: ?[:0]const u8, fallback: *PickerEnvpFallback) PickerEnvp {
    var entry: ?[:0]u8 = null;
    if (query) |text| {
        entry = std.fmt.allocPrintSentinel(gpa, "{s}={s}", .{ wire.query_env_name, text }, 0) catch return .{ .envp = fallback.fill(text) };
    }
    var kept: usize = 0;
    if (env) |inherited| {
        var i: usize = 0;
        while (inherited[i]) |item| : (i += 1) {
            if (!carriesQueryName(item)) kept += 1;
        }
    }
    const owned = if (entry != null) kept + 1 else kept;
    const pointers = gpa.allocSentinel(?[*:0]const u8, owned, null) catch {
        if (entry) |allocated| gpa.free(allocated);
        return .{ .envp = fallback.fill(query) };
    };
    var at: usize = 0;
    if (env) |inherited| {
        var j: usize = 0;
        while (inherited[j]) |item| : (j += 1) {
            if (carriesQueryName(item)) continue;
            if (at >= owned) break;
            pointers[at] = item;
            at += 1;
        }
    }
    if (entry) |allocated| {
        if (at < owned) {
            pointers[at] = allocated.ptr;
            at += 1;
        }
    }
    if (at < owned) pointers[at] = null;
    return .{ .envp = pointers.ptr, .pointers = pointers, .entry = entry };
}

test "the picker's environment drops an inherited query entry whether or not there is a query to add" {
    const gpa = std.testing.allocator;
    const inherited = [_:null]?[*:0]const u8{
        "PATH=/bin",
        wire.query_env_name ++ "=stale",
        wire.query_env_name,
        wire.query_env_name ++ "X=kept",
        "TERM=xterm",
    };
    var fallback: PickerEnvpFallback = .{};

    // The empty-query path still copies the inherited environment, minus every entry named for the query, so the picker starts with no query rather than with the value the parent shell exported.
    const no_query = buildPickerEnvp(gpa, &inherited, null, &fallback);
    defer no_query.deinit(gpa);
    try std.testing.expect(no_query.entry == null);
    var kept: [8][*:0]const u8 = undefined;
    var count: usize = 0;
    while (no_query.envp[count]) |item| : (count += 1) kept[count] = item;
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings("PATH=/bin", std.mem.span(kept[0]));
    try std.testing.expectEqualStrings(wire.query_env_name ++ "X=kept", std.mem.span(kept[1]));
    try std.testing.expectEqualStrings("TERM=xterm", std.mem.span(kept[2]));

    // With a query the same entries are dropped and the query entry is appended, so the picker reads one entry of that name and it is the one the plugin wrote.
    const with_query = buildPickerEnvp(gpa, &inherited, "git sta", &fallback);
    defer with_query.deinit(gpa);
    count = 0;
    while (with_query.envp[count]) |item| : (count += 1) kept[count] = item;
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expectEqualStrings("PATH=/bin", std.mem.span(kept[0]));
    try std.testing.expectEqualStrings(wire.query_env_name ++ "X=kept", std.mem.span(kept[1]));
    try std.testing.expectEqualStrings("TERM=xterm", std.mem.span(kept[2]));
    try std.testing.expectEqualStrings(wire.query_env_name ++ "=git sta", std.mem.span(kept[3]));

    // An allocation failure at any point hands the picker the fallback array in the caller's frame, with nothing owned and nothing leaked, so a pick under memory pressure still starts the picker, and that array carries no inherited `wire.query_env_name` entry: with a query it holds only the plugin's own entry, which is the prompt line.
    for (0..8) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const built = buildPickerEnvp(failing.allocator(), &inherited, "git sta", &fallback);
        defer built.deinit(failing.allocator());
        if (!failing.has_induced_failure) break;
        try std.testing.expectEqual(@intFromPtr(&fallback.entries), @intFromPtr(built.envp));
        try std.testing.expect(built.entry == null and built.pointers == null);
        try std.testing.expect(built.envp[0] != null);
        try std.testing.expectEqualStrings(wire.query_env_name ++ "=git sta", std.mem.span(built.envp[0].?));
        try std.testing.expect(built.envp[1] == null);
    }

    // Without a query the fallback array holds no entry of that name at all, so an inherited `wire.query_env_name` entry cannot seed the picker's query under memory pressure either.
    for (0..8) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const built = buildPickerEnvp(failing.allocator(), &inherited, null, &fallback);
        defer built.deinit(failing.allocator());
        if (!failing.has_induced_failure) break;
        try std.testing.expectEqual(@intFromPtr(&fallback.entries), @intFromPtr(built.envp));
        try std.testing.expect(built.entry == null and built.pointers == null);
        try std.testing.expect(built.envp[0] == null);
    }
}

test "a picker environment built from a cleared environment carries the query entry alone" {
    const gpa = std.testing.allocator;
    var fallback: PickerEnvpFallback = .{};

    // A shell that cleared its environment leaves libc's `environ` null, which is read as an empty environment, so the picker gets the query entry alone and the sentinel follows it.
    const with_query = buildPickerEnvp(gpa, null, "git sta", &fallback);
    defer with_query.deinit(gpa);
    try std.testing.expectEqualStrings(wire.query_env_name ++ "=git sta", std.mem.span(with_query.envp[0].?));
    try std.testing.expect(with_query.envp[1] == null);

    // With no query either, the array holds no entry at all and the sentinel is what `execve` reads first.
    const no_query = buildPickerEnvp(gpa, null, null, &fallback);
    defer no_query.deinit(gpa);
    try std.testing.expect(no_query.envp[0] == null);
}

test "the allocation-failure fallback carries the query only while it fits its small entry buffer" {
    const inherited = [_:null]?[*:0]const u8{ "PATH=/bin", "TERM=xterm" };
    var fallback: PickerEnvpFallback = .{};

    // A query that fits the fallback entry is the one entry `execve` reads, and the sentinel follows it.
    const fits = try std.testing.allocator.allocSentinel(u8, picker_fallback_query_max_bytes, 0);
    defer std.testing.allocator.free(fits);
    @memset(fits, 'q');
    var failing_fits = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const built_fits = buildPickerEnvp(failing_fits.allocator(), &inherited, fits, &fallback);
    defer built_fits.deinit(failing_fits.allocator());
    try std.testing.expect(failing_fits.has_induced_failure);
    try std.testing.expectEqual(@intFromPtr(&fallback.entries), @intFromPtr(built_fits.envp));
    const carried = std.mem.span(built_fits.envp[0].?);
    try std.testing.expectEqual(wire.query_env_name.len + 1 + picker_fallback_query_max_bytes, carried.len);
    try std.testing.expect(std.mem.startsWith(u8, carried, wire.query_env_name ++ "="));
    try std.testing.expectEqualSlices(u8, fits[0..picker_fallback_query_max_bytes], carried[wire.query_env_name.len + 1 ..]);
    try std.testing.expect(built_fits.envp[1] == null);

    // One byte more does not fit, so the fallback leaves the query out rather than truncating it, and the array is empty and still terminated.
    const over = try std.testing.allocator.allocSentinel(u8, picker_fallback_query_max_bytes + 1, 0);
    defer std.testing.allocator.free(over);
    @memset(over, 'q');
    var failing_over = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const built_over = buildPickerEnvp(failing_over.allocator(), &inherited, over, &fallback);
    defer built_over.deinit(failing_over.allocator());
    try std.testing.expect(failing_over.has_induced_failure);
    try std.testing.expectEqual(@intFromPtr(&fallback.entries), @intFromPtr(built_over.envp));
    try std.testing.expect(built_over.envp[0] == null);
}
