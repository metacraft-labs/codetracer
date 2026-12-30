## host/word_wrap_preference.nim — the native front ends' word wrap: the
## configuration's `editor:` block, and the toggles a PERSISTENT session
## remembers (`viewmodels/word_wrap_setting`).
##
## The document is `<state root>/word-wrap` (`native_state.nativeStateRoot`,
## beside the remembered layouts and the `keymap` preference), written
## staged. The desktop's main process reads and writes the same path
## (`index/word_wrap_state`), so a file toggled in one front end opens
## toggled in the others.
##
## An ephemeral session (the default) reads nothing and writes nothing. A
## document that does not decode is REFUSED BY NAME and left as it is
## (`keymap_preference`'s rule): the session runs the configuration and the
## host shows the message.
##
## Native only (it touches files), like every module in this directory.

import std/os

import ../viewmodels/word_wrap_setting
import ./native_state

export word_wrap_setting

proc wordWrapStatePath*(): string =
  nativeStateRoot() / WordWrapStateFileName

proc wordWrapSettingOfConfigFile*(file: string): tuple[
    setting: WordWrapSetting; problems: seq[string]] =
  ## The `editor:` block of the configuration file `file` ("" or an
  ## unreadable file: the defaults, the latter with a problem).
  result.setting = DefaultWordWrapSetting
  if file.len == 0 or not fileExists(file):
    return
  try:
    result = wordWrapSettingOfConfigText(readFile(file))
  except IOError as e:
    result.problems.add "cannot read " & file & ": " & e.msg

proc loadWordWrapState*(setting: WordWrapSetting): tuple[
    state: WordWrapState; message: string] =
  ## The session's word wrap: `setting`, and — while it is persistent — the
  ## remembered toggles over it. `message` is "" unless the remembered
  ## document was refused.
  result.state = initWordWrapState(setting)
  if setting.persistence != wwpPersistent:
    return
  let path = wordWrapStatePath()
  if not fileExists(path):
    return
  var text = ""
  try:
    text = readFile(path)
  except CatchableError as e:
    result.message = "the remembered word wrap could not be read: " & path &
                     ": " & e.msg
    return
  let decoded = decodeWordWrapState(text)
  if decoded.ok:
    result.state.restore(decoded.toggled)
  else:
    result.message = decoded.message & " (in " & path & ")"

proc saveWordWrapState*(state: WordWrapState): string =
  ## Remember the toggles, when the session is persistent ("" otherwise, and
  ## nothing is written). "" on success, else a one-line message.
  if not state.remembers:
    return ""
  let failure = writeStaged(wordWrapStatePath(), encodeWordWrapState(state))
  if failure.len == 0: "" else: "the word wrap could not be saved: " & failure
