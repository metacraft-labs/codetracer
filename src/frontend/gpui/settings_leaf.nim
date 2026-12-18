## gpui/settings_leaf.nim — Thin GPUI native leaf for CodeTracer's Settings
## virtual file tab (`CFG-AREQ1`..`CFG-AREQ4`), bound directly to the shared
## headless `SettingsPageVM` (`codetracer_embed`).
##
## Architectural invariants:
## - Holds zero config schema, zero TOML serialization, and zero keymap
##   resolution logic — every state read and edit delegates to `SettingsPageVM`.
## - Supports both Dark and Light GPUI themes cleanly via `gpuiSettingsTheme`.
## - Emits deterministic `data-ct-settings-*` attributes so headless GPUI
##   render-plan tests verify every category, control, theme, preset, modal
##   mode, selection, edit field, banner and live shortcut update without a
##   GPU display.
## - Zero raw key-name switches (IR-1, `ci/test/input-routing-gate.sh`): the
##   window resolves every key through the ONE router first, and this leaf is
##   handed what the router answered — an OPERATION name or a typed
##   CHARACTER (`settingsKey`). While Settings holds the keys the window's
##   scope path ends in the page's field (`SettingsFocusId`, an `ekInput`)
##   and the window pushes the palette's table for it (a query field over a
##   list, exactly the palette's model), so `Up` / `Down` / `PageUp` /
##   `PageDown` / `Enter` / `Escape` / `Backspace` / `Delete` / typing mean
##   whatever the user's keymap makes them mean there.
## - Secret settings (`agentHarbor.apiKey`) are never drawn in clear text:
##   rows show the VM's masked `displayValue`, and an edit of a secret shows
##   one bullet per typed character.

import std/[strutils, tables, unicode]

import isonim_gpui/renderer
import isonim/core/signals

import codetracer_embed
import ./window_geometry
import ./chrome
import ../viewmodel/views/field_keys
import ../styles/generated/design_tokens

type
  GpuiSettingsTheme* = object
    isLight*: bool
    bg*: string
    sidebarBg*: string
    cardBg*: string
    headerBg*: string
    border*: string
    text*: string
    mutedText*: string
    accent*: string
    accentBg*: string
    accentText*: string
    danger*: string
    dangerBg*: string
    kbdBg*: string

  SettingsInputMode* = enum
    ## What the page's keys edit right now.
    simNavigate = "navigate"
      ## The keys move the selection and act on the selected row.
    simSearch = "search"
      ## The keys edit the search query (live filtering).
    simEditValue = "edit"
      ## The keys edit the selected row's value (a string, a number or a
      ## comma-separated list); `Enter` saves it, `Escape` drops it.

  GSettingsPaneState* = object
    scrollTop*: int
      ## The first list row drawn (a setting, or a shortcut row on the
      ## Keyboard Shortcuts category).
    selectedRow*: int
      ## The selected row: an index into `visibleItems`, or on the Keyboard
      ## Shortcuts category `0` = the base keymap, `1` = the stepping preset,
      ## `2 + i` = `shortcutRows[i]` (`ShortcutHeaderRows`).
    isLightTheme*: bool
    inputMode*: SettingsInputMode
    editKey*: string
      ## The setting `editBuffer` edits (`simEditValue`).
    editBuffer*: string
      ## The text typed so far: the edited value, or the search query.
    editError*: string
      ## Why the last `Enter` did not save the edited value.
    searchBefore*: string
      ## The query when the search started: `Escape` puts it back.
    pageRows*: int
      ## How many list rows the last draw fitted (`PageUp` / `PageDown`).

  GSettingsHitKind* = enum
    gshNone
    gshCategory
    gshToggleModified
    gshResetAll
    gshSettingToggle
    gshSettingCycle
    gshSettingDecrement
    gshSettingIncrement
    gshSettingReset
    gshSettingEdit
    gshModalMode
    gshPreset
    gshShortcutRecord
    gshShortcutSave
    gshShortcutCancel
    gshShortcutReset
    gshShortcutUnbind
    gshConflictJump
    gshSearch
    gshRowSelect
    gshBody
      ## Anywhere else on the page: taken, so a press never reaches the
      ## editor drawn under it.

  GSettingsHitTarget* = object
    rect*: PxRect
    kind*: GSettingsHitKind
    category*: SettingsCategoryId
    key*: string
    mode*: BaseKeymap
    presetId*: string
    operation*: string
    row*: int

  GSettingsLayout* = object
    body*: PxRect
    header*: PxRect
    sidebar*: PxRect
    main*: PxRect
    targets*: seq[GSettingsHitTarget]
    root*: GpuiElement
      ## The element the last draw appended to the pane: the host removes it
      ## before the next draw and when the tab closes.

  SettingsNavAction* = enum
    snaNone
    snaPrevCategory
    snaNextCategory
    snaPrevItem
    snaNextItem
    snaPageUp
    snaPageDown
    snaFirstItem
    snaLastItem
    snaActivateItem
    snaResetItem
    snaUnbindItem
    snaDeleteBackward
    snaCancel
    snaStartSearch

  SettingsKeyOutcome* = enum
    skoHandled
      ## The page used (or deliberately swallowed) the key.
    skoClose
      ## The page asks its host to close the Settings tab.
    skoPassThrough
      ## A window-level operation the page leaves to the window (the
      ## command palette, quitting, the program menu).

const
  SettingsHeaderPx* = 36
  SettingsSidebarPx* = 210
  SettingsCatRowPx* = 28
  SettingsItemRowPx* = 52
  SettingsKbRowPx* = 30
  SettingsPadPx* = 10
  SettingsBannerLinePx* = 18

  SettingsFocusId* = "settings"
    ## The `ekInput` element that ends the window's scope path while the
    ## Settings tab holds the keys, and the owner of the layer the window
    ## pushes for it.

  ShortcutHeaderRows* = 2
    ## The Keyboard Shortcuts category's first two selectable rows: the base
    ## keymap (modal mode) and the stepping preset.

  SearchStartCharacter = "/"
    ## Typed in navigation, starts the search without being typed into it
    ## (the Vim / browser find gesture). Any other printable character starts
    ## the search WITH it (type-to-search). A typed character, not a key.

  NavOperations = {
    "input.history-previous": snaPrevItem,
    "palette.focus-previous": snaPrevItem,
    "input.history-next": snaNextItem,
    "palette.focus-next": snaNextItem,
    "palette.focus-page-up": snaPageUp,
    "palette.focus-page-down": snaPageDown,
    "input.move-start": snaFirstItem,
    "input.move-end": snaLastItem,
    "input.move-left": snaPrevCategory,
    "layout.focus-previous-pane": snaPrevCategory,
    "input.move-right": snaNextCategory,
    "input.complete": snaNextCategory,
    "input.commit": snaActivateItem,
    "palette.accept": snaActivateItem,
    "input.cancel": snaCancel,
    "palette.close": snaCancel,
    "input.delete-backward": snaDeleteBackward,
    "input.delete-forward": snaResetItem,
    "input.delete-word-forward": snaUnbindItem,
    "list.filter": snaStartSearch,
    "find.open": snaStartSearch,
  }.toTable
    ## What each OPERATION the router resolves a key to means on the page.
    ## Keyed by operation, never by key: the user's keymap decides the keys.

  PassThroughOperations* = ["palette.open-commands", "palette.quick-open-file",
                            "app.quit", "window.close", "menu.open",
                            "menu.toggle", "menu.open-folder"]
    ## Window-level operations that keep working while Settings is shown.

  CloseOperations* = ["session-tabs.close", "layout.close-pane"]
    ## The close-a-tab operations: on the Settings tab they close IT, not
    ## the session or the editor pane.

proc gpuiSettingsTheme*(isLight: bool): GpuiSettingsTheme =
  if isLight:
    GpuiSettingsTheme(
      isLight: true,
      bg: "#FAFAFA",
      sidebarBg: "#F3F4F6",
      cardBg: "#FFFFFF",
      headerBg: "#F3F4F6",
      border: "#D1D5DB",
      text: "#111827",
      mutedText: "#4B5563",
      accent: "#4F46E5",
      accentBg: "#EEF2FF",
      accentText: "#FFFFFF",
      danger: "#DC2626",
      dangerBg: "#FEE2E2",
      kbdBg: "#E5E7EB")
  else:
    GpuiSettingsTheme(
      isLight: false,
      bg: "#1F1F1F",
      sidebarBg: "#242424",
      cardBg: "#2C2C2C",
      headerBg: "#242424",
      border: "#3A3A3A",
      text: "#F3F3F3",
      mutedText: "#A1A1AA",
      accent: "#6366F1",
      accentBg: "#2D2F5E",
      accentText: "#FFFFFF",
      danger: "#F87171",
      dangerBg: "#3F2020",
      kbdBg: "#383838")

proc initGSettingsPane*(isLight = false): GSettingsPaneState =
  GSettingsPaneState(scrollTop: 0, selectedRow: 0, isLightTheme: isLight,
                     pageRows: 8)

# ---------------------------------------------------------------------------
# Rows, selection and the banner
# ---------------------------------------------------------------------------

proc isShortcutsPage(vm: SettingsPageVM): bool =
  vm.activeCategory.val == scKeyboardShortcuts

proc rowCount*(vm: SettingsPageVM): int =
  ## The selectable rows of the active category.
  if vm.isNil: 0
  elif vm.isShortcutsPage: ShortcutHeaderRows + vm.shortcutRows.val.len
  else: vm.visibleItems.val.len

proc selectedItem*(vm: SettingsPageVM; st: GSettingsPaneState):
    tuple[ok: bool; item: SettingItemState] =
  ## The selected setting (not on the Keyboard Shortcuts category).
  if vm.isNil or vm.isShortcutsPage: return
  let items = vm.visibleItems.val
  if st.selectedRow >= 0 and st.selectedRow < items.len:
    result = (true, items[st.selectedRow])

proc selectedShortcut*(vm: SettingsPageVM; st: GSettingsPaneState):
    tuple[ok: bool; row: ShortcutRowState] =
  ## The selected shortcut row (Keyboard Shortcuts, below the header rows).
  if vm.isNil or not vm.isShortcutsPage: return
  let rows = vm.shortcutRows.val
  let i = st.selectedRow - ShortcutHeaderRows
  if i >= 0 and i < rows.len:
    result = (true, rows[i])

proc clampSelection*(st: var GSettingsPaneState; vm: SettingsPageVM) =
  let n = rowCount(vm)
  st.selectedRow = if n == 0: 0 else: clamp(st.selectedRow, 0, n - 1)

proc bannerLines*(vm: SettingsPageVM): seq[tuple[text: string; danger: bool]] =
  ## What the page must say above the list: a file it could not parse, a
  ## change it could not save, invalid values in `config.toml`, and rows of
  ## `keybindings.json` the router refused.
  if vm.isNil: return
  if vm.tomlParseError.val.len > 0:
    result.add ("config.toml is not valid TOML: " & vm.tomlParseError.val, true)
  if vm.writeError.val.len > 0:
    result.add (vm.writeError.val, true)
  for p in vm.configProblems.val:
    result.add ("Invalid value in config.toml — " & p, true)
  var shown = 0
  for e in vm.keymapErrors.val:
    if shown == 3:
      result.add ("… and " & $(vm.keymapErrors.val.len - 3) &
                  " more keybindings.json problems", true)
      break
    result.add ("keybindings.json: " & e, true)
    inc shown

proc applyHint*(mode: SettingApplyMode): string =
  ## The small hint a row shows for a setting this window does not apply at
  ## once.
  case mode
  of samLive: ""
  of samRestart: "applies after restart"
  of samUnsupported: "not supported in this window"

# ---------------------------------------------------------------------------
# Layout and hit targets
# ---------------------------------------------------------------------------

proc listTop(vm: SettingsPageVM; main: PxRect): int =
  ## Window y of the first list element below the title and the banner.
  main.y + SettingsPadPx + 26 + bannerLines(vm).len * SettingsBannerLinePx

proc computeSettingsLayout*(vm: SettingsPageVM; st: GSettingsPaneState;
                            body: PxRect): GSettingsLayout =
  result.body = body
  result.header = PxRect(x: body.x, y: body.y, w: body.w, h: SettingsHeaderPx)
  let sideW = min(SettingsSidebarPx, max(120, body.w div 3))
  result.sidebar = PxRect(
    x: body.x, y: body.y + SettingsHeaderPx,
    w: sideW, h: max(0, body.h - SettingsHeaderPx))
  result.main = PxRect(
    x: body.x + sideW, y: body.y + SettingsHeaderPx,
    w: max(0, body.w - sideW), h: max(0, body.h - SettingsHeaderPx))
  result.targets = @[]

  # Header action pills, and the search field left of them.
  let resetW = 78
  let modW = 104
  result.targets.add GSettingsHitTarget(
    rect: PxRect(x: result.header.x + result.header.w - resetW - SettingsPadPx,
                 y: result.header.y + 6, w: resetW, h: 24),
    kind: gshResetAll)
  result.targets.add GSettingsHitTarget(
    rect: PxRect(x: result.header.x + result.header.w - resetW - modW - SettingsPadPx * 2,
                 y: result.header.y + 6, w: modW, h: 24),
    kind: gshToggleModified)
  let searchW = 220
  result.targets.add GSettingsHitTarget(
    rect: PxRect(x: result.header.x + result.header.w - resetW - modW -
                    searchW - SettingsPadPx * 3,
                 y: result.header.y + 6, w: searchW, h: 24),
    kind: gshSearch)

  # Sidebar category rows
  var cy = result.sidebar.y + SettingsPadPx
  for cat in SettingsCategoryId:
    result.targets.add GSettingsHitTarget(
      rect: PxRect(x: result.sidebar.x + 6, y: cy,
                   w: max(20, result.sidebar.w - 12), h: SettingsCatRowPx - 2),
      kind: gshCategory, category: cat)
    cy += SettingsCatRowPx

  if vm.isNil:
    return

  var my = listTop(vm, result.main)
  let mainInnerW = max(120, result.main.w - SettingsPadPx * 2)
  let bottom = result.main.y + result.main.h
  var rowTargets: seq[GSettingsHitTarget] = @[]

  if vm.isShortcutsPage:
    # Modal mode buttons (selectable row 0)
    let modeW = max(80, (mainInnerW - 18) div AllModalModes.len)
    for i, info in AllModalModes:
      result.targets.add GSettingsHitTarget(
        rect: PxRect(x: result.main.x + SettingsPadPx + i * (modeW + 6),
                     y: my, w: modeW, h: 28),
        kind: gshModalMode, mode: info.mode, row: 0)
    my += 38

    # Preset buttons (selectable row 1)
    let presetW = max(80, (mainInnerW - 24) div AllKeymapPresets.len)
    for i, preset in AllKeymapPresets:
      result.targets.add GSettingsHitTarget(
        rect: PxRect(x: result.main.x + SettingsPadPx + i * (presetW + 6),
                     y: my, w: presetW, h: 26),
        kind: gshPreset, presetId: preset.id, row: 1)
    my += 36

    # Active chord recorder buttons
    if vm.recordingOperation.val.len > 0:
      result.targets.add GSettingsHitTarget(
        rect: PxRect(x: result.main.x + SettingsPadPx, y: my, w: 96, h: 24),
        kind: gshShortcutSave)
      result.targets.add GSettingsHitTarget(
        rect: PxRect(x: result.main.x + SettingsPadPx + 104, y: my, w: 72, h: 24),
        kind: gshShortcutCancel)
      let conflicts = vm.recordingConflicts.val
      if conflicts.len > 0:
        result.targets.add GSettingsHitTarget(
          rect: PxRect(x: result.main.x + SettingsPadPx + 186, y: my, w: 140, h: 24),
          kind: gshConflictJump, operation: conflicts[0].operation)
      my += 34

    # Shortcut rows
    let rows = vm.shortcutRows.val
    let startIdx = clamp(st.scrollTop, 0, max(0, rows.len - 1))
    for i in startIdx ..< rows.len:
      if my + SettingsKbRowPx > bottom:
        break
      let row = rows[i]
      let recRect = PxRect(x: result.main.x + result.main.w - SettingsPadPx - 70,
                           y: my + 3, w: 66, h: 22)
      result.targets.add GSettingsHitTarget(
        rect: recRect, kind: gshShortcutRecord, operation: row.operation,
        row: ShortcutHeaderRows + i)
      result.targets.add GSettingsHitTarget(
        rect: PxRect(x: recRect.x - 62, y: my + 3, w: 56, h: 22),
        kind: gshShortcutUnbind, operation: row.operation,
        row: ShortcutHeaderRows + i)
      if row.isCustom:
        result.targets.add GSettingsHitTarget(
          rect: PxRect(x: recRect.x - 124, y: my + 3, w: 56, h: 22),
          kind: gshShortcutReset, operation: row.operation,
          row: ShortcutHeaderRows + i)
      rowTargets.add GSettingsHitTarget(
        rect: PxRect(x: result.main.x + SettingsPadPx, y: my, w: mainInnerW,
                     h: SettingsKbRowPx - 2),
        kind: gshRowSelect, row: ShortcutHeaderRows + i)
      my += SettingsKbRowPx
  else:
    let items = vm.visibleItems.val
    let startIdx = clamp(st.scrollTop, 0, max(0, items.len - 1))
    for i in startIdx ..< items.len:
      if my + SettingsItemRowPx > bottom:
        break
      let item = items[i]
      let d = item.descriptor
      let rightX = result.main.x + result.main.w - SettingsPadPx
      if item.isModified:
        result.targets.add GSettingsHitTarget(
          rect: PxRect(x: rightX - 56, y: my + 12, w: 52, h: 24),
          kind: gshSettingReset, key: d.key, row: i)
      let ctrlRight = if item.isModified: rightX - 64 else: rightX
      if not d.readOnly:
        case d.kind
        of svkBool:
          result.targets.add GSettingsHitTarget(
            rect: PxRect(x: ctrlRight - 72, y: my + 12, w: 72, h: 24),
            kind: gshSettingToggle, key: d.key, row: i)
        of svkEnum:
          result.targets.add GSettingsHitTarget(
            rect: PxRect(x: ctrlRight - 140, y: my + 12, w: 140, h: 24),
            kind: gshSettingCycle, key: d.key, row: i)
        of svkInt:
          result.targets.add GSettingsHitTarget(
            rect: PxRect(x: ctrlRight - 104, y: my + 12, w: 28, h: 24),
            kind: gshSettingDecrement, key: d.key, row: i)
          result.targets.add GSettingsHitTarget(
            rect: PxRect(x: ctrlRight - 72, y: my + 12, w: 40, h: 24),
            kind: gshSettingEdit, key: d.key, row: i)
          result.targets.add GSettingsHitTarget(
            rect: PxRect(x: ctrlRight - 28, y: my + 12, w: 28, h: 24),
            kind: gshSettingIncrement, key: d.key, row: i)
        of svkString, svkStringList:
          result.targets.add GSettingsHitTarget(
            rect: PxRect(x: ctrlRight - 72, y: my + 12, w: 72, h: 24),
            kind: gshSettingEdit, key: d.key, row: i)
        of svkKeyValueMap:
          discard
      rowTargets.add GSettingsHitTarget(
        rect: PxRect(x: result.main.x + SettingsPadPx, y: my, w: mainInnerW,
                     h: SettingsItemRowPx - 4),
        kind: gshRowSelect, row: i)
      my += SettingsItemRowPx
  # Rows after the controls on them (the first hit wins), then the page.
  result.targets.add rowTargets
  result.targets.add GSettingsHitTarget(rect: body, kind: gshBody)

proc listCapacity(vm: SettingsPageVM; body: PxRect): int =
  ## How many list rows fit (for following the selection and paging).
  let lay = computeSettingsLayout(vm, GSettingsPaneState(), body)
  var top = listTop(vm, lay.main)
  if vm.isShortcutsPage:
    top += 38 + 36
    if vm.recordingOperation.val.len > 0: top += 34
    max(1, (lay.main.y + lay.main.h - top) div SettingsKbRowPx)
  else:
    max(1, (lay.main.y + lay.main.h - top) div SettingsItemRowPx)

proc followSelection*(st: var GSettingsPaneState; vm: SettingsPageVM;
                      body: PxRect) =
  ## Keep the selected row drawn: `scrollTop` moves just enough.
  st.clampSelection(vm)
  let cap = listCapacity(vm, body)
  st.pageRows = cap
  let listRow =
    if vm.isShortcutsPage: max(0, st.selectedRow - ShortcutHeaderRows)
    else: st.selectedRow
  if listRow < st.scrollTop:
    st.scrollTop = listRow
  elif listRow >= st.scrollTop + cap:
    st.scrollTop = listRow - cap + 1
  st.scrollTop = max(0, st.scrollTop)

proc hitTestSettingsLeaf*(layout: GSettingsLayout; x, y: int): GSettingsHitTarget =
  for t in layout.targets:
    if x >= t.rect.x and x < t.rect.x + t.rect.w and
       y >= t.rect.y and y < t.rect.y + t.rect.h:
      return t
  GSettingsHitTarget(kind: gshNone)

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

proc cycleEnumSetting(vm: SettingsPageVM; key: string) =
  let (found, desc) = descriptorByKey(key)
  if not found or desc.options.len == 0:
    return
  let cur = vm.getSettingValue(key).asString(desc.defaultVal.strVal)
  var idx = 0
  for i, o in desc.options:
    if o.value == cur:
      idx = i
      break
  let nextIdx = (idx + 1) mod desc.options.len
  if desc.key == "keymap":
    # The base keymap switches the router too (`selectBaseKeymap`), not
    # only the stored value.
    for m in AllModalModes:
      if m.id == desc.options[nextIdx].value:
        vm.selectBaseKeymap(m.mode)
        return
  discard vm.setStringSetting(key, desc.options[nextIdx].value)

proc cycleBaseKeymap(vm: SettingsPageVM) =
  var idx = 0
  for i, m in AllModalModes:
    if m.mode == vm.baseKeymap.val: idx = i
  vm.selectBaseKeymap(AllModalModes[(idx + 1) mod AllModalModes.len].mode)

proc cyclePreset(vm: SettingsPageVM) =
  var idx = -1
  for i, p in AllKeymapPresets:
    if p.id == vm.activePreset.val: idx = i
  discard vm.applyKeymapPreset(
    AllKeymapPresets[(idx + 1) mod AllKeymapPresets.len].id)

proc startEditing*(st: var GSettingsPaneState; vm: SettingsPageVM;
                   key: string): bool =
  ## Begin editing `key`'s value as text. A secret starts empty: its text is
  ## never put anywhere a view could draw it.
  let (found, d) = descriptorByKey(key)
  if vm.isNil or not found or d.readOnly or
     d.kind notin {svkInt, svkString, svkStringList}:
    return false
  let v = vm.getSettingValue(key)
  st.inputMode = simEditValue
  st.editKey = key
  st.editError = ""
  st.editBuffer =
    if d.secret: ""
    else:
      case d.kind
      of svkInt: $v.asInt(int(d.defaultVal.intVal))
      of svkStringList: v.asStringSeq().join(", ")
      else: v.asString()
  true

proc cancelEditing*(st: var GSettingsPaneState) =
  st.inputMode = simNavigate
  st.editKey = ""
  st.editBuffer = ""
  st.editError = ""

proc commitEditing*(st: var GSettingsPaneState; vm: SettingsPageVM): bool =
  ## Save the edited value through the VM. On a refusal (not a number, out
  ## of range, not saved) the field stays open with `editError` saying why.
  let (found, d) = descriptorByKey(st.editKey)
  if vm.isNil or not found:
    st.cancelEditing()
    return false
  var ok = false
  case d.kind
  of svkInt:
    var n = 0
    try:
      n = parseInt(st.editBuffer.strip())
    except ValueError:
      st.editError = d.title & " must be a whole number"
      return false
    ok = vm.setIntSetting(d.key, n)
  of svkStringList:
    var items: seq[string] = @[]
    for part in st.editBuffer.split(','):
      let s = part.strip()
      if s.len > 0: items.add s
    ok = vm.setStringListSetting(d.key, items)
  else:
    ok = vm.setStringSetting(d.key, st.editBuffer)
  if not ok:
    st.editError = vm.validationErrors.val.getOrDefault(d.key, "")
    if st.editError.len == 0: st.editError = vm.writeError.val
    if st.editError.len == 0: st.editError = "Not saved"
    return false
  st.cancelEditing()
  true

proc startSearch*(st: var GSettingsPaneState; vm: SettingsPageVM;
                  typed = "") =
  st.inputMode = simSearch
  st.searchBefore = vm.searchQuery.val
  st.editBuffer = vm.searchQuery.val & typed
  if typed.len > 0:
    vm.setSearchQuery(st.editBuffer)
    st.selectedRow = 0
    st.scrollTop = 0

proc removeLastRune(s: var string) =
  if s.len == 0: return
  var i = s.len - 1
  while i > 0 and (uint8(s[i]) and 0xC0'u8) == 0x80'u8:
    dec i
  s.setLen(i)

proc activateSelected(st: var GSettingsPaneState; vm: SettingsPageVM) =
  if vm.isShortcutsPage:
    case st.selectedRow
    of 0: vm.cycleBaseKeymap()
    of 1: vm.cyclePreset()
    else:
      let (ok, row) = selectedShortcut(vm, st)
      if ok: vm.startRecordingShortcut(row.operation)
    return
  let (ok, item) = selectedItem(vm, st)
  if not ok: return
  let d = item.descriptor
  if d.readOnly: return
  case d.kind
  of svkBool: discard vm.setBoolSetting(d.key, not item.value.asBool())
  of svkEnum: cycleEnumSetting(vm, d.key)
  of svkInt, svkString, svkStringList: discard st.startEditing(vm, d.key)
  of svkKeyValueMap: discard

proc selectCategoryFromKeys(st: var GSettingsPaneState; vm: SettingsPageVM;
                            cat: SettingsCategoryId) =
  vm.selectCategory(cat)
  st.scrollTop = 0
  st.selectedRow = 0

proc applySettingsNavAction*(st: var GSettingsPaneState; vm: SettingsPageVM;
                             action: SettingsNavAction): bool =
  ## One navigation-mode action on the page. Answers whether it was one.
  if vm.isNil:
    return false
  let n = rowCount(vm)
  case action
  of snaNone, snaCancel:
    return false
  of snaDeleteBackward:
    # On a shortcut row, the delete-backward key unbinds it (every base binds
    # it; `input.delete-word-forward` does too, where a base binds that).
    if not vm.isShortcutsPage: return false
    let (ok, row) = selectedShortcut(vm, st)
    if ok: vm.unbindShortcut(row.operation)
  of snaPrevCategory:
    let cur = ord(vm.activeCategory.val)
    let prev = if cur <= 0: ord(SettingsCategoryId.high) else: cur - 1
    st.selectCategoryFromKeys(vm, SettingsCategoryId(prev))
  of snaNextCategory:
    let cur = ord(vm.activeCategory.val)
    let next = (cur + 1) mod (ord(SettingsCategoryId.high) + 1)
    st.selectCategoryFromKeys(vm, SettingsCategoryId(next))
  of snaPrevItem:
    st.selectedRow = max(0, st.selectedRow - 1)
  of snaNextItem:
    if n > 0: st.selectedRow = min(n - 1, st.selectedRow + 1)
  of snaPageUp:
    st.selectedRow = max(0, st.selectedRow - max(1, st.pageRows))
  of snaPageDown:
    if n > 0: st.selectedRow = min(n - 1, st.selectedRow + max(1, st.pageRows))
  of snaFirstItem:
    st.selectedRow = 0
  of snaLastItem:
    st.selectedRow = max(0, n - 1)
  of snaActivateItem:
    st.activateSelected(vm)
  of snaResetItem:
    if vm.isShortcutsPage:
      let (ok, row) = selectedShortcut(vm, st)
      if ok: vm.resetShortcut(row.operation)
    else:
      let (ok, item) = selectedItem(vm, st)
      if ok: discard vm.resetSetting(item.descriptor.key)
  of snaUnbindItem:
    let (ok, row) = selectedShortcut(vm, st)
    if ok: vm.unbindShortcut(row.operation)
  of snaStartSearch:
    st.startSearch(vm)
  # The list moved under the selection: keep it drawn on the next draw.
  if st.selectedRow < st.scrollTop and not vm.isShortcutsPage:
    st.scrollTop = st.selectedRow
  true

proc settingsKey*(st: var GSettingsPaneState; vm: SettingsPageVM;
                  operation, character, canonical: string): SettingsKeyOutcome =
  ## ONE KEY ON THE SETTINGS TAB, as the router resolved it: `operation`
  ## (the router's operation, "" when it answered none), `character` (the
  ## typed text, "" when none) and `canonical` (the key's canonical name,
  ## which only the shortcut RECORDER reads — recording a chord is taking the
  ## key itself, not its meaning). Every key the page does not use is
  ## swallowed (`skoHandled`), so none reaches the editor drawn under it.
  if vm.isNil:
    return skoPassThrough
  let action = NavOperations.getOrDefault(operation, snaNone)
  # Recording a chord takes every key; `Enter` (its commit) saves what was
  # recorded, `Escape` (its cancel) drops it.
  if vm.recordingOperation.val.len > 0:
    if action == snaActivateItem and vm.recordedChords.val.len > 0:
      discard vm.commitRecordedShortcut()
    elif action == snaCancel:
      vm.cancelRecordingShortcut()
    elif canonical.len > 0:
      discard vm.feedRecordedKey(canonical)
    return skoHandled
  if operation in PassThroughOperations:
    return skoPassThrough
  if operation in CloseOperations:
    st.cancelEditing()
    return skoClose
  case st.inputMode
  of simEditValue:
    if character.len > 0:
      st.editBuffer.add character
      st.editError = ""
    elif action == snaDeleteBackward:
      st.editBuffer.removeLastRune()
      st.editError = ""
    elif action == snaActivateItem:
      discard st.commitEditing(vm)
    elif action == snaCancel:
      st.cancelEditing()
    return skoHandled
  of simSearch:
    if character.len > 0:
      st.editBuffer.add character
      vm.setSearchQuery(st.editBuffer)
      st.selectedRow = 0
      st.scrollTop = 0
    elif action == snaDeleteBackward:
      st.editBuffer.removeLastRune()
      vm.setSearchQuery(st.editBuffer)
      st.selectedRow = 0
      st.scrollTop = 0
    elif action == snaActivateItem:
      st.inputMode = simNavigate
      st.editBuffer = ""
    elif action == snaCancel:
      vm.setSearchQuery(st.searchBefore)
      st.inputMode = simNavigate
      st.editBuffer = ""
    elif action in {snaPrevItem, snaNextItem, snaPageUp, snaPageDown}:
      # Moving into the results ends the typing; the query stays.
      st.inputMode = simNavigate
      st.editBuffer = ""
      discard st.applySettingsNavAction(vm, action)
    return skoHandled
  of simNavigate:
    if character.len > 0:
      if isActivationKey(character):
        st.activateSelected(vm)
      elif character == SearchStartCharacter:
        st.startSearch(vm)
      else:
        st.startSearch(vm, character)
      return skoHandled
    if action == snaCancel:
      return skoClose
    discard st.applySettingsNavAction(vm, action)
    return skoHandled

proc applySettingsHit*(st: var GSettingsPaneState; vm: SettingsPageVM;
                       hit: GSettingsHitTarget): bool =
  if vm.isNil or hit.kind == gshNone:
    return false
  # A press elsewhere ends a text edit (unsaved) or a search (kept).
  if hit.kind notin {gshNone, gshBody} and st.inputMode != simNavigate:
    if st.inputMode == simEditValue: st.cancelEditing()
    else:
      st.inputMode = simNavigate
      st.editBuffer = ""
  case hit.kind
  of gshNone, gshBody: discard
  of gshCategory:
    st.selectCategoryFromKeys(vm, hit.category)
  of gshToggleModified:
    vm.toggleModifiedOnly()
    st.scrollTop = 0
    st.selectedRow = 0
  of gshResetAll:
    vm.resetAllSettings()
  of gshSearch:
    st.startSearch(vm)
  of gshRowSelect:
    st.selectedRow = hit.row
  of gshSettingToggle:
    st.selectedRow = hit.row
    let cur = vm.getSettingValue(hit.key).asBool()
    discard vm.setBoolSetting(hit.key, not cur)
  of gshSettingCycle:
    st.selectedRow = hit.row
    cycleEnumSetting(vm, hit.key)
  of gshSettingDecrement:
    st.selectedRow = hit.row
    let (found, desc) = descriptorByKey(hit.key)
    if found:
      let cur = vm.getSettingValue(hit.key).asInt(int(desc.defaultVal.intVal))
      discard vm.setIntSetting(hit.key, max(desc.minInt, cur - 1))
  of gshSettingIncrement:
    st.selectedRow = hit.row
    let (found, desc) = descriptorByKey(hit.key)
    if found:
      let cur = vm.getSettingValue(hit.key).asInt(int(desc.defaultVal.intVal))
      discard vm.setIntSetting(hit.key, min(desc.maxInt, cur + 1))
  of gshSettingEdit:
    st.selectedRow = hit.row
    discard st.startEditing(vm, hit.key)
  of gshSettingReset:
    st.selectedRow = hit.row
    discard vm.resetSetting(hit.key)
  of gshModalMode:
    st.selectedRow = 0
    vm.selectBaseKeymap(hit.mode)
  of gshPreset:
    st.selectedRow = 1
    discard vm.applyKeymapPreset(hit.presetId)
  of gshShortcutRecord:
    st.selectedRow = hit.row
    vm.startRecordingShortcut(hit.operation)
  of gshShortcutSave:
    discard vm.commitRecordedShortcut()
  of gshShortcutCancel:
    vm.cancelRecordingShortcut()
  of gshShortcutReset:
    st.selectedRow = hit.row
    vm.resetShortcut(hit.operation)
  of gshShortcutUnbind:
    st.selectedRow = hit.row
    vm.unbindShortcut(hit.operation)
  of gshConflictJump:
    vm.jumpToConflict(hit.operation)
    st.selectedRow = ShortcutHeaderRows
    st.scrollTop = 0
  true

# ---------------------------------------------------------------------------
# Drawing
# ---------------------------------------------------------------------------

proc addBox(r: GpuiRenderer; parent: GpuiElement; x, y, w, h: int;
            bg, borderColor: string; attrs: openArray[(string, string)] = @[]): GpuiElement =
  result = r.createElement("div")
  r.setAttribute(result, "style",
    "position:absolute;left:" & $x & "px;top:" & $y & "px;width:" & $w &
    "px;height:" & $h & "px;background:" & bg &
    (if borderColor.len > 0: ";border:1px solid " & borderColor else: ""))
  for (k, v) in attrs:
    r.setAttribute(result, k, v)
  r.appendChild(parent, result)

proc addLabel(r: GpuiRenderer; parent: GpuiElement; text, color: string;
              sizePx = 12; bold = false) =
  let el = r.createElement("span")
  r.setAttribute(el, "style",
    "color:" & color & ";font-size:" & $sizePx & "px" &
    (if bold: ";font-weight:600" else: ""))
  r.appendChild(el, r.createTextNode(text))
  r.appendChild(parent, el)

proc fieldText*(st: GSettingsPaneState; secret: bool): string =
  ## What an open field shows: the typed text, or one bullet per character
  ## of a secret's — never the secret itself.
  let shown = if secret: repeat("•", st.editBuffer.runeLen) else: st.editBuffer
  "[" & shown & "▏]"

proc headerText(vm: SettingsPageVM; st: GSettingsPaneState): tuple[text: string; danger: bool] =
  if vm.tomlParseError.val.len > 0:
    return ("Settings · " & vm.configFilePath.val & " · config.toml has errors", true)
  if vm.writeError.val.len > 0:
    return ("Settings · " & vm.configFilePath.val & " · NOT SAVED", true)
  ("Settings · " & vm.configFilePath.val & " · saved to disk", false)

proc drawSettingsLeaf*(r: GpuiRenderer; pane: GpuiElement; vm: SettingsPageVM;
                       st: var GSettingsPaneState; body: PxRect): GSettingsLayout =
  ## Render the GPUI Settings virtual file tab into `pane` from `vm`. Moves
  ## `st.scrollTop` so the selected row is drawn.
  if not vm.isNil:
    st.followSelection(vm, body)
  result = computeSettingsLayout(vm, st, body)
  if vm.isNil or pane.isNil:
    return
  let theme = gpuiSettingsTheme(st.isLightTheme)
  let themeTag = if theme.isLight: "light" else: "dark"
  r.setAttribute(pane, "data-ct-settings-leaf", "true")
  r.setAttribute(pane, "data-ct-settings-theme", themeTag)
  let root = addBox(r, pane, body.x, body.y, body.w, body.h, theme.bg, "", [
    ("data-ct-settings-leaf", "true"),
    ("data-ct-settings-theme", themeTag),
    ("data-ct-settings-category", $vm.activeCategory.val),
    ("data-ct-settings-mode", $vm.baseKeymap.val),
    ("data-ct-settings-preset", vm.activePreset.val),
    ("data-ct-settings-input", $st.inputMode),
    ("data-ct-settings-selected-row", $st.selectedRow),
    ("data-ct-settings-search", vm.searchQuery.val),
  ])
  result.root = root

  # Header: where the settings live and whether the last change was saved,
  # then the search field and the two header actions.
  let hdr = addBox(r, root, 0, 0, body.w, SettingsHeaderPx, theme.headerBg, theme.border, [
    ("data-ct-settings-header", "true"),
    ("data-ct-settings-saved", if vm.writeError.val.len == 0 and
                                  vm.tomlParseError.val.len == 0: "true"
                               else: "false")])
  let (hText, hDanger) = headerText(vm, st)
  addLabel(r, hdr, hText, if hDanger: theme.danger else: theme.text,
           sizePx = 13, bold = true)
  for t in result.targets:
    case t.kind
    of gshSearch:
      let searching = st.inputMode == simSearch
      let s = addBox(r, root, t.rect.x - body.x, t.rect.y - body.y, t.rect.w,
                     t.rect.h, theme.cardBg,
                     if searching: theme.accent else: theme.border,
                     [("data-ct-settings-search-field",
                       if searching: "editing" else: "idle")])
      addLabel(r, s,
               if searching: "Search: " & st.fieldText(false)
               elif vm.searchQuery.val.len > 0: "Search: " & vm.searchQuery.val
               else: "Search settings (type or /)",
               if searching or vm.searchQuery.val.len > 0: theme.text
               else: theme.mutedText, sizePx = 12)
    of gshToggleModified:
      let b = addBox(r, root, t.rect.x - body.x, t.rect.y - body.y, t.rect.w,
                     t.rect.h, if vm.showModifiedOnly.val: theme.accentBg
                               else: theme.cardBg, theme.border,
                     [("data-ct-settings-action", "modified-only")])
      addLabel(r, b, "Modified (" & $vm.modifiedCount.val & ")", theme.text,
               sizePx = 11)
    of gshResetAll:
      let b = addBox(r, root, t.rect.x - body.x, t.rect.y - body.y, t.rect.w,
                     t.rect.h, theme.cardBg, theme.border,
                     [("data-ct-settings-action", "reset-all")])
      addLabel(r, b, "Reset all", theme.text, sizePx = 11)
    else: discard

  # Sidebar
  let side = addBox(r, root, 0, SettingsHeaderPx, result.sidebar.w, result.sidebar.h,
                    theme.sidebarBg, theme.border, [("data-ct-settings-sidebar", "true")])
  let counts = vm.categoryCounts.val
  var cy = SettingsPadPx
  for cat in SettingsCategoryId:
    let active = cat == vm.activeCategory.val
    let info = AllSettingsCategories[cat]
    let row = addBox(r, side, 6, cy, max(20, result.sidebar.w - 12), SettingsCatRowPx - 2,
                     if active: theme.accentBg else: theme.sidebarBg,
                     if active: theme.accent else: "",
                     [("data-ct-settings-cat", $cat),
                      ("data-ct-selected", if active: "true" else: "false")])
    addLabel(r, row, info.shortLabel & " (" & $counts.getOrDefault(cat, 0) & ")",
             theme.text, sizePx = 12, bold = active)
    cy += SettingsCatRowPx

  # Main area
  let mainNode = addBox(r, root, result.sidebar.w, SettingsHeaderPx,
                        result.main.w, result.main.h, theme.bg, "",
                        [("data-ct-settings-main", "true")])
  let catInfo = AllSettingsCategories[vm.activeCategory.val]
  let titleBox = addBox(r, mainNode, SettingsPadPx, SettingsPadPx,
                        max(80, result.main.w - SettingsPadPx * 2), 24, theme.bg, "")
  addLabel(r, titleBox, catInfo.label, theme.text, sizePx = 15, bold = true)

  var my = SettingsPadPx + 26
  let mainInnerW = max(120, result.main.w - SettingsPadPx * 2)

  # The banner: what the page could not do, never hidden behind "saved".
  for i, line in bannerLines(vm):
    let b = addBox(r, mainNode, SettingsPadPx, my, mainInnerW,
                   SettingsBannerLinePx - 2,
                   if line.danger: theme.dangerBg else: theme.accentBg, "",
                   [("data-ct-settings-banner", $i)])
    addLabel(r, b, line.text, if line.danger: theme.danger else: theme.text,
             sizePx = 11)
    my += SettingsBannerLinePx

  if vm.isShortcutsPage:
    # Modal modes (row 0)
    let modeSelected = st.selectedRow == 0
    let modeW = max(80, (mainInnerW - 18) div AllModalModes.len)
    for i, info in AllModalModes:
      let active = info.mode == vm.baseKeymap.val
      let mBox = addBox(r, mainNode, SettingsPadPx + i * (modeW + 6), my, modeW, 28,
                        if active: theme.accent else: theme.cardBg,
                        if modeSelected: theme.accentText
                        elif active: theme.accent else: theme.border,
                        [("data-ct-kb-mode", info.id),
                         ("data-ct-active", if active: "true" else: "false"),
                         ("data-ct-selected", if modeSelected and active: "true"
                                              else: "false")])
      addLabel(r, mBox, info.label,
               if active: theme.accentText else: theme.text, sizePx = 12, bold = active)
    my += 38

    # Presets (row 1)
    let presetSelected = st.selectedRow == 1
    let presetW = max(80, (mainInnerW - 24) div AllKeymapPresets.len)
    for i, preset in AllKeymapPresets:
      let active = preset.id == vm.activePreset.val
      let pBox = addBox(r, mainNode, SettingsPadPx + i * (presetW + 6), my, presetW, 26,
                        if active: theme.accentBg else: theme.cardBg,
                        if presetSelected or active: theme.accent else: theme.border,
                        [("data-ct-kb-preset", preset.id),
                         ("data-ct-selected", if presetSelected and active: "true"
                                              else: "false")])
      addLabel(r, pBox, preset.label, theme.text, sizePx = 11, bold = active)
    my += 36

    if vm.recordingOperation.val.len > 0:
      let recBox = addBox(r, mainNode, SettingsPadPx, my, mainInnerW, 30,
                          theme.accentBg, theme.accent,
                          [("data-ct-kb-recording", vm.recordingOperation.val)])
      let chTxt = if vm.recordedChords.val.len > 0: vm.recordedChords.val.join(" ")
                  else: "Waiting for key…"
      addLabel(r, recBox, "Recording " & vm.recordingOperation.val & ": " &
               chTxt & "   (Enter saves · Esc cancels)",
               theme.text, sizePx = 12, bold = true)
      my += 34

    let rows = vm.shortcutRows.val
    let startIdx = clamp(st.scrollTop, 0, max(0, rows.len - 1))
    for i in startIdx ..< rows.len:
      if my + SettingsKbRowPx > result.main.h:
        break
      let row = rows[i]
      let selected = st.selectedRow == ShortcutHeaderRows + i
      let rBox = addBox(r, mainNode, SettingsPadPx, my, mainInnerW, SettingsKbRowPx - 2,
                        if row.conflicts.len > 0: theme.dangerBg
                        elif selected: theme.accentBg else: theme.cardBg,
                        if selected or row.isHighlighted: theme.accent else: theme.border,
                        [("data-ct-kb-row", row.operation),
                         ("data-ct-kb-chord", row.chordText),
                         ("data-ct-selected", if selected: "true" else: "false")])
      let chordShow = if row.chordText.len > 0: "[" & row.chordText & "]" else: "(unbound)"
      addLabel(r, rBox, row.label & "  " & chordShow & "  (" & row.source & ")",
               theme.text, sizePx = 12, bold = row.isCustom)
      my += SettingsKbRowPx
  else:
    let items = vm.visibleItems.val
    let startIdx = clamp(st.scrollTop, 0, max(0, items.len - 1))
    for i in startIdx ..< items.len:
      if my + SettingsItemRowPx > result.main.h:
        break
      let item = items[i]
      let d = item.descriptor
      let selected = st.selectedRow == i
      let editing = selected and st.inputMode == simEditValue and
                    st.editKey == d.key
      let error = if editing and st.editError.len > 0: st.editError
                  else: item.validationError
      let card = addBox(r, mainNode, SettingsPadPx, my, mainInnerW, SettingsItemRowPx - 4,
                        if selected: theme.accentBg else: theme.cardBg,
                        if error.len > 0: theme.danger
                        elif selected or item.isModified: theme.accent
                        else: theme.border,
                        [("data-ct-setting-row", d.key),
                         ("data-ct-setting-modified", if item.isModified: "true" else: "false"),
                         ("data-ct-setting-apply", $item.applyMode),
                         ("data-ct-selected", if selected: "true" else: "false"),
                         ("data-ct-setting-editing", if editing: "true" else: "false")])
      let valStr = if editing: st.fieldText(d.secret) else: item.displayValue
      let hint = applyHint(item.applyMode)
      addLabel(r, card, d.title & " (" & d.key & ") = " & valStr &
               (if hint.len > 0: "   · " & hint else: ""),
               theme.text, sizePx = 12, bold = item.isModified)
      if error.len > 0:
        let e = r.createElement("span")
        r.setAttribute(e, "data-ct-setting-error", d.key)
        r.setAttribute(e, "style", "color:" & theme.danger & ";font-size:11px")
        r.appendChild(e, r.createTextNode("  " & error))
        r.appendChild(card, e)
      my += SettingsItemRowPx
