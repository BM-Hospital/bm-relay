# The terminal panel

The user's shell, in the folder of the session shown, in a panel under the others (Ctrl+`, or the header's Terminal button).

## What runs it

myzig's terminal plugin (`plugins/terminal`, exposed by myzig's build as the `terminal` module):

- **Emulator:** Ghostty's libghostty-vt, loaded at run time (dlopen, LoadLibrary): nothing is linked and no C is compiled. This also sidesteps Ghostty building only with Zig 0.16 while the app is on 0.17.
- **Program:** runs in a pseudo-terminal: `/dev/ptmx` on Linux and macOS, ConPTY on Windows. The shell is `$SHELL`, else `/bin/sh` (zsh on macOS), and PowerShell on Windows. `TERM=xterm-256color` and `COLORTERM=truecolor` are set.
- **Threads:** a reader thread reads the program's output and feeds it to the emulator under the terminal's lock, so parsing is off the window's thread. A writer thread types into it in order, and a waiter thread notes the exit.
- **Events** reach the main thread through the mainthread plugin, coalesced: one post per batch, whatever the number of reads.
- **Screen:** 16, 256 and 24-bit colors, styles, the scrollback (10 MB), the alternate screen, selection and copy, the mouse for programs that take it, links, bracketed paste and focus reports.

## The library

Loading looks for libghostty-vt in these places, in order:
1. `$MYZIG_GHOSTTY_VT`;
2. next to the executable (where a packaged app ships it);
3. the user's cache, `<cache>/myzig/natives/<sha256>/`.

If it is found nowhere, the panel offers to download it. The download comes from mygo's release of Ghostty befcdfd2c3a1 (about 2.5 MB; ConPTY's two files too on Windows) into the cache, and is checked against the SHA-256 in `myzig-plugin.json`. It runs off the main thread (`terms.download`), and a terminal opens once it is done.

## The app's side

- **`src/app/terms.zig`:**
  - The list of terminals, the one shown, the panel shown or not, its height, and whether the library is there.
  - A terminal keeps running while the panel is hidden. Closing its tab ends its program, and the panel closes with the last tab.
  - Output redraws the window only while that terminal shows: one hidden, or in another tab, draws nothing (as Herdr's panes out of view).
  - Titles (OSC 0, 2) name the tabs, else the folder's name.
- **`src/views/terminal_view.zig`:**
  - The bar: tabs with their ×, + for a new terminal, and × to hide the panel.
  - The terminal shown, which takes the keyboard when the panel opens or a tab is chosen.
  - What the panel needs first, if the library is missing.
- **`src/views/root.zig`:** the panel sits under the session and the side panels, as wide as they are. Its top edge drags its height; a double click sets it back to 300.
- **Shortcuts:** while the terminal has the keyboard (Linux, Windows), the app's Ctrl shortcuts let the keys through to the shell (Ctrl+K, Ctrl+N, Ctrl+O…). Ctrl+` still toggles the panel. On macOS the app's shortcuts are Command's and do not clash.
- **Folder menu:** a folder's right-click menu has "Open in terminal".

## Later

- **ACP's terminals:** agents run commands in terminals of the app's own (`terminal/create`, `terminal/output`…), shown live in the thread and in this panel.
- **Packaging:** ship libghostty-vt next to the executable, so no download is needed.
- **Keeping terminals across restarts:** reopen their folders.
