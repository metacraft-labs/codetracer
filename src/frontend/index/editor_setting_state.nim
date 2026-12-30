## index/editor_setting_state.nim — the main process's half of a changed
## editor setting: the renderer's menu item (`ui/editor_options`) sends
## `CODETRACER::editor-setting` with one `editor:` key and its value, and
## the main process persists it into the `.config.yaml` the session loaded
## (`index/config.loadConfig` records it in `editorSettingsFile`).
##
## The file is written through the configuration writer only
## (`common/config_file_write`; codetracer-pm
## `Configuration/CodeTracer-Configuration.md` §4), with the pure,
## comment-preserving key edit `editor_settings.editorKeyEdit`: read with its
## stamp, edited, written against that stamp. A file changed on disk in
## between is not overwritten; the change then lasts for the session.

import
  std / [async, jsffi],
  ../lib / [jslib],
  ../../common / [ct_logging, config_file_write],
  ../viewmodel/viewmodels/editor_settings

var editorSettingsFile*: string
  ## The configuration file this session loaded ("" before it is loaded).

proc persistEditorSetting*(file, key, value: string): string =
  ## Write `editor.<key>: value` into `file`. "" when written, else why not.
  if file.len == 0:
    return "no configuration file loaded"
  let read = readConfigFile(file)
  if not read.ok:
    return read.message
  let edit = editorKeyEdit(read.text, key, value)
  if not edit.ok:
    return edit.problem
  let written = writeConfigFile(file, edit.text, read.stamp)
  if written.outcome == cwoConflict:
    return "the configuration file changed on disk; not overwritten"
  written.failureText

proc onEditorSetting*(sender: js, response: js) {.async.} =
  let key = $cast[cstring](response[cstring"key"])
  let value = $cast[cstring](response[cstring"value"])
  let failure = persistEditorSetting(editorSettingsFile, key, value)
  if failure.len == 0:
    infoPrint "editor setting: editor.", key, " = ", value, " written to ",
              editorSettingsFile
  else:
    warnPrint "editor setting: editor.", key, " = ", value,
              " kept for this session: ", failure
