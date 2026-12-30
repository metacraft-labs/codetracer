# Loops, and loops inside loops, whose rounds the flow must not mix: what the window
# shows beside each line, stopped in a later round of the outer loop, is
# compared with the recording.
#
# Driven by `tests/flow_loop_rounds_test.rs` (`python_nested_loops_...`),
# which finds everything by the markers below, so lines may move but the
# markers must stay:
#   `# stop: <case>`   the breakpoint line of a case
#   `# from: <case>` / `# to: <case>`   the lines whose shown values are checked
#   `# body: <loop>` / `# end: <loop>`  a loop's first and last body line; each
#                      run of the `body:` line begins a round of that loop
#
# Stopped after one loop ended (on the next line, on `return`), its body
# lines must show the last round, and nothing where that round did not reach
# (`break`) or no round ran. The `cond_` cases stop in a round where an inner
# loop did not run: its lines must show nothing, never an earlier round's
# value. The others stop where every inner loop ran: their lines must show
# the stop's round.


# A while loop that runs only in some rounds.
def cond_while(items):
    total = 0
    for x in items:
        seen = x * 10  # stop: cond_while # from: cond_while # body: cond_while_outer
        if x % 2 == 1:
            k = 0
            while k < 2:
                total += k  # body: cond_while_inner
                k += 1  # end: cond_while_inner
        total += seen  # to: cond_while # end: cond_while_outer
    return total


# A for loop that runs only in some rounds.
def cond_for(items):
    total = 0
    for x in items:
        seen = x * 10  # stop: cond_for # from: cond_for # body: cond_for_outer
        if x % 2 == 1:
            for k in range(2):
                total += k  # body: cond_for_inner
                total += 1  # end: cond_for_inner
        total += seen  # to: cond_for # end: cond_for_outer
    return total


# An inner loop that runs in every round; stopped after it.
def runs_in_round(n):
    total = 0
    for i in range(n):
        inner = 0  # from: runs_in_round # body: runs_in_round_outer
        for j in range(3):
            inner += i * 10 + j  # body: runs_in_round_inner
            total += 1  # end: runs_in_round_inner
        total += inner  # stop: runs_in_round # to: runs_in_round # end: runs_in_round_outer
    return total


# Two inner loops one after the other in one round.
def two_inners(n):
    total = 0
    for i in range(n):
        a = 0  # from: two_inners # body: two_inners_outer
        for j in range(2):
            a += i + j  # body: two_inners_first
            total += 1  # end: two_inners_first
        b = 0
        k = 0
        while k < 2:
            b += i * k  # body: two_inners_second
            k += 1  # end: two_inners_second
        total += a + b  # stop: two_inners # to: two_inners # end: two_inners_outer
    return total


# Three levels.
def three_levels(n):
    total = 0
    for i in range(n):
        mid = 0  # from: three_levels # body: three_levels_outer
        for j in range(2):
            low = 0  # body: three_levels_middle
            for k in range(2):
                low += i * 100 + j * 10 + k  # body: three_levels_inner
                total += 1  # end: three_levels_inner
            mid += low  # end: three_levels_middle
        total += mid  # stop: three_levels # to: three_levels # end: three_levels_outer
    return total


# An inner loop reached again after `continue` skipped it in a round, and
# left early by `break`.
def after_next(items):
    total = 0
    for x in items:
        seen = x * 10  # from: after_next # body: after_next_outer
        if x == 2:
            continue
        k = 0
        while k < 5:
            total += k + x  # body: after_next_inner
            k += 1
            if k >= 2:  # end: after_next_inner
                break
        total += seen  # stop: after_next # to: after_next # end: after_next_outer
    return total


# An inner loop with a single pass.
def single_pass(n):
    total = 0
    for i in range(n):
        seen = i * 10  # from: single_pass # body: single_pass_outer
        for v in [i]:
            total += v  # body: single_pass_inner
            total += seen  # end: single_pass_inner
        total += 1  # stop: single_pass # to: single_pass # end: single_pass_outer
    return total


# One loop, stopped after it ended: its body lines show the last round.
def after_for(items):
    total = 0
    for x in items:  # from: after_for # header: after_for
        a = x * 10  # body: after_for_loop
        total += a  # end: after_for_loop
    done = total + 1  # stop: after_for # to: after_for
    return done


def on_return(items):
    total = 0
    for x in items:  # from: on_return # header: on_return
        a = x * 10  # body: on_return_loop
        total += a  # end: on_return_loop
    return total  # stop: on_return # to: on_return


def after_while(n):
    total = 0
    k = 0
    while k < n:  # from: after_while # header: after_while
        total += k  # body: after_while_loop
        k += 1  # end: after_while_loop
    done = total + 1  # stop: after_while # to: after_while
    return done


# Stopped inside a loop's last round: its header shows that round's own
# check, not the one that ended the loop after the stop.
def last_round_for(items):
    total = 0
    for x in items:  # from: last_round_for # header: last_round_for
        a = x * 10  # stop: last_round_for # body: last_round_for_loop
        total += a  # to: last_round_for # end: last_round_for_loop
    return total


def last_round_while(n):
    total = 0
    k = 0
    while k < n:  # from: last_round_while # header: last_round_while
        total += k  # stop: last_round_while # body: last_round_while_loop
        k += 1  # to: last_round_while # end: last_round_while_loop
    return total


# The same for an inner loop, in the outer loop's last round.
def nested_last_round(n):
    total = 0
    for i in range(n):  # from: nested_last_round
        k = 0  # body: nested_last_round_outer
        while k < 2:  # header: nested_last_round
            total += i + k  # stop: nested_last_round # body: nested_last_round_inner
            k += 1  # to: nested_last_round # end: nested_last_round_inner
        total += 1  # end: nested_last_round_outer
    return total


# Stopped on the header as the last round begins: the header shows that
# round's own check, never the check that ends the loop, which has not run.
def header_stop_for(items):
    total = 0
    for x in items:  # stop: header_stop_for # from: header_stop_for # header: header_stop_for
        total += x  # body: header_stop_for_loop
        total += 1  # to: header_stop_for # end: header_stop_for_loop
    return total


def header_stop_while(n):
    total = 0
    k = 0
    while k < n:  # stop: header_stop_while # from: header_stop_while # header: header_stop_while
        total += k  # body: header_stop_while_loop
        k += 1  # to: header_stop_while # end: header_stop_while_loop
    return total


# A condition over two lines, stopped inside the last round: neither header
# line shows the check that ends the loop.
def header_lines_while(n):
    total = 0
    k = 0
    while (total >= 0 and  # from: header_lines_while # header: header_lines_while
           k < n):  # header: header_lines_while
        total += k  # stop: header_lines_while # body: header_lines_while_loop
        k += 1  # to: header_lines_while # end: header_lines_while_loop
    return total


# A condition over two lines whose second line ran only in the check that
# ended the loop (`or` short-circuits in every round): stopped inside the
# last round, the second line shows nothing, never that later check.
def header_short_while(n):
    total = 0
    k = 0
    while (k < n or  # from: header_short_while # header: header_short_while
           total < 0):  # header: header_short_while
        total += k  # stop: header_short_while # body: header_short_while_loop
        k += 1  # to: header_short_while # end: header_short_while_loop
    return total


# Loops that ran zero rounds: their body lines show nothing.
def zero_rounds(items):
    total = 0
    for x in items:  # from: zero_rounds # header: zero_rounds
        total += x  # body: zero_rounds_for # end: zero_rounds_for
    k = 0
    while k < 0:  # header: zero_rounds
        k += 1  # body: zero_rounds_while # end: zero_rounds_while
    done = total + k  # stop: zero_rounds # to: zero_rounds
    return done


# A loop left by `break`: its last round is partial, and a line that round
# did not reach shows nothing.
def left_by_break(items):
    total = 0
    for x in items:  # from: left_by_break # header: left_by_break
        a = x * 10  # body: left_by_break_loop
        if x == 3:
            break
        total += a  # end: left_by_break_loop
    done = total + 1  # stop: left_by_break # to: left_by_break
    return done


# Stopped before a loop whose condition's second line only the check that
# ends it reaches: that line shows nothing, and no check still to come.
def before_loop(n):
    total = 0  # stop: before_loop
    k = 0
    while (k < n or  # from: before_loop
           total < 0):  # hidden: before_loop
        total += k  # body: before_loop_loop
        k += 1  # end: before_loop_loop
    return total  # to: before_loop


# A loop that never runs, stopped before it, on its header and after it.
def never_runs(items):
    total = 0  # stop: never_before
    for x in items:  # stop: never_header # early: never_before # from: never_before # from: never_header # from: never_after
        total += x  # body: never_loop # end: never_loop
    total += 1  # stop: never_after # to: never_before # to: never_header # to: never_after
    return total


# An inner loop that runs again in every round of the outer one, stopped in
# the second outer round before it, inside its last round, and after it:
# neither the first nor the third outer round's ending check is shown.
def inner_again(n):
    total = 0
    for i in range(n):  # from: inner_before # from: inner_inside # from: inner_after
        total += i  # stop: inner_before # body: inner_again_outer
        k = 0
        while k < 2:  # header: inner_after # hidden: inner_before
            total += k  # stop: inner_inside # body: inner_again_inner
            k += 1  # end: inner_again_inner
        total += 1  # stop: inner_after # end: inner_again_outer
    return total  # to: inner_before # to: inner_inside # to: inner_after


# A loop left by an exception: it has a round per round that ran.
def left_by_raise(items):
    total = 0
    try:
        for x in items:  # from: left_by_raise
            total += x  # body: left_by_raise_loop
            if x > 1:
                raise ValueError(x)  # end: left_by_raise_loop
    except ValueError:
        total += 100  # stop: left_by_raise # to: left_by_raise
    return total


print(
    last_round_for([1, 2, 3]),
    last_round_while(3),
    nested_last_round(2),
    header_stop_for([1, 2, 3]),
    header_stop_while(3),
    header_lines_while(3),
    header_short_while(3),
    after_for([1, 2, 3]),
    on_return([1, 2, 3]),
    after_while(3),
    zero_rounds([]),
    left_by_break([1, 2, 3, 4]),
    cond_while([1, 2, 3, 4]),
    cond_for([1, 2, 3, 4]),
    runs_in_round(3),
    two_inners(3),
    three_levels(3),
    after_next([1, 2, 3, 4]),
    single_pass(3),
    before_loop(2),
    never_runs([]),
    inner_again(3),
    left_by_raise([1, 2, 3]),
)
