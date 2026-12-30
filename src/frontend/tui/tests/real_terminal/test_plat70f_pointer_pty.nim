## test_plat70f_pointer_pty.nim — the terminal's pointer shape on a real pty
## (Pointer-Affordances.md §5; PA-3 … PA-8), and a click on a hop row.
##
## THE ONE STAND-IN, AND WHY IT IS NOT A MOCK: `persona_peer`. No OSC 22-capable
## emulator runs in CI, so the pty's other end answers the binary's real query
## as kitty's pointer-shape specification says, or stays silent as foot, Ghostty
## and xterm do. The subject (the shipped `codetracer-tui`, its negotiation, its
## hit-test, its restore) is real, and every assertion reads the bytes it wrote.
## kitty's and xterm's answers are their CAPTURED personas (`app/tests/personas/`),
## less the pixel-mouse answers the peer's cell reports could not honour
## (`cellMouse`).
##
## THE SECOND STAND-IN: a `tmux` script on `PATH` for the report's remedy
## (PA-7). The binary asks tmux one `display -p` for its options; the script
## prints that one line with `allow-passthrough` off, then on, so the report's
## two answers to an unanswered wrapped query are both reached without a tmux
## server whose option the test would have to flip. What it stands in for is
## one line of tmux's output, whose format `terminal_probe.TmuxFormats` names;
## a real tmux answering `display -p` is `test_plat71_terminal_pty.nim`'s TA-14.

import std/[monotimes, os, posix, strutils, times, unicode, unittest]
import ../../../../common/assertion_tally

import term_assert
import nim_libvterm

import ../fixtures/fixture_provider
import ./lifecycle_support
import ./persona_peer

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 135
  ## 132 -> 135: the wrapped query is after the fence (+1); the remedy case
  ## reads the option tmux reports, off and on (+3 for the one it replaced).

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 200
  Rows = 50
  Osc = "\x1b]22;"
  St = "\x1b\\"
  LeaveAlt = "\x1b[?1049l"
  CtrlQ = "\x11"
  Reset = Osc & St
  Pop = Osc & "<" & St

var spawned = 0

proc freshDir(): string =
  inc spawned
  result = getTempDir() / ("plat70f-pty-" & $getCurrentProcessId() & "-" &
                           $spawned)
  removeDir(result)
  createDir(result)

proc calcTrace(): string =
  let resolved = resolveFixture("calc")
  doAssert resolved.outcome == foRecorded, resolved.detail
  resolved.tracePath

let trace = calcTrace()

type Peer = object
  persona: Persona
  term: string
  program: string
  tmux: string

proc cellMouse(p: Persona): Persona =
  ## A captured persona without its pixel-mouse answers (DECRQM 1016 and the
  ## cell size): kitty and xterm offer SGR-pixel reports (1016), the binary
  ## turns them on, and a real terminal then reports the pointer in PIXELS —
  ## but TermAssert's `sendMouseMove` writes CELL reports, which the binary
  ## would read as pixels near the top-left corner. Without the two answers
  ## the binary asks for cell reports, which is what the peer sends.
  result = p
  result.modes.del 1016
  result.verbatim.del "\x1b[16t"

proc kittyPeer(reply = "1,1,1,0,0,1,1,1,1,1"): Peer =
  ## The answer measured on kitty 0.47.0 and captured from kitty 0.44.0: no
  ## `col-resize` or `row-resize`, but their `ew-resize` and `ns-resize`.
  var p = cellMouse(kitty())
  p.pointerReply = reply
  Peer(persona: p, term: "xterm-kitty")

proc setOnly(name: string): Peer =
  case name
  of "ghostty":
    var p = silent()
    Peer(persona: p, term: "xterm-256color", program: "ghostty")
  of "foot":
    Peer(persona: silent(), term: "foot")
  else:
    var p = cellMouse(xterm())
    Peer(persona: p, term: "xterm-256color")

proc open(peer: Peer; extra: seq[string] = @[]): (TuiTestSession, string) =
  let state = freshDir()
  var builder = newTuiTest(tuiBinary(), @["--theme=dark"] & extra & @[trace])
    .width(Cols).height(Rows).transcript()
    .envRemove("TERM_PROGRAM", "NO_COLOR", "LC_ALL", "LC_CTYPE", "TMUX", "STY",
               "NERD_FONT", "NERDFONT", "COLORFGBG", "KITTY_WINDOW_ID",
               "GHOSTTY_RESOURCES_DIR", "SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT")
    .envSet("TERM", peer.term).envSet("LANG", "en_US.UTF-8")
    .envSet("COLORTERM", "truecolor")
    .envSet("XDG_STATE_HOME", state)
    .envSet("XDG_CONFIG_HOME", state / "config")
    .envSet("CODETRACER_HOME", state / "ct-home")
    .envSet("CODETRACER_TUI_LAYOUT_DIR", state / "layout")
  if peer.program.len > 0:
    builder = builder.envSet("TERM_PROGRAM", peer.program)
  if peer.tmux.len > 0:
    builder = builder.envSet("TMUX", peer.tmux)
  var sess = builder.spawn()
  discard sess.serve(peer.persona, timeoutMs = 5000)
  settleOnDebugger(sess, Cols, Rows)
  (sess, state)

proc close(sess: var TuiTestSession; state: string) =
  sess.terminate()
  sess.close()
  removeDir(state)

proc pointerBytes(sess: var TuiTestSession): seq[string] =
  ## Every OSC 22 the binary wrote since it started, the query included.
  discard sess.drainOutput(120)
  let bytes = sess.transcriptBytes()
  var at = 0
  while true:
    let start = bytes.find(Osc, at)
    if start < 0: break
    let stop = bytes.find(St, start)
    if stop < 0: break
    result.add bytes[start + Osc.len ..< stop]
    at = stop + St.len

proc shapesWritten(sess: var TuiTestSession): seq[string] =
  ## The shape names only: a push's name, a set's, without query, pop or reset.
  for b in sess.pointerBytes:
    if b.len == 0 or b[0] in {'?', '<'}: continue
    result.add b.strip(chars = {'>'}, trailing = false)

const StateCeilingMs = 60000
  ## How long a case waits for a STATE it asserts (an OSC 22 written, a tab
  ## drawn, the child gone). A ceiling, not a delay: each wait returns as soon
  ## as the state holds. 3 s and 15 s were too short at load 108-130
  ## (codetracer-pm issue 2026-11-20, "The plat47 capture and the plat70f
  ## PTY suite fail under load"): a case read the transcript before the
  ## binary had written to it, and failed on an empty capture.

proc move(sess: var TuiTestSession; row, col: int) =
  ## One report, and time for the answer to it: a loaded host paints late.
  ## Every caller moves onto an element whose shape differs from the last
  ## one written, so an OSC 22 is due.
  let before = sess.pointerBytes().len
  sess.sendMouseMove(row, col)
  let deadline = getMonoTime() + initDuration(milliseconds = StateCeilingMs)
  while sess.pointerBytes().len == before and getMonoTime() < deadline:
    sleep(30)

type ShapesHold = proc(shapes: seq[string]): bool

proc settlePointer(sess: var TuiTestSession; beyond = -1;
                   until: ShapesHold = nil) =
  ## Until the binary has STARTED answering and then stopped writing OSC 22:
  ## a loaded host answers a burst of reports late, so a fixed wait reads a
  ## prefix of what it will write. Started means more than `beyond` OSC 22s
  ## when the caller is waiting for new ones, and otherwise at least one
  ## shape written. Not "more than nothing": the query is an OSC 22 written
  ## at start-up, and settling on it alone read an empty list of shapes at
  ## load 118. A caller that knows which shapes its input must produce passes
  ## `until`, and the settle waits for them: a burst of 200 reports at load
  ## 114 was answered in pauses longer than a second, and a quiet second read
  ## only its first shape. Stopped means two quiet reads in a row.
  let deadline = getMonoTime() + initDuration(milliseconds = StateCeilingMs)
  var seen = -1
  var quiet = 0
  while getMonoTime() < deadline:
    discard sess.drainOutput(500)
    let now = sess.pointerBytes().len
    let started = (if until != nil: until(sess.shapesWritten())
                   elif beyond >= 0: now > beyond
                   else: sess.shapesWritten().len > 0)
    if started and now == seen:
      inc quiet
      if quiet >= 2:
        return
    else:
      quiet = 0
    seen = now

proc waitLast(sess: var TuiTestSession; wanted: proc(last: string): bool): bool =
  ## Until the last OSC 22 written satisfies `wanted`: a `:set` line is handled
  ## when the host gets to it, not when the test sent it.
  let deadline = getMonoTime() + initDuration(milliseconds = StateCeilingMs)
  while getMonoTime() < deadline:
    let bytes = sess.pointerBytes()
    if bytes.len > 0 and wanted(bytes[^1]):
      return true
    sleep(100)
  false

proc sweep(sess: var TuiTestSession; row: int; until: ShapesHold = nil) =
  for col in 0 ..< Cols:
    sess.sendMouseMove(row, col)
  sess.settlePointer(until = until)

proc screenText(sess: var TuiTestSession; row: int): string =
  for c in 0 ..< Cols:
    let cell = sess.cellAt(row, c)
    result.add(if int(cell.rune) == 0: " " else: $cell.rune)

proc findOnScreen(sess: var TuiTestSession; needle: string; first = 0): (int, int) =
  ## Where `needle` is drawn, waiting until it is: a loaded host paints the
  ## chrome late, and a move to (-1, …) points at nothing.
  let deadline = getMonoTime() + initDuration(milliseconds = StateCeilingMs)
  while true:
    discard sess.drainOutput(120)
    for r in first ..< Rows:
      let at = sess.screenText(r).find(needle)
      if at >= 0:
        return (r, sess.screenText(r)[0 ..< at].len)
    if getMonoTime() >= deadline:
      return (-1, -1)

suite "the kitty dialect (PA-3, PA-6)":
  test "the query, one push, sets after it, each only on change":
    var (sess, state) = open(kittyPeer())
    let written = sess.transcriptBytes()
    ck written.contains(PointerQuery)
    sess.sweep(Rows div 2, proc(s: seq[string]): bool =
      "text" in s and "ew-resize" in s)
    let all = sess.pointerBytes()
    # The query, then exactly one push: the first shape.
    var pushes = 0
    for b in all:
      if b.startsWith(">"): inc pushes
    ck pushes == 1
    let shapes = sess.shapesWritten()
    ck "text" in shapes
    ck "ew-resize" in shapes
    ck "col-resize" notin shapes
    # Each written shape differs from the one before it.
    var repeated = false
    for i in 1 ..< shapes.len:
      if shapes[i] == shapes[i - 1]: repeated = true
    ck not repeated
    sess.close(state)

  test "1000 motion reports over one element write at most one OSC 22":
    var (sess, state) = open(kittyPeer())
    sess.move(Rows div 2, 60)
    let before = sess.pointerBytes().len
    for i in 0 ..< 1000:
      sess.sendMouseMove(Rows div 2, 60)
    discard sess.drainOutput(400)
    ck sess.pointerBytes().len == before
    sess.close(state)

  test "a tab points, and a disabled control refuses":
    var (sess, state) = open(kittyPeer())
    let (tabRow, tabCol) = sess.findOnScreen(" Variables ")
    ck tabRow >= 0
    sess.move(tabRow, tabCol + 2)
    ck sess.shapesWritten()[^1] == "pointer"
    # A disabled transport control, at the top bar, while one is disabled.
    sess.sweep(0)
    ck "pointer" in sess.shapesWritten()
    sess.close(state)

  test "a tab drag grabs, and keeps its offered drop off the layout":
    var (sess, state) = open(kittyPeer())
    let (tabRow, tabCol) = sess.findOnScreen(" Variables ")
    ck tabRow >= 0
    sess.sendMousePress(tabRow, tabCol + 2)
    discard sess.drainOutput(120)
    sess.sendMouseMove(tabRow + 8, tabCol + 2, held = {mbLeft})
    sess.settlePointer()
    ck sess.shapesWritten()[^1] == "grabbing"
    # GoldenLayout's rule: a pointer off the layout is constrained onto it, and
    # a release there still drops, so this is not a refusal.
    sess.sendMouseMove(Rows - 1, tabCol + 2, held = {mbLeft})
    sess.settlePointer()
    checkpoint($sess.shapesWritten())
    ck sess.shapesWritten()[^1] == "grabbing"
    sess.send("\e")
    discard sess.drainOutput(300)
    sess.close(state)

  test "a shape the terminal says it lacks is never written (PA-3)":
    # `grab` and `grabbing` answered `0`: the drag shows the fallback.
    var (sess, state) = open(kittyPeer("1,1,1,0,0,0,0,1,1,1"))
    let (tabRow, tabCol) = sess.findOnScreen(" Variables ")
    sess.sendMousePress(tabRow, tabCol + 2)
    discard sess.drainOutput(120)
    sess.sendMouseMove(tabRow + 8, tabCol + 2, held = {mbLeft})
    sess.settlePointer()
    let shapes = sess.shapesWritten()
    ck "grab" notin shapes
    ck "grabbing" notin shapes
    ck shapes[^1] == "pointer"
    sess.send("\e")
    discard sess.drainOutput(300)
    sess.close(state)

  test "focus-out pops, focus-in pushes the last shape again":
    var (sess, state) = open(kittyPeer())
    sess.move(Rows div 2, 60)
    let shown = sess.shapesWritten()[^1]
    # Each answer is waited for (the focus report is handled when the host
    # gets to it); the check still names the shape the wait never saw.
    sess.send("\e[O")
    discard sess.waitLast(proc(last: string): bool = last == "<")
    ck sess.pointerBytes()[^1] == "<"
    sess.send("\e[I")
    discard sess.waitLast(proc(last: string): bool = last == ">" & shown)
    ck sess.pointerBytes()[^1] == ">" & shown
    sess.close(state)

proc exitPaths(): seq[(string, cint)] =
  @[("SIGTERM", SIGTERM), ("SIGHUP", SIGHUP), ("SIGINT", SIGINT),
    ("SIGQUIT", SIGQUIT), ("SIGSEGV", SIGSEGV), ("SIGABRT", SIGABRT)]

proc endedBy(sess: var TuiTestSession; path: string; sig: cint) =
  if path == "quit":
    sess.send(CtrlQ)
  else:
    sess.sendSignal(sig)
  discard sess.waitExit(initDuration(milliseconds = StateCeilingMs))
  # Everything the child wrote before it exited: drained until a read
  # brings nothing more.
  while sess.drainOutput(200) > 0:
    discard

suite "the restore (PA-4, PA-8)":
  test "kitty: the pop is the last OSC 22, before the alternate screen is left":
    for (path, sig) in @[("quit", cint(0))] & exitPaths():
      checkpoint(path)
      var (sess, state) = open(kittyPeer())
      sess.move(Rows div 2, 60)
      sess.endedBy(path, sig)
      let bytes = sess.transcriptBytes()
      ck sess.pointerBytes()[^1] == "<"
      ck bytes.rfind(Pop) < bytes.rfind(LeaveAlt)
      sess.close(state)

  for (path, sig) in @[("quit", cint(0))] & exitPaths():
    test "set-only: the reset follows the last shape on " & path:
      for name in ["ghostty", "foot", "xterm"]:
        checkpoint(name & " " & path)
        var (sess, state) = open(setOnly(name))
        # Over a tab: never the same name as the reset.
        let (tabRow, tabCol) = sess.findOnScreen(" Variables ")
        sess.move(tabRow, tabCol + 2)
        ck sess.shapesWritten().len > 0
        sess.endedBy(path, sig)
        let bytes = sess.transcriptBytes()
        let reset = case name
                    of "xterm": Osc & "xterm" & St
                    of "ghostty": Osc & "text" & St
                    else: Reset
        ck bytes.rfind(reset) >= 0
        ck bytes.rfind(reset) < bytes.rfind(LeaveAlt)
        # Nothing after the reset but the alternate screen's end.
        ck bytes.find(Osc, bytes.rfind(reset) + reset.len) < 0
        sess.close(state)

  test "xterm's shapes are its own names":
    var (sess, state) = open(setOnly("xterm"))
    sess.sweep(Rows div 2, proc(s: seq[string]): bool = "xterm" in s)
    let shapes = sess.shapesWritten()
    ck "xterm" in shapes
    ck "text" notin shapes
    sess.close(state)

  test "a stop gives the pointer back, and the continue takes it again":
    for peer in [kittyPeer(), setOnly("ghostty")]:
      var (sess, state) = open(peer)
      let (tabRow, tabCol) = sess.findOnScreen(" Variables ")
      sess.move(tabRow, tabCol + 2)
      let shown = sess.shapesWritten()[^1]
      let pushing = peer.persona.pointerReply.len > 0
      let mark = sess.pointerBytes().len
      # The pty's session is the binary's own, so the kernel discards the stop
      # (an orphaned group) and the continue follows at once.
      sess.sendSignal(SIGTSTP)
      # Both answers are due (the give-back and the take-again), so the
      # settle waits for two.
      sess.settlePointer(beyond = mark + 1)
      let after = sess.pointerBytes()[mark .. ^1]
      checkpoint($after)
      ck after == (if pushing: @["<", ">" & shown] else: @["text", shown])
      sess.close(state)

suite "off (PA-5, §5.6)":
  test "a silent peer with TERM=vt220 is never sent OSC 22":
    var (sess, state) = open(Peer(persona: silent(), term: "vt220"))
    sess.sweep(Rows div 2)
    ck not sess.transcriptBytes().contains(Osc)
    sess.close(state)

  test "--pointer-shapes=off asks nothing and writes nothing":
    var (sess, state) = open(kittyPeer(), @["--pointer-shapes=off"])
    sess.sweep(Rows div 2)
    ck not sess.transcriptBytes().contains(Osc)
    sess.close(state)

  test "--pointer-shapes=on writes on a terminal nobody identified":
    var (sess, state) = open(Peer(persona: silent(), term: "xterm-256color"),
                             @["--pointer-shapes=on"])
    sess.move(Rows div 2, 60)
    ck sess.shapesWritten().len > 0
    sess.close(state)

suite "the setting (§5.6)":
  test ":set pointer-shapes off gives the pointer back; on takes it again":
    var (sess, state) = open(kittyPeer())
    let (tabRow, tabCol) = sess.findOnScreen(" Variables ")
    sess.move(tabRow, tabCol + 2)
    ck sess.pointerBytes()[^1].startsWith(">")
    sess.send(":set pointer-shapes off\r")
    ck sess.waitLast(proc(last: string): bool = last == "<")
    sess.settlePointer()
    let written = sess.pointerBytes().len
    sess.sweep(Rows div 2)
    ck sess.pointerBytes().len == written
    sess.send(":set pointer-shapes on\r")
    ck sess.waitLast(proc(last: string): bool = last.startsWith(">"))
    sess.close(state)

suite "tmux (PA-7)":
  test "a silent wrapped query: nothing sent, and the remedy reported":
    # tmux answers the round (the fence included); the outer terminal says
    # nothing to the wrapped query.
    var outer = cellMouse(kitty())
    outer.pointerReply = ""
    var (sess, state) = open(Peer(persona: outer, term: "tmux-256color",
                                  tmux: "/tmp/none,1,0"))
    sess.sweep(Rows div 2)
    let bytes = sess.transcriptBytes()
    # The wrapped query alone, every ESC inside doubled, and AFTER the fence
    # (tmux drops a passthrough read with the alternate-screen switch).
    ck bytes.contains("\x1bPtmux;\x1b\x1b]22;?default")
    ck bytes.count("\x1bPtmux;\x1b\x1b]22;") == 1
    ck bytes.find("\x1bPtmux;\x1b\x1b]22;?default") > bytes.find("\x1b[c")
    sess.close(state)

  test "the remedy names allow-passthrough only when tmux reports it off":
    # The wrapped query unanswered in both runs; what differs is the option
    # tmux reports (the `tmux` stand-in on PATH, see the header).
    proc reportWith(passthrough: string): string =
      let dir = getTempDir() / ("ct-plat70f-tmux-" & passthrough & "-" &
                                $getCurrentProcessId())
      createDir(dir)
      let stub = dir / "tmux"
      writeFile(stub, "#!/bin/sh\nprintf '\\t\\t\\t\\t3.6a\\t" &
                passthrough & "\\ton\\toff\\ton\\ton\\n'\n")
      discard chmod(stub.cstring, 0o755)
      var report = newTuiTest(tuiBinary(), @["--capabilities"])
        .width(Cols).height(Rows).transcript()
        .envRemove("KITTY_WINDOW_ID", "TERM_PROGRAM", "SSH_CONNECTION",
                   "SSH_TTY")
        .envSet("TMUX", "/tmp/none,1,0").envSet("TERM", "tmux-256color")
        .envSet("CT_TUI_PROBE_TIMEOUT_MS", "200")
        .envSet("PATH", dir & ":" & getEnv("PATH"))
        .spawn()
      discard report.waitExit(initDuration(seconds = 20))
      discard report.drainOutput(100)
      result = report.transcriptBytes()
      report.close()
      removeDir(dir)
    let off = reportWith("off")
    checkpoint(off)
    ck off.contains("allow-passthrough on` in tmux")
    let on = reportWith("on")
    checkpoint(on)
    ck not on.contains("allow-passthrough")
    ck on.contains("no answer through tmux")

  test "an answered wrapped query: every sequence wrapped":
    var outer = cellMouse(kitty())
    outer.pointerReply = "1,1,1,1,1,1,1,1,0,0"
    var (sess, state) = open(Peer(persona: outer, term: "tmux-256color",
                                  tmux: "/tmp/none,1,0"))
    sess.move(Rows div 2, 60)
    let bytes = sess.transcriptBytes()
    checkpoint("wrapped query at " & $bytes.find("\x1bPtmux;\x1b\x1b]22;?") &
               ", fence query at " & $bytes.find("\x1b[c") &
               ", OSC 22 written: " & $bytes.count("]22;"))
    ck bytes.contains("\x1bPtmux;\x1b\x1b]22;>")
    ck bytes.replace("\x1b\x1b]22;", "").count(Osc) == 0
    sess.close(state)

whenEveryTestRan "assertion count":
  check countedAssertions == ExpectedAssertions
