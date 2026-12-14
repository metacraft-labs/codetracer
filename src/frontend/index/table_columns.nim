## table_columns.nim — PLAT-70 Part B: the desktop's half of the ONE remembered
## document of the table panes' column widths (Horizontal-Overflow.md §5.2,
## HO-9), in Electron's main process.
##
## The terminal and GPUI read and write `table-columns` in their native state
## root themselves (`viewmodel/host/table_column_widths`). The desktop's
## renderer cannot touch the filesystem, so the main process does it here,
## at the SAME path — `$CODETRACER_TUI_LAYOUT_DIR` when set, else
## `common/ct_home.ctStateDir` (the rule `viewmodel/host/native_state`
## spells, pinned equal by `src/common/ct_home_isolation_test.nim`) — and in
## the same text (`table_overflow.encodeColumnWidths`):
##
##   * `CODETRACER::table-columns-request`: the renderer asks for the
##     document when its Event Log is set up; the answer is
##     `CODETRACER::table-columns` with the text;
##   * `CODETRACER::table-columns-save`: the renderer's widths for one table,
##     merged over the document's other tables and written through
##     `common/config_file_write` (in place, keeping any link), so a width dragged on the desktop is
##     the width the terminal and GPUI open with.

import
  std / [async, jsffi, os],
  electron_vars,
  ../lib / [jslib, electron_lib],
  ../viewmodel/viewmodels/[table_overflow, event_log_vm],
  ../../common / [config_file_write, ct_home, ct_logging]

const
  TableColumnsMessage* = "CODETRACER::table-columns"
  NativeStateDirEnvVar = "CODETRACER_TUI_LAYOUT_DIR"

proc tableColumnsPath*(): string =
  let override = getEnv(NativeStateDirEnvVar)
  (if override.len > 0: override else: ctStateDir()) / TableColumnsFileName

proc readColumnsText(): string =
  let path = tableColumnsPath()
  if not fs.existsSync(cstring(path)):
    return ""
  try:
    $fs.readFileSync(cstring(path), cstring"utf8")
  except CatchableError:
    ""

proc onTableColumnsRequest*(sender: js, response: js) {.async.} =
  if mainWindow.isNil:
    return
  mainWindow.webContents.send(cstring(TableColumnsMessage), js{
    path: cstring(tableColumnsPath()), text: cstring(readColumnsText())})

proc onTableColumnsSave*(sender: js, response: js) {.async.} =
  ## One table's widths (`table`, and `text` in the document's own form),
  ## merged over the other tables' and written through `config_file_write`.
  let table = $cast[cstring](response[cstring"table"])
  let mine = decodeColumnWidths($cast[cstring](response[cstring"text"]))
  let stored = decodeColumnWidths(readColumnsText())
  let merged = mergeColumnWidths(
    (if stored.ok: stored.entries else: @[]), table,
    (if mine.ok: mine.entries else: @[]))
  let path = tableColumnsPath()
  let written = writeConfigFile(path, encodeColumnWidths(merged))
  if not written.ok:
    warnPrint "table columns: cannot write ", path, ": ", written.message

const
  EventLogColumnsMessage* = "CODETRACER::event-log-columns"

proc eventLogColumnsPath*(): string =
  let override = getEnv(NativeStateDirEnvVar)
  (if override.len > 0: override else: ctStateDir()) / EventLogColumnsFileName

proc onEventLogColumnsRequest*(sender: js, response: js) {.async.} =
  ## Renderer asking for the persisted event log column layout.
  if mainWindow.isNil:
    return
  let path = eventLogColumnsPath()
  var text = ""
  if fs.existsSync(cstring(path)):
    try:
      text = $fs.readFileSync(cstring(path), cstring"utf8")
    except CatchableError:
      discard
  mainWindow.webContents.send(cstring(EventLogColumnsMessage), js{
    path: cstring(path), text: cstring(text)})

proc onEventLogColumnsSave*(sender: js, response: js) {.async.} =
  ## Renderer saving the current event log column layout.
  let text = $cast[cstring](response[cstring"text"])
  let path = eventLogColumnsPath()
  let written = writeConfigFile(path, text)
  if not written.ok:
    warnPrint "event-log columns: cannot write ", path, ": ", written.message
