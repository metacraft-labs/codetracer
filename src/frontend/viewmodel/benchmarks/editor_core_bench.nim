## editor_core_bench.nim — how fast the shared editing core is, on the
## documents an editor has to stay interactive on.
##
## What it measures: the per-operation CPU time of the work a front end asks
## the core for — a keystroke through `editing_core.applyKey` (the one route
## every front end takes), undo, paging, soft-wrap reflow, find over the
## whole file, the selection operations that make many cursors, and the
## derivations a front end paints a viewport from — on documents of 100,000
## and 1,000,000 lines, on a document with very long lines, and with 1,000
## cursors.
##
## HOW A NUMBER IS MADE. Every scenario keeps its own document between
## samples. A run is `rounds` rounds; each round takes ONE sample of every
## scenario, in a fixed order, so a burst of load on the host lands on all
## scenarios alike instead of on whichever ran during it. A sample times `k`
## operations and records their mean; a scenario's figure is the MEDIAN of
## its samples. The clock is CPU time (the thread's on native,
## `process.cpuUsage()` under node for the wasm32 and JavaScript builds), not
## the wall clock, so time the scheduler gives to other processes on a loaded
## host is not counted. Under node it counts V8's background threads too,
## which is why `--isolate` gives each scenario a process of its own.
##
## BUDGETS. `Budgets` below holds, per scenario, a target an interactive
## editor has to meet and the regression ceiling `--check` enforces; the
## reasoning is written beside them. The same table applies to every build:
## the C build is what the terminal and the native windows run, the
## JavaScript build is what the desktop's shared editor runs, and the wasm32
## build is the core the browser panes ship.
##
## Usage:
##   editor_core_bench [--rounds=N] [--sizes=100k,1M] [--json=PATH] [--check]
##                     [--only=SUBSTR,...] [--isolate]
##
## `--isolate` (JavaScript) runs each budgeted scenario in a process of its
## own; see ISOLATION in `main`.
##
## `--sizes=100k` (the default, and what CI runs) measures the 100,000-line
## document, the long-line documents and the wrapped document; `1M` adds the
## 1,000,000-line document, which needs ~8 GB of memory today.
##
## No mocks: the documents are generated text, and every operation is the
## shipped core's, reached the way a front end reaches it.
##
## THE APPLY ARMS (JavaScript only). `apply/100k` and `apply/1M` time
## `ChangeSet.apply` three ways, interleaved in one process: the shipped
## binding and two plain-Nim versions of it. They are the measurement behind
## the editor core's one admitted binding; see "The apply arms" below for the
## rule a run's numbers are held to, which the run prints. Run them with
## `just bench-editor-core-js --only=apply/ --sizes=100k,1M --rounds=7`
## (not `--isolate`: the arms are compared within one process). A run whose
## every `--only` filter starts with `apply` builds the generated text and
## nothing else: no editing document, which at 1,000,000 lines is ~7 GB the
## arms never read.

when defined(ctWeb):
  {.error: "editor_core_bench is a benchmark program, run natively or " &
    "under node (`just bench-editor-core-js`): it writes its --json report " &
    "with node's `fs` and, under --isolate, starts a process per scenario " &
    "with `child_process`. It is never part of a web build.".}

import std/[algorithm, json, options, os, sequtils, strutils]

import ../editing_core
import ../editor/[change_set, document_version, editor_state, find_match,
                  operations, selection,
                  wrap]
import ../keymap/context_keys
import ../viewmodels/[find_vm, word_wrap_setting]
import ../../view_vocabulary/editor_dom_frame

# ---------------------------------------------------------------------------
# The clock
# ---------------------------------------------------------------------------

when defined(js):
  proc cpuMicros(): float =
    ## The process's CPU time. Not `process.threadCpuUsage`: on Linux it is
    ## `getrusage(RUSAGE_THREAD)`, which this kernel accounts in ticks (a
    ## 200 us busy loop read 0, 92 or 1,224 us), while `process.cpuUsage`
    ## read 204-379 us. V8's background threads are counted too, which is
    ## why a scenario runs in a process of its own (`--isolate`): the GC
    ## work a sample is billed for is then its own scenario's.
    {.emit: """
      if (typeof process !== 'undefined' && process.cpuUsage) {
        const u = process.cpuUsage(); `result` = u.user + u.system;
      } else { `result` = performance.now() * 1000; }
    """.}
  proc clockName(): string =
    var name: cstring
    {.emit: """
      `name` = (typeof process !== 'undefined' && process.cpuUsage) ? "process" : "wall";
    """.}
    $name
  const BackendName = "js"
elif defined(emscripten):
  {.emit: """/*INCLUDESECTION*/
#include <emscripten.h>
EM_JS(double, ct_bench_cpu_micros, (), {
  if (typeof process !== 'undefined' && process.cpuUsage) {
    const u = process.cpuUsage(); return u.user + u.system;
  }
  return performance.now() * 1000;
});
""".}
  proc ct_bench_cpu_micros(): cdouble {.importc, nodecl.}
  {.emit: """/*INCLUDESECTION*/
EM_JS(int, ct_bench_clock_kind, (), {
  if (typeof process !== 'undefined' && process.cpuUsage) return 0;
  return 1;
});
""".}
  proc ct_bench_clock_kind(): cint {.importc, nodecl.}
  proc clockName(): string = ["process", "wall"][int(ct_bench_clock_kind())]
  proc cpuMicros(): float = float(ct_bench_cpu_micros())
  const BackendName = "wasm32"
else:
  type Timespec {.importc: "struct timespec", header: "<time.h>".} = object
    tv_sec: clong
    tv_nsec: clong
  var CLOCK_THREAD_CPUTIME_ID {.importc, header: "<time.h>".}: cint
  proc clock_gettime(clk: cint; ts: var Timespec): cint {.importc,
    header: "<time.h>".}
  proc cpuMicros(): float =
    var ts: Timespec
    discard clock_gettime(CLOCK_THREAD_CPUTIME_ID, ts)
    float(ts.tv_sec) * 1e6 + float(ts.tv_nsec) / 1e3
  proc clockName(): string = "thread"
  const BackendName = "native"

when defined(js):
  proc writeReport(path, text: cstring) {.importjs:
    "require('fs').writeFileSync(#, #)".}
    ## `writeFile` is `fopen` underneath and does not exist under node.
else:
  proc writeReport(path, text: string) = writeFile(path, text)

type
  Stopwatch = object
    total: float
    started: float

proc start(s: var Stopwatch) = s.started = cpuMicros()
proc stop(s: var Stopwatch) = s.total += cpuMicros() - s.started

# ---------------------------------------------------------------------------
# Documents
# ---------------------------------------------------------------------------

proc codeLine(i: int): string =
  ## A line of code-shaped text: indentation, identifiers, punctuation, a
  ## string and a comment, ~50 bytes, deterministic in `i`.
  let indent = repeat(' ', 2 * (i mod 4))
  case i mod 5
  of 0: indent & "proc value" & $i & "(x: int): int ="
  of 1: indent & "let total" & $i & " = compute(x, " & $(i mod 97) & ") # sum"
  of 2: indent & "if total > limit and not done: echo \"needle " & $i & "\""
  of 3: indent & "result = result * 31 + item.weight"
  else: ""

proc generated(lines: int): string =
  result = newStringOfCap(lines * 44)
  for i in 0 ..< lines:
    result.add codeLine(i)
    result.add '\n'

proc longLines(lines, width: int): string =
  ## `lines` lines of `width` bytes of words, the shape of minified code or
  ## a log line.
  result = newStringOfCap(lines * (width + 1))
  for i in 0 ..< lines:
    var n = 0
    var w = 0
    while n < width:
      let word = "token" & $(w mod 13) & " "
      result.add word[0 ..< min(word.len, width - n)]
      n += word.len
      inc w
    result.add '\n'

# ---------------------------------------------------------------------------
# Scenarios
# ---------------------------------------------------------------------------
#
# Scenarios are grouped by the document they run on. A group builds ONE
# `EditingDocument` (one per wrap setting), runs its rounds, and is dropped
# before the next group starts: the core's derived state for a 1,000,000-line
# document is about 7 GB today, so two such documents alive at once would
# measure the allocator, not the editor.
# Within a group the rounds interleave every scenario of the group.

type
  Scenario = object
    name: string
    run: proc (sw: var Stopwatch): int
      ## One sample: time the measured part with `sw`, return how many
      ## operations it timed.
    samples: seq[float]

  Group = object
    name: string
    build: proc (): seq[Scenario]
    applyArms: bool
      ## The group of one size's apply arms: built from the text alone, and
      ## run in a rotated order (see ROTATION in `main`).

const DesktopDelivery = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                                    keyProtocol: kpKitty)
  ## The desktop's delivery: every chord arrives (no legacy-terminal
  ## fallbacks), so each scenario's key is the CUA row's own chord.

var clockMs = 1_000'i64
proc tick(ms: int64): int64 =
  clockMs += ms
  clockMs

proc docOver(text: string; rows = 50; wrapColumn = 0): ref EditingDocument =
  new result
  let settings = if wrapColumn > 0:
                   wrapSettingsFor(wrapColumn, DefaultColumnPolicy)
                 else: terminalWrapSettings()
  result[] = initEditingDocument("bench.nim", text, bkCua, settings, rows,
                                 DesktopDelivery)
  # The first operation derives the document's line index and display
  # metrics from scratch; that is the cost of OPENING the file, measured by
  # the `open` scenario, not part of any keystroke's figure.
  result[].moveCaretTo(0, 0)
  discard result[].applyKey(editScopeOf(result[]), "Right", tick(1_000))

proc key(d: ref EditingDocument; k: string; ms: int64 = 40) =
  ## One key through the router, as a front end delivers it. A key the
  ## editor does not take would time nothing, so it stops the run.
  let r = d[].applyKey(editScopeOf(d[]), k, tick(ms))
  doAssert r.outcome != eoIgnored or k == "Escape",
    "the editor did not take " & k

proc middle(d: ref EditingDocument; column = 4) =
  d[].moveCaretTo(d[].lineCount div 2, column)

proc warm(d: ref EditingDocument) =
  ## One untimed motion, so the core's derivation is of THIS document. The
  ## core memoises one document's derivation; the scenario run before this
  ## one may have been on another document, and the first key after a
  ## switch re-derives across the whole difference. That cost is real (it is
  ## what switching files costs) but it is not a keystroke's.
  d.key("Right")
  d.key("Left")

proc keys(name: string; d: ref EditingDocument; k: string; reps: int;
          ms: int64 = 40;
          setup: proc (d: ref EditingDocument) = nil): Scenario =
  ## `reps` presses of `k`, 40 ms apart (fast typing: one undo group), after
  ## an untimed `setup` that puts the caret where the scenario needs it.
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    if setup != nil: setup(d)
    d.warm()
    sw.start()
    for i in 0 ..< reps: d.key(k, ms)
    sw.stop()
    reps)

proc typing(name: string; d: ref EditingDocument; reps = 10): Scenario =
  keys(name, d, "x", reps, setup = proc (d: ref EditingDocument) =
    d.middle())

proc undoBurst(name: string; d: ref EditingDocument; reps = 10): Scenario =
  ## `reps` edits a second apart (each its own undo group), then `reps`
  ## undos; only the undos are timed.
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    d.middle()
    d.warm()
    for i in 0 ..< reps: d.key("x", 1_000)
    sw.start()
    for i in 0 ..< reps: d.key("Ctrl+z", 1_000)
    sw.stop()
    reps)

proc paging(name: string; d: ref EditingDocument; k: string;
            reps = 10): Scenario =
  keys(name, d, k, reps, setup = proc (d: ref EditingDocument) =
    d.key("Escape")
    if "Down" in k: d[].moveCaretTo(d[].lineCount div 4, 2)
    else: d[].moveCaretTo(3 * d[].lineCount div 4, 2))

proc oneKey(name: string; d: ref EditingDocument; k: string;
            setup: proc (d: ref EditingDocument)): Scenario =
  ## One key, timed, after an untimed setup; Escape afterwards (untimed)
  ## drops what it selected.
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    setup(d)
    d.warm()
    sw.start()
    d.key(k)
    sw.stop()
    d.key("Escape")
    d.key("Escape")
    1)

proc manyCursors(name: string; d: ref EditingDocument; cursors: int;
                 reps = 5): Scenario =
  ## `cursors` carets, one per line (select the lines, then Shift+Alt+I),
  ## and `reps` keys typed at all of them. Only the typing is timed; the
  ## same number of Backspaces and an Escape restore the document.
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    d.middle(0)
    let first = d[].caretLine
    d[].extendSelectionTo(first + cursors, 0)
    d.key("Shift+Alt+i")
    d.key("End")
    doAssert d[].state.selection.rangeCount in cursors .. cursors + 1,
      $d[].state.selection.rangeCount & " cursors, wanted " & $cursors
    sw.start()
    for i in 0 ..< reps: d.key("y")
    sw.stop()
    for i in 0 ..< reps: d.key("Backspace")
    d.key("Escape")
    reps)

proc addCursorsPerLine(name: string; d: ref EditingDocument;
                       cursors: int): Scenario =
  oneKey(name, d, "Shift+Alt+i", proc (d: ref EditingDocument) =
    d.middle(0)
    let first = d[].caretLine
    d[].extendSelectionTo(first + cursors, 0))

proc open(name: string; lines: int): Scenario =
  ## Opening a file: a new document, its first key applied, which derives
  ## its line index and display metrics. Each sample opens a DIFFERENT
  ## document (its lines shifted by the sample number), because the core
  ## keeps the last document's derivation and an identical text would be
  ## derived from it in a few milliseconds.
  var sample = 0
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    inc sample
    var t = newStringOfCap(lines * 44)
    for i in 0 ..< lines:
      t.add codeLine(i + 7 * sample)
      t.add " #"
      t.add $sample
      t.add '\n'
    sw.start()
    let d = docOver(t)
    sw.stop()
    doAssert d[].lineCount > 0
    1)

proc reflow(name, text: string; width: int): Scenario =
  ## The whole document's display rows at `width` (turning wrap on, or a
  ## resize): the wrap cache the display motions read.
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    sw.start()
    let c = initWrapCache(text, wrapSettingsFor(width, DefaultColumnPolicy))
    sw.stop()
    doAssert c.rowCount >= c.lineCount
    1)

proc viewportWrap(name, text: string; width, rows: int): Scenario =
  ## The rows a renderer draws for one screen of a wrapped view:
  ## `wrapRowsOf` for each visible line, which the desktop, terminal and
  ## window editors call per drawn line.
  let ix = buildLineIndex(text, DocumentVersion(0))
  let first = (ix.starts.len - rows) div 2
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    var n = 0
    sw.start()
    for l in first ..< first + rows:
      n += wrapRowsOf(ix.lineText(text, l), width, DefaultColumnPolicy, l).len
    sw.stop()
    doAssert n >= rows
    1)

proc findAll(name: string; d: ref EditingDocument; pattern: string;
             regex = false): Scenario =
  ## Every match in the file (the find widget's highlights and count).
  let opts = MatchOptions(caseSensitive: true, regex: regex)
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    sw.start()
    let m = matchesOf(d[].state.doc, pattern, opts)
    sw.stop()
    doAssert m.len > 0
    1)

proc findNext(name: string; d: ref EditingDocument; pattern: string;
              reps = 20): Scenario =
  ## The next match from successive positions (F3 after a find).
  let opts = MatchOptions(caseSensitive: true)
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    var at = d[].state.doc.len div 2
    sw.start()
    for i in 0 ..< reps:
      let m = nextMatchOf(d[].state.doc, pattern, opts, at, forward = true)
      doAssert m.found
      at = m.span.b
    sw.stop()
    reps)

proc findOpen(name: string; d: ref EditingDocument): Scenario =
  ## Opening the find widget (`find_vm.openFind`, Ctrl+F) with the caret in
  ## the middle of the file: the session's line index is built here, once
  ## per document version.
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    d.middle()
    var f: FindVM
    sw.start()
    discard f.openFind(d[], bkCua, "bench", false, fsNone, 1, 0)
    sw.stop()
    discard f.cancel(d[])
    1)

proc findTyping(name: string; d: ref EditingDocument): Scenario =
  ## A keystroke in the find field — a character typed, then deleted —
  ## with the session open from the middle of the file: the bounded scan's
  ## keystroke (the probe around the origin and the keystroke's share of
  ## the scan), not the count, which `continueScan` finishes over frames.
  var f: FindVM
  var opened = false
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    if not opened:
      d.middle()
      discard f.openFind(d[], bkCua, "bench", false, fsNone, 1, 0)
      discard f.setQuery(d[], "needl")
      opened = true
    sw.start()
    discard f.typeText(d[], "e")
    discard f.deleteBackward(d[])
    sw.stop()
    2)

proc findScanFrame(name: string; d: ref EditingDocument): Scenario =
  ## One frame of the bounded scan (`continueScan` at its default budget)
  ## after a query was typed.
  var f: FindVM
  var opened = false
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    if not opened:
      d.middle()
      discard f.openFind(d[], bkCua, "bench", false, fsNone, 1, 0)
      opened = true
    discard f.setQuery(d[], "needle")
    sw.start()
    discard f.continueScan(d[])
    sw.stop()
    1)

proc viewportAfterKey(name: string; d: ref EditingDocument;
                      reps = 10): Scenario =
  ## A front end's per-keystroke viewport work, after the key itself: move
  ## the view's line index through the key's change set and read the
  ## visible lines, through the core's document handle (a native front end
  ## reads a rope-only document's lines without building its flat text;
  ## on JavaScript the handle is the flat text). Only that work is timed.
  var ix = buildLineIndex(d[].state.docText, d[].timeline.version)
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    d.middle()
    for i in 0 ..< reps:
      let before = d[].timeline.version
      d.key("z")
      sw.start()
      let cs = d[].timeline.delta(before)
      ix = updatedLineIndex(ix, cs, d[].state.docText, d[].timeline.version)
      let top = max(0, d[].caretLine - 25)
      var bytes = 0
      for l in top ..< top + 50: bytes += ix.lineText(d[].state.docText, l).len
      sw.stop()
      doAssert bytes > 0
    reps)

proc splitLines(name: string; d: ref EditingDocument): Scenario =
  ## `EditingDocument.lines`: the whole document split into lines.
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    sw.start()
    let ls = d[].lines
    sw.stop()
    doAssert ls.len > 0
    1)

proc caretReads(name: string; d: ref EditingDocument; reps = 20;
                line = -1; column = 4): Scenario =
  ## What a front end reads after every key to place the caret and the
  ## selection: its line, column, view column and the selection's cells.
  ## The caret sits on `line` (the middle line when negative).
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    if line < 0: d.middle(column) else: d[].moveCaretTo(line, column)
    # The reads a front end makes after a KEYSTROKE: one untimed edit, so
    # the reads meet the core in the state an edit leaves it in (its
    # derivation is of the document the edit read), whichever scenario ran
    # before this one.
    d.key("z")
    d.key("Backspace")
    var acc = 0
    sw.start()
    for i in 0 ..< reps:
      acc += d[].caretLine + d[].caretColumn + d[].caretViewColumn
      acc += d[].selectionCells.len
    sw.stop()
    doAssert acc > 0
    reps)

const SessionRetainedMB = 32.0
  ## What the closed files of `sessionTyping` may leave alive. Releasing a
  ## closed document leaves ~4 MB per 100,000-line file on JavaScript; the
  ## core's memo kept ~80 MB of each when nothing released it.

proc liveHeapMB(): float =
  ## The heap that is still alive, after a collection where one can be
  ## forced (node's `--expose-gc`; the recipes pass it). -1 when it cannot
  ## be measured that way.
  when defined(js):
    {.emit: """
      if (typeof globalThis.gc === 'function') {
        globalThis.gc(); globalThis.gc();
        `result` = process.memoryUsage().heapUsed / 1048576;
      } else { `result` = -1; }
    """.}
  elif defined(emscripten):
    -1.0
  else:
    GC_fullCollect()
    float(getOccupiedMem()) / 1048576.0

proc sessionTyping(name, text: string; reps = 10): Scenario =
  ## Typing after a working session in ONE heap: two other files opened,
  ## edited, searched and closed, and the view reflowed, before this
  ## document is typed in. `--isolate` gives every other scenario a heap
  ## of its own; this one keeps what a session leaves behind in it, so a
  ## leak or a cache that grows with use shows here as a slower keystroke.
  var d: ref EditingDocument
  Scenario(name: name, run: proc (sw: var Stopwatch): int =
    if d.isNil:
      let before = liveHeapMB()
      for i in 1 .. 2:
        # A file opened, edited, searched to the end, and closed.
        var other = docOver(text & "\n# session file " & $i)
        other.middle()
        for k in 0 ..< 5: other.key("z")
        var f: FindVM
        discard f.openFind(other[], bkCua, "bench", false, fsNone, 1, 0)
        discard f.setQuery(other[], "needle")
        for frame in 0 ..< 200: discard f.continueScan(other[])
        discard f.cancel(other[])
        other[].releaseDocument()
      # Closed files are let go: what they leave alive stays small. A
      # collection decides this, not a clock, so it cannot pass by luck.
      let after = liveHeapMB()
      if before >= 0 and after >= 0:
        doAssert after - before <= SessionRetainedMB,
          "two closed 100,000-line files left " &
          formatFloat(after - before, ffDecimal, 1) & " MB alive (at most " &
          formatFloat(SessionRetainedMB, ffDecimal, 0) & " MB)"
      # The view reflowed at two widths.
      for width in [80, 120]:
        discard initWrapCache(text, wrapSettingsFor(width, DefaultColumnPolicy))
      d = docOver(text & "\n# the session's own file")
    d.middle()
    d.warm()
    sw.start()
    for i in 0 ..< reps: d.key("x")
    sw.stop()
    reps)

# ---------------------------------------------------------------------------
# The apply arms (JavaScript)
# ---------------------------------------------------------------------------
#
# On the JavaScript backend `change_set.apply` is a binding (`applySectionsJs`,
# `{.importjs.}`), the one row of `EditorCoreAdmittedBindings` in
# src/common/editor_core_admission.nim. That exception is justified only
# while plain Nim cannot build the new document as fast, so `apply/<size>`
# times three arms over the same document and the same change set (one
# character inserted in the middle), interleaved round by round in one
# process, in an order that rotates every round (ROTATION in `main`):
#
#   apply/<size>:binding  `cs.apply(doc)`, the shipped route;
#   apply/<size>:uninit   `newStringUninit` plus index writes, with bound and
#                         overflow checks off;
#   apply/<size>:ofcap    `newStringOfCap` plus `add`, a call per byte.
#
# The plain arms write into a `var` parameter, so neither pays the copy a
# returned string costs on this backend; the binding does not pay it either,
# because `apply` is a template there.
#
# THE RULE. The exception holds only if BOTH plain-Nim arms' medians exceed
# the binding's by more than the run-to-run spread, taken as the largest
# max - min of the three arms' samples in the run. `main` prints the verdict
# for each size it ran. A run that says the exception does not hold means
# `apply` goes back to plain Nim and the row is deleted.

when defined(js):
  type ApplyArm = enum
    aaBinding = "binding"
    aaUninit = "uninit"
    aaOfCap = "ofcap"

  {.push boundChecks: off, overflowChecks: off.}
  proc applyUninit(cs: ChangeSet; doc: string; dst: var string) =
    ## The new document into a string of its length, by index.
    dst = newStringUninit(cs.newLength)
    var o = 0
    var pos = 0
    for s in cs.sections:
      case s.kind
      of skKeep:
        for i in 0 ..< s.keep:
          dst[o + i] = doc[pos + i]
        o += s.keep
        pos += s.keep
      of skReplace:
        for i in 0 ..< s.insert.len:
          dst[o + i] = s.insert[i]
        o += s.insert.len
        pos += s.delete
  {.pop.}

  proc applyOfCap(cs: ChangeSet; doc: string; dst: var string) =
    ## The new document grown from a reserved capacity, a byte at a time.
    dst = newStringOfCap(cs.newLength)
    var pos = 0
    for s in cs.sections:
      case s.kind
      of skKeep:
        for i in pos ..< pos + s.keep:
          dst.add doc[i]
        pos += s.keep
      of skReplace:
        dst.add s.insert
        pos += s.delete

  proc applyArm(name: string; arm: ApplyArm; text: string; cs: ChangeSet;
                reps: int): Scenario =
    ## `reps` applications of `cs` to `text` through `arm`.
    Scenario(name: name & ":" & $arm, run: proc (sw: var Stopwatch): int =
      var total = 0
      sw.start()
      for i in 0 ..< reps:
        case arm
        of aaBinding:
          let r = cs.apply(text)
          total += r.len
        of aaUninit:
          var r: string
          applyUninit(cs, text, r)
          total += r.len
        of aaOfCap:
          var r: string
          applyOfCap(cs, text, r)
          total += r.len
      sw.stop()
      doAssert total == reps * cs.newLength
      reps)

  proc applyScenarios(size, text: string; reps: int): seq[Scenario] =
    ## The three arms of `apply/<size>`, after checking, untimed, that they
    ## build the same document.
    let mid = text.len div 2
    let cs = changeSet(text.len, mid, mid, "x")
    var viaUninit, viaOfCap: string
    applyUninit(cs, text, viaUninit)
    applyOfCap(cs, text, viaOfCap)
    let viaBinding = cs.apply(text)
    doAssert viaUninit == viaBinding and viaOfCap == viaBinding,
      "the apply arms build different documents"
    for arm in ApplyArm:
      result.add applyArm("apply/" & size, arm, text, cs, reps)

  proc medianOf(xs: seq[float]): float =
    let s = xs.sorted()
    s[s.len div 2]

  proc applyVerdicts(results: seq[tuple[name, group: string;
                                       samples: seq[float]]]): seq[string] =
    ## One line per `apply/<size>` whose three arms all ran: the medians,
    ## the spread and whether the exception holds by THE RULE above.
    for size in ["100k", "1M"]:
      var med: array[ApplyArm, float]
      var found: array[ApplyArm, bool]
      var spread = 0.0
      for r in results:
        for arm in ApplyArm:
          if r.name == "apply/" & size & ":" & $arm and r.samples.len > 0:
            med[arm] = medianOf(r.samples)
            found[arm] = true
            spread = max(spread, max(r.samples) - min(r.samples))
      if not (found[aaBinding] and found[aaUninit] and found[aaOfCap]):
        continue
      let holds = med[aaUninit] - med[aaBinding] > spread and
                  med[aaOfCap] - med[aaBinding] > spread
      let fmt = proc (x: float): string = formatFloat(x, ffDecimal, 1)
      result.add "apply/" & size & ": binding " & fmt(med[aaBinding]) &
        " us, uninit " & fmt(med[aaUninit]) & " us, ofcap " &
        fmt(med[aaOfCap]) & " us, spread " & fmt(spread) & " us: " &
        (if holds: "the binding's exception HOLDS (both plain-Nim arms " &
                   "exceed it by more than the spread)"
         else: "the binding's exception DOES NOT HOLD (it holds only if " &
               "both plain-Nim arms exceed the binding by more than the " &
               "spread)")

when defined(js):
  proc applyGroup(size: string; text: proc (): string; reps: int): Group =
    ## The apply arms of one size, in a group of their own: the arms read the
    ## text and a change set over it, so the group builds no editing
    ## document.
    Group(name: "apply/" & size, applyArms: true,
          build: proc (): seq[Scenario] = applyScenarios(size, text(), reps))

proc documentGroup(size: string; text: proc (): string;
                   full: bool): Group =
  ## The scenarios of one plain code document. `full` adds the ones whose
  ## figure does not change with the line count once 100,000 lines are
  ## measured (reflow at three widths, regex find, open).
  Group(name: size, build: proc (): seq[Scenario] =
    let t = text()
    let d = docOver(t)
    result = @[
      typing("type-char/" & size, d),
      undoBurst("undo/" & size, d),
      paging("page-down/" & size, d, "PageDown"),
      paging("extend-page-down/" & size, d, "Shift+PageDown"),
      paging("extend-page-up/" & size, d, "Shift+PageUp"),
      paging("line-down/" & size, d, "Down", reps = 20),
      paging("extend-doc-end/" & size, d, "Ctrl+Shift+End", reps = 1),
      oneKey("select-all/" & size, d, "Ctrl+a",
             proc (d: ref EditingDocument) = d.middle()),
      oneKey("select-all-matches/" & size, d, "Ctrl+Shift+l",
             proc (d: ref EditingDocument) =
               d[].moveCaretTo(2, 50)   # inside "needle" on line 2
               d.key("Ctrl+d")),
      addCursorsPerLine("add-cursor-each-line-1k/" & size, d, 1_000),
      manyCursors("type-char-1k-cursors/" & size, d, 1_000),
      findAll("find-all/" & size, d, "needle"),
      findNext("find-next/" & size, d, "needle"),
      findOpen("find-open/" & size, d),
      findTyping("find-type/" & size, d),
      findScanFrame("find-scan-frame/" & size, d),
      viewportAfterKey("viewport-after-key/" & size, d),
      splitLines("split-lines/" & size, d),
      caretReads("caret-reads/" & size, d),
      viewportWrap("viewport-wrap-80/" & size, t, 80, 60),
    ]
    if full:
      result.add sessionTyping("session-type/" & size, t)
      result.add findAll("find-all-regex/" & size, d, "total[0-9]+6 ",
                         regex = true)
      result.add reflow("reflow-40/" & size, t, 40)
      result.add reflow("reflow-80/" & size, t, 80)
      result.add reflow("reflow-120/" & size, t, 120)
      result.add open("open/" & size, t.count('\n')))

proc wrappedGroup(size: string; text: proc (): string): Group =
  Group(name: size & "-wrap80", build: proc (): seq[Scenario] =
    let d = docOver(text(), wrapColumn = 80)
    @[typing("type-char-wrap80/" & size, d),
      paging("page-down-wrap80/" & size, d, "PageDown"),
      paging("line-down-wrap80/" & size, d, "Down", reps = 20)])

proc longLineGroup(): Group =
  Group(name: "long-lines", build: proc (): seq[Scenario] =
    let t = longLines(200, 10_000)
    let d = docOver(t)
    @[typing("type-char/long-lines-10kB", d),
      paging("word-right/long-lines-10kB", d, "Ctrl+Right", reps = 20),
      paging("line-end/long-lines-10kB", d, "End", reps = 1),
      caretReads("caret-reads/long-lines-10kB", d),
      reflow("reflow-80/long-lines-10kB", t, 80),
      viewportWrap("viewport-wrap-80/long-lines-10kB", t, 80, 60)])

proc hugeLineGroup(): Group =
  Group(name: "line-1MB", build: proc (): seq[Scenario] =
    let d = docOver(longLines(1, 1_000_000))
    @[keys("type-char/line-1MB", d, "x", 5,
           setup = proc (d: ref EditingDocument) = d[].moveCaretTo(0, 500_000)),
      keys("word-right/line-1MB", d, "Ctrl+Right", 20,
           setup = proc (d: ref EditingDocument) = d[].moveCaretTo(0, 500_000)),
      caretReads("caret-reads/line-1MB", d, line = 0, column = 500_000)])

# ---------------------------------------------------------------------------
# Budgets
# ---------------------------------------------------------------------------
#
# A budget is a target an interactive editor has to meet, not a record of
# what the core does today. The frame is 16.7 ms (60 Hz). A keystroke has
# to leave most of it to the front end: the desktop shared editor's layout
# and paint take 3-6 ms a frame, and the terminal's diff and write about as
# much, so the core gets a quarter of the frame — 4 ms — on native, and the
# same on the JavaScript build the desktop runs. A cursor or selection
# motion gets the same 4 ms. An operation the user starts once and watches
# (select all matches, add a cursor to every line, a find over the whole
# file, turning wrap on) gets 100 ms, the threshold at which a response
# stops feeling instant. Opening a file gets 1 s.
#
# `ceiling` is the regression gate. A scenario within its budget is gated at
# twice the budget, which absorbs a loaded host; between the two the run
# prints "over budget". A scenario that misses its budget because of a known
# defect is gated at roughly twice what it costs today, so a change cannot
# make it worse while the defect is open, and the defect is named in
# `known`. When it is fixed the ceiling comes down.
#
# The figures in the comments were measured on 2026-12-01, natively, with 7
# interleaved rounds on a shared host under load (1-minute load 110-170 on
# 24 cores); the committed runs are in bench-results/editor-core/.

type Budget = object
  name: string
  budget: float    ## microseconds per operation: the target
  ceiling: float   ## microseconds per operation: what `--check` enforces
  known: string    ## the open defect while `ceiling > 2 * budget`

const
  Frame = 16_700.0
  Key = Frame / 4
  Read = Key / 4
  Instant = 100_000.0
  Open = 1_000_000.0
  Issues = "codetracer-pm issues/2026-12-01-"
  KnownLinear = Issues & "editor-core-keystroke-cost-grows-with-the-document"
  KnownLong = Issues &
    "long-lines-make-word-motion-typing-and-the-wrapped-viewport-slow"

func b(name: string; budget: float; ceiling = 0.0; known = ""): Budget =
  Budget(name: name, budget: budget,
         ceiling: if ceiling > 0: ceiling else: 2 * budget, known: known)

const Budgets* = [
  # Keystrokes and motions: a quarter of a frame.
  b("type-char/100k", Key),                                # 0.06-0.13 ms (rope)
  # Typing after a session's opens, edits, finds, reflows and closes in
  # the same heap (`sessionTyping`): what a leak would slow down.
  b("session-type/100k", Key),
  b("undo/100k", Key),                                     # 0.07-0.09 ms (rope)
  b("page-down/100k", Key),                                # 1.4 ms
  b("extend-page-down/100k", Key),                         # 1.3 ms
  b("extend-page-up/100k", Key),                           # 1.4 ms
  b("line-down/100k", Key),                                # 1.6 ms
  b("extend-doc-end/100k", Key),                           # 1.5 ms
  b("select-all/100k", Key),                               # 1.7 ms
  # PLAT-94: a keystroke, a motion and an undo at 1,000,000 lines, hard
  # ceilings (the milestone's "done when"). Measured on the rope branch.
  b("type-char/1M", Key),                                  # 0.28-0.36 ms
  b("undo/1M", Key),                                       # 0.33 ms
  b("page-down/1M", Key),                                  # 0.04 ms
  b("extend-page-down/1M", Key),                           # 0.03 ms
  b("extend-page-up/1M", Key),                             # 0.06 ms
  b("line-down/1M", Key),                                  # 0.04 ms
  b("extend-doc-end/1M", Key),                             # 0.03 ms
  b("select-all/1M", Key),                                 # 0.05 ms
  b("caret-reads/1M", Read),                               # 0.68 ms
  b("viewport-after-key/1M", Read),                       # 0.35 ms: the view reads the rope (deliverable 4)
  b("find-next/100k", Key),                                # 0.3 ms
  # The incremental find's keystroke and one frame of its bounded scan
  # (find_vm, Find-And-Incremental-Search.md §3.11): a keystroke's share
  # at any document size, the 1,000,000-line document included.
  b("find-type/100k", Key),                                # 1.9 ms
  b("find-type/1M", Key, 0,
    "codetracer-pm issues/2026-12-08-find-type-at-1m-lines-goes-over-its-ceiling-on-some-runs"), # 7.6 ms median, 10.7 ms max
  b("find-scan-frame/100k", Key),                          # 1.9 ms
  b("find-scan-frame/1M", Key),                            # 1.7 ms
  b("type-char-wrap80/100k", Key),                         # 3.6 ms
  b("page-down-wrap80/100k", Key),                         # 3.2 ms
  b("line-down-wrap80/100k", Key),                         # 1.5 ms
  b("type-char/long-lines-10kB", Key),                     # 3.2 ms
  b("word-right/long-lines-10kB", Key),                    # 3.0 ms
  b("line-end/long-lines-10kB", Key),                      # 1.2 ms
  b("type-char/line-1MB", Key, 330_000, KnownLong),        # 162 ms
  b("word-right/line-1MB", Key, 400_000, KnownLong),       # 166 ms
  # Typing at 1,000 cursors: a quarter of the "instant" threshold.
  b("type-char-1k-cursors/100k", Instant / 4, 600_000, KnownLinear), # 258 ms
  # What a front end reads every frame: a quarter of a key's share.
  b("viewport-after-key/100k", Read, 5_000, KnownLinear),  # 2.2 ms
  b("caret-reads/100k", Read),                             # 0.01 ms
  b("caret-reads/long-lines-10kB", Read, 4_000, KnownLong), # 1.8 ms
  b("caret-reads/line-1MB", Read, 600_000, KnownLong),     # 238 ms
  b("viewport-wrap-80/100k", Read),                        # 0.3 ms
  b("viewport-wrap-80/long-lines-10kB", Read, 220_000, KnownLong), # 95 ms
  # Started once and watched: the "instant" threshold.
  b("select-all-matches/100k", Instant),                   # 36 ms
  b("add-cursor-each-line-1k/100k", Instant),              # 3.8 ms
  b("find-all/100k", Instant),                             # 23 ms
  b("find-all-regex/100k", Instant),                       # 66 ms
  b("split-lines/100k", Instant),                          # 13 ms
  b("find-open/100k", Instant),                            # 1.4 ms
  b("find-open/1M", Instant),                              # 13 ms
  b("reflow-40/100k", Instant, 2_000_000, KnownLinear),    # 0.70 s
  b("reflow-80/100k", Instant, 2_000_000, KnownLinear),    # 0.68 s
  b("reflow-120/100k", Instant, 2_000_000, KnownLinear),   # 0.70 s
  b("reflow-80/long-lines-10kB", Instant, 1_000_000, KnownLinear), # 0.36 s
  # Opening a file.
  b("open/100k", Open),                                   # 61 ms (0.82 s before lazy line metrics)
]

func budgetOf(name: string): Option[Budget] =
  for x in Budgets:
    if x.name == name: return some(x)
  none(Budget)

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

when defined(js):
  proc runChild(args: seq[cstring]): cstring {.importjs: """
    (function(a) {
      const r = require('child_process').spawnSync(process.execPath,
        process.execArgv.concat([process.argv[1]], a),
        {encoding: 'utf8', maxBuffer: 1 << 28});
      if (r.status !== 0) {
        process.stderr.write(r.stdout + r.stderr);
        throw new Error('a scenario process exited ' + r.status);
      }
      return r.stdout;
    })(#)""".}

func wanted(only: seq[string]; name: string): bool =
  ## Whether `--only` asks for the scenario `name`.
  for s in only:
    if s in name: return true

func sizeOf(name: string): string =
  ## The `--sizes` value whose run includes the scenario `name`.
  if name.endsWith("/1M"): "1M" else: "100k"

proc main() =
  var rounds = 7
  var jsonPath = ""
  var check = false
  var only: seq[string] = @[]
    ## `--only=A,B`: the scenarios whose names contain A or B.
  var scenario = ""
  var isolate = false
  var emit = false
  var sizes = @["100k"]
  for a in commandLineParams():
    if a.startsWith("--rounds="): rounds = parseInt(a[9 .. ^1])
    elif a.startsWith("--json="): jsonPath = a[7 .. ^1]
    elif a == "--check": check = true
    elif a.startsWith("--only="): only = a[7 .. ^1].split(',')
    elif a.startsWith("--scenario="): scenario = a[11 .. ^1]
    elif a == "--isolate": isolate = true
    elif a == "--emit-samples": emit = true
    elif a.startsWith("--sizes="): sizes = a[8 .. ^1].split(',')
    else: quit("unknown argument: " & a, 2)

  var groups: seq[Group] = @[]
  for s in sizes:
    case s
    of "100k":
      groups.add documentGroup("100k", proc (): string = generated(100_000),
                               full = true)
      groups.add wrappedGroup("100k", proc (): string = generated(100_000))
      groups.add longLineGroup()
      groups.add hugeLineGroup()
      when defined(js):
        groups.add applyGroup("100k", proc (): string = generated(100_000), 5)
    of "1M":
      groups.add documentGroup("1M", proc (): string = generated(1_000_000),
                               full = false)
      when defined(js):
        groups.add applyGroup("1M", proc (): string = generated(1_000_000), 1)
    else: quit("unknown size: " & s & " (100k, 1M)", 2)

  # A gated run measures CPU time, as every budget assumes: the thread's on
  # native, the process's under node. A runtime offering only the wall clock
  # would change what the gate measures without saying so; it refuses.
  let clock = clockName()
  if check and clock == "wall":
    quit("--check needs a CPU clock and this runtime offers the wall clock " &
         "only (no process.cpuUsage)", 2)
  var failures: seq[string] = @[]
  var report = newJArray()
  if not emit:
    echo "backend ", BackendName, ", ", rounds,
         (if isolate: " rounds, a process per scenario, " else: " interleaved rounds, "),
         "CPU microseconds per operation (", clock, " clock)"
  if not emit:
    echo alignLeft("scenario", 36), align("median", 12), align("min", 12),
         align("max", 12), align("budget", 12), align("ceiling", 12)
  # ISOLATION. Every scenario of a document shares one process, so what
  # one scenario leaves alive (a reflow's caches, a find session's index,
  # the documents `open` made) is heap a later scenario's collections must
  # trace: in one JavaScript process a key sampled after the heavy
  # scenarios read 20-58 ms where it reads 3 ms on its own. `--isolate`
  # (the JavaScript recipe passes it) runs each gated scenario in a process
  # of its own and reports their samples together.
  var results: seq[tuple[name, group: string; samples: seq[float]]]
  if isolate:
    when defined(js):
      for b in Budgets:
        if sizeOf(b.name) notin sizes: continue
        if only.len > 0 and not wanted(only, b.name): continue
        let outp = $runChild(@[cstring("--scenario=" & b.name),
                               cstring("--rounds=" & $rounds),
                               cstring("--sizes=" & sizeOf(b.name)),
                               cstring"--emit-samples"])
        for ln in outp.splitLines:
          if ln.startsWith("SAMPLES\t"):
            let f = ln.split('\t')
            results.add (f[1], f[2], parseJson(f[3]).getElems.mapIt(it.getFloat))
    else:
      quit("--isolate is for the JavaScript build", 2)
  else:
    # A run that asks only for the apply arms builds only their groups: the
    # other groups build an editing document before their scenarios are
    # filtered, and the 1,000,000-line one is ~7 GB the arms never read.
    let applyOnly = only.len > 0 and only.allIt(it.startsWith("apply"))
    for g in groups:
      if applyOnly and not g.applyArms: continue
      var all = g.build()
      if scenario.len > 0: all = all.filterIt(it.name == scenario)
      elif only.len > 0:
        all = all.filterIt(wanted(only, it.name))
      for r in 0 ..< rounds:
        for k in 0 ..< all.len:
          # ROTATION. The apply arms are compared with each other, and an arm
          # leaves garbage the next sample's collections pay for; in a fixed
          # order that debt would land on the same next arm every round. So
          # their order starts one arm later each round, and over the rounds
          # each arm follows each of the others. Every other group keeps the
          # fixed order its budgets were measured in.
          let i = if g.applyArms: (k + r) mod all.len else: k
          var sw: Stopwatch
          let n = all[i].run(sw)
          all[i].samples.add sw.total / float(max(1, n))
      for s in all:
        if emit:
          echo "SAMPLES\t", s.name, "\t", g.name, "\t", $(%s.samples)
        results.add (s.name, g.name, s.samples)
  if emit: return
  for s in results:
    let g = (name: s.group)
    let sorted = s.samples.sorted()
    let med = sorted[sorted.len div 2]
    let bud = budgetOf(s.name)
    var note = ""
    if bud.isSome:
      if med > bud.get.ceiling:
        note = "  OVER CEILING"
        failures.add s.name & ": median " & formatFloat(med, ffDecimal, 1) &
          " us > ceiling " & formatFloat(bud.get.ceiling, ffDecimal, 0) &
          " us"
      elif med > bud.get.budget:
        note = "  over budget (known: " & bud.get.known & ")"
    let fmt = proc (x: float): string = formatFloat(x, ffDecimal, 1)
    echo alignLeft(s.name, 36), align(fmt(med), 12), align(fmt(sorted[0]), 12),
         align(fmt(sorted[^1]), 12),
         align(if bud.isSome: formatFloat(bud.get.budget, ffDecimal, 0)
               else: "-", 12),
         align(if bud.isSome: formatFloat(bud.get.ceiling, ffDecimal, 0)
               else: "-", 12), note
    report.add %*{"name": s.name, "group": g.name, "backend": BackendName,
                  "median_us": med, "min_us": sorted[0],
                  "max_us": sorted[^1], "samples_us": s.samples,
                  "budget_us": (if bud.isSome: %bud.get.budget
                                else: newJNull()),
                  "ceiling_us": (if bud.isSome: %bud.get.ceiling
                                 else: newJNull())}
  when defined(js):
    for line in applyVerdicts(results): echo line
  if jsonPath.len > 0:
    let text = pretty(%*{"backend": BackendName, "clock": clock,
                         "rounds": rounds,
                         "sizes": sizes, "results": report})
    when defined(js): writeReport(jsonPath.cstring, text.cstring)
    else: writeReport(jsonPath, text)
  if check:
    if failures.len > 0:
      for f in failures: echo "OVER CEILING: ", f
      quit(1)
    echo "every gated scenario is within its ceiling"

main()
