## viewmodels/build_output_model.nim — the Build Output pane's MODEL, shared
## by the desktop, the terminal and the GPUI window.
##
## Spec: codetracer-pm `spec/Planned-Features/Build-Output-Pane.md` §3.13 (the
## pane on every front-end), §3.5 (ANSI colour), §3.7 (build history), §3.10
## (the status bar).
##
## Pure: no ViewModel signal, no renderer, no `when defined(js)`; C and
## JavaScript backends. Every front-end reads the SAME answers from it, so the
## desktop's spans, the terminal's cells and the window's text runs cannot
## disagree about which characters a compiler wrote in which colour, which
## lines name a location, or what the header and the status bar say.
##
## ## What it holds
##
##  1. **The line reader** (`BuildLineReader`): a build's raw output, one line
##     at a time and in order, into a `BuildOutputLine` — its text, its styled
##     runs (SGR decoded by PLAT-52's scanner, `terminal_output_model`; every
##     other escape sequence dropped; tabs expanded to the next multiple of
##     eight) — and the line read by the shared diagnostics rule
##     (`build_diagnostics.feedBuildLine`) ON ITS TEXT, so a coloured
##     `src/main.c:5:17: error:` is matched as what the reader sees. A line
##     that names a location keeps its own text and colours and carries the
##     location (path as written, line, column): it is a jump target.
##  2. **The chunk rule** (`chunkLines`): a stream's write split into lines —
##     a write that ends with a newline does not end with an empty line.
##  3. **The words**: the header's verdict, the duration, the status bar's
##     indicator, the history picker's labels.

import std/[strutils, unicode]

import ../store/types
import ./terminal_output_model
import ./build_diagnostics

export build_diagnostics

type
  BuildStatus* = enum
    ## The verdict of a build, shared by every front-end.
    ##
    ## `bsCancelled` (PLAT-56) is the terminal's `bvCancelled` brought into the
    ## core: a build the user stopped is not a build that failed — `bsFailed`
    ## says the compiler rejected the code, a cancellation says nothing about
    ## the code at all — and the header and the status bar say so on every
    ## front-end.
    bsIdle       ## No build has run, or the panel was cleared.
    bsRunning    ## A build is currently in progress.
    bsSucceeded  ## The last build exited 0.
    bsFailed     ## The last build exited non-zero.
    bsCancelled  ## The last build was stopped by the user.

  BuildLineReader* = object
    ## One build's output, read line by line. A FRESH reader per build: the
    ## colour a build left set and the severity keyword it left pending
    ## belong to it, not to the next.
    ansi: AnsiScanner
    attrs: TermAttrs
    diag: BuildLocationScanner

  ReadBuildLine* = object
    ## One raw line, read.
    line*: BuildOutputLine
    fed*: FedBuildLine
      ## The shared diagnostics rule's reading of the line's text (whether it
      ## is a Problems row, and which).

  BuildHistoryEntry* = object
    ## A finished build, kept so the pane can show it again (§3.7).
    number*: int
      ## The build's number in this window, from 1.
    noun*: string
      ## What ran: "build", or "run" for the terminal's `:run`.
    command*: string
    task*: string
      ## The build task it ran (D-71: the pane's task picker and Rerun), ""
      ## for a free command.
    output*: seq[BuildOutputLine]
    problems*: seq[BuildProblemLine]
    status*: BuildStatus
    code*: int
    startMs*: float
    endMs*: float

  BuildSnapshot* = object
    ## What the pane shows: the current build or one from the history.
    number*: int
    noun*: string
    command*: string
    task*: string
    output*: seq[BuildOutputLine]
    problems*: seq[BuildProblemLine]
    status*: BuildStatus
    code*: int
    startMs*: float
    endMs*: float
    latest*: bool
      ## Whether this is the current build (the one the status bar reports).

const
  BuildHistoryMax* = 10
    ## How many finished builds the history keeps (§3.7, `build.maxHistory`'s
    ## default).
  BuildIdleText* = "No build has run."
    ## The pane's empty state: no build in this window yet, or the output
    ## cleared (the desktop's `.build-empty`).
  BuildHistoryLabel* = "History"
    ## The picker's name, in the header (the desktop's `title`).
  BuildLatestLabel* = "Latest build"
    ## The picker's entry for the current build.
  BuildStatusIcons*: array[BuildStatus, string] = ["", "⟳", "✓", "✗", "■"]
    ## The status bar indicator's icon per verdict (§3.10: a spinning icon, a
    ## green checkmark, a red X).
  BuildControlTitles* = ["Run build (no re-record)", "Stop build",
                         "Clear build output", "Toggle auto-scroll"]
    ## The header's four controls, in the desktop's order, by their titles.

proc reset*(r: var BuildLineReader) =
  ## Back to a fresh build: default colours, no pending escape sequence, no
  ## pending severity keyword.
  r = BuildLineReader()

proc decode*(r: var BuildLineReader; raw: string): tuple[text: string;
                                                         runs: seq[BuildRun]] =
  ## `raw`'s text and styled runs. SGR sets the attributes (carried to the
  ## next line, as a terminal and `ansi_up` carry them); every other escape
  ## sequence and control is dropped; a tab is expanded to the next multiple
  ## of eight columns.
  var col = 0
  proc add(res: var tuple[text: string; runs: seq[BuildRun]];
           attrs: TermAttrs; s: string; col: var int) =
    if s.len == 0:
      return
    if res.runs.len > 0 and res.runs[^1].style == attrs:
      res.runs[^1].text.add s
    else:
      res.runs.add BuildRun(text: s, style: attrs)
    res.text.add s
    for _ in s.runes:
      inc col
  for t in r.ansi.scanAnsi(raw):
    case t.kind
    of atText:
      add(result, r.attrs, t.text, col)
    of atControl:
      if t.ch == '\t':
        add(result, r.attrs, spaces(TermTabStop - (col mod TermTabStop)), col)
    of atCsi:
      if t.ch == 'm' and t.private == '\0' and t.inter.len == 0:
        r.attrs.applySgr(t)
    of atEsc:
      if t.ch == 'c' and t.inter.len == 0:
        r.attrs = TermAttrs()

proc read*(r: var BuildLineReader; raw: string; isStdout: bool): ReadBuildLine =
  ## One line of the build's output (no newline), in order.
  let (text, runs) = r.decode(raw)
  result.fed = r.diag.feedBuildLine(text)
  result.line = BuildOutputLine(text: text, runs: runs, isStdout: isStdout)
  if result.fed.located:
    let loc = if result.fed.scanned.found: result.fed.scanned
              else: parseBuildLocation(text)
    result.line.severity =
      if result.fed.scanned.found: severityOf(result.fed.scanned.severity)
      else: blsNone
    result.line.locationPath = loc.path
    result.line.locationLine = loc.line
    result.line.locationCol = max(0, loc.col)

proc plainBuildLine*(text: string; isStdout = true;
                     severity = blsNone; path = ""; line = 0;
                     col = 0): BuildOutputLine =
  ## A line a producer wrote itself (no escape sequences): one default run.
  BuildOutputLine(text: text,
                  runs: (if text.len > 0: @[BuildRun(text: text)] else: @[]),
                  isStdout: isStdout, severity: severity,
                  locationPath: path, locationLine: line, locationCol: col)

proc chunkLines*(data: string): seq[string] =
  ## A stream's write as lines: split on `\n` (a `\r` before it dropped);
  ## a write that ENDS with a newline does not end with an empty line, so a
  ## producer that writes line by line and one that writes in blocks give the
  ## same lines. An empty write is one empty line.
  if data.len == 0:
    return @[""]
  result = data.split('\n')
  if data.endsWith("\n"):
    result.setLen(result.len - 1)
  for l in result.mitems:
    if l.endsWith("\r"):
      l.setLen(l.len - 1)

proc located*(line: BuildOutputLine): bool =
  ## Whether a press on the line opens a file.
  line.locationPath.len > 0 and line.locationLine > 0

# ---------------------------------------------------------------------------
# The words
# ---------------------------------------------------------------------------

proc formatBuildDuration*(ms: float): string =
  ## `3.2s`, `1m 4.0s` — the desktop's `buildElapsedStr`.
  let sec = max(0.0, ms) / 1000.0
  if sec < 60.0:
    return formatFloat(sec, ffDecimal, 1) & "s"
  let mins = int(sec) div 60
  $mins & "m " & formatFloat(sec - float(mins * 60), ffDecimal, 1) & "s"

proc durationMs*(s: BuildSnapshot; nowMs: float): float =
  ## How long the build ran: to its end, or (running) to `nowMs`.
  if s.startMs <= 0.0:
    return 0.0
  if s.status == bsRunning: max(0.0, nowMs - s.startMs)
  elif s.endMs > 0.0: max(0.0, s.endMs - s.startMs)
  else: 0.0

proc nounOf(s: BuildSnapshot): string =
  if s.noun.len > 0: s.noun else: "build"

proc headerText*(s: BuildSnapshot): string =
  ## The header's verdict (the desktop's `build-command-label`): "running
  ## <command>", "build succeeded", "build failed (exit code N)", "build
  ## cancelled", or nothing when idle.
  case s.status
  of bsIdle: ""
  of bsRunning: "running " & s.command
  of bsSucceeded: s.nounOf & " succeeded"
  of bsFailed: s.nounOf & " failed (exit code " & $s.code & ")"
  of bsCancelled: s.nounOf & " cancelled"

proc durationText*(s: BuildSnapshot; nowMs: float): string =
  ## The header's duration (the desktop's `build-duration`): the elapsed time
  ## while running, "in <duration>" once ended, nothing when idle.
  case s.status
  of bsIdle: ""
  of bsRunning: formatBuildDuration(s.durationMs(nowMs))
  else:
    if s.startMs > 0.0 and s.endMs > 0.0:
      "in " & formatBuildDuration(s.durationMs(nowMs))
    else: ""

proc countWords*(problems: openArray[BuildProblemLine]): string =
  ## "2 errors, 1 warning" — the counts the status bar names, nothing for none.
  var errors, warnings = 0
  for p in problems:
    case p.severity
    of blsError: inc errors
    of blsWarning: inc warnings
    else: discard
  var parts: seq[string] = @[]
  if errors > 0:
    parts.add $errors & (if errors == 1: " error" else: " errors")
  if warnings > 0:
    parts.add $warnings & (if warnings == 1: " warning" else: " warnings")
  parts.join(", ")

proc statusText*(s: BuildSnapshot; nowMs: float): string =
  ## The status bar's build indicator (§3.10), for the CURRENT build: nothing
  ## when idle; "Building… 3.2s"; "Build succeeded in 3.2s"; "Build failed: 2
  ## errors, 1 warning" (or "Build failed (exit code N)" with no diagnostic);
  ## "Build cancelled".
  let noun = s.nounOf.capitalizeAscii
  case s.status
  of bsIdle: ""
  of bsRunning:
    (if s.nounOf == "build": "Building… " else: "Running… ") &
      formatBuildDuration(s.durationMs(nowMs))
  of bsSucceeded:
    if s.startMs > 0.0 and s.endMs > 0.0:
      noun & " succeeded in " & formatBuildDuration(s.durationMs(nowMs))
    else: noun & " succeeded"
  of bsFailed:
    let counts = countWords(s.problems)
    if counts.len > 0: noun & " failed: " & counts
    else: noun & " failed (exit code " & $s.code & ")"
  of bsCancelled: noun & " cancelled"

proc shortVerdict(status: BuildStatus; code: int): string =
  case status
  of bsIdle: "not run"
  of bsRunning: "running"
  of bsSucceeded: "succeeded"
  of bsFailed: "failed (exit code " & $code & ")"
  of bsCancelled: "cancelled"

proc historyLabel*(e: BuildHistoryEntry): string =
  ## One entry of the history picker: "#2 nargo compile — failed (exit code
  ## 1), 0.4s".
  var label = "#" & $e.number & " " & e.command & " — " &
              shortVerdict(e.status, e.code)
  if e.startMs > 0.0 and e.endMs > 0.0:
    label.add ", " & formatBuildDuration(e.endMs - e.startMs)
  label

proc snapshotOf*(e: BuildHistoryEntry): BuildSnapshot =
  BuildSnapshot(number: e.number, noun: e.noun, command: e.command,
                task: e.task, output: e.output,
                problems: e.problems, status: e.status, code: e.code,
                startMs: e.startMs, endMs: e.endMs, latest: false)

proc entryOf*(s: BuildSnapshot): BuildHistoryEntry =
  BuildHistoryEntry(number: s.number, noun: s.noun, command: s.command,
                    task: s.task, output: s.output,
                    problems: s.problems, status: s.status, code: s.code,
                    startMs: s.startMs, endMs: s.endMs)

# ---------------------------------------------------------------------------
# D-71: the BUILD pane's steps, verdict and counts
#
# "Say the result first, fold what passed, open what broke" (Figma: CodeTracer
# Design System, page "BUILD redesign", node 5914:2 failed and 5918:69 while
# building). The pane reads STEPS out of the log the build printed — a line
# `[2/4] Stock against data/orders.csv` (the `[n/m]` stage counter many
# build scripts print) or a CI group marker `::group::Name` / `##[group]Name`
# starts one — and draws each as a row that folds. A build that prints no
# step header has no steps (`buildSteps` is empty) and is drawn as one log,
# as before. Pure functions over a snapshot, so every front-end can draw the
# same steps.
# ---------------------------------------------------------------------------

type
  BuildStepState* = enum
    bssPassed    ## Ended with no error and no warning.
    bssWarned    ## Ended with warnings and no error.
    bssFailed    ## Has an error line, or is the step a failed build ended in.
    bssRunning   ## The step the running build is in.
    bssStopped   ## The step the build was in when the user stopped it.
    bssWaiting   ## Announced by `[n/m]` and not reached yet (still running).
    bssSkipped   ## Announced and never reached (the build has ended).

  BuildStep* = object
    title*: string
      ## "Syntax" — the header's words; a trailing "(…)" goes to `detail`.
    detail*: string
      ## "ruby -wc" — the header's "(…)", or the first words of the opening
      ## lines.
    number*: int
      ## `n` of `[n/m]`; 0 for a group marker or the opening lines.
    total*: int
      ## `m` of `[n/m]`; 0 when the build did not say.
    header*: int
      ## Index of the header line in the output; -1 for the opening lines
      ## and for a step not reached.
    first*: int
      ## The step's log is `output[first ..< last]` (the header excluded).
    last*: int
    errors*: int
    warnings*: int
    notes*: int
    state*: BuildStepState
    startMs*: float
      ## When its header arrived; 0 when not known.
    endMs*: float
      ## When the next step began or the build ended; 0 while it runs.

  BuildVerdictTone* = enum
    bvtPlain, bvtError, bvtWarning

  BuildVerdictPart* = object
    ## One "·"-separated part of the verdict bar's counts.
    text*: string
    tone*: BuildVerdictTone

const
  BuildOpeningStepTitle* = "Start"
    ## The lines a build prints before its first step header.
  BuildStepFoldTitles* = ["Show the step's output", "Hide the step's output"]
  BuildJumpToFirstErrorLabel* = "Jump to first error"
  BuildRerunLabel* = "Rerun"
  BuildClearLabel* = "Clear"
  BuildStopLabel* = "Stop"
  BuildTaskPickerTitle* = "Choose the build task to run"
  BuildCommandTaskLabel* = "command"
    ## The task picker's label when the build ran a typed command, not a task.

proc formatPaneDuration*(ms: float): string =
  ## The pane's time: "0.2 s", "1 min 4.0 s" (Figma: a space before the unit).
  let sec = max(0.0, ms) / 1000.0
  if sec < 60.0:
    return formatFloat(sec, ffDecimal, 1) & " s"
  let mins = int(sec) div 60
  $mins & " min " & formatFloat(sec - float(mins * 60), ffDecimal, 1) & " s"

proc allDigits(s: string): bool =
  s.len > 0 and s.allCharsInSet(Digits)

proc splitTitle(words: string): tuple[title, detail: string] =
  ## "Syntax (ruby -wc)" → ("Syntax", "ruby -wc").
  let w = words.strip
  if w.endsWith(")"):
    let open = w.rfind(" (")
    if open > 0:
      return (w[0 ..< open].strip, w[open + 2 ..< w.len - 1].strip)
  (w, "")

proc stepHeaderOf*(text: string): tuple[ok: bool; number, total: int;
                                         title, detail: string] =
  ## A line that starts a step: `[n/m] Title`, `::group::Title` or
  ## `##[group]Title` (leading spaces allowed).
  let t = text.strip
  if t.startsWith("["):
    let close = t.find(']')
    if close > 0:
      let inner = t[1 ..< close]
      let slash = inner.find('/')
      if slash > 0:
        let n = inner[0 ..< slash].strip
        let m = inner[slash + 1 .. ^1].strip
        let rest = t[close + 1 .. ^1].strip
        if n.allDigits and m.allDigits and rest.len > 0:
          let (title, detail) = splitTitle(rest)
          return (true, parseInt(n), parseInt(m), title, detail)
  for marker in ["::group::", "##[group]"]:
    if t.startsWith(marker) and t.len > marker.len:
      let (title, detail) = splitTitle(t[marker.len .. ^1])
      return (true, 0, 0, title, detail)
  (false, 0, 0, "", "")

proc countInto(step: var BuildStep; output: openArray[BuildOutputLine]) =
  for i in step.first ..< step.last:
    # Read in place: the JS backend copies a line bound with `let` or `for`,
    # and this runs over the whole log on every line a build prints.
    template line: untyped = output[i]
    if not line.located: continue
    case line.severity
    of blsError: inc step.errors
    of blsWarning: inc step.warnings
    of blsInfo: inc step.notes
    of blsNone: discard

proc firstWords(output: openArray[BuildOutputLine]; first, last: int): string =
  for i in first ..< last:
    let t = output[i].text.strip
    if t.len > 0:
      return (if t.runeLen > 80: $t.toRunes[0 ..< 79] & "…" else: t)
  ""

proc buildSteps*(s: BuildSnapshot): seq[BuildStep] =
  ## The shown build's steps, in order; empty when it printed no step header
  ## (the pane then draws one log). Lines before the first header become an
  ## opening step (`BuildOpeningStepTitle`) when any of them has words.
  template output: untyped = s.output   # in place, not a copy (`countInto`)
  var headers: seq[int]
  for i in 0 ..< output.len:
    if stepHeaderOf(output[i].text).ok:
      headers.add i
  if headers.len == 0:
    return @[]
  if firstWords(output, 0, headers[0]).len > 0:
    var opening = BuildStep(title: BuildOpeningStepTitle,
                            detail: firstWords(output, 0, headers[0]),
                            header: -1, first: 0, last: headers[0],
                            startMs: output[0].atMs,
                            endMs: output[headers[0]].atMs)
    opening.countInto(output)
    result.add opening
  for k, h in headers:
    let head = stepHeaderOf(output[h].text)
    var step = BuildStep(title: head.title, detail: head.detail,
                         number: head.number, total: head.total, header: h,
                         first: h + 1,
                         last: (if k + 1 < headers.len: headers[k + 1]
                                else: output.len),
                         startMs: output[h].atMs)
    step.endMs =
      if k + 1 < headers.len: output[headers[k + 1]].atMs
      elif s.status in {bsSucceeded, bsFailed, bsCancelled}: s.endMs
      else: 0.0
    step.countInto(output)
    result.add step
  # The states. Only the LAST step can be the one running or stopped; a failed
  # build whose log names no error fails in the step it ended in.
  var anyError = false
  for st in result:
    if st.errors > 0: anyError = true
  for k in 0 ..< result.len:
    let isLast = k == result.high
    result[k].state =
      if result[k].errors > 0: bssFailed
      elif isLast and s.status == bsRunning: bssRunning
      elif isLast and s.status == bsCancelled: bssStopped
      elif isLast and s.status == bsFailed and not anyError: bssFailed
      elif result[k].warnings > 0: bssWarned
      else: bssPassed
  # Steps `[n/m]` announced and not reached.
  let tail = result[^1]
  if tail.total > tail.number and tail.number > 0:
    for n in tail.number + 1 .. tail.total:
      result.add BuildStep(title: "Step " & $n, number: n, total: tail.total,
                           header: -1, first: output.len, last: output.len,
                           state: (if s.status == bsRunning: bssWaiting
                                   else: bssSkipped))

proc stepDurationMs*(st: BuildStep; nowMs: float): float =
  ## How long the step took (or has run, while it runs); -1 when not known.
  if st.startMs <= 0.0 or st.state in {bssWaiting, bssSkipped}:
    return -1.0
  if st.endMs > 0.0: max(0.0, st.endMs - st.startMs)
  elif st.state == bssRunning: max(0.0, nowMs - st.startMs)
  else: -1.0

proc stepDetailText*(st: BuildStep): string =
  ## The words after the step's title: its "(…)" or opening words, and — once
  ## it has them — its errors, or "waiting" / "skipped" / "running".
  var parts: seq[string]
  if st.detail.len > 0: parts.add st.detail
  case st.state
  of bssWaiting: parts.add "waiting"
  of bssSkipped: parts.add "skipped"
  of bssRunning: parts.add "running"
  of bssStopped: parts.add "stopped"
  else:
    if st.errors > 0:
      parts.add $st.errors & (if st.errors == 1: " error" else: " errors")
  parts.join(" · ")

proc stepOpensByItself*(st: BuildStep): bool =
  ## Failed steps open themselves; so does the step a build is running in.
  ## Everything else is folded until the user opens it.
  st.state in {bssFailed, bssRunning, bssStopped}

proc warningLines*(s: BuildSnapshot): seq[int] =
  ## The output lines that are warnings (D-71: gathered into one folded row
  ## at the end of the pane).
  for i in 0 ..< s.output.len:
    if s.output[i].located and s.output[i].severity == blsWarning:
      result.add i

proc warningFileCount*(s: BuildSnapshot): int =
  var seen: seq[string]
  for i in s.warningLines:
    let p = s.output[i].locationPath
    if p notin seen: seen.add p
  seen.len

proc warningsRowTitle*(n: int): string =
  $n & (if n == 1: " warning" else: " warnings")

proc warningsRowDetail*(files: int): string =
  if files <= 0: ""
  elif files == 1: "in 1 file"
  else: "across " & $files & " files"

proc firstErrorLine*(s: BuildSnapshot): int =
  ## The first error line with a location (Jump to first error); -1 for none.
  for i in 0 ..< s.output.len:
    if s.output[i].located and s.output[i].severity == blsError:
      return i
  -1

proc problemCounts*(s: BuildSnapshot): tuple[errors, warnings: int] =
  for i in 0 ..< s.problems.len:
    case s.problems[i].severity
    of blsError: inc result.errors
    of blsWarning: inc result.warnings
    else: discard

proc verdictTitle*(s: BuildSnapshot): string =
  ## The verdict bar's first words.
  let noun = (if s.noun.len > 0: s.noun else: "build").capitalizeAscii
  case s.status
  of bsIdle: ""
  of bsRunning: (if noun == "Build": "Building…" else: "Running…")
  of bsSucceeded: noun & " succeeded"
  of bsFailed: noun & " failed"
  of bsCancelled: noun & " cancelled"

proc verdictParts*(s: BuildSnapshot; nowMs: float): seq[BuildVerdictPart] =
  ## The counts after the verdict: "3 errors · 21 warnings · 1.1 s · exit code
  ## 1"; while running, "step 3 of 4: Tests · 0.6 s".
  if s.status == bsIdle:
    return
  if s.status == bsRunning:
    let steps = s.buildSteps
    var current = -1
    for k, st in steps:
      if st.state == bssRunning: current = k
    if current >= 0:
      let st = steps[current]
      let where =
        if st.total > 0 and st.number > 0:
          "step " & $st.number & " of " & $st.total & ": " & st.title
        else: st.title
      result.add BuildVerdictPart(text: where)
  else:
    let (errors, warnings) = s.problemCounts
    if errors > 0:
      result.add BuildVerdictPart(text: $errors &
        (if errors == 1: " error" else: " errors"), tone: bvtError)
    if warnings > 0:
      result.add BuildVerdictPart(text: warningsRowTitle(warnings),
                                  tone: bvtWarning)
  if s.startMs > 0.0 and (s.status == bsRunning or s.endMs > 0.0):
    result.add BuildVerdictPart(text: formatPaneDuration(s.durationMs(nowMs)))
  if s.status == bsFailed:
    result.add BuildVerdictPart(text: "exit code " & $s.code)

proc buildProgress*(s: BuildSnapshot): float =
  ## How far a running build is, 0..1, from its `[n/m]` counter: the steps
  ## that ended over the steps announced. -1 when it did not say.
  if s.status != bsRunning:
    return -1.0
  let steps = s.buildSteps
  if steps.len == 0 or steps[^1].total <= 0:
    return -1.0
  var done = 0
  for st in steps:
    if st.number > 0 and st.state notin {bssRunning, bssWaiting, bssSkipped}:
      inc done
  min(1.0, float(done) / float(steps[^1].total))

proc taskLabel*(s: BuildSnapshot): string =
  ## The task picker's words: the task the build ran, or "command".
  if s.task.len > 0: s.task else: BuildCommandTaskLabel

proc diagnosticParts*(line: BuildOutputLine): tuple[before, location,
                                                     message: string] =
  ## A located line split for the pane: the words before the location (if
  ## any), the location as the compiler wrote it ("lib/pricing.rb:42:17", the
  ## link), and the message with its "error:" / "warning:" word dropped — the
  ## row's icon says that. The whole line stays the row's tooltip.
  let t = line.text
  let at = (if line.locationPath.len > 0: t.find(line.locationPath) else: -1)
  if at < 0:
    return ("", line.locationPath & ":" & $line.locationLine, t.strip)
  var j = at + line.locationPath.len
  # `:line[:col]` or `(line[, col])`.
  if j < t.len and t[j] == ':':
    var k = j + 1
    while k < t.len and t[k] in Digits: inc k
    if k > j + 1:
      j = k
      if j < t.len and t[j] == ':':
        k = j + 1
        while k < t.len and t[k] in Digits: inc k
        if k > j + 1: j = k
  elif j < t.len and t[j] == '(':
    let close = t.find(')', j)
    if close > j: j = close + 1
  var msg = t[j .. ^1].strip(trailing = false, chars = {':', ' ', '\t'})
  for word in ["fatal error:", "error:", "warning:", "note:", "info:",
               "Error:", "Warning:", "Note:", "Info:"]:
    if msg.startsWith(word):
      msg = msg[word.len .. ^1].strip(trailing = false)
      break
  (t[0 ..< at].strip, t[at ..< j], msg.strip(leading = false))
