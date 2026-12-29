# codetracer

CodeTracer Trace Query API.

Navigate, inspect, and analyze recorded program executions.

Programmatic Python SDK for opening recorded `.ct` traces, stepping forward and backward through execution, evaluating expressions, querying Omniscience Flow values, walking backward `OriginChain` provenance, and generating token-budgeted recording digests. Pre-bound as `trace` inside `session-manager trace exec` and the MCP `exec_script` tool.

## `Trace`

```python
class Trace
```

Handle for a single recorded program execution. Instances are normally created via `open_trace` rather than by calling the constructor directly. The trace maintains a current position (file, line, column, ticks) that is updated by navigation methods. The position is available through the `location` and `ticks` properties.

## `Trace.location`

```python
def location() -> Location
```

Current execution location (path, line, column). Updated automatically by navigation methods such as `step_over`, `goto_ticks`, etc.

## `Trace.ticks`

```python
def ticks() -> int
```

Current execution timestamp (rr ticks). The ticks value is the current thread's rr tick count: a counter of retired conditional branches (approximated in rr's soft-counter mode) that never decreases as execution moves forward. It does not identify a single stop: consecutive stops with no counted branch between them, often several lines, share one value. `goto_ticks` returns to the earliest point that has it.

## `Trace.source_files`

```python
def source_files() -> list[str]
```

Source files present in the trace. Returns the list of source file paths that were captured when the trace was recorded. These paths can be passed to `read_source` to retrieve file contents.

## `Trace.total_events`

```python
def total_events() -> int
```

Total number of events in the trace. Events include I/O operations (stdout/stderr), signals, and other observable side effects.

## `Trace.language`

```python
def language() -> str
```

Detected source language of the traced program. Examples: `"nim"`, `"rust"`, `"c"`, `"go"`.

## `Trace.step_over`

```python
def step_over() -> Location
```

Step to the next line (over function calls).

## `Trace.step_in`

```python
def step_in() -> Location
```

Step into the next function call.

## `Trace.step_out`

```python
def step_out() -> Location
```

Step out of the current function.

## `Trace.step_back`

```python
def step_back() -> Location
```

Step backwards one line.

## `Trace.reverse_step_in`

```python
def reverse_step_in() -> Location
```

Reverse step into.

## `Trace.reverse_step_out`

```python
def reverse_step_out() -> Location
```

Reverse step out.

## `Trace.continue_forward`

```python
def continue_forward() -> Location
```

Continue forward until breakpoint or end of trace.

## `Trace.continue_reverse`

```python
def continue_reverse() -> Location
```

Continue reverse until breakpoint or start of trace.

## `Trace.goto_ticks`

```python
def goto_ticks(ticks: int) -> Location
```

Jump to a specific execution point by ticks. On an rr recording the replay goes to the first point at which the current thread's tick count equals `ticks`, and `ticks` then reads `ticks` (one more when the instruction there is itself a counted branch: after the seek the debugger is resynchronised with one instruction step). Since consecutive stops can share a tick value (see `ticks`), that point can be lines before the stop the value was read at, and can be in code without source (`location.line == 0`).

## `Trace.goto_geid`

```python
def goto_geid(geid: int) -> Location
```

Jump to the event with global event id `geid` in a native recording. A geid is the recorder's global event id: the `ct.mcr.geid` a span marker carries and the `geid` parameter of a dive-in link. The replay stops right after that event (after a span marker, right after the recorder call that wrote it), and `location`, `locals`, `evaluate` and `stack_trace` describe the program there. A geid behind the current position replays from the recording's start, so geids can be visited in any order. The forward steps and `continue_forward` execute the program from the restored position; the reverse steps (`step_back`, `reverse_step_in`, `reverse_step_out`) raise `NavigationError` naming `E0C`, as the replay of these recordings does not execute backward. It wraps the backend's `ct/seek-to-geid` request and is available for native (MCR) recordings only.

## `Trace.current_location`

```python
def current_location() -> Location
```

Return the source location at the current execution point. Equivalent to reading the `location` property.

## `Trace.locals`

```python
def locals(depth: int = 3, count_budget: int = 3000) -> list[Variable]
```

Return the local variables at the current execution point. Sends `ct/py-locals` to the daemon, which translates it to `ct/load-locals` on the backend. Variables are returned with their children expanded up to `depth` levels.

## `Trace.evaluate`

```python
def evaluate(expression: str) -> str
```

Evaluate `expression` in the current scope. Sends `ct/py-evaluate` to the daemon, which translates it to the DAP `evaluate` command on the backend.

## `Trace.value_origin`

```python
def value_origin(expression: str, step: Optional[int] = None, frame: Optional[int] = None, max_hops: int = 16, lazy: bool = False, continuation_token: Optional[str] = None) -> OriginChain
```

Walk the backward dataflow chain for `expression`. Sends a `ct/py-origin-chain` request to the daemon, which forwards it to the backend's `ct/originChain` handler. The backward search follows trivial copies / parameter passes / return captures / field-or-index accesses until it hits a computational expression, a literal, a parameter at the recording boundary, or another terminator (see spec §4.1).

## `Trace.stack_trace`

```python
def stack_trace() -> list[Frame]
```

Return the full call stack at the current execution point. Sends `ct/py-stack-trace` to the daemon, which translates it to the DAP `stackTrace` command on the backend.

## `Trace.current_frame`

```python
def current_frame() -> Frame
```

Return the topmost call frame at the current execution point. This is a convenience method equivalent to `stack_trace()[0]`.

## `Trace.backtrace`

```python
def backtrace() -> list[Frame]
```

Return the full call stack at the current execution point. Alias for `stack_trace`.

## `Trace.processes`

```python
def processes() -> list[Process]
```

List processes in the trace. Multi-process traces contain multiple recorded processes. Single-process traces return a list with exactly one entry. Sends `ct/py-processes` to the daemon, which queries the backend for the list of recorded processes.

## `Trace.select_process`

```python
def select_process(process_id: int) -> None
```

Switch to a different process in a multi-process trace. After calling this method, all subsequent navigation and query methods (`step_over`, `locals`, `evaluate`, etc.) operate on the selected process. For single-process traces this is a no-op: the only process is already selected. Sends `ct/py-select-process` to the daemon, which issues a `ct/select-replay` command to the backend.

## `Trace.add_breakpoint`

```python
def add_breakpoint(path: str, line: int) -> int
```

Set a breakpoint at the given source location. The daemon translates this into a DAP `setBreakpoints` command containing all breakpoints for the affected file, and waits for the backend to say whether the breakpoint actually bound. A returned ID therefore means the breakpoint is live in the replay engine, not merely that the request was accepted. If the backend cannot place it — most commonly because `path` is not one of the paths the trace recorded — this raises rather than handing back an ID for a breakpoint that would never be hit. (It used to return an ID regardless; the following `continue_forward` then ran to the end of the trace and raised `StopIteration` with nothing to explain why.) Note that binding is per `file`, not per line: a line inside a recorded file that no recorded step ever reached binds successfully and simply never fires.

## `Trace.remove_breakpoint`

```python
def remove_breakpoint(bp_id: int) -> None
```

Remove a previously set breakpoint by its ID.

## `Trace.add_watchpoint`

```python
def add_watchpoint(expression: str) -> int
```

Set a watchpoint that triggers when the expression's value changes. The daemon translates this into a DAP `setDataBreakpoints` command, and waits for the backend to say whether the watchpoint was accepted. A returned ID therefore means the backend accepted the watchpoint, not merely that the request was sent. (It used to return an ID regardless; the following `continue_forward` then ran to the end of the trace and raised `StopIteration` with nothing to explain why.) **What a watchpoint means over a recording.** A live debugger implements one with a hardware watch register that traps on a write to an address. A recording has no CPU — what it has is the value each variable held at each recorded step. So this is a **value-change watchpoint**: the next `continue_forward` stops at the first later step at which `expression`'s recorded value differs from the value it held before. Coming into scope is not a change, and a step that does not record the variable leaves the watch undisturbed. **What cannot be watched.** The backend refuses these, each with a distinct reason carried on the `TraceError`: * Anything that is not a plain variable name. A recording indexes values by variable, not by address or expression, so `obj.field`, `arr[0]`, `*ptr` and `counter + 1` cannot be watched. Reads. A recording samples what a variable `held`; it does not record that a value was `read`, and a read leaves no trace in the data to recover. Only value changes (writes) can be answered. Conditions. `add_breakpoint` supports them; the value-change scan does not yet, and honouring the request while ignoring the condition would stop in the wrong place with nothing to say so. Variables this recording never captured. Recordings held by a backend with no per-step value table — MCR/emulator and recreator traces. Materialized recordings (the Python/Ruby/Noir DB backends) are the ones that support watchpoints.

## `Trace.remove_watchpoint`

```python
def remove_watchpoint(wp_id: int) -> None
```

Remove a previously set watchpoint by its ID.

## `Trace.add_tracepoint`

```python
def add_tracepoint(path: str, line: int, expression: str) -> int
```

Add a tracepoint that evaluates an expression each time execution passes through the given line. Tracepoints provide printf-style debugging without recompilation: evaluate custom expressions at any line across the entire recorded execution. The expression language supports `log(expr, ...)`, variables, field access, arithmetic, and conditionals. No evaluation happens until `run_tracepoints` is called.

## `Trace.remove_tracepoint`

```python
def remove_tracepoint(tp_id: int) -> None
```

Remove a previously set tracepoint by its ID.

## `Trace.run_tracepoints`

```python
def run_tracepoints(limit = _REQUIRED, stop_after = None) -> list
```

Execute all active tracepoints across the trace. Replays the recorded execution, evaluating every active tracepoint at each matching line, until `limit` hits were collected.

## `Trace.value_trace`

```python
def value_trace(path: str, line: int, mode: str = 'call') -> ValueTrace
```

Return value-trace (omniscience) data for a code location. Shows all variable values across execution of a function or line. This is CodeTracer's signature feature.

## `Trace.flow`

```python
def flow(path: str, line: int, mode: str = 'call') -> ValueTrace
```

Return value-trace data for a code location. .. deprecated:: Use `value_trace` instead. This method is retained as an alias for backwards compatibility and will be removed in a future release.

## `Trace.loops`

```python
def loops() -> list[Loop]
```

Return all detected loops in the trace. .. note:: Not yet implemented -- will be available in a later milestone.

## `Trace.calltrace`

```python
def calltrace(start: int = 0, count: int = 50, depth: int = 10) -> list[Call]
```

Return a section of the call trace. Sends `ct/py-calltrace` to the daemon, which translates it to `ct/load-calltrace-section` on the backend.

## `Trace.search_calltrace`

```python
def search_calltrace(query: str, limit: int = 100) -> list[Call]
```

Search the call trace for functions matching `query`. Sends `ct/py-search-calltrace` to the daemon, which translates it to `ct/search-calltrace` on the backend.

## `Trace.events`

```python
def events(start: int = 0, count: int = 100, type_filter: Optional[str] = None, search: Optional[str] = None) -> list[Event]
```

Return recorded trace events. Sends `ct/py-events` to the daemon, which translates it to `ct/event-load` on the backend.

## `Trace.terminal_output`

```python
def terminal_output(start_line: int = 0, end_line: int = -1) -> str
```

Return the recorded terminal (stdout) output. Sends `ct/py-terminal` to the daemon, which translates it to `ct/load-terminal` on the backend.

## `Trace.read_source`

```python
def read_source(path: str) -> str
```

Read the content of a source file from the trace. Sends `ct/py-read-source` to the daemon, which translates it to a DAP `source` request on the backend. Unless the trace was opened with `host_source_reads=True`, only the recording's own copy of the file is read; a file it carries no copy of is refused.

## `Trace.calls`

```python
def calls(function_name: Optional[str] = None) -> list[Call]
```

Return recorded function calls. Convenience wrapper around `calltrace` and `search_calltrace`.

## `Trace.process_info`

```python
def process_info() -> Process
```

Return metadata about the recorded process. .. note:: Not yet implemented -- will be available in a later milestone.

## `Trace.memory_diff`

```python
def memory_diff(event_a: int, event_b: int, max_diffs: int = 16) -> MemoryDiffResult
```

Diff two `evMemorySnapshot` events captured by MCR. MCR's MW47 producer (`ct_interpose` on Windows) emits an `evMemorySnapshot` event into the calling thread's per-thread ring at every event boundary when `CT_MEMORY_SNAPSHOT_AT_EVENT=1` is set at recording time. The event carries page-granularity `xxh64` hashes of every writable region in the process. This method asks the daemon to compute the page-by-page diff between snapshot `event_a` and snapshot `event_b` (referenced by Global Event ID). It also scans every snapshot in the open interval `(event_a, event_b]` for the `earliest` one whose page hashes diverge from snapshot A — returned as `MemoryDiffResult.first_divergence_event_geid`. Agents binary- search on this field to localise the exact event boundary at which the missing-capture surface fired. See also: `examples/mcr_memory_diff_bisect.py` for a worked binary-search agent script, and the spec for the agentic cascade-peeling workflow in `codetracer-specs/Planned-Features/CodeTracer-MCP-Server.md`. Per `feedback_mcr_divergence_is_a_bug`: this primitive is diagnostic-only. It surfaces divergence; it must NEVER be used to normalise it away.

## `Trace.memory_diff_record_vs_replay`

```python
def memory_diff_record_vs_replay(replay_snapshot_path: Union[str, Path], geid: int, max_diffs: int = 16) -> MemoryDiffResult
```

Diff the recorded memory snapshot at `geid` against the replayer's single-shot snapshot at the same GEID (MW47 Phase 3). Use this when you need to localise where the replay diverges from the recording, NOT where two snapshots inside a single recording diverge (that's `memory_diff`). The Phase 3 wire produces ONE matched pair per call: the recorded `evMemorySnapshot` event at `geid` plus the replayer's standalone snapshot file written by `CT_REPLAY_SNAPSHOT_AT_GEID=geid`. `Setup`: record the program with `CT_MEMORY_SNAPSHOT_AT_GEID=N`; replay it with the verify harness and `CT_REPLAY_SNAPSHOT_AT_GEID=N` plus `CT_REPLAY_SNAPSHOT_OUT_PATH=<some path>`; then call this method with the same `N` and the same `<some path>`. The worked example `examples/mcr_record_vs_replay_bisect.py` shows the full binary search. `Algorithm` (the user's 2026-06-01 description, verbatim): > "We can do something like binary search. Capture snapshot at > event X. If the snapshots differ, look for divergence earlier. > If the snapshots are the same, look later." Each iteration re-records + re-replays at the new midpoint, then calls this method; the agent halves the search window until the first divergent GEID is pinned. **CLR non-determinism caveat**: if successive recordings produce diverging event streams (e.g. a CLR fixture whose JIT scheduling introduces a different GEID for "the same logical operation" across runs), the bisect may not converge — the agent can spot this by watching whether the diff at the same GEID changes between adjacent iterations. Per `feedback_mcr_divergence_is_a_bug`: this is diagnostic-only. Surface divergence; NEVER normalise it away.

## `Trace.digest`

```python
def digest(question: Optional[str] = None, focus: Optional[str] = None, budget_tokens: int = 1500, fmt: str = 'text')
```

Summarise this recording within `budget_tokens`. Returns a `codetracer.digest.Digest`: `.text` to read, `.to_json()` to parse. `question` ranks the sections and may name a focus; `focus` is `function:<name>`, `line:<path>:<line>` or `variable:<name>`. Raises `ValueError` for a budget outside 200..8000 or a malformed focus.

## `Trace.failure_path`

```python
def failure_path(symptom: Optional[dict] = None, max_hops: int = 12, budget_tokens: int = 1500)
```

Trace a symptom back to its cause. `symptom` is `{"kind": "error", "index": 0}` (the default), `{"kind": "value", "path": ..., "line": ..., "variable": ..., "hit": 1}` or `{"kind": "output", "text": ...}`. Returns a `codetracer.failure_path.FailurePath` with `.hops`, `.root_candidates`, `.text` and `.to_json()`. Raises `ValueError` when the symptom cannot be resolved.

## `Trace.close`

```python
def close() -> None
```

Release resources associated with this trace. Sends `ct/close-trace` to the daemon and closes the socket.

## `open_trace`

```python
def open_trace(path: Union[str, Path], daemon_socket: Optional[Union[str, Path]] = None, host_source_reads: bool = False, daemon_fd: Optional[int] = None) -> Trace
```

Open a recorded trace for inspection. Connects to the daemon, sends `ct/open-trace`, and returns a `Trace` handle with the initial execution position already populated.

## `Location`

```python
class Location
```

A source-code location (path, line, optional column).

## `Variable`

```python
class Variable
```

A captured variable value at a specific point in execution.

## `Frame`

```python
class Frame
```

A single call-frame on the execution stack.

## `FlowStep`

```python
class FlowStep
```

One step in a value trace (a single executed source line). Each step captures the variable state before and after execution of the line, along with loop context (which loop iteration the step belongs to, if any).

## `Flow`

```python
class Flow
```

A value trace: a contiguous sequence of executed steps with variable values. Value trace (omniscience) is CodeTracer's signature feature: it shows all variable values across execution of a function or a specific line.

## `Loop`

```python
class Loop
```

A detected loop in the execution trace.

## `Call`

```python
class Call
```

A recorded function/method call.

## `Event`

```python
class Event
```

A trace event (e.g. stdout output, stderr output, signal).

## `Process`

```python
class Process
```

A process in a multi-process trace. Multi-process traces contain multiple recorded processes that can be individually selected and queried. Single-process traces expose exactly one `Process` entry.

## `MemoryDiffResult`

```python
class MemoryDiffResult
```

Result of `Trace.memory_diff`. Reports the writable-memory pages whose page hash differs between two `evMemorySnapshot` events in the trace and — crucially for the cascade-peeling workflow — the GEID of the `earliest` snapshot between the two endpoints whose hashes diverge from snapshot A. Agents binary-search on `first_divergence_event_geid` to localise the precise event boundary at which the missing-capture surface fired. See also: `feedback_mcr_divergence_is_a_bug` (no slight divergence is tolerable; the diff is the diagnostic, never a normaliser).

## `MemoryPageDiff`

```python
class MemoryPageDiff
```

A single page that differs between two memory snapshots. Returned inside `MemoryDiffResult.diffs` when `Trace.memory_diff` finds writable-memory differences between two `evMemorySnapshot` events captured by MCR's MW47 producer (`ct_interpose/src/ct_interpose/recording/memory_snapshot_windows.nim`).

## `OriginChain`

```python
class OriginChain
```

The full origin chain returned by `ct/originChain`. See spec §4.1 for the wire-side type definition. Instances are immutable; iterate over `hops` to walk the chain.

## `OriginChain.from_wire`

```python
def from_wire(data: dict) -> OriginChain
```

Parse a JSON dict (the DAP response `body`) into a chain. The wire shape is camelCase and matches the rendering of `db_backend::task::OriginChain`. Missing fields fall back to sensible defaults so this method accepts both fully-populated responses and stub fixtures used in unit tests.

## `OriginChain.hop_count`

```python
def hop_count() -> int
```

## `OriginChain.to_text`

```python
def to_text() -> str
```

Render the chain in the ASCII layout from spec §3.2. Newest hop first; each hop emits two lines (location + source text); the terminator is the final row. This is what the CLI produces when invoked with `--format text`.

## `OriginChain.to_markdown`

```python
def to_markdown() -> str
```

Render the chain as a GitHub-friendly markdown report.

## `OriginHop`

```python
class OriginHop
```

One hop in a value-origin chain — mirrors `db_backend::task::OriginHop`.

## `OriginHop.from_wire`

```python
def from_wire(data: dict) -> OriginHop
```

## `OperandSnapshot`

```python
class OperandSnapshot
```

One operand value sampled at a Computational hop. Mirrors `db_backend::task::OperandSnapshot`. `value` is rendered by `Trace._value_str`-equivalent logic at parse time so callers don't have to know about the wire's nested `ValueRecordWithType` envelope.

## `OperandSnapshot.from_wire`

```python
def from_wire(data: dict) -> OperandSnapshot
```

## `FrameTransition`

```python
class FrameTransition
```

Per-hop frame-transition descriptor.

## `FrameTransition.from_wire`

```python
def from_wire(data: dict) -> FrameTransition
```

## `Terminator`

```python
class Terminator
```

Closed terminator descriptor surfaced in `OriginChain.terminator`.

## `Terminator.from_wire`

```python
def from_wire(data: dict) -> Terminator
```

## `OriginMetrics`

```python
class OriginMetrics
```

Per-chain budget metrics.

## `OriginMetrics.from_wire`

```python
def from_wire(data: Optional[dict]) -> OriginMetrics
```

## `OriginKind`

```python
class OriginKind
```

Per-hop classification — mirrors `db_backend::task::OriginKind`.

## `TerminatorKind`

```python
class TerminatorKind
```

Why the backward search stopped — mirrors `db_backend::task::TerminatorKind`.

## `FrameTransitionKind`

```python
class FrameTransitionKind
```

Whether a hop crosses `into` a callee or out of one.

## `TraceError`

```python
class TraceError
```

Base exception for all CodeTracer trace operations.

## `TraceNotFoundError`

```python
class TraceNotFoundError
```

Raised when the requested trace does not exist or cannot be opened.

## `NavigationError`

```python
class NavigationError
```

Raised when a navigation operation is invalid. Examples include stepping past the end of the trace, seeking to an invalid step index, or requesting a frame that does not exist.

## `ExpressionError`

```python
class ExpressionError
```

Raised when an expression cannot be evaluated in the current context. This may happen because the expression references variables that are not in scope, contains syntax errors, or the backend reports an evaluation failure.
