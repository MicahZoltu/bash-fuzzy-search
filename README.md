# bash-fuzzy-history-search

A small Ctrl-R history search for bash that replaces bash's built-in Ctrl-R. Type one or more words separated by spaces: bash-fuzzy-history-search lists the past commands that contain every word in the order you typed (case insensitive), newest first, with the words you typed highlighted.

Ability to delete history items from Ctrl-R search.

A small bash plugin for inline auto-complete from history, plus `cd` and `ls` directory hints.

## Build and Install

Requires Zig 0.17.1 or newer.

```bash
zig build
sudo cp zig-out/bin/bash-fuzzy-history-search /usr/local/bin/bash-fuzzy-history-search
sudo cp zig-out/lib/libbash_history_autocomplete.so /usr/local/lib/libbash_history_autocomplete.so
```

`zig build test` runs the unit tests. Add `-Doptimize=ReleaseFast` to `zig build` for an optimized build.

## Replace bash's Ctrl-R

### Requirements
* 64-bit linux
* glibc 2.34+
* bash 5.2+
* readline 8.2+
* `HISTFILE` set
* `HISTTIMEFORMAT` set

Note: Delete feature deletes every copy of the selected command from your history and your history file, not only the row you selected.

Add this block to the end of `~/.bashrc`.

```bash
# The history reload, the Ctrl-R search and the hint all come from this plugin.  Idempotent.
if [[ -r /usr/local/lib/libbash_history_autocomplete.so ]] && [[ $(type -t bash_history_autocomplete) != builtin ]]; then
	enable -f "/usr/local/lib/libbash_history_autocomplete.so" bash_history_autocomplete
fi
# Needed to make the history file parsable when it contains multi-line entries.
HISTTIMEFORMAT='%F %T '
# Your shells share one history file only if a shell appends to it on exit instead of replacing it.
shopt -s histappend
# Append to history file on disk after every command so parallel shell sessions stay in sync.  Idempotent.
if [[ ! " ${PROMPT_COMMAND[*]} " == *" history -a "* ]]; then
    PROMPT_COMMAND+=('history -a')
fi
# Bind ctrl-r to use this tool instead of built-in.
bind -x '"\C-r": bash_history_autocomplete pick'
```

Note: Other shells keep a deleted line until their next Ctrl-R.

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

## Hint Plugin in Bash

Ghosted text shows up as you type, populating with the most recent command that is an exact match for what you have typed so far.

If you start a command with `cd ` or `ls ` it will instead show ghosted characters from a directory list.

Note: Directory list items with spaces or special characters aren't supported and will not show up.

Right, End, and Tab accept the hint; Enter clears any hint on screen and submits the line as typed, without accepting it. With no hint on screen, Right, End, and Tab run the command they had before, so Tab still completes file names when the plugin has nothing to accept.

## Project Layout

- `src/bash/`: the readline, history and bash symbols the plugin resolves at load, and the C function types it calls them through.
- `src/dir/`: the background directory listing behind `cd ` and `ls ` hints: the forked child, its pipe and the one-listing cache.
- `src/hint/`: the inline hint: which lines the plugin owns, which name it offers, and the dim suffix it draws.
- `src/history/`: the history list and history file: deleting a command, reloading and persisting, and the line accounting in the two units readline disagrees on.
- `src/picker/`: the Ctrl-R picker: its keys, layout, matching and terminal handling.
- `src/plugin/`: the bash plugin: readline hooks, key bindings, the hint session and the hand-off to the picker.
- `src/proc/`: the picker child: locating the executable, its environment, its fork and the reply it returns.
- `src/testing/`: the in-memory fakes and real-child fixtures the tests run against.

