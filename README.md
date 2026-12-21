# bash-fuzzy-history-search

A tiny fuzzy search for bash history that replaces bash's built-in Ctrl-R. You type a few letters; bash-fuzzy-history-search shows the matches with the letters you typed highlighted, best match first. Each row starts with a marker, `>` on the selected match and a space on the others, followed by that match's rank; a selected match that wraps onto several lines shows the marker and the rank only on its first line. The ranks stay absolute as the window scrolls: the first row of the window can be rank 7 rather than 1. Press Enter to put the selected command on your prompt.

The window scrolls to keep the selected match near the middle of its rows, so the results coming next stay visible as you step down. It stops at the first and last match rather than scrolling past them. A list that fits the window still scrolls in one case: when the selected match wraps to several lines near the end of the list, the wrapped rows push earlier matches off the top.

An optional bash hint plugin is covered under [Hint plugin in bash](#hint-plugin-in-bash).

## Build

Requires Zig 0.17.1 or newer; an older Zig stops with a version error.

```bash
zig build
sudo cp zig-out/bin/bash-fuzzy-history-search /usr/local/bin/bash-fuzzy-history-search
```

`zig build test` runs the unit tests. Add `-Doptimize=ReleaseFast` to `zig build` for an optimized build.

## Replace bash's Ctrl-R

Add these lines to the end of `~/.bashrc`:

```bash
# --- bash-fuzzy-history-search: fuzzy Ctrl-R history search ---
bash-fuzzy-history-search-widget() {
  local line rc
  line=$(HISTTIMEFORMAT= history | bash-fuzzy-history-search)
  rc=$?
  case $rc in
    0) READLINE_LINE="$line"
       READLINE_POINT=${#READLINE_LINE} ;;
    2) bash_history_autocomplete delete "$line" || return 1
       history -n
       history -w ;;
    *) return 1 ;;
  esac
}
bind -x '"\C-r": bash-fuzzy-history-search-widget'
```

Reload your shell configuration with `source ~/.bashrc`, or open a new terminal. Then press Ctrl-R at the prompt, type part of a past command, and press Enter. The selected command is placed on your prompt; press Enter again to run it, or edit it first.

Pressing Delete instead of Enter deletes every history entry with the selected match's text. This needs the hint plugin (see [Hint plugin in bash](#hint-plugin-in-bash)), and deletion is by exact text: every identical copy in this shell's memory goes, with no confirmation and no undo. After a successful deletion the snippet runs `history -n` and then `history -w`, so the text is gone from your history file too; a command another terminal adds in the instant between those two steps is lost from the file, because bash rewrites the whole file from this shell's memory. Other open terminals keep their own copy in memory until they exit or re-read the file, and they do not write the deleted text back.

## Keys

| Key | Action |
| --- | --- |
| Type | Add to the search text |
| Backspace | Delete the last character; Ctrl-H (0x08), which many terminals send for Backspace, deletes the last word |
| Ctrl-Backspace, Alt-Backspace | Delete the last word |
| Delete | Delete every history entry with the selected match's text (needs the hint plugin) |
| Up | Move selection to the previous match, stopping at the first |
| Down | Move selection to the next match, stopping at the last |
| Enter | Put the selected command on the prompt |
| Esc, Ctrl-C | Cancel (leaves your prompt unchanged) |

With no matches, Enter and Delete close bash-fuzzy-history-search the way Esc does, leaving your prompt unchanged.

## Hint plugin in bash

On 64-bit Linux the build emits the hint plugin in addition to `bash-fuzzy-history-search`; the hint plugin draws the rest of the newest history line starting with what you typed, in dim text after the cursor.

The hint plugin needs glibc 2.34 or newer, bash 5.2 or 5.3 built with loadable builtins enabled and exporting readline's private symbols, and readline 8.2 or 8.3. Only a missing readline symbol or a readline other than 8.2 or 8.3 fails the load, printing a message and leaving your shell untouched; the bash version is never checked, so a bash other than 5.2 or 5.3 loads against layouts the plugin assumes.

```bash
sudo cp zig-out/lib/libbash_history_autocomplete.so /usr/local/lib/libbash_history_autocomplete.so
```

Add this line to `~/.bashrc`, then reload your shell configuration as in [Replace bash's Ctrl-R](#replace-bashs-ctrl-r). Keep the installed file owned by root or you and writable by no other user, since loading it runs its code in every shell that enables the hint plugin.

```bash
# --- bash-history-autocomplete: as-you-type history hint ---
enable -f /usr/local/lib/libbash_history_autocomplete.so bash_history_autocomplete
```

Right, End, and Tab accept the hint; Enter clears a showing hint and submits the line as typed, without accepting it. With no hint on screen those keys run the command they had before, so Tab still completes file names.

The plugin also provides a command that deletes a history line:

```bash
bash_history_autocomplete delete 'make test'
```

It deletes every entry in your history whose text is exactly `make test` from this shell's memory and writes nothing to your history file. It returns `0` when it deleted at least one entry and `1` when none matched, and it is the command the Ctrl-R snippet calls when you press Delete. The deletion is immediate and irreversible, with no confirmation; the entry is gone from memory and your prompt stays as it was.
