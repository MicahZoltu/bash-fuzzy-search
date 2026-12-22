# bash-fuzzy-history-search

A small Ctrl-R history search for bash that replaces bash's built-in Ctrl-R. Type one or more words separated by spaces: bash-fuzzy-history-search lists the past commands that contain every word in the order you typed, ignoring case, newest first, with the words you typed highlighted.

Each row starts with a marker, `>` on the selected match and a space on the others, followed by that match's rank. A past command that spans several lines is one row, with a space where each line break was. The box shows a window of up to nine result rows that scrolls to keep the selected match in view, and the ranks are positions in the whole match list, not in the window, so they do not restart at 1 as the window scrolls; a selected match that wraps onto extra lines shows its marker and rank on its first line only. Press Enter to put the selected command on your prompt. An optional hint plugin adds an as-you-type hint and provides the `delete` subcommand; see [Hint plugin in bash](#hint-plugin-in-bash).

## Build

Requires Zig 0.17.1 or newer; an older Zig stops with a version error.

```bash
zig build
sudo cp zig-out/bin/bash-fuzzy-history-search /usr/local/bin/bash-fuzzy-history-search
```

`zig build test` runs the unit tests. Add `-Doptimize=ReleaseFast` to `zig build` for an optimized build.

## Replace bash's Ctrl-R

Delete removes every copy of the selected command's text from your history and your history file, not only the row you selected. Copy `~/.bash_history` first, because that copy is the only way back.

Add these two snippets to the end of `~/.bashrc`, in this order. The widget reloads your history file from disk at Ctrl-R, so the list is fresh and a deleted line does not linger in your other terminals. The reload drops commands that never reached the file, so `history -a` in `PROMPT_COMMAND` is required. `HISTCONTROL=ignoreboth` keeps duplicate lines and lines starting with a space out of your history, and `shopt -s histappend` with `history -a` and `history -n` keeps the history file and your open shells in step. `HISTFILE` must be set, as bash's default `~/.bash_history`, because the reload reads it. Replace the `...` with what your `PROMPT_COMMAND` already runs, or use `PROMPT_COMMAND='history -a;history -n;'` if you have none.

```bash
HISTCONTROL=ignoreboth
shopt -s histappend
PROMPT_COMMAND='...;history -a;history -n;'
```

```bash
# --- bash-fuzzy-history-search: Ctrl-R history search ---
bash-fuzzy-history-search-widget() {
  local line rc
  history -c; history -r; history -n
  line=$(set +o pipefail; HISTTIMEFORMAT= history | bash-fuzzy-history-search; rc=$?; printf x; exit $rc)
  rc=$?
  line=${line%x}
  line=${line%$'\n'}
  case $rc in
    0)
      READLINE_LINE="$line"
      READLINE_POINT=${#READLINE_LINE}
      ;;
    2)
      # `history -w` rewrites your history file from this shell's memory (at most HISTSIZE lines), so a line another terminal appends at that instant can be lost.
      history -n
      bash_history_autocomplete delete "$line" && history -w
      return 0
      ;;
    *) return 0 ;;
  esac
}
bind -x '"\C-r": bash-fuzzy-history-search-widget'
```

Reload your shell configuration with `source ~/.bashrc`, or open a new terminal. Then press Ctrl-R at the prompt, type part of a past command, and press Enter. The selected command is placed on your prompt; press Enter again to run it, or edit it first. Pressing Delete instead of Enter deletes the selected match at once; see [Hint plugin in bash](#hint-plugin-in-bash). The snippet writes your history out only when Delete deletes a match. Without the plugin, bash prints `bash: bash_history_autocomplete: command not found`, nothing is deleted, and the snippet writes nothing to the history file. If `bash-fuzzy-history-search` is not on your `PATH`, Ctrl-R prints bash's `command not found` error and leaves your prompt line as it was.

## Keys

| Key | Action |
| --- | --- |
| Type | Add to the search text; a space separates words |
| Backspace | Delete the last character; Ctrl-H (0x08), which many terminals send for Backspace, deletes the last word |
| Ctrl-Backspace, Alt-Backspace | Delete the last word |
| Delete | Delete every copy of the selected command from your history (needs the hint plugin) |
| Up | Move selection to the previous match, stopping at the first |
| Down | Move selection to the next match, stopping at the last |
| Enter | Put the selected command on the prompt |
| Esc, Ctrl-C | Cancel (leaves your prompt unchanged) |

With no matches, Enter and Delete close bash-fuzzy-history-search the way Esc does, leaving your prompt unchanged. Delete has no confirmation and no undo.

## Hint plugin in bash

On 64-bit Linux, the build also emits the hint plugin, which draws the rest of a past command that starts with what you typed, in dim text after the cursor. The hint appears only while the cursor is at the end of the line and both your line and the past command are plain printable ASCII, and when the newest matching command cannot be drawn, the next matching command that can is shown instead.

The hint plugin needs glibc 2.34 or newer, bash 5.2 or 5.3 built with loadable builtins, and readline 8.2 or 8.3.

```bash
sudo cp zig-out/lib/libbash_history_autocomplete.so /usr/local/lib/libbash_history_autocomplete.so
```

```bash
# --- bash-history-autocomplete: as-you-type history hint ---
enable -f /usr/local/lib/libbash_history_autocomplete.so bash_history_autocomplete
```

Add the second line to `~/.bashrc`, then reload your shell configuration as in [Replace bash's Ctrl-R](#replace-bashs-ctrl-r).

The `.so` file you copied should be owned by root or by you and writable by no other user, since loading it runs its code in every shell that enables the hint plugin.

Right, End, and Tab accept the hint; Enter clears any hint on screen and submits the line as typed, without accepting it. With no hint on screen, Right, End, and Tab run the command they had before, so Tab still completes file names.

The hint plugin also provides the `delete` subcommand:

```bash
bash_history_autocomplete delete 'make test'
```

The `delete` subcommand deletes every entry in your history whose text is exactly the text you give it, byte for byte (so case matters, and a multi-line entry is one entry); `make test` above is only an example. It leaves the line you are editing untouched, and when no line matches it deletes nothing and says so on your terminal. It does not touch your history file, so the line stays there until something writes your history out; run `history -w` after a deletion, or use the snippet in [Replace bash's Ctrl-R](#replace-bashs-ctrl-r), which does it.
