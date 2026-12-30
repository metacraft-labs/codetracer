# Loops, and loops inside loops, whose rounds the flow must not mix: what the window
# shows beside each line, stopped in a later round of the outer loop, is
# compared with the recording.
#
# Driven by `tests/flow_loop_rounds_test.rs` (`ruby_nested_loops_...`),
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

# A block that runs only in some rounds.
def cond_block(items)
  memo = {}
  total = 0
  items.each do |x|
    seen = x * 10 # stop: cond_block # from: cond_block # body: cond_block_outer
    if x.odd?
      got = memo.fetch(x) do
        x * 100 # body: cond_block_inner # end: cond_block_inner
      end
      total += got
    end
    total += seen # to: cond_block # end: cond_block_outer
  end
  total
end

# A while loop that runs only in some rounds.
def cond_while(items)
  total = 0
  items.each do |x|
    seen = x * 10 # stop: cond_while # from: cond_while # body: cond_while_outer
    if x.odd?
      k = 0
      while k < 2
        total += k # body: cond_while_inner
        k += 1 # end: cond_while_inner
      end
    end
    total += seen # to: cond_while # end: cond_while_outer
  end
  total
end

# A times block that runs only in some rounds.
def cond_times(items)
  total = 0
  items.each do |x|
    seen = x * 10 # stop: cond_times # from: cond_times # body: cond_times_outer
    if x.odd?
      2.times do |k|
        total += k # body: cond_times_inner
        total += 1 # end: cond_times_inner
      end
    end
    total += seen # to: cond_times # end: cond_times_outer
  end
  total
end

# An inner loop that runs in every round; stopped after it.
def runs_in_round(n)
  total = 0
  n.times do |i|
    inner = 0 # from: runs_in_round # body: runs_in_round_outer
    3.times do |j|
      inner += i * 10 + j # body: runs_in_round_inner
      total += 1 # end: runs_in_round_inner
    end
    total += inner # stop: runs_in_round # to: runs_in_round # end: runs_in_round_outer
  end
  total
end

# Two inner loops one after the other in one round.
def two_inners(n)
  total = 0
  n.times do |i|
    a = 0 # from: two_inners # body: two_inners_outer
    2.times do |j|
      a += i + j # body: two_inners_first
      total += 1 # end: two_inners_first
    end
    b = 0
    k = 0
    while k < 2
      b += i * k # body: two_inners_second
      k += 1 # end: two_inners_second
    end
    total += a + b # stop: two_inners # to: two_inners # end: two_inners_outer
  end
  total
end

# Three levels.
def three_levels(n)
  total = 0
  n.times do |i|
    mid = 0 # from: three_levels # body: three_levels_outer
    2.times do |j|
      low = 0 # body: three_levels_middle
      2.times do |k|
        low += i * 100 + j * 10 + k # body: three_levels_inner
        total += 1 # end: three_levels_inner
      end
      mid += low # end: three_levels_middle
    end
    total += mid # stop: three_levels # to: three_levels # end: three_levels_outer
  end
  total
end

# An inner loop reached again after `next` skipped it in a round, and left
# early by `break`.
def after_next(items)
  total = 0
  items.each do |x|
    seen = x * 10 # from: after_next # body: after_next_outer
    next if x == 2
    k = 0
    while k < 5
      total += k + x # body: after_next_inner
      k += 1
      break if k >= 2 # end: after_next_inner
    end
    total += seen # stop: after_next # to: after_next # end: after_next_outer
  end
  total
end

# An inner loop with a single pass.
def single_pass(n)
  total = 0
  n.times do |i|
    seen = i * 10 # from: single_pass # body: single_pass_outer
    [i].each do |v|
      total += v # body: single_pass_inner
      total += seen # end: single_pass_inner
    end
    total += 1 # stop: single_pass # to: single_pass # end: single_pass_outer
  end
  total
end

# One loop, stopped after it ended: its body lines show the last round.
def after_for(items)
  total = 0
  for x in items # from: after_for # header: after_for
    a = x * 10 # body: after_for_loop
    total += a # end: after_for_loop
  end
  done = total + 1 # stop: after_for # to: after_for
  done
end

def on_return(items)
  total = 0
  for x in items
    a = x * 10 # from: on_return # body: on_return_loop
    total += a # end: on_return_loop
  end
  return total # stop: on_return # to: on_return
end

def after_while(n)
  total = 0
  k = 0
  while k < n # from: after_while # header: after_while
    total += k # body: after_while_loop
    k += 1 # end: after_while_loop
  end
  done = total + 1 # stop: after_while # to: after_while
  done
end

def after_each(items)
  total = 0
  items.each do |x|
    a = x * 10 # from: after_each # body: after_each_loop
    total += a # end: after_each_loop
  end
  done = total + 1 # stop: after_each # to: after_each
  done
end

def after_times(n)
  total = 0
  n.times do |i|
    a = i * 10 # from: after_times # body: after_times_loop
    total += a # end: after_times_loop
  end
  done = total + 1 # stop: after_times # to: after_times
  done
end

# Stopped inside a loop's last round: its header shows that round's own
# check, not the one that ended the loop after the stop.
def last_round_for(items)
  total = 0
  for x in items # from: last_round_for # header: last_round_for
    a = x * 10 # stop: last_round_for # body: last_round_for_loop
    total += a # to: last_round_for # end: last_round_for_loop
  end
  total
end

def last_round_while(n)
  total = 0
  k = 0
  while k < n # from: last_round_while # header: last_round_while
    total += k # stop: last_round_while # body: last_round_while_loop
    k += 1 # to: last_round_while # end: last_round_while_loop
  end
  total
end

# Loops that ran zero rounds: their body lines show nothing.
def zero_rounds(items)
  total = 0
  for x in items
    total += x # from: zero_rounds # body: zero_rounds_for # end: zero_rounds_for
  end
  k = 0
  while k < 0
    k += 1 # body: zero_rounds_while # end: zero_rounds_while
  end
  done = total + k # stop: zero_rounds # to: zero_rounds
  done
end

# A loop left by `break`: its last round is partial, and a line that round
# did not reach shows nothing.
def left_by_break(items)
  total = 0
  for x in items
    a = x * 10 # from: left_by_break # body: left_by_break_loop
    break if x == 3
    total += a # end: left_by_break_loop
  end
  done = total + 1 # stop: left_by_break # to: left_by_break
  done
end

puts last_round_for([1, 2, 3]), last_round_while(3)
puts after_for([1, 2, 3]), on_return([1, 2, 3]), after_while(3), after_each([1, 2, 3]), after_times(3),
     zero_rounds([]), left_by_break([1, 2, 3, 4])
puts cond_block([1, 2, 3, 4]), cond_while([1, 2, 3, 4]), cond_times([1, 2, 3, 4]),
     runs_in_round(3), two_inners(3), three_levels(3), after_next([1, 2, 3, 4]), single_pass(3)
