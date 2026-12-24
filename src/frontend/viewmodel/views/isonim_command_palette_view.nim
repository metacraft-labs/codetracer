## views/isonim_command_palette_view.nim
##
## IsoNim DOM-rendering view for the Command Palette panel.
##
## Renders a live, reactive DOM tree driven by ``CommandPaletteVM``
## signals.  Replaces the legacy Karax ``method render`` in
## ``frontend/ui/command.nim`` (the IsoNim view is the single source
## of truth for the panel's DOM).
##
## The legacy panel rendered an input field plus a dropdown of
## per-kind ``commandResultView`` rows (file paths, program-search
## snippets, symbol-kind suffixes, agent passthrough).  This first
## iteration intentionally renders the common path — one row per
## ``CommandPaletteResultEntry`` with the entry's display ``value``
## verbatim plus stable per-kind / per-level CSS modifiers.  The
## rich per-kind rendering paths remain a follow-up captured in the
## VM doc-comment.
##
## One generic proc renders, under every renderer, the outer
## structure mirroring the legacy ``command-view`` layout::
##
##   div.component-container.command-container[.hidden]
##     div.command-view
##       div.command-input-row
##         input.command-input-field        (placeholder + value bound)
##         span.command-input-placeholder   (autocomplete hint)
##       div.command-results
##         div.command-result[.command-{kind}][.command-{level}]
##                            [.command-selected][.command-even|odd]
##           span.command-result-value      (entry.value verbatim)
##           span.command-result-suffix     (symbolKind suffix)
##         div.command-empty-overlay[.hidden]
##           text "No matching result found."
##
## Reactive surface:
## - One outer ``createRenderEffect`` rebuilds the result rows and
##   toggles the empty-state placeholder + the overlay hidden modifier
##   whenever any source signal (``isActive`` / ``results`` /
##   ``selectedIndex`` / ``inputValue`` / ``inputPlaceholder`` /
##   ``mode``) changes.  Mirrors the trace_log / scratchpad /
##   filesystem pattern (DSL builds the static shell, imperative
##   renderer ops inside the effect handle the dynamic content).

import std/strutils
when defined(ctWasmCore):
  # The command-frame renderer the WebAssembly core draws through
  # (`src/frontend/web_core`), imported before the generic procs below.
  import isonim/web/frame_renderer
  import ./frame_mock_events
when defined(js):
  # Enter and Space on a `role="button"` row are its click.
  import ./isonim_activation

import isonim/core/[signals, computation]
import isonim/dsl/ui
import isonim/dsl/components
import isonim/testing/mock_dom

# The generic procs expand the DSL at their caller.
export signals, computation, components

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../store/types
import ../viewmodels/command_palette_vm
from ../viewmodels/omnibar_vm import OmnibarPlaceholder, OmnibarMode,
  classifyOmnibarQuery, omFile, omCommand, omSymbol

const CommandPaletteContainerClass* = "component-container command-container"
  ## Verbatim string the legacy ``componentContainerClass(
  ## "command-container")`` template produced.  Exposed for headless
  ## tests so they assert against the exact class string (and so the
  ## existing ``static/styles/components/command.styl`` rules keep
  ## targeting the same selector).

const CommandPaletteSurfaceClass* = "command-view"
  ## CSS class on the inner panel surface — the wrapper inside which
  ## the input row + results dropdown live.  Distinct from the
  ## ``command-container`` outer wrapper so the styling rules can
  ## target the active surface independently of the GoldenLayout
  ## container.

const CommandPaletteSurfaceId* = "command-view"
  ## Legacy id consumed by the global shortcut/mousedown integration.

const CommandPaletteResultsClass* = "command-results"
  ## CSS class on the dropdown results container.  Mirrors the
  ## legacy ``command-results`` block the Karax view rendered for
  ## the dropdown rows.

const CommandPaletteResultRowClass* = "command-result"
  ## Base CSS class applied to every dropdown row.  Per-kind /
  ## per-level / selected / zebra modifiers append after this base
  ## class string.

const CommandPaletteEmptyStateText* = "No matching result found."
  ## The no-results line when nothing names what was searched (and before
  ## anything is typed). With a query, `emptyStateText` says what found
  ## nothing (D-112).
  ## Placeholder copy rendered when the palette is open but has no
  ## matching results.  Kept as a constant so the view, the headless
  ## tests, and any future fixture builder share one source of truth.
  ## Name-spaced (vs. the ``EmptyStateText`` in trace_log_view and
  ## ``FilesystemEmptyStateText``) so importing both modules from the
  ## test suite does not collide.

const CommandPaletteHiddenModifier* = "hidden"
  ## CSS modifier class appended to the outer container when the
  ## palette is closed and to the empty overlay when there are
  ## results to show.  Name-spaced as a const so tests can assert on
  ## it without re-stringifying.

const CommandPaletteInputFieldClass* = "command-input-field"
  ## CSS class on the input field.  Distinct from the legacy Karax
  ## ``command-input`` selector so styles can target the IsoNim
  ## variant separately if needed; both classes coexist in the
  ## stylesheet for the migration window.

const CommandPaletteInputId* = "command-query-text"
  ## Legacy id used by renderer shortcuts and the command palette bridge.

const CommandPalettePlaceholderClass* = "command-input-placeholder"
  ## CSS class on the autocomplete hint span rendered behind the
  ## input field.  The legacy view used the same selector — the
  ## name-spaced const here keeps the IsoNim view authoritative.

# ---------------------------------------------------------------------------
# Reactive helpers used inside the render effect
# ---------------------------------------------------------------------------

proc resultKindClass*(kind: CommandPaletteResultKind): string =
  ## Map a ``CommandPaletteResultKind`` enum to the CSS modifier
  ## the legacy ``commandResultView`` proc applied per row.  Keeps
  ## the view stable as the kind enum gains variants.
  case kind
  of cprkCommand: "command-command"
  of cprkFile: "command-file"
  of cprkProgram: "command-program"
  of cprkTextSearch: "command-text-search"
  of cprkSymbol: "command-symbol"
  of cprkAgent: "command-agent"
  of cprkProjectAction: "command-project-action"

proc resultLevelClass*(level: CommandPaletteNotificationLevel): string =
  ## Map a ``CommandPaletteNotificationLevel`` enum to the CSS
  ## modifier the legacy view applied for warning/error diagnostics.
  ## ``cpnlInfo`` returns the empty string so the row's class string
  ## stays clean for the standard branch.
  case level
  of cpnlInfo: ""
  of cpnlWarning: "command-warn"
  of cpnlError: "command-error"
  of cpnlSuccess: "command-success"

proc rowZebraClass*(index: int): string =
  ## Zebra modifier — even rows get ``command-even``, odd rows get
  ## ``command-odd``.  Mirrors the legacy class string the Karax
  ## view emitted for alternating-row styling.
  if (index and 1) == 0:
    "command-even"
  else:
    "command-odd"

proc resultRowClass*(entry: CommandPaletteResultEntry; index: int;
                     selected: bool; keyNavigation = false): string =
  ## Compose the full class string for a single dropdown row.  The
  ## base class is followed by per-kind, per-level, zebra, and
  ## selected modifiers in a stable order so tests can assert on the
  ## exact string.  Empty modifiers (e.g. ``cpnlInfo``) are skipped
  ## so the class string never carries spurious double spaces.
  ##
  ## The selected row is what Enter runs.  It shows key-focus only once the arrow
  ## keys have moved onto the rows; until then the keyboard is in the search
  ## field, which shows key-focus, and the row has the chosen fill (D-28).
  var parts = @["ct-menu-item", CommandPaletteResultRowClass, resultKindClass(entry.kind)]
  let lvl = resultLevelClass(entry.level)
  if lvl.len > 0:
    parts.add lvl
  if entry.note:
    # A message, not a choice (D-112): no hover, no click, the arrows skip it.
    parts.add "command-note"
  parts.add rowZebraClass(index)
  # A message row is never the row Enter runs, so it never takes the chosen
  # fill or key-focus, even when it is the only row (D-112).
  if selected and not entry.note:
    parts.add "command-selected"
    parts.add (if keyNavigation: "ct-menu-item--active" else: "ct-menu-item--chosen")
  parts.join(" ")

proc rowSuffixText*(entry: CommandPaletteResultEntry): string =
  ## The dim detail drawn right after the row's name (D-113): a file's
  ## folder, a command's menu, a build task's command; for a symbol, its kind
  ## and where it is ("function · pricing.rb:18").
  if entry.kind == cprkSymbol and entry.symbolKind.len > 0:
    var at = entry.file
    let slash = at.rfind('/')
    if slash >= 0:
      at = at[slash + 1 .. ^1]
    if at.len > 0 and entry.line > 0:
      at.add ":" & $entry.line
    if at.len > 0: entry.symbolKind & " \u00B7 " & at else: entry.symbolKind
  else:
    entry.detail

proc sectionCounts*(entries: openArray[CommandPaletteResultEntry]): seq[int] =
  ## For each row, how many rows that can be chosen its section holds: the
  ## count a heading shows (D-113). A section is a run of rows with the same
  ## non-empty `section`.
  result = newSeq[int](entries.len)
  var i = 0
  while i < entries.len:
    var j = i
    var n = 0
    while j < entries.len and entries[j].section == entries[i].section:
      if not entries[j].note:
        inc n
      inc j
    for k in i ..< j:
      result[k] = n
    i = j

proc startsSection*(entries: openArray[CommandPaletteResultEntry]; i: int): bool =
  ## Whether row `i` is the first of a section, so its heading goes above it.
  entries[i].section.len > 0 and
    (i == 0 or entries[i - 1].section != entries[i].section)

proc rowLabelText*(entry: CommandPaletteResultEntry): string =
  ## What the row shows: its ``label`` (a file's name) or, without one, its
  ## ``value``.
  if entry.label.len > 0: entry.label else: entry.value

proc labelRuns*(text: string; marks: openArray[int]): seq[(string, bool)] =
  ## `text` cut into runs of letters the query matched (`true`) and letters
  ## it did not (`false`), in order. The matched runs are drawn in the brand
  ## text colour (D-112); the code found them all along and the row printed
  ## the plain name. Marks outside the text, repeated or out of order are
  ## ignored.
  var matched = newSeq[bool](text.len)
  for i in marks:
    if i >= 0 and i < text.len:
      matched[i] = true
  var i = 0
  while i < text.len:
    let m = matched[i]
    var j = i
    while j < text.len and matched[j] == m:
      inc j
    result.add (text[i ..< j], m)
    i = j

proc emptyStateText*(query: string): string =
  ## The no-results line, saying what found nothing (D-112).
  if query.len == 0:
    return CommandPaletteEmptyStateText
  if query.strip == ":":
    # `:` alone lists every command: nothing listed means there are none
    # (the shared classification calls a bare `:` a file query).
    return "No commands found"
  let classified = classifyOmnibarQuery(query)
  let needle = classified.needle
  if needle.len == 0:
    return CommandPaletteEmptyStateText
  case classified.mode
  of omFile: "No files match \u201C" & needle & "\u201D"
  of omCommand: "No commands match \u201C" & needle & "\u201D"
  of omSymbol: "No symbols match \u201C" & needle & "\u201D"
  else: CommandPaletteEmptyStateText

proc containerClass*(isActive: bool): string =
  ## Outer container class string — appends the ``hidden`` modifier
  ## when the palette is closed.  Mirrors the legacy
  ## ``classnames("command-container", "hidden": not active)``.
  if isActive:
    CommandPaletteContainerClass
  else:
    CommandPaletteContainerClass & " " & CommandPaletteHiddenModifier

# ---------------------------------------------------------------------------
# The panel, for every renderer
# ---------------------------------------------------------------------------

proc renderResultRow[R, N](r: R; vm: CommandPaletteVM;
                           entry: CommandPaletteResultEntry;
                           index: int; selected: bool;
                           keyNavigation: bool): N =
  ## Render a single dropdown row (D-113): the design system's menu row with
  ## no icon (Nikolay, 2026-12-24), the name (matched letters in the brand colour), the dim
  ## detail right after it, and at the right the shortcut, a pill or the
  ## submenu chevron. Click handler invokes ``vm.runResult`` — the run the
  ## bridge wires to the legacy interpreter (``onResultRun``). A message row
  ## (``note``) runs nothing.
  mixin appendChild, setAttribute
  let cls = resultRowClass(entry, index, selected, keyNavigation)
  let suffix = rowSuffixText(entry)
  let rowIndex = index
  let isNote = entry.note
  let detailCls = "command-result-suffix command-result-detail" &
    (if entry.detailIsCode: " command-result-detail-code" else: "")
  var label: N
  let row = ui(r):
    tdiv(role = "button", tabindex = "0", class = cls,
         onclick = proc() =
           if not isNote:
             vm.runResult(rowIndex)):
      span(ref = label, class = "command-result-value ct-menu-item-label"):
        discard
      span(class = detailCls):
        text suffix
  for (part, matched) in labelRuns(rowLabelText(entry), entry.marks):
    let piece = part
    let node =
      if matched:
        ui(r):
          span(class = "command-result-match"):
            text piece
      else:
        ui(r):
          text piece
    r.appendChild(label, node)
  if entry.keys.len > 0:
    # The shortcut, where every menu in the app prints it (D-109).
    let keys = entry.keys
    let keysNode = ui(r):
      span(class = "command-result-keys ct-menu-item-sublabel"):
        text keys
    r.appendChild(row, keysNode)
  if entry.tag.len > 0:
    # A pill (D-90): a mode's prefix, or a build task's "default".
    let tag = entry.tag
    let tagCls = "command-result-tag" &
      (if entry.tagIsCode: " command-result-tag-code" else: "")
    let tagNode = ui(r):
      span(class = tagCls):
        text tag
    r.appendChild(row, tagNode)
  if entry.opensMenu:
    # A menu folder: choosing it lists its items (`:View: `).
    let trailing = ui(r):
      span(class = "ct-menu-item-trailing"):
        discard
    r.appendChild(row, trailing)
  if isNote:
    r.setAttribute(row, "aria-disabled", "true")
  row

proc renderSectionHeader[R, N](r: R; title: string; count: int;
                               showCount: bool): N =
  ## A section's heading (D-113): its name, quiet and in sentence case, and,
  ## for search results, how many rows it holds.
  mixin appendChild
  let head = ui(r):
    tdiv(class = "command-section-header", role = "presentation"):
      span(class = "command-section-title"):
        text title
  if showCount:
    let n = $count
    let countNode = ui(r):
      span(class = "command-section-count"):
        text n
    r.appendChild(head, countNode)
  head

proc renderCommandPalettePanel*[R, N](r: R; vm: CommandPaletteVM): N =
  ## The Command Palette panel, for every renderer.
  ##
  ## The static shell (outer container + surface + input row +
  ## results dropdown + empty overlay) is built once via the DSL.
  ## A single outer ``createRenderEffect`` rebuilds the dynamic
  ## content whenever any source signal changes.
  mixin setAttribute, clearChildren, appendChild
  var outerContainer: N
  var inputField: N
  var placeholderSpan: N
  var resultsContainer: N
  var emptyContainer: N

  let panel = ui(r):
    tdiv(ref = outerContainer, class = CommandPaletteContainerClass):
      tdiv(id = CommandPaletteSurfaceId, class = CommandPaletteSurfaceClass):
        tdiv(class = "command-input-row"):
          input(ref = inputField, `type` = "text",
                id = CommandPaletteInputId,
                name = "command-query",
                # PLAT-49: the one omnibar placeholder, the Omnibar
                # ViewModel's — the terminal and GPUI draw the same words.
                placeholder = OmnibarPlaceholder,
                class = CommandPaletteInputFieldClass &
                  " mousetrap ct-input-com-pal ct-input-search-image",
                autocomplete = "off",
                autocorrect = "off",
                autocapitalize = "off",
                spellcheck = "false")
          span(ref = placeholderSpan, class = CommandPalettePlaceholderClass):
            text ""
        tdiv(ref = resultsContainer, class = CommandPaletteResultsClass):
          discard
        tdiv(ref = emptyContainer, class = "command-empty-overlay"):
          text CommandPaletteEmptyStateText

  createRenderEffect proc() =
    # -- Outer container visibility --
    r.setAttribute(outerContainer, "class", containerClass(vm.isActive.val))

    # -- Input field value + placeholder --
    r.setAttribute(inputField, "value", vm.inputValue.val)
    r.setAttribute(placeholderSpan, "data-hint", vm.inputPlaceholder.val)
    # The placeholder span renders the hint as its inline text so
    # the headless tests can assert on the visible content without
    # parsing data-attributes.
    r.clearChildren(placeholderSpan)
    if vm.inputPlaceholder.val.len > 0:
      let hint = vm.inputPlaceholder.val
      let typed = vm.inputValue.val
      if typed.len > 0 and typed.len <= hint.len and hint.startsWith(typed):
        # The typed letters are already drawn by the field: under them the
        # hint keeps their place but is not painted, or every typed letter
        # was drawn twice and read as bold (D-112).
        let typedPart = typed
        let rest = hint[typed.len .. ^1]
        let typedNode = ui(r):
          span(class = "command-input-placeholder-typed"):
            text typedPart
        let restNode = ui(r):
          text rest
        r.appendChild(placeholderSpan, typedNode)
        r.appendChild(placeholderSpan, restNode)
      else:
        let hintNode = ui(r):
          text hint
        r.appendChild(placeholderSpan, hintNode)

    # -- Results --
    let entries = vm.results.val
    let selectedIdx = vm.selectedIndex.val
    let keyNavigation = vm.keyNavigation.val
    r.clearChildren(resultsContainer)
    if entries.len == 0:
      r.setAttribute(resultsContainer, "class",
                     CommandPaletteResultsClass & " " &
                       CommandPaletteHiddenModifier)
    else:
      r.setAttribute(resultsContainer, "class", CommandPaletteResultsClass)
      let counts = sectionCounts(entries)
      let searching = vm.inputValue.val.len > 0
      for i, entry in entries:
        if startsSection(entries, i):
          let head = renderSectionHeader[R, N](r, entry.section, counts[i],
                                               searching)
          r.appendChild(resultsContainer, head)
        let isSelected = (i == selectedIdx)
        let row = renderResultRow[R, N](r, vm, entry, i, isSelected, keyNavigation)
        r.appendChild(resultsContainer, row)


    # -- Empty-state overlay --
    r.clearChildren(emptyContainer)
    let emptyText = emptyStateText(vm.inputValue.val)
    let emptyNode = ui(r):
      text emptyText
    r.appendChild(emptyContainer, emptyNode)
    if vm.isActive.val and entries.len == 0 and vm.inputValue.val.len > 0:
      r.setAttribute(emptyContainer, "class", "command-empty-overlay")
    else:
      r.setAttribute(emptyContainer, "class",
                     "command-empty-overlay " & CommandPaletteHiddenModifier)

  panel

proc mountIsoNimCommandPalettePanel*[R, N](r: R; container: N;
                                           vm: CommandPaletteVM) =
  ## Mount the panel as a child of `container` through `r`, as the browser's
  ## overload below does through `WebRenderer`: the debug shell's palette
  ## host, for a native renderer drawing the caption bar.
  mixin appendChild
  r.appendChild(container, renderCommandPalettePanel[R, N](r, vm))

when defined(js):
  proc mountIsoNimCommandPalettePanel*(container: isonim_dom.Element;
                                       vm: CommandPaletteVM) =
    ## Mount the IsoNim Command Palette panel as a child of
    ## ``container``.  Reactive effects handle every subsequent
    ## update — no manual redraw is needed.
    let r = WebRenderer()
    let panel = renderCommandPalettePanel[WebRenderer, isonim_dom.Element](r, vm)
    isonim_dom.appendChild(isonim_dom.Node(container),
                           isonim_dom.Node(panel))
