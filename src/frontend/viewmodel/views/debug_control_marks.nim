## views/debug_control_marks.nim
##
## The debugger toolbar's marks, as inline SVG that inherits the button's
## `color`.
##
## ## Why this module exists
##
## These twelve marks used to be twelve `.svg` files pulled in by
## `background-image` through `ct-images-*` variables that ONLY
## `default_dark_theme.styl` defined, each painting `#DDDDDD` — a near-white
## chosen for a dark background.
##
## Two things were wrong with that, and the second is worse than reported.
## The colour was inside the asset, so it could not follow a theme; and the
## white theme defined none of the twelve variables. Stylus passes an unknown
## identifier through as a bare literal rather than failing, so the built
## white stylesheet carried `background-image: ct-images-continue` — a
## declaration no browser can parse and every browser drops. Measured on the
## compiled CSS: 33 such declarations in the white theme, twelve of them this
## strip's. So the most-used control strip in the product did not render
## faint marks on that theme. It rendered twelve blank buttons.
##
## So the marks are drawn HERE, as SVG whose `fill`/`stroke` is
## `currentColor` — no colour in the file at all. The button
## already has a themed `color` (`components/button.styl`: the `-secondary`
## rule sets `colors-ui-text-primary-body-subtle`, `:hover` and
## `:focus-visible` raise it to `colors-ui-text-primary-body`, and `:disabled`
## drops it to `colors-ui-text-disabled-default`). Inheriting that colour is
## what gives the marks a themed appearance AND the enabled-versus-inert
## contrast treatment, with no second rule and no second asset.
##
## ## Two mark sets, and where each belongs
##
## * `ProductionControlMarks` (exported also as `ControlMarks`, the default
##   for every production surface — desktop, web/`noirstudio.dev`, GPUI, and
##   terminal graphics): CodeTracer's canonical twelve marks traced from the
##   production assets at `1b898556` (`93be377c^`), with 1-unit strokes,
##   `butt`/`miter` stepping corners, and their authored `16x16`, `17x17`,
##   `18x17`, and `16x17` viewBoxes. Replacement of any mark on the production
##   strip requires explicit artwork approval.
## * `ExperimentalTransportControlMarks`: the directional dot-and-arrow
##   transport grammar (mirror-symmetric reverse/forward pairs about `x = 8`,
##   depth on the vertical axis, time on the horizontal axis), refined to a
##   `1.1` stroke weight, crisp `butt`/`miter` ends, and compact `r = 1.3`
##   dots to match the production set's line weight and visual density. Scoped
##   exclusively to StoryBook and the CodeTracer IsoNim Editor comparison
##   review group (`DebugControlsTransportComparison`).

import std/strutils

# ---------------------------------------------------------------------------
# The marks
# ---------------------------------------------------------------------------

type
  ControlShape* = object
    ## One `<path>` of a mark.
    ##
    ## `stroked` picks which channel `currentColor` lands in, because the
    ## marks below are built two ways: the codicons are solid outlines
    ## (filled), and the drawn ones are strokes, sometimes over a filled dot.
    ## Neither ever names a colour — that is the whole point of this module —
    ## so the channel and the width are the only things that vary.
    ##
    ## `linecap`/`linejoin` are carried per-shape because the strip's stroked
    ## marks were not all drawn with the same ends. The asset files the
    ## stepping marks come from named neither, i.e. SVG's defaults — `butt`
    ## ends and `miter` corners — and a chevron given round ends instead is a
    ## visibly blunter mark at 16px. So the value travels with the shape rather
    ## than being a house style applied to all of them.
    d*: string
    stroked*: bool
    strokeWidth*: string
    linecap*: string
    linejoin*: string

  ControlMark* = object
    ## A mark, and the control it belongs on.
    ##
    ## `buttonId` is the element id in `isonim_debug_controls_view`, and
    ## `action` is the command that button sends. Keeping them in one record
    ## is what lets a check say "this glyph is on the control that sends this
    ## command" rather than "the bar has twelve glyphs" — a bar of twelve
    ## correct-looking buttons can still carry a mark on the wrong one, and
    ## that is invisible from the shapes alone.
    ##
    ## `viewBox` is per-mark because the strip's marks were not all drawn in
    ## the same box and are carried across verbatim rather than redrawn: the
    ## reset mark is `0 0 16 17`, the two step-in marks `0 0 17 17`, the two
    ## step-out marks `0 0 18 17`. Normalising them to 16 square would mean
    ## re-cutting the artwork, which is the designer's pass, not this one.
    ## `components/button.styl` sizes the mark by HEIGHT for the same reason —
    ## it is what `background-size: auto 1em` did for these files before.
    buttonId*: string
    action*: string
    viewBox*: string
    shapes*: seq[ControlShape]

const
  DefaultViewBox = "0 0 16 16"
  ExperimentalStrokeWidth* = "1.1"
    ## Refined stroke weight (1.0–1.2 px range) for experimental transport
    ## marks so their line weight matches `ProductionControlMarks`.

func filled(d: string): ControlShape =
  ControlShape(d: d, stroked: false)
func stroked(d: string; width = "1.6"; cap = "round"; join = "round"):
    ControlShape =
  ControlShape(d: d, stroked: true, strokeWidth: width,
               linecap: cap, linejoin: join)
func drawn(d: string; width = "1"): ControlShape =
  ## A stroke from one of the production asset files: SVG's defaults (`butt`
  ## ends and `miter` corners).
  stroked(d, width, cap = "butt", join = "miter")
func expLine(d: string): ControlShape =
  ## A stroke of the experimental transport marks, matched to the production
  ## icons' fine stroke weight and crisp `butt`/`miter` terminals.
  stroked(d, ExperimentalStrokeWidth, cap = "butt", join = "miter")

const
  # -------------------------------------------------------------------------
  # Shared history and reset marks (identical across both sets)
  # -------------------------------------------------------------------------
  HistoryBackPath = "M11.5 15L4.5 8L11.5 1"
  HistoryForwardPath = "M4.5 1L11.5 8L4.5 15"

  ResetOperationArrowPath = "M9.38451 0.379639L12.6153 3.14882L9.38451 5.918" &
    "01M12.6153 3.14882H8"
  ResetOperationArcPath = "M14 9.14907C14 12.4627 11.3138 15.149 8.00011 15." &
    "149C4.68646 15.149 2.00021 12.4627 2.00021 9.14907C2.00021 5.83542 4.68" &
    "646 3.14917 8.00011 3.14917"

  # -------------------------------------------------------------------------
  # Production marks (noirstudio.dev / 1b898556 canonical geometry)
  # -------------------------------------------------------------------------
  ContinueDotPath = "M8 12C9.10457 12 10 12.8954 10 14C10 15.1046 9.10457 1" &
    "6 8 16C6.89543 16 6 15.1046 6 14C6 12.8954 6.89543 12 8 12Z"
  ContinueChevronPath = "M1.4375 1.3125L8 6L11.2812 3.65625L14.5625 1.3125"

  ReverseContinueDotPath = "M8 4C9.10457 4 10 3.10457 10 2C10 0.89543 9.1045" &
    "7 -7.8281e-08 8 -1.74846e-07C6.89543 -2.7141e-07 6 0.89543 6 2C6 3.104" &
    "57 6.89543 4 8 4Z"
  ReverseContinueChevronPath = "M14.5625 14.6875L8 10L4.71875 12.3437L1.4375" &
    " 14.6875"

  NextRulePath = "M1.5 14.3438H14.5"
  NextChevronPath = "M1.4375 1.65619L8 6.34369L11.2812 3.99994L14.5625 1.656" &
    "19"

  ReverseNextRulePath = "M1.5 1.65625H14.5"
  ReverseNextChevronPath = "M1.4375 14.3438L8 9.65625L11.2812 12L14.5625 14." &
    "3437"

  StepInArrowPath = "M9.61338 14.4643L14.2933 9.49477L3.29443 9.49477C1.7672" &
    "4 9.49477 0.500001 8.34078 0.500001 6.92303L0.500001 9.17912e-06"
  StepInBoxPath = "M4.68835 0.929139H15.5A0.5 0.5 0 0 1 16 1.429139V5.42914" &
    "A0.5 0.5 0 0 1 15.5 5.92914H4.68835A0.5 0.5 0 0 1 4.18835 5.42914V1.42" &
    "9139A0.5 0.5 0 0 1 4.68835 0.929139Z"

  ReverseStepInArrowPath = "M6.88662 0.342773L2.20669 5.3123H13.2056C14.7328" &
    " 5.3123 16 6.46628 16 7.88404V14.8071"
  ReverseStepInBoxPath = "M1 8.87793H11.8116A0.5 0.5 0 0 1 12.3116 9.37793V1" &
    "3.3779A0.5 0.5 0 0 1 11.8116 13.8779H1A0.5 0.5 0 0 1 0.5 13.3779V9.377" &
    "93A0.5 0.5 0 0 1 1 8.87793Z"

  StepOutArrowPath = "M7.09078 0.349609L2.2299 5.31913H13.654C15.2403 5.3191" &
    "3 16.5565 6.47312 16.5565 7.89088V14.8139"
  StepOutBoxPath = "M1 8.24274H12.307A1 1 0 0 1 13.307 9.24274V13.38444A1 1 " &
    "0 0 1 12.307 14.38444H1A1 1 0 0 1 0 13.38444V9.24274A1 1 0 0 1 1 8.242" &
    "74Z"

  ReverseStepOutArrowPath = "M9.96574 14.4643L14.8266 9.49477L3.40248 9.4947" &
    "7C1.81624 9.49477 0.500001 8.34078 0.500001 6.92303L0.500001 9.17912e-06"
  ReverseStepOutBoxPath = "M4.74939 0.42947H16.05639A1 1 0 0 1 17.05639 1.42" &
    "947V5.57117A1 1 0 0 1 16.05639 6.57117H4.74939A1 1 0 0 1 3.74939 5.571" &
    "17V1.42947A1 1 0 0 1 4.74939 0.42947Z"

  RunToEntryRulePaths = ["M16 14L5.33333 14", "M16 11L5.33333 11",
                         "M16 8H8.88889", "M16 5L5.33333 5",
                         "M16 2L5.33333 2"]
  RunToEntryTrianglePath = "M7.46011e-07 4.83221L5.33336 7.91627L-9.01353e-0" &
    "7 11.0003"

  # -------------------------------------------------------------------------
  # Experimental transport marks (StoryBook & IsoNim Editor review group only)
  # -------------------------------------------------------------------------
  ExpNextArcPath = "M3 9.5C3 3.5 13 3.5 13 9.5"
  ExpReverseNextArcPath = "M13 9.5C13 3.5 3 3.5 3 9.5"
  ExpNextHeadPath = "M10.75 7.5L13 9.75L15.25 7.5"
  ExpReverseNextHeadPath = "M5.25 7.5L3 9.75L0.75 7.5"
  ExpNextDotPath = "M8 11.9C8.718 11.9 9.3 12.482 9.3 13.2C9.3 13.918 8.718 14.5 8 14.5C7.282 14.5 6.7 13.918 6.7 13.2C6.7 12.482 7.282 11.9 8 11.9Z"
  ExpReverseNextDotPath = "M8 11.9C7.282 11.9 6.7 12.482 6.7 13.2C6.7 13.918 7.282 14.5 8 14.5C8.718 14.5 9.3 13.918 9.3 13.2C9.3 12.482 8.718 11.9 8 11.9Z"
  ExpStepInArrowPath = "M2.5 3H11V10"
  ExpReverseStepInArrowPath = "M13.5 3H5V10"
  ExpStepInHeadPath = "M8.75 7.75L11 10L13.25 7.75"
  ExpReverseStepInHeadPath = "M7.25 7.75L5 10L2.75 7.75"
  ExpStepInDotPath = "M11 11.9C11.718 11.9 12.3 12.482 12.3 13.2C12.3 13.918 11.718 14.5 11 14.5C10.282 14.5 9.7 13.918 9.7 13.2C9.7 12.482 10.282 11.9 11 11.9Z"
  ExpReverseStepInDotPath = "M5 11.9C4.282 11.9 3.7 12.482 3.7 13.2C3.7 13.918 4.282 14.5 5 14.5C5.718 14.5 6.3 13.918 6.3 13.2C6.3 12.482 5.718 11.9 5 11.9Z"
  ExpStepOutArrowPath = "M6.5 13.2H11V3.5"
  ExpReverseStepOutArrowPath = "M9.5 13.2H5V3.5"
  ExpStepOutHeadPath = "M8.75 5.75L11 3.5L13.25 5.75"
  ExpReverseStepOutHeadPath = "M7.25 5.75L5 3.5L2.75 5.75"
  ExpStepOutDotPath = "M4 11.9C4.718 11.9 5.3 12.482 5.3 13.2C5.3 13.918 4.718 14.5 4 14.5C3.282 14.5 2.7 13.918 2.7 13.2C2.7 12.482 3.282 11.9 4 11.9Z"
  ExpReverseStepOutDotPath = "M12 11.9C11.282 11.9 10.7 12.482 10.7 13.2C10.7 13.918 11.282 14.5 12 14.5C12.718 14.5 13.3 13.918 13.3 13.2C13.3 12.482 12.718 11.9 12 11.9Z"
  ExpContinueBarPath = "M3.5 3V13"
  ExpReverseContinueBarPath = "M12.5 3V13"
  ExpContinueTrianglePath = "M6.5 3.5L13 8L6.5 12.5Z"
  ExpReverseContinueTrianglePath = "M9.5 3.5L3 8L9.5 12.5Z"
  ExpRunToEntryBarPath = "M2.5 3V13"
  ExpRunToEntryTrianglePaths = ["M8.5 3.5L4 8L8.5 12.5Z", "M13.5 3.5L9 8L13.5 12.5Z"]

const ProductionControlMarks*: seq[ControlMark] = @[
  ControlMark(buttonId: "history-back-image", action: "history-back",
              viewBox: DefaultViewBox,
              shapes: @[stroked(HistoryBackPath, "1")]),
  ControlMark(buttonId: "history-forward-image", action: "history-forward",
              viewBox: DefaultViewBox,
              shapes: @[stroked(HistoryForwardPath, "1")]),
  ControlMark(buttonId: "reverse-next-image", action: "reverse-next",
              viewBox: DefaultViewBox,
              shapes: @[drawn(ReverseNextRulePath),
                        drawn(ReverseNextChevronPath)]),
  ControlMark(buttonId: "next-image", action: "next",
              viewBox: DefaultViewBox,
              shapes: @[drawn(NextRulePath), drawn(NextChevronPath)]),
  ControlMark(buttonId: "reverse-step-in-image", action: "reverse-step-in",
              viewBox: "0 0 17 17",
              shapes: @[drawn(ReverseStepInArrowPath),
                        drawn(ReverseStepInBoxPath)]),
  ControlMark(buttonId: "step-in-image", action: "step-in",
              viewBox: "0 0 17 17",
              shapes: @[drawn(StepInArrowPath), drawn(StepInBoxPath)]),
  ControlMark(buttonId: "reverse-step-out-image", action: "reverse-step-out",
              viewBox: "0 0 18 17",
              shapes: @[drawn(ReverseStepOutArrowPath),
                        filled(ReverseStepOutBoxPath)]),
  ControlMark(buttonId: "step-out-image", action: "step-out",
              viewBox: "0 0 18 17",
              shapes: @[drawn(StepOutArrowPath), filled(StepOutBoxPath)]),
  ControlMark(buttonId: "reverse-continue-image", action: "reverse-continue",
              viewBox: DefaultViewBox,
              shapes: @[filled(ReverseContinueDotPath),
                        drawn(ReverseContinueChevronPath)]),
  ControlMark(buttonId: "continue-image", action: "continue",
              viewBox: DefaultViewBox,
              shapes: @[filled(ContinueDotPath),
                        drawn(ContinueChevronPath)]),
  ControlMark(buttonId: "run-to-entry-image", action: "run-to-entry",
              viewBox: DefaultViewBox,
              shapes: @[drawn(RunToEntryRulePaths[0]),
                        drawn(RunToEntryRulePaths[1]),
                        drawn(RunToEntryRulePaths[2]),
                        drawn(RunToEntryRulePaths[3]),
                        drawn(RunToEntryRulePaths[4]),
                        filled(RunToEntryTrianglePath)]),
  ControlMark(buttonId: "reset-operation-image", action: "reset-operation",
              viewBox: "0 0 16 17",
              shapes: @[stroked(ResetOperationArrowPath, "1"),
                        stroked(ResetOperationArcPath, "1")]),
]
  ## Canonical production debugger control marks (`noirstudio.dev` / `1b898556`).

const ControlMarks*: seq[ControlMark] = ProductionControlMarks
  ## Default debugger control strip used by every production CodeTracer surface.

const ExperimentalTransportControlMarks*: seq[ControlMark] = @[
  ControlMark(buttonId: "history-back-image", action: "history-back",
              viewBox: DefaultViewBox,
              shapes: @[stroked(HistoryBackPath, "1")]),
  ControlMark(buttonId: "history-forward-image", action: "history-forward",
              viewBox: DefaultViewBox,
              shapes: @[stroked(HistoryForwardPath, "1")]),
  ControlMark(buttonId: "reverse-next-image", action: "reverse-next",
              viewBox: DefaultViewBox,
              shapes: @[expLine(ExpReverseNextArcPath),
                        expLine(ExpReverseNextHeadPath),
                        filled(ExpReverseNextDotPath)]),
  ControlMark(buttonId: "next-image", action: "next",
              viewBox: DefaultViewBox,
              shapes: @[expLine(ExpNextArcPath),
                        expLine(ExpNextHeadPath),
                        filled(ExpNextDotPath)]),
  ControlMark(buttonId: "reverse-step-in-image", action: "reverse-step-in",
              viewBox: DefaultViewBox,
              shapes: @[expLine(ExpReverseStepInArrowPath),
                        expLine(ExpReverseStepInHeadPath),
                        filled(ExpReverseStepInDotPath)]),
  ControlMark(buttonId: "step-in-image", action: "step-in",
              viewBox: DefaultViewBox,
              shapes: @[expLine(ExpStepInArrowPath),
                        expLine(ExpStepInHeadPath),
                        filled(ExpStepInDotPath)]),
  ControlMark(buttonId: "reverse-step-out-image", action: "reverse-step-out",
              viewBox: DefaultViewBox,
              shapes: @[expLine(ExpReverseStepOutArrowPath),
                        expLine(ExpReverseStepOutHeadPath),
                        filled(ExpReverseStepOutDotPath)]),
  ControlMark(buttonId: "step-out-image", action: "step-out",
              viewBox: DefaultViewBox,
              shapes: @[expLine(ExpStepOutArrowPath),
                        expLine(ExpStepOutHeadPath),
                        filled(ExpStepOutDotPath)]),
  ControlMark(buttonId: "reverse-continue-image", action: "reverse-continue",
              viewBox: DefaultViewBox,
              shapes: @[expLine(ExpReverseContinueBarPath),
                        filled(ExpReverseContinueTrianglePath)]),
  ControlMark(buttonId: "continue-image", action: "continue",
              viewBox: DefaultViewBox,
              shapes: @[expLine(ExpContinueBarPath),
                        filled(ExpContinueTrianglePath)]),
  ControlMark(buttonId: "run-to-entry-image", action: "run-to-entry",
              viewBox: DefaultViewBox,
              shapes: @[expLine(ExpRunToEntryBarPath),
                        filled(ExpRunToEntryTrianglePaths[0]),
                        filled(ExpRunToEntryTrianglePaths[1])]),
  ControlMark(buttonId: "reset-operation-image", action: "reset-operation",
              viewBox: "0 0 16 17",
              shapes: @[stroked(ResetOperationArrowPath, "1"),
                        stroked(ResetOperationArcPath, "1")]),
]
  ## Experimental directional dot-and-arrow transport marks (`1.1` stroke
  ## weight), scoped exclusively to StoryBook and the CodeTracer IsoNim Editor
  ## comparison review group until replacement artwork is approved.

const ControlMarkCount* = 12
  ## How many marks this bar has, stated independently of `ControlMarks`.

const MarkClass* = "ct-control-mark"
  ## The class `components/button.styl` sizes these with.

func markFor*(action: string;
              marks: openArray[ControlMark] = ProductionControlMarks): ControlMark =
  ## The mark for `action` in `marks` (defaulting to `ProductionControlMarks`),
  ## or a mark with an empty `buttonId` if the bar has no such control.
  for m in marks:
    if m.action == action:
      return m
  ControlMark()

func svgMarkup*(m: ControlMark): string =
  ## The mark as an SVG fragment.
  var parts = newSeq[string]()
  parts.add "<svg class=\"" & MarkClass & "\" viewBox=\"" & m.viewBox &
    "\" data-mark=\"" & m.action & "\" aria-hidden=\"true\" " &
    "focusable=\"false\" xmlns=\"http://www.w3.org/2000/svg\">"
  for s in m.shapes:
    if s.stroked:
      parts.add "<path d=\"" & s.d & "\" fill=\"none\" " &
        "stroke=\"currentColor\" stroke-width=\"" & s.strokeWidth & "\" " &
        "stroke-linecap=\"" & s.linecap & "\" " &
        "stroke-linejoin=\"" & s.linejoin & "\"" &
        (if s.linejoin == "miter": " stroke-miterlimit=\"10\"" else: "") & "/>"
    else:
      parts.add "<path d=\"" & s.d & "\" fill=\"currentColor\"/>"
  parts.add "</svg>"
  parts.join("")

proc renderControlMark*[R, N](r: R; m: ControlMark): N =
  ## The mark as SVG elements, through any IsoNim renderer.
  mixin createElement, setAttribute, appendChild
  result = r.createElement("svg")
  r.setAttribute(result, "class", MarkClass)
  r.setAttribute(result, "viewBox", m.viewBox)
  r.setAttribute(result, "aria-hidden", "true")
  r.setAttribute(result, "focusable", "false")
  r.setAttribute(result, "data-mark", m.action)
  for s in m.shapes:
    let p = r.createElement("path")
    r.setAttribute(p, "d", s.d)
    if s.stroked:
      r.setAttribute(p, "fill", "none")
      r.setAttribute(p, "stroke", "currentColor")
      r.setAttribute(p, "stroke-width", s.strokeWidth)
      r.setAttribute(p, "stroke-linecap", s.linecap)
      r.setAttribute(p, "stroke-linejoin", s.linejoin)
      if s.linejoin == "miter":
        r.setAttribute(p, "stroke-miterlimit", "10")
    else:
      r.setAttribute(p, "fill", "currentColor")
    r.appendChild(result, p)

proc findDescendantById*[R, N](r: R; root: N; id: string): N =
  ## The first element under `root` (depth first, `root` excluded) whose id
  ## is `id`, or nil: `querySelector("#" & id)` through any renderer that
  ## walks elements (`firstElementChild` / `nextElementSibling`).
  mixin firstElementChild, nextElementSibling, isNilNode, getAttribute
  var child = r.firstElementChild(root)
  while not r.isNilNode(child):
    if r.getAttribute(child, "id") == id: return child
    let found = findDescendantById(r, child, id)
    if not r.isNilNode(found): return found
    child = r.nextElementSibling(child)
  child

proc attachControlMarksTo*[R, N](r: R; panel: N): int {.discardable.} =
  ## Put every mark in `ControlMarks` on its button under `panel`, through
  ## any IsoNim renderer, and answer how many were placed: the browser's
  ## `attachControlMarks` below, for a native renderer that draws inline SVG
  ## (the toolbar asks `drawsInlineSvg`). Each mark is its button's first
  ## element, before `.custom-tooltip`, as the browser places it. Scoped to
  ## `panel` for the reason the browser's lookup is.
  mixin firstElementChild, isNilNode, appendChild, insertBefore
  for m in ControlMarks:
    let button = findDescendantById(r, panel, m.buttonId)
    if r.isNilNode(button): continue
    let mark = renderControlMark[R, N](r, m)
    let existing = r.firstElementChild(button)
    if r.isNilNode(existing): r.appendChild(button, mark)
    else: r.insertBefore(button, mark, existing)
    inc result

# ---------------------------------------------------------------------------
# Attaching the marks to a rendered toolbar
# ---------------------------------------------------------------------------

when defined(js):
  import isonim/web/dom_api as isonim_dom

  const SvgNamespace = "http://www.w3.org/2000/svg"

  proc createElementNS(d: isonim_dom.Document; ns, tag: cstring):
      isonim_dom.Element {.importcpp: "#.createElementNS(#, #)".}

  proc querySelector(e: isonim_dom.Element; sel: cstring): isonim_dom.Element
    {.importcpp: "#.querySelector(#)".}

  proc firstElementChild(e: isonim_dom.Element): isonim_dom.Element
    {.importcpp: "#.firstElementChild".}

  proc removeElement(e: isonim_dom.Element) {.importcpp: "#.remove()".}

  proc consoleError(msg: cstring) {.importjs: "console.error(#)".}

  proc buildMark(m: ControlMark): isonim_dom.Element =
    ## Build one mark as real namespaced SVG nodes.
    let svg = isonim_dom.document.createElementNS(cstring(SvgNamespace),
                                                 cstring"svg")
    svg.setAttribute(cstring"class", cstring(MarkClass))
    svg.setAttribute(cstring"viewBox", cstring(m.viewBox))
    svg.setAttribute(cstring"aria-hidden", cstring"true")
    svg.setAttribute(cstring"focusable", cstring"false")
    svg.setAttribute(cstring"data-mark", cstring(m.action))
    for s in m.shapes:
      let p = isonim_dom.document.createElementNS(cstring(SvgNamespace),
                                                  cstring"path")
      p.setAttribute(cstring"d", cstring(s.d))
      if s.stroked:
        p.setAttribute(cstring"fill", cstring"none")
        p.setAttribute(cstring"stroke", cstring"currentColor")
        p.setAttribute(cstring"stroke-width", cstring(s.strokeWidth))
        p.setAttribute(cstring"stroke-linecap", cstring(s.linecap))
        p.setAttribute(cstring"stroke-linejoin", cstring(s.linejoin))
        if s.linejoin == "miter":
          p.setAttribute(cstring"stroke-miterlimit", cstring"10")
      else:
        p.setAttribute(cstring"fill", cstring"currentColor")
      svg.appendChild(p)
    svg

  proc attachControlMarks*(panel: isonim_dom.Element;
                           marks: openArray[ControlMark] = ProductionControlMarks): int {.discardable.} =
    ## Attach every mark in `marks` (defaulting to `ProductionControlMarks`)
    ## onto its button inside `panel`, replacing an existing `.ct-control-mark`
    ## if present (used by StoryBook / IsoNim Editor comparison stories), and
    ## answer how many were placed.
    var placed = 0
    for m in marks:
      let btn = panel.querySelector(cstring("#" & m.buttonId))
      if btn.isNil:
        continue
      var existing = btn.firstElementChild
      if not existing.isNil and
         existing.getAttribute(cstring"class") == cstring(MarkClass):
        existing.removeElement()
        existing = btn.firstElementChild
      if existing.isNil:
        btn.appendChild(buildMark(m))
      else:
        discard btn.insertBefore(buildMark(m), existing)
      inc placed
    if placed != ControlMarkCount:
      consoleError(cstring("debug controls: attached " & $placed & " of " &
                           $ControlMarkCount & " marks — the toolbar is " &
                           "missing a glyph"))
    placed
