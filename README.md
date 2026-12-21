# bash-fuzzy-history-search

A tiny fuzzy search for bash history that replaces bash's built-in Ctrl-R. You type a few letters; bash-fuzzy-history-search shows the matches with the letters you typed highlighted, best match first. Each row starts with a marker, `>` on the selected match and a space on the others, followed by that match's rank; a selected match that wraps onto several lines shows the marker and the rank only on its first line. The ranks stay absolute as the window scrolls: the first row of the window can be rank 7 rather than 1. Press Enter to put the selected command on your prompt.

The window scrolls to keep the selected match near the middle of its rows, so the results coming next stay visible as you step down. It stops at the first and last match rather than scrolling past them. A list that fits the window still scrolls in one case: when the selected match wraps to several lines near the end of the list, the wrapped rows push earlier matches off the top.

An optional hint plugin draws the rest of the newest matching history line after your cursor and adds the `delete` subcommand; both are covered under [Hint plugin in bash](#hint-plugin-in-bash).

## Build

Requires Zig 0.17.1 or newer; an older Zig stops with a version error.

```bash
zig build
sudo cp zig-out/bin/bash-fuzzy-history-search /usr/local/bin/bash-fuzzy-history-search
```

`zig build test` runs the unit tests. Add `-Doptimize=ReleaseFast` to `zig build` for an optimized build.

## Replace bash's Ctrl-R

Pressing Delete can permanently remove lines from your `~/.bash_history` that the picker never showed you, and confirming a deletion makes the snippet below rewrite your whole history file, so read these three warnings before you paste it:

- The deletion removes every copy of the text, not only the row you selected: every line in this shell's history and every line in your history file that reads exactly as the entry you confirmed goes, so copies the list never showed you, in a line below the visible window and in the file itself, go too.
- The snippet runs `history -n` before the deletion, so a line another shell has just appended to your history file is imported into your history and deleted along with the copies already there. It then runs `history -w`, which rewrites your history file from this shell's memory and so loses any command another terminal added between those two steps; close your other shells before you press Delete.
- The snippet also deletes lines your history file holds and your history never did. bash keeps only `HISTSIZE` lines in your history, so when your history file holds more lines than that, because your `HISTFILESIZE` is larger or you set `shopt -s histappend`, `history -w` deletes the extra lines. Raise your `HISTSIZE` to cover your history file.

There is no undo: making a copy of `~/.bash_history` before you use Delete is the only recovery for a line you delete by mistake.

Add these lines to the end of `~/.bashrc`:

```bash
# --- bash-fuzzy-history-search: fuzzy Ctrl-R history search ---
bash-fuzzy-history-search-widget() {
  local line
  line=$(set +o pipefail; HISTTIMEFORMAT= history | bash-fuzzy-history-search) || case $? in
    2)
      if [ "$(type -t bash_history_autocomplete)" != builtin ]; then
        echo 'bash-fuzzy-history-search: hint plugin is not loaded; nothing deleted' >&2
        return 0
      fi
      [ "$(bash_history_autocomplete delete 2>/dev/null; echo $?)" = 2 ] || { echo 'bash-fuzzy-history-search: hint plugin is stale; nothing deleted' >&2; return 0; }
      history -n || echo 'bash-fuzzy-history-search: history -n failed; other shells may still keep the entry' >&2
      bash_history_autocomplete delete "$line" || return 0
      history -w || echo 'bash-fuzzy-history-search: history -w failed; the deletion is not written' >&2
      unset line
      return 0
      ;;
    126|127)
      echo 'bash-fuzzy-history-search: picker not found or not executable' >&2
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

Pressing Delete instead of Enter asks first. bash-fuzzy-history-search stays open, names the entry it would delete, and says that the deletion is permanent; press `y` to go ahead, or any other key to cancel the deletion and go back to the list with nothing deleted. Showing the confirmation discards the keys you typed ahead of the Delete key press, so a queued `y` cannot confirm the deletion; the confirmation answers the first key you press after the prompt appears, and typing `y` there confirms the deletion instead of adding that letter to your next search. The confirmation line shows the entry's name, so in a very narrow terminal that line clips; the selected row stays highlighted in the list, so the entry being deleted is still on screen.

When you confirm, bash-fuzzy-history-search returns the status `2` instead of a command for your prompt. The snippet passes the entry as bash stores it to the hint plugin's `delete` subcommand and then writes your history out to your history file, so the text is deleted there too. This needs the hint plugin: see [Hint plugin in bash](#hint-plugin-in-bash).

If `history -n` fails, the deletion is still written to your history file, and the `history -w` that writes it rewrites the file from this shell's memory, so a line another shell has just appended to that file is removed from the file even though this shell never had it and never deleted it; the snippet prints a warning naming the step that failed. If `history -w` fails, the deletion is not written. bash writes your history to a temporary file and renames it over your history file, so a `history -w` that fails before that rename, in an unwritable directory for instance, leaves your history file as it was; a write that stops partway through, under a file-size limit or on a full disk, still puts the incomplete file in place, because bash 5.2.37 reports that write as a success and your history file is left truncated or incomplete.

When the `delete` subcommand fails it deleted nothing, and the snippet skips `history -w` and leaves your history file alone. A deletion that matched no line prints a notice saying your history is unchanged; a `delete` the subcommand cannot read as `delete <text>`, an empty text for instance, prints its usage line instead. The snippet also checks that the hint plugin is really loaded before it calls the subcommand, so without the plugin nothing is deleted, your history file is not rewritten, and a program named `bash_history_autocomplete` on your `PATH` is never run with your history text. When the plugin is not loaded the snippet prints a notice on your terminal, so a confirmed Delete never fails silently. The snippet then probes the plugin by running `delete` with no text: the current plugin rejects that with status `2`, while a plugin from before the `delete` subcommand answers `0`, so anything other than `2` means the plugin is stale. With a stale plugin the snippet prints a notice on your terminal and leaves your history file alone, instead of running `history -w` after a deletion that removed nothing. If you use an older version of the snippet, Delete does nothing until you replace it with the snippet above.

Another open shell still holds the line in its own history and writes it back when it exits, so the text can reappear in your history file. If the line does come back, press Delete on it again in the shell that wrote it.

## Keys

| Key | Action |
| --- | --- |
| Type | Add to the search text |
| Backspace | Delete the last character; Ctrl-H (0x08), which many terminals send for Backspace, deletes the last word |
| Ctrl-Backspace, Alt-Backspace | Delete the last word |
| Delete | Ask to delete the selected match from your history |
| Up | Move selection to the previous match, stopping at the first |
| Down | Move selection to the next match, stopping at the last |
| Enter | Put the selected command on the prompt |
| Esc, Ctrl-C | Cancel (leaves your prompt unchanged) |

With no matches, Enter and Delete close bash-fuzzy-history-search the way Esc does, leaving your prompt unchanged.

Pressing Delete deletes every copy of the selected match's text from your history, but not on the first press: the first press shows which entry would be deleted and that the deletion is permanent, `y` or `Y` confirms it, and any other key cancels it and leaves you browsing. Once you confirm, there is no undo. Esc and Ctrl-C cancel the whole search, so a Delete you have not confirmed deletes nothing.

The hint plugin's `delete` subcommand deletes a history line only when the whole line reads exactly as the text bash-fuzzy-history-search passes on, and for a deletion that text is the selected entry as bash stores it, not as the row shows it. So an entry stored with leading whitespace, or with a trailing carriage return, deletes exactly the entry you confirmed: the whitespace and the carriage return travel with the text, and a row that shows less than its entry stores still deletes that entry and no other. A past command that spans more than one row is the exception: it is one stored entry, but each of its rows is one line of the history listing, so the text passed on is that row's line alone, which matches no entry unless another entry stores exactly that line.

Enter is unchanged: the prompt receives what the row shows, so a past command that spans several rows puts only the selected row's line on your prompt, a line stored with leading whitespace loses that whitespace there, and a line stored with a trailing carriage return loses it.

A row whose text matches no stored line deletes nothing: the `delete` subcommand prints a notice saying your history is unchanged, and the entry stays in your `~/.bash_history`.

## Hint plugin in bash

On 64-bit Linux the build emits the hint plugin in addition to `bash-fuzzy-history-search`; the hint plugin draws the rest of the newest history line starting with what you typed, in dim text after the cursor.

The hint plugin needs glibc 2.34 or newer, bash 5.2 or 5.3 built with loadable builtins enabled and exporting readline's private symbols, and readline 8.2 or 8.3. Only a missing readline symbol or a readline other than 8.2 or 8.3 fails the load, printing a message and leaving your shell untouched; the bash version is never checked, so a bash other than 5.2 or 5.3 loads against layouts the plugin assumes. A shell that does not export the readline symbols the `delete` subcommand uses fails the load the same way, so you lose the hint as well as the deletion.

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

The `delete` subcommand deletes every line in your history whose text is exactly `make test`. When no line matches it deletes nothing and says so on your terminal, so a deletion that found nothing never looks like a success; a `delete` it cannot read as `delete <text>`, such as one with an empty text, prints its usage line and deletes nothing either. It does not touch your history file, so the line stays there until something writes your history out. A deletion leaves your history and prompt this way: the entry gone, the prompt as it was.

The loaded plugin can now remove history entries as well as draw hints, so the install rule above matters more than it did: keep the installed file owned by root or you and writable by no other user, or another user who can write that file can delete lines from your history.

Run `history -w` after a deletion, or use the snippet in [Replace bash's Ctrl-R](#replace-bashs-ctrl-r), which does it for you. Before you write your history out, read that section's notes on what else the snippet deletes and when a deleted line can come back.
