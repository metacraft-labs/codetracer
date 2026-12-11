## desktop_record_backend_test.nim
##
## Which `ct` commands the desktop runs to record each kind of program, read
## from the REAL main-process handlers: `index/traces.nim`'s `onNewRecord`
## (the welcome screen's Record button) and `onRecordWithLaunchConfig` (a
## launch configuration), with a stand-in `ct` that writes down the arguments
## it was given (`lib/ct_argv_stub`).
##
## THE DEFECT.  `ct record` refuses `--backend rr`, `mcr` and `ttd` by name for
## a program that a recorder of its own records -- Python, Ruby, JavaScript
## and TypeScript, the shells, PHP, Elixir and Erlang, a `.nims`, Noir, the
## smart-contract languages -- because those backends are native recorders;
## the flag used to be ignored for such a program.  The welcome screen's
## Record button sends its backend dropdown with every request, and the
## dropdown is for native programs: it reads MCR whatever the program is.  The
## main process forwarded it, so every desktop recording of a script became
## `ct record --backend mcr app.py`, which `ct` refuses, and a script marked
## executable was started as a live MCR session of its interpreter instead.
##
## THE RULE (`recordBackendForTarget`, `src/common/common_lang.nim`, applied by
## `traces.desktopRecordBackend` in both handlers): a program `ct` records with
## a recorder of its own is given no `--backend`, so `ct` picks that recorder;
## a native program keeps the backend the user picked.  The rule reads `ct
## record`'s own extension table (`LANGS`), so a `.sh`, `.zsh`, `.mjs` or
## `.ts` is classified as `ct` classifies it.
##
## The cases, with the dropdown's default `mcr` unless said otherwise:
##
## 1.  One per script type `ct` records with a recorder of its own
##     (`ScriptTypes`): the only command is `ct record <program>`, with no
##     `--backend` and no `ct build` before it, and the desktop reports the
##     recording as made (`successful-record`; the stand-in exits 0).
## 2.  Native controls keep their backend: a C source with `mcr` (built
##     first, then `ct record --backend mcr`), an executable program with `rr`,
##     and a compiled `.nim` with `rr`.
## 3.  A launch configuration: a Python program gets no `--backend`, an
##     executable one keeps `rr`.
##
## The shell, `.mjs` and `.ts` scripts are marked executable, as such scripts
## usually are.  Not marked, each would first be handed to `ct build`, which
## builds native programs only: the build step asks a different table
## (`toLangFromFilename`, i.e. `toLang`) whether the program needs building,
## and that table has no spelling for those extensions.  That step predates
## this suite and is not the backend question asked here, so it is left as it
## is and named, not pinned.  An executable script also exercises the second
## half of the defect: with `mcr`, the desktop started a live MCR session.
##
## Whether each recorder then makes the recording is the `cli-record` lane's
## question (`src/tests/cli/record_backend_selection_test.nim`, "the command
## the desktop runs records the program"), which runs the real `ct` with the
## arguments this suite pins.
##
## Lane: `main-process` -- `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node from the checkout root.  Writes only under its own `mkdtemp`
## directories, which it removes.

# FIRST: `CODETRACER_PREFIX` must name the stand-in before `common/paths` loads.
import lib/ct_argv_stub

import std/[asyncjs, jsffi, strutils]

import lib/src_relative_require
import ../types
import ../index/[config, electron_vars, traces]

const
  ScriptTypes = [
    ## (language, file name, marked executable, source).  The sources are
    ## never run: the stand-in `ct` only writes its arguments down.
    ("Python", "app.py", false, "print('hello')\n"),
    ("Python, marked executable", "tool.py", true,
      "#!/usr/bin/env python3\nprint('hello')\n"),
    ("Ruby", "app.rb", false, "puts 'hello'\n"),
    ("JavaScript", "app.js", false, "console.log('hello');\n"),
    ("JavaScript module", "app.mjs", true,
      "#!/usr/bin/env node\nconsole.log('hello');\n"),
    ("TypeScript", "app.ts", true,
      "#!/usr/bin/env node\nconsole.log('hello');\n"),
    ("Bash", "app.sh", true, "#!/bin/sh\necho hello\n"),
    ("Bash", "app.bash", true, "#!/usr/bin/env bash\necho hello\n"),
    ("Zsh", "app.zsh", true, "#!/usr/bin/env zsh\necho hello\n"),
    ("PHP", "app.php", false, "<?php echo 'hello';\n"),
    ("Elixir", "app.exs", false, "IO.puts(\"hello\")\n"),
    ("Erlang", "app.erl", false, "-module(app).\n"),
    ("NimScript", "app.nims", false, "echo \"hello\"\n"),
    ("Noir", "main.nr", false, "fn main() {}\n"),
    ("Solidity", "App.sol", false, "contract App {}\n"),
  ]
  ExpectedChecks = ScriptTypes.len * 2 + 3 * 2 + 2 * 2
    ## Every case below makes exactly two checks; a suite that ran fewer is
    ## reported as failed rather than as green.
  SettleDeadlineMs = 15_000
    ## How long one request may take to finish.  With the stand-in it takes
    ## well under a second.

type
  RecordHandler = proc(sender: JsObject; request: JsObject): Future[void] {.nimcall.}
    ## Both handlers take the IPC payload as a plain JS object, which is what
    ## Electron delivers to them; the `jsobject(...)` parameter types are
    ## views of it.

  Outcome = object
    commands: seq[seq[cstring]]
      ## Every `ct` command the request ran to make the recording, oldest
      ## first: all of them except `trace-metadata`, the load of the recording
      ## that follows a successful one.
    channels: seq[cstring]
      ## Every message the request sent the window, in order.
    finished: bool
      ## Did the handler return (or fail) before the deadline?

var checks = 0
var failedChecks = 0
var sentChannels: seq[cstring] = @[]

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}

proc setTimeout(callback: proc(); ms: int): JsObject {.importjs: "setTimeout(#, #)".}

proc sleepMs(ms: int): Future[void] =
  newPromise(proc(resolve: proc()) =
    discard setTimeout(resolve, ms))

proc makeTempDir(): cstring {.importjs: """(function () {
  var os = require('os'), path = require('path'), fs = require('fs');
  return fs.mkdtempSync(path.join(os.tmpdir(), 'ct-desktop-record-'));
})()""".}

proc removeDir(dir: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}

proc writeFile(path: cstring; text: cstring; executable: bool) {.importjs: """(function (p, text, x) {
  var fs = require('fs'), path = require('path');
  fs.mkdirSync(path.dirname(p), {recursive: true});
  fs.writeFileSync(p, text);
  fs.chmodSync(p, x ? 0o755 : 0o644);
})(#, #, #)""".}

proc joinPath(a, b: cstring): cstring {.importjs: "require('path').join(#, #)".}

proc recordingWindow(): JsObject =
  ## The one fake besides `ct`: the window the handlers report to.
  result = newJsObject()
  let webContents = newJsObject()
  webContents.send = proc(channel: cstring; payload: JsObject) =
    sentChannels.add(channel)
  result.webContents = webContents

proc welcomeScreenRequest(program, backend, cwd: cstring): JsObject =
  ## What the welcome screen's Record button sends (`ui/welcome_screen.nim`,
  ## `buildWelcomeCallbacks.onSubmitNewRecord`) for a program with no
  ## arguments and the default output folder: `prepareArgs` gives `[program]`,
  ## and `recordBackend` is the backend dropdown's value.
  js{
    tab: 0,
    filename: program,
    args: @[program],
    options: js{cwd: cwd},
    projectOnly: false,
    recordBackend: backend,
  }

proc run(handler: RecordHandler; request: JsObject): Future[Outcome] {.async.} =
  ## Send `request` to `handler` and wait until the handler is done with it.
  ## After a successful recording the handler goes on to load the trace; the
  ## stand-in made none, so that load fails, and with it the handler's
  ## promise.  Waiting for that end, rather than for the first report, keeps
  ## one request's late messages out of the next one's outcome.
  sentChannels = @[]
  data.trace = nil
  let before = ctInvocations().len
  var finished = false
  discard handler(nil, request).then(
    proc() = finished = true,
    proc(reason: Error) = finished = true)
  var waited = 0
  while not finished and waited < SettleDeadlineMs:
    await sleepMs(20)
    waited += 20
  # An `{.async.}` proc's `result` is its promise under the JS backend, so
  # the outcome is built in a local and returned.
  var outcome = Outcome(channels: sentChannels, finished: finished)
  let all = ctInvocations()
  for i in before ..< all.len:
    if all[i].len > 0 and all[i][0] != cstring"trace-metadata":
      outcome.commands.add(all[i])
  return outcome

proc describe(o: Outcome): string =
  result = "ct commands: " &
    (if o.commands.len == 0: "none" else: $o.commands) &
    "; window got " & $o.channels
  if not o.finished:
    result.add("; the handler had not finished after " & $SettleDeadlineMs & " ms")

proc made(o: Outcome): bool =
  cstring"CODETRACER::successful-record" in o.channels

proc ct(args: varargs[cstring, cstring]): seq[cstring] =
  ## A `ct` command line as the stand-in writes it down: no program name.
  @args

proc runCases(dir: cstring) {.async.} =
  let newRecord = cast[RecordHandler](onNewRecord)
  let recordWithLaunchConfig = cast[RecordHandler](onRecordWithLaunchConfig)

  # 1. One per script type, with the dropdown's default.
  for (language, name, executable, source) in ScriptTypes:
    let program = joinPath(dir, cstring(name))
    writeFile(program, cstring(source), executable)
    let o = await newRecord.run(welcomeScreenRequest(program, cstring"mcr", dir))
    ck o.commands == @[ct("record", program)],
      language & " (" & name & "): `ct record " & name &
        "` alone, no --backend (" & o.describe() & ")"
    ck o.made, language & " (" & name &
      "): the desktop reports the recording as made (" & o.describe() & ")"

  # 2. Native controls keep the backend they were given.
  let cSource = joinPath(dir, cstring"main.c")
  writeFile(cSource, cstring("int main(void) { return 0; }\n"), executable = false)
  let c = await newRecord.run(welcomeScreenRequest(cSource, cstring"mcr", dir))
  ck c.commands == @[ct("build", cSource), ct("record", "--backend", "mcr", cSource)],
    "a C source is built, then recorded with --backend mcr (" & c.describe() & ")"
  ck c.made, "a C source: the desktop reports the recording as made (" &
    c.describe() & ")"

  let native = joinPath(dir, cstring"app")
  writeFile(native, cstring("#!/bin/sh\nexit 0\n"), executable = true)
  let n = await newRecord.run(welcomeScreenRequest(native, cstring"rr", dir))
  ck n.commands == @[ct("record", "--backend", "rr", native)],
    "an executable program keeps --backend rr (" & n.describe() & ")"
  ck n.made, "an executable program: the desktop reports the recording as made (" &
    n.describe() & ")"

  let nimSource = joinPath(dir, cstring"app.nim")
  writeFile(nimSource, cstring("echo \"hello\"\n"), executable = false)
  let m = await newRecord.run(welcomeScreenRequest(nimSource, cstring"rr", dir))
  ck m.commands == @[ct("record", "--backend", "rr", nimSource)],
    "a compiled .nim keeps --backend rr, where a .nims takes none (" &
      m.describe() & ")"
  ck m.made, "a compiled .nim: the desktop reports the recording as made (" &
    m.describe() & ")"

  # 3. Launch configurations go through the same rule.
  let workspace = joinPath(dir, cstring"workspace")
  let launchPython = joinPath(workspace, cstring"app.py")
  let launchNative = joinPath(workspace, cstring"app")
  writeFile(launchPython, cstring("print('hello')\n"), executable = false)
  writeFile(launchNative, cstring("#!/bin/sh\nexit 0\n"), executable = true)
  writeFile(joinPath(workspace, cstring".vscode/launch.json"), cstring"""{
  "version": "0.2.0",
  "configurations": [
    {"name": "Python app", "type": "python", "request": "launch",
     "program": "${workspaceFolder}/app.py", "cwd": "${workspaceFolder}"},
    {"name": "Native app", "type": "cppdbg", "request": "launch",
     "program": "${workspaceFolder}/app", "cwd": "${workspaceFolder}"}
  ]
}
""", executable = false)
  data.workspaceFolder = workspace
  let lp = await recordWithLaunchConfig.run(
    js{tab: 0, configIndex: 0, recordBackend: cstring"mcr"})
  ck lp.commands == @[ct("record", launchPython)],
    "a launch configuration of a Python program: no --backend (" &
      lp.describe() & ")"
  ck lp.made, "a launch configuration of a Python program: reported as made (" &
    lp.describe() & ")"
  let ln = await recordWithLaunchConfig.run(
    js{tab: 0, configIndex: 1, recordBackend: cstring"rr"})
  ck ln.commands == @[ct("record", "--backend", "rr", launchNative)],
    "a launch configuration of an executable program keeps --backend rr (" &
      ln.describe() & ")"
  ck ln.made, "a launch configuration of an executable program: reported as made (" &
    ln.describe() & ")"

proc main() {.async.} =
  mainWindow = recordingWindow()
  let dir = makeTempDir()
  try:
    await runCases(dir)
  except:
    inc failedChecks
    echo "  [FAILED] the suite raised: ", getCurrentExceptionMsg()
  removeDir(dir)
  removeCtStubPrefix()
  if checks != ExpectedChecks:
    inc failedChecks
    echo "  [FAILED] the suite ran ", checks, " of ", ExpectedChecks, " checks"
  echo checks, " check(s): ", checks - failedChecks, " OK, ", failedChecks, " FAILED"
  exitProcess(if failedChecks == 0: 0 else: 1)

discard main()
