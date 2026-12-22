# bash-fuzzy-history-search

A tiny fuzzy search for bash history that replaces bash's built-in Ctrl-R. You type a few letters; bash-fuzzy-history-search shows the matches with the letters you typed highlighted, best match first. Each row starts with a marker, `>` on the selected match and a space on the others, followed by that match's rank. Press Enter to put the selected command on your prompt.

The window scrolls to keep the selected match in view as you step through the matches, and the ranks count from the top of the match list rather than the top of the window.

An optional hint plugin draws the rest of the newest matching history line after your cursor and adds the `delete` subcommand; both are covered under [Hint plugin in bash](#hint-plugin-in-bash).

## Build

Requires Zig 0.17.1 or newer; an older Zig stops with a version error.

```bash
zig build
sudo cp zig-out/bin/bash-fuzzy-history-search /usr/local/bin/bash-fuzzy-history-search
```

`zig build test` runs the unit tests. Add `-Doptimize=ReleaseFast` to `zig build` for an optimized build.

## Replace bash's Ctrl-R

Delete has no undo. Read this before you paste the snippet below:

- It deletes every copy of the selected command's text from your history and your history file, not only the row you selected.
- The snippet runs `history -w` after a deletion, so a command another terminal adds to your history file at that instant can be lost, and your history file must be no longer than `HISTSIZE` lines.
- Copy `~/.bash_history` before you use Delete; that copy is the only way back.

The snippet relies on your history file and your shells staying in step, which `shopt -s histappend` with `history -a` and `history -n` in `PROMPT_COMMAND` does:

```bash
shopt -s histappend
PROMPT_COMMAND='...;history -a;history -n;'
```

Add these lines to the end of `~/.bashrc`:

```bash
# --- bash-fuzzy-history-search: fuzzy Ctrl-R history search ---
bash-fuzzy-history-search-widget() {
  local line
  line=$(HISTTIMEFORMAT= history | bash-fuzzy-history-search) || case $? in
    2)
      history -n
      bash_history_autocomplete delete "$line" && history -w
      return 0
      ;;
    *) return 0 ;;
  esac
  READLINE_LINE="$line"
  READLINE_POINT=${#READLINE_LINE}
}
bind -x '"\C-r": bash-fuzzy-history-search-widget'
```

Reload your shell configuration with `source ~/.bashrc`, or open a new terminal. Then press Ctrl-R at the prompt, type part of a past command, and press Enter. The selected command is placed on your prompt; press Enter again to run it, or edit it first.

Pressing Delete instead of Enter deletes at once, with no confirmation and no undo: bash-fuzzy-history-search closes without putting a command on your prompt, and the snippet passes the selected command to the hint plugin's `delete` subcommand and then writes your history out to your history file. This needs the hint plugin: see [Hint plugin in bash](#hint-plugin-in-bash). Enter is unchanged: it puts the selected command on your prompt.

## Keys

| Key | Action |
| --- | --- |
| Type | Add to the search text |
| Backspace | Delete the last character; Ctrl-H (0x08), which many terminals send for Backspace, deletes the last word |
| Ctrl-Backspace, Alt-Backspace | Delete the last word |
| Delete | Delete the selected match from your history (needs the hint plugin) |
| Up | Move selection to the previous match, stopping at the first |
| Down | Move selection to the next match, stopping at the last |
| Enter | Put the selected command on the prompt |
| Esc, Ctrl-C | Cancel (leaves your prompt unchanged) |

With no matches, Enter and Delete close bash-fuzzy-history-search the way Esc does, leaving your prompt unchanged.

## Hint plugin in bash

On 64-bit Linux the build emits the hint plugin in addition to `bash-fuzzy-history-search`; the hint plugin draws the rest of the newest history line starting with what you typed, in dim text after the cursor.

The hint plugin needs glibc 2.34 or newer, bash 5.2 or 5.3 built with loadable builtins, and readline 8.2 or 8.3.

```bash
sudo cp zig-out/lib/libbash_history_autocomplete.so /usr/local/lib/libbash_history_autocomplete.so
```

Add this line to `~/.bashrc`, then reload your shell configuration as in [Replace bash's Ctrl-R](#replace-bashs-ctrl-r). Keep the installed file owned by root or you and writable by no other user, since loading it runs its code in every shell that enables the hint plugin.

```bash
# --- bash-history-autocomplete: as-you-type history hint ---
enable -f /usr/local/lib/libbash_history_autocomplete.so bash_history_autocomplete
```

Right, End, and Tab accept the hint; Enter clears a showing hint and submits the line as typed, without accepting it. With no hint on screen those keys run the command they had before, so Tab still completes file names.

The hint plugin also provides the `delete` subcommand:

```bash
bash_history_autocomplete delete 'make test'
```

The `delete` subcommand deletes every line in your history whose text is exactly `make test`. When no line matches it deletes nothing and says so on your terminal. It does not touch your history file, so the line stays there until something writes your history out. A deletion leaves the entry gone and your prompt as it was; run `history -w` after a deletion, or use the snippet in [Replace bash's Ctrl-R](#replace-bashs-ctrl-r), which does it for you.
