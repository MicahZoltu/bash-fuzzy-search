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

## Module Map

- `src/bash/`: the readline, history and bash symbols the plugin resolves at load, and the C function types it calls them through.
- `src/dir/`: the background directory listing behind `cd ` and `ls ` hints: the forked child, its pipe and the one-listing cache.
- `src/hint/`: the inline hint: which lines the plugin owns, which name it offers, and the dim suffix it draws.
- `src/history/`: the history list and history file: deleting a command, reloading and persisting, and the line accounting in the two units readline disagrees on.
- `src/picker/`: the Ctrl-R picker: its keys, layout, matching and terminal handling.
- `src/plugin/`: the bash plugin: readline hooks, key bindings, the hint session and the hand-off to the picker.
- `src/proc/`: the picker child: locating the executable, its environment, its fork and the reply it returns.
- `src/testing/`: the in-memory fakes and real-child fixtures the tests run against.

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
# A command spanning several lines reloads whole only when each entry has a boundary in the history file.
HISTTIMEFORMAT='%F %T '
# Your shells share one history file only if a shell appends to it on exit instead of replacing it.
shopt -s histappend
# Ctrl-R reloads your history from your history file, so a command you have not appended yet would be lost.  Idempotent.
if [[ ! " ${PROMPT_COMMAND[*]} " == *" history -a "* ]]; then
    PROMPT_COMMAND+=('history -a')
fi
# Without this binding Ctrl-R runs bash's own history search instead of bash-fuzzy-history-search.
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

The plugin draws the rest of a past command that starts with what you typed, in dim text after the cursor. A `cd ` or `ls ` line instead completes the last word from the directory you are typing in, read in the background; a directory slow enough to be cut off answers from the names read so far. Those lines never fall back to history. A directory suggestion ends with `/`, and for `ls ` directories rank ahead of files.

A hint understands `~`, `./` and `../`, and skips earlier short options such as `-l`, `-la` and `-l -a`; a long option or any other form produces no hint.

A name is offered only when it can go on the prompt as it stands, so nothing the plugin suggests ever needs quoting. In a very large directory a matching name can be missing from the hint, and on a filesystem that reports `DT_UNKNOWN` for every entry no directory is offered at all.

Right, End, and Tab accept the hint; Enter clears any hint on screen and submits the line as typed, without accepting it. With no hint on screen, Right, End, and Tab run the command they had before, so Tab still completes file names when the plugin has nothing to accept.
