## viewmodels/scratchpad_vm.nim
##
## ScratchpadVM — ViewModel for the Scratchpad panel.
##
## The Scratchpad panel renders a vertical list of pinned values that
## the user has sent from other panels (state, calltrace, flow, value
## hover popups …).  The legacy ``ScratchpadComponent`` (see
## ``frontend/ui/scratchpad.nim``) implemented the panel via a Karax
## ``method render`` that delegated each row's body to the rich
## ``ValueComponent`` sub-tree (expandable trees, charts, inline /
## verbose toggles).  Section §1.70 (mission goal #3) replaces the
## Karax render with an IsoNim view; the rich ``ValueComponent``
## rendering remains a follow-up captured in the view module.
##
## Reactive surface:
## - ``entries``              — pinned ``ScratchpadValueEntry`` rows
##                              in display order (insertion order).
## - ``localsByExpression``   — lookup table that ``addFromExpression``
##                              uses to mirror the legacy
##                              ``InternalAddToScratchpadFromExpression``
##                              flow without dragging the JS-only
##                              ``Variable`` ref-object into the
##                              viewmodel layer.  The legacy bridge
##                              populates it on every
##                              ``CtLoadLocalsResponse``.
##
## Derived:
## - ``isEmpty``  — convenience for the empty-state placeholder.
## - ``rowCount`` — total entry count (used by tests).
##
## Actions:
## - ``addValue``           — record a captured ``ScratchpadValueEntry``
##                            (mirrors the legacy ``registerValue``
##                            flow triggered by
##                            ``InternalAddToScratchpad``).  One row per
##                            expression: a repeat capture of an already
##                            pinned expression appends a sample to that
##                            row's comma-separated list instead of adding
##                            a duplicate row (Scratchpad-Pane.md
##                            §"Multi-iteration Values").
## - ``removeValue``        — drop the row at ``index`` (mirrors the
##                            legacy ``removeValue`` flow triggered by
##                            the per-row close button).  Out-of-range
##                            indices are silent no-ops.
## - ``clearValues``        — wipe every entry (used during a session
##                            switch / unit tests).
## - ``setLocals``          — bulk-replace the locals lookup table
##                            (mirrors the legacy ``registerLocals``
##                            flow triggered by ``CtLoadLocalsResponse``).
## - ``addFromExpression``  — find a known local by expression and
##                            append it (mirrors the legacy
##                            ``InternalAddToScratchpadFromExpression``
##                            flow that was wired to the watch / hover
##                            "Add to scratchpad" entry-points).  An
##                            unknown expression is a silent no-op so
##                            the legacy ``echo "Variable not found."``
##                            path no longer reaches the console.
##
## ``string`` is used everywhere so the same value works on both
## native (``test-vm-native``) and JS (``test-vm-js``) backends without
## ``cstring`` / ``langstring`` conversion noise.

import std/sets
import std/json
import std/algorithm
import ./action_sink
import std/strutils
import std/tables

import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ../store/[replay_data_store, types]
import origin_chain_types

type
  ScratchpadVM* = ref object of ViewModel
    ## Reactive state for the Scratchpad panel.
    actionSink*: ActionSink
      ## Set in a mirror session: user actions go to the primary
      ## (`action_sink`); nil on a primary.
    store*: ReplayDataStore

    # -- Mutable state --
    entries*: Signal[seq[ScratchpadValueEntry]]
    localsByExpression*: Signal[Table[string, ScratchpadValueEntry]]
    expandedPaths*: Signal[HashSet[string]]

    # Value Origin Tracking (M4) — sibling variant of
    # `ScratchpadValueEntry` per spec §8.1 "Scratchpad data model
    # (new entry kind)". Renders the chain as a folded card with
    # side-by-side chain-diff support.
    chainEntries*: Signal[seq[ScratchpadChainEntry]]

    # -- Derived state --
    isEmpty*: Memo[bool]
    rowCount*: Memo[int]

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

const scratchpadSampleSeparator* = ", "
  ## Separator between the per-iteration samples of one Scratchpad row.
  ## `GUI/Core-Panes/Scratchpad-Pane.md` §"Multi-iteration Values" renders a
  ## row as ``remaining_shield: 10000, 9150, 8300`` — one comma-separated
  ## list per expression, not one row per capture.

proc scratchpadSamples*(valueText: string): seq[string] =
  ## Split a merged multi-iteration cell back into its samples.  Exposed for
  ## the view layer and for tests; ``addValue`` itself never needs to split.
  if valueText.len == 0:
    return @[]
  valueText.split(scratchpadSampleSeparator)

proc canMergeSamples(existing, incoming: ScratchpadValueEntry): bool =
  ## Only atoms of the same expression collapse into one multi-iteration
  ## row.  Composite values (instances, tuples, containers …) render an
  ## expandable child tree whose ``children`` belong to a single capture, so
  ## concatenating their text would produce a row the view cannot expand;
  ## errors stay on their own row for the same reason (the view paints the
  ## whole row with the error modifier).
  existing.expression == incoming.expression and
    not existing.hasChildren and not incoming.hasChildren and
    not existing.isError and not incoming.isError

proc repeatsLastSample(existingText, incomingText: string): bool =
  ## True when ``incomingText`` is already the last sample of ``existingText``.
  ##
  ## Re-pinning a value the row already ends with must not grow the list:
  ## the same click can legitimately reach the sink more than once (several
  ## entry points funnel into ``InternalAddToScratchpad``), and a value that
  ## has not changed since the previous capture carries no new information.
  ## Comparing against the tail only — rather than scanning every sample —
  ## keeps a genuine ``1, 2, 1`` history intact.
  existingText == incomingText or
    (incomingText.len > 0 and
     existingText.endsWith(scratchpadSampleSeparator & incomingText))

proc momentNow(vm: ScratchpadVM): ScratchpadReading =
  ## Where and when the recording is now: the moment ``addFromExpression``
  ## reads a local at (the locals are the stop's).  Unknown when no debugger
  ## state is wired (headless tests) or the session has not stopped
  ## anywhere yet.
  result = ScratchpadReading(iteration: -1)
  if vm.isNil or vm.store.isNil:
    return
  let dbg = vm.store.debugger.val
  let path = dbg.location.file
  if dbg.rrTicks == 0'u64 and path.len == 0:
    return
  result.known = true
  result.path = path
  result.line = dbg.location.line
  result.ticks = int64(dbg.rrTicks)

proc readingsOf(entry: ScratchpadValueEntry): seq[ScratchpadReading] =
  ## The entry's readings, made from its ``valueText`` when its caller gave
  ## none: one reading of unknown moment.  Not the recording's current
  ## moment: values reach the Scratchpad from the Call Trace, the Trace Log
  ## and Value History too (Scratchpad-Pane.md, "Adding Values"), read at
  ## other moments than the stop, and a wrong place is worse than none.
  ## Callers that know the moment say so (``addFromExpression``, the code's
  ## menu in ``editor_points``, a flow value's step).
  if entry.readings.len > 0:
    return entry.readings
  @[ScratchpadReading(valueText: entry.valueText, iteration: -1)]

proc readingOrder(a, b: ScratchpadReading): int =
  ## Time order (D-115): readings with a known moment by tick; a reading
  ## with none keeps its place after them, in the order it was pinned
  ## (the sort is stable).
  if a.known and b.known: cmp(a.ticks, b.ticks)
  elif a.known: -1
  elif b.known: 1
  else: 0

proc joinedReadings*(readings: openArray[ScratchpadReading]): string =
  ## The row's one-line text: every reading's text, in time order, joined
  ## as the spec's multi-iteration list (``1005, 1007, 1009``).
  var parts: seq[string] = @[]
  for r in readings:
    parts.add r.valueText
  parts.join(scratchpadSampleSeparator)

proc holdsReading(readings: openArray[ScratchpadReading];
                  incoming: ScratchpadReading): bool =
  ## The same capture again: a reading of the same text at the same moment.
  ## Without a moment, the old rule: it repeats the latest text.
  if incoming.known:
    for r in readings:
      if r.known and r.ticks == incoming.ticks and
          r.valueText == incoming.valueText:
        return true
    false
  else:
    readings.len > 0 and readings[^1].valueText == incoming.valueText

proc addValue*(vm: ScratchpadVM; entry: ScratchpadValueEntry) =
  ## Record a captured value entry in the scratchpad list.  Mirrors the
  ## legacy ``ScratchpadComponent.registerValue`` flow triggered by
  ## ``InternalAddToScratchpad``.
  ##
  ## Per `GUI/Core-Panes/Scratchpad-Pane.md` §"Adding Values" /
  ## §"Multi-iteration Values" an expression occupies exactly one row: adding
  ## a value for an expression that is already pinned adds the new reading
  ## to that row instead of creating a duplicate row, which is what makes it
  ## possible to compare how a value changes across loop iterations.  The
  ## readings are kept in the order they happened in the recording, not the
  ## order they were pinned (D-115), and each keeps the place and moment it
  ## was taken at.  Pinning the same reading again is dropped, so the
  ## operation is idempotent.
  ##
  ## Rows that cannot be merged (a different expression, a composite value,
  ## an error) are appended, preserving insertion order.
  if vm.actionSink.forwards("scratchpad", "addValue",
      %*{"entry": sinkArg(entry)}):
    return
  var incoming = entry
  incoming.readings = readingsOf(entry)
  var existing = vm.entries.val
  for i in 0 ..< existing.len:
    if not canMergeSamples(existing[i], incoming):
      continue
    var merged = existing[i]
    if merged.readings.len == 0:
      # Pinned before readings were kept (a replayed legacy record):
      # its text is one reading of unknown moment.
      if repeatsLastSample(merged.valueText, incoming.valueText):
        return
      merged.readings = @[ScratchpadReading(valueText: merged.valueText,
                                            iteration: -1)]
    var added = false
    for reading in incoming.readings:
      if not holdsReading(merged.readings, reading):
        merged.readings.add reading
        added = true
    if not added:
      return
    merged.readings.sort(readingOrder)
    merged.valueText = joinedReadings(merged.readings)
    existing[i] = merged
    vm.entries.val = existing
    return
  incoming.readings.sort(readingOrder)
  if incoming.readings.len > 1:
    incoming.valueText = joinedReadings(incoming.readings)
  existing.add(incoming)
  vm.entries.val = existing

proc readingAt*(vm: ScratchpadVM; index, reading: int): ScratchpadReading =
  ## Reading ``reading`` of the row at ``index``; an unknown reading when
  ## either is out of range.
  result = ScratchpadReading(iteration: -1)
  if vm.isNil:
    return
  let entries = vm.entries.val
  if index < 0 or index >= entries.len:
    return
  let readings = entries[index].readings
  if reading < 0 or reading >= readings.len:
    return
  result = readings[reading]

proc goToReading*(vm: ScratchpadVM; index, reading: int) =
  ## Go back to the moment reading ``reading`` of the row at ``index`` was
  ## taken (``ct/goto-ticks``, the seek a value-history row sends).  A
  ## reading with no known moment, or an index out of range, does nothing.
  if vm.actionSink.forwards("scratchpad", "goToReading",
      %*{"index": index, "reading": reading}):
    return
  if vm.isNil or vm.store.isNil:
    return
  let r = vm.readingAt(index, reading)
  if not r.known:
    return
  vm.store.requestHistoricalNavigation("ct/goto-ticks", %*{"ticks": r.ticks})

proc removeValue*(vm: ScratchpadVM; index: int)

proc removeReading*(vm: ScratchpadVM; index, reading: int) =
  ## Drop one reading of the row at ``index``; the row goes when its last
  ## reading does.  Out-of-range indices are silent no-ops.
  if vm.actionSink.forwards("scratchpad", "removeReading",
      %*{"index": index, "reading": reading}):
    return
  var existing = vm.entries.val
  if index < 0 or index >= existing.len:
    return
  var entry = existing[index]
  if reading < 0 or reading >= entry.readings.len:
    return
  if entry.readings.len == 1:
    vm.removeValue(index)
    return
  entry.readings.delete(reading)
  entry.valueText = joinedReadings(entry.readings)
  existing[index] = entry
  vm.entries.val = existing

proc removeValue*(vm: ScratchpadVM; index: int) =
  ## Drop the row at ``index``.  Out-of-range indices are silent
  ## no-ops so the IsoNim view's per-row click handler can dispatch
  ## without re-validating the index.
  if vm.actionSink.forwards("scratchpad", "removeValue",
      %*{"index": index}):
    return
  let existing = vm.entries.val
  if index < 0 or index >= existing.len:
    return
  var updated = newSeqOfCap[ScratchpadValueEntry](existing.len - 1)
  for i, e in existing:
    if i != index:
      updated.add(e)
  vm.entries.val = updated

proc clearValues*(vm: ScratchpadVM) =
  ## Drop every captured row.  Used during a session switch / fresh
  ## debugging run.
  if vm.actionSink.forwards("scratchpad", "clearValues", %*{}):
    return
  vm.entries.val = @[]
  vm.expandedPaths.val = initHashSet[string]()

proc setLocals*(vm: ScratchpadVM;
                entries: openArray[ScratchpadValueEntry]) =
  ## Replace the locals lookup table.  ``addFromExpression`` resolves
  ## an expression name through this table.  Mirrors the legacy
  ## ``ScratchpadComponent.registerLocals`` flow triggered by
  ## ``CtLoadLocalsResponse``.  Each entry is keyed by its
  ## ``expression`` field; later entries override earlier ones with the
  ## same key (matching the linear-search semantics in the legacy
  ## ``InternalAddToScratchpadFromExpression`` handler).
  var lookup = initTable[string, ScratchpadValueEntry]()
  for e in entries:
    lookup[e.expression] = e
  vm.localsByExpression.val = lookup

proc addChain*(vm: ScratchpadVM; chain: OriginChain) =
  ## Append a captured chain entry to the scratchpad list (M4
  ## deliverable §3.5 + spec §8.1). The legacy
  ## `ScratchpadComponent.registerValue` flow remains unchanged for
  ## value pins; chains travel through this dedicated proc so the
  ## view can render them as folded cards with chain-diff support.
  var existing = vm.chainEntries.val
  existing.add(ScratchpadChainEntry(chain: chain))
  vm.chainEntries.val = existing

proc removeChain*(vm: ScratchpadVM; index: int) =
  if vm.actionSink.forwards("scratchpad", "removeChain",
      %*{"index": index}):
    return
  let existing = vm.chainEntries.val
  if index < 0 or index >= existing.len:
    return
  var updated = newSeqOfCap[ScratchpadChainEntry](existing.len - 1)
  for i, e in existing:
    if i != index:
      updated.add(e)
  vm.chainEntries.val = updated

proc clearChains*(vm: ScratchpadVM) =
  if vm.actionSink.forwards("scratchpad", "clearChains", %*{}):
    return
  vm.chainEntries.val = @[]

# ---------------------------------------------------------------------------
# A row's right-click menu (D-115) — the same entries on every front-end.
# ---------------------------------------------------------------------------

type
  ScratchpadMenuAction* = enum
    smCopyValue, smCopyNameAndValue, smGoToMoment, smRemove, smRemoveAll

  ScratchpadMenuEntry* = object
    label*: string
    hint*: string
      ## Shown at the entry's right: where "Go to" goes.
    action*: ScratchpadMenuAction
    enabled*: bool
    reason*: string
      ## Why a disabled entry cannot be chosen.

  ScratchpadMenuOutcome* = object
    copied*: string
      ## Text the front-end puts on the clipboard; empty for none.

proc placeLabel*(reading: ScratchpadReading): string =
  ## ``main.rb:109`` — the file's name and line a reading was taken at;
  ## empty when its moment is unknown.
  if not reading.known or reading.path.len == 0:
    return ""
  var name = reading.path
  let slash = max(name.rfind('/'), name.rfind('\\'))
  if slash >= 0:
    name = name[slash + 1 .. ^1]
  if reading.line > 0: name & ":" & $reading.line else: name

proc menuReading(vm: ScratchpadVM; index, reading: int): ScratchpadReading =
  ## The reading a menu opened on: the one pressed, or for the row itself
  ## its latest.
  if reading >= 0:
    return vm.readingAt(index, reading)
  let entries = vm.entries.val
  if index < 0 or index >= entries.len or entries[index].readings.len == 0:
    return ScratchpadReading(iteration: -1)
  result = entries[index].readings[^1]

proc rowMenu*(vm: ScratchpadVM; index: int; reading = -1):
    seq[ScratchpadMenuEntry] =
  ## The right-click menu of the row at ``index`` (``reading`` -1), or of
  ## one of its readings (an opened row's lines, D-115).  Empty when
  ## ``index`` names no row.
  if vm.isNil:
    return
  let entries = vm.entries.val
  if index < 0 or index >= entries.len:
    return
  let entry = entries[index]
  let r = vm.menuReading(index, reading)
  let several = reading < 0 and entry.readings.len > 1
  result.add ScratchpadMenuEntry(label: "Copy value", action: smCopyValue,
                                 enabled: true)
  result.add ScratchpadMenuEntry(label: "Copy name and value",
                                 action: smCopyNameAndValue, enabled: true)
  result.add ScratchpadMenuEntry(
    label: (if several: "Go to the last reading" else: "Go to where it was taken"),
    hint: placeLabel(r),
    action: smGoToMoment,
    enabled: r.known and not vm.store.isNil,
    reason: (if r.known: "" else: "The moment this value was taken is not known"))
  result.add ScratchpadMenuEntry(
    label: (if reading >= 0 and entry.readings.len > 1: "Remove this reading"
            else: "Remove"),
    action: smRemove, enabled: true)
  result.add ScratchpadMenuEntry(label: "Remove all", action: smRemoveAll,
                                 enabled: true)

proc clearAll*(vm: ScratchpadVM) =
  ## Remove every pinned value and chain: the panel's "Clear" and the
  ## menu's "Remove all".
  vm.clearValues()
  vm.clearChains()

proc runRowMenu*(vm: ScratchpadVM; index, reading: int;
                 action: ScratchpadMenuAction): ScratchpadMenuOutcome =
  ## Do one entry of ``rowMenu``; copied text comes back for the
  ## front-end's clipboard.
  if vm.isNil:
    return
  let entries = vm.entries.val
  if index < 0 or index >= entries.len:
    return
  let entry = entries[index]
  let text =
    if reading >= 0: vm.readingAt(index, reading).valueText
    else: entry.valueText
  case action
  of smCopyValue:
    result.copied = text
  of smCopyNameAndValue:
    result.copied = entry.expression & " = " & text
  of smGoToMoment:
    let r = if reading >= 0: reading else: entry.readings.len - 1
    vm.goToReading(index, r)
  of smRemove:
    if reading >= 0 and entry.readings.len > 1:
      vm.removeReading(index, reading)
    else:
      vm.removeValue(index)
  of smRemoveAll:
    vm.clearAll()

proc toggleExpand*(vm: ScratchpadVM; path: string) =
  if vm.actionSink.forwards("scratchpad", "toggleExpand",
      %*{"path": path}):
    return
  var paths = vm.expandedPaths.val
  if path in paths:
    paths.excl(path)
  else:
    paths.incl(path)
  vm.expandedPaths.val = paths

proc addFromExpression*(vm: ScratchpadVM; expression: string) =
  ## Look up ``expression`` in the locals table and append the
  ## corresponding entry to the scratchpad.  Mirrors the legacy
  ## ``InternalAddToScratchpadFromExpression`` flow.  An unknown
  ## expression is a silent no-op (the legacy code logged
  ## ``"Variable not found."`` to the console; the new flow
  ## intentionally drops the noise).
  if vm.actionSink.forwards("scratchpad", "addFromExpression",
      %*{"expression": expression}):
    return
  let lookup = vm.localsByExpression.val
  if not lookup.hasKey(expression):
    return
  # The locals are the stop's: the reading is taken there (D-115).
  var entry = lookup[expression]
  if entry.readings.len == 0:
    var reading = momentNow(vm)
    reading.valueText = entry.valueText
    entry.readings = @[reading]
  vm.addValue(entry)

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createScratchpadVM*(store: ReplayDataStore): ScratchpadVM =
  ## Create a ScratchpadVM inside a reactive root owned by
  ## ``withViewModel``.  The reactive root is disposed via
  ## ``vm.dispose()``.  Sets every signal to its empty/inert default
  ## so the view renders the empty-state placeholder on first paint.
  withViewModel proc(dispose: proc()): ScratchpadVM =
    let entries = createSignal(newSeq[ScratchpadValueEntry]())
    let localsByExpression =
      createSignal(initTable[string, ScratchpadValueEntry]())
    let expandedPaths = createSignal(initHashSet[string]())
    let chainEntries = createSignal(newSeq[ScratchpadChainEntry]())

    let isEmpty = createMemo[bool] proc(): bool =
      entries.val.len == 0 and chainEntries.val.len == 0

    let rowCount = createMemo[int] proc(): int =
      entries.val.len + chainEntries.val.len

    ScratchpadVM(
      store: store,
      entries: entries,
      localsByExpression: localsByExpression,
      expandedPaths: expandedPaths,
      chainEntries: chainEntries,
      isEmpty: isEmpty,
      rowCount: rowCount,
      disposeProc: dispose,
    )
