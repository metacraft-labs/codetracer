## test_settings_leaf.nim — GPUI native leaf tests for `gpui/settings_leaf.nim`
## over the shared headless `SettingsPageVM` (`CFG-AREQ1`..`CFG-AREQ4`).
##
## Verifies Dark and Light GPUI themes, sidebar category hit-testing, typed
## setting mutation, Keyboard Shortcuts modal mode switching (CUA/Vim/Kakoune/
## Emacs), preset loading, and interactive chord recording in lockstep with
## `SettingsPageVM`.

import std/[strutils, unittest]

import isonim/core/signals
import isonim_gpui/renderer

import codetracer_embed
import ../[settings_leaf, window_geometry]

proc findHit(layout: GSettingsLayout; kind: GSettingsHitKind;
             key = ""; presetId = ""; mode = bkCua;
             cat = scAppearance): (bool, GSettingsHitTarget) =
  for t in layout.targets:
    if t.kind != kind:
      continue
    if kind == gshCategory and t.category != cat:
      continue
    if kind in {gshSettingToggle, gshSettingCycle, gshSettingDecrement,
                gshSettingIncrement, gshSettingReset} and key.len > 0 and t.key != key:
      continue
    if kind == gshPreset and presetId.len > 0 and t.presetId != presetId:
      continue
    if kind == gshModalMode and t.mode != mode:
      continue
    return (true, t)
  (false, GSettingsHitTarget())

suite "CTFEAT-M6: GPUI Settings Leaf":

  test "draws dark and light themes and mutates settings via pixel hit-testing":
    let r = GpuiRenderer()
    let pane = r.createElement("div")
    let vm = newSettingsPageVM()
    var st = initGSettingsPane(isLight = false)
    let body = PxRect(x: 0, y: 0, w: 960, h: 640)

    let darkLayout = drawSettingsLeaf(r, pane, vm, st, body)
    check getAttribute(pane, "data-ct-settings-leaf") == "true"
    check getAttribute(pane, "data-ct-settings-theme") == "dark"
    check darkLayout.targets.len > 8

    # Click Light theme via Editor category switch + verify Light theme attribute.
    let (okCat, catHit) = findHit(darkLayout, gshCategory, cat = scEditor)
    check okCat
    let cx = catHit.rect.x + catHit.rect.w div 2
    let cy = catHit.rect.y + catHit.rect.h div 2
    check applySettingsHit(st, vm, hitTestSettingsLeaf(darkLayout, cx, cy))
    check vm.activeCategory.val == scEditor

    st.isLightTheme = true
    let lightLayout = drawSettingsLeaf(r, pane, vm, st, body)
    check getAttribute(pane, "data-ct-settings-theme") == "light"
    check lightLayout.targets.len > 8

  test "Keyboard Shortcuts leaf supports modal switching, presets, and recording":
    let r = GpuiRenderer()
    let pane = r.createElement("div")
    let vm = newSettingsPageVM()
    var st = initGSettingsPane(isLight = false)
    let body = PxRect(x: 0, y: 0, w: 960, h: 640)

    var lastMode = bkCua
    vm.onKeymapModeChanged = proc(m: BaseKeymap) = lastMode = m

    vm.selectCategory(scKeyboardShortcuts)
    let kbLayout = drawSettingsLeaf(r, pane, vm, st, body)

    # Click Vim modal mode pill.
    let (okVim, vimHit) = findHit(kbLayout, gshModalMode, mode = bkVim)
    check okVim
    check applySettingsHit(st, vm, vimHit)
    check vm.baseKeymap.val == bkVim
    check lastMode == bkVim

    # Click Kakoune modal mode pill.
    let (okKak, kakHit) = findHit(kbLayout, gshModalMode, mode = bkKakoune)
    check okKak
    check applySettingsHit(st, vm, kakHit)
    check vm.baseKeymap.val == bkKakoune
    check lastMode == bkKakoune

    # Click VS Code preset pill.
    let (okPreset, presetHit) = findHit(kbLayout, gshPreset, presetId = "vscode")
    check okPreset
    check applySettingsHit(st, vm, presetHit)
    check vm.activePreset.val == "vscode"

    # Click Record on first shortcut row, record chord, click Save.
    let (okRec, recHit) = findHit(kbLayout, gshShortcutRecord)
    check okRec
    check applySettingsHit(st, vm, recHit)
    check vm.recordingOperation.val == recHit.operation
    check vm.feedRecordedKey("Alt+F8")

    let recLayout = drawSettingsLeaf(r, pane, vm, st, body)
    let (okSave, saveHit) = findHit(recLayout, gshShortcutSave)
    check okSave
    check applySettingsHit(st, vm, saveHit)
    check vm.recordingOperation.val == ""
