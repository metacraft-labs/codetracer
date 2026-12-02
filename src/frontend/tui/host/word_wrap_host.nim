## tui/host/word_wrap_host.nim — the terminal's soft word wrap, loaded and
## remembered (codetracer-pm GUI/Editor-Word-Wrap.md §4.1, §4.3).
##
## The default is the `editor:` block of the configuration file the desktop
## reads (found as it finds it: `window_policy.findUserConfigFile`); in a
## persistent session the toggles remembered in the native state root's
## `word-wrap` are laid over it (`viewmodel/host/word_wrap_preference`), and
## every toggle rewrites that document. A refused document or a bad value is
## said on the status line and the default runs.

import std/os

import ../../../common/[ct_home, window_policy]
import ../app/runtime
import ../app/tui_app
import ../../viewmodel/host/word_wrap_preference

proc wireWordWrap*(rt: TuiRuntime; configFile = "") =
  ## Load the session's word wrap onto `rt` and install its writer.
  ## `configFile` "": the user's configuration file, found as the desktop
  ## finds it.
  let file = if configFile.len > 0: configFile
             else: findUserConfigFile(getCurrentDir(), ctConfigDir())
  let (setting, problems) = wordWrapSettingOfConfigFile(file)
  let (state, message) = loadWordWrapState(setting)
  rt.wordWrap = state
  rt.wordWrapSaver = proc(s: WordWrapState): string = saveWordWrapState(s)
  if message.len > 0:
    rt.app.notification = message
  elif problems.len > 0:
    rt.app.notification = file & ": " & problems[0]
  rt.syncWordWrapCheck()
