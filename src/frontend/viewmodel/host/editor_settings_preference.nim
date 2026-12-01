## host/editor_settings_preference.nim — the native front ends' editor
## settings: read from the user's configuration file at start, and one key
## written back when a menu item, a `:set` line or a sourced vimrc changes it.
##
## The terminal, GPUI and zgui read the file the desktop reads
## (`ct_home.findUserConfigFile`). Parsing is `editor_settings`'; the key
## edit is `editor_settings.editorKeyEdit`, a pure text edit that keeps the
## file's comments and layout. Writing goes through the configuration writer
## (`common/config_file_write`, codetracer-pm
## `Configuration/CodeTracer-Configuration.md` §4): read with its stamp, the
## key edited, written back against that stamp, so a stowed or linked file
## stays linked and an edit made meanwhile is not overwritten.

import std/os

import ../../../common/config_file_write
import ../viewmodels/editor_settings

export editor_settings

proc editorSettingsOfConfigFile*(file: string;
                                 base = defaultEditorSettings()): tuple[
    settings: EditorSettings; problems: seq[string]] =
  ## The `editor:` block of `file` over `base` ("" or a missing file: `base`;
  ## an unreadable one: `base`, with a problem).
  result.settings = base
  if file.len == 0 or not fileExists(file):
    return
  try:
    result = editorSettingsOfConfigText(readFile(file), base)
  except IOError as e:
    result.problems.add "cannot read " & file & ": " & e.msg

proc shippedDefaultConfigFile*(): string =
  ## The shipped default configuration (`config/default_config.yaml` under
  ## the installation prefix), which the desktop installs as the user's file
  ## on a first run (`common/config.loadConfig`). The prefix is
  ## `CODETRACER_PREFIX`, else the directory above the running binary's, as
  ## `common/paths` resolves it for an entry point.
  let prefix = getEnv("CODETRACER_PREFIX")
  (if prefix.len > 0: prefix else: getAppDir().parentDir) / "config" /
    "default_config.yaml"

proc saveEditorSetting*(file, key, value: string;
                        shippedDefault = shippedDefaultConfigFile()): string =
  ## Persist `editor.<key>: value` into `file`. "" when written, else why
  ## not (the setting then lasts for the session).
  ##
  ## A fresh install has no user file yet. Then the shipped default is
  ## installed as it first (as the desktop's first run does), and the key is
  ## edited in that copy: a file holding only an `editor:` block would be
  ## taken by the desktop as the whole configuration. The copy is written
  ## against `absentStamp`, so a file another process created before the
  ## check (the desktop's own first run) is edited instead of overwritten.
  ## The check and the rename are not atomic: a file created between them
  ## is still replaced.
  if file.len == 0:
    return "no configuration file to write; kept for this session"
  if not fileExists(file):
    if shippedDefault.len == 0 or not fileExists(shippedDefault):
      return "no configuration file and no shipped default to start one " &
             "from; kept for this session"
    var shipped = ""
    try:
      shipped = readFile(shippedDefault)
    except IOError as e:
      return "cannot read " & shippedDefault & ": " & e.msg
    let installed = writeConfigFile(file, shipped, absentStamp())
    if installed.outcome != cwoConflict and not installed.ok:
      return installed.message
  let read = readConfigFile(file)
  if not read.ok:
    return read.message
  let edit = editorKeyEdit(read.text, key, value)
  if not edit.ok:
    return edit.problem
  let written = writeConfigFile(file, edit.text, read.stamp)
  case written.outcome
  of cwoConflict:
    "the configuration file changed on disk; not overwritten (kept for " &
      "this session)"
  else:
    written.failureText

proc editorConfigFileToWrite*(found, userConfigDir: string): string =
  ## Where a changed setting is written: the configuration file the session
  ## read (`window_policy.findUserConfigFile`), or on a fresh install, where
  ## there is none, the user's `.config.yaml`, which `saveEditorSetting`
  ## first creates as a copy of the shipped default.
  if found.len > 0: found else: userConfigDir / ".config.yaml"
