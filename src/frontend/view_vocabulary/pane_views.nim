## frontend/view_vocabulary/pane_views.nim — PLAT-21 deliverable 1. **The
## debugger panes, written ONCE in PLAT-3's vocabulary.**
##
## PLAT-21: *"Each pane's view written once in PLAT-3's vocabulary, with the
## GPUI mapping alongside the existing terminal and web mappings"*, and
## *"the debugger panes — source, state, call trace, event log, tracepoints —
## rendered by GPUI from the same ViewModels the other two front-ends use"*.
##
## So this module takes the product's OWN ViewModels and answers `ViewNode`
## trees. It imports no renderer, contains no tag, no cell, no pixel and no
## `when defined(js)`: the three bindings in this directory are what turn what
## it returns into a terminal widget, a DOM element or an isonim-gpui element.
##
## ## WHY IT IS HERE AND NOT IN `src/common/view_vocabulary/`
##
## Because it reads ViewModels, and `src/common/view_vocabulary.nim`'s header
## states the property that makes the vocabulary useful: the package is pure and
## compilable where no front-end is checked out. A pane view is the first thing
## in this campaign that is both medium-independent AND product-specific, and
## `src/frontend/view_vocabulary/` — which already holds the two bindings — is
## where that belongs.
##
## ## THE SOURCE PANE IS A NATIVE VIEW, AND THAT IS NOT A GAP
##
## PLAT-3's admission test REFUSED `Editor`, a scrubber and
## `Frame viewer`, and recorded why in `admission.Rejections`: they pass the
## "both front-ends have one" half and fail the "can be specified without
## reference to a medium" half. PLAT-22 says the same thing from the other end —
## *"the editor is deliberately not a PLAT-3 vocabulary entry: it is a native
## view, the sanctioned escape, for the same reason the terminal's is"*.
##
## So `sourcePaneView` answers `vocabulary.nativeEscape`, which is PLAT-9's
## sanctioned form and which `portability.checkPortable` REFUSES — on purpose.
## The four expressible panes are portable and asserted to be; the source pane
## is declared per medium and asserted to be refused. A milestone that quietly
## rendered the source pane as a `Markdown` or a `List` of lines would be
## claiming the vocabulary covers an editor, which is the lowest-common-
## denominator drift PLAT-3's risk note exists against.
##
## ## WHAT EACH PANE IS, AND THE ONE THING THE VOCABULARY CANNOT SAY
##
##   state        `Tabs` over §3.3.4's three roots, plus a `Tree` of variables.
##   call trace   a `List`, one option per visible call line.
##   event log    a `Table`, one row per recorded event.
##   tracepoints  a `List`, one option per point.
##   source       a native view (above).
##
## **A VARIABLES PANE IS A TREE WITH COLUMNS AND THE VOCABULARY HAS NO SUCH
## ENTRY.** `Tree` carries one `label` per node; `Table` carries `columns` and
## `rows` and no hierarchy. Every one of the three front-ends draws the state
## panel as name / type / value columns under an expandable hierarchy, so the
## rendering here folds the value into the label — `name = value`. That is
## recorded as an OBSERVATION and NOT filed as a GPUI gap, because it is not one:
## the terminal and the web are equally short of it, so it is not evidence that
## the vocabulary encoded one front-end, which is the question PLAT-21 exists to
## answer. It is evidence that sixteen entries do not cover a debugger, which is
## a different (and older) statement, and `admission.nim` is where a seventeenth
## entry would have to earn its place.
##
## ## VALUES GO THROUGH PLAT-2'S PIPELINE, AT A BUDGET THE CALLER DECLARES
##
## PLAT-21 deliverable 2: *"Values rendered through PLAT-2's pipeline, with the
## GPUI surface declaring its own budget rather than truncating"*. Every
## variable's rendering below is `presentText(v.presented, budget)` — the
## presenter, at the budget the front-end passed — and there is no `[0 ..< n]`,
## no `&"…"` and no width in this file. `surfaces.GpuiPanelBudget` is what the
## GPUI front-end passes; `TuiTreeBudget` and `StatePanelBudget` are what the
## other two pass; and the cross-renderer suite drives all three at ONE budget
## to assert PLAT-2's purity requirement and at their OWN budgets to assert they
## are different.

import std/[options, sets, strutils]

import isonim/core/signals
import isonim/core/computation
import isonim/viewmodel as isonim_viewmodel

import store/types as store_types
import viewmodels/state_vm
import viewmodels/calltrace_vm
import viewmodels/event_log_vm
import viewmodels/point_list_vm
# PLAT-41 — the five newly expressed panes' ViewModels.
import viewmodels/debug_controls_vm
import viewmodels/flow_vm
import viewmodels/search_results_vm
import viewmodels/scratchpad_vm
import viewmodels/shell_vm
import viewmodels/filesystem_vm
import viewmodels/vcs_vm
# PLAT-52 — the Terminal Output pane's ViewModel.
import viewmodels/terminal_output_vm
import viewmodels/test_results_vm
# PLAT-54 — the Agent Activity pane's ViewModel and its shared feed.
import viewmodels/agent_activity_vm
import viewmodels/request_panel_vm   # PLAT-58: the Requests pane
import viewmodels/constraints_vm   # PLAT-62: the Constraints pane
import viewmodels/agent_activity_feed
# PLAT-55 — the Problems pane's ViewModel.
import viewmodels/errors_vm
# PLAT-56 — the Build Output pane's ViewModel.
import viewmodels/build_vm
# PLAT-60 — the Low Level Code pane's ViewModel.
import viewmodels/low_level_code_vm
import viewmodels/macro_expansion_vm   # §E15: the Macro Expansion pane
import viewmodels/verification_vm   # PLAT-63: the Verification pane
import viewmodels/visual_replay_panes_vm   # PLAT-59: the Visual Replay panes
import viewmodels/ci_panel_vm   # CTFEAT-M4: CodeTracer CI narrow sidebar pane
import viewmodels/sequence_diagram_vm   # the multi-process Sequence Diagram pane

import ct_docking_layout/layout_model
import headless_app/codetracer_panes

import ../../common/view_vocabulary
import ../../common/value_presentation

type
  PaneView* = object
    ## One pane, as the vocabulary expresses it.
    ##
    ## `entries` and `report` are part of the VALUE rather than things a caller
    ## re-derives, for the reason `mappings.absentEntries` gives: three places
    ## saying "the state pane is a Tabs and a Tree" is where the fourth one
    ## drifts (Verification-Harness-Traps §14).
    pane*: PaneKind
    root*: ViewNode
    entries*: set[ViewKind]
      ## Every vocabulary entry this pane's tree uses, READ OUT OF the tree.
    report*: string
      ## Non-empty when the pane is rendering a REPORT rather than data — a
      ## session that has not launched, a pane whose producer has nothing.
      ## PLAT-9's rule: never a blank region.
    native*: string
      ## Non-empty when this pane is a native view rather than a vocabulary
      ## tree. Carries the medium it was declared for.

const
  PaneVocabularyPanes*: set[PaneKind] = {paneState, paneCalltrace,
                                         paneEventLog, panePointList,
                                         # PLAT-41 adds five.
                                         paneDebugControls, paneFlow,
                                         paneSearch, paneScratchpad, paneShell,
                                         # PLAT-41's measured correction: the
                                         # replay file tree is the recording's
                                         # sources, as the desktop draws it.
                                         paneFileTree,
                                         # PLAT-47 deliverable 4: the VCS pane,
                                         # from the desktop's own `VCSVM`.
                                         paneVcs,
                                         # PLAT-52: the recorded program's
                                         # terminal output (its lines, or its
                                         # screen), from `TerminalOutputVM`.
                                         paneTerminalOutput,
                                         # PLAT-53: the project's tests and
                                         # the last run, from the window's
                                         # `TestResultsVM`.
                                         paneTestResults,
                                         # PLAT-54: the agent session's own
                                         # content, from the desktop's
                                         # `AgentActivityVM`.
                                         paneAgentActivity,
                                         # PLAT-55: a build's diagnostics,
                                         # from the window's `ErrorsVM`.
                                         paneProblems,
                                         # PLAT-56: a build's output, verdict
                                         # and history, from the window's
                                         # `BuildVM`.
                                         paneBuildOutput,
                                         # PLAT-58: the recording's request
                                         # spans, from the session's
                                         # `RequestPanelVM`.
                                         paneRequests,
                                         # PLAT-60: the function the debugger
                                         # is in as instructions under their
                                         # source lines, from the session's
                                         # `LowLevelCodeVM`.
                                         paneLowLevelCode,
                                         # PLAT-63: a Verno run's findings
                                         # by kind, from the window's
                                         # `VerificationVM`.
                                         paneVerification,
                                         # PLAT-62: the project's circuit,
                                         # from the window's `ConstraintsVM`.
                                         paneConstraints,
                                         # PLAT-59: the Visual Replay panes,
                                         # from the session's
                                         # `VisualReplayPanesVM`.
                                         paneVideoPlayer, panePixelHistory,
                                         paneShaderDebug,
                                         # Editor-Hosted-Front-Ends §E15: the
                                         # open macro expansions, from the
                                         # session's `MacroExpansionVM`.
                                         paneMacroExpansion,
                                         # CTFEAT-M4 (`CIP-AREQ2`, `CIP-AREQ3`):
                                         # CodeTracer CI narrow sidebar panel.
                                         paneCi,
                                         # The multi-process Sequence
                                         # Diagram, from the session's
                                         # `SequenceDiagramVM`.
                                         paneSequenceDiagram}
    ## The panes expressed in the vocabulary. A CLOSED SET a test asserts, not
    ## a list a reader infers from which procs exist.

  PaneNativePanes*: set[PaneKind] = {paneEditor}
    ## The panes that are native views. See the header: this is PLAT-3's
    ## admission decision applied, not a shortcut. The member is refused BY
    ## NAME in `admission.Rejections` ("Editor"), so this set is that table's
    ## consequence rather than a preference. (PLAT-41 added `paneTimeline` as
    ## the second; PLAT-51 removed the Timeline panel from every product, and
    ## the scrubbers that remain — Visual Replay's, the terminal screen's —
    ## are parts of their panes, not panes.)

  PaneAcceptedExceptions*: set[PaneKind] = {}
                                            # PLAT-45 — the desktop's panes
                                            # were here until each was drawn
                                            # (PLAT-47 `paneVcs`, PLAT-52
                                            # `paneTerminalOutput`, PLAT-53
                                            # `paneTestResults`, PLAT-54
                                            # `paneAgentActivity`, PLAT-56
                                            # `paneBuildOutput`, PLAT-62
                                            # `paneConstraints`).
                                            # PLAT-48 — the desktop's footer
                                            # panels the shared default docks
                                            # were here until PLAT-55 drew
                                            # `paneProblems` and PLAT-58
                                            # `paneRequests`.
    ## **Panes this front-end deliberately does not draw, with the reason
    ## recorded at the dispatch arm.**
    ##
    ## A set rather than a comment so the claim is ASSERTABLE: PLAT-23 warns
    ## that an accepted exception *"must not become a way to close the gate
    ## without drawing anything"*, and the guard against that is a member here
    ## having to be justified out loud and counted against `PaneKind`, not a
    ## reader trusting that somebody thought about it.
    ##
    ## (`paneBuildOutput` was here until PLAT-56: an edit-mode pane whose
    ## subject is the working tree; it is drawn now from the WINDOW's
    ## `BuildVM`, attached by the front-end as Problems' is.) The one PLAT-45
    ## added that remains, `paneConstraints` (it added five; PLAT-47, -52,
    ## -53 and -54 drew the VCS, Terminal Output, Test Results and Agent
    ## Activity panes), and PLAT-48's footer panel that remains (PLAT-58 drew
    ## the REQUESTS one; PROBLEMS is left) is the desktop's own pane — placed
    ## by the shared
    ## default in every front-end so every product opens with the same panes —
    ## whose ViewModels the headless replay session does not own. See the two
    ## dispatch arms.

  PaneAccountedFor*: set[PaneKind] =
    PaneVocabularyPanes + PaneNativePanes + PaneAcceptedExceptions
    ## **The identity PLAT-41 owes: every pane is in exactly one of the three.**
    ##
    ## Asserted in both directions against `PaneKind` — that this covers the
    ## enum, and that the three sets are pairwise disjoint. A pane in two of
    ## them would mean two answers to one question, and a pane in none would be
    ## the silent omission the accepted-exception rule exists to prevent.

  MaxTreeRows* = 200
    ## How many variables the state pane's tree offers at once.
    ##
    ## NOT a truncation of a VALUE — that is the budget's job and PLAT-2's
    ## boundary gate forbids doing it here. This is the number of ROWS, which
    ## is the pane's own paging question, and it is the same order as
    ## `StatePanelBudget.members` (200) so the two bounds cannot disagree by
    ## an order of magnitude without somebody noticing.

func entriesOf*(root: ViewNode): set[ViewKind] =
  ## Every entry a tree uses. One function, so `PaneView.entries` and any
  ## assertion over it ask the same question.
  for n in walk(root):
    result.incl n.kind

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

const VariableLabelSeparator* = ": "
  ## **The vocabulary's spelling of "this name has this value"**, named once so
  ## every medium draws the same row. It was ` = ` until PLAT-40, while the
  ## desktop's state pane draws `name:value` — so PLAT-39's screen reader,
  ## whose published row grammar splits on the first colon, read the desktop's
  ## state pane and found NO row it could parse in the native window's (its
  ## filed GAP 1). The desktop's shape is the one adopted: it is the shape a
  ## reader of either screen now parses with one rule.

proc variableLabel*(name, rendered: string): string =
  ## A variable row's label: its name, `VariableLabelSeparator`, the
  ## presenter's answer.
  name & VariableLabelSeparator & rendered

proc variableRow(v: store_types.Variable; path: string;
                 budget: Budget; expanded: HashSet[string]): ViewNode =
  ## One variable, as a `Tree` node.
  ##
  ## The LABEL is `variableLabel(name, <the presenter's answer at this
  ## budget>)`. See the
  ## header for why the value is in the label and why that is not filed as a
  ## GPUI gap.
  let rendered =
    if v.presented.isNil: v.value
    else: presentText(v.presented, budget)
  var children: seq[ViewNode] = @[]
  for c in v.children:
    children.add variableRow(c, path & "." & c.name, budget, expanded)
  viewTreeNode(path, variableLabel(v.name, rendered), children,
               expanded = path in expanded)

proc statePaneView*(vm: StateVM; budget: Budget): PaneView =
  ## The Variables pane: ONE `Tree` of the locals, the globals when present
  ## and the watched expressions — no tabs (Variable-State-Pane.md
  ## § Decisions, 2026-10-24).
  result.pane = paneState
  if vm.isNil:
    result.report = "the state panel has no ViewModel; the session has not " &
                    "launched"
    result.root = viewText("state.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let expanded = vm.expandedPaths.val
  let vars = vm.currentVariables.val
  var rows: seq[ViewNode] = @[]
  for i, v in vars:
    if i >= MaxTreeRows: break
    rows.add variableRow(v, v.name, budget, expanded)
  if rows.len == 0:
    result.report = "no variables at this position"
  let tree = viewTreeNode("state.root",
    "variables" &
    (if result.report.len > 0: " — " & result.report else: ""),
    rows, expanded = true)
  # THE CURSOR IS DERIVED FROM `StateVM.selectedPath`, which is the signal the
  # terminal's `variables_binding.publishSelection` writes and the desktop's
  # state view reads. Deriving it from the pane's own index instead would make
  # the pane the owner of a cursor two other front-ends already agree on.
  let selected = vm.selectedPath.val
  var cursor = 0
  let visible = visibleRows(tree)
  for i, n in visible:
    if n.id == selected:
      cursor = i
      break
  tree.cursor = cursor
  # NO TITLE OF ITS OWN (PLAT-49, the user, 2026-10-01: no title row inside a
  # pane). The pane's tab strip says "Variables", as the desktop's
  # GoldenLayout header does.
  result.root = viewCollapsible("state", "", @[tree], expanded = true)
  result.entries = entriesOf(result.root)

# ---------------------------------------------------------------------------
# Call trace
# ---------------------------------------------------------------------------

const CalltraceFallbackCaption* =
  "call stack — this recording has no call trace"
  ## What the calltrace pane says when it lists the stack instead (PLAT-47).

proc calltracePaneView*(vm: CalltraceVM): PaneView =
  ## The call trace: a `List`, one option per visible call line.
  ##
  ## A `List` rather than a `Tree`, deliberately. `CalltraceVM` already answers
  ## `visibleLines` — the rows the pane's own expansion state says are showing —
  ## and `CallLine.depth` is carried per row. Re-deriving a hierarchy here from
  ## the depths would be a second expansion model beside the one the ViewModel
  ## owns, which is exactly the "two owners" `admission.nim` refused the
  ## split/dock container for.
  result.pane = paneCalltrace
  if vm.isNil:
    result.report = "the call trace has no ViewModel; the session has not " &
                    "launched"
    result.root = viewText("calltrace.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let lines = vm.visibleLines.val
  var options: seq[ViewOption] = @[]
  for row in vm.callRows():
    # THE DESKTOP'S ROW: `.call-text` (`name #index`, PLAT-47), its
    # `.call-args` and its `.return` (PLAT-49 part B,
    # `calltrace_vm.callRowText`), indented by the call's depth, so a row
    # reads the same in every front-end.
    let label = repeat("  ", max(row.depth, 0)) & callRowText(row)
    options.add ViewOption(id: $row.index, label: label)
  if options.len == 0:
    # PLAT-47: THE CALL-STACK FALLBACK, captioned. A recording with no call
    # trace still has a stack at every stop, and the host hands it over
    # (`CalltraceVM.fallbackStack`); the pane lists it under a caption that
    # says what it is, rather than a trace-shaped list that is not one.
    let stack = vm.fallbackStack.val
    if stack.len > 0:
      var frames: seq[ViewOption] = @[]
      for i, name in stack:
        frames.add ViewOption(id: "frame-" & $i, label: "#" & $i & " " & name)
      result.report = CalltraceFallbackCaption
      result.root = viewCollapsible("calltrace", CalltraceFallbackCaption,
        @[viewList("calltrace.stack", frames, highlight = 0)],
        expanded = true)
      result.entries = entriesOf(result.root)
      return
    result.report = "no call trace has been loaded"
    result.root = viewText("calltrace.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let selected = vm.selectedEntry.val
  var highlight = 0
  if selected.isSome:
    for i, line in lines:
      if line.index == selected.get:
        highlight = i
        break
  result.root = viewList("calltrace", options, highlight = highlight)
  result.entries = entriesOf(result.root)

# ---------------------------------------------------------------------------
# Event log
# ---------------------------------------------------------------------------

proc eventLogCell(r: EventLogRow; col: EventLogColumn): string =
  ## One cell of the event log's table, by column (PLAT-49 part B).
  case col
  of elcTick: $r.rrTicks
  of elcIndex: $r.eventIndex
  of elcLocation:
    if r.file.len == 0: ""
    else: r.file.rsplit('/', maxsplit = 1)[^1] & ":" & $r.line
  of elcKind: r.kind
  of elcOutput:
    # The output's LINE TERMINATOR is not part of the text a cell shows: a
    # `print` arrives as `2 + 3 = 5\n`, and a cell holding the `\n` draws a
    # blank line under every event in a medium that honours it (PLAT-40
    # measured every row of the native window's event log double-spaced).
    r.value.strip(leading = false, chars = {'\n', '\r'})

# `eventLogText`, the event's text as every Event Log shows it, is
# `event_log_vm`'s: the desktop's list draws its output column with it too.

proc eventLogPaneView*(vm: EventLogVM): PaneView =
  ## The event log: a `Table`.
  ##
  ## A `Table` and not a `List` because the pane's cursor really is
  ## two-dimensional — `EventLogVM` carries `sortColumn` as well as
  ## `selectedRow`, so a column IS part of this pane's state.
  ##
  ## ITS COLUMNS ARE THE VIEWMODEL'S (PLAT-49 part B, finding 14):
  ## `EventLogVM.columns` — the desktop's tick, #, kind and output by
  ## default, location hidden — in the order and with the visibility the
  ## user chose.
  result.pane = paneEventLog
  if vm.isNil:
    result.report = "the event log has no ViewModel; the session has not " &
                    "launched"
    result.root = viewText("eventLog.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let rows = vm.eventRows.val
  if rows.len == 0:
    result.report = "no events have been loaded"
    result.root = viewText("eventLog.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let shown = vm.columns.val.visibleColumns
  let order = vm.order()
  var titles: seq[string] = @[]
  for col in shown:
    # PLAT-50: the ordering column carries the desktop's sort arrow once a
    # header click left the recorded order (the terminal's header rule).
    titles.add eventLogColumnTitle(col) &
      (if order != RecordedEventOrder and order.column == col:
         (if order.ascending: " ▲" else: " ▼")
       else: "")
  var cells: seq[seq[string]] = @[]
  for r in rows:
    var line: seq[string] = @[]
    for col in shown:
      line.add eventLogCell(r, col)
    cells.add line
  let table = viewTable("eventLog", titles, cells)
  let selected = vm.selectedRow.val
  if selected.isSome and selected.get >= 0 and selected.get < cells.len:
    table.cursor = selected.get
  table.column = max(min(vm.sortColumn.val, titles.high), 0)
  result.root = table
  result.entries = entriesOf(result.root)

# ---------------------------------------------------------------------------
# Tracepoints
# ---------------------------------------------------------------------------

proc tracepointsPaneView*(vm: PointListVM): PaneView =
  ## The tracepoint list: a `List`, one option per point.
  ##
  ## A point whose `line` is 0 could not be located, and `point_list_vm`'s own
  ## comment says a pane "must not offer it as a jump target". The vocabulary
  ## already has the word for that — a `ViewOption` is (identity, label,
  ## availability) — so an unlocated point is `disabled`, and
  ## `behaviour.nextEnabled` then skips it on every medium without any pane
  ## knowing why.
  result.pane = panePointList
  if vm.isNil:
    result.report = "the tracepoint list has no ViewModel; the session has " &
                    "not launched"
    result.root = viewText("pointList.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let points = vm.points.val
  if points.len == 0:
    result.report = "no tracepoint collections are active"
    result.root = viewText("pointList.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var options: seq[ViewOption] = @[]
  for i, p in points:
    options.add ViewOption(
      id: $i,
      label: p.kind & " " & p.label & " (" & p.path & ":" & $p.line & ")",
      disabled: p.line == 0)
  let selected = vm.selectedPoint.val
  var highlight = 0
  if selected.isSome and selected.get >= 0 and selected.get < options.len:
    highlight = selected.get
  result.root = viewList("pointList", options, highlight = highlight)
  result.entries = entriesOf(result.root)

# ===========================================================================
# PLAT-41 — the eight panes that had no view
# ===========================================================================
#
# **THE EIGHT DO NOT ALL GET THE SAME ANSWER, AND THAT IS THE MILESTONE'S
# WHOLE CONTENT.** Splitting them three ways is not a shortcut around writing
# eight views; it is what PLAT-3's own recorded decisions require, and writing
# eight vocabulary trees would have overturned two of them silently.
#
#   5 expressed here   debugControls, flow, search, scratchpad, shell
#   1 native escape    timeline  — PLAT-3 REJECTED a scrubber BY NAME
#   2 accepted except. fileTree, buildOutput — no replay ViewModel, by decision
#
# (PLAT-51 removed the Timeline panel from every product, so the native
# escape it was is gone; the scrubber rejection stands for the scrubbers that
# remain, which are parts of their panes and drawn natively over the shared
# `scrollbar_scrubber` model.)
#
# **WHY DEBUG CONTROLS *IS* ONE, THOUGH "Toolbar / status bar" IS ALSO
# REJECTED.** That rejection refuses admitting a TOOLBAR ENTRY, and its own
# words are the reason this pane is fine without one: a toolbar is *"a
# container of Buttons and Texts with a position, and position is the
# layout's"*. `Button` and `Text` are both already in the vocabulary, and the
# position stays PLAT-4's. So this view adds no entry — it uses two that exist.
# Rendering the pane is not the same act as admitting a word for the pane.

proc debugControlsPaneView*(vm: DebugControlsVM): PaneView =
  ## The debugger's controls: a `Tree` of `Button`s and one `Text`.
  ##
  ## **THIS IS THE PANE PLAT-37's FRAME SHOWED AS AN APOLOGY.** Its captured
  ## window read *"the debugControls pane is not yet expressed in PLAT-3's
  ## vocabulary"*, which was true and is the sentence this proc deletes.
  ##
  ## Availability is read from the ViewModel's own memos rather than recomputed:
  ## `canStepForward` and friends already answer whether an operation is legal
  ## at this stop, so a `Button` carries `disabled` from them and every medium's
  ## focus order skips an illegal control without any pane knowing why. A view
  ## that re-derived "can I step" would be a second opinion about a question the
  ## ViewModel already answers (§30).
  result.pane = paneDebugControls
  if vm.isNil:
    result.report = "the debug controls have no ViewModel; the session has " &
                    "not launched"
    result.root = viewText("debugControls.report", result.report)
    result.entries = entriesOf(result.root)
    return
  # THE DESKTOP'S TRANSPORT STRIP, action for action (`TransportActions`):
  # until PLAT-41 this pane offered four of its nine — no step in, step out,
  # their reverses or run-to-entry — so a user of the native window could
  # not step into a call.
  var children: seq[ViewNode] = @[]
  for (id, label) in TransportActions:
    children.add viewButton("debugControls." & id, label,
                            disabled = not vm.transportAvailable(id))
  children.add viewText("debugControls.status", vm.statusText.val)
  # EXPANDED. A `Tree` node hides its children until it is expanded, and this
  # one was built collapsed — so every medium drew the heading `Debug
  # controls` and none of the four buttons (measured on the shipped GPUI
  # binary by PLAT-41's run: the pane's plan held one text node).
  result.root = viewTreeNode("debugControls", "Debug controls", children,
                             expanded = true)
  result.entries = entriesOf(result.root)

proc flowPaneView*(vm: FlowVM): PaneView =
  ## Flow: a `Table`, one row per recorded step.
  ##
  ## A `Table` because a flow step is four fields the reader compares across
  ## rows — where it was, what it evaluated, and the value before and after —
  ## and comparing down a column is the whole point of the pane.
  ##
  ## `loadingState` is consulted BEFORE the row count, and the order matters:
  ## "still loading" and "loaded, and there is nothing" are different facts and
  ## a pane that reported both as "no steps" would be the two-empties collapse
  ## PLAT-23 measured (`locals=0` and `locals=8` on one step).
  result.pane = paneFlow
  if vm.isNil:
    result.report = "flow has no ViewModel; the session has not launched"
    result.root = viewText("flow.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let steps = vm.steps.val
  if steps.len == 0:
    result.report =
      if vm.loadingState.val == lsLoading: "flow is still loading"
      else: "no flow steps have been loaded"
    result.root = viewText("flow.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var cells: seq[seq[string]] = @[]
  for s in steps:
    cells.add @[$s.step, s.location, s.expression, s.beforeText, s.afterText]
  let table = viewTable("flow",
    @["step", "location", "expression", "before", "after"], cells)
  let hovered = vm.hoveredStep.val
  if hovered.isSome and hovered.get >= 0 and hovered.get < cells.len:
    table.cursor = hovered.get
  result.root = table
  result.entries = entriesOf(result.root)

const
  SearchQueryId* = "search.query"
  SearchOptionIdPrefix* = "search.option."
    ## A toggle's id is this prefix and its name (`case`, `word`, `regex`).
  SearchResultIdPrefix* = "search.result."
    ## A match row's id is this prefix and the row's index in
    ## `SearchResultsVM.results` — what a click opens (K35).

proc searchResultLabel*(row: SearchResultLine): string =
  ## A match row as one line: its line number, then its text.
  let p = rowParts(row)
  $row.line & "  " & p.before & p.hit & p.after

proc searchPaneView*(vm: SearchResultsVM): PaneView =
  ## FIND IN FILES (PLAT-57): the query, the three toggles, where the search
  ## is, then one `Collapsible` per file (its caption the desktop's group
  ## header — `shortResultPath · N matches`) holding a `List` of its match
  ## rows. A row's identity is its index in `results` (`SearchResultIdPrefix`),
  ## so a medium never parses a label back into a location.
  result.pane = paneSearch
  if vm.isNil:
    result.report = "search has no ViewModel; the session has not launched"
    result.root = viewText("search.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let o = vm.options.val
  var children: seq[ViewNode] = @[]
  children.add viewInput(SearchQueryId, vm.query.val)
  for which in SearchOption:
    children.add viewToggle(SearchOptionIdPrefix & $which,
                            SearchOptionTitles[which], checked = o.isOn(which))
  let groups = vm.groups.val
  let summary = vm.summaryText()
  children.add viewText("search.summary",
                        (if summary.len > 0: summary
                         else: vm.emptyText(NativeSearchPrompt)))
  let sel = vm.selected.val
  for gi, g in groups:
    var options: seq[ViewOption] = @[]
    var cursor = -1
    for k, (index, row) in g.rows:
      options.add ViewOption(id: SearchResultIdPrefix & $index,
                             label: searchResultLabel(row))
      if index == sel:
        cursor = k
    let list = viewList("search.file." & $gi & ".rows", options,
                        highlight = max(0, cursor))
    if cursor < 0:
      list.highlight = -1
    children.add viewCollapsible("search.file." & $gi,
                                 shortResultPath(g.path) & " · " &
                                   matchCountLabel(g.rows.len),
                                 @[list], expanded = true)
  result.root = viewTreeNode("search", "Find in Files", children,
                             expanded = true)
  result.entries = entriesOf(result.root)
  if groups.len == 0:
    result.report = "no search results"

const ScratchpadCloseGlyph* = "✕"
  ## PLAT-50: a pinned value's close button, as the terminal draws it.

proc scratchpadPaneView*(vm: ScratchpadVM): PaneView =
  ## The scratchpad: a `Table` of pinned expressions and their values.
  ##
  ## A `Table` rather than a `List` because a pinned value is genuinely two
  ## fields — the expression a reader pinned and the value it had — and a list
  ## of "expr = value" strings would make every medium parse the label back
  ## apart to render two columns.
  result.pane = paneScratchpad
  if vm.isNil:
    result.report = "the scratchpad has no ViewModel; the session has not " &
                    "launched"
    result.root = viewText("scratchpad.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let entries = vm.entries.val
  if entries.len == 0:
    result.report = "no values have been pinned to the scratchpad"
    result.root = viewText("scratchpad.report", result.report)
    result.entries = entriesOf(result.root)
    return
  # PLAT-50 (K33): each row leads with the desktop's close button
  # (`isonim_scratchpad_view`'s `close-element`), which removes it.
  var cells: seq[seq[string]] = @[]
  for e in entries:
    cells.add @[ScratchpadCloseGlyph, e.expression, e.valueText]
  result.root = viewTable("scratchpad", @["", "expression", "value"], cells)
  result.entries = entriesOf(result.root)

proc terminalOutputPaneView*(vm: TerminalOutputVM): PaneView =
  ## PLAT-52. The recorded program's terminal output: a `List`, one option per
  ## line of the LINE view (its text; the styled runs are each medium's to
  ## draw from the fragments' attributes), or one per row of the SCREEN view
  ## when that is the view shown — the reconstructed screen at the current
  ## position (`TerminalOutputVM.shownScreen`). The highlighted option is the
  ## current position's line.
  ##
  ## A `List` rather than `Text`: a line is a THING the reader acts on (a
  ## click goes to the write that produced it, K32), and an option's `id`
  ## carries the write.
  result.pane = paneTerminalOutput
  if vm.isNil:
    result.report = "the terminal output has no ViewModel; the session has " &
                    "not launched"
    result.root = viewText("terminalOutput.report", result.report)
    result.entries = entriesOf(result.root)
    return
  if vm.screenOffered.val and vm.view.val == tvScreen:
    let screen = vm.shownScreen()
    var rows: seq[ViewOption] = @[]
    for r in 0 ..< screen.rows:
      rows.add ViewOption(id: "screen-" & $r, label: screen.screenRowText(r))
    result.root = viewList("terminalOutput.screen", rows, highlight = -1)
    result.entries = entriesOf(result.root)
    return
  let lines = vm.lines.val
  if lines.len == 0:
    result.report =
      if vm.initialLoad.val: "Loading record output..."
      else: "The current record does not print anything to the terminal."
    result.root = viewText("terminalOutput.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var options: seq[ViewOption] = @[]
  for line in lines:
    let write = if line.fragments.len > 0: line.fragments[0].eventIndex
                else: -1
    options.add ViewOption(id: "line-" & $line.lineIndex & "-write-" & $write,
                           label: lineText(line))
  # THE HELD WINDOW (Viewport-Driven-Loading Q3): the options are the lines
  # the pane's viewport holds, each id naming its line in the whole output;
  # the highlight is the current line's place among them.
  let start = if vm.windowed: vm.linesStart.val else: 0
  let current = vm.currentLine() - start
  result.root = viewList("terminalOutput", options,
                         highlight = (if current >= 0 and current < options.len:
                                        current
                                      else: max(0, min(options.len - 1,
                                                       current))))
  result.entries = entriesOf(result.root)

const TestResultsColumns* = @["", "test", "where", "duration"]
  ## PLAT-53: the Test Results table's columns — the desktop row's mark,
  ## name, location and duration (its controls are each medium's).

proc testResultsPaneView*(vm: TestResultsVM): PaneView =
  ## PLAT-53. THE TEST RESULTS PANE (`Test-Results-Pane.md` §8): the
  ## headline, then a `Table` of the tests — mark, name, location, duration,
  ## every cell the ViewModel's words — then the failure block's lines, the
  ## absence and the empty state as `Text`. The headless replay session owns
  ## no `TestResultsVM` (the window does: its tests are its project's, §8.2),
  ## so a front-end attaches the window's, as it attaches its VCS pane's.
  result.pane = paneTestResults
  if vm.isNil:
    result.report = "test results have no ViewModel; no host attached one"
    result.root = viewText("tests.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var children = @[viewText("tests.headline", vm.headline.val)]
  let rows = vm.rows.val
  var cells: seq[seq[string]] = @[]
  for row in rows:
    cells.add @[stateMark(row.state), row.name, rowWhere(row), rowDuration(row)]
  if rows.len > 0:
    children.add viewTable("tests.rows", TestResultsColumns, cells)
  for i, line in vm.runFailure.val:
    children.add viewText("tests.failure." & $i, line)
  if vm.runAbsence.val.len > 0:
    children.add viewText("tests.absence", vm.runAbsence.val)
  if rows.len == 0:
    children.add viewText("tests.empty", EmptyStateText)
    result.report = "no tests found"
  result.root = viewTreeNode("tests", "Test Results", children,
                             expanded = true)
  result.entries = entriesOf(result.root)

proc agentActivityPaneView*(vm: AgentActivityVM): PaneView =
  ## PLAT-54. THE AGENT ACTIVITY PANE (DeepReview-GUI.md §2.1): the agent
  ## session's rows as the desktop's panel draws them, in its order and
  ## words (`agent_activity_feed.agentFeed`) — one `Text` per row, then the
  ## prompt. The headless replay session owns no `AgentActivityVM` (its
  ## sessions are the agent backend's, §2.1), so a front-end attaches its
  ## host's (`viewmodel/host/native_agent_host`), as it attaches its VCS
  ## pane's.
  result.pane = paneAgentActivity
  if vm.isNil:
    result.report = "agent activity has no ViewModel; no host attached one"
    result.root = viewText("agent.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var children: seq[ViewNode] = @[]
  for i, row in vm.agentFeed():
    children.add viewText("agent." & $row.kind & "." & $i, row.plainText)
  children.add viewText("agent.prompt", promptPlaceholder(vm))
  result.root = viewTreeNode("agent", "Agent Activity", children,
                             expanded = true)
  result.entries = entriesOf(result.root)

const ProblemsColumns* = @["", "path", "location", "message"]
  ## PLAT-55: the Problems table's columns — the desktop row's icon, path,
  ## location and message.

const LowLevelCodeColumns* = @["", "offset", "instruction", "source"]
  ## PLAT-60: the Low Level Code table's columns — the execution pointer's
  ## mark, the offset (`StepId(…)` for Noir), the instruction and its source
  ## line; a source line's own row carries its number and text.

proc lowLevelCodePaneView*(vm: LowLevelCodeVM): PaneView =
  ## PLAT-60. THE LOW LEVEL CODE PANE (Generated-Code-Listing.md §0): the
  ## header's statements (an error, the load address, what a step does, why
  ## the listing is not kept in step) over the listing's rows, each run of
  ## instructions after the source line it came from — the ViewModel's
  ## `displayRows`, every word its own.
  result.pane = paneLowLevelCode
  if vm.isNil:
    result.report = "low-level code has no ViewModel; no host attached one"
    result.root = viewText("lowLevelCode.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var children: seq[ViewNode] = @[]
  if vm.errorMessage.val.len > 0:
    children.add viewText("lowLevelCode.error", vm.errorMessage.val)
  if vm.address.val > 0:
    children.add viewText("lowLevelCode.address", addressText(vm.address.val))
  children.add viewText("lowLevelCode.stepping", vm.steppingText)
  let notice = vm.mappingNotice
  if notice.len > 0:
    children.add viewText("lowLevelCode.notice", notice)
  let rows = vm.displayRows()
  if rows.len > 0:
    var cells: seq[seq[string]] = @[]
    for r in rows:
      case r.kind
      of lrkSource:
        cells.add @["", $r.line, r.text, r.path & ":" & $r.line]
      of lrkInstruction:
        var instruction = r.name
        if r.args.len > 0: instruction.add " " & r.args
        if r.other.len > 0: instruction.add " " & r.other
        cells.add @[(if r.executing: "▶" else: ""), r.offsetText,
                    instruction, r.crossRef]
    children.add viewTable("lowLevelCode.rows", LowLevelCodeColumns, cells)
  else:
    let empty = vm.emptyText
    if empty.len > 0:
      children.add viewText("lowLevelCode.empty", empty)
    result.report = "no low-level code"
  result.root = viewTreeNode("lowLevelCode", LowLevelCodeTitle, children,
                             expanded = true)
  result.entries = entriesOf(result.root)

const MacroExpansionColumns* = @["", "row", "code"]
  ## Editor-Hosted-Front-Ends §E15: the execution pointer's mark, the row in
  ## its expansion (from 1) and the expanded code.

proc macroExpansionPaneView*(vm: MacroExpansionVM): PaneView =
  ## Editor-Hosted-Front-Ends §E15. THE MACRO EXPANSION PANE: each open
  ## expansion's heading (the call, where the expansion is) over a table of
  ## its lines, the debugger's marked — the ViewModel's `displayRows`, every
  ## word its own.
  result.pane = paneMacroExpansion
  if vm.isNil:
    result.report = "macro expansions have no ViewModel; no host attached one"
    result.root = viewText("macroExpansion.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var children: seq[ViewNode] = @[]
  var cells: seq[seq[string]] = @[]
  proc flush() =
    if cells.len > 0:
      children.add viewTable("macroExpansion.rows", MacroExpansionColumns, cells)
      cells = @[]
  for r in vm.displayRows():
    case r.kind
    of merHeading:
      flush()
      children.add viewText("macroExpansion.heading", r.text)
    of merNotice:
      flush()
      children.add viewText("macroExpansion.notice", r.text)
    of merLine:
      cells.add @[(if r.executing: "▶" else: ""), $r.number, r.text]
  flush()
  if children.len == 0:
    children.add viewText("macroExpansion.empty", NoExpansionOpenText)
    result.report = "no macro expansion open"
  result.root = viewTreeNode("macroExpansion", MacroExpansionPaneTitle,
                             children, expanded = true)
  result.entries = entriesOf(result.root)

const VerificationColumns* = @["kind", "title", "message", "location"]
  ## PLAT-63: a finding's row — its kind in words, its title, the verifier's
  ## message and its `file:line:column`.

proc verificationPaneView*(vm: VerificationVM): PaneView =
  ## PLAT-63. THE VERIFICATION PANE (the desktop's View › Verification,
  ## `isonim_verification_view`): the run's status and command, the notes,
  ## then the findings BY KIND — each kind's heading over a `Table` of its
  ## rows (`VerificationPanelModel.groups`), every word the ViewModel's.
  ## The headless replay session owns no `VerificationVM` (a run is the
  ## window's project's), so a front-end attaches the window's.
  result.pane = paneVerification
  if vm.isNil:
    result.report = "verification has no ViewModel; no host attached one"
    result.root = viewText("verification.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let model = panelModel(vm)
  var children = @[viewText("verification.status", model.statusText)]
  if model.commandLine.len > 0:
    children.add viewText("verification.command", model.commandLine)
  for line in model.lines:
    if line.kind == vlNote:
      children.add viewText("verification.note", line.text)
  for group in model.groups:
    var cells: seq[seq[string]] = @[]
    for index in group.rows:
      let row = model.rows[index]
      cells.add @[row.kindLabel, row.title, row.message, row.location]
    children.add viewTreeNode("verification.group." & $group.kind,
      group.heading,
      @[viewTable("verification.rows." & $group.kind, VerificationColumns,
                  cells)], expanded = true)
  if model.groups.len == 0:
    result.report = "no findings"
  result.root = viewTreeNode("verification", "Verification", children,
                             expanded = true)
  result.entries = entriesOf(result.root)

proc videoPlayerPaneView*(vm: VideoPlayerVM): PaneView =
  ## PLAT-59. THE VIDEO PLAYER (Visual-Replay.md § Video Player Pane): the
  ## frame shown and its draw call, the transport's controls and state in the
  ## shared words (`videoTransportLabel` / `videoTransportStatus`), the
  ## frame scrubber's position and scene marks. The frame itself is pixels,
  ## which no vocabulary node carries; the front-end draws them.
  result.pane = paneVideoPlayer
  if vm.isNil:
    result.report = "the video player has no ViewModel; this recording " &
                    "carries no graphics"
    result.root = viewText("videoPlayer.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let f = vm.frameVm
  var children: seq[ViewNode] = @[]
  var title = vm.frameLabel()
  if vm.drawLabel().len > 0:
    title.add "  " & vm.drawLabel()
  children.add viewText("videoPlayer.frame", title)
  let playing = vm.playState.val == Playing
  var controls: seq[string] = @[]
  for action in VideoTransportOrder:
    controls.add videoTransportLabel(action, playing)
  children.add viewText("videoPlayer.controls", controls.join(" "))
  children.add viewText("videoPlayer.status", videoTransportStatus(playing,
    vm.direction.val == Reverse, vm.rate.val.rateNumber,
    vm.bufferingDegraded.val, f.loading.val, f.error.val))
  if f.clearFrames.val.len > 0:
    var marks: seq[string] = @[]
    for m in f.clearFrames.val: marks.add $m
    children.add viewText("videoPlayer.sceneMarks", marks.join(" "))
  result.root = viewTreeNode("videoPlayer", "Video Player", children,
                             expanded = true)
  result.entries = entriesOf(result.root)

proc pixelHistoryPaneView*(vm: PixelHistoryVM): PaneView =
  ## PLAT-59. THE PIXEL HISTORY (Visual-Replay.md § Pixel History Tab): the
  ## picked pixel, then a `Table` of the draw calls that wrote it in the
  ## desktop's words — draw, GEID, pass, the three colours, the four tests.
  result.pane = panePixelHistory
  if vm.isNil:
    result.report = "the pixel history has no ViewModel; this recording " &
                    "carries no graphics"
    result.root = viewText("pixelHistory.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var children = @[viewText("pixelHistory.pixel", vm.pixelText())]
  if vm.loading.val:
    children.add viewText("pixelHistory.loading", PixelHistoryLoadingText)
  if vm.error.val.len > 0:
    children.add viewText("pixelHistory.error", vm.error.val)
  if vm.entries.val.len > 0:
    var cells: seq[seq[string]] = @[]
    for e in vm.entries.val:
      cells.add @[drawText(e), geidText(e), passText(e),
                  colorText(e.preColor), colorText(e.shaderOutput),
                  colorText(e.postColor), testsText(e)]
    children.add viewTable("pixelHistory.rows", @["Draw", "GEID", "Result",
      "Pre", "Shader", "Post", "Tests"], cells)
  elif vm.showsEmptyHint():
    children.add viewText("pixelHistory.empty", PixelHistoryEmptyText)
    result.report = "no pixel picked"
  result.root = viewTreeNode("pixelHistory", PixelHistoryHeading, children,
                             expanded = true)
  result.entries = entriesOf(result.root)

proc shaderDebugPaneView*(vm: ShaderDebugVM): PaneView =
  ## PLAT-59. THE SHADER DEBUG PANE (Visual-Replay.md § Shader Debug Tab):
  ## the fragment, the stage and step, the source with the step's line, the
  ## instruction, the variables and the registers.
  result.pane = paneShaderDebug
  if vm.isNil:
    result.report = "the shader debugger has no ViewModel; this recording " &
                    "carries no graphics"
    result.root = viewText("shaderDebug.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var children = @[viewText("shaderDebug.context", vm.contextText())]
  if vm.loading.val:
    children.add viewText("shaderDebug.loading", ShaderDebugLoadingText)
  if vm.error.val.len > 0:
    children.add viewText("shaderDebug.error", vm.error.val)
  if vm.debugInfo.val.isSome:
    children.add viewText("shaderDebug.step",
                          vm.stageText() & "  " & vm.stepText())
    var lines: seq[seq[string]] = @[]
    let current = vm.currentSourceLine()
    for i, l in vm.sourceLinesOf():
      lines.add @[(if i + 1 == current: ">" else: ""), lineNumberText(i + 1),
                  l]
    children.add viewTable("shaderDebug.source", @["", "Line", "Source"],
                           lines)
    children.add viewText("shaderDebug.instruction", vm.instructionText())
    var values: seq[seq[string]] = @[]
    for v in vm.variablesOf():
      values.add @["variable", v.name, v.valueType, v.value]
    for v in vm.registersOf():
      values.add @["register", v.name, v.valueType, v.value]
    children.add viewTable("shaderDebug.values",
                           @["Kind", "Name", "Type", "Value"], values)
  elif vm.showsEmptyHint():
    children.add viewText("shaderDebug.empty", ShaderDebugEmptyText)
    result.report = "no shader context"
  result.root = viewTreeNode("shaderDebug", ShaderDebugHeading, children,
                             expanded = true)
  result.entries = entriesOf(result.root)

proc problemsPaneView*(vm: ErrorsVM): PaneView =
  ## PLAT-55. THE PROBLEMS PANE (`Build-Output-Pane.md` §3.3): the header's
  ## counts (and what navigation last announced), then a `Table` of the
  ## diagnostics the active filter shows — icon, path, location, message,
  ## every cell the ViewModel's words — or the empty state as `Text`. The
  ## headless replay session owns no `ErrorsVM` (a build is the window's), so
  ## a front-end attaches the window's, as it attaches Test Results'.
  result.pane = paneProblems
  if vm.isNil:
    result.report = "problems have no ViewModel; no host attached one"
    result.root = viewText("problems.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var children = @[viewText("problems.counts", vm.errorBadgeText & "  " &
                            vm.warningBadgeText & "  " & vm.totalBadgeText)]
  if vm.statusMessage.val.len > 0:
    children.add viewText("problems.status", vm.statusMessage.val)
  let problems = vm.problems.val
  var cells: seq[seq[string]] = @[]
  for d in vm.displayRows():
    if d.kind == pdRow:
      let p = problems[d.index]
      cells.add @[severityIcon(p.severity), p.path, locationText(p),
                  p.message]
  if cells.len > 0:
    children.add viewTable("problems.rows", ProblemsColumns, cells)
  else:
    children.add viewText("problems.empty", ProblemsEmptyText)
    result.report = "no problems"
  result.root = viewTreeNode("problems", "Problems", children,
                             expanded = true)
  result.entries = entriesOf(result.root)

const ConstraintsColumns* = @["name", "kind", "count", "where"]
  ## PLAT-62: the Constraints table's columns — the desktop row's name, kind,
  ## count and the line that declares the function.

proc constraintsPaneView*(vm: ConstraintsVM): PaneView =
  ## PLAT-62. THE CONSTRAINTS PANE: the headline (the circuit's opcode
  ## counts, `(stale)` when the sources changed since), the notice when the
  ## report has counts and no printed rows, then a `Table` of the rows —
  ## name, kind, count, where it is declared, every cell the ViewModel's
  ## (`ConstraintsVM.rows`) — and the provenance; with no report, why there
  ## is none as `Text`. The headless replay session owns no `ConstraintsVM`
  ## (the circuit is the window's project's), so a front-end attaches the
  ## window's, as it attaches Test Results'.
  result.pane = paneConstraints
  if vm.isNil:
    result.report = "constraints have no ViewModel; no host attached one"
    result.root = viewText("constraints.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let report = vm.report.val
  var children = @[viewText("constraints.headline", vm.headline.val)]
  if report.absence.len > 0:
    children.add viewText("constraints.absence", report.absence)
    result.report = "no report"
  else:
    let notice = listingNoticeFor(report)
    if notice.len > 0:
      children.add viewText("constraints.notice", notice)
    var cells: seq[seq[string]] = @[]
    for row in vm.rows.val:
      case row.kind
      of crkFunction:
        cells.add @[row.name, row.kindLabel, row.count, whereText(row.source)]
      of crkOpcode:
        cells.add @[rowText(row), "", row.count, whereText(row.source)]
    children.add viewTable("constraints.rows", ConstraintsColumns, cells)
    if report.provenance.len > 0:
      children.add viewText("constraints.provenance", report.provenance)
  result.root = viewTreeNode("constraints", "Constraints", children,
                             expanded = true)
  result.entries = entriesOf(result.root)

proc buildOutputPaneView*(vm: BuildVM): PaneView =
  ## PLAT-56. THE BUILD OUTPUT PANE (`Build-Output-Pane.md` §3.13): the shown
  ## build's verdict and duration, the history picker's entries when there is
  ## a history, then the output's lines as a `List` (each its text; a located
  ## line is an option a press opens) — or the idle statement as `Text`. Every
  ## word is the ViewModel's (`build_output_model`). The headless replay
  ## session owns no `BuildVM` (a build is the window's, of the working tree),
  ## so a front-end attaches the window's.
  result.pane = paneBuildOutput
  if vm.isNil:
    result.report = "the build output has no ViewModel; no host attached one"
    result.root = viewText("buildOutput.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let shown = vm.shownSnapshot()
  var children: seq[ViewNode] = @[]
  let header = shown.headerText
  let duration = shown.durationText(vm.clockMs.val)
  children.add viewText("buildOutput.verdict",
                        header & (if duration.len > 0: "  " & duration else: ""))
  if vm.history.val.len > 0:
    var options: seq[ViewOption] = @[]
    for i, label in vm.historyLabels():
      options.add ViewOption(id: $(i - 1), label: label)
    children.add viewSelect("buildOutput.history", options,
                            selected = (if vm.showingLatest: 0
                                        else: vm.shownIndex.val + 1))
  if shown.status == bsIdle and shown.output.len == 0:
    children.add viewText("buildOutput.empty", BuildIdleText)
    result.report = "no build"
  elif shown.output.len > 0:
    var lines: seq[ViewOption] = @[]
    for i, line in shown.output:
      lines.add ViewOption(id: $i, label: line.text,
                           disabled: not line.located)
    children.add viewList("buildOutput.lines", lines)
  else:
    result.report = "no output"
  result.root = viewTreeNode("buildOutput", "Build Output", children,
                             expanded = true)
  result.entries = entriesOf(result.root)

proc requestsPaneView*(vm: RequestPanelVM): PaneView =
  ## PLAT-58. THE REQUESTS PANE (`Request-Panel.md` § N.3): the filter bar's
  ## three words (the URL field, the Method and Status pickers' labels), the
  ## refusal of the last activation when there is one, then a `Table` of the
  ## requests held — `#`, method, URL, status, duration, size, every cell the
  ## ViewModel's words. The session owns the ViewModel (the desktop's own).
  result.pane = paneRequests
  if vm.isNil:
    result.report = "requests have no ViewModel; the session has not launched"
    result.root = viewText("requests.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let search = vm.searchText.val
  var children = @[
    viewText("requests.search",
             if search.len > 0: search else: RequestSearchPlaceholder),
    viewText("requests.method", vm.methodPickerLabel),
    viewText("requests.status", vm.statusPickerLabel)]
  if vm.navigationMessage.val.len > 0:
    children.add viewText("requests.message", vm.navigationMessage.val)
  var cells: seq[seq[string]] = @[]
  for r in vm.displayRows():
    cells.add @[r.idText, r.httpMethod, r.url, r.status, r.duration, r.size]
  children.add viewTable("requests.rows", @RequestsColumnTitles, cells)
  if cells.len == 0:
    result.report = "no requests"
  result.root = viewTreeNode("requests", "Requests", children, expanded = true)
  result.entries = entriesOf(result.root)

proc shellPaneView*(vm: ShellVM): PaneView =
  ## PLAT-61. THE SHELL (CodeTracer-Shell.md §7.5): the session's state words
  ## and the lines the pane shows, each its gutter (the action's glyph, a bar,
  ## or a blank) and its text — the rows `shellRows` gives every front-end.
  ## A session whose shell has not started is a report, not a blank.
  result.pane = paneShell
  if vm.isNil:
    result.report = "the shell has no ViewModel; the session has not launched"
    result.root = viewText("shell.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var children = @[viewText("shell.status", vm.statusWords)]
  if vm.note.val.len > 0:
    children.add viewText("shell.note", vm.note.val)
  var cells: seq[seq[string]] = @[]
  for row in vm.shellRows(vm.screen.rows):
    let gutter =
      case row.mark
      of srmNone: ""
      of srmStart: vm.actions[row.action].actionGlyph
      of srmRange: actionBar()
    cells.add @[gutter, row.text]
  children.add viewTable("shell.rows", @["", "Output"], cells)
  if vm.state.val == sssIdle and vm.revision.val == 0:
    # Nothing started and nothing written: said, never a blank box.
    result.report = "the shell starts when the pane is shown"
  result.root = viewTreeNode("shell", "Shell", children, expanded = true)
  result.entries = entriesOf(result.root)

# ---------------------------------------------------------------------------
# Source — the sanctioned native escape
# ---------------------------------------------------------------------------

proc sourcePaneView*(medium: string): PaneView =
  ## The source pane, declared for ONE medium. See the header.
  result.pane = paneEditor
  result.native = medium
  result.root = nativeEscape("source", medium, "editor")
  result.entries = entriesOf(result.root)
  result.report = "the source pane is a native view; PLAT-3's admission test " &
                  "refused an Editor entry and PLAT-22 owns the GPUI one"

# ---------------------------------------------------------------------------
# The one door
# ---------------------------------------------------------------------------

proc fileTreeNode(vm: FilesystemVM; e: FilesystemEntryNode;
                  path: string): ViewNode =
  ## PLAT-50: a folder is open while the VM has it expanded
  ## (`FilesystemVM.isExpanded` — the desktop's Files click toggles it); the
  ## native hosts open every folder at load (`native_host.loadRecordingPanes`).
  var kids: seq[ViewNode] = @[]
  for i, c in e.children:
    kids.add fileTreeNode(vm, c, path & "." & $i)
  viewTreeNode(path, e.text, kids,
               expanded = kids.len > 0 and vm.isExpanded(e.path))

proc fileTreePaneView*(vm: FilesystemVM): PaneView =
  ## The REPLAY session's file tree: the recording's own source folders, a
  ## `Tree` with every folder open (a recording's source list is small, and a
  ## collapsed folder would hide the files a reader opened the pane for).
  ##
  ## PLAT-41 first filed this pane as an accepted exception, on the argument
  ## that a replay session has no file tree of its own; the desktop — the
  ## reference — draws the recording's sources in replay, which refutes it.
  result.pane = paneFileTree
  if vm.isNil:
    result.report = "the file tree has no ViewModel; the session has not " &
                    "launched"
    result.root = viewText("fileTree.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let root = vm.rootEntry.val
  if root.children.len == 0:
    result.report = "no source files have been loaded for this recording"
    result.root = viewText("fileTree.report", result.report)
    result.entries = entriesOf(result.root)
    return
  result.root = fileTreeNode(vm, root, "fileTree")
  result.entries = entriesOf(result.root)

# ---------------------------------------------------------------------------
# VCS — PLAT-47 deliverable 4
# ---------------------------------------------------------------------------

const VcsCommitsTitle* = "Commits"
  ## The caption of the commit history section.

proc vcsPaneView*(vm: VCSVM): PaneView =
  ## The VCS pane, from the desktop's own ViewModel (`VCSVM`, which the
  ## desktop's VCS panel draws): the branch, the working tree's changed files
  ## with their states — the desktop's `Working Tree (N)` section, one
  ## `<state> <path>` row each — and the commit history.
  ##
  ## Until PLAT-47 an accepted exception: a native front-end placed the pane
  ## and reported that it had no view. The host now fills a `VCSVM` through
  ## the platform's VCS facade (`vcs_vm.refreshFromFacade`, the parse the
  ## desktop reads `git status` with), so the pane shows the repository.
  result.pane = paneVcs
  if vm.isNil:
    result.report = "the VCS pane has no ViewModel; this front-end's host " &
                    "did not open a repository"
    result.root = viewText("vcs.report", result.report)
    result.entries = entriesOf(result.root)
    return
  if vm.deepReviewMode.val:
    # PLAT-54: a REVIEW — the desktop's review-mode panel: the header's
    # title and stats, then Changed Files with the dataset's own counts (an
    # evidence card opened from Agent Activity, or `--deepreview`).
    var rows: seq[ViewOption] = @[]
    for i, f in vm.changedFiles.val:
      var label = vcsStatusLabel(f.status) & " " & f.baseName
      if f.additions > 0: label.add " +" & $f.additions
      if f.deletions > 0: label.add " -" & $f.deletions
      if f.coverageText.len > 0: label.add "  " & f.coverageText
      rows.add ViewOption(id: "review-file-" & $i, label: label)
    var children = @[viewText("vcs.review.title", vm.headerTitle.val)]
    if vm.statsText.val.len > 0:
      children.add viewText("vcs.review.stats", vm.statsText.val)
    children.add viewText("vcs.review.changedFiles",
                          "Changed Files" & vm.changedFilesHeaderText())
    children.add(
      if rows.len == 0: viewText("vcs.review.empty", VCSNoChangedFilesText)
      else: viewList("vcs.review.files", rows))
    result.root = viewTreeNode("vcs", "VCS", children, expanded = true)
    result.entries = entriesOf(result.root)
    return
  if not vm.isGitRepo.val:
    let why = vm.errorMessage.val
    result.report = if why.len > 0: why else: "Not a git repository"
    result.root = viewText("vcs.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let files = vm.workingTreeFiles.val
  var fileRows: seq[ViewOption] = @[]
  for i, f in files:
    fileRows.add ViewOption(id: "file-" & $i, label: f.status & " " & f.path)
  let tree =
    if fileRows.len == 0: @[viewText("vcs.workingTree.clean", VCSCleanTreeText)]
    else: @[viewList("vcs.workingTree.files", fileRows)]
  var commitRows: seq[ViewOption] = @[]
  # PLAT-50 (K53): the commit a click opened lists the files it changed
  # under it (`commitFilesMap`), the desktop's accordion.
  let opened = vm.selectedCommitIndices.val
  for i, c in vm.commits.val:
    commitRows.add ViewOption(id: "commit-" & $i,
                              label: c.hash & " " & c.message)
    if opened == @[i]:
      for (index, files) in vm.commitFilesMap.val:
        if index == i:
          for fi, f in files:
            commitRows.add ViewOption(id: "commitfile-" & $i & "-" & $fi,
                                      label: "   " & f.status & " " & f.path)
  # The branch is the section's own caption, as the desktop's panel heads
  # its lists with it.
  result.root = viewCollapsible("vcs.branch", vm.currentBranch.val, @[
    viewCollapsible("vcs.workingTree",
                    VCSWorkingTreeTitle & " (" & $files.len & ")", tree,
                    expanded = true),
    viewCollapsible("vcs.commits",
                    VcsCommitsTitle & " (" & $commitRows.len & ")",
                    @[viewList("vcs.commits.list", commitRows)],
                    expanded = true)], expanded = true)
  result.entries = entriesOf(result.root)

proc ciPaneView*(vm: CiPanelVM): PaneView =
  ## CTFEAT-M4 (`CIP-AREQ2`, `CIP-AREQ3`). Narrow-column CodeTracer CI sidebar
  ## view projected directly from `CiPanelVM.displayRows` so GPUI and headless
  ## renderers show identical status glyphs, run hierarchy, and auth prompts.
  result.pane = paneCi
  if vm.isNil:
    result.report = "CodeTracer CI has no ViewModel; no host attached one"
    result.root = viewText("ci.report", result.report)
    result.entries = entriesOf(result.root)
    return
  var children = @[viewText("ci.headline", vm.headline.val)]
  if vm.authState.val in {casUnauthenticated, casError}:
    children.add viewText("ci.auth.message", vm.authError.val)
    children.add viewText("ci.auth.remedy", vm.authRemedy.val)
  else:
    let rows = vm.displayRows.val
    for i, row in rows:
      let prefix = repeat("  ", row.indentLevel) & row.statusGlyph & " "
      let right = if row.durationText.len > 0: " (" & row.durationText & ")" else: ""
      children.add viewText("ci.row." & $i, prefix & row.primaryLabel & right)
    if rows.len == 0:
      children.add viewText("ci.empty", "No CI runs.")
      result.report = "no CI runs"
  result.root = viewTreeNode("ci", "CI", children, expanded = true)
  result.entries = entriesOf(result.root)

const SequenceDiagramTitle* = "Sequence Diagram"
  ## The pane's caption: the desktop's component title
  ## (`sequence_diagram_binding.sequenceDiagramComponentJson`).

proc sequenceDiagramPaneView*(vm: SequenceDiagramVM): PaneView =
  ## The multi-process Sequence Diagram, from the session's
  ## `SequenceDiagramVM`: one line naming the participants (the processes,
  ## the desktop's lifeline headers), then the loaded window's messages, one
  ## row each — `<from> ───▶ <to> <topic>` — the selected one highlighted.
  ## A front-end that draws the pane natively (GPUI's
  ## `sequence_diagram_leaf`, the terminal's `sequence_diagram_view`) reads
  ## the same ViewModel; this is the portable reading of it.
  result.pane = paneSequenceDiagram
  if vm.isNil:
    result.report = "the Sequence Diagram has no ViewModel; the session " &
                    "has not built its panes"
    result.root = viewText("sequenceDiagram.report", result.report)
    result.entries = entriesOf(result.root)
    return
  let participants = vm.participants.val
  proc nameOf(i: int): string =
    if i >= 0 and i < participants.len: participants[i].label else: "?"
  var names: seq[string] = @[]
  for p in participants:
    names.add p.label
  var children = @[viewText("sequenceDiagram.participants",
                            $participants.len & " participants: " &
                            names.join(", "))]
  if vm.errorMessage.val.len > 0:
    children.add viewText("sequenceDiagram.error", vm.errorMessage.val)
  var rows: seq[ViewOption] = @[]
  var highlight = 0
  let selected = vm.selectedEdgeIndex.val
  for i, e in vm.windowEdges.val:
    var targets: seq[string] = @[]
    for t in e.toParticipants:
      targets.add nameOf(t)
    let arrow = if targets.len > 0: " ───▶ " & targets.join(", ") else: ""
    var label = nameOf(e.fromParticipant) & arrow & " " & e.topic
    if e.label.len > 0: label.add " · " & e.label
    rows.add ViewOption(id: "sequenceDiagram.edge-" & $e.index, label: label)
    if selected.isSome and selected.get == e.index:
      highlight = i
  if rows.len > 0:
    children.add viewList("sequenceDiagram.edges", rows, highlight)
  else:
    children.add viewText("sequenceDiagram.empty",
      if vm.loading.val: "Loading sequence window..."
      else: "No sequence events in window")
    result.report = "no sequence events"
  result.root = viewTreeNode("sequenceDiagram", SequenceDiagramTitle,
                             children, expanded = true)
  result.entries = entriesOf(result.root)

proc paneView*(kind: PaneKind; vm: ViewModel; budget: Budget;
               medium: string): PaneView =
  ## **The ONE entry point a front-end calls.**
  ##
  ## Exhaustive over `PaneKind` with no `else`, for `headless_app.paneViewModel`'s
  ## own reason: a pane added to the enum without a view is a name nothing
  ## renders, and the compiler is what says so.
  case kind
  of paneState: statePaneView(StateVM(vm), budget)
  of paneCalltrace: calltracePaneView(CalltraceVM(vm))
  of paneEventLog: eventLogPaneView(EventLogVM(vm))
  of panePointList: tracepointsPaneView(PointListVM(vm))
  of paneEditor: sourcePaneView(medium)
  # PLAT-41 — five newly expressed.
  of paneDebugControls: debugControlsPaneView(DebugControlsVM(vm))
  of paneFlow: flowPaneView(FlowVM(vm))
  of paneSearch: searchPaneView(SearchResultsVM(vm))
  of paneScratchpad: scratchpadPaneView(ScratchpadVM(vm))
  of paneShell: shellPaneView(ShellVM(vm))
  of paneFileTree: fileTreePaneView(FilesystemVM(vm))
  # PLAT-41 — the ACCEPTED EXCEPTION, named with its reason.
  # PLAT-56: the window's build — not the replay session's, which owns
  # none (`headless_app.paneViewModel` answers nil); the front-end attaches
  # its `BuildVM`, as it attaches Problems' `ErrorsVM`.
  of paneBuildOutput: buildOutputPaneView(BuildVM(vm))
  # PLAT-47 deliverable 4.
  of paneVcs: vcsPaneView(VCSVM(vm))
  # PLAT-52.
  of paneTerminalOutput: terminalOutputPaneView(TerminalOutputVM(vm))
  # PLAT-53.
  of paneTestResults: testResultsPaneView(TestResultsVM(vm))
  # PLAT-54.
  of paneAgentActivity: agentActivityPaneView(AgentActivityVM(vm))
  # PLAT-55.
  of paneProblems: problemsPaneView(ErrorsVM(vm))
  # PLAT-58.
  of paneRequests: requestsPaneView(RequestPanelVM(vm))
  # PLAT-60.
  of paneLowLevelCode: lowLevelCodePaneView(LowLevelCodeVM(vm))
  # PLAT-63.
  of paneVerification: verificationPaneView(VerificationVM(vm))
  # PLAT-62 drew the last of PLAT-45's desktop panes, whose report arm
  # (an accepted exception: placed, and said not drawn) stood here.
  of paneConstraints: constraintsPaneView(ConstraintsVM(vm))
  # PLAT-59.
  of paneVideoPlayer: videoPlayerPaneView(VideoPlayerVM(vm))
  of panePixelHistory: pixelHistoryPaneView(PixelHistoryVM(vm))
  of paneShaderDebug: shaderDebugPaneView(ShaderDebugVM(vm))
  # Editor-Hosted-Front-Ends §E15.
  of paneMacroExpansion: macroExpansionPaneView(MacroExpansionVM(vm))
  # CTFEAT-M4 (`CIP-AREQ2`, `CIP-AREQ3`).
  of paneCi: ciPaneView(CiPanelVM(vm))
  of paneSequenceDiagram: sequenceDiagramPaneView(SequenceDiagramVM(vm))
