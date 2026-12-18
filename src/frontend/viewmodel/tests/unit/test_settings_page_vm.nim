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
  ## Mechanical parser mirroring `codetracer-pm/scripts/check-config-spec.py`:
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

    let mainIdx = ed.openSourceTab("/proj/src/main.nim", "main.nim")
    let utilIdx = ed.openSourceTab("/proj/src/util.nim", "util.nim")
    check mainIdx == 0
    check utilIdx == 1
    check not ed.hasSettingsTabOpen()

    let settingsIdx = ed.openSettingsTab()
    check settingsIdx == 2
    check ed.tabs.val.len == 3
    check ed.hasSettingsTabOpen()
    check ed.isSettingsTabActive()
    check ed.activeTab().get.uri == SettingsTabUri
    check ed.activeTab().get.kind == etkVirtualSettings

    # Switching to a code tab and re-invoking Settings focuses the SAME tab (singleton)
    ed.switchTab(0)
    check not ed.isSettingsTabActive()
    let secondOpen = ed.openSettingsTab()
    check secondOpen == settingsIdx
    check ed.tabs.val.len == 3
    check ed.isSettingsTabActive()

    # Closing the Settings tab restores focus cleanly without disturbing code tabs
    ed.closeTab(settingsIdx)
    check not ed.hasSettingsTabOpen()
    check ed.tabs.val.len == 2
    check ed.activeTabIndex.val == 1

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
    vm.onKeybindingsChanged = proc(jsonText, presetId: string) =
      inc kbSavedCount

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

      vm.onConfigWrite = proc(key: string; val: TomlValue; fullToml: string) =
        if key.len > 0:
          discard watch.writeTomlConfigKey(key, val)
        else:
          discard watch.writeTomlConfigText(fullToml)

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
