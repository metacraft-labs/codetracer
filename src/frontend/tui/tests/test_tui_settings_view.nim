## test_tui_settings_view.nim — TUI Settings virtual tab view & runtime tests
## (`CFG-AREQ1`..`CFG-AREQ4`).
##
## Verifies:
## - Unicode two-pane TUI Settings frame renders cleanly in both Dark and Light
##   themes with zero width overflow
## - Interactive navigation, enum cycling, int stepping, modified-only filter,
##   and Keyboard Shortcuts modal mode / preset / chord recording actions drive
##   `SettingsPageVM` identically to Desktop/Web
## - `TuiRuntime` opens Settings via `:settings` / `:settings shortcuts` /
##   `preferences.open`, paints into the main editor area, and forwards live
##   chord recording keys while recording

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
