## word_wrap_state.nim — the desktop's half of the ONE remembered word wrap
## document (codetracer-pm GUI/Editor-Word-Wrap.md §4.3), in Electron's main
## process.
##
## The terminal, GPUI and zgui read and write `word-wrap` in their native
## state root themselves (`viewmodel/host/word_wrap_preference`). The
## desktop's renderer cannot touch the filesystem, so the main process does
## it here, at the SAME path — `$CODETRACER_TUI_LAYOUT_DIR` when set, else
## `common/ct_home.ctStateDir` (the `table_columns` precedent) — in the same
## text (`viewmodels/word_wrap_setting.encodeWordWrapState`):
##
##   * `CODETRACER::word-wrap-request`: the renderer asks for the document
##     when its configuration says the toggle is persistent; the answer is
##     `CODETRACER::word-wrap` with the text (`path`, `text`);
##   * `CODETRACER::word-wrap-save`: the whole document after a toggle,
##     written staged (a `.new` file renamed over the old one).
##
## An ephemeral renderer sends neither, so nothing here runs for it.

import
  std / [async, jsffi, os],
  electron_vars,
  ../lib / [jslib, electron_lib],
  ../viewmodel/viewmodels/word_wrap_setting,
  ../../common / [ct_home, ct_logging]

const
  WordWrapMessage* = "CODETRACER::word-wrap"
  NativeStateDirEnvVar = "CODETRACER_TUI_LAYOUT_DIR"

proc renameSyncJs(oldPath, newPath: cstring)
  {.importjs: "require('fs').renameSync(#, #)".}

proc wordWrapStatePath*(): string =
  let override = getEnv(NativeStateDirEnvVar)
  (if override.len > 0: override else: ctStateDir()) / WordWrapStateFileName

proc readWordWrapText(): string =
  let path = wordWrapStatePath()
  if not fs.existsSync(cstring(path)):
    return ""
  try:
    $fs.readFileSync(cstring(path), cstring"utf8")
  except CatchableError:
    ""

proc onWordWrapRequest*(sender: js, response: js) {.async.} =
  if mainWindow.isNil:
    return
  mainWindow.webContents.send(cstring(WordWrapMessage), js{
    path: cstring(wordWrapStatePath()), text: cstring(readWordWrapText())})

proc onWordWrapSave*(sender: js, response: js) {.async.} =
  ## The renderer's whole document, written staged. A text that does not
  ## decode is not written (it would replace a good document with one the
  ## next start refuses).
  let text = $cast[cstring](response[cstring"text"])
  if not decodeWordWrapState(text).ok:
    warnPrint "word wrap: refusing to remember an undecodable document"
    return
  let path = wordWrapStatePath()
  try:
    fs.mkdirSync(cstring(path.parentDir), js{recursive: true})
    fs.writeFileSync(cstring(path & ".new"), cstring(text))
    renameSyncJs(cstring(path & ".new"), cstring(path))
  except CatchableError as e:
    warnPrint "word wrap: cannot write ", path, ": ", e.msg
