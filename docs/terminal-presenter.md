<!-- Generated from site/content/docs/terminal-presenter.smd by tools/docs/gen-md.mjs: edit that file. -->

# Terminal presenter

Run compiled Oriel views in a terminal on Linux, macOS and Windows.

Use `-Dtui=true` to run a compiled `.oriel` view in an interactive terminal.
The presenter uses the same Zig driver, view bindings, layout, and command
handlers as Oriel's native windows. It uses the terminal's alternate screen,
true color, keyboard, mouse, and current size.

Download the portable System Monitor archive for your platform from the
[Oriel release page](https://github.com/highercomve/Oriel/releases/latest).
Choose the asset ending in `portable-linux-x86_64.tar.gz` on x86-64 Linux or
`portable-macos-arm64.tar.gz` on an Apple Silicon Mac.
The Apple Silicon archive starts with the release after v0.23.3.
Extract it and run `./install.sh` from the extracted directory. The installer
puts `osm` in `~/.local/bin` without `sudo`. On macOS it also installs
Oriel System Monitor in `~/Applications`.

```sh
osm        # Terminal monitor
osm --gui  # Desktop monitor
```

If `~/.local/bin` is outside your `PATH`, use `~/.local/bin/osm`. You can
also run `./osm` or `./osm --gui` directly from the extracted directory.
On Linux, the terminal monitor uses the system GLib libraries and the desktop
monitor uses the same AppImage as the standalone desktop download. On macOS,
`osm --gui` opens the bundled Oriel System Monitor app.

Try the existing examples from the repository root:

| Example | Run |
| --- | --- |
| System Monitor | `cd examples/system-monitor && zig build run -Dtui=true` |
| Breakout | `cd examples/breakout && zig build run -Dtui=true` |
| Render Bench | `cd examples/render-bench && zig build run -Dtui=true` |

Use Tab and Shift+Tab to move focus, Enter or Space to activate controls, and
the arrow or page keys to scroll when the view has a scroller. Mouse clicks
and the wheel work in terminals that report them. In Breakout, Space launches
the ball and the mouse or left and right arrows move the paddle. Ctrl+C or
Ctrl+D requests exit, even during an incomplete escape sequence.

## Adding it to an app

Pass `.tui = true` to the Oriel dependency in `build.zig`, then build with the
usual `oriel.addApp` entry point. The flag enables the compiled `.oriel` engine,
so configure your `oriel.ui.Driver` before calling `oriel.main`. Keep the view
files and bindings you use with `-Dzig_ui`. Apps can check `oriel.options.tui`
for terminal-specific behavior.

Two optional `oriel.ui.Driver` fields control terminal input semantics:

- `terminal_binding: ?*const fn (*const Engine, i64) u64 = null`: a read-only
  callback returning a non-zero semantic token (or revision) for reused
  terminal targets or their ancestors. When a node is rebound to another item,
  returning a different token invalidates any held click or context gesture on
  the old item while still permitting label-only updates on the same item.
  Returning `0` (or leaving `terminal_binding` unset) marks the node unbound.
  Without an explicit identity along the target path, the presenter also
  checks accessible labels and cancels the gesture when one changes.
- `terminal_hold_keys: []const []const u8 = &.{}`: opt-in key names (for
  example `&.{ "ArrowLeft", "ArrowRight" }` in Breakout) for which the terminal
  presenter synthesizes `keyup` after key-repeat input goes quiet, since
  terminals do not report native key-up events.

## Scope

- Linux and macOS use a POSIX terminal. Windows uses an interactive Windows
  console with virtual terminal output. The CI workflow includes Linux PTY
  tests and Windows and macOS type-checks. It uses a Linux-hosted Windows
  console mock for mode restoration and rollback.
  Linux still uses GLib for shared paths, settings, and logging. Applications
  using `oriel.log.logFn` write to their log file during presentation. Direct
  output from another logger or process can interfere with the display.
- One window uses up to 300 columns by 120 rows. An 8×16 layout-pixel grid maps to terminal cells.
  Changed rows are drawn in a synchronized update on terminals that support it.
  Text supports common single-column Unicode characters, including Greek and
  Cyrillic. Set your terminal's East Asian Ambiguous character width to one
  column. Unsupported glyphs display as `?`. Text fields support typing and
  deleting at the end. Use Tab, Shift+Tab, or click to focus a select or slider.
  Selects show the current option. Up/Left and Down/Right choose the previous
  or next option. Sliders show a track and thumb. Left/Down and Right/Up move
  one step. Home and End choose the endpoints for either control. Each
  keyboard edit commits immediately. Standalone Escape waits 35 ms to
  distinguish it from the start of an escape sequence. Canvas draws
  solid rectangles and basic paths at half-cell height, with text at full-cell
  resolution and rectangular clipping.
- POSIX resize is driven by `SIGWINCH` when attached to a controlling terminal.
  Windows and POSIX sessions without a controlling terminal poll every 50 ms.
- WebView frontends, JavaScript frontends, native window operations, graphics
  such as images and video, and system UI such as trays, dialogs, and clipboard
  are outside the current presenter. Android and iOS keep their mobile presenters.
- Exit with Ctrl+C or Ctrl+D before suspending a terminal session. Normal
  exit and handled signals attempt to restore the console mode and leave the
  alternate screen. POSIX allows up to one second for the display reset and
  clears queued raw input before restoring the original mode. A terminal
  that stays blocked, a crash or panic, or an uncatchable kill can
  prevent the display reset and leave the terminal in raw mode (run `reset`).
  Failure to restore terminal modes or leave the alternate screen is logged and
  changes a successful exit to status 1. An existing nonzero status is preserved.
  On Windows, a blocked console write cannot be interrupted by Ctrl+C.
- While POSIX output is stalled under backpressure, input staging grows in
  order from 4 KiB up to 1 MiB so Ctrl+C or Ctrl+D behind a paste is still
  seen and continued sessions preserve input order. When staging cannot grow,
  painting yields so the input loop can drain the queued bytes in order. If a
  redraw was interrupted, the next frame repaints the full screen after the
  input queue drains.
- The presenter admits up to 1024 commands that are queued, running, or
  waiting for delivery. Additional commands receive `WorkerPoolBusy` and can
  be retried. If the refusal queue is also full, `oriel.ui.invoke` returns
  the error directly without scheduling a completion callback. Undelivered
  completed replies can retain up to 64 MiB of arena
  storage in total (running command requests and live workspaces are limited
  by count, not bytes). `ReplyMemoryLimit` means a command ran but its reply
  was discarded. Check its effects before retrying.
- New mouse presses arriving during a stalled redraw or after an event dirtied
  the view are dropped until the pending input drains and a current frame is
  visible. A click held across a reorder, scroll,
  or rebind that changes the target's binding is also dropped safely. Every
  accepted pointer-down is balanced by one pointer-up; if the original receiver
  is gone, disabled, or rebound (or the window is hidden), a neutral `up` is
  delivered to node ID `0` instead of the replacement control.

## Startup errors

Startup fails with status 1 if the presenter cannot prepare the terminal.
Look for `terminal presenter: <error>` in the application log. On POSIX,
diagnostics before screen entry are logged before a bounded write to terminal
stderr. If the terminal device cannot be reopened, the presenter can use
a short-lived helper with inherited stderr. The wait budget starts
cancellation if the helper misses its deadline. On platforms using
`fork`, application fork handlers and the final process reap are separate
from that budget. The presenter must own its helper's wait status.
Applications that reap arbitrary children concurrently cannot rely on
the inherited-stderr fallback. With a custom child-exit signal handler
or automatic child reaping, Oriel keeps the file diagnostic. Diagnostics
include the system error code when available.

| Error | Cause |
| --- | --- |
| `InteractiveTerminalRequired` | Standard input or output is unavailable as an interactive terminal. |
| `TerminalStillUnrestored` | Settings from an earlier terminal session could not be restored. |
| `TerminalWakeUnavailable` | The presenter could not create its input wake mechanism. |
| `TerminalScreenUnavailable` | The presenter could not prepare the terminal screen or output. |
| `TerminalHandlerUnavailable` | The presenter could not register its signal or console handlers. |
| `TerminalModeUnavailable` | The presenter could not read or configure the required terminal modes. |
| `TerminalNotResponding` | POSIX output stalled during startup and the input queue reached 1 MiB. |
| `OutOfMemory` | The presenter could not grow the pending input queue during startup. |

## Verifying the terminal presenter

Build System Monitor with `zig build -Dtui=true -Doptimize=ReleaseFast` in
`examples/system-monitor` (and optionally Breakout with the same flags in
`examples/breakout`). To check fatal setup diagnostics, build
`scripts/tui-setup-failure-fixture` with `zig build -Doptimize=ReleaseFast`.
From the repository root, run
`python3 scripts/test-terminal-presenter.py examples/system-monitor/zig-out/bin/oriel-system-monitor --breakout examples/breakout/zig-out/bin/oriel-breakout`
on a POSIX host. Pass
`--failure-fixture scripts/tui-setup-failure-fixture/zig-out/bin/oriel-tui-setup-failure-fixture`
to include the fatal setup case. The test uses isolated pseudoterminals to check
startup, restoration under backpressure, input staging, process-action
alignment and safe Escape cancellation, and Breakout controls. The optional
fixture also checks that a background task error reaches the log while
terminal output is stalled.

For Linux CI coverage of a blocked startup reporter, build
`src/platform/terminal/testdata/reporter_probe.c` as a shared library and
pass its path as `--reporter-probe` along with `--failure-fixture`. Run this
case as an unprivileged user so removing permissions from a private PTY
prevents reopening it.
