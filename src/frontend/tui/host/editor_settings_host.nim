## tui/host/editor_settings_host.nim — the terminal's editor settings at start:
## the configuration file's `editor:` block, the remembered `word-separators`
## over it, every open buffer configured from them, the menu ticked, and the
## writer installed (`host/editor_settings_preference`).

import ../../../common/[ct_home, window_policy]
import ../app/runtime
import ../app/tui_app
import ../../viewmodel/host/editor_settings_preference

proc wireEditorSettings*(rt: TuiRuntime; configFile = "") =
  ## Load the session's editor settings onto `rt` and install their writer.
  let file = if configFile.len > 0: configFile
             else: findUserConfigFile(ctConfigDir())
  let separators = rt.app.editorSettings.wordSeparators
  let (settings, problems) = editorSettingsOfConfigFile(file)
  rt.app.editorSettings = settings
  if separators.len > 0:
    rt.app.editorSettings.wordSeparators = separators
  let target = editorConfigFileToWrite(file, ctConfigDir())
  rt.editorSettingsSaver = proc(key, value: string): string =
    saveEditorSetting(target, key, value)
  if problems.len > 0 and rt.app.notification.len == 0:
    rt.app.notification = file & ": " & problems[0]
  discard rt.editorSettingsChanged([])
