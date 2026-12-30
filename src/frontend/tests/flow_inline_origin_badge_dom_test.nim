## flow_inline_origin_badge_dom_test.nim
##
## Regression suite for Issue 4: inline Flow variable chips (`.ct-omni-value`)
## MUST NOT render empty dashed-border rectangles after their values when
## `OriginSummary.isPlaceholder` is true, and `renderBadgeDom` MUST always
## append visible `[?]` text for placeholder badges even when `iconOnly = true`.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).

import std/[dom, options, unittest]

import isonim/web/[web_renderer, dom_api]
import ../viewmodel/viewmodels/[flow_layout, origin_chain_types]
import ../viewmodel/views/isonim_flow_inline_view
import ../ui/origin_badge

var failed = 0
template ck(cond: untyped) =
  if not (cond):
    inc failed
  check cond

proc queryAll(root: dom.Element; selector: cstring): seq[dom.Element]
  {.importjs: "Array.from(#.querySelectorAll(#))".}

suite "inline Flow variable chips never render empty dashed-border origin placeholders":
  test "unresolved placeholder origin summary is omitted from inline Flow chip":
    let r = WebRenderer()
    let boxes = planFlowValueChip("parallel", fvmAfter, 0, 1, "delta", "", "12")
    let chipEl = renderFlowVariableChip[WebRenderer, dom_api.Element](
      r, "parallel", "delta", boxes, 0, true, false, @[], FlowChipHandlers())
    let chipDom = cast[dom.Element](chipEl)
    dom.document.body.appendChild(chipDom)

    let placeholder = OriginSummary(
      terminatorKind: tkwUnknownSource,
      isPlaceholder: true,
      placeholderToken: some("tok-inline-1"))
    let prefs = defaultOriginPreferences()

    ck not shouldRenderInlineFlowOriginBadge(placeholder)
    if shouldRenderInlineFlowOriginBadge(placeholder):
      discard renderBadgeDom(chipDom, placeholder, prefs, iconOnly = true)

    ck chipDom.queryAll(cstring".ct-origin-badge").len == 0
    ck chipDom.queryAll(cstring".ct-origin-badge-placeholder").len == 0
    ck $chipDom.textContent == "delta12"

  test "resolved origin summary renders icon-only badge cleanly":
    let r = WebRenderer()
    let boxes = planFlowValueChip("parallel", fvmBeforeAndAfter, 0, 2, "sum", "10", "22")
    let chipEl = renderFlowVariableChip[WebRenderer, dom_api.Element](
      r, "parallel", "sum", boxes, 0, true, false, @[], FlowChipHandlers())
    let chipDom = cast[dom.Element](chipEl)
    dom.document.body.appendChild(chipDom)

    let resolved = OriginSummary(
      terminatorKind: tkwComputational,
      terminatorExpr: "a + b",
      hopCount: 2,
      isPlaceholder: false)
    let prefs = defaultOriginPreferences()

    ck shouldRenderInlineFlowOriginBadge(resolved)
    if shouldRenderInlineFlowOriginBadge(resolved):
      discard renderBadgeDom(chipDom, resolved, prefs, iconOnly = true)

    let badges = chipDom.queryAll(cstring".ct-origin-badge")
    ck badges.len == 1
    ck chipDom.queryAll(cstring".ct-origin-badge-placeholder").len == 0
    ck chipDom.queryAll(cstring".ct-origin-badge-icon-only").len == 1
    ck chipDom.queryAll(cstring".flow-dual-arrow").len == 1

  test "direct renderBadgeDom with placeholder + iconOnly always includes visible [?] text":
    let host = dom.document.createElement(cstring"div")
    dom.document.body.appendChild(host)
    let placeholder = OriginSummary(
      terminatorKind: tkwUnknownSource,
      isPlaceholder: true,
      placeholderToken: some("tok-history-1"))
    let badge = cast[dom.Element](renderBadgeDom(
      host, placeholder, defaultOriginPreferences(), iconOnly = true))
    let texts = badge.queryAll(cstring".ct-origin-badge-text")
    ck texts.len == 1
    ck $texts[0].textContent == "[?]"

if failed > 0:
  {.emit: "process.exitCode = 1;".}
