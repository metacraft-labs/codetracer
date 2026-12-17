## injection_scanner.nim — Declarative nested-language injection scanner.
##
## Discovers embedded language regions across:
##   - Markdown fenced code blocks (```lang / ~~~lang)
##   - Org-mode source blocks (#+begin_src lang ... #+end_src)
##   - AsciiDoc source blocks ([source,lang]\n---- ... ----)
##   - reStructuredText code blocks (.. code-block:: lang)
##   - HTML <script> and <style> blocks
##   - Nim doc-comments (## line runs and ##[ ... ]## block doc-comments)
##     injecting Markdown at depth 1 and recursively scanning fenced code
##     blocks inside them at depth >= 2, producing exact host-document
##     disjoint `subRanges` for `ts_parser_set_included_ranges`!
##
## Pure Nim (zero C FFI, zero I/O, compiles under C, JS, and WASM).

import std/strutils
import ../editor/rope

type
  InjectionKind* = enum
    ikMarkdownFence
    ikOrgSrcBlock
    ikAsciiDocSource
    ikRstCodeBlock
    ikNimDocComment
    ikHtmlScript
    ikHtmlStyle
    ikTreeSitterQuery

  ByteSubRange* = object
    ## Half-open byte range `[startByte, endByte)` in the HOST document.
    startByte*: int
    endByte*: int

  InjectionRegion* = object
    languageId*: string
    startByte*: int       ## Overall half-open start in HOST document
    endByte*: int         ## Overall half-open end in HOST document
    depth*: int           ## 1 = direct child of host, 2+ = nested injection
    kind*: InjectionKind
    closed*: bool         ## False if delimiter was unclosed (isolated to EOF)
    subRanges*: seq[ByteSubRange]
      ## Exact host-document byte ranges to pass to `ts_parser_set_included_ranges`.
      ## For contiguous blocks this is `@[ByteSubRange(startByte, endByte)]`.
      ## For line-prefixed blocks (such as fenced code inside Nim `##` doc
      ## comments) each line's content excluding the `## ` prefix is a separate
      ## ordered disjoint range, so tree-sitter parses the inner language
      ## directly from the host `Rope` with exact host coordinates!

func normalizeLanguageId*(raw: string): string =
  ## Canonicalize fence/block language identifiers across Markdown, Org,
  ## AsciiDoc, reST, HTML, and tree-sitter `injections.scm`.
  var s = raw.strip().toLowerAscii()
  if s.len == 0:
    return ""
  # Strip optional leading `{.` or `.` (e.g. ```{.nim} or ```.nim)
  if s.startsWith("{."):
    s = s[2 .. ^1]
  elif s.startsWith("."):
    s = s[1 .. ^1]
  # Keep only the first token before whitespace, comma, brace, or colon
  var stop = s.len
  for i, ch in s:
    if ch in {' ', '\t', ',', '}', '{', ';', '('}:
      stop = i
      break
  s = s[0 ..< stop]
  case s
  of "nim", "nimrod", "nims", "nimble": "nim"
  of "ak", "aiken": "aiken"
  of "cairo": "cairo"
  of "cdc", "cadence": "cadence"
  of "circom": "circom"
  of "leo": "leo"
  of "masm": "masm"
  of "move", "move_on_aptos", "move-on-aptos": "move"
  of "sw", "sway": "sway"
  of "tolk": "tolk"
  of "toml": "toml"
  of "py", "python", "python3": "python"
  of "rs", "rust": "rust"
  of "nr", "noir": "noir"
  of "c": "c"
  of "cpp", "c++", "cc", "cxx", "hpp": "cpp"
  of "go", "golang": "go"
  of "js", "javascript", "mjs", "cjs", "jsx": "javascript"
  of "ts", "typescript", "tsx", "mts", "cts": "typescript"
  of "java": "java"
  of "rb", "ruby": "ruby"
  of "sh", "bash", "zsh", "shell": "shell"
  of "json", "jsonc": "json"
  of "yml", "yaml": "yaml"
  of "md", "markdown": "markdown"
  of "org": "org"
  of "adoc", "asciidoc": "asciidoc"
  of "rst", "rest", "restructuredtext": "rst"
  of "html", "htm": "html"
  of "css": "css"
  of "ini", "cfg": "ini"
  of "asm", "s", "assembly": "assembly"
  else: s

func languageIdForPath*(path: string): string =
  ## Map a file path to its canonical `languageId` (empty when unknown).
  var base = path
  for i in countdown(base.high, 0):
    if base[i] == '/' or base[i] == '\\':
      base = base[i + 1 .. ^1]
      break
  let lowBase = base.toLowerAscii()
  if lowBase in ["cargo.lock", "poetry.lock", "uv.lock", "pdm.lock", "pipfile"]:
    return "toml"
  if lowBase in ["flake.lock", "composer.lock", "pipfile.lock"]:
    return "json"
  let dot = lowBase.rfind('.')
  if dot < 0 or dot == lowBase.high:
    return ""
  normalizeLanguageId(lowBase[dot + 1 .. ^1])

type
  LineSlice = object
    startByte: int        ## inclusive byte offset in `text`
    endByte: int          ## exclusive byte offset (excluding '\n')
    nextLineByte: int     ## byte offset after '\n' (or text.len)

proc splitLineSlices(text: string): seq[LineSlice] =
  result = @[]
  var start = 0
  for i in 0 ..< text.len:
    if text[i] == '\n':
      let lineEnd = if i > start and text[i - 1] == '\r': i - 1 else: i
      result.add LineSlice(startByte: start, endByte: lineEnd, nextLineByte: i + 1)
      start = i + 1
  if start <= text.len:
    let lineEnd = if text.len > start and text[^1] == '\r': text.len - 1 else: text.len
    result.add LineSlice(startByte: start, endByte: lineEnd, nextLineByte: text.len)

func countLeadingSpaces(text: string; a, b: int): int =
  var i = a
  while i < b and text[i] == ' ':
    inc i
    inc result

func stripBlockquotePrefix(text: string; a, b: int;
                           maxDepth = high(int)): tuple[depth: int, pos: int] =
  ## Strip up to `maxDepth` CommonMark blockquote markers (`0..3` leading spaces
  ## followed by `>` and an optional single space).
  var p = a
  var d = 0
  while d < maxDepth and p < b:
    let sp = countLeadingSpaces(text, p, b)
    if sp <= 3 and p + sp < b and text[p + sp] == '>':
      inc d
      p = p + sp + 1
      if p < b and text[p] == ' ':
        inc p
    else:
      break
  (d, p)

func isThematicBreakSlice(text: string; a, b: int): bool =
  var marker = '\0'
  var count = 0
  for i in a ..< b:
    let ch = text[i]
    if ch in {' ', '\t'}:
      continue
    if marker == '\0':
      if ch notin {'-', '*', '_'}:
        return false
      marker = ch
    elif ch != marker:
      return false
    inc count
  count >= 3

func parseListItemMarker(text: string; a, b, maxMarkerIndent: int):
    tuple[isList: bool, markerIndent: int, contentIndent: int] =
  ## Detect a CommonMark unordered (`-`, `*`, `+`) or ordered (`1.`, `1)`) list
  ## item marker starting at `a ..< b` with leading indent `<= maxMarkerIndent`.
  let lead = countLeadingSpaces(text, a, b)
  if lead > maxMarkerIndent:
    return (false, 0, 0)
  let p = a + lead
  if p >= b:
    return (false, 0, 0)

  var afterMarker = -1
  if text[p] in {'-', '*', '+'} and
     (p + 1 == b or text[p + 1] in {' ', '\t'}):
    if isThematicBreakSlice(text, p, b):
      return (false, 0, 0)
    afterMarker = p + 1
  elif text[p] in {'0'..'9'}:
    var d = p
    while d < b and d - p < 9 and text[d] in {'0'..'9'}:
      inc d
    if d > p and d < b and text[d] in {'.', ')'} and
       (d + 1 == b or text[d + 1] in {' ', '\t'}):
      afterMarker = d + 1

  if afterMarker < 0:
    return (false, 0, 0)

  var ws = 0
  var q = afterMarker
  while q < b and text[q] in {' ', '\t'}:
    ws += (if text[q] == '\t': 4 else: 1)
    inc q
  let effWs =
    if q == b or ws == 0 or ws > 4: 1
    else: ws
  let contentIndent = (afterMarker - a) + effWs
  (true, lead, contentIndent)

proc scanMarkdownFences(text: string; baseByteOffset, depth: int;
                        outRegions: var seq[InjectionRegion];
                        lineMap: seq[ByteSubRange] = @[]) =
  ## Scan Markdown fenced code blocks (```lang / ~~~lang), including:
  ##   - Top-level CommonMark fences (`lead <= 3` spaces)
  ##   - Blockquote-prefixed fenced blocks (`> ```lang`, `> > ```lang`),
  ##     emitting per-line `ByteSubRange`s excluding the `> ` prefix
  ##   - List-item indented fenced blocks (`- item\n\n    ```lang`, `1. ...`),
  ##     emitting per-line `ByteSubRange`s stripping up to the opening fence's
  ##     indentation prefix per CommonMark §4.5
  ## When `lineMap` is non-empty (recursive scan inside a Nim `##` doc-comment
  ## or multi-range nested Markdown fence), `lineMap[i]` gives the exact
  ## host-document byte range of line `i`'s stripped content (including its
  ## trailing newline if present), so the emitted `InjectionRegion` has exact
  ## host `subRanges`!
  let lines = splitLineSlices(text)
  var listStack: seq[int] = @[]
  var listQuoteDepth = 0
  var sawBlankLine = false

  var i = 0
  while i < lines.len:
    let ln = lines[i]
    let (quoteDepth, qPos) = stripBlockquotePrefix(text, ln.startByte, ln.endByte)
    if quoteDepth != listQuoteDepth:
      listStack.setLen(0)
      listQuoteDepth = quoteDepth
      sawBlankLine = false

    let lead = countLeadingSpaces(text, qPos, ln.endByte)
    let isBlank = qPos + lead >= ln.endByte
    if isBlank:
      sawBlankLine = true
      inc i
      continue

    let maxFenceIndent =
      if listStack.len > 0: listStack[^1] + 3
      else: 3

    # Check for opening fence (` ``` ` or `~~~`)
    if lead <= maxFenceIndent and qPos + lead < ln.endByte:
      let ch = text[qPos + lead]
      if ch == '`' or ch == '~':
        var fenceLen = 0
        var p = qPos + lead
        while p < ln.endByte and text[p] == ch:
          inc fenceLen
          inc p
        if fenceLen >= 3:
          let info = text[p ..< ln.endByte].strip()
          # Backtick fences cannot have backticks in info string (CommonMark)
          if not (ch == '`' and '`' in info):
            let lang = normalizeLanguageId(info)
            let fenceIndent = lead
            let maxCloseIndent = max(3, maxFenceIndent)
            let bodyLineStart = i + 1
            var closeIdx = -1
            var bodyLineEnd = lines.len
            var bodyDeltas: seq[int] = @[]

            var j = bodyLineStart
            while j < lines.len:
              let cln = lines[j]
              var cContentStart = cln.startByte
              if quoteDepth > 0:
                let (cqd, cqPos) =
                  stripBlockquotePrefix(text, cln.startByte, cln.endByte, quoteDepth)
                if cqd < quoteDepth:
                  # Blockquote container terminated before closing fence
                  bodyLineEnd = j
                  break
                cContentStart = cqPos

              let cLead = countLeadingSpaces(text, cContentStart, cln.endByte)
              if cLead <= maxCloseIndent and cContentStart + cLead < cln.endByte and
                 text[cContentStart + cLead] == ch:
                var cLen = 0
                var cp = cContentStart + cLead
                while cp < cln.endByte and text[cp] == ch:
                  inc cLen
                  inc cp
                var onlySpace = true
                while cp < cln.endByte:
                  if text[cp] notin {' ', '\t'}:
                    onlySpace = false
                    break
                  inc cp
                if cLen >= fenceLen and onlySpace:
                  closeIdx = j
                  bodyLineEnd = j
                  break

              let stripIndent = min(cLead, fenceIndent)
              bodyDeltas.add((cContentStart - cln.startByte) + stripIndent)
              inc j

            if lang.len > 0 and bodyLineStart < bodyLineEnd:
              let needsPerLineRanges =
                lineMap.len > 0 or quoteDepth > 0 or fenceIndent > 0
              if needsPerLineRanges:
                var subs: seq[ByteSubRange] = @[]
                for offsetIdx, delta in bodyDeltas:
                  let k = bodyLineStart + offsetIdx
                  if k >= bodyLineEnd:
                    break
                  if lineMap.len > 0:
                    if k < lineMap.len:
                      let hs = min(lineMap[k].startByte + delta, lineMap[k].endByte)
                      let he = lineMap[k].endByte
                      if he > hs:
                        subs.add ByteSubRange(startByte: hs, endByte: he)
                  else:
                    let kln = lines[k]
                    let hs = min(baseByteOffset + kln.startByte + delta,
                                 baseByteOffset + kln.nextLineByte)
                    let he = baseByteOffset + kln.nextLineByte
                    if he > hs:
                      subs.add ByteSubRange(startByte: hs, endByte: he)
                if subs.len > 0:
                  outRegions.add InjectionRegion(
                    languageId: lang,
                    startByte: subs[0].startByte,
                    endByte: subs[^1].endByte,
                    depth: depth,
                    kind: ikMarkdownFence,
                    closed: closeIdx >= 0,
                    subRanges: subs)
              else:
                let bStart = baseByteOffset + lines[bodyLineStart].startByte
                let bEnd =
                  if closeIdx >= 0: baseByteOffset + lines[closeIdx].startByte
                  elif bodyLineEnd < lines.len: baseByteOffset + lines[bodyLineEnd].startByte
                  else: baseByteOffset + text.len
                if bEnd > bStart:
                  outRegions.add InjectionRegion(
                    languageId: lang,
                    startByte: bStart,
                    endByte: bEnd,
                    depth: depth,
                    kind: ikMarkdownFence,
                    closed: closeIdx >= 0,
                    subRanges: @[ByteSubRange(startByte: bStart, endByte: bEnd)])

            sawBlankLine = false
            i = if closeIdx >= 0: closeIdx + 1 else: bodyLineEnd
            continue

    # Update active list-item indentation stack for subsequent list-indented fences
    let maxMarkerIndent =
      if listStack.len > 0: listStack[^1] + 3
      else: 3
    let lm = parseListItemMarker(text, qPos, ln.endByte, maxMarkerIndent)
    if lm.isList:
      while listStack.len > 0 and lm.markerIndent < listStack[^1]:
        listStack.setLen(listStack.len - 1)
      listStack.add lm.contentIndent
    elif listStack.len > 0:
      let firstCh = text[qPos + lead]
      if sawBlankLine or firstCh == '#' or isThematicBreakSlice(text, qPos + lead, ln.endByte):
        while listStack.len > 0 and lead < listStack[^1]:
          listStack.setLen(listStack.len - 1)

    sawBlankLine = false
    inc i

proc scanOrgBlocks(text: string; baseByteOffset, depth: int;
                   outRegions: var seq[InjectionRegion]) =
  let lines = splitLineSlices(text)
  var i = 0
  while i < lines.len:
    let trimmed = text[lines[i].startByte ..< lines[i].endByte].strip()
    let low = trimmed.toLowerAscii()
    if low.startsWith("#+begin_src"):
      let rest = trimmed[11 .. ^1].strip()
      let lang = normalizeLanguageId(rest)
      let bodyLineStart = i + 1
      var closeIdx = -1
      var j = bodyLineStart
      while j < lines.len:
        let ct = text[lines[j].startByte ..< lines[j].endByte].strip().toLowerAscii()
        if ct == "#+end_src" or ct.startsWith("#+end_src "):
          closeIdx = j
          break
        inc j
      if lang.len > 0 and bodyLineStart < (if closeIdx >= 0: closeIdx else: lines.len):
        let bStart = baseByteOffset + lines[bodyLineStart].startByte
        let bEnd = if closeIdx >= 0: baseByteOffset + lines[closeIdx].startByte
                   else: baseByteOffset + text.len
        if bEnd > bStart:
          outRegions.add InjectionRegion(
            languageId: lang,
            startByte: bStart,
            endByte: bEnd,
            depth: depth,
            kind: ikOrgSrcBlock,
            closed: closeIdx >= 0,
            subRanges: @[ByteSubRange(startByte: bStart, endByte: bEnd)])
      i = if closeIdx >= 0: closeIdx + 1 else: lines.len
      continue
    inc i

proc isAsciiDocDelimiter(s: string): bool =
  if s.len < 4: return false
  for ch in s:
    if ch != '-': return false
  true

proc scanAsciiDocBlocks(text: string; baseByteOffset, depth: int;
                        outRegions: var seq[InjectionRegion]) =
  let lines = splitLineSlices(text)
  var i = 0
  while i < lines.len:
    let trimmed = text[lines[i].startByte ..< lines[i].endByte].strip()
    let low = trimmed.toLowerAscii()
    if low.startsWith("[source") and low.endsWith("]"):
      var lang = ""
      let comma = trimmed.find(',')
      if comma >= 0:
        lang = normalizeLanguageId(trimmed[comma + 1 ..< trimmed.len - 1])
      if i + 1 < lines.len:
        let delimLine = text[lines[i + 1].startByte ..< lines[i + 1].endByte].strip()
        if isAsciiDocDelimiter(delimLine):
          let bodyLineStart = i + 2
          var closeIdx = -1
          var j = bodyLineStart
          while j < lines.len:
            let ct = text[lines[j].startByte ..< lines[j].endByte].strip()
            if ct == delimLine:
              closeIdx = j
              break
            inc j
          if lang.len > 0 and bodyLineStart < (if closeIdx >= 0: closeIdx else: lines.len):
            let bStart = baseByteOffset + lines[bodyLineStart].startByte
            let bEnd = if closeIdx >= 0: baseByteOffset + lines[closeIdx].startByte
                       else: baseByteOffset + text.len
            if bEnd > bStart:
              outRegions.add InjectionRegion(
                languageId: lang,
                startByte: bStart,
                endByte: bEnd,
                depth: depth,
                kind: ikAsciiDocSource,
                closed: closeIdx >= 0,
                subRanges: @[ByteSubRange(startByte: bStart, endByte: bEnd)])
          i = if closeIdx >= 0: closeIdx + 1 else: lines.len
          continue
    inc i

proc scanRstBlocks(text: string; baseByteOffset, depth: int;
                   outRegions: var seq[InjectionRegion]) =
  let lines = splitLineSlices(text)
  var i = 0
  while i < lines.len:
    let ln = lines[i]
    let lead = countLeadingSpaces(text, ln.startByte, ln.endByte)
    let trimmed = text[ln.startByte + lead ..< ln.endByte]
    let low = trimmed.toLowerAscii()
    var lang = ""
    if low.startsWith(".. code-block::"):
      lang = normalizeLanguageId(trimmed[15 .. ^1])
    elif low.startsWith(".. sourcecode::"):
      lang = normalizeLanguageId(trimmed[15 .. ^1])
    if lang.len > 0:
      var j = i + 1
      # Skip directive options (:linenos:) and blank lines
      while j < lines.len:
        let t = text[lines[j].startByte ..< lines[j].endByte].strip()
        if t.len == 0 or t.startsWith(":"):
          inc j
        else:
          break
      if j < lines.len:
        let bodyIndent = countLeadingSpaces(text, lines[j].startByte, lines[j].endByte)
        if bodyIndent > lead:
          let bodyStartLine = j
          var bodyEndLine = j
          while j < lines.len:
            let t = text[lines[j].startByte ..< lines[j].endByte].strip()
            if t.len == 0:
              inc j
            else:
              let ind = countLeadingSpaces(text, lines[j].startByte, lines[j].endByte)
              if ind >= bodyIndent:
                bodyEndLine = j + 1
                inc j
              else:
                break
          let bStart = baseByteOffset + lines[bodyStartLine].startByte
          let bEnd = baseByteOffset + lines[bodyEndLine - 1].nextLineByte
          if bEnd > bStart:
            outRegions.add InjectionRegion(
              languageId: lang,
              startByte: bStart,
              endByte: bEnd,
              depth: depth,
              kind: ikRstCodeBlock,
              closed: true,
              subRanges: @[ByteSubRange(startByte: bStart, endByte: bEnd)])
          i = j
          continue
    inc i

proc scanHtmlBlocks(text: string; baseByteOffset, depth: int;
                    outRegions: var seq[InjectionRegion]) =
  let low = text.toLowerAscii()
  var pos = 0
  while pos < low.len:
    let commentIdx = low.find("<!--", pos)
    let scriptIdx = low.find("<script", pos)
    let styleIdx = low.find("<style", pos)
    # Skip HTML comments before considering <script>/<style> so commented tags never inject
    if commentIdx >= 0 and
       (scriptIdx < 0 or commentIdx < scriptIdx) and
       (styleIdx < 0 or commentIdx < styleIdx):
      let closeCmt = low.find("-->", commentIdx + 4)
      pos = if closeCmt >= 0: closeCmt + 3 else: low.len
      continue
    var tagIdx = -1
    var isScript = false
    if scriptIdx >= 0 and (styleIdx < 0 or scriptIdx < styleIdx):
      tagIdx = scriptIdx
      isScript = true
    elif styleIdx >= 0:
      tagIdx = styleIdx
      isScript = false
    else:
      break

    let gt = low.find('>', tagIdx)
    if gt < 0:
      break
    let openTag = low[tagIdx .. gt]
    let closeNeedle = if isScript: "</script>" else: "</style>"
    let closeIdx = low.find(closeNeedle, gt + 1)
    let bodyStart = gt + 1
    let bodyEnd = if closeIdx >= 0: closeIdx else: text.len
    if bodyEnd > bodyStart:
      let lang =
        if isScript:
          if "typescript" in openTag or "lang=\"ts\"" in openTag: "typescript"
          elif "application/json" in openTag or "importmap" in openTag: "json"
          else: "javascript"
        else:
          "css"
      outRegions.add InjectionRegion(
        languageId: lang,
        startByte: baseByteOffset + bodyStart,
        endByte: baseByteOffset + bodyEnd,
        depth: depth,
        kind: if isScript: ikHtmlScript else: ikHtmlStyle,
        closed: closeIdx >= 0,
        subRanges: @[ByteSubRange(
          startByte: baseByteOffset + bodyStart,
          endByte: baseByteOffset + bodyEnd)])
    pos = if closeIdx >= 0: closeIdx + closeNeedle.len else: text.len

proc scanNimDocComments(text: string; baseByteOffset, depth, maxDepth: int;
                        outRegions: var seq[InjectionRegion]) =
  ## Scan Nim `##` line doc-comment runs and `##[ ... ]##` block doc-comments.
  ## Emits a `markdown` injection at `depth` AND (if `depth < maxDepth`)
  ## recursively scans fenced code blocks inside the Markdown at `depth + 1`!
  let lines = splitLineSlices(text)
  var i = 0
  while i < lines.len:
    let ln = lines[i]
    var p = ln.startByte
    while p < ln.endByte and text[p] in {' ', '\t'}:
      inc p

    # Block doc-comment: ##[ ... ]##
    if p + 2 < ln.endByte and text[p] == '#' and text[p + 1] == '#' and text[p + 2] == '[':
      let bodyStart = p + 3
      var closePos = text.find("]##", bodyStart)
      let bodyEnd = if closePos >= 0: closePos else: text.len
      if bodyEnd > bodyStart:
        outRegions.add InjectionRegion(
          languageId: "markdown",
          startByte: baseByteOffset + bodyStart,
          endByte: baseByteOffset + bodyEnd,
          depth: depth,
          kind: ikNimDocComment,
          closed: closePos >= 0,
          subRanges: @[ByteSubRange(
            startByte: baseByteOffset + bodyStart,
            endByte: baseByteOffset + bodyEnd)])
        if depth < maxDepth:
          scanMarkdownFences(text[bodyStart ..< bodyEnd],
                             baseByteOffset + bodyStart, depth + 1, outRegions)
      if closePos < 0:
        break
      # Advance line index past closePos + 3
      let afterClose = closePos + 3
      while i < lines.len and lines[i].nextLineByte <= afterClose:
        inc i
      continue

    # Line doc-comment run: contiguous lines starting with optional indent + `##`
    if p + 1 < ln.endByte and text[p] == '#' and text[p + 1] == '#' and
       (p + 2 == ln.endByte or text[p + 2] != '['):
      var stripped = ""
      var lineMap: seq[ByteSubRange] = @[]
      var subs: seq[ByteSubRange] = @[]
      var j = i
      while j < lines.len:
        let jln = lines[j]
        var jp = jln.startByte
        while jp < jln.endByte and text[jp] in {' ', '\t'}:
          inc jp
        if jp + 1 < jln.endByte and text[jp] == '#' and text[jp + 1] == '#' and
           (jp + 2 == jln.endByte or text[jp + 2] != '['):
          var contentStart = jp + 2
          if contentStart < jln.endByte and text[contentStart] == ' ':
            inc contentStart
          let hostStart = baseByteOffset + contentStart
          let hostEnd = baseByteOffset + jln.nextLineByte
          stripped.add text[contentStart ..< jln.endByte]
          if jln.nextLineByte > jln.endByte:
            stripped.add '\n'
          lineMap.add ByteSubRange(startByte: hostStart, endByte: hostEnd)
          if hostEnd > hostStart:
            subs.add ByteSubRange(startByte: hostStart, endByte: hostEnd)
          inc j
        else:
          break
      if subs.len > 0:
        outRegions.add InjectionRegion(
          languageId: "markdown",
          startByte: subs[0].startByte,
          endByte: subs[^1].endByte,
          depth: depth,
          kind: ikNimDocComment,
          closed: true,
          subRanges: subs)
        if depth < maxDepth:
          scanMarkdownFences(stripped, baseByteOffset, depth + 1, outRegions,
                             lineMap)
      i = j
      continue

    inc i

proc scanInjections*(text: string; hostLanguage: string;
                     baseByteOffset = 0; depth = 0;
                     maxDepth = 4): seq[InjectionRegion]

proc scanNestedChildren(text: string; baseByteOffset, maxDepth: int;
                        regions: var seq[InjectionRegion];
                        startIdx, stopIdx: int) =
  for idx in startIdx ..< stopIdx:
    let reg = regions[idx]
    if reg.depth >= maxDepth or reg.kind == ikNimDocComment:
      continue # ikNimDocComment already recursively scanned with lineMap
    if reg.subRanges.len == 1:
      let relStart = reg.subRanges[0].startByte - baseByteOffset
      let relEnd = reg.subRanges[0].endByte - baseByteOffset
      if relStart >= 0 and relEnd <= text.len and relEnd > relStart:
        let nested = scanInjections(text[relStart ..< relEnd], reg.languageId,
                                    reg.subRanges[0].startByte, reg.depth,
                                    maxDepth)
        for n in nested:
          regions.add n
    elif reg.subRanges.len > 1 and reg.languageId == "markdown":
      var stripped = ""
      var nestedLineMap: seq[ByteSubRange] = @[]
      for sub in reg.subRanges:
        let rs = sub.startByte - baseByteOffset
        let re = sub.endByte - baseByteOffset
        if rs >= 0 and re <= text.len and re > rs:
          let seg = text[rs ..< re]
          var pos = 0
          while pos < seg.len:
            let nl = seg.find('\n', pos)
            let segEnd = if nl < 0: seg.len else: nl + 1
            let cleanEnd =
              if nl >= 0 and nl > pos and seg[nl - 1] == '\r': nl - 1
              elif nl < 0 and seg.len > pos and seg[^1] == '\r': seg.len - 1
              elif nl >= 0: nl
              else: seg.len
            stripped.add seg[pos ..< cleanEnd]
            if nl >= 0:
              stripped.add '\n'
            nestedLineMap.add ByteSubRange(
              startByte: sub.startByte + pos,
              endByte: sub.startByte + segEnd)
            pos = segEnd
      if stripped.len > 0:
        let before = regions.len
        scanMarkdownFences(stripped, baseByteOffset, reg.depth + 1,
                           regions, nestedLineMap)
        if regions.len > before and reg.depth + 1 < maxDepth:
          scanNestedChildren(text, baseByteOffset, maxDepth,
                             regions, before, regions.len)

proc scanInjections*(text: string; hostLanguage: string;
                     baseByteOffset = 0; depth = 0;
                     maxDepth = 4): seq[InjectionRegion] =
  ## Scan `text` for nested language injections up to `maxDepth`.
  ## Returns regions ordered by discovery (outer depth before inner depth).
  result = @[]
  if text.len == 0 or depth >= maxDepth:
    return
  let host = normalizeLanguageId(hostLanguage)
  case host
  of "markdown":
    scanMarkdownFences(text, baseByteOffset, depth + 1, result)
  of "org":
    scanOrgBlocks(text, baseByteOffset, depth + 1, result)
  of "asciidoc":
    scanAsciiDocBlocks(text, baseByteOffset, depth + 1, result)
  of "rst":
    scanRstBlocks(text, baseByteOffset, depth + 1, result)
  of "html":
    scanHtmlBlocks(text, baseByteOffset, depth + 1, result)
  of "nim":
    scanNimDocComments(text, baseByteOffset, depth + 1, maxDepth, result)
  else:
    discard

  # Recursively scan inside discovered blocks up to `maxDepth` (e.g.,
  # ````markdown wrapping ```nim / ```python, blockquote- or list-indented
  # nested Markdown fences, Markdown inside Org, or Nim inside Markdown
  # containing a Nim doc-comment!).
  if depth + 1 < maxDepth and result.len > 0:
    scanNestedChildren(text, baseByteOffset, maxDepth, result, 0, result.len)

proc scanInjectionsInRange*(doc: Rope; hostLanguage: string;
                            startByte = 0; endByte = -1;
                            maxDepth = 4): seq[InjectionRegion] =
  ## Scan a slice of `doc` (defaulting to the full Rope, or a bounded window
  ## around the viewport) for nested language injections without flattening
  ## unrelated parts of the document.
  let lo = max(0, min(startByte, doc.len))
  let hi = if endByte < 0: doc.len else: max(lo, min(endByte, doc.len))
  if hi <= lo:
    return @[]
  let sliceText = doc.sliceBytes(lo, hi)
  scanInjections(sliceText, hostLanguage, baseByteOffset = lo, depth = 0,
                 maxDepth = maxDepth)
