## tui/agent_harbor/ah_tui_session_activity.nim — CTF-P2b. The terminal's
## session activity timeline: the cardless timeline of one Agent Harbor
## session over `SessionTimelineVM` (nim-agents-isonim-viewmodels), as the
## web (`isonim_agent_harbor_session_activity_view`) and GPUI
## (`gpui/agent_harbor/ah_session_activity.nim`) draw it.
##
## Cardless, as every terminal view: no frame, rule or ground around an
## event. Every line is drawn on the panel's ground; indentation, a leading
## glyph and the ink and weight of its role tell lines apart. Only the
## focused line differs, by an inset bar `▎` in the action ink in its first
## cell, never a fill. An operator's message starts a turn: a blank row
## before it, a `›` in the action ink, its words in the label ink and bold.
## A quiet gap line (`5 min later`) sits where the session paused. An
## expandable line carries `▸` / `▾`; a press on the line opens or closes it
## through the viewmodel (`toggle`). A running command carries `●` in the
## running ink.
##
## Prose (the operator's and the agent's words, a question, a failure, a
## detail, a trace) wraps and is never cut; every other line is one row, cut
## by the views' one rule (`elide`), and a file path in it is cut in its
## middle (`elidePath`, `src/…/client.py`).
##
## Chrome, above and below the lines:
##
## - the head band: the session's status (as a fleet row says it) and, when
##   the host set one, the connection badge on the right;
## - while a filter is set, a row with the query and its count;
## - while the running command's line is out of view, a `Running: <command>`
##   strip on the raised ground (the one ground step a cardless view allows);
## - while the reader does not follow and items arrived, an
##   `N new · Jump to latest` chip on the bottom row; a press jumps.
##
## Following: while the viewmodel follows (`follow`), the last lines are
## drawn; otherwise the anchor line (`anchor`) is drawn first, so new lines
## never move what the reader reads.
##
## Scrolling: the wheel over the panel scrolls the list by lines
## (`scrollActivity`; a host's notch is three), and the page keys
## (`ActivityScrollOperations`, rows of the timeline's keymap table) by a
## page, the lines wholly on screen less one, so the line at the edge stays
## in view (`pageActivity`, which a host reaches through
## `runActivityScroll`). A scroll tells the viewmodel where the reader is:
## it stops following and reads at the new top line (`setFollow(false)`,
## `readAt`), and a scroll down that brings the last line into view follows
## the end again (`setFollow(true)`). A scroll that cannot move the view
## changes nothing: up from the first line (where a list that fits starts),
## down while following; so the wheel over a short list never stops the
## following. A scroll counts the rows the lines get as the drawing does
## (`listRowsOf`: the head band, the filter row, the suggested-actions block
## under the list, the unseen chip), and a page leaves out the running
## strip's row while the strip shows (`showsStrip`). A suggested-actions
## record line is not the viewmodel's to read at; the timeline's last line
## stands for it.
##
## Keys and presses are routed (`agent_harbor_activity_words`): a host
## resolves a key in `SessionActivityScope` and hands the operation to
## `runActivityOperation`; a press's target (the hit test) hands the
## operation its element carries and its target to the host's
## `ActivityPress`, which resolves it through its router and runs it
## (`runActivityPress`). Each such element is tagged `operation` and
## `target`. With no `press`, a press runs the carried operation itself.
##
## Facts (`AhNode`): `surface`, `state`, `session-status`, `connection` on the
## panel; `lineFacts` on every line (`line`, `line-kind`, `level`, `text`,
## `role`, `expanded`, `focused`, a group's `count`, `failed`, `running`,
## `path`, `copy`); `running-strip`, `unseen` and `filter` on the chrome.
##
## A suggested-actions block (`tail`, `ah_tui_suggested_actions`): while it
## waits, it takes the panel's last rows, beneath the list, so it never
## scrolls out of view; once decided, its record lines follow the
## timeline's own lines, drawn as they are (P2c study D23, D55).

import std/strutils
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm
import ../../viewmodel/viewmodels/agent_harbor_activity_words

import ./ah_tui_canvas
import ./ah_tui_suggested_actions

export session_timeline_vm, agent_harbor_activity_words, ah_tui_canvas,
  ah_tui_suggested_actions

const
  IndentCells* = 2
    ## Each drill-down level is indented two cells.
  GlyphCells* = 2
    ## A line's leading glyph (`▸`, `▾`, `›`, `●`) and the cell after it.
  FocusBar* = "\xE2\x96\x8E"     ## ▎
  RunningGlyph* = "\xE2\x97\x8F" ## ●

type
  ActivityRow = object
    ## One line laid out: the rows it takes, counting the blank row that
    ## sets a turn after the first apart (`gap`), which is drawn only below
    ## another line.
    line: TimelineLine
    rows: int
    gap: int

  ListRows = object
    ## The rows of a panel under its head band and filter row, as the
    ## drawing shares them out (`listRowsOf`).
    blockH: int ## the waiting suggested-actions block's, under the list
    chip: int   ## the unseen chip's: 1 while it shows
    lines: int  ## the lines' (the running strip's row among them)

  ListView = object
    ## The list as the drawing lays it out at one size (`listViewOf`).
    lines: seq[TimelineLine]
      ## The timeline's lines, then a decided suggestion's record lines.
    own: int
      ## How many of `lines` are the timeline's own; the viewmodel reads
      ## at none of the rest.
    rows: seq[ActivityRow]
    space: ListRows
    first: int
      ## The first line drawn (`firstShown`).

proc lineStart(line: TimelineLine): int =
  ## The line's first cell after the focus bar's: its indent.
  1 + line.indent * IndentCells

proc pressOf(press: ActivityPress; operation, target: string): proc() =
  ## A target's press: the operation and its target, handed to `press`. A
  ## proc of its own so each closure owns its pair.
  result = proc() =
    if press != nil: press(operation, target)

proc copyCells(line: TimelineLine): int =
  if line.copyText.len > 0: widthOf(CopyLabel) + 2 else: 0

proc proseRows(line: TimelineLine; cells: int): seq[string] =
  ## A prose line wrapped to `cells`, each of its own lines (an output's,
  ## a diff's) wrapped apart.
  for part in line.text.splitLines:
    if part.len == 0: result.add ""
    else: result.add wrapCells(part, cells)

proc rowsOf(line: TimelineLine; width: int): int =
  ## The rows a line takes at `width` cells.
  if not line.isProse: return 1
  let avail = max(1, width - lineStart(line) - GlyphCells - copyCells(line) - 1)
  max(1, proseRows(line, avail).len)

proc layoutLines(lines: openArray[TimelineLine]; width: int): seq[ActivityRow] =
  for i, line in lines:
    # A blank row sets each turn after the first apart.
    let gap = if line.kind == tlkTurn and i > 0: 1 else: 0
    result.add ActivityRow(line: line, rows: rowsOf(line, width) + gap, gap: gap)

proc firstShown(rows: seq[ActivityRow]; vm: SessionTimelineVM; height: int): int =
  ## The first line drawn: the end's when following, else the anchor's.
  if rows.len == 0: return 0
  if vm.follow.val:
    var used = 0
    var i = rows.high
    while i >= 0 and used + rows[i].rows <= height:
      used += rows[i].rows
      dec i
    return i + 1
  let anchor = vm.anchor
  if anchor.len == 0: return 0
  var at = 0
  for i, r in rows:
    if r.line.id == anchor: at = i
  # A list cannot scroll past its end (as the browser's cannot): when the
  # lines from the anchor on leave rows below them, earlier lines fill them.
  var used = 0
  for i in at ..< rows.len: used += rows[i].rows
  while at > 0 and used + rows[at - 1].rows <= height:
    used += rows[at - 1].rows
    dec at
  at

proc listRowsOf(vm: SessionTimelineVM; width, height: int;
                tail: SuggestedActionsVM): ListRows =
  ## THE ONE RULE for the rows a panel `width` × `height` gives its lines,
  ## which the drawing and a scroll both read, so a scroll moves the lines
  ## the reader sees: under the head band, the filter row while a filter is
  ## set; the waiting suggested-actions block takes its rows off the rest
  ## (leaving the list three at least), beneath the list; the unseen chip
  ## takes the bottom row of the list's while it shows; the lines get the
  ## rows left.
  let below = height - 1 - ord(vm.filter.val.len > 0)
  result.blockH = if showsBlock(tail): min(tail.blockRows(width), max(0, below - 3))
                  else: 0
  result.chip = ord(vm.showsUnseenChip)
  result.lines = below - result.blockH - result.chip

proc listViewOf(vm: SessionTimelineVM; width, height: int;
                tail: SuggestedActionsVM): ListView =
  ## The list `drawSessionActivity` draws at `width` × `height` with
  ## `tail`'s block: its lines, their rows, the rows they get and the first
  ## one drawn.
  let own = vm.lines
  result.own = own.len
  result.lines = timelineLinesWith(own, tail)
  result.rows = layoutLines(result.lines, width)
  result.space = listRowsOf(vm, width, height, tail)
  result.first = firstShown(result.rows, vm, result.space.lines)

proc showsStrip(view: ListView; vm: SessionTimelineVM): bool =
  ## Whether the `Running: <command>` strip shows above the lines, taking
  ## the first of their rows: while a command runs and its line is not
  ## among those the list starts to draw. The drawing's rule, and a page's.
  if runningStripText(vm).len == 0: return false
  let running = runningLineId(view.lines, vm.runningLine)
  var used = 0
  for i in view.first ..< view.rows.len:
    if used + 1 > view.space.lines: break
    if view.rows[i].line.id == running: return false
    used += view.rows[i].rows
  true

proc rowsFrom(view: ListView; at, i: int): int =
  ## The rows line `i` takes in a list drawn from line `at`: the first
  ## line drawn has no blank row above it.
  view.rows[i].rows - (if i == at: view.rows[i].gap else: 0)

proc wholeLines(view: ListView; room: int): int =
  ## How many lines are drawn whole from the first, in `room` rows.
  var used = 0
  for i in view.first ..< view.rows.len:
    let need = view.rowsFrom(view.first, i)
    if used + need > room: break
    used += need
    inc result

proc endInView(view: ListView; at: int): bool =
  ## Whether the list drawn from line `at` shows its last line whole.
  var used = 0
  for i in at ..< view.rows.len: used += view.rowsFrom(at, i)
  used <= view.space.lines

proc readableAt(view: ListView; at: int): string =
  ## The line the viewmodel reads at for line `at` on top: its own, or for a
  ## suggested-actions record line, which is not the viewmodel's to read
  ## at, the timeline's last line.
  view.lines[min(at, view.own - 1)].id

proc scrollBy(vm: SessionTimelineVM; view: ListView; delta: int): bool =
  ## `scrollActivity` over a list already laid out.
  if delta == 0 or view.own == 0 or view.space.lines <= 0: return false
  if delta < 0:
    # Up from the first line cannot move the view; a list that fits is
    # drawn from its first line, so the wheel over it never stops the
    # following.
    if view.first == 0: return false
    vm.setFollow(false)
    vm.readAt(view.readableAt(max(0, view.first + delta)))
    return true
  # Down while following: nothing is below the end.
  if vm.follow.val: return false
  let at = min(view.rows.high, view.first + delta)
  # The last line in view follows the end again. So does a top on a
  # record line while the timeline's last line, which stands for it, is
  # already the top: the end is the one place further down the view can
  # rest.
  if view.endInView(at) or (at >= view.own and view.first >= view.own - 1):
    vm.setFollow(true)
    return true
  # The last line, taller than the list, is already the top.
  if at == view.first: return false
  vm.readAt(view.readableAt(at))
  true

proc drawParts(c: var AhCanvas; node: AhNode; line: TimelineLine;
               row, col, cells: int) =
  ## A one-row line's parts from `col`: the first part's words, its path
  ## cut in its middle, then each further part one cell after the last; the
  ## first part gives way to the others, which are short (counts, an exit
  ## code), except a running command, which is cut first.
  let rest = line.partsAfterFirst
  var restCells = 0
  for part in rest:
    if part.role != "running": restCells += 1 + widthOf(part.text)
  let first = line.parts[0]
  var at = col
  let firstRoom = max(1, cells - restCells)
  let firstInk = timelineInk(c.p, first.role)
  let bold = first.role == "label"
  if line.path.len > 0:
    let words = line.pathWords
    let wordsShown = elide(words.strip(leading = false), firstRoom)
    at += c.put(row, at, wordsShown, firstInk, bold)
    let pathRoom = max(0, col + firstRoom - at - 1)
    if pathRoom > 0:
      at += 1
      let shown = elidePath(line.path, pathRoom)
      at += c.put(row, at, shown, firstInk, bold)
      discard c.node(node, row, at - widthOf(shown), widthOf(shown), 1,
                     [("path-shown", shown)])
  else:
    let shown = elide(first.text, firstRoom)
    at += c.put(row, at, shown, firstInk, bold)
  for part in rest:
    let room = col + cells - at - 1
    if room <= 0: break
    at += 1
    var shown = part.text
    if part.role == "running":
      discard c.put(row, at, RunningGlyph, timelineInk(c.p, "running"))
      at += 2
      shown = elide(part.text, max(0, room - 2))
    else:
      shown = elide(part.text, room)
    at += c.put(row, at, shown, timelineInk(c.p, part.role))

proc drawLine(c: var AhCanvas; vm: SessionTimelineVM; parent: AhNode;
              line: TimelineLine; row, col, width, height: int;
              press: ActivityPress): int =
  ## One line at `row`; returns the rows it took (at most `height`).
  let start = col + lineStart(line)
  let node = c.node(parent, row, col, width, 1, line.lineFacts)
  if line.focused:
    discard c.put(row, col, FocusBar, c.p.action)
  # The leading glyph: open or closed, a turn's `›`.
  if line.glyph.len > 0:
    discard c.put(row, start, line.glyph, c.p.textCaption)
  elif line.kind == tlkTurn:
    discard c.put(row, start, turnGlyph(), c.p.action)
  let textCol = start + GlyphCells
  let cells = max(1, col + width - textCol - copyCells(line) - 1)
  var used = 1
  if line.isProse:
    let ink = timelineInk(c.p, line.textRole)
    let lines = proseRows(line, cells)
    used = min(height, max(1, lines.len))
    for i in 0 ..< used:
      discard c.put(row + i, textCol, lines[i], ink, line.textRole == "label")
    node.height = used
  else:
    c.drawParts(node, line, row, textCol, cells)
  if line.copyText.len > 0:
    let at = col + width - widthOf(CopyLabel) - 1
    discard c.put(row, at, CopyLabel, c.p.textCaption)
    discard c.node(node, row, at, widthOf(CopyLabel), 1,
                   [("copy-action", CopyLabel), ("operation", ActivityCopyOperation),
                    ("target", line.copyText)])
    c.target(row, at, widthOf(CopyLabel), 1,
             pressOf(press, ActivityCopyOperation, line.copyText))
  if line.expandable:
    # A press anywhere on the line opens or closes it, through the viewmodel.
    let id = line.id
    node.tag("operation", ActivityToggleOperation)
    node.tag("target", id)
    c.target(row, col, max(1, width - copyCells(line)), used,
             pressOf(press, ActivityToggleOperation, id))
  used

proc drawSessionActivity*(c: var AhCanvas; vm: SessionTimelineVM;
                          row, col, width, height: int;
                          press: ActivityPress = nil;
                          tail: SuggestedActionsVM = nil) =
  ## The timeline at (`row`, `col`), `width` × `height` cells, on the panel's
  ## ground, with the suggested-actions block `tail` gives, if any. A press
  ## goes to `press`; with none, it runs the carried operation on the
  ## viewmodel (`runActivityPress`, no clipboard) or the block
  ## (`runSuggestedActionsPress`).
  let viewModel = vm
  let held = tail
  let route: ActivityPress = if press != nil: press
              else: (proc(operation, target: string) =
                       if not held.runSuggestedActionsPress(operation, target):
                         discard viewModel.runActivityPress(operation, target))
  let host = c.node(nil, row, col, width, height,
                    [("surface", timelineSurfaceOf(tail)),
                     ("state", stateName(vm.state.val)),
                     ("session-status", vm.statusLabel),
                     ("connection", vm.connection.val)])
  c.area("timeline", row, col, width, height, c.tone.body)
  # The head band: the session's status, and the connection badge.
  c.area("head", row, col, width, 1, c.tone.head)
  let status = vm.statusLabel
  discard c.text(host, row, col + 1, max(1, width - 2), status, c.p.textBody,
                 fact = "status-label")
  let badge = vm.connection.val
  if badge.len > 0:
    let label = " " & badge & " "
    let at = col + width - widthOf(label) - 1
    if at > col + widthOf(status) + 2:
      discard c.put(row, at, label, c.p.textLabel, bg = c.tone.chip)
      discard c.node(host, row, at + 1, widthOf(badge), 1, [("badge", badge)])
  var top = row + 1
  var bodyH = height - 1
  if vm.filter.val.len > 0:
    let text = "Filter: " & vm.filter.val & "  " & vm.filterCountText
    discard c.text(host, top, col + 1, max(1, width - 2), text, c.p.textCaption,
                   fact = "filter")
    inc top
    dec bodyH
  case vm.state.val
  of asIdle, asLoading:
    c.notice(host, top, col, width, bodyH, LoadingNotice, "loading")
    return
  of asError:
    if vm.unresolvable.val.len > 0:
      c.notice(host, top, col, width, bodyH, vm.notice, "unresolvable")
    else:
      c.errorBlock(host, top, col, width, bodyH, ErrorTitle, vm.error.val,
                   pressOf(route, ActivityRetryOperation, ""))
    return
  of asReady:
    discard
  if vm.isEmpty:
    c.notice(host, top, col, width, bodyH, EmptyNotice, "empty")
    return
  # The rows are shared out by the rule a scroll reads (`listRowsOf`): the
  # block takes its rows off the panel's, and is drawn under the timeline's
  # last line, or at the panel's foot once the lines fill the rest (D55);
  # the strip and the chip take a row each when shown; the lines get the
  # rest, and the strip shows while the running line is not among those
  # drawn (`showsStrip`).
  let view = listViewOf(vm, width, height, tail)
  let lines = view.lines
  let rows = view.rows
  let blockH = view.space.blockH
  let blockFoot = top + bodyH
  bodyH -= blockH
  let chip = view.space.chip > 0
  let listH = view.space.lines
  let first = view.first
  let strip = runningStripText(vm)
  let showStrip = view.showsStrip(vm)
  var r = top
  if showStrip:
    c.area("running-strip", r, col, width, 1, c.tone.playbackBar)
    discard c.put(r, col + 1, RunningGlyph, timelineInk(c.p, "running"))
    discard c.text(host, r, col + 3, max(1, width - 4), strip, c.p.textBody,
                   fact = "running-strip")
    inc r
  let list = c.node(host, r, col, width, top + listH - r, [("lines", $lines.len)])
  for i in first ..< rows.len:
    let left = top + listH - r
    if left <= 0: break
    if rows[i].line.kind == tlkTurn and i > first: inc r
    if top + listH - r <= 0: break
    r += c.drawLine(vm, list, rows[i].line, r, col, width, top + listH - r, route)
  if blockH > 0:
    let blockTop = min(r, blockFoot - blockH)
    list.height = max(1, blockTop - list.row)
    c.drawSuggestedActions(host, tail, blockTop, col, width, blockH, route)
  if chip:
    let label = " " & unseenChipText(vm.unseen.val) & " "
    let cr = top + bodyH - 1
    let at = col + max(0, (width - widthOf(label)) div 2)
    let shown = elide(label, width)
    discard c.put(cr, at, shown, c.p.textLabel, bg = c.tone.chip)
    discard c.node(host, cr, at, widthOf(shown), 1,
                   [("unseen", $vm.unseen.val), ("operation", ActivityJumpOperation)])
    c.target(cr, at, widthOf(shown), 1, pressOf(route, ActivityJumpOperation, ""))

proc scrollActivity*(vm: SessionTimelineVM; width, height, delta: int;
                     tail: SuggestedActionsVM = nil): bool {.discardable.} =
  ## The reader scrolls the list `drawSessionActivity` draws at `width` ×
  ## `height` (with `tail`'s block) by `delta` lines (negative: up): the
  ## viewmodel stops following and reads at the new top line, and a scroll
  ## down that brings the last line into view follows the end again. A
  ## scroll that cannot move the view (up from the first line, down while
  ## following) changes nothing. True when the view moved.
  if vm.state.val != asReady: return false
  vm.scrollBy(listViewOf(vm, width, height, tail), delta)

proc pageActivity*(vm: SessionTimelineVM; width, height: int; down: bool;
                   tail: SuggestedActionsVM = nil): bool {.discardable.} =
  ## `PageDown` (`down`) or `PageUp` over the list drawn at `width` ×
  ## `height` (with `tail`'s block): a scroll (`scrollActivity`) by a page,
  ## the lines wholly on screen less one, so the line at the edge stays in
  ## view. The running strip's row, while it shows, holds no line. True
  ## when the view moved.
  if vm.state.val != asReady: return false
  let view = listViewOf(vm, width, height, tail)
  let room = view.space.lines - ord(view.showsStrip(vm))
  let page = max(1, view.wholeLines(room) - 1)
  vm.scrollBy(view, if down: page else: -page)

proc runActivityScroll*(vm: SessionTimelineVM; operation: string; width, height: int;
                        tail: SuggestedActionsVM = nil): bool =
  ## Runs a page key's operation (`ActivityScrollOperations`, which
  ## `runActivityOperation` declines) on the list drawn at `width` ×
  ## `height` (with `tail`'s block). True when `operation` is one of them,
  ## whether or not the view could move, since the key is the timeline's;
  ## false for any other.
  if operation notin ActivityScrollOperations: return false
  discard vm.pageActivity(width, height, down = operation == ActivityPageDownOperation, tail)
  true
