## test_settings_leaf.nim — GPUI native leaf tests for `gpui/settings_leaf.nim`
## over the shared headless `SettingsPageVM` (`CFG-AREQ1`..`CFG-AREQ4`).
##
## Verifies Dark and Light GPUI themes, sidebar category hit-testing, typed
## setting mutation, Keyboard Shortcuts modal mode switching (CUA/Vim/Kakoune/
## Emacs), preset loading, interactive chord recording, the masked secret,
## the apply-mode hints, the banner, and THE PAGE'S KEYS AS THE WINDOW
## DELIVERS THEM: a canonical key resolved by the real `KeymapRouter` for the
## scope path the window uses while Settings holds the keys (its input, the
## palette's table pushed for it — `main.nim`'s `windowScopePath` /
## `syncOverlayLayers`), then handed to `settingsKey` as the window does.
##
## Run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/gpui/tests/test_settings_leaf.nim
## (`LD_LIBRARY_PATH` naming the isonim-gpui shim's directory.)

import std/[strutils, tables, unittest]

import isonim/core/signals
import isonim_gpui/renderer

import codetracer_embed
import keymap/[keymap_router, scope_path, context_keys, editing_keymap,
               operation_catalogue]
import ../[settings_leaf, window_geometry]
import ../app/gpui_keys

const
  SecretToml = "keymap = \"cua\"\n[agentHarbor]\napiKey = \"sk-SECRET-123\"\n"
  Delivery = KeyDelivery(frontEnd: feGpui, platform: pkLinux,
                         keyProtocol: kpNative)

proc findHit(layout: GSettingsLayout; kind: GSettingsHitKind;
             key = ""; presetId = ""; mode = bkCua;
             cat = scAppearance): (bool, GSettingsHitTarget) =
  for t in layout.targets:
    if t.kind != kind:
      continue
    if kind == gshCategory and t.category != cat:
      continue
    if kind in {gshSettingToggle, gshSettingCycle, gshSettingDecrement,
                gshSettingIncrement, gshSettingReset, gshSettingEdit} and
       key.len > 0 and t.key != key:
      continue
    if kind == gshPreset and presetId.len > 0 and t.presetId != presetId:
      continue
    if kind == gshModalMode and t.mode != mode:
      continue
    return (true, t)
  (false, GSettingsHitTarget())

proc allText(n: GpuiElement): string =
  ## Every text the subtree draws.
  if n.isNil: return ""
  if childCount(n) == 0:
    return textContent(n)
  for i in 0 ..< childCount(n):
    result.add allText(nthChild(n, i))
    result.add "\n"

proc nodesWith(n: GpuiElement; attr: string; acc: var seq[GpuiElement]) =
  if n.isNil: return
  if getAttribute(n, attr).len > 0: acc.add n
  for i in 0 ..< childCount(n):
    nodesWith(nthChild(n, i), attr, acc)

proc attrOfRow(root: GpuiElement; key, attr: string): string =
  var rows: seq[GpuiElement]
  nodesWith(root, "data-ct-setting-row", rows)
  for r in rows:
    if getAttribute(r, "data-ct-setting-row") == key:
      return getAttribute(r, attr)
  "<no row>"

type Page = object
  ## The page as the window holds it: the VM, the leaf's state, the router
  ## with the layer the window pushes, and a renderer to draw into.
  vm: SettingsPageVM
  st: GSettingsPaneState
  router: KeymapRouter
  r: GpuiRenderer
  pane: GpuiElement
  layout: GSettingsLayout

const Body = PxRect(x: 0, y: 0, w: 1100, h: 700)

proc newPage(toml = ShippedDefaultToml; base = bkCua): Page =
  result.vm = newSettingsPageVM(toml, baseKeymap = base)
  result.st = initGSettingsPane()
  result.router = initKeymapRouter(base, Delivery)
  discard result.router.pushLayer(PaletteTable, SettingsFocusId, "SETTINGS")
  result.r = GpuiRenderer()
  result.pane = result.r.createElement("div")

proc draw(p: var Page) =
  if not p.layout.root.isNil:
    p.r.removeChild(p.pane, p.layout.root)
  p.layout = drawSettingsLeaf(p.r, p.pane, p.vm, p.st, Body)

proc press(p: var Page; key: string; mods: seq[string] = @[]): SettingsKeyOutcome =
  ## One GPUI keystroke as `main.nim`'s `settingsKey` hands it on: decoded,
  ## resolved by the router for the page's scope path, operation / character
  ## / canonical name to the leaf, then drawn.
  let name = canonicalKeyOfGpui(key, mods)
  let path = @[element(ekWindow, "window"), pane("editor"),
               element(ekInput, SettingsFocusId)]
  var probe = p.router
  let res = probe.route(SessionFacts(), path, nmNormal, name, 0)
  var op, ch = ""
  if res.kind == erOperation: op = res.operation
  elif res.kind == erCharacter: ch = res.character
  result = p.st.settingsKey(p.vm, op, ch, name)
  p.draw()

proc typeText(p: var Page; text: string) =
  for c in text:
    discard p.press($c)

proc selectKey(p: var Page; key: string) =
  ## Move the selection to `key`'s row with the arrow keys.
  discard p.press("home")
  for i in 0 ..< p.vm.visibleItems.val.len:
    if p.vm.visibleItems.val[p.st.selectedRow].descriptor.key == key:
      return
    discard p.press("down")
  doAssert false, "no row " & key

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

  test "a press anywhere on the page is the page's (never the editor's)":
    var p = newPage()
    p.draw()
    let hit = hitTestSettingsLeaf(p.layout, Body.x + Body.w - 5, Body.y + Body.h - 5)
    check hit.kind == gshBody
    check applySettingsHit(p.st, p.vm, hit)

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

    let (okVim, vimHit) = findHit(kbLayout, gshModalMode, mode = bkVim)
    check okVim
    check applySettingsHit(st, vm, vimHit)
    check vm.baseKeymap.val == bkVim
    check lastMode == bkVim

    let (okKak, kakHit) = findHit(kbLayout, gshModalMode, mode = bkKakoune)
    check okKak
    check applySettingsHit(st, vm, kakHit)
    check vm.baseKeymap.val == bkKakoune
    check lastMode == bkKakoune

    let (okPreset, presetHit) = findHit(kbLayout, gshPreset, presetId = "vscode")
    check okPreset
    check applySettingsHit(st, vm, presetHit)
    check vm.activePreset.val == "vscode"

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

suite "CTFEAT-M6: what the page shows":

  test "the API key is masked in the row, and bullets while it is edited":
    var p = newPage(SecretToml)
    p.vm.selectCategory(scAgentSharing)
    p.draw()
    let text = allText(p.layout.root)
    check "agentHarbor.apiKey" in text
    check "sk-SECRET-123" notin text
    check MaskedSecret in text
    # Edit it from the keyboard: Enter opens the field EMPTY (the secret is
    # never put in the field), typing shows one bullet per character.
    p.selectKey("agentHarbor.apiKey")
    check p.press("enter") == skoHandled
    check p.st.inputMode == simEditValue
    check p.st.editBuffer == ""
    p.typeText("abc")
    let editing = allText(p.layout.root)
    check "•••" in editing
    check "abc" notin editing
    check p.press("enter") == skoHandled
    check p.vm.getSettingValue("agentHarbor.apiKey").asString() == "abc"
    check "abc" notin allText(p.layout.root)

  test "rows say when a setting is not applied live":
    var p = newPage()
    p.vm.setApplyModes(["editor.tabSize"], ["showMinimap"])
    p.vm.selectCategory(scEditor)
    p.draw()
    check attrOfRow(p.layout.root, "editor.tabSize", "data-ct-setting-apply") == "live"
    check attrOfRow(p.layout.root, "showMinimap", "data-ct-setting-apply") == "unsupported"
    check attrOfRow(p.layout.root, "editor.insertSpaces", "data-ct-setting-apply") == "restart"
    let text = allText(p.layout.root)
    check "not supported in this window" in text
    check "applies after restart" in text

  test "a refused save is a banner, never 'saved'":
    var p = newPage()
    p.vm.onConfigWrite = proc(k: string; v: TomlValue; t: string): string =
      "disk full"
    p.vm.selectCategory(scEditor)
    p.draw()
    p.selectKey("editor.insertSpaces")
    discard p.press("space")
    check p.vm.writeError.val.len > 0
    var banners: seq[GpuiElement]
    nodesWith(p.layout.root, "data-ct-settings-banner", banners)
    check banners.len >= 1
    check "disk full" in allText(p.layout.root)
    var headers: seq[GpuiElement]
    nodesWith(p.layout.root, "data-ct-settings-saved", headers)
    check headers.len == 1 and getAttribute(headers[0], "data-ct-settings-saved") == "false"
    check "NOT SAVED" in allText(p.layout.root)

suite "CTFEAT-M6: the page's keys through the router":

  for base in [bkCua, bkVim]:
    test "navigation, a bool, a number, a list and search (" & $base & ")":
      var p = newPage(base = base)
      var writes: seq[string]
      p.vm.onConfigWrite = proc(k: string; v: TomlValue; t: string): string =
        writes.add k & "=" & formatTomlValue(v)
        ""
      p.draw()
      check p.vm.activeCategory.val == scAppearance
      # Right / Left switch categories, Tab too.
      discard p.press("right")
      check p.vm.activeCategory.val == scEditor
      discard p.press("left")
      check p.vm.activeCategory.val == scAppearance
      discard p.press("tab")
      check p.vm.activeCategory.val == scEditor
      # Down / Up / PageDown / End / Home move the selection.
      discard p.press("down")
      check p.st.selectedRow == 1
      discard p.press("up")
      check p.st.selectedRow == 0
      discard p.press("pagedown")
      check p.st.selectedRow > 1
      discard p.press("end")
      check p.st.selectedRow == p.vm.visibleItems.val.len - 1
      discard p.press("pageup")
      check p.st.selectedRow < p.vm.visibleItems.val.len - 1
      discard p.press("home")
      check p.st.selectedRow == 0
      # Space toggles a bool.
      p.selectKey("editor.insertSpaces")
      let before = p.vm.getSettingValue("editor.insertSpaces").asBool()
      discard p.press("space")
      check p.vm.getSettingValue("editor.insertSpaces").asBool() == not before
      check writes[^1] == "editor.insertSpaces=" & $(not before)
      # A number: Enter opens the field, Backspace and typing edit it, a
      # value out of range is refused and SAID, a good one saved.
      p.selectKey("editor.tabSize")
      discard p.press("enter")
      check p.st.inputMode == simEditValue
      for i in 0 ..< 4: discard p.press("backspace")
      p.typeText("99")
      discard p.press("enter")
      check p.st.inputMode == simEditValue
      check p.st.editError.len > 0
      check attrOfRow(p.layout.root, "editor.tabSize", "data-ct-setting-editing") == "true"
      var errs: seq[GpuiElement]
      nodesWith(p.layout.root, "data-ct-setting-error", errs)
      check errs.len == 1
      for i in 0 ..< 4: discard p.press("backspace")
      p.typeText("x")
      discard p.press("enter")
      check "whole number" in p.st.editError
      for i in 0 ..< 4: discard p.press("backspace")
      p.typeText("2")
      discard p.press("enter")
      check p.st.inputMode == simNavigate
      check p.vm.getSettingValue("editor.tabSize").asInt() == 2
      # Escape drops an edit.
      discard p.press("enter")
      p.typeText("7")
      check p.press("escape") == skoHandled
      check p.st.inputMode == simNavigate
      check p.vm.getSettingValue("editor.tabSize").asInt() == 2
      # A string list, comma separated.
      p.vm.selectCategory(scAgentSharing)
      p.selectKey("agentHarbor.agentArgs")
      discard p.press("enter")
      p.typeText("--fast, --quiet")
      discard p.press("enter")
      check p.vm.getSettingValue("agentHarbor.agentArgs").asStringSeq() ==
            @["--fast", "--quiet"]
      # A string.
      p.selectKey("agentHarbor.model")
      discard p.press("enter")
      for i in 0 ..< 40: discard p.press("backspace")
      p.typeText("m1")
      discard p.press("enter")
      check p.vm.getSettingValue("agentHarbor.model").asString() == "m1"
      # `/` starts the search; typing filters; Escape puts the query back;
      # Enter keeps it.
      discard p.press("/")
      check p.st.inputMode == simSearch
      p.typeText("tab")
      check p.vm.searchQuery.val == "tab"
      check p.vm.visibleItems.val.len >= 1
      discard p.press("escape")
      check p.vm.searchQuery.val == ""
      p.typeText("wrap")   # type-to-search from navigation
      check p.st.inputMode == simSearch
      check p.vm.searchQuery.val == "wrap"
      discard p.press("enter")
      check p.st.inputMode == simNavigate
      check p.vm.searchQuery.val == "wrap"
      # Escape in navigation asks to close the tab; Ctrl+W too (its
      # close-tab operation); the palette and quitting are the window's.
      check p.press("escape") == skoClose
      if base == bkCua:
        check p.press("w", @["control"]) == skoClose
        check p.press("q", @["control"]) == skoPassThrough
      check p.press("p", @["control", "shift"]) == skoPassThrough
      # A key the page does not use is swallowed, not handed on.
      check p.press("f5") == skoHandled

    test "shortcuts: record, reset, unbind, mode and preset by keys (" & $base & ")":
      var p = newPage(base = base)
      var written: seq[string]
      p.vm.onKeybindingsChanged = proc(json, preset, baseText: string;
                                       baseExists: bool): string =
        written.add json
        ""
      p.vm.selectCategory(scKeyboardShortcuts)
      p.draw()
      # Row 0: the base keymap; Enter cycles it.
      check p.st.selectedRow == 0
      let modeBefore = p.vm.baseKeymap.val
      discard p.press("enter")
      check p.vm.baseKeymap.val != modeBefore
      # Row 1: the preset; Space cycles it.
      discard p.press("down")
      check p.st.selectedRow == 1
      let presetBefore = p.vm.activePreset.val
      discard p.press("space")
      check p.vm.activePreset.val != presetBefore
      # Row 2: the first shortcut; Enter records, the chord is the key
      # itself, Enter saves.
      discard p.press("down")
      let (ok, row) = selectedShortcut(p.vm, p.st)
      check ok
      discard p.press("enter")
      check p.vm.recordingOperation.val == row.operation
      discard p.press("f8", @["alt"])
      check p.vm.recordedChords.val == @["Alt+F8"]
      let n = written.len
      discard p.press("enter")
      check p.vm.recordingOperation.val == ""
      check written.len == n + 1
      check "Alt+F8" in written[^1]
      check row.operation in written[^1]
      # Escape cancels a recording without writing.
      discard p.press("enter")
      discard p.press("f9")
      discard p.press("escape")
      check p.vm.recordingOperation.val == ""
      check written.len == n + 1
      # Delete resets the row (its override removed), Backspace unbinds it
      # (and Ctrl+Delete, where the base binds it: CUA).
      discard p.press("delete")
      check written.len == n + 2
      check "Alt+F8" notin written[^1]
      discard p.press("backspace")
      check written.len == n + 3
      check ("-" & row.operation) in written[^1]
      if base == bkCua:
        discard p.press("delete")
        discard p.press("delete", @["control"])
        check written.len == n + 5
        check ("-" & row.operation) in written[^1]
