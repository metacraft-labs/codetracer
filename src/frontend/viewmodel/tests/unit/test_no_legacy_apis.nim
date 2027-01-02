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
##     directories excepted) keeps a stale guard (an answer that compares a
##     number taken when it was asked for with a counter that has moved on), a
##     hand-written loading flag, or a phase enum with a loading member: the
##     wiring an async value replaces. The sites the scans find are
##     listed below, BY NAME, in `Listed`.
##
## The retired names, the loading flags and the phase enums are IsoNim's
## (`isonim/testing/legacy_api_gate`, whose module documentation states each
## rule), so this gate follows the framework when the list changes. The stale
## guards are found by `stale_guard_scan`, by their shape. IsoNim's two rules
## for them go by the counter's name (`gen`, `generation`, `epoch`): they
## missed every guard over a `requestSerial` or a `runId`, and they reported a
## `generation` that has nothing to do with a request, in any file, once one
## file counted a field of that name. Comments and, for rule 2, string
## literals are ignored.
##
## SOME GUARDS NO SCAN FINDS. One that compares the question rather than a
## number (`if vm.searchQuery.val == query`) cannot be told from any other
## comparison, and one that compares a copy of its counter is out of the
## scan's sight (`stale_guard_scan` lists what it does not see). Those known,
## from reading the code, are in `GuardsByReading`, each by its comparison,
## and an entry whose comparison is gone fails the gate. A new one is not
## reported.
##
## IF YOUR CHANGE TURNED THIS GATE RED, the failure says which site and what
## to do: load through an async value (`isonim/services/async_value`; the
## stop loader and the store's call-trace section are examples), or, when the
## site is not wiring an async value replaces, add an entry with `keep` and
## the reason.
##
## THE EXCEPTION LIST FAILS BOTH WAYS. A finding that no entry names fails
## the gate, and so does an entry that names more sites than the tree has:
## when a site is ported, its entry is shortened or deleted in the same
## change, so the list only ever shrinks to what is really left. An entry
## names a site by file, rule and what the site is called (a stale guard's
## counter, a loading flag's name; a phase enum's name is in its rule), so an
## edit to the line, or a further guard on a listed counter, does not move it.
## `count` is the number of flags of that name in the file. Each entry says
## what it is:
##
##  * `port`: wiring an async value replaces. The entry goes when the site is
##    ported.
##  * `keep`: the rule's pattern, but not wiring an async value replaces: a
##    timer's serial, a domain state that happens to have a pending member,
##    or a load's state that stays a signal because a mirrored window is told
##    it. The reason says why, and the entry stays.
##
## Vacuity: the first suite runs the scanner over planted snippets and
## requires each rule to fire on its snippet and stay quiet on a clean one;
## the second requires the list check to report an unlisted site and a stale
## entry; and the tree suite requires both scans to have read the files they
## must, and every entry of the list to be needed: removing it reports its
## sites.

import std/[os, strutils, tables, unittest]
import isonim/testing/legacy_api_gate
import ./stale_guard_scan

type
  Disposition = enum
    port ## wiring an async value replaces; the entry goes with the port
    keep ## not for an async value to replace; the entry stays, for its reason

  ListedSite = tuple
    file, rule, name: string ## the site: file, rule, what it is called
    count: int               ## sites of that name in the file it covers
    disposition: Disposition
    reason: string

  ReadGuard = tuple
    ## A stale guard known from reading the code; each is owed its port,
    ## unless its reason says that it stays.
    file: string
    code: string   ## the comparison, as the file writes it
    reason: string

  Site = object
    ## One finding of rule 2, or of the scan's rule 1.
    file, rule, name: string
    line: int
    text: string ## the source line

const
  StaleGuardRule = "stale-guard"

  vm = "src/frontend/viewmodel/"
  vms = "src/frontend/viewmodel/viewmodels/"

  MarkerBannerIssue =
    "2026-12-10-source-comment-and-toml-correlation-markers-never-fire-because-no-session-scans-for-them"

  Listed: seq[ListedSite] = @[
    # -- the debugger's per-stop loads and the replay data store -----------
    (vm & "sdk/stop_loader.nim", "phase-enum PaneLoadStatus", "", 1,
     keep, "the status each pane's async value derives; nothing writes it " &
     "by hand"),
    (vms & "low_level_code_vm.nim", "loading-flag", "listingPending", 1,
     port, "derived from the stop loader's low-level code value"),
    (vm & "store/replay_data_store.nim", "loading-flag", "loadingState", 4,
     port, "the store's sections load through async values"),
    (vm & "store/types.nim", "phase-enum LoadingState", "", 1,
     port, "goes with the store's loading flags"),
    (vm & "store/types.nim", "phase-enum ReplayLifecycleStage", "", 1,
     port, "the trace load becomes an async value; the stage is derived " &
     "from it"),
    (vms & "flow_vm.nim", "loading-flag", "loadingState", 1,
     keep, "the newest flow request's state, set by its answer; a signal " &
     "because a mirror, which asks nothing, is told it"),
    (vms & "flow_vm.nim", "loading-flag", "diffLoadingState", 1,
     keep, "the same, for the diff flow"),
    (vms & "event_log_vm.nim", "phase-enum MarkerLoadingPhase", "", 1,
     keep, "no request to wait for: the banner shows progress events nothing " &
     "sends yet (codetracer-pm issue `" & MarkerBannerIssue & "`)"),
    (vms & "event_log_vm.nim", "loading-flag", "loadingBanner", 1,
     keep, "the banner of MarkerLoadingPhase, for the same reason"),
    (vms & "state_vm.nim", "loading-flag", "loadingMore", 1,
     keep, "the rows whose next elements load, told to the windows that show " &
     "this session; each row's load is an async value"),
    (vms & "origin_chain_vm.nim", "loading-flag", "loading", 1,
     keep, "mirrored: a mirror has the side panel's signals, not the async " &
     "value behind them; written where a question is asked, settles or is " &
     "dropped"),
    (vms & "origin_walk.nim", "phase-enum OriginQueryState", "", 1,
     keep, "one value for the terminal's status line, computed from the " &
     "side panel's signals and never stored"),

    # -- panels ------------------------------------------------------------
    (vms & "filesystem_vm.nim", "loading-flag", "loadingState", 1,
     port, "the tree's folders load through async values"),
    (vms & "test_results_vm.nim", "loading-flag", "inFlight", 1,
     port, "a run is an action; in flight is derived from it"),
    (vms & "search_results_vm.nim", "loading-flag", "loading", 1,
     keep, "mirrored: a mirror has the pane's signals, not the async stream " &
     "behind them; set where a search starts, cleared by its first batch"),
    (vms & "welcome_screen_vm.nim", "loading-flag", "loading", 1,
     port, "the recordings list is an async value"),
    (vms & "welcome_screen_vm.nim", "loading-flag", "loadingRecordingId", 1,
     port, "opening a recording is an action; which one is derived from it"),
    (vms & "ci_panel_vm.nim", "loading-flag", "isLoading", 1,
     port, "derived from the runs' async value"),
    (vms & "extensions_page_vm.nim", "loading-flag", "loading", 1,
     port, "the catalog is an async value"),
    (vms & "extensions_page_vm.nim", "loading-flag", "busyExtensionId", 1,
     port, "an install is an action; which one is derived from it"),
    (vms & "sequence_diagram_vm.nim", "loading-flag", "loading", 1,
     port, "derived from the diagram's load"),
    (vms & "session_tab_records.nim", "phase-enum SessionSubTabState", "", 1,
     port, "a sub-tab's state is derived from its trace's load"),
    ("src/frontend/headless_app/session_tabs.nim",
     "phase-enum SessionSubTabState", "", 1,
     port, "a sub-tab's state is derived from its trace's load"),

    # -- visual tools ------------------------------------------------------
    (vms & "pixel_history_vm.nim", "loading-flag", "loading", 1,
     port, "a pixel's history is an async value"),
    (vms & "shader_debug_vm.nim", "loading-flag", "loading", 1,
     port, "a shader trace is an async value"),

    # -- hand-written stale guards ------------------------------------------
    (vm & "store/replay_data_store.nim", StaleGuardRule, "localsRequestSeq",
     1, port, "the store's own locals request is an async value"),
    (vm & "sdk/breakpoints.nim", StaleGuardRule, "breakpointRequests", 1,
     port, "a file's breakpoint request is an async value; one per file"),
    (vms & "ci_panel_bridge.nim", StaleGuardRule, "generation", 1, port,
     "a refresh is an async value; an older one's answer never arrives"),
    (vms & "sequence_diagram_vm.nim", StaleGuardRule, "requestGen", 1, port,
     "the diagram's load is an async value"),
    (vms & "pixel_history_vm.nim", StaleGuardRule, "requestSerial", 1, port,
     "a pixel's history is an async value"),
    (vms & "shader_debug_vm.nim", StaleGuardRule, "requestSerial", 1, port,
     "a shader trace is an async value"),
    ("src/frontend/ui/unified_diff.nim", StaleGuardRule,
     "unifiedDiffHydrationSerial", 1, port,
     "a tab's recorded calls are an async value; one per tab"),
    ("src/frontend/ui/agent_activity.nim", StaleGuardRule, "branchRead", 1,
     port, "a pane's branches are an async value of its folder and session"),
    ("src/frontend/ui/build.nim", StaleGuardRule, "desktopBuildsRequested",
     1, keep, "whether the call just made started a build; synchronous"),
    (vm & "views/table_overflow_native.nim", StaleGuardRule,
     "nativeHoverSerial", 1, keep,
     "a hover's timer, not an answer: a timer cannot be asked for again"),

    # -- not asynchronous wiring -------------------------------------------
    (vms & "build_output_model.nim", "phase-enum BuildStepState", "", 1,
     keep, "a build step's progress as the build's output reports it"),
    ("src/frontend/index/hcr_launch.nim", "phase-enum HcrSessionPhase", "", 1,
     keep, "a launch's phase, written into the launch record"),
    ("src/frontend/tui/app/layout/binding.nim",
     "phase-enum LayoutActionStatus", "", 1,
     keep, "a layout gesture under way, not a load"),
    (vms & "sequence_diagram_vm.nim", "phase-enum SequenceDeliveryState", "", 1,
     keep, "a recorded message's delivery, as the trace tells it"),
  ]

  GuardsByReading: seq[ReadGuard] = @[
    # Guards that compare the question.
    (vms & "calltrace_vm.nim", "theVm.searchQuery.val == query",
     "a call-trace search is an async value of its query"),
    (vms & "low_level_code_vm.nim", "theVm.instructions.val != listing",
     "the source text is an async value of the listing"),
    (vms & "step_list_vm.nim", "vm.currentLocation.val.rrTicks == asked",
     "the step list is an async value of its location"),
    (vms & "flow_vm.nim", "not request.replaced",
     "stays: the engine answers on an event that names no request, so the " &
     "ViewModel keeps its requests in order to tell whose answer it is; " &
     "an async value could not tell it either"),
    (vms & "terminal_output_vm.nim", "askedAtTicks == vm.currentRRTicks.val",
     "the current line is an async value of the position"),
    (vms & "terminal_output_vm.nim", "ticks == vm.currentRRTicks.val",
     "the screen shown is an async value of the position"),
    ("src/frontend/ui/shared_editor_lsp.nim",
     "st.hoverAt != (line1, column)",
     "a hover's text is an async value of the place pointed at"),
    # Guards that compare a copy of their counter.
    ("src/frontend/ui/generated_code.nim", "id != pendingNimCCompile.id",
     "the compiled listing is an async value of the file asked for"),
    ("src/frontend/ui/trace.nim",
     "response.tableUpdate.data.draw == self.drawId",
     "a page of the tracepoint table is an async value of the draw"),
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

proc key(file, rule, name: string): string =
  file & "\t" & rule & "\t" & name

proc `$`(s: Site): string =
  s.file & ":" & $s.line & ": " & s.rule & ": " & s.text.strip

proc siteOf(f: LegacyApiFinding): Site =
  ## The site a finding of IsoNim's scanner is. A loading flag is called what
  ## its `createSignal` is assigned to: the last name before the first `:` or
  ## `=`.
  result = Site(file: f.file, rule: f.rule, line: f.line, text: f.text)
  if f.rule == "loading-flag":
    var name = ""
    for c in f.text:
      if c in IdentChars:
        name.add c
      else:
        if name.len > 0: result.name = name
        name = ""
        if c in {':', '='}: break

proc isGuardRule(rule: string): bool =
  ## IsoNim's rules for counters and guards, which go by the counter's name;
  ## `staleGuardSites` looks for the shape instead.
  rule in ["generation-counter", "generation-guard"]

proc staleGuardSites(file, text: string): seq[Site] =
  ## The counters `file` guards answers with: one site for each, at its
  ## first guard.
  let lines = text.splitLines
  for c in staleGuards(text):
    var known = false
    for s in result:
      if s.name == c.name: known = true
    if not known:
      result.add Site(file: file, rule: StaleGuardRule, name: c.name,
                      line: c.line, text: lines[c.line - 1])

type Reconciled = object
  unlisted: seq[Site]             ## findings no entry covers
  stale: seq[string]              ## entries naming more sites than exist

proc reconcile(findings: openArray[Site];
               exceptions: openArray[ListedSite]): Reconciled =
  ## Holds the findings against the list. A finding is covered while its
  ## entry's count lasts; the rest are unlisted. An entry whose count is not
  ## used up names sites the tree no longer has.
  var budget = initTable[string, int]()
  for e in exceptions:
    budget.mgetOrPut(key(e.file, e.rule, e.name), 0) += e.count
  for f in findings:
    let k = key(f.file, f.rule, f.name)
    if budget.getOrDefault(k) > 0:
      budget[k] -= 1
    else:
      result.unlisted.add f
  for e in exceptions:
    let k = key(e.file, e.rule, e.name)
    if budget.getOrDefault(k) > 0:
      result.stale.add e.file & ": " & e.rule & ": `" & e.name & "` lists " &
        $budget[k] & " more site(s) than the tree has"
      budget[k] = 0

proc gateFindings(): seq[Site] =
  ## Rule 2 from the product scan, rule 1 from the whole-repository scan
  ## (which also reads the product files), so no finding is counted twice.
  ## The stale guards are looked for in the files the product scan read.
  let product = productScan()
  for f in product.findings:
    if not (f.rule.isRetiredApiRule or f.rule.isGuardRule):
      result.add siteOf(f)
  for file in product.files:
    result.add staleGuardSites(file, readFile(repoRoot() / file))
  for f in repositoryScan().findings:
    if f.rule.isRetiredApiRule: result.add siteOf(f)

const
  RetiredAdvice = "This API is leaving IsoNim, and the rule has no " &
    "exceptions: load it through an async value " &
    "(isonim/services/async_value)."
  UnlistedAdvice = "Load it through an async value " &
    "(isonim/services/async_value), or, when an async value cannot " &
    "replace it, add a `keep` entry with the reason to `Listed` in " &
    "test_no_legacy_apis.nim."
  StaleAdvice = "The site is gone: shorten or delete its entry in `Listed` " &
    "in test_no_legacy_apis.nim."

proc explain(r: Reconciled) =
  ## What a red gate says: each site, and what to do about it.
  for f in r.unlisted:
    checkpoint "not listed: " & $f & "\n  " &
      (if f.rule.isRetiredApiRule: RetiredAdvice else: UnlistedAdvice)
  for s in r.stale: checkpoint "stale entry: " & s & "\n  " & StaleAdvice

suite "codetracer_no_legacy_apis -- the scanner sees what it must (vacuity)":
  test "each rule fires on its planted use":
    check scanSource("x.nim", "let r = createResource(fetchIt)", false).len == 1
    check scanSource("x.nim", "import isonim/core/suspense", false).len == 1
    check scanSource("x.nim", "  startTransition(proc() = discard)", false).len == 1
    check scanSource("x.nim", "let isLoading = createSignal(false)",
                     true)[0].rule == "loading-flag"
    let phase = "type\n  LoadPhase* = enum\n    lpIdle, lpLoading, lpReady\n"
    check scanSource("x.nim", phase, true)[0].rule == "phase-enum LoadPhase"

  test "clean code, comments and test-only rule 2 stay quiet":
    check scanSource("x.nim", "# createResource was the old way", false).len == 0
    check scanSource("x.nim", "let q = createSignal(\"\")", true).len == 0
    check scanSource("x.nim", "type SearchMode* = enum smClient, smServer",
                     true).len == 0

suite "codetracer_no_legacy_apis -- stale guards are found by their shape":

  proc guards(source: string): seq[string] =
    for s in staleGuardSites("src/a.nim", source): result.add s.name

  # A counter under a name IsoNim's rule does not know, and the answer that
  # compares the number it was sent with.
  const Load = """
proc load(vm: Vm) =
  inc vm.requestSerial
  let serial = vm.requestSerial
  onComplete(vm.client.fetch(),
    proc(rows: seq[Row]) =
      if serial != vm.requestSerial:
        return
      vm.rows.val = rows)
"""

  test "a captured number, under any counter name":
    check guards(Load) == @["requestSerial"]
    # What the rule by name saw of it.
    check scanSource("src/a.nim", Load, true).len == 0

  test "a number handed to the routine that takes the answer":
    check guards("""
proc search(vm: Vm; query: string) =
  vm.runId += 1
  vm.onSearch(vm.runId, query)

proc acceptBatch(vm: Vm; runId: int; rows: seq[Row]): bool =
  if runId != vm.runId: return false
  true
""") == @["runId"]

  test "a number the answer carries":
    check guards("""
proc ask(self: Indicator) =
  inc self.generation
  send(Request(generation: self.generation))

proc poll(self: Indicator; reply: Reply) =
  if reply.generation == self.generation: self.model = reply.model
""") == @["generation"]

  test "a counter in a signal, in a table and in a module's variable":
    check guards("""
proc cancel(vm: Vm) =
  vm.latest.val = vm.latest.val + 1

proc apply(vm: Vm; id: int) =
  if id != vm.latest.val: return
""") == @["latest"]
    check guards("""
proc request(store: Store; path: string) =
  let number = store.requests.getOrDefault(path) + 1
  store.requests[path] = number
  onComplete(store.send(path), proc(answer: JsonNode) =
    if store.requests.getOrDefault(path) == number: store.apply(answer))
""") == @["requests"]
    check guards("""
var
  hydration = 0

proc load() =
  inc hydration
  let mine = hydration
  later(proc() =
    if mine == hydration: show())
""") == @["hydration"]

  test "every counter of a file is a site, once, however many guards it has":
    check guards(Load & Load.replace("requestSerial", "frameSerial") &
                 Load) == @["requestSerial", "frameSerial"]

  test "a `generation` that numbers no request passes, in any file":
    # A lock's number, compared with a constant and with another lock's.
    let lock = """
proc take(existing: Lock) =
  if existing.generation == 0: create()

proc save(held: Lock) =
  let current = read()
  if current.generation == held.generation: write()
"""
    check guards(lock) == newSeq[string]()
    # The rule by name reports both lines of it once any file of the site
    # counts a field called `generation`; this scan reads one file at a time.
    check guards("proc ask(b: Bridge) = inc b.generation\n") ==
      newSeq[string]()

  test "a synchronous before-and-after check passes":
    check guards("""
proc press(self: Menu; key: string) =
  let before = self.vm.revision
  inc self.vm.revision
  self.handle(key)
  if self.vm.revision != before: self.redraw()
""") == newSeq[string]()

  test "a cursor, which is set as well as counted, passes":
    check guards("""
proc next(m: Model) =
  m.selected += 1

proc reset(m: Model; at: int) =
  m.selected = at

proc isSelected(m: Model; index: int): bool =
  index == m.selected
""") == newSeq[string]()

  test "a module's variable that is set, or lowered, passes":
    check guards("""
var selected = 0

proc next() =
  selected += 1

proc choose(at: int) =
  selected = at

proc isSelected(index: int): bool =
  index == selected
""") == newSeq[string]()
    check guards("""
var depth = 0

proc enter() = inc depth

proc leave(at: int): bool =
  dec depth
  at == depth
""") == newSeq[string]()

  test "a module's variable that starts from another number is a counter":
    check guards("""
var serial = 1

proc ask() =
  inc serial
  send(serial = serial)

proc apply(asked: int) =
  if asked != serial: return
""") == @["serial"]

  test "a number assigned into the request is still the counter's":
    check guards("""
proc ask(self: Indicator) =
  inc self.generation
  var r = Request()
  r.generation = self.generation
  send(r)

proc poll(self: Indicator; reply: Reply) =
  if reply.generation == self.generation: self.model = reply.model
""") == @["generation"]

  test "a number handed on by way of a local or of a module's variable too":
    check guards("""
proc ask(self: Indicator) =
  inc self.generation
  let mine = self.generation
  var r = Request()
  r.generation = mine
  send(r)

proc poll(self: Indicator; reply: Reply) =
  if reply.generation == self.generation: self.model = reply.model
""") == @["generation"]
    check guards("""
var serial = 0

proc ask(r: Request) =
  inc serial
  r.serial = serial

proc apply(asked: int) =
  if asked != serial: return
""") == @["serial"]

  test "a local of one routine says nothing about another's parameter":
    check guards("""
proc next(vm: Model) =
  let selected = vm.selected
  vm.selected += 1

proc select(self: Model; selected: int) =
  self.selected = selected

proc isSelected(vm: Model; index: int): bool =
  index == vm.selected
""") == newSeq[string]()

  test "a cursor that is put back from a saved one passes":
    check guards("""
proc next(m: Model) =
  m.selected += 1

proc restore(m: Model; saved: Saved) =
  m.selected = saved.selected

proc isSelected(m: Model; index: int): bool =
  index == m.selected
""") == newSeq[string]()

  test "code is found whatever its layout, but not in a comment or a string":
    check hasCode("if ok and\n    vm.at.val ==   asked: # yes\n",
                  "vm.at.val == asked")
    check not hasCode("# vm.at.val == asked\necho \"vm.at.val == asked\"\n",
                      "vm.at.val == asked")
    check not hasCode("if vm.at.val == askedAt: discard\n",
                      "vm.at.val == asked")
    check not hasCode("discard\n", "")

  test "comments and strings do not count":
    check guards("""
proc load(vm: Vm; serial: int) =
  inc vm.serials   # if serial != vm.serials: return
  echo "serial != vm.serials"
""") == newSeq[string]()

  test "a guard over two lines is found, at its first line":
    let found = staleGuardSites("src/a.nim", """
proc bump(vm: Vm) = inc vm.serial

proc apply(vm: Vm; asked: int) =
  if asked !=
      vm.serial: return
""")
    check found.len == 1
    check found[0].line == 4

suite "codetracer_no_legacy_apis -- the exception list fails both ways":
  var planted: seq[Site]
  for f in scanSource("src/a.nim",
      "let loading = createSignal(false)\nlet busy = createSignal(false)\n" &
      "let loading = createSignal(false)\n", true):
    planted.add siteOf(f)

  test "the planted sites are three loading flags":
    check planted.len == 3

  test "a site no entry names is reported":
    let r = reconcile(planted, [(file: "src/a.nim", rule: "loading-flag",
      name: "loading", count: 2,
      disposition: port, reason: "planted")])
    check r.stale.len == 0
    check r.unlisted.len == 1
    check r.unlisted[0].line == 2

  test "an entry naming more sites than exist is reported":
    let r = reconcile(planted, [
      (file: "src/a.nim", rule: "loading-flag",
       name: "loading", count: 3,
       disposition: port, reason: "planted"),
      (file: "src/a.nim", rule: "loading-flag",
       name: "busy", count: 1,
       disposition: port, reason: "planted"),
      (file: "src/b.nim", rule: "loading-flag",
       name: "gone", count: 1,
       disposition: port, reason: "planted")])
    check r.unlisted.len == 0
    check r.stale.len == 2

  test "an entry covers its own file, rule and text only":
    let r = reconcile(planted, [(file: "src/other.nim", rule: "loading-flag",
      name: "loading", count: 2,
      disposition: port, reason: "planted"),
      (file: "src/a.nim", rule: "generation-guard",
       name: "busy", count: 1,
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
    explain r
    check r.unlisted.len == 0
    check r.stale.len == 0

  test "every guard listed from reading is still in its file":
    for e in GuardsByReading:
      let found = hasCode(readFile(repoRoot() / e.file), e.code)
      if not found:
        checkpoint e.file & ": `" & e.code & "` is gone: delete its entry " &
          "in `GuardsByReading`, or, when the guard was only reworded, " &
          "correct the entry"
      check found
      check e.reason.len > 0

  test "removing any entry reports its sites (each entry is needed)":
    for i, e in Listed:
      var without = Listed
      without.delete(i)
      let r = reconcile(findings, without)
      checkpoint e.file & ": " & e.rule & ": " & e.name
      check r.unlisted.len == e.count
      check r.stale.len == 0

  test "every entry gives its reason, and keeps say why they stay":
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
