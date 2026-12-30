#!/usr/bin/env python3
"""Loops whose passes contain a statement over several lines.

Driven by `tests/flow_loop_pass_split_test.rs`. The test finds each case by
the line of its `def`, its loop header and its breakpoint line, which it reads
from the `# case:` markers below, so lines may move but the markers must stay.
"""


def call_later(n):  # case: call_later
    total = 0
    for i in range(n):  # loop: call_later
        base = i * 10  # stop: call_later
        total = max(
            base,
            total + 1,
        )
        last = total + i
    return last


def call_first(n):  # case: call_first
    total = 0
    for i in range(n):  # loop: call_first
        total = max(  # stop: call_first
            i * 10,
            total + 1,
        )
        last = total + i
    return last


def condition(n):  # case: condition
    hits = 0
    for i in range(n):  # loop: condition
        step = i + 1  # stop: condition
        if (step > 1 and
                step < 100):
            hits = hits + step
        last = hits + i
    return last


def nested(n):  # case: nested
    total = 0
    for i in range(n):  # loop: nested
        for j in range(2):  # loop: nested_inner
            total = max(  # stop: nested
                i * 10 + j,
                total + 1,
            )
            mark = total + j
        last = total + i
    return last


def skipping(n):  # case: skipping
    total = 0
    for i in range(n):  # loop: skipping
        base = i * 10  # stop: skipping
        if i == 1:
            continue
        total = max(
            base,
            total + 1,
        )
        last = total + i
    return total


def while_loop(n):  # case: while_loop
    i = 0
    total = 0
    while i < n:  # loop: while_loop
        base = i * 10  # stop: while_loop
        total = max(
            base,
            total + 1,
        )
        i = i + 1
    return total


def one_line(n):  # case: one_line
    total = 0
    for i in range(n):  # loop: one_line
        total = total + i  # stop: one_line
    return total


def header_over_lines(n):  # case: header_over_lines
    total = 0
    for i in range(  # loop: header_over_lines
            n):
        base = i * 10  # body: header_over_lines
        total = total + base  # stop: header_over_lines
    return total


def main():
    print(call_later(4), call_first(4), condition(4), nested(3),
          skipping(4), while_loop(4), one_line(4), header_over_lines(4),
          flush=True)


main()
