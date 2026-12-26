//! The ports the bash-side modules take: an effect a test has to replace is a port, so `Dlsym` is the one port here, and everything else goes straight to the resolved readline symbol or to an inline `extern` beside the call.
//! History is substituted at that readline symbol table rather than through a port, so `src/plugin/history_source.zig` reads the list `src/testing/fake_history.zig` replaces.

/// `dlsym` over the shell that loaded the plugin: a null result means the shell exports no address for `name`.
pub const Dlsym = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, name: [*:0]const u8) ?*anyopaque,
};
