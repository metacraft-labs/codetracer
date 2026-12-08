## rich_html/blessed_dom.nim
##
## Layer 1 of CodeTracer's shared Rich HTML Renderer:
## A strict, zero-JS, bounded Blessed-HTML DOM parser, sanitizer, inline-CSS
## filter, serializer, and plain-text extractor.
##
## Serves:
## - Agent Harbor structured HTML output
## - CodeTracer custom debug visualizers (tables, metric cards, inline SVG charts)
## - Rich Event Log / chronology entries (100% compatible with `ct-bh-*` classes
##   and `data-tone` from `viewmodel/views/blessed_html.nim`)
## - Future Vivafolio interactive-free view blocks
## - Graphical Document Preview (Markdown, Org-mode, AsciiDoc, reStructuredText)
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
    "width", "height", "viewbox",
    "x", "y", "x1", "y1", "x2", "y2",
    "cx", "cy", "r", "rx", "ry",
    "points", "d", "fill", "fill-opacity", "stroke", "stroke-width",
    "stroke-opacity", "stroke-linecap", "stroke-dasharray",
    "opacity", "font-size", "font-weight", "text-anchor",
  ]

  RichAllowedCssProps* = [
    "color", "background", "background-color",
    "border", "border-color", "border-left", "border-top", "border-bottom",
    "border-right", "border-radius",
    "padding", "padding-left", "padding-right", "padding-top", "padding-bottom",
    "margin", "margin-left", "margin-right", "margin-top", "margin-bottom",
    "font-size", "font-weight", "font-style", "font-family",
    "text-align", "text-decoration", "line-height",
    "width", "height", "min-width", "max-width",
    "display", "gap", "opacity",
  ]

type
  RichNodeKind* = enum
    rnkText
    rnkElement

  RichStyleProp* = object
    prop*: string
    val*: string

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

func decodeHtmlEntities*(s: string): string =
  if '&' notin s:
    return s
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '&':
      let semi = s.find(';', i + 1)
      if semi > i and semi - i <= 12:
        let ent = s[i + 1 ..< semi]
        case ent
        of "amp": result.add '&'; i = semi + 1; continue
        of "lt": result.add '<'; i = semi + 1; continue
        of "gt": result.add '>'; i = semi + 1; continue
        of "quot": result.add '"'; i = semi + 1; continue
        of "#39", "apos": result.add '\''; i = semi + 1; continue
        of "nbsp": result.add ' '; i = semi + 1; continue
        of "mdash": result.add "--"; i = semi + 1; continue
        of "ndash": result.add "-"; i = semi + 1; continue
        of "rarr": result.add "->"; i = semi + 1; continue
        of "larr": result.add "<-"; i = semi + 1; continue
        of "hellip": result.add "..."; i = semi + 1; continue
        else:
          if ent.len >= 2 and ent[0] == '#':
            try:
              let cp =
                if ent.len >= 3 and ent[1] in {'x', 'X'}:
                  parseHexInt(ent[2 .. ^1])
                else:
                  parseInt(ent[1 .. ^1])
              if cp >= 32 and cp <= 126:
                result.add chr(cp)
                i = semi + 1
                continue
            except ValueError:
              discard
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
  ## Parse `style="..."` keeping ONLY safe visual properties with zero JS/URL vectors.
  for decl in rawStyle.split(';'):
    let d = decl.strip()
    if d.len == 0: continue
    let colon = d.find(':')
    if colon <= 0: continue
    let prop = d[0 ..< colon].strip().toLowerAscii()
    let val = d[colon + 1 .. ^1].strip()
    if prop notin RichAllowedCssProps or val.len == 0 or val.len > 128:
      continue
    let valLow = val.toLowerAscii()
    if "url(" in valLow or "expression(" in valLow or "javascript:" in valLow or
       "@import" in valLow or "behavior" in valLow or "/*" in valLow:
      continue
    result.add RichStyleProp(prop: prop, val: val)

proc parseTagAttributes(attrSlice: string): tuple[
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
      result.attrs[name] = val

proc parseRichHtml*(raw: string; maxNodes = MaxRichNodes): seq[RichNode] =
  ## Parse `raw` HTML into a sanitized, bounded `RichNode` tree.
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
      let parsed = parseTagAttributes(attrSlice)
      let el = RichNode(
        kind: rnkElement,
        tag: tagName,
        classes: parsed.classes,
        tone: parsed.tone,
        attrs: parsed.attrs,
        inlineStyle: parsed.styles,
      )
      appendNode(el)
      if not isSelfClosing and tagName notin RichVoidTags and stack.len <= MaxRichDepth:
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
  for sp in node.inlineStyle:
    if sp.prop == p:
      return sp.val
  ""

func hasClass*(node: RichNode; cls: string): bool =
  cls in node.classes

func nodeCount*(nodes: seq[RichNode]): int =
  for n in nodes:
    inc result
    if n.kind == rnkElement:
      result += nodeCount(n.children)
