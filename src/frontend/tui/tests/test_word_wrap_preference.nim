## test_word_wrap_preference.nim — the native front ends' remembered word
## wrap (`viewmodel/host/word_wrap_preference`), across a restart.
##
## A "restart" here is what one is to this module: a new
## `loadWordWrapState` over the same state root, after the previous
## session's `saveWordWrapState`. The front ends' own suites drive the same
## calls through the shipped binaries.
##
## No mocks: a real state directory of this test's own (the force-imported
## `test_support/state_isolation`, then a fresh one per case), real files,
## the shipped configuration reader.

import std/[os, strutils, tables, tempfiles, unittest]

import ../../viewmodel/host/word_wrap_preference
import ../../viewmodel/host/native_state

proc withStateDir(body: proc()) =
  let dir = createTempDir("ct-word-wrap-", "")
  let before = getEnv(NativeStateDirEnvVar)
  putEnv(NativeStateDirEnvVar, dir)
  try:
    body()
  finally:
    if before.len > 0: putEnv(NativeStateDirEnvVar, before)
    else: delEnv(NativeStateDirEnvVar)
    removeDir(dir)

const persistent = WordWrapSetting(mode: wwmOff, column: 80,
                                   persistence: wwpPersistent)

suite "the remembered word wrap":
  test "an ephemeral toggle is forgotten at a restart, and nothing is written":
    withStateDir(proc() =
      var (st, message) = loadWordWrapState(DefaultWordWrapSetting)
      check message.len == 0
      discard st.toggle("/p/a.nim")
      check st.wrapsFor("/p/a.nim")
      check saveWordWrapState(st) == ""
      check not fileExists(wordWrapStatePath())
      let restarted = loadWordWrapState(DefaultWordWrapSetting).state
      check not restarted.wrapsFor("/p/a.nim"))

  test "a persistent toggle survives a restart, per file":
    withStateDir(proc() =
      var st = loadWordWrapState(persistent).state
      discard st.toggle("/p/a.nim")
      check saveWordWrapState(st) == ""
      check readFile(wordWrapStatePath()) == "on\t/p/a.nim\n"
      let restarted = loadWordWrapState(persistent).state
      check restarted.wrapsFor("/p/a.nim")
      check not restarted.wrapsFor("/p/b.nim")
      # Toggled back: the file follows the configuration again, and the
      # document no longer names it.
      var again = restarted
      discard again.toggle("/p/a.nim")
      check saveWordWrapState(again) == ""
      check readFile(wordWrapStatePath()) == ""
      check not loadWordWrapState(persistent).state.wrapsFor("/p/a.nim"))

  test "an ephemeral session does not read what a persistent one remembered":
    withStateDir(proc() =
      var st = loadWordWrapState(persistent).state
      discard st.toggle("/p/a.nim")
      check saveWordWrapState(st) == ""
      let eph = loadWordWrapState(DefaultWordWrapSetting).state
      check not eph.wrapsFor("/p/a.nim")
      # ...and leaves it, so switching back restores it.
      check fileExists(wordWrapStatePath())
      check loadWordWrapState(persistent).state.wrapsFor("/p/a.nim"))

  test "a document that does not decode is refused by name and left alone":
    withStateDir(proc() =
      createDir(nativeStateRoot())
      writeFile(wordWrapStatePath(), "sideways\t/p/a.nim\n")
      let (st, message) = loadWordWrapState(persistent)
      check "names no mode" in message
      check wordWrapStatePath() in message
      check st.toggled.len == 0
      check readFile(wordWrapStatePath()) == "sideways\t/p/a.nim\n")

  test "the configuration file's editor block is the default":
    withStateDir(proc() =
      let file = nativeStateRoot() / "config.yaml"
      createDir(nativeStateRoot())
      writeFile(file, "editor:\n  wordWrap: on\n  wordWrapPersistence: persistent\n")
      let (s, problems) = wordWrapSettingOfConfigFile(file)
      check problems.len == 0
      check s.mode == wwmOn
      check s.persistence == wwpPersistent
      check wordWrapSettingOfConfigFile("").setting == DefaultWordWrapSetting)
