## test_editor_settings_preference.nim — the native front ends' editor
## settings written back (`viewmodel/host/editor_settings_preference`).
##
## No mocks: a directory of this test's own, real files, the shipped default
## configuration (`src/config/default_config.yaml`) and the shipped writer
## (`common/config_file_write`).

import std/[os, strutils, tempfiles, unittest]

import ../../viewmodel/host/editor_settings_preference

const ShippedDefault = currentSourcePath().parentDir / ".." / ".." / ".." /
                       "config" / "default_config.yaml"

proc withConfigDir(body: proc(dir: string)) =
  let dir = createTempDir("ct-editor-settings-", "")
  try:
    body(dir)
  finally:
    removeDir(dir)

suite "a changed editor setting, written back":
  test "a fresh install: the shipped default is installed first, then edited":
    withConfigDir(proc(dir: string) =
      let target = editorConfigFileToWrite("", dir)
      check target == dir / ".config.yaml"
      check not fileExists(target)
      check saveEditorSetting(target, "tabSize", "8", ShippedDefault) == ""
      let written = readFile(target)
      # The whole shipped default, not an `editor:`-only stub: the desktop
      # takes the user's file as the whole configuration.
      let shipped = readFile(ShippedDefault)
      for top in ["theme:", "bindings:", "flow:"]:
        if top in shipped: check top in written
      check written.count('\n') >= shipped.count('\n')
      check editorSettingsOfConfigFile(target).settings.tabSize == 8
      # The key went to the editor block's own level, not a sub-block's.
      check "\n  tabSize: 8" in written
      check "\n    tabSize:" notin written)

  test "no file and no shipped default: nothing is written, and it says so":
    withConfigDir(proc(dir: string) =
      let target = dir / ".config.yaml"
      let failure = saveEditorSetting(target, "tabSize", "8",
                                      dir / "missing-default.yaml")
      check failure.len > 0
      check not fileExists(target))

  test "an existing file keeps everything but the one key":
    withConfigDir(proc(dir: string) =
      let target = dir / ".config.yaml"
      writeFile(target, "theme: x\neditor:\n  wordWrap: \"off\"\n" &
                        "  lowLevel:\n    demangleNimIdentifiers: true\n")
      check saveEditorSetting(target, "lineNumbers", "relative",
                              ShippedDefault) == ""
      check readFile(target) == "theme: x\neditor:\n  wordWrap: \"off\"\n" &
        "  lowLevel:\n    demangleNimIdentifiers: true\n" &
        "  lineNumbers: \"relative\"\n")
