## word_wrap_state_test.nim — the desktop's half of the remembered word wrap
## (`index/word_wrap_state`, codetracer-pm GUI/Editor-Word-Wrap.md §4.3), in
## the main process.
##
## The cases, on the JS backend the index runs on, over a real directory:
##
## 1. The document is the native front ends' path: `$CODETRACER_TUI_LAYOUT_DIR`
##    joined with `word-wrap`, the name `word_wrap_setting` gives it.
## 2. A save writes the renderer's text, staged (no `.new` left behind), and a
##    second save replaces it — what the next start reads back.
## 3. A text that does not decode is not written: the good document stays.
##
## No mocks: the shipped handlers write real files through node's `fs`.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node.

import std/[asyncjs, jsffi, strutils, tables]

import ../index/word_wrap_state
import ../viewmodel/viewmodels/word_wrap_setting

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc tempDir(): cstring {.importjs:
  "require('fs').mkdtempSync(require('path').join(require('os').tmpdir(), 'ct-word-wrap-'))".}
proc setEnv(name, value: cstring) {.importjs: "process.env[#] = #".}
proc readText(path: cstring): cstring {.importjs:
  "((p) => require('fs').existsSync(p) ? require('fs').readFileSync(p, 'utf8') : '')(#)".}
proc exists(path: cstring): bool {.importjs: "require('fs').existsSync(#)".}
proc removeTree(path: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}
proc newObj(): JsObject {.importjs: "({})".}

proc main() {.async.} =
  echo "[Suite] the desktop's remembered word wrap"
  let dir = tempDir()
  setEnv("CODETRACER_TUI_LAYOUT_DIR", dir)
  let path = wordWrapStatePath()
  ck path == $dir & "/" & WordWrapStateFileName,
     "the document is the state root's word-wrap (" & path & ")"
  var st = initWordWrapState(WordWrapSetting(mode: wwmOff, column: 80,
                                             persistence: wwpPersistent))
  discard st.toggle("/p/a.nim")
  let msg = newObj()
  msg["text"] = cstring(encodeWordWrapState(st))
  await onWordWrapSave(nil, msg)
  ck $readText(cstring(path)) == "on\t/p/a.nim\n", "a save writes the document"
  ck not exists(cstring(path & ".new")), "staged: no .new is left"
  let back = decodeWordWrapState($readText(cstring(path)))
  ck back.ok and back.toggled.len == 1, "the next start reads the toggle back"
  discard st.toggle("/p/b.nim")
  msg["text"] = cstring(encodeWordWrapState(st))
  await onWordWrapSave(nil, msg)
  ck $readText(cstring(path)) == "on\t/p/a.nim\non\t/p/b.nim\n", "a second save replaces it"
  msg["text"] = cstring"sideways\t/p/a.nim\n"
  await onWordWrapSave(nil, msg)
  ck $readText(cstring(path)) == "on\t/p/a.nim\non\t/p/b.nim\n",
     "an undecodable text is not written"
  removeTree(dir)
  echo "CHECKS: ", checks
  exitProcess(if failedChecks > 0: 1 else: 0)

discard main()
