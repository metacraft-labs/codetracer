## tui/settings_view.nim — Thin Unicode box-drawing TUI view for CodeTracer's
## Settings virtual file tab (`CFG-AREQ1`..`CFG-AREQ4`), bound directly to the
## shared headless `SettingsPageVM` (`codetracer_embed`).
##
## Architectural invariants:
## - Holds zero config schema, zero TOML serialization, and zero keymap
##   resolution logic — reads and mutates exclusively through `SettingsPageVM`.
## - Supports both Dark and Light terminal themes cleanly via `TuiSettingsTheme`.
## - Zero raw key-name switches (IR-1): a key arrives as what the keymap
##   router RESOLVED it to — an operation (`palette.focus-next`,
##   `input.commit`, `palette.close`, `input.delete-backward`, …) or a typed
##   character — through `handleTuiSettingsKey`, the one entry the runtime
##   (`app/runtime.handleTokenUnwatched`) calls while the tab is open. The
##   runtime never lets a key it hands here reach the editor underneath.
## - A secret setting (`agentHarbor.apiKey`) is never drawn in clear text:
##   rows show the VM's masked `displayValue`, and while one is being edited
##   the typed text is drawn as `*`s.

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

  TuiSettingsInputMode* = enum
    timBrowse = "browse"
      ## Moving between categories and rows; single keys act on the row.
    timEditField = "edit"
      ## Typing a number, a string or a string list into `editBuffer`.
    timSearch = "search"
      ## Typing the search query (`SettingsPageVM.setSearchQuery`).

  TuiSettingsViewState* = object
    scrollTop*: int
    selectedRow*: int
    viewportRows*: int
    isLightTheme*: bool
    inputMode*: TuiSettingsInputMode
    editKey*: string
      ## The setting being typed into (`timEditField`).
    editBuffer*: string
    editSecret*: bool
      ## The edited setting is a secret: its text is drawn as `*`s.
    message*: string
      ## The last refusal this view made itself (a number that does not
      ## parse); the VM's own errors are read from the VM.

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
    tsaPageUp
    tsaPageDown
    tsaFirstRow
    tsaLastRow
    tsaUnbind

  TuiSettingsKeyOutcome* = enum
    tskConsumed = "consumed"
      ## The key was the Settings tab's (whether or not it changed anything).
    tskClose = "close"
      ## Close the tab (Escape when idle, `q`).
    tskCommandLine = "command-line"
      ## Open the runtime's command line (`:`), e.g. for `:settings close`.
    tskPassThrough = "pass-through"
      ## A window-level operation (quit, the palette): the caller runs it.

const
  ApplyRestartHint* = "⟳ restart"
    ## Shown beside a setting that is saved now but read at the next start.
  ApplyUnsupportedHint* = "✕ not in terminal"
    ## Shown beside a setting this front end does not implement.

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

proc dropLastRune(s: string): string =
  ## `s` without its last UTF-8 character.
  if s.len == 0:
    return s
  let rs = toRunes(s)
  $rs[0 ..< rs.len - 1]

proc rowCount*(vm: SettingsPageVM): int =
  ## How many rows the active category lists (shortcut rows on Keyboard
  ## Shortcuts, settings elsewhere).
  if vm.activeCategory.val == scKeyboardShortcuts: vm.shortcutRows.val.len
  else: vm.visibleItems.val.len

proc selectedItem(st: TuiSettingsViewState; vm: SettingsPageVM):
    tuple[ok: bool; item: SettingItemState] =
  if vm.activeCategory.val == scKeyboardShortcuts:
    return (false, SettingItemState())
  let items = vm.visibleItems.val
  if st.selectedRow >= 0 and st.selectedRow < items.len:
    return (true, items[st.selectedRow])
  (false, SettingItemState())

proc selectedShortcut(st: TuiSettingsViewState; vm: SettingsPageVM):
    tuple[ok: bool; row: ShortcutRowState] =
  if vm.activeCategory.val != scKeyboardShortcuts:
    return (false, ShortcutRowState())
  let rows = vm.shortcutRows.val
  if st.selectedRow >= 0 and st.selectedRow < rows.len:
    return (true, rows[st.selectedRow])
  (false, ShortcutRowState())

proc clampSelection*(st: var TuiSettingsViewState; vm: SettingsPageVM) =
  ## Keep the selection on a row that exists and inside the viewport (the
  ## list shrinks under a search, a filter or an external reload).
  let count = rowCount(vm)
  st.selectedRow = clamp(st.selectedRow, 0, max(0, count - 1))
  if st.selectedRow < st.scrollTop:
    st.scrollTop = st.selectedRow
  elif st.selectedRow >= st.scrollTop + st.viewportRows:
    st.scrollTop = st.selectedRow - st.viewportRows + 1
  st.scrollTop = max(0, st.scrollTop)

proc moveSelection(st: var TuiSettingsViewState; vm: SettingsPageVM; delta: int) =
  st.selectedRow += delta
  st.clampSelection(vm)

proc cycleEnum(vm: SettingsPageVM; key: string; step = 1) =
  let (found, desc) = descriptorByKey(key)
  if not found or desc.options.len == 0:
    return
  let cur = vm.getSettingValue(key).asString(desc.defaultVal.strVal)
  var idx = 0
  for i, o in desc.options:
    if o.value == cur:
      idx = i
      break
  let n = desc.options.len
  discard vm.setStringSetting(key, desc.options[((idx + step) mod n + n) mod n].value)

proc beginEdit(st: var TuiSettingsViewState; item: SettingItemState) =
  ## Inline text entry for a number, string or string list. A secret starts
  ## EMPTY (its value is never put on screen, nor in an editable buffer the
  ## screen draws from).
  st.inputMode = timEditField
  st.editKey = item.descriptor.key
  st.editSecret = item.descriptor.secret
  st.message = ""
  st.editBuffer =
    if item.descriptor.secret: ""
    else:
      case item.descriptor.kind
      of svkInt: $item.value.asInt(int(item.descriptor.defaultVal.intVal))
      else: item.displayValue

proc commitEdit*(st: var TuiSettingsViewState; vm: SettingsPageVM): bool =
  ## Save the typed value through the VM (`setIntSetting` /
  ## `setStringSetting` / `setStringListSetting`). On a refusal the field
  ## stays open and `message` (or the row's validation error, or the VM's
  ## `writeError`) says why.
  let (found, desc) = descriptorByKey(st.editKey)
  if not found:
    st.inputMode = timBrowse
    return false
  var ok = false
  case desc.kind
  of svkInt:
    var n = 0
    try:
      n = parseInt(st.editBuffer.strip())
    except ValueError:
      st.message = desc.title & ": `" & st.editBuffer & "` is not a whole number"
      return false
    ok = vm.setIntSetting(desc.key, n)
  of svkStringList:
    var items: seq[string] = @[]
    for part in st.editBuffer.split(','):
      let p = part.strip()
      if p.len > 0: items.add p
    ok = vm.setStringListSetting(desc.key, items)
  else:
    ok = vm.setStringSetting(desc.key, st.editBuffer)
  if ok:
    st.inputMode = timBrowse
    st.editKey = ""
    st.editBuffer = ""
    st.editSecret = false
    st.message = ""
  else:
    let verr = vm.validationErrors.val.getOrDefault(desc.key, "")
    st.message =
      if verr.len > 0: verr
      elif vm.writeError.val.len > 0: vm.writeError.val
      else: desc.title & " was not changed"
  ok

proc cancelEdit*(st: var TuiSettingsViewState) =
  st.inputMode = timBrowse
  st.editKey = ""
  st.editBuffer = ""
  st.editSecret = false
  st.message = ""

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
    st.moveSelection(vm, -1)
  of tsaNextRow:
    st.moveSelection(vm, 1)
  of tsaPageUp:
    st.moveSelection(vm, -max(1, st.viewportRows - 1))
  of tsaPageDown:
    st.moveSelection(vm, max(1, st.viewportRows - 1))
  of tsaFirstRow:
    st.selectedRow = 0
    st.clampSelection(vm)
  of tsaLastRow:
    st.selectedRow = rowCount(vm) - 1
    st.clampSelection(vm)
  of tsaActivate:
    let sc = st.selectedShortcut(vm)
    if sc.ok:
      vm.startRecordingShortcut(sc.row.operation)
    else:
      let (ok, item) = st.selectedItem(vm)
      if ok:
        let d = item.descriptor
        case d.kind
        of svkBool:
          discard vm.setBoolSetting(d.key, not item.value.asBool())
        of svkEnum:
          cycleEnum(vm, d.key)
        of svkKeyValueMap:
          vm.setSearchQuery("")
          vm.selectCategory(scKeyboardShortcuts)
          st.scrollTop = 0
          st.selectedRow = 0
        of svkInt, svkString, svkStringList:
          if not d.readOnly:
            st.beginEdit(item)
  of tsaDecrement, tsaIncrement:
    let step = if action == tsaIncrement: 1 else: -1
    let (ok, item) = st.selectedItem(vm)
    if ok:
      let d = item.descriptor
      case d.kind
      of svkInt:
        let cur = item.value.asInt(int(d.defaultVal.intVal))
        discard vm.setIntSetting(d.key, clamp(cur + step, d.minInt, d.maxInt))
      of svkEnum:
        cycleEnum(vm, d.key, step)
      of svkBool:
        discard vm.setBoolSetting(d.key, action == tsaIncrement)
      else:
        discard
  of tsaReset:
    let sc = st.selectedShortcut(vm)
    if sc.ok:
      discard vm.resetShortcut(sc.row.operation)
    else:
      let (ok, item) = st.selectedItem(vm)
      if ok:
        discard vm.resetSetting(item.descriptor.key)
  of tsaUnbind:
    let sc = st.selectedShortcut(vm)
    if sc.ok:
      discard vm.unbindShortcut(sc.row.operation)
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
    let sc = st.selectedShortcut(vm)
    if sc.ok:
      vm.startRecordingShortcut(sc.row.operation)
  of tsaCommitRecord:
    discard vm.commitRecordedShortcut()
  of tsaCancelRecord:
    vm.cancelRecordingShortcut()
  st.clampSelection(vm)
  true

type
  TuiSettingsNav = enum
    ## What an OPERATION the router resolved means on the page.
    tnNone, tnPrevRow, tnNextRow, tnPageUp, tnPageDown, tnFirstRow,
    tnLastRow, tnPrevCategory, tnNextCategory, tnActivate, tnCancel,
    tnDeleteBackward, tnReset, tnUnbind, tnSearch

const
  SettingsFocusId* = "settings"
    ## The page's input element: the end of the scope path while the tab
    ## holds the keys (`runtime.scopePath`), and the owner of the palette
    ## table's layer pushed for it (`runtime.syncOverlayLayers`) — the page
    ## is a query field over a list, the palette's model, as on GPUI
    ## (`gpui/settings_leaf`).
  SettingsNavOperations = {
    "input.history-previous": tnPrevRow,
    "palette.focus-previous": tnPrevRow,
    "list.focus-previous": tnPrevRow,
    "input.history-next": tnNextRow,
    "palette.focus-next": tnNextRow,
    "list.focus-next": tnNextRow,
    "palette.focus-page-up": tnPageUp,
    "list.focus-page-up": tnPageUp,
    "palette.focus-page-down": tnPageDown,
    "list.focus-page-down": tnPageDown,
    "input.move-start": tnFirstRow,
    "input.move-end": tnLastRow,
    "input.move-left": tnPrevCategory,
    "layout.focus-previous-pane": tnPrevCategory,
    "input.move-right": tnNextCategory,
    "input.complete": tnNextCategory,
    "layout.focus-next-pane": tnNextCategory,
    "input.commit": tnActivate,
    "palette.accept": tnActivate,
    "input.cancel": tnCancel,
    "palette.close": tnCancel,
    "input.delete-backward": tnDeleteBackward,
    "input.delete-forward": tnReset,
    "input.delete-word-forward": tnUnbind,
    "list.filter": tnSearch,
    "find.open": tnSearch,
  }.toTable
    ## Keyed by operation, never by key: the user's keymap decides the keys.
  SettingsPassThroughOperations* = [
    "app.quit", "window.close", "palette.open-commands",
    "palette.quick-open-file", "menu.open", "menu.toggle"]
    ## Window-level operations that keep working while Settings is shown.
  SettingsCloseOperations* = ["session-tabs.close", "layout.close-pane"]
    ## The close-a-tab operations: on the Settings tab they close IT.

proc dropLastRuneOf(s: var string) = s = s.dropLastRune()

proc handleTuiSettingsKey*(st: var TuiSettingsViewState; vm: SettingsPageVM;
                           operation, character: string;
                           canonical = ""): TuiSettingsKeyOutcome =
  ## ONE KEY while the Settings tab holds the keys, AS THE ROUTER RESOLVED
  ## IT: `operation` (the router's operation, "" when it answered none) or
  ## `character` (the typed text, "" when none). `canonical` (the key's
  ## canonical name) is read by the shortcut RECORDER only — recording a
  ## chord is taking the key itself, not its meaning.
  ##
  ## The order is: a shortcut being recorded takes every key (the commit
  ## operation saves once a chord was recorded, the cancel operation drops
  ## it); then a window-level operation is handed on (`tskPassThrough`) and
  ## a close-a-tab operation closes the page; then an open text or search
  ## field; then browsing. Every other key is the page's — the caller must
  ## not pass it on to the editor.
  ##
  ## Browsing's single-letter commands are TYPED CHARACTERS (`j` / `k`,
  ## `g` / `G`, `[` / `]`, `-` / `+`, `r`, `u`, `m`, `p`, `M`, `/`, `:`,
  ## `q`, Space), as a list's type-to-act keys are.
  result = tskConsumed
  if vm.isNil:
    return tskPassThrough
  let nav = SettingsNavOperations.getOrDefault(operation, tnNone)
  # 1. Recording a shortcut.
  if vm.recordingOperation.val.len > 0:
    if nav == tnActivate and vm.recordedChords.val.len > 0:
      if not vm.commitRecordedShortcut():
        st.message = vm.writeError.val
      else:
        st.message = ""
    elif nav == tnCancel:
      vm.cancelRecordingShortcut()
    elif canonical.len > 0:
      discard vm.feedRecordedKey(canonical)
    return
  if operation in SettingsPassThroughOperations:
    return tskPassThrough
  if operation in SettingsCloseOperations:
    return tskClose
  # 2. A text field.
  case st.inputMode
  of timEditField:
    if character.len > 0:
      st.editBuffer.add character
      st.message = ""
    else:
      case nav
      of tnCancel: st.cancelEdit()
      of tnActivate: discard st.commitEdit(vm)
      of tnDeleteBackward: st.editBuffer.dropLastRuneOf()
      else: discard
    return
  of timSearch:
    if character.len > 0:
      vm.setSearchQuery(vm.searchQuery.val & character)
    else:
      case nav
      of tnCancel:
        vm.setSearchQuery("")
        st.inputMode = timBrowse
      of tnActivate:
        st.inputMode = timBrowse
      of tnDeleteBackward:
        vm.setSearchQuery(vm.searchQuery.val.dropLastRune())
      of tnPrevRow, tnNextRow, tnPageUp, tnPageDown:
        # Moving into the results ends the typing; the query stays.
        st.inputMode = timBrowse
      else:
        discard
    st.selectedRow = 0
    st.scrollTop = 0
    return
  of timBrowse:
    discard
  # 3. Browsing.
  st.message = ""
  if character.len > 0:
    case character
    of " ": discard st.applyTuiSettingsAction(vm, tsaActivate)
    of "q": return tskClose
    of ":": return tskCommandLine
    of "/": st.inputMode = timSearch
    of "]", "l": discard st.applyTuiSettingsAction(vm, tsaNextCategory)
    of "[", "h": discard st.applyTuiSettingsAction(vm, tsaPrevCategory)
    of "k": discard st.applyTuiSettingsAction(vm, tsaPrevRow)
    of "j": discard st.applyTuiSettingsAction(vm, tsaNextRow)
    of "g": discard st.applyTuiSettingsAction(vm, tsaFirstRow)
    of "G": discard st.applyTuiSettingsAction(vm, tsaLastRow)
    of "+", "=": discard st.applyTuiSettingsAction(vm, tsaIncrement)
    of "-": discard st.applyTuiSettingsAction(vm, tsaDecrement)
    of "r": discard st.applyTuiSettingsAction(vm, tsaReset)
    of "u": discard st.applyTuiSettingsAction(vm, tsaUnbind)
    of "m": discard st.applyTuiSettingsAction(vm, tsaCycleModalMode)
    of "p": discard st.applyTuiSettingsAction(vm, tsaCyclePreset)
    of "M": discard st.applyTuiSettingsAction(vm, tsaToggleModified)
    else: discard
    return
  case nav
  of tnCancel:
    if vm.searchQuery.val.len > 0:
      vm.setSearchQuery("")
      st.selectedRow = 0
      st.scrollTop = 0
    else:
      return tskClose
  of tnNextCategory: discard st.applyTuiSettingsAction(vm, tsaNextCategory)
  of tnPrevCategory: discard st.applyTuiSettingsAction(vm, tsaPrevCategory)
  of tnPrevRow: discard st.applyTuiSettingsAction(vm, tsaPrevRow)
  of tnNextRow: discard st.applyTuiSettingsAction(vm, tsaNextRow)
  of tnPageUp: discard st.applyTuiSettingsAction(vm, tsaPageUp)
  of tnPageDown: discard st.applyTuiSettingsAction(vm, tsaPageDown)
  of tnFirstRow: discard st.applyTuiSettingsAction(vm, tsaFirstRow)
  of tnLastRow: discard st.applyTuiSettingsAction(vm, tsaLastRow)
  of tnActivate: discard st.applyTuiSettingsAction(vm, tsaActivate)
  of tnReset: discard st.applyTuiSettingsAction(vm, tsaReset)
  of tnUnbind: discard st.applyTuiSettingsAction(vm, tsaUnbind)
  of tnSearch: st.inputMode = timSearch
  of tnDeleteBackward, tnNone: discard

proc applyHint(mode: SettingApplyMode): string =
  case mode
  of samLive: ""
  of samRestart: "  " & ApplyRestartHint
  of samUnsupported: "  " & ApplyUnsupportedHint

proc bannerLines(vm: SettingsPageVM; st: TuiSettingsViewState): seq[string] =
  ## The error and input lines above the rows: why the last save failed,
  ## a config.toml that does not parse, values in it that are not valid, the
  ## field being typed into, the search being typed.
  if vm.writeError.val.len > 0:
    result.add "⚠ " & vm.writeError.val
  if vm.tomlParseError.val.len > 0:
    result.add "⚠ config.toml not loaded: " & vm.tomlParseError.val &
      " (showing the last good values)"
  let problems = vm.configProblems.val
  if problems.len > 0:
    result.add "⚠ config.toml: " & $problems.len & " invalid value" &
      (if problems.len == 1: "" else: "s") & ": " & problems[0]
  if vm.lastSyncNotice.val.len > 0:
    result.add "↻ " & vm.lastSyncNotice.val
  case st.inputMode
  of timEditField:
    let shown = if st.editSecret: repeat("*", st.editBuffer.runeLen)
                else: st.editBuffer
    result.add "✎ " & st.editKey & ": " & shown & "▏  Enter: save · Esc: cancel"
  of timSearch:
    result.add "/ " & vm.searchQuery.val & "▏  Enter: done · Esc: clear"
  of timBrowse:
    discard
  if st.message.len > 0:
    result.add "⚠ " & st.message

proc firstShown(st: TuiSettingsViewState; listLen, avail: int): int =
  ## The first row drawn: the stored scroll, moved so the selected row is
  ## inside the rows this frame has.
  let a = max(1, avail)
  result = clamp(st.scrollTop, 0, max(0, listLen - 1))
  if st.selectedRow < result: result = st.selectedRow
  elif st.selectedRow >= result + a: result = st.selectedRow - a + 1
  result = max(0, result)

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

  # Never a "synced" state while the last save failed.
  let syncStatus =
    if vm.writeError.val.len > 0: "⚠ NOT SAVED"
    elif vm.tomlParseError.val.len > 0: "⚠ TOML ERR: " & vm.tomlParseError.val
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
  for b in bannerLines(vm, st):
    result.bodyLines.add fitCols(b, mainW)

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
        "● RECORDING " & vm.recordingOperation.val & ": [" & ch & "]" & cWarn &
        "  Enter: save · Esc: cancel", mainW)

    let rows = vm.shortcutRows.val
    var idx = firstShown(st, rows.len, bodyRows - result.bodyLines.len)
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
      var idx = firstShown(st, items.len, bodyRows - result.bodyLines.len)
      while result.bodyLines.len < bodyRows and idx < items.len:
        let item = items[idx]
        let d = item.descriptor
        let sel = if idx == st.selectedRow: theme.accentPrefix else: "  "
        let modMark = if item.isModified: "[M] " else: "    "
        let editing = st.inputMode == timEditField and st.editKey == d.key
        let valDisplay =
          if editing:
            "✎ " & (if st.editSecret: repeat("*", st.editBuffer.runeLen)
                    else: st.editBuffer) & "▏"
          else:
            case d.kind
            of svkBool: (if item.value.asBool(): "[● ON ]" else: "[○ OFF]")
            of svkEnum: "◂ " & item.displayValue & " ▸"
            of svkInt: "[- " & item.displayValue & " +]"
            else:
              (if item.displayValue.len > 0: item.displayValue else: "(empty)")
        let err = if item.validationError.len > 0: "  ⚠ " & item.validationError
                  else: ""
        result.bodyLines.add fitCols(
          sel & modMark & d.title & " (" & d.key & "): " & valDisplay &
          applyHint(item.applyMode) & err, mainW)
        inc idx

  while result.bodyLines.len < bodyRows:
    result.bodyLines.add repeat(" ", mainW)
  if result.bodyLines.len > bodyRows:
    result.bodyLines.setLen(bodyRows)

  let help =
    if vm.recordingOperation.val.len > 0:
      "Press the new shortcut | Enter: Save | Esc: Cancel"
    else:
      case st.inputMode
      of timEditField: "Type a value | Enter: Save | Esc: Cancel | Backspace: Delete"
      of timSearch: "Type to search | Enter: Done | Esc: Clear"
      of timBrowse:
        if vm.activeCategory.val == scKeyboardShortcuts:
          "Tab/[ ]: Category | j/k: Navigate | Enter: Record | r: Reset | u: Unbind | m: Mode | p: Preset | /: Search | Esc: Close"
        else:
          "Tab/[ ]: Category | j/k: Navigate | Enter/Space: Edit | -/+: Step | r: Reset | /: Search | Esc: Close"
  result.footerLine = fitCols("Theme: " & theme.name & " | " & help, w)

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
