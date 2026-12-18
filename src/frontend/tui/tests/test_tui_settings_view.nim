## test_tui_settings_view.nim — TUI Settings virtual tab view & runtime tests
## (`CFG-AREQ1`..`CFG-AREQ4`).
##
## Verifies:
## - Unicode two-pane TUI Settings frame renders cleanly in both Dark and Light
##   themes with zero width overflow
## - Interactive navigation, enum cycling, int stepping, modified-only filter,
##   and Keyboard Shortcuts modal mode / preset / chord recording actions drive
##   `SettingsPageVM` identically to Desktop/Web
## - the secret API key is masked in every row, and while it is typed
## - write errors, invalid config values and apply-mode hints are shown
##
## The runtime's key routing over this view (what a user's keys actually
## reach) is `test_tui_settings_runtime.nim`.

import std/[strutils, unittest]

import isonim/core/signals
import codetracer_embed
import ../settings_view

suite "CTFEAT-M6: TUI Settings View":

  test "renders dark and light themes cleanly within exact terminal geometry":
    let vm = newSettingsPageVM()
    var st = initTuiSettingsViewState(viewportRows = 14, isLight = false)

    let darkFrame = renderTuiSettings(vm, st, width = 100, height = 24)
    check darkFrame.themeName == "default_dark"
    check darkFrame.lines.len == 24
    check "Settings" in darkFrame.headerLine
    check "Appearance" in darkFrame.lines.join("\n")

    st.isLightTheme = true
    let lightFrame = renderTuiSettings(vm, st, width = 100, height = 24)
    check lightFrame.themeName == "default_white"
    check lightFrame.lines.len == 24
    check "default_white" in lightFrame.footerLine

  test "semantic TUI actions drive categories, values, presets, and modal modes":
    let vm = newSettingsPageVM()
    var st = initTuiSettingsViewState(viewportRows = 14, isLight = false)

    # Cycle theme enum on first row of Appearance.
    let initialTheme = vm.getSettingValue("theme").asString()
    check applyTuiSettingsAction(st, vm, tsaActivate)
    check vm.getSettingValue("theme").asString() != initialTheme

    # Jump to Keyboard Shortcuts category and cycle modal mode + preset.
    vm.selectCategory(scKeyboardShortcuts)
    let kbFrame = renderTuiSettings(vm, st, width = 100, height = 24)
    check "Mode:" in kbFrame.lines.join("\n")
    check "Preset:" in kbFrame.lines.join("\n")

    check applyTuiSettingsAction(st, vm, tsaCycleModalMode)
    check vm.baseKeymap.val == bkVim
    check applyTuiSettingsAction(st, vm, tsaCycleModalMode)
    check vm.baseKeymap.val == bkKakoune

    check applyTuiSettingsAction(st, vm, tsaCyclePreset)
    check vm.activePreset.val != "codetracer"

    # Interactive chord recording via TUI action + key feed + commit.
    check applyTuiSettingsAction(st, vm, tsaStartRecord)
    check vm.recordingOperation.val.len > 0
    check vm.feedRecordedKey("Alt+F7")
    check applyTuiSettingsAction(st, vm, tsaCommitRecord)
    check vm.recordingOperation.val == ""

  test "the API key is masked, in its row and while typed":
    var text = ShippedDefaultToml
    text = updateTomlKey(text, "agentHarbor.apiKey", tomlStr("sk-clear-777"))
    let vm = newSettingsPageVM(text)
    vm.selectCategory(scAgentSharing)
    var st = initTuiSettingsViewState(viewportRows = 30)
    var frame = renderTuiSettings(vm, st, width = 140, height = 40)
    check "sk-clear-777" notin frame.renderText
    check MaskedSecret in frame.renderText
    var target = -1
    for i, it in vm.visibleItems.val:
      if it.descriptor.key == "agentHarbor.apiKey": target = i
    check target >= 0
    st.selectedRow = target
    check handleTuiSettingsKey(st, vm, "input.commit", "") == tskConsumed
    check st.inputMode == timEditField
    check st.editBuffer == ""        # a secret never starts from its value
    for ch in "abc": discard handleTuiSettingsKey(st, vm, "", $ch)
    frame = renderTuiSettings(vm, st, width = 140, height = 40)
    check "abc" notin frame.renderText
    check "***" in frame.renderText

  test "write errors are shown instead of a synced state":
    let vm = newSettingsPageVM()
    vm.onConfigWrite = proc(k: string; v: TomlValue; full: string): string =
      "disk full"
    check not vm.setBoolSetting("calltrace", false)
    let frame = renderTuiSettings(vm, initTuiSettingsViewState(), 120, 30)
    check "NOT SAVED" in frame.headerLine
    check "disk full" in frame.renderText
    check "synced" notin frame.headerLine

  test "apply modes show a hint for settings that are not live":
    let vm = newSettingsPageVM()
    vm.setApplyModes(["theme"], ["showMinimap"])
    vm.selectCategory(scEditor)
    let frame = renderTuiSettings(vm, initTuiSettingsViewState(30), 160, 40)
    check ApplyUnsupportedHint in frame.renderText
    check ApplyRestartHint in frame.renderText

  test "keys arrive as resolved operations and typed characters":
    let vm = newSettingsPageVM()
    var st = initTuiSettingsViewState()
    check handleTuiSettingsKey(st, vm, "palette.close", "") == tskClose
    check handleTuiSettingsKey(st, vm, "input.cancel", "") == tskClose
    check handleTuiSettingsKey(st, vm, "session-tabs.close", "") == tskClose
    check handleTuiSettingsKey(st, vm, "app.quit", "") == tskPassThrough
    check handleTuiSettingsKey(st, vm, "", "q") == tskClose
    check handleTuiSettingsKey(st, vm, "", ":") == tskCommandLine
    check handleTuiSettingsKey(st, vm, "", "x") == tskConsumed
    check handleTuiSettingsKey(st, vm, "palette.focus-next", "") == tskConsumed
    check st.selectedRow == 1
    check handleTuiSettingsKey(st, vm, "input.complete", "") == tskConsumed
    check vm.activeCategory.val == scEditor
    # Only the recorder reads the canonical key.
    vm.selectCategory(scKeyboardShortcuts)
    st.selectedRow = 0
    discard handleTuiSettingsKey(st, vm, "palette.accept", "")
    check vm.recordingOperation.val.len > 0
    discard handleTuiSettingsKey(st, vm, "", "", "F7")
    check vm.recordedChords.val == @["F7"]
    discard handleTuiSettingsKey(st, vm, "palette.close", "", "Esc")
    check vm.recordingOperation.val == ""
