## test_host_preferences.nim — the native front ends' remembered preferences
## (`viewmodel/host/`): where they live, what one session saves is what the
## next one reads, a stored value that does not decode is refused by name and
## left as it is, and the user keymap file is found, imported once and watched.
##
## A "restart" here is what one is to these modules: a new load over the same
## state root, after the previous session's save. The calls are the host
## modules' own, so the file compiles without the terminal stack and runs in
## the light `tui` lane.
##
## No mocks: a real state directory of this test's own (the force-imported
## `test_support/state_isolation`, then a fresh one per case, put back
## afterwards), real files.

import std/[os, strutils, tempfiles, times, unittest]
import ../../../common/assertion_tally
import ../../../common/ct_home

import ../../viewmodel/host/native_state
import ../../viewmodel/host/icons_preference
import ../../viewmodel/host/keymap_preference
import ../../viewmodel/host/layout_preferences
import ../../viewmodel/host/table_column_widths
import ../../viewmodel/host/keybindings_file
import ../../viewmodel/viewmodels/[table_overflow, event_log_vm]

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's assertion count.
const ExpectedAssertions = 72

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

template withStateDir(dir, body: untyped) =
  ## Runs `body` with `dir` naming a fresh native state root (the override
  ## every native host reads first), then puts back what was there and
  ## removes the directory.
  let dir = createTempDir("ct-host-preferences-", "")
  let previous = getEnv(NativeStateDirEnvVar)
  putEnv(NativeStateDirEnvVar, dir)
  try:
    body
  finally:
    if previous.len > 0: putEnv(NativeStateDirEnvVar, previous)
    else: delEnv(NativeStateDirEnvVar)
    removeDir(dir)

template withEnvironment(pairs: openArray[(string, string)]; body: untyped) =
  ## Runs `body` with each named variable set ("" unsets it), then puts every
  ## one back as it was, whatever happens.
  var saved: seq[(string, bool, string)]
  for (name, value) in pairs:
    saved.add (name, existsEnv(name), getEnv(name))
    if value.len == 0: delEnv(name) else: putEnv(name, value)
  try:
    body
  finally:
    for (name, had, value) in saved:
      if had: putEnv(name, value) else: delEnv(name)

func widthEntry(table, column: string; cells: int): ColumnWidthEntry =
  (table: table, column: column, cells: cells)

const OldCttuiKeys = "NORMAL  Ctrl+w  l  = focus-left\n"
  ## An old terminal key file of one line that translates.

suite "the native hosts' remembered preferences":

  test "the state root: the layout override, else CODETRACER_HOME's, else XDG_STATE_HOME's, else the home's":
    # `nativeStateRoot`, the directory every preference below is kept in. The
    # override names all of it and wins over CODETRACER_HOME, which a suite
    # that points a spawned front end at a directory of its own sets as well;
    # CODETRACER_HOME relocates every per-user location; without either, the
    # XDG Base Directory rule (https://specifications.freedesktop.org/basedir-spec/latest/).
    withEnvironment([(NativeStateDirEnvVar, "/x/layout"),
                     (NativeCodetracerHomeEnvVar, "/x/ct-home"),
                     (NativeStateHomeEnvVar, "/x/state")]):
      ck nativeStateRoot() == "/x/layout"
      withEnvironment([(NativeStateDirEnvVar, "")]):
        ck nativeStateRoot() == "/x/ct-home" / "state"
        withEnvironment([(NativeCodetracerHomeEnvVar, "")]):
          ck nativeStateRoot() == "/x/state" / "codetracer"
          withEnvironment([(NativeStateHomeEnvVar, "")]):
            ck nativeStateRoot() ==
              getHomeDir() / ".local" / "state" / "codetracer"

  test "the chosen icons mode is the one read back at the next start, and an unknown one is refused by name":
    withStateDir(dir):
      let absent = loadIconsPreference()
      ck absent.status == iplAbsent and absent.message.len == 0
      # Each mode the user can choose survives a restart; `unicode` last, so
      # a load that drops the stored mode fails on the first three.
      for mode in [imNerd, imGraphics, imText, imUnicode]:
        ck saveIconsPreference(mode) == ""
        let back = loadIconsPreference()
        ck back.status == iplLoaded
        ck back.mode == mode
      ck readFile(dir / IconsPreferenceFileName) == "unicode\n"
      # A value that is no mode is refused by name, and the file is left alone.
      writeFile(dir / IconsPreferenceFileName, "sideways\n")
      let refused = loadIconsPreference()
      ck refused.status == iplRefused
      ck "'sideways'" in refused.message and dir in refused.message
      ck readFile(dir / IconsPreferenceFileName) == "sideways\n"

  test "a stored retired default runs as cua, is announced once, and is rewritten":
    withStateDir(dir):
      writeFile(dir / KeymapPreferenceFileName, "default\n")
      let first = loadKeymapPreference()
      ck first.status == kplMigrated
      ck first.model == bkCua
      ck first.message == RetiredDefaultNotice
      ck readFile(dir / KeymapPreferenceFileName) == "cua\n"
      # The next start reads the rewritten file and has nothing to say.
      let again = loadKeymapPreference()
      ck again.status == kplLoaded
      ck again.model == bkCua
      ck again.message.len == 0

  test "the --keymap flag holds for one session, above the stored base, and is never written":
    withStateDir(dir):
      let first = sessionKeymap("")
      ck first.model == bkCua and first.reason == "default"
      ck saveKeymapPreference(bkKakoune) == ""
      let stored = sessionKeymap("")
      ck stored.model == bkKakoune and stored.reason == "stored"
      let flagged = sessionKeymap("vim")
      ck flagged.model == bkVim
      ck flagged.reason == "flag"
      # The flag is this session's alone: the stored base is untouched.
      ck readFile(dir / KeymapPreferenceFileName) == "kakoune\n"
      ck sessionKeymap("").model == bkKakoune

  test "a terminal-scoped setting is remembered, and never written over a refused file":
    withStateDir(dir):
      let file = dir / "tui-preferences"
      ck saveScopedPreference(lpTerminal, "kitty*", lsGlyphs, "ascii") == ""
      let back = loadLayoutPreferences(lpTerminal)
      ck back.status == lpsLoaded
      ck back.settings.scoped == @[ScopedSettings(glob: "kitty*",
                                                  values: @[(lsGlyphs, "ascii")])]
      # A file the load refuses is the user's evidence: the save says why it
      # did not write, and leaves the file as it is.
      writeFile(file, "focus-highlight=purple\n")
      let failure = saveScopedPreference(lpTerminal, "kitty*", lsGlyphs, "basic")
      ck "purple" in failure and file in failure
      ck readFile(file) == "focus-highlight=purple\n"
      ck loadLayoutPreferences(lpTerminal).status == lpsRefused

  test "saving one table's column widths keeps every other table's":
    withStateDir(dir):
      ck loadColumnWidths().entries.len == 0
      ck saveColumnWidths("variables", [widthEntry("variables", "value", 30)]) == ""
      ck saveColumnWidths("event-log", [widthEntry("event-log", "#", 20)]) == ""
      let both = loadColumnWidths()
      ck both.message.len == 0
      ck both.entries == @[widthEntry("variables", "value", 30),
                           widthEntry("event-log", "#", 20)]
      ck readFile(dir / TableColumnsFileName) ==
        "variables.value=30\nevent-log.#=20\n"
      # Saving a table again replaces its widths and keeps the others'.
      ck saveColumnWidths("variables", [widthEntry("variables", "value", 41)]) == ""
      ck loadColumnWidths().entries == @[widthEntry("event-log", "#", 20),
                                         widthEntry("variables", "value", 41)]

  test "the event log's column order and hidden set are read back, and a malformed file is refused by name":
    withStateDir(dir):
      let defaults = defaultEventLogColumns()
      let absent = loadEventLogColumns()
      ck not absent.ok and absent.message.len == 0
      ck absent.c.order == defaults.order and absent.c.hidden == defaults.hidden
      var mine = defaultEventLogColumns()
      mine.order = @[elcOutput, elcKind, elcLocation, elcIndex, elcTick]
      mine.hidden = {elcTick}
      ck saveEventLogColumns(mine) == ""
      let back = loadEventLogColumns()
      ck back.ok
      ck back.c.order == mine.order
      ck back.c.hidden == mine.hidden
      writeFile(dir / EventLogColumnsFileName, "order:tick,sideways\n")
      let refused = loadEventLogColumns()
      ck not refused.ok
      ck refused.c.order == defaults.order and refused.c.hidden == defaults.hidden
      ck "sideways" in refused.message and dir in refused.message

  test "CODETRACER_KEYBINDINGS names the keymap file, and unset it is keybindings.json in the configuration directory":
    const keysVar = "CODETRACER_KEYBINDINGS"
    let had = existsEnv(keysVar)
    let previous = getEnv(keysVar)
    try:
      putEnv(keysVar, "/x/elsewhere/my-keys.json")
      ck keybindingsPath() == "/x/elsewhere/my-keys.json"
      delEnv(keysVar)
      ck keybindingsPath() == ctConfigDir() / "keybindings.json"
    finally:
      if had: putEnv(keysVar, previous) else: delEnv(keysVar)

  test "a created, rewritten or removed keybindings.json is noticed, and an untouched one is not":
    withStateDir(dir):
      let path = dir / "keybindings.json"
      let missing = readKeybindings(path)
      ck not missing.exists and not missing.changedSince
      writeFile(path, "[]\n")
      ck missing.changedSince
      let first = readKeybindings(path)
      ck first.exists and first.readError.len == 0
      ck not first.changedSince
      # A rewrite, with a modification time that cannot be the first one's.
      writeFile(path, "[ ]\n")
      setLastModificationTime(path, fromUnix(1_000_000_000))
      ck first.changedSince
      let second = readKeybindings(path)
      ck not second.changedSince
      removeFile(path)
      ck second.changedSince

  test "the old .cttui-keys is imported once, and an existing keybindings.json is never overwritten":
    withStateDir(dir):
      let old = dir / ".cttui-keys"
      let target = dir / "config" / "keybindings.json"
      writeFile(old, OldCttuiKeys)
      let said = importOldConfigsOnce(OldConfigs(cttuiKeys: @[old]), target)
      ck said.len == 1 and said[0].startsWith(".cttui-keys: 1 of 1 translated")
      ck readKeybindings(target).keymap.rows.len > 0
      # The user's own file, written after the import: the next start leaves
      # it, and the old file, alone.
      writeFile(target, "[]\n")
      ck importOldConfigsOnce(OldConfigs(cttuiKeys: @[old]), target).len == 0
      ck readFile(target) == "[]\n"
      ck readFile(old) == OldCttuiKeys

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
