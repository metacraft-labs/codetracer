## tui/settings_view.nim — Thin Unicode box-drawing TUI view for CodeTracer's
## Settings virtual file tab (`CFG-AREQ1`..`CFG-AREQ4`), bound directly to the
## shared headless `SettingsPageVM` (`codetracer_embed`).
##
## Architectural invariants:
## - Holds zero config schema, zero TOML serialization, and zero keymap
##   resolution logic — reads and mutates exclusively through `SettingsPageVM`.
## - Supports both Dark and Light terminal themes cleanly via `TuiSettingsTheme`.
## - Zero raw key-name switches (IR-1 compliant): input enters via semantic
##   `TuiSettingsAction` values produced by the shared keymap router.

import std/[strutils, tables, unicode]

import isonim/core/signals
import codetracer_embed
export codetracer_embed

type
  TuiSettingsTheme* = object
    isLight*: bool
    name*: string
    accentPrefix*: string
    borderChars*: tuple[h, v, tl, tr, bl, br, tee: string]

  TuiSettingsViewState* = object
    scrollTop*: int
    selectedRow*: int
    viewportRows*: int
    isLightTheme*: bool

  TuiSettingsFrame* = object
    width*: int
    height*: int
    themeName*: string
    headerLine*: string
    sidebarLines*: seq[string]
    bodyLines*: seq[string]
    footerLine*: string
    lines*: seq[string]

  TuiSettingsAction* = enum
    tsaPrevCategory
    tsaNextCategory
    tsaPrevRow
    tsaNextRow
    tsaActivate
    tsaDecrement
    tsaIncrement
    tsaReset
    tsaToggleModified
    tsaCycleModalMode
    tsaCyclePreset
    tsaStartRecord
    tsaCommitRecord
    tsaCancelRecord

proc tuiSettingsTheme*(isLight: bool): TuiSettingsTheme =
  TuiSettingsTheme(
    isLight: isLight,
    name: if isLight: "default_white" else: "default_dark",
    accentPrefix: if isLight: "▸ " else: "▶ ",
    borderChars: (h: "─", v: "│", tl: "┌", tr: "┐", bl: "└", br: "┘", tee: "┬"))

proc initTuiSettingsViewState*(viewportRows = 18; isLight = false): TuiSettingsViewState =
  TuiSettingsViewState(scrollTop: 0, selectedRow: 0,
                       viewportRows: max(4, viewportRows),
                       isLightTheme: isLight)

proc fitCols(s: string; width: int): string =
  if width <= 0:
    return ""
  let rs = toRunes(s)
  if rs.len == width:
    return s
  if rs.len < width:
    return s & repeat(" ", width - rs.len)
  if width == 1:
    return "…"
  var cut = newSeq[Rune](width - 1)
  for i in 0 ..< width - 1:
    cut[i] = rs[i]
  $cut & "…"

proc cycleEnum(vm: SettingsPageVM; key: string) =
  let (found, desc) = descriptorByKey(key)
  if not found or desc.options.len == 0:
    return
  let cur = vm.getSettingValue(key).asString(desc.defaultVal.strVal)
  var idx = 0
  for i, o in desc.options:
    if o.value == cur:
      idx = i
      break
  discard vm.setStringSetting(key, desc.options[(idx + 1) mod desc.options.len].value)

proc applyTuiSettingsAction*(st: var TuiSettingsViewState; vm: SettingsPageVM;
                             action: TuiSettingsAction): bool =
  if vm.isNil:
    return false
  case action
  of tsaPrevCategory:
    let cur = ord(vm.activeCategory.val)
    let prev = if cur <= 0: ord(SettingsCategoryId.high) else: cur - 1
    vm.selectCategory(SettingsCategoryId(prev))
    st.scrollTop = 0
    st.selectedRow = 0
  of tsaNextCategory:
    let cur = ord(vm.activeCategory.val)
    let next = (cur + 1) mod (ord(SettingsCategoryId.high) + 1)
    vm.selectCategory(SettingsCategoryId(next))
    st.scrollTop = 0
    st.selectedRow = 0
  of tsaPrevRow:
    st.selectedRow = max(0, st.selectedRow - 1)
    if st.selectedRow < st.scrollTop:
      st.scrollTop = st.selectedRow
  of tsaNextRow:
    let count =
      if vm.activeCategory.val == scKeyboardShortcuts: vm.shortcutRows.val.len
      else: vm.visibleItems.val.len
    if count > 0:
      st.selectedRow = min(count - 1, st.selectedRow + 1)
      if st.selectedRow >= st.scrollTop + st.viewportRows:
        st.scrollTop = st.selectedRow - st.viewportRows + 1
  of tsaActivate:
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
          discard vm.setBoolSetting(d.key, not items[st.selectedRow].value.asBool())
        of svkEnum:
          cycleEnum(vm, d.key)
        of svkKeyValueMap:
          vm.selectCategory(scKeyboardShortcuts)
          st.scrollTop = 0
          st.selectedRow = 0
        else:
          discard
  of tsaDecrement:
    if vm.activeCategory.val != scKeyboardShortcuts:
      let items = vm.visibleItems.val
      if st.selectedRow >= 0 and st.selectedRow < items.len:
        let d = items[st.selectedRow].descriptor
        if d.kind == svkInt:
          let cur = items[st.selectedRow].value.asInt(int(d.defaultVal.intVal))
          discard vm.setIntSetting(d.key, max(d.minInt, cur - 1))
  of tsaIncrement:
    if vm.activeCategory.val != scKeyboardShortcuts:
      let items = vm.visibleItems.val
      if st.selectedRow >= 0 and st.selectedRow < items.len:
        let d = items[st.selectedRow].descriptor
        if d.kind == svkInt:
          let cur = items[st.selectedRow].value.asInt(int(d.defaultVal.intVal))
          discard vm.setIntSetting(d.key, min(d.maxInt, cur + 1))
  of tsaReset:
    if vm.activeCategory.val == scKeyboardShortcuts:
      let rows = vm.shortcutRows.val
      if st.selectedRow >= 0 and st.selectedRow < rows.len:
        vm.resetShortcut(rows[st.selectedRow].operation)
    else:
      let items = vm.visibleItems.val
      if st.selectedRow >= 0 and st.selectedRow < items.len:
        discard vm.resetSetting(items[st.selectedRow].descriptor.key)
  of tsaToggleModified:
    vm.toggleModifiedOnly()
    st.scrollTop = 0
    st.selectedRow = 0
  of tsaCycleModalMode:
    let modes = [bkCua, bkVim, bkKakoune, bkEmacs]
    var idx = 0
    for i, m in modes:
      if m == vm.baseKeymap.val:
        idx = i
        break
    vm.selectBaseKeymap(modes[(idx + 1) mod modes.len])
  of tsaCyclePreset:
    var idx = 0
    for i, p in AllKeymapPresets:
      if p.id == vm.activePreset.val:
        idx = i
        break
    let next = AllKeymapPresets[(idx + 1) mod AllKeymapPresets.len]
    discard vm.applyKeymapPreset(next.id)
  of tsaStartRecord:
    if vm.activeCategory.val == scKeyboardShortcuts:
      let rows = vm.shortcutRows.val
      if st.selectedRow >= 0 and st.selectedRow < rows.len:
        vm.startRecordingShortcut(rows[st.selectedRow].operation)
  of tsaCommitRecord:
    discard vm.commitRecordedShortcut()
  of tsaCancelRecord:
    vm.cancelRecordingShortcut()
  true

proc renderTuiSettings*(vm: SettingsPageVM; st: TuiSettingsViewState;
                        width = 100; height = 24): TuiSettingsFrame =
  ## Render the Settings virtual file tab into deterministic Unicode lines
  ## suitable for terminal emission and headless cross-frontend testing.
  let w = max(48, width)
  let h = max(10, height)
  let theme = tuiSettingsTheme(st.isLightTheme)
  result = TuiSettingsFrame(width: w, height: h, themeName: theme.name)
  if vm.isNil:
    result.lines = @["(no SettingsPageVM attached)"]
    return

  let syncStatus =
    if vm.tomlParseError.val.len > 0: "⚠ TOML ERR: " & vm.tomlParseError.val
    else: "● Live TOML synced (rev " & $vm.configRevision.val & ")"
  let searchBadge =
    if vm.searchQuery.val.len > 0: "  Search: \"" & vm.searchQuery.val & "\""
    else: ""
  result.headerLine = fitCols(
    "⚙ Settings [" & vm.configFilePath.val & "]  " & syncStatus &
    "  Mod:" & $vm.modifiedCount.val & searchBadge, w)

  let sideW = min(24, max(18, w div 4))
  let mainW = max(24, w - sideW - 3)
  let bodyRows = max(4, h - 3)

  # Build sidebar lines
  let counts = vm.categoryCounts.val
  for cat in SettingsCategoryId:
    let info = AllSettingsCategories[cat]
    let prefix = if cat == vm.activeCategory.val: theme.accentPrefix else: "  "
    let line = prefix & info.shortLabel & " (" & $counts.getOrDefault(cat, 0) & ")"
    result.sidebarLines.add fitCols(line, sideW)
  while result.sidebarLines.len < bodyRows:
    result.sidebarLines.add repeat(" ", sideW)

  # Build main pane lines
  let catInfo = AllSettingsCategories[vm.activeCategory.val]
  result.bodyLines.add fitCols("■ " & catInfo.label & " — " & catInfo.description, mainW)

  if vm.activeCategory.val == scKeyboardShortcuts:
    var modeParts: seq[string] = @[]
    for m in AllModalModes:
      modeParts.add(if m.mode == vm.baseKeymap.val: "[" & m.id.toUpperAscii() & "*]" else: " " & m.id & " ")
    result.bodyLines.add fitCols("Mode: " & modeParts.join(" "), mainW)

    var presetParts: seq[string] = @[]
    for p in AllKeymapPresets:
      presetParts.add(if p.id == vm.activePreset.val: "[" & p.id & "*]" else: " " & p.id & " ")
    result.bodyLines.add fitCols("Preset: " & presetParts.join(" "), mainW)

    if vm.recordingOperation.val.len > 0:
      let ch = if vm.recordedChords.val.len > 0: vm.recordedChords.val.join(" ") else: "…"
      let cWarn = if vm.recordingConflicts.val.len > 0:
                    "  ⚠ CONFLICTS: " & vm.recordingConflicts.val[0].operation
                  else: ""
      result.bodyLines.add fitCols(
        "● RECORDING " & vm.recordingOperation.val & ": [" & ch & "]" & cWarn, mainW)

    let rows = vm.shortcutRows.val
    let startIdx = clamp(st.scrollTop, 0, max(0, rows.len - 1))
    var idx = startIdx
    while result.bodyLines.len < bodyRows and idx < rows.len:
      let row = rows[idx]
      let sel = if idx == st.selectedRow: theme.accentPrefix else: "  "
      let ch = if row.chordText.len > 0: "[" & row.chordText & "]" else: "(unbound)"
      let cTag = if row.conflicts.len > 0: " ⚠" else: ""
      result.bodyLines.add fitCols(
        sel & row.label & "  " & ch & cTag & "  (" & row.source & ")", mainW)
      inc idx
  else:
    let items = vm.visibleItems.val
    if items.len == 0:
      result.bodyLines.add fitCols("  (No settings match filter)", mainW)
    else:
      let startIdx = clamp(st.scrollTop, 0, max(0, items.len - 1))
      var idx = startIdx
      while result.bodyLines.len < bodyRows and idx < items.len:
        let item = items[idx]
        let d = item.descriptor
        let sel = if idx == st.selectedRow: theme.accentPrefix else: "  "
        let modMark = if item.isModified: "[M] " else: "    "
        let valDisplay =
          case d.kind
          of svkBool: (if item.value.asBool(): "[● ON ]" else: "[○ OFF]")
          of svkEnum: "◂ " & item.value.asString() & " ▸"
          of svkInt: "[- " & $item.value.asInt() & " +]"
          else: formatTomlValue(item.value)
        result.bodyLines.add fitCols(
          sel & modMark & d.title & " (" & d.key & "): " & valDisplay, mainW)
        inc idx

  while result.bodyLines.len < bodyRows:
    result.bodyLines.add repeat(" ", mainW)

  result.footerLine = fitCols(
    "Theme: " & theme.name & " | Tab/Shift+Tab: Category | j/k: Navigate | Enter: Edit/Record | r: Reset | m: Mode | p: Preset",
    w)

  # Assemble full frame lines
  result.lines = @[
    result.headerLine,
    repeat(theme.borderChars.h, sideW) & theme.borderChars.tee &
      repeat(theme.borderChars.h, max(1, w - sideW - 1))
  ]
  for i in 0 ..< bodyRows:
    result.lines.add result.sidebarLines[i] & " " & theme.borderChars.v & " " & result.bodyLines[i]
  result.lines.add result.footerLine

proc renderText*(frame: TuiSettingsFrame): string =
  frame.lines.join("\n")
