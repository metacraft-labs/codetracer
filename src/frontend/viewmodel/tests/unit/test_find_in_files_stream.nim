## test_find_in_files_stream.nim — the Find in Files pane's search as the
## ViewModel sees it arrive: in batches, over time, replaced by a newer
## search, failing, or outlived by the pane. On the C and JS backends
## (vm-unit and vm-unit-js), and on wasm (vm-unit-wasm).
##
## What is graded, on `SearchResultsVM`:
##
##   * a search is loading from the moment it is asked until its first batch,
##     and the runner is asked for the pattern with the pane's options;
##   * the rows arrive in parts, each part shown as it lands, and the search
##     is running until its last batch;
##   * the end of the results: what was found, nothing found, or the note
##     saying why nothing could be read;
##   * a runner that cannot start ends the search with its reason, and the
##     same search asked again runs again;
##   * a newer search replaces the running one: the older one's rows go at
##     once, and its batches that arrive later never land;
##   * a search for nothing asks nothing and shows nothing;
##   * the pane's end ends its running search, and its later batches write
##     nothing.
##
## MOCK JUSTIFIED: `FakeRunner` stands in for the host's runner (the shared
## `host/find_in_files` behind `native_host.wireFindInFiles`, or the
## desktop's main process behind its IPC). What is graded is WHEN batches
## arrive relative to a newer search, to the pane's end and to a runner that
## cannot start, and the real runner can be made to do none of those on
## demand: it reads a real tree as fast as it can, and it stops a replaced
## run before that run's late batches could be observed. The real runner
## over a real corpus is graded by test_plat57_find_in_files. The fake keeps
## sending what it scheduled after it is told to stop, as a runner whose
## output is already on its way does, so the ViewModel's own dropping is
## what is measured. It answers on fake time (nim-everywhere's
## `FakeAsyncContext`), so the same timers fire in the same order on both
## backends.

import std/[tables, unittest]

import nim_everywhere/[fake_time, time]
import isonim/core/[signals, computation, owner]
from isonim/core/batch import batch
import isonim/viewmodel   # ViewModel.dispose

import ../../store/types
import ../../viewmodels/search_results_vm

type
  Batch = object
    rows: seq[SearchResultLine]
    done: bool
    note: string

  FakeRunner = ref object
    plans: Table[string, seq[Batch]]
      ## What each pattern answers: one batch every 10 ms after it is asked.
    refusal: string
      ## Not empty: the runner cannot start, for this reason.
    asked: seq[FindInFilesQuestion]
    stopped: int
      ## How many of its searches the ViewModel ended (`Uninstall`).

const BatchEveryMs = 10

proc plan(fake: FakeRunner; pattern: string; batches: seq[Batch]) =
  fake.plans[pattern] = batches

proc deliverLater(afterMs: int; reply: FindInFilesReply; batch: Batch) =
  # A proc of its own, so each timer holds its own batch (a closure made in
  # a loop body would share the loop's variables).
  discard scheduleAt(afterMs, proc() = reply(batch.rows, batch.done, batch.note))

proc runner(fake: FakeRunner): FindInFilesSource =
  result = proc(question: FindInFilesQuestion;
                reply: FindInFilesReply): Uninstall =
    fake.asked.add question
    if fake.refusal.len > 0:
      raise newException(IOError, fake.refusal)
    let batches = fake.plans.getOrDefault(question.pattern)
    for i, b in batches:
      deliverLater(BatchEveryMs * (i + 1), reply, b)
    result = proc() = inc fake.stopped

proc row(path: string; line: int; text: string): SearchResultLine =
  SearchResultLine(path: path, line: line, text: text)

proc paneOver(fake: FakeRunner): SearchResultsVM =
  result = createSearchResultsVM(nil)
  result.findInFiles = fake.runner()

template onFakeTime(clock, body: untyped) =
  let clock = newFakeAsyncContext()
  clock.install()
  try:
    body
  finally:
    clock.uninstall()

suite "Find in Files: a search as its batches arrive":

  test "loading from the ask until the first batch; the runner is asked with the pane's options":
    onFakeTime(clock):
      let fake = FakeRunner()
      fake.plan("alpha", @[Batch(rows: @[row("/a.nim", 1, "alpha")], done: true)])
      let vm = paneOver(fake)
      vm.toggleOption(soCase)       # no query yet: nothing is asked
      check fake.asked.len == 0
      check not vm.loading.val and not vm.searching.val
      vm.search("alpha")
      check fake.asked == @[FindInFilesQuestion(
        pattern: "alpha", options: TextMatchOptions(caseSensitive: true))]
      check vm.loading.val and vm.searching.val
      check vm.results.val.len == 0
      check vm.summaryText() == "Searching… 0 results"
      clock.advance(BatchEveryMs)
      check not vm.loading.val
      check vm.results.val.len == 1
      vm.dispose()

  test "the rows arrive in parts, each shown as it lands, searching until the last":
    onFakeTime(clock):
      let fake = FakeRunner()
      fake.plan("q", @[
        Batch(rows: @[row("/a.nim", 1, "q1"), row("/b.nim", 2, "q2")]),
        Batch(rows: @[row("/a.nim", 3, "q3")]),
        Batch(done: true)])
      let vm = paneOver(fake)
      vm.search("q")
      clock.advance(BatchEveryMs)
      check vm.results.val.len == 2
      check not vm.loading.val and vm.searching.val
      check vm.summaryText() == "Searching… 2 results"
      clock.advance(BatchEveryMs)
      check vm.results.val.len == 3
      check vm.searching.val
      check vm.groups.val.len == 2 and vm.groups.val[0].rows.len == 2
      clock.advance(BatchEveryMs)
      check not vm.searching.val and not vm.loading.val
      check vm.results.val.len == 3
      check vm.summaryText() == "3 results in 2 files"
      check fake.stopped == 1       # a search that ends by itself is let go
      vm.dispose()
      check fake.stopped == 1       # once

  test "the end: nothing found, or the note saying why nothing was read":
    onFakeTime(clock):
      let fake = FakeRunner()
      fake.plan("zzz", @[Batch(done: true)])
      fake.plan("x(", @[Batch(done: true, note: "the pattern does not compile")])
      let vm = paneOver(fake)
      vm.search("zzz")
      clock.advance(BatchEveryMs)
      check not vm.searching.val and vm.results.val.len == 0
      check vm.summaryText() == "No results for \"zzz\""
      check vm.emptyText("prompt") == "No results for \"zzz\""
      vm.search("x(")
      check vm.note.val == ""       # the new search's note, not the last one's
      clock.advance(BatchEveryMs)
      check vm.note.val == "the pattern does not compile"
      check vm.summaryText() == "the pattern does not compile"
      check vm.emptyText("prompt") == "the pattern does not compile"
      vm.dispose()

  test "a runner that cannot start ends the search with its reason; asked again, it runs again":
    onFakeTime(clock):
      let fake = FakeRunner(refusal: "rg could not be started")
      fake.plan("alpha", @[Batch(rows: @[row("/a.nim", 1, "alpha")], done: true)])
      let vm = paneOver(fake)
      vm.search("alpha")
      check fake.asked.len == 1
      check not vm.loading.val and not vm.searching.val
      check vm.results.val.len == 0
      check vm.note.val == "rg could not be started"
      check vm.summaryText() == "rg could not be started"
      fake.refusal = ""
      vm.search("alpha")
      check fake.asked.len == 2
      check vm.loading.val and vm.note.val == ""
      clock.advance(BatchEveryMs)
      check vm.results.val.len == 1 and not vm.searching.val
      vm.dispose()

  test "a newer search replaces the running one; the older one's late batches never land":
    onFakeTime(clock):
      let fake = FakeRunner()
      fake.plan("alpha", @[
        Batch(rows: @[row("/a.nim", 1, "alpha 1")]),
        Batch(rows: @[row("/a.nim", 2, "alpha 2")]),
        Batch(rows: @[row("/a.nim", 3, "alpha 3")], done: true)])
      fake.plan("beta", @[Batch(rows: @[row("/b.nim", 1, "beta 1")], done: true)])
      let vm = paneOver(fake)
      vm.search("alpha")
      clock.advance(BatchEveryMs)
      check vm.results.val.len == 1
      vm.search("beta")
      check fake.stopped == 1       # the runner was told alpha is over
      check vm.results.val.len == 0 # alpha's rows went with it
      check vm.loading.val and vm.searching.val
      # Alpha's second batch and beta's first are both due now, alpha's first.
      clock.advance(BatchEveryMs)
      check vm.results.val == @[row("/b.nim", 1, "beta 1")]
      check not vm.searching.val
      clock.advance(BatchEveryMs)  # alpha's last batch, also late
      check vm.results.val == @[row("/b.nim", 1, "beta 1")]
      check vm.query.val == "beta" and not vm.searching.val
      check vm.recentSearches.val == @[RecentSearch(query: "alpha", hitCount: 1)]
      vm.dispose()

  test "a batch that arrives inside the update that asks a newer search never lands":
    var replies: seq[FindInFilesReply] = @[]
    let vm = createSearchResultsVM(nil)
    vm.findInFiles = proc(question: FindInFilesQuestion;
                          reply: FindInFilesReply): Uninstall =
      replies.add reply
      nil
    vm.search("alpha")
    batch(proc() =
      vm.search("beta")
      replies[0](@[row("/a.nim", 1, "alpha")], true, "late"))
    check replies.len == 2
    check vm.results.val.len == 0
    check vm.loading.val and vm.searching.val and vm.note.val == ""
    replies[1](@[row("/b.nim", 1, "beta")], true, "")
    check vm.results.val == @[row("/b.nim", 1, "beta")]
    check not vm.searching.val
    vm.dispose()

  test "the same search again runs again, its rows replaced, not doubled":
    onFakeTime(clock):
      let fake = FakeRunner()
      fake.plan("alpha", @[Batch(rows: @[row("/a.nim", 1, "alpha")], done: true)])
      let vm = paneOver(fake)
      vm.search("alpha")
      clock.advance(BatchEveryMs)
      check vm.results.val.len == 1
      vm.search("alpha")
      check fake.asked.len == 2
      check vm.loading.val and vm.searching.val
      clock.advance(BatchEveryMs)
      check vm.results.val.len == 1 and not vm.searching.val
      vm.dispose()

  test "a search for nothing asks nothing and shows nothing":
    onFakeTime(clock):
      let fake = FakeRunner()
      fake.plan("alpha", @[Batch(rows: @[row("/a.nim", 1, "alpha")]),
                           Batch(done: true)])
      let vm = paneOver(fake)
      vm.search("alpha")
      clock.advance(BatchEveryMs)
      vm.search("")
      check fake.asked.len == 1
      check fake.stopped == 1
      check vm.results.val.len == 0
      check not vm.loading.val and not vm.searching.val
      check not vm.active.val and vm.summaryText() == ""
      clock.advance(BatchEveryMs)
      check vm.results.val.len == 0
      vm.dispose()

  test "the pane's end ends its running search, and its later batches write nothing":
    onFakeTime(clock):
      let fake = FakeRunner()
      fake.plan("alpha", @[
        Batch(rows: @[row("/a.nim", 1, "alpha 1")]),
        Batch(rows: @[row("/a.nim", 2, "alpha 2")], done: true)])
      let vm = paneOver(fake)
      # Every change of the rows, as a view sees it: an effect of a root of
      # its own, which outlives the pane.
      var seen: seq[int] = @[]
      var endObserver: proc()
      createRoot proc(disposeRoot: proc()) =
        endObserver = disposeRoot
        createEffect proc() =
          seen.add vm.results.val.len
      vm.search("alpha")
      clock.advance(BatchEveryMs)
      check seen == @[0, 1]
      vm.dispose()
      check fake.stopped == 1
      clock.advance(BatchEveryMs)  # the second batch arrives after the end
      check seen == @[0, 1]
      endObserver()
