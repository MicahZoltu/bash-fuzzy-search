//! The Linux bash and readline ABI this plugin mirrors by hand: the C struct layouts it reads and the shapes of the functions it calls through addresses resolved at load.
//! Nothing here is checked at load but the readline version, so the layouts are taken on trust and only the OS and the pointer width are asserted below.

comptime {
    if (@import("builtin").os.tag != .linux) @compileError("bash_history_autocomplete only builds for Linux: it mirrors the Linux bash and readline LP64 ABI and loads as a Linux shared object");
    if (@sizeOf(usize) != 8) @compileError("bash_history_autocomplete only builds for 64-bit targets: it mirrors the LP64 Linux bash and readline ABI");
}

/// A word the bash parser hands a builtin: the text plus the parser's `W_*` flags.
/// `word` is optional because it has the same size and layout as bash's `char *word`: the parser never hands over a null one, and `builtinDispatch` guards the node that did.
pub const WordDesc = extern struct {
    word: ?[*:0]u8,
    flags: c_int,
};

/// One node of the argument chain bash hands a builtin; `word` is optional for the same reason `WordDesc.word` is.
pub const WordList = extern struct {
    next: ?*WordList,
    word: ?*WordDesc,
};

/// The descriptor bash looks up as `bash_history_autocomplete_struct` after `dlopen`; bash rewrites `flags` and `handle` as it enables and disables the builtin, so the exported instance stays in writable data.
pub const Builtin = extern struct {
    name: [*:0]const u8,
    function: *const fn (?*WordList) callconv(.c) c_int,
    flags: c_int,
    long_doc: ?[*]const ?[*:0]const u8,
    short_doc: ?[*:0]const u8,
    handle: ?*anyopaque,
};

/// `HIST_ENTRY` from `readline/history.h`; `line` and `timestamp` are null in an entry the shell stored without one.
pub const HistEntry = extern struct {
    line: ?[*:0]u8,
    timestamp: ?[*:0]u8,
    data: ?*anyopaque,
};

/// `RTLD_DEFAULT` as glibc defines it: the null handle makes `dlsym` search the symbols the shell and its dependencies already have.
pub const rtld_default: ?*anyopaque = null;

/// `rl_vfunc_t`: the shape of readline's redisplay and deprep hooks.
pub const VoidFn = *const fn () callconv(.c) void;

/// `rl_voidfunc_t`: the shape of readline's prep hook.
pub const IntFn = *const fn (c_int) callconv(.c) void;

/// `rl_command_func_t`, the shape of every readline widget the plugin binds or calls.
pub const CommandFn = *const fn (c_int, c_int) callconv(.c) c_int;

/// A readline keymap: the address is all the plugin keeps, since it only compares one with another and hands one back to readline.
/// `emacs_standard_keymap`, `vi_insertion_keymap` and `vi_movement_keymap` are `KEYMAP_ENTRY_ARRAY` objects, so the address `dlsym` returns for each is the keymap itself, while `_rl_keymap` is a `Keymap` pointer variable, so its address is dereferenced.
pub const Keymap = *const anyopaque;

/// `void rl_get_screen_size (int *rows, int *cols)`.
pub const ScreenSizeFn = *const fn (*c_int, *c_int) callconv(.c) void;

/// `history_list ()`, which returns a null-terminated array of entries, or null when the history list is empty.
pub const HistoryListFn = *const fn () callconv(.c) ?[*]?*HistEntry;

/// `remove_history (int which)`: removes one entry by index, shifts the later ones down, decrements `history_length` and hands the removed entry back unfreed.
pub const RemoveHistoryFn = *const fn (c_int) callconv(.c) ?*HistEntry;

/// `histdata_t free_history_entry (HIST_ENTRY *)`: frees an entry `remove_history` handed back, as bash's own `history -d` does with the entry it removes.
pub const FreeHistoryEntryFn = *const fn (*HistEntry) callconv(.c) ?*anyopaque;

/// `int where_history (void)`: readline's current position in the history list, which equals `history_length` at a prompt that is not browsing history.
pub const WhereHistoryFn = *const fn () callconv(.c) c_int;

/// `int history_set_pos (int pos)`: moves readline's position in the history list, and returns 0 without moving it when the position lies outside the list.
pub const HistorySetPosFn = *const fn (c_int) callconv(.c) c_int;

/// `void clear_history (void)`: empties the in-memory history list so `refreshHistory` can reload the history file.
pub const ClearHistoryFn = *const fn () callconv(.c) void;

/// `int read_history (const char *filename)`: reads `filename` into the in-memory history list, returning non-zero on a missing file or a read error.
pub const ReadHistoryFn = *const fn ([*:0]const u8) callconv(.c) c_int;

/// `int read_history_range (const char *filename, int from, int to)`: reads the history file from line `from` through line `to`, where `-1` means the end of the file, returning non-zero on a read error.
pub const ReadHistoryRangeFn = *const fn ([*:0]const u8, c_int, c_int) callconv(.c) c_int;

/// `void using_history (void)`: resets the history list's position after a reload or a range read, so the next submitted line appends instead of blanking an entry.
pub const UsingHistoryFn = *const fn () callconv(.c) void;

/// `int write_history (const char *filename)`: writes the whole in-memory history list to `filename`, returning non-zero on a write error.
pub const WriteHistoryFn = *const fn ([*:0]const u8) callconv(.c) c_int;

/// `int history_truncate_file (const char *filename, int nlines)`: keeps the last `nlines` lines of `filename`, returning non-zero on an error.
pub const HistoryTruncateFileFn = *const fn ([*:0]const u8, c_int) callconv(.c) c_int;

/// `char *get_string_value (const char *name)`: the value of the shell variable `name`, or null when it is unset.
pub const GetStringValueFn = *const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8;

/// `SHELL_VAR *bind_variable (const char *name, char *value, int flags)`: binds shell variable `name` to a copy of `value`, returning the variable, or null when the binding fails.
pub const BindVariableFn = *const fn ([*:0]const u8, [*:0]u8, c_int) callconv(.c) ?*anyopaque;

/// `int rl_bind_keyseq_in_map (const char *keyseq, rl_command_func_t *function, Keymap map)`: binds a command over a key sequence in one map, returning non-zero on a key sequence readline cannot bind.
pub const BindKeyseqFn = *const fn ([*:0]const u8, CommandFn, Keymap) callconv(.c) c_int;

/// `rl_function_of_keyseq (const char *keyseq, Keymap map, int *type)`: the command a key sequence runs, and through `type` whether the entry holds a command at all.
pub const FunctionOfKeyseqFn = *const fn ([*:0]const u8, Keymap, ?*c_int) callconv(.c) ?CommandFn;

/// `int rl_insert_text (const char *text)`: inserts `text` into the line at the point, returning the number of characters inserted.
pub const InsertTextFn = *const fn ([*:0]const u8) callconv(.c) c_int;

/// `char **(*)(const char *, int, int)`, the shape `rl_attempted_completion_function` declares; the match array it returns is forwarded to readline untouched, so only the pointer itself matters here.
pub const AttemptedCompletionFn = *const fn ([*:0]const u8, c_int, c_int) callconv(.c) ?*anyopaque;

/// The oldest readline this plugin mirrors, as `rl_readline_version` reports it, where 8.2 is `0x0802`; a load refuses anything below it, and the gate covers readline alone, so the bash-side layouts are assumed independently.
pub const readline_version_min: c_int = 0x0802;

/// `RL_STATE_*` bits from the `RL_STATE_*` block of readline 8.2's `readline.h`, for the states in which the cursor is not at the end of the visible line, so the hint cannot tell where a suffix would land; `RL_STATE_TERMPREPPED` needs no bit of its own, since the redisplay hook is only installed between prep and deprep.
/// The positions are macros rather than symbols, so a load cannot compare them and gates on `rl_readline_version` instead, and the values are taken on trust to stay valid in a newer release.
pub const rl_state_isearch: c_ulong = 0x0000080;
pub const rl_state_nsearch: c_ulong = 0x0000100;
pub const rl_state_search: c_ulong = 0x0000200;
pub const rl_state_numericarg: c_ulong = 0x0000400;
pub const rl_state_completing: c_ulong = 0x0004000;
pub const rl_state_sighandler: c_ulong = 0x0008000;
pub const rl_state_vimotion: c_ulong = 0x0100000;
pub const rl_state_charsearch: c_ulong = 0x0800000;

/// `ISFUNC` from `keymaps.h`: the keymap entry holds a command function rather than a macro or a keymap of its own.
pub const keymap_isfunc: c_int = 0;

/// The fail-closed initialiser `replaceBinding` hands `rl_function_of_keyseq` as its `type` argument, so a call that writes nothing leaves a value that is neither `ISFUNC` nor anything else the plugin may bind over, and the key is skipped.
pub const keymap_kind_unknown: c_int = -1;
