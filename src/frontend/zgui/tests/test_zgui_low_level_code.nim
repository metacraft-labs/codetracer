## test_zgui_low_level_code.nim — the Low Level Code pane in the zgui window,
## over a recording a user makes of a Nim program today (`ct record`, MCR:
## `gpui/tests/nim_ct_recording`), replayed by a real `replay-server` with
## the native backend.
##
## The shipped `codetracer-zgui` runs headless, driven by the keys a reader
## presses (zgui's dispatch and the keymap router), and reports what its
## window shows, read back out of zgui's document (`--facts-out`):
##
##   * `Ctrl+K G C` (View Generated C Source) opens the pane beside the
##     source on the C the stop's Nim line compiled to — CodeTracer's
##     compiler's module, read from the recording's `nimcache/` — the rows
##     that line compiled to marked;
##   * a step over in the editor moves the stop to another Nim line, and the
##     C listing follows it: still the C, the marked rows the new line's;
##   * `Ctrl+K G D` (View Disassembly) turns the same pane to the stop's
##     machine code: the header says a step goes by instruction and names
##     the load address, and one instruction carries the execution pointer;
##   * a press on the header gives the listing the keyboard — the focus mark
##     moves from the editor's tab to the listing's — without moving the
##     debugger, and F10 then moves the pointer by one instruction.
##
## ## NO MOCKS
##
## The binary, the engine, the native replay worker, the recorder and the
## compiler are the product's. Without `ct`, `ct-mcr`, CodeTracer's Nim or
## `ct-native-replay` the suite says `MISSING-PREREQ SKIP:` with which, and
## skips.

import std/[json, os, osproc, streams, sequtils, strtabs, strutils, unittest]
import ../../../common/assertion_tally

import ../../gpui/tests/nim_ct_recording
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

let rec = nimCtRecording()
let missing =
  if not rec.ok: rec.detail
  elif getEnv("CODETRACER_CT_NATIVE_REPLAY_CMD").len == 0:
    "the native backend ($CODETRACER_CT_NATIVE_REPLAY_CMD)"
  else: ""
let base = getTempDir() / "codetracer-zgui-low-level-" & $getCurrentProcessId()
createDir(base)

proc run(name, steps: string): JsonNode =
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
  let facts = base / name & ".json"
  let p = startProcess(zguiBinary(),
    args = @["--headless", "--width=1600", "--height=1000",
             "--steps=" & steps, "--facts-out=" & facts, rec.tracePath],
    env = env, options = {poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  checkpoint(name & " rc " & $rc & ":\n" & output)
  if rc != 0 or not fileExists(facts): return newJNull()
  parseJson(readFile(facts))

proc rowTexts(doc: JsonNode): seq[string] =
  for r in doc{"lowLevel", "rows"}.getElems: result.add r{"text"}.getStr

proc activeTexts(doc: JsonNode): seq[string] =
  for r in doc{"lowLevel", "rows"}.getElems:
    if r{"active"}.getBool and r{"kind"}.getStr == "lrkInstruction":
      result.add r{"text"}.getStr

proc notes(doc: JsonNode): seq[string] =
  for n in doc{"lowLevel", "notes"}.getElems: result.add n.getStr

const
  GeneratedC = "key:Ctrl+k;key:g;key:c"
  Disassembly = "key:Ctrl+k;key:g;key:d"

suite "codetracer-zgui shows a Nim stop's generated C and machine code":

  test "Ctrl+K G C: the C the stop's line compiled to, and it follows a step":
    if missing.len > 0:
      echo "  ", MissingPrereqSkipPrefix, " ", NimCtFixtureName, " — ", missing
      skipped = true
      skip()
    else:
      let c = run("generated", GeneratedC)
      ck c.kind == JObject
      doAssert c.kind == JObject, "the window run wrote no facts"
      checkpoint("rows:\n" & c.rowTexts.join("\n"))
      ck c{"lowLevel", "generated"}.getBool
      ck c.rowTexts.len > 10
      # CodeTracer's compiler: the module's own C, mapped by its map.
      ck not c.rowTexts.anyIt("#line" in it)
      ck c.activeTexts.len > 0
      let stepped = run("generated-step", GeneratedC & ";key:F10")
      ck stepped.kind == JObject
      doAssert stepped.kind == JObject, "the window run wrote no facts"
      checkpoint("after the step:\n" & stepped.rowTexts.join("\n"))
      ck stepped{"stop", "line"}.getInt != c{"stop", "line"}.getInt
      ck stepped{"lowLevel", "generated"}.getBool
      ck stepped.activeTexts.len > 0
      ck stepped.activeTexts != c.activeTexts

  test "Ctrl+K G D: the machine code, stepped by instruction from its header":
    if skipped or missing.len > 0:
      skip()
    else:
      let d = run("disassembly", GeneratedC & ";" & Disassembly)
      ck d.kind == JObject
      doAssert d.kind == JObject, "the window run wrote no facts"
      checkpoint("notes: " & $d.notes & "\nrows:\n" & d.rowTexts.join("\n"))
      ck not d{"lowLevel", "generated"}.getBool
      ck "steps by instruction" in d.notes
      ck d.notes.anyIt(it.startsWith("Originating address: 0x"))
      ck d{"lowLevel", "executingIndex"}.getInt >= 0
      ck not d{"lowLevel", "focused"}.getBool
      # the editor's tab carries the focus mark until the listing takes it
      ck d{"focusMarkedTabs"} == %["editor"]
      let f = run("instruction-step", GeneratedC & ";" & Disassembly &
                  ";click:lowlevel:header;key:F10")
      ck f.kind == JObject
      doAssert f.kind == JObject, "the window run wrote no facts"
      ck f{"focusPane"}.getStr == "lowLevelCode"
      ck f{"lowLevel", "focused"}.getBool
      ck f{"focusMarkedTabs"} == %["lowLevelCode"]
      ck f{"lowLevel", "executingIndex"}.getInt != d{"lowLevel", "executingIndex"}.getInt

  removeDir(base)
  whenEveryTestRan "every assertion ran":
    if not skipped and missing.len == 0:
      echo "CHECKS: " & $countedAssertions
      check countedAssertions == ExpectedAssertions
