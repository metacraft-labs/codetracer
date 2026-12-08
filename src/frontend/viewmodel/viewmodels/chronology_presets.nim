## viewmodels/chronology_presets.nim
##
## Unified High-Level Event Log / Chronology & Typed Presets model.
##
## HTTP Requests (`cpHttpRequests`), On-Chain Transactions (`cpTransactions`),
## and the full Event Log (`cpEventLog`) are all filtered views over ONE shared
## chronological stream of `EventLogRow` values.
##
## Pure Nim module (no DOM or JS dependency) so Electron, Web, TUI, GPUI,
## ZGUI, and headless C/JS tests share the exact same classification,
## chronological interleaving, typed-column projection, and dimming rules.

import std/[algorithm, sets, strutils]
import ../store/[types, replay_data_store]
import ../views/blessed_html
import ./nim_display

type
  ChronologyPreset* = enum
    ## Named instantiations of the unified Chronology / Event Log surface.
    cpEventLog = "event-log"           ## Full controls: High-level | All + category chips
    cpHttpRequests = "http-requests"   ## Lean preset narrowed to schema "http"
    cpTransactions = "transactions"    ## Lean preset narrowed to schema "tx"

  ImportanceFilter* = enum
    ## Primary segmented toggle in `cpEventLog`.
    ifHighLevel = "high_level"
    ifAll = "all"

  ChronologyDisplayMode* = enum
    ## Automatic projection chosen from preset + active category/schema filter.
    cdmMixed      ## Uniform chrome: #, Process (if multi), Kind Badge, Body, Status/Duration
    cdmHttpTable  ## Typed sortable HTTP columns: # | Method | URL | Status | Duration | Size
    cdmTxTable    ## Typed sortable Tx columns: # | Contract | Call | Status | Gas | Hash

  ChronologySortCol* = enum
    cscDefault = "default"
    cscIndex = "index"
    cscMethod = "method"
    cscUrl = "url"
    cscStatus = "status"
    cscDuration = "duration"
    cscSize = "size"
    cscContract = "contract"
    cscCall = "call"
    cscGas = "gas"
    cscHash = "hash"

  ChronologyCategoryChip* = object
    category*: ChronologyCategory
    label*: string
    count*: int
    active*: bool

  ChronologyRightSlot* = object
    statusText*: string
    statusTone*: string
    metricText*: string

const
  ChronologyCategoryOrder* = [
    ccHttp, ccTx, ccP2p, ccError, ccTrace, ccIo, ccProcess, ccCustom,
  ]

  HttpTypedColumns* = [
    (col: cscIndex,    title: "#",        cssClass: "ct-chron-col-id"),
    (col: cscMethod,   title: "Method",   cssClass: "ct-chron-col-method"),
    (col: cscUrl,      title: "URL",      cssClass: "ct-chron-col-url"),
    (col: cscStatus,   title: "Status",   cssClass: "ct-chron-col-status"),
    (col: cscDuration, title: "Duration", cssClass: "ct-chron-col-duration"),
    (col: cscSize,     title: "Size",     cssClass: "ct-chron-col-size"),
  ]

  TxTypedColumns* = [
    (col: cscIndex,    title: "#",        cssClass: "ct-chron-col-id"),
    (col: cscContract, title: "Contract", cssClass: "ct-chron-col-contract"),
    (col: cscCall,     title: "Call",     cssClass: "ct-chron-col-call"),
    (col: cscStatus,   title: "Status",   cssClass: "ct-chron-col-status"),
    (col: cscGas,      title: "Gas",      cssClass: "ct-chron-col-gas"),
    (col: cscHash,     title: "Hash",     cssClass: "ct-chron-col-hash"),
  ]

  TxStatusFilterOptions* = [
    ("",         "Status: All"),
    ("ok",       "OK"),
    ("reverted", "Reverted"),
    ("pending",  "Pending"),
    ("error",    "Error"),
  ]

# ---------------------------------------------------------------------------
# Preset metadata & display mode resolution
# ---------------------------------------------------------------------------

func presetTitle*(p: ChronologyPreset): string =
  case p
  of cpEventLog: "Event Log"
  of cpHttpRequests: "HTTP Requests"
  of cpTransactions: "Transactions"

func presetSchema*(p: ChronologyPreset): string =
  case p
  of cpEventLog: ""
  of cpHttpRequests: "http"
  of cpTransactions: "tx"

func presetLockedCategories*(p: ChronologyPreset): set[ChronologyCategory] =
  case p
  of cpEventLog: {}
  of cpHttpRequests: {ccHttp}
  of cpTransactions: {ccTx}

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

func resolveDisplayMode*(preset: ChronologyPreset;
                         categories: set[ChronologyCategory];
                         schemaFilter: string): ChronologyDisplayMode =
  case preset
  of cpHttpRequests: cdmHttpTable
  of cpTransactions: cdmTxTable
  of cpEventLog:
    let sch = schemaFilter.strip().toLowerAscii()
    if sch == "http" or categories == {ccHttp}:
      cdmHttpTable
    elif sch == "tx" or categories == {ccTx}:
      cdmTxTable
    else:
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

func parseLeadingInt(s: string): int64 =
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

func formatGas*(raw: string): string =
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return ""
  # Preserve already-formatted values like "148k gas" or "0.002 ETH".
  if "gas" in trimmed.toLowerAscii() or "eth" in trimmed.toLowerAscii():
    return trimmed
  let n = parseLeadingInt(trimmed)
  if n <= 0:
    return trimmed
  if n >= 1_000_000:
    let whole = n div 1_000_000
    let tenths = (n mod 1_000_000) div 100_000
    $whole & "." & $tenths & "M gas"
  elif n >= 1_000:
    $(n div 1_000) & "k gas"
  else:
    $n & " gas"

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

# -- On-chain Transaction typed accessors --

func txContractOf*(row: EventLogRow): string =
  let c = rowFieldAny(row, ["tx.contract", "tx.target", "tx.to", "contract"])
  if c.len > 0:
    return c
  let chain = rowField(row, "tx.chain")
  if chain.len > 0: chain else: "—"

func txCallOf*(row: EventLogRow): string =
  let c = rowFieldAny(row, ["tx.call", "tx.method", "tx.function", "call"])
  if c.len > 0:
    return c
  let cleaned = stripAnsiSgr(row.value).strip()
  if cleaned.len > 0: cleaned else: "tx"

func txStatusOf*(row: EventLogRow): string =
  if row.isOpen:
    return "PENDING"
  if row.statusLabel.len > 0:
    return row.statusLabel
  let s = rowField(row, "tx.status")
  if s.len > 0: s else: "OK"

func txStatusToneOf*(row: EventLogRow): string =
  if row.isOpen:
    return "warning"
  if row.statusTone.len > 0:
    return row.statusTone
  let lower = txStatusOf(row).toLowerAscii()
  if "revert" in lower or "fail" in lower or "err" in lower: "error"
  elif "pend" in lower or "warn" in lower: "warning"
  else: "success"

func txGasRawOf*(row: EventLogRow): string =
  rowFieldAny(row, ["tx.gas", "tx.fee", "gas"])

func txGasIntOf*(row: EventLogRow): int64 =
  parseLeadingInt(txGasRawOf(row))

func txGasDisplayOf*(row: EventLogRow): string =
  let g = formatGas(txGasRawOf(row))
  if g.len > 0: g else: "—"

func txHashOf*(row: EventLogRow): string =
  rowFieldAny(row, ["tx.hash", "hash"])

func txHashDisplayOf*(row: EventLogRow): string =
  let h = txHashOf(row)
  if h.len > 0: abbreviateHex(h, 6, 4) else: "—"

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
  case row.category
  of ccHttp:
    httpMethodOf(row) & " " & httpUrlOf(row)
  of ccTx:
    let call = txCallOf(row)
    let contract = txContractOf(row)
    if contract.len > 0 and contract != "—" and contract notin call:
      call & "(" & abbreviateHex(contract, 4, 2) & ")"
    else:
      call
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

func chronologyRightSlot*(row: EventLogRow): ChronologyRightSlot =
  ## Optional right-aligned `Status / Duration` (or `Status / Gas`) slot for
  ## uniform mixed-stream rows.
  case row.category
  of ccHttp:
    ChronologyRightSlot(
      statusText: httpStatusTextOf(row),
      statusTone: httpStatusToneOf(row),
      metricText: if row.isOpen: "—" else: formatChronologyDuration(row.durationMs),
    )
  of ccTx:
    ChronologyRightSlot(
      statusText: txStatusOf(row),
      statusTone: txStatusToneOf(row),
      metricText: formatGas(txGasRawOf(row)),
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
  ## Single-line textual summary (e.g. `POST /api/settle · 200 · 42ms` or
  ## `TX executeBatch(0x9f..2a) · REVERTED · 148k gas`).
  let body = chronologyBodySummary(row)
  let slot = chronologyRightSlot(row)
  var parts: seq[string] = @[]
  if row.category == ccTx:
    parts.add("TX " & body)
  else:
    parts.add(body)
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
  case mode
  of cdmHttpTable:
    let code = httpStatusCodeOf(row)
    case sf
    of "2xx": code >= 200 and code < 300
    of "3xx": code >= 300 and code < 400
    of "4xx": code >= 400 and code < 500
    of "5xx": code >= 500 and code < 600
    else: true
  of cdmTxTable:
    let st = txStatusOf(row).toLowerAscii()
    case sf
    of "ok": st == "ok" or "success" in st or "confirm" in st
    of "reverted": "revert" in st
    of "pending": "pend" in st or row.isOpen
    of "error": "err" in st or "fail" in st or "revert" in st
    else: sf in st
  of cdmMixed:
    sf in row.statusLabel.toLowerAscii()

proc compareChronologyRows(a, b: EventLogRow; col: ChronologySortCol): int =
  case col
  of cscDefault:
    result = cmp(a.rrTicks, b.rrTicks)
    if result == 0: result = cmp(a.eventId, b.eventId)
  of cscIndex:
    result = cmp(a.eventId, b.eventId)
  of cscMethod:
    result = cmp(httpMethodOf(a), httpMethodOf(b))
  of cscUrl:
    result = cmp(httpUrlOf(a).toLowerAscii(), httpUrlOf(b).toLowerAscii())
  of cscStatus:
    let codeA = httpStatusCodeOf(a)
    let codeB = httpStatusCodeOf(b)
    if codeA > 0 or codeB > 0:
      result = cmp(codeA, codeB)
    else:
      result = cmp(txStatusOf(a).toLowerAscii(), txStatusOf(b).toLowerAscii())
  of cscDuration:
    result = cmp(a.durationMs, b.durationMs)
  of cscSize:
    result = cmp(a.responseSize, b.responseSize)
  of cscContract:
    result = cmp(txContractOf(a).toLowerAscii(), txContractOf(b).toLowerAscii())
  of cscCall:
    result = cmp(txCallOf(a).toLowerAscii(), txCallOf(b).toLowerAscii())
  of cscGas:
    result = cmp(txGasIntOf(a), txGasIntOf(b))
  of cscHash:
    result = cmp(txHashOf(a).toLowerAscii(), txHashOf(b).toLowerAscii())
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
