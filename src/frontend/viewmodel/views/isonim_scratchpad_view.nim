## views/isonim_scratchpad_view.nim
##
## IsoNim DOM-rendering view for the Scratchpad panel.
##
## Renders a live, reactive DOM tree driven by ``ScratchpadVM`` signals.
## Replaces the legacy Karax ``method render`` in
## ``frontend/ui/scratchpad.nim`` (the IsoNim view is the single source
## of truth for the panel's DOM).
##
## The legacy panel renders each value via the rich
## ``ValueComponent`` Karax sub-tree (expandable trees, charts, inline /
## verbose toggles).  ``ScratchpadValueEntry`` only carries a flattened
## value preview, so this view restores the stable outer ``value-*`` DOM
## that the legacy ``ValueComponent`` produced for collapsed atom/error
## values.  True expandable children and history charts still require
## the original backend ``Value`` tree and remain outside this VM shape.
##
## One generic view (`renderScratchpadPanel[R, N]`) produces the outer
## structure mirroring the legacy ``componentContainerClass(
## "active-state")`` layout::
##
##   div#scratchpadComponent-0.component-container.active-state
##     div.value-components-container
##       div.scratchpad-value-view (one per entry)
##         button#close-element.ct-button-image-sm-secondary.ct-panel-close.ct-mr-2
##         div.value-expanded.border-value-0.value-expanded-name
##           div.value-expanded-atom-parent
##             div.value-name-container
##               span.value-name
##             div > span.value-view > div/span.value-expanded-text
##       div.empty-overlay
##         text "You can add values from other components by ..."
##
## Reactive surface:
## - One ``createRenderEffect`` rebuilds the value list whenever
##   ``entries`` changes and toggles the empty-state placeholder.
##   Mirrors the trace_log / request_panel pattern (DSL builds the
##   static shell, imperative renderer ops inside the effect handle
##   the row list).

import std/[sets, unicode]
when defined(ctWasmCore):
  # The command-frame renderer the WebAssembly core draws through
  # (`src/frontend/web_core`), imported before the generic procs below.
  import isonim/web/frame_renderer
  import ./frame_mock_events
import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]

when defined(js):
  # The DSL's calls on a `WebRenderer` resolve where the generic view is
  # instantiated; the overloads must be in scope there.
  import isonim/web/web_renderer

import ../store/types
import ../viewmodels/scratchpad_vm
import ../viewmodels/origin_chain_types

# The generic view expands the DSL where it is instantiated.
export signals, computation, components

# Re-export so callers can `import isonim_scratchpad_view` and reach
# the helpers exercised by the headless tests.
export origin_chain_types

const ScratchpadContainerClass* = "component-container active-state"
  ## Verbatim string the legacy ``componentContainerClass(
  ## "active-state")`` template produced.  Exposed for headless tests
  ## so they assert against the exact class string.

const ScratchpadEmptyStateText* =
  "Right-click on values in the Call Trace, Flow, or State panes to add " &
  "them here for comparison."
  ## Placeholder copy rendered when no values have been pinned yet: the
  ## wording of the spec, verbatim (codetracer-specs
  ## `GUI/Core-Panes/Scratchpad-Pane.md`, "Empty State").

const CloseButtonClass* =
  "ct-button-image-sm-secondary ct-panel-close ct-mr-2 scratchpad-value-close"
  ## Class string the legacy panel attached to the per-row close
  ## button, plus the existing page-object hook for the clickable icon.
  ## Kept as a constant so the view + tests share one source.

# ---------------------------------------------------------------------------
# Reactive helpers used inside DSL expressions
# ---------------------------------------------------------------------------

type
  ScratchpadRowKind* = enum
    srValue     ## a pinned value, or a part of one (depth > 0)
    srReading   ## one reading of a value pinned more than once (D-115)

  ScratchpadRowView* = object
    expression*: string
    path*: string
    valueText*: string
    typeName*: string
    isExpanded*: bool
    hasChildren*: bool
      ## The row opens: a value with parts, or one with several readings.
    depth*: int
    isError*: bool
    isLiteral*: bool
    entryIndex*: int
    kind*: ScratchpadRowKind
    readingIndex*: int
      ## The reading a ``srReading`` row shows; -1 on a value row.
    note*: string
      ## Under a pinned value: where and when it was taken (D-115).
    tickText*: string
      ## A reading row's moment, at its right end.

proc flattenScratchpadEntry(
    name: string;
    valueText: string;
    typeName: string;
    isError: bool;
    isLiteral: bool;
    hasChildren: bool;
    children: seq[Variable];
    expandedPaths: HashSet[string];
    depth: int;
    path: string;
    entryIndex: int;
    result: var seq[ScratchpadRowView]) =

  let expanded = path in expandedPaths
  result.add(ScratchpadRowView(
    expression: name,
    path: path,
    valueText: valueText,
    typeName: typeName,
    isExpanded: expanded,
    hasChildren: hasChildren,
    depth: depth,
    isError: isError,
    isLiteral: isLiteral,
    entryIndex: entryIndex,
    readingIndex: -1
  ))

  if expanded and hasChildren:
    for child in children:
      let childPath = path & "." & child.name
      flattenScratchpadEntry(
        child.name,
        child.value,
        child.typeName,
        isError = false,
        isLiteral = false,
        child.hasChildren,
        child.children,
        expandedPaths,
        depth + 1,
        childPath,
        entryIndex,
        result
      )

proc tickLabel*(reading: ScratchpadReading): string =
  ## ``tick 2104`` — the recording's tick a reading was taken at, as the
  ## Event Log's tick column numbers moments; empty when unknown.
  if reading.known: "tick " & $reading.ticks else: ""

proc readingLabel*(reading: ScratchpadReading; index: int): string =
  ## A reading's name in an opened row: its loop pass, as the flow's loop
  ## counter numbers passes, else its place in the list.
  if reading.known and reading.iteration >= 0:
    "pass " & $reading.iteration
  else:
    "#" & $(index + 1)

proc samePlace(readings: openArray[ScratchpadReading]): bool =
  ## Every reading was taken at one known file and line.
  if readings.len == 0 or not readings[0].known:
    return false
  for r in readings:
    if not r.known or r.path != readings[0].path or r.line != readings[0].line:
      return false
  true

proc noteText*(entry: ScratchpadValueEntry): string =
  ## The grey line under a pinned value (D-115): where and when it was
  ## taken — ``main.rb:109 · tick 2104`` — or, for a value pinned more than
  ## once, where and how many times — ``main.rb:129 · 3 readings``.  Empty
  ## when nothing about it is known.
  let readings = entry.readings
  if readings.len > 1:
    let count = $readings.len & " readings"
    if samePlace(readings): placeLabel(readings[0]) & " · " & count
    else: count
  elif readings.len == 1 and readings[0].known:
    let place = placeLabel(readings[0])
    let tick = tickLabel(readings[0])
    if place.len > 0: place & " · " & tick else: tick
  else:
    ""

proc getScratchpadRowViews*(vm: ScratchpadVM): seq[ScratchpadRowView] =
  let entries = vm.entries.val
  let expandedPaths = vm.expandedPaths.val
  for i, entry in entries:
    let first = result.len
    let several = entry.readings.len > 1
    flattenScratchpadEntry(
      entry.expression,
      entry.valueText,
      entry.typeName,
      entry.isError,
      entry.isLiteral,
      entry.hasChildren or several,
      entry.children,
      expandedPaths,
      depth = 0,
      path = $i,
      entryIndex = i,
      result
    )
    result[first].note = noteText(entry)
    # An opened value pinned more than once: one line per reading, in the
    # order they happened (D-115).
    if several and ($i) in expandedPaths:
      for k, reading in entry.readings:
        result.add(ScratchpadRowView(
          expression: readingLabel(reading, k),
          path: $i & "#" & $k,
          valueText: reading.valueText,
          typeName: entry.typeName,
          depth: 1,
          entryIndex: i,
          kind: srReading,
          readingIndex: k,
          tickText: tickLabel(reading)))

proc rowClass*(isError: bool): string =
  if isError:
    "scratchpad-value-view scratchpad-value-error"
  else:
    "scratchpad-value-view"

proc rowClass*(row: ScratchpadRowView): string =
  result = rowClass(row.isError)
  if row.depth > 0:
    result.add " scratchpad-value-child"
  if row.kind == srReading:
    result.add " scratchpad-value-reading"

# PLAT-2: THE `<error: …>` WRAPPER IS GONE FROM HERE.
#
# It used to be applied at this layer, over a `valueText` whose producer
# (`ui/scratchpad.valueTextRepr`) had ALREADY decided what an error looks like
# — and decided differently, returning the bare `msg`. So one value's error
# rendering was assembled from two modules' halves, and the scratchpad's answer
# differed from the state panel's (bare `msg`) and from the trace log's
# (`<span class="error-trace">`). The presenter now renders `<error: msg>` once,
# for every surface, and `isError` remains only as the flag the CSS modifier
# keys on (`rowClass` above).

proc cellText*(entry: ScratchpadValueEntry): string =
  entry.valueText

proc cellText*(row: ScratchpadRowView): string =
  row.valueText

proc cutFloor*(prop, text: string; wholeUpTo: int): string =
  ## How narrow a name or a value may be cut on a narrow panel (D-118, the
  ## code's value chips' floor, D-59): whole when it has `wholeUpTo`
  ## characters or fewer, else about three characters and "…" (4ch; the
  ## Scratchpad's text is monospace, so a `ch` is one character).  Set as
  ## the CSS variable `prop` and read by scratchpad.styl.
  let n = text.runeLen
  prop & ": " & $(if n <= wholeUpTo: n else: 4) & "ch"

proc valueExpandedClass*(): string =
  "value-expanded border-value-0 value-expanded-name"

proc valueExpandedClass*(row: ScratchpadRowView): string =
  "value-expanded border-value-" & $row.depth & " value-expanded-name"

proc rowPaddingLeft*(row: ScratchpadRowView; pxPerLevel: int): string =
  let depth = row.depth
  if depth > 0: $(depth * pxPerLevel) & "px" else: "0px"

proc valueAtomClass*(entry: ScratchpadValueEntry; index: int): string =
  let parity = if index mod 2 == 0: "atom-even" else: "atom-odd"
  if entry.isError:
    "value-error value-expanded-text"
  else:
    "value-expanded-atom atom-string " & parity & " value-expanded-default"

proc valueAtomClass*(row: ScratchpadRowView; index: int): string =
  let parity = if index mod 2 == 0: "atom-even" else: "atom-odd"
  if row.isError:
    "value-error value-expanded-text"
  else:
    "value-expanded-atom atom-string " & parity & " value-expanded-default"

proc caretClass*(row: ScratchpadRowView): string =
  if row.isExpanded: "caret-expand" else: "caret-collapse"

proc atomOrCompoundClass*(row: ScratchpadRowView): string =
  ## One line whether the row is open or not (D-115): an opened value
  ## used to switch to the compound layout, which put its summary on a line
  ## of its own under the name.
  "value-expanded-atom-parent"

proc expandButtonClass*(row: ScratchpadRowView): string =
  ## The chevron's column is on every row, empty where there is nothing to
  ## open, so every name starts at the same place (D-115).
  if row.hasChildren: "value-expand-button"
  else: "value-expand-button scratchpad-expand-none"

proc rowTooltip*(row: ScratchpadRowView): string =
  ## The row's full text, for its hover tooltip: name, value and type — the
  ## type is shown only here (D-115), as in the Variables panel.
  result = row.expression & " = " & row.valueText
  if row.typeName.len > 0:
    result.add " (" & row.typeName & ")"

proc onCloseClick(vm: ScratchpadVM; index: int): proc() =
  let captured = index
  result = proc() = vm.removeValue(captured)

proc onToggleExpand(vm: ScratchpadVM; path: string): proc() =
  let captured = path
  result = proc() = vm.toggleExpand(captured)

proc onReadingDoubleClick(vm: ScratchpadVM; index, reading: int): proc() =
  ## A reading's double-click: back to the moment it was taken (D-115).
  ## A value row passes reading -1: its double-click does nothing.
  let i = index
  let k = reading
  result = proc() =
    if k >= 0:
      vm.goToReading(i, k)

proc onClearAll(vm: ScratchpadVM): proc() =
  result = proc() = vm.clearAll()

proc pinnedCountText*(vm: ScratchpadVM): string =
  ## The panel bar's count: ``11 values``, ``1 value and 2 chains``.
  let values = vm.entries.val.len
  let chains = vm.chainEntries.val.len
  proc counted(n: int; one, many: string): string =
    $n & " " & (if n == 1: one else: many)
  if chains == 0: counted(values, "value", "values")
  elif values == 0: counted(chains, "chain", "chains")
  else: counted(values, "value", "values") & " and " &
    counted(chains, "chain", "chains")

# ---------------------------------------------------------------------------
# Origin-chain entry rendering (M4 deliverable §3.5 + spec §8.1
# "Scratchpad data model (new entry kind)") — folded card per chain.
# ---------------------------------------------------------------------------

const ScratchpadChainRowClass* = "scratchpad-chain-view"
  ## Outer wrapper class for a pinned-chain card.  Distinct from the
  ## value-row class so CSS can give the card its own visual
  ## treatment (spec §8.1 calls for a folded card with side-by-side
  ## chain-diff support).
const ScratchpadChainTerminatorClass* = "scratchpad-chain-terminator"
const ScratchpadChainHopSummaryClass* = "scratchpad-chain-hop-summary"
const ScratchpadChainCloseClass* =
  "ct-button-image-sm-secondary ct-panel-close ct-mr-2 scratchpad-chain-close"

proc chainCardLabel*(entry: ScratchpadChainEntry): string =
  ## Heading text for a chain card: `<queryVariable>: <hopCount> hop(s) →
  ## <terminator.expression>`.  Exposed as a pure helper so headless
  ## tests can assert against the exact string the view emits.
  let hops = entry.chain.hops.len
  let suffix =
    if entry.chain.terminator.expression.len > 0:
      " → " & entry.chain.terminator.expression
    else: ""
  # "1 hop", not "1 hops" (Nikolay, 2026-12-11).
  entry.chain.queryVariable & ": " & $hops &
    (if hops == 1: " hop" else: " hops") & suffix

proc chainTerminatorIconClass*(entry: ScratchpadChainEntry): string =
  ## Convenience accessor used by the view + tests.  Returns the same
  ## CSS class the inline badge / side-panel terminator row attach so
  ## the chain card visually identifies the terminator kind.
  iconClassForTerminator(entry.chain.terminator.kind)

proc onRemoveChainClick(vm: ScratchpadVM; index: int): proc() =
  let captured = index
  result = proc() = vm.removeChain(captured)

# ---------------------------------------------------------------------------
# Side-by-side chain diff (M4 deliverable §3.5 "side-by-side chain-diff
# support" + spec §8.1 "Scratchpad data model").  Compares two chains
# hop-by-hop and emits a diff row pairing each chain's hop, marking
# mismatches so CSS can highlight them.  The diff algorithm is
# intentionally naive — index-aligned comparison covers the common
# "two recordings of the same code path with one altered intermediate"
# scenario the spec calls out.  A future M5 pass can replace this with
# a real LCS-style diff if telemetry shows the index-aligned variant
# misses real-world cases.
# ---------------------------------------------------------------------------

const
  ScratchpadChainDiffClass* = "scratchpad-chain-diff"
  ScratchpadChainDiffColumnLeftClass* = "scratchpad-chain-diff-left"
  ScratchpadChainDiffColumnRightClass* = "scratchpad-chain-diff-right"
  ScratchpadChainDiffRowClass* = "scratchpad-chain-diff-row"
  ScratchpadChainDiffChangedClass* = "scratchpad-chain-diff-changed"
  ScratchpadChainDiffEmptyHopText* = "—"
    ## Placeholder text rendered in the column whose chain has no hop
    ## at the diff row's index (i.e. the chains have unequal lengths).

type
  ChainDiffRow* = object
    ## One row in the side-by-side diff.  ``leftHop`` /``rightHop`` are
    ## the textual previews of each chain's hop at this index — the
    ## sentinel ``ScratchpadChainDiffEmptyHopText`` marks a missing
    ## hop.  ``changed`` is true when the rendered previews differ.
    leftHop*: string
    rightHop*: string
    changed*: bool

proc chainHopSummaryText*(hop: OriginHop): string =
  ## Textual hop preview used inside the diff cell — kept symmetric
  ## with the folded-card "first/last" preview so the diff stays
  ## readable next to the folded summary.
  hop.targetExpr & " = " & hop.sourceExpr

proc chainDiffRows*(left, right: ScratchpadChainEntry): seq[ChainDiffRow] =
  ## Index-align ``left`` and ``right`` and emit one diff row per hop
  ## index.  Mismatched hops are flagged with ``changed = true``; a
  ## missing hop (one chain shorter than the other) is rendered with
  ## the placeholder ``—`` text in the empty column and is also
  ## flagged as changed.  The terminator row is always appended so
  ## callers can see where each chain bottomed out.
  let maxHops = max(left.chain.hops.len, right.chain.hops.len)
  for i in 0 ..< maxHops:
    let leftText =
      if i < left.chain.hops.len: chainHopSummaryText(left.chain.hops[i])
      else: ScratchpadChainDiffEmptyHopText
    let rightText =
      if i < right.chain.hops.len: chainHopSummaryText(right.chain.hops[i])
      else: ScratchpadChainDiffEmptyHopText
    result.add(ChainDiffRow(
      leftHop: leftText,
      rightHop: rightText,
      changed: leftText != rightText,
    ))
  # Terminator row.  Always rendered so the user can see the final
  # classification side-by-side.  Marked as ``changed`` when the
  # terminator expressions differ.
  let leftTerm = left.chain.terminator.expression
  let rightTerm = right.chain.terminator.expression
  result.add(ChainDiffRow(
    leftHop: "ends at " & leftTerm,
    rightHop: "ends at " & rightTerm,
    changed: leftTerm != rightTerm,
  ))

proc diffRowClass*(row: ChainDiffRow): string =
  ## CSS class for a single diff row — adds the ``changed`` modifier
  ## when the two hops differ so CSS can highlight the row.
  if row.changed: ScratchpadChainDiffRowClass & " " &
    ScratchpadChainDiffChangedClass
  else: ScratchpadChainDiffRowClass

proc diffHeading*(left, right: ScratchpadChainEntry): string =
  ## One-line caption rendered above the diff table so the user knows
  ## which two chains are being compared.
  "Comparing " & left.chain.queryVariable & " and " &
    right.chain.queryVariable

# ---------------------------------------------------------------------------
# The panel, under any renderer (Shared-DOM-Front-Ends D3)
# ---------------------------------------------------------------------------

proc renderRow[R, N](r: R; vm: ScratchpadVM; row: ScratchpadRowView;
                     index: int): N =
  ## Render a single scratchpad row (D-115): a 24px line — the chevron's
  ## column, the name, the value cut with "…" — then, on a pinned value, the
  ## remove × and the grey where-and-when note under the line.  A reading
  ## row (an opened value pinned more than once) shows its pass, its value
  ## and its tick, and goes back to that moment on a double-click.  The
  ## class names are the ones the page objects read (`.value-expanded`,
  ## `.value-name`, `.value-expanded-text`, `.scratchpad-value-close`).
  mixin setAttribute
  let onClick = onCloseClick(vm, row.entryIndex)
  let onToggle = onToggleExpand(vm, row.path)
  let cell = cellText(row)
  let isReading = row.kind == srReading
  # A reading's double-click goes back to its moment; other rows' does
  # nothing (the row itself is not a control, D-115 / 14 Dec).
  let onDouble = onReadingDoubleClick(vm, row.entryIndex,
                                      (if isReading: row.readingIndex else: -1))
  let itemRow = ui(r):
    tdiv(class = rowClass(row), ondblclick = onDouble):
      # The whole value on hover: the row is cut to the panel's width and
      # ends in "…" (scratchpad.styl), so this is where the rest of it is.
      tdiv(class = valueExpandedClass(row),
           padding_left = rowPaddingLeft(row, 16),
           title = rowTooltip(row),
           `data-ct-tooltip-code` = "1"):
        tdiv(class = atomOrCompoundClass(row)):
          tdiv(class = "value-name-container",
               style = cutFloor("--sp-name-floor", row.expression, 4)):
            if row.hasChildren:
              span(class = expandButtonClass(row),
                   title = "Show or hide the value's parts",
                   onclick = onToggle):
                tdiv(class = caretClass(row)):
                  discard
            else:
              span(class = expandButtonClass(row)):
                discard
            span(class = (if isReading: "value-name scratchpad-reading-label"
                          else: "value-name")):
              text row.expression
          tdiv(class = "scratchpad-value-text",
               style = cutFloor("--sp-value-floor", cell, 8)):
            span(class = "value-view"):
              if row.isError:
                tdiv(class = valueAtomClass(row, index)):
                  text cell
              else:
                tdiv(class = valueAtomClass(row, index)):
                  span(class = "value-expanded-text"):
                    text cell
          if isReading and row.tickText.len > 0:
            span(class = "scratchpad-reading-tick"):
              text row.tickText
      if row.depth == 0:
        button(class = CloseButtonClass, id = "close-element",
               title = "Remove from the scratchpad",
               onclick = onClick):
          discard
      if row.depth == 0 and row.note.len > 0:
        tdiv(class = "scratchpad-value-note"):
          text row.note
  # What a right press on the row names (`input/dom_pane_presses`): the
  # pinned value, and on a reading row the reading.
  r.setAttribute(itemRow, "data-scratchpad-entry", $row.entryIndex)
  if isReading:
    r.setAttribute(itemRow, "data-scratchpad-reading", $row.readingIndex)
    r.setAttribute(itemRow, "title", "Double-click to go back to this moment")
  itemRow

proc renderChainDiff[R, N](r: R; left, right: ScratchpadChainEntry;
                           pairIndex: int): N =
  ## Render one side-by-side diff between ``left`` and ``right``.
  ## ``pairIndex`` is recorded as the ``data-pair-index`` attribute so
  ## the headless tests can identify the i-th diff block deterministically.
  ##
  ## The ``rows`` seq is indexed (rather than iterated with ``for row in
  ## rows``) so the DSL closure captures the index — capturing the lent
  ## row directly would violate memory safety on the native test backend.
  let rows = chainDiffRows(left, right)
  let dataPair = $pairIndex
  let card = ui(r):
    tdiv(class = ScratchpadChainDiffClass,
         `data-pair-index` = dataPair):
      tdiv(class = "scratchpad-chain-diff-heading"):
        text diffHeading(left, right)
      tdiv(class = "scratchpad-chain-diff-table"):
        tdiv(class = ScratchpadChainDiffColumnLeftClass):
          for idx in 0 ..< rows.len:
            tdiv(class = diffRowClass(rows[idx])):
              text rows[idx].leftHop
        tdiv(class = ScratchpadChainDiffColumnRightClass):
          for idx in 0 ..< rows.len:
            tdiv(class = diffRowClass(rows[idx])):
              text rows[idx].rightHop
  card

proc renderChainRow[R, N](r: R; vm: ScratchpadVM;
                          entry: ScratchpadChainEntry; index: int): N =
  ## Folded chain card.  Layout (spec §8.1):
  ##   div.scratchpad-chain-view
  ##     button.scratchpad-chain-close
  ##     div.scratchpad-chain-terminator
  ##       span.{terminator-icon-class}
  ##       span : "{queryVariable}: N hops → {terminator.expression}"
  ##     div.scratchpad-chain-hop-summary  (one line per first/last hop)
  let onClick = onRemoveChainClick(vm, index)
  let card = ui(r):
    tdiv(class = ScratchpadChainRowClass):
      button(class = ScratchpadChainCloseClass, id = "chain-close-element",
             title = "Remove from the scratchpad",
             onclick = onClick):
        discard
      tdiv(class = ScratchpadChainTerminatorClass):
        span(class = chainTerminatorIconClass(entry)):
          discard
        span(class = "scratchpad-chain-label"):
          text chainCardLabel(entry)
      tdiv(class = ScratchpadChainHopSummaryClass):
        if entry.chain.hops.len > 0:
          let first = entry.chain.hops[0]
          span(class = "scratchpad-chain-hop"):
            text "first: " & first.targetExpr & " = " & first.sourceExpr
        if entry.chain.hops.len > 1:
          let last = entry.chain.hops[^1]
          span(class = "scratchpad-chain-hop"):
            text "last: " & last.targetExpr & " = " & last.sourceExpr
  card

proc renderScratchpadPanel*[R, N](r: R; vm: ScratchpadVM): N =
  ## The Scratchpad panel, under any renderer; mounted on the desktop by
  ## `ui/panel_host`. The view takes no id: the host it is mounted into
  ## carries `scratchpadComponent-<n>`, and an id names one element.
  ##
  ## The static shell (outer container + value-components-container +
  ## empty-overlay) is built once via the DSL.  A single outer
  ## ``createRenderEffect`` rebuilds the row list whenever ``entries``
  ## changes and also toggles the empty-state placeholder.
  # Bound where instantiated: on JS this module also sees WebRenderer's.
  mixin clearChildren, appendChild, setAttribute, createElement, createTextNode
  var barContainer, countContainer, listContainer, chainListContainer,
      diffContainer, emptyContainer: N

  let panel = ui(r):
    tdiv(class = ScratchpadContainerClass):
      # The panel's bar (D-115): how much is pinned, and "Clear" (the spec's
      # `[Clear]`, Scratchpad-Pane.md, "Value Display").
      tdiv(ref = barContainer, class = "scratchpad-bar hidden"):
        span(ref = countContainer, class = "scratchpad-count"):
          discard
        button(class = "scratchpad-clear-all ct-button-text-xs-tertiary",
               title = "Remove every pinned value",
               onclick = onClearAll(vm)):
          text "Clear"
      tdiv(ref = listContainer, class = "value-components-container"):
        discard
      tdiv(ref = chainListContainer, class = "chain-components-container"):
        discard
      tdiv(ref = diffContainer, class = "chain-diffs-container"):
        discard
      tdiv(ref = emptyContainer, class = "empty-overlay"):
        text ScratchpadEmptyStateText

  createRenderEffect proc() =
    let rowViews = getScratchpadRowViews(vm)
    let chains = vm.chainEntries.val
    r.clearChildren(listContainer)
    # One group per pinned value: its line, its note, and the lines it
    # opens into, with no gap between them; the groups keep the panel's 4px
    # gap between pinned values (scratchpad.styl).
    var group: N
    var groupOf = -1
    for i, row in rowViews:
      if row.entryIndex != groupOf:
        group = r.createElement("div")
        r.setAttribute(group, "class", "scratchpad-value-group")
        r.appendChild(listContainer, group)
        groupOf = row.entryIndex
      let itemRow =
        renderRow[R, N](r, vm, row, i)
      r.appendChild(group, itemRow)
    r.clearChildren(chainListContainer)
    for i, entry in chains:
      let card = renderChainRow[R, N](r, vm, entry, i)
      r.appendChild(chainListContainer, card)

    # M4 deliverable §3.5 + Gap 5: render side-by-side diffs between
    # every adjacent pair of pinned chains.  N chains produce N-1
    # diff blocks; chain[i] (left) vs chain[i+1] (right).  A single
    # chain produces no diff (nothing to compare against).
    r.clearChildren(diffContainer)
    if chains.len >= 2:
      for i in 0 ..< chains.len - 1:
        let diff = renderChainDiff[R, N](r, chains[i], chains[i + 1], i)
        r.appendChild(diffContainer, diff)

    # Toggle the empty-overlay via a class instead of remove/insert so
    # the held ``emptyContainer`` reference stays stable across
    # reactive updates (matches the trace_log / request_panel
    # placeholder pattern).  The overlay hides as soon as EITHER list
    # has rows so a pinned chain alone is enough to hide it.
    r.clearChildren(countContainer)
    if rowViews.len == 0 and chains.len == 0:
      r.setAttribute(emptyContainer, "class", "empty-overlay")
      r.setAttribute(barContainer, "class", "scratchpad-bar hidden")
    else:
      r.setAttribute(emptyContainer, "class", "empty-overlay hidden")
      r.setAttribute(barContainer, "class", "scratchpad-bar")
      r.appendChild(countContainer, r.createTextNode(pinnedCountText(vm)))

  panel
