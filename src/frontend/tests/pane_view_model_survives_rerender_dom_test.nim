## pane_view_model_survives_rerender_dom_test.nim
##
## A PANE KEEPS FOLLOWING ITS VIEWMODEL AFTER THE PANEL HOST RENDERS IT AGAIN.
##
## ## The defect this pins
##
## codetracer-pm issue
## `2026-11-29-web-panes-stop-updating-after-a-re-render-since-isonim-owns-nested-roots.md`.
## Since isonim `86ef4f0e`, a root created under an owner is one of that
## owner's children and is disposed with it. The panel host renders each pane
## inside a root of its own (`ui/panel_host.render`) and disposes that root
## before every re-render and on close. A ViewModel that a pane's renderer
## creates on first use and keeps in a page-wide cache was therefore a child
## of the pane that created it. The pane's next re-render disposed it, and the
## cache kept handing the disposed ViewModel to the new pane. Its memos no
## longer recomputed, so the pane stopped updating.
##
## The fix (`viewmodel/page_lifetime.createPageLived`, used at every such
## creation site) creates the ViewModel in a detached root.
## `viewmodel/tests/unit/test_page_lived_view_models.nim` holds the helper to
## that lifetime. This suite holds a real pane to it, end to end in a DOM.
##
## ## What is asserted
##
## The Test Results pane of tab 0, in `#session-container-0` as on the
## desktop. Its renderer asks `testResultsVMOf(tab0)` for the tab's ViewModel,
## which creates it on first use, inside the pane's root. The pane's headline
## is drawn from the ViewModel's `headline` memo.
##
## * CONTROL: before any re-render, a catalog written to the ViewModel
##   reaches the headline in the DOM, so the probe can see an update.
## * The pane is closed and mounted again into the same host (a layout reset,
##   or closing and reopening the pane). The tab keeps the same ViewModel,
##   and it is not disposed.
## * A catalog written after the re-render reaches the new pane's headline
##   and its rows.
##
## Against the panel host and `session_viewmodels` before the fix, the last
## two scenarios fail. The ViewModel is disposed with the first pane's root,
## and the new pane keeps showing the headline the first pane last drew.
##
## ## What is real, and the one stand-in
##
## REAL: `types`' window `Data` and its first session; the tab's
## `DebuggerSession` over `newDapBackendService`, with its panel ViewModels,
## built as `session_viewmodels_test.nim` builds it (what
## `configureSessionMiddleware` does for a page-owned tab); the panel host and
## the resolver `ui_js` installs; the Test Results renderer, its view and its
## ViewModel, rendered into jsdom's DOM.
##
## THE ONE STAND-IN: the `ipc` object's `send` discards frames. There is no
## main process here, and nothing under test goes through it.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).
## Without `-d:nodejs` `std/unittest` cannot set the exit status, so this
## suite sets it.

import std/[unittest, jsffi, dom]

import ../types
import ../dap_backend
import ../ui/session_viewmodels
import ../ui/panel_host
import ../ui/test_results
from ../ui/pane_host_lookup import tabOfPaneHost
import ../viewmodel/session_vm
import ../viewmodel/sdk/debugger_session
from ../viewmodel/viewmodels/test_results_vm import TestResultsVM
import ../../ct_test/contracts
from isonim/web/dom_api as isonim_dom import nil
import isonim/core/[signals, computation]
import isonim/viewmodel

const ExpectedChecks = 11

var checks = 0
var failedChecks = 0
template ck(cond: untyped) =
  inc checks
  if not (cond):
    inc failedChecks
  check cond

template scenario(name: string; body: untyped) =
  block:
    let failedBefore = failedChecks
    body
    echo(if failedChecks == failedBefore: "  [OK] " else: "  [FAILED] ", name)

proc testItem(id: string): TestItem =
  TestItem(id: id, providerId: "noir-nargo", language: "noir",
           framework: "nargo test", name: id, kind: tikCase,
           file: "src/main.nr",
           range: SourceRange(startLine: 1, startColumn: 1,
                              endLine: 1, endColumn: 1),
           selector: id, parentId: "", tags: @[],
           location: LocationProvenance(source: lskParser, detail: "",
                                        confidence: lcHigh),
           stale: false, staleReason: "")

proc queryText(host: Element; selector: cstring): cstring {.importjs:
  "((#.querySelector(#) || {}).textContent || '')".}
proc countMatching(host: Element; selector: cstring): int {.importjs:
  "#.querySelectorAll(#).length".}

# ---------------------------------------------------------------------------
# The window: tab 0 with its session, as `configureSessionMiddleware` builds
# it, and the Test Results host inside that tab's container
# ---------------------------------------------------------------------------

let ipc = JsObject{}
ipc.send = proc(channel: cstring, packet: JsObject) = discard
data.ipc = ipc
data.dapApi.ipc = ipc
for content in Content:
  data.ui.componentMapping[content] = JsAssoc[int, Component]{}
  data.ui.openComponentIds[content] = @[]

let tab0 = data.sessions[0]
block:
  let vms = ensureViewModels(tab0)
  vms.debuggerSession = newDebuggerSession(newDapBackendService(tab0.dapApi))
  vms.vm = vms.debuggerSession.session
  vms.vm.initializePanelViewModels()

let container = document.createElement("div")
container.id = "session-container-0"
container.class = "session-container"
document.body.appendChild(container)
let host = document.createElement("div")
host.id = "testResultsComponent-0"
container.appendChild(host)
let paneHost = cast[isonim_dom.Element](host)

# The resolver `ui_js.configureWindowMiddleware` installs.
setPanelSessionResolver(proc(h: isonim_dom.Element): SessionViewModel =
  data.sessionVMOfTab(tabOfPaneHost(h)))

# The tab has no Test Results ViewModel until its pane asks for one, so the
# renderer below creates it, inside the pane's root.
let createdBeforeMount = not viewModelsOf(tab0).testResultsVM.isNil
var mount = mountPanel(paneHost, Content.TestResults)
let vm = testResultsVMOf(tab0)

scenario "the pane's renderer creates the tab's ViewModel, and the pane draws it":
  ck not createdBeforeMount
  ck not vm.isNil
  # No tests: the centred sentence is the pane's one message, and the
  # headline above it is blank (D-78, part89).
  ck queryText(host, ".test-results-headline") == ""
  ck queryText(host, ".test-results-empty:not(.hidden)") ==
    "No tests found in this project."

scenario "CONTROL: before a re-render, the pane follows the ViewModel":
  vm.catalog.val = @[testItem("one")]
  ck queryText(host, ".test-results-headline") == "1 test, not run yet"

scenario "closed and mounted again, the pane keeps the tab's live ViewModel":
  mount.dispose()
  mount = mountPanel(paneHost, Content.TestResults)
  ck testResultsVMOf(tab0) == vm
  ck not vm.isDisposed
  ck queryText(host, ".test-results-headline") == "1 test, not run yet"

scenario "after the re-render, the new pane follows the ViewModel":
  vm.catalog.val = @[testItem("one"), testItem("two")]
  ck vm.headline.val == "2 tests, not run yet"
  ck queryText(host, ".test-results-headline") == "2 tests, not run yet"
  ck countMatching(host, ".test-results-body .test-results-name") == 2

mount.dispose()

if checks != ExpectedChecks:
  echo "  [FAILED] every check ran: expected ", ExpectedChecks, ", ran ", checks
  inc failedChecks
echo "CHECKS: ", checks
if failedChecks > 0:
  {.emit: "process.exitCode = 1;".}
