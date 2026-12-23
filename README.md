# bash-fuzzy-history-search

A small Ctrl-R history search for bash that replaces bash's built-in Ctrl-R. Type one or more words separated by spaces: bash-fuzzy-history-search lists the past commands that contain every word in the order you typed, ignoring ASCII case, newest first, with the words you typed highlighted.

Each row starts with a marker, `>` on the selected match and a space on the others, followed by that match's rank. A past command that spans several lines is one row, with a space where each line break was, and the command keeps its line breaks when you accept it. The box shows a window of up to nine result rows that scrolls to keep the selected match in view, and the ranks are positions in the whole match list, not in the window, so they do not restart at 1 as the window scrolls; a selected match that wraps onto extra lines shows its marker and rank on its first line only. Press Enter to put the selected command on your prompt. The Ctrl-R command and an as-you-type hint come from a plugin; see [Hint plugin in bash](#hint-plugin-in-bash).

## Build

Requires Zig 0.17.1 or newer.

```bash
zig build
sudo cp zig-out/bin/bash-fuzzy-history-search /usr/local/bin/bash-fuzzy-history-search
sudo cp zig-out/lib/libbash_history_autocomplete.so /usr/local/lib/libbash_history_autocomplete.so
```

`zig build test` runs the unit tests. Add `-Doptimize=ReleaseFast` to `zig build` for an optimized build. `bash-fuzzy-history-search` reads the plugin's NUL-framed entry stream on stdin and refuses a terminal there, so run it through Ctrl-R rather than by hand.

## Replace bash's Ctrl-R

The plugin is required and needs 64-bit Linux, glibc 2.34 or newer, bash 5.2 or 5.3 built with loadable builtins, and readline 8.2 or 8.3; `HISTFILE` must be set (bash's default is `~/.bash_history`), `HISTTIMEFORMAT` must be set, as the block below sets it, and `bash-fuzzy-history-search` must be on your `PATH`. Nothing else named `bash-fuzzy-history-search` may precede it on your `PATH`, including one in `.`, in a relative `PATH` element, in an empty `PATH` element (which means the current directory) or in a world-writable directory, because the plugin resolves that name in your live `PATH` at every Ctrl-R and hands whatever it finds your whole history on every invocation.

Delete deletes every copy of the selected command from your history and your history file, not only the row you selected.

Add this block to the end of `~/.bashrc`. If your `PROMPT_COMMAND` already runs something, add `history -a;` to the end of it instead of using the `PROMPT_COMMAND` line below. A failed `enable -f` names the missing symbol or the readline version it found, and it leaves the `bind -x` line pointing at a `bash_history_autocomplete` command the shell does not have, so Ctrl-R fails instead of searching.

```bash
# The history reload, the Ctrl-R search and the hint all come from this plugin.
enable -f /usr/local/lib/libbash_history_autocomplete.so bash_history_autocomplete
# A command spanning several lines reloads whole only when each entry has a boundary in the history file.
HISTTIMEFORMAT='%F %T '
# Your shells share one history file only if a shell appends to it on exit instead of replacing it.
shopt -s histappend
# Ctrl-R reloads your history from your history file, so a command you have not appended yet would be lost.
PROMPT_COMMAND='history -a;'
# Without this binding Ctrl-R runs bash's own history search instead of bash-fuzzy-history-search.
bind -x '"\C-r": bash_history_autocomplete pick'
```

`history -a` in `PROMPT_COMMAND` is required: without it, a command you typed in this shell and have not appended to `HISTFILE` is lost at the next Ctrl-R. Reload your shell configuration with `source ~/.bashrc`, or open a new terminal. Then press Ctrl-R at the prompt, type part of a past command, and press Enter. The selected command is placed on your prompt exactly as bash stored it, leading spaces and line breaks included, as bash's own history recall does; press Enter again to run it, or edit it first. Pressing Delete instead of Enter deletes the selected match at once; see [Hint plugin in bash](#hint-plugin-in-bash).

Other shells keep a deleted line until their next Ctrl-R. Delete rewrites your history file from this shell's list, at most `HISTSIZE` entries and cut to `HISTFILESIZE` (counted in physical lines, so a `HISTFILESIZE` that falls inside a multi-line command splits that entry) only when `HISTFILESIZE` is a non-negative integer, with the file left as written when it is unset or not a number, so a line another shell appends in the moment between the read and the rewrite can be lost. Copy `~/.bash_history` first, because that copy is the only way back from a deletion you did not mean.

## Keys

| Key | Action |
| --- | --- |
| Type | Add to the search text; a space separates words |
| Backspace | Delete the last character; a terminal that sends Ctrl-H (0x08) for Backspace gets a word delete instead |
| Ctrl-Backspace, Alt-Backspace | Delete the last word |
| Delete | Delete every copy of the selected command from your history and your history file |
| Up | Move selection to the previous match, stopping at the first |
| Down | Move selection to the next match, stopping at the last |
| Enter | Put the selected command on the prompt; Ctrl-J (0x0a) does the same |
| Esc, Ctrl-C | Cancel (leaves your prompt unchanged) |

With no matches, Enter and Delete close bash-fuzzy-history-search the way Esc does, leaving your prompt unchanged. Delete has no confirmation and no undo.

## Hint plugin in bash

The plugin draws the rest of a past command that starts with what you typed, in dim text after the cursor. The hint appears only on a non-empty line with the cursor at the end of it, on a terminal that is not a dumb one (`TERM` unset counts as dumb), and while both your line and the past command are plain printable ASCII, and when the newest matching command cannot be drawn, the next matching command that can is shown instead. The hint reads this shell's history list in memory, so a command typed in another shell shows no hint until a Ctrl-R reloads the history file, and bash's own Up-arrow, `!!` and `history` output likewise do not show that command until then. The same plugin is what Ctrl-R runs: it starts `bash-fuzzy-history-search`, where the keys in [Keys](#keys) apply, and puts the selected command on your prompt or deletes every copy of that command from your history and your history file.

The `.so` file you copied should be owned by root or by you and writable by no other user, since loading it runs its code in every shell that enables the plugin. Its directory needs the same treatment, because a `.so` that passes that requirement is still another user's code if that user can replace it there.

Right, End, and Tab accept the hint; Enter clears any hint on screen and submits the line as typed, without accepting it. With no hint on screen, Right, End, and Tab run the command they had before, so Tab still completes file names.
