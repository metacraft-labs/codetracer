## codetracer_no_legacy_apis -- grep gate (C target; it reads the tree).
##
## IsoNim's reactive core answers a ViewModel's asynchronous questions with
## async values (`isonim/services/async_value`): an answer to a replaced
## question never arrives, loading and pending are derived from what has
## arrived, and the value ends with its owner. The older resource, suspense
## and transition API is on its way out of IsoNim. This gate holds CodeTracer
## to both facts:
##
##  1. No Nim file of the repository (`src`, `ci`, `tests`, `tools`, `docs`,
##     tests and stories included) mentions the old resource, suspense or
##     transition API. There are no exceptions to this rule.
##  2. No product code of the front-end (`src/frontend`, its `tests`
##     directories excepted) keeps a generation counter or a stale guard
##     comparing against one, a hand-written loading flag, or a phase enum
##     with a loading member: the wiring an async value replaces. The sites
##     that still do are listed below, BY NAME, in `Listed`.
##
## The scanner, its rules and the list of retired names are IsoNim's
## (`isonim/testing/legacy_api_gate`, whose module documentation states each
## rule), so this gate follows the framework when the list changes. Text
## after a `#` is ignored, as are string literals for rule 2.
##
## THE EXCEPTION LIST FAILS BOTH WAYS. A finding that no entry names fails
## the gate, and so does an entry that names more sites than the tree has:
## when a site is ported, its entry is shortened or deleted in the same
## change, so the list only ever shrinks to what is really left. An entry
## names a site by file, rule and the source line's text (not its number, so
## unrelated edits above it do not move it), with the number of identical
## lines it covers. Each entry says what it is:
##
##  * `port`: wiring an async value replaces. The entry goes when the site is
##    ported.
##  * `keep`: the rule's pattern, but not asynchronous wiring (a lock's
##    generation in a shared store, a memo key, a domain state that happens
##    to have a pending member). The reason says why, and the entry stays.
##
## Vacuity: the first suite runs the scanner over planted snippets and
## requires each rule to fire on its snippet and stay quiet on a clean one;
## the second requires the list check to report an unlisted site and a stale
## entry; and the tree suite requires both scans to have read the files they
## must, and every entry of the list to be needed: removing it reports its
## sites.

import std/[os, strutils, tables, unittest]
import isonim/testing/legacy_api_gate

type
  Disposition = enum
    port ## wiring an async value replaces; the entry goes with the port
    keep ## not asynchronous wiring; the entry stays, for its reason

  ListedSite = tuple
    file, rule, text: string ## the site: file, rule, the line's text
    count: int               ## identical lines in that file it covers
    disposition: Disposition
    reason: string

const
  vm = "src/frontend/viewmodel/"
  vms = "src/frontend/viewmodel/viewmodels/"

  Listed: seq[ListedSite] = @[
    # -- the debugger's per-stop loads and the replay data store -----------
    (vm & "sdk/stop_loader.nim", "phase-enum PaneLoadStatus",
     "plsInFlight   ## asked, not answered", 1, keep,
     "the status each pane's async value derives; nothing writes it by hand"),
    (vms & "low_level_code_vm.nim", "loading-flag",
     "let listingPending = createSignal(false)", 1, port,
     "derived from the stop loader's low-level code value"),
    (vm & "store/replay_data_store.nim", "generation-counter",
     "store.sessionGeneration.val = store.sessionGeneration.val + 1", 1, port,
     "a session's state is an owned root that ends with the session"),
    (vm & "store/replay_data_store.nim", "loading-flag",
     "loadingState: createSignal(lsIdle),", 5, port,
     "the store's sections load through async values"),
    (vm & "store/types.nim", "phase-enum LoadingState",
     "lsLoading   ## Request sent, waiting for response", 1, port,
     "goes with the store's loading flags"),
    (vm & "store/types.nim", "phase-enum ReplayLifecycleStage",
     "rlsLoadingTrace", 1, port,
     "the trace load becomes an async value; the stage is derived from it"),
    (vms & "flow_vm.nim", "loading-flag",
     "let loadingState = createSignal(lsIdle)", 1, port,
     "the flow window is an async value"),
    (vms & "flow_vm.nim", "loading-flag",
     "let diffLoadingState = createSignal(lsIdle)", 1, port,
     "the diff flow is an async value"),
    (vms & "omniscience_viewport_protocol.nim", "generation-counter",
     "inc proto.viewportEpoch", 1, port,
     "the viewport's requests are replaced, not counted"),
    (vms & "event_log_vm.nim", "phase-enum MarkerLoadingPhase",
     "mlbLoading   ## §5.4.1 banner visible.", 1, port,
     "the marker load is an async stream; the banner is derived from it"),
    (vms & "event_log_vm.nim", "loading-flag",
     "let loadingBanner = createSignal(MarkerLoadingBanner(phase: mlbIdle, " &
     "loaded: 0, total: 0))", 1, port,
     "derived from the marker load"),
    (vms & "state_vm.nim", "loading-flag",
     "let loadingMore = createSignal(initHashSet[string]())", 1, port,
     "a value's history pages are async values"),
    (vms & "origin_chain_vm.nim", "loading-flag",
     "loading: createSignal(false),", 1, port,
     "the origin chain is an async value"),
    (vms & "origin_chain_vm.nim", "loading-flag",
     "inFlightSummary: createSignal(false),", 1, port,
     "the summary is an async value"),
    (vms & "origin_walk.nim", "phase-enum OriginQueryState",
     "oqPending = \"pending\"", 1, port,
     "derived from the origin chain's value"),
    (vms & "source_vm.nim", "loading-flag",
     "let pendingRequests = createSignal(newSeq[SourceLineRequest]())", 1,
     port, "the requests are derived from the viewport"),

    # -- panels ------------------------------------------------------------
    (vms & "filesystem_vm.nim", "loading-flag",
     "let loadingState = createSignal(lsLoading)", 1, port,
     "the tree's folders load through async values"),
    (vms & "vcs_vm.nim", "loading-flag",
     "loadingMore: createSignal(false),", 1, port,
     "the next page of history is an async value"),
    (vms & "test_results_vm.nim", "loading-flag",
     "let inFlight = createSignal(false)", 1, port,
     "a run is an action; in flight is derived from it"),
    (vms & "debug_controls_vm.nim", "loading-flag",
     "runTestsPending: createSignal(false),", 1, port,
     "Run Tests is an action; pending is derived from it"),
    (vms & "search_results_vm.nim", "loading-flag",
     "let loading = createSignal(false)", 1, port,
     "a search is an async value"),
    (vms & "welcome_screen_vm.nim", "loading-flag",
     "let loading = createSignal(false)", 1, port,
     "the recordings list is an async value"),
    (vms & "welcome_screen_vm.nim", "loading-flag",
     "let loadingRecordingId = createSignal(NO_LOADING_RECORDING)", 1, port,
     "opening a recording is an action; which one is derived from it"),
    ("src/frontend/gpui/host/certificate_indicator.nim", "generation-counter",
     "inc self.generation", 1, port,
     "the indicator's question is an async value"),
    ("src/frontend/gpui/host/certificate_indicator.nim", "generation-guard",
     "if reply.generation == self.generation:", 1, port,
     "goes with its counter"),
    (vms & "ci_panel_bridge.nim", "generation-counter",
     "inc b.generation", 1, port,
     "a refresh is an async value; an older one's answer never arrives"),
    (vms & "ci_panel_bridge.nim", "generation-guard",
     "if gen != b.generation:", 2, port,
     "goes with its counter"),
    (vms & "ci_panel_vm.nim", "loading-flag",
     "let isLoading = createSignal(false)", 1, port,
     "derived from the runs' async value"),
    (vms & "extensions_page_vm.nim", "loading-flag",
     "let loading = createSignal(false)", 1, port,
     "the catalog is an async value"),
    (vms & "extensions_page_vm.nim", "loading-flag",
     "let busyExtensionId = createSignal(\"\")", 1, port,
     "an install is an action; which one is derived from it"),
    (vms & "sequence_diagram_vm.nim", "generation-counter",
     "inc vm.requestGen", 2, port,
     "the diagram's load is an async value"),
    (vms & "sequence_diagram_vm.nim", "generation-guard",
     "if vmRef.requestGen != gen:", 2, port,
     "goes with its counter"),
    (vms & "sequence_diagram_vm.nim", "loading-flag",
     "loading: createSignal(false),", 1, port,
     "derived from the diagram's load"),
    (vms & "session_tab_records.nim", "phase-enum SessionSubTabState",
     "sstLoading = \"loading\"", 1, port,
     "a sub-tab's state is derived from its trace's load"),
    ("src/frontend/headless_app/session_tabs.nim",
     "phase-enum SessionSubTabState", "sstsLoading = \"loading\"", 1, port,
     "a sub-tab's state is derived from its trace's load"),

    # -- visual tools ------------------------------------------------------
    (vms & "pixel_history_vm.nim", "loading-flag",
     "loading: createSignal(false),", 1, port,
     "a pixel's history is an async value"),
    (vms & "shader_debug_vm.nim", "loading-flag",
     "loading: createSignal(false),", 1, port,
     "a shader trace is an async value"),
    (vms & "frame_viewer_vm.nim", "loading-flag",
     "loading: createSignal(false),", 1, port,
     "a frame is an async value"),

    # -- not asynchronous wiring -------------------------------------------
    (vm & "platform/project_store.nim", "generation-guard",
     "if existing.generation == 0:", 1, keep,
     "a project lock's generation in the shared store: the optimistic " &
     "concurrency check between tabs, not a request counter"),
    (vm & "platform/project_store.nim", "generation-guard",
     "if current.generation == held.generation and", 1, keep,
     "a project lock's generation in the shared store: the optimistic " &
     "concurrency check between tabs, not a request counter"),
    (vms & "horizontal_scroll.nim", "generation-guard",
     "if generation != w.generation:", 1, keep,
     "which output a measured width belongs to: a synchronous memo key"),
    (vms & "horizontal_scroll.nim", "generation-guard",
     "if generation != w.generation or lines.len < w.measured:", 1, keep,
     "which output a measured width belongs to: a synchronous memo key"),
    ("src/frontend/ui/key_router.nim", "generation-counter",
     "inc keymapGeneration", 2, keep,
     "invalidates the chord memo when the keymap changes; synchronous"),
    ("src/frontend/ui/key_router.nim", "generation-guard",
     "if not (chordMemo.valid and chordMemo.generation == keymapGeneration and",
     1, keep, "the chord memo's validity check; synchronous"),
    (vms & "build_output_model.nim", "phase-enum BuildStepState",
     "bssWaiting   ## Announced by `[n/m]` and not reached yet " &
     "(still running).", 1, keep,
     "a build step's progress as the build's output reports it"),
    ("src/frontend/index/hcr_launch.nim", "phase-enum HcrSessionPhase",
     "hcrWaitingForAgent = \"waiting-for-agent\"", 1, keep,
     "a launch's phase, written into the launch record"),
    ("src/frontend/tui/app/layout/binding.nim",
     "phase-enum LayoutActionStatus", "lasPending = \"pending\"", 1, keep,
     "a layout gesture under way, not a load"),
    (vms & "sequence_diagram_vm.nim", "phase-enum SequenceDeliveryState",
     "sdsPending = \"pending\"", 1, keep,
     "a recorded message's delivery, as the trace tells it"),
  ]

proc repoRoot(): string =
  ## The checkout: this file is `src/frontend/viewmodel/tests/unit/`.
  result = currentSourcePath()
  for _ in 1 .. 6:
    result = result.parentDir

proc productScan(): LegacyApiScan =
  ## Rule 2 (and 1) over the front-end's product code.
  scanSite(repoRoot(),
    [ScanRoot(dir: "src/frontend", product: true, minFiles: 1100)],
    required = ["src/frontend/viewmodel/sdk/stop_loader.nim",
                "src/frontend/viewmodel/store/replay_data_store.nim",
                "src/frontend/viewmodel/viewmodels/flow_vm.nim"],
    skipDirs = @defaultSkipDirs & @["tests"])

proc repositoryScan(): LegacyApiScan =
  ## Rule 1 over every Nim file of the repository, tests included. The
  ## book's gate and this one plant the retired names on purpose.
  let root = repoRoot()
  scanSite(root,
    [ScanRoot(dir: "src", minFiles: 2800), ScanRoot(dir: "ci", minFiles: 25),
     ScanRoot(dir: "tests", minFiles: 1), ScanRoot(dir: "tools", minFiles: 1),
     ScanRoot(dir: "docs", minFiles: 15)],
    required = ["src/frontend/viewmodel/tests/unit/test_stop_loader.nim",
                "docs/book-isonim/src/main.nim"],
    skipFiles = [currentSourcePath(),
                 root / "docs/book-isonim/tests/test_no_legacy_apis.nim"])

proc isRetiredApiRule(rule: string): bool =
  rule in ["legacy-api", "legacy-import"]

proc key(file, rule, text: string): string =
  file & "\t" & rule & "\t" & text.strip

type Reconciled = object
  unlisted: seq[LegacyApiFinding] ## findings no entry covers
  stale: seq[string]              ## entries naming more sites than exist

proc reconcile(findings: openArray[LegacyApiFinding];
               exceptions: openArray[ListedSite]): Reconciled =
  ## Holds the findings against the list. A finding is covered while its
  ## entry's count lasts; the rest are unlisted. An entry whose count is not
  ## used up names sites the tree no longer has.
  var budget = initTable[string, int]()
  for e in exceptions:
    budget.mgetOrPut(key(e.file, e.rule, e.text), 0) += e.count
  for f in findings:
    let k = key(f.file, f.rule, f.text)
    if budget.getOrDefault(k) > 0:
      budget[k] -= 1
    else:
      result.unlisted.add f
  for e in exceptions:
    let k = key(e.file, e.rule, e.text)
    if budget.getOrDefault(k) > 0:
      result.stale.add e.file & ": " & e.rule & ": `" & e.text & "` lists " &
        $budget[k] & " more site(s) than the tree has"
      budget[k] = 0

proc gateFindings(): seq[LegacyApiFinding] =
  ## Rule 2 from the product scan, rule 1 from the whole-repository scan
  ## (which also reads the product files), so no finding is counted twice.
  for f in productScan().findings:
    if not f.rule.isRetiredApiRule: result.add f
  for f in repositoryScan().findings:
    if f.rule.isRetiredApiRule: result.add f

suite "codetracer_no_legacy_apis -- the scanner sees what it must (vacuity)":
  test "each rule fires on its planted use":
    check scanSource("x.nim", "let r = createResource(fetchIt)", false).len == 1
    check scanSource("x.nim", "import isonim/core/suspense", false).len == 1
    check scanSource("x.nim", "  startTransition(proc() = discard)", false).len == 1
    let counter = "proc ask(vm: Vm) =\n  inc vm.requestGen\n" &
      "proc answered(vm: Vm; gen: int): bool =\n  gen == vm.requestGen\n"
    let found = scanSource("x.nim", counter, true)
    check found.len == 2
    check found[0].rule == "generation-counter"
    check found[1].rule == "generation-guard"
    check scanSource("x.nim", "let isLoading = createSignal(false)",
                     true)[0].rule == "loading-flag"
    let phase = "type\n  LoadPhase* = enum\n    lpIdle, lpLoading, lpReady\n"
    check scanSource("x.nim", phase, true)[0].rule == "phase-enum LoadPhase"

  test "clean code, comments and test-only rule 2 stay quiet":
    check scanSource("x.nim", "# createResource was the old way", false).len == 0
    check scanSource("x.nim", "let q = createSignal(\"\")", true).len == 0
    check scanSource("x.nim", "inc vm.requestGen", false).len == 0
    check scanSource("x.nim", "type SearchMode* = enum smClient, smServer",
                     true).len == 0

suite "codetracer_no_legacy_apis -- the exception list fails both ways":
  let planted = scanSource("src/a.nim",
    "let loading = createSignal(false)\nlet busy = createSignal(false)\n" &
    "let loading = createSignal(false)\n", true)

  test "the planted sites are three loading flags":
    check planted.len == 3

  test "a site no entry names is reported":
    let r = reconcile(planted, [(file: "src/a.nim", rule: "loading-flag",
      text: "let loading = createSignal(false)", count: 2,
      disposition: port, reason: "planted")])
    check r.stale.len == 0
    check r.unlisted.len == 1
    check r.unlisted[0].line == 2

  test "an entry naming more sites than exist is reported":
    let r = reconcile(planted, [
      (file: "src/a.nim", rule: "loading-flag",
       text: "let loading = createSignal(false)", count: 3,
       disposition: port, reason: "planted"),
      (file: "src/a.nim", rule: "loading-flag",
       text: "let busy = createSignal(false)", count: 1,
       disposition: port, reason: "planted"),
      (file: "src/b.nim", rule: "loading-flag",
       text: "let gone = createSignal(false)", count: 1,
       disposition: port, reason: "planted")])
    check r.unlisted.len == 0
    check r.stale.len == 2

  test "an entry covers its own file, rule and text only":
    let r = reconcile(planted, [(file: "src/other.nim", rule: "loading-flag",
      text: "let loading = createSignal(false)", count: 2,
      disposition: port, reason: "planted"),
      (file: "src/a.nim", rule: "generation-guard",
       text: "let busy = createSignal(false)", count: 1,
       disposition: port, reason: "planted")])
    check r.unlisted.len == 3
    check r.stale.len == 2

suite "codetracer_no_legacy_apis -- the repository":
  let findings = gateFindings()

  test "no file uses the old resource/suspense/transition API":
    var retired = 0
    for f in findings:
      if f.rule.isRetiredApiRule:
        checkpoint $f
        inc retired
    check retired == 0

  test "every site of hand-written async wiring is named in the list, and every entry is still needed":
    let r = reconcile(findings, Listed)
    for f in r.unlisted: checkpoint "not listed: " & $f
    for s in r.stale: checkpoint "stale entry: " & s
    check r.unlisted.len == 0
    check r.stale.len == 0

  test "removing any entry reports its sites (each entry is needed)":
    for i, e in Listed:
      var without = Listed
      without.delete(i)
      let r = reconcile(findings, without)
      checkpoint e.file & ": " & e.rule & ": " & e.text
      check r.unlisted.len == e.count
      check r.stale.len == 0

  test "every entry gives its reason, and keeps say why they are not async wiring":
    for e in Listed:
      checkpoint e.file & ": " & e.rule
      check e.reason.len > 0
      check e.count > 0
      check e.file.startsWith("src/frontend/")

  test "both scans cover the tree (a scan that reads nothing would pass)":
    let product = productScan()
    let repository = repositoryScan()
    checkpoint "product files " & $product.files.len & ", repository files " &
      $repository.files.len
    for g in product.coverageGaps: checkpoint g
    for g in repository.coverageGaps: checkpoint g
    check product.coverageGaps.len == 0
    check repository.coverageGaps.len == 0
    # The product scan leaves the tests out; the repository scan reads them.
    check "src/frontend/viewmodel/tests/unit/test_stop_loader.nim" notin
      product.files
    check "src/frontend/viewmodel/tests/unit/test_stop_loader.nim" in
      repository.files
