## config_defaults_test.nim — the desktop's configuration is the user's file
## laid over the shipped one (`index/config_defaults`).
##
## The cases, on the JS backend the main process runs on, with js-yaml (the
## loader `index/config.loadConfig` uses) over the REAL shipped
## `src/config/default_config.yaml` (`config.defaultConfigYaml`):
##
## 1. A file holding only an `editor:` block — what Editor-Word-Wrap.md §4.1
##    tells a user to write — keeps its editor keys and gains every other
##    shipped key (`flow`, `showMinimap`, `bindings`, ...). Before this, the
##    Monaco editor path read those fields unguarded and the window stayed
##    blank (codetracer-pm issue 2026-12-01, "word-wrap-persists-when-
##    configured never opens its file on the Monaco lane").
## 2. Inside a block the user wrote, a key they left out takes the shipped
##    value; a key they wrote wins, including `false`, `0`, `""` and `null`.
## 3. `bindings` is taken whole when the user writes it.
## 4. An empty file is the shipped configuration; neither input is changed.
##
## No mocks: js-yaml and the shipped file are the real ones.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node.

import std/jsffi

import ../index/config_defaults
import ../config

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc yamlLoad(text: cstring): JsObject {.importjs: "require('js-yaml').load(#)".}
proc jsonText(v: JsObject): cstring {.importjs: "JSON.stringify(#)".}
proc isUndefined(v: JsObject): bool {.importjs: "(# === undefined)".}
proc keyCount(v: JsObject): int {.importjs: "Object.keys(#).length".}

let shipped = yamlLoad(cstring(defaultConfigYaml))

echo "config_defaults_test"

block partialEditorBlock:
  let user = yamlLoad("editor:\n  wordWrap: \"off\"\n  wordWrapColumn: 40\n  wordWrapPersistence: persistent\n")
  let merged = withShippedDefaults(user, shipped)
  ck merged["editor"]["wordWrap"].to(cstring) == cstring"off",
     "the user's editor.wordWrap is kept"
  ck merged["editor"]["wordWrapColumn"].to(int) == 40,
     "the user's editor.wordWrapColumn is kept"
  ck merged["editor"]["wordWrapPersistence"].to(cstring) == cstring"persistent",
     "the user's editor.wordWrapPersistence is kept"
  for key in ["flow", "showMinimap", "bindings", "theme", "sharedEditor",
              "window", "build", "vcs", "calltrace"]:
    ck not merged[cstring(key)].isUndefined and
       jsonText(merged[cstring(key)]) == jsonText(shipped[cstring(key)]),
       "a key the user did not write takes its shipped value: " & key
  ck keyCount(merged) == keyCount(shipped),
     "the merged configuration has every shipped key and no other"

block insideABlock:
  let user = yamlLoad("editor:\n  wordWrap: on\nflow:\n  enabled: false\nshowMinimap: false\ntheme: \"\"\nwindow: null\n")
  let merged = withShippedDefaults(user, shipped)
  ck merged["editor"]["wordWrapColumn"].to(int) ==
     shipped["editor"]["wordWrapColumn"].to(int),
     "a key left out of a written block takes the shipped value"
  ck merged["flow"]["enabled"].to(bool) == false, "false is a value the user wrote"
  ck jsonText(merged["flow"]["ui"]) == jsonText(shipped["flow"]["ui"]),
     "flow.ui, left out, is the shipped one"
  ck merged["showMinimap"].to(bool) == false, "a top-level false wins"
  ck merged["theme"].to(cstring) == cstring"", "an empty string wins"
  ck jsonText(merged["window"]) == cstring"null", "an explicit null wins"

block bindingsTakenWhole:
  let user = yamlLoad("bindings:\n  openFile: \"CTRL+P\"\n")
  let merged = withShippedDefaults(user, shipped)
  ck keyCount(merged["bindings"]) == 1, "a written bindings block is taken whole"
  ck merged["bindings"]["openFile"].to(cstring) == cstring"CTRL+P",
     "with the user's shortcut"

block emptyAndUnchanged:
  let shippedBefore = jsonText(shipped)
  let empty = yamlLoad("")
  ck jsonText(withShippedDefaults(empty, shipped)) == shippedBefore,
     "an empty file is the shipped configuration"
  let user = yamlLoad("editor:\n  wordWrap: on\n")
  let userBefore = jsonText(user)
  discard withShippedDefaults(user, shipped)
  ck jsonText(user) == userBefore, "the user's object is not modified"
  ck jsonText(shipped) == shippedBefore, "the shipped object is not modified"

echo "config_defaults_test: ", checks - failedChecks, "/", checks, " checks passed"
if failedChecks > 0: exitProcess(1)
