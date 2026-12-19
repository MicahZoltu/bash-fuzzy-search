# fzhist

A tiny fuzzy search for bash history that replaces bash's built-in Ctrl-R. You type a few letters; fzhist shows the matching commands with the matched letters highlighted, best match first. Press Enter to put the chosen command on your prompt.

## Build

Requires Zig 0.17.1. If you do not have Zig yet, install it once:

```bash
mkdir -p ~/.local/zig
curl -L https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz | tar -xJ --strip-components=1 -C ~/.local/zig
export PATH="$HOME/.local/zig:$PATH"
```

Then build fzhist and install it:

```bash
cd /path/to/this/repo
zig build test
zig build -Doptimize=ReleaseFast
sudo cp zig-out/bin/fzhist /usr/local/bin/fzhist
```

`/usr/local/bin` is on the default `PATH` on macOS and mainstream Linux distributions, so `fzhist` works right away without editing `PATH` or creating a new directory.

## Replace bash's Ctrl-R

Add these lines to the end of `~/.bashrc`:

```bash
# --- fzhist: fuzzy Ctrl-R history search ---
fzhist-widget() {
  local line
  line=$(HISTTIMEFORMAT= history | fzhist) || return
  READLINE_LINE="$line"
  READLINE_POINT=${#READLINE_LINE}
}
bind -x '"\C-r": fzhist-widget'
```

Reload your shell configuration (or open a new terminal):

```bash
source ~/.bashrc
```

Now press Ctrl-R at the prompt, type part of a past command, and press Enter. The command is placed on your prompt; press Enter again to run it, or edit it first.

## Keys

| Key | Action |
| --- | --- |
| Type | Add to the search text |
| Backspace | Delete the last character |
| Ctrl-U | Clear the search text |
| Ctrl-W | Delete the last word |
| Up, Ctrl-S, Shift-Tab | Move selection to the previous result |
| Down, Ctrl-R, Tab | Move selection to the next result |
| PageUp / PageDown | Move selection up / down |
| Enter | Put the selected command on the prompt |
| Esc, Ctrl-C, Ctrl-G | Cancel (leaves your prompt unchanged) |
| Ctrl-L | Redraw the screen |

## Preview without the full screen

`--dump` prints the ranked, highlighted matches to standard output, which is handy for checking the ordering (pipe through `less -R` to see the colours):

```bash
HISTTIMEFORMAT= history | fzhist --dump apple | less -R
fzhist --dump apple history.txt | less -R
```

You can also pass a history file to the interactive picker: `fzhist history.txt`.

## Matching rules

A history line matches only if every character you typed appears in it, in the same order (a subsequence). Extra characters in the line are allowed anywhere, but nothing you typed may be missing or out of order, and there is no spell correction or swapping of letters. Results are ranked by how tightly the typed letters fit: fewest unmatched characters before and between the matched letters first, then the shorter line, then the most recent command. Matching is case-sensitive; if the query is lowercase and nothing matches exactly, fzhist tries once more ignoring case. When reading history, leading `history`-style line numbers are stripped, blank lines are skipped, and duplicate commands are kept once at their most recent position. With an empty search box, the most recent commands are shown newest first.

## More options

```bash
fzhist --help
```
