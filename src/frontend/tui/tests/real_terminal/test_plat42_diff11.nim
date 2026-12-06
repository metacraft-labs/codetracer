## PLAT-42 — DIFF-11: the four surfaces, two media, one model — compared
## through what each medium PUT ON THE SCREEN.
##
## Run (tui-real-terminal lane flags; needs `just build-tui`):
##   nim c -r <flags> src/frontend/tui/tests/real_terminal/test_plat42_diff11.nim
##
## **THE §30a TRAP, IN ITS EXACT SHAPE, IS WHAT THIS FILE IS BUILT AROUND.**
## Both native editors derive their rows from `editor_rows`, so comparing
## their `EditorRow` values is two reads of one value and cannot fail. So
## nothing here reads a ViewModel. The two sides are:
##
##   * THE TERMINAL: the SHIPPED `codetracer-tui` binary in a real pty, driven
##     by keys (`s`, `n`, `f`, `c`, `:break N`), its screen parsed by libvterm
##     — the cells a user sees, colours included;
##   * THE GPUI WINDOW: `src/tests/visual/plat42-window.json`, which is
##     PLAT-39's reader run over frames of the shipped `codetracer-gpui` in a
##     real window (`ci/test/plat42-surfaces-window.sh`) — the pointer
##     recovered from the execution band's pixels, the rows' text by OCR, and
##     two pixel twins.
##
## Per concern, at the stops `scenarios.json` pins:
##
##   * POINTER: the line the terminal paints `-->` on == the line PLAT-39
##     read off the GPUI frame, at every calc stop the reader could read;
##   * INLINE VALUES: on every line both media show, the first name the
##     terminal draws is the one legible on the same line's first GPUI chip,
##     and a line GPUI drew no chip on carries no value in the terminal — the
##     flow's values on every line the run reached, one rule for both
##     (`editor_surface.flowValuesByLine`);
##   * PER-LINE STATUS: the one gutter line the GPUI mark twin changed is the
##     one line the terminal marks after `:break` on it — and no other;
##   * FLOW: the lines whose code the terminal recolours when the overlay is
##     hidden (`--no-flow-overlay`, both binaries' flag) == the lines the GPUI
##     flow twin's pixels changed on, with the lines whose value chips the
##     overlay added (the flow's values are the overlay's on both media).
##
## NO MOCKS. Two shipped binaries, two real recordings, a real pty, real
## window frames; nothing constructed by this file is compared with anything.

import std/[algorithm, json, monotimes, os, sets, strutils, times, unicode, unittest]
import ../../../../common/assertion_tally

import term_assert

import ../../../gpui/tests/plat42_gutter
import ../../testing/dual_snap
import ../fixtures/fixture_provider
import ./lifecycle_support

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  Cols = 220
  Rows = 64
  PointerGlyph = " ▸ "
    ## PLAT-51: the pointer field (it was `-->`; the same three cells).
  MarkGlyph = "●"
  SettleQuietMs = 1500
  StepTimeoutS = 180
  CalcScenarios = ["entry-shell", "stepped-editor", "advanced-state",
                   "returned-calltrace", "continued-event-log",
                   "breakpoint-editor"]
  ValueScenarios = ["advanced-state", "returned-calltrace",
                    "continued-event-log"]
    ## The stops whose EXECUTION line carries a value on both media.
    ## `stepped-editor` is not one: it stops on `def div(left, right):` at
    ## module level, a line that names no variable, and since a Python line's
    ## own names became authoritative such a line shows no value on either
    ## medium (it showed the module's globals, `__builtins__` and the rest,
    ## while the flow copied a frame's locals onto every name-less line). Its
    ## other lines are still compared below, row by row, with the flow's
    ## values on the dispatch table's entries.
  NothingRanYet = "entry-shell"
    ## The first stop, before any statement ran: no value on either medium.
    ## It showed the module's globals on the docstring and `def` lines until a
    ## Python line's own names became authoritative.
  CalcSource = "test-programs/calc/main.py"
  NoirSource = "test-programs/noir_space_ship/src/shield.nr"
    ## The two recordings' sources: a line's length is where its first chip
    ## goes in the window, and whether the window's code column can show it
    ## (`plat42_gutter.chipOnScreen`).
  MaxFlowStepIns = 200
    ## A bound on the walk to the `noir-declined-arm` stop of
    ## `plat42-surfaces.json` / the window record's `noir-flow` twin, not the
    ## stop: the terminal steps in until its pointer is where that record's
    ## is (`recordedFlowStop`). It was a COUNT (`stepIn=33`; 15 until
    ## 2026-09-24), and a count is the engine's: on 2026-10-04 the engine
    ## began opening a recording in the program's entry call rather than on
    ## the trace format's `<toplevel>` entry step, and the same count reached
    ## a different stop.
  TwinFloor = 0.2
    ## A GPUI twin row "changed" above this INK fraction. The record's
    ## changed rows measure ~0.93 and its untouched rows 0.0 (see
    ## `test_plat42_window.nim`, which asserts that separation).

let repo = lifecycle_support.repoRoot()
let windowRecord = parseJson(readFile(repo / "src/tests/visual/plat42-window.json"))

proc recordedFlowStop(): tuple[line: int, code: string] =
  ## The `noir-declined-arm` stop as the GPUI render-plan record has it: the
  ## line its execution pointer is on and the program text drawn there.
  let rec = parseJson(readFile(repo / "src/tests/visual/plat42-surfaces.json"))
  for r in rec["flowScenarios"]["noir-declined-arm"]["rows"]:
    if r["pointer"].getStr != "eptNone":
      let text = r["text"].getStr
      result.line = gutterLineOf(text)
      var code = text
      let numberAt = code.find($result.line)
      if numberAt >= 0: code = code[numberAt + len($result.line) .. ^1]
      code = code.replace("\xC2\xA0", " ")
      let comment = code.find("/*")
      if comment >= 0: code = code[0 ..< comment]
      result.code = code.strip()
      # Since 2026-10-17 the row's text runs the inline-value chips onto the
      # code with no separator; the record carries the code span on its own.
      if r{"code"}.getStr.len > 0: result.code = r["code"].getStr.strip()
      return

type
  TermRow = object
    screenRow: int
    line: int
    marked: bool
    codeCol: int      ## first column of the code
    code: string      ## the code and anything after it, to the pane's edge

# ---------------------------------------------------------------------------
# Driving the shipped binary
# ---------------------------------------------------------------------------

proc settleAfter(sess: var TuiTestSession; before: string) =
  ## Wait for the screen to CHANGE from `before`, then to stop changing for
  ## `SettleQuietMs`, then for the frame's cursor barrier. A step that takes
  ## a while on a loaded host is waited for rather than read half-painted.
  let deadline = getMonoTime() + initDuration(seconds = StepTimeoutS)
  while getMonoTime() < deadline:
    discard sess.drainOutput(100)
    if sess.screenContents() != before: break
  var last = sess.screenContents()
  var since = getMonoTime()
  while getMonoTime() < deadline:
    discard sess.drainOutput(100)
    let now = sess.screenContents()
    if now != last:
      last = now
      since = getMonoTime()
    elif getMonoTime() - since > initDuration(milliseconds = SettleQuietMs):
      break
  waitForCompleteFrame(sess, Cols, Rows, timeoutMs = 30000)

proc press(sess: var TuiTestSession; bytes: string) =
  let before = sess.screenContents()
  sess.send(bytes)
  settleAfter(sess, before)

proc keyFor(kind: string): string =
  case kind
  of "stepIn": "s"
  of "next": "n"
  of "stepOut": "f"
  of "continueForward": "c"
  else: ""

proc open(trace: string; extra: seq[string] = @[]): TuiTestSession =
  result = tuiSession(extra & @[trace], cols = Cols, rows = Rows)
  settleOnDebugger(result, Cols, Rows)

# ---------------------------------------------------------------------------
# Reading the terminal's screen
# ---------------------------------------------------------------------------

proc sourceRows(sess: var TuiTestSession): seq[TermRow] =
  ## The source pane's rows, located by the one row that carries the
  ## execution pointer: the gutter number ends one gap before its column on
  ## EVERY row of the pane (`views/gutter.gutterRow`: mark, number, gap,
  ## pointer, gap), so the pointer's column locates the gutter everywhere.
  let lines = sess.screenContents().splitLines()
  var pcol = -1
  for l in lines:
    let rs = l.toRunes
    for c in 1 .. rs.len - 3:
      if $rs[c ..< c + 3] == PointerGlyph and rs[c - 1] == Rune(' ') and
         c >= 2 and ($rs[c - 2]).len == 1 and ($rs[c - 2])[0].isDigit:
        pcol = c
        break
    if pcol >= 0: break
  if pcol < 0: return
  var candidates: seq[TermRow] = @[]
  var pointerAt = -1
  for i, l in lines:
    let rs = l.toRunes
    if rs.len <= pcol + 4: continue
    let gutter = $rs[max(0, pcol - 12) ..< pcol]
    let trimmed = gutter.strip(leading = false)
    var j = trimmed.len
    while j > 0 and trimmed[j - 1].isDigit: dec j
    if j == trimmed.len: continue
    var code = $rs[pcol + 4 .. ^1]
    let edge = code.find("│")
    if edge >= 0: code = code[0 ..< edge]
    if $rs[pcol ..< pcol + 3] == PointerGlyph: pointerAt = candidates.len
    candidates.add TermRow(screenRow: i, line: parseInt(trimmed[j .. ^1]),
                           marked: MarkGlyph in gutter, codeCol: pcol + 4,
                           code: code)
  # ONLY THE SOURCE PANE: the run of adjacent screen rows around the
  # pointer's whose line numbers are consecutive. Another pane below or
  # beside it can hold digits at the same columns (measured: the event log's
  # rows parsed as lines 100 and 10).
  if pointerAt < 0: return
  var lo = pointerAt
  while lo > 0 and candidates[lo - 1].screenRow == candidates[lo].screenRow - 1 and
        candidates[lo - 1].line == candidates[lo].line - 1:
    dec lo
  var hi = pointerAt
  while hi < candidates.high and
        candidates[hi + 1].screenRow == candidates[hi].screenRow + 1 and
        candidates[hi + 1].line == candidates[hi].line + 1:
    inc hi
  result = candidates[lo .. hi]

proc pointerLine(sess: var TuiTestSession): int =
  let lines = sess.screenContents().splitLines()
  for r in sourceRows(sess):
    if PointerGlyph in ($lines[r.screenRow].toRunes[max(0, r.codeCol - 5) ..<
                                                    r.codeCol]):
      return r.line
  -1

proc firstValueName(code: string): string =
  ## The first name in the row's `/* name: value, … */` annotation, or "".
  ## An event's chip is named `<stdout>`.
  let at = code.find("/*")
  if at < 0: return ""
  var i = at + 2
  while i < code.len and code[i] == ' ': inc i
  var name = ""
  let event = i < code.len and code[i] == '<'
  if event:
    name.add '<'
    inc i
  while i < code.len and (code[i].isAlphaNumeric or code[i] == '_'):
    name.add code[i]
    inc i
  if event:
    if i >= code.len or code[i] != '>': return ""
    name.add '>'
    inc i
  if i < code.len and code[i] == ':': name else: ""

proc sourceLines(path: string): seq[string] =
  readFile(repo / path).splitLines()

proc lineRunes(source: seq[string]; line: int): int =
  if line in 1 .. source.len: source[line - 1].runeLen else: 0

proc codeColours(sess: var TuiTestSession; r: TermRow;
                 upTo: int): seq[string] =
  ## The foreground of every non-blank cell of the line's CODE on `r` (its
  ## first `upTo` cells: the source line's length, so not its values), as
  ## text.
  let rs = r.code.toRunes
  for k in 0 ..< min(rs.len, upTo):
    if rs[k] != Rune(' '):
      let cell = sess.cellAt(r.screenRow, r.codeCol + k)
      result.add $cell.fg

# ---------------------------------------------------------------------------
# Reading the GPUI record
# ---------------------------------------------------------------------------

proc gpuiFrame(sid: string): JsonNode = windowRecord["frames"][sid]

proc gpuiChipText(sid: string; line: int): string =
  ## The row's FIRST inline-value chip as the window record read it (the box
  ## found by its ground, then OCR'd alone), or "" when the row has none.
  for r in gpuiFrame(sid)["rows"]:
    if r["line"].getInt == line and r{"chips"}.len > 0:
      return r["chips"][0]["text"].getStr
  ""

proc gpuiChipName(sid: string; line: int): string =
  ## The name on the row's first chip (`plat42_gutter.chipName`: a chip the
  ## pane's edge clipped may show its name alone), or "".
  for r in gpuiFrame(sid)["rows"]:
    if r["line"].getInt == line and r{"chips"}.len > 0:
      let c = r["chips"][0]
      return chipName(c["text"].getStr, c{"clipped"}.getBool(false))
  ""

proc gpuiRowLines(sid: string): seq[int] =
  for r in gpuiFrame(sid)["rows"]:
    result.add r["line"].getInt

proc gpuiHasChips(sid: string; line: int): bool =
  for r in gpuiFrame(sid)["rows"]:
    if r["line"].getInt == line and r{"chips"}.len > 0:
      return true
  false

proc gpuiChipLinesAdded(shown, hidden: string): seq[int] =
  ## The lines with a chip on frame `shown` and none on frame `hidden`.
  for line in gpuiRowLines(shown):
    if gpuiHasChips(shown, line) and not gpuiHasChips(hidden, line):
      result.add line

proc gpuiChanged(twin: string): seq[int] =
  for r in windowRecord[twin]:
    if r["changed"].getFloat > TwinFloor: result.add r["line"].getInt

proc scenarioOps(sid: string): JsonNode =
  let sj = parseJson(readFile(repo / "src/tests/visual/scenarios.json"))
  for s in sj["scenarios"]:
    if s["id"].getStr == sid:
      return s{"operations"}
  newJArray()

# ---------------------------------------------------------------------------

suite "PLAT-42 DIFF-11: the four surfaces on both native media, as painted":

  let calc = resolveFixture("calc")
  let calcSource = sourceLines(CalcSource)
  let noirSource = sourceLines(NoirSource)
  let noir = resolveFixture("noir_space_ship")

  test "the binary, the recordings and the window record this lane needs exist":
    if not fileExists(tuiBinary()):
      checkpoint("missing " & tuiBinary() & " — run `just build-tui`")
    ck fileExists(tuiBinary())
    ck calc.outcome == foRecorded
    ck noir.outcome == foRecorded
    # The window record must be about THESE recordings.
    for m in windowRecord["manifest"]:
      if m["id"].getStr == "blank":
        continue
      if m["id"].getStr.startsWith("noir"):
        ck m["trace"].getStr == noir.tracePath.lastPathPart
      else:
        ck m["trace"].getStr == calc.tracePath.lastPathPart
      ck m{"settled"}.getBool(false)

  for sid in CalcScenarios:
    test "POINTER, VALUES and STATUS agree with the GPUI frame — " & sid:
      if calc.outcome != foRecorded:
        ck false
      else:
        var sess = open(calc.tracePath)
        defer:
          sess.send("\x11")  # Ctrl+Q, the CUA base's quit
          discard sess.waitExit(initDuration(seconds = 10))
          sess.close()
        var bpLine = -1
        for op in scenarioOps(sid):
          let kind = op["kind"].getStr
          if kind == "setBreakpoint":
            # The line GPUI's frame shows marked: the ONE gutter row its mark
            # twin changed. The terminal is asked for that line by `:break`.
            let changed = gpuiChanged("markTwin")
            ck changed.len == 1
            if changed.len == 1:
              bpLine = changed[0]
              sess.press(":break " & $bpLine & "\r")
          else:
            for _ in 0 ..< op{"times"}.getInt(1):
              sess.press(keyFor(kind))

        # --- POINTER ------------------------------------------------------
        let termLine = sess.pointerLine()
        let gpuiLine = gpuiFrame(sid)["executionLine"].getInt
        checkpoint(sid & ": terminal pointer " & $termLine &
                   ", GPUI frame (execution-mark lane) " & $gpuiLine)
        ck termLine > 0
        ck gpuiLine > 0
        ck termLine == gpuiLine

        # --- INLINE VALUES ------------------------------------------------
        var execCode = ""
        for r in sess.sourceRows():
          if r.line == termLine: execCode = r.code
        let name = firstValueName(execCode)
        let gpuiText = gpuiChipText(sid, gpuiLine)
        checkpoint("terminal: " & execCode.strip & " | GPUI chip: " & gpuiText)
        # The GPUI side is read from its value CHIP (`plat42_gutter`), never
        # from the row: the variable is named in the code on that line.
        let gpuiName = gpuiChipName(sid, gpuiLine)
        if sid in ValueScenarios:
          ck name.len > 0
          ck legiblyNames(gpuiName, name)
        # …and on EVERY line both media show: the flow's values, one rule.
        # A chip OCR could not parse (read with its eye cell) is not compared
        # rather than guessed; a line with no chip must carry no value.
        # A line whose chip would start past the window's code column (a
        # long line in the 360 px editor) shows no chip there whatever it
        # carries, so it is not compared.
        let gpuiLines = gpuiRowLines(sid)
        let codeWidth = gpuiFrame(sid){"codeWidth"}.getInt(0)
        var compared, valued = 0
        for r in sess.sourceRows():
          if r.line notin gpuiLines: continue
          let termName = firstValueName(r.code)
          if not gpuiHasChips(sid, r.line):
            if not chipOnScreen(lineRunes(calcSource, r.line), codeWidth):
              continue
            checkpoint("line " & $r.line & ": terminal " & termName &
                       " | GPUI no chip")
            ck termName.len == 0
            inc compared
            continue
          let chipName = gpuiChipName(sid, r.line)
          if chipName.len == 0: continue
          checkpoint("line " & $r.line & ": terminal " & termName &
                     " | GPUI chip " & chipName)
          ck legiblyNames(chipName, termName)
          inc compared
          inc valued
        checkpoint(sid & ": compared " & $compared & " lines, " & $valued &
                   " with values")
        ck compared > 0
        if sid == NothingRanYet: ck valued == 0
        else: ck valued > 0

        # --- PER-LINE STATUS ------------------------------------------------
        var marked: seq[int] = @[]
        for r in sess.sourceRows():
          if r.marked: marked.add r.line
        checkpoint("terminal marks: " & $marked)
        if bpLine > 0:
          ck marked == @[bpLine]
        else:
          ck marked.len == 0

  test "FLOW: the terminal recolours exactly the lines GPUI's pixels changed":
    if noir.outcome != foRecorded:
      ck false
    else:
      var colours: array[2, seq[(int, seq[string])]]
      var valued: array[2, seq[int]]
      for i, extra in [newSeq[string](), @["--no-flow-overlay"]]:
        var sess = open(noir.tracePath, extra)
        let stop = recordedFlowStop()
        ck stop.line > 0 and stop.code.len > 0
        proc atStop(sess: var TuiTestSession): bool =
          if sess.pointerLine() != stop.line: return false
          for r in sess.sourceRows():
            if r.line == stop.line:
              return r.code.strip().startsWith(stop.code)
          false
        var presses = 0
        while presses < MaxFlowStepIns and not sess.atStop():
          sess.press("s")
          inc presses
        checkpoint("reached the record's stop (line " & $stop.line & ") after " &
                   $presses & " step-ins")
        ck sess.atStop()
        for r in sess.sourceRows():
          colours[i].add (r.line,
                          sess.codeColours(r, lineRunes(noirSource, r.line)))
          if firstValueName(r.code).len > 0: valued[i].add r.line
        sess.send("\x11")  # Ctrl+Q, the CUA base's quit
        discard sess.waitExit(initDuration(seconds = 10))
        sess.close()
      # The terminal's side: the lines whose CODE the overlay recolours, and
      # the lines it adds values to — where the window could show a chip:
      # past its code column's edge a value is not on screen (line 34's
      # `damage` at `noir-flow`), and the window record cannot have seen it.
      let codeWidth = gpuiFrame("noir-flow"){"codeWidth"}.getInt(0)
      var changed: seq[int] = @[]
      for (line, shown) in colours[0]:
        for (line2, hidden) in colours[1]:
          if line2 == line and shown != hidden:
            changed.add line
            checkpoint("line " & $line & " shown=" & $shown & " hidden=" &
                       $hidden)
      for line in valued[0]:
        if line notin valued[1] and line notin changed:
          if chipOnScreen(lineRunes(noirSource, line), codeWidth):
            changed.add line
          checkpoint("line " & $line & ": the overlay adds a value; " &
                     "on GPUI's screen: " &
                     $chipOnScreen(lineRunes(noirSource, line), codeWidth))
      changed.sort()
      # GPUI's side: the rows the flow twin's pixels changed on, and the rows
      # whose CHIPS the overlay added (the flow's values, `flowValuesByLine`,
      # drawn only with the overlay, on both media). The second is needed
      # because a short chip at a row's end, clipped by the pane's edge,
      # moves less ink than `TwinFloor`, though the window record read the
      # chip on the shown frame and none on the hidden one.
      var gpui = gpuiChanged("flowTwin")
      let chipped = gpuiChipLinesAdded("noir-flow", "noir-flow-off")
      for line in chipped:
        if line notin gpui: gpui.add line
      gpui.sort()
      checkpoint("terminal recoloured " & $changed & "; GPUI pixels " &
                 $gpuiChanged("flowTwin") & " + chips added " & $chipped)
      ck gpui.len > 0
      ck changed == gpui

  whenEveryTestRan "CHECKS":
    echo "CHECKS: ", CHECKS
    check CHECKS > 0
