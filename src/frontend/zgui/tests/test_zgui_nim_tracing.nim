## test_zgui_nim_tracing.nim — Nim's compile-time tracing in the zgui
## window, and the session strip it opens a second recording in.
##
## The shipped `codetracer-zgui` runs headless on a trace of the project's
## `static:` block (`plat65_nim_project`'s `tracing.nim`, traced by the
## product's own route, `host/native_nim_tracer`, as the scenario stage
## `nim-project` traces it), and:
##
##   * a press on the code of the `twice:` macro call puts the caret there
##     (drawn on that row, at the press's column);
##   * `Ctrl+K T M` traces the macro call under the caret with the real
##     trace-enabled nimsuggest, and its recording opens in a SECOND session
##     tab, shown, stopped in the macro's body — the strip draws both tabs,
##     the new one in front;
##   * a press on the first tab shows the static block's session again, at
##     its own stop, the caret where it was left;
##   * with no nimsuggest to ask, the chord opens nothing and the window
##     says why (the tracer's refusal), keeping its one session.
##
## ## NO MOCKS
##
## The binary, its `replay-server` children, the tracing compiler and the
## recordings it writes are the product's. Without the trace-enabled
## nimsuggest, `nim` or a `replay-server`, the suite says
## `MISSING-PREREQ SKIP:` with which, and skips.

import std/[json, os, osproc, streams, strtabs, strutils, unittest]
import ../../../common/assertion_tally

import ../../viewmodel/host/native_nim_tracer
import ../../tui/tests/fixtures/plat65_nim_project
from ../../tui/tests/fixtures/fixture_provider import MissingPrereqSkipPrefix

const ExpectedAssertions = 22

var countedAssertions = 0
var skipped = false

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc zguiBinary(): string =
  result = getEnv("CODETRACER_ZGUI_BIN")
  if result.len == 0:
    result = currentSourcePath().parentDir() / "../../../../build/bin/codetracer-zgui"
  doAssert fileExists(result), "codetracer-zgui is not built at " & result &
    " (just build-zgui, or set CODETRACER_ZGUI_BIN)"

let missing = missingPrereq()
let base = getTempDir() / "codetracer-zgui-nim-" & $getCurrentProcessId()
var projectRoot, recording = ""

proc staticBlockRecording() =
  ## The project and its starting recording: a trace of `tracing.nim`'s
  ## static block, made by the product's route with this suite's own state.
  projectRoot = base / "project"
  createDir(projectRoot)
  writeFile(projectRoot / "tracing.nim", TracingNim)
  writeFile(projectRoot / "build.nims", BuildNims)
  const StateVar = "CODETRACER_TUI_LAYOUT_DIR"
  let saved = getEnv(StateVar)
  putEnv(StateVar, base / "fixture-state")
  try:
    let t = newNativeNimTracer()
    let path = projectRoot / "tracing.nim"
    discard t.startNimTrace(NimTraceRequest(action: ntaStaticBlock, path: path,
                                            line: StaticLines.a, column: 3),
                            readFile(path).splitLines())
    while t.vm.running:
      if not t.pollNimTrace(): sleep(50)
    doAssert t.vm.phase == ntpDone, "tracing the static block: " & t.vm.message
    recording = base / "start"
    moveDir(t.vm.tracePath, recording)
  finally:
    if saved.len > 0: putEnv(StateVar, saved) else: delEnv(StateVar)

proc run(name, steps: string; nimsuggest = ""): (JsonNode, string) =
  ## The window over the starting recording after `steps`: what it shows,
  ## read back out of zgui, and what it said on stderr. Its state (the
  ## tracer's `nim-traces/` among it) is a folder of its own.
  let state = base / name & "-state"
  createDir(state / "ct-home")
  writeFile(state / "ct-home" / ".codetracer-test-home", "")
  var env = newStringTable()
  for k, v in envPairs(): env[k] = v
  env["CODETRACER_TUI_LAYOUT_DIR"] = state
  env["XDG_STATE_HOME"] = state
  env["XDG_DATA_HOME"] = state / "data"
  env["XDG_CONFIG_HOME"] = state / "config"
  env["CODETRACER_HOME"] = state / "ct-home"
  if nimsuggest.len > 0: env["CODETRACER_NIMSUGGEST"] = nimsuggest
  let facts = base / name & ".json"
  let p = startProcess(zguiBinary(), workingDir = projectRoot,
    args = @["--headless", "--width=1600", "--height=1000",
             "--steps=" & steps, "--facts-out=" & facts, recording],
    env = env, options = {poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  checkpoint(name & " rc " & $rc & ":\n" & output)
  if rc != 0 or not fileExists(facts): return (newJNull(), output)
  (parseJson(readFile(facts)), output)

proc titles(doc: JsonNode): seq[string] =
  for t in doc{"sessionTabsDrawn"}.getElems: result.add t{"title"}.getStr

proc activeTitle(doc: JsonNode): string =
  for t in doc{"sessionTabsDrawn"}.getElems:
    if t{"active"}.getStr == "true": return t{"title"}.getStr

const
  MacroChord = "key:Ctrl+k;key:t;key:m"
  OnTwice = "click:line:" & $TwiceLine

suite "codetracer-zgui traces Nim's compile-time code into a new session":

  setup:
    if missing.len == 0 and recording.len == 0:
      staticBlockRecording()

  test "a press puts the caret on the macro call; Ctrl+K T M opens its trace in a second tab":
    if missing.len > 0:
      echo "  ", MissingPrereqSkipPrefix, " ", missing
      skipped = true
      skip()
    else:
      let (caret, _) = run("caret", OnTwice)
      ck caret.kind == JObject
      doAssert caret.kind == JObject, "the window run wrote no facts"
      ck caret{"caret", "line"}.getInt == TwiceLine
      ck caret{"caretsDrawn"}.len == 1
      ck caret{"caretsDrawn"}[0]{"line"}.getStr == $TwiceLine
      ck caret{"sessionTabsDrawn"}.len == 1
      let (doc, said) = run("macro", OnTwice & ";" & MacroChord)
      ck doc.kind == JObject
      doAssert doc.kind == JObject, "the window run wrote no facts"
      ck "opening it in a new session tab" in said
      let tabs = doc.titles
      checkpoint("tabs: " & $tabs)
      ck tabs.len == 2
      ck doc.activeTitle.startsWith("tracing-macro")
      ck doc{"sessions"}.len == 2
      ck doc{"editorTab"}.getStr == "tracing.nim"
      ck doc{"stop", "line"}.getInt in MacroLines
      # the new session's editor shows no caret: none was put there
      ck doc{"caretsDrawn"}.len == 0

  test "a press on the first tab shows the static block's session again":
    if skipped or missing.len > 0:
      skip()
    else:
      let (doc, _) = run("back", OnTwice & ";" & MacroChord & ";click:session:0")
      ck doc.kind == JObject
      doAssert doc.kind == JObject, "the window run wrote no facts"
      ck doc.titles.len == 2
      ck doc.activeTitle == "start"
      ck doc{"stop", "line"}.getInt in StaticLines
      ck doc{"caret", "line"}.getInt == TwiceLine

  test "with no nimsuggest the chord opens nothing, and the window says why":
    if skipped or missing.len > 0:
      skip()
    else:
      let (doc, said) = run("refused", OnTwice & ";" & MacroChord,
                            nimsuggest = base / "no-such-nimsuggest")
      ck doc.kind == JObject
      doAssert doc.kind == JObject, "the window run wrote no facts"
      ck doc.titles.len == 1
      ck doc{"nimTrace", "phase"}.getStr != "ntpDone"
      ck "nim trace:" in said

  removeDir(base)
  whenEveryTestRan "every assertion ran":
    if not skipped and missing.len == 0:
      echo "CHECKS: " & $countedAssertions
      check countedAssertions == ExpectedAssertions
