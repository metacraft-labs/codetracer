"""Type stubs for codetracer.exceptions -- exception hierarchy."""

from typing import Any, Optional

class TraceError(Exception):
    """Base exception for all CodeTracer trace operations."""
    refusal: Optional[str]
    refusal_code: Optional[str]
    ...

class TraceNotFoundError(TraceError):
    """Raised when the requested trace does not exist or cannot be opened."""
    ...

class NavigationError(TraceError):
    """Raised when a navigation operation is invalid."""
    ...

class ExpressionError(TraceError):
    """Raised when an expression cannot be evaluated in the current context."""
    ...

class TimeoutError(TraceError):
    """Raised when a backend operation exceeds the configured timeout."""
    ...

class RefusalError(TraceError):
    """Raised when the backend refuses an operation with a structured code and hint."""
    raw_message: str
    code: str
    refusal: str
    refusal_code: Optional[str]
    hint: str

    def __init__(
        self,
        message: str,
        *,
        code: str = ...,
        refusal: str = ...,
        hint: str = ...,
    ) -> None: ...

class AnchorDriftError(TraceError):
    """Raised when a patch-anchored tracepoint or marker drifts (ambiguous/unmatched)."""
    raw_message: str
    path: str
    status: str
    candidates: list[int]
    reason: str
    hint: str
    diagnostics: list[Any]

    def __init__(
        self,
        message: str,
        *,
        path: str = ...,
        status: str = ...,
        candidates: Optional[list[int]] = ...,
        reason: str = ...,
        hint: str = ...,
        diagnostics: Optional[list[Any]] = ...,
    ) -> None: ...
