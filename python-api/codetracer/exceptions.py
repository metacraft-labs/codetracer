"""Exception hierarchy for the CodeTracer Trace Query API.

All CodeTracer-specific exceptions inherit from :class:`TraceError` so that
callers can catch a single base class when they do not care about the
specific failure mode.
"""

from __future__ import annotations

from typing import Any, Optional


class TraceError(Exception):
    """Base exception for all CodeTracer trace operations."""


class TraceNotFoundError(TraceError):
    """Raised when the requested trace does not exist or cannot be opened."""


class NavigationError(TraceError):
    """Raised when a navigation operation is invalid.

    Examples include stepping past the end of the trace, seeking to an
    invalid step index, or requesting a frame that does not exist.
    """


class ExpressionError(TraceError):
    """Raised when an expression cannot be evaluated in the current context.

    This may happen because the expression references variables that are
    not in scope, contains syntax errors, or the backend reports an
    evaluation failure.
    """


class TimeoutError(TraceError):
    """Raised when a backend operation exceeds the configured timeout.

    This is distinct from the built-in :class:`builtins.TimeoutError` to
    allow callers to distinguish CodeTracer timeouts from OS-level ones.
    """


class RefusalError(TraceError):
    """Raised when the backend refuses an operation for a closed-set semantic reason.

    Carries machine-readable ``code`` / ``refusal`` attributes plus an
    actionable ``hint`` so agent scripts can self-heal in one turn rather than
    parsing English error prose.
    """

    def __init__(
        self,
        message: str,
        *,
        code: str = "",
        refusal: str = "",
        hint: str = "",
    ) -> None:
        self.raw_message = message
        self.code = str(code or "")
        self.refusal = str(refusal or "")
        self.refusal_code: Optional[str] = self.code or None
        self.hint = str(hint or "")

        parts = [message]
        if self.code and self.code not in message:
            parts.append(f"[code={self.code}]")
        if self.hint:
            parts.append(f"Hint: {self.hint}")
        super().__init__(" ".join(parts))


class AnchorDriftError(TraceError):
    """Raised when a patch hunk or context-anchored tracepoint/marker drifts.

    Per the CodeTracer patch-anchor contract, resolution NEVER silently falls
    back to a stale raw line number.  Instead it raises this exception with
    the drift ``status`` (``"ambiguous"`` or ``"unmatched"``), candidate line
    numbers, and a concrete recovery ``hint``.
    """

    def __init__(
        self,
        message: str,
        *,
        path: str = "",
        status: str = "unmatched",
        candidates: Optional[list[int]] = None,
        reason: str = "",
        hint: str = "",
        diagnostics: Optional[list[Any]] = None,
    ) -> None:
        self.raw_message = message
        self.path = path
        self.status = status
        self.candidates: list[int] = list(candidates or [])
        self.reason = reason or message
        self.diagnostics: list[Any] = list(diagnostics or [])

        if hint:
            self.hint = hint
        elif self.status == "ambiguous" and self.candidates:
            self.hint = (
                f"Disambiguate {path or 'target file'} by passing before=/after= context "
                f"or line= matching one of candidate lines {self.candidates}."
            )
        else:
            self.hint = (
                f"Anchor drifted in {path or 'target file'}; inspect recorded lines via "
                f"trace.read_source({path!r}) and update anchor/before/after context."
            )

        parts = [message]
        if self.path:
            parts.append(f"(path={self.path}, status={self.status})")
        if self.candidates:
            parts.append(f"candidates={self.candidates}")
        if self.hint:
            parts.append(f"Hint: {self.hint}")
        super().__init__(" ".join(parts))
