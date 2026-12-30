# Writing a plugin

A CodeTracer plugin is a native program you build against the plugin SDK. It
runs in its own process beside the debugging session: CodeTracer starts it,
sends it the session's state, and draws what it sends back. One program can
host several plugins; they share the process, and each one is still enabled,
configured and blamed on its own.

This page walks through the `ct-lens` package in `src/plugins/ct-lens/`, which
hosts three plugins:

- **Line history** (`ct-lens.history`) runs `git log -L` on the function the
  debugger is stopped in and shows the commits that changed it, in a pane, on
  the status line, and as a decoration on the function's first line.
- **Changed values** (`ct-lens.watch`) shows what the last step changed, old
  value and new, and binds `F7` to add those values as watches in the
  Variables pane. It also shows Python's `None` as `None`.
- **Jump to call** (`ct-lens.jump`) lists the calls around the current one in
  its pane, where Enter on one jumps to it, and binds `Shift+F7` to a mode that
  numbers them on the status line; a digit jumps and `q` leaves the mode.

What users see of plugins (consent, the `:plugins` commands, what happens when
a plugin misbehaves) is in the [usage guide](../usage_guide/plugins.md).

## The package

A package is a directory with a `plugin.json` and the program:

```text
ct-lens@0.1.0/
  plugin.json
  bin/ct-lens-plugins
```

`plugin.json` names the package, the program, and every plugin the program
hosts:

```json
{
  "package": "ct-lens",
  "host": { "kind": "native", "executable": "bin/ct-lens-plugins" },
  "plugins": [
    { "id": "ct-lens.history", "version": "0.1.0", "capabilities": ["process"],
      "executables": ["git"], "...": "..." },
    { "id": "ct-lens.watch",   "version": "0.1.0", "capabilities": ["process"], "...": "..." }
  ]
}
```

Rules CodeTracer enforces when it reads the file:

- A plugin's `id` is the package name, or `<package>.<name>`.
- Every plugin of a native package declares the `process` capability, and a
  `traceEgress` entry with `"acknowledged": true` and a `statement`. A native
  program runs with the user's full authority, and the grant screen says so.
- A program a plugin runs is named in its `executables` list (`"git"`), and a
  plugin that listens on or connects to a loopback socket declares
  `socket:local`.
- The program's plugin list must equal the manifest's. A plugin listed in one
  and not the other stops the package from loading.
- Each contribution names the views it draws (`"views": ["Tree", "Table",
  "Text"]`). An unknown name is refused, and the error lists the valid ones.
- `settings` is a JSON schema. CodeTracer validates the user's settings
  against it and sends them with `activate` and `settings-changed`.

The contributions a plugin can declare:

| Contribution | What it is | How the plugin fills it |
|---|---|---|
| `pane` | A pane, docked as a tab in the terminal's layout; `:plugins show <plugin>/<pane>` focuses it. Keys and clicks on a list, checkbox, button or tab in it reach the plugin | `pushView(pane, tree)`; `onViewEvent` |
| `command` | An operation, in the palette and `:plugins run <plugin> <op>` | `onInvoke(op, handler)`, plus `pushEnablement` |
| `statusItem` | An entry on the status line (its first line of text) | `pushStatus(item, tree)` |
| `viewModel` `visualisers` | Per-type value summaries, at the plugin tier | `publish("visualisers", rows)` |
| `keybindings` | Keys bound to the plugin's operations, with a `when` clause | the `when` reads context keys you push with `pushContext` |

A plugin whose modal layer takes the whole window's keys declares
`"capturesWindowInput": {"reason": "…"}`. The grant screen shows the reason,
and CodeTracer runs that plugin in a process of its own, apart from the rest
of its package, so its latency and its faults are its own.

## The program

```nim
import codetracer_plugin_sdk

let sdk = newPluginSdk("ct-lens")
let h = sdk.addPlugin("ct-lens.history", "0.1.0")
h.onActivate = proc(p: Plugin) =
  p.pushView("history", viewText("history.message", "waiting for a stop"))
h.onSignals = proc(p: Plugin) =
  let d = p.session.store.debugger.val    # the mirrored debugger state
  p.pushView("history", viewText("history.message",
             "stopped at " & d.location.file & ":" & $d.location.line))
h.onInvoke("history.refresh", proc(p: Plugin; args: JsonNode; req: Request) =
  p.done(req))
sdk.run()
```

What the SDK gives each plugin:

- **`p.session`**: a mirror of the debugging session, the same
  `SessionViewModel` the front-ends use, filled by the host. Read its signals
  (`store.debugger`, `store.stop`, `store.locals.locals`,
  `stateVM.valueChanges`, `stateVM.watchExpressions`, …) in `onSignals`, or in
  effects created in `onActivate`, which are released when the plugin is
  deactivated.
- **`p.relay(vm, action, args)`**: runs an action on the real session, the way
  a click in a front-end does. `ct-lens.watch` calls
  `p.relay("state", "addWatch", %*{"expression": path})`. The actions a
  plugin can relay are the ones `src/frontend/viewmodel/sync/action_relay.nim`
  lists. In the terminal every relayed action takes the terminal's own route
  and is shown at once: a step as its command, a calltrace jump as the call
  trace pane's jump, a watch as `:watch`, a seek as the timeline's. An action
  the terminal cannot show (a live restore on a finished recording, a
  search result the session does not hold, "continue tracing" under an
  origin chain) is refused, and the status line names your plugin and why.
- **`pushView`, `pushStatus`, `pushEnablement`, `pushContext`, `publish`,
  `pushLayer`/`popLayer`**: everything a plugin shows or binds is pushed.
  CodeTracer never waits for a plugin to decide what a key does or what a pane
  shows; it uses the last thing you pushed.
- **`p.settings`**, **`p.epoch`** (the position your answer is for), and
  **`p.log(message)`**, which reaches the plugin log.

### Commands, keys and enablement

A command's handler is called with a `Request`. By default the SDK
acknowledges the request before the handler runs, so the user's key is never
reported as unanswered. Finish with `p.done(req)`, `p.answer(req, value)` or
`p.fail(req, message)`.

Until you push enablement for an operation it is disabled ("plugin
starting"). Push it whenever it changes, with a reason when it is off:

```nim
p.pushEnablement("watch.add-changed", pending.len > 0,
                 if pending.len == 0: "every changed value is already watched" else: "")
p.pushContext("hasChanges", %(pending.len > 0))
```

A binding's `when` clause can read your context keys as
`plugin.<plugin id>.<key>`:

```json
"keybindings": [
  { "key": "f7", "command": "watch.add-changed", "scope": "window",
    "when": "plugin.ct-lens.watch.hasChanges" }
]
```

Choose keys the terminal can deliver and the user's keymap leaves free.
`:keys check` shows how a key arrives and what it is bound to. The spelling
of the modifiers does not matter (`ctrl+alt+k`, `Ctrl+Alt+K`), but a bare
letter's case does: `J` is Shift+j and does not take `j`. A terminal
sends Ctrl+Alt+letter as Escape plus a control byte, and that reaches your
binding, except for the letters whose control byte is another key: a
terminal sends Ctrl+h, Ctrl+i, Ctrl+j and Ctrl+m as Backspace, Tab and Enter,
so Ctrl+Alt+h, i, j and m arrive as Alt plus those keys.

### Modal layers

`pushLayer("window", bindings, "jump")` gives the plugin every key its
bindings name until it pops the layer; the mode indicator then reads
`JUMP MODE (ct-lens.jump)`. Pop it as soon as the mode is done, and handle
`onLayerPopped`: CodeTracer pops it too, when the user presses Escape three
times, when the plugin stops answering, and when it is disabled. Leave Escape
unbound if you can: the user's three Escapes are delivered to your layer
first.

If a key you took is not acknowledged within half a second, CodeTracer drops
it and makes your layer transparent until you answer again. With `autoAck`
(the default) the SDK acknowledges a key the moment its reader thread reads
it, before your handler runs and whatever your main thread is busy with, so
this happens only when the whole process stops reading.

Push only when a value changes. `onSignals` runs after every batch of session
state, and a plugin that pushes more than 500 messages a second for five
seconds is stopped for flooding. `ct-lens` keeps a fingerprint of what it last
pushed and returns early when nothing moved.

### Running another program, timers and sockets

Handlers run one at a time, on one thread, for every plugin of the package,
inside an event loop. A handler that waited for a child process would hold
every plugin in the program, and after five seconds CodeTracer would stop the
process as hung. So start the program in a handler and handle its answer when
it comes:

```nim
let run = p.runTool("git", @["log", "-L", "4,6:calc.py"], workingDir = dir,
                    timeoutMs = 15_000, env = @[("PATH", getEnv("PATH"))])
run.finished.addCallback(proc() =
  if run.exitCode == 0: p.pushView("history", treeOf(run.output)))
```

`runTool` takes the program's name, which must be in the plugin's
`executables`, and finds it on the `PATH` the plugin was started with. The
arguments are a list, with no shell. The child gets exactly the environment you
pass, pipes of its own, and a process group of its own. A run past its deadline,
or one you `cancel`, is killed with every process it started. The output is
capped. `startError` says why a program did not start: not declared, not on the
`PATH`, or a working directory that does not exist.

The lower-level calls are there too, and they return futures. Await them in an
`{.async.}` proc and start that proc with `p.go`:

```nim
proc serve(p: Plugin) {.async.} =
  let l = await p.listenTcp("127.0.0.1", 0)       # needs socket:local
  let c = await p.acceptFrom(l.listener)
  let frame = await p.readFrame(c.stream, frLengthPrefixed)
  discard await p.writeFrame(c.stream, frame.frame, frLengthPrefixed)

p.go(p.serve())
```

`spawnProcess`, `read`, `write`, `awaitExit`, `signalProcess`, `connectTcp`,
`connectUnixSocket`, `listenUnixSocket` and `sleepFor` work the same way. What a
plugin opens is its own. Deactivating the plugin kills every process group it
started and closes every socket, and `p.handleReport` lists what is open.

For periodic work use `p.every(ms, proc(p: Plugin) = ...)` or
`p.after(ms, ...)`. Timers belong to the plugin and stop when it is deactivated.

A handler, a timer, and code after an `await` on one of these calls all run as
the plugin's own. If one of them raises a `CatchableError`, that is reported as
the plugin's error, and the process keeps running. If one of them loops, the
watchdog reports that plugin as busy. For a future from somewhere else, await
`p.own(f)` to get the same attribution.

The types the mirrored session's signals carry are exported by the SDK, so
`VariableDiff`, `VariableChange` and `StateVM` need no import of CodeTracer's
own source.

**Stdout is the plugin log, not the protocol.** The protocol runs on
descriptors of its own (3 to 6), so `echo` while debugging, or a child that
inherited your stdout, is a line in the plugin log. `p.log` writes there too,
with the plugin's name.

### Panes that answer keys and clicks

A docked pane runs the view vocabulary's own key handling: Enter or a click
on a list row, a checkbox, a button or a tab changes the view, and the
transition reaches the plugin as `onViewEvent(p, surface, event)`.
`event{"transition"}` is `trActivate`, `trSelect` and so on, and
`event{"index"}` names the row. `ct-lens.jump` lists calls in its pane, and a
row activated there is a jump:

```nim
jp.onViewEvent = proc(p: Plugin; surface: string; event: JsonNode) =
  if surface == "calls" and event{"transition"}.getStr("") == "trActivate":
    let at = event{"index"}.getInt(-1)
    if at in 0 ..< listed.len:
      p.relay("calltrace", "doubleClickEntry", %*{"lineIndex": listed[at].lineIndex})
```

### Editor decorations

`pushDecorations(document, version, items)` sets the plugin's decorations
for one source file (the path the mirrored session names); each item is
`{"line", "glyph", "text", "kind": "marker"}`. The terminal draws the glyph
and text on that line of the source pane, and repeats the one on the current
line on the status line. Push an empty array to clear a document; line
history clears the file it decorated when the debugger moves to another.

`version` is the version of the document's text the decorations were
computed from. Read it with `p.documentVersion(document)` when you read the
text: it comes from the editor ViewModel's mirrored `documentVersions`, and
is `0` for a document nobody edited, which is every source of a replay. The
front ends do not draw a decoration on text it was not computed from. If the
user edits the document before your decorations arrive, an item that names
its range with `"from"` and `"to"` (byte offsets in the text you read) is
moved with its text when the edit was elsewhere, and dropped when the edit
was inside it; an item that names only a line is dropped, and you push the
document again at its new version.

```nim
let v = p.documentVersion(doc)
p.pushDecorations(doc, v, %*[{"line": 4, "from": 31, "to": 44,
                              "glyph": "±", "text": "history: 3f2a1c"}])
```

**Protocol change.** A `decorations` message must carry `version`, a
non-negative integer. A message without one is a protocol violation, and the
two-argument `pushDecorations(document, items)` has been removed: a plugin
built against it no longer compiles, and one that writes the message by hand
without `version` has the message refused.

### Visualisers

A plugin can publish per-type value summaries as data. The host applies them,
below a project's own visualisers and above the built-in rendering, with no
plugin code running while a pane draws:

```nim
p.publish("visualisers", %*[
  {"id": "function", "typeMatch": "function", "matchKind": "typeName",
   "language": "python", "summary": "function (ct-lens)", "rank": 1}])
```

`summary` is a template over the value's field names (`"{rows}x{cols}"`);
`hide` lists fields to leave out (`"hide": ["password"]`). A row is checked as
a project's visualiser rows are, and a row that fails the check is dropped.
The plugin must declare `{"viewModel": [{"id": "visualisers", "version": "1.0.0"}]}`
in its contributions, or the rows are ignored.

A row with `"computed": true` is answered by your plugin. For the values on
screen (the Variables pane, the scratchpad, the values beside the editor's
lines) CodeTracer sends a `visualise` query and keeps drawing while it waits:

```nim
p.publish("visualisers", %*[{"id": "units", "computed": true,
                             "typeMatch": "int"}])
p.onQuery("visualise", proc(p: Plugin; input: JsonNode; req: Request) =
  var answers = newJArray()
  for v in input{"values"}:        # {"input": "42", "type": "int"}
    answers.add %*{"input": v{"input"}, "text": v{"input"}.getStr & " ms"}
  p.answer(req, %*{"answers": answers}))
```

`typeMatch` (with `matchKind` and `language`) narrows which values are sent.
Each answer's `input` names the value it is for. When the answers arrive the
values are drawn again with them. An answer for a stop the debugger has left is
dropped. Empty answers, and answers longer than a summary may be, are
ignored.

## Building

The SDK is `src/plugin_sdk/codetracer_plugin_sdk.nim`. From the root of a
CodeTracer checkout, whose `config.nims` puts the SDK's own dependencies on the
path:

```bash
nim c --threads:on --mm:orc -d:release \
  --path:src/plugin_sdk \
  -o:build/plugins/ct-lens@0.1.0/bin/ct-lens-plugins \
  src/plugins/ct-lens/ct_lens_plugins.nim
cp src/plugins/ct-lens/plugin.json build/plugins/ct-lens@0.1.0/
```

`--threads:on` is required: the SDK answers the host's liveness pings from a
second thread, so that a plugin stuck in a handler can still be named.

## Installing

Add a directory of components to the search to try a package without
installing it:

```bash
CODETRACER_COMPONENTS_PATH=$PWD/build/plugins ct replay --ui=tui --trace-folder <recording>
```

To install it the way users will, publish it to a mirror that
`ct install` reads, as `<mirror>/<name>/<version>/<name>-<version>-<platform>.tar.gz`
with a `.sha256` beside it, and run `ct install ct-lens` with
`CODETRACER_REGISTRY_PATH` and `CODETRACER_BOOTSTRAP_MIRROR` pointing at the
mirror. `src/ct/launch/plugin_distribution_e2e_test.nim` builds such a mirror
with `tar` and `sha256sum`.

The first session that sees the package asks for consent: `:plugins review
ct-lens.history`, then `:plugins grant ct-lens.history`, once per plugin.

## Debugging

- `:plugins` shows each plugin's state, strikes, last fault and
  acknowledgement latency.
- `:plugins log` shows the plugin log: the program's stdout and stderr, every
  `p.log`, and every fault. It is kept under
  `$XDG_STATE_HOME/codetracer/plugin-logs/<session>-<pid>/`.
- A `CatchableError` raised by a handler, a timer or an async continuation is
  reported as that plugin's error and counts as a strike; three in a minute
  stop the plugin.
- `:plugins disable <id>` turns one plugin off; its siblings keep running in
  the same process.
- After three Escapes, a plugin that held a layer reads `not responding`
  until its watchdog next answers with no handler running, usually within a
  second or two; `:plugins re-enable <id>` does it at once.

## Testing

`src/frontend/viewmodel/tests/unit/test_ct_lens_plugins.nim` starts the real
package under the real supervisor, with a session the suite drives, and checks
what the host received. `src/frontend/tui/tests/real_terminal/test_ct_lens_plugins_pty.nim`
installs it for the shipped terminal and drives it over a pty on a real
recording. Both wait on state rather than time: plugins answer later than the
key that asked, by design.

## Building a WebAssembly plugin

The same SDK builds a plugin to WebAssembly. A WASM package carries one
`plugin.wasm` that every platform runs, and CodeTracer's own `ct-plugin-host`
loads it: one host process per session for every WASM package installed, each
plugin in an instance of its own. A plugin that loops, runs past its deadline or
exhausts its memory loses its instance and nothing else; the host and the other
plugins keep running, and the fault names the plugin.

`ct-lens.watch` is built this way from the same `lens_watch.nim` the native
package uses (`src/plugins/ct-lens/ct_lens_watch_wasm.nim`):

```bash
src/plugin_sdk/build-wasm-plugin.sh src/plugins/ct-lens/ct_lens_watch_wasm.nim \
  build/plugins/ct-lens@0.1.0/plugin.wasm --path:src/plugins/ct-lens
cp src/plugins/ct-lens/wasm/plugin.json build/plugins/ct-lens@0.1.0/
```

Its `plugin.json` names the module instead of an executable:

```json
{
  "package": "ct-lens",
  "host": { "kind": "wasm", "module": "plugin.wasm" },
  "plugins": [ { "id": "ct-lens.watch", "capabilities": ["trace"], "...": "..." } ]
}
```

What changes for the author:

- **Grants are what the plugin uses, possibly none.** A native plugin must
  declare `process`, because it runs with your authority. A WASM plugin
  reaches only what the host's imports offer, so it declares only `fs:read`,
  `fs:write`, `socket:local`, `socket:remote`, `process` or `trace` when it
  needs them.
- **I/O goes through the host.** `import wasm_io` and call `p.readPath`,
  `p.writePath`, `p.runProcess`, `p.connectTcp` or `p.connectUnixSocket`; each
  returns a `Future`, and a refused request completes with `ioRefused` and
  the reason. The module can import nothing else: a module that imports
  anything outside the host's list is refused when it is activated, and the
  refusal names the import.
- **No threads, no signals.** The host answers liveness pings itself, and an
  overrun is cut off by the engine, so a WASM plugin needs neither.
- **`run` returns.** The host calls into the module with each message, so
  the top level builds the SDK, adds the plugins and calls `sdk.run()` as a
  native plugin does, and the call returns at once.

Build `ct-plugin-host` itself with `just build-plugin-host`.

To publish a WASM package, publish one archive,
`<name>-<version>-any.tar.gz`: `ct install` takes the platform's archive when
there is one and the shared `-any` archive otherwise.
