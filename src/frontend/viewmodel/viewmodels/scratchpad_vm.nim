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
## "COMPARE IN FULL" (Project-Definitions.md §7.1):
## - ``comparisons``          — per pinned expression, where the comparison
##                              of its last two samples stands: whether the
##                              verdict shown saw only a prefix of the values
##                              (so "Compare in full" is offered), and the
##                              full comparison the user started, while it
##                              runs and once it answered.
## - ``showComparison``       — the host reports the comparison it shows.
## - ``requestFullComparison`` / ``cancelFullComparison`` — the user's press
##                              on the row's action (forwarded by a mirror).
## - ``finishFullComparison`` — the host reports the full comparison's answer.
##
## The viewmodel never compares: the samples' VALUES are the host's (the
## terminal keeps them beside the pane), and so is running the project's code
## over them. It holds what the panel draws and what the user asked for, so
## every front-end shows the same state and a collaborator's press reaches the
## primary that holds the values.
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

type
  FullComparisonState* = enum
    ## Where a pinned expression's "Compare in full" stands.
    fcsNone = "none"
      ## Nothing to offer: no comparison is shown, or the one shown saw both
      ## values whole.
    fcsOffered = "offered"
      ## The comparison shown saw only a prefix of the values ("equal over the
      ## first N bytes"): "Compare in full" is offered.
    fcsRunning = "running"
      ## A full comparison is running: "Cancel" is offered.
    fcsAnswered = "answered"
      ## The full comparison answered; `outcome` is its verdict.
    fcsRefused = "refused"
      ## The full comparison did not answer (the values are too large for the
      ## project's code, or the code failed); `outcome` says why, naming the
      ## values. "Compare in full" is offered again.

  ScratchpadComparison* = object
    ## One pinned expression's comparison, as far as the panel needs it.
    expression*: string
    pair*: string
      ## WHICH two samples the host compared, in the host's own terms. A new
      ## pair is a new comparison: whatever the old one offered, ran or
      ## answered no longer describes what the row shows.
    state*: FullComparisonState
    request*: int
      ## The number of the full comparison started for this pair (running,
      ## or the one that answered); an answer carrying another is stale.
    outcome*: string
      ## `fcsAnswered`: the full comparison's verdict line; `fcsRefused`: why
      ## it did not answer.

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
    comparisons*: Signal[seq[ScratchpadComparison]]
      ## The comparisons whose state is not `fcsNone`, one per expression.
    fullRequests: int
      ## The last full-comparison request number handed out. One counter for
      ## the whole panel, so a request removed and started again is never
      ## mistaken for the one before it.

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

proc comparisonOf*(vm: ScratchpadVM; expression: string): ScratchpadComparison =
  ## Where `expression`'s comparison stands; `fcsNone` (and no pair) when the
  ## panel holds nothing for it.
  for c in vm.comparisons.val:
    if c.expression == expression:
      return c
  ScratchpadComparison(expression: expression)

proc putComparison(vm: ScratchpadVM; c: ScratchpadComparison) =
  ## Replace `c.expression`'s comparison with `c`; one in `fcsNone` is not
  ## kept, which is how a comparison is dropped.
  var updated = newSeqOfCap[ScratchpadComparison](vm.comparisons.val.len + 1)
  for existing in vm.comparisons.val:
    if existing.expression != c.expression:
      updated.add existing
  if c.state != fcsNone:
    updated.add c
  vm.comparisons.val = updated

proc dropComparison(vm: ScratchpadVM; expression: string) =
  if vm.comparisonOf(expression).state != fcsNone:
    vm.putComparison(ScratchpadComparison(expression: expression))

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
  ## Rows that cannot be merged (a different expression, a composite value,
  ## an error) are appended, preserving insertion order.
  if vm.actionSink.forwards("scratchpad", "addValue",
      %*{"entry": sinkArg(entry)}):
    return
  var existing = vm.entries.val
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
    existing[i] = merged
    vm.entries.val = existing
    return
  existing.add(entry)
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
  var expressionStays = false
  for i, e in existing:
    if i != index:
      updated.add(e)
      if e.expression == existing[index].expression:
        expressionStays = true
  vm.entries.val = updated
  # The expression's comparison goes with its last row: a full comparison
  # still running for it is abandoned (its answer is dropped when it comes).
  if not expressionStays:
    vm.dropComparison(existing[index].expression)

proc clearValues*(vm: ScratchpadVM) =
  ## Drop every captured row.  Used during a session switch / fresh
  ## debugging run.
  if vm.actionSink.forwards("scratchpad", "clearValues", %*{}):
    return
  vm.entries.val = @[]
  vm.expandedPaths.val = initHashSet[string]()
  vm.comparisons.val = @[]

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
# "Compare in full" (Project-Definitions.md §7.1)
# ---------------------------------------------------------------------------

proc showComparison*(vm: ScratchpadVM; expression, pair: string;
                     prefixOnly: bool) =
  ## The host shows the comparison of `expression`'s samples `pair`, and says
  ## whether its verdict saw only a prefix of the values
  ## (`value_comparison.prefixOnly`): then "Compare in full" is offered.
  ##
  ## Reporting the same pair again keeps what the user started — a running
  ## full comparison, or its answer — so the host may report on every
  ## refresh. A different pair starts over: the old offer, run or answer is
  ## dropped, and a run still going is abandoned.
  ##
  ## Not forwarded: it is the host holding the values that compares them.
  let current = vm.comparisonOf(expression)
  if current.state != fcsNone and current.pair == pair:
    return
  if prefixOnly:
    vm.putComparison(ScratchpadComparison(expression: expression, pair: pair,
                                          state: fcsOffered))
  else:
    vm.dropComparison(expression)

proc requestFullComparison*(vm: ScratchpadVM; expression: string): int =
  ## The user pressed "Compare in full" on `expression`'s row: the comparison
  ## is running, under the number returned, which the host's answer must
  ## carry (`finishFullComparison`). 0 when nothing was started: the row
  ## offers no full comparison (none is needed, or one is running or has
  ## answered), or this is a mirror and the press went to the primary.
  if vm.actionSink.forwards("scratchpad", "requestFullComparison",
      %*{"expression": expression}):
    return 0
  var c = vm.comparisonOf(expression)
  if c.state notin {fcsOffered, fcsRefused}:
    return 0
  inc vm.fullRequests
  c.state = fcsRunning
  c.request = vm.fullRequests
  c.outcome = ""
  vm.putComparison(c)
  vm.fullRequests

proc cancelFullComparison*(vm: ScratchpadVM; expression: string) =
  ## The user pressed "Cancel" on `expression`'s running full comparison:
  ## the row offers "Compare in full" again at once, and the run's answer,
  ## whenever it comes, is dropped (the request it carries is no longer the
  ## row's). A no-op when nothing is running.
  if vm.actionSink.forwards("scratchpad", "cancelFullComparison",
      %*{"expression": expression}):
    return
  var c = vm.comparisonOf(expression)
  if c.state != fcsRunning:
    return
  c.state = fcsOffered
  c.request = 0
  vm.putComparison(c)

proc finishFullComparison*(vm: ScratchpadVM; expression: string;
                           request: int; answered: bool; outcome: string):
                           bool =
  ## The host's answer to full comparison `request` of `expression`:
  ## `answered` with its verdict line, or not with why (naming the values).
  ## Applied only while that very request is the row's running one, and
  ## whether it was: an answer to a cancelled request, to a row removed since,
  ## or to an older pair is stale, and dropped.
  var c = vm.comparisonOf(expression)
  if c.state != fcsRunning or c.request != request or request <= 0:
    return false
  c.state = if answered: fcsAnswered else: fcsRefused
  c.outcome = outcome
  vm.putComparison(c)
  true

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
    let comparisons = createSignal(newSeq[ScratchpadComparison]())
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
      comparisons: comparisons,
      chainEntries: chainEntries,
      isEmpty: isEmpty,
      rowCount: rowCount,
      disposeProc: dispose,
    )
