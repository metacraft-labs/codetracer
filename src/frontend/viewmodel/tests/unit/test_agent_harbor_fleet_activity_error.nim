## The web fleet view colours an error-level activity line red only on a row
## with no failure line.
##
## A failed session's row carries a red failure line (`FleetRow.failureText`);
## an error-level activity line under it stays in the caption role, so one
## fault is not shown twice in red. An error-level activity line on a row
## with no failure line is the only red line of its row and keeps the error
## colour. The rule is `agent_harbor_words.activityLineIsError`, shared by
## the web, GPUI and terminal views; the web view states it as the
## `ah-fleet-activity-error` class, and the stylesheet's rule for that class
## (after `.ah-fleet-activity-line`, which it must override) draws it red.
## The stylesheet half is held by the StoryBook play check of
## `agent-harbor-fleet-failed` (`storybook/stories/lib/plays.js`), which runs
## in a browser; this suite holds the view half.
##
## The story data has no error-level activity outside a failed session, so
## the second case is made from it: the embedded synthetic fleet
## (`newFixtureDataSource`, no mock), with ONE failed session given the
## running status, served through the production `SnapshotDataSource` seam.
## Its error-level log line is then an activity line on a row with no
## failure line. The first case is made from it too: a failed row shows its
## newest error-level line once, as the failure line, so one failed session
## is given a second, older error-level line (`withSecondError`), which is an
## activity line under a failure line. The mock renderer is the one both
## `vm-unit` lanes drive.
##
## The last suite holds the fleet's other words (`agent_harbor_words`). The
## web, GPUI and terminal fleets all take them from there, and their own
## suites compare what they draw against those helpers, so a wrong word
## would pass every one of them. Here each is held to concrete words: a
## filter's count is in the body role while its filter is active, in the
## disabled role at 0 otherwise; each filter counts the rows it shows, so
## `All` counts the sessions listed, not the server's total; the meta line
## adds `×n` only for several agents; the header says `2 sessions` or
## `1 session`, and `3 of 5 sessions` while the server reports more than it
## listed or a filter shows some; and withheld prompts are said once:
## `prompts withheld by the server` when every listed prompt was, `prompts
## of 2 withheld by the server` when only some were. Those fleets are small
## listings of the suite's own, served through the same
## `SnapshotDataSource` seam.

import std/[unittest, tables, strutils]
import ../../../../common/assertion_tally

import isonim/core/owner
import nim_agents/agent_harbor/fleet_records
import nim_agents_isonim_viewmodels/agent_harbor/[data_source, fixture_source]
import isonim/testing/mock_dom

import ../../views/isonim_agent_harbor_fleet_view

const ExpectedAssertions = 30
var countedAssertions = 0
template ck(cond: untyped) =
  inc countedAssertions
  check cond

const ErrorClass = "ah-fleet-activity-error"

proc classOf(node: MockNode): string =
  if node.attributes.hasKey("class"): node.attributes["class"] else: ""

proc hasClassToken(node: MockNode; token: string): bool =
  for part in node.classOf.split(' '):
    if part == token: return true

proc collect(node: MockNode; token: string; into: var seq[MockNode]) =
  if node.hasClassToken(token): into.add node
  for child in node.children: collect(child, token, into)

proc all(node: MockNode; token: string): seq[MockNode] = collect(node, token, result)

proc fixtureSnapshot(): FleetSnapshot =
  var got: ref FleetSnapshot
  newFixtureDataSource().loadFleet proc(answer: DataResult[FleetSnapshot]) =
    doAssert answer.ok, answer.error
    got = new FleetSnapshot
    got[] = answer.value
  doAssert not got.isNil, "the fixture source answers synchronously"
  got[]

proc withRunningFailure(snapshot: FleetSnapshot): (FleetSnapshot, string) =
  ## The snapshot with its first failed session that logged an error-level
  ## line given the running status, and that session's id.
  result[0] = snapshot
  for s in result[0].sessions.mitems:
    if s.status == fsFailed:
      for a in s.recent:
        if a.level == "error":
          s.status = fsRunning
          s.rawStatus = "running"
          result[1] = s.id
          return
  doAssert false, "the fixture holds a failed session with an error-level line"

proc withSecondError(snapshot: FleetSnapshot): FleetSnapshot =
  ## The snapshot with a second, older error-level line logged by its first
  ## failed session that has one. A failed row shows its newest error-level
  ## line once, as the failure line, and leaves it out of the activity lines
  ## (`fleet_vm.toRow`), so the story data alone has no error-level ACTIVITY
  ## line under a failure line; this one is.
  result = snapshot
  for s in result.sessions.mitems:
    if s.status == fsFailed:
      for i, a in s.recent:
        if a.level == "error":
          var older = a
          older.text = "an earlier error, before the reason the session failed"
          older.timestampMs = a.timestampMs - 1
          s.recent.insert(older, i)
          return
  doAssert false, "the fixture holds a failed session with an error-level line"

proc mountFleet(snapshot: FleetSnapshot): (FleetSnapshotVM, MockNode) =
  var panel: MockNode
  var vm: FleetSnapshotVM
  createRoot proc(dispose: proc()) =
    vm = newFleetSnapshotVM(newSnapshotDataSource(snapshot))
    vm.load()
    panel = renderAgentHarborFleetPanel[MockRenderer, MockNode](MockRenderer(), vm)
  (vm, panel)

proc loadedFleet(snapshot: FleetSnapshot): FleetSnapshotVM =
  ## The fleet's viewmodel over `snapshot`, loaded and not drawn: the words
  ## are read from the viewmodel alone. The snapshot source answers at once.
  var vm: FleetSnapshotVM
  createRoot proc(dispose: proc()) =
    vm = newFleetSnapshotVM(newSnapshotDataSource(snapshot))
    vm.load()
  vm

proc entry(id: string; status: FleetStatus; awaitingInput = false;
           withheld = false): FleetSession =
  ## One session of a listing; `withheld`: the server left its prompt out.
  FleetSession(id: id, status: status, rawStatus: $status,
               awaitingInput: awaitingInput, promptWithheld: withheld,
               prompt: if withheld: "" else: "Work on " & id)

proc threeOfFive(): FleetSnapshot =
  ## Five sessions on the server, three of them listed: one running, one
  ## waiting for input, one failed.
  FleetSnapshot(total: 5, sessions: @[entry("a1", fsRunning),
    entry("b2", fsRunning, awaitingInput = true), entry("c3", fsFailed)])

suite "the shared rule":
  test "red only where the row has no failure line":
    let error = FleetRow(activity: @["x", "y"], activityLevels: @["error", "info"])
    ck activityLineIsError(error, 0)
    ck not activityLineIsError(error, 1)
    ck not activityLineIsError(error, 2)
    var failed = error
    failed.failureText = "build failed"
    ck not activityLineIsError(failed, 0)

suite "the web fleet view sets the error class by the rule":
  test "under a failure line no activity line carries it":
    let (vm, panel) = mountFleet(withSecondError(fixtureSnapshot()))
    var underFailure, errorLevel = 0
    for row in vm.rows:
      if row.failureText.len == 0: continue
      for i in 0 ..< row.activityLevels.len:
        if row.activityLevels[i] == "error": inc errorLevel
      inc underFailure
    # There is an error-level activity line under a failure line
    # (`withSecondError`), so a view that set the class from the level alone
    # would fail here.
    ck underFailure > 0
    ck errorLevel > 0
    ck panel.all(ErrorClass).len == 0

  test "on a row with no failure line an error-level line carries it":
    let (snapshot, id) = withRunningFailure(fixtureSnapshot())
    let (vm, panel) = mountFleet(snapshot)
    var row: FleetRow
    for r in vm.rows:
      if r.id == id: row = r
    ck row.id == id
    ck row.failureText.len == 0
    ck "error" in row.activityLevels
    let marked = panel.all(ErrorClass)
    ck marked.len >= 1
    var shownErrors = 0
    let shown = if row.expanded: row.activity.len else: min(1, row.activity.len)
    for i in 0 ..< shown:
      if activityLineIsError(row, i): inc shownErrors
    ck marked.len == shownErrors

suite "the fleet's words":
  test "a filter's count: the body role while active, disabled at 0, else the caption":
    ck filterCountInk(0, active = true) == (disabled: false, body: true)
    ck filterCountInk(4, active = true) == (disabled: false, body: true)
    ck filterCountInk(0, active = false) == (disabled: true, body: false)
    ck filterCountInk(4, active = false) == (disabled: false, body: false)

  test "each filter counts the rows it shows; All, the sessions listed, not the server's total":
    let vm = loadedFleet(threeOfFive())
    let counts = vm.counts
    ck counts.total == 5 and counts.listed == 3
    ck filterCount(counts, ffAll) == 3
    var counted, shown: seq[int]
    for filter in FleetFilter:
      vm.setFilter(filter)
      counted.add filterCount(counts, filter)
      shown.add vm.rows.len
    # All, needs input, running, queued, failed, ended.
    ck counted == @[3, 1, 1, 0, 1, 0]
    ck counted == shown

  test "the meta line counts the agents only when there are several":
    let row = FleetRow(shortId: "7f3a9c21", titleSource: "prompt",
                       agentLabel: "Claude 2.1.312", agentCount: 1,
                       repository: "acme/orbit", branch: "main", host: "build-02",
                       durationLabel: "12m")
    ck metaParts(row) == @["Claude 2.1.312", "acme/orbit \xC2\xB7 main", "build-02",
                           "7f3a9c21", "12m"]
    var team = row
    team.agentCount = 3
    ck metaParts(team)[0] == "Claude 2.1.312 \xC3\x973"
    var untold = row
    untold.agentCount = 0   # the server did not say
    ck metaParts(untold)[0] == "Claude 2.1.312"

  test "the header counts the sessions, out of more when the server or a filter has more":
    let partial = loadedFleet(threeOfFive())
    ck headerSummary(partial) == "3 of 5 sessions"
    partial.setFilter(ffRunning)
    ck headerSummary(partial) == "1 of 3 sessions"
    let whole = loadedFleet(FleetSnapshot(total: 2, sessions: @[entry("a1", fsRunning),
                                                                entry("c3", fsFailed)]))
    ck headerSummary(whole) == "2 sessions"
    # A server that reports no total has listed every session it has.
    let one = loadedFleet(FleetSnapshot(sessions: @[entry("a1", fsRunning)]))
    ck headerSummary(one) == "1 session"

  test "withheld prompts are said once; of how many, only when some are left":
    let partly = loadedFleet(FleetSnapshot(sessions: @[
      entry("a1", fsRunning, withheld = true), entry("b2", fsRunning),
      entry("c3", fsFailed, withheld = true)]))
    ck withheldNote(partly) == "prompts of 2 withheld by the server"
    let wholly = loadedFleet(FleetSnapshot(sessions: @[
      entry("a1", fsRunning, withheld = true), entry("c3", fsFailed, withheld = true)]))
    ck withheldNote(wholly) == "prompts withheld by the server"
    ck withheldNote(loadedFleet(threeOfFive())) == ""

whenEveryTestRan "every assertion ran":
  check countedAssertions == ExpectedAssertions
