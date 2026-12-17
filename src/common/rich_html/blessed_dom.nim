## rich_html/blessed_dom.nim
##
## Layer 1 of CodeTracer's shared Rich HTML Renderer:
## A strict, zero-JS, bounded Blessed-HTML DOM parser, sanitizer, inline-CSS
## filter, serializer, and plain-text extractor.
##
## Spec compliance on the supported subset:
## - WHATWG HTML5 §13.2.5.73 character reference decoding (exact Unicode UTF-8
##   named entities + full decimal/hex numeric references with U+FFFD surrogate/
##   out-of-range mapping and Windows-1252 C1 replacement table).
## - WHATWG HTML5 §13.2.6 implicit end-tag auto-closing (`<p>`, `<li>`,
##   `<dt>`/`<dd>`, `<td>`/`<th>`, `<tr>`, `<thead>`/`<tbody>`/`<tfoot>`,
##   implicit `<tbody>` around bare `<tr>` inside `<table>`).
## - SVG camelCase attribute preservation (`viewBox`, `preserveAspectRatio`).
##
## Security invariants (enforced unconditionally):
## - Strips `<script>`, `<style>`, `<iframe>`, `<object>`, `<embed>`, `<noscript>`,
##   `<template>`, `<form>`, `<meta>`, `<link>` including their entire subtrees.
## - Strips ALL `on*` event handler attributes.
## - Rejects `javascript:`, `vbscript:`, and non-image `data:` URLs in `href`/`src`.
## - Whitelists ONLY safe visual CSS declarations in `style="..."` and rejects
##   `url(...)`, `expression(...)`, `@import`, and `behavior:`.
## - Enforces hard bounds on input size, node count, and tree depth.

import std/[strutils, tables]
from std/unicode import Rune, toUTF8

const
  MaxRichInputBytes* = 512_000
  MaxRichNodes* = 8_192
  MaxRichDepth* = 32

  RichAllowedTags* = [
    # Headings & blocks
    "h1", "h2", "h3", "h4", "h5", "h6",
    "p", "div", "section", "header", "article", "footer", "aside", "nav",
    "blockquote", "pre", "hr", "br",
    "details", "summary",
    # Inline typography
    "span", "small", "strong", "b", "em", "i", "del", "s", "u", "mark",
    "code", "kbd", "sub", "sup", "a", "img",
    # Lists
    "ul", "ol", "li", "dl", "dt", "dd",
    # Tables
    "table", "thead", "tbody", "tfoot", "tr", "th", "td",
    # Safe inline vector graphics (sparklines, charts, custom visualizers)
    "svg", "g", "rect", "line", "polyline", "polygon", "circle", "ellipse",
    "path", "text",
  ]

  RichSvgTags* = [
    "svg", "g", "rect", "line", "polyline", "polygon", "circle", "ellipse",
    "path", "text",
  ]

  RichVoidTags* = ["br", "hr", "img"]

  RichDropContentTags* = [
    "script", "style", "noscript", "iframe", "object", "embed", "template",
    "form", "textarea", "select", "option", "meta", "link", "head",
  ]

  RichAllowedTones* = [
    "success", "error", "warning", "info", "neutral", "accent",
  ]

  RichAllowedAttrs* = [
    "class", "id", "data-tone", "data-lang", "data-kind", "data-badge",
    "data-priority", "data-checked", "style",
    "href", "src", "alt", "title", "open",
    "colspan", "rowspan", "align",
    # SVG geometry & paint attributes
    "width", "height", "viewbox", "preserveaspectratio",
    "x", "y", "x1", "y1", "x2", "y2",
    "cx", "cy", "r", "rx", "ry",
    "points", "d", "fill", "fill-opacity", "stroke", "stroke-width",
    "stroke-opacity", "stroke-linecap", "stroke-dasharray",
    "opacity", "font-size", "font-weight", "text-anchor",
  ]

  RichAllowedCssProps* = [
    "color", "background", "background-color",
    "border", "border-width", "border-style", "border-color",
    "border-left", "border-top", "border-bottom", "border-right",
    "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
    "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
    "border-radius",
    "padding", "padding-left", "padding-right", "padding-top", "padding-bottom",
    "margin", "margin-left", "margin-right", "margin-top", "margin-bottom",
    "font-size", "font-weight", "font-style", "font-family",
    "text-align", "text-decoration", "line-height",
    "width", "height", "min-width", "max-width",
    "box-sizing", "display", "gap", "opacity",
    "flex", "flex-direction", "flex-grow", "flex-shrink", "flex-basis",
    "align-items", "justify-content",
  ]

  # WHATWG HTML5 §13.2.6 tags that implicitly close an open `<p>` element
  PAutoCloseTriggers = [
    "article", "aside", "blockquote", "details", "div", "dl", "footer",
    "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "nav", "ol",
    "p", "pre", "section", "summary", "table", "ul",
  ]

  # WHATWG HTML5 §13.2.5.73 Windows-1252 C1 replacement table (0x80..0x9F)
  Win1252C1Table: array[0x80 .. 0x9F, int] = [
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
    0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
  ]

type
  RichNodeKind* = enum
    rnkText
    rnkElement

  RichStyleProp* = object
    prop*: string
    val*: string
    important*: bool

  RichNode* = ref object
    kind*: RichNodeKind
    tag*: string
    text*: string
    classes*: seq[string]
    tone*: string
    attrs*: Table[string, string]
    inlineStyle*: seq[RichStyleProp]
    children*: seq[RichNode]

func escapeHtml*(s: string): string =
  result = newStringOfCap(s.len + 16)
  for ch in s:
    case ch
    of '&': result.add "&amp;"
    of '<': result.add "&lt;"
    of '>': result.add "&gt;"
    of '"': result.add "&quot;"
    of '\'': result.add "&#39;"
    else: result.add ch

func lookupNamedEntity(ent: string): string =
  ## WHATWG HTML5 named character references -> exact UTF-8 Unicode strings.
  case ent
  # Core XML/HTML entities
  of "amp", "AMP": "&"
  of "lt", "LT": "<"
  of "gt", "GT": ">"
  of "quot", "QUOT": "\""
  of "apos": "'"
  # Spaces & punctuation
  of "nbsp", "NonBreakingSpace": "\u00A0"
  of "ensp": "\u2002"
  of "emsp": "\u2003"
  of "thinsp": "\u2009"
  of "mdash": "\u2014"
  of "ndash": "\u2013"
  of "hellip", "mldr": "\u2026"
  of "bull", "bullet": "\u2022"
  of "middot", "centerdot": "\u00B7"
  of "laquo": "\u00AB"
  of "raquo": "\u00BB"
  of "lsaquo": "\u2039"
  of "rsaquo": "\u203A"
  of "lsquo": "\u2018"
  of "rsquo": "\u2019"
  of "ldquo": "\u201C"
  of "rdquo": "\u201D"
  of "sbquo": "\u201A"
  of "bdquo": "\u201E"
  of "sect": "\u00A7"
  of "para": "\u00B6"
  of "dagger": "\u2020"
  of "Dagger": "\u2021"
  of "iexcl": "\u00A1"
  of "iquest": "\u00BF"
  of "shy": "\u00AD"
  # Arrows
  of "rarr", "rightarrow": "\u2192"
  of "larr", "leftarrow": "\u2190"
  of "uarr", "uparrow": "\u2191"
  of "darr", "downarrow": "\u2193"
  of "harr", "leftrightarrow": "\u2194"
  of "rArr", "Rightarrow": "\u21D2"
  of "lArr", "Leftarrow": "\u21D0"
  of "uArr", "Uparrow": "\u21D1"
  of "dArr", "Downarrow": "\u21D3"
  of "hArr", "Leftrightarrow": "\u21D4"
  # Symbols, currency, copyright
  of "copy", "COPY": "\u00A9"
  of "reg", "REG": "\u00AE"
  of "trade", "TRADE": "\u2122"
  of "deg": "\u00B0"
  of "euro": "\u20AC"
  of "pound": "\u00A3"
  of "yen": "\u00A5"
  of "cent": "\u00A2"
  of "curren": "\u00A4"
  # Math & logic
  of "times": "\u00D7"
  of "divide": "\u00F7"
  of "minus": "\u2212"
  of "plusmn": "\u00B1"
  of "le", "leq": "\u2264"
  of "ge", "geq": "\u2265"
  of "ne", "neq": "\u2260"
  of "equiv": "\u2261"
  of "asymp", "approx": "\u2248"
  of "infin": "\u221E"
  of "sum": "\u2211"
  of "prod": "\u220F"
  of "radic": "\u221A"
  of "micro": "\u00B5"
  of "not": "\u00AC"
  of "and": "\u2227"
  of "or": "\u2228"
  of "empty": "\u2205"
  of "isin": "\u2208"
  of "notin": "\u2209"
  of "sub": "\u2282"
  of "sup": "\u2283"
  of "sube": "\u2286"
  of "supe": "\u2287"
  of "forall": "\u2200"
  of "exist": "\u2203"
  of "part": "\u2202"
  of "nabla": "\u2207"
  # Fractions & superscripts
  of "frac14": "\u00BC"
  of "frac12": "\u00BD"
  of "frac34": "\u00BE"
  of "sup1": "\u00B9"
  of "sup2": "\u00B2"
  of "sup3": "\u00B3"
  # Checkmarks & marks
  of "check", "checkmark": "\u2713"
  of "cross": "\u2717"
  of "starf": "\u2605"
  of "star": "\u2606"
  # Greek letters
  of "alpha": "\u03B1"
  of "beta": "\u03B2"
  of "gamma": "\u03B3"
  of "delta": "\u03B4"
  of "epsilon": "\u03B5"
  of "theta": "\u03B8"
  of "lambda": "\u03BB"
  of "mu": "\u03BC"
  of "pi": "\u03C0"
  of "sigma": "\u03C3"
  of "tau": "\u03C4"
  of "phi": "\u03C6"
  of "omega": "\u03C9"
  of "Alpha": "\u0391"
  of "Beta": "\u0392"
  of "Gamma": "\u0393"
  of "Delta": "\u0394"
  of "Lambda": "\u039B"
  of "Pi": "\u03A0"
  of "Sigma": "\u03A3"
  of "Omega": "\u03A9"
  else: ""

func decodeNumericCharRef(ent: string): tuple[ok: bool, utf8: string] =
  ## Decode `#digits` or `#xhex` / `#Xhex` per WHATWG HTML5 §13.2.5.73.
  if ent.len < 2 or ent[0] != '#':
    return (false, "")
  var isHex = false
  var startIdx = 1
  if ent.len >= 3 and ent[1] in {'x', 'X'}:
    isHex = true
    startIdx = 2
  if startIdx >= ent.len:
    return (false, "")

  var cp: int64 = 0
  var overflowed = false
  for k in startIdx ..< ent.len:
    let ch = ent[k]
    var digit = -1
    if ch in {'0' .. '9'}:
      digit = ord(ch) - ord('0')
    elif isHex and ch in {'a' .. 'f'}:
      digit = ord(ch) - ord('a') + 10
    elif isHex and ch in {'A' .. 'F'}:
      digit = ord(ch) - ord('A') + 10
    else:
      return (false, "")
    if not overflowed:
      let base = if isHex: 16'i64 else: 10'i64
      cp = cp * base + int64(digit)
      if cp > 0x10FFFF'i64:
        overflowed = true

  var resolved: int
  if overflowed or cp == 0 or cp > 0x10FFFF'i64 or
     (cp >= 0xD800'i64 and cp <= 0xDFFF'i64):
    resolved = 0xFFFD
  elif cp >= 0x80'i64 and cp <= 0x9F'i64:
    resolved = Win1252C1Table[int(cp)]
  else:
    resolved = int(cp)
  (true, toUTF8(Rune(resolved)))

func decodeHtmlEntities*(s: string): string =
  ## WHATWG HTML5 character reference decoder for both named and numeric refs.
  if '&' notin s:
    return s
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '&':
      let semi = s.find(';', i + 1)
      if semi > i and semi - i <= 24:
        let ent = s[i + 1 ..< semi]
        if ent.len >= 2 and ent[0] == '#':
          let num = decodeNumericCharRef(ent)
          if num.ok:
            result.add num.utf8
            i = semi + 1
            continue
        else:
          let mapped = lookupNamedEntity(ent)
          if mapped.len > 0:
            result.add mapped
            i = semi + 1
            continue
    result.add s[i]
    inc i

func isSafeUrl*(rawUrl: string; allowDataImage = false): bool =
  let u = rawUrl.strip()
  if u.len == 0:
    return false
  # Strip control characters/spaces before scheme check to defeat obfuscation
  var clean = ""
  for ch in u:
    if ord(ch) > 32:
      clean.add ch.toLowerAscii()
  if clean.startsWith("javascript:") or clean.startsWith("vbscript:") or
     clean.startsWith("file:"):
    return false
  if clean.startsWith("data:"):
    if allowDataImage and (clean.startsWith("data:image/png;base64,") or
                           clean.startsWith("data:image/jpeg;base64,") or
                           clean.startsWith("data:image/webp;base64,")):
      return true
    return false
  if clean.startsWith("https://") or clean.startsWith("http://") or
     clean.startsWith("mailto:") or clean.startsWith("#") or
     clean.startsWith("/") or clean.startsWith("./") or clean.startsWith("../"):
    return true
  # Relative path without scheme colon
  let colon = clean.find(':')
  let slash = clean.find('/')
  colon < 0 or (slash >= 0 and slash < colon)

func filterSafeClasses*(rawClass: string): seq[string] =
  ## Keep valid CSS class tokens (alphanumeric, `-`, `_`), deduplicated in order.
  for tok in rawClass.splitWhitespace():
    var ok = tok.len > 0 and tok.len <= 64
    for ch in tok:
      if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '-', '_'}:
        ok = false
        break
    if ok:
      let lower = tok.toLowerAscii()
      if lower notin result:
        result.add lower

func filterTone*(rawTone: string): string =
  let lower = rawTone.strip().toLowerAscii()
  if lower in RichAllowedTones: lower else: ""

func parseSafeInlineStyle*(rawStyle: string): seq[RichStyleProp] =
  ## Parse CSS declarations keeping ONLY safe visual properties with zero JS/URL vectors.
  ## Preserves `!important` priority flag for W3C CSS Cascade compliance.
  for decl in rawStyle.split(';'):
    let d = decl.strip()
    if d.len == 0: continue
    let colon = d.find(':')
    if colon <= 0: continue
    let prop = d[0 ..< colon].strip().toLowerAscii()
    var val = d[colon + 1 .. ^1].strip()
    if prop notin RichAllowedCssProps or val.len == 0 or val.len > 128:
      continue
    let valLow = val.toLowerAscii()
    if "url(" in valLow or "expression(" in valLow or "javascript:" in valLow or
       "@import" in valLow or "behavior" in valLow or "/*" in valLow:
      continue
    var isImportant = false
    let bang = valLow.rfind("!important")
    if bang >= 0 and valLow[bang .. ^1].strip() == "!important":
      isImportant = true
      val = val[0 ..< bang].strip()
      if val.len == 0: continue
    result.add RichStyleProp(prop: prop, val: val, important: isImportant)

func canonicalAttrName(lowerName: string; isSvg: bool): string =
  if isSvg:
    case lowerName
    of "viewbox": return "viewBox"
    of "preserveaspectratio": return "preserveAspectRatio"
    else: discard
  lowerName

proc parseTagAttributes(attrSlice: string; isSvg = false): tuple[
    classes: seq[string],
    tone: string,
    attrs: Table[string, string],
    styles: seq[RichStyleProp]] =
  result.attrs = initTable[string, string]()
  var i = 0
  let n = attrSlice.len
  while i < n:
    while i < n and attrSlice[i] in Whitespace + {'/'}:
      inc i
    if i >= n: break
    let nameStart = i
    while i < n and attrSlice[i] notin Whitespace + {'=', '/', '>'}:
      inc i
    let name = attrSlice[nameStart ..< i].toLowerAscii()
    while i < n and attrSlice[i] in Whitespace:
      inc i
    var val = ""
    var hasVal = false
    if i < n and attrSlice[i] == '=':
      hasVal = true
      inc i
      while i < n and attrSlice[i] in Whitespace:
        inc i
      if i < n and attrSlice[i] in {'"', '\''}:
        let quote = attrSlice[i]
        inc i
        let valStart = i
        while i < n and attrSlice[i] != quote:
          inc i
        val = decodeHtmlEntities(attrSlice[valStart ..< i])
        if i < n and attrSlice[i] == quote:
          inc i
      else:
        let valStart = i
        while i < n and attrSlice[i] notin Whitespace + {'>'}:
          inc i
        val = decodeHtmlEntities(attrSlice[valStart ..< i])
    if name.len == 0 or name.startsWith("on"):
      continue
    if name notin RichAllowedAttrs:
      continue
    case name
    of "class":
      result.classes = filterSafeClasses(val)
    of "data-tone":
      result.tone = filterTone(val)
    of "style":
      result.styles = parseSafeInlineStyle(val)
    of "href":
      if isSafeUrl(val, allowDataImage = false):
        result.attrs["href"] = val.strip()
    of "src":
      if isSafeUrl(val, allowDataImage = true):
        result.attrs["src"] = val.strip()
    of "open":
      result.attrs["open"] = if hasVal: val else: "true"
    else:
      result.attrs[canonicalAttrName(name, isSvg)] = val

proc closeElementInScope(stack: var seq[RichNode]; targetTag: string;
                         scopeBarriers: openArray[string]) =
  ## Pop `stack` down to `targetTag` if present before hitting any `scopeBarriers`.
  for k in countdown(stack.len - 1, 1):
    let t = stack[k].tag
    if t == targetTag:
      stack.setLen(k)
      return
    if t in scopeBarriers:
      return

proc closeAnyInScope(stack: var seq[RichNode]; targetTags: openArray[string];
                     scopeBarriers: openArray[string]) =
  for k in countdown(stack.len - 1, 1):
    let t = stack[k].tag
    if t in targetTags:
      stack.setLen(k)
      return
    if t in scopeBarriers:
      return

proc parseRichHtml*(raw: string; maxNodes = MaxRichNodes): seq[RichNode] =
  ## Parse `raw` HTML into a sanitized, bounded, WHATWG HTML5-compliant `RichNode` tree.
  if raw.len == 0:
    return @[]
  let input =
    if raw.len > MaxRichInputBytes: raw[0 ..< MaxRichInputBytes]
    else: raw

  var root = RichNode(kind: rnkElement, tag: "root")
  var stack: seq[RichNode] = @[root]
  var nodeCount = 0
  var dropTag = ""
  var dropDepth = 0

  proc appendNode(n: RichNode) =
    if nodeCount >= maxNodes:
      return
    inc nodeCount
    stack[^1].children.add n

  proc inSvgContext(): bool =
    for k in countdown(stack.len - 1, 1):
      if stack[k].tag == "svg":
        return true
    false

  var i = 0
  let n = input.len
  while i < n and nodeCount < maxNodes:
    let lt = input.find('<', i)
    if lt < 0:
      if dropTag.len == 0:
        let txt = decodeHtmlEntities(input[i .. ^1])
        if txt.len > 0:
          appendNode(RichNode(kind: rnkText, text: txt))
      break

    if lt > i and dropTag.len == 0:
      let txt = decodeHtmlEntities(input[i ..< lt])
      if txt.len > 0:
        appendNode(RichNode(kind: rnkText, text: txt))

    # Strip HTML comments
    if lt + 3 < n and input[lt ..< lt + 4] == "<!--":
      let closeComment = input.find("-->", lt + 4)
      if closeComment < 0:
        break
      i = closeComment + 3
      continue

    var gt = -1
    var quoteChar = '\0'
    var j = lt + 1
    while j < n:
      let ch = input[j]
      if quoteChar != '\0':
        if ch == quoteChar:
          quoteChar = '\0'
      else:
        if ch in {'"', '\''}:
          quoteChar = ch
        elif ch == '>':
          gt = j
          break
      inc j

    if gt < 0:
      if dropTag.len == 0:
        let txt = decodeHtmlEntities(input[lt .. ^1])
        if txt.len > 0:
          appendNode(RichNode(kind: rnkText, text: txt))
      break

    let inside = input[lt + 1 ..< gt].strip()
    i = gt + 1
    if inside.len == 0 or inside[0] in {'!', '?'}:
      continue

    let isClosing = inside[0] == '/'
    let isSelfClosing = not isClosing and inside[^1] == '/'
    var body = inside
    if isClosing:
      body = body[1 .. ^1].strip()
    elif isSelfClosing:
      body = body[0 .. ^2].strip()

    var tagEnd = 0
    while tagEnd < body.len and body[tagEnd] notin Whitespace + {'/', '>'}:
      inc tagEnd
    let tagName = body[0 ..< tagEnd].toLowerAscii()
    let attrSlice = if tagEnd < body.len: body[tagEnd .. ^1] else: ""

    if dropTag.len > 0:
      if isClosing and tagName == dropTag:
        dec dropDepth
        if dropDepth <= 0:
          dropTag = ""
          dropDepth = 0
      elif not isClosing and not isSelfClosing and tagName == dropTag:
        inc dropDepth
      continue

    if not isClosing and tagName in RichDropContentTags:
      if not isSelfClosing:
        dropTag = tagName
        dropDepth = 1
      continue

    if tagName notin RichAllowedTags:
      continue

    if isClosing:
      var matchIdx = -1
      for k in countdown(stack.len - 1, 1):
        if stack[k].tag == tagName:
          matchIdx = k
          break
      if matchIdx > 0:
        stack.setLen(matchIdx)
    else:
      # WHATWG HTML5 §13.2.6 implicit end-tag auto-closing
      if tagName in PAutoCloseTriggers:
        closeElementInScope(stack, "p", ["table", "td", "th", "svg", "root"])
      case tagName
      of "li":
        closeElementInScope(stack, "li", ["ul", "ol", "table", "td", "th", "root"])
      of "dt", "dd":
        closeAnyInScope(stack, ["dt", "dd"], ["dl", "table", "td", "th", "root"])
      of "h1", "h2", "h3", "h4", "h5", "h6":
        if stack.len > 1 and stack[^1].tag in ["h1", "h2", "h3", "h4", "h5", "h6"]:
          stack.setLen(stack.len - 1)
      of "thead", "tbody", "tfoot":
        closeAnyInScope(stack, ["thead", "tbody", "tfoot"], ["table", "root"])
      of "tr":
        closeElementInScope(stack, "tr", ["thead", "tbody", "tfoot", "table", "root"])
        # WHATWG HTML5 §13.2.6.4.9: bare `<tr>` directly inside `<table>` implies `<tbody>`
        if stack[^1].tag == "table" and stack.len <= MaxRichDepth:
          let implicitTbody = RichNode(kind: rnkElement, tag: "tbody")
          appendNode(implicitTbody)
          stack.add implicitTbody
      of "td", "th":
        closeAnyInScope(stack, ["td", "th"], ["tr", "thead", "tbody", "tfoot", "table", "root"])
        if stack[^1].tag == "table" and stack.len <= MaxRichDepth:
          let implicitTbody = RichNode(kind: rnkElement, tag: "tbody")
          appendNode(implicitTbody)
          stack.add implicitTbody
        if stack[^1].tag in ["thead", "tbody", "tfoot"] and stack.len <= MaxRichDepth:
          let implicitTr = RichNode(kind: rnkElement, tag: "tr")
          appendNode(implicitTr)
          stack.add implicitTr
      else:
        discard

      let isSvgEl = tagName in RichSvgTags or inSvgContext()
      let parsed = parseTagAttributes(attrSlice, isSvg = isSvgEl)
      let el = RichNode(
        kind: rnkElement,
        tag: tagName,
        classes: parsed.classes,
        tone: parsed.tone,
        attrs: parsed.attrs,
        inlineStyle: parsed.styles,
      )
      appendNode(el)
      # In HTML5, only void elements and foreign SVG elements honour `/>` self-closing.
      let actuallySelfClosing = (tagName in RichVoidTags) or (isSelfClosing and isSvgEl)
      if not actuallySelfClosing and stack.len <= MaxRichDepth:
        stack.add el

  root.children

proc serializeRichNode(n: RichNode; buf: var string) =
  case n.kind
  of rnkText:
    buf.add escapeHtml(n.text)
  of rnkElement:
    buf.add '<'
    buf.add n.tag
    if n.classes.len > 0:
      buf.add " class=\""
      buf.add n.classes.join(" ")
      buf.add '"'
    if n.tone.len > 0:
      buf.add " data-tone=\""
      buf.add n.tone
      buf.add '"'
    for k, v in n.attrs:
      buf.add ' '
      buf.add k
      buf.add "=\""
      buf.add escapeHtml(v)
      buf.add '"'
    if n.inlineStyle.len > 0:
      buf.add " style=\""
      for idx, sp in n.inlineStyle:
        if idx > 0: buf.add "; "
        buf.add sp.prop
        buf.add ": "
        buf.add escapeHtml(sp.val)
        if sp.important:
          buf.add " !important"
      buf.add '"'
    buf.add '>'
    if n.tag in RichVoidTags:
      return
    for ch in n.children:
      serializeRichNode(ch, buf)
    buf.add "</"
    buf.add n.tag
    buf.add '>'

proc sanitizeRichHtml*(raw: string): string =
  let nodes = parseRichHtml(raw)
  result = newStringOfCap(raw.len)
  for node in nodes:
    serializeRichNode(node, result)

proc extractPlainNode(n: RichNode; buf: var string) =
  case n.kind
  of rnkText:
    buf.add n.text
  of rnkElement:
    case n.tag
    of "br":
      buf.add '\n'
    of "hr":
      if buf.len > 0 and buf[^1] != '\n': buf.add '\n'
      buf.add "---\n"
    of "h1", "h2", "h3", "h4", "h5", "h6", "p", "div", "section", "header",
       "article", "blockquote", "pre", "li", "tr", "table", "thead", "tbody",
       "summary", "details", "dt", "dd":
      if buf.len > 0 and buf[^1] != '\n':
        buf.add '\n'
      for idx, ch in n.children:
        if n.tag == "tr" and idx > 0 and ch.kind == rnkElement and ch.tag in ["td", "th"]:
          if buf.len > 0 and buf[^1] notin {' ', '\n', '|'}:
            buf.add " | "
        extractPlainNode(ch, buf)
      if buf.len > 0 and buf[^1] != '\n':
        buf.add '\n'
    of "svg":
      # Extract any <text> labels inside SVG
      for ch in n.children:
        extractPlainNode(ch, buf)
    else:
      for ch in n.children:
        extractPlainNode(ch, buf)

proc richHtmlToPlainText*(raw: string): string =
  let nodes = parseRichHtml(raw)
  var rawOut = ""
  for node in nodes:
    extractPlainNode(node, rawOut)
  var lines: seq[string] = @[]
  for line in rawOut.splitLines():
    let trimmed = line.strip()
    if trimmed.len > 0:
      lines.add trimmed
  lines.join("\n")

func textContent*(node: RichNode): string =
  if node.isNil: return ""
  case node.kind
  of rnkText: node.text
  of rnkElement:
    var buf = ""
    for ch in node.children:
      buf.add textContent(ch)
    buf

func getStyle*(node: RichNode; prop: string): string =
  let p = prop.toLowerAscii()
  result = ""
  for sp in node.inlineStyle:
    if sp.prop == p:
      result = sp.val

func hasClass*(node: RichNode; cls: string): bool =
  cls in node.classes

func nodeCount*(nodes: seq[RichNode]): int =
  for n in nodes:
    inc result
    if n.kind == rnkElement:
      result += nodeCount(n.children)
