## rich_html/doc_formats.nim
##
## Pluggable Layer 1 Rich Document Format Registry & Parsers.
##
## Every supported markup format implements the exact same two pure functions:
##   * `highlightDocLines(fmt, text) -> seq[RichSyntaxLine]`  (rich TUI editor highlighting)
##   * `docToBlessedHtml(fmt, text)  -> string`               (shared Layer 2-3 Graphical Preview)
##
## Supported formats (auto-detected by file extension):
##   * Markdown          (`.md`, `.markdown`, `.mkd`)
##   * Org-mode          (`.org` — including Metacraft `*.milestones.org`)
##   * AsciiDoc          (`.adoc`, `.asciidoc`, `.asc`)
##   * reStructuredText  (`.rst`, `.rest`)
##   * Blessed HTML      (`.html`, `.htm`)
##
## Layers 2 (layout), 3 (ZGUI/GPUI/RGBA/TUI graphics), and 4 (TUI editor &
## live preview) remain 100% format-agnostic!

import std/[os, strutils]
import ./blessed_dom
import ./code_highlight
import ./markdown_doc

export markdown_doc.RichSpanKind, markdown_doc.RichSyntaxSpan,
       markdown_doc.RichSyntaxLine, markdown_doc.addSpan

type
  RichDocFormat* = enum
    dfMarkdown
    dfOrg
    dfAsciiDoc
    dfRst
    dfHtml

func detectDocFormat*(path: string): RichDocFormat =
  let ext = splitFile(path).ext.toLowerAscii()
  case ext
  of ".org": dfOrg
  of ".adoc", ".asciidoc", ".asc": dfAsciiDoc
  of ".rst", ".rest": dfRst
  of ".html", ".htm": dfHtml
  else: dfMarkdown

func isRichDocExtension*(path: string): bool =
  let ext = splitFile(path).ext.toLowerAscii()
  ext in [".md", ".markdown", ".mkd", ".org", ".adoc", ".asciidoc", ".asc",
          ".rst", ".rest", ".html", ".htm"]

func formatDisplayName*(fmt: RichDocFormat): string =
  case fmt
  of dfMarkdown: "Markdown"
  of dfOrg: "Org-mode"
  of dfAsciiDoc: "AsciiDoc"
  of dfRst: "reStructuredText"
  of dfHtml: "Blessed HTML"

func formatShortTag*(fmt: RichDocFormat): string =
  case fmt
  of dfMarkdown: "MD"
  of dfOrg: "ORG"
  of dfAsciiDoc: "ADOC"
  of dfRst: "RST"
  of dfHtml: "HTML"

# ===========================================================================
# 1. ORG-MODE (`.org` — first-class support for Metacraft `*.milestones.org`)
# ===========================================================================

const
  OrgTodoKeywords = ["TODO", "NEXT", "IN-PROGRESS", "WIP", "WAIT", "WAITING", "BLOCKED", "DONE", "CANCELED", "CANCELLED"]

func orgKeywordTone(kw: string): string =
  case kw
  of "DONE": "success"
  of "NEXT", "IN-PROGRESS", "WIP": "info"
  of "WAIT", "WAITING", "BLOCKED": "warning"
  of "CANCELED", "CANCELLED": "error"
  else: "accent"

func orgKeywordSpanKind(kw: string): RichSpanKind =
  case kw
  of "DONE": rskBadgeDone
  of "NEXT", "IN-PROGRESS", "WIP": rskBadgeNext
  of "WAIT", "WAITING", "BLOCKED", "CANCELED", "CANCELLED": rskBadgeWarn
  else: rskBadgeTodo

func isOrgTableSep(s: string): bool =
  let t = s.strip()
  t.startsWith("|-") and t.allCharsInSet({'|', '-', '+', ' '})

proc highlightInlineOrg(s: string; line: var RichSyntaxLine; baseKind = rskPlain) =
  var i = 0
  let n = s.len
  while i < n:
    let ch = s[i]
    # Org link [[url][label]] or [[url]]
    if ch == '[' and i + 1 < n and s[i + 1] == '[':
      let close = s.find("]]", i + 2)
      if close > i + 2:
        let inner = s[i + 2 ..< close]
        let mid = inner.find("][")
        if mid >= 0:
          line.addSpan(rskLinkUrl, "[[" & inner[0 ..< mid] & "][")
          line.addSpan(rskLinkText, inner[mid + 2 .. ^1])
          line.addSpan(rskLinkUrl, "]]")
        else:
          line.addSpan(rskLinkUrl, s[i .. close + 1])
        i = close + 2
        continue
    # Inline =code= or ~verbatim~
    if ch in {'=', '~'} and (i == 0 or s[i - 1] in {' ', '\t', '(', '[', '"', '\'', '/', '-', ':', ','}):
      let close = s.find(ch, i + 1)
      if close > i + 1:
        line.addSpan(rskInlineCode, s[i .. close])
        i = close + 1
        continue
    # *bold*
    if ch == '*' and (i == 0 or s[i - 1] in {' ', '\t', '(', '['}) and
       i + 1 < n and s[i + 1] notin {' ', '\t', '*'}:
      let close = s.find('*', i + 1)
      if close > i + 1 and s[close - 1] notin {' ', '\t'}:
        line.addSpan(rskBold, s[i .. close])
        i = close + 1
        continue
    # /italic/
    if ch == '/' and (i == 0 or s[i - 1] in {' ', '\t', '(', '['}) and
       i + 1 < n and s[i + 1] notin {' ', '\t', '/'}:
      let close = s.find('/', i + 1)
      if close > i + 1 and s[close - 1] notin {' ', '\t'}:
        line.addSpan(rskItalic, s[i .. close])
        i = close + 1
        continue
    # +strike+
    if ch == '+' and (i == 0 or s[i - 1] in {' ', '\t', '('}) and
       i + 1 < n and s[i + 1] notin {' ', '\t', '+'}:
      let close = s.find('+', i + 1)
      if close > i + 1 and s[close - 1] notin {' ', '\t'}:
        line.addSpan(rskStrike, s[i .. close])
        i = close + 1
        continue
    line.addSpan(baseKind, $ch)
    inc i

proc inlineOrgToHtml(s: string): string =
  result = newStringOfCap(s.len + 32)
  var i = 0
  let n = s.len
  while i < n:
    let ch = s[i]
    # [[url][label]] or [[url]]
    if ch == '[' and i + 1 < n and s[i + 1] == '[':
      let close = s.find("]]", i + 2)
      if close > i + 2:
        let inner = s[i + 2 ..< close]
        let mid = inner.find("][")
        if mid >= 0:
          let url = inner[0 ..< mid].strip()
          let lbl = inner[mid + 2 .. ^1]
          if isSafeUrl(url):
            result.add "<a href=\"" & escapeHtml(url) & "\">" & inlineOrgToHtml(lbl) & "</a>"
          else:
            result.add escapeHtml(lbl)
        else:
          if isSafeUrl(inner):
            result.add "<a href=\"" & escapeHtml(inner) & "\">" & escapeHtml(inner) & "</a>"
          else:
            result.add escapeHtml(inner)
        i = close + 2
        continue
    if ch in {'=', '~'} and (i == 0 or s[i - 1] in {' ', '\t', '(', '[', '"', '\'', '-', ':', '/', ','}):
      let close = s.find(ch, i + 1)
      if close > i + 1:
        result.add "<code>" & escapeHtml(s[i + 1 ..< close]) & "</code>"
        i = close + 1
        continue
    if ch == '*' and (i == 0 or s[i - 1] in {' ', '\t', '(', '['}) and
       i + 1 < n and s[i + 1] notin {' ', '\t', '*'}:
      let close = s.find('*', i + 1)
      if close > i + 1 and s[close - 1] notin {' ', '\t'}:
        result.add "<strong>" & inlineOrgToHtml(s[i + 1 ..< close]) & "</strong>"
        i = close + 1
        continue
    if ch == '/' and (i == 0 or s[i - 1] in {' ', '\t', '(', '['}) and
       i + 1 < n and s[i + 1] notin {' ', '\t', '/'}:
      let close = s.find('/', i + 1)
      if close > i + 1 and s[close - 1] notin {' ', '\t'}:
        result.add "<em>" & inlineOrgToHtml(s[i + 1 ..< close]) & "</em>"
        i = close + 1
        continue
    if ch == '+' and (i == 0 or s[i - 1] in {' ', '\t', '('}) and
       i + 1 < n and s[i + 1] notin {' ', '\t', '+'}:
      let close = s.find('+', i + 1)
      if close > i + 1 and s[close - 1] notin {' ', '\t'}:
        result.add "<del>" & inlineOrgToHtml(s[i + 1 ..< close]) & "</del>"
        i = close + 1
        continue
    result.add escapeHtml($ch)
    inc i

proc splitOrgHeading(rawLine: string): tuple[
    level: int, kw: string, priority: string, title: string, tags: seq[string]] =
  var stars = 0
  while stars < rawLine.len and rawLine[stars] == '*': inc stars
  if stars == 0 or stars >= rawLine.len or rawLine[stars] != ' ':
    return
  result.level = min(stars, 6)
  var rest = rawLine[stars + 1 .. ^1].strip()
  # Trailing :tag1:tag2:
  if rest.endsWith(":"):
    let lastSpace = rest.rfind(' ')
    let cand = if lastSpace >= 0: rest[lastSpace + 1 .. ^1] else: rest
    if cand.len >= 3 and cand.startsWith(":") and cand.endsWith(":"):
      var validTags = true
      var parsedTags: seq[string] = @[]
      for t in cand[1 .. ^2].split(':'):
        if t.len == 0: validTags = false; break
        for ch in t:
          if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '@'}:
            validTags = false; break
        parsedTags.add t
      if validTags and parsedTags.len > 0:
        result.tags = parsedTags
        rest = if lastSpace >= 0: rest[0 ..< lastSpace].strip() else: ""
  # Leading TODO/DONE keyword
  let sp = rest.find(' ')
  let firstWord = if sp > 0: rest[0 ..< sp] else: rest
  if firstWord in OrgTodoKeywords:
    result.kw = firstWord
    rest = if sp > 0: rest[sp + 1 .. ^1].strip() else: ""
  # Priority cookie [#A]
  if rest.len >= 4 and rest[0] == '[' and rest[1] == '#' and rest[3] == ']':
    result.priority = rest[0 .. 3]
    rest = rest[4 .. ^1].strip()
  result.title = rest

proc highlightOrgLines*(text: string;
                        highlighter: CodeBlockHighlighter = nil): seq[RichSyntaxLine] =
  let lines = text.splitLines()
  result = newSeq[RichSyntaxLine](lines.len)
  var inQuote = false
  var inDrawer = false

  var idx = 0
  while idx < lines.len:
    let rawLine = lines[idx]
    var sl = RichSyntaxLine()
    let stripped = rawLine.strip()
    let up = stripped.toUpperAscii()

    if inQuote:
      if up.startsWith("#+END_QUOTE"):
        sl.addSpan(rskDirective, rawLine)
        inQuote = false
      else:
        highlightInlineOrg(rawLine, sl, rskQuoteText)
      result[idx] = sl
      inc idx
      continue

    if up.startsWith("#+BEGIN_SRC") or up.startsWith("#+BEGIN_EXAMPLE"):
      let parts = stripped.splitWhitespace()
      let srcLang = if up.startsWith("#+BEGIN_SRC") and parts.len >= 2: parts[1] else: ""
      sl.inCodeBlock = true
      sl.codeLang = srcLang
      sl.addSpan(rskFence, rawLine)
      result[idx] = sl
      let bodyStart = idx + 1
      var j = bodyStart
      var closeIdx = -1
      var bodyLines: seq[string] = @[]
      while j < lines.len:
        let ju = lines[j].strip().toUpperAscii()
        if ju.startsWith("#+END_SRC") or ju.startsWith("#+END_EXAMPLE"):
          closeIdx = j
          var csl = RichSyntaxLine(inCodeBlock: true, codeLang: srcLang)
          csl.addSpan(rskFence, lines[j])
          result[j] = csl
          break
        bodyLines.add lines[j]
        inc j
      if bodyLines.len > 0:
        let blockSpans = highlightCodeBlock(bodyLines, srcLang, highlighter)
        for k in 0 ..< bodyLines.len:
          var bsl = RichSyntaxLine(inCodeBlock: true, codeLang: srcLang)
          if k < blockSpans.len:
            for cs in blockSpans[k]:
              bsl.addSpan(codeKindToRichSpan(cs.kind), cs.text)
          result[bodyStart + k] = bsl
      idx = if closeIdx >= 0: closeIdx + 1 else: j
      continue

    if up.startsWith("#+BEGIN_QUOTE"):
      inQuote = true
      sl.addSpan(rskDirective, rawLine)
      result[idx] = sl
      inc idx
      continue

    if stripped.startsWith("#+"):
      sl.addSpan(rskDirective, rawLine)
      result[idx] = sl
      inc idx
      continue

    if stripped == ":PROPERTIES:" or stripped == ":LOGBOOK:" or stripped == ":END:":
      inDrawer = stripped != ":END:"
      sl.addSpan(rskDrawer, rawLine)
      result[idx] = sl
      inc idx
      continue
    if inDrawer:
      sl.addSpan(rskDrawer, rawLine)
      result[idx] = sl
      inc idx
      continue

    # Org Heading `* TODO [#A] Title :tag:`
    if rawLine.startsWith("*"):
      let h = splitOrgHeading(rawLine)
      if h.level > 0:
        var stars = 0
        while stars < rawLine.len and rawLine[stars] == '*': inc stars
        sl.addSpan(rskHeadingMarker, rawLine[0 ..< stars] & " ")
        if h.kw.len > 0:
          sl.addSpan(orgKeywordSpanKind(h.kw), h.kw)
          sl.addSpan(rskPlain, " ")
        if h.priority.len > 0:
          sl.addSpan(rskPriority, h.priority)
          sl.addSpan(rskPlain, " ")
        let hk = case h.level
          of 1: rskHeading1
          of 2: rskHeading2
          of 3: rskHeading3
          else: rskHeading4
        if h.title.len > 0:
          sl.addSpan(hk, h.title)
        if h.tags.len > 0:
          sl.addSpan(rskPlain, " ")
          sl.addSpan(rskTag, ":" & h.tags.join(":") & ":")
        result[idx] = sl
        inc idx
        continue

    # Org Table
    if stripped.startsWith("|"):
      if isOrgTableSep(stripped):
        sl.addSpan(rskRule, rawLine)
      else:
        let isHdr = idx + 1 < lines.len and isOrgTableSep(lines[idx + 1])
        var seg = ""
        for ch in rawLine:
          if ch == '|':
            if seg.len > 0:
              if isHdr: sl.addSpan(rskTableHeader, seg)
              else: highlightInlineOrg(seg, sl)
              seg.setLen(0)
            sl.addSpan(rskTablePipe, "|")
          else:
            seg.add ch
        if seg.len > 0:
          if isHdr: sl.addSpan(rskTableHeader, seg)
          else: highlightInlineOrg(seg, sl)
      result[idx] = sl
      inc idx
      continue

    # List & Org Checkboxes `- [X]`, `- [ ]`, `- [-]`
    let lead = rawLine.len - rawLine.strip(trailing = false).len
    let ls = rawLine[lead .. ^1]
    if ls.len >= 2 and ls[0] in {'-', '+'} and ls[1] == ' ':
      if lead > 0: sl.addSpan(rskPlain, rawLine[0 ..< lead])
      sl.addSpan(rskListBullet, ls[0 .. 1])
      let rest = ls[2 .. ^1]
      if rest.startsWith("[X] ") or rest.startsWith("[x] "):
        sl.addSpan(rskCheckboxDone, rest[0 .. 2])
        highlightInlineOrg(rest[3 .. ^1], sl)
      elif rest.startsWith("[ ] "):
        sl.addSpan(rskCheckboxTodo, rest[0 .. 2])
        highlightInlineOrg(rest[3 .. ^1], sl)
      elif rest.startsWith("[-] "):
        sl.addSpan(rskCheckboxPartial, rest[0 .. 2])
        highlightInlineOrg(rest[3 .. ^1], sl)
      else:
        highlightInlineOrg(rest, sl)
      result[idx] = sl
      inc idx
      continue

    highlightInlineOrg(rawLine, sl)
    result[idx] = sl
    inc idx

proc orgToBlessedHtml*(text: string;
                       highlighter: CodeBlockHighlighter = nil): string =
  let lines = text.splitLines()
  var html = newStringOfCap(text.len * 2)
  html.add "<article class=\"ct-doc ct-doc-org\">"

  # Collect top-level #+TITLE / #+AUTHOR / #+STATUS metadata banner
  var metaItems: seq[tuple[k, v: string]] = @[]
  var title = ""
  var i = 0
  let n = lines.len
  while i < n:
    let t = lines[i].strip()
    let up = t.toUpperAscii()
    if up.startsWith("#+TITLE:"):
      title = t[8 .. ^1].strip()
      inc i
    elif up.startsWith("#+AUTHOR:") or up.startsWith("#+DATE:") or
         up.startsWith("#+STATUS:") or up.startsWith("#+SUBTITLE:"):
      let colon = t.find(':')
      metaItems.add (t[2 ..< colon].toUpperAscii(), t[colon + 1 .. ^1].strip())
      inc i
    elif up.startsWith("#+STARTUP:") or up.startsWith("#+OPTIONS:") or
         up.startsWith("#+TODO:") or up.startsWith("#+SEQ_TODO:") or
         up.startsWith("#+PROPERTY:"):
      inc i
    elif t.len == 0 and (title.len > 0 or metaItems.len > 0):
      inc i
      break
    else:
      break

  if title.len > 0 or metaItems.len > 0:
    html.add "<header class=\"ct-doc-header\">"
    if title.len > 0:
      html.add "<h1>" & inlineOrgToHtml(title) & "</h1>"
    if metaItems.len > 0:
      html.add "<div class=\"ct-bh-row\">"
      for m in metaItems:
        html.add "<span class=\"ct-bh-badge\" data-tone=\"neutral\">" &
          escapeHtml(m.k) & ": " & escapeHtml(m.v) & "</span> "
      html.add "</div>"
    html.add "</header>"

  while i < n:
    let raw = lines[i]
    let t = raw.strip()
    let up = t.toUpperAscii()
    if t.len == 0:
      inc i
      continue

    # Skip stray directives
    if up.startsWith("#+TITLE:") or up.startsWith("#+AUTHOR:") or up.startsWith("#+DATE:") or
       up.startsWith("#+OPTIONS:") or up.startsWith("#+STARTUP:") or up.startsWith("#+TODO:"):
      inc i
      continue

    # #+BEGIN_SRC <lang> ... #+END_SRC
    if up.startsWith("#+BEGIN_SRC") or up.startsWith("#+BEGIN_EXAMPLE"):
      let parts = t.splitWhitespace()
      let lang = if up.startsWith("#+BEGIN_SRC") and parts.len >= 2: parts[1] else: ""
      inc i
      var blockLines: seq[string] = @[]
      while i < n:
        let lu = lines[i].strip().toUpperAscii()
        if lu.startsWith("#+END_SRC") or lu.startsWith("#+END_EXAMPLE"):
          inc i
          break
        blockLines.add lines[i]
        inc i
      emitCodeBlockHtml(html, blockLines, lang, highlighter)
      continue

    # #+BEGIN_QUOTE
    if up.startsWith("#+BEGIN_QUOTE"):
      var qLines: seq[string] = @[]
      inc i
      while i < n and not lines[i].strip().toUpperAscii().startsWith("#+END_QUOTE"):
        qLines.add lines[i].strip()
        inc i
      if i < n: inc i
      html.add "<blockquote><p>" & inlineOrgToHtml(qLines.join(" ")) & "</p></blockquote>"
      continue

    # :PROPERTIES: drawer -> compact KV card
    if t == ":PROPERTIES:":
      var kvs: seq[tuple[k, v: string]] = @[]
      inc i
      while i < n and lines[i].strip() != ":END:":
        let dt = lines[i].strip()
        if dt.startsWith(":"):
          let sec = dt.find(':', 1)
          if sec > 1:
            kvs.add (dt[1 ..< sec], dt[sec + 1 .. ^1].strip())
        inc i
      if i < n: inc i
      if kvs.len > 0:
        html.add "<div class=\"ct-org-drawer\">"
        for kIdx, kv in kvs:
          if kIdx > 0:
            html.add " <span class=\"ct-bh-muted\">|</span> "
          html.add "<span class=\"ct-bh-key\">" & escapeHtml(kv.k) & ":</span> " &
            "<span class=\"ct-bh-val\">" & escapeHtml(kv.v) & "</span>"
        html.add "</div>"
      continue

    # Heading `* TODO [#A] Title :tag:`
    if raw.startsWith("*"):
      let h = splitOrgHeading(raw)
      if h.level > 0:
        html.add "<h" & $h.level & ">"
        if h.kw.len > 0:
          html.add "<span class=\"ct-bh-badge\" data-tone=\"" & orgKeywordTone(h.kw) & "\">" &
            escapeHtml(h.kw) & "</span> "
        if h.priority.len > 0:
          html.add "<span class=\"ct-bh-badge\" data-tone=\"warning\">" &
            escapeHtml(h.priority) & "</span> "
        html.add inlineOrgToHtml(h.title)
        for tag in h.tags:
          html.add " <span class=\"ct-org-tag\">:" & escapeHtml(tag) & ":</span>"
        html.add "</h" & $h.level & ">"
        inc i
        continue

    # Org Table
    if t.startsWith("|"):
      var rows: seq[seq[string]] = @[]
      var headerIdx = -1
      while i < n and lines[i].strip().startsWith("|"):
        let lt = lines[i].strip()
        if isOrgTableSep(lt):
          if rows.len == 1: headerIdx = 0
        else:
          var rowStr = lt[1 .. ^1]
          if rowStr.endsWith("|"): rowStr = rowStr[0 .. ^2]
          var cells: seq[string] = @[]
          for c in rowStr.split('|'): cells.add c.strip()
          rows.add cells
        inc i
      if rows.len > 0:
        html.add "<table class=\"ct-bh-table\">"
        var startBody = 0
        if headerIdx == 0:
          html.add "<thead><tr>"
          for c in rows[0]: html.add "<th>" & inlineOrgToHtml(c) & "</th>"
          html.add "</tr></thead>"
          startBody = 1
        html.add "<tbody>"
        for rIdx in startBody ..< rows.len:
          html.add "<tr>"
          for c in rows[rIdx]: html.add "<td>" & inlineOrgToHtml(c) & "</td>"
          html.add "</tr>"
        html.add "</tbody></table>"
      continue

    # Horizontal rule `-----`
    if t.len >= 5 and t.allCharsInSet({'-'}):
      html.add "<hr />"
      inc i
      continue

    # Bullet / Checkbox list
    if t.len >= 2 and t[0] in {'-', '+'} and t[1] == ' ':
      html.add "<ul>"
      while i < n:
        let lt = lines[i].strip()
        if lt.len < 2 or lt[0] notin {'-', '+'} or lt[1] != ' ': break
        let item = lt[2 .. ^1].strip()
        if item.startsWith("[X] ") or item.startsWith("[x] "):
          html.add "<li class=\"ct-task\"><span class=\"ct-bh-badge\" data-tone=\"success\">DONE</span> " &
            inlineOrgToHtml(item[4 .. ^1]) & "</li>"
        elif item.startsWith("[ ] "):
          html.add "<li class=\"ct-task\"><span class=\"ct-bh-badge\" data-tone=\"neutral\">TODO</span> " &
            inlineOrgToHtml(item[4 .. ^1]) & "</li>"
        elif item.startsWith("[-] "):
          html.add "<li class=\"ct-task\"><span class=\"ct-bh-badge\" data-tone=\"warning\">WIP</span> " &
            inlineOrgToHtml(item[4 .. ^1]) & "</li>"
        else:
          html.add "<li>" & inlineOrgToHtml(item) & "</li>"
        inc i
      html.add "</ul>"
      continue

    # Paragraph
    var pLines: seq[string] = @[t]
    inc i
    while i < n:
      let lt = lines[i].strip()
      if lt.len == 0 or lines[i].startsWith("*") or lt.startsWith("|") or
         lt.startsWith("#+") or lt == ":PROPERTIES:" or
         (lt.len >= 2 and lt[0] in {'-', '+'} and lt[1] == ' '):
        break
      pLines.add lt
      inc i
    html.add "<p>" & inlineOrgToHtml(pLines.join(" ")) & "</p>"

  html.add "</article>"
  html

# ===========================================================================
# 2. ASCIIDOC (`.adoc` / `.asciidoc`)
# ===========================================================================

const AdocAdmonitions = ["NOTE:", "TIP:", "IMPORTANT:", "WARNING:", "CAUTION:"]

func adocAdmonTone(a: string): string =
  case a
  of "NOTE:": "info"
  of "TIP:": "success"
  of "IMPORTANT:": "accent"
  of "WARNING:", "CAUTION:": "warning"
  else: "info"

proc inlineAdocToHtml(s: string): string =
  result = newStringOfCap(s.len + 32)
  var i = 0
  let n = s.len
  while i < n:
    let ch = s[i]
    # Link https://...[label] or link:url[label]
    if (s[i .. ^1].startsWith("https://") or s[i .. ^1].startsWith("http://") or
        s[i .. ^1].startsWith("link:")):
      let isLinkMacro = s[i .. ^1].startsWith("link:")
      let urlStart = if isLinkMacro: i + 5 else: i
      let ob = s.find('[', urlStart)
      if ob > urlStart:
        let cb = s.find(']', ob + 1)
        if cb > ob:
          let url = s[urlStart ..< ob].strip()
          let lbl = s[ob + 1 ..< cb].strip()
          if isSafeUrl(url):
            result.add "<a href=\"" & escapeHtml(url) & "\">" &
              escapeHtml(if lbl.len > 0: lbl else: url) & "</a>"
            i = cb + 1
            continue
    if ch == '`':
      let close = s.find('`', i + 1)
      if close > i + 1:
        result.add "<code>" & escapeHtml(s[i + 1 ..< close]) & "</code>"
        i = close + 1
        continue
    if ch == '*' and i + 1 < n and s[i + 1] notin {' ', '\t', '*'}:
      let close = s.find('*', i + 1)
      if close > i + 1 and s[close - 1] notin {' ', '\t'}:
        result.add "<strong>" & inlineAdocToHtml(s[i + 1 ..< close]) & "</strong>"
        i = close + 1
        continue
    if ch == '_' and (i == 0 or s[i - 1] in {' ', '\t', '('}) and
       i + 1 < n and s[i + 1] notin {' ', '\t', '_'}:
      let close = s.find('_', i + 1)
      if close > i + 1 and s[close - 1] notin {' ', '\t'}:
        result.add "<em>" & inlineAdocToHtml(s[i + 1 ..< close]) & "</em>"
        i = close + 1
        continue
    result.add escapeHtml($ch)
    inc i

proc highlightAsciiDocLines*(text: string;
                             highlighter: CodeBlockHighlighter = nil): seq[RichSyntaxLine] =
  let lines = text.splitLines()
  result = newSeq[RichSyntaxLine](lines.len)
  var pendingLang = ""
  var inTable = false

  var idx = 0
  while idx < lines.len:
    let rawLine = lines[idx]
    var sl = RichSyntaxLine()
    let t = rawLine.strip()

    if t.startsWith("[source"):
      let comma = t.find(',')
      if comma > 0 and t.endsWith("]"):
        pendingLang = t[comma + 1 .. ^2].strip()
      sl.addSpan(rskDirective, rawLine)
      result[idx] = sl
      inc idx
      continue

    if t == "----":
      let codeLang = pendingLang
      pendingLang = ""
      sl.inCodeBlock = true
      sl.codeLang = codeLang
      sl.addSpan(rskFence, rawLine)
      result[idx] = sl
      let bodyStart = idx + 1
      var j = bodyStart
      var closeIdx = -1
      var bodyLines: seq[string] = @[]
      while j < lines.len:
        if lines[j].strip() == "----":
          closeIdx = j
          var csl = RichSyntaxLine(inCodeBlock: true, codeLang: codeLang)
          csl.addSpan(rskFence, lines[j])
          result[j] = csl
          break
        bodyLines.add lines[j]
        inc j
      if bodyLines.len > 0:
        let blockSpans = highlightCodeBlock(bodyLines, codeLang, highlighter)
        for k in 0 ..< bodyLines.len:
          var bsl = RichSyntaxLine(inCodeBlock: true, codeLang: codeLang)
          if k < blockSpans.len:
            for cs in blockSpans[k]:
              bsl.addSpan(codeKindToRichSpan(cs.kind), cs.text)
          result[bodyStart + k] = bsl
      idx = if closeIdx >= 0: closeIdx + 1 else: j
      continue

    if t == "|===":
      inTable = not inTable
      sl.addSpan(rskTablePipe, rawLine)
      result[idx] = sl
      inc idx
      continue

    if inTable and t.startsWith("|"):
      for ch in rawLine:
        if ch == '|': sl.addSpan(rskTablePipe, "|")
        else: sl.addSpan(rskPlain, $ch)
      result[idx] = sl
      inc idx
      continue

    # Headings `= Title`, `== Section`
    if t.startsWith("="):
      var lvl = 0
      while lvl < t.len and lvl < 6 and t[lvl] == '=': inc lvl
      if lvl > 0 and lvl < t.len and t[lvl] == ' ':
        sl.addSpan(rskHeadingMarker, t[0 ..< lvl])
        let hk = case lvl
          of 1: rskHeading1
          of 2: rskHeading2
          of 3: rskHeading3
          else: rskHeading4
        sl.addSpan(hk, t[lvl .. ^1])
        result[idx] = sl
        inc idx
        continue

    # Document attribute `:key: val`
    if t.startsWith(":") and t.find(':', 1) > 1:
      sl.addSpan(rskDirective, rawLine)
      result[idx] = sl
      inc idx
      continue

    # Admonition `NOTE: ...`
    var matchedAdmon = false
    for adm in AdocAdmonitions:
      if t.startsWith(adm):
        sl.addSpan(rskAdmonition, adm)
        highlightInlineMd(t[adm.len .. ^1], sl, rskQuoteText)
        matchedAdmon = true
        break
    if matchedAdmon:
      result[idx] = sl
      inc idx
      continue

    if t == "'''":
      sl.addSpan(rskRule, rawLine)
      result[idx] = sl
      inc idx
      continue

    # Lists `* `, `- `
    if t.len >= 2 and t[0] in {'*', '-'} and t[1] == ' ':
      sl.addSpan(rskListBullet, t[0 .. 1])
      let rest = t[2 .. ^1]
      if rest.startsWith("[x] ") or rest.startsWith("[*] "):
        sl.addSpan(rskCheckboxDone, rest[0 .. 2])
        highlightInlineMd(rest[3 .. ^1], sl)
      elif rest.startsWith("[ ] "):
        sl.addSpan(rskCheckboxTodo, rest[0 .. 2])
        highlightInlineMd(rest[3 .. ^1], sl)
      else:
        highlightInlineMd(rest, sl)
      result[idx] = sl
      inc idx
      continue

    highlightInlineMd(rawLine, sl)
    result[idx] = sl
    inc idx

proc asciiDocToBlessedHtml*(text: string;
                            highlighter: CodeBlockHighlighter = nil): string =
  let lines = text.splitLines()
  var html = newStringOfCap(text.len * 2)
  html.add "<article class=\"ct-doc ct-doc-adoc\">"
  var i = 0
  let n = lines.len
  var pendingLang = ""

  while i < n:
    let t = lines[i].strip()
    if t.len == 0:
      inc i
      continue

    # Document attribute `:attr: val`
    if t.startsWith(":") and t.find(':', 1) > 1:
      let c2 = t.find(':', 1)
      let k = t[1 ..< c2]
      let v = t[c2 + 1 .. ^1].strip()
      html.add "<div class=\"ct-org-drawer\"><span class=\"ct-bh-key\">" &
        escapeHtml(k) & ":</span> <span class=\"ct-bh-val\">" & escapeHtml(v) & "</span></div>"
      inc i
      continue

    # Heading `=`..`======`
    if t.startsWith("="):
      var lvl = 0
      while lvl < t.len and lvl < 6 and t[lvl] == '=': inc lvl
      if lvl > 0 and lvl < t.len and t[lvl] == ' ':
        html.add "<h" & $lvl & ">" & inlineAdocToHtml(t[lvl + 1 .. ^1].strip()) & "</h" & $lvl & ">"
        inc i
        continue

    if t.startsWith("[source"):
      let comma = t.find(',')
      if comma > 0 and t.endsWith("]"):
        pendingLang = t[comma + 1 .. ^2].strip()
      inc i
      continue

    if t == "----":
      let lang = pendingLang
      pendingLang = ""
      inc i
      var blockLines: seq[string] = @[]
      while i < n and lines[i].strip() != "----":
        blockLines.add lines[i]
        inc i
      if i < n: inc i
      emitCodeBlockHtml(html, blockLines, lang, highlighter)
      continue

    if t == "|===":
      inc i
      var rows: seq[seq[string]] = @[]
      while i < n and lines[i].strip() != "|===":
        let lt = lines[i].strip()
        if lt.len > 0 and lt.startsWith("|"):
          var cells: seq[string] = @[]
          for c in lt[1 .. ^1].split('|'):
            cells.add c.strip()
          rows.add cells
        inc i
      if i < n: inc i
      if rows.len > 0:
        html.add "<table class=\"ct-bh-table\"><thead><tr>"
        for c in rows[0]: html.add "<th>" & inlineAdocToHtml(c) & "</th>"
        html.add "</tr></thead><tbody>"
        for rIdx in 1 ..< rows.len:
          html.add "<tr>"
          for c in rows[rIdx]: html.add "<td>" & inlineAdocToHtml(c) & "</td>"
          html.add "</tr>"
        html.add "</tbody></table>"
      continue

    var matchedAdmon = false
    for adm in AdocAdmonitions:
      if t.startsWith(adm):
        let tone = adocAdmonTone(adm)
        html.add "<blockquote class=\"ct-callout\" data-tone=\"" & tone & "\">" &
          "<div class=\"ct-callout-title\">" & adm[0 .. ^2] & "</div>" &
          "<p>" & inlineAdocToHtml(t[adm.len .. ^1].strip()) & "</p></blockquote>"
        inc i
        matchedAdmon = true
        break
    if matchedAdmon: continue

    if t == "'''":
      html.add "<hr />"
      inc i
      continue

    if t.len >= 2 and t[0] in {'*', '-'} and t[1] == ' ':
      html.add "<ul>"
      while i < n:
        let lt = lines[i].strip()
        if lt.len < 2 or lt[0] notin {'*', '-'} or lt[1] != ' ': break
        let item = lt[2 .. ^1].strip()
        if item.startsWith("[x] ") or item.startsWith("[*] "):
          html.add "<li class=\"ct-task\"><span class=\"ct-bh-badge\" data-tone=\"success\">DONE</span> " &
            inlineAdocToHtml(item[4 .. ^1]) & "</li>"
        elif item.startsWith("[ ] "):
          html.add "<li class=\"ct-task\"><span class=\"ct-bh-badge\" data-tone=\"neutral\">TODO</span> " &
            inlineAdocToHtml(item[4 .. ^1]) & "</li>"
        else:
          html.add "<li>" & inlineAdocToHtml(item) & "</li>"
        inc i
      html.add "</ul>"
      continue

    var pLines: seq[string] = @[t]
    inc i
    while i < n:
      let lt = lines[i].strip()
      if lt.len == 0 or lt.startsWith("=") or lt == "----" or lt == "|===" or
         lt.startsWith("[source") or lt == "'''" or
         (lt.len >= 2 and lt[0] in {'*', '-'} and lt[1] == ' '):
        break
      pLines.add lt
      inc i
    html.add "<p>" & inlineAdocToHtml(pLines.join(" ")) & "</p>"

  html.add "</article>"
  html

# ===========================================================================
# 3. RESTRUCTUREDTEXT (`.rst`)
# ===========================================================================

func isRstUnderline(s: string): char =
  let t = s.strip()
  if t.len < 3: return '\0'
  let ch = t[0]
  if ch notin {'=', '-', '~', '^', '"', '+', '#'}: return '\0'
  if t.allCharsInSet({ch}): ch else: '\0'

func rstHeadingLevel(ch: char): int =
  case ch
  of '=': 1
  of '-': 2
  of '~': 3
  of '^': 4
  else: 5

proc inlineRstToHtml(s: string): string =
  result = newStringOfCap(s.len + 32)
  var i = 0
  let n = s.len
  while i < n:
    let ch = s[i]
    # ``code``
    if ch == '`' and i + 1 < n and s[i + 1] == '`':
      let close = s.find("``", i + 2)
      if close > i + 2:
        result.add "<code>" & escapeHtml(s[i + 2 ..< close]) & "</code>"
        i = close + 2
        continue
    # `label <url>`_
    if ch == '`':
      let close = s.find("`_", i + 1)
      if close > i + 1:
        let inner = s[i + 1 ..< close]
        let lt = inner.rfind('<')
        let gt = inner.rfind('>')
        if lt > 0 and gt > lt:
          let lbl = inner[0 ..< lt].strip()
          let url = inner[lt + 1 ..< gt].strip()
          if isSafeUrl(url):
            result.add "<a href=\"" & escapeHtml(url) & "\">" & escapeHtml(lbl) & "</a>"
          else:
            result.add escapeHtml(lbl)
        else:
          result.add escapeHtml(inner)
        i = close + 2
        continue
    # **bold**
    if ch == '*' and i + 1 < n and s[i + 1] == '*':
      let close = s.find("**", i + 2)
      if close > i + 2:
        result.add "<strong>" & inlineRstToHtml(s[i + 2 ..< close]) & "</strong>"
        i = close + 2
        continue
    # *italic*
    if ch == '*' and i + 1 < n and s[i + 1] notin {' ', '\t', '*'}:
      let close = s.find('*', i + 1)
      if close > i + 1:
        result.add "<em>" & inlineRstToHtml(s[i + 1 ..< close]) & "</em>"
        i = close + 1
        continue
    result.add escapeHtml($ch)
    inc i

proc highlightRstLines*(text: string;
                        highlighter: CodeBlockHighlighter = nil): seq[RichSyntaxLine] =
  let lines = text.splitLines()
  result = newSeq[RichSyntaxLine](lines.len)

  var idx = 0
  while idx < lines.len:
    let rawLine = lines[idx]
    var sl = RichSyntaxLine()
    let t = rawLine.strip()
    let lead = rawLine.len - rawLine.strip(trailing = false).len

    # Directive `.. code-block:: lang` or `.. note::`
    if t.startsWith(".. ") and "::" in t:
      sl.addSpan(rskDirective, rawLine)
      result[idx] = sl
      let low = t.toLowerAscii()
      if low.startsWith(".. code-block::") or low.startsWith(".. sourcecode::"):
        let parts = t.split("::")
        let codeLang = if parts.len >= 2: parts[1].strip() else: ""
        let codeIndent = lead + 2
        let bodyStart = idx + 1
        var j = bodyStart
        var bodyLines: seq[string] = @[]
        while j < lines.len:
          let bt = lines[j].strip()
          let bLead = lines[j].len - lines[j].strip(trailing = false).len
          if bt.len == 0 or bLead >= codeIndent:
            bodyLines.add lines[j]
            inc j
          else:
            break
        if bodyLines.len > 0:
          let blockSpans = highlightCodeBlock(bodyLines, codeLang, highlighter)
          for k in 0 ..< bodyLines.len:
            var bsl = RichSyntaxLine(inCodeBlock: true, codeLang: codeLang)
            if k < blockSpans.len:
              for cs in blockSpans[k]:
                bsl.addSpan(codeKindToRichSpan(cs.kind), cs.text)
            result[bodyStart + k] = bsl
        idx = j
        continue
      inc idx
      continue

    # Heading title whose next line is === / --- / ~~~
    if t.len > 0 and idx + 1 < lines.len:
      let ul = isRstUnderline(lines[idx + 1])
      if ul != '\0' and lines[idx + 1].strip().len >= t.len:
        let hk = case rstHeadingLevel(ul)
          of 1: rskHeading1
          of 2: rskHeading2
          of 3: rskHeading3
          else: rskHeading4
        sl.addSpan(hk, rawLine)
        result[idx] = sl
        inc idx
        continue

    if isRstUnderline(rawLine) != '\0':
      sl.addSpan(rskHeadingMarker, rawLine)
      result[idx] = sl
      inc idx
      continue

    if t.len >= 2 and t[0] in {'-', '*'} and t[1] == ' ':
      sl.addSpan(rskListBullet, rawLine[0 ..< lead + 2])
      highlightInlineMd(t[2 .. ^1], sl)
      result[idx] = sl
      inc idx
      continue

    highlightInlineMd(rawLine, sl)
    result[idx] = sl
    inc idx

proc rstToBlessedHtml*(text: string;
                       highlighter: CodeBlockHighlighter = nil): string =
  let lines = text.splitLines()
  var html = newStringOfCap(text.len * 2)
  html.add "<article class=\"ct-doc ct-doc-rst\">"
  var i = 0
  let n = lines.len

  while i < n:
    let raw = lines[i]
    let t = raw.strip()
    if t.len == 0:
      inc i
      continue

    # Overline + Title + Underline
    if isRstUnderline(raw) != '\0' and i + 2 < n and
       isRstUnderline(lines[i + 2]) == isRstUnderline(raw):
      let lvl = rstHeadingLevel(isRstUnderline(raw))
      html.add "<h" & $lvl & ">" & inlineRstToHtml(lines[i + 1].strip()) & "</h" & $lvl & ">"
      i += 3
      continue

    # Title + Underline
    if i + 1 < n and isRstUnderline(lines[i + 1]) != '\0' and
       lines[i + 1].strip().len >= t.len and not t.startsWith(".. "):
      let lvl = rstHeadingLevel(isRstUnderline(lines[i + 1]))
      html.add "<h" & $lvl & ">" & inlineRstToHtml(t) & "</h" & $lvl & ">"
      i += 2
      continue

    # Horizontal transition `----`
    if isRstUnderline(raw) != '\0' and t.len >= 4:
      html.add "<hr />"
      inc i
      continue

    # Directives `.. code-block:: lang`, `.. note::`, `.. warning::`, `.. tip::`
    if t.startsWith(".. ") and "::" in t:
      let colonPos = t.find("::")
      let dirName = t[3 ..< colonPos].strip().toLowerAscii()
      let dirArg = t[colonPos + 2 .. ^1].strip()
      inc i
      # Skip blank line after directive
      while i < n and lines[i].strip().len == 0: inc i
      var blockLines: seq[string] = @[]
      var minIndent = 999
      while i < n:
        if lines[i].strip().len == 0:
          if i + 1 < n and (lines[i + 1].len - lines[i + 1].strip(trailing = false).len) > 0:
            blockLines.add ""
            inc i
            continue
          else:
            break
        let ind = lines[i].len - lines[i].strip(trailing = false).len
        if ind == 0: break
        if ind < minIndent: minIndent = ind
        blockLines.add lines[i]
        inc i
      if minIndent == 999: minIndent = 0
      if dirName in ["code-block", "sourcecode", "code"]:
        var strippedLines = newSeqOfCap[string](blockLines.len)
        for bl in blockLines:
          strippedLines.add(if bl.len >= minIndent: bl[minIndent .. ^1] else: bl)
        emitCodeBlockHtml(html, strippedLines, dirArg, highlighter)
      elif dirName in ["note", "tip", "warning", "important", "caution", "attention"]:
        let tone =
          case dirName
          of "tip": "success"
          of "warning", "caution", "attention": "warning"
          of "important": "accent"
          else: "info"
        var bodyParts: seq[string] = @[]
        if dirArg.len > 0: bodyParts.add dirArg
        for bl in blockLines:
          if bl.strip().len > 0: bodyParts.add bl.strip()
        html.add "<blockquote class=\"ct-callout\" data-tone=\"" & tone & "\">" &
          "<div class=\"ct-callout-title\">" & dirName.toUpperAscii() & "</div>" &
          "<p>" & inlineRstToHtml(bodyParts.join(" ")) & "</p></blockquote>"
      continue

    # Simple RST table (`=== ===` header/footer)
    if t.startsWith("==") and "  " in t and t.allCharsInSet({'=', ' '}):
      var rows: seq[seq[string]] = @[]
      var hasHeader = false
      inc i
      while i < n:
        let lt = lines[i].strip()
        if lt.len == 0: break
        if lt.allCharsInSet({'=', ' '}):
          if rows.len == 1 and not hasHeader:
            hasHeader = true
            inc i
            continue
          else:
            inc i
            break
        # Split on 2+ spaces
        var cells: seq[string] = @[]
        var cur = ""
        var spaces = 0
        for ch in lt:
          if ch == ' ':
            inc spaces
            if spaces == 2 and cur.len > 0:
              cells.add cur.strip()
              cur.setLen(0)
            elif spaces == 1:
              cur.add ' '
          else:
            spaces = 0
            cur.add ch
        if cur.strip().len > 0: cells.add cur.strip()
        if cells.len > 0: rows.add cells
        inc i
      if rows.len > 0:
        html.add "<table class=\"ct-bh-table\">"
        var bodyStart = 0
        if hasHeader:
          html.add "<thead><tr>"
          for c in rows[0]: html.add "<th>" & inlineRstToHtml(c) & "</th>"
          html.add "</tr></thead>"
          bodyStart = 1
        html.add "<tbody>"
        for rIdx in bodyStart ..< rows.len:
          html.add "<tr>"
          for c in rows[rIdx]: html.add "<td>" & inlineRstToHtml(c) & "</td>"
          html.add "</tr>"
        html.add "</tbody></table>"
      continue

    # Bullet list
    if t.len >= 2 and t[0] in {'-', '*'} and t[1] == ' ':
      html.add "<ul>"
      while i < n:
        let lt = lines[i].strip()
        if lt.len < 2 or lt[0] notin {'-', '*'} or lt[1] != ' ': break
        html.add "<li>" & inlineRstToHtml(lt[2 .. ^1].strip()) & "</li>"
        inc i
      html.add "</ul>"
      continue

    # Paragraph
    var pLines: seq[string] = @[t]
    inc i
    while i < n:
      let lt = lines[i].strip()
      if lt.len == 0 or lt.startsWith(".. ") or isRstUnderline(lines[i]) != '\0' or
         (lt.len >= 2 and lt[0] in {'-', '*'} and lt[1] == ' '):
        break
      if i + 1 < n and isRstUnderline(lines[i + 1]) != '\0':
        break
      pLines.add lt
      inc i
    html.add "<p>" & inlineRstToHtml(pLines.join(" ")) & "</p>"

  html.add "</article>"
  html

# ===========================================================================
# 4. BLESSED HTML SOURCE HIGHLIGHTER
# ===========================================================================

proc highlightHtmlLines*(text: string): seq[RichSyntaxLine] =
  let lines = text.splitLines()
  result = newSeq[RichSyntaxLine](lines.len)
  for idx, rawLine in lines:
    var sl = RichSyntaxLine()
    var i = 0
    let n = rawLine.len
    while i < n:
      if rawLine[i] == '<':
        let gt = rawLine.find('>', i + 1)
        if gt > i:
          sl.addSpan(rskCodeKw, rawLine[i .. gt])
          i = gt + 1
          continue
      sl.addSpan(rskPlain, $rawLine[i])
      inc i
    result[idx] = sl

# ===========================================================================
# 5. UNIFIED LAYER 1 DISPATCHER
# ===========================================================================

proc highlightDocLines*(fmt: RichDocFormat; text: string;
                        highlighter: CodeBlockHighlighter = nil): seq[RichSyntaxLine] =
  case fmt
  of dfMarkdown: highlightMarkdownLines(text, highlighter)
  of dfOrg: highlightOrgLines(text, highlighter)
  of dfAsciiDoc: highlightAsciiDocLines(text, highlighter)
  of dfRst: highlightRstLines(text, highlighter)
  of dfHtml: highlightHtmlLines(text)

proc docToBlessedHtml*(fmt: RichDocFormat; text: string;
                       highlighter: CodeBlockHighlighter = nil): string =
  case fmt
  of dfMarkdown: markdownToBlessedHtml(text, highlighter)
  of dfOrg: orgToBlessedHtml(text, highlighter)
  of dfAsciiDoc: asciiDocToBlessedHtml(text, highlighter)
  of dfRst: rstToBlessedHtml(text, highlighter)
  of dfHtml: sanitizeRichHtml(text)
