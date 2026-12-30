## rich_html/layout_engine.nim
##
## Layer 2 of CodeTracer's shared Rich HTML Renderer:
## Spec-compliant CSS Color 4, Selectors Level 3 Specificity & Cascade,
## CSS Inheritance, Box Model + Vertical Margin Collapsing, Flexbox Row/Column,
## Table (`thead`/`tbody`/`colspan`), and Inline SVG Layout Engine producing a
## backend-agnostic `RichDisplayList` plus exact per-element `LayoutBox`es.
##
## Consumes:
##   * Layer 1 sanitized `seq[RichNode]` (`blessed_dom.nim`)
##   * CodeTracer Dark / Light design-system tokens + CSS stylesheets
##   * Optional real TrueType `TextMeasurer` callback (so line wrapping matches
##     exact proportional `SpaceGrotesk` / monospace `SpaceMono` advance widths)
##
## Produces:
##   * `RichDisplayList`: flat, cacheable, scroll-clippable drawing primitives
##     consumed identically by:
##       - `rgba_raster.nim` -> `tui_graphics_bridge.nim` (Kitty / Sixel / Octant)
##       - `gpui_adapter.nim` (native GPUI quads, text runs, vector paths)
##   * `LayoutResult`: both `RichDisplayList` and per-element `seq[LayoutBox]`
##     with exact `ComputedStyle` and bounding rectangles for spec verification.

import std/[algorithm, math, strutils, tables]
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

  CssSpecificity* = object
    inline*: int
    ids*: int
    classes*: int
    tags*: int

  SelectorCombinator* = enum
    scNone
    scDescendant
    scChild

  AttrMatcher* = object
    name*: string
    val*: string
    hasVal*: bool

  CompoundSelector* = object
    combinator*: SelectorCombinator
    tag*: string          ## "" or "*" matches any tag
    id*: string
    classes*: seq[string]
    attrs*: seq[AttrMatcher]

  RichSelector* = object
    parts*: seq[CompoundSelector]
    specificity*: CssSpecificity

  RichCssRule* = object
    selector*: string
    parts*: seq[CompoundSelector]
    specificity*: CssSpecificity
    others*: seq[RichSelector]   ## the other selectors of its list, which share `props`
    order*: int
    props*: seq[RichStyleProp]

  CssDisplay* = enum
    cdBlock
    cdInline
    cdFlex
    cdNone
    cdTable
    cdListItem

  CssTextAlign* = enum
    ctaLeft
    ctaCenter
    ctaRight

  CssFlexDirection* = enum
    cfdRow
    cfdColumn

  ComputedStyle* = object
    # Inherited CSS properties
    color*: RgbaColor
    fontSize*: float32
    fontWeight*: int
    italic*: bool
    fontFamily*: RichFontFamily
    lineHeight*: float32
    lineHeightIsRatio*: bool
    lineHeightRatio*: float32
    textAlign*: CssTextAlign
    underline*: bool
    strikethrough*: bool
    # Non-inherited CSS properties
    display*: CssDisplay
    backgroundColor*: RgbaColor
    hasBackground*: bool
    marginTop*, marginRight*, marginBottom*, marginLeft*: float32
    paddingTop*, paddingRight*, paddingBottom*, paddingLeft*: float32
    borderTopWidth*, borderRightWidth*, borderBottomWidth*, borderLeftWidth*: float32
    borderTopColor*, borderRightColor*, borderBottomColor*, borderLeftColor*: RgbaColor
    borderColor*: RgbaColor
    borderRadius*: float32
    width*: float32
    hasWidth*: bool
    widthIsPercent*: bool
    widthPercent*: float32
    height*: float32
    hasHeight*: bool
    minWidth*: float32
    maxWidth*: float32
    boxSizingBorderBox*: bool
    gap*: float32
    flexDirection*: CssFlexDirection
    flexGrow*: float32
    flexBasisZero*: bool
    opacity*: float32
    # Metadata flags for preserving CodeTracer theme defaults cleanly
    hasExplicitBg*: bool
    hasExplicitBorder*: bool
    hasExplicitPadding*: bool
    hasExplicitMarginTop*, hasExplicitMarginBottom*: bool

  LayoutBox* = object
    id*: string
    tag*: string
    classes*: seq[string]
    x*, y*, w*, h*: float32
    style*: ComputedStyle

  LayoutResult* = object
    displayList*: RichDisplayList
    boxes*: seq[LayoutBox]

  LayoutOptions* = object
    widthPx*: int
    padX*: float32
    padY*: float32
    baseFontSize*: int
    theme*: RichTheme
    cssRules*: seq[RichCssRule]
    uaReset*: bool    ## When true, omit decorative CodeTracer UA margins/rules (pure CSS mode)

# ---------------------------------------------------------------------------
# W3C CSS Color Level 4 Parsing & CodeTracer Design Tokens
# ---------------------------------------------------------------------------

func rgba*(r, g, b: int; a = 255): RgbaColor {.inline.} =
  RgbaColor(r: uint8(clamp(r, 0, 255)), g: uint8(clamp(g, 0, 255)),
            b: uint8(clamp(b, 0, 255)), a: uint8(clamp(a, 0, 255)))

func withOpacity*(c: RgbaColor; opacity: float32): RgbaColor {.inline.} =
  if opacity >= 0.999'f32: return c
  let a = int(round(float32(c.a) * clamp(opacity, 0.0'f32, 1.0'f32)))
  RgbaColor(r: c.r, g: c.g, b: c.b, a: uint8(clamp(a, 0, 255)))

func toCssRgbString*(c: RgbaColor): string =
  ## Format color identically to Chromium `getComputedStyle` (`rgb(r, g, b)` or `rgba(r, g, b, a)`).
  if c.a == 255:
    "rgb(" & $int(c.r) & ", " & $int(c.g) & ", " & $int(c.b) & ")"
  elif c.a == 0:
    "rgba(" & $int(c.r) & ", " & $int(c.g) & ", " & $int(c.b) & ", 0)"
  else:
    let af = float64(c.a) / 255.0
    "rgba(" & $int(c.r) & ", " & $int(c.g) & ", " & $int(c.b) & ", " &
      formatFloat(af, ffDecimal, 3).strip(leading = false, chars = {'0'}).strip(leading = false, chars = {'.'}) & ")"

func tryParseHexColor(hex: string): tuple[ok: bool, color: RgbaColor] =
  var s = hex.strip()
  if s.startsWith("#"): s = s[1 .. ^1]
  try:
    case s.len
    of 3:
      let r = parseHexInt($s[0]) * 17
      let g = parseHexInt($s[1]) * 17
      let b = parseHexInt($s[2]) * 17
      return (true, rgba(r, g, b, 255))
    of 4:
      let r = parseHexInt($s[0]) * 17
      let g = parseHexInt($s[1]) * 17
      let b = parseHexInt($s[2]) * 17
      let a = parseHexInt($s[3]) * 17
      return (true, rgba(r, g, b, a))
    of 6:
      let r = parseHexInt(s[0 .. 1])
      let g = parseHexInt(s[2 .. 3])
      let b = parseHexInt(s[4 .. 5])
      return (true, rgba(r, g, b, 255))
    of 8:
      let r = parseHexInt(s[0 .. 1])
      let g = parseHexInt(s[2 .. 3])
      let b = parseHexInt(s[4 .. 5])
      let a = parseHexInt(s[6 .. 7])
      return (true, rgba(r, g, b, a))
    else:
      return (false, rgba(0, 0, 0, 0))
  except ValueError:
    return (false, rgba(0, 0, 0, 0))

func hexColor*(hex: string; alpha = 255): RgbaColor =
  let res = tryParseHexColor(hex)
  if res.ok:
    if alpha != 255 and hex.strip().len <= 7:
      return rgba(int(res.color.r), int(res.color.g), int(res.color.b), alpha)
    return res.color
  rgba(200, 200, 200, alpha)

func parseCssChannel(tok: string): tuple[ok: bool, val: int] =
  let s = tok.strip()
  if s.len == 0: return (false, 0)
  try:
    if s.endsWith("%"):
      let p = parseFloat(s[0 .. ^2].strip())
      return (true, clamp(int(round(p * 2.55)), 0, 255))
    let f = parseFloat(s)
    return (true, clamp(int(round(f)), 0, 255))
  except ValueError:
    return (false, 0)

func parseCssAlpha(tok: string): tuple[ok: bool, val: int] =
  let s = tok.strip()
  if s.len == 0: return (false, 255)
  try:
    if s.endsWith("%"):
      let p = clamp(parseFloat(s[0 .. ^2].strip()) / 100.0, 0.0, 1.0)
      return (true, int(round(p * 255.0)))
    let f = clamp(parseFloat(s), 0.0, 1.0)
    return (true, int(round(f * 255.0)))
  except ValueError:
    return (false, 255)

func parseCssHueDeg(tok: string): tuple[ok: bool, deg: float64] =
  let s = tok.strip().toLowerAscii()
  if s.len == 0: return (false, 0.0)
  try:
    if s.endsWith("deg"):
      return (true, parseFloat(s[0 .. ^4].strip()))
    if s.endsWith("turn"):
      return (true, parseFloat(s[0 .. ^5].strip()) * 360.0)
    if s.endsWith("grad"):
      return (true, parseFloat(s[0 .. ^5].strip()) * 0.9)
    if s.endsWith("rad"):
      return (true, parseFloat(s[0 .. ^4].strip()) * (180.0 / PI))
    return (true, parseFloat(s))
  except ValueError:
    return (false, 0.0)

func parsePercentUnit(tok: string): tuple[ok: bool, unit: float64] =
  let s = tok.strip()
  if not s.endsWith("%"): return (false, 0.0)
  try:
    return (true, clamp(parseFloat(s[0 .. ^2].strip()) / 100.0, 0.0, 1.0))
  except ValueError:
    return (false, 0.0)

func hslToRgba(hDeg, s, l: float64; a: int): RgbaColor =
  var h = hDeg mod 360.0
  if h < 0.0: h += 360.0
  let c = (1.0 - abs(2.0 * l - 1.0)) * s
  let hp = h / 60.0
  let x = c * (1.0 - abs((hp mod 2.0) - 1.0))
  let m = l - c * 0.5
  var r1, g1, b1: float64
  if hp < 1.0: (r1, g1, b1) = (c, x, 0.0)
  elif hp < 2.0: (r1, g1, b1) = (x, c, 0.0)
  elif hp < 3.0: (r1, g1, b1) = (0.0, c, x)
  elif hp < 4.0: (r1, g1, b1) = (0.0, x, c)
  elif hp < 5.0: (r1, g1, b1) = (x, 0.0, c)
  else: (r1, g1, b1) = (c, 0.0, x)
  rgba(int(round((r1 + m) * 255.0)),
       int(round((g1 + m) * 255.0)),
       int(round((b1 + m) * 255.0)), a)

func lookupNamedCssColor4(s: string): tuple[ok: bool, hex: string] =
  ## Complete W3C CSS Color Level 4 named color table (all 148 standard names).
  case s
  of "aliceblue": (true, "#f0f8ff")
  of "antiquewhite": (true, "#faebd7")
  of "aqua", "cyan": (true, "#00ffff")
  of "aquamarine": (true, "#7fffd4")
  of "azure": (true, "#f0ffff")
  of "beige": (true, "#f5f5dc")
  of "bisque": (true, "#ffe4c4")
  of "black": (true, "#000000")
  of "blanchedalmond": (true, "#ffebcd")
  of "blue": (true, "#0000ff")
  of "blueviolet": (true, "#8a2be2")
  of "brown": (true, "#a52a2a")
  of "burlywood": (true, "#deb887")
  of "cadetblue": (true, "#5f9ea0")
  of "chartreuse": (true, "#7fff00")
  of "chocolate": (true, "#d2691e")
  of "coral": (true, "#ff7f50")
  of "cornflowerblue": (true, "#6495ed")
  of "cornsilk": (true, "#fff8dc")
  of "crimson": (true, "#dc143c")
  of "darkblue": (true, "#00008b")
  of "darkcyan": (true, "#008b8b")
  of "darkgoldenrod": (true, "#b8860b")
  of "darkgray", "darkgrey": (true, "#a9a9a9")
  of "darkgreen": (true, "#006400")
  of "darkkhaki": (true, "#bdb76b")
  of "darkmagenta": (true, "#8b008b")
  of "darkolivegreen": (true, "#556b2f")
  of "darkorange": (true, "#ff8c00")
  of "darkorchid": (true, "#9932cc")
  of "darkred": (true, "#8b0000")
  of "darksalmon": (true, "#e9967a")
  of "darkseagreen": (true, "#8fbc8f")
  of "darkslateblue": (true, "#483d8b")
  of "darkslategray", "darkslategrey": (true, "#2f4f4f")
  of "darkturquoise": (true, "#00ced1")
  of "darkviolet": (true, "#9400d3")
  of "deeppink": (true, "#ff1493")
  of "deepskyblue": (true, "#00bfff")
  of "dimgray", "dimgrey": (true, "#696969")
  of "dodgerblue": (true, "#1e90ff")
  of "firebrick": (true, "#b22222")
  of "floralwhite": (true, "#fffaf0")
  of "forestgreen": (true, "#228b22")
  of "fuchsia", "magenta": (true, "#ff00ff")
  of "gainsboro": (true, "#dcdcdc")
  of "ghostwhite": (true, "#f8f8ff")
  of "gold": (true, "#ffd700")
  of "goldenrod": (true, "#daa520")
  of "gray", "grey": (true, "#808080")
  of "green": (true, "#008000")
  of "greenyellow": (true, "#adff2f")
  of "honeydew": (true, "#f0fff0")
  of "hotpink": (true, "#ff69b4")
  of "indianred": (true, "#cd5c5c")
  of "indigo": (true, "#4b0082")
  of "ivory": (true, "#fffff0")
  of "khaki": (true, "#f0e68c")
  of "lavender": (true, "#e6e6fa")
  of "lavenderblush": (true, "#fff0f5")
  of "lawngreen": (true, "#7cfc00")
  of "lemonchiffon": (true, "#fffacd")
  of "lightblue": (true, "#add8e6")
  of "lightcoral": (true, "#f08080")
  of "lightcyan": (true, "#e0ffff")
  of "lightgoldenrodyellow": (true, "#fafad2")
  of "lightgray", "lightgrey": (true, "#d3d3d3")
  of "lightgreen": (true, "#90ee90")
  of "lightpink": (true, "#ffb6c1")
  of "lightsalmon": (true, "#ffa07a")
  of "lightseagreen": (true, "#20b2aa")
  of "lightskyblue": (true, "#87cefa")
  of "lightslategray", "lightslategrey": (true, "#778899")
  of "lightsteelblue": (true, "#b0c4de")
  of "lightyellow": (true, "#ffffe0")
  of "lime": (true, "#00ff00")
  of "limegreen": (true, "#32cd32")
  of "linen": (true, "#faf0e6")
  of "maroon": (true, "#800000")
  of "mediumaquamarine": (true, "#66cdaa")
  of "mediumblue": (true, "#0000cd")
  of "mediumorchid": (true, "#ba55d3")
  of "mediumpurple": (true, "#9370db")
  of "mediumseagreen": (true, "#3cb371")
  of "mediumslateblue": (true, "#7b68ee")
  of "mediumspringgreen": (true, "#00fa9a")
  of "mediumturquoise": (true, "#48d1cc")
  of "mediumvioletred": (true, "#c71585")
  of "midnightblue": (true, "#191970")
  of "mintcream": (true, "#f5fffa")
  of "mistyrose": (true, "#ffe4e1")
  of "moccasin": (true, "#ffe4b5")
  of "navajowhite": (true, "#ffdead")
  of "navy": (true, "#000080")
  of "oldlace": (true, "#fdf5e6")
  of "olive": (true, "#808000")
  of "olivedrab": (true, "#6b8e23")
  of "orange": (true, "#ffa500")
  of "orangered": (true, "#ff4500")
  of "orchid": (true, "#da70d6")
  of "palegoldenrod": (true, "#eee8aa")
  of "palegreen": (true, "#98fb98")
  of "paleturquoise": (true, "#afeeee")
  of "palevioletred": (true, "#db7093")
  of "papayawhip": (true, "#ffefd5")
  of "peachpuff": (true, "#ffdab9")
  of "peru": (true, "#cd853f")
  of "pink": (true, "#ffc0cb")
  of "plum": (true, "#dda0dd")
  of "powderblue": (true, "#b0e0e6")
  of "purple": (true, "#800080")
  of "rebeccapurple": (true, "#663399")
  of "red": (true, "#ff0000")
  of "rosybrown": (true, "#bc8f8f")
  of "royalblue": (true, "#4169e1")
  of "saddlebrown": (true, "#8b4513")
  of "salmon": (true, "#fa8072")
  of "sandybrown": (true, "#f4a460")
  of "seagreen": (true, "#2e8b57")
  of "seashell": (true, "#fff5ee")
  of "sienna": (true, "#a0522d")
  of "silver": (true, "#c0c0c0")
  of "skyblue": (true, "#87ceeb")
  of "slateblue": (true, "#6a5acd")
  of "slategray", "slategrey": (true, "#708090")
  of "snow": (true, "#fffafa")
  of "springgreen": (true, "#00ff7f")
  of "steelblue": (true, "#4682b4")
  of "tan": (true, "#d2b48c")
  of "teal": (true, "#008080")
  of "thistle": (true, "#d8bfd8")
  of "tomato": (true, "#ff6347")
  of "turquoise": (true, "#40e0d0")
  of "violet": (true, "#ee82ee")
  of "wheat": (true, "#f5deb3")
  of "white": (true, "#ffffff")
  of "whitesmoke": (true, "#f5f5f5")
  of "yellow": (true, "#ffff00")
  of "yellowgreen": (true, "#9acd32")
  else: (false, "")

func tryParseCssColor*(val: string; currentColor = rgba(0, 0, 0, 255)): tuple[ok: bool, color: RgbaColor] =
  let s = val.strip().toLowerAscii()
  if s.len == 0:
    return (false, rgba(0, 0, 0, 0))
  if s == "transparent":
    return (true, rgba(0, 0, 0, 0))
  if s == "currentcolor":
    return (true, currentColor)
  if s.startsWith("#"):
    return tryParseHexColor(s)
  if (s.startsWith("rgb(") or s.startsWith("rgba(")) and s.endsWith(")"):
    let inner = s[s.find('(') + 1 .. ^2].strip()
    if ',' in inner:
      let parts = inner.split(',')
      if parts.len == 3 or parts.len == 4:
        let r = parseCssChannel(parts[0])
        let g = parseCssChannel(parts[1])
        let b = parseCssChannel(parts[2])
        if r.ok and g.ok and b.ok:
          if parts.len == 4:
            let a = parseCssAlpha(parts[3])
            if a.ok: return (true, rgba(r.val, g.val, b.val, a.val))
          else:
            return (true, rgba(r.val, g.val, b.val, 255))
    else:
      # CSS Color 4 space syntax: `rgb(r g b)` or `rgb(r g b / a)`
      let slashIdx = inner.find('/')
      let rgbPart = if slashIdx >= 0: inner[0 ..< slashIdx].strip() else: inner
      let alphaPart = if slashIdx >= 0: inner[slashIdx + 1 .. ^1].strip() else: ""
      let parts = rgbPart.splitWhitespace()
      if parts.len == 3:
        let r = parseCssChannel(parts[0])
        let g = parseCssChannel(parts[1])
        let b = parseCssChannel(parts[2])
        if r.ok and g.ok and b.ok:
          if slashIdx >= 0:
            let a = parseCssAlpha(alphaPart)
            if a.ok: return (true, rgba(r.val, g.val, b.val, a.val))
          else:
            return (true, rgba(r.val, g.val, b.val, 255))
    return (false, rgba(0, 0, 0, 0))

  if (s.startsWith("hsl(") or s.startsWith("hsla(")) and s.endsWith(")"):
    let inner = s[s.find('(') + 1 .. ^2].strip()
    if ',' in inner:
      let parts = inner.split(',')
      if parts.len == 3 or parts.len == 4:
        let h = parseCssHueDeg(parts[0])
        let sat = parsePercentUnit(parts[1])
        let lig = parsePercentUnit(parts[2])
        if h.ok and sat.ok and lig.ok:
          if parts.len == 4:
            let a = parseCssAlpha(parts[3])
            if a.ok: return (true, hslToRgba(h.deg, sat.unit, lig.unit, a.val))
          else:
            return (true, hslToRgba(h.deg, sat.unit, lig.unit, 255))
    else:
      let slashIdx = inner.find('/')
      let hslPart = if slashIdx >= 0: inner[0 ..< slashIdx].strip() else: inner
      let alphaPart = if slashIdx >= 0: inner[slashIdx + 1 .. ^1].strip() else: ""
      let parts = hslPart.splitWhitespace()
      if parts.len == 3:
        let h = parseCssHueDeg(parts[0])
        let sat = parsePercentUnit(parts[1])
        let lig = parsePercentUnit(parts[2])
        if h.ok and sat.ok and lig.ok:
          if slashIdx >= 0:
            let a = parseCssAlpha(alphaPart)
            if a.ok: return (true, hslToRgba(h.deg, sat.unit, lig.unit, a.val))
          else:
            return (true, hslToRgba(h.deg, sat.unit, lig.unit, 255))
    return (false, rgba(0, 0, 0, 0))

  let named = lookupNamedCssColor4(s)
  if named.ok:
    return tryParseHexColor(named.hex)
  (false, rgba(0, 0, 0, 0))

func parseCssColor*(val: string; fallback: RgbaColor;
                    currentColor: RgbaColor): RgbaColor =
  let s = val.strip().toLowerAscii()
  if s == "none":
    return rgba(0, 0, 0, 0)
  let res = tryParseCssColor(s, currentColor)
  if res.ok: res.color else: fallback

func parseCssColor*(val: string; fallback: RgbaColor): RgbaColor =
  parseCssColor(val, fallback, fallback)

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
    uaReset: false,
  )

# ---------------------------------------------------------------------------
# W3C Selectors Level 3 Parser, Specificity & Matching
# ---------------------------------------------------------------------------

func stripCssComments(css: string): string =
  result = newStringOfCap(css.len)
  var i = 0
  while i < css.len:
    if i + 1 < css.len and css[i] == '/' and css[i + 1] == '*':
      let closeIdx = css.find("*/", i + 2)
      if closeIdx < 0: break
      i = closeIdx + 2
    else:
      result.add css[i]
      inc i

func parseCompoundSelector(raw: string; comb: SelectorCombinator): CompoundSelector =
  result = CompoundSelector(combinator: comb)
  var i = 0
  let n = raw.len
  while i < n:
    case raw[i]
    of '*':
      if result.tag.len == 0:
        result.tag = "*"
      inc i
    of '#':
      inc i
      let s = i
      while i < n and raw[i] notin {'.', '#', '[', ':', ' ', '>'}:
        inc i
      if i > s:
        result.id = raw[s ..< i]
    of '.':
      inc i
      let s = i
      while i < n and raw[i] notin {'.', '#', '[', ':', ' ', '>'}:
        inc i
      if i > s:
        result.classes.add raw[s ..< i].toLowerAscii()
    of '[':
      let closeB = raw.find(']', i + 1)
      if closeB < 0: break
      let inner = raw[i + 1 ..< closeB].strip()
      let eq = inner.find('=')
      if eq < 0:
        if inner.len > 0:
          result.attrs.add AttrMatcher(name: inner.toLowerAscii(), hasVal: false)
      else:
        let aname = inner[0 ..< eq].strip().toLowerAscii()
        var aval = inner[eq + 1 .. ^1].strip()
        if aval.len >= 2 and ((aval[0] == '"' and aval[^1] == '"') or
                              (aval[0] == '\'' and aval[^1] == '\'')):
          aval = aval[1 .. ^2]
        if aname.len > 0:
          result.attrs.add AttrMatcher(name: aname, val: aval, hasVal: true)
      i = closeB + 1
    else:
      let s = i
      while i < n and raw[i] notin {'.', '#', '[', ':', ' ', '>'}:
        inc i
      if i > s:
        result.tag = raw[s ..< i].toLowerAscii()
      else:
        inc i

func parseComplexSelector*(rawSel: string): tuple[parts: seq[CompoundSelector], spec: CssSpecificity] =
  var parts: seq[CompoundSelector] = @[]
  var spec = CssSpecificity()
  var i = 0
  let s = rawSel.strip()
  let n = s.len
  var nextComb = scNone

  while i < n:
    while i < n and s[i] in Whitespace:
      inc i
    if i >= n: break
    if s[i] == '>':
      nextComb = scChild
      inc i
      continue

    let start = i
    var inBracket = false
    var quoteChar = '\0'
    while i < n:
      let ch = s[i]
      if quoteChar != '\0':
        if ch == quoteChar: quoteChar = '\0'
      elif inBracket:
        if ch in {'"', '\''}: quoteChar = ch
        elif ch == ']': inBracket = false
      else:
        if ch == '[': inBracket = true
        elif ch in Whitespace or ch == '>': break
      inc i

    let tok = s[start ..< i].strip()
    if tok.len > 0:
      let comb = if parts.len == 0: scNone
                 elif nextComb == scNone: scDescendant
                 else: nextComb
      let cs = parseCompoundSelector(tok, comb)
      if cs.id.len > 0: inc spec.ids
      spec.classes += cs.classes.len + cs.attrs.len
      if cs.tag.len > 0 and cs.tag != "*": inc spec.tags
      parts.add cs
      nextComb = scDescendant

  (parts, spec)

func parseSelectorSpecificity*(sel: string): CssSpecificity =
  parseComplexSelector(sel).spec

proc parseLightweightCss*(css: string): seq[RichCssRule] =
  ## W3C Selectors Level 3 stylesheet parser supporting `*`, `tag`, `.class`,
  ## `#id`, `[attr]`, `[attr="val"]`, compound (`tag.class#id`), descendant
  ## (`A B`), child (`A > B`), comma lists (`h1, h2`), comments, and `!important`.
  ## A list is one rule, so its declarations are kept once.
  let cleaned = stripCssComments(css)
  var i = 0
  var order = 0
  let n = cleaned.len
  while i < n:
    let openB = cleaned.find('{', i)
    if openB < 0: break
    let closeB = cleaned.find('}', openB + 1)
    if closeB < 0: break
    let selList = cleaned[i ..< openB].strip()
    let body = cleaned[openB + 1 ..< closeB]
    let props = parseSafeInlineStyle(body)
    if selList.len > 0 and props.len > 0:
      var rule = RichCssRule(order: order + 1)
      for part in selList.split(','):
        let s = part.strip()
        if s.len > 0:
          let (parsedParts, spec) = parseComplexSelector(s)
          if parsedParts.len > 0:
            if rule.parts.len == 0:
              rule.selector = s
              rule.parts = parsedParts
              rule.specificity = spec
            else:
              rule.others.add RichSelector(parts: parsedParts, specificity: spec)
      if rule.parts.len > 0:
        inc order
        rule.props = props
        result.add rule
    i = closeB + 1

func getNodeAttrForSelector(node: RichNode; attrName: string): tuple[present: bool, val: string] =
  case attrName
  of "class":
    (node.classes.len > 0, node.classes.join(" "))
  of "data-tone":
    (node.tone.len > 0, node.tone)
  else:
    if attrName in node.attrs:
      return (true, node.attrs[attrName])
    for k, v in node.attrs:
      if k.toLowerAscii() == attrName:
        return (true, v)
    (false, "")

func matchesCompound(node: RichNode; cs: CompoundSelector): bool =
  if node.isNil or node.kind != rnkElement:
    return false
  if cs.tag.len > 0 and cs.tag != "*" and node.tag != cs.tag:
    return false
  if cs.id.len > 0:
    if node.attrs.getOrDefault("id", "") != cs.id:
      return false
  for cls in cs.classes:
    if cls notin node.classes:
      return false
  for am in cs.attrs:
    let (present, aval) = getNodeAttrForSelector(node, am.name)
    if not present: return false
    if am.hasVal and aval != am.val: return false
  true

proc matchesSelectorParts(parts: seq[CompoundSelector]; partIdx: int;
                          node: RichNode; ancestors: seq[RichNode];
                          ancEnd: int): bool =
  if not matchesCompound(node, parts[partIdx]):
    return false
  if partIdx == 0:
    return true
  let comb = parts[partIdx].combinator
  case comb
  of scChild:
    if ancEnd < 0: return false
    return matchesSelectorParts(parts, partIdx - 1, ancestors[ancEnd], ancestors, ancEnd - 1)
  of scDescendant:
    for k in countdown(ancEnd, 0):
      if matchesSelectorParts(parts, partIdx - 1, ancestors[k], ancestors, k - 1):
        return true
    return false
  of scNone:
    return true

func cmpSpecificity(a, b: CssSpecificity): int =
  result = cmp(a.inline, b.inline)
  if result != 0: return
  result = cmp(a.ids, b.ids)
  if result != 0: return
  result = cmp(a.classes, b.classes)
  if result != 0: return
  result = cmp(a.tags, b.tags)

proc matchedSpecificity(rule: RichCssRule; node: RichNode; ancestors: seq[RichNode];
                        spec: var CssSpecificity): bool =
  ## Whether a selector of `rule` matches, and the specificity of the strongest
  ## that does.
  template consider(selector: seq[CompoundSelector]; its: CssSpecificity) =
    if not result or cmpSpecificity(its, spec) > 0:
      if matchesSelectorParts(selector, selector.len - 1, node, ancestors, ancestors.len - 1):
        spec = its
        result = true
  if rule.parts.len == 0:
    # Fallback for hand-constructed `RichCssRule(selector: ..., props: ...)`
    let parsed = parseComplexSelector(rule.selector)
    if parsed.parts.len > 0: consider(parsed.parts, parsed.spec)
  else:
    consider(rule.parts, rule.specificity)
  for other in rule.others: consider(other.parts, other.specificity)

proc matchesRule*(rule: RichCssRule; node: RichNode; ancestors: seq[RichNode]): bool =
  var spec: CssSpecificity
  matchedSpecificity(rule, node, ancestors, spec)

# ---------------------------------------------------------------------------
# CSS Shorthand Expansion, Units & ComputedStyle Cascade
# ---------------------------------------------------------------------------

type
  MatchedDecl = object
    prop: string
    val: string
    important: bool
    spec: CssSpecificity
    order: int
    subOrder: int

func cmpDecl(a, b: MatchedDecl): int =
  result = cmp(a.important, b.important)
  if result != 0: return
  result = cmpSpecificity(a.spec, b.spec)
  if result != 0: return
  result = cmp(a.order, b.order)
  if result != 0: return
  result = cmp(a.subOrder, b.subOrder)

func splitCssTokensRespectParens(val: string): seq[string] =
  var cur = ""
  var depth = 0
  for ch in val:
    if ch == '(':
      inc depth
      cur.add ch
    elif ch == ')':
      if depth > 0: dec depth
      cur.add ch
    elif ch in Whitespace and depth == 0:
      if cur.len > 0:
        result.add cur
        cur.setLen(0)
    else:
      cur.add ch
  if cur.len > 0:
    result.add cur

func expandBox4(val: string): tuple[ok: bool, t, r, b, l: string] =
  let toks = val.splitWhitespace()
  case toks.len
  of 1: (true, toks[0], toks[0], toks[0], toks[0])
  of 2: (true, toks[0], toks[1], toks[0], toks[1])
  of 3: (true, toks[0], toks[1], toks[2], toks[1])
  of 4: (true, toks[0], toks[1], toks[2], toks[3])
  else: (false, "", "", "", "")

func isBorderStyleKeyword(tok: string): bool =
  tok in ["none", "hidden", "solid", "dashed", "dotted", "double", "groove", "ridge", "inset", "outset"]

func isLengthLike(tok: string): bool =
  let s = tok.toLowerAscii()
  if s == "0" or s in ["thin", "medium", "thick"]: return true
  if s.endsWith("px") or s.endsWith("em") or s.endsWith("rem") or s.endsWith("%"):
    return true
  false

proc addExpandedDecl(decls: var seq[MatchedDecl]; prop, val: string;
                     important: bool; spec: CssSpecificity;
                     order: int; subIdx: var int) =
  template push(p, v: string) =
    inc subIdx
    decls.add MatchedDecl(prop: p, val: v, important: important,
                          spec: spec, order: order, subOrder: subIdx)

  case prop
  of "margin":
    let b = expandBox4(val)
    if b.ok:
      push("margin-top", b.t)
      push("margin-right", b.r)
      push("margin-bottom", b.b)
      push("margin-left", b.l)
  of "padding":
    let b = expandBox4(val)
    if b.ok:
      push("padding-top", b.t)
      push("padding-right", b.r)
      push("padding-bottom", b.b)
      push("padding-left", b.l)
  of "border-width":
    let b = expandBox4(val)
    if b.ok:
      push("border-top-width", b.t)
      push("border-right-width", b.r)
      push("border-bottom-width", b.b)
      push("border-left-width", b.l)
  of "border":
    let low = val.strip().toLowerAscii()
    if low == "none" or low == "0":
      push("border-top-width", "0")
      push("border-right-width", "0")
      push("border-bottom-width", "0")
      push("border-left-width", "0")
      push("border-style", "none")
    else:
      let toks = splitCssTokensRespectParens(val)
      var bw = "medium"
      var bstyle = "none"
      var bcol = "currentcolor"
      var hasStyle = false
      for t in toks:
        let tl = t.toLowerAscii()
        if isBorderStyleKeyword(tl):
          bstyle = tl
          hasStyle = true
        elif isLengthLike(tl):
          bw = tl
        else:
          bcol = t
      if bstyle == "none" or (not hasStyle and bw == "0"):
        bw = "0"
      push("border-style", bstyle)
      push("border-top-width", bw)
      push("border-right-width", bw)
      push("border-bottom-width", bw)
      push("border-left-width", bw)
      push("border-color", bcol)
      push("border-top-color", bcol)
      push("border-right-color", bcol)
      push("border-bottom-color", bcol)
      push("border-left-color", bcol)
  of "border-top", "border-right", "border-bottom", "border-left":
    let side = prop
    let low = val.strip().toLowerAscii()
    if low == "none" or low == "0":
      push(side & "-width", "0")
    else:
      let toks = splitCssTokensRespectParens(val)
      var bw = "medium"
      var bstyle = "solid"
      var bcol = "currentcolor"
      for t in toks:
        let tl = t.toLowerAscii()
        if isBorderStyleKeyword(tl): bstyle = tl
        elif isLengthLike(tl): bw = tl
        else: bcol = t
      if bstyle == "none": bw = "0"
      push(side & "-width", bw)
      push(side & "-color", bcol)
  of "border-color":
    push("border-color", val)
    push("border-top-color", val)
    push("border-right-color", val)
    push("border-bottom-color", val)
    push("border-left-color", val)
  of "background":
    let toks = splitCssTokensRespectParens(val)
    if toks.len == 1:
      push("background-color", toks[0])
    else:
      for t in toks:
        if t.toLowerAscii() == "none":
          push("background-color", "transparent")
        elif tryParseCssColor(t).ok:
          push("background-color", t)
          break
  of "flex":
    let toks = val.splitWhitespace()
    if toks.len >= 1:
      if toks[0].toLowerAscii() == "none":
        push("flex-grow", "0")
        push("flex-basis", "auto")
      else:
        push("flex-grow", toks[0])
        if toks.len == 1:
          push("flex-basis", "0%")
        elif toks.len >= 3:
          push("flex-basis", toks[2])
  else:
    push(prop, val)

func tryParseCssLength*(raw: string; emBase, remBase: float32;
                        pctBase = -1.0'f32): tuple[ok: bool, px: float32, isPct: bool, pct: float32] =
  let s = raw.strip().toLowerAscii()
  if s.len == 0 or s == "auto" or s == "none":
    return (false, 0.0'f32, false, 0.0'f32)
  if s == "0":
    return (true, 0.0'f32, false, 0.0'f32)
  if s == "thin": return (true, 1.0'f32, false, 0.0'f32)
  if s == "medium": return (true, 3.0'f32, false, 0.0'f32)
  if s == "thick": return (true, 5.0'f32, false, 0.0'f32)
  try:
    if s.endsWith("px"):
      return (true, float32(parseFloat(s[0 .. ^3].strip())), false, 0.0'f32)
    if s.endsWith("rem"):
      return (true, float32(parseFloat(s[0 .. ^4].strip())) * remBase, false, 0.0'f32)
    if s.endsWith("em"):
      return (true, float32(parseFloat(s[0 .. ^3].strip())) * emBase, false, 0.0'f32)
    if s.endsWith("%"):
      let p = float32(parseFloat(s[0 .. ^2].strip()))
      let px = if pctBase >= 0.0'f32: pctBase * (p / 100.0'f32) else: 0.0'f32
      return (true, px, true, p)
  except ValueError:
    discard
  (false, 0.0'f32, false, 0.0'f32)

func toneColors*(th: RichTheme; tone: string): tuple[fg, bg: RgbaColor] =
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

func defaultDisplayForTag(tag: string): CssDisplay =
  case tag
  of "span", "small", "strong", "b", "em", "i", "del", "s", "u", "mark",
     "code", "kbd", "sub", "sup", "a", "img", "br":
    cdInline
  of "table": cdTable
  of "li": cdListItem
  else: cdBlock

func rootComputedStyle*(opts: LayoutOptions): ComputedStyle =
  let fs = float32(opts.baseFontSize)
  ComputedStyle(
    color: opts.theme.textBody,
    fontSize: fs,
    fontWeight: 400,
    italic: false,
    fontFamily: rffSans,
    lineHeight: fs * 1.48'f32,
    lineHeightIsRatio: true,
    lineHeightRatio: 1.48'f32,
    textAlign: ctaLeft,
    display: cdBlock,
    backgroundColor: rgba(0, 0, 0, 0),
    borderColor: opts.theme.textBody,
    borderTopColor: opts.theme.textBody,
    borderRightColor: opts.theme.textBody,
    borderBottomColor: opts.theme.textBody,
    borderLeftColor: opts.theme.textBody,
    width: -1.0'f32,
    height: -1.0'f32,
    maxWidth: -1.0'f32,
    opacity: 1.0'f32,
  )

const MaxFontSize = 10_000'f32
  ## The largest font size, in pixels, as browsers have it; an `int` everywhere.

proc resolveComputedStyle*(node: RichNode; ancestors: seq[RichNode];
                           parentStyle: ComputedStyle;
                           opts: LayoutOptions): ComputedStyle =
  ## Compute exact CSS ComputedStyle with W3C Selectors Level 3 specificity,
  ## `!important`, source-order cascade, shorthand expansion, and strict
  ## inherited vs non-inherited property semantics.
  let th = opts.theme
  let remBase = float32(opts.baseFontSize)

  # 1. Copy ONLY inherited CSS properties from parentStyle; initialize non-inherited to CSS initial values!
  result = ComputedStyle(
    color: parentStyle.color,
    fontSize: parentStyle.fontSize,
    fontWeight: parentStyle.fontWeight,
    italic: parentStyle.italic,
    fontFamily: parentStyle.fontFamily,
    lineHeight: parentStyle.lineHeight,
    lineHeightIsRatio: parentStyle.lineHeightIsRatio,
    lineHeightRatio: parentStyle.lineHeightRatio,
    textAlign: parentStyle.textAlign,
    underline: parentStyle.underline,
    strikethrough: parentStyle.strikethrough,
    # Non-inherited initial values
    display: if node.kind == rnkElement: defaultDisplayForTag(node.tag) else: cdInline,
    backgroundColor: rgba(0, 0, 0, 0),
    hasBackground: false,
    borderColor: parentStyle.color,
    borderTopColor: parentStyle.color,
    borderRightColor: parentStyle.color,
    borderBottomColor: parentStyle.color,
    borderLeftColor: parentStyle.color,
    width: -1.0'f32,
    height: -1.0'f32,
    maxWidth: -1.0'f32,
    opacity: 1.0'f32,
  )
  if node.isNil or node.kind != rnkElement:
    return

  # 2. Apply UA / CodeTracer tag & token defaults (lowest cascade priority, overridden by author CSS)
  let tokCol = tokenColor(th, node.classes, result.color)
  if tokCol != result.color:
    result.color = tokCol

  case node.tag
  of "strong", "b":
    result.fontWeight = 700
  of "em", "i":
    result.italic = true
  of "del", "s":
    result.strikethrough = true
  of "u":
    result.underline = true
  of "small":
    result.fontSize = max(11.0'f32, parentStyle.fontSize - 2.0'f32)
  of "code", "kbd":
    result.fontFamily = rffMono
    if not opts.uaReset:
      result.fontSize = max(12.0'f32, parentStyle.fontSize - 1.0'f32)
      result.color = th.codeInlineFg
      result.backgroundColor = th.codeInlineBg
      result.hasBackground = true
  of "a":
    if not opts.uaReset:
      result.color = th.link
    result.underline = true
  of "h1", "h2", "h3", "h4", "h5", "h6":
    result.fontWeight = 700
    if not opts.uaReset:
      let lvl = parseInt($node.tag[1])
      result.fontSize = float32(case lvl
        of 1: opts.baseFontSize + 11
        of 2: opts.baseFontSize + 6
        of 3: opts.baseFontSize + 3
        else: opts.baseFontSize + 1)
      result.color = th.textHeading
      result.marginTop = if lvl <= 2: 10.0'f32 else: 6.0'f32
      result.marginBottom = if lvl <= 2: 10.0'f32 else: 6.0'f32
      result.lineHeightRatio = 1.32'f32
      result.lineHeightIsRatio = true
  of "p":
    if not opts.uaReset:
      result.marginBottom = 8.0'f32
  of "summary":
    result.fontWeight = 700
    if not opts.uaReset:
      result.marginBottom = 8.0'f32
  of "span":
    if node.hasClass("ct-bh-mono"):
      result.fontFamily = rffMono
    if node.hasClass("ct-bh-strong") or node.hasClass("ct-bh-key"):
      result.fontWeight = 700
  else:
    discard

  # 3. Collect all matching stylesheet + inline declarations & sort by CSS Cascade order
  var decls: seq[MatchedDecl] = @[]
  var subIdx = 0
  for rIdx, rule in opts.cssRules:
    var effSpec: CssSpecificity
    if matchedSpecificity(rule, node, ancestors, effSpec):
      let effOrder = if rule.order > 0: rule.order else: rIdx + 1
      for sp in rule.props:
        addExpandedDecl(decls, sp.prop, sp.val, sp.important, effSpec, effOrder, subIdx)

  let inlineSpec = CssSpecificity(inline: 1)
  for sp in node.inlineStyle:
    addExpandedDecl(decls, sp.prop, sp.val, sp.important, inlineSpec, opts.cssRules.len + 1000, subIdx)

  if decls.len == 0:
    if result.lineHeightIsRatio:
      result.lineHeight = result.fontSize * result.lineHeightRatio
    result.borderColor = result.color
    result.borderTopColor = result.color
    result.borderRightColor = result.color
    result.borderBottomColor = result.color
    result.borderLeftColor = result.color
    return

  decls.sort(cmpDecl)

  # 4a. Pass 1: Resolve `font-size` and `color` first (needed for `em` and `currentcolor`)
  for d in decls:
    let low = d.val.strip().toLowerAscii()
    case d.prop
    of "font-size":
      if low == "inherit":
        result.fontSize = parentStyle.fontSize
      elif low == "initial":
        result.fontSize = remBase
      else:
        let parsed = tryParseCssLength(low, parentStyle.fontSize, remBase, parentStyle.fontSize)
        if parsed.ok and parsed.px > 0.0'f32:
          result.fontSize = min(parsed.px, MaxFontSize)
    of "color":
      if low == "inherit":
        result.color = parentStyle.color
      elif low == "initial":
        result.color = th.textBody
      else:
        let c = tryParseCssColor(d.val, parentStyle.color)
        if c.ok:
          result.color = c.color
    else:
      discard

  let emBase = result.fontSize
  # Update default border color to currentColor
  result.borderColor = result.color
  result.borderTopColor = result.color
  result.borderRightColor = result.color
  result.borderBottomColor = result.color
  result.borderLeftColor = result.color

  if result.lineHeightIsRatio:
    result.lineHeight = result.fontSize * result.lineHeightRatio

  # 4b. Pass 2: Apply all other resolved declarations in exact cascade order
  var borderStyleNone = false
  for d in decls:
    let low = d.val.strip().toLowerAscii()
    case d.prop
    of "font-size", "color":
      discard
    of "font-weight":
      if low == "inherit": result.fontWeight = parentStyle.fontWeight
      elif low == "normal" or low == "initial": result.fontWeight = 400
      elif low == "bold": result.fontWeight = 700
      else:
        try:
          let w = parseInt(low)
          if w >= 100 and w <= 1000: result.fontWeight = w
        except ValueError: discard
    of "font-style":
      if low == "inherit": result.italic = parentStyle.italic
      elif low in ["italic", "oblique"]: result.italic = true
      elif low in ["normal", "initial"]: result.italic = false
    of "font-family":
      if low == "inherit": result.fontFamily = parentStyle.fontFamily
      elif "mono" in low or "courier" in low or "consolas" in low or "menlo" in low:
        result.fontFamily = rffMono
      else:
        result.fontFamily = rffSans
    of "line-height":
      if low == "inherit":
        result.lineHeight = parentStyle.lineHeight
        result.lineHeightIsRatio = parentStyle.lineHeightIsRatio
        result.lineHeightRatio = parentStyle.lineHeightRatio
      elif low == "normal" or low == "initial":
        result.lineHeightRatio = 1.48'f32
        result.lineHeightIsRatio = true
        result.lineHeight = result.fontSize * 1.48'f32
      else:
        let l = tryParseCssLength(low, emBase, remBase, emBase)
        if l.ok and l.px > 0.0'f32:
          result.lineHeight = l.px
          result.lineHeightIsRatio = false
        else:
          try:
            let mul = float32(parseFloat(low))
            if mul > 0.0'f32:
              result.lineHeightRatio = mul
              result.lineHeightIsRatio = true
              result.lineHeight = result.fontSize * mul
          except ValueError: discard
    of "text-align":
      case low
      of "inherit": result.textAlign = parentStyle.textAlign
      of "center": result.textAlign = ctaCenter
      of "right", "end": result.textAlign = ctaRight
      of "left", "start", "initial": result.textAlign = ctaLeft
      else: discard
    of "text-decoration":
      if low == "inherit":
        result.underline = parentStyle.underline
        result.strikethrough = parentStyle.strikethrough
      elif low == "none" or low == "initial":
        result.underline = false
        result.strikethrough = false
      else:
        result.underline = "underline" in low
        result.strikethrough = "line-through" in low
    of "display":
      case low
      of "block": result.display = cdBlock
      of "inline", "inline-block": result.display = cdInline
      of "flex", "inline-flex": result.display = cdFlex
      of "none": result.display = cdNone
      of "table": result.display = cdTable
      of "list-item": result.display = cdListItem
      of "inherit": result.display = parentStyle.display
      else: discard
    of "background-color":
      if low == "inherit":
        result.backgroundColor = parentStyle.backgroundColor
        result.hasBackground = parentStyle.hasBackground
        result.hasExplicitBg = true
      elif low == "initial" or low == "none":
        result.backgroundColor = rgba(0, 0, 0, 0)
        result.hasBackground = false
        result.hasExplicitBg = true
      else:
        let c = tryParseCssColor(d.val, result.color)
        if c.ok:
          result.backgroundColor = c.color
          result.hasBackground = c.color.a > 0
          result.hasExplicitBg = true
    of "margin-top":
      if low == "inherit":
        result.marginTop = parentStyle.marginTop
        result.hasExplicitMarginTop = true
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok:
          result.marginTop = l.px
          result.hasExplicitMarginTop = true
    of "margin-right":
      if low == "inherit": result.marginRight = parentStyle.marginRight
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok: result.marginRight = l.px
    of "margin-bottom":
      if low == "inherit":
        result.marginBottom = parentStyle.marginBottom
        result.hasExplicitMarginBottom = true
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok:
          result.marginBottom = l.px
          result.hasExplicitMarginBottom = true
    of "margin-left":
      if low == "inherit": result.marginLeft = parentStyle.marginLeft
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok: result.marginLeft = l.px
    of "padding-top":
      if low == "inherit": result.paddingTop = parentStyle.paddingTop; result.hasExplicitPadding = true
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok: result.paddingTop = max(0.0'f32, l.px); result.hasExplicitPadding = true
    of "padding-right":
      if low == "inherit": result.paddingRight = parentStyle.paddingRight; result.hasExplicitPadding = true
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok: result.paddingRight = max(0.0'f32, l.px); result.hasExplicitPadding = true
    of "padding-bottom":
      if low == "inherit": result.paddingBottom = parentStyle.paddingBottom; result.hasExplicitPadding = true
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok: result.paddingBottom = max(0.0'f32, l.px); result.hasExplicitPadding = true
    of "padding-left":
      if low == "inherit": result.paddingLeft = parentStyle.paddingLeft; result.hasExplicitPadding = true
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok: result.paddingLeft = max(0.0'f32, l.px); result.hasExplicitPadding = true
    of "border-style":
      borderStyleNone = (low == "none" or low == "hidden")
      result.hasExplicitBorder = true
    of "border-top-width":
      let l = tryParseCssLength(low, emBase, remBase)
      if l.ok: result.borderTopWidth = max(0.0'f32, l.px); result.hasExplicitBorder = true
    of "border-right-width":
      let l = tryParseCssLength(low, emBase, remBase)
      if l.ok: result.borderRightWidth = max(0.0'f32, l.px); result.hasExplicitBorder = true
    of "border-bottom-width":
      let l = tryParseCssLength(low, emBase, remBase)
      if l.ok: result.borderBottomWidth = max(0.0'f32, l.px); result.hasExplicitBorder = true
    of "border-left-width":
      let l = tryParseCssLength(low, emBase, remBase)
      if l.ok: result.borderLeftWidth = max(0.0'f32, l.px); result.hasExplicitBorder = true
    of "border-color":
      let c = tryParseCssColor(d.val, result.color)
      if c.ok:
        result.borderColor = c.color
        result.borderTopColor = c.color
        result.borderRightColor = c.color
        result.borderBottomColor = c.color
        result.borderLeftColor = c.color
        result.hasExplicitBorder = true
    of "border-top-color":
      let c = tryParseCssColor(d.val, result.color)
      if c.ok: result.borderTopColor = c.color; result.borderColor = c.color
    of "border-right-color":
      let c = tryParseCssColor(d.val, result.color)
      if c.ok: result.borderRightColor = c.color
    of "border-bottom-color":
      let c = tryParseCssColor(d.val, result.color)
      if c.ok: result.borderBottomColor = c.color
    of "border-left-color":
      let c = tryParseCssColor(d.val, result.color)
      if c.ok: result.borderLeftColor = c.color
    of "border-radius":
      let l = tryParseCssLength(low, emBase, remBase)
      if l.ok: result.borderRadius = max(0.0'f32, l.px)
    of "width":
      if low == "auto":
        result.hasWidth = false
        result.widthIsPercent = false
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok:
          result.hasWidth = true
          result.widthIsPercent = l.isPct
          result.widthPercent = l.pct
          result.width = max(0.0'f32, l.px)
    of "height":
      if low == "auto":
        result.hasHeight = false
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok and not l.isPct:
          result.hasHeight = true
          result.height = max(0.0'f32, l.px)
    of "min-width":
      let l = tryParseCssLength(low, emBase, remBase)
      if l.ok and not l.isPct: result.minWidth = max(0.0'f32, l.px)
    of "max-width":
      if low == "none": result.maxWidth = -1.0'f32
      else:
        let l = tryParseCssLength(low, emBase, remBase)
        if l.ok and not l.isPct: result.maxWidth = max(0.0'f32, l.px)
    of "box-sizing":
      result.boxSizingBorderBox = (low == "border-box")
    of "gap":
      let l = tryParseCssLength(low, emBase, remBase)
      if l.ok: result.gap = max(0.0'f32, l.px)
    of "flex-direction":
      result.flexDirection = if low == "column": cfdColumn else: cfdRow
    of "flex-grow":
      try:
        result.flexGrow = max(0.0'f32, float32(parseFloat(low)))
      except ValueError: discard
    of "flex-basis":
      result.flexBasisZero = (low in ["0", "0px", "0%"])
    of "opacity":
      try:
        result.opacity = clamp(float32(parseFloat(low)), 0.0'f32, 1.0'f32)
      except ValueError: discard
    else:
      discard

  if borderStyleNone:
    result.borderTopWidth = 0.0'f32
    result.borderRightWidth = 0.0'f32
    result.borderBottomWidth = 0.0'f32
    result.borderLeftWidth = 0.0'f32

proc resolveComputedStyleById*(nodes: seq[RichNode]; targetId: string;
                               opts: LayoutOptions): tuple[found: bool, style: ComputedStyle] =
  ## Convenience inspector: resolve exact `ComputedStyle` for `#targetId`.
  var ancestors: seq[RichNode] = @[]
  proc walk(ns: seq[RichNode]; parentStyle: ComputedStyle): tuple[found: bool, style: ComputedStyle] =
    for n in ns:
      if n.kind != rnkElement: continue
      let st = resolveComputedStyle(n, ancestors, parentStyle, opts)
      if n.attrs.getOrDefault("id", "") == targetId:
        return (true, st)
      ancestors.add n
      let sub = walk(n.children, st)
      discard ancestors.pop()
      if sub.found: return sub
    (false, rootComputedStyle(opts))
  walk(nodes, rootComputedStyle(opts))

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
    opacity: float32

  InlineWord = object
    text: string
    style: InlineStyle
    isBreak: bool
    padX: float32
    ownerIdx: int     ## Index into `inlineOwners` (-1 if anonymous text)

  InlineOwnerInfo = object
    id: string
    tag: string
    classes: seq[string]
    style: ComputedStyle
    hasBounds: bool
    minX, minY, maxX, maxY: float32

  LayoutCtx = ref object
    opts: LayoutOptions
    measure: TextMeasurer
    ops: seq[RichDrawOp]
    boxes: seq[LayoutBox]
    ancestors: seq[RichNode]
    curY: float32
    pendingMarginBottom: float32
    hasBlockSibling: bool
    effOpacity: float32

func computedToInline(st: ComputedStyle; effOpacity: float32): InlineStyle =
  let op = st.opacity * effOpacity
  InlineStyle(
    color: withOpacity(st.color, op),
    bgColor: withOpacity(st.backgroundColor, op),
    hasBg: st.hasBackground,
    family: st.fontFamily,
    fontSize: max(8, int(round(st.fontSize))),
    bold: st.fontWeight >= 600,
    italic: st.italic,
    underline: st.underline,
    strikethrough: st.strikethrough,
    opacity: op,
  )

proc collectInlineWords(ctx: LayoutCtx; node: RichNode; parentComputed: ComputedStyle;
                        parentOpacity: float32;
                        outWords: var seq[InlineWord];
                        owners: var seq[InlineOwnerInfo];
                        activeOwner = -1) =
  case node.kind
  of rnkText:
    let st = computedToInline(parentComputed, parentOpacity)
    var i = 0
    let s = node.text
    while i < s.len:
      if s[i] in {' ', '\t', '\r', '\n'}:
        while i < s.len and s[i] in {' ', '\t', '\r', '\n'}: inc i
        if outWords.len > 0 and not outWords[^1].isBreak and
           not outWords[^1].text.endsWith(" "):
          outWords.add InlineWord(text: " ", style: st, ownerIdx: activeOwner)
      else:
        let start = i
        while i < s.len and s[i] notin {' ', '\t', '\r', '\n'}: inc i
        outWords.add InlineWord(text: s[start ..< i], style: st, ownerIdx: activeOwner)
  of rnkElement:
    let cs = resolveComputedStyle(node, ctx.ancestors, parentComputed, ctx.opts)
    let nid = node.attrs.getOrDefault("id", "")
    if cs.display == cdNone:
      if nid.len > 0:
        ctx.boxes.add LayoutBox(id: nid, tag: node.tag, classes: node.classes,
                                x: 0, y: 0, w: 0, h: 0, style: cs)
      return

    let curOpacity = parentOpacity * cs.opacity
    if node.tag == "br":
      outWords.add InlineWord(isBreak: true, style: computedToInline(cs, curOpacity),
                              ownerIdx: activeOwner)
      return

    var ownerIdx = activeOwner
    if nid.len > 0:
      ownerIdx = owners.len
      owners.add InlineOwnerInfo(
        id: nid, tag: node.tag, classes: node.classes, style: cs,
        hasBounds: false, minX: 1e9'f32, minY: 1e9'f32, maxX: -1e9'f32, maxY: -1e9'f32,
      )

    let th = ctx.opts.theme
    var st = computedToInline(cs, curOpacity)
    if node.tag in ["code", "kbd"] and not ctx.opts.uaReset and not cs.hasExplicitBg:
      st.isCodePill = true
      let txt = textContent(node).strip()
      if txt.len > 0:
        outWords.add InlineWord(text: txt, style: st, padX: 3.5'f32, ownerIdx: ownerIdx)
      return
    if node.tag == "span" and (node.hasClass("ct-bh-badge") or node.hasClass("ct-org-tag")):
      let t = if node.tone.len > 0: node.tone
              elif node.hasClass("ct-org-tag"): "accent"
              else: "neutral"
      let (fg, bg) = toneColors(th, t)
      st.color = withOpacity(fg, curOpacity)
      st.bgColor = withOpacity(bg, curOpacity)
      st.hasBg = true
      st.isBadge = true
      st.bold = true
      st.fontSize = max(11, st.fontSize - 2)
      let txt = textContent(node).strip()
      if txt.len > 0:
        outWords.add InlineWord(text: txt, style: st, padX: 6.0'f32, ownerIdx: ownerIdx)
      return

    ctx.ancestors.add node
    for ch in node.children:
      ctx.collectInlineWords(ch, cs, curOpacity, outWords, owners, ownerIdx)
    discard ctx.ancestors.pop()

proc measureWord(ctx: LayoutCtx; w: InlineWord): float32 =
  ctx.measure(w.text, w.style.family, w.style.fontSize, w.style.bold, w.style.italic) +
    w.padX * 2.0'f32

proc emitInlineBlock(ctx: LayoutCtx; nodes: seq[RichNode];
                     x, maxW: float32; parentComputed: ComputedStyle;
                     alignOverride = ctaLeft; useAlign = false) =
  var words: seq[InlineWord] = @[]
  var owners: seq[InlineOwnerInfo] = @[]
  for n in nodes:
    ctx.collectInlineWords(n, parentComputed, ctx.effOpacity, words, owners)
  if words.len == 0:
    for ow in owners:
      ctx.boxes.add LayoutBox(id: ow.id, tag: ow.tag, classes: ow.classes,
                              x: x, y: ctx.curY, w: 0, h: 0, style: ow.style)
    return

  let align = if useAlign: alignOverride else: parentComputed.textAlign
  let lineH = max(float32(parentComputed.fontSize), parentComputed.lineHeight)
  let baselineOff = float32(parentComputed.fontSize) * 0.85'f32

  type LineRun = object
    isPill: bool
    relX: float32
    w: float32
    padX: float32
    text: string
    style: InlineStyle
    ownerIdx: int

  var lineRuns: seq[LineRun] = @[]
  var curRelX = 0.0'f32
  var lineHasContent = false

  proc flushLine() =
    if not lineHasContent and lineRuns.len == 0:
      return
    let lineW = curRelX
    let shiftX =
      case align
      of ctaLeft: 0.0'f32
      of ctaCenter: max(0.0'f32, (maxW - lineW) * 0.5'f32)
      of ctaRight: max(0.0'f32, maxW - lineW)
    for r in lineRuns:
      let rx = x + shiftX + r.relX
      if r.ownerIdx >= 0 and r.ownerIdx < owners.len:
        owners[r.ownerIdx].hasBounds = true
        owners[r.ownerIdx].minX = min(owners[r.ownerIdx].minX, rx)
        owners[r.ownerIdx].minY = min(owners[r.ownerIdx].minY, ctx.curY)
        owners[r.ownerIdx].maxX = max(owners[r.ownerIdx].maxX, rx + r.w)
        owners[r.ownerIdx].maxY = max(owners[r.ownerIdx].maxY, ctx.curY + lineH)
      if r.isPill:
        let pillH = float32(r.style.fontSize) + 6.0'f32
        let pillY = ctx.curY + (lineH - pillH) * 0.35'f32
        let rad = if r.style.isBadge: pillH * 0.45'f32
                  elif r.style.isCodePill: 4.0'f32
                  else: 2.0'f32
        ctx.ops.add RichDrawOp(
          kind: ropRoundedRect,
          x: rx, y: pillY, w: r.w, h: pillH,
          radius: rad,
          color: r.style.bgColor,
          strokeColor: withOpacity(ctx.opts.theme.borderSubtle, r.style.opacity),
          hasFill: true,
          hasStroke: r.style.isCodePill,
          strokeWidth: 1.0'f32,
        )
        ctx.ops.add RichDrawOp(
          kind: ropText,
          x: rx + r.padX,
          y: pillY + float32(r.style.fontSize) * 0.92'f32 + 1.5'f32,
          text: r.text,
          color: r.style.color,
          fontFamily: r.style.family,
          fontSize: r.style.fontSize,
          bold: r.style.bold,
          italic: r.style.italic,
          underline: r.style.underline,
          strikethrough: r.style.strikethrough,
        )
      else:
        ctx.ops.add RichDrawOp(
          kind: ropText,
          x: rx,
          y: ctx.curY + baselineOff,
          text: r.text,
          color: r.style.color,
          fontFamily: r.style.family,
          fontSize: r.style.fontSize,
          bold: r.style.bold,
          italic: r.style.italic,
          underline: r.style.underline,
          strikethrough: r.style.strikethrough,
        )
    ctx.curY += lineH
    lineRuns.setLen(0)
    curRelX = 0.0'f32
    lineHasContent = false

  var i = 0
  while i < words.len:
    let w = words[i]
    if w.isBreak:
      if lineHasContent:
        flushLine()
      else:
        ctx.curY += lineH
      inc i
      continue
    if w.text == " " and not lineHasContent:
      inc i
      continue

    let ww = ctx.measureWord(w)
    if lineHasContent and curRelX + ww > maxW and w.text != " ":
      flushLine()

    if not w.style.hasBg and w.text != " ":
      var merged = w.text
      var mergedW = ww
      var j = i + 1
      while j < words.len:
        let nxt = words[j]
        if nxt.isBreak or nxt.style.hasBg or nxt.style != w.style or nxt.ownerIdx != w.ownerIdx:
          break
        let nw = ctx.measureWord(nxt)
        if curRelX + mergedW + nw > maxW:
          break
        merged.add nxt.text
        mergedW += nw
        inc j
      lineRuns.add LineRun(
        isPill: false, relX: curRelX, w: mergedW, padX: 0.0'f32,
        text: merged, style: w.style, ownerIdx: w.ownerIdx,
      )
      curRelX += mergedW
      lineHasContent = true
      i = j
      continue

    if w.text == " ":
      curRelX += ww
      inc i
      continue

    if w.style.hasBg:
      lineRuns.add LineRun(
        isPill: true, relX: curRelX, w: ww, padX: w.padX,
        text: w.text, style: w.style, ownerIdx: w.ownerIdx,
      )
      let nextIsPunct = (i + 1 < words.len and words[i + 1].text.len > 0 and
                         words[i + 1].text[0] in {',', '.', ';', ':', ')', ']', '/', '!', '?'})
      curRelX += ww + (if nextIsPunct: 0.5'f32 else: 2.0'f32)
      lineHasContent = true
    inc i

  if lineHasContent:
    flushLine()

  for ow in owners:
    if ow.hasBounds:
      ctx.boxes.add LayoutBox(
        id: ow.id, tag: ow.tag, classes: ow.classes,
        x: ow.minX, y: ow.minY, w: max(0.0'f32, ow.maxX - ow.minX),
        h: max(0.0'f32, ow.maxY - ow.minY), style: ow.style,
      )
    else:
      ctx.boxes.add LayoutBox(
        id: ow.id, tag: ow.tag, classes: ow.classes,
        x: x, y: ctx.curY, w: 0, h: 0, style: ow.style,
      )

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

proc layoutSvgNode(ctx: LayoutCtx; svg: RichNode; x, maxW: float32; st: ComputedStyle) =
  var vbX = 0.0'f32; var vbY = 0.0'f32
  let hasAttrW = "width" in svg.attrs
  let hasAttrH = "height" in svg.attrs
  let attrW = parseFloatSafe(svg.attrs.getOrDefault("width", "400"), 400.0'f32)
  let attrH = parseFloatSafe(svg.attrs.getOrDefault("height", "140"), 140.0'f32)
  var vbW = attrW
  var vbH = attrH
  let vbStr = svg.attrs.getOrDefault("viewBox", svg.attrs.getOrDefault("viewbox", ""))
  if vbStr.len > 0:
    let parts = vbStr.splitWhitespace()
    if parts.len == 4:
      vbX = parseFloatSafe(parts[0], 0.0'f32)
      vbY = parseFloatSafe(parts[1], 0.0'f32)
      vbW = max(1.0'f32, parseFloatSafe(parts[2], vbW))
      vbH = max(1.0'f32, parseFloatSafe(parts[3], vbH))

  var targetW = maxW
  if st.hasWidth:
    targetW = if st.widthIsPercent: maxW * (st.widthPercent / 100.0'f32) else: st.width
  elif hasAttrW:
    targetW = min(maxW, attrW)
  let scaleX = targetW / max(1.0'f32, vbW)
  var targetH =
    if st.hasHeight: st.height
    elif hasAttrH and hasAttrW and attrW <= maxW: attrH
    else: vbH * scaleX
  let scaleY = targetH / max(1.0'f32, vbH)
  let scale = min(scaleX, scaleY)

  let ox = x + st.marginLeft
  let oy = ctx.curY + (if ctx.opts.uaReset or st.hasExplicitMarginTop: 0.0'f32 else: 4.0'f32)

  proc mapX(vx: float32): float32 = ox + (vx - vbX) * scaleX
  proc mapY(vy: float32): float32 = oy + (vy - vbY) * scaleY

  let svgId = svg.attrs.getOrDefault("id", "")
  if svgId.len > 0:
    ctx.boxes.add LayoutBox(id: svgId, tag: "svg", classes: svg.classes,
                            x: ox, y: oy, w: targetW, h: targetH, style: st)

  proc emitSvgChild(el: RichNode) =
    if el.kind != rnkElement: return
    let fillStr = el.attrs.getOrDefault("fill", "")
    let strokeStr = el.attrs.getOrDefault("stroke", "")
    let sw = max(1.0'f32, parseFloatSafe(el.attrs.getOrDefault("stroke-width", "1.5"), 1.5'f32) * min(scale, 1.5'f32))
    let hasFill = fillStr.len > 0 and fillStr.toLowerAscii() != "none"
    let hasStroke = strokeStr.len > 0 and strokeStr.toLowerAscii() != "none"
    let fillCol = if hasFill: withOpacity(parseCssColor(fillStr, ctx.opts.theme.accent, st.color), ctx.effOpacity)
                  else: rgba(0, 0, 0, 0)
    let strokeCol = if hasStroke: withOpacity(parseCssColor(strokeStr, ctx.opts.theme.borderPrimary, st.color), ctx.effOpacity)
                    else: rgba(0, 0, 0, 0)
    let elId = el.attrs.getOrDefault("id", "")

    case el.tag
    of "g":
      for ch in el.children: emitSvgChild(ch)
    of "rect":
      let rx = mapX(parseFloatSafe(el.attrs.getOrDefault("x", "0")))
      let ry = mapY(parseFloatSafe(el.attrs.getOrDefault("y", "0")))
      let rw = parseFloatSafe(el.attrs.getOrDefault("width", "0")) * scaleX
      let rh = parseFloatSafe(el.attrs.getOrDefault("height", "0")) * scaleY
      let rad = parseFloatSafe(el.attrs.getOrDefault("rx", "0")) * scale
      if elId.len > 0:
        ctx.boxes.add LayoutBox(id: elId, tag: "rect", classes: el.classes,
                                x: rx, y: ry, w: rw, h: rh, style: st)
      if rw > 0 and rh > 0:
        ctx.ops.add RichDrawOp(
          kind: if rad > 0.5'f32: ropRoundedRect else: ropRect,
          x: rx, y: ry, w: rw, h: rh, radius: rad,
          color: fillCol, strokeColor: strokeCol,
          hasFill: hasFill or not hasStroke, hasStroke: hasStroke,
          strokeWidth: sw,
        )
    of "line":
      let x1 = mapX(parseFloatSafe(el.attrs.getOrDefault("x1", "0")))
      let y1 = mapY(parseFloatSafe(el.attrs.getOrDefault("y1", "0")))
      let x2 = mapX(parseFloatSafe(el.attrs.getOrDefault("x2", "0")))
      let y2 = mapY(parseFloatSafe(el.attrs.getOrDefault("y2", "0")))
      ctx.ops.add RichDrawOp(
        kind: ropLine, x: x1, y: y1, x2: x2, y2: y2,
        strokeColor: if hasStroke: strokeCol else: ctx.opts.theme.borderSubtle,
        hasStroke: true, strokeWidth: sw,
      )
    of "circle":
      let cx = mapX(parseFloatSafe(el.attrs.getOrDefault("cx", "0")))
      let cy = mapY(parseFloatSafe(el.attrs.getOrDefault("cy", "0")))
      let r = parseFloatSafe(el.attrs.getOrDefault("r", "3")) * scale
      if elId.len > 0:
        ctx.boxes.add LayoutBox(id: elId, tag: "circle", classes: el.classes,
                                x: cx - r, y: cy - r, w: r * 2.0'f32, h: r * 2.0'f32, style: st)
      ctx.ops.add RichDrawOp(
        kind: ropCircle, x: cx, y: cy, radius: max(1.5'f32, r),
        color: fillCol, strokeColor: strokeCol,
        hasFill: hasFill, hasStroke: hasStroke, strokeWidth: sw,
      )
    of "polyline", "polygon":
      let rawPts = parseSvgPoints(el.attrs.getOrDefault("points", ""))
      var pts = newSeq[RichPoint](rawPts.len)
      for idx, p in rawPts:
        pts[idx] = RichPoint(x: mapX(p.x), y: mapY(p.y))
      if pts.len >= 2:
        ctx.ops.add RichDrawOp(
          kind: ropPolyline, points: pts, closed: el.tag == "polygon",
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
          kind: ropText, x: tx, y: ty, text: txt,
          color: if hasFill: fillCol else: ctx.opts.theme.textSubtle,
          fontFamily: rffMono, fontSize: fs, bold: bold,
        )
    else:
      discard

  for ch in svg.children:
    emitSvgChild(ch)
  ctx.curY = oy + targetH
  ctx.pendingMarginBottom = if ctx.opts.uaReset or st.hasExplicitMarginBottom: st.marginBottom else: 10.0'f32
  ctx.hasBlockSibling = true

# ---------------------------------------------------------------------------
# Block, Flex, Table & Code Layout Engine
# ---------------------------------------------------------------------------

proc layoutBlock(ctx: LayoutCtx; node: RichNode; x, maxW: float32;
                 parentStyle: ComputedStyle; depth = 0)

func resolveBoxWidth(st: ComputedStyle; availW: float32): tuple[outerW, innerW: float32] =
  let padH = st.paddingLeft + st.paddingRight
  let bdrH = st.borderLeftWidth + st.borderRightWidth
  var boxW: float32
  if st.hasWidth:
    let rawW = if st.widthIsPercent: availW * (st.widthPercent / 100.0'f32) else: st.width
    boxW = if st.boxSizingBorderBox: rawW else: rawW + padH + bdrH
  else:
    boxW = max(0.0'f32, availW - st.marginLeft - st.marginRight)
  if st.minWidth > 0.0'f32:
    let minOuter = if st.boxSizingBorderBox: st.minWidth else: st.minWidth + padH + bdrH
    boxW = max(boxW, minOuter)
  if st.maxWidth > 0.0'f32:
    let maxOuter = if st.boxSizingBorderBox: st.maxWidth else: st.maxWidth + padH + bdrH
    boxW = min(boxW, maxOuter)
  let innerW = max(0.0'f32, boxW - padH - bdrH)
  (boxW, innerW)

proc emitBoxChrome(ctx: LayoutCtx; x, y, w, h: float32; st: ComputedStyle;
                   bgSlot = -1) =
  let effOp = ctx.effOpacity
  let hasUniformBorder =
    st.borderTopWidth > 0.0'f32 and
    st.borderTopWidth == st.borderRightWidth and
    st.borderTopWidth == st.borderBottomWidth and
    st.borderTopWidth == st.borderLeftWidth and
    st.borderTopColor == st.borderRightColor and
    st.borderTopColor == st.borderBottomColor and
    st.borderTopColor == st.borderLeftColor

  let bgCol = withOpacity(st.backgroundColor, effOp)
  let bdrCol = withOpacity(st.borderTopColor, effOp)
  let op = RichDrawOp(
    kind: if st.borderRadius > 0.5'f32: ropRoundedRect else: ropRect,
    x: x, y: y, w: w, h: h,
    radius: st.borderRadius,
    color: bgCol,
    strokeColor: bdrCol,
    hasFill: st.hasBackground,
    hasStroke: hasUniformBorder,
    strokeWidth: if hasUniformBorder: st.borderTopWidth else: 0.0'f32,
  )
  if bgSlot >= 0:
    ctx.ops[bgSlot] = op
  elif op.hasFill or op.hasStroke:
    ctx.ops.add op

  if not hasUniformBorder:
    if st.borderTopWidth > 0.0'f32:
      ctx.ops.add RichDrawOp(kind: ropRect, x: x, y: y, w: w, h: st.borderTopWidth,
                             color: withOpacity(st.borderTopColor, effOp), hasFill: true)
    if st.borderBottomWidth > 0.0'f32:
      ctx.ops.add RichDrawOp(kind: ropRect, x: x, y: y + h - st.borderBottomWidth,
                             w: w, h: st.borderBottomWidth,
                             color: withOpacity(st.borderBottomColor, effOp), hasFill: true)
    if st.borderLeftWidth > 0.0'f32:
      ctx.ops.add RichDrawOp(kind: ropRect, x: x, y: y, w: st.borderLeftWidth, h: h,
                             color: withOpacity(st.borderLeftColor, effOp), hasFill: true)
    if st.borderRightWidth > 0.0'f32:
      ctx.ops.add RichDrawOp(kind: ropRect, x: x + w - st.borderRightWidth, y: y,
                             w: st.borderRightWidth, h: h,
                             color: withOpacity(st.borderRightColor, effOp), hasFill: true)

proc applyTopMarginCollapse(ctx: LayoutCtx; marginTop: float32) =
  if ctx.hasBlockSibling:
    ctx.curY += max(ctx.pendingMarginBottom, marginTop)
  else:
    ctx.curY += marginTop
  ctx.pendingMarginBottom = 0.0'f32

proc layoutTable(ctx: LayoutCtx; table: RichNode; x, maxW: float32; st: ComputedStyle) =
  var headerRows: seq[seq[RichNode]] = @[]
  var bodyRows: seq[seq[RichNode]] = @[]

  const MaxColumns = 1000   # what HTML allows a colspan to be
  func cellColspan(cell: RichNode): int =
    try: clamp(parseInt(cell.attrs.getOrDefault("colspan", "1").strip()), 1, MaxColumns)
    except ValueError: 1
  func columnsOf(row: seq[RichNode]): int =
    ## The columns of `row`: a column for every cell, and up to `MaxColumns`
    ## with what the cells span.
    for c in row: result += cellColspan(c)
    min(result, max(MaxColumns, row.len))
  func spanAt(row: seq[RichNode]; idx, col, colCount: int): int =
    ## The columns cell `idx` has from `col` on: what it spans, less what the
    ## cells after it need for one each.
    clamp(colCount - col - (row.high - idx), 1, cellColspan(row[idx]))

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
  for r in headerRows: colCount = max(colCount, columnsOf(r))
  for r in bodyRows: colCount = max(colCount, columnsOf(r))
  if colCount == 0: return

  let (tableOuterW, _) = resolveBoxWidth(st, maxW)
  let tableX = x + st.marginLeft
  let effW = max(60.0'f32, tableOuterW)

  var colWeights = newSeq[float32](colCount)
  for i in 0 ..< colCount: colWeights[i] = 8.0'f32
  proc sampleRow(r: seq[RichNode]) =
    var col = 0
    for idx, cell in r:
      let span = spanAt(r, idx, col, colCount)
      if span == 1 and col < colCount:
        let l = float32(clamp(textContent(cell).strip().len, 8, 30))
        if l > colWeights[col]: colWeights[col] = l
      col += span
  for r in headerRows: sampleRow(r)
  for r in bodyRows: sampleRow(r)

  var totalWeight = 0.0'f32
  for w in colWeights: totalWeight += w
  var colWidths = newSeq[float32](colCount)
  for i in 0 ..< colCount:
    colWidths[i] = max(48.0'f32, effW * (colWeights[i] / totalWeight))
  var sumW = 0.0'f32
  for w in colWidths: sumW += w
  if sumW > 0:
    let k = effW / sumW
    for i in 0 ..< colCount: colWidths[i] *= k

  let tableTop = ctx.curY
  let cellPadX = 10.0'f32
  let cellPadY = 7.0'f32
  let th = ctx.opts.theme
  let cellFont = max(12.0'f32, float32(ctx.opts.baseFontSize - 1))

  let outerBgIdx = ctx.ops.len
  ctx.ops.add RichDrawOp(kind: ropRoundedRect)

  proc renderRow(cells: seq[RichNode]; isHeader: bool; rowIdx: int) =
    let rowTop = ctx.curY
    let bgSlot = ctx.ops.len
    ctx.ops.add RichDrawOp(kind: ropRect)
    var maxCellBottom = rowTop + cellFont * 1.45'f32 + cellPadY * 2.0'f32
    var col = 0
    var cx = tableX
    var cellBoxes: seq[tuple[cell: RichNode; x, w: float32; st: ComputedStyle]] = @[]
    for idx, cell in cells:
      if col >= colCount: break
      let span = spanAt(cells, idx, col, colCount)
      var cw = 0.0'f32
      for sIdx in 0 ..< span:
        cw += colWidths[col + sIdx]
      ctx.curY = rowTop + cellPadY
      var cellParent = st
      cellParent.color = if isHeader: th.textHeading else: th.textBody
      cellParent.fontSize = cellFont
      cellParent.fontWeight = if isHeader: 700 else: 400
      cellParent.lineHeight = cellFont * 1.38'f32
      cellParent.lineHeightIsRatio = true
      cellParent.lineHeightRatio = 1.38'f32
      let cellSt = resolveComputedStyle(cell, ctx.ancestors, cellParent, ctx.opts)
      let padL = if cellSt.hasExplicitPadding: cellSt.paddingLeft else: cellPadX
      let padR = if cellSt.hasExplicitPadding: cellSt.paddingRight else: cellPadX
      let padT = if cellSt.hasExplicitPadding: cellSt.paddingTop else: cellPadY
      let padB = if cellSt.hasExplicitPadding: cellSt.paddingBottom else: cellPadY
      ctx.curY = rowTop + padT
      ctx.ancestors.add cell
      ctx.emitInlineBlock(cell.children, cx + padL, max(20.0'f32, cw - padL - padR), cellSt)
      discard ctx.ancestors.pop()
      if ctx.curY + padB > maxCellBottom:
        maxCellBottom = ctx.curY + padB
      cellBoxes.add (cell, cx, cw, cellSt)
      cx += cw
      col += span

    let rowH = maxCellBottom - rowTop
    for cb in cellBoxes:
      let cid = cb.cell.attrs.getOrDefault("id", "")
      if cid.len > 0:
        ctx.boxes.add LayoutBox(id: cid, tag: cb.cell.tag, classes: cb.cell.classes,
                                x: cb.x, y: rowTop, w: cb.w, h: rowH, style: cb.st)
    let bg =
      if isHeader: th.panelBg
      elif (rowIdx mod 2) == 1: th.rowAltBg
      else: th.cardBg
    ctx.ops[bgSlot] = RichDrawOp(
      kind: ropRect, x: tableX + 1.0'f32, y: rowTop,
      w: effW - 2.0'f32, h: rowH, color: bg, hasFill: true,
    )
    ctx.ops.add RichDrawOp(
      kind: ropLine, x: tableX, y: maxCellBottom, x2: tableX + effW, y2: maxCellBottom,
      strokeColor: th.borderSubtle, hasStroke: true, strokeWidth: 1.0'f32,
    )
    ctx.curY = maxCellBottom

  ctx.ancestors.add table
  for rIdx, r in headerRows: renderRow(r, true, rIdx)
  for rIdx, r in bodyRows: renderRow(r, false, rIdx)
  discard ctx.ancestors.pop()

  var vx = tableX
  for cIdx in 0 ..< colCount - 1:
    vx += colWidths[cIdx]
    ctx.ops.add RichDrawOp(
      kind: ropLine, x: vx, y: tableTop, x2: vx, y2: ctx.curY,
      strokeColor: th.borderSubtle, hasStroke: true, strokeWidth: 1.0'f32,
    )

  let tableH = ctx.curY - tableTop
  ctx.ops[outerBgIdx] = RichDrawOp(
    kind: ropRoundedRect, x: tableX, y: tableTop, w: effW, h: tableH,
    radius: 6.0'f32, color: th.cardBg, strokeColor: th.borderPrimary,
    hasFill: true, hasStroke: false,
  )
  ctx.ops.add RichDrawOp(
    kind: ropRoundedRect, x: tableX, y: tableTop, w: effW, h: tableH,
    radius: 6.0'f32, strokeColor: th.borderPrimary,
    hasFill: false, hasStroke: true, strokeWidth: 1.0'f32,
  )
  let tid = table.attrs.getOrDefault("id", "")
  if tid.len > 0:
    ctx.boxes.add LayoutBox(id: tid, tag: "table", classes: table.classes,
                            x: tableX, y: tableTop, w: effW, h: tableH, style: st)
  ctx.pendingMarginBottom = if ctx.opts.uaReset or st.hasExplicitMarginBottom: st.marginBottom else: 12.0'f32
  ctx.hasBlockSibling = true

proc layoutCodeBlock(ctx: LayoutCtx; pre: RichNode; x, maxW: float32; st: ComputedStyle) =
  let th = ctx.opts.theme
  let lang = pre.attrs.getOrDefault("data-lang", "").strip()
  let codeFont = max(12, ctx.opts.baseFontSize - 2)
  let lineH = float32(codeFont) * 1.46'f32
  let padX = 14.0'f32
  let headerH = if lang.len > 0: 24.0'f32 else: 10.0'f32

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

  let pid = pre.attrs.getOrDefault("id", "")
  if pid.len > 0:
    ctx.boxes.add LayoutBox(id: pid, tag: "pre", classes: pre.classes,
                            x: x, y: boxTop, w: maxW, h: boxH, style: st)
  ctx.curY = boxTop + boxH
  ctx.pendingMarginBottom = if ctx.opts.uaReset or st.hasExplicitMarginBottom: st.marginBottom else: 12.0'f32
  ctx.hasBlockSibling = true

func hasBlockChildren(node: RichNode): bool =
  for ch in node.children:
    if ch.kind == rnkElement and ch.tag in ["div", "p", "h1", "h2", "h3", "h4", "h5", "h6",
        "table", "pre", "ul", "ol", "dl", "dt", "dd", "blockquote", "svg",
        "section", "article", "header", "footer", "aside", "nav", "hr", "details", "summary"]:
      return true
  false

proc estimateIntrinsicWidth(ctx: LayoutCtx; node: RichNode; st: ComputedStyle; maxW: float32): float32 =
  let padH = st.paddingLeft + st.paddingRight
  let bdrH = st.borderLeftWidth + st.borderRightWidth
  if st.hasWidth:
    let rawW = if st.widthIsPercent: maxW * (st.widthPercent / 100.0'f32) else: st.width
    return if st.boxSizingBorderBox: rawW else: rawW + padH + bdrH
  let txt = textContent(node).strip()
  let tw = if txt.len > 0:
    ctx.measure(txt, st.fontFamily, max(8, int(round(st.fontSize))),
                st.fontWeight >= 600, st.italic)
  else: 0.0'f32
  min(maxW, tw + padH + bdrH)

proc layoutFlexContainer(ctx: LayoutCtx; node: RichNode; x, maxW: float32;
                         st: ComputedStyle; depth: int) =
  let (outerW, innerW) = resolveBoxWidth(st, maxW)
  let boxX = x + st.marginLeft
  let boxTop = ctx.curY
  let bgSlot = ctx.ops.len
  ctx.ops.add RichDrawOp(kind: ropRect) # placeholder

  let contentX = boxX + st.borderLeftWidth + st.paddingLeft
  let contentY = boxTop + st.borderTopWidth + st.paddingTop

  ctx.ancestors.add node
  let savedOpacity = ctx.effOpacity
  ctx.effOpacity = savedOpacity * st.opacity

  # Collect visible element children
  var items: seq[tuple[child: RichNode; style: ComputedStyle]] = @[]
  for ch in node.children:
    if ch.kind != rnkElement: continue
    let cst = resolveComputedStyle(ch, ctx.ancestors, st, ctx.opts)
    if cst.display == cdNone:
      let cid = ch.attrs.getOrDefault("id", "")
      if cid.len > 0:
        ctx.boxes.add LayoutBox(id: cid, tag: ch.tag, classes: ch.classes,
                                x: 0, y: 0, w: 0, h: 0, style: cst)
      continue
    items.add (ch, cst)

  var contentH = 0.0'f32
  if st.flexDirection == cfdColumn:
    var yPos = contentY
    for idx, it in items:
      if idx > 0: yPos += st.gap
      ctx.curY = yPos
      ctx.pendingMarginBottom = 0.0'f32
      ctx.hasBlockSibling = false
      ctx.layoutBlock(it.child, contentX, innerW, st, depth + 1)
      yPos = ctx.curY + ctx.pendingMarginBottom
    contentH = max(0.0'f32, yPos - contentY)
  else:
    # Horizontal flex row with exact `gap`, explicit widths, `flex-grow`, and intrinsic shrink-to-fit
    let gapTotal = if items.len > 1: st.gap * float32(items.len - 1) else: 0.0'f32
    var baseWidths = newSeq[float32](items.len)
    var usedW = gapTotal
    var totalGrow = 0.0'f32
    for idx, it in items:
      let iw =
        if it.style.flexBasisZero and not it.style.hasWidth: 0.0'f32
        else: ctx.estimateIntrinsicWidth(it.child, it.style, innerW)
      baseWidths[idx] = iw
      usedW += iw + it.style.marginLeft + it.style.marginRight
      totalGrow += it.style.flexGrow
    let freeSpace = max(0.0'f32, innerW - usedW)

    var curX = contentX
    var maxItemH = 0.0'f32
    for idx, it in items:
      var itemAllocW = baseWidths[idx]
      if totalGrow > 0.0'f32 and it.style.flexGrow > 0.0'f32:
        itemAllocW += freeSpace * (it.style.flexGrow / totalGrow)
      let itemAvailW = itemAllocW + it.style.marginLeft + it.style.marginRight
      let savedCurY = contentY
      ctx.curY = savedCurY
      ctx.pendingMarginBottom = 0.0'f32
      ctx.hasBlockSibling = false
      # Lay out flex item at (curX, contentY) constrained to itemAvailW
      let itemTop = contentY + it.style.marginTop
      ctx.curY = itemTop
      let itemBoxX = curX + it.style.marginLeft
      let itemBgSlot = ctx.ops.len
      ctx.ops.add RichDrawOp(kind: ropRect)
      let itemInnerX = itemBoxX + it.style.borderLeftWidth + it.style.paddingLeft
      let itemInnerW = max(0.0'f32, itemAllocW - it.style.paddingLeft - it.style.paddingRight -
                                     it.style.borderLeftWidth - it.style.borderRightWidth)
      let itemContentTop = itemTop + it.style.borderTopWidth + it.style.paddingTop
      ctx.curY = itemContentTop
      let prevOp = ctx.effOpacity
      ctx.effOpacity = prevOp * it.style.opacity
      ctx.ancestors.add it.child
      if it.style.display == cdFlex:
        ctx.curY = itemTop
        ctx.ops.setLen(itemBgSlot)
        ctx.layoutFlexContainer(it.child, curX, itemAvailW, it.style, depth + 1)
        let itemH = ctx.curY - itemTop + it.style.marginTop + it.style.marginBottom
        maxItemH = max(maxItemH, itemH)
        discard ctx.ancestors.pop()
        ctx.effOpacity = prevOp
        curX += itemAvailW + st.gap
        continue
      if hasBlockChildren(it.child):
        for gch in it.child.children:
          ctx.layoutBlock(gch, itemInnerX, itemInnerW, it.style, depth + 2)
        if ctx.hasBlockSibling:
          ctx.curY += ctx.pendingMarginBottom
      else:
        ctx.emitInlineBlock(it.child.children, itemInnerX, itemInnerW, it.style)
      discard ctx.ancestors.pop()
      let itemContentH = max(0.0'f32, ctx.curY - itemContentTop)
      let padV = it.style.paddingTop + it.style.paddingBottom
      let bdrV = it.style.borderTopWidth + it.style.borderBottomWidth
      let itemBoxH =
        if it.style.hasHeight:
          if it.style.boxSizingBorderBox: it.style.height
          else: it.style.height + padV + bdrV
        else:
          itemContentH + padV + bdrV
      ctx.emitBoxChrome(itemBoxX, itemTop, itemAllocW, itemBoxH, it.style, itemBgSlot)
      let cid = it.child.attrs.getOrDefault("id", "")
      if cid.len > 0:
        ctx.boxes.add LayoutBox(id: cid, tag: it.child.tag, classes: it.child.classes,
                                x: itemBoxX, y: itemTop, w: itemAllocW, h: itemBoxH,
                                style: it.style)
      ctx.effOpacity = prevOp
      maxItemH = max(maxItemH, itemBoxH + it.style.marginTop + it.style.marginBottom)
      curX += itemAvailW + st.gap
    contentH = maxItemH

  discard ctx.ancestors.pop()
  ctx.effOpacity = savedOpacity

  let padV = st.paddingTop + st.paddingBottom
  let bdrV = st.borderTopWidth + st.borderBottomWidth
  let outerH =
    if st.hasHeight:
      if st.boxSizingBorderBox: st.height else: st.height + padV + bdrV
    else:
      contentH + padV + bdrV

  ctx.emitBoxChrome(boxX, boxTop, outerW, outerH, st, bgSlot)
  let nid = node.attrs.getOrDefault("id", "")
  if nid.len > 0:
    ctx.boxes.add LayoutBox(id: nid, tag: node.tag, classes: node.classes,
                            x: boxX, y: boxTop, w: outerW, h: outerH, style: st)
  ctx.curY = boxTop + outerH
  ctx.pendingMarginBottom = st.marginBottom
  ctx.hasBlockSibling = true

proc layoutBlock(ctx: LayoutCtx; node: RichNode; x, maxW: float32;
                 parentStyle: ComputedStyle; depth = 0) =
  if depth > MaxRichDepth: return
  let th = ctx.opts.theme
  if node.kind == rnkText:
    let t = node.text.strip()
    if t.len > 0:
      ctx.applyTopMarginCollapse(0.0'f32)
      ctx.emitInlineBlock(@[node], x, maxW, parentStyle)
      ctx.pendingMarginBottom = if ctx.opts.uaReset: 0.0'f32 else: 6.0'f32
      ctx.hasBlockSibling = true
    return

  let st = resolveComputedStyle(node, ctx.ancestors, parentStyle, ctx.opts)
  let nid = node.attrs.getOrDefault("id", "")
  if st.display == cdNone:
    if nid.len > 0:
      ctx.boxes.add LayoutBox(id: nid, tag: node.tag, classes: node.classes,
                              x: 0, y: 0, w: 0, h: 0, style: st)
    return

  # Apply CSS 2.2 vertical margin collapsing before placing this block
  ctx.applyTopMarginCollapse(st.marginTop)

  if st.display == cdFlex:
    ctx.layoutFlexContainer(node, x, maxW, st, depth)
    return

  let savedOpacity = ctx.effOpacity
  ctx.effOpacity = savedOpacity * st.opacity

  case node.tag
  of "svg":
    ctx.layoutSvgNode(node, x, maxW, st)
    ctx.effOpacity = savedOpacity
    return
  of "table":
    ctx.layoutTable(node, x, maxW, st)
    ctx.effOpacity = savedOpacity
    return
  of "pre":
    if not ctx.opts.uaReset and not st.hasExplicitBg and not st.hasExplicitPadding:
      ctx.layoutCodeBlock(node, x, maxW, st)
      ctx.effOpacity = savedOpacity
      return
  else:
    discard

  # CodeTracer semantic cards / callouts / drawers (when not overridden by uaReset)
  let isCtCard = (not ctx.opts.uaReset) and (not st.hasExplicitBg) and (
    node.hasClass("ct-card") or node.hasClass("ct-bh-card") or
    node.hasClass("ct-visualizer") or node.hasClass("ct-event-card") or
    node.hasClass("ct-bh-stack"))

  if isCtCard:
    let top = ctx.curY
    let bgSlot = ctx.ops.len
    ctx.ops.add RichDrawOp(kind: ropRoundedRect)
    let padX = if node.tag in ["article", "section"]: 16.0'f32 else: 14.0'f32
    let padT = if node.tag in ["article", "section"]: 14.0'f32 else: 12.0'f32
    ctx.curY = top + padT
    ctx.pendingMarginBottom = 0.0'f32
    ctx.hasBlockSibling = false
    ctx.ancestors.add node
    for ch in node.children:
      ctx.layoutBlock(ch, x + padX, max(60.0'f32, maxW - padX * 2.0'f32), st, depth + 1)
    discard ctx.ancestors.pop()
    if ctx.hasBlockSibling:
      ctx.curY += ctx.pendingMarginBottom
    let cardH = max(32.0'f32, ctx.curY - top + 6.0'f32)
    let toneCol =
      if node.tone.len > 0: toneColors(th, node.tone).fg
      elif node.tag in ["article", "section"]: th.borderPrimary
      else: th.borderSubtle
    ctx.ops[bgSlot] = RichDrawOp(
      kind: ropRoundedRect, x: x, y: top, w: maxW, h: cardH,
      radius: 8.0'f32, color: withOpacity(th.cardBg, ctx.effOpacity),
      strokeColor: withOpacity(toneCol, ctx.effOpacity),
      hasFill: true, hasStroke: true, strokeWidth: 1.0'f32,
    )
    if node.tone.len > 0:
      ctx.ops.add RichDrawOp(
        kind: ropRect, x: x + 1.0'f32, y: top + 6.0'f32, w: 3.0'f32, h: cardH - 12.0'f32,
        color: withOpacity(toneCol, ctx.effOpacity), hasFill: true,
      )
    if nid.len > 0:
      ctx.boxes.add LayoutBox(id: nid, tag: node.tag, classes: node.classes,
                              x: x, y: top, w: maxW, h: cardH, style: st)
    ctx.curY = top + cardH
    ctx.pendingMarginBottom = if st.hasExplicitMarginBottom: st.marginBottom else: 12.0'f32
    ctx.hasBlockSibling = true
    ctx.effOpacity = savedOpacity
    return

  if node.tag == "div" and node.hasClass("ct-org-drawer") and not ctx.opts.uaReset and not st.hasExplicitBg:
    let top = ctx.curY
    let slot = ctx.ops.len
    ctx.ops.add RichDrawOp(kind: ropRoundedRect)
    ctx.curY += 7.0'f32
    var drawerSt = st
    drawerSt.color = th.textSubtle
    drawerSt.fontFamily = rffMono
    drawerSt.fontSize = max(11.0'f32, float32(ctx.opts.baseFontSize - 3))
    drawerSt.lineHeight = drawerSt.fontSize * 1.48'f32
    ctx.ancestors.add node
    ctx.emitInlineBlock(node.children, x + 12.0'f32, maxW - 24.0'f32, drawerSt)
    discard ctx.ancestors.pop()
    let h = ctx.curY - top + 4.0'f32
    ctx.ops[slot] = RichDrawOp(
      kind: ropRoundedRect, x: x, y: top, w: maxW, h: h,
      radius: 5.0'f32, color: th.panelBg, strokeColor: th.borderSubtle,
      hasFill: true, hasStroke: true, strokeWidth: 1.0'f32,
    )
    if nid.len > 0:
      ctx.boxes.add LayoutBox(id: nid, tag: "div", classes: node.classes,
                              x: x, y: top, w: maxW, h: h, style: st)
    ctx.curY = top + h
    ctx.pendingMarginBottom = 8.0'f32
    ctx.hasBlockSibling = true
    ctx.effOpacity = savedOpacity
    return

  if node.tag == "blockquote" and not ctx.opts.uaReset and not st.hasExplicitBg and not st.hasExplicitBorder:
    let top = ctx.curY
    let bgSlot = ctx.ops.len
    ctx.ops.add RichDrawOp(kind: ropRoundedRect)
    let tone = if node.tone.len > 0: node.tone else: "info"
    let (accentFg, accentBg) =
      if node.hasClass("ct-callout"): toneColors(th, tone)
      else: (th.accent, th.cardBg)
    ctx.curY += 10.0'f32
    ctx.pendingMarginBottom = 0.0'f32
    ctx.hasBlockSibling = false
    ctx.ancestors.add node
    for ch in node.children:
      if ch.kind == rnkElement and ch.hasClass("ct-callout-title"):
        var tSt = st
        tSt.color = accentFg
        tSt.fontSize = 12.0'f32
        tSt.fontWeight = 700
        tSt.lineHeight = 12.0'f32 * 1.3'f32
        ctx.emitInlineBlock(ch.children, x + 16.0'f32, maxW - 26.0'f32, tSt)
        ctx.curY += 3.0'f32
      else:
        ctx.layoutBlock(ch, x + 16.0'f32, max(60.0'f32, maxW - 26.0'f32), st, depth + 1)
    discard ctx.ancestors.pop()
    if ctx.hasBlockSibling:
      ctx.curY += ctx.pendingMarginBottom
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
    if nid.len > 0:
      ctx.boxes.add LayoutBox(id: nid, tag: "blockquote", classes: node.classes,
                              x: x, y: top, w: maxW, h: h, style: st)
    ctx.curY = top + h
    ctx.pendingMarginBottom = 10.0'f32
    ctx.hasBlockSibling = true
    ctx.effOpacity = savedOpacity
    return

  if node.tag == "hr":
    let (outerW, _) = resolveBoxWidth(st, maxW)
    let bx = x + st.marginLeft
    let top = ctx.curY + (if ctx.opts.uaReset: 0.0'f32 else: 6.0'f32)
    let h = max(1.0'f32, st.borderTopWidth)
    ctx.ops.add RichDrawOp(
      kind: ropRule, x: bx, y: top, x2: bx + outerW, y2: top,
      strokeColor: withOpacity(if st.hasExplicitBorder: st.borderTopColor else: th.borderSubtle, ctx.effOpacity),
      hasStroke: true, strokeWidth: h,
    )
    if nid.len > 0:
      ctx.boxes.add LayoutBox(id: nid, tag: "hr", classes: node.classes,
                              x: bx, y: top, w: outerW, h: h, style: st)
    ctx.curY = top + h
    ctx.pendingMarginBottom = if ctx.opts.uaReset or st.hasExplicitMarginBottom: st.marginBottom else: 14.0'f32
    ctx.hasBlockSibling = true
    ctx.effOpacity = savedOpacity
    return

  if node.tag in ["ul", "ol"]:
    let (outerW, innerW) = resolveBoxWidth(st, maxW)
    let bx = x + st.marginLeft
    let top = ctx.curY
    let bgSlot = ctx.ops.len
    ctx.ops.add RichDrawOp(kind: ropRect)
    let contentX = bx + st.borderLeftWidth + st.paddingLeft
    let contentTop = top + st.borderTopWidth + st.paddingTop
    ctx.curY = contentTop
    ctx.ancestors.add node
    var itemIdx = 0
    for ch in node.children:
      if ch.kind == rnkElement and ch.tag == "li":
        let liSt = resolveComputedStyle(ch, ctx.ancestors, st, ctx.opts)
        let liId = ch.attrs.getOrDefault("id", "")
        if liSt.display == cdNone:
          if liId.len > 0:
            ctx.boxes.add LayoutBox(id: liId, tag: "li", classes: ch.classes,
                                    x: 0, y: 0, w: 0, h: 0, style: liSt)
          continue
        inc itemIdx
        ctx.curY += liSt.marginTop
        let itemY = ctx.curY
        let isTask = ch.hasClass("ct-task")
        let indent = if ctx.opts.uaReset: 0.0'f32
                     elif isTask: 4.0'f32
                     else: 20.0'f32
        if not isTask and not ctx.opts.uaReset:
          if node.tag == "ul":
            ctx.ops.add RichDrawOp(
              kind: ropCircle, x: contentX + 7.0'f32,
              y: itemY + liSt.fontSize * 0.62'f32,
              radius: 2.6'f32, color: th.accent, hasFill: true,
            )
          else:
            ctx.ops.add RichDrawOp(
              kind: ropText, x: contentX, y: itemY + liSt.fontSize * 0.85'f32,
              text: $itemIdx & ".", color: th.textMuted,
              fontFamily: rffMono, fontSize: max(10, int(round(liSt.fontSize)) - 1), bold: true,
            )
        ctx.ancestors.add ch
        ctx.emitInlineBlock(ch.children, contentX + indent + liSt.paddingLeft,
                            max(24.0'f32, innerW - indent - liSt.paddingLeft - liSt.paddingRight), liSt)
        discard ctx.ancestors.pop()
        let liH = max(0.0'f32, ctx.curY - itemY)
        if liId.len > 0:
          ctx.boxes.add LayoutBox(id: liId, tag: "li", classes: ch.classes,
                                  x: contentX + indent, y: itemY,
                                  w: max(0.0'f32, innerW - indent), h: liH, style: liSt)
        ctx.curY += (if ctx.opts.uaReset or liSt.hasExplicitMarginBottom: liSt.marginBottom else: 4.0'f32)
    discard ctx.ancestors.pop()
    let outerH = max(0.0'f32, ctx.curY - contentTop) + st.paddingTop + st.paddingBottom +
                 st.borderTopWidth + st.borderBottomWidth
    ctx.emitBoxChrome(bx, top, outerW, outerH, st, bgSlot)
    if nid.len > 0:
      ctx.boxes.add LayoutBox(id: nid, tag: node.tag, classes: node.classes,
                              x: bx, y: top, w: outerW, h: outerH, style: st)
    ctx.curY = top + outerH
    ctx.pendingMarginBottom = if ctx.opts.uaReset or st.hasExplicitMarginBottom: st.marginBottom else: 6.0'f32
    ctx.hasBlockSibling = true
    ctx.effOpacity = savedOpacity
    return

  # General CSS Box Model Block (`div`, `p`, `h1..h6`, `section`, `article`, `dl`, `dt`, `dd`, `header`, `footer`, `aside`, `nav`, `summary`, `details`, etc.)
  let (outerW, innerW) = resolveBoxWidth(st, maxW)
  let boxX = x + st.marginLeft
  let boxTop = ctx.curY
  let bgSlot = ctx.ops.len
  ctx.ops.add RichDrawOp(kind: ropRect) # placeholder filled after height is known

  let innerX = boxX + st.borderLeftWidth + st.paddingLeft
  let contentTop = boxTop + st.borderTopWidth + st.paddingTop
  ctx.curY = contentTop
  let blocksInside = hasBlockChildren(node)
  let establishesInnerBfc = (st.paddingTop > 0.0'f32 or st.borderTopWidth > 0.0'f32 or
                             st.paddingBottom > 0.0'f32 or st.borderBottomWidth > 0.0'f32)

  ctx.ancestors.add node
  if blocksInside:
    let savedPending = ctx.pendingMarginBottom
    let savedHasSib = ctx.hasBlockSibling
    ctx.pendingMarginBottom = 0.0'f32
    ctx.hasBlockSibling = false
    for ch in node.children:
      ctx.layoutBlock(ch, innerX, innerW, st, depth + 1)
    if ctx.hasBlockSibling and (establishesInnerBfc or st.hasHeight or ctx.pendingMarginBottom > 0.0'f32):
      ctx.curY += ctx.pendingMarginBottom
    ctx.pendingMarginBottom = savedPending
    ctx.hasBlockSibling = savedHasSib
  else:
    ctx.emitInlineBlock(node.children, innerX, innerW, st)
  discard ctx.ancestors.pop()

  let contentH = max(0.0'f32, ctx.curY - contentTop)
  let padV = st.paddingTop + st.paddingBottom
  let bdrV = st.borderTopWidth + st.borderBottomWidth
  let outerH =
    if st.hasHeight:
      if st.boxSizingBorderBox: st.height
      else: st.height + padV + bdrV
    else:
      contentH + padV + bdrV

  ctx.emitBoxChrome(boxX, boxTop, outerW, outerH, st, bgSlot)

  # Decorative CodeTracer underline rule for h1/h2 in themed mode
  if not ctx.opts.uaReset and not st.hasExplicitBorder and node.tag in ["h1", "h2"]:
    let lvl = parseInt($node.tag[1])
    let ruleY = boxTop + outerH + 3.0'f32
    ctx.ops.add RichDrawOp(
      kind: ropRule, x: boxX, y: ruleY, x2: boxX + outerW, y2: ruleY,
      strokeColor: if lvl == 1: th.borderPrimary else: th.borderSubtle,
      hasStroke: true, strokeWidth: 1.0'f32,
    )

  if nid.len > 0:
    ctx.boxes.add LayoutBox(id: nid, tag: node.tag, classes: node.classes,
                            x: boxX, y: boxTop, w: outerW, h: outerH, style: st)

  ctx.curY = boxTop + outerH
  ctx.pendingMarginBottom = st.marginBottom
  ctx.hasBlockSibling = true
  ctx.effOpacity = savedOpacity

proc layoutWithBoxes*(nodes: seq[RichNode]; opts: LayoutOptions;
                      measurer: TextMeasurer = nil): LayoutResult =
  ## Lay out a sanitized Layer 1 `RichNode` tree into BOTH a `RichDisplayList`
  ## and per-element `LayoutBox` inspection records (for every element with `id`).
  let m = if measurer.isNil: fallbackMeasure else: measurer
  var ctx = LayoutCtx(
    opts: opts,
    measure: m,
    ops: newSeqOfCap[RichDrawOp](nodes.len * 4 + 32),
    boxes: @[],
    ancestors: @[],
    curY: opts.padY,
    pendingMarginBottom: 0.0'f32,
    hasBlockSibling: false,
    effOpacity: 1.0'f32,
  )
  let contentW = max(120.0'f32, float32(opts.widthPx) - opts.padX * 2.0'f32)
  let rootSt = rootComputedStyle(opts)
  for node in nodes:
    ctx.layoutBlock(node, opts.padX, contentW, rootSt)
  if ctx.hasBlockSibling:
    ctx.curY += ctx.pendingMarginBottom

  # Bounded as a float: a height past the range of `int` has no value there.
  const MaxPageHeight = 1e9'f32
  let totalH = max(64, int(min(ceil(ctx.curY + opts.padY), MaxPageHeight)))
  LayoutResult(
    displayList: RichDisplayList(
      width: opts.widthPx,
      height: totalH,
      bgColor: opts.theme.canvasBg,
      ops: ctx.ops,
    ),
    boxes: ctx.boxes,
  )

proc layoutHtmlWithBoxes*(rawHtml: string; opts: LayoutOptions;
                          measurer: TextMeasurer = nil): LayoutResult =
  let nodes = parseRichHtml(rawHtml)
  layoutWithBoxes(nodes, opts, measurer)

proc findBoxById*(res: LayoutResult; id: string): tuple[found: bool, box: LayoutBox] =
  for b in res.boxes:
    if b.id == id:
      return (true, b)
  (false, LayoutBox())

proc layoutRichNodes*(nodes: seq[RichNode]; opts: LayoutOptions;
                      measurer: TextMeasurer = nil): RichDisplayList =
  ## Lay out a sanitized Layer 1 `RichNode` tree into a backend-agnostic `RichDisplayList`.
  layoutWithBoxes(nodes, opts, measurer).displayList

proc layoutRichHtml*(rawHtml: string; opts: LayoutOptions;
                     measurer: TextMeasurer = nil): RichDisplayList =
  let nodes = parseRichHtml(rawHtml)
  layoutRichNodes(nodes, opts, measurer)
