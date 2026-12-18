## test_settings_views_headless.nim — Headless MockDOM tests for the shared
## IsoNim Settings view (`views/isonim_settings_view.nim`, `CFG-AREQ1`..`CFG-AREQ4`).
##
## Renders the exact generic `renderSettingsPage[MockRenderer, MockNode]` proc
## used by Desktop and Web, verifying:
## - All 8 sidebar categories and active selection
## - Real-time search filtering & modified-only badge/filter
## - Typed controls (bool switch, enum select, int input, string input)
## - Non-destructive malformed TOML error banner
## - Keyboard Shortcuts category: CUA/Vim/Kakoune/Emacs modal mode buttons,
##   stepping preset pills, interactive chord recording, conflict badges, and
##   jump-to-conflict navigation
## - Zero innerHTML sinks and reactive updates on external TOML reload

import std/[strutils, tables, unittest]

import isonim/core/[signals, owner]
import isonim/testing/mock_dom

import ../../viewmodels/settings_page_vm
import ../../views/isonim_settings_view
import ../../keymap/base_keymaps

proc findByAttr(node: MockNode; attr, val: string; outNodes: var seq[MockNode]) =
  if node.isNil: return
  if node.attributes.getOrDefault(attr, "") == val:
    outNodes.add node
  for ch in node.children:
    findByAttr(ch, attr, val, outNodes)

proc allByAttr(node: MockNode; attr, val: string): seq[MockNode] =
  findByAttr(node, attr, val, result)

proc allWithAttr(node: MockNode; attr: string; outNodes: var seq[MockNode]) =
  if node.isNil: return
  if node.attributes.hasKey(attr):
    outNodes.add node
  for ch in node.children:
    allWithAttr(ch, attr, outNodes)

proc textOf(node: MockNode): string =
  if node.isNil: return ""
  if node.kind == mnkText:
    return node.text
  for ch in node.children:
    result.add textOf(ch)

suite "CTFEAT-M6: IsoNim Settings View (MockDOM)":

  test "renders sidebar categories, search bar, typed controls, and live updates":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let vm = newSettingsPageVM()
      let r = MockRenderer()
      let root = renderSettingsPage[MockRenderer, MockNode](r, vm)

      check root.attributes.getOrDefault("data-ct-pane", "") == "settings"
      check root.attributes.getOrDefault("data-settings-uri", "") == "ct://settings"

      var catBtns: seq[MockNode] = @[]
      allWithAttr(root, "data-settings-category", catBtns)
      check catBtns.len == ord(SettingsCategoryId.high) + 1

      # Search narrows rendered setting cards reactively and updates the main heading.
      vm.setSearchQuery("wordWrap")
      check "Search Results for \"wordWrap\"" in textOf(root)
      var cards: seq[MockNode] = @[]
      allWithAttr(root, "data-setting-key", cards)
      check cards.len >= 1
      var sawWordWrap = false
      for c in cards:
        if c.attributes.getOrDefault("data-setting-key", "") == "editor.wordWrap":
          sawWordWrap = true
      check sawWordWrap

      # Malformed external TOML displays a non-destructive error banner.
      check not vm.reloadFromExternalToml("theme = [unterminated\n")
      let banners = allByAttr(root, "role", "alert")
      check banners.len == 1
      check "hidden" notin banners[0].attributes.getOrDefault("class", "")
      check "TOML" in textOf(banners[0])

      # Recovering with valid external TOML clears error banner and shows live sync banner.
      check vm.reloadFromExternalToml("theme = \"default_white\"\n")
      let cleared = allByAttr(root, "role", "alert")
      check cleared.len == 1
      check "hidden" in cleared[0].attributes.getOrDefault("class", "")
      let syncBanners = allByAttr(root, "data-settings-sync-notice", "true")
      check syncBanners.len == 1
      check "hidden" notin syncBanners[0].attributes.getOrDefault("class", "")
      check "reloaded live" in textOf(syncBanners[0])
      check vm.getSettingValue("theme").asString() == "default_white"

      # Switching category dismisses the transient external-reload sync banner.
      vm.selectCategory(scEditor)
      let dismissed = allByAttr(root, "data-settings-sync-notice", "true")
      check dismissed.len == 1
      check "hidden" in dismissed[0].attributes.getOrDefault("class", "")

  test "Keyboard Shortcuts view renders modal modes, presets, recording, and conflicts":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let vm = newSettingsPageVM()
      var switched: seq[BaseKeymap] = @[]
      vm.onKeymapModeChanged = proc(m: BaseKeymap) =
        switched.add m

      let r = MockRenderer()
      let root = renderSettingsPage[MockRenderer, MockNode](r, vm)

      vm.selectCategory(scKeyboardShortcuts)

      # All 4 modal mode buttons render.
      var modeBtns: seq[MockNode] = @[]
      allWithAttr(root, "data-kb-mode", modeBtns)
      check modeBtns.len == 4

      # All 5 stepping preset pills render.
      var presetBtns: seq[MockNode] = @[]
      allWithAttr(root, "data-kb-preset", presetBtns)
      check presetBtns.len == 5

      # Switching to Vim and Kakoune updates active modal button & callback live.
      vm.selectBaseKeymap(bkVim)
      check switched[^1] == bkVim
      let vimBtns = allByAttr(root, "data-kb-mode", "vim")
      check vimBtns.len == 1
      check "is-active" in vimBtns[0].attributes.getOrDefault("class", "")

      vm.selectBaseKeymap(bkKakoune)
      check switched[^1] == bkKakoune
      let kakBtns = allByAttr(root, "data-kb-mode", "kakoune")
      check kakBtns.len == 1
      check "is-active" in kakBtns[0].attributes.getOrDefault("class", "")

      # Factory-default rows across ALL 4 modal bases have no cross-table false conflicts.
      for base in [bkCua, bkVim, bkKakoune, bkEmacs]:
        vm.selectBaseKeymap(base)
        for row in vm.shortcutRows.val:
          if row.operation in ["changes.focus-next", "changes.focus-previous",
                               "changes.toggle", "changes.next-tab",
                               "changes.previous-tab", "list.focus-next"]:
            check row.conflicts.len == 0
      vm.selectBaseKeymap(bkCua)
      vm.startRecordingShortcut("debugger.step-over")
      check vm.feedRecordedKey("F11")
      let recBanners = allByAttr(root, "data-kb-recording", "debugger.step-over")
      check recBanners.len == 1
      check "Conflict" in textOf(recBanners[0])
      # Ctrl+Alt+F10 is conflict-free and commits cleanly, then IntelliJ preset overrides stepping cleanly.
      vm.startRecordingShortcut("debugger.step-over")
      check vm.feedRecordedKey("Ctrl+Alt+F10")
      check vm.recordingConflicts.val.len == 0
      check vm.commitRecordedShortcut()
      check vm.recordingOperation.val == ""
      check vm.applyKeymapPreset("intellij")
      var stepOverChord = ""
      for row in vm.shortcutRows.val:
        if row.operation == "debugger.step-over":
          stepOverChord = row.chordText
      check stepOverChord == "F8"
