const std = @import("std");
const abi = @import("../bash/abi.zig");
const key_bindings = @import("bindings.zig");
const symbols = @import("../bash/syms.zig");

const Syms = symbols.Syms;
const Binding = key_bindings.Binding;

pub const DisplacedKeys = struct {
    saved: [key_bindings.keymap_count][key_bindings.binding_count]?abi.CommandFn = @splat(@splat(null)),
    maps: ?[key_bindings.keymap_count]abi.Keymap = null,

    pub fn install(self: *DisplacedKeys, s: *const Syms, maps: [key_bindings.keymap_count]abi.Keymap, rows: *const [key_bindings.binding_count]Binding) void {
        const bound = self.maps orelse blk: {
            self.maps = maps;
            break :blk maps;
        };
        for (bound, 0..) |map, map_index| {
            for (rows, 0..) |row, i| {
                if (self.saved[map_index][i] != null) continue;
                self.saved[map_index][i] = replaceBinding(s, map, row);
            }
        }
    }

    pub fn restore(self: *DisplacedKeys, s: *const Syms, rows: *const [key_bindings.binding_count]Binding) void {
        const maps = self.maps orelse return;
        for (maps, 0..) |map, map_index| {
            for (rows, 0..) |row, i| {
                const previous = self.saved[map_index][i] orelse continue;
                self.saved[map_index][i] = null;
                if (s.function_of_keyseq(row.keyseq, map, null) != row.widget) continue;
                _ = s.bind_keyseq_in_map(row.keyseq, previous, map);
            }
        }
        self.maps = null;
    }

    /// The command readline had on the key sequence it is executing, in the keymap `_rl_keymap` names rather than `rl_executing_keymap`, which holds the last submap of a multi-key sequence.
    pub fn displaced(self: *const DisplacedKeys, map: abi.Keymap, executing: []const u8, rows: *const [key_bindings.binding_count]Binding) ?abi.CommandFn {
        const maps = self.maps orelse return null;
        for (maps, 0..) |bound_map, map_index| {
            if (map != bound_map) continue;
            const i = key_bindings.bindingIndex(rows, executing) orelse return null;
            return self.saved[map_index][i];
        }
        return null;
    }
};

fn replaceBinding(s: *const Syms, map: abi.Keymap, binding: Binding) ?abi.CommandFn {
    var kind: c_int = abi.keymap_kind_unknown;
    const previous = s.function_of_keyseq(binding.keyseq, map, &kind) orelse return null;
    if (kind != abi.keymap_isfunc) return null;
    if (s.bind_keyseq_in_map(binding.keyseq, binding.widget, map) != 0) return null;
    return previous;
}

const fake_readline = @import("../testing/fake_readline.zig");

fn testRows() [key_bindings.binding_count]Binding {
    return .{
        .{ .keyseq = "\x1b[C", .widget = &fake_readline.fallback },
        .{ .keyseq = "\x1bOC", .widget = &fake_readline.fallback },
        .{ .keyseq = "\x1b[F", .widget = &fake_readline.boundWidget },
        .{ .keyseq = "\x1bOF", .widget = &fake_readline.boundWidget },
        .{ .keyseq = "\t", .widget = &fake_readline.fallback },
        .{ .keyseq = "\r", .widget = &fake_readline.boundWidget },
        .{ .keyseq = "\n", .widget = &fake_readline.boundWidget },
    };
}

test "a round trip puts every displaced command back and leaves a macro or a nested keymap alone" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    const maps = [key_bindings.keymap_count]abi.Keymap{ fake_readline.emacs_map, fake_readline.vi_map };
    const rows = testRows();
    r.fillKeys(&maps, &rows);
    var keys: DisplacedKeys = .{};

    r.keyEntry("\t", fake_readline.emacs_map).kind = abi.keymap_ismacr;
    r.keyEntry("\x1b[C", fake_readline.vi_map).kind = abi.keymap_iskmap;

    keys.install(&s, maps, &rows);
    keys.install(&s, maps, &rows);

    for (maps, 0..) |map, map_index| {
        for (rows, 0..) |row, i| {
            const entry = r.keyEntry(row.keyseq, map);
            const skipped = (map == fake_readline.emacs_map and std.mem.eql(u8, std.mem.span(row.keyseq), "\t")) or (map == fake_readline.vi_map and std.mem.eql(u8, std.mem.span(row.keyseq), "\x1b[C"));
            if (skipped) {
                try std.testing.expect(entry.widget == &fake_readline.boundWidget);
                try std.testing.expect(keys.saved[map_index][i] == null);
                continue;
            }
            try std.testing.expect(entry.widget == row.widget);
            try std.testing.expect(keys.saved[map_index][i].? == &fake_readline.boundWidget);
        }
    }
    try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.boundWidget), keys.displaced(fake_readline.emacs_map, "\x1b[C", &rows));
    try std.testing.expect(keys.displaced(fake_readline.emacs_map, "\t", &rows) == null);
    try std.testing.expect(keys.displaced(fake_readline.vi_movement_map, "\x1b[C", &rows) == null);

    keys.restore(&s, &rows);
    for (r.keys[0..r.key_count]) |entry| try std.testing.expect(entry.widget == &fake_readline.boundWidget);
    for (keys.saved) |row| {
        for (row) |cell| try std.testing.expect(cell == null);
    }

    keys.install(&s, maps, &rows);
    r.keyEntry("\r", fake_readline.emacs_map).widget = &fake_readline.fallback;
    keys.restore(&s, &rows);
    try std.testing.expect(r.keyEntry("\r", fake_readline.emacs_map).widget == &fake_readline.fallback);
    try std.testing.expect(r.keyEntry("\n", fake_readline.emacs_map).widget == &fake_readline.boundWidget);
    for (keys.saved) |row| {
        for (row) |cell| try std.testing.expect(cell == null);
    }
}

test "a repeat install handed the maps in another order keeps the pairing the record made" {
    var r: fake_readline.FakeReadline = .{};
    var s = r.syms();
    const maps = [key_bindings.keymap_count]abi.Keymap{ fake_readline.emacs_map, fake_readline.vi_map };
    const rows = testRows();
    r.fillKeys(&maps, &rows);
    r.keyEntry("\x1b[C", fake_readline.emacs_map).widget = &fake_readline.fallback;
    var keys: DisplacedKeys = .{};

    keys.install(&s, maps, &rows);
    const swapped = [key_bindings.keymap_count]abi.Keymap{ maps[1], maps[0] };
    keys.install(&s, swapped, &rows);

    try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.fallback), keys.displaced(fake_readline.emacs_map, "\x1b[C", &rows));
    try std.testing.expectEqual(@as(?abi.CommandFn, &fake_readline.boundWidget), keys.displaced(fake_readline.vi_map, "\x1b[C", &rows));
}
