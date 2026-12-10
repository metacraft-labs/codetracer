## CTF-P2b: the reader scrolls the terminal's session activity timeline, in
## the story host that mounts it (`tui/agent_harbor/ah_tui_stories.nim`),
## by the input a terminal sends: the wheel as SGR-1006 mouse reports and
## the page keys as their escape sequences.
##
## * **The page keys are the timeline's keymap rows**: `PageDown` and
##   `PageUp` resolve in its `sessionActivity` scope to
##   `session-activity.page-down` / `page-up`, and a page is the lines wholly
##   on screen less one, so the line at the edge stays in view.
## * **The wheel over the panel scrolls three lines a notch** (`WheelRows`);
##   over anything else it leaves the timeline alone.
## * **The viewmodel is told where the reader is**: a scroll stops the
##   following and reads at the new top line, and a scroll down that brings
##   the last line into view follows the end again.
## * **A scroll that cannot move the view changes nothing** (up from the
##   first line, down while following, up over a list that fits), so the
##   wheel over a short list never stops the following; a scroll down over a
##   list whose end is in view follows it.
## * **New lines never move what the reader reads**, and the
##   `N new · Jump to latest` chip they bring jumps back to the end.
## * **A scroll counts the rows the drawing gives the lines**: the running
##   strip's row, and the suggested-actions block under the list. A record
##   line of a decided suggestion is not the viewmodel's to read at; the
##   timeline's last line stands for it.
##
## The operations are named as a keymap row binds them, the names a user's
## keymap rebinds. No test doubles: the stories' own viewmodels, and for a
## session of the test's own the seam's `TimelineDataSource` over invented
## events, drawn by the real view onto the real canvas.

import std/[json, sequtils, unittest]

import isonim/core/owner
import nim_agents_isonim_viewmodels/agent_harbor/[data_source, session_events]

import ../agent_harbor/ah_tui_stories

const
  Session = "5ca1ab1e-0e12-4e00-8000-00000000e012"
  ActivitySurface = "agent-harbor-session-activity"
  SuggestedSurface = "agent-harbor-suggested-actions"
  PageDownKey = "\x1b[6~"
    ## `PageDown` as a terminal sends it (the VT220 editing keypad,
    ## https://invisible-island.net/xterm/ctlseqs/ctlseqs.html#h3-PC-Style-Function-Keys).
  PageUpKey = "\x1b[5~"
  PageDownName = "session-activity.page-down"
  PageUpName = "session-activity.page-up"

proc mount(surface, fixture: string; cols, rows: int): AhTuiMount =
  mountAgentHarborStoryTui(surface, fixture, cols, rows, frameTitle = "Agent Activity")

proc shown(m: AhTuiMount): seq[string] =
  ## The ids of the lines on screen, top to bottom.
  m.view.all("line").mapIt(it.attr("line"))

proc ids(m: AhTuiMount): seq[string] =
  ## The ids of the timeline's own lines, first to last (a decided
  ## suggestion's record lines are drawn after them, and are not among them).
  m.timeline.lines.mapIt(it.id)

proc indexOf(m: AhTuiMount; id: string): int =
  ## The line's place among the timeline's own lines; -1 for any other.
  m.ids.find(id)

proc wheelAt(m: AhTuiMount; row, col: int; down: bool): bool =
  ## One notch of the wheel at the 0-based cell (`row`, `col`), as an
  ## SGR-1006 report: button 64 a notch up, 65 down
  ## (https://invisible-island.net/xterm/ctlseqs/ctlseqs.html#h2-Mouse-Tracking).
  m.handleInput("\x1b[<" & (if down: "65" else: "64") & ";" & $(col + 1) & ";" &
                $(row + 1) & "M")

proc notch(m: AhTuiMount; down: bool): bool =
  ## One notch of the wheel over the middle of the timeline's panel.
  m.wheelAt(m.view.row + m.view.height div 2, m.view.col + m.view.width div 2, down)

proc stamp(seconds: int; body: JsonNode): JsonNode =
  result = body.copy
  result["timestamp"] = %(int64(seconds) * 1_000_000)

proc steps(n: int): seq[JsonNode] =
  ## A session of `n` turns, each the operator's step and the agent's reply.
  result = @[stamp(1, statusEvent("running"))]
  for i in 0 ..< n:
    result.add stamp(2 + 2 * i, userInput("Step " & $i & "."))
    result.add stamp(3 + 2 * i, agentReply("Done with step " & $i & "."))

proc sourceWith(events: seq[JsonNode]): TimelineDataSource =
  newTimelineDataSource(@[(Session, events)], label = "scroll test")

proc mountSession(source: TimelineDataSource; cols, rows: int): AhTuiMount =
  ## The timeline story's host showing a session of the test's own: the
  ## story's timeline gives way to one over `source`, which follows its end.
  result = mount(ActivitySurface, "short", cols, rows)
  result.timeline.dispose()
  result.timeline = newSessionTimelineVM(source, Session)
  result.timeline.load()
  result.draw()

suite "CTF-P2b: the reader scrolls the terminal timeline":
  test "PageDown and PageUp are the timeline's keymap rows, and page the list":
    createRoot proc(disposeRoot: proc()) =
      let m = mount(ActivitySurface, "long", 95, 40)
      let lines = m.ids
      let first = m.shown
      # A static story opens at its first line, not following.
      check first[0] == lines[0]
      check first.len < lines.len
      check not m.timeline.follow.val
      check m.handleInput(PageDownKey)
      check m.lastOperation == PageDownName
      let second = m.shown
      # A page is the lines wholly on screen less one: the last line drawn
      # is drawn again, at the top.
      check second.len > 0 and second[0] == first[^1]
      check not m.timeline.follow.val
      check second.len > 0 and m.timeline.readingAt.val == second[0]
      check m.handleInput(PageUpKey)
      check m.lastOperation == PageUpName
      check m.shown == first
      check m.timeline.readingAt.val == lines[0]
      m.dispose()
      disposeRoot()

  test "the wheel scrolls three lines a notch, and a scroll down to the end follows it again":
    createRoot proc(disposeRoot: proc()) =
      let m = mount(ActivitySurface, "long", 95, 40)
      m.timeline.setFollow(true)
      m.draw()
      let tail = m.shown
      check tail[^1] == m.ids[^1]
      check m.notch(down = false)
      let up = m.shown
      check up.len > 0 and m.indexOf(up[0]) == m.indexOf(tail[0]) - WheelRows
      check not m.timeline.follow.val
      check up.len > 0 and m.timeline.readingAt.val == up[0]
      check m.notch(down = true)
      check m.timeline.follow.val
      check m.shown == tail
      # The wheel over the panel's frame, above the timeline, leaves it alone.
      check not m.wheelAt(0, 2, down = false)
      check m.timeline.follow.val
      check m.shown == tail
      m.dispose()
      disposeRoot()

  test "a scroll that cannot move the view changes nothing":
    createRoot proc(disposeRoot: proc()) =
      # A list that fits, followed: the wheel over it never stops the following.
      let short = mount(ActivitySurface, "short", 95, 40)
      short.timeline.setFollow(true)
      short.draw()
      let all = short.shown
      check all == short.ids
      check not short.notch(down = false)
      check short.timeline.follow.val
      check short.handleInput(PageUpKey)
      check short.lastOperation == PageUpName
      check short.timeline.follow.val
      check short.shown == all
      short.dispose()
      # A long list, followed: there is nothing below its end.
      let long = mount(ActivitySurface, "long", 95, 40)
      long.timeline.setFollow(true)
      long.draw()
      let tail = long.shown
      check not long.notch(down = true)
      check long.handleInput(PageDownKey)
      check long.lastOperation == PageDownName
      check long.timeline.follow.val
      check long.shown == tail
      # The same list read from its first line: there is nothing above it.
      long.timeline.setFollow(false)
      long.timeline.readAt(long.ids[0])
      long.draw()
      let top = long.shown
      check not long.notch(down = false)
      check long.handleInput(PageUpKey)
      check not long.timeline.follow.val
      check long.timeline.readingAt.val == long.ids[0]
      check long.shown == top
      long.dispose()
      disposeRoot()

  test "a scroll down over a list whose end is in view follows that end":
    createRoot proc(disposeRoot: proc()) =
      let m = mount(ActivitySurface, "short", 95, 40)
      check not m.timeline.follow.val
      check m.notch(down = true)
      check m.timeline.follow.val
      check m.shown == m.ids
      m.timeline.setFollow(false)
      m.timeline.readAt(m.ids[0])
      m.draw()
      check m.handleInput(PageDownKey)
      check m.timeline.follow.val
      m.dispose()
      disposeRoot()

  test "new lines never move what the reader reads, and the chip jumps back to the end":
    createRoot proc(disposeRoot: proc()) =
      let source = sourceWith(steps(30))
      let m = mountSession(source, 95, 20)
      check m.timeline.follow.val
      let tail = m.shown
      check tail[^1] == m.ids[^1]
      check m.notch(down = false)
      let reading = m.shown
      check reading.len > 0 and m.indexOf(reading[0]) == m.indexOf(tail[0]) - WheelRows
      discard source.sendFrame(FleetFrame(kind: ffEvent, sessionId: Session,
        event: stamp(100, agentReply("All thirty steps are done.")), ordinal: 62))
      check m.timeline.unseen.val == 1
      m.draw()
      # The reader's place holds: the same lines from the same top line, but
      # for the bottom row, which the chip now takes.
      let after = m.shown
      check after.len == reading.len - 1
      check after == reading[0 ..< max(0, after.len)]
      let chip = m.view.first("unseen")
      if chip.isNil:
        checkpoint "no `N new · Jump to latest` chip while the reader is away from the end"
        fail()
      else:
        check chip.attr("unseen") == "1"
        check m.handleInput("\x1b[<0;" & $(chip.col + 2) & ";" & $(chip.row + 1) & "M")
        check m.timeline.follow.val
        check m.timeline.unseen.val == 0
        check m.shown[^1] == m.ids[^1]
        check m.view.first("unseen").isNil
      m.dispose()
      disposeRoot()

  test "a page leaves out the running strip's row":
    createRoot proc(disposeRoot: proc()) =
      var events = steps(30)
      events.add stamp(80, commandCall("c1", "pytest -q tests/integration --slow"))
      let m = mountSession(sourceWith(events), 95, 20)
      # Read from near the start, the running command's line is out of view
      # and the strip above the lines names it. Each turn after the first
      # has a blank row above it, so from one of two tops in a row the row
      # the strip takes would hold a whole line.
      for top in 0 .. 1:
        m.timeline.setFollow(false)
        m.timeline.readAt(m.ids[top])
        m.draw()
        check not m.view.first("running-strip").isNil
        let first = m.shown
        check first.len > 0 and first[0] == m.ids[top]
        check m.handleInput(PageDownKey)
        check not m.view.first("running-strip").isNil
        let second = m.shown
        check second.len > 0 and first.len > 0 and second[0] == first[^1]
        check not m.timeline.follow.val
      m.dispose()
      disposeRoot()

  test "a scroll counts the rows the suggested-actions block takes under the list":
    createRoot proc(disposeRoot: proc()) =
      # The waiting block takes the panel's last rows; the list above it
      # holds the timeline's last lines, not all of them.
      let m = mount(SuggestedSurface, "one", 95, 14)
      check m.timeline.follow.val
      check not m.view.first("suggestion-phase").isNil
      let tail = m.shown
      check tail[^1] == m.ids[^1]
      check m.indexOf(tail[0]) > 0
      check m.notch(down = false)
      check not m.timeline.follow.val
      let up = m.shown
      check up.len > 0 and up[0] == m.ids[max(0, m.indexOf(tail[0]) - WheelRows)]
      check m.notch(down = true)
      check m.timeline.follow.val
      check m.shown == tail
      m.dispose()
      disposeRoot()

  test "a record line is not read at: the timeline's last line stands for it":
    createRoot proc(disposeRoot: proc()) =
      # Decided, the suggestion's record lines follow the timeline's lines,
      # and a panel this short holds only the last of them.
      let m = mount(SuggestedSurface, "approved", 95, 4)
      check m.timeline.follow.val
      let tail = m.shown
      check tail.len > 0
      check tail.allIt(m.indexOf(it) < 0)
      check m.handleInput(PageUpKey)
      check not m.timeline.follow.val
      check m.timeline.readingAt.val == m.ids[^1]
      check m.shown.len > 0 and m.shown[0] == m.ids[^1]
      check m.handleInput(PageDownKey)
      check m.timeline.follow.val
      check m.shown == tail
      m.dispose()
      disposeRoot()
