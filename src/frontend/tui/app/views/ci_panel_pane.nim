## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## This module paints a plain value (`CiPaneModel`) with zero direct imports
## from `viewmodel/*` or `host/`. `host/ci_source.nim` projects the shared
## headless `CiPanelVM` into `CiPaneModel`.
##
## app/views/ci_panel_pane.nim — CTFEAT-M4 (CIP-AREQ3).
## Narrow-sidebar CodeTracer CI pane painted with `g.paintCell` / `fitCell`
## so every row stays strictly inside `area.width` with zero horizontal clipping.

import std/strutils

import codetracer_embed

import ../layout/profile
import ../layout/project
from ../formatters/type_formatters import terminalMeasure
import ./styled_row

export styled_row, profile

type
  CiPaneTone* = enum
    cptMuted
    cptNormal
    cptInfo
    cptPassed
    cptFailed

  CiPaneRow* = object
    id*: string
    runId*: string
    traceId*: string
    pid*: int
    indent*: int
    glyph*: string
    title*: string
    meta*: string
    duration*: string
    tone*: CiPaneTone
    isTrace*: bool
    isExpandable*: bool
    isExpanded*: bool

  CiPaneModel* = object
    loaded*: bool
    authenticated*: bool
    authRemedy*: string
    headline*: string
    liveStreaming*: bool
    rows*: seq[CiPaneRow]
    selected*: int
    scrollTop*: int

  CiPaneScreen* = object
    listTop*, listRows*: int
    painted*: seq[string]

  CiActKind* = enum
    ciaRefresh     ## the headline pressed: read the runs again
    ciaActivate    ## a row pressed or Enter: by its kind (`index`, `rowId`)
    ciaLogControl  ## a control of a CI log's toolbar pressed, in the editor
                   ## (`uri`; `rowId` names the control)

  CiAct* = object
    ## What the reader did on the CI pane, or on a CI log's toolbar in the
    ## editor, handed to the host (`TuiApp.ciAct`, answered by
    ## `host/ci_host_source`).
    kind*: CiActKind
    index*: int
    rowId*: string
    uri*: string
      ## ciaLogControl: the CI log the toolbar is of (`ct-ci://…`).

  CiActResult* = object
    note*: string
      ## What the status line says (a trace downloading, why not, ...).

const
  CiHeadlineStyle = CellStyle(role: srChromeMuted)
  CiNormalStyle = CellStyle(role: srChromeText)
  CiMutedStyle = CellStyle(role: srChromeMuted)
  CiErrorStyle = CellStyle(role: srChromeError)
  CiSuccessStyle = CellStyle(role: srChromeSuccess)
  CiInfoStyle = CellStyle(role: srChromeText, bold: true)
  CiSelectedSurface = srSurfaceSelection

proc rowStyle(tone: CiPaneTone): CellStyle =
  case tone
  of cptFailed: CiErrorStyle
  of cptPassed: CiSuccessStyle
  of cptInfo: CiInfoStyle
  of cptMuted: CiMutedStyle
  of cptNormal: CiNormalStyle

proc paintCell(g: var StyledGrid; row, col, width: int; text: string;
               style: CellStyle): string =
  if width <= 0:
    return ""
  let cell = fitCell(text, width, terminalMeasure)
  g.paint(row, col, cell.text, style)
  cell.text

proc paintCiPane*(g: var StyledGrid; area: CellArea;
                  model: CiPaneModel): CiPaneScreen =
  ## Paint the narrow-sidebar CI pane into `area`. Every line is clamped via
  ## `paintCell` / `fitCell` so no cell ever overflows the column boundary.
  result.listTop = area.row + 1
  result.listRows = max(0, area.height - 1)
  if area.height <= 0 or area.width <= 0:
    return

  let head = if model.liveStreaming: model.headline & " [LIVE]" else: model.headline
  result.painted.add g.paintCell(area.row, area.col, area.width, head, CiHeadlineStyle)

  if area.height == 1:
    return

  if not model.authenticated:
    result.painted.add g.paintCell(area.row + 1, area.col, area.width,
                                   "mcl auth login required", CiInfoStyle)
    if area.height > 2 and model.authRemedy.len > 0:
      result.painted.add g.paintCell(area.row + 2, area.col, area.width,
                                     model.authRemedy, CiMutedStyle)
    return

  if model.rows.len == 0:
    result.painted.add g.paintCell(area.row + 1, area.col, area.width,
                                   "No CI runs yet.", CiMutedStyle)
    return

  let top = max(0, min(model.scrollTop, max(0, model.rows.len - result.listRows)))
  for offset in 0 ..< result.listRows:
    let idx = top + offset
    if idx >= model.rows.len:
      break
    let row = model.rows[idx]
    let y = result.listTop + offset
    if idx == model.selected:
      g.fillSurface(y, area.col, area.width, 1, CiSelectedSurface)
    let indentStr = "  ".repeat(min(2, row.indent))
    let chevron =
      if row.isExpandable: (if row.isExpanded: "▾ " else: "▸ ")
      else: ""
    let glyph = if row.glyph.len > 0: row.glyph & " " else: ""
    let dur = if row.duration.len > 0: " " & row.duration else: ""
    let raw = indentStr & chevron & glyph & row.title & dur
    result.painted.add g.paintCell(y, area.col, area.width, raw, rowStyle(row.tone))
