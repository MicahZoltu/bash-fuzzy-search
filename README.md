# fzhist

A tiny fuzzy search for bash history that replaces bash's built-in Ctrl-R. You type a few letters; fzhist shows the matching commands with the matched letters highlighted, best match first. Press Enter to put the chosen command on your prompt.

The repository also ships an optional bash hint plugin that draws the rest of the newest matching history line in dim text as you type, covered under [Prefix hints in bash](#prefix-hints-in-bash).

## Build

Requires Zig 0.17.1: `build.zig.zon` pins `minimum_zig_version` to that release, so any other Zig fails the build with a version error.

```bash
zig build
sudo cp zig-out/bin/fzhist /usr/local/bin/fzhist
```

`zig build` emits `zig-out/bin/fzhist` and, on a 64-bit Linux target only, `zig-out/lib/libfzhist_hint.so`. `zig build test` runs the unit tests. Adding `-Doptimize=ReleaseFast` builds the same two files optimized.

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

Reload your shell configuration with `source ~/.bashrc`, or open a new terminal, then press Ctrl-R at the prompt, type part of a past command, and press Enter. The command is placed on your prompt; press Enter again to run it, or edit it first. Cancelling leaves your prompt as you typed it.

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

With no matches, Enter closes the picker the way Esc does: fzhist prints nothing and exits non-zero, so your prompt is left as you typed it.

## Prefix hints in bash

On a 64-bit Linux target the build also emits `zig-out/lib/libfzhist_hint.so`, a bash loadable builtin that draws the rest of the newest history line starting with what you have typed in dim text right after the cursor.

Loading it needs bash 5.2 or 5.3, built with loadable builtins, on readline 8.2 or 8.3. In any other shell the load fails, prints a line naming the missing symbol or the readline version it found, and leaves the shell untouched.

```bash
sudo cp zig-out/lib/libfzhist_hint.so /usr/local/lib/libfzhist_hint.so
```

Add this line to `~/.bashrc`, then reload your shell configuration as in [Replace bash's Ctrl-R](#replace-bashs-ctrl-r). Keep the installed file owned by root or you and writable by no other user, since loading it runs its code in every shell that enables it.

```bash
# --- fzhist: as-you-type history hint ---
enable -f /usr/local/lib/libfzhist_hint.so fzhist_hint
```

Right, End, and Tab accept the hint. With no hint on screen those keys run the command they had before, so Tab still completes file names.
