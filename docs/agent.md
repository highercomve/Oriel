<!-- Generated from site/content/docs/agent.smd by tools/docs/gen-md.mjs: edit that file. -->

# Agent control

Drive a running dev build from a coding agent or a script: read what a window shows, click, type, take screenshots and read logs, from the CLI or as MCP tools, without touching the desktop.

Development builds (`oriel dev`) answer on a control socket of their own.
`oriel agent` talks to it from the terminal, and `oriel agent mcp` offers the
same commands as MCP tools, so a coding agent can check its own UI changes:
read the window's content as an outline with a ref for every element, click
and type into it, take a screenshot of the window and read the page's
console and the app's log. Nothing goes through the mouse, the keyboard or
a screen capture: the window can be covered, on another workspace or on a
headless display, and the agent never types into the wrong window.

Use it to test an app while developing it. It isn't a remote-control
feature for users: production builds don't contain it, and `oriel package`
refuses to package a binary that does.

## Availability

| Platform | Agent | Screenshots |
|---|---|---|
| Linux | Development builds (`oriel dev`, `zig build build-dev`), with the web view and with [`-Dnative_ui`](native-renderer.md) | Every window, native views over the page included (GTK renders the window; with `-Dnative_ui`, its fields too). No `--full` with `-Dnative_ui` |
| macOS | Development builds; not tested yet. With `-Dnative_ui`: `click`, `hover`, `type`, `press` answer "not supported on macos yet" | Not yet |
| Windows | Not yet | |
| Android, iOS | Not yet | |

Nothing to turn on: every development build starts the agent, and no
production build has it. With `-Dnative_ui` the development build
(`zig build -Dnative_ui build-dev`, `oriel dev -Dnative_ui`) embeds the
frontend as the production one does, since the renderer loads no dev
server, and it exists even when the app's `build.zig` has `.dev = null`.

## Quick start

```sh
oriel dev                         # in one terminal
oriel agent snapshot              # in another, in the app's directory
```

```
# My App
# http://localhost:5173/
- main [ref=e1]
  - heading "Notes" [level=1] [ref=e2]
  - textbox "Title" [ref=e3] value=""
  - button "Save" [disabled] [ref=e4]
```

```sh
oriel agent fill e3 "Groceries"
oriel agent click "role=button[name=Save]"
oriel agent wait "text=Saved"
oriel agent screenshot            # prints the PNG's path
oriel agent logs                  # the app's log and the page's console
```

For an agent, register the MCP server once:

```sh
claude mcp add oriel -- oriel agent mcp      # Claude Code
```

Other MCP clients take the same command: `oriel agent mcp`, on stdio.

## How it works

```mermaid
flowchart LR
  Agent["coding agent"] -->|"MCP on stdio"| MCP["oriel agent mcp"]
  Shell["terminal"] --> CLI["oriel agent"]
  MCP -->|"JSON lines"| Sock["dev build: control socket"]
  CLI -->|"JSON lines"| Sock
  Sock -->|"evalJs (runtime + call)"| Page["window's page"]
  Page -->|"oriel:agent:reply (IPC)"| Sock
  Sock -->|"WebKit snapshot"| PNG["PNG file"]
```

`internal.run` starts the agent (`src/core/agent.zig`) when the app's
`App.Config.app.dev` is set, a comptime fact: in a production build the
agent is never analyzed, so none of its code, strings or page script is in
the binary. It listens on a Unix socket, `$XDG_RUNTIME_DIR/oriel-agent/<app
id>.sock` (else `$TMPDIR/oriel-agent-<uid>/` or `/tmp/oriel-agent-<uid>/`),
in a directory only the user can open (0700, checked to be the user's own),
the socket itself 0600, and serves each connection on a thread of its own
(at most 8 at once).

Requests are one JSON object per line, `{"id": 1, "method": "snapshot",
"params": {"window": "main"}}`; each gets one line back, `{"id": 1,
"result": ...}` or `{"id": 1, "error": "..."}`.

Most methods run in the window's page. The agent evaluates
`src/core/agent_runtime.js` there (once per page load: it defines
`window.__oriel_agent`), then the call; the page answers through the
`oriel:agent:reply` IPC command, which only development builds handle, and
the agent's thread waits for it (10 s by default). Scripts reach only the
app's own pages (the pages that get events), like `App.emit`. The page's
console is recorded from the agent's first call in that page; the app's own
log comes from `oriel.log.logFn` (the newest 1000 lines).

Actions are DOM events sent inside the page: a click is pointer and mouse
events at the element's centre (on what is really there: an overlay that
covers the element gets them, and the reply says so), then `click`; `fill`
sets the value through the element's own setter and sends `input` and
`change`, which React and the other frameworks see.

A screenshot of the window is rendered by GTK on the main thread: the
window's content as a `GtkWidgetPaintable`, drawn by the window's own GSK
renderer into a texture at the window's scale. Native views drawn over the
page, such as `oriel.video`'s player, are in it as they are on screen, and
it needs no compositor or screen capture, so a covered window works too.
`--full` (`full_page`) is WebKit's snapshot of the whole document instead
(`webkit_web_view_get_snapshot`): only WebKit can draw what is scrolled out
of view, and that is the page alone. GDK writes either as PNG.

The CLI finds the app by its id: `--app`, else the `.id` in the project's
`build.zig`, else the only dev build running.

#### The native renderer

With `-Dnative_ui` the page is a native DOM in the app's own process (no web
view), and the agent reads it the same way: the same `agent_runtime.js` runs
in the window's QuickJS, so `snapshot`, `text`, `fill`, `scroll`, `wait_for`,
`invoke`, `reload`, `logs` and `info` behave as they do in a web view. What
differs is how the agent acts, because the page is drawn by the engine and its
form fields are GTK widgets over it, which only the engine can click and type
into:

- **`click`, `hover`, `type`, `press`** are two steps. The page names the
  element (a ref, `text=`, `role=` or a selector), scrolls it into view and
  answers with its node and the middle of its box. Then, on the main thread,
  the engine gets the input a user would give: `hover` moves the pointer
  there (`pointermove`, `:hover`); `click` presses and releases it
  (`press`, pointer down and up, `release`, `click` on the node under the
  point, so a covering overlay gets the click and the reply names it in
  `covered`); `press` sends the key to the page, and when the page lets it
  through and a field has the focus, to that field's widget (typing, Backspace
  and Delete, the arrows, Home and End, Control+a, Enter in a textarea;
  Tab, Enter in a form and the other default actions are the page's);
  `type` does that for each character, so `keydown` handlers can stop a
  key and `input` events come from the field's own change.
- **A click on a field** gives its widget the keyboard focus. A checkbox, a
  radio or a button also tells the page it was clicked, as its signal does.
  A select, a date and a slider open or follow the system's own popup and
  pointer: set them with `fill`.
- **`double`** is two clicks: the native renderer never fires `dblclick`.
- **`eval`** takes an expression (`await` is fine), not statements. The app's
  [CSP](security.md) refuses the page's own `eval` of strings, so the
  expression is part of the script the agent hands the engine, which the CSP
  doesn't cover. One that doesn't compile answers "the expression didn't run"
  and the reason is in `logs --app-log`.
- **`screenshot`** is the window as GTK draws it, at its scale: the page and
  the fields over it, covered or on another workspace (a window that isn't
  shown yet is refused). It has no web view, so there is nothing more for
  `--full` to show, and it is refused too.
- **`logs`**: the page's `console.*` and its errors are in the app log with
  the prefix `page: `, from the page's first line (`logs --app-log`); the
  page's own console (`logs --page`) starts at the agent's first call, as with
  a web view.

Everything that touches the engine runs on the main thread (the UI thread
the page's JavaScript runs on): the connection thread posts the call there
and waits for its answer, as screenshots do, and a window that closes meanwhile
answers "the window is gone". On macOS the same page commands exist, untested,
and the four that need the engine's input answer "not supported on macos yet".

### Packaging never ships it

Every package (`zig build package`, each format) takes its executables
through `package_tool check-no-agent`, which copies a binary only when it
doesn't contain the agent's marker (`src/core/agent_marker.zig`) and fails
the build otherwise:

```
error: zig-out/bin/my-app-dev contains Oriel's dev agent (a control socket for `oriel agent`):
       it is a development build and must not be packaged.
```

The native renderer's side of the agent is part of that guarantee. Its input
code lives in `src/native_ui/gtk.zig` (`agentInput`) and
`src/platform/linux/agent_native.zig`, and nothing but `src/core/agent.zig`
refers to it, so a production build, where `agent.zig` is never analyzed,
compiles none of it. The same check runs on `-Dnative_ui` binaries, and a
production one has neither the marker nor the agent's strings.

## Examples

### Check a change, then look at it

```sh
oriel agent snapshot --interactive        # only what can be acted on
oriel agent fill "#email" "ada@example.com"
oriel agent press Enter --target "#email"
oriel agent wait ".toast" && oriel agent text ".toast"
oriel agent screenshot --out /tmp/after.png --full
```

### Call a command, read the page's state

```sh
oriel agent invoke greet '{"name":"Ada"}'
oriel agent eval "document.querySelectorAll('li').length"
oriel agent eval "window.oriel.invoke('app_info')"   # promises are awaited
```

### A native renderer app, headless

The development build of an app drawn by the native renderer, on a virtual
display, driven from another shell. Nothing appears on your screen, and
`GDK_BACKEND=x11 GSK_RENDERER=cairo` keeps GTK on the virtual display:

```sh
zig build -Dnative_ui build-dev
GDK_BACKEND=x11 GSK_RENDERER=cairo xvfb-run -a sh -c '
  ./zig-out/bin/my-app-dev &
  sleep 5
  oriel agent snapshot --interactive
  oriel agent click "role=button[name=Save]"
  oriel agent type "Groceries" --target "role=textbox[name=Title]"
  oriel agent press Enter
  oriel agent screenshot --out /tmp/after.png
  oriel agent quit'
```

`oriel agent click` and `type` reach the app as a user's input would: the
text lands in the field's widget, so the page's `input` handlers run on it.
`scripts/headless.sh` in the Oriel repository does the same with a private
D-Bus session as well.

### Follow the logs

```sh
oriel agent logs                 # ends with: --since 42 for newer lines
oriel agent logs --since 42 --page
```

### A second window

```sh
oriel agent windows
oriel agent snapshot --window settings
```

### Raw requests

```sh
oriel agent call wait_for '{"target":"text=Ready","timeout_ms":20000}'
```

```python
import json, os, socket
s = socket.socket(socket.AF_UNIX)
s.connect(os.environ["XDG_RUNTIME_DIR"] + "/oriel-agent/dev.oriel.MyApp.sock")
f = s.makefile("rw")
f.write(json.dumps({"id": 1, "method": "snapshot", "params": {}}) + "\n"); f.flush()
print(json.loads(f.readline())["result"]["snapshot"])
```

## Reference

### Targets

| Form | Finds |
|---|---|
| `e12` | The element with that ref in the last snapshot of the page (stale after a reload or once removed: take a new snapshot) |
| `text=Save` | The smallest visible element whose text is, or contains, "Save" (case-insensitive) |
| `role=button[name=Save]` | The first visible element with that role whose name contains "Save"; `role=dialog` alone: any |
| anything else | A CSS selector (`document.querySelector`) |

### Snapshot lines

`- <role> "<name>" [<states>] [ref=eN] value="..." href="..."`, indented
under their container. Roles are ARIA roles, explicit (`role=`) or implied
by the element (`button`, `link`, `textbox`, `checkbox`, `combobox`,
`heading`, `list`, `listitem`, `dialog`, ...). States: `disabled`,
`checked`/`unchecked`, `expanded`/`collapsed`, `selected`, `current`,
`focused`, `level=N`. Text outside named elements appears as `text: "..."`.
Hidden elements (`display: none`, `visibility: hidden`, `aria-hidden`,
`hidden`) are left out. Output stops at 60,000 characters (pass a selector
to narrow it).

### Methods

Every method takes `window` (a label, default `"main"`); page methods also
take `timeout_ms` (default 10,000, at most 120,000).

| Method | Params | Result |
|---|---|---|
| `ping` | | `{app, pid, platform, renderer, agent}` |
| `windows` | | `[{label, title, width, height}]` |
| `info` | | `{url, title, readyState, size: {width, height, dpr}, focused}` |
| `snapshot` | `interactive?`, `selector?` | `{url, title, snapshot}` |
| `text` | `target?` | `{text}` |
| `click` | `target`, `double?` | `{clicked, covered}` (`covered`: what the click really hit, when not the target) |
| `hover` | `target` | `{hovered}` |
| `fill` | `target`, `value` | `{filled, value}` or `{filled, checked}` |
| `type` | `text`, `target?` (default: the focused element) | `{typed, value}` |
| `press` | `key` (`Enter`, `Control+a`, ...), `target?` | `{pressed, on, defaultPrevented}` |
| `scroll` | `target?`, `dx?`, `dy?` | `{scrollX, scrollY}` |
| `wait_for` | `target`, `state?` (`"visible"`, `"hidden"`), `timeout_ms?` (default 5,000, at most 60,000) | `{waited_ms}` |
| `eval` | `expression` | Its value as JSON (elements as `role "name"`; promises awaited) |
| `invoke` | `cmd`, `args?` | The command's result |
| `reload` | | `{reloading}` |
| `logs` | `since?` | `{entries: [{seq, level, text, time}], last}` (the page's console) |
| `app_logs` | `since?` | `{entries: [{seq, text}], last}` (the app's log) |
| `screenshot` | `path?` (absolute), `full_page?` | `{path, width, height}`; default path: in the socket directory |
| `quit` | | `true` |

With the native renderer `click`, `hover`, `type` and `press` go through the
engine's own input and `eval` takes an expression ([above](#native)); the
other methods and every reply are the same.

`press` does what the browser would for the keys agents use most when the
page doesn't prevent it: Enter submits a form's input or clicks a button
or link, Space clicks a button, Tab moves the focus, Backspace deletes,
Control/Meta+a selects a field, printable keys insert.

### oriel agent

| Command | Method |
|---|---|
| `snapshot [--interactive] [--selector <css>]` | `snapshot` |
| `text [<target>]` | `text` |
| `click <target> [--double]`, `hover <target>` | `click`, `hover` |
| `fill <target> <value>` | `fill` |
| `type <text> [--target <t>]`, `press <key> [--target <t>]` | `type`, `press` |
| `scroll [--target <t>] [--dx N] [--dy N]` | `scroll` |
| `wait <target> [--hidden] [--timeout <ms>]` | `wait_for` |
| `eval <expression>`, `invoke <cmd> [<json>]` | `eval`, `invoke` |
| `screenshot [--out <file>] [--full]` | `screenshot` (prints the path) |
| `logs [--since N] [--page \| --app-log]` | `app_logs` and `logs` |
| `windows`, `info`, `reload`, `quit` | the same |
| `apps` | The running dev builds this user can drive |
| `call <method> [<json params>]` | Any method |
| `mcp` | The MCP server |

Every command takes `--app <id>` and `--window <label>`. Errors go to
stderr with exit code 1; wrong arguments exit with 2.

### MCP tools

`oriel agent mcp` serves MCP (protocol 2024-11-05 to 2025-06-18) on stdio
with the tools `oriel_apps`, `oriel_snapshot`, `oriel_click`, `oriel_fill`,
`oriel_type`, `oriel_press`, `oriel_hover`, `oriel_scroll`,
`oriel_wait_for`, `oriel_text`, `oriel_screenshot` (returns the image),
`oriel_logs` (`source`: `both`, `page`, `app`), `oriel_eval`,
`oriel_invoke`, `oriel_windows`, `oriel_info` and `oriel_reload`. Each
takes the method's params plus `app` and `window`. A failed call is a
result with `isError: true` and the reason. It connects for every call, so
it keeps working across the restarts `oriel dev` does after a Zig change.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `no dev build is running` | Start it with `oriel dev`; production builds (`oriel run`) have no agent. The app logs `dev agent on <path>` when it starts. |
| `several dev builds are running` | Pass `--app <id>` (`oriel agent apps` lists them). |
| `no answer within 10000 ms` | The window shows a page that isn't the app's own (an external site), or it is still loading: `oriel agent info`, then `wait`. |
| `ref e12 is stale` | The page changed or reloaded: take a new snapshot. |
| `dev agent off: cannot listen ... AnotherInstanceListens` | Another copy of the same dev build runs; the second one has no agent. |
| `screenshot isn't supported` | Not yet on that platform; `snapshot` and `text` work. |
| `click isn't supported with the native renderer on macos yet` | `click`, `hover`, `type` and `press` need the engine's input, which only Linux has; `snapshot`, `fill`, `text` and `eval` work. |
| `full_page needs a web view` | The native renderer draws the window and nothing else: take the screenshot without `--full`. |
| `a select and a date field open a popup of the system's` | Set a select, a date or a slider with `fill`, not `click`. |
| `the expression didn't run` | `eval` of an expression that doesn't compile (or throws before it starts): the error is in `oriel agent logs --app-log`. Statements aren't expressions: wrap them in a function and call it. |
| `the window's page isn't running (yet)` | The native page boots a moment after its window opens: try again, or `wait`. |
| `contains Oriel's dev agent` while packaging | A dev executable reached the package (for example through `.package.contents.executables`); package the production one. |

## Related

- [Development](development.md): `oriel dev`, the loop this drives.
- [CLI](cli.md): every `oriel` command.
- [Commands and events](commands.md): what `invoke` calls.
- [Logging](logging.md): the log `app_logs` reads.
- [Native renderer](native-renderer.md): `-Dnative_ui`, and the hooks for scripted tests.
- [Packaging](packaging.md): the packages the guard protects.
