## gpui/ci_panel_leaf.nim — CTFEAT-M4 (CIP-AREQ3).
##
## The GPUI window's narrow-sidebar **CI** pane (`paneCi`), drawn natively
## from the shared headless `CiPanelVM` using generated design tokens and
## `table_overflow.fitCell` so 240 px and 300 px sidebars never clip or
## overflow horizontally.

import std/[options, strutils]

import isonim_gpui/renderer
import isonim/core/[signals, computation]

import codetracer_embed
import ./window_geometry
import ./chrome
import ./app/leaves
import ../viewmodel/viewmodels/ci_panel_vm
from ../../common/view_vocabulary/layout_questions import trEditorCode
import ../styles/generated/design_tokens

type
  GCiPane* = object
    scrollTop*: int
    selected*: int

  GCiHitKind* = enum
    gcNone, gcRefresh, gcRow, gcTrace

  GCiHit* = object
    kind*: GCiHitKind
    rowIndex*: int
    rowId*: string
    runId*: string
    traceId*: string

const
  CiRowPx* = 22
  CiHeaderPx* = 26
  CiRefreshPx* = 24
  CiAttribute* = "data-ct-ci"
  CiRowAttribute* = "data-ct-ci-row-id"
  CiWidthAttribute* = "data-ct-ci-width"
  CiTextColour = DesignTokenHex[dtColorsUiTextPrimaryBody][dmDark]
  CiMutedColour = DesignTokenHex[dtColorsUiTextPrimaryBodySubtle][dmDark]
  CiSuccessColour = DesignTokenHex[dtColorsUiTextSuccessPrimary][dmDark]
  CiErrorColour = DesignTokenHex[dtColorsUiTextErrorPrimary][dmDark]
  CiInfoColour = DesignTokenHex[dtColorsUiTextInformationPrimary][dmDark]
  CiSelectedGround = DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][dmDark]

proc initGCiPane*(): GCiPane = GCiPane(selected: -1)

proc cellsOf(px: int): int =
  max(1, int(float(max(8, px)) / EditorColumnPx))

proc cut(text: string; px: int): string =
  fitCell(text, cellsOf(px)).text

proc toneColour(tone: string): string =
  case tone
  of "passed": CiSuccessColour
  of "failed": CiErrorColour
  of "running": CiInfoColour
  else: CiMutedColour

proc makeRow(r: GpuiRenderer; widthPx: int; selected: bool): GpuiElement =
  result = r.createElement("div")
  for (k, v) in [("display", "flex"), ("white-space", "nowrap"),
                 ("overflow", "hidden"), ("flex-shrink", "0"),
                 ("items", "center")]:
    r.setStyle(result, k, v)
  r.setStyle(result, "height", $CiRowPx & "px")
  r.setStyle(result, "width", $widthPx & "px")
  if selected:
    r.setStyle(result, "background", CiSelectedGround)
  r.setAttribute(result, TextMetricAttribute, gpuiMetricFor(trEditorCode))

proc makeSpan(r: GpuiRenderer; text, colour: string; widthPx = -1): GpuiElement =
  result = r.createElement("span")
  r.setStyle(result, "color", colour)
  r.setStyle(result, "white-space", "nowrap")
  if widthPx >= 0:
    r.setStyle(result, "width", $widthPx & "px")
    r.setStyle(result, "overflow", "hidden")
    r.setStyle(result, "flex-shrink", "0")
  r.appendChild(result, r.createTextNode(text))

proc drawCiPanel*(r: GpuiRenderer; pane: GpuiElement; vm: CiPanelVM;
                  st: GCiPane; body: PxRect): bool =
  ## Draw `CiPanelVM` into `pane` at narrow sidebar width `body.w` (verified
  ## at 240 px and 300 px with zero horizontal overflow).
  if pane.isNil or vm.isNil:
    return false
  let widthPx = max(120, body.w)
  if vm.panelWidthPx.val != widthPx:
    vm.setPanelWidth(widthPx)
  while childCount(pane) > 0:
    r.removeChild(pane, nthChild(pane, childCount(pane) - 1))
  r.setStyle(pane, "position", "relative")
  r.setStyle(pane, "display", "flex")
  r.setStyle(pane, "flex-direction", "column")
  r.setStyle(pane, "overflow", "hidden")
  r.setStyle(pane, "width", $widthPx & "px")
  r.setAttribute(pane, CiAttribute, vm.headline.val)
  r.setAttribute(pane, CiWidthAttribute, $widthPx)

  # Header strip
  let header = r.createElement("div")
  for (k, v) in [("display", "flex"), ("flex-shrink", "0"), ("items", "center"),
                 ("overflow", "hidden")]:
    r.setStyle(header, k, v)
  r.setStyle(header, "height", $CiHeaderPx & "px")
  r.setStyle(header, "width", $widthPx & "px")
  let headText = cut(vm.headline.val, max(40, widthPx - CiRefreshPx))
  let headline = makeSpan(r, headText, CiMutedColour, max(40, widthPx - CiRefreshPx))
  r.setAttribute(headline, "data-ct-ci-headline", vm.headline.val)
  r.appendChild(header, headline)
  let refresh = makeSpan(r, "⟳", CiTextColour, CiRefreshPx)
  r.setAttribute(refresh, "data-ct-ci-refresh", "true")
  r.appendChild(header, refresh)
  r.appendChild(pane, header)

  let auth = vm.authState.val
  if auth != casAuthenticated:
    let titleRow = makeRow(r, widthPx, false)
    r.setAttribute(titleRow, "data-ct-ci-auth", "required")
    r.appendChild(titleRow, makeSpan(r, cut("Sign in with mcl auth login", widthPx), CiInfoColour, widthPx))
    r.appendChild(pane, titleRow)
    let msg = if vm.authRemedy.val.len > 0: vm.authRemedy.val else: MclLoginHintText
    let msgRow = makeRow(r, widthPx, false)
    r.appendChild(msgRow, makeSpan(r, cut(msg, widthPx), CiMutedColour, widthPx))
    r.appendChild(pane, msgRow)
    return true

  let rows = vm.displayRows.val
  let availRows = max(1, (max(CiRowPx, body.h - CiHeaderPx)) div CiRowPx)
  let top = max(0, min(st.scrollTop, max(0, rows.len - availRows)))
  r.setAttribute(pane, "data-ct-ci-rows", $rows.len)
  if rows.len == 0:
    let emptyRow = makeRow(r, widthPx, false)
    r.appendChild(emptyRow, makeSpan(r, cut("No CI runs yet.", widthPx), CiMutedColour, widthPx))
    r.appendChild(pane, emptyRow)
    return true

  let selRunId = vm.selectedRunId.val
  let lastIdx = min(rows.len, top + availRows)
  for idx in top ..< lastIdx:
    let row = rows[idx]
    let isSel = row.selected or (row.runId.len > 0 and row.runId == selRunId) or (idx == st.selected)
    let el = makeRow(r, widthPx, isSel)
    r.setAttribute(el, CiRowAttribute, row.key)
    r.setAttribute(el, "data-ct-ci-kind", $row.kind)
    if row.runId.len > 0:
      r.setAttribute(el, "data-ct-ci-run-id", row.runId)
    let indentStr = "  ".repeat(min(2, row.indentLevel))
    let prefix = indentStr & (if row.statusGlyph.len > 0: row.statusGlyph & " " else: "")
    let suffix =
      if row.durationText.len > 0: " " & row.durationText
      elif row.badgeText.len > 0: " " & row.badgeText
      else: ""
    let lineText = cut(prefix & row.primaryLabel & suffix, widthPx)
    let colour =
      if row.statusRole.len > 0: toneColour(row.statusRole)
      else: CiTextColour
    r.appendChild(el, makeSpan(r, lineText, colour, widthPx))
    r.appendChild(pane, el)
  true

proc hitCiPanel*(vm: CiPanelVM; st: GCiPane; body: PxRect; x, y: int): GCiHit =
  if vm.isNil or y < body.y or y >= body.y + body.h or x < body.x or x >= body.x + body.w:
    return GCiHit(kind: gcNone)
  if y < body.y + CiHeaderPx:
    if x >= body.x + body.w - CiRefreshPx:
      return GCiHit(kind: gcRefresh)
    return GCiHit(kind: gcNone)
  let rows = vm.displayRows.val
  let availRows = max(1, (max(CiRowPx, body.h - CiHeaderPx)) div CiRowPx)
  let top = max(0, min(st.scrollTop, max(0, rows.len - availRows)))
  let rel = (y - (body.y + CiHeaderPx)) div CiRowPx
  let idx = top + rel
  if idx < 0 or idx >= rows.len:
    return GCiHit(kind: gcNone)
  let row = rows[idx]
  if row.kind == csrkTrace:
    return GCiHit(kind: gcTrace, rowIndex: idx, rowId: row.key,
                  runId: row.runId, traceId: row.traceId.get(""))
  GCiHit(kind: gcRow, rowIndex: idx, rowId: row.key, runId: row.runId)
