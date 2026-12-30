## tui/app/views/agent_session_view.nim -- what an Agent Harbor session's tab
## shows.
##
## An opened Agent Harbor session is a tab of the one strip with no
## recording behind it, so its tab takes the whole body, as a new tab's
## Welcome Screen does: the session's title, then one line per fact the
## session list knows about it (its state, where it was started, its handle,
## why it waits, its id), then the session's activity in the rows below, as
## the host draws it (`activity`: the terminal's activity renderer over the
## session's timeline, live).
##
## Pure: the host fills `AgentSessionView` from the session strip's item;
## painting reads nothing else.

import ../../../headless_app/agent_session_model
import ../layout/cells
import ./header
import ./styled_row

export agent_session_model

const
  AgentSessionTitleStyle = CellStyle(role: srChromeTitleFocused, bold: true)
  AgentSessionLabelStyle = CellStyle(role: srChromeMuted)
  AgentSessionValueStyle = CellStyle(role: srChromeText)
  AgentSessionNoteStyle = CellStyle(role: srChromeMuted, italic: true)
  LabelCells = 12
    ## The facts' label column, wide enough for the longest label.

proc agentSessionRows*(v: AgentSessionView): seq[string] =
  ## The lines the view draws, as text (for a test and for `paint`).
  if not v.shown: return
  result.add v.title
  result.add ""
  for f in v.facts:
    if f.value.len == 0: continue
    var label = f.label
    while label.len < LabelCells: label.add ' '
    result.add label & f.value
  if v.note.len > 0:
    result.add ""
    result.add v.note

proc copyGrid(g: var StyledGrid; drawn: StyledGrid; row, col: int) =
  ## Paints every row of `drawn` at (`row`, `col`), span by span with its
  ## styles.
  for r in 0 ..< drawn.height:
    var c = col
    for span in drawn.rowSpans(r):
      g.paint(row + r, c, span.text, span.style)
      c += cellWidthOf(span.text)

proc paintAgentSessionView*(g: var StyledGrid; v: AgentSessionView;
                            body: CellArea;
                            activity: proc(width, height: int): StyledGrid = nil):
                           CellArea {.discardable.} =
  ## The view, over the whole body, two cells in from its left edge: the
  ## title and the facts, the note, then `activity` in the rows left (at
  ## least three, else it is not drawn). Returns where `activity` was
  ## painted (an empty area when it was not), which a press on the tab is
  ## hit-tested against.
  g.fillSurface(body.row, body.col, body.width, body.height, srSurfacePanel)
  # Every row blanked too, as the Welcome Screen does: a surface fill sets
  # the background only, and the panes' text would show through.
  var blank = ""
  for _ in 0 ..< body.width: blank.add ' '
  for r in body.row ..< body.row + body.height:
    g.paint(r, body.col, blank, CellStyle(role: srChromeText))
  if body.width <= 4 or body.height <= 0: return
  let col = body.col + 2
  let width = body.width - 4
  var row = body.row + 1
  let last = body.row + body.height - 1
  if row > last: return
  g.paint(row, col, fitCells(v.title, width), AgentSessionTitleStyle)
  row += 2
  for f in v.facts:
    if f.value.len == 0: continue
    if row > last: return
    g.paint(row, col, fitCells(f.label, min(LabelCells, width)),
            AgentSessionLabelStyle)
    if width > LabelCells:
      g.paint(row, col + LabelCells, fitCells(f.value, width - LabelCells),
              AgentSessionValueStyle)
    inc row
  if v.note.len > 0 and row + 1 <= last:
    g.paint(row + 1, col, fitCells(v.note, width), AgentSessionNoteStyle)
    row += 2
  if activity.isNil: return
  let top = row + 1
  let height = last - top + 1
  if height < 3: return
  g.copyGrid(activity(width, height), top, col)
  CellArea(row: top, col: col, width: width, height: height)
