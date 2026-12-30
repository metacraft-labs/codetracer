## viewmodels/nim_c_producer.nim
##
## THE NIM PRODUCER for the Generated Code Listing's `nim.c` target:
## `GUI/Debugging-Features/Generated-Code-Listing.md` §13.4.
##
## LANE: `vm-unit` AND `vm-unit-js`. A pure function of text — no host, no
## filesystem. The host hands over the generated C's text (a recording's
## bundled file, or Edit mode's scratch nimcache) and the file list to pick
## from.
##
## ## WHAT A NIM BUILD ALREADY SAYS ABOUT ITSELF
##
## A debug build (`--lineDir:on`, the default with `--debugger:native`)
## writes at the top of each generated C file one
##
##     #define FX_<n> "<path>"
##
## per source file it draws from, and before each C statement
##
##     #line <line> FX_<n>
##
## naming the Nim line the following C came from. That is the whole artefact:
## no source map (`--sourcemap`'s `.c.map`), no second compile, and it is in
## every native recording of a Nim program, bundled with the sources.
##
##   * ROWS are the C file's lines, as the compiler wrote them, directives
##     included (§13.1 (1); §14.3: the compiler's own annotations are kept).
##   * ANCHORS: each directive opens a run of rows — up to the row before the
##     next directive — mapped to `(path of FX_<n>, line)` (§13.1 (2)). The
##     claim is COARSE (`mfCoarse`): a directive marks the statement the C
##     came from, not each expression. Rows before the first directive (the
##     `#define`s, the `#include`s) are a gap, which suspends synchronisation
##     rather than borrowing the nearest anchor (`generated_code_anchors`).
##   * NO INLINING CHAIN (§13.1 (3)): Nim names one position per run, a
##     template's or an inline proc's body at the line the directive names.
##     The artefact's ceiling says so (`hasInliningRecords = false`).
##
## ## THE CODETRACER COMPILER WRITES A SOURCE MAP INSTEAD
##
## CodeTracer's own Nim compiler (codetracer-nim, "V3") writes no `#line`
## directives and no `FX_` table: with `--sourcemap:on` it writes a Source
## Map v3 file beside each C file, `<module>.nim.c.map`
## (https://sourcemaps.info/spec.html; codetracer-nim `compiler/cgen.nim`),
## and `ct record` compiles every Nim program that way
## (`ct/trace/recorder_dispatch.nim`). The map is the same artefact in
## another form: each generated line's segments name the Nim positions it
## came from, and a run of lines naming the same Nim lines is one anchor, as
## a directive's run is (`mapRowsOf`, `nimCListing`'s `mapText`). A file with
## directives is read by them; one without is read by its map.
##
## A LINE NAMES EVERY NIM LINE ITS SEGMENTS NAME, not the first one. The
## fork records a zero-width annotation wherever it starts emitting a node,
## so the C of one statement often carries dozens at the same column: the
## `nimln_(60);{` that opens a `var` whose literal spans lines 60–69 names
## 60–69, the type's declaration lines, and more, in emission order. The
## first segment is therefore arbitrary (there it is line 1), and the row
## belongs to all of them. Which comes FIRST matters only for the row's
## cross-reference: the line the fork's own stack-trace call on the row
## names (`nimln_(N)` / `nimlf_(N, …)`) when there is one, else the first
## named (`primaryLineOf`).
##
## ## WHICH C FILE
##
## A Nim module's C draws from many sources (every `system` include names
## its own), so "a C file whose `FX_` table names `S`" is most of them. The
## module's own C file is the one whose DIRECTIVES name `S` most
## (`nimCFileFor`); the debugger's stop names one directly
## (`StopLocation.cPath`), which the host prefers when it has it.
import std/[algorithm, json, strutils, tables]

import ./generated_code_vm
import ./generated_code_anchors
import ./c_formatter

export c_formatter

const
  NimCTargetId* = "nim.c"
    ## The ladder's id (`generated_code_operation.LadderRows`).
  NimCProducer* = "nim-line-directives"
    ## GCL-D23: the producer the listing states it was painted by.

  NimCSupport* = ArtefactSupport(hasSourceRegions: true)
    ## What a `#line` directive carries: a statement's region, resolved to a
    ## line, and nothing finer (§5.1's ceiling, `mfCoarse`).

type
  NimLineDirective* = object
    ## One `#line <line> FX_<n>` of a generated C file.
    row*: int
      ## Its 0-based row in the file.
    line*: int
    path*: string
      ## The source `FX_<n>` names; "" when the file defines no such macro.

proc unquote(s: string): string =
  let t = s.strip
  if t.len >= 2 and t[0] == '"' and t[^1] == '"':
    t[1 .. ^2].replace("\\\\", "\\").replace("\\\"", "\"")
  else:
    t

proc fileTable*(lines: openArray[string]): Table[string, string] =
  ## The `FX_<n>` → path table of a generated C file's `#define`s.
  for l in lines:
    let t = l.strip
    if t.startsWith("#define FX_"):
      let rest = t["#define ".len .. ^1]
      let space = rest.find(' ')
      if space > 0:
        result[rest[0 ..< space]] = unquote(rest[space + 1 .. ^1])

proc lineDirectives*(lines: openArray[string]): seq[NimLineDirective] =
  ## Every `#line` directive, in file order, with the source it names.
  let files = fileTable(lines)
  for i, l in lines:
    let t = l.strip
    if not t.startsWith("#line "):
      continue
    let parts = t["#line ".len .. ^1].strip.splitWhitespace(maxsplit = 1)
    if parts.len == 0:
      continue
    let line = try: parseInt(parts[0]) except ValueError: -1
    if line <= 0:
      continue
    var path = ""
    if parts.len == 2:
      let name = parts[1].strip
      path = if name.startsWith("\""): unquote(name)
             else: files.getOrDefault(name, "")
    result.add NimLineDirective(row: i, line: line, path: path)

const
  Base64Digits = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    ## Source Map v3's VLQ digits (the spec's "Base64 VLQ").

proc vlqDigit(c: char): int =
  Base64Digits.find(c)

proc decodeVlq(s: string; i: var int; ok: var bool): int =
  ## One Base64 VLQ value of `s` from `i`: five bits per digit, the sixth the
  ## continuation, the sign in the result's lowest bit.
  var shift = 0
  var value = 0
  while true:
    if i >= s.len:
      ok = false
      return 0
    let d = vlqDigit(s[i])
    inc i
    if d < 0:
      ok = false
      return 0
    value += (d and 31) shl shift
    if (d and 32) == 0:
      break
    shift += 5
  if (value and 1) == 1: -(value shr 1) else: value shr 1

type
  MappedPosition* = tuple[path: string, line: int]
    ## A Nim position a generated line came from (`line` 1-based).

  MapColumnGroup* = object
    ## All Source Map v3 segments sharing one 0-based `generatedColumn` on a
    ## raw C line (`mapped = false` for a 1-field unmapped segment).
    col*: int
    mapped*: bool
    positions*: seq[MappedPosition]

proc mapColumnGroupsOf*(mapText: string): seq[seq[MapColumnGroup]] =
  ## Per generated line of a Source Map v3, the column-grouped segments in
  ## column order. Preserves 0-based `generatedColumn` offsets so a single raw
  ## C line split into multiple formatted statements resolves each statement's
  ## exact Nim provenance.
  if not mapText.strip.startsWith("{"):
    return
  var doc: JsonNode
  try:
    doc = parseJson(mapText)
  except:
    # Bare: on the JS backend a malformed document can surface as a native
    # error that `CatchableError` does not match, and a broken map is no
    # map on every backend.
    return
  if doc.kind != JObject or doc{"version"}.getInt(0) != 3:
    return
  let root = doc{"sourceRoot"}.getStr("")
  var sources: seq[string] = @[]
  for src in doc{"sources"}.getElems:
    let p = src.getStr("")
    sources.add(if root.len > 0 and not p.startsWith("/"):
                  root.strip(leading = false, chars = {'/'}) & "/" & p
                else: p)
  let mappings = doc{"mappings"}.getStr("")
  # The fields after the column are relative to the previous segment's,
  # across lines; the column resets on each line.
  var source, origLine = 0
  for lineText in mappings.split(';'):
    var groups: seq[MapColumnGroup] = @[]
    var genCol = 0
    for segment in lineText.split(','):
      if segment.len == 0:
        continue
      var i = 0
      var ok = true
      genCol += decodeVlq(segment, i, ok)
      if not ok:
        return @[]
      if i >= segment.len:
        # 1-field unmapped segment terminates active mapping at `genCol`.
        groups.add MapColumnGroup(col: genCol, mapped: false, positions: @[])
        continue
      source += decodeVlq(segment, i, ok)
      origLine += decodeVlq(segment, i, ok)
      if not ok:
        return @[]
      if source >= 0 and source < sources.len:
        let at = (path: sources[source], line: origLine + 1)
        if groups.len > 0 and groups[^1].mapped and groups[^1].col == genCol:
          if at notin groups[^1].positions:
            groups[^1].positions.add at
        else:
          groups.add MapColumnGroup(col: genCol, mapped: true, positions: @[at])
    result.add groups

proc mapRowsOf*(mapText: string): seq[seq[MappedPosition]] =
  ## Per generated line of a Source Map v3, the distinct Nim positions its
  ## mapped segments name, in the order they first appear (empty for a line
  ## with no mapped segment). Empty when `mapText` is not a version-3 map.
  for groups in mapColumnGroupsOf(mapText):
    var row: seq[MappedPosition] = @[]
    for g in groups:
      if g.mapped:
        for p in g.positions:
          if p notin row:
            row.add p
    result.add row

proc positionsForFormattedSpan(groups: openArray[MapColumnGroup];
                               span: FormattedCSpan): seq[MappedPosition] =
  ## Resolve the Nim positions active across `span` (`[rawStartCol, rawEndCol)`)
  ## on `span.rawLine1`.
  if groups.len == 0:
    return @[]
  var activeIdx = -1
  for idx, g in groups:
    if g.col <= span.rawStartCol:
      activeIdx = idx
    else:
      break
  if activeIdx >= 0 and groups[activeIdx].mapped:
    for p in groups[activeIdx].positions:
      if p notin result:
        result.add p
  for idx, g in groups:
    if g.col > span.rawStartCol and g.col < span.rawEndCol and g.mapped:
      for p in g.positions:
        if p notin result:
          result.add p

proc stackTraceLineOf(text: string): int =
  ## The Nim line the fork's stack-trace call on a C line names —
  ## `nimln_(N)` or `nimlf_(N, "<file>")` — or 0.
  for call in ["nimln_(", "nimlf_("]:
    let at = text.find(call)
    if at >= 0:
      var i = at + call.len
      var n = 0
      while i < text.len and text[i] in Digits:
        n = n * 10 + (ord(text[i]) - ord('0'))
        inc i
      if n > 0:
        return n
  0

proc regionsOf(positions: seq[MappedPosition]; text: string;
               fallbackCallLine = 0): seq[SourceRegion] =
  ## A generated line's positions as source regions: the primary position
  ## first, alone (the stack-trace call's line when the line names it, else
  ## `fallbackCallLine` from a preceding bookkeeping call on the same raw C
  ## line, else the first named — the module header explains why; a row's
  ## cross-reference is its first region's start), then the others,
  ## consecutive lines of one file merged.
  var primary = if positions.len > 0: positions[0] else: (path: "", line: 0)
  var named = stackTraceLineOf(text)
  if named <= 0:
    named = fallbackCallLine
  if named > 0:
    for p in positions:
      if p.line == named:
        primary = p
        break
  if primary.line > 0:
    result.add SourceRegion(path: primary.path, startLine: primary.line,
                            endLine: primary.line)
  # Per file in first-appearance order, its lines sorted, runs merged.
  var files: seq[string] = @[]
  for p in positions:
    if p.path notin files:
      files.add p.path
  for f in files:
    var lines: seq[int] = @[]
    for p in positions:
      if p.path == f and p.line notin lines and p != primary:
        lines.add p.line
    lines.sort()
    var k = 0
    while k < lines.len:
      var last = k
      while last + 1 < lines.len and lines[last + 1] == lines[last] + 1:
        inc last
      result.add SourceRegion(path: f, startLine: lines[k],
                              endLine: lines[last])
      k = last + 1

proc nimCListing*(cText, sourcePath: string;
                  mapText = ""; autoFormat = true;
                  demangleNim = true): GeneratedListing =
  ## The `nim.c` listing of one generated C file, described as the listing of
  ## `sourcePath` (the file the cursor is in, which `GeneratedCodeVM`
  ## compares against). When `autoFormat` is true (the default), `cText` is
  ## formatted by `formatGeneratedC(..., demangleNim = demangleNim)` and both
  ## `#line` directives and column-level `.c.map` Source Map v3 VLQ segments are
  ## composed onto the formatted row space while recording 1-based raw C line
  ## provenance in `rawLineByRow`.
  result = GeneratedListing(targetId: NimCTargetId, sourcePath: sourcePath,
                            producer: NimCProducer, support: NimCSupport,
                            formattedC: autoFormat)
  if autoFormat:
    let formatted = formatGeneratedC(cText, demangleNim = demangleNim)
    let count = formatted.rows.len
    if count == 0:
      return
    var formattedLines = newSeqOfCap[string](count)
    result.rawLineByRow = newSeqOfCap[int](count)
    result.bookkeepingByRow = newSeqOfCap[bool](count)
    for i, r in formatted.rows:
      result.rows.add GeneratedRow(index: i, text: r.text)
      formattedLines.add r.text
      result.rawLineByRow.add r.span.rawLine1
      result.bookkeepingByRow.add r.span.isBookkeeping

    let directives = lineDirectives(formattedLines)
    if directives.len == 0 and mapText.len > 0:
      let colGroups = mapColumnGroupsOf(mapText)
      var regionsByRow = newSeq[seq[SourceRegion]](count)
      var prevRawLine1 = 0
      var activeRawCallLine = 0
      for i, r in formatted.rows:
        let rawLine1 = r.span.rawLine1
        if rawLine1 != prevRawLine1:
          prevRawLine1 = rawLine1
          activeRawCallLine = 0
        let ownCall = stackTraceLineOf(r.text)
        if ownCall > 0:
          activeRawCallLine = ownCall
        if rawLine1 >= 1 and rawLine1 <= colGroups.len:
          let pos = positionsForFormattedSpan(colGroups[rawLine1 - 1], r.span)
          if pos.len > 0:
            regionsByRow[i] = regionsOf(pos, r.text, activeRawCallLine)
      var i = 0
      while i < count:
        if regionsByRow[i].len == 0:
          inc i
          continue
        let regions = regionsByRow[i]
        var last = i
        while last + 1 < count and regionsByRow[last + 1] == regions:
          inc last
        result.anchors.add MappingAnchor(
          generatedFirst: i, generatedLast: last, fidelity: mfCoarse,
          sources: regions)
        i = last + 1
      return

    for k, d in directives:
      if d.path.len == 0:
        continue
      let last = if k + 1 < directives.len: directives[k + 1].row - 1
                 else: count - 1
      result.anchors.add MappingAnchor(
        generatedFirst: d.row, generatedLast: max(d.row, last),
        fidelity: mfCoarse,
        sources: @[SourceRegion(path: d.path, startLine: d.line,
                                endLine: d.line)])
    return

  # Unformatted raw mode (`autoFormat = false`).
  let lines = cText.splitLines()
  let count = if lines.len > 0 and lines[^1].len == 0: lines.len - 1
              else: lines.len
  if count == 0:
    return
  result.rawLineByRow = newSeqOfCap[int](count)
  result.bookkeepingByRow = newSeqOfCap[bool](count)
  for i in 0 ..< count:
    result.rows.add GeneratedRow(index: i, text: lines[i])
    result.rawLineByRow.add(i + 1)
    result.bookkeepingByRow.add isBookkeepingStatement(lines[i])
  let directives = lineDirectives(lines.toOpenArray(0, count - 1))
  if directives.len == 0 and mapText.len > 0:
    let mapped = mapRowsOf(mapText)
    let n = min(count, mapped.len)
    var i = 0
    while i < n:
      if mapped[i].len == 0:
        inc i
        continue
      let regions = regionsOf(mapped[i], lines[i])
      var last = i
      while last + 1 < n and mapped[last + 1].len > 0 and
            regionsOf(mapped[last + 1], lines[last + 1]) == regions:
        inc last
      result.anchors.add MappingAnchor(
        generatedFirst: i, generatedLast: last, fidelity: mfCoarse,
        sources: regions)
      i = last + 1
    return
  for k, d in directives:
    if d.path.len == 0:
      continue
    let last = if k + 1 < directives.len: directives[k + 1].row - 1
               else: count - 1
    result.anchors.add MappingAnchor(
      generatedFirst: d.row, generatedLast: max(d.row, last),
      fidelity: mfCoarse,
      sources: @[SourceRegion(path: d.path, startLine: d.line,
                              endLine: d.line)])

proc formattedRowForRawLine*(listing: GeneratedListing; rawLine1: int): int =
  ## Resolve a 1-based raw `.nim.c` line (`StopLocation.cLine` or DWARF
  ## assembly `highLevelLine`) to its primary 0-based row in `listing`:
  ## prefers the first non-bookkeeping substantive C statement from `rawLine1`,
  ## falling back to its first non-bookkeeping row, then its first row, or `-1`.
  if rawLine1 <= 0 or listing.rawLineByRow.len == 0:
    return -1
  var firstAny = -1
  var firstNonBookkeeping = -1
  for i, rl in listing.rawLineByRow:
    if rl != rawLine1:
      continue
    if firstAny < 0:
      firstAny = i
    let isBk = i < listing.bookkeepingByRow.len and listing.bookkeepingByRow[i]
    if not isBk:
      if firstNonBookkeeping < 0:
        firstNonBookkeeping = i
      if i < listing.rows.len:
        let t = listing.rows[i].text.strip()
        if t.len > 0 and t notin ["{", "}", "};"]:
          return i
  if firstNonBookkeeping >= 0:
    return firstNonBookkeeping
  firstAny

proc rawLineOfFormattedRow*(listing: GeneratedListing; formattedRow: int): int =
  ## 1-based raw `.nim.c` line that 0-based `formattedRow` came from, or `0`.
  if formattedRow < 0 or formattedRow >= listing.rawLineByRow.len:
    0
  else:
    listing.rawLineByRow[formattedRow]

proc sameGeneratedCFile(a, b: string): bool =
  if a.len == 0 or b.len == 0:
    return true
  if a == b:
    return true
  let ba = a.rsplit({'/', '\\'}, maxsplit = 1)[^1]
  let bb = b.rsplit({'/', '\\'}, maxsplit = 1)[^1]
  ba == bb

proc formattedRowForAsmInstruction*(instrHighLevelPath: string;
                                    instrHighLevelLine: int;
                                    listing: GeneratedListing;
                                    cPath = ""): int =
  ## Map a DWARF assembly instruction (`highLevelPath` / `highLevelLine`
  ## referencing `<module>.nim.c`) to its primary 0-based row in `listing`.
  if instrHighLevelLine <= 0:
    return -1
  if cPath.len > 0 and instrHighLevelPath.len > 0 and
     not sameGeneratedCFile(instrHighLevelPath, cPath):
    return -1
  formattedRowForRawLine(listing, instrHighLevelLine)

proc asmInstructionIndicesForFormattedRow*(
    asmHighLevel: openArray[tuple[path: string, line: int]];
    listing: GeneratedListing; formattedRow: int; cPath = ""): seq[int] =
  ## Map a 0-based row in `listing` back to all assembly instruction indices
  ## whose DWARF `highLevelLine` matches that row's 1-based raw C line.
  let rawLine1 = rawLineOfFormattedRow(listing, formattedRow)
  if rawLine1 <= 0:
    return @[]
  for idx, entry in asmHighLevel:
    if entry.line == rawLine1 and
       (cPath.len == 0 or entry.path.len == 0 or
        sameGeneratedCFile(entry.path, cPath)):
      result.add idx

proc directiveCount*(cText, sourcePath: string; mapText = ""): int =
  ## How many `#line` directives of `cText` name `sourcePath` — or, for a
  ## file with none, how many of its map's runs do.
  for d in lineDirectives(cText.splitLines()):
    if d.path == sourcePath:
      inc result
  if result == 0 and mapText.len > 0:
    for a in nimCListing(cText, sourcePath, mapText).anchors:
      for r in a.sources:
        if r.path == sourcePath:
          inc result
          break

proc nimCFileFor*(sourcePath: string;
                  candidates: openArray[tuple[path, text: string]]): string =
  ## The generated C file of `sourcePath` among `candidates`: the one whose
  ## directives name it most — a module's own C file — or "" when none does.
  ## Ties keep the first candidate, so the answer does not depend on hashing.
  var best = 0
  for c in candidates:
    let n = directiveCount(c.text, sourcePath)
    if n > best:
      best = n
      result = c.path

proc nimCFileFor*(sourcePath: string;
                  candidates: openArray[tuple[path, text, map: string]]): string =
  ## `nimCFileFor` over C files with their source maps ("" for none).
  var best = 0
  for c in candidates:
    let n = directiveCount(c.text, sourcePath, c.map)
    if n > best:
      best = n
      result = c.path

proc mapPathOf*(cPath: string): string =
  ## Where the codetracer compiler writes `cPath`'s Source Map v3.
  cPath & ".map"

proc isGeneratedNimC*(path: string): bool =
  ## Whether `path` names a Nim compiler's generated C file
  ## (`<nimcache>/@m<module>.nim.c`, or any `*.nim.c`).
  path.endsWith(".nim.c")
