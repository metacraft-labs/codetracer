## test_scratchpad_vm.nim
##
## Unit tests for ScratchpadVM — the ViewModel for the Scratchpad panel.
##
## Verifies:
## - Initial-state defaults (entries, locals lookup, isEmpty/rowCount)
## - addValue / removeValue (per-row close button flow)
## - clearValues (session switch / reset)
## - setLocals (mirrors CtLoadLocalsResponse)
## - addFromExpression (mirrors InternalAddToScratchpadFromExpression)
## - "Compare in full": showComparison, requestFullComparison,
##   cancelFullComparison, finishFullComparison (Project-Definitions.md §7.1)
##
## Compile and run:
##   nim c -r src/frontend/viewmodel/tests/test_scratchpad_vm.nim

import std/[json, tables, unittest]
import vm_test_helpers
import isonim/core/[signals, computation, owner]
import isonim/viewmodel
import backend/backend_service
import backend/mock_backend
import store/types
import store/replay_data_store
import viewmodels/scratchpad_vm

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc makeStoreWithMock(autoRespond: bool = true):
    tuple[store: ReplayDataStore, mock: MockBackendService] =
  let mock = newMockBackendService(autoRespond = autoRespond)
  let store = createReplayDataStore(mock.toBackendService())
  (store, mock)

proc makeEntry(expression: string = "i";
               valueText: string = "42";
               isError: bool = false;
               isLiteral: bool = false;
               hasChildren: bool = false): ScratchpadValueEntry =
  ScratchpadValueEntry(
    expression: expression,
    valueText: valueText,
    isError: isError,
    isLiteral: isLiteral,
    hasChildren: hasChildren,
  )

# ---------------------------------------------------------------------------
# Initial state
# ---------------------------------------------------------------------------

suite "ScratchpadVM initial state":

  test "entries default to an empty seq":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      check vm.entries.val.len == 0
      check vm.isEmpty.val
      check vm.rowCount.val == 0
      dispose()

  test "localsByExpression defaults to an empty table":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      check vm.localsByExpression.val.len == 0
      dispose()

# ---------------------------------------------------------------------------
# addValue / removeValue
# ---------------------------------------------------------------------------

suite "ScratchpadVM addValue / removeValue":

  test "addValue appends entries in insertion order":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.addValue(makeEntry("a", "1"))
      vm.addValue(makeEntry("b", "2"))
      vm.addValue(makeEntry("c", "3"))

      check vm.entries.val.len == 3
      check vm.entries.val[0].expression == "a"
      check vm.entries.val[1].expression == "b"
      check vm.entries.val[2].expression == "c"
      check vm.rowCount.val == 3
      check not vm.isEmpty.val

      dispose()

  test "removeValue drops the row at index":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.addValue(makeEntry("a", "1"))
      vm.addValue(makeEntry("b", "2"))
      vm.addValue(makeEntry("c", "3"))

      vm.removeValue(1)
      check vm.entries.val.len == 2
      check vm.entries.val[0].expression == "a"
      check vm.entries.val[1].expression == "c"

      dispose()

  test "removeValue with out-of-range index is a no-op":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.addValue(makeEntry("a"))
      vm.removeValue(99)
      vm.removeValue(-5)

      check vm.entries.val.len == 1

      dispose()

# ---------------------------------------------------------------------------
# Multi-iteration merging
#
# `GUI/Core-Panes/Scratchpad-Pane.md` §"Adding Values" / §"Multi-iteration
# Values": one row per expression, its value column a comma-separated list of
# the samples captured for it.  Adding a value that is already pinned must
# extend that list, never create a second row for the same expression.
#
# The idempotence case is also the last line of defence for #612: several
# entry points funnel into the same `InternalAddToScratchpad` sink, so a
# single user gesture must not be able to grow the list twice.
# ---------------------------------------------------------------------------

suite "ScratchpadVM multi-iteration merging":

  test "re-adding the same expression appends a comma-separated sample":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.addValue(makeEntry("remaining_shield", "10000"))
      vm.addValue(makeEntry("remaining_shield", "9150"))
      vm.addValue(makeEntry("remaining_shield", "8300"))

      check vm.entries.val.len == 1
      check vm.entries.val[0].expression == "remaining_shield"
      check vm.entries.val[0].valueText == "10000, 9150, 8300"
      check vm.rowCount.val == 1

      dispose()

  test "samples of a merged row can be recovered":
    check scratchpadSamples("10000, 9150, 8300") == @["10000", "9150", "8300"]
    check scratchpadSamples("42") == @["42"]
    check scratchpadSamples("") == newSeq[string]()

  test "re-adding an identical value leaves exactly one row and one sample":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      for _ in 0 ..< 4:
        vm.addValue(makeEntry("i", "5"))

      check vm.entries.val.len == 1
      check vm.entries.val[0].valueText == "5"

      dispose()

  test "a value equal to the last sample is dropped, an earlier one is kept":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.addValue(makeEntry("i", "1"))
      vm.addValue(makeEntry("i", "2"))
      vm.addValue(makeEntry("i", "2"))   # unchanged since the last capture
      vm.addValue(makeEntry("i", "1"))   # a genuine return to an old value

      check vm.entries.val.len == 1
      check vm.entries.val[0].valueText == "1, 2, 1"

      dispose()

  test "different expressions keep their own rows":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.addValue(makeEntry("remaining_shield", "10000"))
      vm.addValue(makeEntry("damage", "850"))
      vm.addValue(makeEntry("remaining_shield", "9150"))
      vm.addValue(makeEntry("damage", "650"))

      check vm.entries.val.len == 2
      check vm.entries.val[0].expression == "remaining_shield"
      check vm.entries.val[0].valueText == "10000, 9150"
      check vm.entries.val[1].expression == "damage"
      check vm.entries.val[1].valueText == "850, 650"

      dispose()

  test "composite values are not merged":
    # A row with children renders an expandable tree belonging to one capture;
    # concatenating the text of two captures would leave the tree describing
    # only the first.
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.addValue(makeEntry("point", "(x: 1, y: 2)", hasChildren = true))
      vm.addValue(makeEntry("point", "(x: 3, y: 4)", hasChildren = true))

      check vm.entries.val.len == 2

      dispose()

  test "errors are not merged into a value row":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.addValue(makeEntry("i", "5"))
      vm.addValue(makeEntry("i", "not available", isError = true))

      check vm.entries.val.len == 2
      check vm.entries.val[0].valueText == "5"
      check vm.entries.val[1].isError

      dispose()

  test "addFromExpression merges into the row it already has":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.setLocals(@[makeEntry("x", "1")])
      vm.addFromExpression("x")
      vm.setLocals(@[makeEntry("x", "2")])
      vm.addFromExpression("x")

      check vm.entries.val.len == 1
      check vm.entries.val[0].valueText == "1, 2"

      dispose()

  test "removeValue drops the whole merged row":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.addValue(makeEntry("a", "1"))
      vm.addValue(makeEntry("a", "2"))
      vm.addValue(makeEntry("b", "9"))

      vm.removeValue(0)

      check vm.entries.val.len == 1
      check vm.entries.val[0].expression == "b"

      dispose()

# ---------------------------------------------------------------------------
# clearValues
# ---------------------------------------------------------------------------

suite "ScratchpadVM clearValues":

  test "clearValues drops every entry":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.addValue(makeEntry("a"))
      vm.addValue(makeEntry("b"))
      check vm.rowCount.val == 2

      vm.clearValues()
      check vm.entries.val.len == 0
      check vm.isEmpty.val
      check vm.rowCount.val == 0

      dispose()

# ---------------------------------------------------------------------------
# setLocals / addFromExpression
# ---------------------------------------------------------------------------

suite "ScratchpadVM setLocals / addFromExpression":

  test "setLocals stores entries keyed by expression":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.setLocals(@[makeEntry("x", "1"), makeEntry("y", "2")])
      check vm.localsByExpression.val.len == 2
      check vm.localsByExpression.val["y"].valueText == "2"

      dispose()

  test "addFromExpression copies a known local into entries":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.setLocals(@[makeEntry("x", "1"), makeEntry("y", "2")])
      vm.addFromExpression("x")

      check vm.entries.val.len == 1
      check vm.entries.val[0].expression == "x"
      check vm.entries.val[0].valueText == "1"

      dispose()

  test "addFromExpression with unknown name is a no-op":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)

      vm.setLocals(@[makeEntry("x", "1")])
      vm.addFromExpression("not-here")

      check vm.entries.val.len == 0

      dispose()

# ---------------------------------------------------------------------------
# "Compare in full" (Project-Definitions.md §7.1): the comparison of a pinned
# expression's last two samples, when its verdict saw only a prefix of them.
# ---------------------------------------------------------------------------

suite "ScratchpadVM compare in full":

  test "a prefix-only comparison offers it; a whole one offers nothing":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      vm.addValue(makeEntry("xs", "[1]"))
      vm.addValue(makeEntry("n", "3"))

      vm.showComparison("xs", "1-2", prefixOnly = true)
      vm.showComparison("n", "1-2", prefixOnly = false)

      check vm.comparisonOf("xs").state == fcsOffered
      check vm.comparisonOf("xs").pair == "1-2"
      check vm.comparisonOf("n").state == fcsNone
      check vm.comparisons.val.len == 1
      dispose()

  test "a request runs under a number, and its answer replaces the offer":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      vm.addValue(makeEntry("xs", "[1]"))
      vm.showComparison("xs", "1-2", prefixOnly = true)

      let request = vm.requestFullComparison("xs")
      check request > 0
      check vm.comparisonOf("xs").state == fcsRunning
      check vm.comparisonOf("xs").request == request
      # A second press while it runs starts nothing.
      check vm.requestFullComparison("xs") == 0

      check vm.finishFullComparison("xs", request, answered = true,
                                    outcome = "≠ different")
      check vm.comparisonOf("xs").state == fcsAnswered
      check vm.comparisonOf("xs").outcome == "≠ different"
      # Reporting the same pair again keeps the answer.
      vm.showComparison("xs", "1-2", prefixOnly = true)
      check vm.comparisonOf("xs").state == fcsAnswered
      # An answered comparison offers no second run.
      check vm.requestFullComparison("xs") == 0
      dispose()

  test "a row with nothing to compare in full starts nothing":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      vm.addValue(makeEntry("n", "3"))
      check vm.requestFullComparison("n") == 0
      check vm.requestFullComparison("not-pinned") == 0
      check vm.comparisons.val.len == 0
      dispose()

  test "a refusal is kept with its reason, and the offer stands":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      vm.addValue(makeEntry("xs", "[1]"))
      vm.showComparison("xs", "1-2", prefixOnly = true)
      let first = vm.requestFullComparison("xs")

      check vm.finishFullComparison("xs", first, answered = false,
                                    outcome = "'xs' is too large")
      check vm.comparisonOf("xs").state == fcsRefused
      check vm.comparisonOf("xs").outcome == "'xs' is too large"

      # It may be asked again, under a new number.
      let second = vm.requestFullComparison("xs")
      check second > first
      check vm.comparisonOf("xs").outcome == ""
      dispose()

  test "cancel offers it again at once, and the late answer is dropped":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      vm.addValue(makeEntry("xs", "[1]"))
      vm.showComparison("xs", "1-2", prefixOnly = true)
      let request = vm.requestFullComparison("xs")

      vm.cancelFullComparison("xs")
      check vm.comparisonOf("xs").state == fcsOffered

      check not vm.finishFullComparison("xs", request, answered = true,
                                        outcome = "= equal")
      check vm.comparisonOf("xs").state == fcsOffered
      # Cancelling what is not running changes nothing.
      vm.cancelFullComparison("xs")
      check vm.comparisonOf("xs").state == fcsOffered

      # A new run is a new number: the cancelled one's answer stays stale.
      let again = vm.requestFullComparison("xs")
      check again != request
      check not vm.finishFullComparison("xs", request, answered = true,
                                        outcome = "= equal")
      check vm.comparisonOf("xs").state == fcsRunning
      dispose()

  test "a new pair of samples starts over":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      vm.addValue(makeEntry("xs", "[1]"))
      vm.showComparison("xs", "1-2", prefixOnly = true)
      let request = vm.requestFullComparison("xs")

      # The user pinned another sample while it ran.
      vm.showComparison("xs", "2-3", prefixOnly = true)
      check vm.comparisonOf("xs").state == fcsOffered
      check vm.comparisonOf("xs").pair == "2-3"
      check not vm.finishFullComparison("xs", request, answered = true,
                                        outcome = "≠ different")
      check vm.comparisonOf("xs").state == fcsOffered

      # A new pair whose comparison saw the values whole offers nothing.
      vm.showComparison("xs", "3-4", prefixOnly = false)
      check vm.comparisonOf("xs").state == fcsNone
      check vm.comparisons.val.len == 0
      dispose()

  test "removing the row drops its comparison and abandons its run":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      vm.addValue(makeEntry("xs", "[1]"))
      vm.addValue(makeEntry("ys", "[2]"))
      vm.showComparison("xs", "1-2", prefixOnly = true)
      vm.showComparison("ys", "1-2", prefixOnly = true)
      let request = vm.requestFullComparison("xs")

      vm.removeValue(0)
      check vm.comparisonOf("xs").state == fcsNone
      check vm.comparisonOf("ys").state == fcsOffered
      check not vm.finishFullComparison("xs", request, answered = true,
                                        outcome = "= equal")
      check vm.comparisonOf("xs").state == fcsNone

      vm.clearValues()
      check vm.comparisons.val.len == 0
      dispose()

  test "a composite expression keeps its comparison while a row of it stays":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      # Composite values are not merged: one expression, two rows.
      vm.addValue(makeEntry("p", "Point", hasChildren = true))
      vm.addValue(makeEntry("p", "Point", hasChildren = true))
      vm.showComparison("p", "1-2", prefixOnly = true)

      vm.removeValue(0)
      check vm.comparisonOf("p").state == fcsOffered
      vm.removeValue(0)
      check vm.comparisonOf("p").state == fcsNone
      dispose()

  test "a mirror forwards the presses to the primary and starts nothing":
    createRoot proc(dispose: proc()) =
      let (store, _) = makeStoreWithMock()
      let vm = createScratchpadVM(store)
      vm.addValue(makeEntry("xs", "[1]"))
      vm.showComparison("xs", "1-2", prefixOnly = true)
      var sent: seq[(string, string, JsonNode)] = @[]
      vm.actionSink = proc(target, action: string; args: JsonNode): bool =
        sent.add((target, action, args))
        true

      check vm.requestFullComparison("xs") == 0
      vm.cancelFullComparison("xs")
      check vm.comparisonOf("xs").state == fcsOffered
      check sent.len == 2
      check sent[0][0] == "scratchpad"
      check sent[0][1] == "requestFullComparison"
      check sent[0][2]["expression"].getStr == "xs"
      check sent[1][1] == "cancelFullComparison"
      check sent[1][2]["expression"].getStr == "xs"
      dispose()
