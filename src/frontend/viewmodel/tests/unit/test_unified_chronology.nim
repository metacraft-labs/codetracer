## Unit tests for Unified High-Level Event Log / Chronology & Typed Presets
## plus Blessed-HTML sanitization and plain-text fallback.
##
## Covers:
## 1. `High-level | All` filtering
## 2. Mixed HTTP + On-Chain Tx chronological interleaving & span deduplication
## 3. Named preset instantiation (`cpEventLog`, `cpHttpRequests`, `cpTransactions`)
## 4. Automatic typed-table morphing when `cpEventLog` narrows to `http` or `tx`
## 5. Static-row dimming invariant on debugger moves (zero re-fetch, zero DOM teardown)
## 6. Row activation seek-to-geid & expandable detail drawer
## 7. `blessed_html` sanitization, XSS stripping, DOM rendering, & plain-text fallback
##
## Compile + run:
##   nim c -r src/frontend/viewmodel/tests/unit/test_unified_chronology.nim

import std/[json, options, strutils, tables, unittest]

import isonim/core/[async_compat, owner, signals, computation]
import isonim/viewmodel
import isonim/testing/mock_dom

import ../../viewport
import ../../backend/mock_backend
import ../../store/[replay_data_store, types]
import ../../viewmodels/[event_log_vm, transactions_chronology]
import ../../views/[blessed_html, isonim_chronology_view]

proc drain() =
  drainPlatformCallbacks()

proc findAllByClass(node: MockNode; cls: string): seq[MockNode] =
  if node.isNil:
    return @[]
  let attr = node.attributes.getOrDefault("class", "")
  for tok in attr.splitWhitespace():
    if tok == cls:
      result.add node
      break
  for ch in node.children:
    result.add findAllByClass(ch, cls)

proc textContent(node: MockNode): string =
  if node.isNil:
    return ""
  if node.kind == mnkText:
    return node.text
  for ch in node.children:
    result.add textContent(ch)

proc seedThreeTierSession(store: ReplayDataStore) =
  ## Seed a realistic 3-tier blockchain session:
  ## - Tick 15: low-level stdout log (`Detail` / `ccIo`)
  ## - Tick 40: backend HTTP POST `/api/settle` (`HighLevel` / `ccHttp`) via requestSpans
  ## - Tick 55: low-level file read (`Detail` / `ccIo`)
  ## - Tick 65: on-chain EVM tx `executeBatch(0x9f12..2a)` REVERTED (`HighLevel` / `ccTx`)
  ## - Tick 80: libp2p gossipsub message (`HighLevel` / `ccP2p`)
  ## - Tick 95: custom blessed-HTML settlement alert (`HighLevel` / `ccCustom`)
  ## - Tick 110: backend HTTP GET `/api/orders` (`HighLevel` / `ccHttp`) via requestSpans
  ## - Tick 130: on-chain EVM tx `finalizeEpoch` OK (`HighLevel` / `ccTx`)
  store.eventLog.rows.val = @[
    EventLogRow(
      eventId: 1'u64, eventIndex: 0, kindId: 0, kind: "stdout", stdout: true,
      value: "booting settlement worker", rrTicks: 15'u64, maxRRTicks: 150'u64,
      importance: eiDetail, category: ccIo, processName: "backend"),
    EventLogRow(
      eventId: 2'u64, eventIndex: 1, kindId: 4, kind: "ReadFile",
      file: "config/chains.toml", line: 1, value: "read config/chains.toml",
      rrTicks: 55'u64, maxRRTicks: 150'u64,
      importance: eiDetail, category: ccIo, processName: "backend"),
    EventLogRow(
      eventId: 3'u64, eventIndex: 2, kindId: 13, kind: "tx",
      file: "contracts/Settlement.sol", line: 142,
      value: "executeBatch reverted", rrTicks: 65'u64, maxRRTicks: 150'u64,
      importance: eiHighLevel, category: ccTx, schemaId: "tx",
      processName: "on-chain", spanId: 201'u64, startGeid: 65'i64,
      statusLabel: "REVERTED", statusTone: "error",
      fields: @[
        ("tx.chain", "anvil-local"),
        ("tx.contract", "0x9f1234567890abcdef002a"),
        ("tx.call", "executeBatch"),
        ("tx.status", "REVERTED"),
        ("tx.gas", "148000"),
        ("tx.hash", "0xdeadbeef11223344556677889900aabbccddeeff"),
      ]),
    EventLogRow(
      eventId: 4'u64, eventIndex: 3, kindId: 9, kind: "p2p",
      value: "gossipsub/blocks", rrTicks: 80'u64, maxRRTicks: 150'u64,
      importance: eiHighLevel, category: ccP2p, schemaId: "p2p",
      processName: "p2p-node", startGeid: 80'i64,
      statusLabel: "RECV", statusTone: "info",
      fields: @[
        ("p2p.topic", "gossipsub/blocks"),
        ("p2p.peer", "16Uiu2HAmBatchRelay9911"),
      ]),
    EventLogRow(
      eventId: 5'u64, eventIndex: 4, kindId: 12, kind: "custom",
      value: "settlement-hook", rrTicks: 95'u64, maxRRTicks: 150'u64,
      importance: eiHighLevel, category: ccCustom, schemaId: "custom",
      processName: "backend", startGeid: 95'i64,
      statusLabel: "ALERT", statusTone: "warning",
      customHtml: "<div class=\"ct-bh-row\"><strong class=\"ct-bh-strong\">Batch #7</strong> " &
        "<span class=\"ct-bh-badge\" data-tone=\"warning\">retry</span> " &
        "<code>slippage=0.4%</code></div>"),
    EventLogRow(
      eventId: 6'u64, eventIndex: 5, kindId: 13, kind: "tx",
      file: "contracts/Settlement.sol", line: 210,
      value: "finalizeEpoch ok", rrTicks: 130'u64, maxRRTicks: 150'u64,
      importance: eiHighLevel, category: ccTx, schemaId: "tx",
      processName: "on-chain", spanId: 202'u64, startGeid: 130'i64,
      statusLabel: "OK", statusTone: "success",
      fields: @[
        ("tx.chain", "anvil-local"),
        ("tx.contract", "0x9f1234567890abcdef002a"),
        ("tx.call", "finalizeEpoch"),
        ("tx.status", "OK"),
        ("tx.gas", "21000"),
        ("tx.hash", "0x11223344556677889900aabbccddeeff00112233"),
      ]),
  ]

  store.requestSpans.requests.val = @[
    RequestRecord(
      id: 101, httpMethod: "POST", url: "/api/settle",
      statusCode: 200, durationMs: 42, responseSize: 512,
      startGeid: 40'i64, isOpen: false, status: "ok"),
    RequestRecord(
      id: 102, httpMethod: "GET", url: "/api/orders",
      statusCode: 500, durationMs: 120, responseSize: 2048,
      startGeid: 110'i64, isOpen: false, status: "error"),
  ]

suite "Unified High-Level Chronology & Typed Presets":

  test "High-level | All filtering and chronological interleaving of HTTP + on-chain Tx":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    seedThreeTierSession(store)

    let vm = createChronologyVM(store, preset = cpEventLog, initialImportance = ifHighLevel)
    defer: vm.dispose()

    # In High-level mode, low-level I/O (ticks 15, 55) are hidden;
    # HTTP requests (40, 110), on-chain Tx (65, 130), P2P (80), and Custom (95)
    # interleave chronologically!
    let highRows = vm.chronologyRows.val
    check highRows.len == 6
    check highRows[0].rrTicks == 40'u64
    check highRows[0].category == ccHttp
    check chronologyFullLineSummary(highRows[0]) == "POST /api/settle · 200 · 42ms"

    check highRows[1].rrTicks == 65'u64
    check highRows[1].category == ccTx
    check chronologyFullLineSummary(highRows[1]) == "TX executeBatch(0x9f..2a) · REVERTED · 148k gas"

    check highRows[2].rrTicks == 80'u64
    check highRows[2].category == ccP2p

    check highRows[3].rrTicks == 95'u64
    check highRows[3].category == ccCustom

    check highRows[4].rrTicks == 110'u64
    check highRows[4].category == ccHttp

    check highRows[5].rrTicks == 130'u64
    check highRows[5].category == ccTx

    check vm.hasMultipleProcesses.val == true
    check vm.chronologyDisplayMode.val == cdmMixed

    # Switching to All reveals low-level I/O in chronological position (ticks 15, 55).
    vm.setImportanceFilter(ifAll)
    let allRows = vm.chronologyRows.val
    check allRows.len == 8
    check allRows[0].rrTicks == 15'u64
    check allRows[0].category == ccIo
    check allRows[2].rrTicks == 55'u64
    check allRows[2].category == ccIo

  test "Span deduplication when HTTP span is present in both eventRows and requestSpans":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    store.eventLog.rows.val = @[
      EventLogRow(
        eventId: 101'u64, spanId: 101'u64, rrTicks: 40'u64, startGeid: 40'i64,
        importance: eiHighLevel, category: ccHttp, schemaId: "http",
        processName: "backend", value: "POST /api/settle",
        durationMs: 42, statusLabel: "200", statusTone: "success",
        fields: @[("http.method", "POST"), ("http.url", "/api/settle"), ("http.status_code", "200")]),
    ]
    store.requestSpans.requests.val = @[
      RequestRecord(
        id: 101, httpMethod: "POST", url: "/api/settle",
        statusCode: 200, durationMs: 42, responseSize: 512,
        startGeid: 40'i64, isOpen: false, status: "ok"),
    ]
    let vm = createChronologyVM(store, preset = cpEventLog, initialImportance = ifHighLevel)
    defer: vm.dispose()
    check vm.chronologyRows.val.len == 1
    check vm.chronologyRows.val[0].processName == "backend"

  test "Named presets cpHttpRequests and cpTransactions share EventLogVM and project typed columns":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    seedThreeTierSession(store)

    let httpVm = createHttpRequestsChronologyVM(store)
    defer: httpVm.dispose()
    check httpVm.preset == cpHttpRequests
    check httpVm.chronologyDisplayMode.val == cdmHttpTable
    check httpVm.chronologyRows.val.len == 2
    check httpMethodOf(httpVm.chronologyRows.val[0]) == "POST"
    check httpUrlOf(httpVm.chronologyRows.val[0]) == "/api/settle"

    # Method & status filtering on HTTP preset
    httpVm.setHttpMethodFilter("GET")
    check httpVm.chronologyRows.val.len == 1
    check httpUrlOf(httpVm.chronologyRows.val[0]) == "/api/orders"
    httpVm.setHttpMethodFilter("")
    httpVm.setStatusBucketFilter("2xx")
    check httpVm.chronologyRows.val.len == 1
    check httpUrlOf(httpVm.chronologyRows.val[0]) == "/api/settle"

    # Sort by duration descending
    httpVm.setStatusBucketFilter("")
    httpVm.sortTypedColumn(cscDuration)
    check httpVm.chronologyRows.val[0].durationMs == 42
    httpVm.sortTypedColumn(cscDuration)
    check httpVm.chronologyRows.val[0].durationMs == 120

    let txVm = createChronologyVM(store, cpTransactions, ifAll)
    defer: txVm.dispose()
    check txVm.preset == cpTransactions
    check txVm.chronologyDisplayMode.val == cdmTxTable
    check txVm.chronologyRows.val.len == 2
    check txCallOf(txVm.chronologyRows.val[0]) == "executeBatch"
    check txCallOf(txVm.chronologyRows.val[1]) == "finalizeEpoch"

    # Sort by gas ascending -> 21k before 148k
    txVm.sortTypedColumn(cscGas)
    check txCallOf(txVm.chronologyRows.val[0]) == "finalizeEpoch"
    check txGasDisplayOf(txVm.chronologyRows.val[0]) == "21k gas"
    check txCallOf(txVm.chronologyRows.val[1]) == "executeBatch"
    check txGasDisplayOf(txVm.chronologyRows.val[1]) == "148k gas"

    # Filter to reverted transactions only
    txVm.setStatusBucketFilter("reverted")
    check txVm.chronologyRows.val.len == 1
    check txStatusOf(txVm.chronologyRows.val[0]) == "REVERTED"

  test "cpEventLog morphs into typed columns when single typed category chip selected":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    seedThreeTierSession(store)

    let vm = createChronologyVM(store, preset = cpEventLog, initialImportance = ifHighLevel)
    defer: vm.dispose()
    check vm.chronologyDisplayMode.val == cdmMixed

    vm.toggleCategoryFilter(ccTx)
    check vm.chronologyDisplayMode.val == cdmTxTable
    check vm.chronologyRows.val.len == 2

    vm.toggleCategoryFilter(ccHttp)
    # Two categories selected -> back to mixed uniform stream!
    check vm.chronologyDisplayMode.val == cdmMixed
    check vm.chronologyRows.val.len == 4

    vm.toggleCategoryFilter(ccTx)
    # Only HTTP selected -> morphs to HTTP typed table!
    check vm.chronologyDisplayMode.val == cdmHttpTable
    check vm.chronologyRows.val.len == 2

  test "Static-row dimming invariant: debugger moves update dimming only with zero refetch & zero DOM teardown":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    seedThreeTierSession(store)
    let vm = createChronologyVM(store, preset = cpEventLog, initialImportance = ifHighLevel)
    vm.setViewport(Viewport(rows: 20))
    drain()
    defer: vm.dispose()

    var loadsBefore = 0
    for rc in mock.receivedCommands:
      if rc.command == "ct/event-load": inc loadsBefore

    let r = MockRenderer()
    var panel: MockNode
    var disposeView: proc()
    createRoot proc(d: proc()) =
      disposeView = d
      panel = renderChronologyPanel[MockRenderer, MockNode](r, vm)
    defer: disposeView()

    let rowsBefore = findAllByClass(panel, "ct-chron-row")
    check rowsBefore.len == 6

    # Start at tick 65 -> tick 40 is past, tick 65 is active, tick 80..130 are future.
    store.updateDebuggerPosition(65'u64, "contracts/Settlement.sol", 142)
    drain()

    let rowsAt65 = findAllByClass(panel, "ct-chron-row")
    check rowsAt65.len == 6
    # Same MockNode object identity: rows were NEVER torn down and rebuilt!
    for i in 0 ..< 6:
      check rowsAt65[i] == rowsBefore[i]

    check "past" in rowsAt65[0].attributes["class"]
    check "active" in rowsAt65[1].attributes["class"]
    check "future" in rowsAt65[2].attributes["class"]
    check "future" in rowsAt65[5].attributes["class"]

    # Move forward to tick 110 -> dimming boundary moves cleanly, zero refetch!
    store.updateDebuggerPosition(110'u64, "api/orders.py", 12)
    drain()
    let rowsAt110 = findAllByClass(panel, "ct-chron-row")
    for i in 0 ..< 6:
      check rowsAt110[i] == rowsBefore[i]
    check "past" in rowsAt110[0].attributes["class"]
    check "past" in rowsAt110[1].attributes["class"]
    check "past" in rowsAt110[3].attributes["class"]
    check "active" in rowsAt110[4].attributes["class"]
    check "future" in rowsAt110[5].attributes["class"]

    var loadsAfter = 0
    for rc in mock.receivedCommands:
      if rc.command == "ct/event-load": inc loadsAfter
    check loadsAfter == loadsBefore

  test "Shared view renders lean presets without High-level toggle & supports seek + detail drawer":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    seedThreeTierSession(store)

    var switchedProc = ""
    let txVm = createChronologyVM(store, cpTransactions, ifAll)
    txVm.onSwitchProcessProc = proc(p: string) = switchedProc = p
    defer: txVm.dispose()

    let r = MockRenderer()
    var panel: MockNode
    var disposeView: proc()
    createRoot proc(d: proc()) =
      disposeView = d
      panel = renderChronologyPanel[MockRenderer, MockNode](r, txVm)
    defer: disposeView()

    # Lean preset hides High-level | All segmented toggle and category chips
    check findAllByClass(panel, "ct-chron-importance").len == 0
    check findAllByClass(panel, "ct-chron-chips")[0].children.len == 0
    # Projects typed tx columns
    check findAllByClass(panel, "ct-chron-col-contract").len == 3 # header + 2 rows
    check findAllByClass(panel, "ct-chron-col-gas").len == 3

    # Clicking expand opens inline detail drawer WITHOUT seeking
    let cmdCountBefore = mock.receivedCommands.len
    let expandBtns = findAllByClass(panel, "ct-chron-expand-btn")
    check expandBtns.len == 2
    fireEvent(expandBtns[0], "click")
    check findAllByClass(panel, "ct-chron-detail-drawer").len == 1
    check mock.receivedCommands.len == cmdCountBefore

    # Clicking row main surface seeks straight to startGeid (65) and switches process
    let mains = findAllByClass(panel, "ct-chron-row-main")
    fireEvent(mains[0], "click")
    check switchedProc == "on-chain"
    var foundSeek = false
    for rc in mock.receivedCommands:
      if rc.command == "ct/seek-to-geid" and rc.args["geid"].getBiggestInt == 65:
        foundSeek = true
    check foundSeek

  test "Blessed-HTML sanitizer allows safe subset, strips XSS/JS, and extracts deterministic plain text":
    let dirty = """
      <div class="ct-bh-row evil-class" onclick="alert(1)" style="color:red" data-tone="success">
        <strong class="ct-bh-strong">Settled</strong>
        <script>window.pwned = true; alert("xss")</script>
        <iframe src="https://evil.example">nope</iframe>
        <style>.x{background:url(javascript:alert(1))}</style>
        <span class="ct-bh-badge" data-tone="error" onmouseover="hack()">REVERT</span>
        <code onerror="x()">0x9f..2a</code>
        <a href="javascript:alert(2)">link text</a>
        <!-- secret comment -->
        <table class="ct-bh-table">
          <tr><th>Gas</th><td>148k</td></tr>
        </table>
      </div>
    """
    # Every front end that draws it builds the nodes `parseBlessedHtml`
    # kept (`renderBlessedHtml`) or reads their text; nothing writes the
    # snippet as markup. The kept tree is the sanitizer's whole output.
    proc walk(n: BlessedNode; tags, classes, tones: var seq[string];
              texts: var string) =
      case n.kind
      of bnkText:
        texts.add n.text
      of bnkElement:
        tags.add n.tag
        for c in n.classes: classes.add c
        if n.tone.len > 0: tones.add n.tone
        for ch in n.children: walk(ch, tags, classes, tones, texts)
    var tags, classes, tones: seq[string] = @[]
    var texts = ""
    for n in parseBlessedHtml(dirty): walk(n, tags, classes, tones, texts)
    for t in tags:
      check t in BlessedAllowedTags
    check "script" notin tags
    check "iframe" notin tags
    check "style" notin tags
    check "a" notin tags
    check "pwned" notin texts
    check "nope" notin texts
    check "javascript:" notin texts
    check "secret comment" notin texts
    check "evil-class" notin classes
    for c in classes:
      check c in BlessedAllowedClasses
    # The allowed classes survive, in document order: a filter that dropped
    # every class would pass the checks above.
    check classes == @["ct-bh-row", "ct-bh-strong", "ct-bh-badge", "ct-bh-table"]
    check tones == @["success", "error"]
    check "Settled" in texts
    check "REVERT" in texts
    check "0x9f..2a" in texts
    check "link text" in texts
    check "table" in tags and "th" in tags and "td" in tags

    # Plain-text fallback for TUI / Neovim / Emacs
    let plain = blessedHtmlToPlainText(dirty)
    check "Settled" in plain
    check "REVERT" in plain
    check "0x9f..2a" in plain
    check "Gas | 148k" in plain
    check "pwned" notin plain
    check "alert" notin plain

    # Typed DOM rendering without innerHTML
    let r = MockRenderer()
    let rendered = renderBlessedHtml[MockRenderer, MockNode](r, dirty)
    check rendered.tag == "div"
    check "ct-blessed-html" in rendered.attributes["class"]
    proc renderedAttrs(n: MockNode; acc: var seq[string]) =
      if n.kind == mnkElement:
        for k in n.attributes.keys: acc.add k
        for ch in n.children: renderedAttrs(ch, acc)
    var seen: seq[string] = @[]
    renderedAttrs(rendered, seen)
    for k in seen:
      check k in ["class", "data-tone"]
    let renderedText = textContent(rendered)
    check "Settled" in renderedText
    check "0x9f..2a" in renderedText
    check "pwned" notin renderedText

  test "eventLogRowFromJson decodes new chronology fields and stays backward-compatible with legacy JSON":
    let legacy = %*{
      "kind": 0,
      "content": "hello",
      "rrEventId": 7,
      "highLevelPath": "app.py",
      "highLevelLine": 3,
      "metadata": "",
      "stdout": true,
      "directLocationRRTicks": 22,
      "eventIndex": 0,
      "maxRRTicks": 100
    }
    let legacyRow = eventLogRowFromJson(legacy, 0)
    check legacyRow.importance == eiDetail
    check legacyRow.category == ccIo
    check legacyRow.value == "hello"

    let rich = %*{
      "kind": 13,
      "semanticKind": "tx",
      "content": "executeBatch",
      "rrEventId": 9,
      "highLevelPath": "Settlement.sol",
      "highLevelLine": 88,
      "metadata": "",
      "stdout": false,
      "directLocationRRTicks": 65,
      "eventIndex": 2,
      "maxRRTicks": 100,
      "importance": "high_level",
      "category": "tx",
      "schemaId": "tx",
      "processName": "on-chain",
      "spanId": 201,
      "statusLabel": "REVERTED",
      "statusTone": "error",
      "startGeid": 65,
      "fields": [["tx.call", "executeBatch"], ["tx.gas", "148000"]],
      "customHtml": "<span class=\"ct-bh-mono\">batch</span>"
    }
    let richRow = eventLogRowFromJson(rich, 2)
    check richRow.importance == eiHighLevel
    check richRow.category == ccTx
    check richRow.schemaId == "tx"
    check richRow.processName == "on-chain"
    check richRow.spanId == 201'u64
    check richRow.statusLabel == "REVERTED"
    check richRow.statusTone == "error"
    check richRow.startGeid == 65'i64
    check txCallOf(richRow) == "executeBatch"
    check txGasDisplayOf(richRow) == "148k gas"
    check richRow.customHtml == "<span class=\"ct-bh-mono\">batch</span>"

  test "Event Log live search filters across message, category, process, and structured fields with clear button & live count":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    let vm = createChronologyVM(store, preset = cpEventLog, initialImportance = ifAll)
    vm.eventRows.val = @[
      EventLogRow(
        eventId: 1'u64, eventIndex: 0, value: "Published beacon block",
        rrTicks: 10'u64, importance: eiHighLevel, category: ccP2p,
        processName: "cl_0_nimbus",
        fields: @[("p2p.topic", "/eth2/beacon_block"), ("slot", "12")],
      ),
      EventLogRow(
        eventId: 2'u64, eventIndex: 1, value: "POST /engine/newPayloadV3",
        rrTicks: 20'u64, importance: eiHighLevel, category: ccHttp,
        processName: "el_0_geth",
        fields: @[("http.status_code", "200"), ("block_hash", "0xdeadbeef")],
      ),
      EventLogRow(
        eventId: 3'u64, eventIndex: 2, value: "revert insufficient gas",
        rrTicks: 30'u64, importance: eiHighLevel, category: ccError,
        processName: "el_1_reth",
        fields: @[("err.code", "E_OOG")],
      ),
    ]
    vm.totalEventCount.val = 3

    var disposeRoot: proc()
    var root: MockNode
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      root = renderChronologyPanel[MockRenderer, MockNode](MockRenderer(), vm)
    defer:
      disposeRoot()
      vm.dispose()
      store.dispose()

    let searchInputs = findAllByClass(root, "ct-chronology-search")
    check searchInputs.len == 1
    let clearBtns = findAllByClass(root, "ct-chronology-search-clear")
    check clearBtns.len == 1
    let countBadges = findAllByClass(root, "ct-chronology-search-count")
    check countBadges.len == 1
    check clearBtns[0].styles.getOrDefault("display") == "none"

    # Search by process name (case-insensitive)
    searchInputs[0].attributes["value"] = "EL_0_GETH"
    searchInputs[0].fireEvent("input")
    check vm.searchQuery.val == "EL_0_GETH"
    check vm.chronologyRows.val.len == 1
    check vm.chronologyRows.val[0].eventId == 2'u64
    check clearBtns[0].styles.getOrDefault("display") == "inline-flex"
    check "1 / 3" in textContent(countBadges[0])

    # Search by structured field key
    vm.setSearchQuery("p2p.topic")
    check vm.chronologyRows.val.len == 1
    check vm.chronologyRows.val[0].eventId == 1'u64

    # Search by category
    vm.setSearchQuery("error")
    check vm.chronologyRows.val.len == 1
    check vm.chronologyRows.val[0].eventId == 3'u64

    # Clicking clear button restores all rows and hides clear button
    clearBtns[0].fireEvent("click")
    check vm.searchQuery.val == ""
    check vm.chronologyRows.val.len == 3
    check clearBtns[0].styles.getOrDefault("display") == "none"
