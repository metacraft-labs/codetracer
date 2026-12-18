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
##   mode, and live shortcut update without a GPU display.
## - Zero raw key-name switches (IR-1 compliant): keyboard navigation enters
##   through semantic `SettingsNavAction` values from the keymap router.

import std/[strutils, tables]

import isonim_gpui/renderer
import isonim/core/signals

import codetracer_embed
import ./window_geometry
import ./chrome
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

  GSettingsPaneState* = object
    scrollTop*: int
    selectedRow*: int
    isLightTheme*: bool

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
    gshModalMode
    gshPreset
    gshShortcutRecord
    gshShortcutSave
    gshShortcutCancel
    gshShortcutReset
    gshConflictJump

  GSettingsHitTarget* = object
    rect*: PxRect
    kind*: GSettingsHitKind
    category*: SettingsCategoryId
    key*: string
    mode*: BaseKeymap
    presetId*: string
    operation*: string

  GSettingsLayout* = object
    body*: PxRect
    header*: PxRect
    sidebar*: PxRect
    main*: PxRect
    targets*: seq[GSettingsHitTarget]

  SettingsNavAction* = enum
    snaPrevCategory
    snaNextCategory
    snaPrevItem
    snaNextItem
    snaActivateItem
    snaResetItem

const
  SettingsHeaderPx* = 36
  SettingsSidebarPx* = 210
  SettingsCatRowPx* = 28
  SettingsItemRowPx* = 52
  SettingsKbRowPx* = 30
  SettingsPadPx* = 10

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
  GSettingsPaneState(scrollTop: 0, selectedRow: 0, isLightTheme: isLight)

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

  # Header action pills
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

  var my = result.main.y + SettingsPadPx + 26
  let mainInnerW = max(120, result.main.w - SettingsPadPx * 2)

  if vm.activeCategory.val == scKeyboardShortcuts:
    # Modal mode buttons
    let modeW = max(80, (mainInnerW - 18) div AllModalModes.len)
    for i, info in AllModalModes:
      result.targets.add GSettingsHitTarget(
        rect: PxRect(x: result.main.x + SettingsPadPx + i * (modeW + 6),
                     y: my, w: modeW, h: 28),
        kind: gshModalMode, mode: info.mode)
    my += 38

    # Preset buttons
    let presetW = max(80, (mainInnerW - 24) div AllKeymapPresets.len)
    for i, preset in AllKeymapPresets:
      result.targets.add GSettingsHitTarget(
        rect: PxRect(x: result.main.x + SettingsPadPx + i * (presetW + 6),
                     y: my, w: presetW, h: 26),
        kind: gshPreset, presetId: preset.id)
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
      if my + SettingsKbRowPx > result.main.y + result.main.h:
        break
      let row = rows[i]
      let recRect = PxRect(x: result.main.x + result.main.w - SettingsPadPx - 70,
                           y: my + 3, w: 66, h: 22)
      result.targets.add GSettingsHitTarget(
        rect: recRect, kind: gshShortcutRecord, operation: row.operation)
      if row.isCustom:
        result.targets.add GSettingsHitTarget(
          rect: PxRect(x: recRect.x - 62, y: my + 3, w: 56, h: 22),
          kind: gshShortcutReset, operation: row.operation)
      my += SettingsKbRowPx
  else:
    let items = vm.visibleItems.val
    let startIdx = clamp(st.scrollTop, 0, max(0, items.len - 1))
    for i in startIdx ..< items.len:
      if my + SettingsItemRowPx > result.main.y + result.main.h:
        break
      let item = items[i]
      let d = item.descriptor
      let rightX = result.main.x + result.main.w - SettingsPadPx
      if item.isModified:
        result.targets.add GSettingsHitTarget(
          rect: PxRect(x: rightX - 56, y: my + 12, w: 52, h: 24),
          kind: gshSettingReset, key: d.key)
      let ctrlRight = if item.isModified: rightX - 64 else: rightX
      case d.kind
      of svkBool:
        result.targets.add GSettingsHitTarget(
          rect: PxRect(x: ctrlRight - 72, y: my + 12, w: 72, h: 24),
          kind: gshSettingToggle, key: d.key)
      of svkEnum:
        result.targets.add GSettingsHitTarget(
          rect: PxRect(x: ctrlRight - 140, y: my + 12, w: 140, h: 24),
          kind: gshSettingCycle, key: d.key)
      of svkInt:
        result.targets.add GSettingsHitTarget(
          rect: PxRect(x: ctrlRight - 104, y: my + 12, w: 28, h: 24),
          kind: gshSettingDecrement, key: d.key)
        result.targets.add GSettingsHitTarget(
          rect: PxRect(x: ctrlRight - 28, y: my + 12, w: 28, h: 24),
          kind: gshSettingIncrement, key: d.key)
      else:
        discard
      my += SettingsItemRowPx

proc hitTestSettingsLeaf*(layout: GSettingsLayout; x, y: int): GSettingsHitTarget =
  for t in layout.targets:
    if x >= t.rect.x and x < t.rect.x + t.rect.w and
       y >= t.rect.y and y < t.rect.y + t.rect.h:
      return t
  GSettingsHitTarget(kind: gshNone)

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
  discard vm.setStringSetting(key, desc.options[nextIdx].value)

proc applySettingsHit*(st: var GSettingsPaneState; vm: SettingsPageVM;
                       hit: GSettingsHitTarget): bool =
  if vm.isNil or hit.kind == gshNone:
    return false
  case hit.kind
  of gshNone: return false
  of gshCategory:
    vm.selectCategory(hit.category)
    st.scrollTop = 0
    st.selectedRow = 0
  of gshToggleModified:
    vm.toggleModifiedOnly()
    st.scrollTop = 0
  of gshResetAll:
    vm.resetAllSettings()
  of gshSettingToggle:
    let cur = vm.getSettingValue(hit.key).asBool()
    discard vm.setBoolSetting(hit.key, not cur)
  of gshSettingCycle:
    cycleEnumSetting(vm, hit.key)
  of gshSettingDecrement:
    let (found, desc) = descriptorByKey(hit.key)
    if found:
      let cur = vm.getSettingValue(hit.key).asInt(int(desc.defaultVal.intVal))
      discard vm.setIntSetting(hit.key, max(desc.minInt, cur - 1))
  of gshSettingIncrement:
    let (found, desc) = descriptorByKey(hit.key)
    if found:
      let cur = vm.getSettingValue(hit.key).asInt(int(desc.defaultVal.intVal))
      discard vm.setIntSetting(hit.key, min(desc.maxInt, cur + 1))
  of gshSettingReset:
    discard vm.resetSetting(hit.key)
  of gshModalMode:
    vm.selectBaseKeymap(hit.mode)
  of gshPreset:
    discard vm.applyKeymapPreset(hit.presetId)
  of gshShortcutRecord:
    vm.startRecordingShortcut(hit.operation)
  of gshShortcutSave:
    discard vm.commitRecordedShortcut()
  of gshShortcutCancel:
    vm.cancelRecordingShortcut()
  of gshShortcutReset:
    vm.resetShortcut(hit.operation)
  of gshConflictJump:
    vm.jumpToConflict(hit.operation)
  true

proc applySettingsNavAction*(st: var GSettingsPaneState; vm: SettingsPageVM;
                             action: SettingsNavAction): bool =
  if vm.isNil:
    return false
  case action
  of snaPrevCategory:
    let cur = ord(vm.activeCategory.val)
    let prev = if cur <= 0: ord(SettingsCategoryId.high) else: cur - 1
    vm.selectCategory(SettingsCategoryId(prev))
    st.scrollTop = 0
    st.selectedRow = 0
  of snaNextCategory:
    let cur = ord(vm.activeCategory.val)
    let next = (cur + 1) mod (ord(SettingsCategoryId.high) + 1)
    vm.selectCategory(SettingsCategoryId(next))
    st.scrollTop = 0
    st.selectedRow = 0
  of snaPrevItem:
    st.selectedRow = max(0, st.selectedRow - 1)
    if st.selectedRow < st.scrollTop:
      st.scrollTop = st.selectedRow
  of snaNextItem:
    let maxRows =
      if vm.activeCategory.val == scKeyboardShortcuts: vm.shortcutRows.val.len
      else: vm.visibleItems.val.len
    if maxRows > 0:
      st.selectedRow = min(maxRows - 1, st.selectedRow + 1)
  of snaActivateItem:
    if vm.activeCategory.val == scKeyboardShortcuts:
      let rows = vm.shortcutRows.val
      if st.selectedRow >= 0 and st.selectedRow < rows.len:
        vm.startRecordingShortcut(rows[st.selectedRow].operation)
    else:
      let items = vm.visibleItems.val
      if st.selectedRow >= 0 and st.selectedRow < items.len:
        let d = items[st.selectedRow].descriptor
        case d.kind
        of svkBool:
          let cur = items[st.selectedRow].value.asBool()
          discard vm.setBoolSetting(d.key, not cur)
        of svkEnum:
          cycleEnumSetting(vm, d.key)
        else:
          discard
  of snaResetItem:
    if vm.activeCategory.val == scKeyboardShortcuts:
      let rows = vm.shortcutRows.val
      if st.selectedRow >= 0 and st.selectedRow < rows.len:
        vm.resetShortcut(rows[st.selectedRow].operation)
    else:
      let items = vm.visibleItems.val
      if st.selectedRow >= 0 and st.selectedRow < items.len:
        discard vm.resetSetting(items[st.selectedRow].descriptor.key)
  true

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

proc drawSettingsLeaf*(r: GpuiRenderer; pane: GpuiElement; vm: SettingsPageVM;
                       st: GSettingsPaneState; body: PxRect): GSettingsLayout =
  ## Render the GPUI Settings virtual file tab into `pane` from `vm`.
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
  ])

  # Header
  let hdr = addBox(r, root, 0, 0, body.w, SettingsHeaderPx, theme.headerBg, theme.border, [
    ("data-ct-settings-header", "true")
  ])
  let syncText =
    if vm.tomlParseError.val.len > 0: "TOML error: " & vm.tomlParseError.val
    else: "Settings · " & vm.configFilePath.val & " · Live TOML synced"
  addLabel(r, hdr, syncText,
           if vm.tomlParseError.val.len > 0: theme.danger else: theme.text,
           sizePx = 13, bold = true)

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

  if vm.activeCategory.val == scKeyboardShortcuts:
    # Modal modes
    let modeW = max(80, (mainInnerW - 18) div AllModalModes.len)
    for i, info in AllModalModes:
      let active = info.mode == vm.baseKeymap.val
      let mBox = addBox(r, mainNode, SettingsPadPx + i * (modeW + 6), my, modeW, 28,
                        if active: theme.accent else: theme.cardBg,
                        if active: theme.accent else: theme.border,
                        [("data-ct-kb-mode", info.id),
                         ("data-ct-active", if active: "true" else: "false")])
      addLabel(r, mBox, info.label,
               if active: theme.accentText else: theme.text, sizePx = 12, bold = active)
    my += 38

    # Presets
    let presetW = max(80, (mainInnerW - 24) div AllKeymapPresets.len)
    for i, preset in AllKeymapPresets:
      let active = preset.id == vm.activePreset.val
      let pBox = addBox(r, mainNode, SettingsPadPx + i * (presetW + 6), my, presetW, 26,
                        if active: theme.accentBg else: theme.cardBg,
                        if active: theme.accent else: theme.border,
                        [("data-ct-kb-preset", preset.id)])
      addLabel(r, pBox, preset.label, theme.text, sizePx = 11, bold = active)
    my += 36

    if vm.recordingOperation.val.len > 0:
      let recBox = addBox(r, mainNode, SettingsPadPx, my, mainInnerW, 30,
                          theme.accentBg, theme.accent,
                          [("data-ct-kb-recording", vm.recordingOperation.val)])
      let chTxt = if vm.recordedChords.val.len > 0: vm.recordedChords.val.join(" ")
                  else: "Waiting for key…"
      addLabel(r, recBox, "Recording " & vm.recordingOperation.val & ": " & chTxt,
               theme.text, sizePx = 12, bold = true)
      my += 34

    let rows = vm.shortcutRows.val
    let startIdx = clamp(st.scrollTop, 0, max(0, rows.len - 1))
    for i in startIdx ..< rows.len:
      if my + SettingsKbRowPx > result.main.h:
        break
      let row = rows[i]
      let rBox = addBox(r, mainNode, SettingsPadPx, my, mainInnerW, SettingsKbRowPx - 2,
                        if row.conflicts.len > 0: theme.dangerBg else: theme.cardBg,
                        if row.isHighlighted: theme.accent else: theme.border,
                        [("data-ct-kb-row", row.operation),
                         ("data-ct-kb-chord", row.chordText)])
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
      let card = addBox(r, mainNode, SettingsPadPx, my, mainInnerW, SettingsItemRowPx - 4,
                        theme.cardBg,
                        if item.isModified: theme.accent else: theme.border,
                        [("data-ct-setting-row", d.key),
                         ("data-ct-setting-modified", if item.isModified: "true" else: "false")])
      let valStr = formatTomlValue(item.value)
      addLabel(r, card, d.title & " (" & d.key & ") = " & valStr,
               theme.text, sizePx = 12, bold = item.isModified)
      my += SettingsItemRowPx
