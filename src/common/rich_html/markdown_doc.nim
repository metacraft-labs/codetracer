## rich_html/markdown_doc.nim
##
## Layer 1 Markdown (CommonMark / GFM) front-end:
## Produces BOTH:
##   1. Rich line-by-line syntax-highlighted & formatted TUI token spans
##      (`highlightMarkdownLines`) for instant zero-latency editing in CodeTracer TUI
##   2. Clean, sanitized Blessed HTML (`markdownToBlessedHtml`) for the shared
##      Layer 2–3 Graphical Preview (ZGUI, GPUI, and TUI Kitty/Sixel/Octant).
##
## Zero external dependencies (`std/strutils` + `blessed_dom` + `code_highlight`).

import std/strutils
import ./blessed_dom
import ./code_highlight

type
  RichSpanKind* = enum
    rskPlain
    rskHeading1
    rskHeading2
    rskHeading3
    rskHeading4
    rskHeadingMarker
    rskBold
    rskItalic
    rskBoldItalic
    rskStrike
    rskInlineCode
    rskLinkText
    rskLinkUrl
    rskListBullet
    rskCheckboxDone
    rskCheckboxTodo
    rskCheckboxPartial
    rskQuoteBar
    rskQuoteText
    rskRule
    rskFence
    rskTablePipe
    rskTableHeader
    rskBadgeTodo
    rskBadgeDone
    rskBadgeNext
    rskBadgeWarn
    rskPriority
    rskTag
    rskDirective
    rskDrawer
    rskAdmonition
    # Embedded code token kinds
    rskCodePlain
    rskCodeKw
    rskCodeType
    rskCodeStr
    rskCodeNum
    rskCodeCmt
    rskCodeFn
    rskCodeOp
    rskCodeMeta
    rskCodePunct

  RichSyntaxSpan* = object
    kind*: RichSpanKind
    text*: string

  RichSyntaxLine* = object
    spans*: seq[RichSyntaxSpan]
    inCodeBlock*: bool
    codeLang*: string

func codeKindToRichSpan*(k: CodeTokenKind): RichSpanKind =
  case k
  of ctkPlain: rskCodePlain
  of ctkKeyword: rskCodeKw
  of ctkType: rskCodeType
  of ctkString: rskCodeStr
  of ctkNumber: rskCodeNum
  of ctkComment: rskCodeCmt
  of ctkFunc: rskCodeFn
  of ctkOperator: rskCodeOp
  of ctkMeta: rskCodeMeta
  of ctkPunct: rskCodePunct

proc addSpan*(line: var RichSyntaxLine; kind: RichSpanKind; text: string) =
  if text.len == 0: return
  if line.spans.len > 0 and line.spans[^1].kind == kind:
    line.spans[^1].text.add text
  else:
    line.spans.add RichSyntaxSpan(kind: kind, text: text)

proc highlightInlineMd*(s: string; line: var RichSyntaxLine; baseKind = rskPlain) =
  ## Tokenize Markdown inline formatting (`**bold**`, `*italic*`, `***bi***`,
  ## `~~strike~~`, `` `code` ``, `[label](url)`) for rich TUI syntax rendering.
  var i = 0
  let n = s.len
  while i < n:
    let ch = s[i]
    # Escaped char
    if ch == '\\' and i + 1 < n:
      line.addSpan(baseKind, s[i .. i + 1])
      i += 2
      continue
    # Inline code
    if ch == '`':
      var ticks = 0
      while i + ticks < n and s[i + ticks] == '`': inc ticks
      let close = s.find(repeat('`', ticks), i + ticks)
      if close > i:
        line.addSpan(rskInlineCode, s[i ..< close + ticks])
        i = close + ticks
        continue
    # Bold-italic ***...***
    if i + 2 < n and s[i .. i + 2] == "***":
      let close = s.find("***", i + 3)
      if close > i + 3:
        line.addSpan(rskBoldItalic, s[i ..< close + 3])
        i = close + 3
        continue
    # Bold **...** or __...__
    if i + 1 < n and ((ch == '*' and s[i + 1] == '*') or (ch == '_' and s[i + 1] == '_')):
      let delim = s[i .. i + 1]
      let close = s.find(delim, i + 2)
      if close > i + 2:
        line.addSpan(rskBold, s[i ..< close + 2])
        i = close + 2
        continue
    # Strikethrough ~~...~~
    if i + 1 < n and ch == '~' and s[i + 1] == '~':
      let close = s.find("~~", i + 2)
      if close > i + 2:
        line.addSpan(rskStrike, s[i ..< close + 2])
        i = close + 2
        continue
    # Italic *...*
    if ch == '*' and (i + 1 < n and s[i + 1] notin {' ', '\t', '*'}):
      let close = s.find('*', i + 1)
      if close > i + 1 and s[close - 1] notin {' ', '\t'}:
        line.addSpan(rskItalic, s[i .. close])
        i = close + 1
        continue
    # Links [text](url) and images ![alt](url)
    if ch == '[' or (ch == '!' and i + 1 < n and s[i + 1] == '['):
      let startBracket = if ch == '!': i + 1 else: i
      let closeBracket = s.find(']', startBracket + 1)
      if closeBracket > startBracket and closeBracket + 1 < n and s[closeBracket + 1] == '(':
        let closeParen = s.find(')', closeBracket + 2)
        if closeParen > closeBracket + 2:
          line.addSpan(rskLinkText, s[i .. closeBracket])
          line.addSpan(rskLinkUrl, s[closeBracket + 1 .. closeParen])
          i = closeParen + 1
          continue
    line.addSpan(baseKind, $ch)
    inc i

func isTableSeparatorLine(s: string): bool =
  let t = s.strip()
  if '|' notin t or '-' notin t: return false
  for ch in t:
    if ch notin {'|', '-', ':', ' ', '\t'}:
      return false
  true

func isRuleLine(s: string): bool =
  let t = s.strip()
  if t.len < 3: return false
  var marker = '\0'
  var count = 0
  for ch in t:
    if ch in {' ', '\t'}: continue
    if marker == '\0':
      if ch notin {'-', '*', '_'}: return false
      marker = ch
    elif ch != marker: return false
    inc count
  count >= 3

func splitMdQuotePrefix(rawLine: string; maxDepth = high(int)):
    tuple[depth: int, prefix, rest: string] =
  var p = 0
  let n = rawLine.len
  var d = 0
  while d < maxDepth and p < n:
    var sp = 0
    while p + sp < n and rawLine[p + sp] == ' ':
      inc sp
    if sp <= 3 and p + sp < n and rawLine[p + sp] == '>':
      inc d
      p = p + sp + 1
      if p < n and rawLine[p] == ' ':
        inc p
    else:
      break
  (d, rawLine[0 ..< p], rawLine[p .. ^1])

func parseMdFenceOpen(s: string):
    tuple[ok: bool, leadSpaces: int, fenceChar: char, fenceLen: int, lang: string] =
  var lead = 0
  while lead < s.len and s[lead] == ' ':
    inc lead
  if lead < s.len and s[lead] in {'`', '~'}:
    let ch = s[lead]
    var fc = 0
    while lead + fc < s.len and s[lead + fc] == ch:
      inc fc
    if fc >= 3:
      let info = s[lead + fc .. ^1].strip()
      if not (ch == '`' and '`' in info):
        let parts = info.splitWhitespace()
        let lang = if parts.len > 0: parts[0] else: ""
        return (true, lead, ch, fc, lang)
  (false, 0, '\0', 0, "")

func isMdFenceClose(s: string; fenceChar: char; minLen: int): bool =
  let t = s.strip()
  t.len >= minLen and t.allCharsInSet({fenceChar})

proc highlightMarkdownLines*(text: string;
                             highlighter: CodeBlockHighlighter = nil): seq[RichSyntaxLine] =
  ## Fast GFM/CommonMark highlighter producing styled spans for TUI editing.
  ## Collects complete fenced code blocks (including blockquote-prefixed and
  ## list-indented fences) and delegates whole-block highlighting to
  ## `highlightCodeBlock` so multi-line comments/strings and unified Tree-sitter
  ## / Monarch highlighting are preserved accurately.
  let lines = text.splitLines()
  result = newSeq[RichSyntaxLine](lines.len)

  var idx = 0
  while idx < lines.len:
    let rawLine = lines[idx]
    var sl = RichSyntaxLine()
    let stripped = rawLine.strip(trailing = false)

    # Opening fence (top-level, list-indented, or blockquote-prefixed `> ```lang`)
    let qp = splitMdQuotePrefix(rawLine)
    let fence = parseMdFenceOpen(qp.rest)
    if fence.ok:
      let openQuoteDepth = qp.depth
      let fenceChar = fence.fenceChar
      let fenceLen = fence.fenceLen
      let fenceLang = fence.lang
      let fenceIndent = fence.leadSpaces
      sl.inCodeBlock = true
      sl.codeLang = fenceLang
      if qp.prefix.len > 0:
        sl.addSpan(rskQuoteBar, qp.prefix)
      sl.addSpan(rskFence, qp.rest)
      result[idx] = sl

      var bodyLines: seq[string] = @[]
      var bodyQuotePrefixes: seq[string] = @[]
      var bodyIndentPrefixes: seq[string] = @[]
      let bodyStart = idx + 1
      var j = bodyStart
      var closeIdx = -1
      while j < lines.len:
        let bline = lines[j]
        var bqPrefix = ""
        var bRest = bline
        if openQuoteDepth > 0:
          let bqp = splitMdQuotePrefix(bline, openQuoteDepth)
          if bqp.depth < openQuoteDepth:
            break
          bqPrefix = bqp.prefix
          bRest = bqp.rest
        if isMdFenceClose(bRest, fenceChar, fenceLen):
          closeIdx = j
          var csl = RichSyntaxLine(inCodeBlock: true, codeLang: fenceLang)
          if bqPrefix.len > 0:
            csl.addSpan(rskQuoteBar, bqPrefix)
          csl.addSpan(rskFence, bRest)
          result[j] = csl
          break
        var ind = 0
        while ind < bRest.len and ind < fenceIndent and bRest[ind] == ' ':
          inc ind
        bodyQuotePrefixes.add bqPrefix
        bodyIndentPrefixes.add bRest[0 ..< ind]
        bodyLines.add bRest[ind .. ^1]
        inc j

      if bodyLines.len > 0:
        let blockSpans = highlightCodeBlock(bodyLines, fenceLang, highlighter)
        for k in 0 ..< bodyLines.len:
          var bsl = RichSyntaxLine(inCodeBlock: true, codeLang: fenceLang)
          if bodyQuotePrefixes[k].len > 0:
            bsl.addSpan(rskQuoteBar, bodyQuotePrefixes[k])
          if bodyIndentPrefixes[k].len > 0:
            bsl.addSpan(rskCodePlain, bodyIndentPrefixes[k])
          if k < blockSpans.len:
            for cs in blockSpans[k]:
              bsl.addSpan(codeKindToRichSpan(cs.kind), cs.text)
          result[bodyStart + k] = bsl

      idx = if closeIdx >= 0: closeIdx + 1 else: j
      continue

    # ATX Heading
    if stripped.startsWith("#"):
      var lvl = 0
      while lvl < stripped.len and lvl < 6 and stripped[lvl] == '#': inc lvl
      if lvl > 0 and (lvl == stripped.len or stripped[lvl] in {' ', '\t'}):
        let leadWs = rawLine.len - stripped.len
        if leadWs > 0:
          sl.addSpan(rskPlain, rawLine[0 ..< leadWs])
        sl.addSpan(rskHeadingMarker, stripped[0 ..< lvl])
        let hKind =
          case lvl
          of 1: rskHeading1
          of 2: rskHeading2
          of 3: rskHeading3
          else: rskHeading4
        if lvl < stripped.len:
          sl.addSpan(hKind, stripped[lvl .. ^1])
        result[idx] = sl
        inc idx
        continue

    # Horizontal rule
    if isRuleLine(rawLine):
      sl.addSpan(rskRule, rawLine)
      result[idx] = sl
      inc idx
      continue

    # Blockquote & GitHub Callout (> [!NOTE], > [!TIP], > [!WARNING])
    if stripped.startsWith(">"):
      let leadWs = rawLine.len - stripped.len
      if leadWs > 0: sl.addSpan(rskPlain, rawLine[0 ..< leadWs])
      var k = 0
      while k < stripped.len and stripped[k] in {'>', ' '}:
        if stripped[k] == '>': inc k
        elif k > 0 and stripped[k - 1] == '>': inc k; break
        else: break
      sl.addSpan(rskQuoteBar, stripped[0 ..< k])
      let rest = if k < stripped.len: stripped[k .. ^1] else: ""
      let restTrim = rest.strip()
      if restTrim.startsWith("[!") and restTrim.endsWith("]"):
        sl.addSpan(rskAdmonition, rest)
      else:
        highlightInlineMd(rest, sl, rskQuoteText)
      result[idx] = sl
      inc idx
      continue

    # GFM Table line
    if stripped.startsWith("|") and '|' in stripped[1 .. ^1]:
      let isSep = isTableSeparatorLine(stripped)
      let isHeader = not isSep and idx + 1 < lines.len and isTableSeparatorLine(lines[idx + 1])
      var seg = ""
      for ch in rawLine:
        if ch == '|':
          if seg.len > 0:
            if isSep: sl.addSpan(rskRule, seg)
            elif isHeader: sl.addSpan(rskTableHeader, seg)
            else: highlightInlineMd(seg, sl, rskPlain)
            seg.setLen(0)
          sl.addSpan(rskTablePipe, "|")
        else:
          seg.add ch
      if seg.len > 0:
        if isSep: sl.addSpan(rskRule, seg)
        elif isHeader: sl.addSpan(rskTableHeader, seg)
        else: highlightInlineMd(seg, sl, rskPlain)
      result[idx] = sl
      inc idx
      continue

    # Bullet / Task list / Ordered list
    let leadWs = rawLine.len - stripped.len
    if stripped.len >= 2 and stripped[0] in {'-', '*', '+'} and stripped[1] in {' ', '\t'}:
      if leadWs > 0: sl.addSpan(rskPlain, rawLine[0 ..< leadWs])
      sl.addSpan(rskListBullet, stripped[0 .. 1])
      var rest = stripped[2 .. ^1]
      if rest.startsWith("[x] ") or rest.startsWith("[X] "):
        sl.addSpan(rskCheckboxDone, rest[0 .. 2])
        highlightInlineMd(rest[3 .. ^1], sl)
      elif rest.startsWith("[ ] "):
        sl.addSpan(rskCheckboxTodo, rest[0 .. 2])
        highlightInlineMd(rest[3 .. ^1], sl)
      elif rest.startsWith("[-] "):
        sl.addSpan(rskCheckboxPartial, rest[0 .. 2])
        highlightInlineMd(rest[3 .. ^1], sl)
      else:
        highlightInlineMd(rest, sl)
      result[idx] = sl
      inc idx
      continue

    # Ordered list (e.g. `1. `)
    var d = 0
    while d < stripped.len and stripped[d].isDigit: inc d
    if d > 0 and d + 1 < stripped.len and stripped[d] in {'.', ')'} and stripped[d + 1] == ' ':
      if leadWs > 0: sl.addSpan(rskPlain, rawLine[0 ..< leadWs])
      sl.addSpan(rskListBullet, stripped[0 .. d + 1])
      highlightInlineMd(stripped[d + 2 .. ^1], sl)
      result[idx] = sl
      inc idx
      continue

    # Regular paragraph line
    highlightInlineMd(rawLine, sl)
    result[idx] = sl
    inc idx

# ---------------------------------------------------------------------------
# CommonMark / GFM -> Blessed HTML lowering
# ---------------------------------------------------------------------------

proc inlineMdToHtml*(s: string): string =
  result = newStringOfCap(s.len + 32)
  var i = 0
  let n = s.len
  while i < n:
    let ch = s[i]
    if ch == '\\' and i + 1 < n:
      result.add escapeHtml($s[i + 1])
      i += 2
      continue
    if ch == '`':
      var ticks = 0
      while i + ticks < n and s[i + ticks] == '`': inc ticks
      let close = s.find(repeat('`', ticks), i + ticks)
      if close > i:
        let codeTxt = s[i + ticks ..< close].strip(chars = {' '})
        result.add "<code>"
        result.add escapeHtml(codeTxt)
        result.add "</code>"
        i = close + ticks
        continue
    if i + 2 < n and s[i .. i + 2] == "***":
      let close = s.find("***", i + 3)
      if close > i + 3:
        result.add "<strong><em>"
        result.add inlineMdToHtml(s[i + 3 ..< close])
        result.add "</em></strong>"
        i = close + 3
        continue
    if i + 1 < n and ((ch == '*' and s[i + 1] == '*') or (ch == '_' and s[i + 1] == '_')):
      let delim = s[i .. i + 1]
      let close = s.find(delim, i + 2)
      if close > i + 2:
        result.add "<strong>"
        result.add inlineMdToHtml(s[i + 2 ..< close])
        result.add "</strong>"
        i = close + 2
        continue
    if i + 1 < n and ch == '~' and s[i + 1] == '~':
      let close = s.find("~~", i + 2)
      if close > i + 2:
        result.add "<del>"
        result.add inlineMdToHtml(s[i + 2 ..< close])
        result.add "</del>"
        i = close + 2
        continue
    if ch == '*' and i + 1 < n and s[i + 1] notin {' ', '\t', '*'}:
      let close = s.find('*', i + 1)
      if close > i + 1 and s[close - 1] notin {' ', '\t'}:
        result.add "<em>"
        result.add inlineMdToHtml(s[i + 1 ..< close])
        result.add "</em>"
        i = close + 1
        continue
    # Image ![alt](url)
    if ch == '!' and i + 1 < n and s[i + 1] == '[':
      let cb = s.find(']', i + 2)
      if cb > i + 1 and cb + 1 < n and s[cb + 1] == '(':
        let cp = s.find(')', cb + 2)
        if cp > cb + 2:
          let alt = s[i + 2 ..< cb]
          let url = s[cb + 2 ..< cp].strip()
          if isSafeUrl(url, allowDataImage = true):
            result.add "<img src=\"" & escapeHtml(url) & "\" alt=\"" & escapeHtml(alt) & "\" />"
          else:
            result.add "<span>[" & escapeHtml(alt) & "]</span>"
          i = cp + 1
          continue
    # Link [label](url)
    if ch == '[':
      let cb = s.find(']', i + 1)
      if cb > i and cb + 1 < n and s[cb + 1] == '(':
        let cp = s.find(')', cb + 2)
        if cp > cb + 2:
          let label = s[i + 1 ..< cb]
          let url = s[cb + 2 ..< cp].strip()
          if isSafeUrl(url):
            result.add "<a href=\"" & escapeHtml(url) & "\">" & inlineMdToHtml(label) & "</a>"
          else:
            result.add inlineMdToHtml(label)
          i = cp + 1
          continue
    result.add escapeHtml($ch)
    inc i

func splitPipeRow(line: string): seq[string] =
  var t = line.strip()
  if t.startsWith("|"): t = t[1 .. ^1]
  if t.endsWith("|"): t = t[0 .. ^2]
  for cell in t.split('|'):
    result.add cell.strip()

proc emitCodeBlockHtml*(html: var string; lines: openArray[string];
                        lang: string; highlighter: CodeBlockHighlighter = nil) =
  let normLang = lang.strip()
  let codeOpen =
    if normLang.len > 0:
      "<code class=\"language-" & escapeHtml(normLang) & "\">"
    else:
      "<code>"
  html.add "<pre class=\"ct-code-block\" data-lang=\"" & escapeHtml(normLang) & "\">" & codeOpen
  html.add codeBlockToBlessedHtml(lines, normLang, highlighter)
  html.add "</code></pre>"

proc markdownBodyToBlessedHtml(text: string;
                               highlighter: CodeBlockHighlighter = nil): string =
  let lines = text.splitLines()
  var html = newStringOfCap(text.len * 2)

  var i = 0
  let n = lines.len
  while i < n:
    let raw = lines[i]
    let t = raw.strip()
    if t.len == 0:
      inc i
      continue

    # Fenced code block (top-level or list-indented)
    let fence = parseMdFenceOpen(raw)
    if fence.ok:
      let fChar = fence.fenceChar
      let fc = fence.fenceLen
      let normLang = fence.lang
      let fenceIndent = fence.leadSpaces
      inc i
      var blockLines: seq[string] = @[]
      while i < n:
        if isMdFenceClose(lines[i], fChar, fc):
          inc i
          break
        var ind = 0
        while ind < lines[i].len and ind < fenceIndent and lines[i][ind] == ' ':
          inc ind
        blockLines.add lines[i][ind .. ^1]
        inc i
      emitCodeBlockHtml(html, blockLines, normLang, highlighter)
      continue

    # ATX Heading
    if t.startsWith("#"):
      var lvl = 0
      while lvl < t.len and lvl < 6 and t[lvl] == '#': inc lvl
      if lvl > 0 and (lvl == t.len or t[lvl] in {' ', '\t'}):
        var body = if lvl < t.len: t[lvl .. ^1].strip() else: ""
        while body.endsWith("#"): body.setLen(body.len - 1)
        body = body.strip()
        html.add "<h" & $lvl & ">" & inlineMdToHtml(body) & "</h" & $lvl & ">"
        inc i
        continue

    # Thematic break
    if isRuleLine(raw):
      html.add "<hr />"
      inc i
      continue

    # GFM Table
    if '|' in t and i + 1 < n and isTableSeparatorLine(lines[i + 1]):
      let headers = splitPipeRow(raw)
      html.add "<table class=\"ct-bh-table\"><thead><tr>"
      for h in headers:
        html.add "<th>" & inlineMdToHtml(h) & "</th>"
      html.add "</tr></thead><tbody>"
      i += 2
      while i < n:
        let rt = lines[i].strip()
        if rt.len == 0 or '|' notin rt: break
        let cells = splitPipeRow(lines[i])
        html.add "<tr>"
        for c in cells:
          html.add "<td>" & inlineMdToHtml(c) & "</td>"
        html.add "</tr>"
        inc i
      html.add "</tbody></table>"
      continue

    # Blockquote / GitHub Callout (including fenced code blocks inside blockquotes!)
    if t.startsWith(">"):
      var qLines: seq[string] = @[]
      while i < n and lines[i].strip().startsWith(">"):
        var ql = lines[i].strip()[1 .. ^1]
        if ql.startsWith(" "): ql = ql[1 .. ^1]
        qLines.add ql
        inc i
      var tone = ""
      var calloutTitle = ""
      if qLines.len > 0:
        let first = qLines[0].strip().toUpperAscii()
        if first == "[!NOTE]": tone = "info"; calloutTitle = "NOTE"; qLines.delete(0)
        elif first == "[!TIP]": tone = "success"; calloutTitle = "TIP"; qLines.delete(0)
        elif first == "[!IMPORTANT]": tone = "accent"; calloutTitle = "IMPORTANT"; qLines.delete(0)
        elif first in ["[!WARNING]", "[!CAUTION]"]: tone = "warning"; calloutTitle = first[2 .. ^2]; qLines.delete(0)
      var hasNestedFence = false
      for ql in qLines:
        if parseMdFenceOpen(ql).ok:
          hasNestedFence = true
          break
      if tone.len > 0:
        html.add "<blockquote class=\"ct-callout\" data-tone=\"" & tone & "\">"
        html.add "<div class=\"ct-callout-title\">" & calloutTitle & "</div>"
        if hasNestedFence:
          html.add markdownBodyToBlessedHtml(qLines.join("\n"), highlighter)
        else:
          html.add "<p>" & inlineMdToHtml(qLines.join(" ")) & "</p>"
        html.add "</blockquote>"
      else:
        if hasNestedFence:
          html.add "<blockquote>" & markdownBodyToBlessedHtml(qLines.join("\n"), highlighter) & "</blockquote>"
        else:
          html.add "<blockquote><p>" & inlineMdToHtml(qLines.join(" ")) & "</p></blockquote>"
      continue

    # Unordered / Task List
    if t.len >= 2 and t[0] in {'-', '*', '+'} and t[1] in {' ', '\t'}:
      html.add "<ul>"
      while i < n:
        let lt = lines[i].strip()
        if lt.len < 2 or lt[0] notin {'-', '*', '+'} or lt[1] notin {' ', '\t'}:
          break
        var item = lt[2 .. ^1].strip()
        if item.startsWith("[x] ") or item.startsWith("[X] "):
          html.add "<li class=\"ct-task\" data-checked=\"true\"><span class=\"ct-bh-badge\" data-tone=\"success\">DONE</span> " &
            inlineMdToHtml(item[4 .. ^1]) & "</li>"
        elif item.startsWith("[ ] "):
          html.add "<li class=\"ct-task\" data-checked=\"false\"><span class=\"ct-bh-badge\" data-tone=\"neutral\">TODO</span> " &
            inlineMdToHtml(item[4 .. ^1]) & "</li>"
        elif item.startsWith("[-] "):
          html.add "<li class=\"ct-task\" data-checked=\"partial\"><span class=\"ct-bh-badge\" data-tone=\"warning\">WIP</span> " &
            inlineMdToHtml(item[4 .. ^1]) & "</li>"
        else:
          html.add "<li>" & inlineMdToHtml(item) & "</li>"
        inc i
      html.add "</ul>"
      continue

    # Ordered List
    var d = 0
    while d < t.len and t[d].isDigit: inc d
    if d > 0 and d + 1 < t.len and t[d] in {'.', ')'} and t[d + 1] == ' ':
      html.add "<ol>"
      while i < n:
        let lt = lines[i].strip()
        var k = 0
        while k < lt.len and lt[k].isDigit: inc k
        if k == 0 or k + 1 >= lt.len or lt[k] notin {'.', ')'} or lt[k + 1] != ' ':
          break
        html.add "<li>" & inlineMdToHtml(lt[k + 2 .. ^1].strip()) & "</li>"
        inc i
      html.add "</ol>"
      continue

    # Setext heading check (paragraph followed by === or ---)
    if i + 1 < n:
      let nxt = lines[i + 1].strip()
      if nxt.len >= 3 and nxt.allCharsInSet({'='}):
        html.add "<h1>" & inlineMdToHtml(t) & "</h1>"
        i += 2
        continue
      if nxt.len >= 3 and nxt.allCharsInSet({'-'}) and '|' notin t:
        html.add "<h2>" & inlineMdToHtml(t) & "</h2>"
        i += 2
        continue

    # Paragraph
    var pLines: seq[string] = @[t]
    inc i
    while i < n:
      let lt = lines[i].strip()
      if lt.len == 0 or lt.startsWith("#") or lt.startsWith(">") or
         lt.startsWith("```") or lt.startsWith("~~~") or isRuleLine(lines[i]) or
         (lt.len >= 2 and lt[0] in {'-', '*', '+'} and lt[1] in {' ', '\t'}):
        break
      if '|' in lt and i + 1 < n and isTableSeparatorLine(lines[i + 1]):
        break
      pLines.add lt
      inc i
    html.add "<p>" & inlineMdToHtml(pLines.join(" ")) & "</p>"

  html

proc markdownToBlessedHtml*(text: string;
                            highlighter: CodeBlockHighlighter = nil): string =
  ## Lower CommonMark/GFM document into clean, sanitized Blessed HTML with
  ## syntax-highlighted code blocks, GFM tables, callouts, and task lists.
  "<article class=\"ct-doc ct-doc-md\">" &
    markdownBodyToBlessedHtml(text, highlighter) & "</article>"
