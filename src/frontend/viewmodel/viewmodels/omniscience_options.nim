## Pure, renderer-free per-editor Omniscience options & context menu model.
##
## Compiles identically on C, JS, and WASM (zero DOM imports; optional JS
## `localStorage` persistence behind `when defined(js)`).
##
## Design contract:
## - Every editor instance holds its own local `OmniscienceEditorOptions` copy
##   initialized from the global default (`getDefaultOmniscienceOptions`).
## - Modifying an option in the editor's right-click menu affects ONLY that
##   current editor — never other open editors — and keeps the menu open so the
##   user can make multiple modifications before dismissing the menu.
## - The explicit "Set as Default" action promotes the current editor's options
##   to become the defaults for newly opened editors.
## - Label alignment (`olaAfterCode` vs `olaAlignedColumn`) lets users choose
##   between the original immediately-after-source-code placement and optional
##   vertical column alignment.

import std/strutils
import ./flow_layout

type
  OmniscienceDisplayMode* = enum
    odmDefault   ## Shipped right-of-code / aligned-column chips + loop slider
    odmInline    ## True mid-line token inlays
    odmTimeline  ## Unified Timeline mode: non-loop sub-lines + zoomable loop table

  OmniscienceLabelAlignment* = enum
    olaAfterCode      ## Place chips immediately after each line's source code
    olaAlignedColumn  ## Align chips along a shared vertical column rail

  OmniscienceEditorOptions* = object
    displayMode*: OmniscienceDisplayMode
    valueFilter*: FlowValueDisplayFilter
    labelAlignment*: OmniscienceLabelAlignment

  OmniscienceMenuActionKind* = enum
    omaHeader
    omaSeparator
    omaSetDisplayMode
    omaSetValueFilter
    omaToggleLabelAlignment
    omaSetAsDefault

  OmniscienceMenuItemSpec* = object
    kind*: OmniscienceMenuActionKind
    label*: string
    hint*: string
    checked*: bool
    isRadio*: bool
    keepOpen*: bool
    disabled*: bool
    displayMode*: OmniscienceDisplayMode
    valueFilter*: FlowValueDisplayFilter

  OmniscienceOptionsRegistry* = object
    defaults*: OmniscienceEditorOptions

const
  OmniscienceDefaultsStorageKey* = "ct.omniscience.editorDefaults.v1"

func defaultOmniscienceEditorOptions*(): OmniscienceEditorOptions =
  ## Canonical factory defaults matching the approved CodeTracer Omniscience UX:
  ## Default mode, Before & After values, chips placed immediately after source code.
  OmniscienceEditorOptions(
    displayMode: odmDefault,
    valueFilter: fvdfBeforeAndAfter,
    labelAlignment: olaAfterCode)

func initOmniscienceOptionsRegistry*(
    initial: OmniscienceEditorOptions = defaultOmniscienceEditorOptions()):
    OmniscienceOptionsRegistry =
  OmniscienceOptionsRegistry(defaults: initial)

func newLocalOptions*(reg: OmniscienceOptionsRegistry): OmniscienceEditorOptions =
  ## Create an independent local options snapshot for a newly opened editor.
  reg.defaults

func matchesDefaults*(reg: OmniscienceOptionsRegistry;
                      opts: OmniscienceEditorOptions): bool =
  opts == reg.defaults

proc setAsDefault*(reg: var OmniscienceOptionsRegistry;
                   opts: OmniscienceEditorOptions) =
  ## Promote the current editor's local options to become the global defaults
  ## for future editors.
  reg.defaults = opts

func serializeOmniscienceOptions*(opts: OmniscienceEditorOptions): string =
  let m = case opts.displayMode
    of odmDefault: "default"
    of odmInline: "inline"
    of odmTimeline: "timeline"
  let f = case opts.valueFilter
    of fvdfBefore: "before"
    of fvdfAfter: "after"
    of fvdfBeforeAndAfter: "before-after"
  let a = case opts.labelAlignment
    of olaAfterCode: "after-code"
    of olaAlignedColumn: "aligned-column"
  m & "|" & f & "|" & a

func parseOmniscienceOptions*(raw: string): OmniscienceEditorOptions =
  result = defaultOmniscienceEditorOptions()
  let parts = raw.strip().split('|')
  if parts.len < 3:
    return
  case parts[0]
  of "default": result.displayMode = odmDefault
  of "inline": result.displayMode = odmInline
  of "timeline", "multiline", "loop-timeline": result.displayMode = odmTimeline
  else: discard
  case parts[1]
  of "before": result.valueFilter = fvdfBefore
  of "after": result.valueFilter = fvdfAfter
  of "before-after": result.valueFilter = fvdfBeforeAndAfter
  else: discard
  case parts[2]
  of "after-code": result.labelAlignment = olaAfterCode
  of "aligned-column": result.labelAlignment = olaAlignedColumn
  else: discard

func applyMenuAction*(opts: var OmniscienceEditorOptions;
                      reg: var OmniscienceOptionsRegistry;
                      spec: OmniscienceMenuItemSpec): bool =
  ## Apply one menu click to `opts` (and `reg` ONLY for `omaSetAsDefault`).
  ## Returns `true` when state changed.
  case spec.kind
  of omaHeader, omaSeparator:
    false
  of omaSetDisplayMode:
    if opts.displayMode != spec.displayMode:
      opts.displayMode = spec.displayMode
      true
    else: false
  of omaSetValueFilter:
    if opts.valueFilter != spec.valueFilter:
      opts.valueFilter = spec.valueFilter
      true
    else: false
  of omaToggleLabelAlignment:
    opts.labelAlignment =
      if opts.labelAlignment == olaAlignedColumn: olaAfterCode
      else: olaAlignedColumn
    true
  of omaSetAsDefault:
    if not reg.matchesDefaults(opts):
      reg.setAsDefault(opts)
      true
    else: false

func buildOmniscienceContextMenuSpec*(
    opts: OmniscienceEditorOptions;
    reg: OmniscienceOptionsRegistry;
    includeModeSelector: bool = true;
    justSavedDefault: bool = false): seq[OmniscienceMenuItemSpec] =
  ## Declarative specification of the per-editor multi-modification Omniscience
  ## right-click context menu. Every interactive toggle sets `keepOpen = true`
  ## so the user can make multiple changes before dismissing the menu.
  result = @[]
  result.add OmniscienceMenuItemSpec(
    kind: omaHeader,
    label: "Omniscience · This Editor")

  if includeModeSelector:
    for (m, lbl) in [
      (odmDefault, "Default"),
      (odmInline, "Inline"),
      (odmTimeline, "Timeline"),
    ]:
      result.add OmniscienceMenuItemSpec(
        kind: omaSetDisplayMode,
        label: lbl,
        checked: opts.displayMode == m,
        isRadio: true,
        keepOpen: true,
        displayMode: m)
    result.add OmniscienceMenuItemSpec(kind: omaSeparator)

  result.add OmniscienceMenuItemSpec(
    kind: omaHeader,
    label: "Values")
  for (f, lbl) in [
    (fvdfBefore, "Before"),
    (fvdfAfter, "After"),
    (fvdfBeforeAndAfter, "Before & After"),
  ]:
    result.add OmniscienceMenuItemSpec(
      kind: omaSetValueFilter,
      label: lbl,
      checked: opts.valueFilter == f,
      isRadio: true,
      keepOpen: true,
      valueFilter: f)

  result.add OmniscienceMenuItemSpec(kind: omaSeparator)
  result.add OmniscienceMenuItemSpec(
    kind: omaToggleLabelAlignment,
    label: "Align labels in column",
    hint: if opts.labelAlignment == olaAlignedColumn: "Column" else: "After code",
    checked: opts.labelAlignment == olaAlignedColumn,
    isRadio: false,
    keepOpen: true)

  result.add OmniscienceMenuItemSpec(kind: omaSeparator)
  let isDefault = reg.matchesDefaults(opts)
  result.add OmniscienceMenuItemSpec(
    kind: omaSetAsDefault,
    label: if justSavedDefault: "Saved as Default" else: "Set as Default",
    hint: if isDefault: "Current default" else: "",
    checked: isDefault,
    isRadio: false,
    keepOpen: true,
    disabled: isDefault and not justSavedDefault)

# ---------------------------------------------------------------------------
# Process-wide default registry (backed by `localStorage` on JS)
# ---------------------------------------------------------------------------

var globalOmniscienceRegistry* = initOmniscienceOptionsRegistry()
var globalRegistryLoaded = false

when defined(js):
  proc jsLoadOmniscienceDefaults(key: cstring): cstring {.importjs: """
    (function(k){
      try { return (typeof localStorage !== 'undefined' && localStorage.getItem(k)) || ''; }
      catch (e) { return ''; }
    })(#)
  """.}

  proc jsSaveOmniscienceDefaults(key, val: cstring) {.importjs: """
    (function(k, v){
      try { if (typeof localStorage !== 'undefined') localStorage.setItem(k, v); }
      catch (e) {}
    })(#, #)
  """.}

proc ensureGlobalOmniscienceDefaultsLoaded*() =
  if globalRegistryLoaded:
    return
  globalRegistryLoaded = true
  when defined(js):
    let saved = $jsLoadOmniscienceDefaults(cstring(OmniscienceDefaultsStorageKey))
    if saved.len > 0:
      globalOmniscienceRegistry.defaults = parseOmniscienceOptions(saved)

proc getDefaultOmniscienceOptions*(): OmniscienceEditorOptions =
  ensureGlobalOmniscienceDefaultsLoaded()
  globalOmniscienceRegistry.defaults

proc saveDefaultOmniscienceOptions*(opts: OmniscienceEditorOptions) =
  ensureGlobalOmniscienceDefaultsLoaded()
  globalOmniscienceRegistry.setAsDefault(opts)
  when defined(js):
    jsSaveOmniscienceDefaults(
      cstring(OmniscienceDefaultsStorageKey),
      cstring(serializeOmniscienceOptions(opts)))
