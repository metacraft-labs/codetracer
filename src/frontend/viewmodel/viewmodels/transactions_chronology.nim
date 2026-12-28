## viewmodels/transactions_chronology.nim
##
## The on-chain transactions table of the unified Chronology: the lean
## `Transactions` preset (`cpTransactions`), its typed sortable columns
## (`# | Contract | Call | Status | Gas | Hash`) and how a transaction reads in
## the mixed stream. The full Event Log shows the same table when it is
## narrowed to the `tx` category or schema.
##
## A front end that wants it IMPORTS THIS MODULE: the import registers the
## table (`registerChronologyTable`). It stands outside the embeddable SDK's
## import graph on purpose. The SDK is a debugger over a trace and knows no
## transaction, so neither `codetracer_embed` nor anything that facade reaches
## may import it; `ci/test/sdk-facade-boundary.sh` is what says so.

{.used.} # a front end may import it for the registration alone

import std/[options, strutils]
import ../store/[types, replay_data_store]
import ./event_log_vm
import ./nim_display

const
  cpTransactions* = ChronologyPreset("transactions")
    ## Lean preset narrowed to schema "tx"
  cdmTxTable* = ChronologyDisplayMode("cdmTxTable")
    ## Typed sortable Tx columns: # | Contract | Call | Status | Gas | Hash
  cscContract = ChronologySortCol("contract")
  cscCall = ChronologySortCol("call")
  cscGas* = ChronologySortCol("gas")
  cscHash = ChronologySortCol("hash")

  TxTypedColumns: array[6, ChronologyColumn] = [
    (cscIndex,    "#",        "ct-chron-col-id"),
    (cscContract, "Contract", "ct-chron-col-contract"),
    (cscCall,     "Call",     "ct-chron-col-call"),
    (cscStatus,   "Status",   "ct-chron-col-status"),
    (cscGas,      "Gas",      "ct-chron-col-gas"),
    (cscHash,     "Hash",     "ct-chron-col-hash"),
  ]

  TxStatusFilterOptions = {
    "":         "Status: All",
    "ok":       "OK",
    "reverted": "Reverted",
    "pending":  "Pending",
    "error":    "Error",
  }

func formatGas(raw: string): string =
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

func txContractOf(row: EventLogRow): string =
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

func txStatusToneOf(row: EventLogRow): string =
  if row.isOpen:
    return "warning"
  if row.statusTone.len > 0:
    return row.statusTone
  let lower = txStatusOf(row).toLowerAscii()
  if "revert" in lower or "fail" in lower or "err" in lower: "error"
  elif "pend" in lower or "warn" in lower: "warning"
  else: "success"

func txGasRawOf(row: EventLogRow): string =
  rowFieldAny(row, ["tx.gas", "tx.fee", "gas"])

func txGasIntOf(row: EventLogRow): int64 =
  parseLeadingInt(txGasRawOf(row))

func txGasDisplayOf*(row: EventLogRow): string =
  let g = formatGas(txGasRawOf(row))
  if g.len > 0: g else: "—"

func txHashOf(row: EventLogRow): string =
  rowFieldAny(row, ["tx.hash", "hash"])

func txHashDisplayOf(row: EventLogRow): string =
  let h = txHashOf(row)
  if h.len > 0: abbreviateHex(h, 6, 4) else: "—"

# ---------------------------------------------------------------------------
# The table, as the Chronology asks for it
# ---------------------------------------------------------------------------

func txCells(row: EventLogRow): seq[ChronologyCell] =
  let contract = txContractOf(row)
  let call = txCallOf(row)
  @[
    ChronologyCell(text: abbreviateHex(contract, 6, 4), hover: some(contract)),
    ChronologyCell(text: call, hover: some(call)),
    ChronologyCell(text: txStatusOf(row), tone: some(txStatusToneOf(row))),
    ChronologyCell(text: txGasDisplayOf(row)),
    ChronologyCell(text: txHashDisplayOf(row), hover: some(txHashOf(row))),
  ]

func txBodySummary(row: EventLogRow): string =
  ## `executeBatch(0x9f..2a)`: the call, and the contract unless it says so.
  let call = txCallOf(row)
  let contract = txContractOf(row)
  if contract.len > 0 and contract != "—" and contract notin call:
    call & "(" & abbreviateHex(contract, 4, 2) & ")"
  else:
    call

func txStatus(row: EventLogRow): tuple[text, tone: string] =
  (txStatusOf(row), txStatusToneOf(row))

func txMetric(row: EventLogRow): string =
  formatGas(txGasRawOf(row))

func txMatchesStatus(row: EventLogRow; bucket: string): bool =
  let st = txStatusOf(row).toLowerAscii()
  case bucket
  of "ok": st == "ok" or "success" in st or "confirm" in st
  of "reverted": "revert" in st
  of "pending": "pend" in st or row.isOpen
  of "error": "err" in st or "fail" in st or "revert" in st
  else: bucket in st

func txCompare(a, b: EventLogRow; col: ChronologySortCol): int =
  if col == cscContract:
    cmp(txContractOf(a).toLowerAscii(), txContractOf(b).toLowerAscii())
  elif col == cscCall:
    cmp(txCallOf(a).toLowerAscii(), txCallOf(b).toLowerAscii())
  elif col == cscGas:
    cmp(txGasIntOf(a), txGasIntOf(b))
  elif col == cscHash:
    cmp(txHashOf(a).toLowerAscii(), txHashOf(b).toLowerAscii())
  else:
    0

registerChronologyTable(ChronologyTypedTable(
  preset: cpTransactions,
  displayMode: cdmTxTable,
  title: "Transactions",
  schema: "tx",
  categories: {ccTx},
  columns: @TxTypedColumns,
  statusOptions: @TxStatusFilterOptions,
  searchPlaceholder: "Find contract, call, or hash...",
  countNouns: ("transaction", "transactions"),
  emptyText: "No on-chain transactions match the current filter.",
  linePrefix: "TX ",
  cells: txCells,
  bodySummary: txBodySummary,
  status: txStatus,
  metric: txMetric,
  matchesStatus: txMatchesStatus,
  compare: txCompare))
