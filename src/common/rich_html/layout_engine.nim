## rich_html/layout_engine.nim
##
## Layer 2 of CodeTracer's shared Rich HTML Renderer:
## Lightweight CSS + Box/Inline/Table/SVG Layout Engine producing a
## backend-agnostic `RichDisplayList`.
##
## Consumes:
##   * Layer 1 sanitized `seq[RichNode]` (`blessed_dom.nim`)
##   * CodeTracer Dark / Light design-system tokens + lightweight CSS overrides
##     (compatible with `isonim_tui/css` property/selector vocabulary)
##   * Optional real TrueType `TextMeasurer` callback (so line wrapping matches
##     exact proportional `SpaceGrotesk` / monospace `SpaceMono` advance widths)
##
## Produces:
##   * `RichDisplayList`: flat, cacheable, scroll-clippable drawing primitives
##     consumed identically by:
##       - `rgba_raster.nim` -> `tui_graphics_bridge.nim` (Kitty / Sixel / Octant)
##       - `gpui_adapter.nim` (native GPUI quads, text runs, vector paths)

import std/[math, strutils, tables]
import ./blessed_dom

type
  RgbaColor* = object
    r*, g*, b*, a*: uint8

  RichFontFamily* = enum
    rffSans
    rffMono

  RichThemeKind* = enum
    rtkDark
    rtkLight

  RichTheme* = object
    kind*: RichThemeKind
    canvasBg*: RgbaColor
    cardBg*: RgbaColor
    panelBg*: RgbaColor
    codeBg*: RgbaColor
    rowAltBg*: RgbaColor
    borderPrimary*: RgbaColor
    borderSubtle*: RgbaColor
    textHeading*: RgbaColor
    textBody*: RgbaColor
    textSubtle*: RgbaColor
    textMuted*: RgbaColor
    accent*: RgbaColor
    link*: RgbaColor
    codeInlineBg*: RgbaColor
    codeInlineFg*: RgbaColor
    # Semantic tones (fg, bg, border)
    toneSuccessFg*, toneSuccessBg*: RgbaColor
    toneInfoFg*, toneInfoBg*: RgbaColor
    toneWarnFg*, toneWarnBg*: RgbaColor
    toneErrorFg*, toneErrorBg*: RgbaColor
    toneAccentFg*, toneAccentBg*: RgbaColor
    toneNeutralFg*, toneNeutralBg*: RgbaColor
    # Syntax highlighting tokens
    tokKw*, tokType*, tokStr*, tokNum*, tokCmt*, tokFn*, tokOp*, tokMeta*, tokPunct*: RgbaColor

  RichDrawOpKind* = enum
    ropRect
    ropRoundedRect
    ropBorder
    ropLine
    ropCircle
    ropPolyline
    ropText
    ropRule

  RichPoint* = object
    x*, y*: float32

  RichDrawOp* = object
    kind*: RichDrawOpKind
    x*, y*, w*, h*: float32
    x2*, y2*: float32
    radius*: float32
    strokeWidth*: float32
    color*: RgbaColor
    strokeColor*: RgbaColor
    hasFill*: bool
    hasStroke*: bool
    # Text fields
    text*: string
    fontFamily*: RichFontFamily
    fontSize*: int
    bold*, italic*, underline*, strikethrough*: bool
    # Polyline / Polygon points
    points*: seq[RichPoint]
    closed*: bool

  RichDisplayList* = object
    width*: int
    height*: int
    bgColor*: RgbaColor
    ops*: seq[RichDrawOp]

  TextMeasurer* = proc(text: string; family: RichFontFamily; pxSize: int;
                       bold, italic: bool): float32

  RichCssRule* = object
    selector*: string    ## tag (`h1`), class (`.ct-card`), or `tag.class`
    props*: seq[RichStyleProp]

  LayoutOptions* = object
    widthPx*: int
    padX*: float32
    padY*: float32
    baseFontSize*: int
    theme*: RichTheme
    cssRules*: seq[RichCssRule]

# ---------------------------------------------------------------------------
# Color parsing & CodeTracer Design Tokens
# ---------------------------------------------------------------------------

func rgba*(r, g, b: int; a = 255): RgbaColor {.inline.} =
  RgbaColor(r: uint8(clamp(r, 0, 255)), g: uint8(clamp(g, 0, 255)),
            b: uint8(clamp(b, 0, 255)), a: uint8(clamp(a, 0, 255)))

func hexColor*(hex: string; alpha = 255): RgbaColor =
  var s = hex.strip()
  if s.startsWith("#"): s = s[1 .. ^1]
  if s.len == 3:
    try:
      let r = parseHexInt($s[0]) * 17
      let g = parseHexInt($s[1]) * 17
      let b = parseHexInt($s[2]) * 17
      return rgba(r, g, b, alpha)
    except ValueError:
      return rgba(200, 200, 200, alpha)
  if s.len == 6 or s.len == 8:
    try:
      let r = parseHexInt(s[0 .. 1])
      let g = parseHexInt(s[2 .. 3])
      let b = parseHexInt(s[4 .. 5])
      let a = if s.len == 8: parseHexInt(s[6 .. 7]) else: alpha
      return rgba(r, g, b, a)
    except ValueError:
      discard
  rgba(200, 200, 200, alpha)

func parseCssColor*(val: string; fallback: RgbaColor): RgbaColor =
  let s = val.strip().toLowerAscii()
  if s.len == 0 or s == "none" or s == "transparent":
    return rgba(0, 0, 0, 0)
  if s.startsWith("#"):
    return hexColor(s)
  if s.startsWith("rgb(") and s.endsWith(")"):
    let parts = s[4 .. ^2].split(',')
    if parts.len == 3:
      try:
        return rgba(parseInt(parts[0].strip()), parseInt(parts[1].strip()),
                    parseInt(parts[2].strip()), 255)
      except ValueError: discard
  if s.startsWith("rgba(") and s.endsWith(")"):
    let parts = s[5 .. ^2].split(',')
    if parts.len == 4:
      try:
        let af = parseFloat(parts[3].strip())
        let a = if af <= 1.0: int(round(af * 255.0)) else: int(round(af))
        return rgba(parseInt(parts[0].strip()), parseInt(parts[1].strip()),
                    parseInt(parts[2].strip()), a)
      except ValueError: discard
  case s
  of "white": rgba(255, 255, 255)
  of "black": rgba(0, 0, 0)
  of "red": hexColor("#f87171")
  of "green": hexColor("#4ade80")
  of "blue": hexColor("#60a5fa")
  of "cyan": hexColor("#22d3ee")
  of "orange": hexColor("#fb923c")
  of "yellow": hexColor("#facc15")
  of "purple", "violet": hexColor("#a78bfa")
  of "gray", "grey": hexColor("#94a3b8")
  else: fallback

func darkCodeTracerTheme*(): RichTheme =
  ## Matches `src/frontend/styles/generated/design_tokens.nim` Dark mode.
  RichTheme(
    kind: rtkDark,
    canvasBg: hexColor("#1b1b1b"),
    cardBg: hexColor("#242424"),
    panelBg: hexColor("#2a2a2d"),
    codeBg: hexColor("#141416"),
    rowAltBg: hexColor("#202022"),
    borderPrimary: hexColor("#4a4a50"),
    borderSubtle: hexColor("#323236"),
    textHeading: hexColor("#f5f5f7"),
    textBody: hexColor("#e4e4e7"),
    textSubtle: hexColor("#b4b4bc"),
    textMuted: hexColor("#81818a"),
    accent: hexColor("#818cf8"),
    link: hexColor("#60a5fa"),
    codeInlineBg: hexColor("#2a2a30"),
    codeInlineFg: hexColor("#7dd3fc"),
    toneSuccessFg: hexColor("#4ade80"),
    toneSuccessBg: hexColor("#143322"),
    toneInfoFg: hexColor("#93c5fd"),
    toneInfoBg: hexColor("#172542"),
    toneWarnFg: hexColor("#fdba74"),
    toneWarnBg: hexColor("#3b2313"),
    toneErrorFg: hexColor("#fca5a5"),
    toneErrorBg: hexColor("#3d181a"),
    toneAccentFg: hexColor("#c4b5fd"),
    toneAccentBg: hexColor("#271f47"),
    toneNeutralFg: hexColor("#d4d4d8"),
    toneNeutralBg: hexColor("#2e2e33"),
    tokKw: hexColor("#c084fc"),
    tokType: hexColor("#22d3ee"),
    tokStr: hexColor("#4ade80"),
    tokNum: hexColor("#fb923c"),
    tokCmt: hexColor("#71717a"),
    tokFn: hexColor("#60a5fa"),
    tokOp: hexColor("#e2e8f0"),
    tokMeta: hexColor("#facc15"),
    tokPunct: hexColor("#a1a1aa"),
  )

func lightCodeTracerTheme*(): RichTheme =
  ## Matches `src/frontend/styles/generated/design_tokens.nim` Light warm-paper mode.
  RichTheme(
    kind: rtkLight,
    canvasBg: hexColor("#f7f6f4"),
    cardBg: hexColor("#ffffff"),
    panelBg: hexColor("#eae7e1"),
    codeBg: hexColor("#efeeec"),
    rowAltBg: hexColor("#f2f0ec"),
    borderPrimary: hexColor("#a8a49c"),
    borderSubtle: hexColor("#d4d0c8"),
    textHeading: hexColor("#181715"),
    textBody: hexColor("#262523"),
    textSubtle: hexColor("#4d4b48"),
    textMuted: hexColor("#787570"),
    accent: hexColor("#4f46e5"),
    link: hexColor("#1d4ed8"),
    codeInlineBg: hexColor("#e7e5e0"),
    codeInlineFg: hexColor("#0369a1"),
    toneSuccessFg: hexColor("#166534"),
    toneSuccessBg: hexColor("#dcfce7"),
    toneInfoFg: hexColor("#1d4ed8"),
    toneInfoBg: hexColor("#dbeafe"),
    toneWarnFg: hexColor("#9a3412"),
    toneWarnBg: hexColor("#ffedd5"),
    toneErrorFg: hexColor("#b91c1c"),
    toneErrorBg: hexColor("#fee2e2"),
    toneAccentFg: hexColor("#4338ca"),
    toneAccentBg: hexColor("#e0e7ff"),
    toneNeutralFg: hexColor("#3f3e3b"),
    toneNeutralBg: hexColor("#e4e2df"),
    tokKw: hexColor("#7c3aed"),
    tokType: hexColor("#0891b2"),
    tokStr: hexColor("#15803d"),
    tokNum: hexColor("#c2410c"),
    tokCmt: hexColor("#787570"),
    tokFn: hexColor("#1d4ed8"),
    tokOp: hexColor("#353432"),
    tokMeta: hexColor("#a16207"),
    tokPunct: hexColor("#6a6864"),
  )

func themeFor*(kind: RichThemeKind): RichTheme =
  case kind
  of rtkDark: darkCodeTracerTheme()
  of rtkLight: lightCodeTracerTheme()

func defaultLayoutOptions*(widthPx = 760; kind = rtkDark): LayoutOptions =
  LayoutOptions(
    widthPx: max(240, widthPx),
    padX: 28.0'f32,
    padY: 24.0'f32,
    baseFontSize: 15,
    theme: themeFor(kind),
  )

proc parseLightweightCss*(css: string): seq[RichCssRule] =
  ## Lightweight CSS rule parser compatible with `isonim_tui/css` rule syntax
  ## (`selector { prop: val; ... }`). Ignores comments and invalid blocks.
  var i = 0
  let n = css.len
  while i < n:
    let openB = css.find('{', i)
    if openB < 0: break
    let closeB = css.find('}', openB + 1)
    if closeB < 0: break
    let sel = css[i ..< openB].strip().toLowerAscii()
    let body = css[openB + 1 ..< closeB]
    let props = parseSafeInlineStyle(body)
    if sel.len > 0 and props.len > 0:
      for part in sel.split(','):
        let s = part.strip()
        if s.len > 0:
          result.add RichCssRule(selector: s, props: props)
    i = closeB + 1

func toneColors(th: RichTheme; tone: string): tuple[fg, bg: RgbaColor] =
  case tone.toLowerAscii()
  of "success": (th.toneSuccessFg, th.toneSuccessBg)
  of "info": (th.toneInfoFg, th.toneInfoBg)
  of "warning": (th.toneWarnFg, th.toneWarnBg)
  of "error": (th.toneErrorFg, th.toneErrorBg)
  of "accent": (th.toneAccentFg, th.toneAccentBg)
  else: (th.toneNeutralFg, th.toneNeutralBg)

func tokenColor(th: RichTheme; classes: seq[string]; fallback: RgbaColor): RgbaColor =
  for c in classes:
    case c
    of "ct-tok-kw": return th.tokKw
    of "ct-tok-type": return th.tokType
    of "ct-tok-str": return th.tokStr
    of "ct-tok-num": return th.tokNum
    of "ct-tok-cmt": return th.tokCmt
    of "ct-tok-fn": return th.tokFn
    of "ct-tok-op": return th.tokOp
    of "ct-tok-meta": return th.tokMeta
    of "ct-tok-punct": return th.tokPunct
    of "ct-bh-muted": return th.textMuted
    of "ct-bh-key": return th.textSubtle
    of "ct-bh-val": return th.textHeading
    of "ct-bh-tone-success": return th.toneSuccessFg
    of "ct-bh-tone-error": return th.toneErrorFg
    of "ct-bh-tone-warning": return th.toneWarnFg
    of "ct-bh-tone-info": return th.toneInfoFg
    else: discard
  fallback

# ---------------------------------------------------------------------------
# Default proportional text measurer (used when no TTF measurer is passed)
# ---------------------------------------------------------------------------

proc fallbackMeasure*(text: string; family: RichFontFamily; pxSize: int;
                      bold, italic: bool): float32 =
  let base = float32(pxSize)
  if family == rffMono:
    return float32(text.len) * base * 0.60'f32
  var w = 0.0'f32
  let boldMul = if bold: 1.05'f32 else: 1.0'f32
  for ch in text:
    let factor =
      case ch
      of 'i', 'l', 'I', '!', '|', '.', ',', ':', ';', '\'': 0.28'f32
      of 'f', 'j', 'r', 't', '(', ')', '[', ']', ' ': 0.36'f32
      of 'm', 'w', 'M', 'W': 0.80'f32
      of 'A'..'H', 'J'..'L', 'N'..'V', 'X'..'Z': 0.65'f32
      else: 0.54'f32
    w += base * factor * boldMul
  w

# ---------------------------------------------------------------------------
# Inline Flow Collector & Word-Wrapper
# ---------------------------------------------------------------------------

type
  InlineStyle = object
    color: RgbaColor
    bgColor: RgbaColor
    hasBg: bool
    family: RichFontFamily
    fontSize: int
    bold, italic, underline, strikethrough: bool
    isBadge: bool
    isCodePill: bool

  InlineWord = object
    text: string
    style: InlineStyle
    isBreak: bool
    padX: float32

proc resolveNodeColor(node: RichNode; rules: seq[RichCssRule];
                      th: RichTheme; cur: RgbaColor): RgbaColor =
  result = tokenColor(th, node.classes, cur)
  for r in rules:
    if r.selector == node.tag or (r.selector.startsWith(".") and r.selector[1 .. ^1] in node.classes):
      for sp in r.props:
        if sp.prop == "color":
          result = parseCssColor(sp.val, result)
  let stColor = node.getStyle("color")
  if stColor.len > 0:
    result = parseCssColor(stColor, result)

proc collectInlineWords(node: RichNode; style: InlineStyle;
                        th: RichTheme; rules: seq[RichCssRule];
                        outWords: var seq[InlineWord]) =
  case node.kind
  of rnkText:
    var i = 0
    let s = node.text
    while i < s.len:
      if s[i] in {' ', '\t', '\r', '\n'}:
        while i < s.len and s[i] in {' ', '\t', '\r', '\n'}: inc i
        if outWords.len > 0 and not outWords[^1].isBreak and
           not outWords[^1].text.endsWith(" "):
          outWords.add InlineWord(text: " ", style: style)
      else:
        let start = i
        while i < s.len and s[i] notin {' ', '\t', '\r', '\n'}: inc i
        outWords.add InlineWord(text: s[start ..< i], style: style)
  of rnkElement:
    if node.tag == "br":
      outWords.add InlineWord(isBreak: true, style: style)
      return
    var st = style
    st.color = resolveNodeColor(node, rules, th, st.color)
    case node.tag
    of "strong", "b": st.bold = true
    of "em", "i": st.italic = true
    of "del", "s": st.strikethrough = true
    of "u": st.underline = true
    of "small": st.fontSize = max(11, st.fontSize - 2)
    of "code", "kbd":
      st.family = rffMono
      st.fontSize = max(12, st.fontSize - 1)
      st.color = th.codeInlineFg
      st.bgColor = th.codeInlineBg
      st.hasBg = true
      st.isCodePill = true
      let txt = textContent(node).strip()
      if txt.len > 0:
        outWords.add InlineWord(text: txt, style: st, padX: 3.5'f32)
      return
    of "a":
      st.color = th.link
      st.underline = true
    of "span":
      if node.hasClass("ct-bh-badge") or node.hasClass("ct-org-tag"):
        let t = if node.tone.len > 0: node.tone
                elif node.hasClass("ct-org-tag"): "accent"
                else: "neutral"
        let (fg, bg) = toneColors(th, t)
        st.color = fg
        st.bgColor = bg
        st.hasBg = true
        st.isBadge = true
        st.bold = true
        st.fontSize = max(11, st.fontSize - 2)
        let txt = textContent(node).strip()
        if txt.len > 0:
          outWords.add InlineWord(text: txt, style: st, padX: 6.0'f32)
        return
      if node.hasClass("ct-bh-mono"):
        st.family = rffMono
      if node.hasClass("ct-bh-strong") or node.hasClass("ct-bh-key"):
        st.bold = true
      let bg = node.getStyle("background-color")
      if bg.len > 0:
        st.bgColor = parseCssColor(bg, st.bgColor)
        st.hasBg = st.bgColor.a > 0
    else:
      discard
    for ch in node.children:
      collectInlineWords(ch, st, th, rules, outWords)

type
  LayoutCtx = ref object
    opts: LayoutOptions
    measure: TextMeasurer
    ops: seq[RichDrawOp]
    curY: float32

proc measureWord(ctx: LayoutCtx; w: InlineWord): float32 =
  ctx.measure(w.text, w.style.family, w.style.fontSize, w.style.bold, w.style.italic) +
    w.padX * 2.0'f32

proc emitInlineBlock(ctx: LayoutCtx; nodes: seq[RichNode];
                     x, maxW: float32; baseStyle: InlineStyle;
                     lineHeightMul = 1.48'f32) =
  var words: seq[InlineWord] = @[]
  for n in nodes:
    collectInlineWords(n, baseStyle, ctx.opts.theme, ctx.opts.cssRules, words)
  if words.len == 0: return

  let lineH = float32(baseStyle.fontSize) * lineHeightMul
  let baselineOff = float32(baseStyle.fontSize) * 0.85'f32
  var curX = x
  var lineHasContent = false

  # Merge consecutive plain words with identical style to minimize draw ops
  var i = 0
  while i < words.len:
    let w = words[i]
    if w.isBreak:
      ctx.curY += lineH
      curX = x
      lineHasContent = false
      inc i
      continue
    if w.text == " " and not lineHasContent:
      inc i
      continue

    let ww = ctx.measureWord(w)
    if lineHasContent and (curX - x) + ww > maxW and w.text != " ":
      ctx.curY += lineH
      curX = x
      lineHasContent = false

    # Coalesce adjacent non-pill words with identical style that fit on this line
    if not w.style.hasBg and w.text != " ":
      var merged = w.text
      var mergedW = ww
      var j = i + 1
      while j < words.len:
        let nxt = words[j]
        if nxt.isBreak or nxt.style.hasBg or nxt.style != w.style:
          break
        let nw = ctx.measureWord(nxt)
        if (curX - x) + mergedW + nw > maxW:
          break
        merged.add nxt.text
        mergedW += nw
        inc j
      ctx.ops.add RichDrawOp(
        kind: ropText,
        x: curX,
        y: ctx.curY + baselineOff,
        text: merged,
        color: w.style.color,
        fontFamily: w.style.family,
        fontSize: w.style.fontSize,
        bold: w.style.bold,
        italic: w.style.italic,
        underline: w.style.underline,
        strikethrough: w.style.strikethrough,
      )
      curX += mergedW
      lineHasContent = true
      i = j
      continue

    if w.text == " ":
      curX += ww
      inc i
      continue

    # Pill / Badge / Inline Code with rounded background
    if w.style.hasBg:
      let pillH = float32(w.style.fontSize) + 6.0'f32
      let pillY = ctx.curY + (lineH - pillH) * 0.35'f32
      let rad = if w.style.isBadge: pillH * 0.45'f32 else: 4.0'f32
      ctx.ops.add RichDrawOp(
        kind: ropRoundedRect,
        x: curX, y: pillY, w: ww, h: pillH,
        radius: rad,
        color: w.style.bgColor,
        strokeColor: ctx.opts.theme.borderSubtle,
        hasFill: true,
        hasStroke: w.style.isCodePill,
        strokeWidth: 1.0'f32,
      )
      ctx.ops.add RichDrawOp(
        kind: ropText,
        x: curX + w.padX,
        y: pillY + float32(w.style.fontSize) * 0.92'f32 + 1.5'f32,
        text: w.text,
        color: w.style.color,
        fontFamily: w.style.family,
        fontSize: w.style.fontSize,
        bold: w.style.bold,
        italic: w.style.italic,
      )
      let nextIsPunct = (i + 1 < words.len and words[i + 1].text.len > 0 and
                         words[i + 1].text[0] in {',', '.', ';', ':', ')', ']', '/', '!', '?'})
      curX += ww + (if nextIsPunct: 0.5'f32 else: 2.0'f32)
      lineHasContent = true
    inc i

  if lineHasContent:
    ctx.curY += lineH

# ---------------------------------------------------------------------------
# Inline SVG Layout & Lowering
# ---------------------------------------------------------------------------

func parseFloatSafe(s: string; def = 0.0'f32): float32 =
  var clean = s.strip()
  if clean.endsWith("px"): clean = clean[0 .. ^3].strip()
  elif clean.endsWith("%"): clean = clean[0 .. ^2].strip()
  try: float32(parseFloat(clean))
  except ValueError: def

proc parseSvgPoints(raw: string): seq[RichPoint] =
  var tokens: seq[string] = @[]
  var cur = ""
  for ch in raw:
    if ch in {' ', '\t', '\n', '\r', ','}:
      if cur.len > 0:
        tokens.add cur
        cur.setLen(0)
    else:
      cur.add ch
  if cur.len > 0: tokens.add cur
  var i = 0
  while i + 1 < tokens.len:
    result.add RichPoint(x: parseFloatSafe(tokens[i]), y: parseFloatSafe(tokens[i + 1]))
    i += 2

proc layoutSvgNode(ctx: LayoutCtx; svg: RichNode; x, maxW: float32) =
  var vbX = 0.0'f32; var vbY = 0.0'f32
  var vbW = parseFloatSafe(svg.attrs.getOrDefault("width", "400"), 400.0'f32)
  var vbH = parseFloatSafe(svg.attrs.getOrDefault("height", "140"), 140.0'f32)
  let vbStr = svg.attrs.getOrDefault("viewbox", "")
  if vbStr.len > 0:
    let parts = vbStr.splitWhitespace()
    if parts.len == 4:
      vbX = parseFloatSafe(parts[0], 0.0'f32)
      vbY = parseFloatSafe(parts[1], 0.0'f32)
      vbW = max(1.0'f32, parseFloatSafe(parts[2], vbW))
      vbH = max(1.0'f32, parseFloatSafe(parts[3], vbH))

  let targetW = maxW
  let scale = targetW / max(1.0'f32, vbW)
  let targetH = vbH * scale
  let ox = x
  let oy = ctx.curY + 4.0'f32

  proc mapX(vx: float32): float32 = ox + (vx - vbX) * scale
  proc mapY(vy: float32): float32 = oy + (vy - vbY) * scale

  proc emitSvgChild(el: RichNode) =
    if el.kind != rnkElement: return
    let fillStr = el.attrs.getOrDefault("fill", "")
    let strokeStr = el.attrs.getOrDefault("stroke", "")
    let sw = max(1.0'f32, parseFloatSafe(el.attrs.getOrDefault("stroke-width", "1.5"), 1.5'f32) * min(scale, 1.5'f32))
    let hasFill = fillStr.len > 0 and fillStr.toLowerAscii() != "none"
    let hasStroke = strokeStr.len > 0 and strokeStr.toLowerAscii() != "none"
    let fillCol = if hasFill: parseCssColor(fillStr, ctx.opts.theme.accent) else: rgba(0, 0, 0, 0)
    let strokeCol = if hasStroke: parseCssColor(strokeStr, ctx.opts.theme.borderPrimary) else: rgba(0, 0, 0, 0)

    case el.tag
    of "g":
      for ch in el.children: emitSvgChild(ch)
    of "rect":
      let rx = mapX(parseFloatSafe(el.attrs.getOrDefault("x", "0")))
      let ry = mapY(parseFloatSafe(el.attrs.getOrDefault("y", "0")))
      let rw = parseFloatSafe(el.attrs.getOrDefault("width", "0")) * scale
      let rh = parseFloatSafe(el.attrs.getOrDefault("height", "0")) * scale
      let rad = parseFloatSafe(el.attrs.getOrDefault("rx", "0")) * scale
      if rw > 0 and rh > 0:
        ctx.ops.add RichDrawOp(
          kind: if rad > 0.5'f32: ropRoundedRect else: ropRect,
          x: rx, y: ry, w: rw, h: rh, radius: rad,
          color: fillCol, strokeColor: strokeCol,
          hasFill: hasFill or not hasStroke, hasStroke: hasStroke,
          strokeWidth: sw,
        )
    of "line":
      ctx.ops.add RichDrawOp(
        kind: ropLine,
        x: mapX(parseFloatSafe(el.attrs.getOrDefault("x1", "0"))),
        y: mapY(parseFloatSafe(el.attrs.getOrDefault("y1", "0"))),
        x2: mapX(parseFloatSafe(el.attrs.getOrDefault("x2", "0"))),
        y2: mapY(parseFloatSafe(el.attrs.getOrDefault("y2", "0"))),
        strokeColor: if hasStroke: strokeCol else: ctx.opts.theme.borderSubtle,
        hasStroke: true,
        strokeWidth: sw,
      )
    of "circle":
      let cx = mapX(parseFloatSafe(el.attrs.getOrDefault("cx", "0")))
      let cy = mapY(parseFloatSafe(el.attrs.getOrDefault("cy", "0")))
      let r = parseFloatSafe(el.attrs.getOrDefault("r", "3")) * scale
      ctx.ops.add RichDrawOp(
        kind: ropCircle,
        x: cx, y: cy, radius: max(1.5'f32, r),
        color: fillCol, strokeColor: strokeCol,
        hasFill: hasFill, hasStroke: hasStroke,
        strokeWidth: sw,
      )
    of "polyline", "polygon":
      let rawPts = parseSvgPoints(el.attrs.getOrDefault("points", ""))
      var pts = newSeq[RichPoint](rawPts.len)
      for idx, p in rawPts:
        pts[idx] = RichPoint(x: mapX(p.x), y: mapY(p.y))
      if pts.len >= 2:
        ctx.ops.add RichDrawOp(
          kind: ropPolyline,
          points: pts,
          closed: el.tag == "polygon",
          color: fillCol,
          strokeColor: if hasStroke: strokeCol else: ctx.opts.theme.accent,
          hasFill: hasFill and el.tag == "polygon",
          hasStroke: hasStroke or el.tag == "polyline",
          strokeWidth: sw,
        )
    of "text":
      let txt = textContent(el).strip()
      if txt.len > 0:
        let fs = clamp(int(round(parseFloatSafe(el.attrs.getOrDefault("font-size", "11"), 11.0'f32) * min(scale, 1.25'f32))), 10, 22)
        var tx = mapX(parseFloatSafe(el.attrs.getOrDefault("x", "0")))
        let ty = mapY(parseFloatSafe(el.attrs.getOrDefault("y", "12")))
        let anchor = el.attrs.getOrDefault("text-anchor", "start").toLowerAscii()
        let bold = el.attrs.getOrDefault("font-weight", "").toLowerAscii() in ["bold", "600", "700"]
        if anchor == "middle" or anchor == "end":
          let tw = ctx.measure(txt, rffMono, fs, bold, false)
          if anchor == "middle": tx -= tw * 0.5'f32
          else: tx -= tw
        ctx.ops.add RichDrawOp(
          kind: ropText,
          x: tx, y: ty, text: txt,
          color: if hasFill: fillCol else: ctx.opts.theme.textSubtle,
          fontFamily: rffMono,
          fontSize: fs,
          bold: bold,
        )
    else:
      discard

  for ch in svg.children:
    emitSvgChild(ch)
  ctx.curY = oy + targetH + 10.0'f32

# ---------------------------------------------------------------------------
# Block Layout Engine
# ---------------------------------------------------------------------------

proc layoutBlock(ctx: LayoutCtx; node: RichNode; x, maxW: float32; depth = 0)

proc layoutTable(ctx: LayoutCtx; table: RichNode; x, maxW: float32) =
  var headerRows: seq[seq[RichNode]] = @[]
  var bodyRows: seq[seq[RichNode]] = @[]

  proc collectRows(parent: RichNode; inHead: bool) =
    for ch in parent.children:
      if ch.kind != rnkElement: continue
      case ch.tag
      of "thead": collectRows(ch, true)
      of "tbody", "tfoot": collectRows(ch, false)
      of "tr":
        var cells: seq[RichNode] = @[]
        var hasTh = false
        for cell in ch.children:
          if cell.kind == rnkElement and cell.tag in ["th", "td"]:
            cells.add cell
            if cell.tag == "th": hasTh = true
        if cells.len > 0:
          if inHead or (headerRows.len == 0 and hasTh):
            headerRows.add cells
          else:
            bodyRows.add cells
      else: discard

  collectRows(table, false)
  var colCount = 0
  for r in headerRows: colCount = max(colCount, r.len)
  for r in bodyRows: colCount = max(colCount, r.len)
  if colCount == 0: return

  # Estimate natural column weights from text length (with generous floor so short labels like "Layer 1" don't wrap)
  var colWeights = newSeq[float32](colCount)
  for i in 0 ..< colCount: colWeights[i] = 8.0'f32
  proc sampleRow(r: seq[RichNode]) =
    for cIdx, cell in r:
      let l = float32(clamp(textContent(cell).strip().len, 8, 30))
      if l > colWeights[cIdx]: colWeights[cIdx] = l
  for r in headerRows: sampleRow(r)
  for r in bodyRows: sampleRow(r)

  var totalWeight = 0.0'f32
  for w in colWeights: totalWeight += w
  var colWidths = newSeq[float32](colCount)
  for i in 0 ..< colCount:
    colWidths[i] = max(92.0'f32, maxW * (colWeights[i] / totalWeight))
  # Normalize exact sum to maxW
  var sumW = 0.0'f32
  for w in colWidths: sumW += w
  if sumW > 0:
    let k = maxW / sumW
    for i in 0 ..< colCount: colWidths[i] *= k

  let tableTop = ctx.curY
  let cellPadX = 10.0'f32
  let cellPadY = 7.0'f32
  let th = ctx.opts.theme
  let cellFont = max(12, ctx.opts.baseFontSize - 1)

  # Reserve slot for outer rounded border (drawn after height is known)
  let outerBgIdx = ctx.ops.len
  ctx.ops.add RichDrawOp(kind: ropRoundedRect)

  proc renderRow(cells: seq[RichNode]; isHeader: bool; rowIdx: int) =
    let rowTop = ctx.curY
    let bgSlot = ctx.ops.len
    ctx.ops.add RichDrawOp(kind: ropRect)
    var maxCellBottom = rowTop + float32(cellFont) * 1.45'f32 + cellPadY * 2.0'f32
    var cx = x
    for cIdx in 0 ..< colCount:
      let cw = colWidths[cIdx]
      if cIdx < cells.len:
        ctx.curY = rowTop + cellPadY
        let st = InlineStyle(
          color: if isHeader: th.textHeading else: th.textBody,
          family: rffSans,
          fontSize: cellFont,
          bold: isHeader,
        )
        ctx.emitInlineBlock(cells[cIdx].children, cx + cellPadX,
                            max(24.0'f32, cw - cellPadX * 2.0'f32), st, 1.38'f32)
        if ctx.curY + cellPadY > maxCellBottom:
          maxCellBottom = ctx.curY + cellPadY
      cx += cw
    let rowH = maxCellBottom - rowTop
    let bg =
      if isHeader: th.panelBg
      elif (rowIdx mod 2) == 1: th.rowAltBg
      else: th.cardBg
    ctx.ops[bgSlot] = RichDrawOp(
      kind: ropRect, x: x + 1.0'f32, y: rowTop,
      w: maxW - 2.0'f32, h: rowH, color: bg, hasFill: true,
    )
    # Row bottom hairline
    ctx.ops.add RichDrawOp(
      kind: ropLine, x: x, y: maxCellBottom, x2: x + maxW, y2: maxCellBottom,
      strokeColor: th.borderSubtle, hasStroke: true, strokeWidth: 1.0'f32,
    )
    ctx.curY = maxCellBottom

  for rIdx, r in headerRows: renderRow(r, true, rIdx)
  for rIdx, r in bodyRows: renderRow(r, false, rIdx)

  # Column vertical dividers
  var vx = x
  for cIdx in 0 ..< colCount - 1:
    vx += colWidths[cIdx]
    ctx.ops.add RichDrawOp(
      kind: ropLine, x: vx, y: tableTop, x2: vx, y2: ctx.curY,
      strokeColor: th.borderSubtle, hasStroke: true, strokeWidth: 1.0'f32,
    )

  # Fill in outer container & crisp border
  let tableH = ctx.curY - tableTop
  ctx.ops[outerBgIdx] = RichDrawOp(
    kind: ropRoundedRect, x: x, y: tableTop, w: maxW, h: tableH,
    radius: 6.0'f32, color: th.cardBg, strokeColor: th.borderPrimary,
    hasFill: true, hasStroke: false,
  )
  ctx.ops.add RichDrawOp(
    kind: ropRoundedRect, x: x, y: tableTop, w: maxW, h: tableH,
    radius: 6.0'f32, strokeColor: th.borderPrimary,
    hasFill: false, hasStroke: true, strokeWidth: 1.0'f32,
  )
  ctx.curY += 12.0'f32

proc layoutCodeBlock(ctx: LayoutCtx; pre: RichNode; x, maxW: float32) =
  let th = ctx.opts.theme
  let lang = pre.attrs.getOrDefault("data-lang", "").strip()
  let codeFont = max(12, ctx.opts.baseFontSize - 2)
  let lineH = float32(codeFont) * 1.46'f32
  let padX = 14.0'f32
  let headerH = if lang.len > 0: 24.0'f32 else: 10.0'f32

  # Collect lines of colored text tokens from `<code>` child (or `<pre>` directly)
  var codeLines: seq[seq[tuple[txt: string; col: RgbaColor]]] = @[@[]]
  proc walkCode(n: RichNode; col: RgbaColor) =
    case n.kind
    of rnkText:
      let parts = n.text.split('\n')
      for pIdx, part in parts:
        if pIdx > 0:
          codeLines.add @[]
        if part.len > 0:
          codeLines[^1].add (part, col)
    of rnkElement:
      let nextCol = tokenColor(th, n.classes, col)
      for ch in n.children:
        walkCode(ch, nextCol)

  walkCode(pre, th.textBody)
  # Trim trailing blank line
  while codeLines.len > 1 and codeLines[^1].len == 0:
    codeLines.setLen(codeLines.len - 1)

  let boxTop = ctx.curY
  let boxH = headerH + float32(codeLines.len) * lineH + 12.0'f32

  ctx.ops.add RichDrawOp(
    kind: ropRoundedRect, x: x, y: boxTop, w: maxW, h: boxH,
    radius: 7.0'f32, color: th.codeBg, strokeColor: th.borderSubtle,
    hasFill: true, hasStroke: true, strokeWidth: 1.0'f32,
  )
  if lang.len > 0:
    ctx.ops.add RichDrawOp(
      kind: ropRect, x: x + 1.0'f32, y: boxTop + 1.0'f32,
      w: maxW - 2.0'f32, h: headerH - 2.0'f32,
      color: th.panelBg, hasFill: true,
    )
    ctx.ops.add RichDrawOp(
      kind: ropLine, x: x, y: boxTop + headerH, x2: x + maxW, y2: boxTop + headerH,
      strokeColor: th.borderSubtle, hasStroke: true, strokeWidth: 1.0'f32,
    )
    ctx.ops.add RichDrawOp(
      kind: ropText, x: x + padX, y: boxTop + 16.0'f32,
      text: lang.toUpperAscii(), color: th.textMuted,
      fontFamily: rffMono, fontSize: 11, bold: true,
    )

  let codeStartY = boxTop + headerH + 6.0'f32
  let baselineOff = float32(codeFont) * 0.85'f32
  let availW = maxW - padX * 2.0'f32
  for lIdx, lineSegs in codeLines:
    var cx = x + padX
    let cy = codeStartY + float32(lIdx) * lineH + baselineOff
    for seg in lineSegs:
      var txt = seg.txt
      let sw = ctx.measure(txt, rffMono, codeFont, false, false)
      if cx - (x + padX) + sw > availW:
        # Soft clip to avoid bleeding past card edge
        let charW = max(5.0'f32, float32(codeFont) * 0.60'f32)
        let remain = max(0, int((availW - (cx - (x + padX))) / charW))
        if remain <= 0: break
        if remain < txt.len:
          txt = txt[0 ..< remain]
      if txt.len > 0:
        ctx.ops.add RichDrawOp(
          kind: ropText, x: cx, y: cy, text: txt, color: seg.col,
          fontFamily: rffMono, fontSize: codeFont,
        )
        cx += ctx.measure(txt, rffMono, codeFont, false, false)

  ctx.curY = boxTop + boxH + 12.0'f32

proc layoutBlock(ctx: LayoutCtx; node: RichNode; x, maxW: float32; depth = 0) =
  if depth > MaxRichDepth: return
  let th = ctx.opts.theme
  if node.kind == rnkText:
    let t = node.text.strip()
    if t.len > 0:
      ctx.emitInlineBlock(@[node], x, maxW, InlineStyle(
        color: th.textBody, family: rffSans, fontSize: ctx.opts.baseFontSize))
      ctx.curY += 6.0'f32
    return

  case node.tag
  of "article", "section", "header", "footer", "aside", "nav", "details":
    let isCard = node.hasClass("ct-card") or node.hasClass("ct-bh-card") or
                 node.hasClass("ct-visualizer") or node.hasClass("ct-event-card")
    if isCard:
      let top = ctx.curY
      let bgSlot = ctx.ops.len
      ctx.ops.add RichDrawOp(kind: ropRoundedRect)
      ctx.curY += 14.0'f32
      for ch in node.children:
        ctx.layoutBlock(ch, x + 16.0'f32, max(60.0'f32, maxW - 32.0'f32), depth + 1)
      let cardH = max(32.0'f32, ctx.curY - top + 6.0'f32)
      let toneCol =
        if node.tone.len > 0: toneColors(th, node.tone).fg
        else: th.borderPrimary
      ctx.ops[bgSlot] = RichDrawOp(
        kind: ropRoundedRect, x: x, y: top, w: maxW, h: cardH,
        radius: 8.0'f32, color: th.cardBg, strokeColor: toneCol,
        hasFill: true, hasStroke: true, strokeWidth: 1.0'f32,
      )
      if node.tone.len > 0:
        ctx.ops.add RichDrawOp(
          kind: ropRect, x: x + 1.0'f32, y: top + 6.0'f32, w: 3.0'f32, h: cardH - 12.0'f32,
          color: toneCol, hasFill: true,
        )
      ctx.curY = top + cardH + 12.0'f32
    else:
      for ch in node.children:
        ctx.layoutBlock(ch, x, maxW, depth + 1)

  of "h1", "h2", "h3", "h4", "h5", "h6":
    let lvl = parseInt($node.tag[1])
    let fs = case lvl
      of 1: ctx.opts.baseFontSize + 11
      of 2: ctx.opts.baseFontSize + 6
      of 3: ctx.opts.baseFontSize + 3
      else: ctx.opts.baseFontSize + 1
    if ctx.curY > ctx.opts.padY + 4.0'f32:
      ctx.curY += (if lvl <= 2: 10.0'f32 else: 6.0'f32)
    let col = resolveNodeColor(node, ctx.opts.cssRules, th, th.textHeading)
    ctx.emitInlineBlock(node.children, x, maxW, InlineStyle(
      color: col, family: rffSans, fontSize: fs, bold: true), 1.32'f32)
    if lvl <= 2:
      ctx.curY += 3.0'f32
      ctx.ops.add RichDrawOp(
        kind: ropRule, x: x, y: ctx.curY, x2: x + maxW, y2: ctx.curY,
        strokeColor: if lvl == 1: th.borderPrimary else: th.borderSubtle,
        hasStroke: true, strokeWidth: 1.0'f32,
      )
      ctx.curY += 10.0'f32
    else:
      ctx.curY += 6.0'f32

  of "p", "summary":
    let col = resolveNodeColor(node, ctx.opts.cssRules, th, th.textBody)
    ctx.emitInlineBlock(node.children, x, maxW, InlineStyle(
      color: col, family: rffSans, fontSize: ctx.opts.baseFontSize,
      bold: node.tag == "summary"))
    ctx.curY += 8.0'f32

  of "div":
    if node.hasClass("ct-org-drawer"):
      let top = ctx.curY
      let slot = ctx.ops.len
      ctx.ops.add RichDrawOp(kind: ropRoundedRect)
      ctx.curY += 7.0'f32
      ctx.emitInlineBlock(node.children, x + 12.0'f32, maxW - 24.0'f32, InlineStyle(
        color: th.textSubtle, family: rffMono, fontSize: max(11, ctx.opts.baseFontSize - 3)))
      let h = ctx.curY - top + 4.0'f32
      ctx.ops[slot] = RichDrawOp(
        kind: ropRoundedRect, x: x, y: top, w: maxW, h: h,
        radius: 5.0'f32, color: th.panelBg, strokeColor: th.borderSubtle,
        hasFill: true, hasStroke: true, strokeWidth: 1.0'f32,
      )
      ctx.curY = top + h + 8.0'f32
    elif node.hasClass("ct-callout-title"):
      let col = resolveNodeColor(node, ctx.opts.cssRules, th, th.accent)
      ctx.emitInlineBlock(node.children, x, maxW, InlineStyle(
        color: col, family: rffSans, fontSize: max(12, ctx.opts.baseFontSize - 2), bold: true), 1.3'f32)
      ctx.curY += 2.0'f32
    elif node.hasClass("ct-card") or node.hasClass("ct-bh-card") or
         node.hasClass("ct-event-card") or node.hasClass("ct-bh-stack"):
      let top = ctx.curY
      let bgSlot = ctx.ops.len
      ctx.ops.add RichDrawOp(kind: ropRoundedRect)
      ctx.curY += 12.0'f32
      for ch in node.children:
        ctx.layoutBlock(ch, x + 14.0'f32, max(60.0'f32, maxW - 28.0'f32), depth + 1)
      let h = max(28.0'f32, ctx.curY - top + 4.0'f32)
      let borderCol = if node.tone.len > 0: toneColors(th, node.tone).fg else: th.borderSubtle
      ctx.ops[bgSlot] = RichDrawOp(
        kind: ropRoundedRect, x: x, y: top, w: maxW, h: h,
        radius: 7.0'f32, color: th.cardBg, strokeColor: borderCol,
        hasFill: true, hasStroke: true, strokeWidth: 1.0'f32,
      )
      if node.tone.len > 0:
        ctx.ops.add RichDrawOp(
          kind: ropRect, x: x + 1.0'f32, y: top + 6.0'f32, w: 3.0'f32, h: h - 12.0'f32,
          color: borderCol, hasFill: true,
        )
      ctx.curY = top + h + 10.0'f32
    else:
      # Check if div contains block elements or inline elements
      var hasBlocks = false
      for ch in node.children:
        if ch.kind == rnkElement and ch.tag in ["div", "p", "h1", "h2", "h3", "h4",
            "table", "pre", "ul", "ol", "blockquote", "svg", "section", "hr"]:
          hasBlocks = true; break
      if hasBlocks:
        for ch in node.children:
          ctx.layoutBlock(ch, x, maxW, depth + 1)
      else:
        let col = resolveNodeColor(node, ctx.opts.cssRules, th, th.textBody)
        ctx.emitInlineBlock(node.children, x, maxW, InlineStyle(
          color: col, family: rffSans, fontSize: ctx.opts.baseFontSize))
        ctx.curY += 5.0'f32

  of "blockquote":
    let top = ctx.curY
    let bgSlot = ctx.ops.len
    ctx.ops.add RichDrawOp(kind: ropRoundedRect)
    let tone = if node.tone.len > 0: node.tone else: "info"
    let (accentFg, accentBg) =
      if node.hasClass("ct-callout"): toneColors(th, tone)
      else: (th.accent, th.cardBg)
    ctx.curY += 10.0'f32
    for ch in node.children:
      if ch.kind == rnkElement and ch.hasClass("ct-callout-title"):
        ctx.emitInlineBlock(ch.children, x + 16.0'f32, maxW - 26.0'f32, InlineStyle(
          color: accentFg, family: rffSans, fontSize: 12, bold: true), 1.3'f32)
        ctx.curY += 3.0'f32
      else:
        ctx.layoutBlock(ch, x + 16.0'f32, max(60.0'f32, maxW - 26.0'f32), depth + 1)
    let h = max(32.0'f32, ctx.curY - top + 2.0'f32)
    ctx.ops[bgSlot] = RichDrawOp(
      kind: ropRoundedRect, x: x, y: top, w: maxW, h: h,
      radius: 6.0'f32, color: accentBg, strokeColor: th.borderSubtle,
      hasFill: true, hasStroke: true, strokeWidth: 1.0'f32,
    )
    ctx.ops.add RichDrawOp(
      kind: ropRect, x: x + 1.0'f32, y: top + 4.0'f32, w: 3.5'f32, h: h - 8.0'f32,
      color: accentFg, hasFill: true,
    )
    ctx.curY = top + h + 10.0'f32

  of "ul", "ol":
    var itemIdx = 0
    for ch in node.children:
      if ch.kind == rnkElement and ch.tag == "li":
        inc itemIdx
        let itemY = ctx.curY
        let isTask = ch.hasClass("ct-task")
        if not isTask:
          if node.tag == "ul":
            ctx.ops.add RichDrawOp(
              kind: ropCircle, x: x + 7.0'f32, y: itemY + float32(ctx.opts.baseFontSize) * 0.62'f32,
              radius: 2.6'f32, color: th.accent, hasFill: true,
            )
          else:
            ctx.ops.add RichDrawOp(
              kind: ropText, x: x, y: itemY + float32(ctx.opts.baseFontSize) * 0.85'f32,
              text: $itemIdx & ".", color: th.textMuted,
              fontFamily: rffMono, fontSize: ctx.opts.baseFontSize - 1, bold: true,
            )
        let indent = if isTask: 4.0'f32 else: 20.0'f32
        ctx.emitInlineBlock(ch.children, x + indent, max(60.0'f32, maxW - indent), InlineStyle(
          color: th.textBody, family: rffSans, fontSize: ctx.opts.baseFontSize))
        ctx.curY += 4.0'f32
    ctx.curY += 6.0'f32

  of "pre":
    ctx.layoutCodeBlock(node, x, maxW)

  of "table":
    ctx.layoutTable(node, x, maxW)

  of "hr":
    ctx.curY += 6.0'f32
    ctx.ops.add RichDrawOp(
      kind: ropRule, x: x, y: ctx.curY, x2: x + maxW, y2: ctx.curY,
      strokeColor: th.borderSubtle, hasStroke: true, strokeWidth: 1.0'f32,
    )
    ctx.curY += 14.0'f32

  of "svg":
    ctx.layoutSvgNode(node, x, maxW)

  else:
    ctx.emitInlineBlock(@[node], x, maxW, InlineStyle(
      color: th.textBody, family: rffSans, fontSize: ctx.opts.baseFontSize))
    ctx.curY += 6.0'f32

proc layoutRichNodes*(nodes: seq[RichNode]; opts: LayoutOptions;
                      measurer: TextMeasurer = nil): RichDisplayList =
  ## Lay out a sanitized Layer 1 `RichNode` tree into a backend-agnostic `RichDisplayList`.
  let m = if measurer.isNil: fallbackMeasure else: measurer
  var ctx = LayoutCtx(
    opts: opts,
    measure: m,
    ops: newSeqOfCap[RichDrawOp](nodes.len * 4 + 32),
    curY: opts.padY,
  )
  let contentW = max(120.0'f32, float32(opts.widthPx) - opts.padX * 2.0'f32)
  for node in nodes:
    ctx.layoutBlock(node, opts.padX, contentW)

  let totalH = max(64, int(ceil(ctx.curY + opts.padY)))
  RichDisplayList(
    width: opts.widthPx,
    height: totalH,
    bgColor: opts.theme.canvasBg,
    ops: ctx.ops,
  )

proc layoutRichHtml*(rawHtml: string; opts: LayoutOptions;
                     measurer: TextMeasurer = nil): RichDisplayList =
  let nodes = parseRichHtml(rawHtml)
  layoutRichNodes(nodes, opts, measurer)
