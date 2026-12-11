"""The value types the Trace Query API hands to scripts (``codetracer.types``).

``codetracer/types.py`` promises three things about every type it exports:
attribute and dictionary-style access are interchangeable (with the short
aliases ``var['type']``, ``frame['function']`` and ``call['function']``),
instances are frozen dataclasses, and a field the recording did not supply
reads as its documented "unknown" value (``column`` 0, ``loop_id`` 0 for a
step outside any loop, ``depth`` 0 for a top-level call, and so on). These
tests pin those promises on values built directly, as a script or a test of
one does; the parsers that build them from the daemon's answers are tested
with the methods that call them.
"""

from __future__ import annotations

import dataclasses

import pytest

from codetracer.types import (
    Call,
    Event,
    Flow,
    FlowStep,
    Frame,
    Location,
    Loop,
    MemoryDiffResult,
    MemoryPageDiff,
    Process,
    Variable,
)


def test_a_location_prints_as_path_and_line_and_column_when_known():
    assert str(Location("src/app.py", 12, 5)) == "src/app.py:12:5"
    # Column 0 means unknown, and an unknown column is not printed.
    assert str(Location("src/app.py", 12)) == "src/app.py:12"
    assert str(Location("src/app.py", 12, 0)) == "src/app.py:12"


def test_dictionary_access_reads_the_fields():
    loc = Location("a.py", 3, 7)
    assert loc["path"] == "a.py"
    assert loc["line"] == 3
    assert loc.get("column") == 7


def test_the_short_aliases_name_the_long_fields():
    var = Variable("total", "6", type_name="int")
    frame = Frame("main", Location("a.py", 1))
    call = Call("parse_row", Location("a.py", 9))
    assert var["type"] == "int"
    assert frame["function"] == "main"
    assert call["function"] == "parse_row"
    assert call.get("function") == "parse_row"
    # The long names keep working beside the aliases.
    assert var["type_name"] == "int"
    assert "type" in var and "function" in frame and "function" in call


def test_an_unknown_key_raises_key_error_and_get_answers_the_default():
    loc = Location("a.py", 3)
    with pytest.raises(KeyError):
        loc["file"]
    assert loc.get("file") is None
    assert loc.get("file", "fallback") == "fallback"
    assert "file" not in loc
    assert "path" in loc


def test_keys_values_and_items_list_the_fields_in_declaration_order():
    loc = Location("a.py", 3, 7)
    assert loc.keys() == ["path", "line", "column"]
    assert loc.values() == ["a.py", 3, 7]
    assert loc.items() == [("path", "a.py"), ("line", 3), ("column", 7)]
    proc = Process(2, "worker", "python worker.py")
    assert dict(proc.items()) == {"id": 2, "name": "worker", "command": "python worker.py"}


ALL_TYPES = [
    Location("a.py", 1),
    Variable("x", "1"),
    Frame("main", Location("a.py", 1)),
    FlowStep(Location("a.py", 1)),
    Flow(),
    Loop(),
    Call("f", Location("a.py", 1)),
    Event("stdout", "hi"),
    Process(1, "main", "python a.py"),
    MemoryPageDiff(0, "0x1000", "0x1000", 4, "0xaa", "0xbb"),
    MemoryDiffResult(1, 2, 2, 10, 0, False, -1, []),
]


@pytest.mark.parametrize("value", ALL_TYPES, ids=lambda v: type(v).__name__)
def test_every_value_is_frozen(value):
    field = dataclasses.fields(value)[0].name
    with pytest.raises(dataclasses.FrozenInstanceError):
        setattr(value, field, getattr(value, field))


def test_a_location_is_hashable_and_compares_by_value():
    # Frozen dataclasses hash by value, so locations can key a dict or a set.
    assert {Location("a.py", 1), Location("a.py", 1), Location("a.py", 2)} == {
        Location("a.py", 1),
        Location("a.py", 2),
    }


def test_fields_a_recording_did_not_supply_read_as_unknown():
    assert Location("a.py", 3).column == 0

    step = FlowStep(Location("a.py", 3))
    # loop_id 0 means "not in a loop".
    assert (step.ticks, step.loop_id, step.iteration) == (0, 0, 0)
    assert (step.before_values, step.after_values, step.variables, step.step_index) == (
        {}, {}, [], None)

    loop = Loop()
    assert (loop.id, loop.start_line, loop.end_line, loop.iteration_count) == (0, 0, 0, 0)
    assert loop.location == Location("", 0)
    assert loop.body_steps == []

    call = Call("f", Location("a.py", 1))
    # depth 0 is a top-level call; no return value until the call returned.
    assert (call.id, call.children_count, call.depth) == (0, 0, 0)
    assert call.return_value is None and call.ticks is None and call.arguments == []

    event = Event("stdout", "hi")
    assert (event.id, event.ticks, event.content) == (0, 0, "")
    assert event.location is None and event.data is None

    var = Variable("x", "1")
    assert var.type_name is None and var.children == []
