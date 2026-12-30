## test_plat56_build_output.nim — PLAT-56: the Build Output pane's shared
## pieces, which the desktop, the terminal and the GPUI window all draw from.
##
## LANE: `vm-unit`, `vm-unit-js` and `vm-unit-wasm`, by the directory glob.
##
## Spec: `Planned-Features/Build-Output-Pane.md` §3.13 (the pane on every
## front-end), §3.5 (ANSI colour), §3.7 (build history), §3.10 (the status
## bar); `Edit-Mode-Toolbar.md` §11.2 (EMT-D21: the first `next error` after
## a failed build lands on the highlighted error).
##
## Asserted:
##
##   * THE READER (`build_output_model.BuildLineReader`) over a REAL compiler
##     transcript — `gcc`'s coloured stderr on the PLAT-56 project
##     (`build_fixtures/plat56_c_build`): each line's text with every escape
##     decoded away, its styled runs (their texts are the text; the colours
##     and weights the compiler wrote, as `cssOf` — `ansi_up`'s declarations
##     — draws them), the lines that name a location and their severity,
##     path, line and column, the diagnostics rule's rows; tabs expanded;
##     a fresh reader carries no colour;
##   * THE CHUNK RULE (`chunkLines`);
##   * THE WORDS: the header's verdicts, the duration, the status bar's
##     indicator, the history's labels;
##   * THE BuildVM: a build begun, fed and finished (passing, failing,
##     cancelled); the history (newest first, bounded, a new build shows
##     itself, an old one shown on request); Clear; the jump handed the
##     column;
##   * THE DESKTOP'S VIEW (`isonim_build_view`, under the Mock renderer): a
##     line as styled spans in text nodes, the line classes, the verdict's
##     header class and words, the empty state, the history picker;
##   * THE FIRST `next error` AFTER A FAILED BUILD lands on the highlighted
##     error (codetracer-pm issue
##     `2026-10-26-next-error-after-a-failed-build-skips-the-highlighted-error`).
##
## NO MOCKS: the ViewModels, the reader, the scanner and the parser run for
## real over real compiler output. The one stand-in is the `onJumpToLine` /
## `onJumpToProblem` closure, which records what it is handed — the seam the
## hosts install (the desktop's `data.openLocation`, the native editors), so
## capturing its argument is observing the ViewModel's output, not replacing
## a collaborator.

import std/[strutils, tables, unittest]
import ../../../../common/assertion_tally

import isonim/core/[owner, signals, computation]
import isonim/testing/mock_dom

import ../../store/types
import ../../viewmodels/build_vm
import ../../viewmodels/errors_vm
import ../../viewmodels/terminal_output_model
import ../../views/isonim_build_view
import ./build_fixtures/plat56_c_build

var asserted = 0

template ck(condition: untyped) =
  inc asserted
  check condition

const ExpectedAssertions = 207

proc newVM(): BuildVM = createBuildVM(nil)

proc feedAll(vm: BuildVM; lines: openArray[string]; isStdout = false) =
  for l in lines:
    discard vm.feedOutput(l, isStdout)

proc findAll(node: MockNode; cls: string; acc: var seq[MockNode]) =
  if node.isNil:
    return
  if (" " & node.attributes.getOrDefault("class") & " ").contains(
      " " & cls & " "):
    acc.add node
  for child in node.children:
    findAll(child, cls, acc)

proc allByClass(node: MockNode; cls: string): seq[MockNode] =
  findAll(node, cls, result)

proc textOf(node: MockNode): string =
  if node.isNil: "" else: node.textContent

proc attr(node: MockNode; name: string): string =
  node.attributes.getOrDefault(name)

proc style(node: MockNode; name: string): string =
  node.styles.getOrDefault(name)

suite "the reader over a real coloured build":

  test "text, runs, locations and rows of gcc's failing build":
    var r: BuildLineReader
    var reads: seq[ReadBuildLine] = @[]
    for raw in Plat56FailTranscript:
      reads.add r.read(raw, isStdout = false)
    ck reads.len == 15
    # EVERY ESCAPE DECODED AWAY: no ESC byte in any text, and the runs are
    # the text, cut where the attributes change.
    var clean = true
    var runsAreText = true
    for x in reads:
      clean = clean and '\e' notin x.line.text
      var joined = ""
      for run in x.line.runs: joined.add run.text
      runsAreText = runsAreText and joined == x.line.text
    ck clean
    ck runsAreText
    ck reads[1].line.text ==
      "src/main.c:5:17: error: expected ‘;’ before ‘}’ token"
    # The located lines, in order, with their severity, path, line, column.
    var located: seq[string] = @[]
    for x in reads:
      if x.line.located:
        located.add $x.line.severity & " " & x.line.locationPath & ":" &
                    $x.line.locationLine & ":" & $x.line.locationCol
    var expected: seq[string] = @[]
    for e in Plat56FailLocated:
      expected.add "bls" & e.severity.capitalizeAscii & " " & e.path & ":" &
                   $e.line & ":" & $e.col
    checkpoint(located.join(" | "))
    ck located == expected
    # "In function" names a file and no line: not a jump target.
    ck not reads[0].line.located
    ck not reads[10].line.located
    # THE COLOURS AS WRITTEN: the location bold; `error: ` bold in palette 1
    # (`ansi_up`'s red, 187,0,0); the caret's green `;` fix-it.
    ck reads[1].line.runs[0].text == "src/main.c:5:17:"
    ck cssOf(reads[1].line.runs[0].style) == "font-weight:bold"
    ck reads[1].line.runs[2].text == "error: "
    ck cssOf(reads[1].line.runs[2].style) ==
      "color:rgb(187,0,0);font-weight:bold"
    ck reads[4].line.runs[^1].text == ";"
    ck cssOf(reads[4].line.runs[^1].style) == "color:rgb(0,187,0)"
    # The warning's colour (magenta) and the note's (cyan).
    ck cssOf(reads[7].line.runs[2].style) ==
      "color:rgb(187,0,187);font-weight:bold"
    ck cssOf(reads[14].line.runs[2].style) ==
      "color:rgb(0,187,187);font-weight:bold"
    # THE ROWS the diagnostics rule makes, from the TEXT (not the escapes).
    var rows: seq[string] = @[]
    for x in reads:
      if x.fed.problem:
        rows.add $x.fed.row.severity & " " & $x.fed.row.line & ":" &
                 $x.fed.row.col
    ck rows == @["blsError 5:17", "blsWarning 4:9", "blsError 10:12",
                 "blsInfo 10:12"]

  test "the passing build: one located warning, the colour reset per line":
    var r: BuildLineReader
    var reads: seq[ReadBuildLine] = @[]
    for raw in Plat56PassTranscript:
      reads.add r.read(raw, isStdout = false)
    ck reads.len == 4
    ck reads[1].line.located
    ck reads[1].line.severity == blsWarning
    ck reads[1].line.locationPath == "src/ok.c"
    ck reads[1].line.locationLine == 4
    ck reads[1].line.locationCol == 9
    # `ESC[m` closed every run: the quoted source starts plain.
    ck cssOf(reads[2].line.runs[0].style) == ""

  test "an attribute left set carries to the next line; a fresh reader not":
    var r: BuildLineReader
    discard r.read("\e[31mred and still", true)
    let next = r.read("red here", true)
    ck cssOf(next.line.runs[0].style) == "color:rgb(187,0,0)"
    r.reset()
    let fresh = r.read("plain", true)
    ck cssOf(fresh.line.runs[0].style) == ""

  test "tabs expand to the next multiple of eight; controls are dropped":
    var r: BuildLineReader
    let x = r.read("a\tb\r", true)
    ck x.line.text == "a       b"
    let e = r.read("", true)
    ck e.line.text == ""
    ck e.line.runs.len == 0

  test "the chunk rule":
    ck chunkLines("a\nb\n") == @["a", "b"]
    ck chunkLines("a\n\nb") == @["a", "", "b"]
    ck chunkLines("one") == @["one"]
    ck chunkLines("") == @[""]
    ck chunkLines("crlf\r\n") == @["crlf"]

suite "the words":

  test "durations as the desktop writes them":
    ck formatBuildDuration(3200.0) == "3.2s"
    ck formatBuildDuration(0.0) == "0.0s"
    ck formatBuildDuration(64_000.0) == "1m 4.0s"

  test "the counts":
    ck countWords(@[BuildProblemLine(severity: blsError),
                    BuildProblemLine(severity: blsError),
                    BuildProblemLine(severity: blsWarning)]) ==
      "2 errors, 1 warning"
    ck countWords(@[BuildProblemLine(severity: blsError)]) == "1 error"
    ck countWords(@[BuildProblemLine(severity: blsInfo)]) == ""

suite "the BuildVM: a build from start to verdict":

  test "a failing build: lines, rows, verdict, duration, status bar":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      ck vm.status.val == bsIdle
      ck vm.headerText == ""
      ck vm.statusText == ""
      vm.beginBuild(Plat56FailCommand, 1000.0)
      ck vm.status.val == bsRunning
      ck vm.headerText == "running " & Plat56FailCommand
      vm.tickClock(2500.0)
      ck vm.durationText == "1.5s"
      ck vm.statusText == "Building… 1.5s"
      vm.feedAll(Plat56FailTranscript)
      vm.finishBuild(1, 3200.0)
      ck vm.status.val == bsFailed
      ck vm.output.val.len == 15
      ck vm.problems.val.len == 4
      ck vm.headerText == "build failed (exit code 1)"
      ck vm.durationText == "in 2.2s"
      ck vm.statusText == "Build failed: 2 errors, 1 warning"
      ck vm.statusIcon == "✗"
      dispose()

  test "a passing build, a cancelled one, and one that failed in silence":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      vm.beginBuild(Plat56PassCommand, 0.0 + 10.0)
      vm.feedAll(Plat56PassTranscript)
      vm.finishBuild(0, 210.0)
      ck vm.status.val == bsSucceeded
      ck vm.headerText == "build succeeded"
      ck vm.statusText == "Build succeeded in 0.2s"
      ck vm.statusIcon == "✓"
      vm.beginBuild("sleep 60", 1000.0)
      vm.finishBuild(143, 2000.0, cancelled = true)
      ck vm.status.val == bsCancelled
      ck vm.headerText == "build cancelled"
      ck vm.statusText == "Build cancelled"
      # NO OUTPUT IS STILL A VERDICT: a build that failed without a word is
      # a failed build, not an idle pane.
      vm.beginBuild("false", 3000.0)
      vm.finishBuild(1, 3010.0)
      ck vm.status.val == bsFailed
      ck vm.statusText == "Build failed (exit code 1)"
      # The terminal's `:run` is a run, in the same words.
      vm.beginBuild("./app", 4000.0, noun = "run")
      vm.finishBuild(0, 4100.0)
      ck vm.headerText == "run succeeded"
      ck vm.statusText == "Run succeeded in 0.1s"
      dispose()

  test "the history: newest first, bounded, a new build shows itself":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      vm.beginBuild(Plat56FailCommand, 1000.0)
      vm.feedAll(Plat56FailTranscript)
      vm.finishBuild(1, 1400.0)
      ck vm.history.val.len == 0
      vm.beginBuild(Plat56PassCommand, 2000.0)
      vm.feedAll(Plat56PassTranscript)
      vm.finishBuild(0, 2300.0)
      ck vm.history.val.len == 1
      ck vm.history.val[0].number == 1
      ck vm.number.val == 2
      ck vm.historyLabels() == @[BuildLatestLabel,
        "#1 " & Plat56FailCommand & " — failed (exit code 1), 0.4s"]
      # THE OLD BUILD, SHOWN: its output, its verdict, its words; the status
      # bar still reports the current one.
      vm.showBuild(0)
      ck not vm.showingLatest
      ck vm.shownSnapshot().output.len == 15
      ck vm.headerText == "build failed (exit code 1)"
      ck vm.statusText == "Build succeeded in 0.3s"
      vm.showBuild(-1)
      ck vm.showingLatest
      ck vm.shownSnapshot().output.len == 4
      vm.showBuild(0)
      vm.beginBuild("third", 3000.0)
      ck vm.showingLatest
      ck vm.history.val.len == 2
      ck vm.history.val[0].command == Plat56PassCommand
      # BOUNDED: the oldest goes.
      for i in 0 ..< BuildHistoryMax + 3:
        vm.finishBuild(0, 3001.0 + float(i))
        vm.beginBuild("b" & $i, 4000.0 + float(i))
      ck vm.history.val.len == BuildHistoryMax
      ck vm.history.val[^1].number > 1
      dispose()

  test "Clear empties the current build and keeps the history":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      vm.beginBuild("one", 1.0)
      vm.finishBuild(0, 2.0)
      vm.beginBuild(Plat56PassCommand, 10.0)
      vm.feedAll(Plat56PassTranscript)
      vm.finishBuild(0, 20.0)
      vm.clearOutput()
      ck vm.status.val == bsIdle
      ck vm.output.val.len == 0
      ck vm.headerText == ""
      ck vm.history.val.len == 1
      dispose()

  test "a located line's jump is handed its column":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      var jumps: seq[string] = @[]
      vm.onJumpToLine = proc(path: string; line, col: int) =
        jumps.add path & ":" & $line & ":" & $col
      vm.beginBuild(Plat56FailCommand, 1.0)
      vm.feedAll(Plat56FailTranscript)
      vm.jumpToLine(vm.output.val[1])
      vm.jumpToLine(vm.output.val[2])
      ck jumps == @["src/main.c:5:17"]
      dispose()

suite "the desktop's view draws the runs":

  test "spans in text nodes, classes, header and the empty state":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      let r = MockRenderer()
      let panel = renderBuildPanel[MockRenderer, MockNode](r, vm)
      let empty = allByClass(panel, "build-empty")
      ck empty.len == 1
      ck textOf(empty[0]) == BuildIdleText
      ck empty[0].style("display") == "block"
      ck panel.attr("data-empty") == "true"
      vm.beginBuild(Plat56FailCommand, 1.0)
      vm.feedAll(Plat56FailTranscript)
      vm.feedAll(@["<b onclick=go>bold</b>"], isStdout = true)
      vm.finishBuild(1, 2.0)
      ck empty[0].style("display") == "none"
      ck panel.attr("data-empty") == "false"
      let header = allByClass(panel, "build-header")
      ck header.len == 1
      ck header[0].attr("class") == "build-header build-failed"
      ck textOf(allByClass(panel, "build-command-label")[0]) == "Build failed"
      ck allByClass(panel, "build-clickable").len == 4
      ck allByClass(panel, "build-line-error").len == 2
      ck allByClass(panel, "build-line-warning").len == 1
      ck allByClass(panel, "build-stderr").len == 11
      ck allByClass(panel, "build-stdout").len == 1
      # D-71: a located error is its icon, its location (the link to the
      # editor) and its message with the severity word dropped; the line as
      # the compiler wrote it is the row's tooltip; its number the gutter's.
      let line = allByClass(panel, "build-line-error")[0]
      ck textOf(allByClass(line, "build-line-link")[0]) == "src/main.c:5:17"
      ck textOf(allByClass(line, "build-line-message")[0]) ==
        "expected ‘;’ before ‘}’ token"
      ck allByClass(line, "build-line-icon").len == 1
      ck line.attr("title") == vm.output.val[1].text
      ck line.attr("data-line") == "2"
      # Any other line is its runs: one span each, styled with `cssOf`, the
      # text a text node — so a compiler's `<b>` is characters, not an element.
      let caret = allByClass(panel, "build-stderr")[2]
      ck caret.children.len == vm.output.val[3].runs.len
      ck caret.children[1].attr("style") ==
        "color:rgb(187,0,0);font-weight:bold"
      ck textOf(caret) == vm.output.val[3].text
      let stdoutLine = allByClass(panel, "build-stdout")[0]
      ck textOf(stdoutLine) == "<b onclick=go>bold</b>"
      ck stdoutLine.children[0].children[0].kind == mnkText
      dispose()

  test "the history picker":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      let r = MockRenderer()
      let panel = renderBuildPanel[MockRenderer, MockNode](r, vm)
      let btn = allByClass(panel, "build-history-btn")
      ck btn.len == 1
      ck btn[0].style("display") == "none"
      vm.beginBuild(Plat56FailCommand, 1.0)
      vm.feedAll(Plat56FailTranscript)
      vm.finishBuild(1, 2.0)
      vm.beginBuild(Plat56PassCommand, 3.0)
      vm.feedAll(Plat56PassTranscript)
      vm.finishBuild(0, 4.0)
      ck btn[0].style("display") == "inline-flex"
      btn[0].fireEvent("click")
      let items = allByClass(panel, "build-history-item")
      ck items.len == 2
      ck textOf(items[0]) == BuildLatestLabel
      items[1].fireEvent("click")
      ck vm.shownIndex.val == 0
      ck allByClass(panel, "build-clickable").len == 4
      ck textOf(allByClass(panel, "build-command-label")[0]) == "Build failed"
      dispose()

# ---------------------------------------------------------------------------
# D-71: the BUILD pane's steps, verdict bar and folds
# (UI-Design-Decisions.md D-71; Figma "BUILD redesign" 5914:2 / 5918:69).
# ---------------------------------------------------------------------------

const DepotTranscript = @[
  "Northgate Parcel Depot — depot check",
  "",
  "[1/3] Syntax (ruby -wc)",
  "  ok  main.rb",
  "[2/3] Stock against data/orders.csv",
  "data/orders.csv:6:20: error: ORD-2003 takes VASE-03 to 3 ordered",
  "data/orders.csv:7:12: warning: SOFA-11 is discontinued",
  "[3/3] Style (lines over 80 characters)",
  "main.rb:43:81: warning: line is 97 characters long (limit 80)",
  "lib/routing.rb:40:81: warning: line is 94 characters long (limit 80)"]
  ## A build that prints `[n/m]` step headers (the kitchen-sink depot check's
  ## shape): an opening line, three steps, one error and three warnings.

proc feedTimed(vm: BuildVM; lines: openArray[string]; first: int) =
  ## Line `i` of `DepotTranscript` arrives at 1000 + 100·i ms.
  for i, l in lines:
    discard vm.feedOutput(l, true, 1000.0 + 100.0 * float(first + i))

suite "D-71: steps read from the log":

  test "step headers":
    let a = stepHeaderOf("[2/4] Stock against data/orders.csv")
    ck a.ok and a.number == 2 and a.total == 4
    ck a.title == "Stock against data/orders.csv" and a.detail == ""
    let b = stepHeaderOf("  [1/4] Syntax (ruby -wc)")
    ck b.ok and b.title == "Syntax" and b.detail == "ruby -wc"
    let c = stepHeaderOf("::group::Run tests")
    ck c.ok and c.number == 0 and c.title == "Run tests"
    ck stepHeaderOf("##[group]Lint").title == "Lint"
    ck not stepHeaderOf("[x/4] nope").ok
    ck not stepHeaderOf("[1/4]").ok
    ck not stepHeaderOf("data/orders.csv:6:20: error: no").ok

  test "a log with no step header has no steps":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      vm.beginBuild(Plat56FailCommand, 1.0)
      vm.feedAll(Plat56FailTranscript)
      vm.finishBuild(1, 2.0)
      ck vm.shownSnapshot.buildSteps.len == 0
      dispose()

  test "a failed build: states, counts, times, the warnings, the verdict":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      vm.beginBuild("ruby tools/depot_check.rb", 1000.0, taskName = "check")
      vm.feedTimed(DepotTranscript, 0)
      vm.finishBuild(1, 2000.0)
      let s = vm.shownSnapshot
      let steps = s.buildSteps
      ck steps.len == 4
      ck steps[0].title == BuildOpeningStepTitle
      ck steps[0].detail == "Northgate Parcel Depot — depot check"
      ck steps[1].title == "Syntax" and steps[1].detail == "ruby -wc"
      ck steps[1].state == bssPassed
      ck steps[2].state == bssFailed and steps[2].errors == 1
      ck steps[2].warnings == 1
      ck steps[3].state == bssWarned and steps[3].warnings == 2
      ck steps[1].first == 3 and steps[1].last == 4
      # Times from the header lines' arrival; the last step ends with the
      # build.
      ck steps[1].stepDurationMs(0.0) == 200.0
      ck steps[3].stepDurationMs(0.0) == 2000.0 - 1700.0
      ck formatPaneDuration(200.0) == "0.2 s"
      ck formatPaneDuration(64_000.0) == "1 min 4.0 s"
      ck steps[2].stepDetailText == "1 error"
      ck steps[1].stepDetailText == "ruby -wc"
      # Failed steps open themselves; the rest are folded.
      ck steps[2].stepOpensByItself
      ck not steps[1].stepOpensByItself and not steps[3].stepOpensByItself
      ck s.warningLines == @[6, 8, 9]
      ck s.warningFileCount == 3
      ck warningsRowTitle(3) == "3 warnings"
      ck warningsRowDetail(3) == "across 3 files"
      ck warningsRowDetail(1) == "in 1 file"
      ck s.firstErrorLine == 5
      ck s.verdictTitle == "Build failed"
      var words: seq[string]
      for p in s.verdictParts(0.0): words.add p.text
      ck words == @["1 error", "3 warnings", "1.0 s", "exit code 1"]
      ck s.verdictParts(0.0)[0].tone == bvtError
      ck s.verdictParts(0.0)[1].tone == bvtWarning
      ck s.taskLabel == "check"
      ck s.buildProgress == -1.0
      dispose()

  test "a running build: the step it is in, the steps to come, progress":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      vm.beginBuild("ruby tools/depot_check.rb --slow", 1000.0)
      vm.feedTimed(DepotTranscript[0 .. 4], 0)
      vm.tickClock(1650.0)
      let s = vm.shownSnapshot
      let steps = s.buildSteps
      ck steps.len == 4
      ck steps[1].state == bssPassed
      ck steps[2].state == bssRunning and steps[2].stepOpensByItself
      ck steps[2].stepDurationMs(1650.0) == 250.0
      ck steps[3].title == "Step 3" and steps[3].state == bssWaiting
      ck steps[3].stepDetailText == "waiting"
      ck steps[3].stepDurationMs(1650.0) == -1.0
      ck s.verdictTitle == "Building…"
      ck s.verdictParts(1650.0)[0].text ==
        "step 2 of 3: Stock against data/orders.csv"
      ck s.verdictParts(1650.0)[1].text == "0.7 s"
      ck abs(s.buildProgress - 1.0 / 3.0) < 1e-9
      ck s.taskLabel == BuildCommandTaskLabel
      # Stopped there: the step it was in says so, the rest were skipped.
      vm.finishBuild(130, 1700.0, cancelled = true)
      let after = vm.shownSnapshot.buildSteps
      ck after[2].state == bssStopped
      ck after[3].state == bssSkipped
      ck vm.shownSnapshot.verdictTitle == "Build cancelled"
      dispose()

  test "a located line split into its location and message":
    let gcc = plainBuildLine("lib/pricing.rb:42:17: error: NameError: undefined",
                             severity = blsError, path = "lib/pricing.rb",
                             line = 42, col = 17)
    let a = diagnosticParts(gcc)
    ck a.before == "" and a.location == "lib/pricing.rb:42:17"
    ck a.message == "NameError: undefined"
    let nim = plainBuildLine("src/a.nim(12, 5) Error: type mismatch",
                             severity = blsError, path = "src/a.nim",
                             line = 12, col = 5)
    let b = diagnosticParts(nim)
    ck b.location == "src/a.nim(12, 5)" and b.message == "type mismatch"

suite "D-71: the desktop's pane draws the steps":

  test "folds, the warnings row, the verdict bar's actions":
    createRoot proc(dispose: proc()) =
      let vm = newVM()
      var jumps: seq[string] = @[]
      vm.onJumpToLine = proc(path: string; line, col: int) =
        jumps.add path & ":" & $line & ":" & $col
      var picked = 0
      vm.pickTask = proc() = inc picked
      let r = MockRenderer()
      let panel = renderBuildPanel[MockRenderer, MockNode](r, vm)
      let stop = allByClass(panel, "build-stop-btn")[0]
      let run = allByClass(panel, "build-run-btn")[0]
      let jump = allByClass(panel, "build-jump-btn")[0]
      vm.beginBuild("ruby tools/depot_check.rb", 1000.0, taskName = "check")
      vm.feedTimed(DepotTranscript[0 .. 4], 0)
      # While running: Stop is the only action, the running step is open.
      ck stop.style("display") == "inline-flex"
      ck run.style("display") == "none"
      ck jump.style("display") == "none"
      ck "build-in-progress" in allByClass(panel, "build-header")[0].attr("class")
      ck allByClass(panel, "build-progress")[0].style("display") == "block"
      ck allByClass(panel, "build-step--waiting").len == 1
      ck allByClass(panel, "build-step-log").len == 1
      vm.feedTimed(DepotTranscript[5 .. ^1], 5)
      vm.finishBuild(1, 2000.0)
      ck stop.style("display") == "none"
      ck run.style("display") == "inline-flex"
      ck jump.style("display") == "inline-flex"
      ck allByClass(panel, "build-progress")[0].style("display") == "none"
      ck textOf(allByClass(panel, "build-task-label")[0]) == "check"
      # Four steps and the warnings row; only the failed step is open.
      ck allByClass(panel, "build-step").len == 5
      ck allByClass(panel, "build-step--failed").len == 1
      ck allByClass(panel, "build-step-log").len == 1
      ck allByClass(panel, "build-warnings-group").len == 1
      # A folded step opens on a click and folds on the next.
      let syntaxRow = allByClass(panel, "build-step-row")[1]
      ck syntaxRow.attr("aria-expanded") == "false"
      syntaxRow.fireEvent("click")
      ck allByClass(panel, "build-step-log").len == 2
      allByClass(panel, "build-step-row")[1].fireEvent("click")
      ck allByClass(panel, "build-step-log").len == 1
      # The warnings row holds every warning, from every step.
      let group = allByClass(panel, "build-warnings-group")[0]
      allByClass(group, "build-step-row")[0].fireEvent("click")
      let opened = allByClass(panel, "build-warnings-group")[0]
      ck allByClass(opened, "build-line-warning").len == 3
      # Jump to first error opens it, with its column; the picker asks the
      # host for its list.
      jump.fireEvent("click")
      ck jumps == @["data/orders.csv:6:20"]
      allByClass(panel, "build-task-picker")[0].fireEvent("click")
      ck picked == 1
      dispose()

suite "the first next error after a failed build":

  test "lands on the highlighted error, then steps":
    createRoot proc(dispose: proc()) =
      let errs = createErrorsVM(nil)
      var opened: seq[string] = @[]
      errs.onJumpToProblem = proc(path: string; line, col: int) =
        opened.add $line & ":" & $col
      var r: BuildLineReader
      for raw in Plat56FailTranscript:
        let x = r.read(raw, false)
        if x.fed.problem:
          errs.appendProblem(x.fed.row)
      ck errs.highlightFirstError()
      ck errs.selectedIndex.val == 0
      ck opened.len == 0
      ck errs.gotoNextError() == enoMoved
      ck opened == @["5:17"]
      ck errs.statusMessage.val == "error 1 of 2"
      ck errs.gotoNextError() == enoMoved
      ck opened[^1] == "10:12"
      # A selection made by hand is an origin again.
      discard errs.highlightFirstError()
      errs.selectProblemIndex(0)
      ck errs.gotoNextError() == enoMoved
      ck opened[^1] == "10:12"
      # `previous` steps from the highlight: it wraps to the last error.
      discard errs.highlightFirstError()
      ck errs.gotoPreviousError() == enoWrapped
      ck opened[^1] == "10:12"
      dispose()

whenEveryTestRan "every assertion ran":
  checkpoint("asserted: " & $asserted)
  check asserted == ExpectedAssertions
