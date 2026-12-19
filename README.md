# fzhist

A tiny fuzzy search for bash history that replaces bash's built-in Ctrl-R. You type a few letters; fzhist shows the matching commands with the matched letters highlighted, best match first. Press Enter to put the chosen command on your prompt.

fzhist opens a compact box of at most 10 rows below your prompt, scrolling the screen if it must, so your previous output stays visible above it. The selected command soft-wraps inside the box so long commands stay readable in full.

## Build

```bash
cd /path/to/this/repo
zig build test
zig build -Doptimize=ReleaseFast
sudo cp zig-out/bin/fzhist /usr/local/bin/fzhist
```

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

## More options

```bash
fzhist --help
```
