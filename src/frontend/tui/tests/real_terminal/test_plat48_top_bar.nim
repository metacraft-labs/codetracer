## test_plat48_top_bar.nim — PLAT-48, Tier 2. **The desktop's top bar and
## footer on a real terminal**: the shipped `codetracer-tui` on the `calc`
## recording in a real PTY (TermAssert + libvterm), a real `replay-server`
## behind it, driven by the bytes a terminal sends — keys, and SGR-1006 mouse
## reports.
##
##   * MENU — under the Vim base, whose navigation table keeps `F12` for it
##     (the CUA base's terminal key is `` Alt+` ``, `test_plat68b_pty`):
##     `F12` opens it and so does a click on a folder title; the keys walk into
##     the Debug folder; every stepping item's shortcut, read back from the
##     dropdown's cells, is the ACTIVE keymap's first binding for it; a
##     `keybindings.json` row rebinds Step Over (`:keys reload`) and the
##     dropdown shows the new chord; choosing Step Over moves the debugger
##     (the header's tick changes).
##   * OMNIBAR — `Ctrl+p`, `#42`, `Enter`: the debugger is at tick 42; a
##     `:sym` query lists the recording's functions.
##   * DEBUGGER CONTROLS — for `unicode`, `nerd` and `text` (at three
##     widths) the row's cells are the mode's glyphs (text: exactly a priority
##     prefix); a click on each control performs it on the recording (the
##     tick moves the way the control says); with the terminal answering the
##     kitty graphics query `OK` the controls are the DESKTOP'S MARKS — the
##     transcript carries each mark's pixels, byte-equal to the desktop's SVG
##     path data rasterised, placed on the control's cells.
##   * AUTO-HIDE — the footer strip's four labels; a click reveals the pane's
##     OWN rows over the body and changes nothing outside it; `Esc` restores
##     every cell; a left-docked pane's label reads down one character per
##     row; `:pin` / `:unpin` survive a restart through the saved layout.
##
## No mocks: the real binary, a real recording, a real engine, a real pty.

import std/[base64, monotimes, options, os, sets, strutils, times, unicode,
            unittest]
import ../../../../common/assertion_tally

import term_assert

import ../fixtures/fixture_provider
import ./lifecycle_support
import ../../host/control_icons
import ../../../../common/terminal_graphics/[raster, path_raster]
import ../../../viewmodel/viewmodels/transport_icons
import ./screen_tick

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count. (PLAT-49 part B: +9 — the footer
# case checks every row the docked-open pane changed, and a docked band is
# taller than the overlay the click used to open. PLAT-50: -1 — with no
# divider row between stacked panes the docked band changes one row fewer.)
const ExpectedAssertions = 90
  ## 2026-12-05: 88 -> 90, the held-frame case (two assertions).
  ## 2026-10-27: 117 -> 87, measured. The footer case checks the docked band
  ## for fill glyphs in ONE assertion now, so the count no longer moves with
  ## the band's height (it had moved with it four times, below), and it
  ## compares screens once they have settled, which changes fewer rows.
  ## PLAT-70 Part A: 116 -> 117, measured. `calc`'s widest line overflows the
  ## editor, so its horizontal bar is drawn in the editor's last row; the
  ## docked band moves that row up, one more changed row for the sweep.
  ## PLAT-51: 109 -> 116, measured. Revealing the docked BUILD pane changes
  ## seven more rows than it did: the list panes' scrollbar scrubbers above it
  ## are redrawn for their shorter tracks, and the "no fill glyph" sweep
  ## visits every changed row.

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  F12 = "\x1b[24~"
  CtrlP = "\x10"
  CtrlO = "\x0f"
  Enter = "\r"
  Esc = "\x1b"
  Down = "\x1b[B"
  Right = "\x1b[C"
  KittyOk = "\x1b_Gi=31;OK\x1b\\"

type Snapshot = seq[seq[Cell]]

proc colorKey(c: Color): string =
  case c.kind
  of ckDefault: "default"
  of ckIndexed: "idx" & $c.idx
  of ckRgb: $c.r & "," & $c.g & "," & $c.b

proc stateDir(name: string): string =
  result = getTempDir() / ("plat48-pty-" & $getCurrentProcessId() & "-" & name)
  createDir(result)

proc open(cols, rows: int; state: string; extra: seq[(string, string)] = @[];
          args: seq[string] = @[]): TuiTestSession =
  let resolved = resolveFixture("calc")
  doAssert resolved.outcome == foRecorded
  var b = newTuiTest(tuiBinary(), args & @[resolved.tracePath])
    .width(cols).height(rows).transcript()
    .envRemove("TERM_PROGRAM", "NO_COLOR", "LC_ALL", "LC_CTYPE", "TMUX", "STY",
               "NERD_FONT", "NERDFONT")
    .envSet("TERM", "xterm-256color").envSet("LANG", "en_US.UTF-8")
    .envSet("COLORTERM", "truecolor")
    .envSet("XDG_STATE_HOME", state)
    .envSet("CODETRACER_HOME", state / "ct-home")
    .envSet("CODETRACER_TUI_LAYOUT_DIR", state / "layout")
  for (k, v) in extra:
    b = b.envSet(k, v)
  result = b.spawn()
  settleOnDebugger(result, cols, rows)

proc rowOf(sess: var TuiTestSession; cols, row: int): string =
  discard sess.drainOutput(40)
  sess.regionText(row, 0, cols, 1).split('\n')[0]

proc waitRow(sess: var TuiTestSession; cols, row: int; needle: string;
             timeoutMs = 30000): string =
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while getMonoTime() < deadline:
    result = sess.rowOf(cols, row)
    if result.contains(needle):
      return
  raise newException(AssertionFailedError,
    "row " & $row & " never showed '" & needle & "': " & result)

proc tickOf(line: string): int =
  ## The debugger's tick in the status row's location (`…:<line>#<ticks>`,
  ## `screen_tick`).
  locationTick(line)

proc waitTick(sess: var TuiTestSession; cols: int; want: proc(t: int): bool;
              timeoutMs = 240000; rows = 50): int =
  ## Generous: a step is a round trip through `replay-server`, and on a host
  ## at load 150 one step was measured taking tens of seconds.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while getMonoTime() < deadline:
    result = tickOf(sess.rowOf(cols, rows - 1))
    if want(result):
      return
  raise newException(AssertionFailedError,
    "the location's tick never satisfied the wait: " &
    sess.statusRowText(cols, rows))

proc snap(sess: var TuiTestSession; cols, rows: int): Snapshot =
  discard sess.drainOutput(60)
  for r in 0 ..< rows:
    var row: seq[Cell] = @[]
    for c in 0 ..< cols:
      row.add sess.cellAt(r, c)
    result.add row

proc settled(sess: var TuiTestSession; cols, rows: int;
             timeoutMs = 15000): Snapshot =
  ## The screen once it has stopped changing for longer than a scrollbar's
  ## hold (`scrollbar_interaction.FadeAfterMs`, 1200 ms) plus its fade: a
  ## bar shown by a change fades out on its own, so a snapshot taken before
  ## that is a transient frame, not the arrangement.
  const QuietMs = 2500
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  result = sess.snap(cols, rows)
  var since = getMonoTime()
  while getMonoTime() < deadline and
        getMonoTime() - since < initDuration(milliseconds = QuietMs):
    sleep(250)
    let next = sess.snap(cols, rows)
    if next != result:
      result = next
      since = getMonoTime()

proc text(s: Snapshot; r: int): string =
  for c in s[r]:
    result.add(if int(c.rune) == 0: " " else: $c.rune)

proc cellFind(line, needle: string; start = 0): int =
  let at = line.find(needle, start)
  if at < 0: -1 else: line[0 ..< at].runeLen

proc escUntil(sess: var TuiTestSession; cols, row: int; gone: string;
               timeoutMs = 30000) =
  ## One `Esc` KEY, then wait until row `row` no longer shows `gone` — the
  ## menu level that Esc closes. Waiting for the close before the next key is
  ## what keeps two Escs two keys. Until 2026-11-05 this was a fixed 200 ms
  ## pause, and a binary busy past it read both ESC bytes in one burst. The
  ## framer delivers `ESC ESC` as one `Esc` (`host/terminal_driver`), so the
  ## first level stayed open and the rest of the case went through the wrong
  ## menu. Past the deadline the case goes on, and its next check fails on
  ## what is drawn.
  sess.send(Esc)
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while sess.rowOf(cols, row).contains(gone) and getMonoTime() < deadline:
    sleep(25)

proc click(sess: var TuiTestSession; row, col: int) =
  sess.send("\x1b[<0;" & $(col + 1) & ";" & $(row + 1) & "M")
  sess.send("\x1b[<0;" & $(col + 1) & ";" & $(row + 1) & "m")

proc typeLine(sess: var TuiTestSession; line: string) =
  sess.send(":")
  sess.send(line)
  sess.send(Enter)

proc quit(sess: var TuiTestSession; vim = false) =
  ## `Ctrl+Q` is the CUA base's quit; the Vim base's is `q`.
  sess.send(if vim: "q" else: "\x11")
  discard sess.waitExit(initDuration(seconds = 10))
  sess.terminate()
  sess.close()

suite "PLAT-48 on a real terminal: the menu":

  test "open by key and by click, walk into Debug, shortcuts are the keymap's, rebind, choose":
    const Cols = 200
    const Rows = 50
    let state = stateDir("menu")
    let keybindings = state / "keybindings.json"
    var sess = open(Cols, Rows, state, args = @["--keymap=vim"],
                    extra = @[("CODETRACER_KEYBINDINGS", keybindings)])
    let top = sess.rowOf(Cols, 0)
    # PLAT-49: one root button; the first level drops below it. PLAT-50: the
    # button is bounded by edge lines, as the desktop's `#menu-root` border.
    ck top.startsWith("▕≡▏")
    # BY KEY: F12, then Down through the first level to Debug, Right into it.
    sess.send(F12)
    # Row 1 already says "Files" (the Files stack's strip, PLAT-49): wait for
    # the dropdown's second item, which nothing else on that row spells.
    # PLAT-50: the dropdown is framed, its items one row down (row 1 is its
    # top edge).
    discard sess.waitRow(Cols, 3, " Edit ")
    var debugRow = -1
    for r in 1 ..< 12:
      if sess.rowOf(Cols, r).cellFind(" Debug ") in 0 .. 3: debugRow = r
    ck debugRow > 0
    for _ in 0 ..< 5:
      sess.send(Down)
    sess.send(Right)
    discard sess.waitRow(Cols, debugRow, "Continue")
    # The router's chord for each (`chordFor`), spelled as the base's data
    # spells it — §4.2's two-key sequences are `r c` / `r f`.
    let expected = [("Continue", "c"), ("Step Over", "n"), ("Step In", "s"),
                    ("Step Out", "f"), ("Reverse Continue", "r c"),
                    ("Reverse Step Over", "p"), ("Reverse Step In", "b"),
                    ("Reverse Step Out", "r f")]
    var s = sess.snap(Cols, Rows)
    for (label, chord) in expected:
      var found = false
      for r in 1 ..< 24:
        let line = s.text(r)
        let at = line.cellFind(" " & label & " ")
        if at >= 0 and line.runeSubStr(at + 1).strip.startsWith(label):
          let rest = line.runeSubStr(at + 1 + label.runeLen).strip
          if rest == chord or rest.startsWith(chord & " "):
            found = true
      ck found
    sess.escUntil(Cols, debugRow, "Continue")   # the Debug cascade
    sess.escUntil(Cols, 3, " Edit ")            # the first level
    # BY CLICK: the root button, then the Debug folder.
    sess.click(0, 1)
    discard sess.waitRow(Cols, debugRow, "Debug")
    sess.click(debugRow, 2)
    discard sess.waitRow(Cols, debugRow + 1, "Step Over")
    sess.escUntil(Cols, debugRow, "Continue")
    sess.escUntil(Cols, 3, " Edit ")
    # REBIND: Step Over becomes Ctrl+N (its other chords removed) in the
    # user's `keybindings.json`, re-read on `:keys reload`; the dropdown says so.
    writeFile(keybindings, """[
  { "key": "n", "command": "-debugger.step-over" },
  { "key": "f10", "command": "-debugger.step-over" },
  { "key": "ctrl+n", "command": "debugger.step-over" }
]""")
    sess.typeLine("keys reload")
    discard sess.waitRow(Cols, Rows - 1, "keybindings")
    sess.click(0, 1)
    discard sess.waitRow(Cols, debugRow, "Debug")
    sess.click(debugRow, 2)
    let row2 = sess.waitRow(Cols, debugRow + 1, "Step Over")
    ck row2.contains("Ctrl+N")
    # CHOOSE Step Over: the debugger moves.
    let before = tickOf(sess.rowOf(Cols, Rows - 1))
    sess.send(Down)
    sess.send(Enter)
    let after = sess.waitTick(Cols, proc(t: int): bool = t > before)
    ck after > before
    sess.quit(vim = true)

suite "PLAT-48 on a real terminal: the omnibar":

  test "Ctrl+p, a tick, Enter: the debugger is there; a :sym query lists functions":
    const Cols = 200
    const Rows = 50
    var sess = open(Cols, Rows, stateDir("omnibar"))
    sess.send(CtrlP)
    sess.send("#42")
    # PLAT-50: the results are framed; the first is on row 2.
    discard sess.waitRow(Cols, 2, "Go to tick 42")
    sess.send(Enter)
    let t = sess.waitTick(Cols, proc(t: int): bool = t == 42)
    ck t == 42
    sess.send(CtrlP)
    sess.send(":sym apply")
    let r1 = sess.waitRow(Cols, 2, "apply_op")
    ck r1.contains("apply_op")
    sess.send(Enter)
    let moved = sess.waitTick(Cols, proc(t: int): bool = t != 42)
    ck moved != 42
    sess.quit()

suite "PLAT-48 on a real terminal: the debugger controls":

  test "unicode and nerd: the row's cells are the mode's glyphs":
    const Cols = 200
    const Rows = 50
    for mode in [imUnicode, imNerd]:
      var sess = open(Cols, Rows, stateDir("glyphs-" & $mode))
      sess.typeLine("icons " & $mode)
      discard sess.waitRow(Cols, Rows - 1, "icons " & $mode)
      let top = sess.rowOf(Cols, 0)
      for c in TransportControls:
        ck top.contains(" " & c.glyphFor(mode) & " ")
      sess.quit()

  test "text: exactly a priority prefix at 80, 120 and 200 columns":
    for cols in [80, 120, 200]:
      var sess = open(cols, 40, stateDir("text-" & $cols))
      sess.typeLine("icons text")
      # Synchronised on the TOP ROW taking the first priority control's
      # text: since PLAT-49 part B the footer's labels share the status row,
      # and at 80 columns they leave the command's note too little room to
      # be read back whole.
      let first = TransportControls[controlIndex(TextPriority[0])].text
      discard sess.waitRow(cols, 0, " " & first & " ")
      let top = sess.rowOf(cols, 0)
      var shown: HashSet[string]
      shown.init()
      for c in TransportControls:
        if top.contains(" " & c.text & " "):
          shown.incl c.id
      var k = 0
      while k < TextPriority.len and TextPriority[k] in shown:
        inc k
      ck k == shown.len          # a PREFIX of the priority order
      if cols == 200: ck shown.len == TransportControls.len
      if cols == 80: ck shown.len < TransportControls.len
      sess.quit()

  test "a click on each control performs it on the recording":
    const Cols = 200
    const Rows = 50
    var sess = open(Cols, Rows, stateDir("click"))
    proc col(sess: var TuiTestSession; glyph: string): int =
      sess.rowOf(Cols, 0).cellFind(" " & glyph & " ") + 1
    var t = tickOf(sess.rowOf(Cols, Rows - 1))
    # An order in which every control has somewhere to go: forward and back
    # inside the program first, then to the entry, the end, and back. Two
    # `next`s first, so the reverse steps start inside a call and not on the
    # entry line (from which reverse-next has only the start to go to).
    let order = [("next", 1), ("next", 1), ("step-in", 1), ("next", 1),
                 ("reverse-next", -1),
                 ("reverse-step-in", -1), ("step-out", 1),
                 ("reverse-step-out", -1), ("run-to-entry", 0),
                 ("continue", 1), ("reverse-continue", -1)]
    for (id, dir) in order:
      let before = t
      sess.click(0, sess.col(TransportControls[controlIndex(id)].unicode))
      t = sess.waitTick(Cols, proc(x: int): bool =
        (dir > 0 and x > before) or (dir < 0 and x < before) or
        (dir == 0 and x <= 1))
      checkpoint(id & ": " & $before & " -> " & $t)
      if dir > 0: ck t > before
      elif dir < 0: ck t < before
      else: ck t <= 1
    sess.quit()

  test "graphics: on a terminal that answers the kitty query, the controls are the desktop's marks":
    const Cols = 200
    const Rows = 50
    var sess = open(Cols, Rows, stateDir("graphics"))
    # THE TERMINAL'S ANSWER to the graphics query the binary sent after its
    # first frame (libvterm draws no pictures; the reply is what a kitty
    # graphics terminal writes back).
    sess.send(KittyOk)
    let deadline = getMonoTime() + initDuration(seconds = 20)
    var bytes = ""
    while getMonoTime() < deadline:
      discard sess.drainOutput(60)
      bytes = sess.transcriptBytes()
      if bytes.contains("\x1b_Ga=p,i=48"):
        break
    ck sess.transcriptDroppedBytes() == 0
    ck bytes.contains("\x1b_Gi=31,s=1,v=1,a=q")       # the query was asked
    var placed = 0
    for i in 0 ..< TransportControls.len:
      for ink in IconInk:
        let id = iconImageId(ink, i)
        let head = "\x1b_Ga=t,f=32,s=32,v=32,i=" & $id & ",q=2,m="
        let at = bytes.find(head)
        if at < 0:
          continue
        var b64 = ""
        var p = at
        while true:
          let semi = bytes.find(';', p)
          let stop = bytes.find("\x1b\\", semi)
          b64.add bytes[semi + 1 ..< stop]
          let more = bytes[p ..< semi].contains("m=1")
          p = stop + 2
          if not more: break
        let decoded = decode(b64)
        # The ink is the one the binary drew in; the SHAPE is the desktop's
        # mark: every pixel's coverage (alpha) equals the rasterised mark's.
        let expected = markImage(TransportControls[i].id, rgb(0, 0, 0))
        var sameAlpha = decoded.len == expected.pixels.len
        if sameAlpha:
          for k in countup(3, decoded.len - 1, 4):
            if byte(decoded[k]) != expected.pixels[k]:
              sameAlpha = false
        ck sameAlpha
        let place = "\x1b_Ga=p,i=" & $id & ",p=1,c=2,r=1,C=1,q=2"
        if bytes.contains(place):
          inc placed
    ck placed == TransportControls.len
    # The control cells themselves are blank: the picture is over them.
    let top = sess.rowOf(Cols, 0)
    for c in TransportControls:
      ck not top.contains(" " & c.unicode & " ")
    sess.quit()

suite "PLAT-48 on a real terminal: auto-hide panels":

  test "the footer labels on the status row; a click docks the pane's own rows; a second restores every cell":
    # PLAT-49 part B (the user's direction): the labels are IN the status
    # row, and a click DOCKS the pane into the arrangement — no overlay, no
    # message — where a second click on its label closes it again.
    const Cols = 200
    const Rows = 50
    # THE SCROLLBARS DO NOT FADE in this case (`--scrollbar-fade=off`), so
    # every pane's bar is drawn in every frame and the comparison below holds
    # the tracks to the same rule as every other cell. With the default fade
    # a bar's look is a function of TIME as well as of the arrangement: it is
    # shown when a pane's view moves (docking and closing move the editor's)
    # and fades 1.2 s later, and `settled` cannot tell a bar at rest from a
    # loop that has not ticked for a while. On a loaded host (50–140) that
    # made this case red 3 runs in 5 — a track at rest in one snapshot and
    # still shown, or half-faded, in the other (codetracer-pm issue
    # 2026-10-26, "tui scrollbar tracks not restored after a docked footer
    # pane closes"). The fade itself is covered by the scrollbar suites.
    var sess = open(Cols, Rows, stateDir("reveal"),
                    args = @["--scrollbar-fade=off"])
    # Compared cell for cell with the screen after the second click, so both
    # are taken once the screen has settled.
    let s0 = sess.settled(Cols, Rows)
    # The bars are there to compare: the editor's at its right edge.
    var tracks = 0
    for r in 2 ..< Rows - 2:
      if $s0[r][111].rune in ["▕", "▐", "┃", "█", "|", "#"] or
         $s0[r][199].rune in ["▕", "▐", "┃", "█", "|", "#"]:
        inc tracks
    ck tracks > 0
    let strip = s0.text(Rows - 1)
    for t in ["BUILD", "PROBLEMS", "FIND IN FILES", "REQUESTS"]:
      ck strip.contains(" " & t & " ")
    sess.click(Rows - 1, strip.cellFind(" BUILD ") + 1)
    let deadline = getMonoTime() + initDuration(seconds = 10)
    var s1 = sess.snap(Cols, Rows)
    while getMonoTime() < deadline and s1.text(Rows - 2) == s0.text(Rows - 2):
      sleep(100)
      s1 = sess.snap(Cols, Rows)
    # The docked frame once it has stopped changing — the first change to
    # the row above the status row can be a frame still being drawn.
    s1 = sess.settled(Cols, Rows)
    # The docked band: the rows that changed at the bottom of the body.
    var changed: seq[int] = @[]
    for r in 1 ..< Rows - 1:
      if s1.text(r) != s0.text(r):
        changed.add r
    ck changed.len > 0
    # ITS OWN ROWS: the build pane's tab and verdict, no fill glyph.
    var band = -1
    for r in changed:
      if s1.text(r).startsWith(" BUILD "): band = r
    ck band > 0
    # PLAT-56: the idle pane's header row carries the controls, the row
    # beneath it the desktop's empty state.
    ck s1.text(band + 1).contains("Run Stop Clear Follow") or
       s1.text(band + 2).contains("No build has run.")
    # One check over the band, so the assertion count does not depend on
    # how many rows the band happens to take.
    var filled: seq[int] = @[]
    for r in changed:
      if s1.text(r).contains("▒"): filled.add r
    ck filled.len == 0
    # Contiguous to the status row: docked against the bottom edge.
    ck changed[^1] == Rows - 2
    ck not sess.rowOf(Cols, Rows - 1).contains("revealing")
    sess.click(Rows - 1, strip.cellFind(" BUILD ") + 1)
    let deadline2 = getMonoTime() + initDuration(seconds = 10)
    var s2 = sess.snap(Cols, Rows)
    while getMonoTime() < deadline2 and s2.text(Rows - 2) != s0.text(Rows - 2):
      sleep(100)
      s2 = sess.snap(Cols, Rows)
    s2 = sess.settled(Cols, Rows)
    var same = true
    for r in 0 ..< Rows - 1:
      for c in 0 ..< Cols:
        if s2[r][c].rune != s0[r][c].rune or
           colorKey(s2[r][c].fg) != colorKey(s0[r][c].fg) or
           colorKey(s2[r][c].bg) != colorKey(s0[r][c].bg):
          same = false
    ck same
    sess.quit()

  test "a left-docked pane's label reads down, one character per row":
    const Cols = 200
    const Rows = 50
    var sess = open(Cols, Rows, stateDir("left"))
    sess.typeLine("focus left")
    sess.typeLine("dock left")
    discard sess.waitRow(Cols, Rows - 1, "applied")
    let s = sess.snap(Cols, Rows)
    var column = ""
    for r in 1 ..< Rows - 2:
      column.add s[r][0].rune
    # `:focus left` from the editor is the Files stack.
    ck column.startsWith("Files")
    sess.quit()

  test "pin and unpin survive a restart through the saved layout":
    const Cols = 200
    const Rows = 50
    let state = stateDir("pin")
    var sess = open(Cols, Rows, state)
    sess.typeLine("focus left")
    sess.typeLine("pin")
    discard sess.waitRow(Cols, Rows - 1, "applied")
    let strip = sess.rowOf(Cols, Rows - 1)
    ck strip.contains(" Files ") or strip.contains(" FILES ")
    sess.quit()
    var again = open(Cols, Rows, state)
    let strip2 = again.rowOf(Cols, Rows - 1)
    ck strip2.contains(" Files ") or strip2.contains(" FILES ")
    again.typeLine("unpin fileTree")
    discard again.waitRow(Cols, Rows - 1, "applied")
    ck not again.rowOf(Cols, Rows - 1).contains(" Files ")
    again.quit()
    var third = open(Cols, Rows, state)
    ck not third.rowOf(Cols, Rows - 1).contains(" Files ")
    # Placed again: its title row (a bare pane's title is upper-cased) or
    # its tab.
    let body = third.rowOf(Cols, 1) & third.rowOf(Cols, 2)
    ck body.contains("FILES") or body.contains("Files")
    third.quit()

suite "PLAT-48 pty: assertion count":
  test "a press whose release draws nothing is drawn: its held frame is owed":
    ## PLAT-48: A HELD FRAME IS OWED, NOT DROPPED (`main.nim`'s frame loop).
    ## The press of `≡` opens the menu; its release, read in the SAME burst,
    ## is the bar's own (`topBarPressConsumed`) and asks for no frame. The
    ## press's frame was held because the release was already waiting
    ## (`holdFrame`), so the menu is drawn only because that frame is owed.
    ##
    ## The click case above no longer reaches this path: a debugger control
    ## starts a move, and the stop is drawn when the move lands
    ## (`landIfDone`), not by the press's frame (codetracer-pm issue
    ## 2026-12-02-plat48-tf1-survives-a-held-hover-frame-is-no-longer-noticed).
    ## Both halves go in ONE write here, so the release is pending when the
    ## press is handled, which a click sent as two writes leaves to timing.
    const Cols = 200
    const Rows = 50
    var sess = open(Cols, Rows, stateDir("held"))
    discard sess.settled(Cols, Rows)
    ck not sess.rowOf(Cols, 3).contains(" Edit ")
    sess.send("\x1b[<0;2;1M\x1b[<0;2;1m")
    let deadline = getMonoTime() + initDuration(milliseconds = 10000)
    var opened = false
    while getMonoTime() < deadline and not opened:
      opened = sess.rowOf(Cols, 3).contains(" Edit ")
      if not opened: sleep(50)
    checkpoint("row 3: " & sess.rowOf(Cols, 3))
    ck opened
    sess.quit()

whenEveryTestRan "every assertion ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
