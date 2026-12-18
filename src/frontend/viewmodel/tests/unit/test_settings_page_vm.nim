## test_settings_page_vm.nim — Headless ViewModel verification suite for
## `CTFEAT-M6` (`CFG-AREQ1`..`CFG-AREQ4`):
## - Settings virtual file tab opening & singleton focus in `EditorVM`
## - 100% config-key coverage verified against `src/common/config.nim`
##   (plus negative control proving an unregistered key fails coverage)
## - Bidirectional comment-preserving TOML live sync & external reload
## - Non-destructive error banner on malformed external TOML
## - Legacy `.config.yaml` import
## - Interactive Keyboard Shortcuts: single & multi-chord recording, conflict
##   detection & jump-to-conflict, preset loading (CodeTracer, VS Code,
##   IntelliJ, Chorded, None), and instant live CUA/Vim/Kakoune/Emacs switching
## - Real disk persistence round-trip via `host/config_file.nim`
##
## Justification for minimal BackendService stub: `EditorVM` takes a
## `ReplayDataStore` whose constructor registers an event callback on a
## `BackendService`; tab lifecycle tests do not issue replay RPCs, so a no-op
## `BackendService` is provided while all config, TOML, keymap router, and
## filesystem persistence paths execute against real implementations and disk.

import std/[json, options, strutils, tables, unittest]

import isonim/core/[signals, computation, async_compat]
import isonim/viewmodel
import ../../backend/[backend_service, mock_backend]
import ../../store/replay_data_store
import ../../viewmodels/[editor_vm, settings_page_vm, word_wrap_setting,
                         editor_chrome_settings]
import ../../keymap/[context_keys, scope_path]

when not defined(js) and not defined(emscripten):
  import std/os
  import ../../host/config_file

const
  ConfigNimSource = staticRead("../../../../common/config.nim")
  ShippedYamlSource = staticRead("../../../../config/default_config.yaml")

proc extractConfigNimExportedKeys(src: string): seq[string] =
  ## Mechanical parser (the configuration spec's coverage rule):
  ## extracts every exported field of `ConfigObject` and nested `*Config*`
  ## objects from `src/common/config.nim`.
  var objs = initTable[string, seq[tuple[name, typ: string]]]()
  var current = ""
  for raw in src.splitLines():
    let stripped = raw.strip()
    if raw.startsWith("  ") and not raw.startsWith("    ") and "* = object" in raw:
      let name = raw[2 ..< raw.find('*')].strip()
      current = name
      objs[current] = @[]
      continue
    if raw.startsWith("  ") and not raw.startsWith("    ") and stripped.len > 0 and not stripped.startsWith("#"):
      current = ""
      continue
    if current.len == 0:
      continue
    if raw.startsWith("    ") and not raw.startsWith("      "):
      let star = raw.find('*')
      if star <= 4: continue
      let fname = raw[4 ..< star].strip()
      if fname.len == 0 or not fname[0].isAlphaAscii: continue
      let rest = raw[star + 1 .. ^1].strip()
      var typ = ""
      if rest.startsWith("{.defaultVal:"):
        let closePragma = rest.find(".}:")
        if closePragma >= 0:
          typ = rest[closePragma + 3 .. ^1].strip().splitWhitespace()[0]
        else:
          let afterVal = rest["{.defaultVal:".len .. ^1].strip()
          let paren = afterVal.find('(')
          if paren > 0:
            typ = afterVal[0 ..< paren].strip()
      elif rest.startsWith(":"):
        typ = rest[1 .. ^1].strip().splitWhitespace()[0]
      if typ.len > 0:
        objs[current].add (fname, typ)

  proc walk(typeName, prefix: string; outKeys: var seq[string]) =
    for item in objs.getOrDefault(typeName, @[]):
      let full = if prefix.len > 0: prefix & "." & item.name else: item.name
      if objs.hasKey(item.typ) and item.typ != "ConfigObject":
        walk(item.typ, full, outKeys)
      else:
        outKeys.add full

  result = @[]
  walk("ConfigObject", "", result)

suite "CTFEAT-M6: Settings virtual file tab, live TOML sync & Keyboard Shortcuts":

  test "CFG-AREQ1: invoking Settings opens a singleton virtual tab in EditorVM alongside code tabs":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    let ed = createEditorVM(store)
    defer: ed.dispose()

    # Source tabs live in their own index space (`activeTabIndex`); the
    # Settings page is a virtual page tab beside the Extensions page.
    ed.switchTab(1)
    check ed.activeTabIndex.val == 1
    check not ed.hasSettingsTabOpen()

    ed.openSettingsTab()
    check ed.hasSettingsTabOpen()
    check ed.isSettingsTabActive()
    check ed.virtualTabs.val.len == 1
    check ed.virtualTabs.val[0].uri == SettingsTabUri
    # Opening it does not move the source tabs' index.
    check ed.activeTabIndex.val == 1

    # Opening the Extensions page beside it, then Settings again, focuses
    # the SAME Settings tab (singleton).
    ed.openVirtualTab("ct://extensions", "Extensions", "extensions")
    check not ed.isSettingsTabActive()
    ed.openSettingsTab()
    check ed.virtualTabs.val.len == 2
    check ed.isSettingsTabActive()

    # switchTab / closeTab keep their source-tab meaning while Settings is
    # open (the callers pass source-tab indices).
    ed.switchTab(3)
    check ed.activeTabIndex.val == 3
    ed.closeTab(3)
    check ed.activeTabIndex.val == 0
    check ed.hasSettingsTabOpen()

    # Closing the Settings tab leaves the Extensions page and the source tabs.
    ed.closeSettingsTab()
    check not ed.hasSettingsTabOpen()
    check ed.virtualTabs.val.len == 1

  test "CFG-AREQ2: 100% of config.nim keys are covered in SettingsPageVM (with negative control)":
    let configKeys = extractConfigNimExportedKeys(ConfigNimSource)
    check configKeys.len >= 70 # vacuity guard: real config.nim has 80+ exported keys
    let vmKeys = registeredSettingKeys()
    var missing: seq[string] = @[]
    for k in configKeys:
      if k notin vmKeys and k notin DerivedConfigKeys:
        missing.add k
    if missing.len > 0:
      echo "Unregistered config.nim keys: ", missing.join(", ")
    check missing.len == 0

    # Negative control: adding an unregistered key to config.nim MUST fail coverage
    let planted = ConfigNimSource.replace(
      "    layoutRenderer* {.defaultVal: \"goldenlayout\".}:      string",
      "    layoutRenderer* {.defaultVal: \"goldenlayout\".}:      string\n    unregisteredSecretKnob* {.defaultVal: false.}: bool")
    let plantedKeys = extractConfigNimExportedKeys(planted)
    check "unregisteredSecretKnob" in plantedKeys
    check "unregisteredSecretKnob" notin vmKeys

  test "CFG-AREQ2: typed UI edits preserve TOML comments, validate bounds, and update runtime signals immediately":
    let initial = """# Personal CodeTracer settings
theme = "default_dark" # dark mode comment

[editor]
# Wrap setting
wordWrap = "off" # inline wrap note
wordWrapColumn = 80
tabSize = 4
insertSpaces = true

[editor.gutter]
style = "rail"

[agentHarbor]
agentArgs = []
"""
    let vm = createSettingsPageVM(initialToml = initial)
    defer: vm.dispose()

    var runtimeEvents: seq[string] = @[]
    vm.onRuntimeSettingChanged = proc(k: string; v: TomlValue) =
      runtimeEvents.add k & "=" & formatTomlValue(v)

    # Round-trip across 5 distinct types: enum, int, bool, string, string-list
    check vm.setStringSetting("theme", "default_white")
    check vm.setIntSetting("editor.wordWrapColumn", 104)
    check vm.setBoolSetting("editor.insertSpaces", false)
    check vm.setStringSetting("editor.gutter.style", "ide-full")
    check vm.setStringSetting("defaultBuild", "nimble build")
    check vm.setStringListSetting("agentHarbor.agentArgs", ["--model", "opus"])

    check vm.modifiedCount.val >= 6
    check runtimeEvents.len == 6
    check "theme=\"default_white\"" in runtimeEvents

    # Comment preservation check
    let written = vm.tomlText.val
    check "# Personal CodeTracer settings" in written
    check "theme = \"default_white\" # dark mode comment" in written
    check "# Wrap setting" in written
    check "wordWrap = \"off\" # inline wrap note" in written
    check "wordWrapColumn = 104" in written
    check "insertSpaces = false" in written
    check "style = \"ide-full\"" in written

    # Runtime derived signals reflect changes immediately
    check vm.currentWordWrapSetting().column == 104
    check vm.currentEditorChromeSettings().gutter.style == gsIdeFull

    # Validation rejects out-of-range int & unknown enum without mutating TOML
    let revBefore = vm.configRevision.val
    check not vm.setIntSetting("editor.tabSize", 99)
    check vm.validationErrors.val.hasKey("editor.tabSize")
    check not vm.setStringSetting("editor.gutter.style", "bogus-style")
    check vm.configRevision.val == revBefore

    # Reset single setting & reset all
    check vm.resetSetting("theme")
    check vm.getSettingValue("theme").asString() == "default_dark"
    vm.resetAllSettings()
    check vm.modifiedCount.val == 0
    check vm.getSettingValue("editor.wordWrapColumn").asInt() == 80

  test "CFG-AREQ2: external TOML edits live-reload cleanly and malformed TOML surfaces non-destructive error":
    let vm = createSettingsPageVM()
    defer: vm.dispose()

    vm.selectCategory(scEditorChrome)
    vm.setSearchQuery("gutter")

    var reloadedCount = 0
    vm.onRuntimeReload = proc(vals: Table[string, TomlValue]) =
      inc reloadedCount

    let externalValid = updateTomlKey(ShippedDefaultToml, "editor.gutter.style", tomlStr("compact"))
    check vm.reloadFromExternalToml(externalValid)
    check reloadedCount == 1
    check vm.tomlParseError.val == ""
    check vm.getSettingValue("editor.gutter.style").asString() == "compact"
    # UI navigation/search preserved across external reload
    check vm.activeCategory.val == scEditorChrome
    check vm.searchQuery.val == "gutter"

    # Malformed external edit is non-destructive
    let malformed = "[editor\nwordWrap = \"unterminated\n"
    check not vm.reloadFromExternalToml(malformed)
    check vm.tomlParseError.val.len > 0
    check "line 1" in vm.tomlParseError.val
    # Previous valid state stays active!
    check vm.getSettingValue("editor.gutter.style").asString() == "compact"

    # Legacy .config.yaml import works cleanly
    check vm.importLegacyYaml(ShippedYamlSource)
    check vm.tomlParseError.val == ""
    check vm.getSettingValue("theme").asString() == "default_dark"

  test "CFG-AREQ3: interactive chord recording, conflict detection, presets & instant CUA/Vim/Kakoune/Emacs switching":
    let vm = createSettingsPageVM()
    defer: vm.dispose()

    let debugFacts = SessionFacts(product: pmDebug, replayLoaded: true)
    let globalPath: ScopePath = @[ScopeElement(kind: ekWindow, id: "window")]

    # 1. Default CUA stepping chord
    check vm.baseKeymap.val == bkCua
    check vm.resolvedChordFor("debugger.step-over", debugFacts, globalPath) == "F10"

    # 2. Switch presets: VS Code, IntelliJ, Chorded, None, CodeTracer
    check vm.applyKeymapPreset("vscode")
    check vm.activePreset.val == "vscode"
    check vm.resolvedChordFor("debugger.step-out", debugFacts, globalPath) == "Shift+F11"

    check vm.applyKeymapPreset("intellij")
    check vm.activePreset.val == "intellij"
    check vm.resolvedChordFor("debugger.continue", debugFacts, globalPath) == "F9"
    check vm.resolvedChordFor("debugger.step-over", debugFacts, globalPath) == "F8"
    check vm.resolvedChordFor("debugger.step-into", debugFacts, globalPath) == "F7"

    check vm.applyKeymapPreset("chorded")
    check vm.resolvedChordFor("debugger.step-over", debugFacts, globalPath) == "Ctrl+Alt+O"

    check vm.applyKeymapPreset("none")
    check vm.resolvedChordFor("debugger.step-over", debugFacts, globalPath) == ""

    check vm.applyKeymapPreset("codetracer")
    check vm.resolvedChordFor("debugger.step-over", debugFacts, globalPath) == "F10"

    # 3. Interactive chord recording + conflict detection
    var kbSavedCount = 0
    vm.onKeybindingsChanged = proc(jsonText, presetId, baseText: string;
                                   baseExists: bool): string =
      inc kbSavedCount
      ""

    vm.startRecordingShortcut("debugger.step-over")
    # Bare modifier keys are ignored without committing
    check vm.feedRecordedKey("Shift")
    check vm.recordedChords.val.len == 0
    # Recording F11 (which is already bound to debugger.step-into!) detects live conflict
    check vm.feedRecordedKey("F11")
    check vm.recordedChords.val == @["F11"]
    check vm.recordingConflicts.val.len > 0
    var foundStepIntoConflict = false
    for c in vm.recordingConflicts.val:
      if c.operation == "debugger.step-into":
        foundStepIntoConflict = true
    check foundStepIntoConflict

    # Jump-to-conflict focuses the colliding operation
    vm.jumpToConflict("debugger.step-into")
    check vm.activeCategory.val == scKeyboardShortcuts
    check vm.highlightedOperation.val == "debugger.step-into"
    check vm.searchQuery.val == "debugger.step-into"

    # Escape cancels recording cleanly
    check vm.feedRecordedKey("Escape")
    check vm.recordingOperation.val == ""
    check vm.recordedChords.val.len == 0

    # Record a clean custom chord (Ctrl+Alt+J) and commit
    vm.startRecordingShortcut("debugger.step-over")
    check vm.feedRecordedKey("Ctrl+Alt+J")
    let revBefore = vm.keymapRevision.val
    check vm.commitRecordedShortcut()
    check vm.keymapRevision.val > revBefore
    check kbSavedCount == 1
    check vm.resolvedChordFor("debugger.step-over", debugFacts, globalPath) == "Ctrl+Alt+J"

    # Reset restores default
    vm.resetShortcut("debugger.step-over")
    check vm.resolvedChordFor("debugger.step-over", debugFacts, globalPath) == "F10"

    # 4. Instant live switching across all 4 modal/base keymap modes
    var modesSeen: seq[BaseKeymap] = @[]
    vm.onKeymapModeChanged = proc(m: BaseKeymap) =
      modesSeen.add m

    for mode in [bkVim, bkKakoune, bkEmacs, bkCua]:
      let r0 = vm.keymapRevision.val
      vm.selectBaseKeymap(mode)
      check vm.baseKeymap.val == mode
      check vm.router.base == mode
      check vm.keymapRevision.val > r0
    check modesSeen == @[bkVim, bkKakoune, bkEmacs, bkCua]

  when not defined(js) and not defined(emscripten):
    test "CFG-AREQ2: end-to-end live disk round-trip through host/config_file":
      let tmp = getTempDir() / ("ct-settings-vm-e2e-" & $getCurrentProcessId())
      createDir(tmp)
      defer: removeDir(tmp)

      let tomlPath = tmp / "config.toml"
      writeFile(tomlPath, "# Keep me\ntheme = \"default_dark\"\n\n[editor]\ntabSize = 4\n")
      var watch = loadOrInitConfigFile(tomlPath)
      let vm = createSettingsPageVM(initialToml = watch.lastText, configPath = tomlPath)
      defer: vm.dispose()

      vm.onConfigWrite = proc(key: string; val: TomlValue; fullToml: string): string =
        watch.writeTomlConfigKey(key, val).error

      check vm.setIntSetting("editor.tabSize", 2)
      let diskText = readFile(tomlPath)
      check "# Keep me" in diskText
      check "tabSize = 2" in diskText

      # External edit on disk reloads into VM
      writeFile(tomlPath, diskText.replace("default_dark", "default_white"))
      check watch.hasExternalChange()
      let rel = watch.reloadConfigFile()
      check rel.changed
      check vm.reloadFromExternalToml(rel.text)
      check vm.getSettingValue("theme").asString() == "default_white"

const ExistingUserKeybindings = """// my own bindings — keep this comment
[
  // build with F7
  { "key": "F7", "command": "build.run" },
  { "key": "Ctrl+Shift+T", "command": "debugger.step-over", "when": "editorTextFocus" },
  /* a block comment between rows */
  { "key": "Ctrl+Alt+P", "command": "palette.open" }, // trailing note
]
"""

suite "CTFEAT-M6 rework: keybindings.json edits keep the user's file":

  test "the first shortcut recorded edits ONE row of a non-empty file":
    let vm = createSettingsPageVM(initialKeybindingsJson = ExistingUserKeybindings)
    defer: vm.dispose()
    var saved = ""
    var savedBase = ""
    vm.onKeybindingsChanged = proc(jsonText, presetId, baseText: string;
                                   baseExists: bool): string =
      saved = jsonText
      savedBase = baseText
      ""
    vm.startRecordingShortcut("debugger.step-over")
    check vm.feedRecordedKey("Ctrl+Alt+J")
    check vm.commitRecordedShortcut()
    # The edit started from the user's file, not from an empty one.
    check savedBase == ExistingUserKeybindings
    # Every comment and every other row survives, byte for byte.
    check "// my own bindings — keep this comment" in saved
    check "// build with F7" in saved
    check "{ \"key\": \"F7\", \"command\": \"build.run\" }" in saved
    check "/* a block comment between rows */" in saved
    check "{ \"key\": \"Ctrl+Alt+P\", \"command\": \"palette.open\" }, // trailing note" in saved
    # The `when`-scoped variant for the same operation is another scope: kept.
    check "\"Ctrl+Shift+T\"" in saved
    check "\"ctrl+alt+j\"" in saved.toLowerAscii()
    check "{ \"key\": \"Ctrl+Alt+P\", \"command\": \"palette.open\" }, // trailing note\n" in saved
    # It still parses, with one row more than the user's file and no new error.
    let before = parseUserKeymap(ExistingUserKeybindings)
    check parseUserKeymap(saved).errors.len == before.errors.len
    check parseUserKeymap(saved).total == before.total + 1
    # Negative control: the same edit from an EMPTY base has one row only, so
    # the four above are the user's rows being kept, not a coincidence.
    check parseUserKeymap(upsertKeybindingRow("", "debugger.step-over",
                                              "Ctrl+Alt+J").text).rows.len == 1

  test "resetting a shortcut removes only that operation's rows":
    let edit = removeKeybindingRows(ExistingUserKeybindings, "palette.open",
                                    anyScope = true)
    check edit.ok
    check "palette.open" notin edit.text
    check "// build with F7" in edit.text
    check "/* a block comment between rows */" in edit.text
    check parseUserKeymap(edit.text).total ==
      parseUserKeymap(ExistingUserKeybindings).total - 1
    # Removing the last row of a file with no trailing comma leaves valid JSONC.
    let lastOnly = "[\n  { \"key\": \"F7\", \"command\": \"build.run\" },\n  { \"key\": \"F8\", \"command\": \"x.y\" }\n]\n"
    let e2 = removeKeybindingRows(lastOnly, "x.y", anyScope = true)
    check e2.ok
    check e2.text == "[\n  { \"key\": \"F7\", \"command\": \"build.run\" }\n]\n"
    check parseUserKeymap(e2.text).rows.len == 1

  test "an unparsable keybindings.json is refused, never wiped":
    let broken = "[\n  { \"key\": \"F7\", \"command\": \"build.run\" \n"
    let vm = createSettingsPageVM(initialKeybindingsJson = broken)
    defer: vm.dispose()
    var calls = 0
    vm.onKeybindingsChanged = proc(jsonText, presetId, baseText: string;
                                   baseExists: bool): string =
      inc calls
      ""
    vm.startRecordingShortcut("debugger.step-over")
    check vm.feedRecordedKey("Ctrl+Alt+J")
    check not vm.commitRecordedShortcut()
    check not vm.applyKeymapPreset("vscode")
    check not vm.resetShortcut("build.run")
    check not vm.unbindShortcut("build.run")
    check calls == 0
    check vm.keybindingsJsonText.val == broken
    check "does not parse" in vm.writeError.val

  when not defined(js) and not defined(emscripten):
    test "an external edit since load is the base of the next edit, never overwritten":
      let tmp = getTempDir() / ("ct-settings-kb-" & $getCurrentProcessId())
      createDir(tmp)
      defer: removeDir(tmp)
      let path = tmp / "keybindings.json"
      writeFile(path, ExistingUserKeybindings)
      let vm = createSettingsPageVM(initialKeybindingsJson = readFile(path))
      defer: vm.dispose()
      vm.onKeybindingsRefresh = proc(): tuple[ok, exists: bool; text: string] =
        readKeybindingsForEdit(path)
      vm.onKeybindingsChanged = proc(jsonText, presetId, baseText: string;
                                     baseExists: bool): string =
        writeKeybindingsEdit(path, jsonText, baseText, baseExists)
      # Edited by hand while the page is open.
      writeFile(path, ExistingUserKeybindings.replace("\"F7\"", "\"F6\""))
      vm.startRecordingShortcut("debugger.continue")
      check vm.feedRecordedKey("Ctrl+Alt+C")
      check vm.commitRecordedShortcut()
      let disk = readFile(path)
      check "\"F6\"" in disk            # the hand edit survived
      check "\"ctrl+alt+c\"" in disk.toLowerAscii()  # and the page's edit too
      check vm.writeError.val == ""
      # A write racing an external edit (the host's conditional write) is
      # refused and reported, and the disk keeps the external edit.
      let stale = vm.keybindingsJsonText.val
      writeFile(path, "[]\n")
      check writeKeybindingsEdit(path, stale & " ", stale, true).len > 0
      check readFile(path) == "[]\n"

    test "a write that fails is rolled back and shown, never shown as saved":
      let tmp = getTempDir() / ("ct-settings-ro-" & $getCurrentProcessId())
      createDir(tmp)
      defer:
        setFilePermissions(tmp, {fpUserRead, fpUserWrite, fpUserExec})
        removeDir(tmp)
      let tomlPath = tmp / "config.toml"
      writeFile(tomlPath, "theme = \"default_dark\"\n")
      var watch = loadOrInitConfigFile(tomlPath)
      let vm = createSettingsPageVM(initialToml = watch.lastText, configPath = tomlPath)
      defer: vm.dispose()
      var runtime: seq[string] = @[]
      vm.onRuntimeSettingChanged = proc(k: string; v: TomlValue) = runtime.add k
      vm.onConfigWrite = proc(key: string; val: TomlValue; fullToml: string): string =
        watch.writeTomlConfigKey(key, val).error
      # A real read-only file in a read-only directory: the write cannot land.
      setFilePermissions(tomlPath, {fpUserRead})
      setFilePermissions(tmp, {fpUserRead, fpUserExec})
      check not vm.setStringSetting("theme", "default_white")
      check vm.getSettingValue("theme").asString() == "default_dark"
      check "default_white" notin vm.tomlText.val
      check vm.writeError.val.startsWith("Not saved: theme")
      check runtime.len == 0
      check readFile(tomlPath) == "theme = \"default_dark\"\n"
      # Writable again: the next save succeeds and clears the error.
      setFilePermissions(tmp, {fpUserRead, fpUserWrite, fpUserExec})
      setFilePermissions(tomlPath, {fpUserRead, fpUserWrite})
      check vm.setStringSetting("theme", "default_white")
      check vm.writeError.val == ""
      check runtime == @["theme"]
      check "default_white" in readFile(tomlPath)

suite "CTFEAT-M6 rework: values, secrets, keymap and Reset All":

  test "a secret is masked in every item a view renders":
    let vm = createSettingsPageVM(initialToml =
      "[agentHarbor]\napiKey = \"sk-very-secret-123\"\n")
    defer: vm.dispose()
    vm.selectCategory(scAgentSharing)
    var seen = false
    for item in vm.visibleItems.val:
      if item.descriptor.key == "agentHarbor.apiKey":
        seen = true
        check item.displayValue == MaskedSecret
        check "sk-very" notin item.displayValue
      else:
        check "sk-very" notin item.displayValue
    check seen
    # Negative control: a non-secret string is shown as written.
    check displayValueOf(descriptorByKey("agentHarbor.baseUrl").desc,
                         tomlStr("https://h")) == "https://h"

  test "invalid values on load and reload are listed and not taken":
    let vm = createSettingsPageVM(initialToml =
      "theme = \"no_such_theme\"\n[editor]\ntabSize = 99\nwordWrap = true\n")
    defer: vm.dispose()
    check vm.configProblems.val.len == 3
    check vm.getSettingValue("theme").asString() == "default_dark"
    check vm.getSettingValue("editor.tabSize").asInt() == 4
    check vm.reloadFromExternalToml("[editor]\ntabSize = 8\n")
    check vm.configProblems.val.len == 0
    check vm.getSettingValue("editor.tabSize").asInt() == 8

  test "the stored keymap is config.toml's, from the first frame":
    let vm = createSettingsPageVM(initialToml = "keymap = \"vim\"\n",
                                  initialBase = bkCua)
    defer: vm.dispose()
    check vm.baseKeymap.val == bkVim
    check vm.router.base == bkVim

  test "Reset All is one key write per changed setting, never a whole file":
    let vm = createSettingsPageVM(initialToml =
      "# mine\ntheme = \"default_white\"\nunknownKey = 1\n[editor]\ntabSize = 2\n")
    defer: vm.dispose()
    var keys: seq[string] = @[]
    vm.onConfigWrite = proc(key: string; val: TomlValue; fullToml: string): string =
      keys.add key
      ""
    check vm.resetAllSettings() == 0
    check keys.len == 2
    check "theme" in keys and "editor.tabSize" in keys
    check "" notin keys
    check "# mine" in vm.tomlText.val and "unknownKey = 1" in vm.tomlText.val

  test "apply modes come from the host":
    let vm = createSettingsPageVM()
    defer: vm.dispose()
    vm.setApplyModes(["theme"], ["editor.matchBrackets"])
    check vm.applyModeOf("theme") == samLive
    check vm.applyModeOf("editor.matchBrackets") == samUnsupported
    check vm.applyModeOf("window.width") == samRestart
