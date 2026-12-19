"""Multi-process Session, Correlation, Sequence Diagram, and Agentic Query API.

This module implements the ergonomic agentic Python API specified in
``codetracer-specs/spec/Agent-Tooling/Agentic-Python-API.md``:

- Multi-process :class:`Session` handles (:func:`open_session`) over
  ``session.toml`` manifests or directories, with role-indexed :class:`Trace`
  access (``s["api"]``, ``s.active``).
- Strict lazy paging via :class:`Page` (default ``count=60``, hard cap
  ``MAX_PAGE_COUNT=200``).
- Correlation queries (:meth:`Session.correlations`, :meth:`Session.undelivered`)
  returning :class:`Communication` edges with fluent :meth:`jump_to_sender` and
  :meth:`jump_to_receiver`.
- Windowed Sequence Diagrams (:meth:`Session.sequence_diagram` ->
  :class:`SequenceWindow`) with :meth:`SequenceWindow.to_mermaid` and
  token-budgeted :meth:`SequenceWindow.to_table`.
- Purely in-memory patch-anchored markers (:meth:`Session.apply_marker_patch`,
  :meth:`Session.add_correlation_marker`) with structured drift diagnostics and
  :class:`AnchorDriftError`.
- Unified Chronology (:class:`ChronologyEvent`), Value History
  (:class:`ValueChange`), Macro/Sourcemap/Branch-Coverage models, and live
  human-agent UI handoff (:meth:`Session.present_in_ui` ->
  :class:`HandoffReceipt`).
"""

from __future__ import annotations

import math
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import (
    TYPE_CHECKING,
    Any,
    Callable,
    Generic,
    Iterator,
    Optional,
    TypeVar,
    Union,
    overload,
)

from codetracer.connection import DaemonConnection, VmHostConnection
from codetracer.exceptions import (
    AnchorDriftError,
    NavigationError,
    RefusalError,
    TraceError,
    TraceNotFoundError,
)
from codetracer.types import DictAccessMixin, Location

if TYPE_CHECKING:
    from codetracer.trace import Trace

T = TypeVar("T")

DEFAULT_PAGE_COUNT: int = 60
MAX_PAGE_COUNT: int = 200
MIN_TABLE_BUDGET_TOKENS: int = 120
MAX_TABLE_BUDGET_TOKENS: int = 16000

VALID_DELIVERY_STATES: tuple[str, ...] = (
    "delivered",
    "undelivered",
    "pending",
    "in_flight_at_trace_end",
    "external",
)

VALID_CHRONOLOGY_PRESETS: tuple[str, ...] = (
    "high_level",
    "http",
    "transactions",
    "all",
)


def _estimate_tokens(text: str) -> int:
    """Deterministic conservative token estimate: ``ceil(len(text) / 4)``."""
    return math.ceil(len(text) / 4)


def _validate_paging(start: int, count: int) -> tuple[int, int]:
    """Validate lazy-paging bounds and enforce ``MAX_PAGE_COUNT``."""
    if isinstance(start, bool) or not isinstance(start, int) or start < 0:
        raise ValueError(f"start must be a non-negative integer, got {start!r}")
    if (
        isinstance(count, bool)
        or not isinstance(count, int)
        or count < 1
        or count > MAX_PAGE_COUNT
    ):
        raise ValueError(
            f"count must be an integer in 1..{MAX_PAGE_COUNT}, got {count!r}"
        )
    return start, count


def _truncate_text(text: str, max_len: int) -> str:
    clean = " ".join(str(text).splitlines()).strip()
    if len(clean) <= max_len:
        return clean
    if max_len <= 1:
        return clean[:max_len]
    return clean[: max_len - 1] + "…"


def _sanitize_mermaid_id(raw: str, fallback: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9_]", "_", raw or "")
    if not cleaned or cleaned[0].isdigit():
        return fallback
    return cleaned


def _sanitize_mermaid_label(text: str, max_len: int = 64) -> str:
    clean = _truncate_text(text, max_len)
    # Escape characters that can terminate a Mermaid message label.
    return clean.replace(";", ",").replace(":", " -")


def _parse_location(raw: Any) -> Optional[Location]:
    if not isinstance(raw, dict):
        return None
    path = str(raw.get("path", raw.get("sourcePath", "")) or "")
    line = int(raw.get("line", raw.get("sourceLine", 0)) or 0)
    column = int(raw.get("column", 0) or 0)
    if not path and line == 0:
        return None
    return Location(path=path, line=line, column=column)


# ---------------------------------------------------------------------------
# Strict Lazy Paging: Page[T]
# ---------------------------------------------------------------------------


class Page(Generic[T]):
    """A strictly bounded, lazily-paged slice of query results.

    Satisfies the agent-ergonomics paging invariant: queries never dump
    unbounded traces by default, and :meth:`next_page` fetches the next
    window on demand.
    """

    def __init__(
        self,
        items: list[T],
        *,
        start: int = 0,
        count: int = DEFAULT_PAGE_COUNT,
        total: Optional[int] = None,
        has_more: Optional[bool] = None,
        fetch_next: Optional[Callable[[int, int], "Page[T]"]] = None,
    ) -> None:
        self.items: list[T] = list(items)
        self.start: int = int(start)
        self.count: int = int(count)
        self.total: int = int(
            total if total is not None else self.start + len(self.items)
        )
        if has_more is None:
            self.has_more: bool = (self.start + len(self.items)) < self.total
        else:
            self.has_more = bool(has_more)
        self._fetch_next = fetch_next

    def next_page(self) -> Optional["Page[T]"]:
        """Lazily fetch the next page, or return ``None`` if at the end."""
        if not self.has_more or self._fetch_next is None:
            return None
        next_start = self.start + len(self.items)
        if next_start <= self.start and self.items:
            return None
        return self._fetch_next(next_start, self.count)

    def __iter__(self) -> Iterator[T]:
        return iter(self.items)

    def __len__(self) -> int:
        return len(self.items)

    def __bool__(self) -> bool:
        return bool(self.items)

    @overload
    def __getitem__(self, index: int) -> T: ...

    @overload
    def __getitem__(self, index: slice) -> list[T]: ...

    def __getitem__(self, index: Union[int, slice]) -> Union[T, list[T]]:
        return self.items[index]

    def summary(self) -> str:
        """Compact LLM-readable summary of this page."""
        if not self.items:
            return f"Page [0 of {self.total}] (empty)"
        end = self.start + len(self.items)
        lines = [f"Page [{self.start}..{end} of {self.total}]"]
        for item in self.items:
            if hasattr(item, "summary") and callable(getattr(item, "summary")):
                lines.append(f"  - {item.summary()}")
            else:
                lines.append(f"  - {item}")
        if self.has_more:
            remaining = max(0, self.total - end)
            lines.append(f"  ... (+{remaining} more; call .next_page())")
        return "\n".join(lines)

    def __str__(self) -> str:
        return self.summary()

    def __repr__(self) -> str:
        return (
            f"Page(len={len(self.items)}, start={self.start}, "
            f"count={self.count}, total={self.total}, has_more={self.has_more})"
        )


# ---------------------------------------------------------------------------
# Multi-process & Sequence Diagram data models
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class SessionProcess(DictAccessMixin):
    """Metadata for one recorded process in a multi-process :class:`Session`."""

    role: str
    process_id: str
    trace_path: str
    language: str = ""
    command: str = ""
    total_events: int = 0
    is_active: bool = False

    def summary(self) -> str:
        lang = f" ({self.language})" if self.language else ""
        active = " *active*" if self.is_active else ""
        return (
            f"{self.role}{lang} [id={self.process_id}, events={self.total_events}]"
            f"{active}"
        )

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class SequenceJumpTarget(DictAccessMixin):
    """Jump coordinate for a sender tail or receiver arrowhead."""

    process_id: str
    tick: int
    step_id: int
    timestamp_ns: Optional[int] = None
    source_path: str = ""
    source_line: int = 0
    role: str = ""
    _goto_fn: Optional[Callable[[], Location]] = field(
        default=None, repr=False, compare=False
    )

    def goto(self) -> Location:
        """Navigate the owning Session/Trace to this jump target."""
        if self._goto_fn is None:
            raise NavigationError(
                f"SequenceJumpTarget ({self.role or self.process_id} "
                f"tick={self.tick}) is not bound to a live Session."
            )
        return self._goto_fn()

    def summary(self) -> str:
        who = self.role or self.process_id
        loc = f" {self.source_path}:{self.source_line}" if self.source_path else ""
        return f"{who}@tick={self.tick}{loc}"

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class SequenceParticipant(DictAccessMixin):
    """One participant column (lifeline) in a :class:`SequenceWindow`."""

    index: int
    process_id: str
    label: str
    language: str = ""
    role: str = ""
    edge_count: int = 0

    def summary(self) -> str:
        who = self.role or self.label or self.process_id
        lang = f" ({self.language})" if self.language else ""
        return f"p{self.index}: {who}{lang} ({self.edge_count} edges)"

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class SequenceTopicCount(DictAccessMixin):
    """Topic / boundary chip count in a :class:`SequenceWindow`."""

    topic: str
    count: int

    def summary(self) -> str:
        return f"{self.topic} ({self.count})"

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class Communication(DictAccessMixin):
    """A correlated cross-process (or cross-thread) communication edge."""

    _ALIASES = {"topic": "boundary"}

    index: int
    kind: str
    delivery_state: str
    boundary: str
    key: str
    label: str
    sender: SequenceJumpTarget
    receivers: list[SequenceJumpTarget] = field(default_factory=list)
    detail: Optional[str] = None
    latency_us: Optional[int] = None
    is_future: bool = False
    from_participant: int = 0
    to_participants: list[int] = field(default_factory=list)
    _jump_sender_fn: Optional[Callable[[], Location]] = field(
        default=None, repr=False, compare=False
    )
    _jump_receiver_fn: Optional[Callable[[Optional[str]], Location]] = field(
        default=None, repr=False, compare=False
    )

    def jump_to_sender(self) -> Location:
        """Switch to the sender process and jump to the send coordinate."""
        if self._jump_sender_fn is not None:
            return self._jump_sender_fn()
        return self.sender.goto()

    def jump_to_receiver(self, role: Optional[str] = None) -> Location:
        """Switch to a receiver process and jump to its recv coordinate.

        For 1:N multicast edges, pass *role* to select a specific recipient;
        when *role* is omitted, jumps to the first recorded receiver.
        """
        if not self.receivers:
            raise NavigationError(
                f"Communication #{self.index} [{self.boundary} key={self.key}] "
                f"has no recorded receiver (delivery_state={self.delivery_state}); "
                f"call .jump_to_sender() to inspect the send site."
            )
        if self._jump_receiver_fn is not None:
            return self._jump_receiver_fn(role)
        if role is None:
            return self.receivers[0].goto()
        for recv in self.receivers:
            if recv.role == role or recv.process_id == role:
                return recv.goto()
        available = [r.role or r.process_id for r in self.receivers]
        raise NavigationError(
            f"Receiver role {role!r} not found on communication #{self.index}; "
            f"available receivers: {available}"
        )

    def goto(self) -> Location:
        """Fluent alias for :meth:`jump_to_sender`."""
        return self.jump_to_sender()

    def summary(self) -> str:
        src = self.sender.role or self.sender.process_id or f"p{self.from_participant}"
        if self.receivers:
            dsts = ",".join(
                r.role or r.process_id for r in self.receivers
            )
        else:
            dsts = "<none>"
        lat = f" {self.latency_us}us" if self.latency_us is not None else ""
        payload = f" ({_truncate_text(self.label, 36)})" if self.label else ""
        return (
            f"#{self.index} [{self.delivery_state}] {src} -> {dsts} "
            f"{self.boundary} key={self.key}{payload}{lat}"
        )

    def __str__(self) -> str:
        return self.summary()


class SequenceWindow:
    """A strictly windowed multi-process sequence diagram slice.

    Backed by ``ct/sequence-diagram-load`` (default 60 edges, hard cap 200).
    Provides :meth:`to_mermaid` for visual rendering and token-budgeted
    :meth:`to_table` for compact LLM context windows.
    """

    def __init__(
        self,
        *,
        participants: list[SequenceParticipant],
        topics: list[SequenceTopicCount],
        edges: list[Communication],
        start: int = 0,
        count: int = DEFAULT_PAGE_COUNT,
        total: int = 0,
        has_more_before: bool = False,
        has_more_after: bool = False,
        current_playhead_index: Optional[int] = None,
        is_live: bool = False,
        fetch_window: Optional[Callable[[int, int], "SequenceWindow"]] = None,
    ) -> None:
        self.participants = list(participants)
        self.topics = list(topics)
        self.edges = list(edges)
        self.start = int(start)
        self.count = int(count)
        self.total = int(total)
        self.has_more_before = bool(has_more_before)
        self.has_more_after = bool(has_more_after)
        self.current_playhead_index = current_playhead_index
        self.is_live = bool(is_live)
        self._fetch_window = fetch_window

    def next_page(self) -> Optional["SequenceWindow"]:
        """Fetch the next window of sequence edges, or ``None`` if at the end."""
        if not self.has_more_after or self._fetch_window is None:
            return None
        return self._fetch_window(self.start + len(self.edges), self.count)

    def prev_page(self) -> Optional["SequenceWindow"]:
        """Fetch the previous window of sequence edges, or ``None`` if at start."""
        if not self.has_more_before or self._fetch_window is None or self.start <= 0:
            return None
        prev_start = max(0, self.start - self.count)
        return self._fetch_window(prev_start, self.count)

    def _participant_name(self, idx: int, fallback: str = "") -> str:
        for p in self.participants:
            if p.index == idx:
                return p.role or p.label or p.process_id
        return fallback or f"p{idx}"

    def to_mermaid(
        self,
        *,
        include_future: bool = True,
        max_label_len: int = 64,
    ) -> str:
        """Render the current window as a valid Mermaid ``sequenceDiagram``."""
        lines: list[str] = ["sequenceDiagram"]

        pid_by_index: dict[int, str] = {}
        used_ids: set[str] = set()
        for p in self.participants:
            raw_id = p.role or p.process_id or f"p{p.index}"
            mid = _sanitize_mermaid_id(raw_id, f"p{p.index}")
            if mid in used_ids:
                mid = f"{mid}_{p.index}"
            used_ids.add(mid)
            pid_by_index[p.index] = mid
            disp = p.label or p.role or p.process_id
            if p.language:
                disp = f"{disp} ({p.language})"
            lines.append(f"    participant {mid} as {disp}")

        need_ext = False
        edge_lines: list[str] = []
        for edge in self.edges:
            if not include_future and edge.is_future:
                continue
            src_id = pid_by_index.get(edge.from_participant)
            if src_id is None:
                src_id = _sanitize_mermaid_id(
                    edge.sender.role or edge.sender.process_id,
                    f"p{edge.from_participant}",
                )
                pid_by_index[edge.from_participant] = src_id
                lines.append(f"    participant {src_id}")

            base_text = f"[{edge.boundary}] {edge.label or edge.key}"
            if edge.latency_us is not None:
                base_text += f" ({edge.latency_us}us)"
            msg = _sanitize_mermaid_label(base_text, max_label_len)

            if edge.delivery_state == "undelivered":
                arrow = "--x"
            elif edge.delivery_state in ("pending", "in_flight_at_trace_end", "external"):
                arrow = "--)"
            else:
                arrow = "->>"

            if edge.to_participants:
                for dst_idx in edge.to_participants:
                    dst_id = pid_by_index.get(dst_idx, f"p{dst_idx}")
                    edge_lines.append(f"    {src_id}{arrow}{dst_id}: {msg}")
            elif edge.receivers:
                for recv in edge.receivers:
                    dst_id = _sanitize_mermaid_id(
                        recv.role or recv.process_id, "dst"
                    )
                    edge_lines.append(f"    {src_id}{arrow}{dst_id}: {msg}")
            else:
                need_ext = True
                edge_lines.append(
                    f"    {src_id}{arrow}external: {msg} ({edge.delivery_state})"
                )

            if (
                self.current_playhead_index is not None
                and edge.index == self.current_playhead_index
            ):
                edge_lines.append(
                    f"    Note over {src_id}: playhead @ edge #{edge.index}"
                )

        if need_ext and "external" not in used_ids:
            lines.append("    participant external as (external/unmatched)")

        lines.extend(edge_lines)
        return "\n".join(lines)

    def to_table(self, budget_tokens: int = 800) -> str:
        """Render the current window as a compact Markdown table within *budget_tokens*.

        Strictly guarantees ``ceil(len(output) / 4) <= budget_tokens``.
        Raises :class:`ValueError` if *budget_tokens* is outside
        ``120..16000``.
        """
        if (
            isinstance(budget_tokens, bool)
            or not isinstance(budget_tokens, int)
            or budget_tokens < MIN_TABLE_BUDGET_TOKENS
            or budget_tokens > MAX_TABLE_BUDGET_TOKENS
        ):
            raise ValueError(
                f"budget_tokens must be in "
                f"{MIN_TABLE_BUDGET_TOKENS}..{MAX_TABLE_BUDGET_TOKENS}, "
                f"got {budget_tokens!r}"
            )

        end = self.start + len(self.edges)
        header_lines = [
            f"SequenceWindow [{self.start}..{end} of {self.total}] "
            f"(participants={len(self.participants)}, live={self.is_live})",
            "| # | From | To | Boundary | Key | State | Latency |",
            "| - | ---- | -- | -------- | --- | ----- | ------- |",
        ]

        rows: list[str] = []
        for edge in self.edges:
            src = self._participant_name(
                edge.from_participant,
                edge.sender.role or edge.sender.process_id,
            )
            if edge.receivers:
                dst = ",".join(
                    r.role or r.process_id for r in edge.receivers[:3]
                )
                if len(edge.receivers) > 3:
                    dst += f"+{len(edge.receivers) - 3}"
            elif edge.to_participants:
                dst = ",".join(
                    self._participant_name(i) for i in edge.to_participants[:3]
                )
            else:
                dst = "-"
            lat = f"{edge.latency_us}us" if edge.latency_us is not None else "-"
            boundary = _truncate_text(edge.boundary, 20).replace("|", "\\|")
            key = _truncate_text(edge.key, 24).replace("|", "\\|")
            src_c = _truncate_text(src, 16).replace("|", "\\|")
            dst_c = _truncate_text(dst, 20).replace("|", "\\|")
            rows.append(
                f"| {edge.index} | {src_c} | {dst_c} | {boundary} | {key} | "
                f"{edge.delivery_state} | {lat} |"
            )

        def _footer(omitted: int) -> str:
            more_after = max(0, self.total - end)
            total_hidden = omitted + more_after
            if omitted > 0:
                return (
                    f"... (+{omitted} edges trimmed by budget_tokens={budget_tokens}; "
                    f"{total_hidden} total remaining — call .next_page() or narrow topics=/participants=)"
                )
            if self.has_more_after:
                return f"... (+{more_after} more edges; call .next_page())"
            return ""

        accepted: list[str] = []
        for idx, row in enumerate(rows):
            omitted_if_stop_after = len(rows) - (idx + 1)
            candidate_lines = header_lines + accepted + [row]
            foot = _footer(omitted_if_stop_after)
            if foot:
                candidate_lines.append(foot)
            if _estimate_tokens("\n".join(candidate_lines)) <= budget_tokens:
                accepted.append(row)
            else:
                break

        omitted = len(rows) - len(accepted)
        out_lines = header_lines + accepted
        foot = _footer(omitted)
        if foot:
            out_lines.append(foot)
        result = "\n".join(out_lines)
        # Hard invariant fallback: ensure we never exceed budget_tokens even on
        # extreme narrow budgets.
        max_chars = budget_tokens * 4
        if len(result) > max_chars:
            result = result[: max(0, max_chars - 1)] + "…"
        return result

    def summary(self) -> str:
        return self.to_table(budget_tokens=800)

    def __str__(self) -> str:
        return self.summary()


# ---------------------------------------------------------------------------
# Patch-anchored overlay models
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class AnchorDiagnostic(DictAccessMixin):
    """Resolution outcome for one patch hunk or context-anchored marker/tracepoint."""

    path: str
    status: str  # "exact" | "shifted" | "fuzzy" | "ambiguous" | "unmatched"
    resolved_line: Optional[int] = None
    original_line: Optional[int] = None
    delta: int = 0
    score: Optional[float] = None
    candidates: list[int] = field(default_factory=list)
    reason: str = ""
    hint: str = ""
    marker_id: Optional[str] = None

    @property
    def ok(self) -> bool:
        return self.status in ("exact", "shifted", "fuzzy")

    def summary(self) -> str:
        if self.status == "exact":
            return f"[exact] {self.path}:{self.resolved_line}"
        if self.status == "shifted":
            sign = "+" if self.delta >= 0 else ""
            return (
                f"[shifted {sign}{self.delta}] {self.path}:{self.original_line}"
                f"->{self.resolved_line}"
            )
        if self.status == "fuzzy":
            sc = f"{self.score:.2f}" if self.score is not None else "?"
            return f"[fuzzy score={sc}] {self.path}:{self.resolved_line}"
        if self.status == "ambiguous":
            return (
                f"[ambiguous] {self.path} candidates={self.candidates} "
                f"{self.hint or self.reason}".strip()
            )
        return f"[{self.status}] {self.path}: {self.reason or self.hint}"

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class PatchApplyResult(DictAccessMixin):
    """Result of :meth:`Session.apply_marker_patch`."""

    applied_count: int
    shifted_count: int = 0
    fuzzy_count: int = 0
    drifted_count: int = 0
    markers_registered: int = 0
    tracepoints_registered: int = 0
    diagnostics: list[AnchorDiagnostic] = field(default_factory=list)

    @property
    def ok(self) -> bool:
        return self.drifted_count == 0

    def summary(self) -> str:
        lines = [
            f"PatchApplyResult(applied={self.applied_count}, "
            f"shifted={self.shifted_count}, fuzzy={self.fuzzy_count}, "
            f"drifted={self.drifted_count}, markers={self.markers_registered}, "
            f"tracepoints={self.tracepoints_registered})"
        ]
        for diag in self.diagnostics:
            if not diag.ok or diag.status in ("shifted", "fuzzy"):
                lines.append(f"  - {diag.summary()}")
        return "\n".join(lines)

    def __str__(self) -> str:
        return self.summary()


# ---------------------------------------------------------------------------
# Unified Chronology, Value History, Macro/Sourcemap, Coverage, Handoff
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class ChronologyEvent(DictAccessMixin):
    """One row from :meth:`Trace.chronology` (Unified Chronology)."""

    id: int
    kind: str
    importance: str = "detail"
    category: str = "io"
    schema_id: Optional[str] = None
    process_name: str = ""
    message: str = ""
    ticks: int = 0
    step_id: Optional[int] = None
    duration_ns: Optional[int] = None
    status: Optional[str] = None
    location: Optional[Location] = None
    fields: dict[str, Any] = field(default_factory=dict)
    custom_html: Optional[str] = None
    _goto_fn: Optional[Callable[[], Location]] = field(
        default=None, repr=False, compare=False
    )

    def goto(self) -> Location:
        """Seek the owning Trace to this chronology event."""
        if self._goto_fn is None:
            raise NavigationError(
                f"ChronologyEvent #{self.id} is not bound to a live Trace."
            )
        return self._goto_fn()

    def summary(self) -> str:
        proc = f"{self.process_name} " if self.process_name else ""
        status = f" status={self.status}" if self.status else ""
        dur = (
            f" {self.duration_ns / 1_000_000:.1f}ms"
            if self.duration_ns is not None
            else ""
        )
        loc = f" @ {self.location}" if self.location else ""
        return (
            f"[{self.category}/{self.importance}] {proc}ticks={self.ticks}"
            f"{status}{dur}: {_truncate_text(self.message, 60)}{loc}"
        )

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class ValueChange(DictAccessMixin):
    """One historical mutation returned by :meth:`Trace.value_history`."""

    variable: str
    value: str
    previous_value: Optional[str] = None
    ticks: int = 0
    step_id: Optional[int] = None
    location: Optional[Location] = None
    origin_summary: Optional[str] = None
    index: int = 0
    _goto_fn: Optional[Callable[[], Location]] = field(
        default=None, repr=False, compare=False
    )

    def goto(self) -> Location:
        """Seek the owning Trace to the step where this value change occurred."""
        if self._goto_fn is None:
            raise NavigationError(
                f"ValueChange for {self.variable!r} is not bound to a live Trace."
            )
        return self._goto_fn()

    def summary(self) -> str:
        prev = f"{self.previous_value} -> " if self.previous_value is not None else ""
        loc = f" @ {self.location}" if self.location else ""
        origin = f" ({self.origin_summary})" if self.origin_summary else ""
        return (
            f"{self.variable}: {prev}{self.value} [ticks={self.ticks}]"
            f"{loc}{origin}"
        )

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class MacroExpansion(DictAccessMixin):
    """Macro expansion entry returned by :meth:`Trace.macro_expansions`."""

    name: str
    call_site: Location
    expanded_code: str
    expanded_location: Optional[Location] = None
    depth: int = 0
    ticks: Optional[int] = None
    _goto_fn: Optional[Callable[[], Location]] = field(
        default=None, repr=False, compare=False
    )

    def goto(self) -> Location:
        """Seek the owning Trace to this macro expansion's recorded tick."""
        if self._goto_fn is None:
            raise NavigationError(
                f"MacroExpansion {self.name!r} at {self.call_site} has no bound "
                f"navigation target."
            )
        return self._goto_fn()

    def summary(self) -> str:
        snippet = _truncate_text(self.expanded_code, 60)
        return f"macro {self.name} @ {self.call_site} (depth={self.depth}): {snippet}"

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class GeneratedCodeView(DictAccessMixin):
    """Generated code / sourcemap mapping returned by :meth:`Trace.generated_code`."""

    source_location: Location
    generated_path: str
    generated_line: int
    generated_text: str
    language: str = ""
    mappings: list[dict[str, Any]] = field(default_factory=list)
    ticks: Optional[int] = None
    _goto_fn: Optional[Callable[[], Location]] = field(
        default=None, repr=False, compare=False
    )

    def goto(self) -> Location:
        """Seek the owning Trace to the recorded execution point for this mapping."""
        if self._goto_fn is None:
            raise NavigationError(
                f"GeneratedCodeView for {self.source_location} has no bound "
                f"navigation target."
            )
        return self._goto_fn()

    def summary(self) -> str:
        lang = f" [{self.language}]" if self.language else ""
        snippet = _truncate_text(self.generated_text, 64)
        return (
            f"{self.source_location} -> {self.generated_path}:{self.generated_line}"
            f"{lang}: {snippet}"
        )

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class BranchRecord(DictAccessMixin):
    """Branch hit counts for a single conditional branch."""

    line: int
    branch_id: str
    taken_count: int = 0
    not_taken_count: int = 0
    condition: str = ""

    def summary(self) -> str:
        cond = f" ({_truncate_text(self.condition, 40)})" if self.condition else ""
        return (
            f"L{self.line} [{self.branch_id}] "
            f"taken={self.taken_count} not_taken={self.not_taken_count}{cond}"
        )

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class BranchCoverage(DictAccessMixin):
    """Branch coverage summary returned by :meth:`Trace.branch_coverage`."""

    path: str
    function: Optional[str]
    total_branches: int
    covered_branches: int
    missed_lines: list[int] = field(default_factory=list)
    branches: list[BranchRecord] = field(default_factory=list)

    @property
    def coverage_pct(self) -> float:
        if self.total_branches <= 0:
            return 100.0
        return round((self.covered_branches / self.total_branches) * 100.0, 2)

    def summary(self) -> str:
        fn = f"::{self.function}" if self.function else ""
        missed = (
            f" missed_lines={self.missed_lines}" if self.missed_lines else ""
        )
        return (
            f"BranchCoverage({self.path}{fn}: "
            f"{self.covered_branches}/{self.total_branches} "
            f"({self.coverage_pct:.1f}%){missed})"
        )

    def __str__(self) -> str:
        return self.summary()


@dataclass(frozen=True)
class HandoffReceipt(DictAccessMixin):
    """Receipt returned by :meth:`Session.present_in_ui` after UI handoff."""

    room_url: str
    session_id: str
    role: str
    ticks: int
    location: Location
    note: str = ""
    connected_clients: int = 0
    deep_link: str = ""

    def summary(self) -> str:
        target = self.deep_link or self.room_url
        note_part = f" — {_truncate_text(self.note, 60)}" if self.note else ""
        return (
            f"UI handoff ready: {self.role} @ {self.location} (ticks={self.ticks}) "
            f"-> {target} (clients={self.connected_clients}){note_part}"
        )

    def __str__(self) -> str:
        return self.summary()


# ---------------------------------------------------------------------------
# Parse helpers shared by Session & Trace
# ---------------------------------------------------------------------------


def _parse_anchor_diagnostic(raw: dict) -> AnchorDiagnostic:
    resolved = raw.get("resolvedLine", raw.get("resolved_line"))
    original = raw.get("originalLine", raw.get("original_line"))
    score = raw.get("score")
    return AnchorDiagnostic(
        path=str(raw.get("path", "")),
        status=str(raw.get("status", "unmatched")).lower(),
        resolved_line=int(resolved) if resolved is not None else None,
        original_line=int(original) if original is not None else None,
        delta=int(raw.get("delta", 0) or 0),
        score=float(score) if score is not None else None,
        candidates=[int(c) for c in (raw.get("candidates") or [])],
        reason=str(raw.get("reason", "")),
        hint=str(raw.get("hint", "")),
        marker_id=raw.get("markerId", raw.get("marker_id")),
    )


def _raise_if_anchor_drift(
    response: dict,
    *,
    default_path: str = "",
    default_message: str = "Anchor drifted",
) -> None:
    """Inspect a daemon response and raise :class:`AnchorDriftError` on drift."""
    body = response.get("body") or {}
    status = str(
        body.get("anchorStatus", body.get("status", ""))
    ).lower()
    error_kind = str(body.get("errorKind", body.get("error_kind", ""))).lower()
    if status in ("ambiguous", "unmatched") or error_kind == "anchor_drift":
        diags_raw = body.get("diagnostics") or []
        diags = [_parse_anchor_diagnostic(d) for d in diags_raw if isinstance(d, dict)]
        first_drift = next((d for d in diags if not d.ok), None)
        path = (
            str(body.get("path", ""))
            or (first_drift.path if first_drift else default_path)
        )
        drift_status = (
            status
            if status in ("ambiguous", "unmatched")
            else (first_drift.status if first_drift else "unmatched")
        )
        candidates = [
            int(c)
            for c in (
                body.get("candidates")
                or (first_drift.candidates if first_drift else [])
            )
        ]
        reason = (
            str(body.get("reason", ""))
            or (first_drift.reason if first_drift else "")
            or str(response.get("message", default_message))
        )
        hint = (
            str(body.get("hint", ""))
            or (first_drift.hint if first_drift else "")
        )
        raise AnchorDriftError(
            response.get("message", reason or default_message),
            path=path,
            status=drift_status,
            candidates=candidates,
            reason=reason,
            hint=hint,
            diagnostics=diags,
        )


def _raise_if_refusal(
    response: dict,
    *,
    default_message: str = "Operation refused",
) -> None:
    """Inspect a daemon error response and raise :class:`RefusalError` when structured."""
    body = response.get("body") or {}
    refusal = str(body.get("refusal", "") or "")
    code = str(
        body.get("refusalCode", body.get("refusal_code", body.get("code", ""))) or ""
    )
    hint = str(body.get("hint", "") or "")
    if refusal or code:
        raise RefusalError(
            response.get("message", default_message),
            code=code or refusal,
            refusal=refusal or code,
            hint=hint,
        )


# ---------------------------------------------------------------------------
# Multi-process Session handle
# ---------------------------------------------------------------------------


def open_session(
    session_toml_or_dir: Union[str, Path],
    *,
    daemon_socket: Optional[Union[str, Path]] = None,
    host_source_reads: bool = False,
    daemon_fd: Optional[int] = None,
    transport: str = "daemon",
    vm_host_socket: Optional[Union[str, Path]] = None,
    vm_host_command: Optional[list[str]] = None,
    vm_host_handler: Optional[Callable[[dict[str, Any]], dict[str, Any]]] = None,
    processes: Optional[list[dict[str, Any]]] = None,
) -> "Session":
    """Open a multi-process debugging session from a ``session.toml`` or folder.

    When ``transport="vm_host"``, connects via :class:`VmHostConnection` and
    routes every query and navigation call exclusively through the shared
    headless ViewModels (``headless_vm_rpc``: ``DebuggerSession`` ->
    ``SessionViewModel`` -> ``SequenceDiagramVM`` / ``EventLogVM`` /
    ``CalltraceVM`` / ``FlowVM`` / ``StateVM`` / ``OriginChainVM``).

    When ``transport="daemon"`` (transitional default), connects to the
    backend-manager daemon via :class:`DaemonConnection`.
    """
    p = Path(session_toml_or_dir)
    resolved = str(p.resolve()) if p.exists() else str(session_toml_or_dir)

    if transport == "vm_host":
        vm_conn = VmHostConnection(
            socket_path=vm_host_socket,
            command=vm_host_command,
            handler=vm_host_handler,
            host_source_reads=host_source_reads,
        )
        vm_conn.connect()
        open_params: dict[str, Any] = {"sessionPath": resolved}
        if processes is not None:
            open_params["processes"] = list(processes)
        try:
            body = vm_conn.call("vm/open-session", open_params)
        except Exception:
            vm_conn.close()
            raise
        return Session._from_open_response(resolved, vm_conn, body)

    if transport != "daemon":
        raise ValueError(
            f"Unsupported transport {transport!r}; expected 'daemon' or 'vm_host'"
        )

    conn = DaemonConnection(
        socket_path=daemon_socket,
        host_source_reads=host_source_reads,
        socket_fd=daemon_fd,
    )
    conn.connect()

    response = conn.send_request(
        "ct/py-open-session", {"sessionPath": resolved}
    )
    if not response.get("success"):
        conn.close()
        message = response.get("message", "open_session() failed")
        if "not found" in message.lower() or "cannot read" in message.lower():
            raise TraceNotFoundError(message)
        raise TraceError(message)

    body = response.get("body") or {}
    return Session._from_open_response(resolved, conn, body)


class Session:
    """Multi-process debugging session handle.

    Normally created via :func:`open_session`.  Supports context-manager
    cleanup (``with open_session(...) as s:``), role-indexed lookup
    (``s["api"] -> Trace``), and session-wide distributed debugging queries.
    """

    def __init__(
        self,
        path: Union[str, Path],
        connection: Union[DaemonConnection, VmHostConnection],
        *,
        processes: Optional[list[SessionProcess]] = None,
        active_role: Optional[str] = None,
        session_id: str = "",
        traces: Optional[dict[str, "Trace"]] = None,
    ) -> None:
        from codetracer.trace import Trace

        self._path = str(path)
        self._connection = connection
        self._session_id = session_id or self._path
        self._processes: list[SessionProcess] = list(processes or [])
        self._traces: dict[str, Trace] = {}
        self._id_to_role: dict[str, str] = {}

        if traces:
            for role, tr in traces.items():
                tr._bind_session(self, role)
                self._traces[role] = tr

        for proc in self._processes:
            self._id_to_role[proc.process_id] = proc.role
            if proc.role not in self._traces:
                tr = Trace(
                    path=proc.trace_path or self._path,
                    connection=connection,
                    language=proc.language,
                    total_events=proc.total_events,
                )
                tr._bind_session(self, proc.role)
                self._traces[proc.role] = tr

        if active_role and active_role in self._traces:
            self._active_role = active_role
        else:
            active_proc = next((p for p in self._processes if p.is_active), None)
            if active_proc is not None:
                self._active_role = active_proc.role
            elif self._processes:
                self._active_role = self._processes[0].role
            elif self._traces:
                self._active_role = next(iter(self._traces))
            else:
                self._active_role = ""

    @classmethod
    def _from_open_response(
        cls,
        session_path: str,
        connection: DaemonConnection,
        body: dict,
    ) -> "Session":
        from codetracer.trace import Trace

        procs_raw = body.get("processes") or []
        processes: list[SessionProcess] = []
        traces: dict[str, Trace] = {}
        for idx, item in enumerate(procs_raw):
            role = str(
                item.get("role")
                or item.get("name")
                or item.get("processId")
                or f"proc-{idx}"
            )
            pid = str(item.get("processId", item.get("id", role)))
            tpath = str(item.get("tracePath", session_path))
            lang = str(item.get("language", ""))
            total_ev = int(item.get("totalEvents", 0) or 0)
            proc = SessionProcess(
                role=role,
                process_id=pid,
                trace_path=tpath,
                language=lang,
                command=str(item.get("command", "")),
                total_events=total_ev,
                is_active=bool(item.get("isActive", False)),
            )
            processes.append(proc)
            traces[role] = Trace(
                path=tpath,
                connection=connection,
                language=lang,
                source_files=item.get("sourceFiles", []),
                total_events=total_ev,
                initial_location=item.get("initialLocation"),
                backend_id=int(item.get("backendId", 0) or 0),
            )

        if not processes:
            # Wrap single-trace response gracefully.
            role = str(body.get("activeRole", "main"))
            processes.append(
                SessionProcess(
                    role=role,
                    process_id=str(body.get("processId", role)),
                    trace_path=session_path,
                    language=str(body.get("language", "")),
                    total_events=int(body.get("totalEvents", 0) or 0),
                    is_active=True,
                )
            )
            traces[role] = Trace(
                path=session_path,
                connection=connection,
                language=str(body.get("language", "")),
                source_files=body.get("sourceFiles", []),
                total_events=int(body.get("totalEvents", 0) or 0),
                initial_location=body.get("initialLocation"),
                backend_id=int(body.get("backendId", 0) or 0),
            )

        return cls(
            path=session_path,
            connection=connection,
            processes=processes,
            active_role=body.get("activeRole"),
            session_id=str(body.get("sessionId", session_path)),
            traces=traces,
        )

    # --- Properties & role indexing ---

    @property
    def path(self) -> str:
        return self._path

    @property
    def session_id(self) -> str:
        return self._session_id

    @property
    def processes(self) -> list[SessionProcess]:
        return list(self._processes)

    @property
    def roles(self) -> list[str]:
        return list(self._traces.keys())

    @property
    def active_role(self) -> str:
        return self._active_role

    @property
    def active(self) -> "Trace":
        if not self._active_role or self._active_role not in self._traces:
            raise TraceError("Session has no active process")
        return self._traces[self._active_role]

    def _resolve_role(self, role_or_id: str) -> str:
        if role_or_id in self._traces:
            return role_or_id
        if role_or_id in self._id_to_role:
            return self._id_to_role[role_or_id]
        raise KeyError(
            f"Unknown session role {role_or_id!r}; available roles: {self.roles}"
        )

    def __getitem__(self, role: str) -> "Trace":
        return self._traces[self._resolve_role(role)]

    def __contains__(self, role: str) -> bool:
        return role in self._traces or role in self._id_to_role

    def select(self, role: str) -> "Trace":
        """Switch the active process in this multi-process session."""
        resolved_role = self._resolve_role(role)
        proc = next(
            (p for p in self._processes if p.role == resolved_role), None
        )
        response = self._connection.send_request(
            "ct/py-select-session-role",
            {
                "sessionPath": self._path,
                "role": resolved_role,
                "processId": proc.process_id if proc else resolved_role,
            },
        )
        if not response.get("success"):
            raise TraceError(
                response.get("message", f"select({role!r}) failed")
            )
        self._active_role = resolved_role
        self._processes = [
            SessionProcess(
                role=p.role,
                process_id=p.process_id,
                trace_path=p.trace_path,
                language=p.language,
                command=p.command,
                total_events=p.total_events,
                is_active=(p.role == resolved_role),
            )
            for p in self._processes
        ]
        return self._traces[resolved_role]

    def _jump_to_target(self, target: SequenceJumpTarget) -> Location:
        role_key = target.role or target.process_id
        if role_key and role_key in self:
            tr = self.select(role_key)
        else:
            tr = self.active
        if target.tick > 0:
            return tr.goto_ticks(target.tick)
        if target.step_id > 0:
            return tr._navigate("goto_step", stepId=target.step_id)
        return tr.goto_ticks(target.tick)

    # --- Sequence Diagram & Correlations ---

    def _parse_jump_target(
        self, raw: dict, participants_by_id: dict[str, str]
    ) -> SequenceJumpTarget:
        pid = str(raw.get("processId", raw.get("process_id", "")))
        role = str(
            raw.get("role")
            or participants_by_id.get(pid)
            or self._id_to_role.get(pid, "")
        )
        ts = raw.get("timestampNs", raw.get("timestamp_ns"))
        target = SequenceJumpTarget(
            process_id=pid,
            tick=int(raw.get("tick", raw.get("ticks", 0)) or 0),
            step_id=int(raw.get("stepId", raw.get("step_id", 0)) or 0),
            timestamp_ns=int(ts) if ts is not None else None,
            source_path=str(raw.get("sourcePath", raw.get("source_path", ""))),
            source_line=int(raw.get("sourceLine", raw.get("source_line", 0)) or 0),
            role=role,
        )
        return SequenceJumpTarget(
            process_id=target.process_id,
            tick=target.tick,
            step_id=target.step_id,
            timestamp_ns=target.timestamp_ns,
            source_path=target.source_path,
            source_line=target.source_line,
            role=target.role,
            _goto_fn=lambda t=target: self._jump_to_target(t),
        )

    def _parse_communication(
        self, raw: dict, participants_by_id: dict[str, str]
    ) -> Communication:
        sender = self._parse_jump_target(
            raw.get("sourceJump", raw.get("source_jump", {})) or {},
            participants_by_id,
        )
        receivers = [
            self._parse_jump_target(r, participants_by_id)
            for r in (raw.get("targetJumps", raw.get("target_jumps", [])) or [])
        ]
        lat = raw.get("latencyUs", raw.get("latency_us"))
        comm_index = int(raw.get("index", 0) or 0)
        boundary = str(raw.get("topic", raw.get("boundary", "")))
        key = str(raw.get("key", ""))
        delivery = str(
            raw.get("deliveryState", raw.get("delivery_state", "delivered"))
        )

        def _jump_recv(role: Optional[str]) -> Location:
            if not receivers:
                raise NavigationError(
                    f"Communication #{comm_index} [{boundary} key={key}] "
                    f"has no recorded receiver (delivery_state={delivery}); "
                    f"call .jump_to_sender() to inspect the send site."
                )
            if role is None:
                return receivers[0].goto()
            for r in receivers:
                if r.role == role or r.process_id == role:
                    return r.goto()
            avail = [r.role or r.process_id for r in receivers]
            raise NavigationError(
                f"Receiver role {role!r} not found on communication #{comm_index}; "
                f"available receivers: {avail}"
            )

        return Communication(
            index=comm_index,
            kind=str(raw.get("kind", "matched")),
            delivery_state=delivery,
            boundary=boundary,
            key=key,
            label=str(raw.get("label", "")),
            sender=sender,
            receivers=receivers,
            detail=raw.get("detail"),
            latency_us=int(lat) if lat is not None else None,
            is_future=bool(raw.get("isFuture", raw.get("is_future", False))),
            from_participant=int(
                raw.get("fromParticipant", raw.get("from_participant", 0)) or 0
            ),
            to_participants=[
                int(x)
                for x in (
                    raw.get("toParticipants", raw.get("to_participants", []))
                    or []
                )
            ],
            _jump_sender_fn=sender.goto,
            _jump_receiver_fn=_jump_recv,
        )

    def sequence_diagram(
        self,
        *,
        start: int = 0,
        count: int = DEFAULT_PAGE_COUNT,
        topics: Optional[list[str]] = None,
        participants: Optional[list[str]] = None,
        delivery: Optional[list[str]] = None,
        search: Optional[str] = None,
        anchor_current: bool = False,
    ) -> SequenceWindow:
        """Load a strictly bounded window of the multi-process sequence diagram.

        Backed by ``ct/sequence-diagram-load`` (default 60 edges, hard cap 200).
        """
        start, count = _validate_paging(start, count)
        if delivery is not None:
            for d in delivery:
                if d not in VALID_DELIVERY_STATES:
                    raise ValueError(
                        f"Invalid delivery state {d!r}; expected one of "
                        f"{VALID_DELIVERY_STATES}"
                    )

        args: dict[str, Any] = {
            "sessionPath": self._path,
            "startIndex": start,
            "count": count,
            "anchorToCurrentStep": bool(anchor_current),
        }
        if topics:
            args["topicFilter"] = list(topics)
        if participants:
            args["participantFilter"] = list(participants)
        if delivery:
            args["deliveryStateFilter"] = list(delivery)
        if search is not None:
            args["search"] = str(search)
        if anchor_current and self._active_role in self._traces:
            proc = next(
                (p for p in self._processes if p.role == self._active_role),
                None,
            )
            args["activeProcessId"] = (
                proc.process_id if proc else self._active_role
            )
            args["activeTick"] = self._traces[self._active_role].ticks

        response = self._connection.send_request(
            "ct/sequence-diagram-load", args
        )
        if not response.get("success"):
            raise TraceError(
                response.get("message", "sequence_diagram() failed")
            )

        body = response.get("body") or {}
        part_list: list[SequenceParticipant] = []
        participants_by_id: dict[str, str] = {}
        for p in body.get("participants") or []:
            sp = SequenceParticipant(
                index=int(p.get("index", 0) or 0),
                process_id=str(p.get("processId", p.get("process_id", ""))),
                label=str(p.get("label", "")),
                language=str(p.get("language", "")),
                role=str(p.get("role", "")),
                edge_count=int(p.get("edgeCount", p.get("edge_count", 0)) or 0),
            )
            part_list.append(sp)
            if sp.process_id and sp.role:
                participants_by_id[sp.process_id] = sp.role

        topic_list = [
            SequenceTopicCount(
                topic=str(t.get("topic", "")),
                count=int(t.get("count", 0) or 0),
            )
            for t in (body.get("topics") or [])
        ]

        edges = [
            self._parse_communication(e, participants_by_id)
            for e in (body.get("edges") or [])
        ]

        start_idx = int(body.get("startIndex", body.get("start_index", start)) or 0)
        total_count = int(
            body.get("totalCount", body.get("total_count", start_idx + len(edges)))
            or 0
        )
        has_before = bool(
            body.get("hasMoreBefore", body.get("has_more_before", start_idx > 0))
        )
        has_after = bool(
            body.get(
                "hasMoreAfter",
                body.get("has_more_after", (start_idx + len(edges)) < total_count),
            )
        )
        playhead_raw = body.get(
            "currentPlayheadIndex", body.get("current_playhead_index")
        )
        playhead = int(playhead_raw) if playhead_raw is not None else None
        is_live = bool(body.get("isLive", body.get("is_live", False)))

        return SequenceWindow(
            participants=part_list,
            topics=topic_list,
            edges=edges,
            start=start_idx,
            count=count,
            total=total_count,
            has_more_before=has_before,
            has_more_after=has_after,
            current_playhead_index=playhead,
            is_live=is_live,
            fetch_window=lambda next_s, next_c: self.sequence_diagram(
                start=next_s,
                count=next_c,
                topics=topics,
                participants=participants,
                delivery=delivery,
                search=search,
                anchor_current=False,
            ),
        )

    def correlations(
        self,
        *,
        boundary: Optional[str] = None,
        key: Optional[str] = None,
        role: Optional[str] = None,
        delivery: Optional[str] = None,
        start: int = 0,
        count: int = DEFAULT_PAGE_COUNT,
    ) -> Page[Communication]:
        """Query correlated communications across the session with lazy paging."""
        start, count = _validate_paging(start, count)
        if delivery is not None and delivery not in VALID_DELIVERY_STATES:
            raise ValueError(
                f"Invalid delivery state {delivery!r}; expected one of "
                f"{VALID_DELIVERY_STATES}"
            )
        win = self.sequence_diagram(
            start=start,
            count=count,
            topics=[boundary] if boundary is not None else None,
            participants=[role] if role is not None else None,
            delivery=[delivery] if delivery is not None else None,
            search=key,
        )
        return Page(
            win.edges,
            start=win.start,
            count=count,
            total=win.total,
            has_more=win.has_more_after,
            fetch_next=lambda next_s, next_c: self.correlations(
                boundary=boundary,
                key=key,
                role=role,
                delivery=delivery,
                start=next_s,
                count=next_c,
            ),
        )

    def undelivered(
        self,
        *,
        boundary: Optional[str] = None,
        key: Optional[str] = None,
        role: Optional[str] = None,
        start: int = 0,
        count: int = DEFAULT_PAGE_COUNT,
    ) -> Page[Communication]:
        """Return a lazily paged list of undelivered communications."""
        return self.correlations(
            boundary=boundary,
            key=key,
            role=role,
            delivery="undelivered",
            start=start,
            count=count,
        )

    def sequence_jump_match(
        self,
        counter_id: str,
        *,
        direction: str = "next",
        action: str = "counter",
        edge_index: Optional[int] = None,
        receiver_pos: int = 0,
    ) -> dict[str, Any]:
        """Step an anomaly counter or jump target through ``SequenceDiagramVM``.

        Routes via ``vm/sequence-jump-match`` on :class:`VmHostConnection` (or
        ``ct/sequence-diagram-jump-match`` on :class:`DaemonConnection`).
        """
        args: dict[str, Any] = {
            "sessionPath": self._path,
            "sessionId": self._session_id,
            "counterId": counter_id,
            "direction": direction,
            "action": action,
            "receiverPos": int(receiver_pos),
        }
        if edge_index is not None:
            args["edgeIndex"] = int(edge_index)
        if isinstance(self._connection, VmHostConnection):
            return self._connection.call("vm/sequence-jump-match", args)
        response = self._connection.send_request(
            "ct/sequence-diagram-jump-match", args
        )
        if not response.get("success"):
            raise TraceError(
                response.get("message", "sequence_jump_match() failed")
            )
        return response.get("body") or {}

    def toggle_sync_scroll(self, *, enabled: Optional[bool] = None) -> bool:
        """Toggle or explicitly set bidirectional Sequence Diagram <-> Event Log synced scrolling."""
        args: dict[str, Any] = {"sessionId": self._session_id}
        if enabled is not None:
            args["enabled"] = bool(enabled)
        if isinstance(self._connection, VmHostConnection):
            res = self._connection.call("vm/toggle-sync-scroll", args)
            return bool(res.get("syncScrollEnabled", False))
        response = self._connection.send_request("vm/toggle-sync-scroll", args)
        if not response.get("success"):
            raise TraceError(
                response.get("message", "toggle_sync_scroll() failed")
            )
        body = response.get("body") or {}
        return bool(body.get("syncScrollEnabled", False))

    def search_event_log(
        self,
        query: str,
        *,
        start: int = 0,
        count: int = DEFAULT_PAGE_COUNT,
        emit_anchor_row: Optional[int] = None,
    ) -> Page[ChronologyEvent]:
        """Run Event Log live search through the shared ``EventLogVM``."""
        start, count = _validate_paging(start, count)
        args: dict[str, Any] = {
            "sessionId": self._session_id,
            "query": str(query),
            "start": start,
            "count": count,
        }
        if emit_anchor_row is not None:
            args["emitAnchorRow"] = int(emit_anchor_row)
        if isinstance(self._connection, VmHostConnection):
            body = self._connection.call("vm/search-event-log", args)
        else:
            response = self._connection.send_request(
                "ct/event-load",
                {
                    "sessionPath": self._path,
                    "search": str(query),
                    "start": start,
                    "count": count,
                },
            )
            if not response.get("success"):
                raise TraceError(
                    response.get("message", "search_event_log() failed")
                )
            body = response.get("body") or {}

        raw_items = body.get("items") or body.get("events") or []
        events: list[ChronologyEvent] = []
        for idx, raw in enumerate(raw_items):
            if not isinstance(raw, dict):
                continue
            ticks_val = int(raw.get("ticks", raw.get("directLocationRRTicks", 0)) or 0)
            ev_id_raw = raw.get("id", raw.get("eventId", start + idx))
            try:
                ev_id = int(ev_id_raw)
            except (TypeError, ValueError):
                ev_id = start + idx
            loc = _parse_location(raw)
            events.append(
                ChronologyEvent(
                    id=ev_id,
                    kind=str(raw.get("kind", "TraceLog")),
                    importance=str(raw.get("importance", "high_level")),
                    category=str(raw.get("category", raw.get("kind", ""))),
                    schema_id=raw.get("schemaId"),
                    process_name=str(raw.get("processName", self._active_role)),
                    message=str(raw.get("message", raw.get("value", ""))),
                    ticks=ticks_val,
                    step_id=int(raw.get("stepId", ticks_val) or 0),
                    location=loc,
                )
            )
        total = int(body.get("total", start + len(events)) or 0)
        has_more = bool(body.get("hasMore", (start + len(events)) < total))
        return Page(
            events,
            start=start,
            count=count,
            total=total,
            has_more=has_more,
            fetch_next=lambda next_s, next_c: self.search_event_log(
                query,
                start=next_s,
                count=next_c,
                emit_anchor_row=emit_anchor_row,
            ),
        )

    # --- Patch-anchored markers ---

    def apply_marker_patch(
        self,
        unified_diff_str: str,
        *,
        strict: bool = False,
    ) -> PatchApplyResult:
        """Apply a unified-diff marker/tracepoint overlay purely in-memory.

        Never mutates files on disk or ``meta_dat/sources/``.  When
        ``strict=True`` and any hunk drifts (``ambiguous`` or ``unmatched``),
        raises :class:`AnchorDriftError` with candidate lines and an actionable
        hint.
        """
        if not isinstance(unified_diff_str, str) or not unified_diff_str.strip():
            raise ValueError("unified_diff_str must be a non-empty unified diff string")

        response = self._connection.send_request(
            "ct/py-apply-marker-patch",
            {
                "sessionPath": self._path,
                "patch": unified_diff_str,
                "strict": bool(strict),
            },
        )
        if not response.get("success"):
            _raise_if_anchor_drift(
                response, default_message="apply_marker_patch() failed due to anchor drift"
            )
            raise TraceError(
                response.get("message", "apply_marker_patch() failed")
            )

        body = response.get("body") or {}
        diagnostics = [
            _parse_anchor_diagnostic(d)
            for d in (body.get("diagnostics") or [])
            if isinstance(d, dict)
        ]
        result = PatchApplyResult(
            applied_count=int(
                body.get("appliedCount", body.get("applied_count", 0)) or 0
            ),
            shifted_count=int(
                body.get("shiftedCount", body.get("shifted_count", 0)) or 0
            ),
            fuzzy_count=int(
                body.get("fuzzyCount", body.get("fuzzy_count", 0)) or 0
            ),
            drifted_count=int(
                body.get(
                    "driftedCount",
                    body.get(
                        "drifted_count",
                        sum(1 for d in diagnostics if not d.ok),
                    ),
                )
                or 0
            ),
            markers_registered=int(
                body.get("markersRegistered", body.get("markers_registered", 0))
                or 0
            ),
            tracepoints_registered=int(
                body.get(
                    "tracepointsRegistered",
                    body.get("tracepoints_registered", 0),
                )
                or 0
            ),
            diagnostics=diagnostics,
        )

        if strict and result.drifted_count > 0:
            first_drift = next((d for d in diagnostics if not d.ok), None)
            raise AnchorDriftError(
                f"Marker patch had {result.drifted_count} drifted hunk(s)",
                path=first_drift.path if first_drift else "",
                status=first_drift.status if first_drift else "unmatched",
                candidates=first_drift.candidates if first_drift else [],
                reason=first_drift.reason if first_drift else "",
                hint=first_drift.hint if first_drift else "",
                diagnostics=diagnostics,
            )
        return result

    def add_correlation_marker(
        self,
        path: str,
        direction: str,
        boundary: str,
        key: str,
        *,
        show: Optional[str] = None,
        desc: Optional[str] = None,
        format: Optional[str] = None,
        anchor: Optional[str] = None,
        before: Optional[list[str]] = None,
        after: Optional[list[str]] = None,
        function: Optional[str] = None,
        line: Optional[int] = None,
        role: Optional[str] = None,
    ) -> AnchorDiagnostic:
        """Register one in-memory correlation marker using context or line anchoring."""
        norm_dir = str(direction).strip().lower()
        if norm_dir not in ("send", "recv"):
            raise ValueError(
                f"direction must be 'send' or 'recv', got {direction!r}"
            )
        if (
            anchor is None
            and not before
            and not after
            and function is None
            and line is None
        ):
            raise ValueError(
                "add_correlation_marker() requires at least one locator: "
                "anchor=, before=, after=, function=, or line="
            )

        args: dict[str, Any] = {
            "sessionPath": self._path,
            "path": path,
            "direction": norm_dir,
            "boundaryId": boundary,
            "key": key,
        }
        if show is not None:
            args["show"] = show
        if desc is not None:
            args["desc"] = desc
        if format is not None:
            args["format"] = format
        if role is not None:
            args["role"] = self._resolve_role(role)
        anchor_ctx: dict[str, Any] = {}
        if anchor is not None:
            anchor_ctx["anchor"] = anchor
        if before is not None:
            anchor_ctx["before"] = list(before)
        if after is not None:
            anchor_ctx["after"] = list(after)
        if function is not None:
            anchor_ctx["functionHint"] = function
        if line is not None:
            anchor_ctx["lineHint"] = int(line)
            args["line"] = int(line)
        if anchor_ctx:
            args["anchorContext"] = anchor_ctx

        response = self._connection.send_request(
            "ct/py-add-correlation-marker", args
        )
        if not response.get("success"):
            _raise_if_anchor_drift(
                response,
                default_path=path,
                default_message=f"add_correlation_marker({path!r}) drifted",
            )
            raise TraceError(
                response.get("message", "add_correlation_marker() failed")
            )

        body = response.get("body") or {}
        diag_raw = body.get("diagnostic") or body
        diag = _parse_anchor_diagnostic({**diag_raw, "path": diag_raw.get("path") or path})
        if not diag.ok:
            raise AnchorDriftError(
                diag.reason or f"Correlation marker in {path!r} drifted",
                path=diag.path,
                status=diag.status,
                candidates=diag.candidates,
                reason=diag.reason,
                hint=diag.hint,
                diagnostics=[diag],
            )
        return diag

    # --- Live collaborative UI handoff ---

    def present_in_ui(
        self,
        *,
        room_url: Optional[str] = None,
        note: Optional[str] = None,
        role: Optional[str] = None,
        ticks: Optional[int] = None,
        open_panels: Optional[list[str]] = None,
    ) -> HandoffReceipt:
        """Synchronize the live collaborative UI to the agent's current position."""
        target_role = self._resolve_role(role) if role is not None else self._active_role
        tr = self._traces[target_role] if target_role in self._traces else self.active
        target_ticks = int(ticks) if ticks is not None else tr.ticks

        args: dict[str, Any] = {
            "sessionPath": self._path,
            "sessionId": self._session_id,
            "role": target_role,
            "ticks": target_ticks,
            "location": {
                "path": tr.location.path,
                "line": tr.location.line,
                "column": tr.location.column,
            },
        }
        if room_url is not None:
            args["roomUrl"] = room_url
        if note is not None:
            args["note"] = note
        if open_panels is not None:
            args["openPanels"] = list(open_panels)

        response = self._connection.send_request("ct/py-present-in-ui", args)
        if not response.get("success"):
            _raise_if_refusal(response, default_message="present_in_ui() refused")
            raise TraceError(
                response.get("message", "present_in_ui() failed")
            )

        body = response.get("body") or {}
        loc = _parse_location(body.get("location")) or tr.location
        resolved_room = str(
            body.get("roomUrl", body.get("room_url", room_url or ""))
        )
        return HandoffReceipt(
            room_url=resolved_room,
            session_id=str(
                body.get("sessionId", body.get("session_id", self._session_id))
            ),
            role=str(body.get("role", target_role)),
            ticks=int(body.get("ticks", target_ticks) or 0),
            location=loc,
            note=str(body.get("note", note or "")),
            connected_clients=int(
                body.get("connectedClients", body.get("connected_clients", 0))
                or 0
            ),
            deep_link=str(body.get("deepLink", body.get("deep_link", resolved_room))),
        )

    # --- Lifecycle & summaries ---

    def summary(self) -> str:
        proc_summaries = ", ".join(p.summary() for p in self._processes)
        return (
            f"Session({self._session_id}: {len(self._processes)} process(es), "
            f"active={self._active_role}) [{proc_summaries}]"
        )

    def __str__(self) -> str:
        return self.summary()

    def close(self) -> None:
        """Release resources associated with this session."""
        try:
            self._connection.send_request(
                "ct/py-close-session", {"sessionPath": self._path}
            )
        except Exception:
            pass
        self._connection.close()

    def __enter__(self) -> "Session":
        return self

    def __exit__(self, *args: object) -> None:
        self.close()


__all__ = [
    "DEFAULT_PAGE_COUNT",
    "MAX_PAGE_COUNT",
    "MIN_TABLE_BUDGET_TOKENS",
    "MAX_TABLE_BUDGET_TOKENS",
    "VALID_DELIVERY_STATES",
    "VALID_CHRONOLOGY_PRESETS",
    "Page",
    "Session",
    "SessionProcess",
    "SequenceJumpTarget",
    "SequenceParticipant",
    "SequenceTopicCount",
    "Communication",
    "SequenceWindow",
    "AnchorDiagnostic",
    "PatchApplyResult",
    "ChronologyEvent",
    "ValueChange",
    "MacroExpansion",
    "GeneratedCodeView",
    "BranchRecord",
    "BranchCoverage",
    "HandoffReceipt",
    "open_session",
]
