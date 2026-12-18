## viewmodels/calltrace_vm.nim
##
## CalltraceVM — ViewModel for the Calltrace panel.
##
## Holds reactive state for:
## - Scroll position and viewport height (viewport-based loading)
## - Which calltrace entry is selected
## - Which nodes are expanded/collapsed
## - Search query within the calltrace
##
## Derives:
## - `visibleLines`: the slice of CallLine entries that the viewport should render
## - `hasMoreAbove`: whether there are calltrace entries above the viewport
## - `hasMoreBelow`: whether there are calltrace entries below the viewport
## - `highlightedMatches`: indices of lines matching the search query
## - `isLoading`: whether the store is currently fetching calltrace data
##
## Also creates an auto-load effect that calls `store.requestCalltraceSection`
## whenever scrollPosition or viewportHeight change, so the panel always
## displays data for the current scroll region.
##
## Degraded state (Page-Descriptions.md §14):
## - `degradedState`: resolved against `CalltracePaneDegradations`; a
##   truncated trace's call tree ends before the execution did
##
## Usage:
##   let vm = createCalltraceVM(store)
##   echo vm.scrollPosition.val     # 0
##   vm.setViewport(Viewport(rows: 30, firstRow: 100))
##   echo vm.visibleLines.val       # lines around index 100

import std/[json, sets, options, strutils, tables]
from std/unicode import runeLen
import ./action_sink
# Diagnostics go through `vm_log`, not the renderer's `lib/logging`: that
# module reaches `dom`/`kdom` and would put a DOM shim in the Embed SDK's
# package graph (CodeTracer-Embed-SDK.md §3.2). See vm_log.nim.
import ../vm_log

import isonim/core/[signals, computation, owner, graph, batch]
from isonim/core/async_compat import nil
import isonim/viewmodel

import ../backend/backend_service
import ../collab/[runtime_role, session_core, types]
import ../store/[replay_data_store, request_tracker, types, row_address]
export row_address
from ../store/stop_timeline import stopIdentityOf
import ../viewport
export viewport

const
  ## The depth (columns) asked for while the pane's width is unknown
  ## (`Viewport.cols = 0`). Depth shapes indentation only; the ROWS of an
  ## unmeasured pane are never requested.
  DEFAULT_VIEWPORT_DEPTH* = 20

  ## Rows pre-fetched after the visible ones — `viewport.LeadRows`, kept
  ## under this name for the hosts that page the call trace themselves.
  CALLTRACE_BUFFER* = LeadRows

type
  CalltraceSearchResult* = object
    ## One match of the backend's full-trace call search
    ## (`ct/search-calltrace`), as the search-results list draws and jumps to
    ## it.
    ##
    ## A result row names ONE frame, so it carries that frame's identity and
    ## not only its tick: `Click-Navigation.md` §2.2 — the tick a frame starts
    ## at is shared by every frame a call chain collapses onto it, so a jump
    ## written as "seek to the tick" cannot say which of them was clicked.
    ## `location`, `rrTicks` and `codeGeneration` are the same three inputs a
    ## calltrace row's jump is built from (`calltraceJumpArgs`), so a search
    ## result and the row it matches send the same `ct/calltrace-jump`.
    name*: string
      ## The call's high-level function name.
    key*: string
      ## The call's key, as the row label's `#<key>` shows it.
    rrTicks*: uint64
      ## The tick the call starts at.
    location*: Location
      ## Where the call is: the high-level path and line (the low-level ones
      ## when the recorder left the high-level fields empty, as
      ## `replay_data_store.callLineOf` does for a row), its source revision
      ## and its `callstackDepth`.
    codeGeneration*: int
      ## Executable-code generation for HCR-aware occurrences (see
      ## `CallLine.codeGeneration`); 0 for legacy traces.

  RevealScroll* = object
    ## A request, from the search-result reveal, that the view scroll its
    ## rows so `firstRow` is the first one shown. `serial` grows with every
    ## request, so a view can tell a new request from the one it already
    ## carried out — even one naming the same row.
    serial*: int
    firstRow*: int

  CalltraceProcessEntry* = object
    ## One recorded process shown in the Call Trace panel header's Process Picker
    ## (replaces the retired standalone `<aside id="ct-process-tree">` sidebar).
    recordingId*: string
    role*: string
    displayName*: string
    language*: string
    threadCount*: int

  PendingReveal = object
    ## A search result whose row the pane is bringing into view and marking
    ## (`jumpToSearchResult`, Click-Navigation.md §2.1). Kept until the row
    ## is marked, or the session moves somewhere else.
    key: string
      ## The clicked call's key: the frame identity the mark goes to (§2.2).
    rrTicks: uint64
      ## The tick the call starts at, where the jump lands.
    clickTicks: uint64
      ## The debugger's tick when the result was clicked.
    clickIndex: int64
      ## `store.calltrace.currentLineIndex` when the result was clicked: until
      ## an answer names another line, what the store holds is from before
      ## the move and says nothing about where the clicked call is.
    arrivedAtClick: bool
      ## The session was already at the call's tick when it was clicked, so
      ## no move will follow and the line the store holds is current.
    revealedTo: int64
      ## The line the pane was last scrolled to for this result, -1 for none:
      ## a section is asked for once per line, not on every answer.

  CalltraceVM* = ref object of ViewModel
    ## Reactive state for the Calltrace panel.
    ##
    ## Mutable signals:
    ##   scrollPosition     — first visible line index
    ##   viewportHeight     — number of visible rows in the panel
    ##   viewportDepth      — column depth of the panel (for indentation)
    ##   selectedEntry      — index of the selected calltrace line, or none
    ##   selectedCallKey    — key of the CALL the selection follows, or ""
    ##   expandedNodes      — set of line indices whose children are visible
    ##   searchQuery        — current search/filter text
    ##   rawIgnorePatterns  — filter patterns for calltrace (e.g. "path~lib/system")
    ##
    ## Derived memos:
    ##   visibleLines       — the CallLine seq for the current viewport
    ##   hasMoreAbove       — whether entries exist above the viewport
    ##   hasMoreBelow       — whether entries exist below the viewport
    ##   highlightedMatches — indices of lines whose name matches searchQuery
    ##   isLoading          — whether a calltrace request is in flight
    ##
    ## The store reference is kept for the auto-load effect and for
    ## navigation actions (double-click jumps).
    actionSink*: ActionSink
      ## Set in a mirror session: user actions go to the primary
      ## (`action_sink`); nil on a primary.
    store*: ReplayDataStore
    collabCore*: CollaborativeSessionCore
    runtimeRole*: ViewModelRuntimeRole

    # -- Mutable state --
    viewport*: Signal[Viewport]
      ## What the view was given (`setViewport`). The three signals below
      ## are its parts, kept for the many readers of each.
    viewportGate: ViewportGate
    scrollPosition*: Signal[int64]
    viewportHeight*: Signal[int]
    viewportDepth*: Signal[int]
    selectedEntry*: Signal[Option[int64]]
    selectedCallKey*: Signal[string]
      ## The call the selection (the current-call mark) follows, by
      ## `CallLine.callKey`; "" when it follows none and `selectedEntry` is
      ## a bare index. While a key is held, `selectedEntry` is DERIVED from
      ## it: the index of the loaded line with that key, or `none` when no
      ## loaded line has it. A row position is not a call's identity: a
      ## collapse, an expansion or a filter change gives the index to
      ## another call, and a mark left on it claims the debugger is where
      ## it is not (Click-Navigation.md §3.3, #811). Set by `selectCall`,
      ## and by `toggleExpandCallChildren` for an index selection. Local to
      ## this front end: a selection another participant makes arrives as a
      ## bare row and drops it (`projectCalltraceViewState`).
    expandedNodes*: Signal[HashSet[int64]]
    searchQuery*: Signal[string]
    rawIgnorePatterns*: Signal[string]

    # -- Backend search results --
    # The answer to the last `ct/search-calltrace` (`setSearchQuery`): at most
    # the pane's window of matches. Each entry carries the matched call's
    # frame identity so a click on it can jump to that frame
    # (`jumpToSearchResult`).
    backendSearchResults*: Signal[seq[CalltraceSearchResult]]
    backendSearchTotal*: Signal[int]
      ## How many calls match in the whole trace — more than
      ## `backendSearchResults` holds when the window cut the answer short.
    followsDebuggerCall*: bool
      ## Whether the selection follows the call the debugger is in after
      ## every move (`followDebuggerCall`). The desktop and the web turn it
      ## on; the terminal does not, because it keeps its call-stack cursor in
      ## `selectedEntry`.
    selectedForMove: string
      ## The stop at which a row's call was selected AHEAD of the move the
      ## selection makes (`selectCallForMove`), or "" when there is none. The
      ## follow leaves the selection alone at the stop that move lands on.

    # -- Search-result reveal (codetracer#860) --
    revealScroll*: Signal[RevealScroll]
      ## The scroll a search-result activation asks the view for, so the
      ## clicked call's row is on screen (`jumpToSearchResult`). The ONLY
      ## thing that scrolls the pane on the ViewModel's initiative: a move made
      ## anywhere else leaves the pane where the reader put it
      ## (Scrollbar-Scrubbers.md §3.5).
    pendingReveal: Option[PendingReveal]
      ## The search result being revealed, if any — see `PendingReveal`.

    # -- Measured layout --
    # The rows' measured ADVANCE (top to top) in CSS pixels, measured from
    # the DOM after rows render and on every zoom/resize. On the shipped
    # stylesheet it equals the row box (1.5625em), but only the advance
    # places the n-th row, so it is the advance that is measured.
    # Defaults to 24.0 (the legacy CALL_HEIGHT_PX constant) until measured.
    # Used by the view to compute the virtual-scroll container height
    # (totalCallsCount * rowHeightPx) and the translateY offset
    # (startLineIndex * rowHeightPx) so the loaded window is positioned
    # correctly regardless of font-size / em scaling, and by the guide
    # lines, which are laid out one advance per row.
    rowHeightPx*: Signal[float]

    # -- The call-stack fallback (PLAT-47) --
    fallbackStack*: Signal[seq[string]]
      ## The frames of the call STACK at the current stop, innermost first,
      ## set by a host ONLY when the recording provides no call trace (the
      ## store's `calltrace.lines` is empty after the host asked). A pane that
      ## has no trace to list shows these instead and says so — the terminal's
      ## and GPUI's calltrace panes; the desktop does not read it. Empty
      ## whenever the recording has a trace.

    # -- Call Trace Header Process Picker (multi-process sessions) --
    processEntries*: Signal[seq[CalltraceProcessEntry]]
      ## All recorded processes in the session. Picker renders only when len > 1.
    activeProcessRecordingId*: Signal[string]
      ## Recording id of the currently active process.
    processPickerOpen*: Signal[bool]
      ## Whether the header process-picker dropdown is currently expanded.
    onSwitchProcessProc*: proc(recordingId: string)
      ## Host / SessionViewModel callback invoked when the user selects a process.

    # -- Async Continuations, Physical <-> Logical Toggle & Fork-Join --
    viewMode*: Signal[CallTraceViewMode]
      ## `ctmPhysical` (recorded event-loop/CPU order) vs `ctmLogical`
      ## (synchronous async reconstruction + fork-join parallelism groups).
    collapsedForkGroups*: Signal[sets.HashSet[string]]
      ## Fork-join group ids currently collapsed by the user.
    collapsedForkBranches*: Signal[sets.HashSet[string]]
      ## Fork-join branch keys (`<groupId>:<branchIndex>`) currently collapsed.
    hasAsyncLinks*: Memo[bool]
      ## True when the recording has discovered async continuation links or
      ## fork-join parallelism groups (controls toggle visibility).
    showsLogical*: Memo[bool]
      ## What the pane draws: Logical rows when the mode is Logical AND the
      ## recording has async structure; Physical rows otherwise (a remembered
      ## Logical choice waits for the links, and a recording without any is
      ## never filtered).
    isInAsyncContext*: Memo[bool]
      ## True when the selected call takes part in an async continuation or a
      ## fork-join group.
    logicalRows*: Memo[seq[LogicalCallRow]]
      ## Reconstructed Logical Call Trace rows.
    onViewModeChosen*: proc(mode: CallTraceViewMode)
      ## Host hook: persist a Physical/Logical choice the user made
      ## (`setViewMode`). The native hosts write it to their state root
      ## (`host/calltrace_view_mode`), the desktop to its local storage; nil
      ## where nothing is remembered.

    # -- Derived state --
    visibleLines*: Memo[seq[CallLine]]
    hasMoreAbove*: Memo[bool]
    hasMoreBelow*: Memo[bool]
    highlightedMatches*: Memo[seq[int64]]
    isLoading*: Memo[bool]

    # -- Degraded state (Page-Descriptions.md §14) --
    degradedState*: Memo[PaneDegradation]
      ## Resolved against `CalltracePaneDegradations`. The row that
      ## matters most here is `pdTraceTruncated`: a truncated trace's
      ## call tree ends before the execution did, and a pane that renders
      ## it as an ordinary end of trace is making a false claim about the
      ## program.

# ---------------------------------------------------------------------------
# PLAT-49 part B (finding 8): ONE CALL ROW, SEMANTICALLY
# ---------------------------------------------------------------------------
#
# The desktop's calltrace row (`views/isonim_calltrace_view.renderCallLineRow`)
# is: a depth offset; a toggle (`.collapse-call-img` / `.expand-call-img` /
# `.dot-call-img`); `.call-text` — `name #index`; `.call-args` — `(` then each
# `.call-arg` as `name=` + value, `, ` between them, `)`; and `.return` — ` => `
# and the return value when the call returned one. Selected, the row is
# `.event-selected` and its toggle `.active`.
#
# The terminal used to draw `name #index` and nothing else, and GPUI a plain
# list label. `CallRow` is that row as DATA — callee, arguments with their
# values, return value, depth, toggle state, flags — and `callRowSegments` its
# breakdown into typed runs, so every front-end draws the same parts and styles
# each by its KIND, the way the desktop's stylesheet styles each class.

type
  CallRowToggle* = enum
    ## The desktop's toggle icon.
    crtLeaf = "leaf"
      ## `.dot-call-img`: the call made no calls.
    crtExpanded = "expanded"
      ## `.collapse-call-img`: its children are listed below it.
    crtCollapsed = "collapsed"
      ## `.expand-call-img`: it has children, hidden.

  CallRowArg* = object
    name*: string
    value*: string
      ## The argument's value as the `calltrace-arg` presentation budget
      ## renders it (one line) — the desktop's `.call-arg-text`.

  CallRowFlag* = enum
    crfSelected = "selected"
      ## The selected row (`.event-selected`).
    crfCurrent = "current"
      ## The call the debugger is in.

  CallRow* = object
    ## One call-trace row, as data.
    index*: int64
    depth*: int
    callee*: string
      ## `displayName` when set, else `name` — the desktop's `callDisplayName`.
    args*: seq[CallRowArg]
    returnValue*: string
    hasReturn*: bool
      ## The call returned a value to show (`.return`'s ` => value`).
    toggle*: CallRowToggle
    flags*: set[CallRowFlag]
    rrTicks*: uint64
    file*: string
    line*: int
    callKey*: string
    asyncConnectors*: seq[AsyncConnector]
      ## One button per async link the call takes part in, outgoing (`↗`,
      ## `⊘`) first, then incoming (`↙`), each in the engine's link order.
      ## A call that awaits three times has three outgoing buttons.
    asyncOutLabel*: string
      ## The FIRST outgoing connector's label (kept for hosts that draw one
      ## summary button); `asyncConnectors` holds them all.
    asyncOutLinkId*: uint64
    asyncOutUnresolved*: bool
    hasAsyncOut*: bool
    asyncInLabel*: string
      ## The FIRST incoming connector's label; `asyncConnectors` holds them all.
    asyncInLinkId*: uint64
    hasAsyncIn*: bool

  AsyncConnector* = object
    ## One async connector button on a Call Trace row (DM-AREQ7.1).
    linkId*: uint64
    reverse*: bool
      ## `true` for an incoming connector: it jumps BACK to the registration
      ## (`↙`); `false` jumps forward to the continuation (`↗`).
    outcome*: AsyncLinkOutcome
    label*: string
      ## The button's text, without the brackets a text medium adds.

  CallSegmentKind* = enum
    ## The parts of a row, each styled by kind (the desktop's classes).
    csIndent = "indent"
    csToggle = "toggle"
    csCallee = "callee"           ## `.call-text`'s name
    csIndex = "index"             ## `.call-text`'s ` #N`
    csPunct = "punct"             ## `(`, `)`, `=`, `, `
    csArgName = "argName"         ## `.call-arg-name`
    csArgValue = "argValue"       ## `.call-arg-text`
    csReturnArrow = "returnArrow" ## `.return-arrow`
    csReturnValue = "returnValue" ## `.return-text`
    csAsyncConnector = "asyncConnector" ## `↗` / `↙` async continuation button
    csConcurrencyBadge = "concurrencyBadge" ## `[OS Thread]` / `[Async]` / `[Goroutine]`

  CallSegment* = object
    kind*: CallSegmentKind
    text*: string
    arg*: int
      ## PLAT-50: which argument a part belongs to — 1-based into the row's
      ## `args` (its name, its `=`, its value: the desktop's `.call-arg`),
      ## 0 for a part of no argument.
    connector*: int
      ## Which async connector a `csAsyncConnector` part draws — 1-based into
      ## the row's `asyncConnectors` — so a text or pixel medium that hit-tests
      ## the part can activate it (`activateAsyncConnector`); 0 otherwise.

const
  ReturnArgName* = "__return"
    ## The `CallArg` that carries a call's return value beside its arguments
    ## — the desktop view's convention (`returnValueForRow`), which both
    ## decoders now fill from the call's `returnValue`.
  CallRowIndentCells* = 2
    ## A text medium's indent per depth level.
  CallRowIndentPx* = 8
    ## A pixel medium's indent per depth level — the desktop's `.call-depth`
    ## offset (measured 8 px a level, 2026-10-17), which GPUI draws too. The
    ## web view and GPUI both take it from here, and a pane's reporter divides
    ## its width by it to say how many levels fit (`pane_viewport`).
  CallToggleGlyphs*: array[CallRowToggle, string] = ["·", "▾", "▸"]
    ## A text medium's toggles: the desktop's dot, collapse and expand icons.

func concurrencyModelBadge*(model: ConcurrencyModel): string =
  case model
  of cmOsThread: "OS Thread"
  of cmAsyncTask: "Async Task"
  of cmGoroutine: "Goroutine"

func asyncConnectorOutText*(link: AsyncContinuationLink): string =
  ## An outgoing connector's label: `↗ <continuation>`, `⊘ unresolved` for a
  ## continuation that never ran, `↗? <continuation>` for an ambiguous one
  ## (the engine could not tell which registration it resumed).
  if link.outcome == aloUnresolved:
    return "⊘ unresolved"
  let target =
    if link.continuationFunction.len > 0: link.continuationFunction
    elif link.label.len > 0: link.label
    else: "continuation"
  (if link.outcome == aloAmbiguous: "↗? " else: "↗ ") & target

func asyncConnectorInText*(link: AsyncContinuationLink): string =
  ## An incoming connector's label: `↙ <registration>` (`↙? …` when ambiguous).
  let origin =
    if link.registrationFunction.len > 0: link.registrationFunction
    elif link.label.len > 0: link.label
    else: "initiator"
  (if link.outcome == aloAmbiguous: "↙? " else: "↙ ") & origin

func asyncConnectorsOf*(callKey: string;
                        asyncLinks: openArray[AsyncContinuationLink]): seq[AsyncConnector] =
  ## Every connector of the call `callKey`: each link it registered (forward),
  ## then each link that resumed into it (reverse). A link whose registration
  ## and continuation are the same call (an `await` that resumed in the same
  ## frame) gives that call both buttons. An unresolved link has no
  ## continuation, so it only ever gives an outgoing `⊘`.
  if callKey.len == 0:
    return
  for link in asyncLinks:
    if link.registrationCallKey == callKey:
      result.add AsyncConnector(linkId: link.id, reverse: false,
                                outcome: link.outcome,
                                label: asyncConnectorOutText(link))
  for link in asyncLinks:
    if link.outcome != aloUnresolved and link.continuationCallKey == callKey:
      result.add AsyncConnector(linkId: link.id, reverse: true,
                                outcome: link.outcome,
                                label: asyncConnectorInText(link))

func callRowOf*(line: CallLine; args: seq[CallArg];
                selected: Option[int64] = none(int64);
                current = false;
                asyncLinks: openArray[AsyncContinuationLink] = []): CallRow =
  ## THE ROW, from a `CallLine` and its call's `CallArg`s (the store's
  ## `calltrace.args[line.callKey]`), plus one async connector button per
  ## async link the call registered or resumed (`asyncConnectorsOf`).
  result = CallRow(
    index: line.index, depth: max(0, line.depth),
    callee: (if line.displayName.len > 0: line.displayName else: line.name),
    toggle: (if not line.hasChildren: crtLeaf
             elif line.isExpanded: crtExpanded
             else: crtCollapsed),
    rrTicks: line.rrTicks, file: line.location.file,
    line: line.location.line, callKey: line.callKey)
  for a in args:
    if a.name == ReturnArgName:
      result.returnValue = a.text
      result.hasReturn = a.text.len > 0
    else:
      result.args.add CallRowArg(name: a.name, value: a.text)
  if selected.isSome and selected.get == line.index:
    result.flags.incl crfSelected
  if current:
    result.flags.incl crfCurrent
  result.asyncConnectors = asyncConnectorsOf(line.callKey, asyncLinks)
  for c in result.asyncConnectors:
    if not c.reverse and not result.hasAsyncOut:
      result.hasAsyncOut = true
      result.asyncOutLinkId = c.linkId
      result.asyncOutUnresolved = c.outcome == aloUnresolved
      result.asyncOutLabel = c.label
    elif c.reverse and not result.hasAsyncIn:
      result.hasAsyncIn = true
      result.asyncInLinkId = c.linkId
      result.asyncInLabel = c.label

func callRowSegments*(r: CallRow; indent = true): seq[CallSegment] =
  ## The row's parts in order: indent, toggle, callee, index, the argument
  ## list (always, `()` for none — the desktop's `.call-args` draws the
  ## parentheses for every row), one `[↗ …]` / `[↙ …]` part per async
  ## connector (each names its connector, so a medium that hit-tests it can
  ## activate it), and ` => value` when the call returned one.
  if indent and r.depth > 0:
    result.add CallSegment(kind: csIndent,
                           text: repeat(" ", r.depth * CallRowIndentCells))
  result.add CallSegment(kind: csToggle, text: CallToggleGlyphs[r.toggle])
  result.add CallSegment(kind: csPunct, text: " ")
  result.add CallSegment(kind: csCallee, text: r.callee)
  result.add CallSegment(kind: csIndex, text: " #" & $r.index)
  result.add CallSegment(kind: csPunct, text: "(")
  for i, a in r.args:
    if i > 0:
      result.add CallSegment(kind: csPunct, text: ", ")
    result.add CallSegment(kind: csArgName, text: a.name, arg: i + 1)
    result.add CallSegment(kind: csPunct, text: "=", arg: i + 1)
    result.add CallSegment(kind: csArgValue, text: a.value, arg: i + 1)
  result.add CallSegment(kind: csPunct, text: ")")
  # The connectors BEFORE the return value: they are controls, and a row cut
  # to its pane's width (a long return value) must keep them.
  for i, c in r.asyncConnectors:
    result.add CallSegment(kind: csPunct, text: " ")
    result.add CallSegment(kind: csAsyncConnector, text: "[" & c.label & "]",
                           connector: i + 1)
  if r.hasReturn:
    result.add CallSegment(kind: csReturnArrow, text: " => ")
    result.add CallSegment(kind: csReturnValue, text: r.returnValue)

func connectorAtColumn*(r: CallRow; column: int; indent = true): int =
  ## The 1-based connector (`r.asyncConnectors`) a text medium's `column`
  ## (0-based, from the row's first cell, with `indent` as drawn) falls on, 0
  ## when it falls on no connector. Counts runes, as a terminal cell holds
  ## one rune of these labels.
  var col = 0
  for seg in r.callRowSegments(indent):
    let width = seg.text.runeLen
    if seg.kind == csAsyncConnector and column >= col and column < col + width:
      return seg.connector
    col += width
  0

func callRowText*(r: CallRow; indent = false): string =
  ## The row as one string — what the desktop's row reads as text
  ## (`.call-text` + `.call-args` + `.return`), without the toggle icon.
  for seg in r.callRowSegments(indent):
    if seg.kind notin {csToggle}:
      result.add seg.text
  result = result.strip(leading = true, trailing = false)

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

proc setViewport*(vm: CalltraceVM; v: Viewport) =
  ## The size and scroll position the view was given — the ONE way a view
  ## tells this ViewModel what it shows (Viewport-Driven-Loading V1). Reports
  ## are debounced on the store's `viewportScheduler`; the auto-load effect
  ## then asks for the window `viewport.listWindow` derives.
  # A mirror reports its measured size to the primary and keeps it too.
  discard vm.actionSink.forwards("viewport", "set", %*{
    "pane": "calltrace", "rows": v.rows, "depth": v.cols,
    "firstRow": v.firstRow})
  vm.viewportGate.submit(v)

proc callWindowArgs(vm: CalltraceVM): tuple[ok: bool; start: int64;
                                             height, depth: int] =
  ## The window the Electron GUI asks for (`ui/calltrace.nim` `loadLines`):
  ## `TrailRows` above the first visible row and `LeadRows` below the last,
  ## at the pane's measured depth. `ok` is false for an unmeasured pane.
  let v = vm.viewport.val
  let w = listWindow(v)
  if w.count <= 0:
    return (false, 0'i64, 0, 0)
  (true, w.start.int64, w.count,
   if v.cols > 0: v.cols else: DEFAULT_VIEWPORT_DEPTH)

type
  RowSpan* = tuple[first, count: int]
    ## Rows `first ..< first + count`; empty when `count` is 0.

func uncoveredRows*(viewport: Viewport; heldStart: int64; heldCount: int;
                    total: uint64): array[2, RowSpan] =
  ## The visible rows the held section does not hold — where a scrolled-to
  ## window is still loading — as at most two spans in row order. The
  ## visible rows are `viewport.firstRow ..< firstRow + rows`, clipped to the
  ## trace's `total`; the held rows are `heldStart ..< heldStart +
  ## heldCount`. `[0]` is the first uncovered span (`count` 0 when every
  ## visible row is held, or none is visible); `[1]` is the span below the
  ## held rows when they sit strictly inside the visible ones (a viewport
  ## taller than the held section), and empty otherwise.
  if not viewport.measured:
    return
  let first = max(0, viewport.firstRow).int64
  let last = min(first + viewport.rows.int64, total.int64)    # exclusive
  if last <= first:
    return
  let hs = heldStart
  let he = heldStart + heldCount.int64
  if heldCount <= 0 or he <= first or hs >= last:
    result[0] = (first.int, int(last - first))
    return
  let above = max(0'i64, hs - first)       # rows first ..< hs
  let below = max(0'i64, last - he)        # rows he ..< last
  var n = 0
  if above > 0:
    result[n] = (first.int, above.int)
    inc n
  if below > 0:
    result[n] = (he.int, below.int)

proc loadingRows*(vm: CalltraceVM): array[2, RowSpan] =
  ## The visible rows the view draws as loading (Viewport-Driven-Loading
  ## V4): the ones the store does not hold (`uncoveredRows`), unless the
  ## engine refused the window. Reactive: reads the viewport, the held
  ## section and the loading state.
  if vm.store.calltrace.loadingState.val == lsError:
    return
  uncoveredRows(vm.viewport.val, vm.store.calltrace.startLineIndex.val,
                vm.store.calltrace.lines.val.len,
                vm.store.calltrace.totalCallsCount.val)

proc requestWindow(vm: CalltraceVM; force = false) =
  ## Ask for the window the viewport shows, at the debugger's position, with
  ## the pane's filter.
  ##
  ## A WINDOW THE STORE HOLDS IS NOT ASKED FOR AGAIN. When the held section
  ## answers the same query (stop, location, depth, filter) for every visible
  ## row, a scroll sends nothing, and any request still in flight is dropped
  ## (`supersedeCalltraceRequests`): its answer is for a window the viewport
  ## has left and must not replace the rows it shows now. Before, every
  ## viewport change sent a request, so a scroll of a few rows on a slow
  ## engine queued work behind the one the pane was waiting for. `force` asks
  ## anyway, for an engine that changed the section under the same query (an
  ## expansion, `reloadWindow`).
  if force:
    # The engine changed the section under the same query, so the rows the
    # store holds no longer answer it: until this request's answer lands, a
    # scroll inside them must ask again rather than drop this request and
    # leave the old tree on screen for good.
    vm.store.calltrace.heldQuery = ""
  let (ok, start, height, depth) = vm.callWindowArgs()
  if not ok:
    return
  let dbg = vm.store.debugger.val
  if not force:
    let v = vm.viewport.val
    let query = vm.store.calltraceQueryKey(
      depth, rrTicks = dbg.rrTicks, file = dbg.location.file,
      line = dbg.location.line, rawIgnorePatterns = vm.rawIgnorePatterns.val)
    if vm.store.holdsCalltraceRows(v.firstRow, v.rows, query):
      vm.store.supersedeCalltraceRequests()
      return
  vm.store.requestCalltraceSection(
    start, height, depth,
    rrTicks = dbg.rrTicks,
    file = dbg.location.file,
    line = dbg.location.line,
    rawIgnorePatterns = vm.rawIgnorePatterns.val,
  )

proc reloadWindow*(vm: CalltraceVM) =
  ## Ask again for the window the viewport shows, though the request is the
  ## same as the last: the engine changed the section under it (an expansion
  ## sent outside this ViewModel, e.g. by a host whose transport cannot send
  ## `ct/expand-calls` through `toggleExpandCallChildren`).
  vm.store.requestTracker.forget("load-calltrace")
  vm.requestWindow(force = true)

proc writeSelectedEntry(vm: CalltraceVM; lineIndex: Option[int64]) =
  ## Write `selectedEntry` (through the collaborative session when there is
  ## one), leaving `selectedCallKey` alone.
  if not vm.collabCore.isNil:
    let entryId = if lineIndex.isSome: $lineIndex.get else: ""
    discard vm.collabCore.dispatchLocalViewOp(
      vokSetCalltraceSelection,
      "calltrace.selectedEntry",
      %*{"entryId": entryId},
    )
    return
  vm.selectedEntry.val = lineIndex

func indexOfCall*(lines: openArray[CallLine]; key: string): Option[int64] =
  ## The index of the line among `lines` whose call key is `key`, or `none`
  ## when none is (or `key` is empty).
  if key.len == 0:
    return none(int64)
  for l in lines:
    if l.callKey == key:
      return some(l.index)
  none(int64)

proc followSelectedCall(vm: CalltraceVM) =
  ## Re-derive `selectedEntry` from the held call key against the loaded
  ## lines. Run on every section change and on every `selectCall`; a no-op
  ## while no key is held, so a bare index selection is never rewritten.
  let key = vm.selectedCallKey.val
  if key.len == 0:
    return
  let resolved = indexOfCall(vm.store.calltrace.lines.val, key)
  if resolved != vm.selectedEntry.val:
    vm.writeSelectedEntry(resolved)

proc selectEntry*(vm: CalltraceVM; lineIndex: Option[int64]) =
  ## Set the currently selected calltrace entry by INDEX, and nothing else:
  ## no backend command, no debugger state, no call to follow (it drops a
  ## call `selectCall` was following). The terminal keeps its call-stack
  ## frame cursor in this signal (`call_stack_binding
  ## .publishInspectionCursor`), so an index written here must stay the
  ## index it was. Pass `none(int64)` to clear the selection.
  if vm.actionSink.forwards("calltrace", "selectEntry",
      %*{"lineIndex": sinkArg(lineIndex)}):
    return
  vm.selectedCallKey.val = ""
  vm.writeSelectedEntry(lineIndex)

proc selectCall*(vm: CalltraceVM; callKey: string) =
  ## Select the call whose key is `callKey` and keep the selection on that
  ## call as sections load: `selectedEntry` is its row while a loaded line
  ## has the key and `none` while none does (Click-Navigation.md §3.3: "A
  ## row that is no longer present retires the mark rather than leaving
  ## the previous one standing"). The desktop marks the debugger's current
  ## call with this (`CalltraceComponent.onCompleteMove`). An empty key
  ## clears the selection.
  if vm.actionSink.forwards("calltrace", "selectCall",
      %*{"callKey": callKey}):
    return
  if callKey.len == 0:
    vm.selectEntry(none(int64))
    return
  vm.selectedCallKey.val = callKey
  vm.followSelectedCall()

proc selectCallForMove*(vm: CalltraceVM; callKey: string) =
  ## `selectCall`, for a selection that is about to MOVE the session there: a
  ## click on a row selects its call and then jumps to it
  ## (`doubleClickEntry`). Following the debugger's call must not undo it.
  ##
  ## A call that immediately calls another records no step in between, so
  ## several frames are open at its first step, and the engine reports the
  ## INNERMOST of them as current when the jump lands. Following that stop
  ## replaced the clicked row's mark with a deeper frame: on a deep Aztec
  ## capture, 6 of 31 row clicks did (`Map::at` marked
  ## `Poseidon2::hash_internal`). Click-Navigation.md §2.1-§2.3 asks for the
  ## clicked row to be the one marked. So the follow skips the stop the move
  ## lands on, and follows again from the next move.
  vm.selectedForMove = stopIdentityOf(vm.store.debugger.val)
  vm.selectCall(callKey)

proc followDebuggerCall*(vm: CalltraceVM; follow = true) =
  ## Make the selection follow the call the debugger is in after every move
  ## (Click-Navigation.md: the desktop marks the current call). Off by
  ## default: the terminal keeps its call-stack cursor in `selectedEntry`.
  vm.followsDebuggerCall = follow

proc toggleExpand*(vm: CalltraceVM; lineIndex: int64) =
  ## Toggle whether a calltrace node is expanded or collapsed.
  ## If the index is currently in the expanded set it is removed;
  ## otherwise it is added.
  if vm.actionSink.forwards("calltrace", "toggleExpand",
      %*{"lineIndex": lineIndex}):
    return
  if not vm.collabCore.isNil:
    let id = $lineIndex
    let expanded = not (lineIndex in vm.expandedNodes.val)
    let observedAddTags =
      if expanded: @[]
      else: vm.collabCore.liveAddTags(
        vm.collabCore.document.state.calltrace.expandedNodes, id)
    discard vm.collabCore.dispatchLocalViewOp(
      vokToggleCalltraceExpansion,
      "calltrace.expandedNodes",
      %*{
        "id": id,
        "expanded": expanded,
        "observedAddTags": observedAddTags,
      },
    )
    return
  var nodes = vm.expandedNodes.val
  if lineIndex in nodes:
    nodes.excl(lineIndex)
  else:
    nodes.incl(lineIndex)
  vm.expandedNodes.val = nodes

proc toggleExpandCallChildren*(vm: CalltraceVM; lineIndex: int64) =
  ## Send an expand or collapse request to the backend for the calltrace
  ## entry at `lineIndex`. Looks up the line in the store to determine
  ## its current expand state and call key, then sends the appropriate
  ## DAP command ("ct/expand-calls" or "ct/collapse-calls").
  ##
  ## After changing the expand state, sends a calltrace section reload
  ## request so the backend returns the updated line data. This matches
  ## the legacy Karax pattern: toggleCalls() + loadLines().
  if vm.actionSink.forwards("calltrace", "toggleExpandCallChildren",
      %*{"lineIndex": lineIndex}):
    return
  let lines = vm.store.calltrace.lines.val
  let startIdx = vm.store.calltrace.startLineIndex.val
  let offset = lineIndex - startIdx
  if offset >= 0 and offset < lines.len.int64:
    let line = lines[offset.int]
    if not line.hasChildren:
      return
    let command = if line.isExpanded: "ct/collapse-calls" else: "ct/expand-calls"
    # "Expanding or collapsing a row is not activating it" (Click-
    # Navigation.md §3.3), and an expansion change keeps a row's identity,
    # not its index (Scrollbar-Scrubbers.md §3 item 6). The reload below
    # shifts every row after `line`, so a selection held as a bare index
    # would land on whichever call takes it (#811): follow the selected
    # row's CALL from here on instead.
    if vm.selectedCallKey.val.len == 0 and vm.selectedEntry.val.isSome:
      let selOffset = vm.selectedEntry.val.get - startIdx
      if selOffset >= 0 and selOffset < lines.len.int64:
        vm.selectedCallKey.val = lines[selOffset.int].callKey
    # nonExpandedKind is serialized as a u8 ordinal:
    #   Callstack=0, Children=1, Siblings=2, Calls=3,
    #   CallstackInternal=4, CallstackInternalChild=5
    let toggleArgs = %*{
      "callKey": line.callKey,
      "nonExpandedKind": 1,  # Children
      "count": 0,
    }
    discard vm.store.backend.send(command, toggleArgs)

    # Reload the section: the engine changed it under the SAME arguments,
    # so the request in flight for them (if any) answers the old tree. The
    # entry is cleared whatever it records — this is the one deliberate
    # re-ask of an identical request.
    vm.store.requestTracker.forget("load-calltrace")
    vm.requestWindow(force = true)

proc calltraceJumpArgs*(location: Location; rrTicks: uint64;
                        codeGeneration: int): JsonNode =
  ## The `ct/calltrace-jump` payload for the call at `location`, starting at
  ## `rrTicks`.
  ##
  ## THE ONE PLACE this payload is written. A calltrace row's jump
  ## (`doubleClickEntry`) and a search result's (`jumpToSearchResult`) both
  ## go through it, so they cannot drift apart again: the search result's
  ## used to be `{rrTicks}` alone, which names a moment rather than a frame
  ## (`Click-Navigation.md` §2.2 — the frame's `callstackDepth` is what tells
  ## the frames that share a tick apart).
  ##
  ## The backend deserialises it as its `Location` struct
  ## (`src/db-backend/src/task.rs`), so the keys are that struct's camelCase
  ## field names — `path`, not `file` — with the high-level pair mirroring
  ## the primary path and line. `replayPosition` is a native row's exact
  ## stop, which the replay worker stamped on the row and needs back: on a
  ## native recording `rrTicks` and `callstackDepth` are shared by every stop
  ## between two recorded events (MCR) or in branch-free code (rr), so
  ## without it two sibling calls of one function cannot be told apart
  ## (Click-Navigation.md §3.3). It is empty for every other row.
  ## `codeGeneration` is not a `Location` field; the backend's `Location` is
  ## deliberately not `deny_unknown_fields`, so the extra key reaches the
  ## handler without being refused.
  %*{
    "path": location.file,
    "line": location.line,
    "highLevelPath": location.file,
    "highLevelLine": location.line,
    "rrTicks": rrTicks,
    "callstackDepth": location.callstackDepth,
    "sourceGeneration": location.sourceGeneration,
    "sourceDigest": location.sourceDigest,
    "codeGeneration": codeGeneration,
    "replayPosition": location.replayPosition,
  }

proc doubleClickEntry*(vm: CalltraceVM; lineIndex: int64) =
  ## Navigate to the source location of the calltrace entry at `lineIndex`.
  ## Looks up the line in the store's calltrace data and sends a
  ## navigation command via the backend.
  if vm.actionSink.forwards("calltrace", "doubleClickEntry",
      %*{"lineIndex": lineIndex}):
    return
  let lines = vm.store.calltrace.lines.val
  let startIdx = vm.store.calltrace.startLineIndex.val
  let offset = lineIndex - startIdx
  if offset >= 0 and offset < lines.len.int64:
    let line = lines[offset.int]
    vm.store.requestHistoricalNavigation("ct/calltrace-jump",
      calltraceJumpArgs(line.location, line.rrTicks, line.codeGeneration))

proc applySearchAnswer*(vm: CalltraceVM; body: JsonNode) =
  ## Apply the body of a `ct/search-calltrace` answer (`{"calls": [...],
  ## "total"}`, the replay server's `CallSearchResponseBody`). Each call is
  ## named and located as the calltrace row for the same call is
  ## (`callLineOf`), so a click on it sends the same `ct/calltrace-jump`.
  var results: seq[CalltraceSearchResult] = @[]
  for call in body{"calls"}.getElems:
    let wire = callLineWireOf(%*{"content": {"call": call}})
    if wire.isNone:
      continue
    let row = callLineOf(wire.get, 0'i64)
    results.add CalltraceSearchResult(
      name: row.name, key: row.callKey, rrTicks: row.rrTicks,
      location: row.location, codeGeneration: row.codeGeneration)
  vm.backendSearchResults.val = results
  vm.backendSearchTotal.val = max(results.len, body{"total"}.getInt(results.len))

proc setSearchQuery*(vm: CalltraceVM; query: string) =
  ## Update the search query. Sends the query to the backend via
  ## ct/search-calltrace and applies the answer (`applySearchAnswer`) unless
  ## the query changed while it was in flight.
  if vm.actionSink.forwards("calltrace", "setSearchQuery",
      %*{"query": query}):
    return
  if not vm.collabCore.isNil:
    discard vm.collabCore.dispatchLocalViewOp(
      vokSetCalltraceSearch,
      "calltrace.searchQuery",
      %*{"query": query},
    )
  else:
    vm.searchQuery.val = query

  if not mayIssueBackendCommands(vm.runtimeRole):
    return

  # Also send the query to the backend for full-trace search.
  if query.len > 0:
    # At most the pane's window of results (Viewport-Driven-Loading V2);
    # every match from a consumer that has not measured one.
    let args = %*{"value": query}
    let w = listWindow(vm.viewport.val)
    if w.count > 0:
      args["limit"] = %w.count
    let theVm = vm
    async_compat.onComplete(vm.store.backend.send("ct/search-calltrace", args),
      proc(response: JsonNode) =
        if theVm.searchQuery.val == query and responseSucceeded(response):
          theVm.applySearchAnswer(responseBody(response)),
      proc(message: string) = discard)
  else:
    vm.backendSearchResults.val = @[]
    vm.backendSearchTotal.val = 0

proc setBackendSearchResults*(vm: CalltraceVM;
    results: seq[CalltraceSearchResult]) =
  ## Install search results decoded elsewhere — the VS Code extension's
  ## component, and fixtures.
  vm.backendSearchResults.val = results
  vm.backendSearchTotal.val = results.len

proc revealRow(vm: CalltraceVM; row: int64) =
  ## Scroll the pane so `row` is in the middle of the rows it shows: the
  ## viewport moves (the auto-load effect then asks for the section around
  ## it, Viewport-Driven-Loading V2) and the view is asked to scroll to match
  ## (`revealScroll`).
  let v = vm.viewport.val
  let first = int(max(0'i64, row - int64(max(1, v.rows) div 2)))
  vm.setViewport(v.scrolledTo(first))
  vm.revealScroll.val = RevealScroll(serial: vm.revealScroll.val.serial + 1,
                                     firstRow: first)

proc advanceReveal(vm: CalltraceVM; lines: seq[CallLine]; start: int64;
                   current: int64; ticks: uint64) =
  ## One step of a search result's reveal, on every change to the section
  ## held, to where the engine says the current call is, or to the
  ## debugger's position.
  ##
  ## THE MARK GOES TO THE CLICKED CALL BY ITS KEY, and only once the session
  ## has arrived at it: the key is the frame's identity, where a tick is
  ## shared by every frame a call chain collapses onto it
  ## (Click-Navigation.md §2.2), and a mark placed before the move would mark
  ## a row the session is not in (§2.1).
  ##
  ## WHEN THE ROW IS NOT HELD, the engine's `currentCallLineIndex` — sent with
  ## every section, the pane's re-ask after the move included — says which
  ## line it is, and the pane scrolls there; the auto-load effect then asks
  ## for that section, and its answer holds the row. A line that IS held but
  ## is not the clicked call's row is a caller the call is folded inside:
  ## revealing it would take an expansion the reader did not ask for, so the
  ## reveal ends there.
  if vm.pendingReveal.isNone:
    return
  var p = vm.pendingReveal.get
  if ticks != p.rrTicks:
    if ticks != p.clickTicks:
      # The session moved somewhere else before arriving: nothing to reveal.
      vm.pendingReveal = none(PendingReveal)
    return
  for l in lines:
    if l.callKey == p.key:
      vm.pendingReveal = none(PendingReveal)
      # `selectCall`, not `selectEntry`: the mark then follows this call
      # through later reloads (a collapse above it shifts its row, #811)
      # instead of staying on a row position.
      vm.selectCall(p.key)
      let v = vm.viewport.val
      if v.rows > 0 and (l.index < v.firstRow or
                         l.index >= v.firstRow + v.rows):
        vm.revealRow(l.index)
      return
  # Not held. Only an answer given after the move says where the call is.
  if current < 0 or (current == p.clickIndex and not p.arrivedAtClick):
    return
  if current >= start and current < start + lines.len.int64:
    vm.pendingReveal = none(PendingReveal)
    return
  if current == p.revealedTo:
    return  # already scrolled there; waiting for that section
  p.revealedTo = current
  vm.pendingReveal = some(p)
  vm.revealRow(current)

proc jumpToSearchResult*(vm: CalltraceVM; index: int) =
  ## Navigate to the frame of the search result at `index` in
  ## `backendSearchResults` — what activating a `.search-result` row does.
  ##
  ## Sends the same `ct/calltrace-jump` a calltrace row sends for that call
  ## (`calltraceJumpArgs`), so the jump carries the frame's identity
  ## (`Click-Navigation.md` §2.1/§2.2). Taking the INDEX, and reading the
  ## result when the click happens, keeps the view's per-row handler down
  ## to one plain integer — see `isonim_calltrace_view.searchResultJumpHandler`
  ## for why a per-row value has to be passed in rather than captured. The
  ## list is rebuilt whenever the results change, so a row's index always
  ## names the result it draws; an index outside the list (a click racing a
  ## new search) sends nothing.
  ##
  ## It then BRINGS THAT CALL'S ROW INTO THE PANE AND MARKS IT, wherever it
  ## lies — §2.1's second half, which a pane that only re-asked the rows it
  ## already showed could not do for a match outside them (`advanceReveal`).
  ## This is the call trace's own activation; a move made anywhere else does
  ## not scroll the pane (Scrollbar-Scrubbers.md §3.5).
  if vm.actionSink.forwards("calltrace", "jumpToSearchResult",
      %*{"index": index}):
    return
  let results = vm.backendSearchResults.val
  if index < 0 or index >= results.len:
    return
  let res = results[index]
  let dbg = vm.store.debugger.val
  if vm.pendingReveal.isSome and vm.pendingReveal.get.key == res.key:
    # THE SAME RESULT AGAIN, while its reveal is still under way (a double
    # click, or a second activation before the first arrived): the jump is
    # the same jump, and the reveal already in progress is kept. Restarting
    # it here would take the session as "already there" and trust the line
    # the store holds — which, until the first jump's section answer lands,
    # is still the line from BEFORE the move (measured: the reveal then gave
    # up on a held row that was not the call).
    vm.store.requestHistoricalNavigation("ct/calltrace-jump",
      calltraceJumpArgs(res.location, res.rrTicks, res.codeGeneration))
    return
  vm.pendingReveal = some(PendingReveal(
    key: res.key,
    rrTicks: res.rrTicks,
    clickTicks: dbg.rrTicks,
    clickIndex: vm.store.calltrace.currentLineIndex.val,
    arrivedAtClick: dbg.rrTicks == res.rrTicks,
    revealedTo: -1))
  vm.store.requestHistoricalNavigation("ct/calltrace-jump",
    calltraceJumpArgs(res.location, res.rrTicks, res.codeGeneration))
  if dbg.rrTicks == res.rrTicks:
    # Already there: no move follows to set the reveal going.
    vm.advanceReveal(vm.store.calltrace.lines.val,
                     vm.store.calltrace.startLineIndex.val,
                     vm.store.calltrace.currentLineIndex.val, dbg.rrTicks)

proc setRawIgnorePatterns*(vm: CalltraceVM; patterns: string) =
  ## Update the calltrace filter patterns (e.g. "path~lib/system;path~chronicles").
  ## Triggers the auto-load effect if the value changes.
  if vm.actionSink.forwards("calltrace", "setRawIgnorePatterns",
      %*{"patterns": patterns}):
    return
  vm.rawIgnorePatterns.val = patterns

const RowHeightEpsilonPx* = 0.01
  ## Below this, two measured row advances are the same advance. Browsers lay
  ## out in 1/64 px units and the view averages the advance over every
  ## rendered row, so a stable layout re-measures to well within this.
  ## It must stay far below the per-row error it is meant to see: the
  ## guide lines and the virtual scroll multiply the advance by the row index,
  ## so an ignored difference of d px is d * n px off by row n. (It was
  ## 0.5 px, which let a 24 px default stand in for a 24.4 px advance — 40 px
  ## off by row 100.)

proc setRowHeightPx*(vm: CalltraceVM; h: float) =
  ## Update the measured row advance in CSS pixels.  Called from the view
  ## after rows render, on scroll, and whenever a zoom or resize is detected.
  ## Only updates the signal when the value changes by more than
  ## `RowHeightEpsilonPx`, so re-measuring an unchanged layout re-runs no
  ## effect. Nothing the signal drives changes the rows' own advance, so
  ## publishing a new value cannot feed back into the next measurement.
  if h > 0.0 and abs(h - vm.rowHeightPx.val) > RowHeightEpsilonPx:
    vm.rowHeightPx.val = h

func currentCallOf*(lines: openArray[CallLine]; tick: uint64;
                    stack: openArray[string]): Option[int64] =
  ## THE CALL THE DEBUGGER IS IN, among `lines`, at `tick` with the call
  ## STACK `stack` (innermost first): the last line entered at or before
  ## `tick` whose name is the innermost frame's and whose depth is the
  ## stack's (`stack.len - 1`, the trace's root being depth 0), and which
  ## has not provably RETURNED by `tick`. `none` when no line qualifies. The
  ## desktop selects this call on every move (`CalltraceComponent
  ## .onCompleteMove` -> `selectEntry`); the terminal and GPUI mark it from
  ## this rule (PLAT-49 part B).
  ##
  ## `lines` are the trace in preorder at its current expansion: a collapsed
  ## call is listed and its descendants are not. So a line at depth `d` has
  ## RETURNED by `tick` when a LATER line, entered at or before `tick`, has
  ## depth `<= d`: that call is not inside it, so it ran after it returned.
  ## Such a line is never the answer. Without this, collapsing the parent of
  ## the current call (which hides it) moved the mark to an earlier call of
  ## the same name at the same depth (codetracer#845): the collapsed parent,
  ## listed after that namesake and entered before `tick`, is the proof
  ## that the namesake returned. A call that returned without a later line
  ## to show it (`mul`, the last line, while the debugger is back in `main`)
  ## is excluded by the depth: the stack's innermost frame is `main`.
  ##
  ## With no stack, the answer is the last line entered at or before `tick`
  ## (`mul` above): the scrubbers' mark. The return test never excludes it,
  ## because no later line is entered by `tick`.
  ##
  ## `lines` are taken as the WHOLE listing. When they are a section of it,
  ## the line that shows the answer returned may lie past the section's end;
  ## `currentCallInSectionOf` answers only what the section can show.
  var lastEntered = none(int64)
  var candidate = -1
    ## Position in `lines` of the last qualifying line not yet shown to have
    ## returned. Only the last qualifying line can be the answer: a later
    ## one, at the same depth and entered by `tick`, shows an earlier one
    ## returned.
  for i, l in lines:
    if l.rrTicks > tick:
      continue
    lastEntered = some(l.index)
    if candidate >= 0 and l.depth <= lines[candidate].depth:
      candidate = -1
    let name = if l.displayName.len > 0: l.displayName else: l.name
    if stack.len > 0 and (name == stack[0] or l.name == stack[0]) and
       l.depth == stack.len - 1:
      candidate = i
  if candidate >= 0:
    result = some(lines[candidate].index)
  elif stack.len == 0:
    result = lastEntered

func currentCallInSectionOf*(lines: openArray[CallLine]; tick: uint64;
                             stack: openArray[string];
                             reachesTraceEnd: bool;
                             engineIndex = -1'i64): Option[int64] =
  ## `currentCallOf` over a loaded SECTION of the listing, answered only when
  ## the section can show it is right.
  ##
  ## The line showing that a candidate returned is a later line entered at
  ## or before `tick`, so it lies between the candidate and the first line
  ## entered after `tick`. The answer stands when the section holds that
  ## stretch: it ends the listing (`reachesTraceEnd`), or it holds a line
  ## after the answer entered after `tick`. Otherwise the line that shows
  ## the answer returned may be past the section's end (codetracer#845 with
  ## the section ending just after the returned namesake). The answer then
  ## stands only when the engine's own current line (`engineIndex`, the
  ## `currentCallLineIndex` of `ct/load-calltrace-section`, in the same
  ## numbering as `lines[i].index`; -1 when unknown) names the same line.
  ## Otherwise the answer is `none`: an unmarked current call, not a
  ## marked one that has returned.
  result = currentCallOf(lines, tick, stack)
  if result.isNone or reachesTraceEnd:
    return
  var after = false
  for l in lines:
    if after and l.rrTicks > tick:
      return
    if l.index == result.get:
      after = true
  if engineIndex < 0 or engineIndex != result.get:
    result = none(int64)

# ---------------------------------------------------------------------------
# Logical Call Trace & Fork-Join Parallelism Reconstruction
# ---------------------------------------------------------------------------

func collectSubtreeIndices(lines: openArray[CallLine]; rootPos: int): seq[int] =
  ## Return `rootPos` and all contiguous descendants (strictly deeper depth).
  if rootPos < 0 or rootPos >= lines.len:
    return @[]
  let baseDepth = lines[rootPos].depth
  result.add rootPos
  var i = rootPos + 1
  while i < lines.len and lines[i].depth > baseDepth:
    result.add i
    inc i

func isStitchable*(link: AsyncContinuationLink): bool =
  ## Whether Logical mode stitches `link`'s continuation under its
  ## registration. Only a LINKED link: an ambiguous one names several
  ## registrations for one continuation, and parenting it under the first
  ## would show a parent the recording does not establish (it keeps its
  ## `↗?` / `↙?` connectors instead); an unresolved one has no continuation.
  link.outcome == aloLinked and link.registrationCallKey.len > 0 and
    link.continuationCallKey.len > 0 and
    link.registrationCallKey != link.continuationCallKey

func subtreeEnds(lines: openArray[CallLine]): seq[int] =
  ## `result[i]`: one past the last line of line i's subtree (the section is
  ## a preorder list), in one pass.
  result = newSeq[int](lines.len)
  var open: seq[int] = @[]
  for i, l in lines:
    while open.len > 0 and lines[open[^1]].depth >= l.depth:
      result[open.pop()] = i
    open.add i
  for p in open:
    result[p] = lines.len

func stitchableIn*(lines: openArray[CallLine];
                   links: openArray[AsyncContinuationLink]): seq[AsyncContinuationLink] =
  ## The links Logical mode stitches over this section: `isStitchable`, and
  ## neither call inside the other. A continuation that runs in an ANCESTOR
  ## of its registration (a JavaScript context resumed in `<toplevel>`) would
  ## pull the registration's own ancestors under it; one already inside its
  ## registration is shown there by the recorded tree.
  let ends = subtreeEnds(lines)
  var posByKey = initTable[string, int]()
  for i, l in lines:
    if l.callKey.len > 0 and l.callKey notin posByKey:
      posByKey[l.callKey] = i
  for l in links:
    if not l.isStitchable:
      continue
    let r = posByKey.getOrDefault(l.registrationCallKey, -1)
    let c = posByKey.getOrDefault(l.continuationCallKey, -1)
    if r >= 0 and c >= 0 and
       ((c < r and ends[c] > r) or (r < c and ends[r] > c)):
      continue
    result.add l

func interleavedFrameKeys*(lines: openArray[CallLine];
                           links: openArray[AsyncContinuationLink];
                           groups: openArray[ForkJoinGroup]): sets.HashSet[string] =
  ## The calls Logical mode hides: the frames that ran physically BETWEEN a
  ## stitched registration and its continuation without belonging to either
  ## (DM-AREQ8: "unrelated interleaved event-loop frames"). Structural, never
  ## by name — a user function called `poll` or `schedule` is hidden only
  ## when it is such a frame, like any other.
  ##
  ## A line is hidden, with its whole subtree (so no child is left with an
  ## orphaned indent), when for some stitchable link (`isStitchable`):
  ## * its entry step (`rrTicks`, the call's first step on a materialized
  ##   trace) lies strictly between the registration and continuation steps;
  ## * it is not the registration or continuation call, nor inside either
  ##   (a descendant), nor an ancestor of the continuation;
  ## * no call in its subtree takes part in async structure itself (a
  ##   registration, a continuation, a fork-join parent or branch entry) —
  ##   those are shown where Logical mode places them, so the frame that
  ##   holds them stays.
  var stitch: seq[AsyncContinuationLink] = @[]
  for l in stitchableIn(lines, links):
    if l.registrationStep >= 0 and l.continuationStep > l.registrationStep:
      stitch.add l
  if stitch.len == 0 or lines.len == 0:
    return
  var structural = initHashSet[string]()
  for l in links:
    if l.registrationCallKey.len > 0: structural.incl l.registrationCallKey
    if l.continuationCallKey.len > 0: structural.incl l.continuationCallKey
  for g in groups:
    if g.parentCallKey.len > 0: structural.incl g.parentCallKey
    for b in g.branches:
      if b.entryCallKey.len > 0: structural.incl b.entryCallKey
  let ends = subtreeEnds(lines)
  var posByKey = initTable[string, int]()
  for i, l in lines:
    if l.callKey.len > 0 and l.callKey notin posByKey:
      posByKey[l.callKey] = i
  # `holdsStructural(i)`: line i's subtree holds a structural call (prefix
  # counts over the preorder list).
  var structuralBefore = newSeq[int](lines.len + 1)
  for i, l in lines:
    structuralBefore[i + 1] = structuralBefore[i] +
      (if l.callKey.len > 0 and l.callKey in structural: 1 else: 0)
  var i = 0
  while i < lines.len:
    let line = lines[i]
    let entry = int64(line.rrTicks)
    let holdsStructural = structuralBefore[ends[i]] - structuralBefore[i] > 0
    var hide = false
    if line.callKey.len > 0 and not holdsStructural:
      for l in stitch:
        if entry <= l.registrationStep or entry >= l.continuationStep:
          continue
        let rs = posByKey.getOrDefault(l.registrationCallKey, -1)
        if rs >= 0 and i >= rs and i < ends[rs]:
          continue          # inside the registration call
        let cs = posByKey.getOrDefault(l.continuationCallKey, -1)
        if cs >= 0 and i <= cs and ends[i] > cs:
          continue          # the continuation's ancestor (or itself)
        if cs >= 0 and i >= cs and i < ends[cs]:
          continue          # inside the continuation call
        hide = true
        break
    if hide:
      for j in i ..< ends[i]:
        if lines[j].callKey.len > 0:
          result.incl lines[j].callKey
      i = ends[i]
    else:
      inc i

proc reconstructLogicalCallTrace*(
    lines: seq[CallLine];
    links: seq[AsyncContinuationLink];
    groups: seq[ForkJoinGroup];
    collapsedGroups: sets.HashSet[string] = sets.initHashSet[string]();
    collapsedBranches: sets.HashSet[string] = sets.initHashSet[string]()): seq[LogicalCallRow] =
  ## Reconstruct the Logical Call Trace from the loaded section:
  ## - Stitches each LINKED continuation (`isStitchable`) directly under its
  ##   registering call, so async execution reads like synchronous code, while
  ##   every row keeps its real `(callKey, rrTicks, location)`.
  ## - Hides the frames that interleaved physically between a stitched
  ##   registration and its continuation (`interleavedFrameKeys`).
  ## - Renders the engine's `ForkJoinGroup`s (`ct/async-links`; the engine is
  ##   their one source) with collapsible fork headers, per-branch lanes and
  ##   join footers, the same way for OS threads, async tasks and goroutines.
  if lines.len == 0:
    return @[]

  let hidden = interleavedFrameKeys(lines, links, groups)

  var posByKey = initTable[string, int]()
  for i, l in lines:
    if l.callKey.len > 0 and l.callKey notin posByKey:
      posByKey[l.callKey] = i

  # Map parentCallKey -> ForkJoinGroups anchored on that parent.
  var groupsByParent = initTable[string, seq[ForkJoinGroup]]()
  var branchCallKeys = initHashSet[string]()
  var groupLinkIds = initHashSet[uint64]()
  for g in groups:
    let pkey = if g.parentCallKey.len > 0: g.parentCallKey else: lines[0].callKey
    if pkey notin groupsByParent:
      groupsByParent[pkey] = @[]
    groupsByParent[pkey].add g
    for b in g.branches:
      groupLinkIds.incl b.linkId
      if b.entryCallKey.len > 0:
        branchCallKeys.incl b.entryCallKey
        if b.entryCallKey in posByKey:
          for subIdx in collectSubtreeIndices(lines, posByKey[b.entryCallKey]):
            if lines[subIdx].callKey.len > 0:
              branchCallKeys.incl lines[subIdx].callKey
      for ck in b.callKeys:
        if ck.len > 0:
          branchCallKeys.incl ck

  # Map registrationCallKey -> the linked continuations it registered (not in
  # a fork group), in the engine's order.
  var outLinksByKey = initTable[string, seq[AsyncContinuationLink]]()
  var stitchedTargets = initHashSet[string]()
  for link in stitchableIn(lines, links):
    if link.id in groupLinkIds:
      continue
    if link.registrationCallKey notin outLinksByKey:
      outLinksByKey[link.registrationCallKey] = @[]
    outLinksByKey[link.registrationCallKey].add link
    stitchedTargets.incl link.continuationCallKey
    if link.continuationCallKey in posByKey:
      for subIdx in collectSubtreeIndices(lines, posByKey[link.continuationCallKey]):
        if lines[subIdx].callKey.len > 0:
          stitchedTargets.incl lines[subIdx].callKey

  # Track emitted call keys to avoid cycles or duplicates.
  var emittedCalls = initHashSet[string]()
  var emittedGroups = initHashSet[string]()

  proc emitSubtree(rootPos: int; depthDelta: int; outRows: var seq[LogicalCallRow])
  proc emitForkGroupsFor(parentKey: string; parentDepth: int; outRows: var seq[LogicalCallRow])

  proc emitForkGroupsFor(parentKey: string; parentDepth: int; outRows: var seq[LogicalCallRow]) =
    if parentKey notin groupsByParent:
      return
    for g in groupsByParent[parentKey]:
      if g.id in emittedGroups:
        continue
      emittedGroups.incl g.id
      let gCollapsed = g.id in collapsedGroups
      let headerDepth = parentDepth + 1
      outRows.add LogicalCallRow(
        kind: lcrForkHeader,
        depth: headerDepth,
        forkGroupId: g.id,
        branchLabel: g.label,
        branchCount: g.branches.len,
        concurrencyModel: g.concurrencyModel,
        collapsed: gCollapsed,
        targetStepId: g.forkStepId,
        targetCallKey: g.parentCallKey,
      )
      if not gCollapsed:
        for bi, b in g.branches:
          let bKey = g.id & ":" & $bi
          let bCollapsed = bKey in collapsedBranches
          let branchDepth = headerDepth + 1
          outRows.add LogicalCallRow(
            kind: lcrForkBranch,
            depth: branchDepth,
            forkGroupId: g.id,
            branchIndex: bi,
            branchLabel: b.label,
            branchCount: max(b.callKeyCount, b.callKeys.len),
            concurrencyModel: b.concurrencyModel,
            collapsed: bCollapsed,
            linkId: b.linkId,
            targetStepId: b.entryStepId,
            targetCallKey: b.entryCallKey,
            targetPath: b.entryPath,
            targetLine: b.entryLine,
          )
          if not bCollapsed:
            if b.entryCallKey.len > 0 and b.entryCallKey in posByKey:
              let ep = posByKey[b.entryCallKey]
              let delta = (branchDepth + 1) - lines[ep].depth
              emitSubtree(ep, delta, outRows)
            else:
              for ck in b.callKeys:
                if ck in posByKey and ck notin emittedCalls:
                  let cp = posByKey[ck]
                  let delta = (branchDepth + 1) - lines[cp].depth
                  emitSubtree(cp, delta, outRows)
        outRows.add LogicalCallRow(
          kind: lcrJoinFooter,
          depth: headerDepth,
          forkGroupId: g.id,
          branchLabel: g.label,
          branchCount: g.branches.len,
          concurrencyModel: g.concurrencyModel,
          targetStepId: g.joinStepId,
          targetCallKey: g.joinCallKey,
          targetPath: g.joinPath,
          targetLine: g.joinLine,
        )

  proc emitSubtree(rootPos: int; depthDelta: int; outRows: var seq[LogicalCallRow]) =
    let sub = collectSubtreeIndices(lines, rootPos)
    for idx in sub:
      let line = lines[idx]
      if line.callKey.len > 0 and line.callKey in emittedCalls:
        continue
      if line.callKey.len > 0 and line.callKey in hidden:
        continue
      if line.callKey.len > 0:
        emittedCalls.incl line.callKey
      let logicalDepth = max(0, line.depth + depthDelta)
      outRows.add LogicalCallRow(
        kind: lcrCall,
        line: line,
        depth: logicalDepth,
        targetStepId: int64(line.rrTicks),
        targetCallKey: line.callKey,
        targetPath: line.location.file,
        targetLine: line.location.line,
      )
      # Emit any Fork-Join groups spawned by this call.
      if line.callKey.len > 0:
        emitForkGroupsFor(line.callKey, logicalDepth, outRows)
      # Stitch the linked continuations this call registered.
      if line.callKey.len > 0 and line.callKey in outLinksByKey:
        for link in outLinksByKey[line.callKey]:
          let stitchText =
            if link.label.len > 0: link.label
            else: $link.linkType & " → " &
              (if link.continuationFunction.len > 0: link.continuationFunction
               else: "continuation")
          outRows.add LogicalCallRow(
            kind: lcrAsyncStitch,
            depth: logicalDepth + 1,
            stitchLabel: stitchText,
            linkId: link.id,
            concurrencyModel: link.concurrencyModel,
            targetStepId: link.continuationStep,
            targetCallKey: link.continuationCallKey,
            targetPath: link.continuationPath,
            targetLine: link.continuationLine,
          )
          if link.continuationCallKey in posByKey and
             link.continuationCallKey notin emittedCalls:
            let cp = posByKey[link.continuationCallKey]
            let contDelta = (logicalDepth + 1) - lines[cp].depth
            emitSubtree(cp, contDelta, outRows)

  # Top-level walk: emit the calls that are neither stitched, nor a branch,
  # nor hidden, in recorded order.
  for i, line in lines:
    if line.callKey.len > 0 and line.callKey in emittedCalls:
      continue
    if line.callKey.len > 0 and (line.callKey in stitchedTargets or
        line.callKey in branchCallKeys or line.callKey in hidden):
      continue
    emitSubtree(i, 0, result)

  # Emit any orphaned fork-join groups whose parent wasn't in the loaded section.
  for g in groups:
    if g.id notin emittedGroups:
      let pkey = if g.parentCallKey.len > 0: g.parentCallKey else: lines[0].callKey
      emitForkGroupsFor(pkey, 0, result)

proc outgoingLinksFor*(vm: CalltraceVM; callKey: string): seq[AsyncContinuationLink] =
  ## All async continuation links initiated by `callKey` (outgoing `↗` buttons).
  if vm.isNil or callKey.len == 0:
    return @[]
  for link in vm.store.calltrace.asyncLinks.val:
    if link.registrationCallKey == callKey:
      result.add link

proc incomingLinksFor*(vm: CalltraceVM; callKey: string): seq[AsyncContinuationLink] =
  ## All async continuation links that resumed into `callKey` (incoming `↙` buttons).
  if vm.isNil or callKey.len == 0:
    return @[]
  for link in vm.store.calltrace.asyncLinks.val:
    if link.outcome != aloUnresolved and link.continuationCallKey == callKey:
      result.add link

proc setViewMode*(vm: CalltraceVM; mode: CallTraceViewMode) =
  ## Switch Call Trace between Physical (recorded) and Logical (async-stitched
  ## + fork-join) mode, and remember the choice (`onViewModeChosen`: each
  ## host persists it, so the next session and pane open in it).
  if vm.isNil or vm.viewMode.isNil:
    return
  if vm.actionSink.forwards("calltrace", "setViewMode", %*{"mode": $mode}):
    return
  if vm.viewMode.val == mode:
    return
  vm.viewMode.val = mode
  if not vm.onViewModeChosen.isNil:
    vm.onViewModeChosen(mode)

proc restoreViewMode*(vm: CalltraceVM; mode: CallTraceViewMode) =
  ## Adopt a REMEMBERED mode at open, without reporting it as a new choice.
  if vm.isNil or vm.viewMode.isNil:
    return
  vm.viewMode.val = mode

func parseCallTraceViewMode*(raw: string;
                             fallback = ctmPhysical): CallTraceViewMode =
  ## A remembered or relayed mode (`$CallTraceViewMode`), `fallback` for
  ## anything else.
  case raw.strip().toLowerAscii()
  of "logical": ctmLogical
  of "physical": ctmPhysical
  else: fallback

proc toggleViewMode*(vm: CalltraceVM) =
  ## Toggle between Physical and Logical Call Trace modes. A recording with
  ## no async links has no Logical mode to show (the toggle is hidden), so
  ## the keyboard toggle does nothing there either.
  if vm.isNil or vm.viewMode.isNil:
    return
  if not vm.hasAsyncLinks.val:
    return
  let nextMode =
    if vm.viewMode.val == ctmPhysical: ctmLogical else: ctmPhysical
  vm.setViewMode(nextMode)

proc toggleForkGroup*(vm: CalltraceVM; groupId: string) =
  ## Expand or collapse a `ForkJoinGroup` in Logical Call Trace mode.
  if vm.isNil or groupId.len == 0:
    return
  var s = vm.collapsedForkGroups.val
  if groupId in s: s.excl groupId
  else: s.incl groupId
  vm.collapsedForkGroups.val = s

proc toggleForkBranch*(vm: CalltraceVM; groupId: string; branchIndex: int) =
  ## Expand or collapse one concurrent branch inside a `ForkJoinGroup`.
  if vm.isNil or groupId.len == 0 or branchIndex < 0:
    return
  let key = groupId & ":" & $branchIndex
  var s = vm.collapsedForkBranches.val
  if key in s: s.excl key
  else: s.incl key
  vm.collapsedForkBranches.val = s

proc jumpAcrossAsyncLink*(vm: CalltraceVM; linkId: uint64; reverse = false): bool =
  ## Activate a Call Trace async connector button (`↗` forward to the
  ## continuation, `↙` back to the registration). An unresolved link has no
  ## continuation: the button explains that (`asyncStepNotice`) instead of
  ## moving, and returns `false`, as it does for an unknown link.
  if vm.isNil:
    return false
  for link in vm.store.calltrace.asyncLinks.val:
    if link.id == linkId:
      if link.outcome == aloUnresolved and not reverse:
        vm.store.calltrace.asyncStepNotice.val = AsyncStepNotice(
          kind: asnUnresolved, reverse: false, candidates: @[link],
          reason: "The async continuation was never resumed (cancelled or timed out)")
        return false
      let targetKey =
        if reverse: link.registrationCallKey else: link.continuationCallKey
      if targetKey.len > 0:
        vm.selectCallForMove(targetKey)
      vm.store.requestStepIntoAsync(reverse = reverse, linkId = some(linkId))
      return true
  false

proc activateAsyncConnector*(vm: CalltraceVM; row: CallRow; connector: int): bool =
  ## Activate the `connector`-th (1-based) async connector of `row` — what a
  ## click on a `csAsyncConnector` part does in every medium.
  if vm.isNil or connector < 1 or connector > row.asyncConnectors.len:
    return false
  let c = row.asyncConnectors[connector - 1]
  vm.jumpAcrossAsyncLink(c.linkId, reverse = c.reverse)

proc toggleLogicalRow*(vm: CalltraceVM; row: LogicalCallRow): bool =
  ## Collapse / expand what a Logical row's caret controls: a fork header its
  ## group, a branch its lane. `false` for a row with no caret.
  if vm.isNil:
    return false
  case row.kind
  of lcrForkHeader:
    vm.toggleForkGroup(row.forkGroupId)
    true
  of lcrForkBranch:
    vm.toggleForkBranch(row.forkGroupId, row.branchIndex)
    true
  else:
    false

proc jumpToLogicalRow*(vm: CalltraceVM; row: LogicalCallRow): bool =
  ## Activate a Logical Call Trace row — what a click on it does in every
  ## front-end: a call row jumps to that recorded call, a stitch row follows
  ## its link to the continuation, a branch row goes to the branch's first
  ## step and a join footer to the join; a fork header collapses / expands
  ## its group (its caret is the whole row).
  if vm.isNil:
    return false
  case row.kind
  of lcrCall:
    if row.line.callKey.len > 0:
      vm.selectCallForMove(row.line.callKey)
    vm.store.requestHistoricalNavigation("ct/calltrace-jump",
      calltraceJumpArgs(row.line.location, row.line.rrTicks, row.line.codeGeneration))
    true
  of lcrAsyncStitch:
    vm.jumpAcrossAsyncLink(row.linkId, reverse = false)
  of lcrForkHeader:
    vm.toggleForkGroup(row.forkGroupId)
    true
  of lcrForkBranch, lcrJoinFooter:
    if row.targetCallKey.len > 0:
      vm.selectCallForMove(row.targetCallKey)
    if row.targetStepId >= 0:
      let loc = Location(file: row.targetPath, line: row.targetLine)
      vm.store.requestHistoricalNavigation("ct/calltrace-jump",
        calltraceJumpArgs(loc, uint64(row.targetStepId), 0))
      return true
    false

func logicalRowCaret*(row: LogicalCallRow): string =
  ## The caret a fork header or branch row starts with (`▾` open, `▸`
  ## collapsed), "" for other rows.
  case row.kind
  of lcrForkHeader, lcrForkBranch: (if row.collapsed: "▸" else: "▾")
  else: ""

func logicalRowText*(row: LogicalCallRow): string =
  ## A Logical row as text, after its indent — what the terminal draws and
  ## the GPUI and DOM views label the row with. Starts with the caret
  ## (`logicalRowCaret`) when the row has one.
  case row.kind
  of lcrCall:
    (if row.line.displayName.len > 0: row.line.displayName else: row.line.name) &
      " #" & $row.line.index
  of lcrAsyncStitch:
    "⇣ " & (if row.stitchLabel.len > 0: row.stitchLabel else: "async continuation")
  of lcrForkHeader:
    logicalRowCaret(row) & " ⑂ " &
      (if row.branchLabel.len > 0: row.branchLabel else: "Parallel Fork") &
      " (" & $row.branchCount & " branches) [" &
      concurrencyModelBadge(row.concurrencyModel) & "]"
  of lcrForkBranch:
    logicalRowCaret(row) & " ├ " &
      (if row.branchLabel.len > 0: row.branchLabel
       else: "branch " & $(row.branchIndex + 1)) &
      " [" & concurrencyModelBadge(row.concurrencyModel) & "]"
  of lcrJoinFooter:
    "⑃ Join · rendezvous"

func logicalRowOfCall*(rows: openArray[LogicalCallRow]; callKey: string): int =
  ## The Logical row that shows call `callKey`, -1 when none does.
  if callKey.len == 0:
    return -1
  for i, r in rows:
    if r.kind == lcrCall and r.line.callKey == callKey:
      return i
  -1

func logicalWindowStart*(rowCount, current, visibleRows: int): int =
  ## The first Logical row a pane of `visibleRows` draws: 0, or — when the
  ## debugger's call (`current`, -1 for none) is below the first screen —
  ## the row that puts it mid-pane. The terminal's and GPUI's paint and hit
  ## test both read it, so a click lands on the row drawn under it.
  if rowCount <= 0 or visibleRows <= 0:
    return 0
  var top = 0
  if current >= visibleRows:
    top = current - visibleRows div 2
  clamp(top, 0, max(0, rowCount - visibleRows))

proc currentLogicalRow*(vm: CalltraceVM): int =
  ## The Logical row of the call the debugger is in (the engine's
  ## `currentLineIndex`), -1 when it is not shown.
  if vm.isNil:
    return -1
  let at = vm.store.calltrace.currentLineIndex.val -
           vm.store.calltrace.startLineIndex.val
  let lines = vm.store.calltrace.lines.val
  if at < 0 or at >= lines.len.int64:
    return -1
  logicalRowOfCall(vm.logicalRows.val, lines[at.int].callKey)

proc asyncNoticeText*(vm: CalltraceVM): string =
  ## The one-line explanation of the last Step Into Async / connector that
  ## did not move (`asyncStepNoticeText`), "" when there is none — the pane
  ## header shows it in every front-end.
  if vm.isNil:
    return ""
  asyncStepNoticeText(vm.store.calltrace.asyncStepNotice.val)

proc callRows*(vm: CalltraceVM): seq[CallRow] =
  ## The visible rows as `CallRow`s, with their arguments, return values,
  ## async connector metadata, and selection.
  let args = vm.store.calltrace.args.val
  let selected = vm.selectedEntry.val
  let asyncLinks = vm.store.calltrace.asyncLinks.val
  for line in vm.visibleLines.val:
    let a = if line.callKey.len > 0 and line.callKey in args:
              args[line.callKey]
            else: @[]
    result.add callRowOf(line, a, selected, asyncLinks = asyncLinks)

proc rowAddress*(vm: CalltraceVM; row: int): RowAddress =
  ## The logical address of the call-trace row at position `row` of the
  ## section the store holds (the row the view draws in that slot): which call
  ## of the recording it is, in the recording's coordinates, with no URL
  ## (Shared-DOM-Front-Ends D10, `store/row_address`). A host with a URL
  ## scheme builds the row's link from it. `rakNone` past the held rows.
  ##
  ## By position and not by `CallLine.index`, because the position is what
  ## identifies a drawn row; `callPath` is counted over the held rows up to it.
  let held = vm.store.calltrace.lines.val
  if row < 0 or row >= held.len:
    return RowAddress()
  frameAddress(held[row], callPathsOf(held.toOpenArray(0, row))[row])

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createCalltraceVM*(store: ReplayDataStore;
                        collabCore: CollaborativeSessionCore = nil;
                        runtimeRole = vrrStandalone): CalltraceVM =
  ## Create a CalltraceVM inside a reactive root owned by `withViewModel`.
  ## The reactive root is disposed via `vm.dispose()`.
  ##
  ## Sets up:
  ## 1. Mutable signals with sensible defaults
  ## 2. Derived memos for visibleLines, hasMore*, highlightedMatches, isLoading
  ## 3. An auto-load effect that requests calltrace data when scroll/viewport changes
  when defined(js):
    vmDebug "[PIPELINE] createCalltraceVM: using store id=" & $store.storeId
  withViewModel proc(dispose: proc()): CalltraceVM =
    let wrappedDispose = proc() =
      when defined(js):
        # Legitimate, hence DEBUG.  This is the dispose path itself:
        # it runs on session teardown and whenever a stub-backed VM is
        # replaced by a real-backend one during `configureSessionMiddleware`.
        # Both are ordinary lifecycle events.  The shouting was a leftover
        # from debugging an unexpected early disposal; the fact that
        # disposal happened is worth tracing, but it is not an error.
        vmDebug "[PIPELINE] CalltraceVM disposed (session teardown or " &
          "stub-to-real-backend VM replacement)"
      dispose()

    let viewport = createSignal(Viewport())
    let scrollPosition = createSignal(0'i64)
    let viewportHeight = createSignal(0)
    let viewportDepth = createSignal(DEFAULT_VIEWPORT_DEPTH)
    let viewportGate = newViewportGate(
      proc(): ViewportScheduler = store.viewportScheduler,
      proc(v: Viewport) =
        batch(proc() =
          viewport.val = v
          scrollPosition.val = max(0, v.firstRow).int64
          viewportHeight.val = max(0, v.rows)
          viewportDepth.val =
            if v.cols > 0: v.cols else: DEFAULT_VIEWPORT_DEPTH))
    let selectedEntry = createSignal(none(int64))
    let selectedCallKey = createSignal("")
    let expandedNodes = createSignal(initHashSet[int64]())
    let searchQuery = createSignal("")
    let rawIgnorePatterns = createSignal("")

    # Derived: extract the slice of lines that falls within the viewport.
    # The store holds a window of lines starting at `startLineIndex`.
    # We compute which of those fall within [scrollPosition, scrollPosition + viewportHeight).
    let visibleLines = createMemo[seq[CallLine]] proc(): seq[CallLine] =
      let lines = store.calltrace.lines.val
      let storeStart = store.calltrace.startLineIndex.val
      let scrollPos = scrollPosition.val
      let vpHeight = viewportHeight.val

      when defined(js):
        vmDebug "[PIPELINE] visibleLines memo: storeId=" &
          $store.storeId & " lines.len=" & $lines.len & " storeStart=" &
          $storeStart & " scrollPos=" & $scrollPos & " vpHeight=" &
          $vpHeight

      if lines.len == 0:
        when defined(js):
          vmDebug "[PIPELINE] visibleLines memo: returning empty (no lines in store)"
        return newSeq[CallLine]()

      # When viewport height is not yet known (e.g. before the resize
      # observer fires), show all available lines so the calltrace is
      # visible immediately. Playwright tests query `.calltrace-call-line`
      # right after the data arrives, so returning empty here would cause
      # test timeouts.
      let effectiveHeight = if vpHeight <= 0: lines.len else: vpHeight

      # Calculate which portion of the store's lines falls within the viewport.
      # The store holds lines [storeStart .. storeStart + lines.len - 1].
      # The viewport wants lines [scrollPos .. scrollPos + effectiveHeight - 1].
      let viewStart = max(scrollPos, storeStart)
      let viewEnd = min(scrollPos + effectiveHeight.int64 - 1,
                        storeStart + lines.len.int64 - 1)

      if viewStart > viewEnd:
        return newSeq[CallLine]()

      let sliceStart = (viewStart - storeStart).int
      let sliceEnd = (viewEnd - storeStart).int
      result = newSeq[CallLine]()
      for index in sliceStart .. sliceEnd:
        result.add(lines[index])
      when defined(js):
        vmDebug "[PIPELINE] visibleLines memo: returning " &
          $result.len & " lines (slice " & $sliceStart & ".." &
          $sliceEnd & ")"

    # Derived: whether there are entries above the current viewport.
    let hasMoreAbove = createMemo[bool] proc(): bool =
      scrollPosition.val > 0

    # Derived: whether there are entries below the current viewport.
    let hasMoreBelow = createMemo[bool] proc(): bool =
      let total = store.calltrace.totalCallsCount.val
      if total == 0:
        return false
      let scrollPos = scrollPosition.val
      let vpHeight = viewportHeight.val
      (scrollPos + vpHeight.int64) < total.int64

    # Derived: indices of lines whose name contains the search query.
    let highlightedMatches = createMemo[seq[int64]] proc(): seq[int64] =
      let query = searchQuery.val
      if query.len == 0:
        return newSeq[int64]()
      let lines = store.calltrace.lines.val
      let storeStart = store.calltrace.startLineIndex.val
      let lowerQuery = query.toLowerAscii()
      result = newSeq[int64]()
      for i, line in lines:
        if lowerQuery in line.name.toLowerAscii():
          result.add(storeStart + i.int64)

    # Derived: loading indicator.
    let isLoading = createMemo[bool] proc(): bool =
      store.calltrace.loadingState.val == lsLoading

    let backendSearchResults = createSignal(newSeq[CalltraceSearchResult]())
    let revealScroll = createSignal(RevealScroll())

    # Default 24.0 matches the legacy CALL_HEIGHT_PX constant; updated by the
    # view once rows have rendered so the virtual-scroll math uses the actual
    # em/rem-derived pixel height rather than the compile-time approximation.
    let rowHeightPx = createSignal(24.0)
    let fallbackStack = createSignal(newSeq[string]())
    let processEntries = createSignal(newSeq[CalltraceProcessEntry]())
    let activeProcessRecordingId = createSignal("")
    let processPickerOpen = createSignal(false)
    let viewMode = createSignal(ctmPhysical)
    let collapsedForkGroups = createSignal(initHashSet[string]())
    let collapsedForkBranches = createSignal(initHashSet[string]())

    let hasAsyncLinks = createMemo[bool] proc(): bool =
      store.calltrace.asyncLinks.val.len > 0 or
        store.calltrace.forkJoinGroups.val.len > 0

    let showsLogical = createMemo[bool] proc(): bool =
      viewMode.val == ctmLogical and hasAsyncLinks.val

    let isInAsyncContext = createMemo[bool] proc(): bool =
      let key = selectedCallKey.val
      if key.len == 0:
        return false
      for l in store.calltrace.asyncLinks.val:
        if l.registrationCallKey == key or l.continuationCallKey == key:
          return true
      for g in store.calltrace.forkJoinGroups.val:
        if g.parentCallKey == key or g.joinCallKey == key:
          return true
        for b in g.branches:
          if b.entryCallKey == key or key in b.callKeys:
            return true
      false

    let logicalRows = createMemo[seq[LogicalCallRow]] proc(): seq[LogicalCallRow] =
      reconstructLogicalCallTrace(
        store.calltrace.lines.val,
        store.calltrace.asyncLinks.val,
        store.calltrace.forkJoinGroups.val,
        collapsedForkGroups.val,
        collapsedForkBranches.val,
      )

    # Derived: the §14 degraded state this pane renders.
    let degradedState = createMemo[PaneDegradation] proc(): PaneDegradation =
      resolveDegradation(store.degradedSnapshot(), CalltracePaneDegradations)

    let vm = CalltraceVM(
      store: store,
      collabCore: collabCore,
      runtimeRole: runtimeRole,
      viewport: viewport,
      viewportGate: viewportGate,
      scrollPosition: scrollPosition,
      viewportHeight: viewportHeight,
      viewportDepth: viewportDepth,
      selectedEntry: selectedEntry,
      selectedCallKey: selectedCallKey,
      expandedNodes: expandedNodes,
      searchQuery: searchQuery,
      rawIgnorePatterns: rawIgnorePatterns,
      backendSearchResults: backendSearchResults,
      revealScroll: revealScroll,
      backendSearchTotal: createSignal(0),
      rowHeightPx: rowHeightPx,
      fallbackStack: fallbackStack,
      processEntries: processEntries,
      activeProcessRecordingId: activeProcessRecordingId,
      processPickerOpen: processPickerOpen,
      viewMode: viewMode,
      collapsedForkGroups: collapsedForkGroups,
      collapsedForkBranches: collapsedForkBranches,
      hasAsyncLinks: hasAsyncLinks,
      showsLogical: showsLogical,
      isInAsyncContext: isInAsyncContext,
      logicalRows: logicalRows,
      visibleLines: visibleLines,
      hasMoreAbove: hasMoreAbove,
      hasMoreBelow: hasMoreBelow,
      highlightedMatches: highlightedMatches,
      isLoading: isLoading,
      degradedState: degradedState,
      disposeProc: wrappedDispose,
    )

    # Selection follow effect: whenever a section loads (a collapse, an
    # expansion, a scroll, a filter change, a move), put the selection back
    # on the call it follows, or retire it when the section does not hold
    # that call (`followSelectedCall`).
    createEffect proc() =
      discard store.calltrace.lines.val
      discard selectedCallKey.val
      untrack(proc() = vm.followSelectedCall())

    # Auto-load effect: whenever the viewport, the filter or the debugger's
    # position changes, ask for the window the viewport shows
    # (Viewport-Driven-Loading V2). A move (step/jump) re-asks, as the
    # desktop's `loadLines` in `onCompleteMove` did. An UNMEASURED pane asks
    # nothing: the rows of a pane nobody has sized are not this ViewModel's
    # to guess, and a headless consumer that never renders must not
    # over-fetch. There is no whole-trace load either: the views render the
    # held window inside a scroll area sized from the trace's total.
    createEffect proc() =
      let v = viewport.val
      let dbg = store.debugger.val
      let patterns = rawIgnorePatterns.val
      when defined(js):
        vmDebug "[PIPELINE] CalltraceVM.autoLoad: storeId=" &
          $store.storeId & " rrTicks=" & $dbg.rrTicks & " rows=" &
          $v.rows & " firstRow=" & $v.firstRow & " cols=" & $v.cols &
          " patterns=" & patterns
      # No rrTicks guard — DB-based traces always have rrTicks=0.
      # RequestTracker deduplicates redundant backend requests.
      if not mayIssueBackendCommands(runtimeRole):
        return
      untrack(proc() = vm.requestWindow())

    # Async links (`ct/async-links`): asked once the engine has reported a
    # position — the moment a recording is open and answering — and again
    # for a new session or a live recording's moved head
    # (`ReplayDataStore.ensureAsyncLinks` decides). This is the one place
    # every front-end gets them: the Desktop/Web view, GPUI and the terminal
    # all build this ViewModel through `initializePanelViewModels`, so the
    # connectors, the Physical/Logical toggle and the fork-join view appear
    # without any host-specific call.
    createEffect proc() =
      let reported = store.positionReported.val
      discard store.sessionGeneration.val
      discard store.session.val
      if not reported or not mayIssueBackendCommands(runtimeRole):
        return
      untrack(proc() = store.ensureAsyncLinks())

    # Following the debugger's call (`followsDebuggerCall`): after each move,
    # once a section answered for the new stop names the line of the call
    # the debugger is in (the engine's `currentCallLineIndex`), the selection
    # follows that call by its key — what the desktop's
    # `CalltraceComponent.onCompleteMove` did with the move's location key.
    # Once per stop, so a row the reader selects afterwards stays selected.
    #
    # A CALL OUTSIDE THE HELD SECTION IS REVEALED FIRST. A jump can land in a
    # call thousands of lines past the rows the pane holds (a Starknet
    # transaction's failed call, 15,904 steps in), and Call-Trace-Pane.md
    # § Smart Collapsing has the pane show the new current call after a jump.
    # Returning here left the old section, and the old mark, on screen for
    # good: nothing else moves the viewport. So the pane scrolls to the
    # engine's `currentCallLineIndex`, once per stop; the auto-load effect asks
    # for the section around it, and when that answer holds the line this
    # effect runs again and selects it.
    #
    # ONLY AN ANSWER FOR THIS STOP IS FOLLOWED. A move changes the debugger
    # before the section re-asked for it arrives, and in between the store
    # still holds the previous stop's `currentLineIndex`; following that
    # marked the PREVIOUS call and then ignored the right answer as "this
    # stop is already followed" (an Event Log jump to a failed call left the
    # landing's frame marked). `answeredStop` says which stop the held
    # section answered.
    var followedStop = ""
    var revealedStop = ""
    createEffect proc() =
      let lines = store.calltrace.lines.val
      let start = store.calltrace.startLineIndex.val
      let current = store.calltrace.currentLineIndex.val
      let answered = store.calltrace.answeredStop.val
      let stop = stopIdentityOf(store.debugger.val)
      # Measurement must retry a pending reveal even if no new answer arrives.
      let viewportRows = viewport.val.rows
      untrack(proc() =
        if not vm.followsDebuggerCall or stop == followedStop or current < 0:
          return
        if answered != stop:
          return
        # A ROW SELECTED FOR THIS MOVE stays selected (`selectCallForMove`):
        # the stop it was chosen at is the one before the move, so the first
        # stop after it is the move's, and following it would mark the
        # innermost frame at the clicked call's step instead.
        if vm.selectedForMove.len > 0:
          if stop == vm.selectedForMove:
            return
          vm.selectedForMove = ""
          followedStop = stop
          return
        let at = current - start
        if at < 0 or at >= lines.len.int64:
          # A bootstrap answer can name the current call before a view exists.
          # Wait for its real height rather than centring with an invented row.
          if viewportRows <= 0:
            return
          if revealedStop != stop:
            revealedStop = stop
            vm.revealRow(current)
          return
        followedStop = stop
        vm.selectCall(lines[at.int].callKey))

    # Search-result reveal (codetracer#860): each change to the section held,
    # to where the engine says the current call is, or to the debugger's
    # position takes a pending reveal one step further (`advanceReveal`).
    # Inert unless `jumpToSearchResult` started one.
    createEffect proc() =
      let lines = store.calltrace.lines.val
      let start = store.calltrace.startLineIndex.val
      let current = store.calltrace.currentLineIndex.val
      let ticks = store.debugger.val.rrTicks
      untrack(proc() = vm.advanceReveal(lines, start, current, ticks))

    vm

# ---------------------------------------------------------------------------
# Call Trace Header Process Picker helpers & actions
# ---------------------------------------------------------------------------

func inferProcessLanguage*(role, displayName: string): string =
  ## Best-effort language pill label inferred from process role / trace name.
  let combined = (role & " " & displayName).toLowerAscii()
  if "nimbus" in combined or ".nim" in combined: "Nim"
  elif "prysm" in combined or "geth" in combined or ".go" in combined: "Go"
  elif "lighthouse" in combined or "reth" in combined or "rust" in combined or ".rs" in combined: "Rust"
  elif "lodestar" in combined or "typescript" in combined or ".ts" in combined: "TS"
  elif "frontend-js" in combined or "javascript" in combined or "node" in combined or ".js" in combined: "JS"
  elif "wasm" in combined: "WASM"
  elif "evm" in combined or "on-chain" in combined or "solidity" in combined: "EVM"
  elif "python" in combined or ".py" in combined: "Python"
  elif "ruby" in combined or ".rb" in combined: "Ruby"
  elif "noir" in combined: "Noir"
  else: ""

func processDisplayLabel*(entry: CalltraceProcessEntry): string =
  ## Primary label for a process in the Call Trace Process Picker.
  if entry.role.len > 0: entry.role
  elif entry.displayName.len > 0: entry.displayName
  else: entry.recordingId

func processPillLabel*(entry: CalltraceProcessEntry): string =
  ## Secondary role/language pill shown beside the process name.
  if entry.language.len > 0:
    return entry.language
  let inferred = inferProcessLanguage(entry.role, entry.displayName)
  if inferred.len > 0:
    return inferred
  if entry.role.len > 0 and entry.displayName.len > 0 and entry.role != entry.displayName:
    return entry.displayName
  ""

func processLanguageToneClass*(pill: string): string =
  case pill.toLowerAscii()
  of "nim": "ct-proc-lang-nim"
  of "go", "golang": "ct-proc-lang-go"
  of "rust": "ct-proc-lang-rust"
  of "ts", "typescript", "js", "javascript": "ct-proc-lang-ts"
  of "python": "ct-proc-lang-py"
  of "wasm", "evm", "noir": "ct-proc-lang-vm"
  else: "ct-proc-lang-default"

func processThreadCountLabel*(threadCount: int): string =
  if threadCount == 1: "1 thread" else: $max(1, threadCount) & " threads"

proc activeProcessEntry*(vm: CalltraceVM): Option[CalltraceProcessEntry] =
  if vm.isNil or vm.processEntries.isNil:
    return none(CalltraceProcessEntry)
  let entries = vm.processEntries.val
  if entries.len == 0:
    return none(CalltraceProcessEntry)
  let activeId =
    if vm.activeProcessRecordingId.isNil: ""
    else: vm.activeProcessRecordingId.val
  for entry in entries:
    if entry.recordingId == activeId:
      return some(entry)
  some(entries[0])

proc setProcessList*(vm: CalltraceVM; entries: openArray[CalltraceProcessEntry];
                     activeId: string = "") =
  if vm.isNil or vm.processEntries.isNil:
    return
  var normalized = newSeq[CalltraceProcessEntry](entries.len)
  for i, e in entries:
    var item = e
    if item.language.len == 0:
      item.language = inferProcessLanguage(item.role, item.displayName)
    normalized[i] = item
  vm.processEntries.val = normalized
  if activeId.len > 0:
    vm.activeProcessRecordingId.val = activeId
  elif vm.activeProcessRecordingId.val.len == 0 and normalized.len > 0:
    vm.activeProcessRecordingId.val = normalized[0].recordingId
  if normalized.len <= 1 and not vm.processPickerOpen.isNil:
    vm.processPickerOpen.val = false

proc setActiveProcess*(vm: CalltraceVM; recordingId: string) =
  if vm.isNil or vm.activeProcessRecordingId.isNil or recordingId.len == 0:
    return
  vm.activeProcessRecordingId.val = recordingId

proc toggleProcessPicker*(vm: CalltraceVM) =
  if vm.isNil or vm.processPickerOpen.isNil:
    return
  if vm.processEntries.val.len <= 1:
    vm.processPickerOpen.val = false
    return
  vm.processPickerOpen.val = not vm.processPickerOpen.val

proc closeProcessPicker*(vm: CalltraceVM) =
  if not vm.isNil and not vm.processPickerOpen.isNil and vm.processPickerOpen.val:
    vm.processPickerOpen.val = false

proc selectProcess*(vm: CalltraceVM; recordingId: string) =
  ## Select a process from the Call Trace Process Picker dropdown.
  if vm.isNil or recordingId.len == 0:
    return
  vm.closeProcessPicker()
  if not vm.activeProcessRecordingId.isNil and
     vm.activeProcessRecordingId.val == recordingId:
    return
  if not vm.onSwitchProcessProc.isNil:
    vm.onSwitchProcessProc(recordingId)
  elif not vm.activeProcessRecordingId.isNil:
    vm.activeProcessRecordingId.val = recordingId
