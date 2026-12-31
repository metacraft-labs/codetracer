## test_tui_visual_polish.nim — Unit tests for all TUI visual & functional
## upgrades:
##   1. Desktop-parity graphical Top Bar (CodeTracer logo, all 14 Desktop
##      debugger controls, aspect-corrected Kitty/Sixel icon rendering)
##   2. Graphical Kitty/Sixel 2-Row 3-Scrubber Precision Deck (Coarse + Fine +
##      Precision time-window slider + graphical transport strip + Unicode fallback)
##   3. Upgraded CSS & Shader (GLSL/WGSL) syntax highlighting across Source and
##      Shader Debug
##   4. Shader Debug Variables & Registers rendered with real Variables-panel
##      `tree_node` controls

import std/[strutils, unittest]

import ../app/views/top_bar
import ../app/views/frame_viewer
import ../app/views/visual_replay_panes
import ../app/views/source_pane
import ../app/views/styled_row
import ../../viewmodel/syntax/lexical
import ../app/syntax/highlighter
import ../app/theme/roles
import ../app/theme/image_capability
import ../app/theme/capabilities
import ../host/control_icons
import ../host/scrubber_graphics
import ../../../common/terminal_graphics/[raster, tiers]
import codetracer_embed

suite "1. Desktop-parity graphical Top Bar":
  test "includes all 14 Desktop debugger buttons in exact Desktop order at 200 and 80 cols":
    var m = TopBarModel(
      icons: imGraphics,
      graphicsDrawn: true,
      controlsEnabled: newSeq[bool](TransportControls.len),
      stopEnabled: true,
      historyBackEnabled: true,
      historyForwardEnabled: true,
      resetOperationEnabled: true,
      runTestsEnabled: true)
    for w in [200, 80]:
      let lay = topBarLayout(m, w)
      check lay.effectiveIcons == imGraphics
      check lay.shownControls.len == TransportControls.len
      check lay.omnibarField
      let menuSeg = lay.segmentOf(tpMenuButton)
      let hbSeg = lay.segmentOf(tpHistoryBack)
      let hfSeg = lay.segmentOf(tpHistoryForward)
      let firstCtrl = lay.segmentOf(tpControl, 0)
      let lastCtrl = lay.segmentOf(tpControl, TransportControls.high)
      let roSeg = lay.segmentOf(tpResetOperation)
      let rtSeg = lay.segmentOf(tpRunTests)
      let stopSeg = lay.segmentOf(tpStop)
      check menuSeg.col >= 0
      check hbSeg.col > menuSeg.col
      check hfSeg.col > hbSeg.col
      check firstCtrl.col > hfSeg.col
      check roSeg.col > lastCtrl.col
      check rtSeg.col > roSeg.col
      check stopSeg.col > rtSeg.col

  test "graphical mode replaces hamburger glyph with blank cells + CodeTracer logo & aspect-corrected Kitty/Sixel icons":
    var m = TopBarModel(
      icons: imGraphics,
      graphicsDrawn: true,
      controlsEnabled: newSeq[bool](TransportControls.len),
      stopEnabled: true,
      historyBackEnabled: true,
      historyForwardEnabled: false,
      resetOperationEnabled: true,
      runTestsEnabled: true)
    let lay = topBarLayout(m, 180)
    var g = newStyledGrid(180, 1)
    paintTopBar(g, m, lay)
    let menuSeg = lay.segmentOf(tpMenuButton)
    let row0 = g.rowText(0)
    check not row0.contains(MenuButtonGlyph)
    check row0[menuSeg.col ..< menuSeg.col + menuSeg.width] == spaces(menuSeg.width)

    # Kitty emission with 4K cell metrics (16x34 -> aspect-corrected canvas, c=3, r=1)
    var state: ControlIconState
    let extra = ExtraControlStates(historyBack: true, historyForward: false,
                                   resetOperation: true, runTests: true, stop: true)
    let kittyBytes = controlIconBytes(state, lay, m.controlsEnabled,
                                      "#f3f3f3", "#6f7782",
                                      extra = extra, logoInk = "#f3f3f3",
                                      cellWidthPx = 16, cellHeightPx = 34,
                                      protocol = ipKitty)
    check kittyBytes.contains("i=" & $LogoImageId & ",")
    check kittyBytes.contains("i=" & $extraIconImageId(iiEnabled, eikHistoryBack) & ",")
    check kittyBytes.contains("i=" & $extraIconImageId(iiDisabled, eikHistoryForward) & ",")
    check kittyBytes.contains("i=" & $extraIconImageId(iiEnabled, eikResetOperation) & ",")
    check kittyBytes.contains("i=" & $extraIconImageId(iiEnabled, eikRunTests) & ",")
    check kittyBytes.contains("i=" & $extraIconImageId(iiEnabled, eikStop) & ",")
    check kittyBytes.contains(",c=3,r=1,")
    # Unchanged frame sends zero bytes
    check controlIconBytes(state, lay, m.controlsEnabled, "#f3f3f3", "#6f7782",
                           extra = extra, logoInk = "#f3f3f3",
                           cellWidthPx = 16, cellHeightPx = 34,
                           protocol = ipKitty) == ""

    # Sixel emission
    var sixelState: ControlIconState
    let sixelBytes = controlIconBytes(sixelState, lay, m.controlsEnabled,
                                      "#f3f3f3", "#6f7782",
                                      extra = extra, logoInk = "#f3f3f3",
                                      cellWidthPx = 10, cellHeightPx = 20,
                                      protocol = ipSixel)
    check sixelBytes.contains("\x1bPq")

    # Logo and extra marks actually draw non-transparent pixels with padding
    let logo = logoImage(rgb(243, 243, 243), 68, 48)
    var opaqueCount = 0
    for i in countup(3, logo.pixels.high, 4):
      if logo.pixels[i] > 128'u8: inc opaqueCount
    check opaqueCount > 100
    # Top row of pixels must be transparent (balanced breathing margin)
    var topRowOpaque = 0
    for x in 0 ..< logo.width:
      if logo.pixels[(x * 4) + 3] > 0'u8: inc topRowOpaque
    check topRowOpaque == 0

  test "the terminal logo is the desktop's brand mark, byte for byte":
    # The TUI keeps its own copy of the logo path; it went stale once when the
    # brand mark changed (2026-12) and only the desktop file was updated.
    const desktopLogo = staticRead("../../../public/resources/menu/ct_logo_dark.svg")
    check desktopLogo.contains("viewBox=\"" & CodeTracerLogoViewBox & "\"")
    check desktopLogo.contains(" d=\"" & CodeTracerLogoPath & "\"")

suite "2. Graphical 2-Row 3-Scrubber Precision Deck":
  proc makeVideoModel(proto: ImageProtocol): FrameViewerModel =
    result = initFrameViewerModel()
    result.pane = true
    result.frameCount = 240
    result.frameIndex = 120
    result.drawCount = 6
    result.drawInFrame = 2
    result.sceneMarks = @[0, 60, 120, 180]
    result.frameWords = "Frame 120 / 239"
    result.drawWords = "Draw 3 / 6"
    result.sourceWidth = 128
    result.sourceHeight = 72
    result.raster = initRgbaImage(128, 72, newSeq[byte](128 * 72 * 4))
    result.hasRaster = true
    result.capability = ImageCapability(
      tier: (if proto in {ipKitty, ipSixel}: itProtocol else: itHalfBlock),
      protocol: proto,
      cellAspect: CellAspect(widthPx: 14, heightPx: 30, source: casReported))

  test "2-row layout has Coarse on Row 1 and Fine + Precision (not Zoom) on Row 2":
    let m = makeVideoModel(ipKitty)
    let area = CellArea(col: 0, row: 0, width: 100, height: 24)
    var g = newStyledGrid(100, 24)
    let sc = paintFrameViewer(g, area, m)
    check sc.graphicalControls
    check sc.transportRow == sc.scrubberRow - 1
    check sc.precisionScrubberRow == sc.scrubberRow + 1
    check sc.zoomSliderRow == sc.precisionScrubberRow
    check sc.drawScrubberRow == sc.precisionScrubberRow + 1
    check sc.precisionScrubberWidth > 10
    check sc.zoomSliderWidth > 5
    check sc.precisionStepBackCol >= 0 and sc.precisionStepFwdCol > sc.precisionStepBackCol
    let row2Text = g.rowText(sc.precisionScrubberRow)
    check "Fine" in row2Text
    check "Precision" in row2Text
    check "Zoom" notin row2Text

    # Precision window narrows as precisionZoom increases
    var wideM = m
    wideM.precisionZoom = 0.0
    wideM.precisionZoomSet = true
    var tightM = m
    tightM.precisionZoom = 1.0
    tightM.precisionZoomSet = true
    let wWide = wideM.precisionWindow()
    let wTight = tightM.precisionWindow()
    check (wWide.lastFrame - wWide.firstFrame) == 239
    check (wTight.lastFrame - wTight.firstFrame) < 12
    # Precision scrubber maps columns within [firstFrame..lastFrame]
    let fLeft = tightM.precisionFrameAtColumn(area, sc.precisionScrubberCol)
    let fRight = tightM.precisionFrameAtColumn(area, sc.precisionScrubberCol +
                                               sc.precisionScrubberWidth - 1)
    check fLeft == wTight.firstFrame
    check fRight == wTight.lastFrame

  test "scrubberGraphicsBytes emits Kitty and Sixel strips and caches unchanged frames":
    let m = makeVideoModel(ipKitty)
    let area = CellArea(col: 0, row: 0, width: 100, height: 24)
    var g = newStyledGrid(100, 24)
    let sc = paintFrameViewer(g, area, m)
    var gfx: ScrubberGraphicsState
    let bytes = scrubberGraphicsBytes(gfx, sc, m, "#f3f3f3", "#6f7782", dark = true)
    check bytes.contains("i=" & $ScrubberImageIdCoarse & ",")
    check bytes.contains("i=" & $ScrubberImageIdPrecision & ",")
    check bytes.contains("i=" & $ScrubberImageIdZoom & ",")
    check bytes.contains("i=" & $ScrubberImageIdDraw & ",")
    check bytes.contains("i=" & $ScrubberImageIdTransport & ",")
    # Unchanged frame sends zero bytes
    check scrubberGraphicsBytes(gfx, sc, m, "#f3f3f3", "#6f7782", dark = true) == ""

    # Sixel fallback path
    let ms = makeVideoModel(ipSixel)
    var gs = newStyledGrid(100, 24)
    let scs = paintFrameViewer(gs, area, ms)
    var sixelGfx: ScrubberGraphicsState
    let sbytes = scrubberGraphicsBytes(sixelGfx, scs, ms, "#f3f3f3", "#6f7782")
    check sbytes.contains("\x1bPq")

  test "non-graphical fallback uses refined Unicode without ugly ASCII brackets":
    let m = makeVideoModel(ipNone)
    let area = CellArea(col: 0, row: 0, width: 100, height: 24)
    var g = newStyledGrid(100, 24)
    let sc = paintFrameViewer(g, area, m)
    check not sc.graphicalControls
    let tRow = g.rowText(sc.transportRow)
    check "[|<]" notin tRow and "[Play]" notin tRow
    check "▶" in tRow and "⏮" in tRow
    check "━" in g.rowText(sc.scrubberRow) or "─" in g.rowText(sc.scrubberRow)

suite "3. Upgraded CSS & Shader syntax highlighting":
  test "CSS files tokenize selectors, properties, functions, hex colors, units, strings and comments distinctly":
    check lexerForPath("src/styles/app.css") == lxCss
    check lexerForPath("theme.scss") == lxCss
    check lexerForPath("shaders/composite.frag") == lxShader
    check lexerForPath("shaders/pass.wgsl") == lxShader
    let cssLines = @[
      "/* Glass card surface */",
      ".card-panel:hover, #hero-shell {",
      "  background-color: rgba(79, 70, 229, 0.46);",
      "  backdrop-filter: blur(12px);",
      "  border-radius: 4px;",
      "  color: #4f46e5;",
      "  font-family: \"SpaceGrotesk\", sans-serif !important;",
      "}",
    ]
    var ctx = initialContext(lxCss)
    var classes: set[TokenClass] = {}
    for line in cssLines:
      for run in tokenRuns(lxCss, line, ctx):
        classes.incl run.class
    check tcComment in classes
    check tcMetatag in classes       # .card-panel
    check tcNamespace in classes     # :hover
    check tcType in classes          # #hero-shell
    check tcAttributeName in classes # background-color, backdrop-filter, border-radius
    check tcFunction in classes      # rgba(), blur()
    check tcNumber in classes        # 79, 0.46, 12px, 4px
    check tcRegexp in classes        # #4f46e5
    check tcString in classes        # "SpaceGrotesk"
    check tcKeyword in classes       # !important

suite "4. Shader Debug syntax highlighting + real Variables panel controls":
  test "Shader Debug highlights GLSL & CSS source and renders Variables via tree_node":
    let m = ShaderDebugPaneModel(
      loaded: true,
      hasInfo: true,
      context: "Pixel 128, 72 frame 30 draw 4 GEID 402",
      stage: "fragment / main",
      step: "Step 3 / 8",
      stepIndex: 2,
      stepCount: 8,
      currentLine: 4,
      instruction: "vec4 lit = mix(baseColor, accent, 0.46);",
      sourceLines: @[
        "#version 450 core",
        "uniform vec4 uAccent;",
        "void main() {",
        "  vec4 lit = mix(baseColor, uAccent, 0.46);",
        "  gl_FragColor = vec4(lit.rgb, 1.0);",
        "}",
      ],
      variables: @[
        ShaderValueRow(name: "baseColor", valueType: "vec4",
                       value: "vec4(0.18, 0.22, 0.34, 1.00)"),
        ShaderValueRow(name: "lit", valueType: "vec4",
                       value: "vec4(0.31, 0.27, 0.90, 1.00)", modified: true),
        ShaderValueRow(name: "alpha", valueType: "float", value: "0.46"),
      ],
      registers: @[
        ShaderValueRow(name: "r0", valueType: "vec4",
                       value: "(0.31, 0.27, 0.90, 1.00)"),
      ],
      selectedVar: "lit",
      expandedVars: @["lit"])
    var g = newStyledGrid(84, 24)
    let sc = paintShaderDebug(g, CellArea(col: 0, row: 0, width: 84, height: 24), m)
    check sc.syntaxLexer == lxShader
    check sc.highlightedTokens >= 12
    check sc.variableRowsPainted >= 8 # 3 vars + 4 expanded children of `lit` + 1 reg
    check sc.currentRow >= sc.sourceTop
    # Active step line preserves syntax foregrounds while carrying execution background
    var sawExecBgWithSyntaxFg = false
    for span in g.rowSpansIn(sc.currentRow, 0, 84):
      if span.style.surface == srLineExecution and
         span.style.role in {srSyntaxType, srSyntaxFunction, srSyntaxNumber}:
        sawExecBgWithSyntaxFg = true
    check sawExecBgWithSyntaxFg
    # Variables panel controls: category tags L / R and expander ▼ / ▶ present
    let joined = sc.painted.join("\n")
    check "VARIABLES" in joined and "REGISTERS" in joined
    check "▼" in joined and "▶" in joined
    check ".x" in joined or ".r" in joined
    check "L " in joined and (categoryTag(vcRegister) & " ") in joined

  test "Shader Debug auto-detects and syntax-highlights CSS UI-compositing source":
    let m = ShaderDebugPaneModel(
      loaded: true,
      hasInfo: true,
      context: "Pixel 320, 180 frame 12 draw 2",
      stage: "css / compositor",
      step: "Step 2 / 4",
      stepIndex: 1,
      stepCount: 4,
      currentLine: 3,
      instruction: "backdrop-filter: blur(12px);",
      sourceLines: @[
        ".glass-card:hover {",
        "  background-color: rgba(79, 70, 229, 0.46);",
        "  backdrop-filter: blur(12px);",
        "  border-radius: 4px;",
        "  border-color: #4f46e5;",
        "}",
      ],
      variables: @[
        ShaderValueRow(name: "bgColor", valueType: "rgba",
                       value: "rgba(79, 70, 229, 0.46)"),
        ShaderValueRow(name: "blurRadius", valueType: "px", value: "12px"),
      ])
    var g = newStyledGrid(84, 20)
    let sc = paintShaderDebug(g, CellArea(col: 0, row: 0, width: 84, height: 20), m)
    check sc.syntaxLexer == lxCss
    check sc.highlightedTokens >= 15
    check sc.variableRowsPainted == 2
