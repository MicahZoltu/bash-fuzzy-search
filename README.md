# bash-fuzzy-history-search

A small Ctrl-R history search for bash that replaces bash's built-in Ctrl-R. Type one or more words separated by spaces: bash-fuzzy-history-search lists the past commands that contain every word in the order you typed, ignoring case, newest first, with the words you typed highlighted.

Each row starts with a marker, `>` on the selected match and a space on the others, followed by that match's rank. A past command that spans several lines is one row, with a space where each line break was. The box shows a window of up to nine result rows that scrolls to keep the selected match in view, and the ranks are positions in the whole match list, not in the window, so they do not restart at 1 as the window scrolls; a selected match that wraps onto extra lines shows its marker and rank on its first line only. Press Enter to put the selected command on your prompt. The Ctrl-R command and an as-you-type hint come from a plugin; see [Hint plugin in bash](#hint-plugin-in-bash).

## Build

Requires Zig 0.17.1 or newer; an older Zig stops with a version error.

```bash
zig build
sudo cp zig-out/bin/bash-fuzzy-history-search /usr/local/bin/bash-fuzzy-history-search
sudo cp zig-out/lib/libbash_history_autocomplete.so /usr/local/lib/libbash_history_autocomplete.so
```

`zig build test` runs the unit tests. Add `-Doptimize=ReleaseFast` to `zig build` for an optimized build.

## Replace bash's Ctrl-R

Both the plugin and `bash-fuzzy-history-search` are required: the plugin draws the hint and runs `bash-fuzzy-history-search` on Ctrl-R, and they need 64-bit Linux, glibc 2.34 or newer, bash 5.2 or 5.3 built with loadable builtins, and readline 8.2 or 8.3, with `HISTFILE` set as bash's default `~/.bash_history` and `bash-fuzzy-history-search` on your `PATH`.

Delete removes every copy of the selected command from your history and your history file, not only the row you selected.

Add this block to the end of `~/.bashrc`. Replace the `...` with what your `PROMPT_COMMAND` already runs, or use `PROMPT_COMMAND='history -a;history -n;'` if you have none.

```bash
# --- bash-fuzzy-history-search: Ctrl-R history search ---
# Load the plugin: the history reload, the Ctrl-R search and the hint all live in this builtin.
enable -f /usr/local/lib/libbash_history_autocomplete.so bash_history_autocomplete
# Give each entry a boundary in the history file, so a command spanning several lines reloads whole.
HISTTIMEFORMAT='%F %T '
# Append to the history file instead of replacing it when a shell exits, so your shells share one file.
shopt -s histappend
# Write each command to the file as it runs, and pull in what other shells wrote.
PROMPT_COMMAND='...;history -a;history -n;'
# Replace bash's Ctrl-R with bash-fuzzy-history-search.
bind -x '"\C-r": bash_history_autocomplete pick'
```

Reload your shell configuration with `source ~/.bashrc`, or open a new terminal. Then press Ctrl-R at the prompt, type part of a past command, and press Enter. The selected command is placed on your prompt; press Enter again to run it, or edit it first. Pressing Delete instead of Enter deletes the selected match at once; see [Hint plugin in bash](#hint-plugin-in-bash).

Other terminals see a deletion at their next Ctrl-R. Delete rewrites your history file from this shell's list, at most `HISTSIZE` entries and cut to `HISTFILESIZE`, so a history file longer than `HISTSIZE` shrinks to `HISTSIZE` lines, and a command another terminal appends between the reload and the rewrite can be lost. Copy `~/.bash_history` first, because that copy is the only way back.

## Keys

| Key | Action |
| --- | --- |
| Type | Add to the search text; a space separates words |
| Backspace | Delete the last character; Ctrl-H (0x08), which many terminals send for Backspace, deletes the last word |
| Ctrl-Backspace, Alt-Backspace | Delete the last word |
| Delete | Delete every copy of the selected command from your history and your history file |
| Up | Move selection to the previous match, stopping at the first |
| Down | Move selection to the next match, stopping at the last |
| Enter | Put the selected command on the prompt |
| Esc, Ctrl-C | Cancel (leaves your prompt unchanged) |

With no matches, Enter and Delete close bash-fuzzy-history-search the way Esc does, leaving your prompt unchanged. Delete has no confirmation and no undo.

## Hint plugin in bash

The plugin draws the rest of a past command that starts with what you typed, in dim text after the cursor. The hint appears only while the cursor is at the end of the line and both your line and the past command are plain printable ASCII, and when the newest matching command cannot be drawn, the next matching command that can is shown instead.

The `.so` file you copied should be owned by root or by you and writable by no other user, since loading it runs its code in every shell that enables the plugin.

Right, End, and Tab accept the hint; Enter clears any hint on screen and submits the line as typed, without accepting it. With no hint on screen, Right, End, and Tab run the command they had before, so Tab still completes file names.
