## views/blessed_html.nim
##
## Safe Blessed-HTML micro-renderer for custom/user-defined chronology events.
##
## Allows ONLY a strict, bounded zero-JS layout subset:
## - Tags: `div`, `span`, `code`, `strong`, `em`, `small`,
##         `table`, `thead`, `tbody`, `tr`, `th`, `td`, `br`
## - Attributes: `class` (filtered to whitelisted semantic `ct-bh-*` tokens)
##               and `data-tone` (`success` | `error` | `warning` | `info` | `neutral`)
## - Strips ALL `<script>`, `<style>`, `<iframe>`, `<object>`, `<embed>`,
##   `<noscript>`, `<template>` (including their inner content), all `on*`
##   event handlers, `style`, `href`, `src`, comments, and disallowed tags.
## - Provides deterministic plain-text extraction (`blessedHtmlToPlainText`)
##   for TUI / Neovim / Emacs / GPUI / ZGUI fallback, and typed AST rendering
##   (`renderBlessedHtml`) without `innerHTML`.

import std/strutils

const
  MaxBlessedInputBytes* = 16_384
  MaxBlessedNodes* = 128
  MaxBlessedDepth* = 12

  BlessedAllowedTags* = [
    "div", "span", "code", "strong", "em", "small",
    "table", "thead", "tbody", "tr", "th", "td", "br",
  ]

  BlessedVoidTags* = ["br"]

  BlessedDropContentTags* = [
    "script", "style", "noscript", "iframe", "object", "embed", "template",
  ]

  BlessedAllowedTones* = [
    "success", "error", "warning", "info", "neutral",
  ]

  BlessedAllowedClasses* = [
    "ct-bh-row",
    "ct-bh-kv",
    "ct-bh-key",
    "ct-bh-val",
    "ct-bh-badge",
    "ct-bh-mono",
    "ct-bh-muted",
    "ct-bh-strong",
    "ct-bh-table",
    "ct-bh-grid",
    "ct-bh-stack",
    "ct-bh-inline",
    "ct-bh-tone-success",
    "ct-bh-tone-error",
    "ct-bh-tone-warning",
    "ct-bh-tone-info",
    "ct-bh-tone-neutral",
  ]

type
  BlessedNodeKind* = enum
    bnkText
    bnkElement

  BlessedNode* = ref object
    kind*: BlessedNodeKind
    tag*: string
    text*: string
    classes*: seq[string]
    tone*: string
    children*: seq[BlessedNode]

func escapeHtmlText*(s: string): string =
  result = newStringOfCap(s.len)
  for ch in s:
    case ch
    of '&': result.add "&amp;"
    of '<': result.add "&lt;"
    of '>': result.add "&gt;"
    of '"': result.add "&quot;"
    of '\'': result.add "&#39;"
    else: result.add ch

func decodeBasicEntities(s: string): string =
  ## Decode standard HTML character entities inside text/attribute slices.
  if '&' notin s:
    return s
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '&':
      let semi = s.find(';', i + 1)
      if semi > i and semi - i <= 10:
        let ent = s[i + 1 ..< semi]
        case ent
        of "amp":
          result.add '&'
          i = semi + 1
          continue
        of "lt":
          result.add '<'
          i = semi + 1
          continue
        of "gt":
          result.add '>'
          i = semi + 1
          continue
        of "quot":
          result.add '"'
          i = semi + 1
          continue
        of "#39", "apos":
          result.add '\''
          i = semi + 1
          continue
        of "nbsp":
          result.add ' '
          i = semi + 1
          continue
        else:
          discard
    result.add s[i]
    inc i

func filterBlessedClasses*(rawClass: string): seq[string] =
  ## Keep only whitelisted semantic `ct-bh-*` class tokens, deduplicated in order.
  for tok in rawClass.splitWhitespace():
    let lower = tok.toLowerAscii()
    if lower in BlessedAllowedClasses and lower notin result:
      result.add lower

func filterBlessedTone*(rawTone: string): string =
  let lower = rawTone.strip().toLowerAscii()
  if lower in BlessedAllowedTones: lower else: ""

proc parseAttributes(attrSlice: string): tuple[classes: seq[string]; tone: string] =
  ## Extract ONLY whitelisted `class` and `data-tone` attributes; ignore
  ## everything else (`on*`, `style`, `href`, `src`, etc.).
  var i = 0
  let n = attrSlice.len
  while i < n:
    while i < n and attrSlice[i] in Whitespace + {'/'}:
      inc i
    if i >= n:
      break
    let nameStart = i
    while i < n and attrSlice[i] notin Whitespace + {'=', '/', '>'}:
      inc i
    let name = attrSlice[nameStart ..< i].toLowerAscii()
    while i < n and attrSlice[i] in Whitespace:
      inc i
    var val = ""
    if i < n and attrSlice[i] == '=':
      inc i
      while i < n and attrSlice[i] in Whitespace:
        inc i
      if i < n and attrSlice[i] in {'"', '\''}:
        let quote = attrSlice[i]
        inc i
        let valStart = i
        while i < n and attrSlice[i] != quote:
          inc i
        val = decodeBasicEntities(attrSlice[valStart ..< i])
        if i < n and attrSlice[i] == quote:
          inc i
      else:
        let valStart = i
        while i < n and attrSlice[i] notin Whitespace + {'>'}:
          inc i
        val = decodeBasicEntities(attrSlice[valStart ..< i])
    if name == "class":
      result.classes = filterBlessedClasses(val)
    elif name == "data-tone":
      result.tone = filterBlessedTone(val)

proc parseBlessedHtml*(raw: string): seq[BlessedNode] =
  ## Parse `raw` into a sanitized, depth- and node-bounded `BlessedNode` tree.
  if raw.len == 0:
    return @[]
  let input =
    if raw.len > MaxBlessedInputBytes: raw[0 ..< MaxBlessedInputBytes]
    else: raw

  var root = BlessedNode(kind: bnkElement, tag: "root")
  var stack: seq[BlessedNode] = @[root]
  var nodeCount = 0
  var dropTag = ""
  var dropDepth = 0

  proc appendNode(n: BlessedNode) =
    if nodeCount >= MaxBlessedNodes:
      return
    inc nodeCount
    stack[^1].children.add n

  var i = 0
  let n = input.len
  while i < n and nodeCount < MaxBlessedNodes:
    let lt = input.find('<', i)
    if lt < 0:
      if dropTag.len == 0:
        let txt = decodeBasicEntities(input[i .. ^1])
        if txt.len > 0:
          appendNode(BlessedNode(kind: bnkText, text: txt))
      break

    if lt > i and dropTag.len == 0:
      let txt = decodeBasicEntities(input[i ..< lt])
      if txt.len > 0:
        appendNode(BlessedNode(kind: bnkText, text: txt))

    # HTML comment `<!-- ... -->` -> strip completely.
    if lt + 3 < n and input[lt ..< lt + 4] == "<!--":
      let closeComment = input.find("-->", lt + 4)
      if closeComment < 0:
        break
      i = closeComment + 3
      continue

    # Find closing `>` respecting quoted attribute values.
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
      # Unclosed `<`: treat remaining characters as literal text if not dropping.
      if dropTag.len == 0:
        let txt = decodeBasicEntities(input[lt .. ^1])
        if txt.len > 0:
          appendNode(BlessedNode(kind: bnkText, text: txt))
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

    if not isClosing and tagName in BlessedDropContentTags:
      if not isSelfClosing:
        dropTag = tagName
        dropDepth = 1
      continue

    if tagName notin BlessedAllowedTags:
      # Disallowed non-script tags (e.g. `<a>`, `<img>`, `<section>`) are stripped
      # while preserving any safe inner text/elements.
      continue

    if isClosing:
      # Pop back to the nearest matching open element on the stack (never pop root).
      var matchIdx = -1
      for k in countdown(stack.len - 1, 1):
        if stack[k].tag == tagName:
          matchIdx = k
          break
      if matchIdx > 0:
        stack.setLen(matchIdx)
    else:
      let attrs = parseAttributes(attrSlice)
      let el = BlessedNode(
        kind: bnkElement,
        tag: tagName,
        classes: attrs.classes,
        tone: attrs.tone,
      )
      appendNode(el)
      if not isSelfClosing and tagName notin BlessedVoidTags and stack.len <= MaxBlessedDepth:
        stack.add el

  root.children

proc serializeNode(n: BlessedNode; buf: var string) =
  case n.kind
  of bnkText:
    buf.add escapeHtmlText(n.text)
  of bnkElement:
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
    buf.add '>'
    if n.tag in BlessedVoidTags:
      return
    for ch in n.children:
      serializeNode(ch, buf)
    buf.add "</"
    buf.add n.tag
    buf.add '>'

proc sanitizeBlessedHtml*(raw: string): string =
  ## Sanitize `raw` into strictly escaped, balanced blessed HTML.
  let nodes = parseBlessedHtml(raw)
  result = ""
  for node in nodes:
    serializeNode(node, result)

proc extractPlainTextNode(n: BlessedNode; buf: var string) =
  case n.kind
  of bnkText:
    buf.add n.text
  of bnkElement:
    case n.tag
    of "br":
      buf.add '\n'
    of "div", "tr", "table", "thead", "tbody":
      if buf.len > 0 and buf[^1] != '\n':
        buf.add '\n'
      for idx, ch in n.children:
        if n.tag == "tr" and idx > 0 and ch.kind == bnkElement and ch.tag in ["td", "th"]:
          if buf.len > 0 and buf[^1] notin {' ', '\n', '|'}:
            buf.add " | "
        extractPlainTextNode(ch, buf)
      if buf.len > 0 and buf[^1] != '\n':
        buf.add '\n'
    of "td", "th":
      for ch in n.children:
        extractPlainTextNode(ch, buf)
    else:
      for ch in n.children:
        extractPlainTextNode(ch, buf)

proc blessedHtmlToPlainText*(raw: string): string =
  ## Deterministic plain-text rendering of blessed HTML for TUI / Neovim /
  ## Emacs / CLI / single-line fallback.
  let nodes = parseBlessedHtml(raw)
  var rawOut = ""
  for node in nodes:
    extractPlainTextNode(node, rawOut)
  var lines: seq[string] = @[]
  for line in rawOut.splitLines():
    var collapsed = ""
    var inSpace = false
    for ch in line.strip():
      if ch in Whitespace:
        if not inSpace:
          collapsed.add ' '
          inSpace = true
      else:
        collapsed.add ch
        inSpace = false
    if collapsed.len > 0:
      lines.add collapsed
  lines.join("\n")

proc renderBlessedNode[R, N](r: R; node: BlessedNode; parent: N) =
  mixin createElement, createTextNode, setAttribute, appendChild
  case node.kind
  of bnkText:
    let txt = r.createTextNode(node.text)
    r.appendChild(parent, txt)
  of bnkElement:
    let el = r.createElement(node.tag)
    if node.classes.len > 0:
      r.setAttribute(el, "class", node.classes.join(" "))
    if node.tone.len > 0:
      r.setAttribute(el, "data-tone", node.tone)
    for child in node.children:
      renderBlessedNode[R, N](r, child, el)
    r.appendChild(parent, el)

proc renderBlessedHtml*[R, N](r: R; raw: string; wrapperClass = "ct-blessed-html"): N =
  ## Render sanitized blessed HTML directly into typed IsoNim DOM/Mock nodes
  ## without `innerHTML`.
  mixin createElement, setAttribute
  let host = r.createElement("div")
  r.setAttribute(host, "class", wrapperClass)
  let nodes = parseBlessedHtml(raw)
  for node in nodes:
    renderBlessedNode[R, N](r, node, host)
  host
