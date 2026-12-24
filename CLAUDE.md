# bm-relay

A Zig desktop client for ACP coding agents, on the myzig UI library (`../../projects/myzig`, a path dependency).

## Build and test

- `zig build test`: the tests, in Debug.
- `zig build bench`: frame timings and memory, in ReleaseSmall (`perf:` tests).
- `zig build -Dtarget=x86_64-windows-gnu`: check that the Windows build still compiles.

## Immediate-mode UI: never free what the frame is still drawing

myzig is immediate mode: every frame calls the views top to bottom, and a button's click comes back while the view that drew it is still running. If an action frees state and the same view then keeps using a pointer it took earlier, the app reads freed memory and crashes. Zig has no borrow checker, and a release build has no safety check that catches this.

Example: the Editor's × freed `a.editor` from inside `editor_view.draw`, which went on to draw the tree and tabs from `e`. Closing the tab shown freed the `*Open` that the view passed to `editor()` next.

Rules:

1. **Taken a pointer into state (`const e = &a.editor.?`, `e.current()`, `s` of a list)?** Then any action in that view that can free it must end the drawing of what depended on it. Either:
   - return right after the action (`if (bar(a, c, e)) return;`, where `bar` returns whether it closed the panel), or
   - look the pointer up again after the action (`if (e.current()) |o| ...` after the tab strip).
2. **Close, delete or remove from a list in place only when nothing after it in the frame uses the item.** Otherwise do it after the loop (keep `close_at: ?usize`, act once the `for` is done), or from a dialog, which runs after the panels have drawn.
3. **A panel's draw re-checks its state after its header**, as `changes_view.draw` does: `header(a, c); if (a.changes == null) return;`.
4. **Write a test for each close or delete action that clicks it and draws two more frames.** In Debug, Zig fills freed memory with `0xaa`, so the test crashes where the release build only misbehaves. Icon buttons carry their tooltip as a screen-reader label (`k.iconButton`), so a test can find them by it (see `clickNamed` in `src/views/editor_test.zig`).

## Other conventions

- Zig 0.17: no shadowing, and no doc comments on tests (use `//`).
- Work that is slow or blocks (disk, processes, JSON of an agent's lines) stays off the window's thread: `mainthread.post` hands results back.
- Commit messages say what changed for the user and why, in plain sentences.
