## test_async_connectors_logical_calltrace_and_fork_join_vm.nim
##
## Headless ViewModel & IsoNim view verification for:
## - Call Trace interactive async connectors (↗ / ↙ / ⊘) and navigation
## - Step Into Async (forward & reverse) and async-aware click motions on
##   variables, literals, and async keywords
## - Physical <-> Logical Call Trace toggle (hiding interleaved event-loop
##   frames while preserving real callKey / rrTicks / location jumps)
## - Unified Fork-Join parallelism reconstruction and visualization across
##   real OS threads, async tasks (JS/Python/Nim), and Go goroutines
##
## Mock justification: uses `MockBackend` and `MockRenderer` for deterministic
## headless VM + DOM-tree assertions across native and JS lanes. Real-trace
## replay-server integration is verified in
## `tests/integration/test_async_connectors_real_trace.nim`.

import std/[json, options, sequtils, strutils, tables, unittest]

import isonim/core/[signals, computation, owner]
import isonim/testing/mock_dom

import ../../backend/[backend_service, mock_backend]
import ../../store/[replay_data_store, types]
import ../../viewmodels/[calltrace_vm, debug_controls_vm, async_click_motion, origin_chain_types]
import ../../views/isonim_calltrace_view
import ../../input/pane_presses

proc findNodesByClass(root: MockNode; cls: string): seq[MockNode] =
  if root.isNil:
    return @[]
  if cls in root.attributes.getOrDefault("class", "").splitWhitespace():
    result.add root
  for ch in root.children:
    result.add findNodesByClass(ch, cls)

proc textContentOf(n: MockNode): string =
  if n.isNil:
    return ""
  if n.kind == mnkText:
    return n.text
  for ch in n.children:
    result.add textContentOf(ch)

proc attrReaderFor(n: MockNode): AttributeReader =
  result = proc(name: string): string =
    var cur = n
    while not cur.isNil:
      if name in cur.attributes:
        return cur.attributes[name]
      cur = cur.parent
    ""

template withRoot(body: untyped) =
  createRoot proc(dispose: proc()) =
    defer: dispose()
    body

proc mkLine(idx: int64; name, key, file: string; line, depth: int;
            ticks: uint64; hasChildren = false): CallLine =
  CallLine(
    index: idx,
    name: name,
    displayName: name,
    callKey: key,
    location: Location(file: file, line: line),
    depth: depth,
    rrTicks: ticks,
    hasChildren: hasChildren,
    isExpanded: hasChildren,
  )

suite "Call Trace Async Connectors (↗ / ↙ / ⊘)":
  test "renders outgoing, incoming, and unresolved connectors and routes clicks":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      let r = MockRenderer()

      # Synchronous baseline: toggle hidden, 0 async connector buttons.
      store.calltrace.lines.val = @[
        mkLine(0, "main", "1", "app.js", 1, 0, 1'u64, hasChildren = true),
        mkLine(1, "syncHelper", "2", "app.js", 5, 1, 2'u64),
      ]
      store.calltrace.totalCallsCount.val = 2

      let panel = renderCalltracePanel[MockRenderer, MockNode](r, vm)
      check not vm.hasAsyncLinks.val
      let modeToggleNodes = findNodesByClass(panel, "calltrace-mode-toggle")
      check modeToggleNodes.len == 1
      check modeToggleNodes[0].styles.getOrDefault("display", "") == "none"
      check findNodesByClass(panel, "call-async-connector").len == 0

      # Populate async trace with 1 linked edge + 1 unresolved (cancelled) edge.
      store.calltrace.lines.val = @[
        mkLine(0, "handleRequest", "10", "server.js", 12, 0, 10'u64, hasChildren = true),
        mkLine(1, "processTicksAndRejections", "11", "node:internal", 1, 0, 15'u64),
        mkLine(2, "onUserLoaded", "12", "server.js", 28, 0, 22'u64),
      ]
      store.calltrace.totalCallsCount.val = 3
      store.calltrace.asyncLinks.val = @[
        AsyncContinuationLink(
          id: 1'u64,
          registrationStep: 12,
          continuationStep: 22,
          contextId: "0x100",
          linkType: altAwait,
          asyncThreadId: 1'u64,
          outcome: aloLinked,
          pattern: "js-promise",
          label: "fetchUser",
          concurrencyModel: cmAsyncTask,
          registrationCallKey: "10",
          continuationCallKey: "12",
          registrationFunction: "handleRequest",
          continuationFunction: "onUserLoaded",
          registrationPath: "server.js",
          registrationLine: 14,
          continuationPath: "server.js",
          continuationLine: 28,
        ),
        AsyncContinuationLink(
          id: 2'u64,
          registrationStep: 13,
          continuationStep: -1,
          contextId: "0x200",
          linkType: altCallback,
          asyncThreadId: 2'u64,
          outcome: aloUnresolved,
          pattern: "js-callback",
          label: "cancelledTimer",
          concurrencyModel: cmAsyncTask,
          registrationCallKey: "10",
          continuationCallKey: "",
          registrationFunction: "handleRequest",
          continuationFunction: "",
          registrationPath: "server.js",
          registrationLine: 15,
        ),
      ]

      check vm.hasAsyncLinks.val
      check modeToggleNodes[0].styles.getOrDefault("display", "") == "flex"

      let outBtns = findNodesByClass(panel, "call-async-connector-out")
      let inBtns = findNodesByClass(panel, "call-async-connector-in")
      let unresBtns = findNodesByClass(panel, "call-async-connector-unresolved")
      check outBtns.len == 1
      check inBtns.len == 1
      check unresBtns.len == 1
      check "↗" in textContentOf(outBtns[0])
      check "onUserLoaded" in textContentOf(outBtns[0])
      check "↙" in textContentOf(inBtns[0])
      check "handleRequest" in textContentOf(inBtns[0])
      check "⊘" in textContentOf(unresBtns[0])

      # Click outgoing ↗ connector -> navigates forward to continuation.
      let beforeOut = mock.receivedCommands.len
      check pressCalltrace(vm, "calltrace.follow-async-connector", attrReaderFor(outBtns[0]))
      check mock.receivedCommands.len == beforeOut + 1
      check mock.receivedCommands[^1].command == "ct/step-into-async"
      check mock.receivedCommands[^1].args{"reverse"}.getBool(true) == false
      check mock.receivedCommands[^1].args{"linkId"}.getInt(-1) == 1

      # Click incoming ↙ connector -> navigates backward to initiator.
      let beforeIn = mock.receivedCommands.len
      check pressCalltrace(vm, "calltrace.follow-async-connector", attrReaderFor(inBtns[0]))
      check mock.receivedCommands.len == beforeIn + 1
      check mock.receivedCommands[^1].command == "ct/step-into-async"
      check mock.receivedCommands[^1].args{"reverse"}.getBool(false) == true
      check mock.receivedCommands[^1].args{"linkId"}.getInt(-1) == 1

      # Negative control: clicking unresolved ⊘ connector refuses and sends 0 commands.
      let beforeUnres = mock.receivedCommands.len
      check not pressCalltrace(vm, "calltrace.follow-async-connector", attrReaderFor(unresBtns[0]))
      check mock.receivedCommands.len == beforeUnres

suite "Step Into Async & Async-Aware Editor Click Motions":
  test "DebugControlsVM issues forward and reverse ct/step-into-async":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      store.debugger.val = DebuggerState(
        status: dsIdle,
        location: Location(file: "app.py", line: 10),
        rrTicks: 25'u64,
      )
      store.timeline.val = TimelineState(
        minRRTicks: 1'u64,
        maxRRTicks: 100'u64,
        currentRRTicks: 25'u64,
      )
      let controls = createDebugControlsVM(store)

      controls.stepIntoAsync()
      check mock.receivedCommands.len >= 1
      check mock.receivedCommands[^1].command == "ct/step-into-async"
      check mock.receivedCommands[^1].args{"reverse"}.getBool(true) == false

      # Simulate stop completion before issuing reverse step.
      store.debugger.val = DebuggerState(
        status: dsIdle,
        location: Location(file: "app.py", line: 24),
        rrTicks: 40'u64,
      )
      controls.reverseStepIntoAsync()
      check mock.receivedCommands[^1].command == "ct/step-into-async"
      check mock.receivedCommands[^1].args{"reverse"}.getBool(false) == true

  test "classifies variables, literals, and async keywords accurately":
    let line = "  const payload = await fetchUser(42, \"alice\", true)"
    let tokVar = classifyTokenAt(line, 14, 10)     # inside `payload`
    check tokVar.kind == ctkVariable
    check tokVar.text == "payload"

    let tokAwait = classifyTokenAt(line, 14, 20)   # inside `await`
    check tokAwait.kind == ctkAsyncKeyword
    check tokAwait.text == "await"

    let tokNum = classifyTokenAt(line, 14, 34)     # inside `42`
    check tokNum.kind == ctkLiteral
    check tokNum.text == "42"

    let tokStr = classifyTokenAt(line, 14, 41)     # inside `"alice"`
    check tokStr.kind == ctkLiteral
    check tokStr.text == "\"alice\""

    let tokBool = classifyTokenAt(line, 14, 49)    # inside `true`
    check tokBool.kind == ctkLiteral
    check tokBool.text == "true"

    # Negative control: punctuation/whitespace yields ctkUnknown.
    let tokWs = classifyTokenAt(line, 14, 0)
    check tokWs.kind == ctkUnknown

  test "async-aware click crosses async edges for variables, literals, and await":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let link = AsyncContinuationLink(
        id: 7'u64,
        registrationStep: 14,
        continuationStep: 42,
        contextId: "0x777",
        linkType: altAwait,
        asyncThreadId: 1'u64,
        outcome: aloLinked,
        pattern: "python-asyncio",
        label: "await fetch_order",
        concurrencyModel: cmAsyncTask,
        registrationCallKey: "10",
        continuationCallKey: "20",
        registrationFunction: "checkout",
        continuationFunction: "on_order_ready",
        registrationPath: "orders.py",
        registrationLine: 18,
        continuationPath: "orders.py",
        continuationLine: 34,
      )

      # 1. Clicking `await` at registration site -> Step Into Async.
      let awaitTok = classifyTokenAt("    res = await fetch_order(42)", 18, 12)
      let resAwait = resolveAsyncClickTarget(awaitTok, "10", "orders.py", 18, @[link], none(OriginChain))
      check resAwait.kind == actStepIntoAsync
      check resAwait.crossedAsyncEdge
      check resAwait.targetLine == 34
      check resAwait.targetStepId == 42
      check executeAsyncClickResolution(store, resAwait)
      check mock.receivedCommands[^1].command == "ct/step-into-async"

      # 2. Clicking a variable inside async continuation crosses CrossThreadCopy hop.
      let varChain = OriginChain(
        queryVariable: "order_total",
        queryStepId: 45,
        hops: @[
          OriginHop(
            kind: okCrossThreadCopy,
            targetExpr: "order_total",
            sourceExpr: "raw_total",
            location: OriginLocation(path: "orders.py", line: 17, rrTicks: 13'u64),
            stepId: 13,
            classificationProvenance: some("built-in: async-continuation-hop"),
          ),
        ],
      )
      let varTok = classifyTokenAt("    return order_total + 42", 36, 13)
      let resVar = resolveAsyncClickTarget(varTok, "20", "orders.py", 36, @[link], some(varChain))
      check resVar.kind == actOriginJump
      check resVar.crossedAsyncEdge
      check resVar.targetPath == "orders.py"
      check resVar.targetLine == 17
      check resVar.targetStepId == 13
      check executeAsyncClickResolution(store, resVar)
      check mock.receivedCommands[^1].command == "ct/timeline-seek"
      check mock.receivedCommands[^1].args{"rrTicks"}.getInt(-1) == 13

      # 3. Clicking a literal inside async continuation navigates to its originating line across async edge.
      let litTok = classifyTokenAt("    return order_total + 42", 36, 25)
      let resLit = resolveAsyncClickTarget(litTok, "20", "orders.py", 36, @[link], none(OriginChain))
      check resLit.kind == actLiteralOriginJump
      check resLit.crossedAsyncEdge
      check resLit.targetPath == "orders.py"
      check resLit.targetLine == 18
      check resLit.targetStepId == 14
      check executeAsyncClickResolution(store, resLit)
      check mock.receivedCommands[^1].command == "ct/timeline-seek"
      check mock.receivedCommands[^1].args{"rrTicks"}.getInt(-1) == 14

      # 4. Negative control: unknown token sends 0 commands.
      let beforeNeg = mock.receivedCommands.len
      let unkTok = classifyTokenAt("    ", 36, 1)
      let resNeg = resolveAsyncClickTarget(unkTok, "20", "orders.py", 36, @[link], none(OriginChain))
      check resNeg.kind == actNone
      check not executeAsyncClickResolution(store, resNeg)
      check mock.receivedCommands.len == beforeNeg

suite "Physical <-> Logical Call Trace Toggle":
  test "hides interleaved event-loop frames and preserves real frame jumps":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      let r = MockRenderer()

      store.calltrace.lines.val = @[
        mkLine(0, "main", "1", "service.js", 1, 0, 1'u64, hasChildren = true),
        mkLine(1, "fetchOrder", "2", "service.js", 10, 1, 5'u64),
        mkLine(2, "processTicksAndRejections", "3", "node:internal/process/task_queues", 95, 0, 12'u64),
        mkLine(3, "epoll_wait", "4", "libuv/core.c", 412, 0, 14'u64),
        mkLine(4, "onOrderReady", "5", "service.js", 24, 0, 20'u64),
      ]
      store.calltrace.totalCallsCount.val = 5
      store.calltrace.asyncLinks.val = @[
        AsyncContinuationLink(
          id: 10'u64,
          registrationStep: 6,
          continuationStep: 20,
          contextId: "0x99",
          linkType: altAwait,
          asyncThreadId: 1'u64,
          outcome: aloLinked,
          pattern: "js-promise",
          label: "await fetchOrder",
          concurrencyModel: cmAsyncTask,
          registrationCallKey: "2",
          continuationCallKey: "5",
          registrationFunction: "fetchOrder",
          continuationFunction: "onOrderReady",
          registrationPath: "service.js",
          registrationLine: 11,
          continuationPath: "service.js",
          continuationLine: 24,
        ),
      ]

      let panel = renderCalltracePanel[MockRenderer, MockNode](r, vm)
      check vm.viewMode.val == ctmPhysical

      # Toggle to Logical mode.
      vm.toggleViewMode()
      check vm.viewMode.val == ctmLogical

      let lrows = vm.logicalRows.val
      # Interleaved event-loop/scheduler frames must be hidden.
      let callNames = lrows.filterIt(it.kind == lcrCall).mapIt(it.line.name)
      check "main" in callNames
      check "fetchOrder" in callNames
      check "onOrderReady" in callNames
      check "processTicksAndRejections" notin callNames
      check "epoll_wait" notin callNames

      # Stitch divider must sit directly between fetchOrder and onOrderReady.
      let stitchRows = lrows.filterIt(it.kind == lcrAsyncStitch)
      check stitchRows.len == 1
      check "fetchOrder" in stitchRows[0].stitchLabel

      # Rendered DOM shows logical container and hides physical container.
      let logicalDom = findNodesByClass(panel, "logical-calltrace-lines")
      check logicalDom.len == 1
      check logicalDom[0].styles.getOrDefault("display", "") == "flex"

      # Jumping from a stitched logical call row preserves its real (rrTicks, callKey, location).
      let targetRow = lrows.filterIt(it.kind == lcrCall and it.line.name == "onOrderReady")[0]
      check targetRow.line.rrTicks == 20'u64
      check targetRow.line.callKey == "5"
      check vm.jumpToLogicalRow(targetRow)
      check mock.receivedCommands[^1].command == "ct/calltrace-jump"
      check mock.receivedCommands[^1].args{"rrTicks"}.getInt(-1) == 20

      # Toggle back to Physical mode restores original state.
      vm.toggleViewMode()
      check vm.viewMode.val == ctmPhysical

suite "Unified Logical Fork-Join Parallelism Visualization":
  test "reconstructs and toggles ForkJoinGroup uniformly across OS threads, async tasks, and Go goroutines":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      let r = MockRenderer()

      store.calltrace.lines.val = @[
        # 1. OS Threads
        mkLine(0, "runParallelThreads", "100", "workers.c", 10, 0, 1'u64, hasChildren = true),
        mkLine(1, "workerThreadA", "101", "workers.c", 30, 0, 5'u64),
        mkLine(2, "workerThreadB", "102", "workers.c", 40, 0, 6'u64),
        # 2. Async Tasks (Promise.all / asyncio.gather / Nim all)
        mkLine(3, "loadDashboard", "200", "dashboard.ts", 12, 0, 20'u64, hasChildren = true),
        mkLine(4, "fetchProfile", "201", "dashboard.ts", 30, 0, 25'u64),
        mkLine(5, "fetchOrders", "202", "dashboard.ts", 42, 0, 26'u64),
        mkLine(6, "fetchPerms", "203", "dashboard.ts", 55, 0, 27'u64),
        # 3. Go Goroutines
        mkLine(7, "aggregateShards", "300", "shards.go", 15, 0, 50'u64, hasChildren = true),
        mkLine(8, "fetchShardA", "301", "shards.go", 34, 0, 55'u64),
        mkLine(9, "fetchShardB", "302", "shards.go", 48, 0, 56'u64),
      ]
      store.calltrace.totalCallsCount.val = 10

      store.calltrace.asyncLinks.val = @[
        # OS thread fork (2 branches)
        AsyncContinuationLink(id: 1, registrationStep: 2, continuationStep: 5, contextId: "0x1",
          linkType: altFork, outcome: aloLinked, pattern: "os-thread", label: "pthread-1",
          concurrencyModel: cmOsThread, forkGroupId: "os-threads-1",
          registrationCallKey: "100", continuationCallKey: "101",
          registrationFunction: "runParallelThreads", continuationFunction: "workerThreadA",
          registrationPath: "workers.c", registrationLine: 14, continuationPath: "workers.c", continuationLine: 30),
        AsyncContinuationLink(id: 2, registrationStep: 3, continuationStep: 6, contextId: "0x2",
          linkType: altFork, outcome: aloLinked, pattern: "os-thread", label: "pthread-2",
          concurrencyModel: cmOsThread, forkGroupId: "os-threads-1",
          registrationCallKey: "100", continuationCallKey: "102",
          registrationFunction: "runParallelThreads", continuationFunction: "workerThreadB",
          registrationPath: "workers.c", registrationLine: 15, continuationPath: "workers.c", continuationLine: 40),
        # Async tasks fork (3 branches)
        AsyncContinuationLink(id: 3, registrationStep: 21, continuationStep: 25, contextId: "0x11",
          linkType: altSpawn, outcome: aloLinked, pattern: "js-spawn", label: "fetchProfile",
          concurrencyModel: cmAsyncTask, forkGroupId: "promise-all-1",
          registrationCallKey: "200", continuationCallKey: "201",
          registrationFunction: "loadDashboard", continuationFunction: "fetchProfile",
          registrationPath: "dashboard.ts", registrationLine: 16, continuationPath: "dashboard.ts", continuationLine: 30),
        AsyncContinuationLink(id: 4, registrationStep: 22, continuationStep: 26, contextId: "0x12",
          linkType: altSpawn, outcome: aloLinked, pattern: "js-spawn", label: "fetchOrders",
          concurrencyModel: cmAsyncTask, forkGroupId: "promise-all-1",
          registrationCallKey: "200", continuationCallKey: "202",
          registrationFunction: "loadDashboard", continuationFunction: "fetchOrders",
          registrationPath: "dashboard.ts", registrationLine: 17, continuationPath: "dashboard.ts", continuationLine: 42),
        AsyncContinuationLink(id: 5, registrationStep: 23, continuationStep: 27, contextId: "0x13",
          linkType: altSpawn, outcome: aloLinked, pattern: "js-spawn", label: "fetchPerms",
          concurrencyModel: cmAsyncTask, forkGroupId: "promise-all-1",
          registrationCallKey: "200", continuationCallKey: "203",
          registrationFunction: "loadDashboard", continuationFunction: "fetchPerms",
          registrationPath: "dashboard.ts", registrationLine: 18, continuationPath: "dashboard.ts", continuationLine: 55),
        # Go goroutines fork (2 branches)
        AsyncContinuationLink(id: 6, registrationStep: 51, continuationStep: 55, contextId: "0x21",
          linkType: altFork, outcome: aloLinked, pattern: "go-goroutine", label: "go fetchShardA",
          concurrencyModel: cmGoroutine, forkGroupId: "go-wg-1",
          registrationCallKey: "300", continuationCallKey: "301",
          registrationFunction: "aggregateShards", continuationFunction: "fetchShardA",
          registrationPath: "shards.go", registrationLine: 20, continuationPath: "shards.go", continuationLine: 34),
        AsyncContinuationLink(id: 7, registrationStep: 52, continuationStep: 56, contextId: "0x22",
          linkType: altFork, outcome: aloLinked, pattern: "go-goroutine", label: "go fetchShardB",
          concurrencyModel: cmGoroutine, forkGroupId: "go-wg-1",
          registrationCallKey: "300", continuationCallKey: "302",
          registrationFunction: "aggregateShards", continuationFunction: "fetchShardB",
          registrationPath: "shards.go", registrationLine: 21, continuationPath: "shards.go", continuationLine: 48),
      ]

      let panel = renderCalltracePanel[MockRenderer, MockNode](r, vm)
      vm.setViewMode(ctmLogical)

      let lrows = vm.logicalRows.val
      let headers = lrows.filterIt(it.kind == lcrForkHeader)
      let branches = lrows.filterIt(it.kind == lcrForkBranch)
      let joins = lrows.filterIt(it.kind == lcrJoinFooter)

      # All 3 concurrency models reconstructed uniformly into ForkJoinGroups!
      check headers.len == 3
      check branches.len == 2 + 3 + 2
      check joins.len == 3

      let models = headers.mapIt(it.concurrencyModel)
      check cmOsThread in models
      check cmAsyncTask in models
      check cmGoroutine in models

      # Rendered DOM carries all 3 distinct concurrency badges.
      let badgeTexts = findNodesByClass(panel, "logical-concurrency-badge").mapIt(textContentOf(it))
      check "OS Thread" in badgeTexts
      check "Async Task" in badgeTexts
      check "Goroutine" in badgeTexts

      # Collapse a ForkJoinGroup -> hides its branches & join footer cleanly.
      let countBeforeCollapse = vm.logicalRows.val.len
      vm.toggleForkGroup("promise-all-1")
      check vm.logicalRows.val.len < countBeforeCollapse
      check vm.logicalRows.val.filterIt(it.kind == lcrForkBranch and it.forkGroupId == "promise-all-1").len == 0

      # Expand it back -> restores exact row count.
      vm.toggleForkGroup("promise-all-1")
      check vm.logicalRows.val.len == countBeforeCollapse

      # Negative control: single sequential await produces 0 ForkJoinGroups.
      let singleGroups = deriveEffectiveForkJoinGroups(
        @[mkLine(0, "a", "1", "a.js", 1, 0, 1'u64), mkLine(1, "b", "2", "a.js", 5, 0, 5'u64)],
        @[AsyncContinuationLink(id: 99, registrationStep: 1, continuationStep: 5,
            linkType: altAwait, outcome: aloLinked, pattern: "js-promise",
            concurrencyModel: cmAsyncTask, registrationCallKey: "1", continuationCallKey: "2")],
        @[],
      )
      check singleGroups.len == 0
