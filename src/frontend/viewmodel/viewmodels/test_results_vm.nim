## NOT-A-TEST-LANE-FILE: this is the Test Results pane's VIEWMODEL —
## production frontend code named after the test results it models, which is
## why its basename matches the guard's `test_*` name arm. It imports no
## `unittest` and declares no `suite`/`test` block. Its behaviour IS asserted,
## by the five `ns9_test_results_*` cases in
## `src/frontend/viewmodel/tests/unit/test_ns9_panes_vm.nim`, which the
## `vm-unit` and `vm-unit-js` lanes run.

## TestResultsVM — reactive state for the Test Results pane (`Content.TestResults`).
##
## ## It invents no model
##
## Two already existed and neither had a pane:
##
##   * WHAT TESTS EXIST — `TestCatalog` / `TestItem` from
##     `src/ct_test/contracts.nim`, the `ct test` discovery contract. Produced
##     on the desktop by `ct test discover`, and in a browser by
##     `ct_test/frameworks/noir_test_syntax.noirCatalogFromSources` over the
##     bundled template's sources. Both produce the SAME selectors, and
##     `ci/test/noir-template-toolchain.sh` compares them against `nargo test`'s
##     own names rather than taking it on trust.
##   * WHAT A RUN SAID — `TestRunSummary` / `TestRunRow` from
##     `test_run_summary_vm.nim`, already folded from `TestEvent`s by
##     `ingestTestEvent`, already rendered by the Agent Activity pane, and
##     already fed by a second producer (`verification_report.toTestEvents`).
##
## This VM is the JOIN of the two, and the join is the pane's whole idea:
## a catalog item with no run row is a test that EXISTS AND HAS NOT RUN, which
## is the state the first screen is in and which neither model can express
## alone. `TestRunOutcome` deliberately has no "not run" member — it is a
## projection of a run, and a run cannot contain a test it never started — so
## adding one would have corrupted the model for the Agent Activity pane that
## shares it. The absence lives here instead, as an `Option`.
##
## ## Why `runAbsence` is a first-class field
##
## A pane that lists five tests and a Run button that does nothing is worse
## than one that says why. So `runAbsence` carries the sentence and the view
## shows it. §1b.3 step 6's rule, applied to a pane: "a plain statement of what
## was asked for and could not be found."
##
## WHAT IT NO LONGER SAYS. Until the `test` operation landed in the Noir wasm
## module this field carried a permanent paragraph — a browser has no `nargo`,
## the worker dispatches exactly `compile` and `trace`, running is unavailable.
## Every clause of that is now false: `nv_test_vfs` is an export of
## `noir_wasm.wasm`, the worker routes `test` to it, and `nargo::ops::run_test`
## reaches the verdicts. The field stays because a deployment that delivered no
## compiler module still cannot run tests and still owes a sentence saying so —
## but it is now a statement about a PARTICULAR deployment, computed by
## `ui/web_noir_build.noirTestRunAbsence`, rather than a claim about the
## product. Prose asserting an absence that has been filled teaches a user the
## product is less capable than it is, which is the mirror image of a dead
## affordance.
##
## ## A RUN THAT FAULTED IS A THIRD STATE, and it used to be invisible
##
## Three things can be true after the ▶ is pressed: the run is going, the run
## reported verdicts, or the run FAULTED before it reported any. Only the first
## two had a rendering, so the third fell through to the fourth arm of
## `headlineFor` and painted "5 tests, not run yet" — byte-identical to the
## pane before the click, which is what a user reads as a button that did
## nothing. It is the same felt symptom as the spinner that never settled,
## surviving in a quieter form after the control itself was proven live.
##
## The information was never missing; only its rendering was. A refused or
## faulted run reaches this pane as `noir_test_run.noirTestRunEvents`'
## `run-started` / `diagnostic` / `run-finished` stream, and `ingestTestEvent`
## files a diagnostic carrying no `testId` under `TestRunSummary.diagnostics` —
## the RUN-LEVEL diagnostics, as distinct from a row's. The BUILD pane was
## already showing those same lines while this pane showed none of them.
##
## So `runFailureLines` reads them back out and `headlineFor` gains an arm
## before the not-run one. The precedence matters and is not arbitrary: a run
## that produced rows AND a run-level diagnostic keeps the counts as its
## headline, because "2 passed, 1 failed" is the more specific true statement
## and the diagnostic is still rendered beneath. The new arm fires only when
## there are NO rows — precisely the case where the pane would otherwise claim
## nothing ran when something did and failed.
##
## ## `runTests` is the affordance the absence used to stand in for
##
## Installed by the host, exactly as `BuildVM.runBuild` is
## (`ui_js` points it at `web_noir_build.startNoirTests` on the web arm and the
## Electron arm may point it elsewhere). Nil means no host installed one, and
## the view renders the button disabled rather than absent — a Run control that
## vanishes is indistinguishable from a pane that has no such feature.
##
## ## THE TWO PER-ROW CONTROLS, and why they are two and not one
##
## A row is not a status line; it is an entry point into its own recorded
## execution (Noir-Studio.md §9.1). Two DIFFERENT things a reader wants from
## one, and they are not the same action under two names:
##
##   * **REFRESH THE RECORDING** (`⟳`) — execute this test again and keep the
##     new recording. Does NOT navigate. The reader stays in the pane, which is
##     what makes it usable on a row you are not finished reading.
##   * **OPEN THE RECORDING** (`⏵`) — enter the recording that ALREADY EXISTS.
##     Executes nothing. This is the whole point: the recording is already
##     there, so entering it must cost a click and not a compile.
##
## Holding **Shift** turns the second into *refresh the recording and open it*
## — the combined gesture, for the common case where you changed the test and
## want to step through the new run.
##
## And when there is NO recording, the second button means *record and open*.
## That is not a special case bolted on: `openButtonMode` orders its arms so it
## falls out — with nothing to reuse, `obmOpenExisting` is simply unreachable,
## and Shift changes nothing because there is nothing for it to change. What
## does NOT fall out, and is written by hand, is the LABEL: "Open the
## recording" over a button about to spend ten seconds compiling is a lie, so
## the title says "Record this test and open the recording" instead.
##
## ## `shiftHeld` is a Signal, and that is the discoverability fix
##
## A modifier nobody can see is a capability that is present, correct and never
## reached — this campaign's signature defect. Three things follow from making
## the modifier a piece of reactive VM state rather than a field read off the
## click event:
##
##   1. **The tooltip changes while Shift is held**, not when the pointer next
##      moves. A title computed at mouseover would be STALE EXACTLY WHEN IT
##      MATTERS: the user is already hovering the button when they reach for
##      Shift, so a mouseover-time read never fires and the tooltip goes on
##      describing the unshifted action right up until the shifted one happens.
##   2. **The button's affordance changes too** — `shift-armed` in the class and
##      a different glyph — so the modifier is visible and not merely readable.
##   3. **The title and the click cannot disagree.** `openButtonMode` is ONE
##      pure function and the tooltip, the class, the glyph and the click
##      handler are all consumers of it. A view that read `ev.shiftKey` at click
##      time would have two sources of truth for one decision, and a tooltip
##      that promised one action while the handler performed the other is worse
##      than either action alone.
##
## The unshifted tooltip also NAMES the modifier, so a user who never presses
## Shift can still find out the combined action exists.
##
## ## The two buttons have DIFFERENT absences, and collapsing them would be a lie
##
## Refreshing needs the runner: it is blocked while a run is in flight, blocked
## by whatever `runAbsence` says about this deployment, and blocked when no host
## installed a recorder.
##
## Opening an EXISTING recording needs none of that. It executes nothing, so a
## run in flight is not an obstacle; and a deployment with no compiler module
## cannot make a recording but can certainly replay one it already has. Greying
## `⏵` out for `runAbsence` would be a control that is dead for a reason which
## does not apply to it — the same defect shape as one that is dead for no
## stated reason at all.

import std/[options, strutils, tables]

import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ../../../ct_test/contracts
import ../keymap/scope_path
import test_run_summary_vm
import table_fit
import trace_open

export test_run_summary_vm, table_fit, trace_open, scope_path

type
  RunTestsProc* = proc(): string
    ## The host's runner, named so a `Signal` of it can be created carrying
    ## `nil` — an untyped `nil` gives `createSignal` nothing to infer from.
    ##
    ## IT ANSWERS A SENTENCE, and the return type is the fix rather than a
    ## convenience. It was `proc()`, so a host that took the call and then
    ## declined it had nowhere to say so: `ui_js` installed
    ## `web_noir_build.startNoirTests`, whose first three lines are
    ## `report("test-ignored", "reason=already-running")`,
    ## `report("test-refused", "reason=no-project")` and
    ## `report("test-refused", "reason=no-build-vm")` — each of which writes one
    ## line to the browser console and RETURNS. `canRun` is true in all three
    ## states (they are not `runAbsence`, they are not `inFlight`), so the ▶ was
    ## enabled, took the click, and produced nothing a user could see.
    ##
    ## "" means the run was dispatched. Anything else is why it was not, and
    ## `startRun` files it where the pane already paints such things.
    ##
    ## A `string` and not a `bool`: "it refused" and "it refused BECAUSE" are
    ## different products, and a bool would have let every caller re-invent a
    ## sentence the host was already holding.

  TestRowActionProc* = proc(testId: string; selector: string)
    ## One row's action, as the host implements it. Named for `RunTestsProc`'s
    ## reason: a `Signal` of it must be constructible carrying nil.
    ##
    ## BOTH IDENTITIES ARE PASSED. The pane joins on `testId` and the runner
    ## takes `selector` (`nargo test --exact`'s string); a host that had only
    ## one of them would have to re-derive the other, and the derivation is
    ## exactly what `noirRunTestId` exists to keep in one place.

  TestFreshness* = enum
    ## `codetracer test` incremental staleness verdict for one test row
    ## (`Test-Results-Pane.md` TR-AREQ1).
    tfUnrecorded = "unrecorded"
      ## No recording exists yet for this test.
    tfFresh = "fresh"
      ## An up-to-date recording exists; activating the smart button enters it
      ## directly without re-running the test or spawning a recorder.
    tfStale = "stale"
      ## Underlying code or inputs changed since the last recording (or the
      ## incremental engine failed safe to re-run); activating the smart button
      ## re-records the test and immediately enters the new trace.

  TestStalenessVerdict* = object
    freshness*: TestFreshness
    reason*: string
      ## Human-readable reason when stale (e.g. changed functions from
      ## `ct_test/incremental/engine.decide`), or "".

  TestFreshnessRef* = object
    testId*: string
    freshness*: TestFreshness
    reason*: string

  TestStalenessCheckProc* = proc(row: TestResultsRow): TestStalenessVerdict
    ## Host-supplied staleness query backed by `codetracer test`'s incremental
    ## engine (`TR-AREQ1`). Called on refresh and right before a smart-button
    ## activation so edits made immediately prior to click never produce a
    ## false skip.

  TestGoToSourceProc* = proc(file: string; line: int): string
    ## Navigate the editor to the test's definition (`file` and 1-based `line`).
    ## Returns "" on success or a human-readable refusal sentence.

  TestDeleteRecordingProc* = proc(testId: string; recordingId: string): string
    ## Delete the cached recording on the host side (disk store / retention
    ## table / incremental cache). Returns "" on success or a refusal sentence.

  TestShortcutResolver* = proc(operation: string): string
    ## Live keymap-router chord lookup for a catalogued operation name in
    ## `pane:testResults` scope (`TR-AREQ3`, matching `DM-AREQ5`). Returns ""
    ## when unbound.

  TestRowMenuAction* = enum
    ## Every per-test operation exposed in the test row's right-click context
    ## menu (`Test-Results-Pane.md` TR-AREQ2 / TR-AREQ3), in canonical order.
    trmSmartOpenOrRecord = "smart-open-or-record"
    trmRerecord = "rerecord"
    trmEnterLastRecording = "enter-last-recording"
    trmRunWithoutRecording = "run-without-recording"
    trmOpenInCurrentTab = "open-in-current-tab"
    trmGoToSource = "go-to-source"
    trmDeleteRecording = "delete-recording"

  TestRowMenuItem* = object
    ## Front-end-agnostic descriptor for one row of the test row context menu.
    ## Unavailable actions stay visible with `enabled = false` and a non-empty
    ## `disabledReason` (`TR-AREQ2`); every item carries its live router chord
    ## in `shortcut` (`TR-AREQ3`).
    action*: TestRowMenuAction
    operation*: string
    label*: string
    shortcut*: string
    enabled*: bool
    disabledReason*: string

  TestRecordingRef* = object
    ## THAT a recording exists for a test, and WHICH ONE — never the recording
    ## itself.
    ##
    ## The trace document is megabytes and lives with the host that produced it
    ## (`ui/web_noir_build`'s retention table on the web arm). What the pane
    ## needs is only enough to say "there is one", to label it, and to let a
    ## check tell one recording from another. `recordingId` is that last part
    ## and it is the load-bearing field: it is the DISCRIMINATOR a gate reads to
    ## prove that pressing `⏵` opened the recording that was already there
    ## rather than quietly making a new one.
    testId*: string
    recordingId*: string
    recordedAtText*: string
      ## Local wall-clock text, for the tooltip. Human-facing only — nothing
      ## compares two of these, because a clock is not an identity.

  OpenButtonMode* = enum
    ## What `⏵` will do if it is pressed RIGHT NOW.
    ##
    ## ONE PURE FUNCTION, FOUR CONSUMERS: the title, the class, the glyph and
    ## the click handler all read `openButtonMode`, so a tooltip that promises
    ## one action while the handler performs another is not expressible.
    obmOpenExisting = "open-existing"
      ## A recording exists and Shift is not held. Enters it. EXECUTES NOTHING,
      ## which is the property the whole control exists for.
    obmRefreshAndOpen = "refresh-and-open"
      ## A recording exists and Shift IS held. Records again, then enters the
      ## NEW recording. The recording id afterwards must differ.
    obmRecordAndOpen = "record-and-open"
      ## No recording exists, so there is nothing to reuse and Shift is
      ## irrelevant. Records, then enters. The label says so rather than saying
      ## "open".

  TestTab* = object
    ## Which session tab a test's recording was last placed in
    ## (`Test-Results-Pane.md` §9.2). `tab` is the front-end's own id for the
    ## tab (the desktop's `ReplaySession.id`, a native `HeadlessSessionId`).
    testId*: string
    tab*: int
    recordingId*: string

  TestTabPlacementKind* = enum
    ## Where a test's recording goes (§9.1).
    ttpNewTab = "new-tab"
      ## A new session tab — the default.
    ttpShowTab = "show-tab"
      ## The test's own tab already shows this recording: switch to it.
    ttpReplaceTab = "replace-tab"
      ## `tab`'s session is replaced in place (its backend stopped, its
      ## position kept): the test's own tab with an older recording (rule 4),
      ## or the current tab when that is the destination and it is a replay.

  TestTabPlacement* = object
    kind*: TestTabPlacementKind
    tab*: int
      ## The tab to show or replace; -1 for a new tab.

  TestResultsRowState* = enum
    ## What the pane knows about one test. `trsNotRun` is the state the join
    ## exists to produce and is not expressible in `TestRunOutcome`.
    trsNotRun = "not-run"
    trsRunning = "running"
    trsPassed = "passed"
    trsFailed = "failed"
    trsSkipped = "skipped"
    trsErrored = "errored"
    trsCancelled = "cancelled"

  TestResultsRow* = object
    testId*: string
    ## `selector` is the runner's fully-qualified name (`utils::test_x`), the
    ## string `nargo test --exact` takes. Kept beside the display name because
    ## the row's action needs it and the label must stay short.
    selector*: string
    name*: string
    file*: string
    line*: int
    state*: TestResultsRowState
    durationMs*: int
    message*: string
    recordingId*: string
      ## The recording this row can be entered into, or "" for none.
      ##
      ## CARRIED ON THE ROW rather than looked up by the view, so that the
      ## thing the buttons decide on and the thing a check reads off the DOM
      ## are the same value. The view paints it into `data-ct-recording-id`,
      ## which is what makes "did pressing ⏵ re-execute?" answerable by
      ## comparing two strings instead of by watching for a spinner.
    recordedAtText*: string
      ## When that recording was made, in local wall-clock text, or "".
    freshness*: TestFreshness
      ## `codetracer test` freshness/staleness state (`TR-AREQ1`): `tfUnrecorded`
      ## when `recordingId == ""`, `tfFresh` when up-to-date, `tfStale` when
      ## source/inputs changed since recording.
    staleReason*: string
      ## Why the recording is stale (from `codetracer test` incremental logic),
      ## or "" when fresh/unrecorded.

  TestResultsVM* = ref object of ViewModel
    # -- Mutable state --
    catalog*: Signal[seq[TestItem]]
    summary*: Signal[TestRunSummary]
    runAbsence*: Signal[string]
      ## Why a run cannot be started here, or "" when it can.
    projectName*: Signal[string]
    inFlight*: Signal[bool]
      ## A run this pane started is still going.
      ##
      ## SEPARATE FROM `summary.inProgress`, which is derived from the event
      ## stream's open scopes. The two answer different questions and the gap
      ## between them is the whole first second of a run: a click dispatches a
      ## `start` to a worker that has 16 MB to fetch and instantiate before it
      ## emits `run-started`, and in that window `summary.inProgress` is false
      ## while a run is very much happening. A button that re-enabled there
      ## would let a user queue a second suite over the first.

    runTests*: Signal[RunTestsProc]
      ## Start a run. Nil when no host installed one; see the header.
      ##
      ## A SIGNAL, and not the plain `proc()` field it was, because the host
      ## installs it LATE. `ui_js` points it at `web_noir_build.startNoirTests`
      ## when the Noir surface comes up, which is after the pane has mounted
      ## and after `runButtonClass`/`runButtonTitle` have already been read
      ## against a nil runner. A plain field is invisible to the reactive
      ## graph, so that install re-rendered nothing and the pane kept painting
      ## the disabled button and "No host in this build can run the tests"
      ## over a runner that was by then installed and working — a dead
      ## affordance whose deadness is a lie about the product.
      ##
      ## Every other input to `canRun` (`runAbsence`, `inFlight`) is already a
      ## Signal; this was the one that was not, so it was also the one that
      ## could not re-render.

    recordings*: Signal[seq[TestRecordingRef]]
      ## Which tests have a recording that can be entered.
      ##
      ## SURVIVES `beginRun` AND `clearRun`, deliberately, and that is the
      ## difference between this and `summary`. A `TestRunSummary` describes ONE
      ## run and is blanked when the next starts; a recording is an artefact
      ## that outlives the run that made it, and blanking it would mean every
      ## row lost its `⏵` the instant anyone pressed ▶ — the recording still on
      ## disk, the only way back to it gone.

    shiftHeld*: Signal[bool]
      ## Whether Shift is down RIGHT NOW.
      ##
      ## Driven by document-level keydown/keyup, not by a click event's
      ## `shiftKey`. See the header: this is what lets the tooltip and the
      ## button's own appearance change while the pointer is already resting on
      ## it, and what keeps the promise and the action a single decision.

    openSetting*: Signal[TraceOpenPolicy]
      ## The workspace's `replay-open-in` setting (§9.3): where a recording
      ## opens when no modifier is held. `topNewTab` unless the host read
      ## otherwise.
    redirectHeld*: Signal[bool]
      ## Whether the redirect modifier (Ctrl, Cmd on macOS) is down RIGHT NOW
      ## — `shiftHeld`'s twin, for the same reason: the title changes while
      ## it is held, and the press reads the same Signal the title did.
    redirectKeyName*: string
      ## How the titles name that modifier: "Ctrl", or "Cmd" on macOS.
    currentTab*: Signal[int]
      ## The front-end's current session tab, -1 when there is none.
    currentTabReplaceable*: Signal[bool]
      ## Whether that tab may be replaced by a replay: a replay session.
      ## False for an editing session (rule 3) and when there is no tab.
    sessionTabsShown*: Signal[bool]
      ## Whether this front-end has session tabs at all (the terminal's `ct
      ## edit` and the GPUI Edit window do not, §8.3).
    testTabs*: Signal[seq[TestTab]]
      ## Which tests have a tab (§9.2), one entry per test, one test per tab.
    selectedTestId*: Signal[string]
      ## The selected row's test (§9.3): what the palette's **Tests: Run** /
      ## **Tests: Run in Current Tab** act on. Natively the keyboard reach's
      ## selection, on the desktop a click on the row. "" for none.
    hasCommandPolicy*: bool
    commandPolicy*: TraceOpenPolicy
      ## The palette pair's destination, HELD FOR ONE DISPATCH
      ## (`runTestIn`): `effectiveOpenPolicy` answers it while it is held,
      ## so the host captures the command's destination exactly as it
      ## captures a press's. Plain fields, not Signals — nothing draws them.

    refreshRecording*: Signal[TestRowActionProc]
      ## Record this test again and KEEP THE RESULT WITHOUT NAVIGATING.
    openExistingRecording*: Signal[TestRowActionProc]
      ## Enter the recording that already exists. Must execute nothing.
    recordAndOpenRecording*: Signal[TestRowActionProc]
      ## Record this test and then enter the recording that produces.
    runSingleTest*: Signal[TestRowActionProc]
      ## Run this single test for a pass/fail verdict without recording a trace
      ## (`TR-AREQ2`: "Run Without Recording").
    goToTestSource*: Signal[TestGoToSourceProc]
      ## Jump the editor to this test's source definition (`TR-AREQ2`).
    deleteRecording*: Signal[TestDeleteRecordingProc]
      ## Delete the cached recording for this test on the host (`TR-AREQ2`).
    freshness*: Signal[seq[TestFreshnessRef]]
      ## Per-test staleness verdicts reported by `codetracer test` (`TR-AREQ1`).
    stalenessChecker*: Signal[TestStalenessCheckProc]
      ## Optional live staleness evaluator backed by `ct_test/incremental/engine`.
    shortcutResolver*: Signal[TestShortcutResolver]
      ## Live keymap-router lookup for context-menu shortcut hints (`TR-AREQ3`).

    # -- Derived state --
    rows*: Memo[seq[TestResultsRow]]
    isEmpty*: Memo[bool]
    headline*: Memo[string]
    runFailure*: Memo[seq[string]]
      ## The run-level diagnostics of the last settled run, or empty.
      ##
      ## RENDERED WHETHER OR NOT THERE ARE ROWS, unlike the headline's failed
      ## arm. A run that reported two verdicts and then faulted has both a
      ## count worth showing and a fault worth showing, and the headline can
      ## only carry one of them.

proc stateFromOutcome*(outcome: TestRunOutcome): TestResultsRowState =
  case outcome
  of troRunning: trsRunning
  of troPassed: trsPassed
  of troFailed: trsFailed
  of troSkipped: trsSkipped
  of troErrored: trsErrored
  of troCancelled: trsCancelled

proc shortName*(selector: string): string =
  ## The last `::` segment — what §1a's mock-up shows in the pane
  ## (`test_main`, not `hello_noir::tests::test_main`). The module path is
  ## still in `selector`, so nothing is lost.
  let idx = selector.rfind("::")
  if idx < 0: selector else: selector[idx + 2 .. ^1]

proc recordingFor*(recordings: seq[TestRecordingRef];
                   testId: string): TestRecordingRef =
  ## The recording held for `testId`, or a zeroed one.
  ##
  ## A LINEAR SCAN over a project's test list, and a `Table` here would buy
  ## nothing: the catalog this searches is the same one `joinRows` is already
  ## walking, and both are the length of a Noir project's `#[test]` count.
  for recording in recordings:
    if recording.testId == testId:
      return recording
  TestRecordingRef()

proc freshnessFor*(entries: seq[TestFreshnessRef];
                   testId: string): Option[TestFreshnessRef] =
  for entry in entries:
    if entry.testId == testId:
      return some(entry)
  none(TestFreshnessRef)

proc resolvedFreshness(recordingId: string;
                       entry: Option[TestFreshnessRef]):
    tuple[freshness: TestFreshness; reason: string] =
  if recordingId.len == 0:
    return (tfUnrecorded, "")
  if entry.isSome:
    let f = entry.get
    if f.freshness == tfUnrecorded:
      return (tfStale, if f.reason.len > 0: f.reason else: "recording freshness unknown")
    return (f.freshness, f.reason)
  (tfFresh, "")

proc joinRows*(items: seq[TestItem]; summary: TestRunSummary;
               recordings: seq[TestRecordingRef] = @[];
               freshnessEntries: seq[TestFreshnessRef] = @[]):
    seq[TestResultsRow] =
  ## Catalog ∪ run ∪ recordings ∪ freshness, keyed by the runner's own test id.
  ##
  ## The catalog is the ORDER, because it is the stable one: a run reports
  ## tests as they finish, which on a parallel runner is arrival order and
  ## changes between runs. A pane whose rows reshuffle on every run is one a
  ## reader cannot keep their place in.
  ##
  ## Rows the run reported that the catalog does not have are appended rather
  ## than dropped. That is not defensive padding — it is the honest rendering
  ## of a real disagreement (a stale catalog, or a runner that generates tests)
  ## and hiding it would make the pane quietly wrong.
  var byId = initTable[string, TestRunRow]()
  for row in summary.rows:
    byId[row.testId] = row

  var seen = initTable[string, bool]()
  for item in items:
    seen[item.id] = true
    let recording = recordings.recordingFor(item.id)
    let (fresh, reason) = resolvedFreshness(recording.recordingId,
                                            freshnessEntries.freshnessFor(item.id))
    if byId.hasKey(item.id):
      let row = byId[item.id]
      result.add TestResultsRow(
        testId: item.id, selector: item.selector,
        name: shortName(item.selector),
        file: item.file, line: item.range.startLine,
        state: stateFromOutcome(row.outcome),
        durationMs: row.durationMs, message: row.output.strip(),
        recordingId: recording.recordingId,
        recordedAtText: recording.recordedAtText,
        freshness: fresh, staleReason: reason)
    else:
      result.add TestResultsRow(
        testId: item.id, selector: item.selector,
        name: shortName(item.selector),
        file: item.file, line: item.range.startLine,
        state: trsNotRun, durationMs: 0, message: "",
        recordingId: recording.recordingId,
        recordedAtText: recording.recordedAtText,
        freshness: fresh, staleReason: reason)

  for row in summary.rows:
    if seen.hasKey(row.testId): continue
    let recording = recordings.recordingFor(row.testId)
    let (fresh, reason) = resolvedFreshness(recording.recordingId,
                                            freshnessEntries.freshnessFor(row.testId))
    result.add TestResultsRow(
      testId: row.testId, selector: row.testId,
      name: displayName(row.testId), file: "", line: 0,
      state: stateFromOutcome(row.outcome),
      durationMs: row.durationMs, message: row.output.strip(),
      recordingId: recording.recordingId,
      recordedAtText: recording.recordedAtText,
      freshness: fresh, staleReason: reason)

const RunFailedHeadline* = "run failed, no tests ran"
  ## The headline for a run that faulted before any test reported.
  ##
  ## Spelled as a constant because two renderers and the checks both name it,
  ## and because the WHOLE POINT is that this string is not either of the two
  ## it used to be confused with: it is not "5 tests, not run yet" (which
  ## asserts the tests never started) and it is not `summaryText`'s "N passed"
  ## (which asserts they finished).

const NoTestsHeadline* = "no tests found"
  ## The headline's last arm. The desktop pane does not draw it: there the
  ## centred `EmptyStateText` is the empty pane's one message (D-78).

proc runFailureLines*(summary: TestRunSummary): seq[string] =
  ## What a settled run said when it could not run any tests.
  ##
  ## These are `TestRunSummary.diagnostics` — the diagnostics the runner
  ## emitted with NO `testId`, which `ingestTestEvent` files at run level
  ## precisely because they belong to the run rather than to any one test. A
  ## wasm module that is absent, a crate that would not elaborate, a worker
  ## that faulted: all three arrive here and none of them has a test to hang
  ## off.
  ##
  ## EMPTY WHILE IN FLIGHT, deliberately. A run that has emitted its first
  ## diagnostic and not yet finished is still a run in progress, and reporting
  ## it as a failure would make the pane flip to a verdict it has not reached.
  ## `inProgress` is the same gate `headlineFor`'s first arm uses, so the two
  ## cannot disagree about whether the run is over.
  if summary.inProgress:
    return @[]
  for diagnostic in summary.diagnostics:
    if diagnostic.message.len > 0:
      result.add diagnostic.message

proc headlineFor*(items: seq[TestItem]; summary: TestRunSummary;
                  absence: string): string =
  ## The one line above the rows. It says what is true, in this order of
  ## precedence: a run is happening; a run happened and reported tests; a run
  ## happened and FAULTED; tests exist but have not run; there are no tests.
  if summary.inProgress:
    return "running…"
  if summary.rows.len > 0:
    return summaryText(summary)
  if runFailureLines(summary).len > 0:
    # A RUN HAPPENED AND FAILED, and this arm is the whole of the fix for a
    # pane that answered a faulted run with the sentence it had shown before
    # the click. It sits above the not-run arms because "these tests have not
    # run yet" is FALSE here — an attempt was made and it failed — and below
    # the rows arm because a run that got as far as verdicts has something
    # more specific to say.
    return RunFailedHeadline
  if items.len == 0:
    return NoTestsHeadline
  let plural = if items.len == 1: " test" else: " tests"
  if absence.len > 0:
    return $items.len & plural & ", not run"
  $items.len & plural & ", not run yet"

proc setCatalog*(vm: TestResultsVM; catalog: TestCatalog) =
  vm.catalog.val = catalog.items

proc setRunAbsence*(vm: TestResultsVM; reason: string) =
  vm.runAbsence.val = reason

proc setRunTests*(vm: TestResultsVM; runner: RunTestsProc) =
  ## Install the host's runner. A WRITE TO THE GRAPH, which is the point: the
  ## install happens after the pane has mounted, and the button's class and
  ## title must be recomputed against it rather than left at the verdict they
  ## reached while it was nil.
  vm.runTests.val = runner

proc canRun*(vm: TestResultsVM): bool =
  ## Whether the ▶ does anything: a host installed a runner, this deployment
  ## stated no reason it cannot, and nothing is already in flight.
  not vm.runTests.val.isNil and vm.runAbsence.val.len == 0 and not vm.inFlight.val

proc beginRun*(vm: TestResultsVM) =
  ## Called by the host at the moment it dispatches, before any event arrives.
  ## Clears the previous run — a pane that kept the last verdicts under a
  ## button that had visibly been pressed is one a user reads as "it passed".
  vm.summary.val = TestRunSummary()
  vm.inFlight.val = true

proc endRun*(vm: TestResultsVM) =
  ## Called by the host when the run settles, however it settled.
  vm.inFlight.val = false

proc noteRunRefusal*(vm: TestResultsVM; message: string) =
  ## An attempt was made and the host declined it. Say so, where a user looks.
  ##
  ## FILED AS A RUN-LEVEL DIAGNOSTIC, so it renders in the pane's existing
  ## `.test-results-failure` block — the surface that already exists for "an
  ## attempt was made and it did not work", and which the view unhides the
  ## moment `runFailure` is non-empty. Nothing new is painted and no second
  ## place to look is invented.
  ##
  ## SPECIFICALLY NOT `setRunAbsence`. `runAbsence` means "this DEPLOYMENT
  ## cannot run tests" and greys the ▶ and every row's `⟳`; a transient
  ## refusal written there would turn one declined click into a standing claim
  ## about the bundle. See `noteRowActionRefusal`, which files per-row
  ## refusals here for the same reason and now shares this proc so the two
  ## cannot drift.
  if message.len == 0:
    return
  var current = vm.summary.val
  current.diagnostics.add TestRunDiagnostic(
    severity: "error", message: message)
  vm.summary.val = current

proc startRun*(vm: TestResultsVM) =
  ## The view's click handler. Guarded here rather than in the view so the mock
  ## and web renderers cannot disagree about when the button is live.
  ##
  ## AND THE HOST'S ANSWER IS RENDERED. `canRun` is what this pane knows —
  ## a runner is installed, the deployment stated no reason, nothing is in
  ## flight — and it is not everything the HOST knows. `web_noir_build`
  ## declines a dispatch when a Build is already running, when no project is
  ## open and when the producer is nil, and `canRun` is true in all three. Those
  ## refusals used to reach a `console.log` and stop there: the button was
  ## enabled, the click was taken, and the pane did not move. So the runner's
  ## sentence is filed rather than discarded, and the click always ends in
  ## something a user can see.
  if not vm.canRun():
    return
  # Bound first: `vm.runTests.val()` parses as `val(vm.runTests)` and calls
  # nothing.
  let runner = vm.runTests.val
  vm.noteRunRefusal(runner())

proc clearRun*(vm: TestResultsVM) =
  ## Blank the RUN. Recordings are untouched — see `TestResultsVM.recordings`
  ## for why an artefact must outlive the run that produced it.
  vm.summary.val = TestRunSummary()

# ---------------------------------------------------------------------------
# The two per-row controls
# ---------------------------------------------------------------------------

const
  NoRecorderHostText* = "No host in this build can record a test"
  NoReplayHostText* = "No host in this build can open a recording"
  NoRunHostText* = "No host in this build can run the tests"
    ## The header ▶'s sentence for a nil runner — the whole-suite sibling of
    ## the two above, and it lives here for their reason rather than as a
    ## literal in `isonim_test_results_view.runButtonTitle` where it used to
    ## sit. `desktop_test_host` returns this exact sentence when it is built
    ## without a dispatch, so a host that cannot run and a pane that says so
    ## now read from ONE string instead of two that can drift apart
    ## (`Testing/Verification-Harness-Traps.md` §30).
  NoSingleTestRunnerHostText* =
    "No host in this build can run a single test without recording"
  NoSourceHostText* = "No host in this build can open test source"
  NoSourceLocationText* = "This test has no source file location"
  EditSessionNotReplaceableText* =
    "Current tab is an editing session and cannot be replaced"
  RunInProgressText* = "A test run is already in progress"
  NeverRecordedText* = "this test has no recording yet"
  NoShiftRecordAgainText* = "Right-click to re-record it."
    ## The open title's last clause on a front-end where Shift cannot arm
    ## `⏵` — the terminal (`Test-Results-Pane.md` §8.4): a terminal reports
    ## no key release, and a Shift-modified press belongs to the terminal's
    ## own menu. Right-click opens the context menu with Re-record Test.
  RecordingDiscardedText* = "this test ran, but no recording was kept"
    ## THE STATE THAT IS NOT "NEVER RUN", and the reason it has its own
    ## sentence. A row that ran and whose recording is gone looks identical to
    ## one that never ran if you only ask `recordingId == ""`, and telling a
    ## user their passing test "has no recording yet" invites them to press the
    ## button that just failed to leave one.

proc hasRecording*(row: TestResultsRow): bool =
  ## Whether `⏵` can enter something without executing anything.
  ##
  ## ONE GATE, so "the button says open" and "the button opens" cannot drift.
  ## `recordingId` and not `recordedAtText`: a clock is not an identity, and a
  ## host that failed to format a time still produced a recording.
  row.recordingId.len > 0

proc recordingAbsenceText*(row: TestResultsRow): string =
  ## Why this row has nothing to enter. "" when it has.
  if row.hasRecording(): ""
  elif row.state == trsNotRun: NeverRecordedText
  else: RecordingDiscardedText

proc setShiftHeld*(vm: TestResultsVM; held: bool) =
  ## Driven by document keydown/keyup. A WRITE TO THE GRAPH: every open
  ## button's title, class and glyph is recomputed, including the one the
  ## pointer is already resting on.
  if vm.shiftHeld.val != held:
    vm.shiftHeld.val = held

# ---------------------------------------------------------------------------
# Which tab a test's recording opens in (`Test-Results-Pane.md` §9)
#
# Multi-Window-Tab-Management's "Which tab a replay opens in" as ONE rule the
# three front-ends share: the ViewModel decides, each front-end performs the
# answer (a new tab, a switch, a replacement in place). The facts it decides
# from are the front-end's — its current tab and whether a replay may replace
# it — told here through `setCurrentTab`, and the tests that have tabs, kept
# here (`noteTestTab` / `forgetTestTab` / `movedTestTab`).
# ---------------------------------------------------------------------------

const
  RedirectKeyName* = "Ctrl"
    ## The redirect modifier as the titles name it; a host on macOS sets
    ## `TestResultsVM.redirectKeyName` to "Cmd" (VS Code's `CtrlCmd`).
  OpensInOwnTabText* = "Opens in the tab it already has."
    ## The test has a tab (§9.2): rule 4 reuses it.
  OpensInNewTabText* = "Opens in a new tab."
    ## The current tab cannot be replaced (an editing session, rule 3).
  NoSessionTabsOpenText* =
    "This window has no session tabs, so the pane names the recording's " &
    "folder instead."
    ## A front-end without session tabs (§8.3).

proc setOpenSetting*(vm: TestResultsVM; policy: TraceOpenPolicy) =
  ## The workspace's `replay-open-in` setting, as the host read it (§9.3).
  if vm.openSetting.val != policy:
    vm.openSetting.val = policy

proc setRedirectHeld*(vm: TestResultsVM; held: bool) =
  ## Driven by the front-end's key and pointer modifiers, as `setShiftHeld`.
  if vm.redirectHeld.val != held:
    vm.redirectHeld.val = held

proc setCurrentTab*(vm: TestResultsVM; tab: int; replaceable: bool) =
  ## The front-end's current session tab (-1 for none) and whether a replay
  ## may replace it — false for an editing session (rule 3).
  if vm.currentTab.val != tab:
    vm.currentTab.val = tab
  let can = replaceable and tab >= 0
  if vm.currentTabReplaceable.val != can:
    vm.currentTabReplaceable.val = can

proc setSessionTabsShown*(vm: TestResultsVM; shown: bool) =
  if vm.sessionTabsShown.val != shown:
    vm.sessionTabsShown.val = shown

proc invert*(policy: TraceOpenPolicy): TraceOpenPolicy =
  if policy == topNewTab: topCurrentTab else: topNewTab

proc effectiveOpenPolicy*(vm: TestResultsVM; redirect: bool): TraceOpenPolicy =
  ## The destination of a press made with (`redirect`) or without the
  ## modifier: the modifier INVERTS the setting for that one press (§9.3).
  if redirect: vm.openSetting.val.invert() else: vm.openSetting.val

proc effectiveOpenPolicy*(vm: TestResultsVM): TraceOpenPolicy =
  ## The destination a press made NOW would have (the held modifier read) —
  ## or, while a palette command dispatches (`runTestIn`), the command's.
  if vm.hasCommandPolicy:
    return vm.commandPolicy
  vm.effectiveOpenPolicy(vm.redirectHeld.val)

proc testTabIndex(vm: TestResultsVM; testId: string): int =
  for i, t in vm.testTabs.val:
    if t.testId == testId:
      return i
  -1

proc testTabOf*(vm: TestResultsVM; testId: string): int =
  ## The tab test `testId`'s recording is in, or -1 (§9.2).
  let i = vm.testTabIndex(testId)
  if i < 0: -1 else: vm.testTabs.val[i].tab

proc noteTestTab*(vm: TestResultsVM; testId: string; tab: int;
                  recordingId: string) =
  ## Test `testId`'s recording `recordingId` was placed in `tab`. A tab
  ## holds one test: an entry of another test for the same tab goes.
  if testId.len == 0 or tab < 0:
    return
  var next: seq[TestTab] = @[]
  for t in vm.testTabs.val:
    if t.testId != testId and t.tab != tab:
      next.add t
  next.add TestTab(testId: testId, tab: tab, recordingId: recordingId)
  vm.testTabs.val = next

proc forgetTestTab*(vm: TestResultsVM; tab: int) =
  ## `tab` closed (or its session ended): no test has it any more.
  var next: seq[TestTab] = @[]
  var changed = false
  for t in vm.testTabs.val:
    if t.tab == tab: changed = true
    else: next.add t
  if changed:
    vm.testTabs.val = next

proc movedTestTab*(vm: TestResultsVM; fromTab, toTab: int) =
  ## A replacement gave the tab a new id (the native front-ends open the new
  ## session as a slot that takes the old one's place).
  var next = vm.testTabs.val
  var changed = false
  for t in next.mitems:
    if t.tab == fromTab:
      t.tab = toTab
      changed = true
  if changed:
    vm.testTabs.val = next

proc placeTestRecording*(vm: TestResultsVM; testId, recordingId: string;
                         policy: TraceOpenPolicy): TestTabPlacement =
  ## §9.1, in order: the test's own tab (shown when it already holds this
  ## recording, replaced in place when it holds an older one); else the
  ## current tab, when it is the destination and a replay; else a new tab.
  let own = vm.testTabIndex(testId)
  if own >= 0:
    let t = vm.testTabs.val[own]
    if t.recordingId == recordingId:
      return TestTabPlacement(kind: ttpShowTab, tab: t.tab)
    return TestTabPlacement(kind: ttpReplaceTab, tab: t.tab)
  if policy == topCurrentTab and vm.currentTabReplaceable.val and
     vm.currentTab.val >= 0:
    return TestTabPlacement(kind: ttpReplaceTab, tab: vm.currentTab.val)
  TestTabPlacement(kind: ttpNewTab, tab: -1)

proc openDestinationText*(vm: TestResultsVM; row: TestResultsRow): string =
  ## The `⏵` title's last sentence: where a press now puts the recording,
  ## then the other destination's gesture (§9.4). From the facts the press
  ## reads, so the two cannot disagree.
  if not vm.sessionTabsShown.val:
    return NoSessionTabsOpenText
  if vm.testTabOf(row.testId) >= 0:
    return OpensInOwnTabText
  if not vm.currentTabReplaceable.val:
    return OpensInNewTabText
  let key = if vm.redirectKeyName.len > 0: vm.redirectKeyName
            else: RedirectKeyName
  let other = if vm.redirectHeld.val: "release " & key else: key & "+click"
  case vm.effectiveOpenPolicy()
  of topNewTab:
    "Opens in a new tab; " & other & " opens it in this tab."
  of topCurrentTab:
    "Opens in this tab, ending its session; " & other & " opens a new tab."

proc setRowActions*(vm: TestResultsVM;
                    refresh, openExisting, recordAndOpen: TestRowActionProc) =
  ## Install the host's three per-row actions.
  ##
  ## `setRunTests`' rule, for the same reason: these are Signals, so a plain
  ## field write would reach no observer and every row would keep painting the
  ## disabled buttons and "No host in this build can record a test" over hosts
  ## that were by then installed and working.
  vm.refreshRecording.val = refresh
  vm.openExistingRecording.val = openExisting
  vm.recordAndOpenRecording.val = recordAndOpen

proc setSecondaryRowActions*(vm: TestResultsVM;
                             runSingleTest: TestRowActionProc = nil;
                             goToSource: TestGoToSourceProc = nil;
                             deleteRecording: TestDeleteRecordingProc = nil) =
  ## Install the context menu's secondary per-row actions (`TR-AREQ2`):
  ## Run Without Recording, Go to Test Source, and Delete Recording.
  vm.runSingleTest.val = runSingleTest
  vm.goToTestSource.val = goToSource
  vm.deleteRecording.val = deleteRecording

proc setStalenessChecker*(vm: TestResultsVM; checker: TestStalenessCheckProc) =
  ## Install the host's `codetracer test` incremental staleness evaluator
  ## (`TR-AREQ1`).
  vm.stalenessChecker.val = checker

proc setShortcutResolver*(vm: TestResultsVM; resolver: TestShortcutResolver) =
  ## Install the live keymap-router chord resolver (`TR-AREQ3`, matching
  ## `DM-AREQ5`). Context menus call it dynamically on every open.
  vm.shortcutResolver.val = resolver

proc setTestFreshness*(vm: TestResultsVM; testId: string;
                       freshness: TestFreshness; reason = "") =
  ## Update the staleness verdict for one test reactively.
  if testId.len == 0:
    return
  var updated = vm.freshness.val
  for i in 0 ..< updated.len:
    if updated[i].testId == testId:
      if updated[i].freshness == freshness and updated[i].reason == reason:
        return
      updated[i] = TestFreshnessRef(testId: testId, freshness: freshness,
                                    reason: reason)
      vm.freshness.val = updated
      return
  updated.add TestFreshnessRef(testId: testId, freshness: freshness,
                               reason: reason)
  vm.freshness.val = updated

proc markTestStale*(vm: TestResultsVM; testId: string;
                    reason = "source changed") =
  ## Mark a recorded test stale so its smart button flips to re-record & enter.
  if vm.recordings.val.recordingFor(testId).recordingId.len > 0:
    vm.setTestFreshness(testId, tfStale, reason)

proc markAllTestsStale*(vm: TestResultsVM; reason = "source changed") =
  ## Mark every recorded test stale (used when a host without per-function
  ## cache metadata observes a project source edit).
  var updated = vm.freshness.val
  var changed = false
  for rec in vm.recordings.val:
    var found = false
    for i in 0 ..< updated.len:
      if updated[i].testId == rec.testId:
        found = true
        if updated[i].freshness != tfStale or updated[i].reason != reason:
          updated[i] = TestFreshnessRef(testId: rec.testId, freshness: tfStale,
                                        reason: reason)
          changed = true
        break
    if not found:
      updated.add TestFreshnessRef(testId: rec.testId, freshness: tfStale,
                                   reason: reason)
      changed = true
  if changed:
    vm.freshness.val = updated

proc checkRowStaleness*(vm: TestResultsVM;
                        row: TestResultsRow): TestResultsRow =
  ## Re-query `vm.stalenessChecker` for `row` if installed and a recording
  ## exists, updating `vm.freshness` and returning the updated row value.
  result = row
  let checker = vm.stalenessChecker.val
  if checker.isNil or not row.hasRecording():
    return
  let verdict = checker(row)
  let nextFresh =
    if verdict.freshness == tfUnrecorded: tfStale else: verdict.freshness
  vm.setTestFreshness(row.testId, nextFresh, verdict.reason)
  result.freshness = nextFresh
  result.staleReason = verdict.reason

proc refreshStaleness*(vm: TestResultsVM) =
  ## Query `vm.stalenessChecker` across all recorded rows and update reactive
  ## freshness signals in one batch.
  let checker = vm.stalenessChecker.val
  if checker.isNil:
    return
  var updated: seq[TestFreshnessRef] = @[]
  for row in vm.rows.val:
    if not row.hasRecording():
      continue
    let verdict = checker(row)
    let nextFresh =
      if verdict.freshness == tfUnrecorded: tfStale else: verdict.freshness
    updated.add TestFreshnessRef(testId: row.testId, freshness: nextFresh,
                                 reason: verdict.reason)
  vm.freshness.val = updated

proc rememberRecording*(vm: TestResultsVM;
                        testId, recordingId, recordedAtText: string) =
  ## A recording now exists for `testId`. Replaces any previous one and marks
  ## its freshness as `tfFresh`.
  ##
  ## REPLACES RATHER THAN APPENDS, because "the recording of this test" is
  ## singular from the pane's point of view: `⏵` enters one, and a list would
  ## be a chooser this design does not have. Refreshing therefore CHANGES the
  ## id in place, which is exactly what makes the shift arm checkable.
  if testId.len == 0 or recordingId.len == 0:
    return
  var updated = vm.recordings.val
  var replaced = false
  for i in 0 ..< updated.len:
    if updated[i].testId == testId:
      updated[i] = TestRecordingRef(testId: testId, recordingId: recordingId,
                                    recordedAtText: recordedAtText)
      replaced = true
      break
  if not replaced:
    updated.add TestRecordingRef(testId: testId, recordingId: recordingId,
                                 recordedAtText: recordedAtText)
  vm.recordings.val = updated
  vm.setTestFreshness(testId, tfFresh, "")

proc forgetRecording*(vm: TestResultsVM; testId: string): bool =
  ## Remove one test's cached recording and its freshness state (`TR-AREQ2`:
  ## Delete Recording). Returns true if a recording was removed.
  if testId.len == 0:
    return false
  var kept: seq[TestRecordingRef] = @[]
  var removed = false
  for rec in vm.recordings.val:
    if rec.testId == testId:
      removed = true
    else:
      kept.add rec
  if removed:
    vm.recordings.val = kept
  var keptFresh: seq[TestFreshnessRef] = @[]
  var freshChanged = false
  for f in vm.freshness.val:
    if f.testId == testId:
      freshChanged = true
    else:
      keptFresh.add f
  if freshChanged:
    vm.freshness.val = keptFresh
  # Also drop any remembered tab association for the deleted recording.
  var keptTabs: seq[TestTab] = @[]
  var tabsChanged = false
  for t in vm.testTabs.val:
    if t.testId == testId:
      tabsChanged = true
    else:
      keptTabs.add t
  if tabsChanged:
    vm.testTabs.val = keptTabs
  removed

proc testIdForSelector*(vm: TestResultsVM; selector: string): string =
  ## The id the pane joins on, for the identity a RUNNER knows.
  ##
  ## A host holds a selector — `nargo test --exact`'s string, or the function
  ## name `ct record-test` is given — and the pane joins a run onto a catalog
  ## BY `TestItem.id`. Resolving here and not at each call site keeps the
  ## catalog the single place the two identities meet, and degrades the way
  ## `noir_test_run.noirRunTestId` does: with no catalog entry the selector IS
  ## the key, so a run is still reachable from a row the catalog did not
  ## predict rather than being silently dropped.
  ##
  ## ONE PREDICATE, TWO HOSTS. `rememberRecordingForSelector` below and
  ## `desktop_test_host` both need this answer, and a second copy is a second
  ## thing that can be wrong while its twin goes on agreeing with itself
  ## (`Testing/Verification-Harness-Traps.md` §30). The desktop host files a
  ## run under the id this returns and the recording under the same one, so the
  ## two cannot land on different rows.
  for item in vm.catalog.val:
    if item.selector == selector:
      return item.id
  selector

proc rememberRecordingForSelector*(vm: TestResultsVM;
                                   selector, recordingId,
                                   recordedAtText: string) =
  ## The same, from the identity a RUNNER knows.
  vm.rememberRecording(vm.testIdForSelector(selector), recordingId,
                       recordedAtText)

proc forgetRecordings*(vm: TestResultsVM) =
  ## Every recording this pane knew about is gone.
  ##
  ## Called when the host discards them — a new project, or a reload that left
  ## the retention table empty. It is what produces the "ran, but no recording
  ## was kept" state honestly, instead of leaving `⏵` pointing at a blob
  ## nothing holds any more.
  vm.recordings.val = @[]
  vm.freshness.val = @[]

proc refreshAbsence*(vm: TestResultsVM): string =
  ## Why `⟳` cannot run. "" when it can.
  ##
  ## Ordered most-specific first: a run in flight is a transient state with an
  ## obvious remedy (wait), a deployment absence is a standing fact about this
  ## bundle, and a nil host is a build that never wired the control.
  if vm.inFlight.val: RunInProgressText
  elif vm.runAbsence.val.len > 0: vm.runAbsence.val
  elif vm.refreshRecording.val.isNil: NoRecorderHostText
  else: ""

proc openButtonMode*(vm: TestResultsVM; row: TestResultsRow): OpenButtonMode =
  ## What the single smart button (`TR-AREQ1`) will do if pressed now.
  ## THE one decision; four consumers (title, class, glyph, click handler).
  ##
  ##   * No recording yet -> `obmRecordAndOpen` (record & enter).
  ##   * Recording is stale per `codetracer test`, or Shift is held ->
  ##     `obmRefreshAndOpen` (re-record & enter).
  ##   * Recording exists and is fresh -> `obmOpenExisting` (enter cached trace
  ##     immediately without invoking any recorder).
  if not row.hasRecording(): obmRecordAndOpen
  elif row.freshness == tfStale or vm.shiftHeld.val: obmRefreshAndOpen
  else: obmOpenExisting

proc openAbsence*(vm: TestResultsVM; row: TestResultsRow): string =
  ## Why the smart button cannot run, IN THE MODE IT IS IN. "" when it can.
  ##
  ## Entering an up-to-date cached recording executes nothing, so it is not
  ## blocked by a run in flight and not blocked by a deployment that cannot
  ## compile.
  ##
  ## This is the enablement gate. `openRefusalReason` is the sentence the
  ## title, Enter and the smart menu entries show. Enablement still keys
  ## off this proc, so joining the row's own absence cannot change what is
  ## live.
  case vm.openButtonMode(row)
  of obmOpenExisting:
    if vm.openExistingRecording.val.isNil: NoReplayHostText else: ""
  of obmRefreshAndOpen, obmRecordAndOpen:
    if vm.inFlight.val or row.state == trsRunning: RunInProgressText
    elif vm.runAbsence.val.len > 0: vm.runAbsence.val
    elif vm.recordAndOpenRecording.val.isNil: NoRecorderHostText
    else: ""

proc openRefusalReason*(vm: TestResultsVM; row: TestResultsRow): string =
  ## The sentence the smart button, Enter, Smart Open / Run Test and Open in
  ## Current Tab all say when the smart action cannot run. "" when it can.
  ##
  ## A row with no recording joins `openAbsence` with the row's own absence
  ## (`recordingAbsenceText`), which is what `openButtonTitle` already
  ## painted. A row that HAS a recording keeps the absence alone — fresh
  ## entry is not refused for a run, and a stale re-record is refused with
  ## the absence and nothing appended. One proc, so the title, the menu and
  ## `runRowMenuAction` cannot drift into two reasons for one refusal.
  let absence = vm.openAbsence(row)
  if absence.len == 0:
    return ""
  if vm.openButtonMode(row) == obmOpenExisting or row.hasRecording():
    return absence
  absence & " — and " & row.recordingAbsenceText()

proc refreshButtonClass*(vm: TestResultsVM): string =
  if vm.refreshAbsence().len > 0: "test-results-refresh-btn disabled"
  else: "test-results-refresh-btn"

proc refreshButtonTitle*(vm: TestResultsVM; row: TestResultsRow): string =
  ## What re-recording without navigating will do, or why it will not.
  let absence = vm.refreshAbsence()
  if absence.len > 0:
    return absence
  if row.hasRecording():
    "Record " & row.name & " again, replacing the recording from " &
      (if row.recordedAtText.len > 0: row.recordedAtText else: "the last run") &
      ". Stays in this pane."
  else:
    "Record " & row.name & " (" & row.recordingAbsenceText() &
      "). Stays in this pane."

proc openButtonClass*(vm: TestResultsVM; row: TestResultsRow): string =
  ## Visual state classes on the single smart button (`TR-AREQ1`):
  ##   * `stale` when `codetracer test` says the recording is stale;
  ##   * `shift-armed` when Shift is forcing a re-record over a fresh trace;
  ##   * `disabled` when the button cannot currently act.
  result = "test-results-open-btn"
  if row.hasRecording() and row.freshness == tfStale:
    result.add " stale"
  elif vm.openButtonMode(row) == obmRefreshAndOpen:
    result.add " shift-armed"
  if vm.openAbsence(row).len > 0:
    result.add " disabled"

proc openButtonMark*(vm: TestResultsVM; row: TestResultsRow): string =
  ## The glyph, which changes with the mode (`TR-AREQ1`):
  ##   * `⏵`   — fresh cached recording (enters immediately, no re-run)
  ##   * `⟳⏵`  — stale recording or Shift-armed (re-records & enters)
  ##   * `⏺⏵`  — unrecorded (records & enters)
  case vm.openButtonMode(row)
  of obmOpenExisting: "⏵"
  of obmRefreshAndOpen: "⟳⏵"
  of obmRecordAndOpen: "⏺⏵"

proc openButtonTitle*(vm: TestResultsVM; row: TestResultsRow;
                      shiftReachable = true): string =
  ## What the single smart button will do, or why it will not (`TR-AREQ1`).
  ## Clearly distinguishes fresh cached entry vs. stale re-record-and-enter vs.
  ## unrecorded record-and-enter, and names the destination (§9.4).
  let absence = vm.openRefusalReason(row)
  if absence.len > 0:
    return absence
  let action =
    case vm.openButtonMode(row)
    of obmOpenExisting:
      "Open the recording of " & row.name &
        (if row.recordedAtText.len > 0: " from " & row.recordedAtText else: "") &
        " — nothing is re-run. " &
        (if shiftReachable: "Hold Shift to record it again first."
         else: NoShiftRecordAgainText)
    of obmRefreshAndOpen:
      if row.freshness == tfStale:
        "Recording of " & row.name & " is stale" &
          (if row.staleReason.len > 0: " (" & row.staleReason & ")" else: "") &
          " — re-record and open the NEW recording."
      else:
        "Record " & row.name & " again and open the NEW recording, replacing " &
          (if row.recordedAtText.len > 0: "the one from " & row.recordedAtText
           else: "the existing one") & "."
    of obmRecordAndOpen:
      "Record " & row.name & " and open the recording (" &
        row.recordingAbsenceText() & ")."
  action & " " & vm.openDestinationText(row)

proc noteRowActionRefusal*(vm: TestResultsVM; message: string) =
  vm.noteRunRefusal(message)

proc triggerRefresh*(vm: TestResultsVM; row: TestResultsRow) =
  ## Re-record this test without navigating (`TR-AREQ2`: Re-record Test).
  if vm.refreshAbsence().len > 0 or row.state == trsRunning:
    return
  let action = vm.refreshRecording.val
  if action.isNil:
    return
  action(row.testId, row.selector)

proc triggerOpen*(vm: TestResultsVM; row: TestResultsRow) =
  ## Single smart button activation (`TR-AREQ1`): re-evaluates `codetracer test`
  ## staleness live before deciding so a recent edit never triggers a false
  ## cache hit. Fresh existing recording -> enter directly; stale/unrecorded ->
  ## re-record and immediately enter.
  let freshRow = vm.checkRowStaleness(row)
  if vm.openAbsence(freshRow).len > 0:
    return
  case vm.openButtonMode(freshRow)
  of obmOpenExisting:
    let action = vm.openExistingRecording.val
    if not action.isNil:
      action(freshRow.testId, freshRow.selector)
  of obmRefreshAndOpen, obmRecordAndOpen:
    let action = vm.recordAndOpenRecording.val
    if not action.isNil:
      action(freshRow.testId, freshRow.selector)

proc triggerSmartAction*(vm: TestResultsVM; row: TestResultsRow) =
  ## Alias of `triggerOpen` naming the `TR-AREQ1` smart single-button contract.
  vm.triggerOpen(row)

proc rowOfTest*(vm: TestResultsVM; testId: string): int =
  ## The index in `vm.rows` of `testId`, -1 when none.
  for i, row in vm.rows.val:
    if row.testId == testId:
      return i
  -1

proc smartOpenOrRecordTest*(vm: TestResultsVM; testId: string): string =
  ## Smart enter/run for `testId` (`TR-AREQ1`): returns "" on dispatch, or the
  ## refusal sentence explaining why it could not act.
  if testId.len == 0:
    return "no test of the Test Results pane is selected — select one first"
  let i = vm.rowOfTest(testId)
  if i < 0:
    return "the selected test is no longer listed"
  let freshRow = vm.checkRowStaleness(vm.rows.val[i])
  let absence = vm.openRefusalReason(freshRow)
  if absence.len > 0:
    return absence
  vm.triggerOpen(freshRow)
  ""

# ---------------------------------------------------------------------------
# Per-row right-click context menu & live keyboard shortcuts (TR-AREQ2/AREQ3)
# ---------------------------------------------------------------------------

proc testResultsScopePath*(): ScopePath =
  ## The canonical scope path for resolving `pane:testResults` shortcuts via
  ## `KeymapRouter.chordFor` (`TR-AREQ3`, matching `DM-AREQ5`).
  @[element(ekWindow, "window"), pane("testResults")]

proc operationOf*(action: TestRowMenuAction): string =
  ## The catalogued operation name in `operation_catalogue.nim` (`TR-AREQ3`).
  case action
  of trmSmartOpenOrRecord: "tests.smart-open-or-record"
  of trmRerecord: "tests.rerecord-test"
  of trmEnterLastRecording: "tests.enter-last-recording"
  of trmRunWithoutRecording: "tests.run-without-recording"
  of trmOpenInCurrentTab: "tests.open-test-in-current-tab"
  of trmGoToSource: "tests.go-to-source"
  of trmDeleteRecording: "tests.delete-recording"

proc testRowMenuActionOfOperation*(operation: string):
    tuple[ok: bool; action: TestRowMenuAction] =
  ## Reverse map from a catalogued `tests.*` operation to its menu action.
  case operation
  of "tests.smart-open-or-record": (true, trmSmartOpenOrRecord)
  of "tests.rerecord-test": (true, trmRerecord)
  of "tests.enter-last-recording": (true, trmEnterLastRecording)
  of "tests.run-without-recording": (true, trmRunWithoutRecording)
  of "tests.open-test-in-current-tab": (true, trmOpenInCurrentTab)
  of "tests.go-to-source": (true, trmGoToSource)
  of "tests.delete-recording": (true, trmDeleteRecording)
  else: (false, trmSmartOpenOrRecord)

proc labelOf*(action: TestRowMenuAction): string =
  ## Canonical display label for each right-click menu item (`TR-AREQ2`).
  case action
  of trmSmartOpenOrRecord: "Smart Open / Run Test"
  of trmRerecord: "Re-record Test"
  of trmEnterLastRecording: "Enter Last Recording"
  of trmRunWithoutRecording: "Run Without Recording"
  of trmOpenInCurrentTab: "Open in Current Tab"
  of trmGoToSource: "Go to Test Source"
  of trmDeleteRecording: "Delete Recording"

proc rowContextMenu*(vm: TestResultsVM; row: TestResultsRow;
                     resolveShortcut: TestShortcutResolver = nil):
    seq[TestRowMenuItem] =
  ## Build the complete, deterministic right-click context menu for `row`
  ## (`TR-AREQ2` & `TR-AREQ3`).
  ##
  ## EVERY operation is always listed in canonical order. Unavailable actions
  ## remain visible with `enabled = false` and a non-empty `disabledReason`
  ## (never silently hidden). Every item resolves its live keyboard shortcut
  ## chord via `resolveShortcut` (or `vm.shortcutResolver.val`).
  let resolver = if not resolveShortcut.isNil: resolveShortcut
                 else: vm.shortcutResolver.val
  let rowRunning = row.state == trsRunning
  let busy = vm.inFlight.val or rowRunning

  proc makeItem(action: TestRowMenuAction; disabledReason: string): TestRowMenuItem =
    let op = operationOf(action)
    let chord = if not resolver.isNil: resolver(op) else: ""
    TestRowMenuItem(
      action: action,
      operation: op,
      label: labelOf(action),
      shortcut: chord,
      enabled: disabledReason.len == 0,
      disabledReason: disabledReason)

  # 1. Smart Open / Run Test — the same sentence the button title paints,
  # including the join for a row that has no recording yet.
  let smartReason = vm.openRefusalReason(row)
  result.add makeItem(trmSmartOpenOrRecord, smartReason)

  # 2. Re-record Test (forces fresh recording)
  let rerecordReason =
    if busy: RunInProgressText
    elif vm.runAbsence.val.len > 0: vm.runAbsence.val
    elif vm.refreshRecording.val.isNil: NoRecorderHostText
    else: ""
  result.add makeItem(trmRerecord, rerecordReason)

  # 3. Enter Last Recording (enters cached trace directly without re-running)
  let enterLastReason =
    if not row.hasRecording(): row.recordingAbsenceText()
    elif rowRunning: RunInProgressText
    elif vm.openExistingRecording.val.isNil: NoReplayHostText
    else: ""
  result.add makeItem(trmEnterLastRecording, enterLastReason)

  # 4. Run Without Recording
  let runOnlyReason =
    if busy: RunInProgressText
    elif vm.runAbsence.val.len > 0: vm.runAbsence.val
    elif vm.runSingleTest.val.isNil: NoSingleTestRunnerHostText
    else: ""
  result.add makeItem(trmRunWithoutRecording, runOnlyReason)

  # 5. Open in Current Tab (smart enter/re-record targeting `topCurrentTab`)
  let currentTabReason =
    if not vm.sessionTabsShown.val: NoSessionTabsOpenText
    elif not vm.currentTabReplaceable.val and vm.testTabOf(row.testId) < 0:
      EditSessionNotReplaceableText
    elif smartReason.len > 0: smartReason
    else: ""
  result.add makeItem(trmOpenInCurrentTab, currentTabReason)

  # 6. Go to Test Source
  let goToSourceReason =
    if row.file.len == 0: NoSourceLocationText
    elif vm.goToTestSource.val.isNil: NoSourceHostText
    else: ""
  result.add makeItem(trmGoToSource, goToSourceReason)

  # 7. Delete Recording
  let deleteReason =
    if not row.hasRecording(): row.recordingAbsenceText()
    elif busy: RunInProgressText
    else: ""
  result.add makeItem(trmDeleteRecording, deleteReason)

proc rowContextMenuFor*(vm: TestResultsVM; testId: string;
                        resolveShortcut: TestShortcutResolver = nil):
    seq[TestRowMenuItem] =
  ## Convenience lookup of `rowContextMenu` by `testId`. Returns `@[]` when
  ## `testId` is not currently listed.
  let i = vm.rowOfTest(testId)
  if i < 0:
    return @[]
  vm.rowContextMenu(vm.rows.val[i], resolveShortcut)

proc runRowMenuAction*(vm: TestResultsVM; testId: string;
                       action: TestRowMenuAction): string =
  ## Execute one per-row context-menu or keyboard operation on `testId`
  ## (`TR-AREQ2` / `TR-AREQ3`), guarded by the exact same enabled predicate
  ## `rowContextMenu` exposes. A disabled action never throws or invokes its
  ## callback and returns its `disabledReason`.
  if testId.len == 0:
    return "no test of the Test Results pane is selected — select one first"
  let i = vm.rowOfTest(testId)
  if i < 0:
    return "the selected test is no longer listed"
  let row =
    if action in {trmSmartOpenOrRecord, trmOpenInCurrentTab}:
      vm.checkRowStaleness(vm.rows.val[i])
    else:
      vm.rows.val[i]
  let menu = vm.rowContextMenu(row)
  for item in menu:
    if item.action == action:
      if not item.enabled:
        return item.disabledReason
      break
  case action
  of trmSmartOpenOrRecord:
    vm.triggerOpen(row)
    ""
  of trmRerecord:
    vm.triggerRefresh(row)
    ""
  of trmEnterLastRecording:
    let opener = vm.openExistingRecording.val
    if not opener.isNil:
      opener(row.testId, row.selector)
    ""
  of trmRunWithoutRecording:
    let runner = vm.runSingleTest.val
    if not runner.isNil:
      runner(row.testId, row.selector)
    ""
  of trmOpenInCurrentTab:
    vm.hasCommandPolicy = true
    vm.commandPolicy = topCurrentTab
    try:
      vm.triggerOpen(row)
    finally:
      vm.hasCommandPolicy = false
    ""
  of trmGoToSource:
    let go = vm.goToTestSource.val
    if go.isNil:
      return NoSourceHostText
    let refusal = go(row.file, row.line)
    if refusal.len > 0:
      vm.noteRowActionRefusal(refusal)
    refusal
  of trmDeleteRecording:
    let deleter = vm.deleteRecording.val
    if not deleter.isNil:
      let refusal = deleter(row.testId, row.recordingId)
      if refusal.len > 0:
        vm.noteRowActionRefusal(refusal)
        return refusal
    discard vm.forgetRecording(row.testId)
    ""

proc runSelectedRowMenuAction*(vm: TestResultsVM;
                               action: TestRowMenuAction): string =
  ## Execute a per-row test operation against `vm.selectedTestId`.
  vm.runRowMenuAction(vm.selectedTestId.val, action)

# ---------------------------------------------------------------------------
# What every front-end draws — the words and marks, in ONE place
#
# These lived in the desktop's view (`views/isonim_test_results_view.nim`)
# until PLAT-53, where only the desktop could read them. The terminal's pane
# and the GPUI window draw the same marks, locations, durations, ▶ title and
# empty sentence, so they moved here (`Test-Results-Pane.md` §8.4); the view
# re-exports them and its DOM is unchanged.
# ---------------------------------------------------------------------------

const
  EmptyStateText* = "No tests found in this project."
    ## The pane's empty state.
  RunTestsTitle* = "Run the tests (nargo test)"
    ## The ▶'s title when it can run.
  RunButtonLabel* = "\u25b6"
    ## The ▶ itself.

proc stateMark*(state: TestResultsRowState): string =
  ## The glyph §1a's mock-up uses, extended to the states a real run has.
  ## `·` for not-run rather than a blank, so every row has a mark column and
  ## the list does not look ragged.
  case state
  of trsNotRun: "·"
  of trsRunning: "…"
  of trsPassed: "✓"
  of trsFailed: "✗"
  of trsSkipped: "–"
  of trsErrored: "!"
  of trsCancelled: "×"

proc rowWhere*(row: TestResultsRow): string =
  ## `file:line`, `file`, or "" for a row the catalog did not predict.
  if row.file.len == 0: ""
  elif row.line > 0: row.file & ":" & $row.line
  else: row.file

proc rowDuration*(row: TestResultsRow): string =
  ## Empty until the test has actually run. "0 ms" against a test nobody
  ## started, or one still running (its duration arrives with its verdict),
  ## is a measurement the pane did not make.
  if row.state in {trsNotRun, trsRunning}: ""
  else: formatDurationMs(row.durationMs)

proc runButtonTitle*(vm: TestResultsVM): string =
  ## WHY the ▶ is disabled, in its title — the three cases are different
  ## problems with different remedies and a single greyed control that said
  ## nothing would make all three look like the same dead affordance.
  ##
  ## The two fixed sentences are this module's constants: `RunInProgressText`
  ## is also what the per-row controls say in the same state, and
  ## `NoRunHostText` is what `desktop_test_host` returns when it is built
  ## without a dispatch. One string each, one place each.
  if vm.inFlight.val:
    RunInProgressText
  elif vm.runAbsence.val.len > 0:
    vm.runAbsence.val
  elif vm.runTests.val.isNil:
    NoRunHostText
  else:
    RunTestsTitle

# ---------------------------------------------------------------------------
# The native front-ends' list (`Test-Results-Pane.md` §8.4)
#
# The desktop's pane is a DOM: a header, a body of rows (each failed row's
# message under it), the failure block, the absence line, the empty state.
# The terminal and the GPUI window draw the same parts as ONE list of rows of
# a fixed pitch below the header, so a press and the drawing go through one
# layout and one scrollbar covers it all. `displayRows` is that list; each
# front-end wraps a text row to its own width (`table_overflow.wrapCells`).
# ---------------------------------------------------------------------------

type
  TestResultsDisplayKind* = enum
    tdRow = "row"
      ## One test (`row` indexes `vm.rows`).
    tdMessage = "message"
      ## One line of that test's message, drawn under it in the error colour.
    tdFailure = "failure"
      ## One run-level diagnostic of the failure block.
    tdAbsence = "absence"
      ## Why a run cannot be started here.
    tdEmpty = "empty"
      ## `EmptyStateText`.

  TestResultsDisplayRow* = object
    kind*: TestResultsDisplayKind
    row*: int
      ## tdRow / tdMessage: the index into `vm.rows`; -1 otherwise.
    text*: string
      ## tdMessage / tdFailure / tdAbsence / tdEmpty: the line.

proc displayRowsOf*(rows: seq[TestResultsRow]; failure: seq[string];
                    absence: string): seq[TestResultsDisplayRow] =
  ## The list, in the desktop's order: each test and its message lines, the
  ## failure block, the absence, the empty state (only with no rows).
  for i, row in rows:
    result.add TestResultsDisplayRow(kind: tdRow, row: i)
    if row.message.len > 0:
      for line in row.message.splitLines():
        result.add TestResultsDisplayRow(kind: tdMessage, row: i, text: line)
  for line in failure:
    for part in line.splitLines():
      result.add TestResultsDisplayRow(kind: tdFailure, row: -1, text: part)
  if absence.len > 0:
    result.add TestResultsDisplayRow(kind: tdAbsence, row: -1, text: absence)
  if rows.len == 0:
    result.add TestResultsDisplayRow(kind: tdEmpty, row: -1,
                                     text: EmptyStateText)

proc displayRows*(vm: TestResultsVM): seq[TestResultsDisplayRow] =
  displayRowsOf(vm.rows.val, vm.runFailure.val, vm.runAbsence.val)

proc displayRowOf*(display: seq[TestResultsDisplayRow]; row: int): int =
  ## The list row of test `row`, -1 when it is not listed.
  for i, d in display:
    if d.kind == tdRow and d.row == row:
      return i
  -1

# ---------------------------------------------------------------------------
# The palette pair: **Tests: Run** / **Tests: Run in Current Tab** (§9.3)
# ---------------------------------------------------------------------------

const
  NoTestSelectedText* =
    "no test of the Test Results pane is selected — select one first"
    ## The palette pair with no row selected.
  TestNotListedText* = "the selected test is no longer listed"
    ## The selected test left the catalog.

proc selectTest*(vm: TestResultsVM; testId: string) =
  ## The row the palette pair acts on ("" for none).
  if vm.selectedTestId.val != testId:
    vm.selectedTestId.val = testId

proc runTestIn*(vm: TestResultsVM; testId: string;
                policy: TraceOpenPolicy): string =
  ## **Tests: Run** (`topNewTab`) / **Tests: Run in Current Tab**
  ## (`topCurrentTab`): RECORD test `testId` afresh and open the new
  ## recording — `⇧⏵`'s refresh-and-open whether or not a recording exists —
  ## at the COMMAND's destination, neither the setting's nor a held
  ## modifier's; §9.1 still places it. "" when the run was dispatched, else
  ## why it was not.
  if testId.len == 0:
    return NoTestSelectedText
  let i = vm.rowOfTest(testId)
  if i < 0:
    return TestNotListedText
  let absence = vm.refreshAbsence()
  if absence.len > 0:
    return absence
  let action = vm.recordAndOpenRecording.val
  if action.isNil:
    return NoReplayHostText
  let row = vm.rows.val[i]
  vm.hasCommandPolicy = true
  vm.commandPolicy = policy
  try:
    action(row.testId, row.selector)
  finally:
    vm.hasCommandPolicy = false
  # A host that refused AT ONCE settled the run inside the call and filed
  # its sentence on the pane; the command's caller is owed it too, rather
  # than "recording …" over a run that never began.
  if not vm.inFlight.val:
    let said = vm.summary.val.diagnostics
    if said.len > 0:
      return said[^1].message
  ""

proc runSelectedTestIn*(vm: TestResultsVM; policy: TraceOpenPolicy): string =
  ## The palette pair on the selected row (`selectedTestId`).
  vm.runTestIn(vm.selectedTestId.val, policy)

proc runTestStartedText*(vm: TestResultsVM; testId: string;
                         policy: TraceOpenPolicy): string =
  ## What a front-end says once the palette pair dispatched: which test is
  ## recording, and where §9.1 will put it for `policy` — so **Run in
  ## Current Tab** from an editing session says it opens a new tab (rule 3)
  ## rather than leaving the user to find that out.
  let i = vm.rowOfTest(testId)
  let name = if i >= 0: vm.rows.val[i].name else: testId
  let where =
    if not vm.sessionTabsShown.val: "its folder is named on the pane"
    else:
      let place = vm.placeTestRecording(testId, "", policy)
      if place.kind == ttpNewTab: "it opens in a new tab"
      elif place.tab == vm.testTabOf(testId): "it opens in the tab it already has"
      else: "it opens in this tab"
  "recording " & name & "; " & where

# The five columns' widths are `table_fit.testResultsFit` (beside the other
# panes' declarations, so the terminal's painter reaches it through the SDK
# facade).

proc ingestEvent*(vm: TestResultsVM; event: TestEvent) =
  ## Fold one runner event into the run. The fold is
  ## `test_run_summary_vm.ingestTestEvent` — the same one the Agent Activity
  ## pane uses — so a stream that renders in one pane renders in the other.
  var current = vm.summary.val
  ingestTestEvent(current, event)
  vm.summary.val = current

  # AND THE RECORDING IS HARVESTED OFF THE SAME STREAM.
  #
  # `ingestTestEvent` already flattens `event.trace` onto `TestRunRow`, but a
  # `TestRunSummary` is blanked by the next `beginRun` — so a recording learned
  # only from there would vanish the moment anyone pressed ▶ again. Copying it
  # into `recordings` here is what makes it durable, and doing it in this proc
  # rather than at a call site means every producer that emits a
  # `recording-created` gets it, not just the one that was in mind.
  if event.testId.len > 0 and event.trace.isSome:
    let trace = event.trace.get
    if trace.recordingId.len > 0:
      vm.rememberRecording(event.testId, trace.recordingId,
                           trace.metadata.getOrDefault("recordedAt", ""))

proc applyRunText*(vm: TestResultsVM; text: string): bool =
  ## Fold a whole NDJSON stream. Returns whether it contained any events, so a
  ## caller can tell "the runner said nothing we understood" from "the runner
  ## reported no tests" — the distinction `parseTestRun` exists to preserve.
  let parsed = parseTestRun(text)
  if parsed.isNone:
    return false
  vm.summary.val = parsed.get
  true

proc createTestResultsVM*(): TestResultsVM =
  withViewModel proc(dispose: proc()): TestResultsVM =
    let catalog = createSignal(newSeq[TestItem]())
    let summary = createSignal(TestRunSummary())
    let runAbsence = createSignal("")
    let projectName = createSignal("")
    let inFlight = createSignal(false)
    # A TYPED VAR, and `createSignal(RunTestsProc(nil))` is specifically wrong.
    # That conversion compiles on both backends and runs on one: `nim js`
    # emits it as `null.bind(null)`, which throws at module scope and took
    # every test that merely CONSTRUCTS this VM down with it — including six
    # that never touch `runTests`. The native lane stayed green throughout.
    var noRunner: RunTestsProc
    let runTests = createSignal(noRunner)

    let recordings = createSignal(newSeq[TestRecordingRef]())
    let shiftHeld = createSignal(false)
    let openSetting = createSignal(topNewTab)
    let redirectHeld = createSignal(false)
    let currentTab = createSignal(-1)
    let currentTabReplaceable = createSignal(false)
    let sessionTabsShown = createSignal(true)
    let testTabs = createSignal(newSeq[TestTab]())
    let selectedTestId = createSignal("")
    # THREE TYPED VARS, for `noRunner`'s reason and not for tidiness.
    # `createSignal(TestRowActionProc(nil))` compiles on both backends and runs
    # on one: `nim js` emits the conversion as `null.bind(null)`, which throws
    # at module scope and takes down every test that merely CONSTRUCTS this VM.
    var noRefresh, noOpenExisting, noRecordAndOpen, noSingleTest: TestRowActionProc
    var noGoToSource: TestGoToSourceProc
    var noDeleteRecording: TestDeleteRecordingProc
    var noStalenessChecker: TestStalenessCheckProc
    var noShortcutResolver: TestShortcutResolver
    let refreshRecording = createSignal(noRefresh)
    let openExistingRecording = createSignal(noOpenExisting)
    let recordAndOpenRecording = createSignal(noRecordAndOpen)
    let runSingleTest = createSignal(noSingleTest)
    let goToTestSource = createSignal(noGoToSource)
    let deleteRecording = createSignal(noDeleteRecording)
    let freshness = createSignal(newSeq[TestFreshnessRef]())
    let stalenessChecker = createSignal(noStalenessChecker)
    let shortcutResolver = createSignal(noShortcutResolver)

    let rows = createMemo[seq[TestResultsRow]] proc(): seq[TestResultsRow] =
      joinRows(catalog.val, summary.val, recordings.val, freshness.val)

    let isEmpty = createMemo[bool] proc(): bool =
      catalog.val.len == 0 and summary.val.rows.len == 0

    let headline = createMemo[string] proc(): string =
      if inFlight.val and not summary.val.inProgress and
         summary.val.rows.len == 0:
        # The dispatched-but-silent window. See `inFlight`: the worker has the
        # request and has not answered, and "5 tests, not run yet" over a run
        # the user just started reads as a button that did nothing.
        "running…"
      else:
        headlineFor(catalog.val, summary.val, runAbsence.val)

    let runFailure = createMemo[seq[string]] proc(): seq[string] =
      # NOT gated on `inFlight`. `runFailureLines` already refuses to answer
      # while `summary.inProgress`, and adding the second gate here would
      # blank the fault for the window between the last event and the host's
      # `endRun` — a flicker back to silence at the exact moment the user
      # looks for the reason.
      runFailureLines(summary.val)

    TestResultsVM(
      catalog: catalog,
      summary: summary,
      runAbsence: runAbsence,
      projectName: projectName,
      inFlight: inFlight,
      runTests: runTests,
      recordings: recordings,
      shiftHeld: shiftHeld,
      openSetting: openSetting,
      redirectHeld: redirectHeld,
      redirectKeyName: RedirectKeyName,
      currentTab: currentTab,
      currentTabReplaceable: currentTabReplaceable,
      sessionTabsShown: sessionTabsShown,
      testTabs: testTabs,
      selectedTestId: selectedTestId,
      refreshRecording: refreshRecording,
      openExistingRecording: openExistingRecording,
      recordAndOpenRecording: recordAndOpenRecording,
      runSingleTest: runSingleTest,
      goToTestSource: goToTestSource,
      deleteRecording: deleteRecording,
      freshness: freshness,
      stalenessChecker: stalenessChecker,
      shortcutResolver: shortcutResolver,
      rows: rows,
      isEmpty: isEmpty,
      headline: headline,
      runFailure: runFailure,
      disposeProc: dispose,
    )
