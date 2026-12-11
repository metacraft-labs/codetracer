"""``codetracer.origin``: parsing a value-origin chain off the wire, and rendering it.

``tests/test_origin.py`` pins the canonical fixtures. These tests pin the rest
of the contract stated in ``codetracer/origin.py`` and in the public reference
(``docs/book/src/reference/origin-kinds.md``,
``docs/book/src/usage_guide/value-origin-tracking.md``):

* every wire field reaches its attribute, and a missing field falls back to
  the parser's default ("Missing fields fall back to sensible defaults");
* the three closed enums accept the PascalCase spelling the reference uses as
  well as the wire's camelCase, and map anything else to their fallback
  instead of failing the whole chain;
* an operand's ``ValueRecordWithType`` envelope is rendered to the same text
  the daemon's MCP tool shows (``python_bridge::extract_value_str``);
* the text layout (newest hop first, terminator last) and the markdown report
  line for line, including the parts the canonical fixtures do not reach:
  unknown locations, frame transitions out of a callee, hidden operands,
  continuation tokens and the "|" escaping of table cells;
* chains and their parts are immutable, and a chain iterates over its hops.
"""

from __future__ import annotations

import dataclasses

import pytest

from codetracer.origin import (
    FrameTransition,
    FrameTransitionKind,
    OperandSnapshot,
    OriginChain,
    OriginHop,
    OriginKind,
    OriginMetrics,
    Terminator,
    TerminatorKind,
)
from codetracer.types import Location

# A two-hop chain that reaches every renderer branch: a computational hop with
# operands (one of them an Int envelope, one already a string) and more
# operands than were sampled, then a hop that captured a callee's return, at
# a location whose path the backend did not know.
CHAIN_WIRE = {
    "queryVariable": "total",
    "queryStepId": 30,
    "hops": [
        {
            "kind": "computational",
            "targetExpr": "total",
            "sourceExpr": "a + b",
            "sourceVariable": None,
            "location": {"path": "/w/src/stats.py", "line": 14, "column": 9},
            "sourceText": "    total = a + b  # sum\n",
            "stepId": 30,
            "frameTransition": None,
            "operandSnapshots": [
                {"name": "a", "value": {"kind": 7, "i": 3}, "sourceStep": 21},
                {"name": "b", "value": "4", "sourceStep": 22},
            ],
            "truncatedOperands": True,
            "confidence": 0.85,
        },
        {
            "kind": "returnCapture",
            "targetExpr": "y",
            "sourceExpr": "x",
            "sourceVariable": "x",
            "location": {"line": 9},
            "sourceText": "",
            "stepId": 12,
            "frameTransition": {
                "kind": "returnCapture",
                "fromFunction": "helper",
                "toFunction": "main",
                "callKey": 4,
            },
            "confidence": 0.5,
        },
    ],
    "terminator": {
        "kind": "computational",
        "expression": "a + b",
        "function": "summarize",
        "sourceLine": "    total = a + b  # sum",
    },
    "truncated": True,
    "continuationToken": "tok-7",
    "confidence": 0.6,
    "metrics": {"stepsScanned": 120, "elapsedMs": 8, "classifierHits": 2},
}


@pytest.fixture
def chain() -> OriginChain:
    return OriginChain.from_wire(CHAIN_WIRE)


# ---------------------------------------------------------------------------
# Parsing: every field, and the defaults
# ---------------------------------------------------------------------------


def test_every_chain_field_is_parsed(chain):
    assert (chain.query_variable, chain.query_step_id) == ("total", 30)
    assert chain.truncated is True
    assert chain.continuation_token == "tok-7"
    assert chain.confidence == 0.6
    assert chain.metrics == OriginMetrics(steps_scanned=120, elapsed_ms=8, classifier_hits=2)
    assert chain.terminator == Terminator(
        kind=TerminatorKind.COMPUTATIONAL,
        terminator_expr="a + b",
        terminator_function="summarize",
        source_line="    total = a + b  # sum",
    )


def test_every_hop_field_is_parsed(chain):
    hop = chain.hops[0]
    assert hop.kind is OriginKind.COMPUTATIONAL
    assert (hop.target_expr, hop.source_expr, hop.source_variable) == ("total", "a + b", None)
    assert hop.location == Location("/w/src/stats.py", 14, 9)
    assert hop.source_text == "    total = a + b  # sum\n"
    assert hop.step_id == 30
    assert hop.frame_transition is None
    assert hop.operand_snapshots == (
        OperandSnapshot(name="a", value="3", source_step=21),
        OperandSnapshot(name="b", value="4", source_step=22),
    )
    assert hop.truncated_operands is True
    assert hop.confidence == 0.85

    back = chain.hops[1]
    assert back.kind is OriginKind.RETURN_CAPTURE
    assert back.source_variable == "x"
    assert back.frame_transition == FrameTransition(
        kind=FrameTransitionKind.RETURN_CAPTURE,
        from_function="helper",
        to_function="main",
        call_key=4,
    )
    assert back.truncated_operands is False


def test_missing_fields_fall_back_to_the_defaults():
    chain = OriginChain.from_wire({"hops": [{}]})
    assert (chain.query_variable, chain.query_step_id) == ("", 0)
    assert chain.truncated is False
    assert chain.continuation_token is None
    assert chain.confidence == 0.0
    assert chain.metrics == OriginMetrics(steps_scanned=0, elapsed_ms=0, classifier_hits=0)
    assert chain.terminator == Terminator(
        kind=TerminatorKind.UNKNOWN_SOURCE,
        terminator_expr="",
        terminator_function=None,
        source_line=None,
    )
    hop = chain.hops[0]
    assert hop == OriginHop(
        kind=OriginKind.UNKNOWN,
        target_expr="",
        source_expr="",
        source_variable=None,
        location=Location("", 0, 0),
        source_text="",
        step_id=0,
        frame_transition=None,
        operand_snapshots=(),
        truncated_operands=False,
        confidence=0.0,
    )


def test_a_null_column_reads_as_unknown_and_a_real_column_is_kept():
    def column_of(location: dict) -> int:
        return OriginChain.from_wire({"hops": [{"location": location}]}).hops[0].location.column

    assert column_of({"path": "a.py", "line": 3, "column": None}) == 0
    assert column_of({"path": "a.py", "line": 3, "column": 0}) == 0
    assert column_of({"path": "a.py", "line": 3}) == 0
    assert column_of({"path": "a.py", "line": 3, "column": 12}) == 12


def test_partial_metrics_and_operands_and_transitions_default_their_other_fields():
    metrics = OriginChain.from_wire({"metrics": {"elapsedMs": 5}}).metrics
    assert metrics == OriginMetrics(steps_scanned=0, elapsed_ms=5, classifier_hits=0)
    metrics = OriginChain.from_wire({"metrics": {"stepsScanned": 9, "classifierHits": 4}}).metrics
    assert metrics == OriginMetrics(steps_scanned=9, elapsed_ms=0, classifier_hits=4)

    assert OperandSnapshot.from_wire({"name": "n"}) == OperandSnapshot("n", "", 0)
    # A transition without a kind is a parameter pass (the wire's default).
    assert FrameTransition.from_wire({}) == FrameTransition(
        FrameTransitionKind.PARAMETER_PASS, "", "", 0)


def test_a_chain_built_directly_has_no_confidence():
    chain = OriginChain(
        query_variable="x",
        query_step_id=1,
        hops=(),
        terminator=Terminator(TerminatorKind.LITERAL, "1", None, None),
        truncated=False,
        continuation_token=None,
        metrics=OriginMetrics(),
    )
    assert chain.confidence == 0.0
    assert OriginMetrics() == OriginMetrics(0, 0, 0)


# ---------------------------------------------------------------------------
# The closed enums
# ---------------------------------------------------------------------------

ENUMS = [
    (OriginKind, OriginKind.UNKNOWN),
    (TerminatorKind, TerminatorKind.UNKNOWN_SOURCE),
    (FrameTransitionKind, FrameTransitionKind.PARAMETER_PASS),
]


@pytest.mark.parametrize("enum_type, fallback", ENUMS, ids=lambda e: getattr(e, "__name__", ""))
def test_the_reference_s_pascal_case_names_parse_to_their_variant(enum_type, fallback):
    # origin-kinds.md names the variants as Rust does (`TrivialCopy`,
    # `ParameterAtRecordStart`, ...); the wire spells them camelCase.
    for member in enum_type:
        pascal = member.value[0].upper() + member.value[1:]
        assert enum_type(pascal) is member
        assert enum_type(member.value) is member


@pytest.mark.parametrize("enum_type, fallback", ENUMS, ids=lambda e: getattr(e, "__name__", ""))
@pytest.mark.parametrize("value", ["somethingNew", "", 7, None])
def test_an_unrecognised_value_falls_back_instead_of_failing(enum_type, fallback, value):
    assert enum_type(value) is fallback


def test_the_parser_reads_kinds_in_any_initial_case():
    chain = OriginChain.from_wire({
        "hops": [{"kind": "FieldAccess", "frameTransition": {"kind": "ReturnCapture"}},
                 {"kind": "brandNewKind"}],
        "terminator": {"kind": "ReadFromExternal"},
    })
    assert chain.hops[0].kind is OriginKind.FIELD_ACCESS
    assert chain.hops[0].frame_transition.kind is FrameTransitionKind.RETURN_CAPTURE
    assert chain.hops[1].kind is OriginKind.UNKNOWN
    assert chain.terminator.kind is TerminatorKind.READ_FROM_EXTERNAL


# ---------------------------------------------------------------------------
# Operand values: the ValueRecordWithType envelope
# ---------------------------------------------------------------------------


def operand_text(value) -> str:
    return OperandSnapshot.from_wire({"name": "v", "value": value, "sourceStep": 1}).value


@pytest.mark.parametrize(
    "envelope, text",
    [
        ({"kind": 7, "i": 42}, "42"),  # Int
        ({"kind": 8, "f": 2.5}, "2.5"),  # Float
        ({"kind": 9, "text": "alice"}, "alice"),  # String
        ({"kind": 9, "text": ""}, ""),  # an empty String is empty, not a dump
        ({"kind": 10, "cText": "hi"}, "hi"),  # CString
        ({"kind": 11, "c": "x"}, "x"),  # Char
        ({"kind": 16, "r": "<function f>"}, "<function f>"),  # Raw
        ({"kind": 16, "r": ""}, ""),
        ({"kind": 12, "b": True}, "true"),  # Bool
        ({"kind": 12, "b": False}, "false"),
        ({"kind": 12}, "false"),
    ],
)
def test_typed_envelopes_render_their_payload(envelope, text):
    assert operand_text(envelope) == text


def test_an_unknown_envelope_falls_back_to_a_string_payload_then_to_sorted_json():
    assert operand_text({"kind": 99, "text": "hello"}) == "hello"
    assert operand_text({"kind": "Int", "i": "5"}) == "5"
    # A payload that is not a non-empty string is not shown raw: the whole
    # envelope is dumped, keys sorted, so the operand still reads the same
    # on every run.
    assert operand_text({"kind": 99, "i": 5}) == '{"i": 5, "kind": 99}'
    assert operand_text({"kind": 99, "zeta": [1], "alpha": None}) == (
        '{"alpha": null, "kind": 99, "zeta": [1]}')


def test_bare_operand_values_are_shown_as_they_are():
    assert operand_text(None) == ""
    assert operand_text("already text") == "already text"
    assert operand_text(17) == "17"
    assert operand_text([1, 2]) == "[1, 2]"


# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------


def test_the_text_layout_line_by_line(chain):
    assert chain.to_text().split("\n") == [
        "Origin chain for 'total' @ step=30",
        "  hops=2 terminator=computational truncated=yes",
        "",
        "  0. [*] stats.py:14",
        "     total = a + b  # sum",
        "       - a = 3",
        "       - b = 4",
        "       - (more operands hidden)",
        # A path the backend did not know is shown as <unknown>; a hop out of
        # a callee carries the return-capture glyph and both functions; a hop
        # without source text shows `target = source`.
        "  1. [<-] <unknown>:9  [<] helper -> main",
        "     y = x",
        "  (o) a + b",
        "      @ summarize",
    ]


def test_the_markdown_report_line_by_line(chain):
    assert chain.to_markdown().split("\n") == [
        "### Origin chain — `total` @ step `30`",
        "",
        "- **Terminator:** `computational` — `a + b`",
        "- **Terminator function:** `summarize`",
        "- **Hops:** 2",
        "- **Truncated:** yes",
        "- **Continuation token:** `tok-7`",
        "",
        "| # | Kind | Location | Source | Confidence |",
        "| - | ---- | -------- | ------ | ---------- |",
        "| 0 | `computational` | `stats.py:14` | `total = a + b  # sum` | 0.85 |",
        "| 1 | `returnCapture` | `<unknown>:9` | `y = x` | 0.50 |",
        "",
        "#### Operand snapshots",
        "",
        "Hop 0 — `total = a + b  # sum`:",
        "- `a` = `3` (step 21)",
        "- `b` = `4` (step 22)",
        "- *(more operands hidden)*",
    ]


def test_a_complete_chain_without_a_token_says_so_and_has_no_operand_section():
    chain = OriginChain.from_wire({
        "queryVariable": "flags",
        "queryStepId": 3,
        "hops": [
            # Operands are only rendered for computational hops; a
            # computational hop the backend sampled nothing for adds nothing.
            {"kind": "trivialCopy", "targetExpr": "flags", "sourceExpr": "mask",
             "location": {"path": "m.py", "line": 2}, "sourceText": "flags = a | b",
             "operandSnapshots": [{"name": "a", "value": "1", "sourceStep": 1}],
             "truncatedOperands": True, "confidence": 1},
            {"kind": "computational", "targetExpr": "mask", "sourceExpr": "a | b",
             "location": {"path": "m.py", "line": 1}, "sourceText": "mask = a | b"},
        ],
        "terminator": {"kind": "literal"},
    })
    text = chain.to_text().split("\n")
    assert text == [
        "Origin chain for 'flags' @ step=3",
        "  hops=2 terminator=literal truncated=no",
        "",
        "  0. [=] m.py:2",
        "     flags = a | b",
        "  1. [*] m.py:1",
        "     mask = a | b",
        # No terminator expression: the terminator's kind names the row, and
        # there is no function row.
        "  [lit] literal",
    ]
    md = chain.to_markdown().split("\n")
    assert md == [
        "### Origin chain — `flags` @ step `3`",
        "",
        "- **Terminator:** `literal` — ``",
        "- **Hops:** 2",
        "- **Truncated:** no",
        "",
        "| # | Kind | Location | Source | Confidence |",
        "| - | ---- | -------- | ------ | ---------- |",
        # "|" inside a cell is escaped so the table keeps its columns.
        "| 0 | `trivialCopy` | `m.py:2` | `flags = a \\| b` | 1.00 |",
        "| 1 | `computational` | `m.py:1` | `mask = a \\| b` | 0.00 |",
    ]


def test_an_empty_chain_renders_its_terminator_only():
    chain = OriginChain.from_wire({"queryVariable": "n", "terminator": {"kind": "unknownVariable"}})
    assert chain.to_text().split("\n") == [
        "Origin chain for 'n' @ step=0",
        "  hops=0 terminator=unknownVariable truncated=no",
        "",
        "  [?var] unknownVariable",
    ]
    assert "| # | Kind |" not in chain.to_markdown()


# ---------------------------------------------------------------------------
# The chain as a value
# ---------------------------------------------------------------------------


def test_a_chain_iterates_indexes_and_measures_its_hops(chain):
    assert list(chain) == list(chain.hops)
    assert len(chain) == chain.hop_count == 2
    assert chain[0] is chain.hops[0]
    assert chain[-1].kind is OriginKind.RETURN_CAPTURE


@pytest.mark.parametrize(
    "part",
    ["chain", "hop", "terminator", "metrics", "operand", "transition"],
)
def test_a_parsed_chain_is_immutable(chain, part):
    value = {
        "chain": chain,
        "hop": chain.hops[0],
        "terminator": chain.terminator,
        "metrics": chain.metrics,
        "operand": chain.hops[0].operand_snapshots[0],
        "transition": chain.hops[1].frame_transition,
    }[part]
    name = dataclasses.fields(value)[0].name
    with pytest.raises(dataclasses.FrozenInstanceError):
        setattr(value, name, getattr(value, name))
