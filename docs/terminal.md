# The terminal panel

The user's shell, in the folder of the session shown, in a panel under the others (Ctrl+`, or the header's Terminal button).

## What runs it

myzig's terminal plugin (`plugins/terminal`, exposed by myzig's build as the `terminal` module):

- **Emulator:** Ghostty's libghostty-vt, loaded at run time (dlopen, LoadLibrary): nothing is linked and no C is compiled. This also sidesteps Ghostty building only with Zig 0.16 while the app is on 0.17.
- **Program:** runs in a pseudo-terminal: `/dev/ptmx` on Linux and macOS, ConPTY on Windows. The shell is the one chosen in Settings → Terminal (see below). `TERM=xterm-256color` and `COLORTERM=truecolor` are set.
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

## Smooth under floods (Herdr's way)

What keeps the window answering while a program prints a lot (a build, `cat` of a big file), in myzig's plugin:

- **Parsing in slices:** the reader parses 16 KB at a time under the lock. Between slices it lets a frame that waits for the lock go first, so a frame never waits more than one slice (about 0.1 ms).
- **The lock only to copy:** a frame holds the lock only while it copies the screen, then draws from the copy while the reader goes on.
- **A 30 Hz output clock:** past 4 KB of output between two frames, the view draws 30 frames a second, and output waits for the frame already asked for. A key's echo draws at once.
- **Measured:** `zig build test -Doptimize=ReleaseFast -Dtest-filter=perf:` in `plugins/terminal`, and `zig build bench` here ("terminal N lines/frame"). A 203×62 terminal takes 0.4–1.2 ms a frame while flooding, and the whole window about 2.5 ms.

## Agents' commands (ACP `terminal/*`)

While Ghostty's library is at hand, bm-relay tells agents it has terminals (`clientCapabilities.terminal`). An agent that runs its commands in the client's then runs them in terminals of bm-relay's (`src/app/agent_terms.zig`):

- **`terminal/create`:** runs the command, with its env and cwd (else the session's folder), in a terminal of its own, started at 120×32 with no tab.
  - A command with no `args` is a command line, run by the shell chosen in Settings → Terminal (`bash -c`, `pwsh -NoProfile -Command`, `cmd /d /s /c`…), as Zed does.
  - `PAGER`, `GIT_PAGER` and `GH_PAGER` are `cat`, so that nothing waits for keys.
- **`terminal/output`:** the screen and scrollback as text (as the terminal shows them, escapes applied), its last `outputByteLimit` bytes, and the exit status once it has one.
- **`terminal/wait_for_exit`:** answered when the program exits.
- **`terminal/kill`:** kills it (its process group on Linux and macOS). The text stays.
- **`terminal/release`:** ends it and frees it, unless the user opened it in a tab. There it stays theirs until they close it.
- **The card:** a call whose content names the terminal (`{"type": "terminal"}`) shows what the command printed, at most every 150 ms. **Show in terminal** opens it in a tab of the panel, as a terminal shows it, and it takes keys: a command that asks something can be answered there.
- **Lifetime:** when the agent stops or its connection goes, its commands with no tab end. A session whose agent still runs a command (a server, a watcher) is not put to rest.
- **Tests:** `src/app/agent_terms_test.zig` drives `tools/mock-acp.mjs` ("terminal", "terminal kill").

## Later

- **Packaging:** ship libghostty-vt next to the executable, so no download is needed.
- **Keeping terminals across restarts:** reopen their folders.

## The shell

Settings → Terminal lists the shells installed; the one chosen runs in new terminals and runs agents' command lines. Terminals already open keep theirs.

- **Auto** (the default): on Windows, the first installed of Git Bash, PowerShell 7, Windows PowerShell and Command Prompt; on Linux and macOS, `$SHELL`.
- **Windows:** Git Bash is Git for Windows' `Git\bin\bash.exe`, looked for under Program Files, `%LOCALAPPDATA%\Programs`, Scoop, and beside the `git.exe` on the PATH; never System32's `bash.exe`, which is WSL's. It starts as a login shell (`--login -i`), so Git's `/etc/profile` puts its tools on the PATH. PowerShell 7, Windows PowerShell, Command Prompt and WSL are offered too.
- **Linux and macOS:** bash, zsh, fish and sh, where they are on the PATH.
- A shell chosen but no longer installed falls back to Auto. What is installed is looked for once a run (`src/app/shells.zig`).
