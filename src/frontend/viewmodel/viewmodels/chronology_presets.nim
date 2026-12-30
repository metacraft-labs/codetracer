## viewmodels/chronology_presets.nim
##
## Unified High-Level Event Log / Chronology & Typed Presets model.
##
## The full Event Log (`cpEventLog`), HTTP Requests (`cpHttpRequests`) and every
## registered typed preset are filtered views over ONE shared chronological
## stream of `EventLogRow` values.
##
## Pure Nim module (no DOM or JS dependency) so Electron, Web, TUI, GPUI,
## ZGUI, and headless C/JS tests share the exact same classification,
## chronological interleaving, typed-column projection, and dimming rules.
##
## This module is inside the embeddable SDK's import graph, so it knows no
## event schema of a particular domain beyond HTTP. A domain adds its typed
## table from outside: it describes the table in a `ChronologyTypedTable` and
## calls `registerChronologyTable`. `transactions_chronology.nim`, which the
## desktop imports and an embedder does not, is the first.

import std/[algorithm, options, sequtils, sets, strutils]
import ../store/[types, replay_data_store]
import ./blessed_html
import ./nim_display

type
  ChronologyPreset* = distinct string
    ## A named instantiation of the unified Chronology / Event Log surface.
    ## An open set: a registered `ChronologyTypedTable` brings its own.

  ImportanceFilter* = enum
    ## Primary segmented toggle in `cpEventLog`.
    ifHighLevel = "high_level"
    ifAll = "all"

  ChronologyDisplayMode* = distinct string
    ## Automatic projection chosen from preset + active category/schema filter.
    ## Open for the same reason `ChronologyPreset` is.

  ChronologySortCol* = distinct string
    ## A sortable column of a typed table, by the name the DOM carries in
    ## `data-sort-col`. Open for the same reason `ChronologyPreset` is.

  ChronologyColumn* = tuple[col: ChronologySortCol; title, cssClass: string]

  ChronologyCategoryChip* = object
    category*: ChronologyCategory
    label*: string
    count*: int
    active*: bool

  ChronologyRightSlot* = object
    statusText*: string
    statusTone*: string
    metricText*: string

  ChronologyCell* = object
    ## What one typed column shows for one row.
    text*: string
    hover*: Option[string]
      ## The full text as the cell's `title`; `none` puts no `title` on it.
    tone*: Option[string]
      ## Set for a status: the tone (`success`, `warning`, `error`, …) of the
      ## chip drawn inside the cell.

  ChronologyTypedTable* = ref object
    ## One domain's typed table, described by the module that owns the domain.
    ## Every proc is required; none may read reactive state.
    preset*: ChronologyPreset
      ## The lean preset locked to this table.
    displayMode*: ChronologyDisplayMode
    title*: string
    schema*: string
      ## The `schemaId`, lower case, that the preset is narrowed to.
    categories*: set[ChronologyCategory]
      ## The categories the preset is locked to. The full Event Log shows this
      ## table when its category filter is exactly this set.
    columns*: seq[ChronologyColumn]
      ## `cscIndex` first; `cells` supplies the rest, one each, in this order.
    statusOptions*: seq[(string, string)]
      ## The preset's status filter: bucket and label, `""` for no filter.
    searchPlaceholder*: string
    countNouns*: tuple[one, many: string]
    emptyText*: string
    linePrefix*: string
      ## Opens a row's one-line summary (`chronologyFullLineSummary`).
    cells*: proc(row: EventLogRow): seq[ChronologyCell] {.noSideEffect.}
    bodySummary*: proc(row: EventLogRow): string {.noSideEffect.}
    status*: proc(row: EventLogRow): tuple[text, tone: string] {.noSideEffect.}
    metric*: proc(row: EventLogRow): string {.noSideEffect.}
    matchesStatus*: proc(row: EventLogRow; bucket: string): bool {.noSideEffect.}
    compare*: proc(a, b: EventLogRow; col: ChronologySortCol): int {.noSideEffect.}
      ## Order by one of this table's own columns.

func `==`*(a, b: ChronologyPreset): bool {.borrow.}
func `$`*(a: ChronologyPreset): string {.borrow.}
func `==`*(a, b: ChronologyDisplayMode): bool {.borrow.}
func `$`*(a: ChronologyDisplayMode): string {.borrow.}
func `==`*(a, b: ChronologySortCol): bool {.borrow.}
func `$`*(a: ChronologySortCol): string {.borrow.}

const
  cpEventLog* = ChronologyPreset("event-log")
    ## Full controls: High-level | All + category chips
  cpHttpRequests* = ChronologyPreset("http-requests")
    ## Lean preset narrowed to schema "http"

  cdmMixed* = ChronologyDisplayMode("cdmMixed")
    ## Uniform chrome: #, Process (if multi), Kind Badge, Body, Status/Duration
  cdmHttpTable* = ChronologyDisplayMode("cdmHttpTable")
    ## Typed sortable HTTP columns: # | Method | URL | Status | Duration | Size

  cscDefault* = ChronologySortCol("default")
  cscIndex* = ChronologySortCol("index")
  cscMethod* = ChronologySortCol("method")
  cscUrl* = ChronologySortCol("url")
  cscStatus* = ChronologySortCol("status")
  cscDuration* = ChronologySortCol("duration")
  cscSize* = ChronologySortCol("size")

const
  ChronologyCategoryOrder* = [
    ccHttp, ccTx, ccP2p, ccError, ccTrace, ccIo, ccProcess, ccCustom,
  ]

  HttpTypedColumns*: array[6, ChronologyColumn] = [
    (cscIndex,    "#",        "ct-chron-col-id"),
    (cscMethod,   "Method",   "ct-chron-col-method"),
    (cscUrl,      "URL",      "ct-chron-col-url"),
    (cscStatus,   "Status",   "ct-chron-col-status"),
    (cscDuration, "Duration", "ct-chron-col-duration"),
    (cscSize,     "Size",     "ct-chron-col-size"),
  ]

# ---------------------------------------------------------------------------
# Registered typed tables
# ---------------------------------------------------------------------------

var registeredTables: seq[ChronologyTypedTable]
  ## Process-wide because it says what this PROGRAM was built with, not what a
  ## session holds: the modules a front end imports fill it while they are
  ## initialised, before any session exists, and nothing changes it afterwards.

proc registerChronologyTable*(table: ChronologyTypedTable) =
  ## Add `table` to the Event Log of this program. Each check below is a defect
  ## in the caller: two tables that answer to one preset, display mode, schema or
  ## category would make what a row shows depend on import order, and a table
  ## with no category or schema would claim the unfiltered Event Log.
  let name = $table.preset
  doAssert name.len > 0 and table.preset notin [cpEventLog, cpHttpRequests],
    "a typed table needs a preset of its own, not '" & name & "'"
  doAssert ($table.displayMode).len > 0 and
    table.displayMode notin [cdmMixed, cdmHttpTable],
    name & ": a typed table needs a display mode of its own"
  doAssert table.schema.len > 0 and table.schema != "http" and
    table.schema == table.schema.toLowerAscii(),
    name & ": the schema must be this table's own, in lower case"
  doAssert table.categories != {} and ccHttp notin table.categories,
    name & ": a typed table needs categories of its own"
  doAssert table.columns.len > 0 and table.columns[0].col == cscIndex,
    name & ": the first column is `cscIndex`"
  doAssert not (table.cells.isNil or table.bodySummary.isNil or
                table.status.isNil or table.metric.isNil or
                table.matchesStatus.isNil or table.compare.isNil),
    name & ": every proc of a typed table is required"
  for t in registeredTables:
    doAssert t.preset != table.preset and t.displayMode != table.displayMode and
      t.schema != table.schema and t.categories * table.categories == {},
      name & ": overlaps the registered table '" & $t.preset & "'"
  registeredTables.add table

proc chronologyTables*(): seq[ChronologyTypedTable] =
  registeredTables

proc typedTableOf*(preset: ChronologyPreset): ChronologyTypedTable =
  ## The table `preset` is locked to, or nil.
  for t in registeredTables:
    if t.preset == preset: return t

proc typedTableOf*(mode: ChronologyDisplayMode): ChronologyTypedTable =
  ## The table `mode` draws, or nil.
  for t in registeredTables:
    if t.displayMode == mode: return t

proc typedTableOf*(row: EventLogRow): ChronologyTypedTable =
  ## The table that knows `row`'s category, or nil.
  for t in registeredTables:
    if row.category in t.categories: return t

# ---------------------------------------------------------------------------
# Preset metadata & display mode resolution
# ---------------------------------------------------------------------------

proc presetTitle*(p: ChronologyPreset): string =
  if p == cpEventLog: return "Event Log"
  if p == cpHttpRequests: return "HTTP Requests"
  let table = typedTableOf(p)
  if table.isNil: "" else: table.title

proc presetSchema*(p: ChronologyPreset): string =
  if p == cpHttpRequests: return "http"
  let table = typedTableOf(p)
  if table.isNil: "" else: table.schema

proc presetLockedCategories*(p: ChronologyPreset): set[ChronologyCategory] =
  if p == cpHttpRequests: return {ccHttp}
  let table = typedTableOf(p)
  if table.isNil: {} else: table.categories

func presetShowsFullControls*(p: ChronologyPreset): bool =
  p == cpEventLog

func categoryLabel*(c: ChronologyCategory): string =
  case c
  of ccHttp: "HTTP"
  of ccTx: "Tx"
  of ccP2p: "P2P"
  of ccError: "Errors"
  of ccTrace: "Trace"
  of ccIo: "I/O"
  of ccProcess: "Process"
  of ccCustom: "Custom"

func kindBadgeLabel*(row: EventLogRow): string =
  case row.category
  of ccHttp: "HTTP"
  of ccTx: "TX"
  of ccP2p: "P2P"
  of ccError: "ERR"
  of ccTrace: "TRACE"
  of ccProcess: "PROC"
  of ccCustom: "CUSTOM"
  of ccIo:
    if row.stdout or row.kind == "stdout": "OUT"
    else: "I/O"

func kindBadgeClass*(row: EventLogRow): string =
  "ct-chron-badge ct-chron-badge--" & $row.category

func statusToneClass*(tone: string): string =
  case tone.toLowerAscii()
  of "success": "ct-chron-tone-success"
  of "redirect", "info": "ct-chron-tone-info"
  of "warning": "ct-chron-tone-warning"
  of "error": "ct-chron-tone-error"
  else: "ct-chron-tone-neutral"

proc resolveDisplayMode*(preset: ChronologyPreset;
                         categories: set[ChronologyCategory];
                         schemaFilter: string): ChronologyDisplayMode =
  if preset == cpHttpRequests: return cdmHttpTable
  let locked = typedTableOf(preset)
  if not locked.isNil: return locked.displayMode
  let sch = schemaFilter.strip().toLowerAscii()
  if sch == "http" or categories == {ccHttp}: return cdmHttpTable
  for table in registeredTables:
    if sch == table.schema or categories == table.categories:
      return table.displayMode
  cdmMixed

# ---------------------------------------------------------------------------
# Field extraction & compact formatting helpers
# ---------------------------------------------------------------------------

func rowField*(row: EventLogRow; key: string): string =
  for (k, v) in row.fields:
    if k == key:
      return v
  ""

func rowFieldAny*(row: EventLogRow; keys: openArray[string]): string =
  for k in keys:
    let v = rowField(row, k)
    if v.len > 0:
      return v
  ""

func formatChronologyDuration*(ms: int): string =
  if ms <= 0: ""
  elif ms < 1000: $ms & "ms"
  else: $(ms div 1000) & "." & $((ms mod 1000) div 100) & "s"

func formatChronologySize*(bytes: int): string =
  if bytes < 1024:
    $bytes & " B"
  elif bytes < 1024 * 1024:
    $(bytes div 1024) & "." & $((bytes mod 1024) * 10 div 1024) & " KB"
  else:
    let mb = bytes div (1024 * 1024)
    let rem = (bytes mod (1024 * 1024)) * 10 div (1024 * 1024)
    $mb & "." & $rem & " MB"

func parseLeadingInt*(s: string): int64 =
  var digits = ""
  for ch in s.strip():
    if ch in {'0'..'9'}:
      digits.add ch
    elif ch in {',', '_'}:
      continue
    else:
      break
  if digits.len == 0: 0'i64
  else:
    try: parseBiggestInt(digits)
    except ValueError: 0'i64

func abbreviateHex*(raw: string; headLen = 6; tailLen = 4): string =
  let s = raw.strip()
  if s.len <= headLen + tailLen + 2:
    return s
  if s.startsWith("0x") or s.startsWith("0X"):
    s[0 ..< headLen] & ".." & s[^tailLen .. ^1]
  else:
    s

# -- HTTP typed accessors --

func httpMethodOf*(row: EventLogRow): string =
  let m = rowField(row, "http.method")
  if m.len > 0:
    return m.toUpperAscii()
  let parts = row.value.strip().splitWhitespace()
  if parts.len >= 2 and parts[0].toUpperAscii() in ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"]:
    return parts[0].toUpperAscii()
  "GET"

func httpUrlOf*(row: EventLogRow): string =
  let u = rowField(row, "http.url")
  if u.len > 0:
    return u
  let parts = row.value.strip().splitWhitespace()
  if parts.len >= 2:
    return parts[1]
  row.value

func httpStatusCodeOf*(row: EventLogRow): int =
  let s = rowField(row, "http.status_code")
  if s.len > 0:
    try: return parseInt(s.strip())
    except ValueError: discard
  if row.statusLabel.len > 0:
    try: return parseInt(row.statusLabel.strip())
    except ValueError: discard
  0

func httpStatusTextOf*(row: EventLogRow): string =
  if row.isOpen:
    return "—"
  let code = httpStatusCodeOf(row)
  if code > 0:
    return $code
  if row.statusLabel.len > 0:
    return row.statusLabel
  "—"

func httpStatusToneOf*(row: EventLogRow): string =
  if row.isOpen:
    return "neutral"
  if row.statusTone.len > 0:
    return row.statusTone
  let code = httpStatusCodeOf(row)
  if code >= 200 and code < 300: "success"
  elif code >= 300 and code < 400: "redirect"
  elif code >= 400 and code < 500: "warning"
  elif code >= 500 and code < 600: "error"
  else: "neutral"

func httpMethodToneClass*(httpMethod: string): string =
  "request-method-badge request-method-" & httpMethod.toLowerAscii()

# ---------------------------------------------------------------------------
# Mixed-mode compact summaries & right-aligned Status / Duration slot
# ---------------------------------------------------------------------------

proc chronologyBodySummary*(row: EventLogRow): string =
  ## Primary inline summary text rendered inside the mixed-mode `Body` cell
  ## (and used as plain-text fallback for TUI/CLI).
  if row.customHtml.len > 0:
    let plain = blessedHtmlToPlainText(row.customHtml).replace("\n", " · ").strip()
    if plain.len > 0:
      return plain
  let table = typedTableOf(row)
  if not table.isNil:
    return table.bodySummary(row)
  case row.category
  of ccHttp:
    httpMethodOf(row) & " " & httpUrlOf(row)
  of ccP2p:
    let topic = rowFieldAny(row, ["p2p.topic", "topic"])
    let peer = rowFieldAny(row, ["p2p.peer", "peer"])
    if topic.len > 0 and peer.len > 0:
      topic & " · " & abbreviateHex(peer, 8, 4)
    elif topic.len > 0:
      topic
    else:
      stripAnsiSgr(row.value).strip()
  else:
    let clean = stripAnsiSgr(row.value).strip(leading = false, chars = {'\n', '\r'})
    if row.stdout or row.kind == "stdout":
      "stdout: " & clean
    elif row.category == ccTrace and not clean.startsWith("trace: "):
      "trace: " & clean
    else:
      clean

proc chronologyRightSlot*(row: EventLogRow): ChronologyRightSlot =
  ## Optional right-aligned `Status / Duration` slot (a typed
  ## table may put its own metric in the second place) for
  ## uniform mixed-stream rows.
  let table = typedTableOf(row)
  if not table.isNil:
    let status = table.status(row)
    return ChronologyRightSlot(statusText: status.text, statusTone: status.tone,
                               metricText: table.metric(row))
  case row.category
  of ccHttp:
    ChronologyRightSlot(
      statusText: httpStatusTextOf(row),
      statusTone: httpStatusToneOf(row),
      metricText: if row.isOpen: "—" else: formatChronologyDuration(row.durationMs),
    )
  of ccError:
    ChronologyRightSlot(
      statusText: if row.statusLabel.len > 0: row.statusLabel else: "ERROR",
      statusTone: "error",
      metricText: formatChronologyDuration(row.durationMs),
    )
  else:
    ChronologyRightSlot(
      statusText: row.statusLabel,
      statusTone: row.statusTone,
      metricText: formatChronologyDuration(row.durationMs),
    )

proc chronologyFullLineSummary*(row: EventLogRow): string =
  ## Single-line textual summary (e.g. `POST /api/settle · 200 · 42ms`).
  let body = chronologyBodySummary(row)
  let slot = chronologyRightSlot(row)
  var parts: seq[string] = @[]
  let table = typedTableOf(row)
  parts.add((if table.isNil: "" else: table.linePrefix) & body)
  if slot.statusText.len > 0:
    parts.add(slot.statusText)
  if slot.metricText.len > 0:
    parts.add(slot.metricText)
  parts.join(" · ")

# ---------------------------------------------------------------------------
# Static-row dimming & stable row identity
# ---------------------------------------------------------------------------

func chronologyRowKey*(row: EventLogRow; fallbackIdx: int): string =
  ## Stable key for keyed list rendering and expand-drawer state.
  if row.spanId > 0'u64:
    "span:" & $row.spanId
  else:
    "ev:" & $row.eventId & ":" & $row.eventIndex & ":" & $fallbackIdx

func chronologyTimingClass*(row: EventLogRow; currentTicks: uint64): string =
  ## Static-row dimming invariant (`Event-Log-Pane.md`):
  ## - Strictly after `currentTicks` -> `"future"` (dimmed)
  ## - At `currentTicks` -> `"active"` (undimmed, highlighted)
  ## - Before `currentTicks` -> `"past"` (undimmed)
  if row.rrTicks < currentTicks: "past"
  elif row.rrTicks == currentTicks: "active"
  else: "future"

# ---------------------------------------------------------------------------
# Chronological merging, filtering, category counts & typed sorting
# ---------------------------------------------------------------------------

proc mergeChronologyRows*(eventRows: seq[EventLogRow];
                          requestSpans: seq[RequestRecord];
                          defaultProcessName = ""): seq[EventLogRow] =
  ## Interleave `eventRows` and `requestSpans` into ONE chronological stream,
  ## deduplicating spans by `spanId` so a span returned by both `ct/event-load`
  ## and `ct/load-request-spans` appears exactly once.
  var seenSpanIds = initHashSet[uint64]()
  var tagged: seq[tuple[tick: uint64; src: int; seqIdx: int; row: EventLogRow]] =
    newSeqOfCap[(uint64, int, int, EventLogRow)](eventRows.len + requestSpans.len)

  for idx, row in eventRows:
    if row.spanId > 0'u64:
      seenSpanIds.incl(row.spanId)
    tagged.add((row.rrTicks, 0, idx, row))

  for idx, req in requestSpans:
    let sid = uint64(max(0, req.id))
    if sid > 0'u64 and sid in seenSpanIds:
      continue
    let projected = chronologyRowFromRequestRecord(req, defaultProcessName)
    tagged.add((projected.rrTicks, 1, idx, projected))

  tagged.sort(proc(a, b: tuple[tick: uint64; src: int; seqIdx: int; row: EventLogRow]): int =
    result = cmp(a.tick, b.tick)
    if result == 0:
      result = cmp(a.src, b.src)
    if result == 0:
      result = cmp(a.seqIdx, b.seqIdx))

  result = newSeqOfCap[EventLogRow](tagged.len)
  for item in tagged:
    result.add(item.row)

proc rowMatchesSearch*(row: EventLogRow; queryLower: string): bool =
  if queryLower.len == 0:
    return true
  if queryLower in row.value.toLowerAscii(): return true
  if queryLower in row.file.toLowerAscii(): return true
  if queryLower in row.processName.toLowerAscii(): return true
  if queryLower in row.statusLabel.toLowerAscii(): return true
  if queryLower in row.schemaId.toLowerAscii(): return true
  if queryLower in ($row.category).toLowerAscii(): return true
  if queryLower in categoryLabel(row.category).toLowerAscii(): return true
  if queryLower in kindBadgeLabel(row).toLowerAscii(): return true
  if queryLower in row.kind.toLowerAscii(): return true
  for (k, v) in row.fields:
    if queryLower in k.toLowerAscii() or queryLower in v.toLowerAscii():
      return true
  if row.customHtml.len > 0 and queryLower in blessedHtmlToPlainText(row.customHtml).toLowerAscii():
    return true
  false

proc rowMatchesStatusBucket(row: EventLogRow; mode: ChronologyDisplayMode;
                            statusFilter: string): bool =
  let sf = statusFilter.strip().toLowerAscii()
  if sf.len == 0:
    return true
  let table = typedTableOf(mode)
  if not table.isNil:
    return table.matchesStatus(row, sf)
  if mode == cdmHttpTable:
    let code = httpStatusCodeOf(row)
    case sf
    of "2xx": code >= 200 and code < 300
    of "3xx": code >= 300 and code < 400
    of "4xx": code >= 400 and code < 500
    of "5xx": code >= 500 and code < 600
    else: true
  else:
    sf in row.statusLabel.toLowerAscii()

proc sortableStatusOf(row: EventLogRow): string =
  ## The status text two rows without an HTTP code are ordered by.
  let table = typedTableOf(row)
  if not table.isNil: table.status(row).text.toLowerAscii()
  elif row.isOpen: "pending"
  elif row.statusLabel.len > 0: row.statusLabel.toLowerAscii()
  else: "ok"

proc compareChronologyRows(a, b: EventLogRow; col: ChronologySortCol): int =
  if col == cscIndex:
    result = cmp(a.eventId, b.eventId)
  elif col == cscMethod:
    result = cmp(httpMethodOf(a), httpMethodOf(b))
  elif col == cscUrl:
    result = cmp(httpUrlOf(a).toLowerAscii(), httpUrlOf(b).toLowerAscii())
  elif col == cscStatus:
    let codeA = httpStatusCodeOf(a)
    let codeB = httpStatusCodeOf(b)
    if codeA > 0 or codeB > 0:
      result = cmp(codeA, codeB)
    else:
      result = cmp(sortableStatusOf(a), sortableStatusOf(b))
  elif col == cscDuration:
    result = cmp(a.durationMs, b.durationMs)
  elif col == cscSize:
    result = cmp(a.responseSize, b.responseSize)
  elif col != cscDefault:
    for table in registeredTables:
      if table.columns.anyIt(it.col == col):
        result = table.compare(a, b, col)
        break
  if result == 0:
    result = cmp(a.rrTicks, b.rrTicks)
  if result == 0:
    result = cmp(a.eventId, b.eventId)

proc filterAndSortChronologyRows*(
    rows: seq[EventLogRow];
    preset: ChronologyPreset;
    importance: ImportanceFilter;
    categories: set[ChronologyCategory];
    schemaFilter: string;
    searchQuery: string;
    httpMethodFilter = "";
    statusFilter = "";
    sortCol = cscDefault;
    sortAsc = true): seq[EventLogRow] =
  let lockedCats = presetLockedCategories(preset)
  let effectiveCats = if lockedCats.card > 0: lockedCats else: categories
  let effectiveSchema =
    if presetSchema(preset).len > 0: presetSchema(preset)
    else: schemaFilter.strip().toLowerAscii()
  let mode = resolveDisplayMode(preset, effectiveCats, effectiveSchema)
  let queryLower = searchQuery.strip().toLowerAscii()
  let methodUpper = httpMethodFilter.strip().toUpperAscii()

  result = @[]
  for row in rows:
    if preset == cpEventLog and importance == ifHighLevel and row.importance != eiHighLevel:
      continue
    if effectiveCats.card > 0 and row.category notin effectiveCats:
      continue
    if effectiveSchema.len > 0 and row.schemaId.toLowerAscii() != effectiveSchema:
      continue
    if mode == cdmHttpTable and methodUpper.len > 0 and httpMethodOf(row) != methodUpper:
      continue
    if not rowMatchesStatusBucket(row, mode, statusFilter):
      continue
    if not rowMatchesSearch(row, queryLower):
      continue
    result.add row

  if sortCol != cscDefault or not sortAsc:
    result.sort(proc(a, b: EventLogRow): int =
      let c = compareChronologyRows(a, b, sortCol)
      if sortAsc: c else: -c)

proc categoryChipCounts*(rows: seq[EventLogRow];
                         importance: ImportanceFilter;
                         activeCats: set[ChronologyCategory]): seq[ChronologyCategoryChip] =
  ## Compute category chip badges and counts over the current importance slice.
  var counts: array[ChronologyCategory, int]
  for row in rows:
    if importance == ifHighLevel and row.importance != eiHighLevel:
      continue
    inc counts[row.category]
  for cat in ChronologyCategoryOrder:
    if counts[cat] > 0 or cat in activeCats or cat in {ccHttp, ccTx, ccP2p, ccError}:
      result.add ChronologyCategoryChip(
        category: cat,
        label: categoryLabel(cat),
        count: counts[cat],
        active: cat in activeCats,
      )

func hasDistinctProcesses*(rows: seq[EventLogRow]): bool =
  var first = ""
  for row in rows:
    if row.processName.len == 0:
      continue
    if first.len == 0:
      first = row.processName
    elif row.processName != first:
      return true
  false
