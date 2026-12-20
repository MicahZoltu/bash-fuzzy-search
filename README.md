# fzhist

A tiny fuzzy search for bash history that replaces bash's built-in Ctrl-R. You type a few letters; fzhist shows the matching commands with the matched letters highlighted, best match first. Press Enter to put the chosen command on your prompt. The repository ships a second installable component, a bash hint plugin that draws the rest of the newest matching history line in dim text as you type, covered under [Prefix hints in bash](#prefix-hints-in-bash).

fzhist opens a compact box of at most 10 rows below your prompt, scrolling the screen if it must, so your previous output stays visible above it. The selected command soft-wraps inside the box so long commands stay readable in full.

## Build

```bash
cd /path/to/this/repo
zig build test
zig build -Doptimize=ReleaseFast
sudo cp zig-out/bin/fzhist /usr/local/bin/fzhist
```

`zig build -Doptimize=ReleaseFast` emits the `fzhist` picker that the `sudo cp` in the block above installs and, on a 64-bit Linux target only, the hint plugin covered under [Prefix hints in bash](#prefix-hints-in-bash).

## Replace bash's Ctrl-R

Add these lines to the end of `~/.bashrc`:

```bash
# --- fzhist: fuzzy Ctrl-R history search ---
fzhist-widget() {
  local line
  line=$(HISTTIMEFORMAT= history | fzhist --query "$READLINE_LINE") || return
  READLINE_LINE="$line"
  READLINE_POINT=${#READLINE_LINE}
}
bind -x '"\C-r": fzhist-widget'
```

Reload your shell configuration (or open a new terminal):

```bash
source ~/.bashrc
```

Now press Ctrl-R at the prompt, type part of a past command, and press Enter. Anything already typed on the prompt becomes the initial search text. The command is placed on your prompt; press Enter again to run it, or edit it first. Cancelling leaves your prompt exactly as you typed it.

## Keys

| Key | Action |
| --- | --- |
| Type | Add to the search text |
| Backspace | Delete the last character |
| Ctrl-Backspace, Alt-Backspace | Delete the last word |
| Up | Move selection to the previous result |
| Down | Move selection to the next result |
| Enter | Put the selected command on the prompt |
| Esc, Ctrl-C | Cancel (leaves your prompt unchanged) |

If the search has no matches, Enter closes the picker the same way Esc does: fzhist prints nothing and exits non-zero, so your prompt is left exactly as you typed it.

## Starting with a search text

`--query TEXT` starts the picker with `TEXT` already in the search box, and works with `--dump` too:

```bash
history | fzhist --query "git c"
fzhist --query "docker" history.txt
history | fzhist --dump --query "git c"
```

With `--dump`, the positional query form still works as well: `fzhist --dump apple history.txt`.

## Preview matches

`--dump` prints the ranked, highlighted matches to standard output, which is handy for checking the ordering (pipe through `less -R` to see the colours):

```bash
HISTTIMEFORMAT= history | fzhist --dump apple | less -R
fzhist --dump apple history.txt | less -R
```

You can also pass a history file to the interactive picker: `fzhist history.txt`.

## Screen layout

The picker opens at most 10 rows (fewer if the terminal is shorter): one search line followed by up to 9 result lines. It stays on the normal screen and uses only rows below your prompt, never painting above the prompt line, the prompt itself included; when the screen is already full the box takes those rows by scrolling, which pushes the top lines into the terminal's scrollback. Text already on the rows the box occupies is covered by the box and blanked on exit, so that output is lost. On exit — Enter, Esc, Ctrl-C, or Enter with no matches — it erases exactly the rows it used and returns the cursor to the prompt line, where bash redraws your prompt with the chosen command, or with what you had typed if you cancelled. The selected result soft-wraps at character boundaries across as many result lines as it needs, scrolling the list to keep it in view; if it wraps to more lines than fit, the first lines that fit are shown. Other results stay on one line and are truncated with `…` when they do not fit. Up and Down move by result, not by visual line.

## Matching rules

A history line matches only if every character you typed appears in it, in the same order (a subsequence). Extra characters in the line are allowed anywhere, but nothing you typed may be missing or out of order, and there is no spell correction or swapping of letters. Results are ranked by how tightly the typed letters fit: fewest unmatched characters before and between the matched letters first, then the shorter line, then the most recent command. Matching is case-sensitive; if the query is lowercase and nothing matches exactly, fzhist tries once more ignoring case. When reading history, leading `history`-style line numbers are stripped, blank lines are skipped, and duplicate commands are kept once at their most recent position. With an empty search box, the most recent commands are shown newest first.

## Prefix hints in bash

On a 64-bit Linux target `zig build -Doptimize=ReleaseFast` also emits `zig-out/lib/libfzhist_hint.so`, the bash hint plugin, which draws a hint while you type; every other target skips it. Loading the plugin needs bash 5.2 or 5.3 that was built with loadable builtins, that exports readline's symbols — including the private `_rl_last_c_pos` and `_rl_horizontal_scroll_mode` the plugin reads — and that ships readline 8.2 or 8.3, the pair on current Debian, Fedora, Arch, and RHEL 10+ releases. The plugin is built for Linux on LP64 with glibc 2.34 or newer, where `dlsym` needs no `libdl`, and mirrors by hand the C struct layouts and `RL_STATE_*` bit positions of readline 8.2 and 8.3, which hold across both releases because readline only appends to its `RL_STATE_*` block. Only readline's version is checked at load: the bash-side structs the plugin mirrors are copied from bash 5.2 and nothing compares them with the running shell at load. Spot-check that bash exports the two private symbols and the version variable, and that the plugin exports only the three `fzhist_hint` symbols — the full list of symbols the plugin resolves is the field names of the `Raw` struct in `src/plugin.zig` — then install the plugin in `/usr/local/lib`:

```bash
nm -D "$(command -v bash)" | grep -E '_rl_last_c_pos|_rl_horizontal_scroll_mode|rl_readline_version'
nm -D zig-out/lib/libfzhist_hint.so | grep fzhist_hint
sudo cp zig-out/lib/libfzhist_hint.so /usr/local/lib/libfzhist_hint.so
```

`enable -f` does not check who owns the file, so make sure the installed plugin is owned by you or root and writable by no other user, since loading it runs its code in every shell that enables it.

Add these lines to the end of `~/.bashrc`:

```bash
# --- fzhist: as-you-type history hint ---
enable -f /usr/local/lib/libfzhist_hint.so fzhist_hint
```

To reload your shell configuration, see [Replace bash's Ctrl-R](#replace-bashs-ctrl-r).

After each keystroke the newest history line that starts with what you have typed is drawn in dim text right after the cursor on the same row, cut at the right margin. The hint appears once at least one character is typed; an empty line is not hinted. Right, End, and Tab accept the hint; with no hint on screen they run the command the key had before the plugin was loaded, readline's own default or a binding of your own, so Tab still completes file names. Enter and Ctrl-J clear the hint before the line runs, unless readline holds the key sequence as a macro or as another keymap: the plugin binds over neither, so the sequence keeps what readline gave it and the plugin does not clear the hint there.

The hint stays off in several states, among them incremental search, a completion listing, vi movement, horizontal scrolling, a numeric argument, and a terminal whose `TERM` is `dumb` or unset; it is also not drawn on a row with no room left. It appears only when the cursor is at the end of the line, the typed text and the matching line are printable ASCII, and readline is in emacs mode or vi insert mode. It matches the start of a history line rather than the fuzzy ranking under [Matching rules](#matching-rules), and it stays on the prompt's own row instead of wrapping or using a second line; a `read -e` started from the shell shows it too, though a `read -e` nested inside a live prompt does not. When bash does not export a symbol the plugin needs, loading prints a line naming it and the hint stays off with your shell untouched, and a readline other than 8.2 or 8.3 fails the load the same way, naming the version it found. `enable -d fzhist_hint` puts back the readline hooks the plugin replaced and leaves nothing that reinstalls them at the next prompt, so the hint stays off until `enable -f` loads the plugin again — re-sourcing `~/.bashrc` does that. Re-sourcing it while the plugin is still loaded warns that the dynamic builtin is already loaded. If another plugin has wrapped one of the readline hooks the plugin installs — `rl_prep_term_function`, `rl_deprep_term_function`, `rl_redisplay_function`, or `rl_attempted_completion_function` — `enable -d` leaves that wrapper where it is and warns on stderr, because the wrapper still calls into the plugin the shell is about to unload; exit that shell instead of unloading the plugin there.

## History exposure on screen

Because the hint redraws the matching history entry on screen as you type its prefix, anything previously typed into history — including a secret in a command line — can become visible again, and enters any terminal recording, scrollback, or shared-session view.

## More options

```bash
fzhist --help
```
