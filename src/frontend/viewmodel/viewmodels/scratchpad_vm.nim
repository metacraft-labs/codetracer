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
import ./action_sink
import std/strutils
import std/tables

import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ../store/[replay_data_store, types]
import origin_chain_types
import ./moment_jumps
export moment_jumps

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
  ##
  ## A bare moment (`isMoment`) never merges: it has no sample to append.
  existing.expression == incoming.expression and
    not existing.isMoment and not incoming.isMoment and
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

proc currentMoment*(vm: ScratchpadVM): ScratchpadMoment =
  ## The moment the session stands at now: what a value pinned from the
  ## current stop (Variable State, the editor, a watch) is pinned at.
  if vm.store.isNil:
    return ScratchpadMoment(captured: false)
  stopMomentOf(vm.store.debugger.val, vm.store.stop.val)

proc withMoments(vm: ScratchpadVM;
                 entry: ScratchpadValueEntry): ScratchpadValueEntry =
  ## `entry` with its moment and its per-sample moments filled in: the
  ## session's current stop when the capture site named no moment, and one
  ## sample moment per sample when the site gave none.
  result = entry
  if not result.moment.captured:
    result.moment = vm.currentMoment()
  if result.sampleMoments.len == 0:
    let samples = max(1, scratchpadSamples(result.valueText).len)
    for _ in 0 ..< samples:
      result.sampleMoments.add result.moment

proc addValue*(vm: ScratchpadVM; entry: ScratchpadValueEntry) =
  ## Record a captured value entry in the scratchpad list.  Mirrors the
  ## legacy ``ScratchpadComponent.registerValue`` flow triggered by
  ## ``InternalAddToScratchpad``.
  ##
  ## Per `GUI/Core-Panes/Scratchpad-Pane.md` §"Adding Values" /
  ## §"Multi-iteration Values" an expression occupies exactly one row: adding
  ## a value for an expression that is already pinned appends the new sample
  ## to that row's comma-separated list instead of creating a duplicate row,
  ## which is what makes it possible to compare how a value changes across
  ## loop iterations.  A value identical to the row's most recent sample is
  ## dropped, so the operation is idempotent.
  ##
  ## Each sample keeps the moment it was captured at (`DM-AREQ3`
  ## Observation 3): the appended sample's moment is appended to the row's
  ## ``sampleMoments``. The moment is stamped HERE, before a mirror forwards
  ## the entry, so the primary records the moment the user pinned at.
  ##
  ## Rows that cannot be merged (a different expression, a composite value,
  ## an error, a bare moment) are appended, preserving insertion order.
  let entry = vm.withMoments(entry)
  if vm.actionSink.forwards("scratchpad", "addValue",
      %*{"entry": sinkArg(entry)}):
    return
  var existing = vm.entries.val
  if entry.isMoment:
    # A bare moment already pinned is not pinned twice.
    for e in existing:
      if e.isMoment and sameMoment(e.moment, entry.moment):
        return
  for i in 0 ..< existing.len:
    if not canMergeSamples(existing[i], entry):
      continue
    if repeatsLastSample(existing[i].valueText, entry.valueText):
      return
    var merged = existing[i]
    merged.valueText =
      if merged.valueText.len == 0:
        entry.valueText
      else:
        merged.valueText & scratchpadSampleSeparator & entry.valueText
    merged.sampleMoments.add entry.sampleMoments
    existing[i] = merged
    vm.entries.val = existing
    return
  existing.add(entry)
  vm.entries.val = existing

proc rememberMoment*(vm: ScratchpadVM; moment: ScratchpadMoment;
                     note = ""): bool =
  ## Pin a BARE moment — a point in time with no value — as its own entry
  ## (`DM-AREQ3`, the entry Call Trace's "Remember Moment" makes,
  ## `DM-AREQ4` Observation 2). Labelled with its function, location and
  ## tick (`momentLabel`). Returns false, and pins nothing, for a moment that
  ## was never captured; remembering a moment already pinned is a no-op that
  ## returns true.
  if not moment.captured:
    return false
  vm.addValue(ScratchpadValueEntry(
    expression: momentLabel(moment), isMoment: true, note: note,
    moment: moment, sampleMoments: @[moment]))
  true

proc momentOf*(entry: ScratchpadValueEntry;
               sampleIndex = -1): ScratchpadMoment =
  ## The moment of `entry`, or of its `sampleIndex`-th sample (`-1`: the
  ## entry's own). An out-of-range sample names no moment.
  if sampleIndex < 0:
    return entry.moment
  if sampleIndex >= entry.sampleMoments.len:
    return ScratchpadMoment(captured: false)
  entry.sampleMoments[sampleIndex]

proc refocusMoment*(vm: ScratchpadVM; index: int; sampleIndex = -1): string =
  ## "Jump to Pinned Moment" (`DM-AREQ3` Observation 2): return the session
  ## to the moment the entry at `index` — or its `sampleIndex`-th sample —
  ## was pinned at. A remembered CALL goes back to that frame with
  ## `ct/calltrace-jump`; a value's STOP with `ct/history-jump`
  ## (`momentJumpRequest`). The Editor, Call Trace and Variable State panes
  ## follow the `ct/complete-move` that answers it.
  ##
  ## Returns "" when the request was sent, else why it was not — an index
  ## out of range, or an entry with no moment — so a front-end can say so
  ## rather than leave the user wondering why nothing moved.
  if vm.actionSink.forwards("scratchpad", "refocusMoment",
      %*{"index": index, "sampleIndex": sampleIndex}):
    return ""
  let existing = vm.entries.val
  if index < 0 or index >= existing.len:
    return "no scratchpad entry " & $index
  let moment = existing[index].momentOf(sampleIndex)
  let request = momentJumpRequest(moment)
  if request.command.len == 0:
    return "the entry was pinned without a moment to return to"
  if vm.store.isNil:
    return "the scratchpad has no session to move"
  vm.store.requestHistoricalNavigation(request.command, request.args)
  ""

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
  vm.addValue(lookup[expression])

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
