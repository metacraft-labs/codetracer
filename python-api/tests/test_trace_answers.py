"""How :class:`codetracer.trace.Trace` reads the daemon's answers.

The daemon forwards the backend's wire shapes, and ``Trace`` turns them into
the package's value types. The shapes are stated in the parsers' docstrings
in ``codetracer/trace.py``: a call row carries ``name`` (a call search's raw
row ``rawName``), ``location`` with ``rrTicks``, ``args`` (``name``,
``text``, ``value``), ``returnValue``, ``childrenCount`` and ``depth``; an
event row carries the ``EventLogKind`` ordinal in ``kind``, ``content``,
``directLocationRRTicks``, ``highLevelPath``/``highLevelLine`` and a JSON
``metadata`` string, while the older ``type``/``ticks``/``location`` shape
is still read; structured values are rendered as the backend's
``Value::text_repr`` renders them (strings quoted, sequences in brackets,
structs in parentheses).

WHY A FAKE CONNECTION: the property under test is what a method makes of a
given answer, which needs neither a daemon nor a recording; the daemon's
production of these answers is covered by the backend-manager's tests. The
fake answers every request successfully with the body given for its
command, as the daemon's ``success: true`` responses do.
"""

from __future__ import annotations

import json

import pytest

from codetracer.trace import Trace
from codetracer.types import Frame, Location, Variable


class AnsweringConnection:
    """Answers each command with the body configured for it."""

    def __init__(self, bodies: dict[str, dict]) -> None:
        self.bodies = bodies

    def send_request(self, command: str, arguments: dict) -> dict:
        return {"type": "response", "command": command, "success": True,
                "body": self.bodies.get(command, {})}


def trace_answering(command: str, body: dict) -> Trace:
    return Trace("/rec", AnsweringConnection({command: body}))  # type: ignore[arg-type]


def calls_answering(*rows: dict):
    return trace_answering("ct/py-calltrace", {"calls": list(rows)}).calltrace()


def events_answering(*rows: dict):
    return trace_answering("ct/py-events", {"events": list(rows)}).events()


def rendered(value) -> str:
    """The text a call argument carrying ``value`` (and no ``text``) shows."""
    (call,) = calls_answering({"name": "f", "args": [{"name": "a", "value": value}]})
    return call.arguments[0].value


def ints(*values: int) -> list[dict]:
    return [{"kind": 7, "i": v} for v in values]


# ---------------------------------------------------------------------------
# Structured values (Value::text_repr)
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "value, text",
    [
        (None, ""),
        (5, "5"),
        ({"kind": "Bool", "b": True}, "true"),
        ({"kind": 12, "b": True}, "true"),
        ({"kind": 12, "b": False}, "false"),
        ({"kind": "Struct", "elements": ints(1, 2)}, "(1, 2)"),
        ({"kind": 6, "elements": ints(3)}, "(3)"),
        ({"kind": "Seq", "elements": ints(1, 2)}, "[1, 2]"),
        ({"kind": "Seq", "elements": []}, "[]"),
        ({"kind": "Array", "elements": None}, "[]"),
        ({"kind": 0}, "[]"),
        ({"kind": 4}, "[]"),
        ({"kind": "String", "text": "hi"}, '"hi"'),
        # A string is quoted even when it is empty; any value with text is.
        ({"kind": "String", "text": ""}, '""'),
        ({"kind": 9, "text": ""}, '""'),
        ({"text": "untyped"}, '"untyped"'),
        ({"kind": 10, "cText": "c string"}, '"c string"'),
        ({"kind": 11, "c": "x"}, "'x'"),
        ({"kind": 7, "i": 42}, "42"),
        ({"kind": 8, "f": 1.5}, "1.5"),
        ({"kind": 16, "r": "<function f>"}, "<function f>"),
        # An empty scalar field is skipped for the next one.
        ({"kind": 16, "i": "", "r": "raw"}, "raw"),
        ({"kind": "Error", "msg": "boom"}, "<error: boom>"),
        ({"kind": "Ref", "refValue": {"kind": 7, "i": 9}}, "9"),
        ({"kind": "Variant", "activeVariant": "Some", "activeVariantValue": {"kind": 7, "i": 3}},
         "Some(3)"),
        ({"kind": "Variant", "activeVariant": "Nothing"}, "Nothing"),
        ({"kind": "None"}, "nil"),
        ({"kind": "none"}, "nil"),
        ({"kind": "Mystery"}, ""),
    ],
)
def test_a_structured_value_is_rendered_as_the_backend_renders_it(value, text):
    assert rendered(value) == text


def test_strings_inside_sequences_and_structs_are_quoted():
    seq = {"kind": "Seq", "elements": [{"kind": "String", "text": "a"}, {"kind": 11, "c": "b"}]}
    assert rendered(seq) == "[\"a\", 'b']"
    nested = {"kind": "Struct", "elements": [seq, {"kind": 12, "b": True}]}
    assert rendered(nested) == "([\"a\", 'b'], true)"


@pytest.mark.parametrize("kind, opening, closing", [("Seq", "[", "]"), ("Struct", "(", ")")])
def test_at_most_eight_elements_are_shown_and_more_are_marked(kind, opening, closing):
    eight = rendered({"kind": kind, "elements": ints(*range(1, 9))})
    assert eight == opening + "1, 2, 3, 4, 5, 6, 7, 8" + closing
    nine = rendered({"kind": kind, "elements": ints(*range(1, 10))})
    assert nine == opening + "1, 2, 3, 4, 5, 6, 7, 8, …" + closing


# ---------------------------------------------------------------------------
# Calls
# ---------------------------------------------------------------------------


def test_a_call_row_is_read_field_by_field():
    (call,) = calls_answering({
        "name": "parse_row",
        "location": {"path": "/w/app.py", "line": 9, "column": 5, "rrTicks": 1180},
        "args": [{"name": "row", "text": "'k1,1'", "value": {"kind": 9, "text": "ignored"}},
                 {"name": "strict", "value": {"kind": 12, "b": False}},
                 {"value": {"kind": 7, "i": 1}}],
        "returnValue": {"kind": "Tuple",
                        "elements": [{"kind": 9, "text": "k1"}, {"kind": 7, "i": 1}]},
        "id": 17,
        "childrenCount": 2,
        "depth": 3,
    })
    assert call.function_name == "parse_row"
    assert call.location == Location("/w/app.py", 9, 5)
    # The argument's display text wins over its structured value.
    assert call.arguments == [Variable("row", "'k1,1'"), Variable("strict", "false"),
                              Variable("", "1")]
    assert call.return_value == Variable("return", '["k1", 1]', type_name=None)
    assert (call.id, call.children_count, call.depth, call.ticks) == (17, 2, 3, 1180)


def test_a_call_row_without_optional_fields_reads_as_unknown():
    (call,) = calls_answering({"name": "main", "location": {"path": "/w/app.py"}})
    assert call.location == Location("/w/app.py", 0, 0)
    assert call.arguments == []
    assert call.return_value is None
    assert (call.id, call.children_count, call.depth, call.ticks) == (0, 0, 0, None)
    (call,) = calls_answering({"name": "main", "location": {"line": 3, "column": None},
                               "args": None})
    assert call.location == Location("", 3, 0) and call.arguments == []


def test_a_moment_that_is_not_an_integer_is_no_moment():
    (call,) = calls_answering({"name": "f", "location": {"rrTicks": "1180"}})
    assert call.ticks is None


@pytest.mark.parametrize(
    "return_value, kind_name",
    [
        ({"kind": 16, "r": "division by zero"}, "Raw"),
        ({"kind": 24, "msg": "division by zero"}, "Error"),
        ({"kind": "Raw", "r": "division by zero"}, "Raw"),
        ({"kind": "Error", "msg": "division by zero"}, "Error"),
        ({"kind": 9, "text": "fine"}, None),
        ({"kind": "String", "text": "fine"}, None),
    ],
)
def test_an_exception_unwinding_through_a_call_is_marked_by_its_return_kind(
        return_value, kind_name):
    # A recorder reports an exception unwinding through a call as a Raw (or
    # Error) return carrying its message; the kind is kept in type_name.
    (call,) = calls_answering({"name": "mean", "returnValue": return_value})
    assert call.return_value.type_name == kind_name


def test_a_return_value_with_nothing_to_show_is_no_return_value():
    (call,) = calls_answering({"name": "f", "returnValue": {"kind": "Mystery"}})
    assert call.return_value is None
    (call,) = calls_answering({"name": "f", "returnValue": "already text"})
    assert call.return_value == Variable("return", "already text")


# ---------------------------------------------------------------------------
# Events
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "kind, name",
    [(0, "stdout"), (11, "error"), (14, "stderr"), (23, "change_dir"),
     (24, "kind24"), (-1, "kind-1"), ("stderr", "stderr"), (None, "")],
)
def test_an_event_kind_ordinal_is_named(kind, name):
    (event,) = events_answering({"kind": kind, "content": "x"})
    assert event.kind == name


def test_an_event_row_is_read_field_by_field():
    (event,) = events_answering({
        "kind": 14,
        "content": "Traceback (most recent call last):\n",
        "directLocationRRTicks": 1180,
        "highLevelPath": "/w/app.py",
        "highLevelLine": 22,
        "metadata": '{"stream": "stderr", "thread": 1}',
        "eventIndex": 7,
    })
    assert event.kind == "stderr"
    assert event.content == event.message == "Traceback (most recent call last):\n"
    assert event.ticks == 1180
    assert event.location == Location("/w/app.py", 22)
    assert event.data == {"stream": "stderr", "thread": 1}
    assert event.id == 7


def test_the_older_event_shape_is_still_read():
    (event,) = events_answering({
        "type": "stdout",
        "content": "row 1 ok",
        "ticks": 55,
        "location": {"path": "/w/app.py", "line": 12, "column": 3},
        "metadata": {"stream": "stdout"},
        "id": 4,
    })
    assert event.kind == "stdout"
    assert event.ticks == 55
    assert event.location == Location("/w/app.py", 12, 3)
    assert event.data == {"stream": "stdout"}
    assert event.id == 4


def test_an_event_row_without_optional_fields_reads_as_unknown():
    (event,) = events_answering({"kind": 0})
    assert (event.content, event.ticks, event.id) == ("", 0, 0)
    assert event.location is None and event.data is None
    (event,) = events_answering({"kind": 0, "location": {"line": 4, "column": None},
                                 "eventIndex": None, "directLocationRRTicks": "55"})
    assert event.location == Location("", 4, 0)
    assert (event.id, event.ticks) == (0, 0)
    # A source line the row does not give is unknown (0), not the first line.
    for row in ({"kind": 0, "highLevelPath": "/w/app.py"},
                {"kind": 0, "highLevelPath": "/w/app.py", "highLevelLine": None}):
        (event,) = events_answering(row)
        assert event.location == Location("/w/app.py", 0)
    (event,) = events_answering({"kind": 0, "location": {"path": "/w/a.py"}})
    assert event.location == Location("/w/a.py", 0, 0)


@pytest.mark.parametrize("metadata", ["not json", "{broken", "[1, 2]", 42])
def test_metadata_that_is_not_a_json_object_is_dropped(metadata):
    (event,) = events_answering({"kind": 0, "metadata": metadata})
    assert event.data is None


def test_metadata_with_surrounding_whitespace_is_still_read():
    (event,) = events_answering({"kind": 0, "metadata": '  {"stream": "stdout"}\n'})
    assert event.data == {"stream": "stdout"}


# ---------------------------------------------------------------------------
# Locals and frames
# ---------------------------------------------------------------------------


def test_locals_are_read_with_their_types_and_children():
    variant = json.dumps({"activeVariant": "Some", "activeVariantValue": {"kind": 7, "i": 3}})
    variables = trace_answering("ct/py-locals", {"variables": [
        {"name": "point", "value": "Point", "type": "Point",
         "children": [{"name": "x", "value": "1", "type": "int"}]},
        {"name": "values", "value": {"kind": "Seq", "elements": ints(1, 2)}},
        {"name": "maybe", "value": variant},
        # Display text that happens to be JSON stays as it was shown.
        {"name": "flag", "value": "true"},
        {"name": "price", "value": "1.50"},
        {"name": "nothing", "value": "null"},
        {"name": "anonymous"},
    ]}).locals()
    assert variables == [
        Variable("point", "Point", "Point", [Variable("x", "1", "int")]),
        Variable("values", "[1, 2]"),
        Variable("maybe", "Some(3)"),
        Variable("flag", "true"),
        Variable("price", "1.50"),
        Variable("nothing", "null"),
        Variable("anonymous", ""),
    ]


def test_a_variant_string_that_is_not_json_is_kept_as_text():
    (var,) = trace_answering("ct/py-locals", {"variables": [
        {"name": "v", "value": '{"activeVariant": broken'}]}).locals()
    assert var.value == '{"activeVariant": broken'


def test_stack_frames_are_read_with_their_locations():
    frames = trace_answering("ct/py-stack-trace", {"frames": [
        {"name": "mean", "location": {"path": "/w/stats.py", "line": 14, "column": 9}},
        {"name": "<module>", "location": {}},
        {},
    ]}).stack_trace()
    assert frames == [
        Frame("mean", Location("/w/stats.py", 14, 9)),
        Frame("<module>", Location("", 0, 0)),
        Frame("", Location("", 0, 0)),
    ]
