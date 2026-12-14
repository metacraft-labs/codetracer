"""Failure Path: the backward chain from a symptom to where it went wrong.

From a symptom — the recording's error, a wrong value at a line, or a
wrong line of output — :func:`failure_path` assembles:

* ``symptom``: the failing moment itself;
* ``data`` hops: where each value the symptom depends on came from
  (:meth:`Trace.value_origin`);
* ``control`` hops: the branch, loop or guard condition executed in the
  same call before a hop, with its identifiers' values then;
* ``call`` hops: the callers at the symptom;
* ``root`` hops: where each value chain ends.

and ranks ``root_candidates``.  It composes existing queries only.  The
contract and algorithm are codetracer-pm
``spec/Agent-Tooling/Recording-Digests-and-Failure-Path.md`` §3.
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from typing import Any, Optional

from codetracer.digest import (
    DEFAULT_BUDGET,
    EventFact,
    check_budget,
    display_name,
    elide,
    estimate_tokens,
    failure_signal,
    short_path,
)

DEFAULT_MAX_HOPS = 12
MAX_MAX_HOPS = 40
MAX_VARIABLES = 3
MAX_CALL_HOPS = 4

#: A source line that decides control flow (spec §3.3 step 4).
CONDITION_RE = re.compile(
    r"^\s*(?:\}\s*)?(?:if|elif|else\s+if|elsif|while|for|unless|until|case|when|match|"
    r"assert|doAssert|debug_assert|require|guard)\b|\bif\s*\(|\?\s*[^:]+:")

#: Words that are never variables of interest.
KEYWORDS = frozenset("""
    and as assert async await break case class continue def del elif else end except
    false finally fn for from if import in is lambda let match mut nil none not or
    pass proc raise return self static struct then true try type unless until var
    when while with yield elsif begin rescue ensure do func echo int float str bool
    len print puts println let const usize isize u8 u32 u64 i32 i64 f64 string
    doassert discard result
    """.split())

#: Locations in a failure message, innermost-first per language convention.
#: Each pattern yields (path, line, function-or-None); ``innermost_last``
#: says whether the language prints the innermost frame last.
TRACE_PATTERNS: list[tuple[re.Pattern, bool]] = [
    (re.compile(r'File "([^"]+)", line (\d+), in (\S+)'), True),            # Python
    (re.compile(r"([^\s:'\"`]+\.rb):(\d+):in [`'](?:[^'`]*[#.])?([^'`]+)'"), False),  # Ruby
    (re.compile(r"panicked at ([^\s:]+):(\d+):\d+()"), False),             # Rust
    (re.compile(r"([^\s()]+\.nim)\((\d+)\)\s+(\S+)"), True),                # Nim
    (re.compile(r"([^\s()]+\.nim)\((\d+), \d+\)()"), False),           # Nim error line alone
    (re.compile(r"([^\s:]+\.(?:c|cc|cpp|cxx|h|hpp)):(\d+):\s*([^:\s]+):\s*Assertion"), False),  # C assert
]
GENERIC_LOCATION = re.compile(r"([\w./\\-]+\.[A-Za-z]{1,4}):(\d+)")


@dataclass
class Hop:
    index: int
    kind: str  # symptom | data | control | call | root
    path: str = ""
    line: int = 0
    function: str = ""
    source_text: str = ""
    because: str = ""
    confidence: float = 1.0
    origin_kind: Optional[str] = None
    variable: Optional[str] = None
    value: Optional[str] = None
    ticks: Optional[int] = None
    step_id: Optional[int] = None

    def to_dict(self) -> dict:
        d = {"index": self.index, "kind": self.kind, "path": self.path, "line": self.line,
             "function": self.function, "sourceText": self.source_text,
             "because": self.because, "confidence": round(self.confidence, 2)}
        for key, val in (("originKind", self.origin_kind), ("variable", self.variable),
                         ("value", self.value), ("ticks", self.ticks), ("stepId", self.step_id)):
            if val is not None:
                d[key] = val
        return d


@dataclass
class FailurePath:
    symptom: dict
    hops: list[Hop]
    root_candidates: list[int]
    truncated: int = 0
    notes: list[str] = field(default_factory=list)
    budget: int = DEFAULT_BUDGET
    text: str = ""

    def to_json(self) -> str:
        """The JSON twin, within the same budget as ``text``."""
        return fit_to_budget(self, self.budget, "json")


# ---------------------------------------------------------------------------
# Pure helpers (tested on data)
# ---------------------------------------------------------------------------


def native_text(text: str) -> str:
    """A write's text with its newlines: a native (rr) recording can carry
    them as the two characters ``\\n``."""
    return text.replace("\\n", "\n")


def symptom_description(text: str, kind: str) -> str:
    """How a symptom quotes the write that signalled it: its last line (a
    traceback's last line names the error), or the event's kind."""
    lines = [ln.strip() for ln in native_text(text).splitlines() if ln.strip()]
    return lines[-1] if lines else kind


def failure_locations(message: str) -> list[tuple[str, int, str]]:
    """Locations a failure message names, innermost first."""
    message = native_text(message)
    for pattern, innermost_last in TRACE_PATTERNS:
        found = [(m.group(1), int(m.group(2)), m.group(3) or "") for m in pattern.finditer(message)]
        if found:
            return list(reversed(found)) if innermost_last else found
    return [(m.group(1), int(m.group(2)), "") for m in GENERIC_LOCATION.finditer(message)]


def program_failure_location(message: str, source_files: list[str]) -> Optional[tuple[str, int, str]]:
    """The failing location a failure message names: of its recorded
    locations, the one in the earliest-listed source, innermost first within
    it. A native recording lists the program's sources before the runtime's,
    and a traceback ends in the runtime frames that raised what the
    program's line caused."""
    recorded = [(m, ln, fn) for p, ln, fn in failure_locations(message)
                if (m := match_source(p, source_files))]
    return min(recorded, key=lambda loc: source_files.index(loc[0])) if recorded else None


def match_source(path: str, source_files: list[str]) -> Optional[str]:
    """The recorded source file ``path`` names (exact or by suffix)."""
    norm = path.replace("\\", "/")
    for f in source_files:
        if f == norm:
            return f
    tail = "/" + norm.lstrip("./")
    candidates = [f for f in source_files if f.replace("\\", "/").endswith(tail)
                  or f.replace("\\", "/").endswith(norm)]
    return candidates[0] if len(candidates) == 1 else (candidates[0] if candidates else None)


def identifiers(source_line: str) -> list[str]:
    """Identifiers on a line, in order, without keywords, strings or calls' names."""
    # Interpolations inside strings are code: f"{e.id}" (Python),
    # "#{e.id}" (Ruby), "${x}" (JS, shell).
    interpolated = " ".join(re.findall(r"[#$]?\{([^{}]*)\}", source_line))
    # String prefixes (f"…", rb'…') are not identifiers.
    code = re.sub(r"\b[rbfuRBFU]{1,2}(?=[\"'])", " ", source_line)
    code = re.sub(r"(\"(?:[^\"\\]|\\.)*\"|'(?:[^'\\]|\\.)*')", " ", code)
    code = re.split(r"\s#(?!\{)|//", code)[0] + " " + interpolated
    out: list[str] = []
    for m in re.finditer(r"[A-Za-z_]\w*", code):
        name = m.group(0)
        after = code[m.end():].lstrip()
        before = code[:m.start()].rstrip()
        if name.lower() in KEYWORDS or after.startswith("(") or before.endswith("."):
            continue
        if name not in out:
            out.append(name)
    return out


def is_condition(source_line: str) -> bool:
    return bool(CONDITION_RE.search(source_line))


def rank_roots(hops: list[Hop], symptom_vars: list[str]) -> list[int]:
    """Spec §3.3 step 7: the deepest return statement a value came out of
    first (where it was computed), then computations and outside reads, then
    control hops whose condition involves a symptom variable, then other
    roots."""
    returns = [h.index for h in reversed(hops) if h.kind == "data" and h.origin_kind == "returnCapture"
               and h.because.endswith("from here")]
    first, second, third = list(returns), [], []
    for h in hops:
        if h.kind == "root" and (h.origin_kind or "") in ("computational", "readFromExternal",
                                                          "functionCall", "functionReturn"):
            first.append(h.index)
        elif h.kind == "control" and any(v in identifiers(h.source_text) for v in symptom_vars):
            second.append(h.index)
        elif h.kind == "root":
            third.append(h.index)
    # A data hop that computes (not a copy) is evidence too, after the above.
    fourth = [h.index for h in hops if h.kind == "data" and h.origin_kind == "computational"]
    seen: dict[int, None] = {}
    for i in first + second + third + fourth:
        seen.setdefault(i, None)
    return list(seen)


def _hop_line(h: Hop, value_limit: int) -> str:
    where = f"{short_path(h.path)}:{h.line}" if h.path else "?"
    parts = [f"{h.index:>2} {h.kind:<8} {where:<22} {elide(h.function or '-', 24):<12}"]
    if h.source_text:
        parts.append(elide(h.source_text.strip(), 60))
    extra = []
    if h.origin_kind and h.kind in ("data", "root"):
        extra.append(f"({h.origin_kind})")
    if h.variable and h.value is not None:
        extra.append(f"{h.variable}={elide(h.value, value_limit)}")
    elif h.value is not None:
        extra.append(elide(h.value, value_limit))
    if extra:
        parts.append(" ".join(extra))
    line = "  ".join(parts)
    if h.because:
        line += f"\n      ↳ {elide(h.because, 110)}"
    return line


def render_text(fp: FailurePath, hops: list[Hop], dropped: int, value_limit: int = 40) -> str:
    s = fp.symptom
    where = f"{short_path(s.get('path', ''))}:{s.get('line', 0)}" if s.get("path") else "unknown location"
    ticks = f" (ticks={s['ticks']})" if s.get("ticks") is not None else ""
    lines = [f"# Failure path — symptom: {elide(s.get('description', ''), 100)} at {where}{ticks}"]
    lines += [_hop_line(h, value_limit) for h in hops]
    shown = {h.index for h in hops}
    roots = [i for i in fp.root_candidates if i in shown]
    lines.append("root candidates: " + (", ".join(map(str, roots)) if roots else "none found"))
    total_dropped = fp.truncated + dropped
    if total_dropped:
        lines.append(f"truncated: {total_dropped} more hop(s) — raise max_hops or budget_tokens")
    for note in fp.notes:
        lines.append("note: " + elide(note, 160))
    return "\n".join(lines)


def render_json(fp: FailurePath, hops: Optional[list[Hop]] = None, dropped: int = 0) -> str:
    hops = fp.hops if hops is None else hops
    shown = {h.index for h in hops}
    doc = {"symptom": fp.symptom, "hops": [h.to_dict() for h in hops],
           "rootCandidates": [i for i in fp.root_candidates if i in shown],
           "truncated": fp.truncated + dropped, "notes": fp.notes}
    return json.dumps(doc, ensure_ascii=False, separators=(",", ":"))


def fit_to_budget(fp: FailurePath, budget: int, fmt: str = "text") -> str:
    """Drop hops (call, then control, then data from the far end) until the
    rendering fits; the symptom and root candidates are dropped last."""
    hops = list(fp.hops)
    order = ["call", "control", "data", "root"]

    def render(hs, dropped, limit=40):
        return render_text(fp, hs, dropped, limit) if fmt == "text" else render_json(fp, hs, dropped)

    out = render(hops, 0)
    while estimate_tokens(out) > budget:
        roots = set(fp.root_candidates[:2])
        victim = None
        for kind in order:
            candidates = [h for h in hops if h.kind == kind and h.index not in roots]
            if candidates:
                victim = candidates[-1]
                break
        if victim is None:
            candidates = [h for h in hops if h.kind != "symptom"]
            if not candidates:
                out = render(hops, len(fp.hops) - len(hops), 12)
                break
            victim = candidates[-1]
        hops.remove(victim)
        out = render(hops, len(fp.hops) - len(hops))
    if estimate_tokens(out) > budget:
        raise ValueError(f"budget_tokens={budget} is too small for this failure path's symptom line")
    return out


# ---------------------------------------------------------------------------
# Collection from a live trace
# ---------------------------------------------------------------------------


def _events(trace) -> list[EventFact]:
    from codetracer.exceptions import TraceError
    try:
        evs = trace.events(start=0, count=2000)
    except TraceError:
        return []
    out = []
    for e in evs:
        loc = e.location
        out.append(EventFact(kind=e.kind, text=e.content or e.message or "",
                             path=getattr(loc, "path", "") if loc else "",
                             line=getattr(loc, "line", 0) if loc else 0, ticks=e.ticks))
    return out


def _source_line(trace, path: str, line: int, cache: dict) -> str:
    from codetracer.exceptions import TraceError
    if not path or line <= 0:
        return ""
    if path not in cache:
        try:
            cache[path] = trace.read_source(path).splitlines()
        except TraceError:
            cache[path] = []
    src = cache[path]
    return src[line - 1] if 0 < line <= len(src) else ""


def _goto_line_before(trace, path: str, line: int, ticks: Optional[int]) -> bool:
    """Move to the last execution of ``path:line`` at or before ``ticks``
    (or the first execution, when ``ticks`` is None)."""
    from codetracer.exceptions import NavigationError, TraceError
    bp = None
    try:
        bp = trace.add_breakpoint(path, line)
        if ticks is not None:
            trace.goto_ticks(ticks)
            trace.continue_reverse()
        else:
            trace.continue_forward()
        loc = trace.location
        return loc.line == line
    except (TraceError, NavigationError, StopIteration):
        return False
    finally:
        if bp is not None:
            try:
                trace.remove_breakpoint(bp)
            except TraceError:
                pass


def _goto_hit(trace, path: str, line: int, hit: int) -> bool:
    from codetracer.exceptions import NavigationError, TraceError
    bp = None
    try:
        bp = trace.add_breakpoint(path, line)
        for _ in range(hit):
            trace.continue_forward()
        return trace.location.line == line
    except (TraceError, NavigationError, StopIteration):
        return False
    finally:
        if bp is not None:
            try:
                trace.remove_breakpoint(bp)
            except TraceError:
                pass


def _locals(trace) -> dict[str, str]:
    from codetracer.digest import _var_pairs
    from codetracer.exceptions import TraceError
    try:
        return dict(_var_pairs(trace.locals(depth=1, count_budget=200), limit=200))
    except TraceError:
        return {}


def _stack(trace) -> list[tuple[str, str, int]]:
    from codetracer.exceptions import TraceError
    try:
        return [(display_name(f.function_name), f.location.path, f.location.line) for f in trace.stack_trace()]
    except TraceError:
        return []


def _symptom_from_raise(trace) -> Optional[dict]:
    """An uncaught exception seen only in the call trace (see
    ``digest.raising_call``): the symptom is its raise point."""
    from codetracer.digest import CALL_LIMIT, _call_fact, goto_raise_point, raising_call
    from codetracer.exceptions import TraceError
    try:
        calls = [_call_fact(c) for c in trace.calltrace(start=0, count=CALL_LIMIT, depth=64)]
    except TraceError:
        return None
    idx = raising_call(calls)
    if idx is None or not goto_raise_point(trace, calls[idx]):
        return None
    loc = trace.location
    stack = _stack(trace)
    return {"kind": "error", "path": loc.path, "line": loc.line,
            "function": stack[0][0] if stack else calls[idx].name, "ticks": trace.ticks,
            "description": f"uncaught exception in {calls[idx].name}: {elide(calls[idx].returned, 80)}",
            "variables": None}


def resolve_symptom(trace, symptom: dict, notes: list[str]) -> dict:
    """Spec §3.1: move the trace to the symptom's moment and describe it."""
    kind = symptom.get("kind", "error")
    sources = list(trace.source_files)
    if kind == "value":
        path = match_source(symptom["path"], sources) or symptom["path"]
        line = int(symptom["line"])
        hit = int(symptom.get("hit", 1))
        if not _goto_hit(trace, path, line, hit):
            raise ValueError(f"{symptom['path']}:{line} is not reached {hit} time(s) in this recording")
        var = symptom["variable"]
        vals = _locals(trace)
        value = vals.get(var)
        desc = f"{var}={elide(value, 60)}" if value is not None else f"value of {var}"
        if value is None:
            notes.append(f"{var} is not a local at {short_path(path)}:{line}; its origin may still resolve")
        return {"kind": kind, "path": path, "line": line, "ticks": trace.ticks,
                "description": desc, "variables": [var]}

    events = _events(trace)
    if kind == "output":
        text = symptom["text"]
        ev = next((e for e in events if text in e.text), None)
        if ev is None:
            raise ValueError(f"no output write containing {text!r} in this recording")
    else:
        index = int(symptom.get("index", 0))
        signals = []
        from codetracer.digest import Facts
        rest = list(events)
        while True:
            sig = failure_signal(Facts(events=rest))
            if sig is None:
                break
            signals.append(sig)
            rest = rest[rest.index(sig) + 1:]
        if not signals and index == 0:
            raised = _symptom_from_raise(trace)
            if raised is not None:
                return raised
        if index >= len(signals):
            raise ValueError("this recording has no error signal (no error event, no stderr "
                             "write with a traceback, panic or assertion, and no uncaught "
                             "exception in the call trace)" if not signals else
                             f"symptom index {index}: the recording has {len(signals)} error signal(s)")
        ev = signals[index]

    # The failing location: the innermost recorded-source frame the message
    # names, reached by running back from the write to its last execution.
    path, line, function = ev.path, ev.line, ""
    named = program_failure_location(ev.text, sources)
    if named:
        path, line, function = named
    moved = False
    if ev.ticks and ev.path and (path, line) == (ev.path, ev.line):
        # The write's own line: its moment is the symptom's.
        from codetracer.exceptions import TraceError
        try:
            trace.goto_ticks(ev.ticks)
            moved = trace.location.line == line
        except (TraceError, StopIteration):
            moved = False
    if not moved and path and line:
        moved = _goto_line_before(trace, path, line, ev.ticks or None)
    if not moved and ev.ticks:
        from codetracer.exceptions import TraceError
        try:
            trace.goto_ticks(ev.ticks)
            loc = trace.location
            if not (path and line):
                path, line = loc.path, loc.line
            notes.append("could not run back to the failing line; the symptom is the write's own moment")
        except (TraceError, StopIteration):
            pass
    desc = symptom_description(ev.text, ev.kind)
    if kind == "output":
        desc = f"output {elide(symptom['text'], 60)!r}"
    stack = _stack(trace)
    if stack and not function:
        function = stack[0][0]
    return {"kind": kind, "path": path, "line": line, "function": function,
            "ticks": trace.ticks if moved or ev.ticks else None,
            "description": desc, "variables": None}


def _control_hop(trace, path: str, line: int, ticks: Optional[int], cache: dict
                 ) -> Optional[tuple[int, str, dict[str, str], bool]]:
    """The nearest condition executed before ``path:line`` in the same call:
    from the call's flow when the backend has it (values as they were then),
    else the nearest enclosing condition in the source (values now)."""
    from codetracer.exceptions import TraceError
    try:
        flow = trace.value_trace(path, line, mode="call")
        steps = list(getattr(flow, "steps", []) or [])
    except TraceError:
        steps = []
    if steps:
        cut = len(steps)
        for i, s in enumerate(steps):
            if s.location.line == line and (ticks is None or not s.ticks or s.ticks <= ticks):
                cut = i
        for s in reversed(steps[:cut]):
            text = _source_line(trace, s.location.path or path, s.location.line, cache)
            if text and is_condition(text):
                vals = dict(s.before_values or {}) or dict(s.after_values or {})
                return s.location.line, text, vals, True
    src = cache.get(path)
    if src is None:
        _source_line(trace, path, 1, cache)
        src = cache.get(path) or []
    if not (0 < line <= len(src)):
        return None
    indent = len(src[line - 1]) - len(src[line - 1].lstrip())
    for ln in range(line - 1, 0, -1):
        text = src[ln - 1]
        if not text.strip():
            continue
        ind = len(text) - len(text.lstrip())
        if ind < indent:
            if is_condition(text):
                return ln, text, {}, False
            indent = ind
            if re.match(r"\s*(def|fn|proc|func|function|method|class|module)\b", text):
                return None
    return None


RETURN_DESCENT = 3

#: Values that are code, not data: functions, classes, modules (and the
#: backend's Raw spelling of them).
_CODE_VALUE = re.compile(r"^(?:Raw \{ r: \")?<(?:function|class|module|built-in|bound method|method)\b")


def _is_code_value(value: str) -> bool:
    return bool(_CODE_VALUE.match(value or ""))


def called_names(source_line: str) -> list[str]:
    """Names called on a line (``f(`` and ``obj.f(``), in order."""
    code = re.sub(r"(\"(?:[^\"\\]|\\.)*\"|'(?:[^'\\]|\\.)*')", " ", source_line)
    out: list[str] = []
    for m in re.finditer(r"([A-Za-z_]\w*)\s*\(", code):
        name = m.group(1)
        if name.lower() not in KEYWORDS and name not in out:
            out.append(name)
    return out


def _descend_into_returns(trace, hop: Hop, hops: list[Hop], calls_cache: list,
                          cache: dict, notes: list[str]) -> None:
    """Spec §3.3 step 3, across calls: when a hop's value is what a call
    returned, add a hop at that call's return statement (with its locals);
    then continue into a call that statement makes, or, for ``return x``,
    through ``x``'s origin to a call that produced it."""
    from codetracer.digest import CALL_LIMIT, _call_fact, goto_raise_point
    from codetracer.exceptions import TraceError

    if not calls_cache:
        try:
            calls_cache.extend(_call_fact(c) for c in trace.calltrace(start=0, count=CALL_LIMIT, depth=64))
        except TraceError as e:
            notes.append(f"call trace unavailable for return descent: {e}")
            return
        if not calls_cache:
            return
    seen_at = {(h.path, h.line) for h in hops}
    # The window the callee ran in: after the enclosing call began, before
    # the moment its value was seen.
    text, after, before = hop.source_text, None, hop.step_id if hop.step_id is not None else hop.ticks
    for _ in range(RETURN_DESCENT):
        if not text or before is None:
            return
        names = called_names(text)
        candidates = [c for c in calls_cache if c.ticks is not None and c.ticks < before
                      and (after is None or c.ticks > after)
                      and any(c.name == n or c.name.endswith("." + n) or c.name.endswith("::" + n)
                              for n in names)]
        if not candidates:
            return
        call = candidates[-1]
        if not goto_raise_point(trace, call):
            return
        loc = trace.location
        ret_ticks = trace.ticks
        src = _source_line(trace, loc.path, loc.line, cache)
        here = _locals(trace)
        shown = " ".join(f"{k}={elide(v, 24)}" for k, v in list(here.items())[:4]) or None
        if (loc.path, loc.line) not in seen_at:
            seen_at.add((loc.path, loc.line))
            hops.append(Hop(len(hops), "data", loc.path, loc.line, call.name, src.strip(),
                            f"{call.name} returned {elide(call.returned, 40)} from here"
                            if call.returned is not None else f"the last line {call.name} ran",
                            0.8, origin_kind="returnCapture", value=shown, ticks=ret_ticks))
        after = call.ticks
        m = re.match(r"\s*return\s+([A-Za-z_]\w*)\s*;?\s*$", src)
        if called_names(src) or not m:
            # The returned value is computed on this line: continue into the
            # call it makes, which ran after the return line was entered.
            text, before = src, _call_end(calls_cache, call)
            after = ret_ticks - 1 if ret_ticks is not None else after
            continue
        # `return x`: where x came from, inside this call.
        try:
            chain = trace.value_origin(m.group(1), max_hops=4)
        except (TraceError, StopIteration):
            return
        nxt = None
        for oh in chain.hops:
            if (oh.location.path, oh.location.line) in seen_at:
                continue
            seen_at.add((oh.location.path, oh.location.line))
            kind = getattr(oh.kind, "value", str(oh.kind))
            h = Hop(len(hops), "data", oh.location.path, oh.location.line, call.name, oh.source_text,
                    f"{oh.target_expr or m.group(1)} ← {elide(oh.source_expr, 50)}",
                    float(oh.confidence or 0.0), origin_kind=kind,
                    variable=oh.target_expr or m.group(1), step_id=oh.step_id)
            hops.append(h)
            if nxt is None and called_names(oh.source_text):
                nxt = h
        if nxt is None:
            return
        text, before = nxt.source_text, _call_end(calls_cache, call)


def _call_end(calls: list, call) -> Optional[int]:
    """The moment ``call`` ended: the start of the next call that is not
    inside it (pre-order, by depth), or None at the end of the recording."""
    i = calls.index(call)
    for c in calls[i + 1:]:
        if c.depth <= call.depth and c.ticks is not None:
            return c.ticks
    return 1 << 62


def failure_path(trace, symptom: Optional[dict] = None, max_hops: int = DEFAULT_MAX_HOPS,
                 budget_tokens: int = DEFAULT_BUDGET, fmt: str = "text") -> FailurePath:
    """Build the Failure Path for ``symptom`` (spec §3.3)."""
    from codetracer.exceptions import TraceError

    budget = check_budget(budget_tokens)
    if isinstance(max_hops, bool) or not isinstance(max_hops, int) or not 1 <= max_hops <= MAX_MAX_HOPS:
        raise ValueError(f"max_hops must be an integer between 1 and {MAX_MAX_HOPS}, got {max_hops!r}")
    symptom = dict(symptom or {"kind": "error"})
    notes: list[str] = []
    cache: dict = {}
    sym = resolve_symptom(trace, symptom, notes)
    sym_ticks = trace.ticks
    sym_locals = _locals(trace)
    sym_stack = _stack(trace)
    sym_text = _source_line(trace, sym["path"], sym["line"], cache)

    hops: list[Hop] = [Hop(0, "symptom", sym["path"], sym["line"], sym.get("function", ""),
                           sym_text, sym["description"], 1.0, ticks=sym.get("ticks"))]
    variables = sym.pop("variables", None)
    if not variables:
        variables = [v for v in identifiers(sym_text) if v in sym_locals][:MAX_VARIABLES]
        if not variables and sym_stack:
            variables = list(sym_locals)[:MAX_VARIABLES]
    if variables:
        hops[0].value = " ".join(f"{v}={elide(sym_locals[v], 30)}" for v in variables if v in sym_locals) or None

    seen: set[tuple] = set()
    control_frames: set[tuple] = set()

    def add_control(path, line, function, ticks):
        key = (path, function)
        if key in control_frames or not path:
            return
        control_frames.add(key)
        found = _control_hop(trace, path, line, ticks, cache)
        if not found:
            return
        cln, ctext, vals, from_flow = found
        names = identifiers(ctext)
        shown = {n: vals[n] for n in names if n in vals}
        if not shown and not from_flow:
            here = _locals(trace)
            shown = {n: here[n] for n in names if n in here}
        because = ("the condition executed before this point in the same call"
                   if from_flow else "the nearest enclosing condition in the source")
        hops.append(Hop(len(hops), "control", path, cln, function, ctext.strip(), because, 0.6,
                        value=" ".join(f"{k}={elide(v, 30)}" for k, v in shown.items()) or None))

    add_control(sym["path"], sym["line"], sym.get("function", ""), sym_ticks)

    # Each chain is walked from the symptom; a chain that ends at a
    # computation continues from that computation's operands (spec §3.3
    # step 3), breadth first, until the hop budget is used.
    queue: list[tuple[str, Optional[int]]] = [(v, None) for v in variables[:MAX_VARIABLES]]
    chased: set[tuple[str, Optional[int]]] = set()
    roots_seen: set[tuple] = set()
    operands_chased: set[str] = set(variables[:MAX_VARIABLES])
    while queue and len(hops) < max_hops + MAX_CALL_HOPS:
        var, at_step = queue.pop(0)
        if (var, at_step) in chased:
            continue
        chased.add((var, at_step))
        try:
            if at_step is None and sym_ticks:
                trace.goto_ticks(sym_ticks)
            chain = trace.value_origin(var, step=at_step, max_hops=min(max_hops, 16))
        except (TraceError, StopIteration) as e:
            notes.append(f"value origin of {var}: {e}")
            continue
        prev_var = var
        last_data: Optional[Hop] = None
        last_operands: list[tuple[str, int]] = []
        for oh in chain.hops:
            key = (oh.location.path, oh.location.line, oh.step_id)
            if key in seen:
                continue
            seen.add(key)
            kind = getattr(oh.kind, "value", str(oh.kind))
            fn = ""
            if oh.frame_transition is not None:
                fn = oh.frame_transition.to_function or ""
            src_var = oh.source_variable or oh.source_expr
            because = f"{oh.target_expr or prev_var} ← {elide(oh.source_expr, 50)}" if oh.source_expr else ""
            operands = " ".join(f"{s.name}={elide(s.value, 24)}" for s in oh.operand_snapshots[:4]
                                if not _is_code_value(s.value))
            if operands:
                because += f" (operands: {operands})"
            last_data = Hop(len(hops), "data", oh.location.path, oh.location.line, fn,
                            oh.source_text, because, float(oh.confidence or 0.0),
                            origin_kind=kind, variable=oh.target_expr or prev_var,
                            step_id=oh.step_id)
            hops.append(last_data)
            last_operands = [(s.name, s.source_step) for s in oh.operand_snapshots
                             if not _is_code_value(s.value)]
            prev_var = src_var or prev_var
            add_control(oh.location.path, oh.location.line, fn, None)
        term = chain.terminator
        tkind = getattr(term.kind, "value", str(term.kind))
        anchor_hop = last_data
        root_key = (anchor_hop.path if anchor_hop else sym["path"],
                    anchor_hop.line if anchor_hop else sym["line"], tkind)
        if root_key in roots_seen:
            continue
        roots_seen.add(root_key)
        hops.append(Hop(len(hops), "root",
                        anchor_hop.path if anchor_hop else sym["path"],
                        anchor_hop.line if anchor_hop else sym["line"],
                        term.terminator_function or (anchor_hop.function if anchor_hop else ""),
                        term.source_line or (anchor_hop.source_text if anchor_hop else ""),
                        f"the chain of {var} ends at a {tkind}: {elide(term.terminator_expr, 60)}",
                        float(chain.confidence or 0.0), origin_kind=tkind, variable=var))
        if chain.truncated:
            notes.append(f"the origin chain of {var} was truncated at {min(max_hops, 16)} hops")
        if tkind in ("computational", "functionCall") and last_operands:
            for name, step in last_operands[:2]:
                if name not in KEYWORDS and name not in operands_chased:
                    operands_chased.add(name)
                    queue.append((name, step))

    # A value a call returned: follow it into the callee's return statement,
    # and from there into a call on that line, up to RETURN_DESCENT deep.
    descents = [h for h in hops if h.kind in ("data", "root") and h.step_id is not None
                and (h.origin_kind or "") in ("functionCall", "computational", "returnCapture",
                                              "functionReturn")]
    calls_cache: list = []
    descended: set = set()
    for h in descents:
        if len(hops) >= max_hops + MAX_CALL_HOPS:
            break
        key = (h.path, h.line)
        if key in descended:
            continue
        descended.add(key)
        _descend_into_returns(trace, h, hops, calls_cache, cache, notes)

    for depth, (fn, p, ln) in enumerate(sym_stack[1:1 + MAX_CALL_HOPS], start=1):
        callee = sym_stack[depth - 1][0]
        hops.append(Hop(len(hops), "call", p, ln, fn, _source_line(trace, p, ln, cache).strip(),
                        f"{fn} called {callee}" if fn else f"the caller of {callee}", 1.0))

    ranked = rank_roots(hops, variables or [])
    truncated = max(0, len(hops) - max_hops)
    if truncated:
        # Keep the symptom, then the root candidates by rank, then the rest
        # in order; renumber what is kept.
        by_index = {h.index: h for h in hops}
        keep_idx = [0] + [i for i in ranked if i != 0]
        keep_idx += [h.index for h in hops if h.index not in keep_idx]
        keep = sorted((by_index[i] for i in keep_idx[:max_hops]), key=lambda h: h.index)
        remap = {h.index: i for i, h in enumerate(keep)}
        for h in keep:
            h.index = remap[h.index]
        hops = keep
        ranked = [remap[i] for i in ranked if i in remap]
    roots = ranked
    fp = FailurePath(symptom=sym, hops=hops, root_candidates=roots, truncated=truncated,
                     notes=notes, budget=budget)
    fp.text = fit_to_budget(fp, budget, "text")
    return fp
