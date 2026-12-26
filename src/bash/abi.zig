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

pub const HistEntry = extern struct {
    line: ?[*:0]u8,
    timestamp: ?[*:0]u8,
    data: ?*anyopaque,
};

pub const rtld_default: ?*anyopaque = null;

pub const VoidFn = *const fn () callconv(.c) void;

pub const IntFn = *const fn (c_int) callconv(.c) void;

pub const CommandFn = *const fn (c_int, c_int) callconv(.c) c_int;

/// A readline keymap: the address is all the plugin keeps, since it only compares one with another and hands one back to readline.
/// `emacs_standard_keymap`, `vi_insertion_keymap` and `vi_movement_keymap` are `KEYMAP_ENTRY_ARRAY` objects, so the address `dlsym` returns for each is the keymap itself, while `_rl_keymap` is a `Keymap` pointer variable, so its address is dereferenced.
pub const Keymap = *const anyopaque;

pub const ScreenSizeFn = *const fn (*c_int, *c_int) callconv(.c) void;

pub const HistoryListFn = *const fn () callconv(.c) ?[*]?*HistEntry;

/// `remove_history (int which)`: hands the removed entry back unfreed.
pub const RemoveHistoryFn = *const fn (c_int) callconv(.c) ?*HistEntry;

/// `histdata_t free_history_entry (HIST_ENTRY *)`: frees the entry `remove_history` handed back.
pub const FreeHistoryEntryFn = *const fn (*HistEntry) callconv(.c) ?*anyopaque;

pub const WhereHistoryFn = *const fn () callconv(.c) c_int;

pub const HistorySetPosFn = *const fn (c_int) callconv(.c) c_int;

pub const ClearHistoryFn = *const fn () callconv(.c) void;

pub const ReadHistoryFn = *const fn ([*:0]const u8) callconv(.c) c_int;

pub const ReadHistoryRangeFn = *const fn ([*:0]const u8, c_int, c_int) callconv(.c) c_int;

pub const UsingHistoryFn = *const fn () callconv(.c) void;

pub const WriteHistoryFn = *const fn ([*:0]const u8) callconv(.c) c_int;

pub const HistoryTruncateFileFn = *const fn ([*:0]const u8, c_int) callconv(.c) c_int;

pub const GetStringValueFn = *const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8;

pub const BindVariableFn = *const fn ([*:0]const u8, [*:0]u8, c_int) callconv(.c) ?*anyopaque;

pub const BindKeyseqFn = *const fn ([*:0]const u8, CommandFn, Keymap) callconv(.c) c_int;

pub const FunctionOfKeyseqFn = *const fn ([*:0]const u8, Keymap, ?*c_int) callconv(.c) ?CommandFn;

pub const InsertTextFn = *const fn ([*:0]const u8) callconv(.c) c_int;

pub const AttemptedCompletionFn = *const fn ([*:0]const u8, c_int, c_int) callconv(.c) ?*anyopaque;

pub const readline_version_min: c_int = 0x0802;

/// `RL_STATE_*` bits from the `RL_STATE_*` block of readline 8.2's `readline.h`, for the states in which the cursor is not at the end of the visible line.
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

/// `ISKMAP` and `ISMACR` from `keymaps.h`: the keymap entry holds another keymap or a macro, neither of which is a command the plugin can put back.
pub const keymap_iskmap: c_int = 1;
pub const keymap_ismacr: c_int = 2;

/// The fail-closed initialiser `replaceBinding` hands `rl_function_of_keyseq` as its `type` argument, so a call that writes nothing leaves a value that is neither `ISFUNC` nor anything else the plugin may bind over, and the key is skipped.
pub const keymap_kind_unknown: c_int = -1;
