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

proc scanMarkdownFences(text: string; baseByteOffset, depth: int;
                        outRegions: var seq[InjectionRegion];
                        lineMap: seq[ByteSubRange] = @[]) =
  ## Scan Markdown fenced code blocks (```lang / ~~~lang).
  ## When `lineMap` is non-empty (recursive scan inside a Nim `##` doc-comment),
  ## `lineMap[i]` gives the exact host-document byte range of line `i`'s
  ## stripped content (including its trailing newline if present), so the
  ## emitted `InjectionRegion` has exact host `subRanges`!
  let lines = splitLineSlices(text)
  var i = 0
  while i < lines.len:
    let ln = lines[i]
    let lead = countLeadingSpaces(text, ln.startByte, ln.endByte)
    if lead <= 3 and ln.startByte + lead < ln.endByte:
      let ch = text[ln.startByte + lead]
      if ch == '`' or ch == '~':
        var fenceLen = 0
        var p = ln.startByte + lead
        while p < ln.endByte and text[p] == ch:
          inc fenceLen
          inc p
        if fenceLen >= 3:
          let info = text[p ..< ln.endByte].strip()
          # Backtick fences cannot have backticks in info string (CommonMark)
          if not (ch == '`' and '`' in info):
            let lang = normalizeLanguageId(info)
            let bodyLineStart = i + 1
            var closeIdx = -1
            var j = bodyLineStart
            while j < lines.len:
              let cln = lines[j]
              let cLead = countLeadingSpaces(text, cln.startByte, cln.endByte)
              if cLead <= 3 and cln.startByte + cLead < cln.endByte and
                 text[cln.startByte + cLead] == ch:
                var cLen = 0
                var cp = cln.startByte + cLead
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
                  break
              inc j

            let bodyLineEnd = if closeIdx >= 0: closeIdx else: lines.len
            if lang.len > 0 and bodyLineStart < bodyLineEnd:
              if lineMap.len > 0:
                var subs: seq[ByteSubRange] = @[]
                for k in bodyLineStart ..< min(bodyLineEnd, lineMap.len):
                  if lineMap[k].endByte > lineMap[k].startByte:
                    subs.add lineMap[k]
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
            i = if closeIdx >= 0: closeIdx + 1 else: lines.len
            continue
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

  # Recursively scan inside discovered non-Markdown/non-Nim-doc blocks (e.g.,
  # Markdown inside Org, or Nim inside Markdown containing a Nim doc-comment!)
  if depth + 1 < maxDepth:
    let initialCount = result.len
    for idx in 0 ..< initialCount:
      let reg = result[idx]
      if reg.kind == ikNimDocComment:
        continue # already recursively scanned with lineMap
      if reg.subRanges.len == 1:
        let relStart = reg.startByte - baseByteOffset
        let relEnd = reg.endByte - baseByteOffset
        if relStart >= 0 and relEnd <= text.len and relEnd > relStart:
          let nested = scanInjections(text[relStart ..< relEnd], reg.languageId,
                                      reg.startByte, reg.depth, maxDepth)
          for n in nested:
            result.add n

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
