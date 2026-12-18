## views/isonim_settings_view.nim — Polished IsoNim reactive view for
## CodeTracer's Settings virtual file tab (`Content.Settings`, `CFG-AREQ1`..`CFG-AREQ4`).
##
## Architectural invariants:
## - Pure reactive view over `SettingsPageVM` — holds zero config parsing, zero
##   TOML formatting, and zero keymap resolution logic.
## - Zero raw click/key listeners: all button/row presses route through
##   `element_operations.bindOperation` (`data-ct-operation`), satisfying IR-1
##   (`ci/test/input-routing-gate.sh`).
## - Zero `innerHTML` writes: every text node is built via `createTextNode` and
##   `setAttribute`, keeping `htmlSinks.test.mjs` untouched.
## - Compiles and renders identically under `WebRenderer` (Desktop/Web),
##   `FrameRenderer` (wasm32), and `MockRenderer` (headless C unit tests).

import std/[strutils, tables]

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]
import isonim/testing/mock_dom

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../input/element_operations
import ../viewmodels/settings_page_vm

export signals, computation, components

const
  SettingsContainerClass* = "component-container ct-settings-page"

when defined(js):
  proc domInputValue(node: isonim_dom.Node): cstring
    {.importjs: "(function(el){ return el && el.value != null ? String(el.value) : ''; })(#)".}
  proc domCheckboxChecked(node: isonim_dom.Node): bool
    {.importjs: "Boolean(#.checked)".}
  proc setDomInputValue(node: isonim_dom.Node; v: cstring)
    {.importjs: "(function(el, val){ if (el && el.value !== val) el.value = val; })(#, #)".}
  proc setDomCheckboxChecked(node: isonim_dom.Node; v: bool)
    {.importjs: "(function(el, val){ if (el) el.checked = val; })(#, #)".}

proc setElAttr[R, N](r: R; node: N; name, value: string) =
  mixin setAttribute
  r.setAttribute(node, name, value)

proc addText[R, N](r: R; parent: N; text: string) =
  mixin createTextNode, appendChild
  r.appendChild(parent, r.createTextNode(text))

proc makeEl[R, N](r: R; tag: string; cls = ""): N =
  mixin createElement, setAttribute
  result = r.createElement(tag)
  if cls.len > 0:
    r.setAttribute(result, "class", cls)

# Closure factories (safe inside Nim JS loops)
proc makeSelectCategoryRun(vm: SettingsPageVM; cat: SettingsCategoryId): ElementRun =
  let c = cat
  result = proc(p: PressInfo) = vm.selectCategory(c)

proc makeToggleBoolRun(vm: SettingsPageVM; key: string; nextVal: bool): ElementRun =
  let k = key
  let nv = nextVal
  result = proc(p: PressInfo) = discard vm.setBoolSetting(k, nv)

proc makeResetSettingRun(vm: SettingsPageVM; key: string): ElementRun =
  let k = key
  result = proc(p: PressInfo) = discard vm.resetSetting(k)

proc makeOpenShortcutsRun(vm: SettingsPageVM): ElementRun =
  result = proc(p: PressInfo) =
    vm.setSearchQuery("")
    vm.selectCategory(scKeyboardShortcuts)

proc makeSelectModeRun(vm: SettingsPageVM; mode: BaseKeymap): ElementRun =
  let m = mode
  result = proc(p: PressInfo) = vm.selectBaseKeymap(m)

proc makeApplyPresetRun(vm: SettingsPageVM; presetId: string): ElementRun =
  let pid = presetId
  result = proc(p: PressInfo) = discard vm.applyKeymapPreset(pid)

proc makeStartRecordRun(vm: SettingsPageVM; op: string): ElementRun =
  let o = op
  result = proc(p: PressInfo) = vm.startRecordingShortcut(o)

proc makeResetShortcutRun(vm: SettingsPageVM; op: string): ElementRun =
  let o = op
  result = proc(p: PressInfo) = vm.resetShortcut(o)

proc makeUnbindShortcutRun(vm: SettingsPageVM; op: string): ElementRun =
  let o = op
  result = proc(p: PressInfo) = vm.unbindShortcut(o)

proc makeJumpConflictRun(vm: SettingsPageVM; targetOp: string): ElementRun =
  let t = targetOp
  result = proc(p: PressInfo) = vm.jumpToConflict(t)

proc makeSelectEnumInputHandler(vm: SettingsPageVM; key: string): proc(val: string) =
  let k = key
  result = proc(val: string) = discard vm.setStringSetting(k, val)

proc makeIntInputHandler(vm: SettingsPageVM; key: string): proc(val: string) =
  let k = key
  result = proc(val: string) =
    try:
      discard vm.setIntSetting(k, parseInt(val.strip()))
    except ValueError:
      discard

proc makeStrInputHandler(vm: SettingsPageVM; key: string): proc(val: string) =
  let k = key
  result = proc(val: string) = discard vm.setStringSetting(k, val)

proc makeStrListInputHandler(vm: SettingsPageVM; key: string): proc(val: string) =
  let k = key
  result = proc(val: string) =
    var items: seq[string] = @[]
    for part in val.split(','):
      let t = part.strip()
      if t.len > 0: items.add t
    discard vm.setStringListSetting(k, items)

proc renderSettingControl[R, N](r: R; vm: SettingsPageVM;
                                item: SettingItemState): N =
  mixin createElement, createTextNode, setAttribute, appendChild, addEventListener
  let d = item.descriptor
  let wrap = makeEl[R, N](r, "div", "ct-settings-control")
  case d.kind
  of svkBool:
    let cur = item.value.asBool(d.defaultVal.boolVal)
    let btn = makeEl[R, N](r, "button",
      "ct-settings-toggle" & (if cur: " is-on" else: ""))
    setElAttr(r, btn, "type", "button")
    setElAttr(r, btn, "role", "switch")
    setElAttr(r, btn, "aria-checked", if cur: "true" else: "false")
    setElAttr(r, btn, "data-setting-key", d.key)
    setElAttr(r, btn, "data-setting-value", if cur: "true" else: "false")
    let knob = makeEl[R, N](r, "span", "ct-settings-toggle-knob")
    r.appendChild(btn, knob)
    let lbl = makeEl[R, N](r, "span", "ct-settings-toggle-label")
    addText(r, lbl, if cur: "On" else: "Off")
    r.appendChild(btn, lbl)
    bindOperation(r, btn, "settings.toggle-bool", makeToggleBoolRun(vm, d.key, not cur))
    r.appendChild(wrap, btn)
  of svkEnum:
    let cur = item.value.asString(d.defaultVal.strVal)
    let sel = makeEl[R, N](r, "select", "ct-settings-select")
    setElAttr(r, sel, "data-setting-key", d.key)
    for o in d.options:
      let optEl = makeEl[R, N](r, "option")
      setElAttr(r, optEl, "value", o.value)
      if o.value == cur:
        setElAttr(r, optEl, "selected", "selected")
      addText(r, optEl, o.label)
      r.appendChild(sel, optEl)
    let onSel = makeSelectEnumInputHandler(vm, d.key)
    when defined(js):
      when R is WebRenderer:
        let domSel = cast[isonim_dom.Node](sel)
        setDomInputValue(domSel, cstring(cur))
        isonim_dom.addEventListener(domSel, cstring"change", proc(ev: isonim_dom.Event) =
          onSel($domInputValue(domSel)))
    r.appendChild(wrap, sel)
  of svkInt:
    let cur = item.value.asInt(int(d.defaultVal.intVal))
    let inp = makeEl[R, N](r, "input", "ct-settings-number")
    setElAttr(r, inp, "type", "number")
    setElAttr(r, inp, "min", $d.minInt)
    setElAttr(r, inp, "max", $d.maxInt)
    setElAttr(r, inp, "value", $cur)
    setElAttr(r, inp, "data-setting-key", d.key)
    let onInt = makeIntInputHandler(vm, d.key)
    when defined(js):
      when R is WebRenderer:
        let domInp = cast[isonim_dom.Node](inp)
        setDomInputValue(domInp, cstring($cur))
        isonim_dom.addEventListener(domInp, cstring"change", proc(ev: isonim_dom.Event) =
          onInt($domInputValue(domInp)))
    r.appendChild(wrap, inp)
  of svkString:
    let cur = item.value.asString(d.defaultVal.strVal)
    let inp = makeEl[R, N](r, "input", "ct-settings-text")
    setElAttr(r, inp, "type", if d.secret: "password" else: "text")
    setElAttr(r, inp, "value", cur)
    setElAttr(r, inp, "data-setting-key", d.key)
    if d.readOnly:
      setElAttr(r, inp, "readonly", "readonly")
    else:
      let onStr = makeStrInputHandler(vm, d.key)
      when defined(js):
        when R is WebRenderer:
          let domInp = cast[isonim_dom.Node](inp)
          setDomInputValue(domInp, cstring(cur))
          isonim_dom.addEventListener(domInp, cstring"change", proc(ev: isonim_dom.Event) =
            onStr($domInputValue(domInp)))
    r.appendChild(wrap, inp)
  of svkStringList:
    let cur = item.value.asStringSeq().join(", ")
    let inp = makeEl[R, N](r, "input", "ct-settings-text")
    setElAttr(r, inp, "type", "text")
    setElAttr(r, inp, "placeholder", "Comma-separated arguments (e.g. --fast, --json)")
    setElAttr(r, inp, "value", cur)
    setElAttr(r, inp, "data-setting-key", d.key)
    let onList = makeStrListInputHandler(vm, d.key)
    when defined(js):
      when R is WebRenderer:
        let domInp = cast[isonim_dom.Node](inp)
        setDomInputValue(domInp, cstring(cur))
        isonim_dom.addEventListener(domInp, cstring"change", proc(ev: isonim_dom.Event) =
          onList($domInputValue(domInp)))
    r.appendChild(wrap, inp)
  of svkKeyValueMap:
    let btn = makeEl[R, N](r, "button", "ct-settings-action-btn")
    setElAttr(r, btn, "type", "button")
    addText(r, btn, "Open Keyboard Shortcuts")
    bindOperation(r, btn, "settings.open-shortcuts", makeOpenShortcutsRun(vm))
    r.appendChild(wrap, btn)
  wrap

proc renderKeyboardShortcutsBody[R, N](r: R; vm: SettingsPageVM; container: N) =
  mixin createElement, createTextNode, setAttribute, appendChild, clearChildren
  # 1. Modal Editing Mode Selector (`CUA` | `Vim` | `Kakoune` | `Emacs`)
  let modeCard = makeEl[R, N](r, "section", "ct-settings-card ct-kb-mode-card")
  let modeTitle = makeEl[R, N](r, "h3", "ct-settings-section-title")
  addText(r, modeTitle, "Modal Editing & Base Keymap Mode")
  r.appendChild(modeCard, modeTitle)
  let modeSub = makeEl[R, N](r, "p", "ct-settings-card-desc")
  addText(r, modeSub, "Switch instantly between CUA, Vim, Kakoune, and Emacs across all editors and panels without restarting.")
  r.appendChild(modeCard, modeSub)

  let modeGrid = makeEl[R, N](r, "div", "ct-kb-mode-grid")
  let activeMode = vm.baseKeymap.val
  for info in AllModalModes:
    let active = info.mode == activeMode
    let btn = makeEl[R, N](r, "button",
      "ct-kb-mode-btn" & (if active: " is-active" else: ""))
    setElAttr(r, btn, "type", "button")
    setElAttr(r, btn, "data-kb-mode", info.id)
    setElAttr(r, btn, "aria-pressed", if active: "true" else: "false")
    let nameEl = makeEl[R, N](r, "span", "ct-kb-mode-name")
    addText(r, nameEl, info.label)
    r.appendChild(btn, nameEl)
    let descEl = makeEl[R, N](r, "span", "ct-kb-mode-desc")
    addText(r, descEl, info.description)
    r.appendChild(btn, descEl)
    bindOperation(r, btn, "settings.select-modal-mode", makeSelectModeRun(vm, info.mode))
    r.appendChild(modeGrid, btn)
  r.appendChild(modeCard, modeGrid)
  r.appendChild(container, modeCard)

  # 2. Stepping Presets (`CodeTracer`, `VS Code`, `IntelliJ IDEA`, `Chorded`, `None`)
  let presetCard = makeEl[R, N](r, "section", "ct-settings-card ct-kb-preset-card")
  let presetTitle = makeEl[R, N](r, "h3", "ct-settings-section-title")
  addText(r, presetTitle, "Debugger Stepping Preset")
  r.appendChild(presetCard, presetTitle)
  let presetGrid = makeEl[R, N](r, "div", "ct-kb-preset-grid")
  let curPreset = vm.activePreset.val
  for preset in AllKeymapPresets:
    let active = preset.id == curPreset
    let btn = makeEl[R, N](r, "button",
      "ct-kb-preset-btn" & (if active: " is-active" else: ""))
    setElAttr(r, btn, "type", "button")
    setElAttr(r, btn, "data-kb-preset", preset.id)
    setElAttr(r, btn, "aria-pressed", if active: "true" else: "false")
    let pName = makeEl[R, N](r, "span", "ct-kb-preset-name")
    addText(r, pName, preset.label)
    r.appendChild(btn, pName)
    let pDesc = makeEl[R, N](r, "span", "ct-kb-preset-desc")
    addText(r, pDesc, preset.description)
    r.appendChild(btn, pDesc)
    bindOperation(r, btn, "settings.apply-preset", makeApplyPresetRun(vm, preset.id))
    r.appendChild(presetGrid, btn)
  r.appendChild(presetCard, presetGrid)
  r.appendChild(container, presetCard)

  # 3. Interactive Chord Recorder Banner (when recording an operation)
  let recOp = vm.recordingOperation.val
  if recOp.len > 0:
    let recBanner = makeEl[R, N](r, "div", "ct-kb-recorder-banner")
    setElAttr(r, recBanner, "data-kb-recording", recOp)
    let recHead = makeEl[R, N](r, "div", "ct-kb-recorder-head")
    addText(r, recHead, "Recording shortcut for " & recOp & " — press desired key chord (Esc to cancel)")
    r.appendChild(recBanner, recHead)

    let chords = vm.recordedChords.val
    let preview = makeEl[R, N](r, "div", "ct-kb-recorder-preview")
    if chords.len == 0:
      addText(r, preview, "Waiting for keystroke…")
    else:
      for ch in chords:
        let kbd = makeEl[R, N](r, "kbd", "ct-kbd ct-kbd-recording")
        addText(r, kbd, ch)
        r.appendChild(preview, kbd)
    r.appendChild(recBanner, preview)

    let recConflicts = vm.recordingConflicts.val
    if recConflicts.len > 0:
      let cBox = makeEl[R, N](r, "div", "ct-kb-conflict-box")
      for c in recConflicts:
        let cItem = makeEl[R, N](r, "div", "ct-kb-conflict-item")
        addText(r, cItem, "Conflicts with " & c.label & " (" & c.operation & ")")
        let jumpBtn = makeEl[R, N](r, "button", "ct-kb-jump-btn")
        setElAttr(r, jumpBtn, "type", "button")
        addText(r, jumpBtn, "Jump to conflict")
        bindOperation(r, jumpBtn, "settings.jump-conflict", makeJumpConflictRun(vm, c.operation))
        r.appendChild(cItem, jumpBtn)
        r.appendChild(cBox, cItem)
      r.appendChild(recBanner, cBox)

    let recActions = makeEl[R, N](r, "div", "ct-kb-recorder-actions")
    let saveBtn = makeEl[R, N](r, "button", "ct-settings-primary-btn")
    setElAttr(r, saveBtn, "type", "button")
    setElAttr(r, saveBtn, "data-kb-save", "true")
    addText(r, saveBtn, "Save Shortcut")
    bindOperation(r, saveBtn, "settings.commit-shortcut", proc(p: PressInfo) =
      discard vm.commitRecordedShortcut())
    r.appendChild(recActions, saveBtn)

    let cancelBtn = makeEl[R, N](r, "button", "ct-settings-ghost-btn")
    setElAttr(r, cancelBtn, "type", "button")
    addText(r, cancelBtn, "Cancel")
    bindOperation(r, cancelBtn, "settings.cancel-shortcut", proc(p: PressInfo) =
      vm.cancelRecordingShortcut())
    r.appendChild(recActions, cancelBtn)
    r.appendChild(recBanner, recActions)
    r.appendChild(container, recBanner)

  # 4. Shortcut Rows Table
  let rows = vm.shortcutRows.val
  let tbl = makeEl[R, N](r, "div", "ct-kb-table")
  setElAttr(r, tbl, "data-kb-row-count", $rows.len)

  let thead = makeEl[R, N](r, "div", "ct-kb-table-header")
  for col in ["Command", "Keybinding", "When / Scope", "Source", "Actions"]:
    let cell = makeEl[R, N](r, "span", "ct-kb-th")
    addText(r, cell, col)
    r.appendChild(thead, cell)
  r.appendChild(tbl, thead)

  let displayLimit = min(rows.len, 160)
  for idx in 0 ..< displayLimit:
    let row = rows[idx]
    var rowCls = "ct-kb-row"
    if row.isRecording: rowCls.add " is-recording"
    if row.isHighlighted: rowCls.add " is-highlighted"
    if row.conflicts.len > 0: rowCls.add " has-conflict"
    let rowEl = makeEl[R, N](r, "div", rowCls)
    setElAttr(r, rowEl, "data-kb-operation", row.operation)

    # Command column
    let cmdCell = makeEl[R, N](r, "div", "ct-kb-col-cmd")
    let cmdLbl = makeEl[R, N](r, "span", "ct-kb-cmd-label")
    addText(r, cmdLbl, row.label)
    r.appendChild(cmdCell, cmdLbl)
    let cmdId = makeEl[R, N](r, "code", "ct-kb-cmd-id")
    addText(r, cmdId, row.operation)
    r.appendChild(cmdCell, cmdId)
    r.appendChild(rowEl, cmdCell)

    # Keybinding column
    let keyCell = makeEl[R, N](r, "div", "ct-kb-col-chord")
    if row.chordText.len > 0:
      for part in row.chordText.splitWhitespace():
        let kbd = makeEl[R, N](r, "kbd", "ct-kbd")
        addText(r, kbd, part)
        r.appendChild(keyCell, kbd)
    else:
      let unb = makeEl[R, N](r, "span", "ct-kb-unbound")
      addText(r, unb, "Unbound")
      r.appendChild(keyCell, unb)
    if row.conflicts.len > 0:
      let badge = makeEl[R, N](r, "button", "ct-kb-conflict-badge")
      setElAttr(r, badge, "type", "button")
      addText(r, badge, "Conflict (" & $row.conflicts.len & ")")
      bindOperation(r, badge, "settings.jump-conflict",
                    makeJumpConflictRun(vm, row.conflicts[0].operation))
      r.appendChild(keyCell, badge)
    r.appendChild(rowEl, keyCell)

    # Scope column
    let scopeCell = makeEl[R, N](r, "div", "ct-kb-col-when")
    let scopeTxt = makeEl[R, N](r, "code", "ct-kb-when-code")
    addText(r, scopeTxt, if row.whenText.len > 0: row.whenText else: "global")
    r.appendChild(scopeCell, scopeTxt)
    r.appendChild(rowEl, scopeCell)

    # Source column
    let srcCell = makeEl[R, N](r, "div", "ct-kb-col-source")
    let pill = makeEl[R, N](r, "span", "ct-kb-source-pill source-" & row.source)
    addText(r, pill, row.source)
    r.appendChild(srcCell, pill)
    r.appendChild(rowEl, srcCell)

    # Actions column
    let actCell = makeEl[R, N](r, "div", "ct-kb-col-actions")
    let recBtn = makeEl[R, N](r, "button", "ct-settings-ghost-btn ct-kb-rec-btn")
    setElAttr(r, recBtn, "type", "button")
    addText(r, recBtn, if row.isRecording: "Recording…" else: "Record")
    bindOperation(r, recBtn, "settings.start-record", makeStartRecordRun(vm, row.operation))
    r.appendChild(actCell, recBtn)

    if row.isCustom:
      let rstBtn = makeEl[R, N](r, "button", "ct-settings-ghost-btn")
      setElAttr(r, rstBtn, "type", "button")
      addText(r, rstBtn, "Reset")
      bindOperation(r, rstBtn, "settings.reset-shortcut", makeResetShortcutRun(vm, row.operation))
      r.appendChild(actCell, rstBtn)
    elif row.chordText.len > 0:
      let unbBtn = makeEl[R, N](r, "button", "ct-settings-ghost-btn")
      setElAttr(r, unbBtn, "type", "button")
      addText(r, unbBtn, "Unbind")
      bindOperation(r, unbBtn, "settings.unbind-shortcut", makeUnbindShortcutRun(vm, row.operation))
      r.appendChild(actCell, unbBtn)

    r.appendChild(rowEl, actCell)
    r.appendChild(tbl, rowEl)

  r.appendChild(container, tbl)

proc renderSettingsPage*[R, N](r: R; vm: SettingsPageVM): N =
  ## Render the full Settings virtual file tab over `vm`.
  mixin createElement, createTextNode, setAttribute, appendChild, clearChildren

  let root = makeEl[R, N](r, "div", SettingsContainerClass)
  setElAttr(r, root, "data-scope-kind", "pane")
  setElAttr(r, root, "data-scope-id", "settings")
  setElAttr(r, root, "data-ct-pane", "settings")
  setElAttr(r, root, "data-settings-uri", "ct://settings")
  setElAttr(r, root, "data-ct-settings-uri", "ct://settings")

  # --- Header bar ---
  let header = makeEl[R, N](r, "header", "ct-settings-header")
  let titleWrap = makeEl[R, N](r, "div", "ct-settings-title-wrap")
  let h1 = makeEl[R, N](r, "h2", "ct-settings-title")
  addText(r, h1, "Settings")
  r.appendChild(titleWrap, h1)

  let pathPill = makeEl[R, N](r, "code", "ct-settings-path-pill")
  createEffect proc() =
    r.clearChildren(pathPill)
    addText(r, pathPill, vm.configFilePath.val)
  r.appendChild(titleWrap, pathPill)

  let syncBadge = makeEl[R, N](r, "span", "ct-settings-sync-badge")
  createEffect proc() =
    let err = vm.tomlParseError.val
    let writeErr = vm.writeError.val
    let rev = vm.configRevision.val
    r.clearChildren(syncBadge)
    if writeErr.len > 0:
      # A save that did not reach the disk is never shown as synced.
      setElAttr(r, syncBadge, "class", "ct-settings-sync-badge is-error")
      addText(r, syncBadge, "Not saved")
    elif err.len > 0:
      setElAttr(r, syncBadge, "class", "ct-settings-sync-badge is-error")
      addText(r, syncBadge, "TOML error")
    else:
      setElAttr(r, syncBadge, "class", "ct-settings-sync-badge is-synced")
      addText(r, syncBadge, "Live TOML synced (rev " & $rev & ")")
  r.appendChild(titleWrap, syncBadge)
  r.appendChild(header, titleWrap)

  let controls = makeEl[R, N](r, "div", "ct-settings-header-controls")
  let searchInput = makeEl[R, N](r, "input", "ct-settings-search")
  setElAttr(r, searchInput, "type", "search")
  setElAttr(r, searchInput, "placeholder", "Search settings or shortcuts…")
  setElAttr(r, searchInput, "data-settings-search", "true")
  when defined(js):
    when R is WebRenderer:
      let domSearch = cast[isonim_dom.Node](searchInput)
      isonim_dom.addEventListener(domSearch, cstring"input", proc(ev: isonim_dom.Event) =
        vm.setSearchQuery($domInputValue(domSearch)))
      createEffect proc() =
        setDomInputValue(domSearch, cstring(vm.searchQuery.val))
  r.appendChild(controls, searchInput)

  let modBtn = makeEl[R, N](r, "button", "ct-settings-filter-btn")
  setElAttr(r, modBtn, "type", "button")
  setElAttr(r, modBtn, "data-settings-modified-filter", "true")
  createEffect proc() =
    let on = vm.showModifiedOnly.val
    let cnt = vm.modifiedCount.val
    r.clearChildren(modBtn)
    setElAttr(r, modBtn, "class", "ct-settings-filter-btn" & (if on: " is-active" else: ""))
    addText(r, modBtn, "Modified (" & $cnt & ")")
  bindOperation(r, modBtn, "settings.toggle-modified-filter", proc(p: PressInfo) =
    vm.toggleModifiedOnly())
  r.appendChild(controls, modBtn)

  let resetAllBtn = makeEl[R, N](r, "button", "ct-settings-ghost-btn")
  setElAttr(r, resetAllBtn, "type", "button")
  addText(r, resetAllBtn, "Reset All")
  bindOperation(r, resetAllBtn, "settings.reset-all", proc(p: PressInfo) =
    vm.resetAllSettings())
  r.appendChild(controls, resetAllBtn)
  r.appendChild(header, controls)
  r.appendChild(root, header)

  # --- Non-destructive TOML diagnostic banner ---
  let errBanner = makeEl[R, N](r, "div", "ct-settings-error-banner hidden")
  setElAttr(r, errBanner, "role", "alert")
  setElAttr(r, errBanner, "data-settings-error-banner", "true")
  createEffect proc() =
    let err = vm.tomlParseError.val
    let writeErr = vm.writeError.val
    let problems = vm.configProblems.val
    r.clearChildren(errBanner)
    var lines: seq[string] = @[]
    if writeErr.len > 0:
      lines.add writeErr
    if err.len > 0:
      lines.add "Invalid TOML in config file (keeping last valid settings): " & err
    for p in problems:
      lines.add "Invalid value in config file: " & p
    if lines.len > 0:
      setElAttr(r, errBanner, "class", "ct-settings-error-banner")
      for i, line in lines:
        let lineEl = makeEl[R, N](r, "div", "ct-settings-error-line")
        addText(r, lineEl, line)
        r.appendChild(errBanner, lineEl)
    else:
      setElAttr(r, errBanner, "class", "ct-settings-error-banner hidden")
  r.appendChild(root, errBanner)

  # --- Live external TOML reload confirmation banner ---
  let syncBanner = makeEl[R, N](r, "div", "ct-settings-sync-banner hidden")
  setElAttr(r, syncBanner, "role", "status")
  setElAttr(r, syncBanner, "data-settings-sync-notice", "true")
  createEffect proc() =
    let notice = vm.lastSyncNotice.val
    r.clearChildren(syncBanner)
    if notice.len > 0 and vm.tomlParseError.val.len == 0:
      setElAttr(r, syncBanner, "class", "ct-settings-sync-banner")
      addText(r, syncBanner, notice)
    else:
      setElAttr(r, syncBanner, "class", "ct-settings-sync-banner hidden")
  r.appendChild(root, syncBanner)

  # --- Body: Sidebar + Main Content ---
  let body = makeEl[R, N](r, "div", "ct-settings-body")

  let sidebar = makeEl[R, N](r, "aside", "ct-settings-sidebar")
  setElAttr(r, sidebar, "role", "tablist")
  createEffect proc() =
    r.clearChildren(sidebar)
    let activeCat = vm.activeCategory.val
    let counts = vm.categoryCounts.val
    for cat in SettingsCategoryId:
      let info = AllSettingsCategories[cat]
      let isAct = cat == activeCat
      let btn = makeEl[R, N](r, "button",
        "ct-settings-cat-btn" & (if isAct: " is-active" else: ""))
      setElAttr(r, btn, "type", "button")
      setElAttr(r, btn, "role", "tab")
      setElAttr(r, btn, "data-settings-category", $cat)
      setElAttr(r, btn, "aria-selected", if isAct: "true" else: "false")
      let lbl = makeEl[R, N](r, "span", "ct-settings-cat-label")
      addText(r, lbl, info.label)
      r.appendChild(btn, lbl)
      let cnt = makeEl[R, N](r, "span", "ct-settings-cat-count")
      addText(r, cnt, $counts.getOrDefault(cat, 0))
      r.appendChild(btn, cnt)
      bindOperation(r, btn, "settings.select-category", makeSelectCategoryRun(vm, cat))
      r.appendChild(sidebar, btn)
  r.appendChild(body, sidebar)

  let mainPane = makeEl[R, N](r, "main", "ct-settings-main")
  createEffect proc() =
    r.clearChildren(mainPane)
    let activeCat = vm.activeCategory.val
    let catInfo = AllSettingsCategories[activeCat]
    let q = vm.searchQuery.val.strip()

    let heading = makeEl[R, N](r, "div", "ct-settings-cat-header")
    let h3 = makeEl[R, N](r, "h3", "ct-settings-cat-title")
    let desc = makeEl[R, N](r, "p", "ct-settings-cat-desc")
    if activeCat == scKeyboardShortcuts:
      addText(r, h3, catInfo.label)
      addText(r, desc, catInfo.description)
      r.appendChild(heading, h3)
      r.appendChild(heading, desc)
      r.appendChild(mainPane, heading)
      renderKeyboardShortcutsBody[R, N](r, vm, mainPane)
    else:
      let items = vm.visibleItems.val
      if q.len > 0:
        addText(r, h3, "Search Results for \"" & q & "\"")
        addText(r, desc, "Showing " & $items.len & " matching setting" &
                (if items.len == 1: "" else: "s") & " across all categories")
      else:
        addText(r, h3, catInfo.label)
        addText(r, desc, catInfo.description)
      r.appendChild(heading, h3)
      r.appendChild(heading, desc)
      r.appendChild(mainPane, heading)
      if items.len == 0:
        let empty = makeEl[R, N](r, "div", "ct-settings-empty")
        addText(r, empty, "No settings match the current filter.")
        r.appendChild(mainPane, empty)
      else:
        let list = makeEl[R, N](r, "div", "ct-settings-list")
        setElAttr(r, list, "data-settings-visible-count", $items.len)
        for item in items:
          let d = item.descriptor
          let card = makeEl[R, N](r, "div",
            "ct-settings-item" & (if item.isModified: " is-modified" else: ""))
          setElAttr(r, card, "data-setting-item", d.key)

          let meta = makeEl[R, N](r, "div", "ct-settings-item-meta")
          let rowTop = makeEl[R, N](r, "div", "ct-settings-item-top")
          let titleEl = makeEl[R, N](r, "span", "ct-settings-item-title")
          addText(r, titleEl, d.title)
          r.appendChild(rowTop, titleEl)
          let keyEl = makeEl[R, N](r, "code", "ct-settings-key-pill")
          addText(r, keyEl, d.key)
          r.appendChild(rowTop, keyEl)
          if item.isModified:
            let modBadge = makeEl[R, N](r, "span", "ct-settings-mod-badge")
            addText(r, modBadge, "Modified")
            r.appendChild(rowTop, modBadge)
          if not d.readOnly and item.applyMode != samLive:
            # When the change takes effect here: never implied to be live.
            let applyBadge = makeEl[R, N](r, "span",
              "ct-settings-mod-badge ct-settings-apply-badge")
            setElAttr(r, applyBadge, "data-setting-apply", $item.applyMode)
            addText(r, applyBadge,
              if item.applyMode == samRestart: "Applies after restart"
              else: "Not supported in this window")
            r.appendChild(rowTop, applyBadge)
          r.appendChild(meta, rowTop)

          let descEl = makeEl[R, N](r, "p", "ct-settings-item-desc")
          addText(r, descEl, d.description)
          r.appendChild(meta, descEl)

          if item.validationError.len > 0:
            let vErr = makeEl[R, N](r, "div", "ct-settings-validation-err")
            addText(r, vErr, item.validationError)
            r.appendChild(meta, vErr)

          r.appendChild(card, meta)

          let right = makeEl[R, N](r, "div", "ct-settings-item-right")
          r.appendChild(right, renderSettingControl[R, N](r, vm, item))
          if item.isModified:
            let rst = makeEl[R, N](r, "button", "ct-settings-ghost-btn ct-settings-reset-btn")
            setElAttr(r, rst, "type", "button")
            setElAttr(r, rst, "data-setting-reset", d.key)
            addText(r, rst, "Reset")
            bindOperation(r, rst, "settings.reset-one", makeResetSettingRun(vm, d.key))
            r.appendChild(right, rst)
          r.appendChild(card, right)
          r.appendChild(list, card)
        r.appendChild(mainPane, list)
  r.appendChild(body, mainPane)
  r.appendChild(root, body)
  root
