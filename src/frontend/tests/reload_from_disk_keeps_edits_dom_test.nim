## reload_from_disk_keeps_edits_dom_test.nim
##
## AN EDIT MADE AFTER A FILE IS RELOADED FROM DISK IS SAVED BY CTRL+S.
##
## `renderer.reloadOpenFileFromDisk` runs when another program writes a file
## that is open in an editor. Two of its steps lost the user's next edit:
##
## * `tabLoad(forceReload = true)` stores a FRESH TabInfo under the tab's
##   name, while the mounted Monaco editor's `onDidChangeContent` closes over
##   the old one, which alone carries `monacoEditor`. The edit dirtied the old
##   object; the save path read the fresh one (clean, no editor) and saved
##   nothing (`utils.keepLiveTab`).
## * The reload guard `reloadChange` was armed whether or not the buffer was
##   replaced. An atomic write reaches the watcher twice; the second event
##   finds the buffer already current and skips `setValue`, so the guard
##   survived and swallowed the user's next keystroke (`utils.applyDiskSource`).
##
## This suite runs those steps in the order `reloadOpenFileFromDisk` runs
## them, through the shipped procs, and asks the shipped save path
## (`renderer.saveTargets` → `file_conflicts.saveEffects`) what Ctrl+S would
## write. The editor stands in for Monaco with the two behaviours the steps
## rely on: `getValue`/`setValue` on one buffer, and `onDidChangeContent`
## listeners called synchronously by `setValue` (as Monaco's model does). The
## listener is the shipped `utils.noteEditorContentChange`, closed over the
## mounted tab as `ui/editor` closes over it.
##
## Lane: `renderer-dom` (imports `renderer`).

import ./legacy_loop_dom_bootstrap
import std/[unittest, jsffi]

import ../types
import ../utils
import ../lib/jslib
import ../lib/monaco_lib
import ../renderer
import ../file_conflicts

const ExpectedChecks = 9
var checks = 0
var failedChecks = 0
template ck(cond: untyped) =
  inc checks
  if not (cond):
    inc failedChecks
  check cond

template scenario(name: string; body: untyped) =
  block:
    let failedBefore = failedChecks
    body
    echo(if failedChecks == failedBefore: "  [OK] " else: "  [FAILED] ", name)

proc newBuffer(text: cstring): JsObject {.importjs: """(function(t) {
  const m = {value: t, listeners: []};
  m.getValue = () => m.value;
  m.setValue = (v) => { m.value = v; for (const f of m.listeners) f(); };
  m.onDidChangeContent = (f) => { m.listeners.push(f); };
  m.getModel = () => m;
  return m;
})(#)""".}

proc typeKey(buffer: JsObject; key: cstring) =
  ## One keystroke at the end of the buffer, delivered as Monaco delivers it.
  let text = buffer.getValue().to(cstring)
  discard buffer.setValue(cstring($text & $key))

const
  mainPy = cstring"/work/project/main.py"
  original = cstring"print('one')\n"
  agentWrite = cstring"print('two')\n"

proc mountEditor(): TabInfo =
  ## An open, saved tab with its mounted editor, as `ui/editor` leaves it.
  data.services.editor.open = JsAssoc[cstring, TabInfo]{}
  let buffer = newBuffer(original)
  result = TabInfo(name: mainPy, path: mainPy, source: original,
                   lastSyncedSource: original,
                   monacoEditor: cast[MonacoEditor](buffer))
  let tab = result
  buffer.onDidChangeContent(proc() = discard noteEditorContentChange(tab))
  data.services.editor.open[mainPy] = tab

proc reloadFromDisk(tab: TabInfo; disk: cstring) =
  ## One watcher event for `mainPy`, as `reloadOpenFileFromDisk` handles it.
  # `tabLoad(forceReload = true)` stores the fresh TabInfo it loaded.
  data.services.editor.open[mainPy] = TabInfo(name: mainPy, path: mainPy,
                                               source: disk)
  data.services.editor.keepLiveTab(mainPy, tab)
  let editor = tab.monacoEditor
  if tab.applyDiskSource(disk, editor.getValue()):
    editor.setValue(disk)

proc ctrlSSaves(): bool =
  ## Whether Ctrl+S (`saveFiles` for every buffer) would write `mainPy`.
  for effect in saveEffects(data.saveTargets()):
    if effect.kind == rreSaveFile and effect.target == $mainPy:
      return true
  false

scenario "an edit after an external write is saved":
  let tab = mountEditor()
  tab.reloadFromDisk(agentWrite)
  # Control: the reload itself leaves nothing to save.
  ck tab.monacoEditor.getValue() == agentWrite
  ck not ctrlSSaves()
  typeKey(tab.monacoEditor.toJs, cstring"#")
  ck data.services.editor.open[mainPy] == tab
  ck ctrlSSaves()

scenario "an edit after the write's second, unchanged watcher event is saved":
  let tab = mountEditor()
  tab.reloadFromDisk(agentWrite)
  tab.reloadFromDisk(agentWrite)   # the rename's event: same text on disk
  ck not ctrlSSaves()
  ck not tab.reloadChange
  typeKey(tab.monacoEditor.toJs, cstring"#")
  ck tab.changed
  ck ctrlSSaves()

scenario "an edit typed before any reload is saved (the save path itself works)":
  let tab = mountEditor()
  typeKey(tab.monacoEditor.toJs, cstring"#")
  ck ctrlSSaves()

if checks != ExpectedChecks:
  echo "  [FAILED] every check ran: expected ", ExpectedChecks, ", ran ", checks
  inc failedChecks
echo "CHECKS: ", checks
if failedChecks > 0:
  {.emit: "process.exitCode = 1;".}
