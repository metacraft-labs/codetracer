"""Recording digests: size-bounded, question-ranked summaries of a recording.

A digest answers "what happened in this recording, and where should I look
next?" in a token budget the caller chooses.  It is built in two halves:

* :func:`collect_facts` asks the trace the questions every digest needs
  (call trace, events, terminal output, the stack and locals at the first
  failure, and the focus the question names).  It only composes existing
  :class:`~codetracer.trace.Trace` queries.
* :func:`build_digest` is pure: it ranks the sections for the question,
  renders each at the most detailed level that fits, and never exceeds the
  budget.  It takes the facts as plain data, so the packing rules are tested
  on data and the collector on real recordings.

The format, the size rules and the ranking are specified in codetracer-pm
``spec/Agent-Tooling/Recording-Digests-and-Failure-Path.md`` §2.
"""

from __future__ import annotations

import json
import math
import re
from dataclasses import dataclass, field
from typing import Any, Callable, Optional

MIN_BUDGET = 200
MAX_BUDGET = 8000
DEFAULT_BUDGET = 1500

#: Longest string value shown inside a fact before it is elided.
VALUE_LIMIT = 80

#: How many calls, events and output lines the collector reads at most.
CALL_LIMIT = 4000
EVENT_LIMIT = 2000

SECTIONS = ("overview", "outcome", "failure", "focus", "calls", "hot", "output")

#: Section priorities per intent (spec §2.4 step 4).
PRIORITIES: dict[str, dict[str, int]] = {
    "failure": {"overview": 100, "outcome": 95, "failure": 90, "focus": 85,
                "calls": 50, "hot": 40, "output": 45},
    "flow": {"overview": 100, "outcome": 60, "failure": 30, "focus": 90,
             "calls": 85, "hot": 70, "output": 35},
    "value": {"overview": 100, "outcome": 60, "failure": 40, "focus": 95,
              "calls": 45, "hot": 35, "output": 30},
    "output": {"overview": 100, "outcome": 70, "failure": 30, "focus": 50,
               "calls": 30, "hot": 25, "output": 90},
}

INTENT_WORDS: dict[str, tuple[str, ...]] = {
    "failure": ("fail", "fails", "failed", "failing", "failure", "error",
                "errors", "exception", "crash", "crashes", "crashed", "panic",
                "assert", "assertion", "wrong", "bug", "why", "traceback",
                "raise", "raises", "raised"),
    "flow": ("call", "calls", "called", "flow", "order", "path", "sequence",
             "who", "how"),
    "value": ("value", "values", "variable", "become", "becomes", "changed",
              "set", "equal"),
    "output": ("print", "prints", "printed", "output", "stdout", "stderr",
               "log", "logs", "wrote"),
}

#: Text that marks a stderr write as a failure signal (spec §3.1).
FAILURE_MARKERS = ("Traceback", "Error:", "Error ", "panicked at", "Assertion",
                   "assert", "Exception", "FAILED", "SIGABRT", "Segmentation fault")


def estimate_tokens(text: str) -> int:
    """The budget's token estimate: one token per four characters, rounded up."""
    return math.ceil(len(text) / 4)


def check_budget(budget_tokens: Any) -> int:
    """Validate a caller's budget; out-of-range values are refused, not clamped."""
    if isinstance(budget_tokens, bool) or not isinstance(budget_tokens, int):
        raise ValueError(
            f"budget_tokens must be an integer between {MIN_BUDGET} and {MAX_BUDGET}, "
            f"got {budget_tokens!r}")
    if not MIN_BUDGET <= budget_tokens <= MAX_BUDGET:
        raise ValueError(
            f"budget_tokens must be between {MIN_BUDGET} and {MAX_BUDGET}, got {budget_tokens}")
    return budget_tokens


def elide(value: Any, limit: int = VALUE_LIMIT) -> str:
    text = " ".join(str(value).split())
    if len(text) <= limit:
        return text
    return text[: limit - 1] + "…"


# ---------------------------------------------------------------------------
# Facts: what the collector gathers, as plain data
# ---------------------------------------------------------------------------


@dataclass
class CallFact:
    name: str
    path: str = ""
    line: int = 0
    depth: int = 0
    args: list[tuple[str, str]] = field(default_factory=list)
    returned: Optional[str] = None
    ticks: Optional[int] = None
    #: The return value's kind when it is ``Raw`` or ``Error``: how a
    #: recorder reports an exception unwinding through the call.
    returned_kind: Optional[str] = None


@dataclass
class EventFact:
    kind: str
    text: str
    path: str = ""
    line: int = 0
    ticks: Optional[int] = None


@dataclass
class FailureFact:
    message: str
    path: str = ""
    line: int = 0
    function: str = ""
    ticks: Optional[int] = None
    stack: list[tuple[str, str, int]] = field(default_factory=list)  # (fn, path, line)
    locals: list[tuple[str, str]] = field(default_factory=list)
    source_line: str = ""


@dataclass
class FocusFact:
    kind: str  # "function" | "line" | "variable"
    target: str
    entries: list[dict] = field(default_factory=list)  # each: text + anchor fields
    total: int = 0
    note: str = ""


@dataclass
class Facts:
    language: str = ""
    source_files: list[str] = field(default_factory=list)
    total_events: Optional[int] = None
    total_calls: Optional[int] = None
    calls: list[CallFact] = field(default_factory=list)
    calls_note: str = ""
    events: list[EventFact] = field(default_factory=list)
    stdout_lines: list[str] = field(default_factory=list)
    stderr_lines: list[str] = field(default_factory=list)
    failure: Optional[FailureFact] = None
    focus: Optional[FocusFact] = None

    def function_names(self) -> list[str]:
        seen: dict[str, None] = {}
        for c in self.calls:
            seen.setdefault(c.name, None)
        return list(seen)


_RUST_HASH = re.compile(r"::h[0-9a-f]{16}$")
#: How LLDB names a Nim proc: its module, its name, its parameter types.
_NIM_PROC = re.compile(r"^(?:\w+::)+(\w+)\(.*\)$")


def display_name(function: str) -> str:
    """A function name as a reader writes it: Rust symbols lose their
    ``::h<hash>`` disambiguator, and a Nim proc its module and parameter
    types (``main::summarize(seq[string])`` is ``summarize``)."""
    name = _RUST_HASH.sub("", function or "")
    m = _NIM_PROC.match(name)
    return m.group(1) if m else name


def anchor(path: str = "", line: int = 0, ticks: Optional[int] = None,
           function: str = "") -> str:
    parts = []
    if path:
        parts.append(f"{short_path(path)}:{line}" if line else short_path(path))
    if function:
        parts.append(f"in {function}")
    if ticks is not None:
        parts.append(f"(ticks={ticks})")
    return " ".join(parts)


def short_path(path: str) -> str:
    """The last two path components: enough to be unambiguous in practice."""
    parts = [p for p in re.split(r"[\\/]", path) if p]
    return "/".join(parts[-2:]) if len(parts) > 2 else path


# ---------------------------------------------------------------------------
# Question → intent and focus (spec §2.4 steps 2-3)
# ---------------------------------------------------------------------------


def classify_intent(question: Optional[str], has_failure: bool) -> str:
    if question:
        words = set(re.findall(r"[a-z]+", question.lower()))
        for intent in ("failure", "output", "value", "flow"):
            if words & set(INTENT_WORDS[intent]):
                return intent
    return "failure" if has_failure else "flow"


def parse_focus(focus: Optional[str]) -> Optional[tuple[str, str]]:
    """``function:<name>``, ``line:<path>:<line>`` or ``variable:<name>``."""
    if not focus:
        return None
    kind, sep, target = focus.partition(":")
    if not sep or kind not in ("function", "line", "variable") or not target:
        raise ValueError(
            f"focus must be function:<name>, line:<path>:<line> or variable:<name>, got {focus!r}")
    if kind == "line" and not re.fullmatch(r".+:\d+", target):
        raise ValueError(f"focus line must be line:<path>:<line>, got {focus!r}")
    return kind, target


def focus_from_question(question: Optional[str], function_names: list[str],
                        source_files: list[str]) -> Optional[tuple[str, str]]:
    if not question:
        return None
    m = re.search(r"([\w./\\-]+\.\w+):(\d+)", question)
    if m:
        name = m.group(1)
        if any(f == name or f.endswith("/" + name) or f.endswith(name) for f in source_files):
            return "line", f"{name}:{m.group(2)}"
    names = set(function_names)
    # Qualified names (`mod.f`, `Mod::f`, `obj#f`) also match on their last part.
    tails: dict[str, str] = {}
    for n in function_names:
        tails.setdefault(re.split(r"[.:#]+", n)[-1], n)
    for ident in re.findall(r"[A-Za-z_][\w:.#]*", question):
        ident = ident.rstrip(".:")
        if ident in names:
            return "function", ident
        if ident in tails and len(ident) > 2:
            return "function", tails[ident]
    return None


# ---------------------------------------------------------------------------
# Section renderers.  Each returns the text at a level (0..3), or None when
# the section has nothing at that level.
# ---------------------------------------------------------------------------


def render_overview(f: Facts, level: int) -> Optional[str]:
    bits = [f.language or "unknown language"]
    if f.source_files:
        bits.append(f"{len(f.source_files)} source file{'s' if len(f.source_files) != 1 else ''}")
    if f.total_calls is not None:
        bits.append(f"{f.total_calls} calls")
    if f.total_events is not None:
        bits.append(f"{f.total_events} events")
    bits.append("failed" if f.failure else "no failure signal")
    text = "overview: " + " · ".join(bits)
    if level >= 1 and f.calls:
        root = f.calls[0]
        text += f"\n  entry: {root.name} {anchor(root.path, root.line)}".rstrip()
    if level >= 2 and f.source_files:
        shown = [short_path(p) for p in f.source_files[:8]]
        more = len(f.source_files) - len(shown)
        text += "\n  files: " + ", ".join(shown) + (f" (+{more} more)" if more > 0 else "")
    return text if level <= 2 else None


def render_outcome(f: Facts, level: int) -> Optional[str]:
    if f.failure:
        text = "outcome: FAILED — " + elide(f.failure.message, 120)
    elif f.stderr_lines:
        text = f"outcome: completed; {len(f.stderr_lines)} stderr line(s), no failure marker"
    else:
        text = "outcome: completed; no error event and no stderr output"
    if level == 0:
        return text
    tail_n = {1: 2, 2: 6, 3: 15}[level]
    tail = f.stderr_lines[-tail_n:]
    if not tail:
        return text if level == 1 else None
    text += f"\n  stderr (last {len(tail)} of {len(f.stderr_lines)} lines):"
    for line in tail:
        text += "\n    " + elide(line, 120)
    return text


def render_failure(f: Facts, level: int) -> Optional[str]:
    fl = f.failure
    if fl is None or not (fl.path or fl.stack):
        return None
    text = "failure @ " + anchor(fl.path, fl.line, fl.ticks, fl.function)
    if level >= 1 and fl.source_line:
        text += "\n  line: " + elide(fl.source_line.strip(), 100)
    if level >= 1 and fl.stack:
        frames = fl.stack[: {1: 4, 2: 8, 3: 16}[level]]
        # Outermost first, like a traceback, ending at the failing frame.
        rendered = [f"{fn} ({short_path(p)}:{ln})" if p else fn for fn, p, ln in reversed(frames)]
        text += "\n  stack: " + " > ".join(rendered)
    if level >= 2 and fl.locals:
        shown = fl.locals[: {2: 8, 3: 20}[level]]
        text += "\n  locals: " + " ".join(f"{n}={elide(v, 40 if level == 2 else VALUE_LIMIT)}"
                                         for n, v in shown)
        if len(fl.locals) > len(shown):
            text += f" (+{len(fl.locals) - len(shown)} more)"
    return text


def call_signature(c: CallFact, value_limit: int) -> str:
    args = ", ".join(f"{n}={elide(v, value_limit)}" for n, v in c.args[:6])
    if len(c.args) > 6:
        args += ", …"
    sig = f"{c.name}({args})"
    if c.returned is not None:
        sig += f" → {elide(c.returned, value_limit)}"
    return sig


def render_calls(f: Facts, level: int) -> Optional[str]:
    """The call tree in pre-order: consecutive sibling calls of one function
    collapse to ``name ×N``, and a parent with many child rows shows its
    first and last ones with a count of each function in between (the
    calls just before a failure are the last ones)."""
    if not f.calls:
        return None
    max_depth = {0: 1, 1: 2, 2: 3, 3: 6}[level]
    max_lines = {0: 6, 1: 16, 2: 32, 3: 60}[level]
    head_n, tail_n = {0: (2, 1), 1: (3, 2), 2: (4, 3), 3: (6, 4)}[level]
    base = min(c.depth for c in f.calls)
    rows: list[list] = []  # [indent, name, anchor, count]
    for c in f.calls:
        d = c.depth - base
        if d >= max_depth:
            continue
        if rows and rows[-1][0] == d and rows[-1][1] == c.name:
            rows[-1][3] += 1
            continue
        rows.append([d, c.name, anchor(c.path, c.line), 1])

    def summarise(lo: int, hi: int, depth: int) -> list[list]:
        """rows[lo:hi] are one parent's subtree; keep its first and last
        child subtrees and summarise the middle at ``depth``."""
        children = [i for i in range(lo, hi) if rows[i][0] == depth]
        if len(children) <= head_n + tail_n + 1:
            out = []
            for k, i in enumerate(children):
                end_i = children[k + 1] if k + 1 < len(children) else hi
                out.append(rows[i])
                out.extend(summarise(i + 1, end_i, depth + 1))
            return out
        out = []
        bounds = children + [hi]
        for k in list(range(head_n)) + [None] + list(range(len(children) - tail_n, len(children))):
            if k is None:
                counts: dict[str, int] = {}
                for i in children[head_n:len(children) - tail_n]:
                    counts[rows[i][1]] = counts.get(rows[i][1], 0) + rows[i][3]
                text = ", ".join(f"{n} ×{c}" for n, c in sorted(counts.items(), key=lambda kv: -kv[1]))
                out.append([depth, f"… {sum(counts.values())} calls: {text}", "", 1])
                continue
            out.append(rows[bounds[k]])
            out.extend(summarise(bounds[k] + 1, bounds[k + 1], depth + 1))
        return out

    shown = summarise(0, len(rows), 0)
    text = f"calls (preorder, depth < {max_depth}):"
    for d, name, where, count in shown[:max_lines]:
        text += "\n  " + "  " * d + name + (f" ×{count}" if count > 1 else "") + (f"  {where}" if where else "")
    if len(shown) > max_lines:
        text += f"\n  … {len(shown) - max_lines} more rows"
    return text


def render_hot(f: Facts, level: int) -> Optional[str]:
    if not f.calls:
        return None
    counts: dict[str, int] = {}
    sample: dict[str, CallFact] = {}
    for c in f.calls:
        counts[c.name] = counts.get(c.name, 0) + 1
        sample.setdefault(c.name, c)
    ranked = sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))
    top = ranked[: {0: 3, 1: 6, 2: 10, 3: 20}[level]]
    if level < 2:
        return "hot: " + " · ".join(f"{n} ×{k}" for n, k in top)
    text = "hot (calls by count, first call's arguments):"
    for n, k in top:
        text += f"\n  ×{k} {call_signature(sample[n], 30 if level == 2 else 60)}"
    return text


def render_focus(f: Facts, level: int) -> Optional[str]:
    fo = f.focus
    if fo is None:
        return None
    head = f"focus {fo.kind} {fo.target}: "
    if fo.note and not fo.entries:
        return head + fo.note
    head += f"{fo.total} hit{'s' if fo.total != 1 else ''}"
    if level == 0:
        return head
    first_n, last_n = {1: (3, 0), 2: (6, 2), 3: (12, 4)}[level]
    entries = fo.entries
    if len(entries) > first_n + last_n:
        picked = entries[:first_n] + [None] + (entries[-last_n:] if last_n else [])
    else:
        picked = list(entries)
    text = head
    limit = 40 if level < 3 else VALUE_LIMIT
    for e in picked:
        if e is None:
            text += f"\n  … {len(entries) - first_n - last_n} more"
            continue
        where = anchor(e.get("path", ""), e.get("line", 0), e.get("ticks"))
        text += "\n  " + elide(e["text"], limit * 2) + (f"  @ {where}" if where else "")
    return text


def render_output(f: Facts, level: int) -> Optional[str]:
    lines = f.stdout_lines
    if not lines:
        return "output: no stdout" if level == 0 else None
    head_n, tail_n = {0: (0, 1), 1: (0, 3), 2: (3, 5), 3: (10, 15)}[level]
    text = f"output (stdout, {len(lines)} line{'s' if len(lines) != 1 else ''}):"
    if len(lines) <= head_n + tail_n:
        picked: list[Optional[str]] = list(lines)
    else:
        picked = lines[:head_n] + [None] + lines[-tail_n:]
    for line in picked:
        text += "\n  " + (f"… {len(lines) - head_n - tail_n} lines" if line is None else elide(line, 120))
    return text


RENDERERS: dict[str, Callable[[Facts, int], Optional[str]]] = {
    "overview": render_overview,
    "outcome": render_outcome,
    "failure": render_failure,
    "focus": render_focus,
    "calls": render_calls,
    "hot": render_hot,
    "output": render_output,
}

NEXT_HINTS = {
    "outcome": "get_recording_digest(question='why did it fail?')",
    "failure": "get_failure_path(symptom={'kind':'error'})",
    "focus": "get_recording_digest(focus=...)",
    "calls": "get_recording_digest(question='what calls ran?')",
    "hot": "get_recording_digest(question='which calls ran most?')",
    "output": "get_recording_digest(question='what did it print?')",
}


# ---------------------------------------------------------------------------
# Packing (spec §2.4 step 5)
# ---------------------------------------------------------------------------


@dataclass
class Digest:
    """A built digest: ``text`` is what an agent reads, ``to_json()`` its twin."""

    budget: int
    intent: str
    sections: list[dict]  # {"name", "level", "text"}
    omitted: list[dict]   # {"name", "reason"}
    text: str
    json_text: str

    @property
    def used_tokens(self) -> int:
        return estimate_tokens(self.text)

    def to_json(self) -> str:
        return self.json_text


def _assemble_text(budget: int, chosen: list[tuple[str, int, str]],
                   omitted: list[dict], hints: list[str]) -> str:
    body = "\n".join(t for _, _, t in chosen)
    tail = ""
    if omitted or hints:
        names = [o["name"] for o in omitted]
        parts = list(hints)
        if names:
            parts.append("omitted: " + ", ".join(names))
        tail = "\nnext: " + " · ".join(parts)
    used = 0
    for _ in range(4):  # the header's own digits feed back into the count
        header = f"# Recording digest — budget {budget} tokens, used {used}"
        text = header + "\n" + body + tail
        new_used = estimate_tokens(text)
        if new_used == used:
            break
        used = new_used
    return text


def _assemble_json(budget: int, intent: str, chosen: list[tuple[str, int, str]],
                   omitted: list[dict], hints: list[str]) -> str:
    doc: dict[str, Any] = {"budget": budget, "used": 0, "intent": intent,
                           "sections": [{"name": n, "level": lv, "text": t} for n, lv, t in chosen],
                           "omitted": omitted, "next": hints}
    for _ in range(4):
        text = json.dumps(doc, ensure_ascii=False, separators=(",", ":"))
        used = estimate_tokens(text)
        if used == doc["used"]:
            break
        doc["used"] = used
    return json.dumps(doc, ensure_ascii=False, separators=(",", ":"))


def build_digest(facts: Facts, question: Optional[str] = None,
                 budget_tokens: int = DEFAULT_BUDGET, fmt: str = "text") -> Digest:
    """Rank, render and pack the digest within ``budget_tokens``.

    Raises ``ValueError`` for an out-of-range budget or a budget too small
    for the one-line overview.
    """
    budget = check_budget(budget_tokens)
    if fmt not in ("text", "json"):
        raise ValueError(f"format must be 'text' or 'json', got {fmt!r}")
    intent = classify_intent(question, facts.failure is not None)
    prio = PRIORITIES[intent]

    # Every renderable level of every section, cached.
    levels: dict[str, list[Optional[str]]] = {
        name: [RENDERERS[name](facts, lv) for lv in range(4)] for name in SECTIONS
    }
    order = sorted((n for n in SECTIONS if any(levels[n])), key=lambda n: -prio[n])
    absent = [n for n in SECTIONS if not any(levels[n])]

    hints: list[str] = []
    if facts.failure is not None:
        hints.append(NEXT_HINTS["failure"])
    if facts.calls_note:
        hints.append("calls: " + facts.calls_note)

    def measure(sel: dict[str, int]) -> tuple[int, str]:
        chosen = [(n, sel[n], levels[n][sel[n]]) for n in order if n in sel]
        omitted = [{"name": n, "reason": "budget"} for n in order if n not in sel]
        if fmt == "text":
            out = _assemble_text(budget, chosen, omitted, hints)
        else:
            out = _assemble_json(budget, intent, chosen, omitted, hints)
        return estimate_tokens(out), out

    def best_level(name: str, sel: dict[str, int], floor: int = -1) -> Optional[int]:
        for lv in range(3, floor, -1):
            if levels[name][lv] is None:
                continue
            trial = dict(sel)
            trial[name] = lv
            if measure(trial)[0] <= budget:
                return lv
        return None

    sel: dict[str, int] = {}
    first_overview = next(lv for lv in range(4) if levels["overview"][lv] is not None)
    sel["overview"] = first_overview
    if measure(sel)[0] > budget:
        raise ValueError(
            f"budget_tokens={budget} is too small for this recording's one-line overview "
            f"({measure(sel)[0]} tokens)")
    # Pass 1: each section, by priority, at its lowest level that fits — so
    # high-priority sections are present before any section is detailed.
    for name in order:
        if name == "overview":
            continue
        for lv in range(4):
            if levels[name][lv] is None:
                continue
            trial = dict(sel)
            trial[name] = lv
            if measure(trial)[0] <= budget:
                sel = trial
            break
    # Pass 2: upgrade, by priority, to the most detailed level that fits.
    for name in order:
        if name not in sel:
            continue
        lv = best_level(name, sel, floor=sel[name])
        if lv is not None and lv > sel[name]:
            sel[name] = lv

    _, out = measure(sel)
    chosen = [(n, sel[n], levels[n][sel[n]]) for n in order if n in sel]
    omitted = [{"name": n, "reason": "budget"} for n in order if n not in sel]
    omitted += [{"name": n, "reason": "no data in this recording"} for n in absent
                if n not in ("failure", "focus")]
    budget_omitted = [o for o in omitted if o["reason"] == "budget"]
    text_out = out if fmt == "text" else _assemble_text(budget, chosen, budget_omitted, hints)
    json_out = out if fmt == "json" else _assemble_json(budget, intent, chosen, budget_omitted, hints)
    return Digest(budget=budget, intent=intent,
                  sections=[{"name": n, "level": lv, "text": t} for n, lv, t in chosen],
                  omitted=omitted, text=text_out, json_text=json_out)


# ---------------------------------------------------------------------------
# Collection from a live trace
# ---------------------------------------------------------------------------


def _is_failure_text(text: str) -> bool:
    return any(m in text for m in FAILURE_MARKERS)


_NOISE_VALUE = re.compile(r"^<(function|module|class|built-in|bound method|method)\b")


def _var_pairs(variables, limit: int = 40) -> list[tuple[str, str]]:
    """Name/value pairs, without the module-level names a dynamic
    language's frame also sees (dunders, functions, modules, classes)."""
    out = []
    for v in variables:
        name = getattr(v, "name", "?")
        value = str(getattr(v, "value", ""))
        if name.startswith("__") and name.endswith("__"):
            continue
        if _NOISE_VALUE.match(value) or "<function " in value or "<module " in value:
            continue
        out.append((name, value))
        if len(out) >= limit:
            break
    return out


def _call_fact(c) -> CallFact:
    loc = getattr(c, "location", None)
    rv = getattr(c, "return_value", None)
    return CallFact(
        name=display_name(c.function_name),
        path=getattr(loc, "path", "") or "",
        line=getattr(loc, "line", 0) or 0,
        depth=getattr(c, "depth", 0) or 0,
        args=_var_pairs(getattr(c, "arguments", []) or []),
        returned=None if rv is None else str(getattr(rv, "value", rv)),
        ticks=getattr(c, "ticks", None),
        returned_kind=getattr(rv, "type_name", None) if rv is not None else None,
    )


def raising_call(calls: list[CallFact]) -> Optional[int]:
    """The call an uncaught exception started in, as the call trace shows it.

    A recorder that sees an exception unwind records it as the ``Raw`` (or
    ``Error``) return value of every call it leaves, all carrying the same
    message.  The exception is uncaught when that chain reaches the
    outermost recorded call that has a return value; the deepest call of the
    chain is where it was raised.  Returns that call's index in ``calls``
    (pre-order, with depths), or ``None``.
    """
    stack: list[int] = []  # indexes of the open ancestors
    best: Optional[int] = None
    for i, c in enumerate(calls):
        while stack and calls[stack[-1]].depth >= c.depth:
            stack.pop()
        if c.returned_kind in ("Raw", "Error") and c.returned:
            raw = [a for a in stack if calls[a].returned_kind in ("Raw", "Error")]
            # The same message on every raw/error-returning ancestor, and
            # nothing above the outermost of them returned a real value.
            if raw and all(calls[a].returned == c.returned for a in raw):
                above = [calls[a] for a in stack if a < raw[0]]
                if all(a.returned in (None, "", '"<exit>"', "<exit>") for a in above):
                    if best is None or c.depth > calls[best].depth:
                        best = i
        stack.append(i)
    return best


def collect_facts(trace, question: Optional[str] = None,
                  focus: Optional[str] = None) -> Facts:
    """Gather the facts a digest is built from, using only existing queries.

    A query the recording cannot answer leaves its facts empty with a note;
    it never fails the whole digest (spec §2.6).
    """
    from codetracer.exceptions import TraceError  # local: keep build_digest import-light

    explicit_focus = parse_focus(focus)
    facts = Facts()
    try:
        facts.language = str(trace.language or "")
    except TraceError:
        pass
    try:
        facts.source_files = list(trace.source_files)
    except TraceError:
        pass
    try:
        facts.total_events = int(trace.total_events)
    except (TraceError, TypeError, ValueError):
        pass

    try:
        calls = trace.calltrace(start=0, count=CALL_LIMIT, depth=64)
        facts.calls = [_call_fact(c) for c in calls]
        total = getattr(trace, "_last_total_calls", None)
        facts.total_calls = total if isinstance(total, int) else len(facts.calls)
        if not facts.calls:
            facts.calls_note = "this recording carries no call trace"
        elif is_stack_only(facts.calls, facts.language):
            facts.calls_note = ("this native recording keeps no call tree: the calls shown are the stack "
                                "at the recording's start; the failure section has the stack at the failure")
    except TraceError as e:
        facts.calls_note = f"call trace unavailable ({e})"

    try:
        events = trace.events(start=0, count=EVENT_LIMIT)
    except TraceError:
        events = []
    for e in events:
        loc = e.location
        text = e.content or e.message or ""
        # rr recordings can carry a write's newlines as literal "\n".
        if facts.language.lower() in NATIVE_LANGUAGES and "\\n" in text:
            text = text.replace("\\n", "\n")
        facts.events.append(EventFact(kind=e.kind, text=text,
                                      path=getattr(loc, "path", "") if loc else "",
                                      line=getattr(loc, "line", 0) if loc else 0,
                                      ticks=e.ticks))
    for ev in facts.events:
        if ev.kind in ("stdout", "write", "Write"):
            facts.stdout_lines.extend(ev.text.splitlines() or [""])
        elif "err" in ev.kind.lower():
            facts.stderr_lines.extend(ev.text.splitlines() or [""])
    if not facts.total_events and facts.events:
        facts.total_events = len(facts.events)
    if not facts.stdout_lines:
        try:
            out = trace.terminal_output()
            facts.stdout_lines = out.splitlines()
        except TraceError:
            pass

    facts.failure = _collect_failure(trace, facts)
    names = facts.function_names()
    target = explicit_focus or focus_from_question(question, names, facts.source_files)
    if target:
        facts.focus = _collect_focus(trace, facts, *target)
    return facts


#: Markers strong enough to call any write a failure: a recorder that does
#: not tell stderr from stdout (rr recordings report every write as stdout)
#: still shows a failed assertion, a panic or a traceback this way.
STRONG_FAILURE_MARKERS = ("Assertion `", "Assertion failed", "panicked at", "Traceback (most recent call last)",
                          "Error: unhandled exception", "[AssertionDefect]", "SIGSEGV", "Segmentation fault")


def failure_signal(facts: Facts) -> Optional[EventFact]:
    """The first failure signal (spec §3.1): an error event, else a stderr
    write carrying a failure marker, else any write carrying a strong one."""
    for ev in facts.events:
        if ev.kind.lower() in ("error", "exception"):
            return ev
    for ev in facts.events:
        if "err" in ev.kind.lower() and _is_failure_text(ev.text):
            return ev
    for ev in facts.events:
        if any(m in ev.text for m in STRONG_FAILURE_MARKERS):
            return ev
    return None


#: Languages whose recordings replay natively (rr): their call trace is the
#: call stack at the current position, not a tree of every call.
NATIVE_LANGUAGES = frozenset(("c", "cpp", "c++", "rust", "nim", "go", "d", "fortran", "pascal", "ada", "zig"))


def is_stack_only(calls: list[CallFact], language: str) -> bool:
    """Whether ``calls`` is a single chain (one call per depth), as a native
    recording's call trace is: then it is a stack, not the program's calls."""
    if language.lower() not in NATIVE_LANGUAGES or not calls:
        return False
    return all(b.depth == a.depth + 1 for a, b in zip(calls, calls[1:]))


def _failure_message(facts: Facts, ev: EventFact) -> str:
    lines = [ln for ln in ev.text.splitlines() if ln.strip()]
    if ev.kind.lower() not in ("error", "exception"):
        # A traceback's last line names the exception; prefer the stream's
        # last line that carries a marker.
        stream = [ln for ln in facts.stderr_lines if ln.strip()]
        marked = [ln for ln in stream if _is_failure_text(ln)]
        if marked:
            return marked[-1].strip()
    return lines[-1].strip() if lines else ev.kind


def goto_raise_point(trace, call: CallFact, max_steps: int = 3000) -> bool:
    """Move to the last line ``call`` executed: where its exception was raised.

    Steps over from the call's entry until execution leaves its frame and
    goes back to the last moment inside it.  Returns False when the call's
    moment is unknown or the frame cannot be followed.
    """
    from codetracer.exceptions import NavigationError, TraceError

    if call.ticks is None:
        return False
    last = call.ticks
    try:
        trace.goto_ticks(call.ticks)
        frames = trace.stack_trace()
        depth, function = len(frames), frames[0].function_name if frames else call.name
        for _ in range(max_steps):
            try:
                trace.step_over()
            except StopIteration:
                # The end of the recording: a step from a DB recording's
                # last step raises without moving, and the step onto an rr
                # recording's exit raises there.  Count where it stopped
                # while that is still in the call's frame.
                fr = trace.stack_trace()
                if len(fr) == depth and fr and fr[0].function_name == function:
                    last = trace.ticks
                break
            d = len(trace.stack_trace())
            if d < depth:
                break
            if d == depth:
                last = trace.ticks
        trace.goto_ticks(last)
        return True
    except (TraceError, NavigationError):
        try:
            trace.goto_ticks(last)
            return True
        except (TraceError, NavigationError):
            return False


def _failure_from_raise(trace, facts: Facts) -> Optional[FailureFact]:
    """A failure the event log does not show: an uncaught exception seen
    only as the return value of the calls it unwound (``raising_call``)."""
    from codetracer.exceptions import TraceError

    idx = raising_call(facts.calls)
    if idx is None:
        return None
    call = facts.calls[idx]
    fl = FailureFact(message=f"uncaught exception raised in {call.name}: {call.returned}",
                     path=call.path, line=call.line, function=call.name, ticks=call.ticks)
    if goto_raise_point(trace, call):
        try:
            frames = trace.stack_trace()
            fl.stack = [(display_name(fr.function_name), fr.location.path, fr.location.line) for fr in frames]
            if fl.stack:
                fl.function, fl.path, fl.line = fl.stack[0]
            fl.ticks = trace.ticks
            fl.locals = _var_pairs(trace.locals(depth=1, count_budget=200))
        except (TraceError, StopIteration):
            pass
    return fl


def _frame_index(frames, path: str, line: int) -> Optional[int]:
    """The index (innermost first) of the frame standing at ``path:line``."""
    from codetracer.failure_path import match_source

    for i, fr in enumerate(frames):
        loc = fr.location
        if loc.line == line and match_source(path, [loc.path]):
            return i
    return None


def _collect_failure(trace, facts: Facts) -> Optional[FailureFact]:
    from codetracer.exceptions import TraceError

    ev = failure_signal(facts)
    if ev is None:
        fl = _failure_from_raise(trace, facts)
        if fl is not None and fl.path and fl.line:
            try:
                src = trace.read_source(fl.path).splitlines()
                if 0 < fl.line <= len(src):
                    fl.source_line = src[fl.line - 1]
            except TraceError:
                pass
        return fl
    from codetracer.failure_path import _goto_line_before, program_failure_location

    fl = FailureFact(message=_failure_message(facts, ev), path=ev.path, line=ev.line,
                     ticks=ev.ticks)
    # A traceback or panic message names the failing line; the write itself
    # often happens later (a Python traceback is printed at exit, after the
    # failing frame is gone).  Run back from the write to that line's last
    # execution, so the stack and locals are the failing frame's.
    named = program_failure_location(ev.text, facts.source_files)
    try:
        moved = False
        if named:
            moved = _goto_line_before(trace, named[0], named[1], ev.ticks or None)
        if not moved and ev.ticks:
            trace.goto_ticks(ev.ticks)
        frames = trace.stack_trace()
        if moved and named:
            # A breakpoint on the named line can stop inside a call that line
            # makes (a Nim assertion stops in the runtime that raises it):
            # step back out to the named line's own frame.
            outer = _frame_index(frames, named[0], named[1])
            for _ in range(outer or 0):
                trace.reverse_step_out()
            if outer:
                frames = trace.stack_trace()
        if moved:
            fl.ticks = trace.ticks
        fl.stack = [(display_name(fr.function_name), fr.location.path, fr.location.line) for fr in frames]
        # The deepest frame that has source is where the failure is reported.
        for fn, p, ln in fl.stack:
            if p and ln:
                fl.function, fl.path, fl.line = fn, p, ln
                break
        if named and not moved:
            fl.path, fl.line, fl.function = named[0], named[1], named[2] or fl.function
        fl.locals = _var_pairs(trace.locals(depth=1, count_budget=200)) if moved or not named else []
    except (TraceError, StopIteration):
        if named:
            fl.path, fl.line, fl.function = named
    if fl.path and fl.line:
        try:
            src = trace.read_source(fl.path).splitlines()
            if 0 < fl.line <= len(src):
                fl.source_line = src[fl.line - 1]
        except TraceError:
            pass
    return fl


def _collect_focus(trace, facts: Facts, kind: str, target: str) -> FocusFact:
    from codetracer.exceptions import TraceError

    fo = FocusFact(kind=kind, target=target)
    if kind == "function":
        hits = [c for c in facts.calls if c.name == target]
        fo.total = len(hits)
        fo.entries = [{"text": call_signature(c, VALUE_LIMIT), "path": c.path,
                       "line": c.line, "ticks": c.ticks} for c in hits]
        if not hits:
            fo.note = "no recorded call of this function"
    elif kind == "line":
        path, _, line = target.rpartition(":")
        full = next((f for f in facts.source_files if f == path or f.endswith("/" + path)), path)
        try:
            vt = trace.value_trace(full, int(line), mode="line")
            steps = list(getattr(vt, "steps", []) or [])
            fo.total = len(steps)
            for s in steps:
                vals = getattr(s, "after_values", None) or getattr(s, "before_values", None) or {}
                text = " ".join(f"{k}={elide(v, 40)}" for k, v in list(vals.items())[:6]) or "(reached)"
                fo.entries.append({"text": text, "path": full, "line": int(line),
                                   "ticks": getattr(s, "ticks", None)})
            if not steps:
                fo.note = "line never reached"
        except TraceError as e:
            fo.note = f"value trace unavailable ({e})"
    else:  # variable
        for c in facts.calls:
            for n, v in c.args:
                if n == target:
                    fo.entries.append({"text": f"{c.name}({n}={elide(v, VALUE_LIMIT)})",
                                       "path": c.path, "line": c.line, "ticks": c.ticks})
        if facts.failure:
            for n, v in facts.failure.locals:
                if n == target:
                    fo.entries.append({"text": f"at the failure: {n}={elide(v, VALUE_LIMIT)}",
                                       "path": facts.failure.path, "line": facts.failure.line,
                                       "ticks": facts.failure.ticks})
        fo.total = len(fo.entries)
        if not fo.entries:
            fo.note = "not seen as a call argument or at the failure"
    return fo


def digest(trace, question: Optional[str] = None, focus: Optional[str] = None,
           budget_tokens: int = DEFAULT_BUDGET, fmt: str = "text") -> Digest:
    """Collect facts from ``trace`` and build a digest (``Trace.digest``)."""
    check_budget(budget_tokens)
    parse_focus(focus)
    return build_digest(collect_facts(trace, question, focus), question, budget_tokens, fmt)
