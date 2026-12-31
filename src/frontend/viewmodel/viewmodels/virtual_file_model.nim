## viewmodels/virtual_file_model.nim
##
## Pure, backend-agnostic model for read-only virtual file tabs opened in the
## main editor area (`CIP-AREQ4`). Compiles cleanly on Native C, JS, and WASM.
##
## Used by `EditorVM` and `CiPanelVM` so activating any CI run or process log
## opens a read-only virtual document (`ct-ci://run/<id>/log` or
## `ct-ci://run/<id>/process/<pid>/log`) with:
##   - Line numbers (1-based)
##   - ANSI SGR color highlighting + stderr/error detection
##   - Full-buffer case-insensitive search with match indices
##   - Jump-to-error navigation
##   - Live tailing (`autoTail` + incremental `appendLines`)
##   - Direct Jump-to-Trace / Open-Trace linkage

import std/[options, strutils]

type
  VirtualFileKind* = enum
    vfkCiRunLog = "ci-run-log"
    vfkCiProcessLog = "ci-process-log"
    vfkPlainText = "plain-text"

  VirtualLogStream* = enum
    vlsStdout = "stdout"
    vlsStderr = "stderr"
    vlsSystem = "system"

  VirtualLogSpan* = object
    text*: string
    fgToken*: string
      ## Semantic ANSI color class/role (e.g. "", "ansi-red", "ansi-green",
      ## "ansi-yellow", "ansi-blue", "ansi-magenta", "ansi-cyan", "ansi-muted").
    bold*: bool
    dim*: bool
    italic*: bool
    underline*: bool

  VirtualLogLine* = object
    lineNumber*: int
    timestamp*: string
    stream*: VirtualLogStream
    pid*: Option[int]
    rawText*: string
    plainText*: string
    spans*: seq[VirtualLogSpan]
    isError*: bool
    isWarning*: bool
      ## A warning the program printed ("warning: …", "[WARN] …",
      ## "DEPRECATION …"). Never also `isError`: a warning on stderr is
      ## not an error, so it is not one of "Next error"'s stops either.

  VirtualFileTab* = object
    uri*: string
    title*: string
    subtitle*: string
    kind*: VirtualFileKind
    readOnly*: bool
    runId*: string
    pid*: Option[int]
    traceId*: Option[string]
    traceFileName*: string
    isLiveStreaming*: bool
    autoTail*: bool
    lastSequence*: int
    lines*: seq[VirtualLogLine]
    searchQuery*: string
    searchMatches*: seq[int]
    activeMatchIdx*: int
    errorLineIndices*: seq[int]
    activeErrorIdx*: int
    revealSerial*: int
      ## Bumped by each press that asks for a line to be brought into view
      ## (`EditorVM.jumpToNextVirtualError` / `jumpToPrevVirtualError`,
      ## `nextVirtualSearchMatch` / `prevVirtualSearchMatch`, and
      ## `setVirtualSearch` when it finds a match), even when that line is the
      ## cursor's already: one error line, pressed again after the reader
      ## scrolled away. A view watches it, not the cursor.
    revealLine*: int
      ## The 1-based line the last such press asked for.

# ---------------------------------------------------------------------------
# URI helpers
# ---------------------------------------------------------------------------

proc ciRunLogUri*(runId: string): string =
  "ct-ci://run/" & runId & "/log"

proc ciProcessLogUri*(runId: string; pid: int): string =
  "ct-ci://run/" & runId & "/process/" & $pid & "/log"

proc isCiVirtualUri*(uri: string): bool =
  uri.startsWith("ct-ci://")

# ---------------------------------------------------------------------------
# ANSI SGR parsing & error classification (pure, zero OS/DOM imports)
# ---------------------------------------------------------------------------

proc ansiCodeToFgToken(code: int): string =
  case code
  of 30, 90: "ansi-muted"
  of 31, 91: "ansi-red"
  of 32, 92: "ansi-green"
  of 33, 93: "ansi-yellow"
  of 34, 94: "ansi-blue"
  of 35, 95: "ansi-magenta"
  of 36, 96: "ansi-cyan"
  of 37, 97: "ansi-bright"
  else: ""

proc parseStream*(s: string): VirtualLogStream =
  case s.toLowerAscii()
  of "stderr": vlsStderr
  of "system", "manual": vlsSystem
  else: vlsStdout

proc looksLikeError(lower: string): bool =
  ## The words that make a line an error wherever it was printed.
  if "fail" in lower and ("test" in lower or "error" in lower or "[fail]" in lower or " failed" in lower or "fail:" in lower or "..... fail" in lower):
    return true
  "error:" in lower or "fatal:" in lower or "panic:" in lower or "exception" in lower or "assertion failed" in lower

proc detectWarningLine*(plainText: string): bool =
  ## True when the line reports a warning: it starts (after any spaces or a
  ## `[pid]`/timestamp prefix the program wrote itself) with "warning",
  ## "warn:" / "[warn]", or "deprecat…", or says "warning:" anywhere — the
  ## form compilers use ("main.c:4:2: warning: …").  A line that also reads
  ## as an error (see `looksLikeError`) is an error, not a warning.
  let lower = plainText.toLowerAscii()
  if lower.looksLikeError:
    return false
  if "warning:" in lower or "[warn]" in lower or "[warning]" in lower:
    return true
  let t = lower.strip(trailing = false)
  t.startsWith("warning") or t.startsWith("warn:") or t.startsWith("warn ") or
    t.startsWith("deprecat")

proc detectErrorLine*(plainText: string; stream: VirtualLogStream): bool =
  ## True when the line is an error: its words say so, or the program wrote
  ## it to stderr and it is not a warning (`detectWarningLine`).
  if plainText.toLowerAscii().looksLikeError:
    return true
  stream == vlsStderr and not detectWarningLine(plainText)

proc parseAnsiLogLine*(lineNumber: int; rawText: string;
                       timestamp = ""; stream = "stdout";
                       pid = none(int)): VirtualLogLine =
  ## Parses a raw CI log line containing optional ANSI CSI SGR escape codes
  ## (`\x1b[...m`) into styled spans and an ANSI-stripped `plainText`.
  let streamKind = parseStream(stream)
  var spans: seq[VirtualLogSpan] = @[]
  var plain = newStringOfCap(rawText.len)

  var curFg = ""
  var curBold = false
  var curDim = false
  var curItalic = false
  var curUnderline = false
  var buf = ""

  proc flushBuf() =
    if buf.len > 0:
      spans.add(VirtualLogSpan(
        text: buf,
        fgToken: curFg,
        bold: curBold,
        dim: curDim,
        italic: curItalic,
        underline: curUnderline,
      ))
      plain.add(buf)
      buf.setLen(0)

  var i = 0
  while i < rawText.len:
    if rawText[i] == '\x1b' and i + 1 < rawText.len and rawText[i + 1] == '[':
      flushBuf()
      var j = i + 2
      while j < rawText.len and rawText[j] in {'0'..'9', ';', '?'}:
        inc j
      if j < rawText.len:
        let finalChar = rawText[j]
        if finalChar == 'm':
          let params = rawText[(i + 2) ..< j]
          if params.len == 0:
            curFg = ""; curBold = false; curDim = false; curItalic = false; curUnderline = false
          else:
            for part in params.split(';'):
              var code = 0
              try:
                code = if part.len == 0: 0 else: parseInt(part)
              except ValueError:
                code = -1
              case code
              of 0:
                curFg = ""; curBold = false; curDim = false; curItalic = false; curUnderline = false
              of 1: curBold = true
              of 2: curDim = true
              of 3: curItalic = true
              of 4: curUnderline = true
              of 22: curBold = false; curDim = false
              of 23: curItalic = false
              of 24: curUnderline = false
              of 39: curFg = ""
              of 30..37, 90..97: curFg = ansiCodeToFgToken(code)
              else: discard
        i = j + 1
        continue
    buf.add(rawText[i])
    inc i

  flushBuf()
  if spans.len == 0:
    spans.add(VirtualLogSpan(text: ""))

  VirtualLogLine(
    lineNumber: lineNumber,
    timestamp: timestamp,
    stream: streamKind,
    pid: pid,
    rawText: rawText,
    plainText: plain,
    spans: spans,
    isError: detectErrorLine(plain, streamKind),
    isWarning: detectWarningLine(plain),
  )

# ---------------------------------------------------------------------------
# Search & error indexing
# ---------------------------------------------------------------------------

proc recomputeErrorIndices*(tab: var VirtualFileTab) =
  tab.errorLineIndices.setLen(0)
  for idx, line in tab.lines:
    if line.isError:
      tab.errorLineIndices.add(idx)
  if tab.errorLineIndices.len == 0:
    tab.activeErrorIdx = -1
  elif tab.activeErrorIdx >= tab.errorLineIndices.len:
    tab.activeErrorIdx = 0

proc recomputeSearchMatches*(tab: var VirtualFileTab) =
  tab.searchMatches.setLen(0)
  let q = tab.searchQuery.strip().toLowerAscii()
  if q.len == 0:
    tab.activeMatchIdx = -1
    return
  for idx, line in tab.lines:
    if q in line.plainText.toLowerAscii():
      tab.searchMatches.add(idx)
  if tab.searchMatches.len == 0:
    tab.activeMatchIdx = -1
  elif tab.activeMatchIdx < 0 or tab.activeMatchIdx >= tab.searchMatches.len:
    tab.activeMatchIdx = 0

proc plainContent*(tab: VirtualFileTab): string =
  ## Renders the virtual file as plain text lines (useful for GPUI/TUI
  ## `EditingDocument` buffers and clipboard copy).
  var outLines = newSeqOfCap[string](tab.lines.len)
  for line in tab.lines:
    outLines.add(line.plainText)
  outLines.join("\n")

proc initCiVirtualLogTab*(runId, title, subtitle: string;
                          lines: seq[VirtualLogLine];
                          pid = none(int);
                          traceId = none(string);
                          traceFileName = "";
                          isLiveStreaming = false;
                          autoTail = true;
                          lastSequence = 0): VirtualFileTab =
  result = VirtualFileTab(
    uri: if pid.isSome: ciProcessLogUri(runId, pid.get()) else: ciRunLogUri(runId),
    title: title,
    subtitle: subtitle,
    kind: if pid.isSome: vfkCiProcessLog else: vfkCiRunLog,
    readOnly: true,
    runId: runId,
    pid: pid,
    traceId: traceId,
    traceFileName: traceFileName,
    isLiveStreaming: isLiveStreaming,
    autoTail: autoTail,
    lastSequence: lastSequence,
    lines: lines,
    activeMatchIdx: -1,
    activeErrorIdx: -1,
  )
  recomputeErrorIndices(result)
