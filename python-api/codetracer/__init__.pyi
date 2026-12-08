"""Type stubs for the codetracer package."""

from codetracer.connection import VmHostConnection as VmHostConnection
from codetracer.trace import Trace as Trace, open_trace as open_trace
from codetracer.session import (
    DEFAULT_PAGE_COUNT as DEFAULT_PAGE_COUNT,
    MAX_PAGE_COUNT as MAX_PAGE_COUNT,
    MIN_TABLE_BUDGET_TOKENS as MIN_TABLE_BUDGET_TOKENS,
    MAX_TABLE_BUDGET_TOKENS as MAX_TABLE_BUDGET_TOKENS,
    VALID_DELIVERY_STATES as VALID_DELIVERY_STATES,
    VALID_CHRONOLOGY_PRESETS as VALID_CHRONOLOGY_PRESETS,
    AnchorDiagnostic as AnchorDiagnostic,
    BranchCoverage as BranchCoverage,
    BranchRecord as BranchRecord,
    ChronologyEvent as ChronologyEvent,
    Communication as Communication,
    GeneratedCodeView as GeneratedCodeView,
    HandoffReceipt as HandoffReceipt,
    MacroExpansion as MacroExpansion,
    Page as Page,
    PatchApplyResult as PatchApplyResult,
    SequenceJumpTarget as SequenceJumpTarget,
    SequenceParticipant as SequenceParticipant,
    SequenceTopicCount as SequenceTopicCount,
    SequenceWindow as SequenceWindow,
    Session as Session,
    SessionProcess as SessionProcess,
    ValueChange as ValueChange,
    open_session as open_session,
)
from codetracer.types import (
    Call as Call,
    DictAccessMixin as DictAccessMixin,
    Event as Event,
    Flow as Flow,
    FlowStep as FlowStep,
    Frame as Frame,
    Location as Location,
    Loop as Loop,
    MemoryDiffResult as MemoryDiffResult,
    MemoryPageDiff as MemoryPageDiff,
    Process as Process,
    ValueTrace as ValueTrace,
    ValueTraceStep as ValueTraceStep,
    Variable as Variable,
)
from codetracer.exceptions import (
    AnchorDriftError as AnchorDriftError,
    ExpressionError as ExpressionError,
    NavigationError as NavigationError,
    RefusalError as RefusalError,
    TimeoutError as TimeoutError,
    TraceError as TraceError,
    TraceNotFoundError as TraceNotFoundError,
)
from codetracer.origin import (
    CorrelationTransition as CorrelationTransition,
    FrameTransition as FrameTransition,
    FrameTransitionKind as FrameTransitionKind,
    OperandSnapshot as OperandSnapshot,
    OriginChain as OriginChain,
    OriginHop as OriginHop,
    OriginKind as OriginKind,
    OriginMetrics as OriginMetrics,
    Terminator as Terminator,
    TerminatorKind as TerminatorKind,
)

__version__: str
__all__: list[str]
