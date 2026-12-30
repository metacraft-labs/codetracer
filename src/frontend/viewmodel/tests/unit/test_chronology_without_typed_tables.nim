## The unified Chronology in a program that registers no typed table, which is
## what an embedder of the SDK is: it imports `codetracer_embed` and not the
## desktop's `transactions_chronology`.
##
## A separate program from `test_unified_chronology.nim` because the
## registration is per program: that one imports the table, so it cannot show
## what happens without it. The mock backend only answers the ViewModel's
## start-up requests; the rows under test are put in directly.
##
## Compile + run:
##   nim c -r src/frontend/viewmodel/tests/unit/test_chronology_without_typed_tables.nim

import std/[tables, unittest]
import isonim/core/[async_compat, signals, computation]
import isonim/viewmodel
import ../../backend/mock_backend
import ../../store/[replay_data_store, types]
import ../../viewmodels/event_log_vm
import ../../session_vm

proc txRow(id: uint64; tick: uint64; status: string): EventLogRow =
  EventLogRow(eventId: id, eventIndex: int(id), value: "executeBatch",
              rrTicks: tick, importance: eiHighLevel, category: ccTx,
              schemaId: "tx", statusLabel: status, durationMs: 42,
              fields: @[("tx.gas", "148000"), ("tx.contract", "0x9f8e7d2a")])

suite "the Chronology without a registered typed table":
  setup:
    let store = createReplayDataStore(
      newMockBackendService(autoRespond = true).toBackendService())
    let vm = createChronologyVM(store, initialImportance = ifAll)
    vm.eventRows.val = @[txRow(1, 10, "REVERTED"), txRow(2, 20, "OK")]
  teardown:
    vm.dispose()
    store.dispose()

  test "nothing is registered by the ViewModel layer itself":
    check chronologyTables().len == 0

  test "a row of an unknown domain still reads, from its own text and status":
    let row = vm.chronologyRows.val[0]
    check chronologyBodySummary(row) == "executeBatch"
    check chronologyRightSlot(row).statusText == "REVERTED"
    check chronologyRightSlot(row).metricText == "42ms"
    check chronologyFullLineSummary(row) == "executeBatch · REVERTED · 42ms"

  test "narrowing to its category keeps the mixed stream, filtered":
    vm.toggleCategoryFilter(ccTx)
    check vm.chronologyDisplayMode.val == cdmMixed
    check vm.chronologyRows.val.len == 2
    vm.setStatusBucketFilter("reverted")
    check vm.chronologyRows.val.len == 1

  test "a session has no typed Chronology of its own, and HTTP is unaffected":
    let session = createSessionVM(
      newMockBackendService(autoRespond = true).toBackendService())
    session.initializePanelViewModels()
    check session.typedChronologyVMs.len == 0
    check session.httpChronologyVM.preset == cpHttpRequests

  test "a table can be registered from outside, once":
    let table = ChronologyTypedTable(
      preset: ChronologyPreset("jobs"), displayMode: ChronologyDisplayMode("jobs-table"),
      title: "Jobs", schema: "job", categories: {ccCustom},
      columns: @[(cscIndex, "#", "id"), (ChronologySortCol("queue"), "Queue", "queue")],
      linePrefix: "JOB ",
      cells: (func(row: EventLogRow): seq[ChronologyCell] =
        @[ChronologyCell(text: rowField(row, "queue"))]),
      bodySummary: (func(row: EventLogRow): string = row.value),
      status: (func(row: EventLogRow): tuple[text, tone: string] = (row.statusLabel, "info")),
      metric: (func(row: EventLogRow): string = ""),
      matchesStatus: (func(row: EventLogRow; bucket: string): bool = true),
      compare: (func(a, b: EventLogRow; col: ChronologySortCol): int =
        cmp(rowField(a, "queue"), rowField(b, "queue"))))
    registerChronologyTable(table)
    vm.eventRows.val = @[
      EventLogRow(eventId: 1, rrTicks: 1, category: ccCustom, value: "one",
                  statusLabel: "DONE", fields: @[("queue", "z")]),
      EventLogRow(eventId: 2, rrTicks: 2, category: ccCustom, value: "two",
                  fields: @[("queue", "a")])]
    vm.toggleCategoryFilter(ccCustom)
    check vm.chronologyDisplayMode.val == table.displayMode
    vm.sortTypedColumn(ChronologySortCol("queue"))
    check vm.chronologyRows.val[0].value == "two"
    check chronologyFullLineSummary(vm.chronologyRows.val[1]) == "JOB one · DONE"
    expect AssertionDefect:
      registerChronologyTable(table)

  test "a table that would claim rows of others is refused":
    proc refused(change: proc(t: ChronologyTypedTable)) =
      let t = ChronologyTypedTable(
        preset: ChronologyPreset("other"), displayMode: ChronologyDisplayMode("other"),
        schema: "other", categories: {ccP2p},
        columns: @[(cscIndex, "#", "id")],
        cells: (func(row: EventLogRow): seq[ChronologyCell] = @[]),
        bodySummary: (func(row: EventLogRow): string = ""),
        status: (func(row: EventLogRow): tuple[text, tone: string] = ("", "")),
        metric: (func(row: EventLogRow): string = ""),
        matchesStatus: (func(row: EventLogRow; bucket: string): bool = true),
        compare: (func(a, b: EventLogRow; col: ChronologySortCol): int = 0))
      change(t)
      let before = chronologyTables().len
      expect AssertionDefect: registerChronologyTable(t)
      check chronologyTables().len == before
    refused(proc(t: ChronologyTypedTable) = t.preset = cpEventLog)
    refused(proc(t: ChronologyTypedTable) = t.displayMode = cdmMixed)
    refused(proc(t: ChronologyTypedTable) = t.categories = {})
    refused(proc(t: ChronologyTypedTable) = t.categories = {ccHttp})
    refused(proc(t: ChronologyTypedTable) = t.schema = "")
    refused(proc(t: ChronologyTypedTable) = t.schema = "Other")
    refused(proc(t: ChronologyTypedTable) = t.columns = @[])
    refused(proc(t: ChronologyTypedTable) = t.compare = nil)
