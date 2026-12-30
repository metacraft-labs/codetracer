# CodeTracer DAP Requests

<!-- cspell:words watchpoints -->

This document describes the Debug Adapter Protocol (DAP) requests that the
CodeTracer db-backend accepts, with emphasis on the custom `ct/*` commands.
For the base protocol and standard request shapes, see the DAP specification:
<https://microsoft.github.io/debug-adapter-protocol/specification>

Sources of truth in this repo:

- `src/db-backend/src/dap.rs`
- `src/db-backend/src/dap_server.rs`
- `src/db-backend/src/handler.rs`
- `src/db-backend/src/task.rs`
- `src/frontend/dap.nim`

## Standard DAP Requests (Supported)

These are standard DAP requests used by CodeTracer. They follow the upstream
spec and use the auto-generated DAP types in `src/db-backend/src/dap_types.rs`.

| Request | Arguments type | Response body | Notes |
| --- | --- | --- | --- |
| `initialize` | `InitializeRequestArguments` | `Capabilities` | Returns CodeTracer capabilities defined in `src/db-backend/src/dap.rs`, including `supportsDataBreakpoints: true`. |
| `launch` | `LaunchRequestArguments` | `{}` | Uses CodeTracer-specific launch fields (see type reference below). |
| `configurationDone` | none | `{}` | Signals that configuration is complete. |
| `setBreakpoints` | `SetBreakpointsArguments` | `SetBreakpointsResponseBody` | Clears and re-applies breakpoints each request. |
| `dataBreakpointInfo` | `DataBreakpointInfoArguments` | `{dataId, description, accessTypes, canPersist}` or `{dataId: null, description, refusalCode, refusal}` | The "can I watch this?" handshake. A watchable variable comes back with its name as the `dataId` and `accessTypes: ["write"]` — a recording does not record reads. Anything unwatchable comes back `dataId: null` with a closed-set refusal (see below). |
| `setDataBreakpoints` | `SetDataBreakpointsArguments` | `{breakpoints: [...]}` | Value-change watchpoints. Replace semantics like `setBreakpoints`: the request defines the whole set and an empty array clears it. Each entry is answered individually with `verified`, plus `refusalCode` / `refusal` when refused; only admitted entries are installed. |
| `threads` | `ThreadsArguments` | `ThreadsResponseBody` | Single-threaded model. |
| `stackTrace` | `StackTraceArguments` | `StackTraceResponseBody` | Uses db-backend call stack. |
| `scopes` | `ScopesArguments` | `ScopesResponseBody` | Standard variable scopes. |
| `variables` | `VariablesArguments` | `VariablesResponseBody` | Standard variables resolution. |
| `restart` | none | `{}` | Mapped to `ct/run-to-entry`; responds with an empty body (the DAP `RestartResponse`). |
| `stepIn` / `stepOut` / `next` / `continue` / `stepBack` / `reverseContinue` | `StepInArguments` etc. | `{}` | Emit `stopped`, `ct/complete-move`, and `output` events. |

### Data breakpoints are value-change watchpoints

`initialize` advertises `supportsDataBreakpoints: true`. That bit is load-bearing
rather than decorative: a conforming client greys out its "break on value change"
affordance unless it is set, so implementing the two commands without advertising
them would ship a feature no client offers.

A live debugger implements a data breakpoint with a hardware watch register that
traps on an access to an address. A recording has no CPU — what it has is the
value each variable held at each recorded step. So what these two commands honour
is a **value-change watchpoint**: `continue` stops at the first later step at
which the named variable's recorded value differs from the value it held before.

Everything the recording cannot support is refused through the closed set
`ct_data_breakpoints::DataBreakpointRefusal` (crate `libs/ct-data-breakpoints`),
which travels on the wire as an integer `refusalCode` in the 62xx block plus a
stable camelCase `refusal` token, so a client branches on the code and never on
the prose:

| Code | `refusal` | Meaning |
| --- | --- | --- |
| 6201 | `emptyDataId` | The `dataId` was empty or whitespace. |
| 6202 | `expressionNotAWatchableVariable` | Not a plain identifier. A recording indexes values by variable, so `obj.field`, `arr[0]`, `*ptr` and `counter + 1` cannot be watched. |
| 6203 | `accessTypeNotRecorded` | `read` / `readWrite` was asked for. Intrinsic to replay: a recording samples what a variable *held*, not that it was *read*, so `write` is the only access type a value table can answer. |
| 6204 | `conditionNotSupported` | A `condition` or `hitCondition` was supplied; the value-change scan has no evaluator, and honouring the request while ignoring the condition would stop in the wrong place. |
| 6205 | `variableNotInTrace` | A well-formed name this recording never captured. |
| 6206 | `backendLacksValueHistory` | This backend keeps no per-step value table — the MCR/emulator and recreator sessions, which already refuse `ct/load-history` for the same reason. |

The same `ct_data_breakpoints::verdict` function decides for the real backend
(`dap_handler::set_data_breakpoints`) and for the daemon's mock DAP backend, so a
test double cannot claim a capability the product lacks.

## Custom `ct/*` Requests

Many custom requests deliver their main payloads via custom events rather than
through the DAP response body. See handler implementations for the exact
response behavior per command.

| Request | Arguments | Response / Events |
| --- | --- | --- |
| `ct/load-locals` | `CtLoadLocalsArguments` | Response body `CtLoadLocalsResponseBody`. |
| `ct/update-table` | `UpdateTableArgs` | Emits `ct/updated-table` with `CtUpdatedTableResponseBody`. |
| `ct/event-load` | none | Emits `ct/updated-events` and `ct/updated-events-content`. |
| `ct/load-terminal` | none | Emits `ct/loaded-terminal`. |
| `ct/collapse-calls` | `CollapseCallsArgs` | Updates internal calltrace state; responds with an empty body (`success: false` for a call key no call has, or one that is not an integer). |
| `ct/expand-calls` | `CollapseCallsArgs` | Updates internal calltrace state; responds as `ct/collapse-calls` does, and refuses a `nonExpandedKind` that names no expansion (`Siblings`, `Calls`, `CallstackInternalChild`). |
| `ct/load-calltrace-section` | `CalltraceLoadArgs` | Emits `ct/updated-calltrace`. |
| `ct/calltrace-jump` | `Location` (must carry `rrTicks`) | Emits `stopped`, `ct/complete-move`, `output`. |
| `ct/event-jump` | `ProgramEvent` | Emits `stopped`, `ct/complete-move`, `output`. |
| `ct/load-history` | `LoadHistoryArg` | Emits `ct/updated-history`. |
| `ct/history-jump` | `Location` (must carry `rrTicks`) | Emits `stopped`, `ct/complete-move`, `output`, then responds with an empty body. |
| `ct/search-calltrace` | `CallSearchArg` | Emits `ct/calltrace-search-res`. |
| `ct/source-line-jump` | `SourceLocation` | Emits `stopped`, `ct/complete-move`, `output`. |
| `ct/source-call-jump` | `SourceCallJumpTarget` | Emits `stopped`, `ct/complete-move`, `output`, and may emit `ct/notification` on failure. |
| `ct/local-step-jump` | `LocalStepJump` | Emits `stopped`, `ct/complete-move`, `output`, then responds with an empty body. |
| `ct/tracepoint-toggle` | `TracepointId` | Emits `ct/updated-trace` (refreshes trace log), then responds with an empty body. |
| `ct/tracepoint-delete` | `TracepointId` | Emits `ct/updated-trace` (refreshes trace log), then responds with an empty body; an id with no trace table yet is refused. |
| `ct/trace-jump` | `ProgramEvent` | Emits `stopped`, `ct/complete-move`, `output`. |
| `ct/load-flow` | `CtLoadFlowArguments` | Emits `ct/updated-flow`. |
| `ct/run-to-entry` | none | Emits `stopped`, `ct/complete-move`, `output`, then responds with an empty body. |
| `ct/run-tracepoints` | `RunTracepointsArg` | Emits `ct/updated-trace` per tracepoint and `ct/tracepoint-results`, then responds with an empty body. |
| `ct/setup-trace-session` | `RunTracepointsArg` | Prepares trace tables; responds with an empty body. |
| `ct/load-asm-function` | `FunctionLocation` | Response body `Instructions`. |
| `ct/reverseStepIn` | none | Reverse step-in; emits `stopped`, `ct/complete-move`, `output`. |
| `ct/reverseStepOut` | none | Reverse step-out; emits `stopped`, `ct/complete-move`, `output`. |

### A jump payload must name a destination

`ct/history-jump` and `ct/calltrace-jump` both deserialise their arguments into
`task::Location`, and both navigate by **`rrTicks`** — `db.rs`'s `location_jump`
is `self.jump_to(StepId(location.rr_ticks.0))`, and nothing else in the payload
moves the debugger.

`Location` carries `#[serde(default)]` at container level, which makes
`serde_json::from_value::<Location>` succeed for *any* JSON object at all,
including one written against a completely different struct, returning a fully
zeroed location.  For most of `Location`'s uses that permissiveness is wanted —
it is deserialised from trace files and from the native backend, both of which
carry fields a given build may not know.  At a jump command it meant a payload
the backend could not read was a jump to **step 0** that answered `success`, and
a handler that cannot distinguish jump-to-step-500 from jump-to-step-0
(codetracer#698: every no-source "Jump back" and every origin-chain hop click).

Both commands therefore REFUSE a payload with no `rrTicks`, naming the fields
that were present instead — see `task::location_from_jump_arguments`.  Extra
fields are still accepted (`headless_session` sends `file`; the calltrace pane
sends `codeGeneration`), because the check is "does this name a destination",
not "is this exactly a `Location`".

## Custom Events

| Event | Body type | Notes |
| --- | --- | --- |
| `ct/updated-trace` | `TraceUpdate` | Tracepoint progress + trace log refresh. |
| `ct/updated-flow` | `FlowUpdate` | Flow preloader updates. |
| `ct/updated-history` | `HistoryUpdate` | History query results. |
| `ct/calltrace-search-res` | `Vec<Call>` | Search results for calltrace. |
| `ct/updated-events` | `Vec<ProgramEvent>` | First page of events. |
| `ct/updated-events-content` | `String` | Raw event log content. |
| `ct/updated-calltrace` | `CallArgsUpdateResults` | Calltrace chunk data. |
| `ct/updated-table` | `CtUpdatedTableResponseBody` | Table data for DataTables. |
| `ct/complete-move` | `MoveState` | Current location + flow reset hint. |
| `ct/loaded-terminal` | `Vec<ProgramEvent>` | Filtered stdout write events. |
| `ct/notification` | `Notification` | UI notification payload. |

## Type Reference (Custom)

Types live in `src/db-backend/src/task.rs` unless noted.

### LaunchRequestArguments (in `src/db-backend/src/dap.rs`)

| Field | Type | Notes |
| --- | --- | --- |
| `program` | `Option<String>` | Path to program (optional). |
| `traceFolder` | `Option<PathBuf>` | Folder with trace data. |
| `traceFile` | `Option<PathBuf>` | Single trace file path. |
| `rawDiffIndex` | `Option<String>` | Raw diff index payload. |
| `ctRRWorkerExe` | `Option<PathBuf>` | RR worker executable. |
| `restoreLocation` | `Option<Location>` | Restore UI to a saved location. |
| `pid` | `Option<u64>` | Attach pid (if applicable). |
| `cwd` | `Option<String>` | Working directory. |
| `noDebug` | `Option<bool>` | DAP standard noDebug flag. |
| `__restart` | `Option<Value>` | DAP restart payload passthrough. |
| `name` | `Option<String>` | Session name. |
| `request` | `Option<String>` | DAP request name. |
| `type` | `Option<String>` | DAP adapter type. |
| `__sessionId` | `Option<String>` | VS Code session id. |
| `hostSourceReads` | `Option<bool>` | Whether the session may read a recorded source where its path points on the machine that replays it. Only `true` allows it; `false` or no value limits every source the session shows (the `source` request, line text, flow, function locations) to the recording's own copies: the sources the container bundles and the trace folder's `files/`, read inside that folder, where a `files` that is a link, or a link inside it, is not followed. Send `true` only for a recording made on this machine, or for a `program` this server records live. A `source` request it refuses fails with `sourceOrigin: "unavailable"` and a message that says host source reads are off. The CodeTracer daemon always sends the field. A replay server running in a browser reads only the recording's copies, whatever the field says. |

### CtLoadLocalsArguments

| Field | Type | Notes |
| --- | --- | --- |
| `rrTicks` | `i64` | Step id / rr tick to sample. |
| `countBudget` | `i64` | Budget for value expansion. |
| `minCountLimit` | `i64` | Minimum expansion limit. |
| `lang` | `String` | The language's wire name (`Lang::wire_name`: `"c"`, `"leo"`, `"javascript"`, ...), decoded through `ct-lang`'s `lang_wire` adapter. A bare integer (the enum ordinal this field used to carry) is refused; an unknown name is refused and named. Since LRS-1. |
| `watchExpressions` | `Vec<String>` | User-entered watch expressions. See below. |
| `depthLimit` | `i64` | `-1` means no depth limit. |

#### Watch expressions

There is no separate `evaluate` route — watches ride this request, and each
one produces **exactly one** row in `locals`, marked with `value.isWatch`.
There is no arm in which a watch produces nothing: a watch that cannot be
answered comes back as a `Value` of kind `Error` whose `msg` is the reason,
which every frontend already renders as the row's text.

What can be evaluated against a recording is *navigation of recorded
values*, not computation:

| Expression | Meaning |
| --- | --- |
| `total` | a name recorded at this step |
| `p.x` | a named field of a recorded struct |
| `xs[2]` | a positional element of a recorded sequence, tuple or struct |
| `board[1].row` | any chain of the two |

Anything else is refused with a stated reason. `x + y` is refused because
the sum was never recorded and a replay cannot compute it. Indices must be
literal; a reference is followed transparently.

Watch rows are appended **after** the locals are sorted and deduplicated,
so a watch naming the same thing as a local yields two rows — the local and
the watch answer — rather than one of them replacing the other.

Implementation: `src/db-backend/src/watch_expression.rs`. It deliberately
does not use `tracepoint_interpreter`, which is gated behind the
`syntax-highlight` feature that the browser (wasm) engine is built without.

### CtLoadLocalsResponseBody

| Field | Type |
| --- | --- |
| `locals` | `Vec<Variable>` |

### Variable

| Field | Type |
| --- | --- |
| `expression` | `String` |
| `value` | `Value` |
| `address` | `i64` |

`Value.isWatch` is `true` when the row answers a `watchExpressions` entry
rather than reporting a recorded local.

### CtLoadFlowArguments

| Field | Type |
| --- | --- |
| `flowMode` | `FlowMode` |
| `location` | `Location` |

### FlowMode

| Variant | Value |
| --- | --- |
| `Call` | `0` |
| `Diff` | `1` |

### UpdateTableArgs

| Field | Type | Notes |
| --- | --- | --- |
| `tableArgs` | `TableArgs` | DataTables server-side args. |
| `selectedKinds` | `[bool; 14]` | Event kind filter. |
| `isTrace` | `bool` | Trace vs record table. |
| `traceId` | `usize` | Tracepoint id. |

### TableArgs

DataTables server-side parameters:
<https://datatables.net/manual/server-side>

| Field | Type |
| --- | --- |
| `columns` | `Vec<UpdateColumns>` |
| `draw` | `usize` |
| `length` | `usize` |
| `order` | `Vec<OrdValue>` |
| `search` | `SearchValue` |
| `start` | `usize` |

### CtUpdatedTableResponseBody

| Field | Type |
| --- | --- |
| `tableUpdate` | `TableUpdate` |

### CalltraceLoadArgs

| Field | Type |
| --- | --- |
| `location` | `Location` |
| `startCallLineIndex` | `GlobalCallLineIndex` |
| `depth` | `usize` |
| `height` | `usize` |
| `rawIgnorePatterns` | `String` |
| `autoCollapsing` | `bool` |
| `optimizeCollapse` | `bool` |
| `renderCallLineIndex` | `usize` |

### CollapseCallsArgs

| Field | Type |
| --- | --- |
| `callKey` | `String` |
| `nonExpandedKind` | `CalltraceNonExpandedKind` |
| `count` | `i64` |

### Location

| Field | Type |
| --- | --- |
| `path` | `String` |
| `line` | `i64` |
| `functionName` | `String` |
| `highLevelPath` | `String` |
| `highLevelLine` | `i64` |
| `highLevelFunctionName` | `String` |
| `lowLevelPath` | `String` |
| `lowLevelLine` | `i64` |
| `rrTicks` | `RRTicks` |
| `functionFirst` | `i64` |
| `functionLast` | `i64` |
| `event` | `i64` |
| `expression` | `String` |
| `offset` | `i64` |
| `error` | `bool` |
| `callstackDepth` | `usize` |
| `originatingInstructionAddress` | `i64` |
| `key` | `String` |
| `globalCallKey` | `String` |
| `expansionParents` | `Vec<usize>` |
| `missingPath` | `bool` |

### ProgramEvent

| Field | Type |
| --- | --- |
| `kind` | `EventLogKind` |
| `content` | `String` |
| `rrEventId` | `usize` |
| `highLevelPath` | `String` |
| `highLevelLine` | `i64` |
| `metadata` | `String` |
| `bytes` | `usize` |
| `stdout` | `bool` |
| `directLocationRRTicks` | `i64` |
| `tracepointResultIndex` | `i64` |
| `eventIndex` | `usize` |
| `base64Encoded` | `bool` |
| `maxRRTicks` | `i64` |

### FunctionLocation

| Field | Type |
| --- | --- |
| `path` | `String` |
| `name` | `String` |
| `key` | `String` |
| `forceReload` | `bool` |

### SourceLocation

| Field | Type |
| --- | --- |
| `path` | `String` |
| `line` | `usize` |

### SourceCallJumpTarget

| Field | Type |
| --- | --- |
| `path` | `String` |
| `line` | `usize` |
| `token` | `String` |

### CallSearchArg

| Field | Type |
| --- | --- |
| `value` | `String` |

### LoadHistoryArg

| Field | Type |
| --- | --- |
| `expression` | `String` |
| `location` | `Location` |
| `isForward` | `bool` |

### TracepointId

| Field | Type |
| --- | --- |
| `id` | `usize` |

### TraceSession

A `Tracepoint` and a `Stop` carry **no `lang` field** since LRS-1: the one
each used to have was the `Lang` ordinal, never read by the backend (which
takes the language from each stop's path) and never set by it. A request
that still sends the key is tolerated and the key ignored.

| Field | Type |
| --- | --- |
| `tracepoints` | `Vec<Tracepoint>` |
| `found` | `Vec<Stop>` |
| `lastCount` | `usize` |
| `results` | `HashMap<i64, Vec<Stop>>` |
| `id` | `usize` |

### RunTracepointsArg

| Field | Type |
| --- | --- |
| `session` | `TraceSession` |
| `stopAfter` | `i64` |

### LocalStepJump

| Field | Type |
| --- | --- |
| `path` | `String` |
| `line` | `i64` |
| `stepCount` | `i64` |
| `iteration` | `i64` |
| `firstLoopLine` | `i64` |
| `rrTicks` | `i64` |
| `reverse` | `bool` |

### Instructions (Response)

| Field | Type |
| --- | --- |
| `address` | `usize` |
| `instructions` | `Vec<Instruction>` |
| `error` | `String` |
