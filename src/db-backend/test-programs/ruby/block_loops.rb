# Ruby loops written as a block or a `for`, whose rounds the flow must not mix:
# what the window shows beside each line, stopped in a later round, is compared
# with the recording.
#
# Driven by `tests/flow_loop_rounds_test.rs`, which finds everything by
# the markers below, so lines may move but the markers must stay:
#   `# stop: <case>`   the breakpoint line of a case
#   `# from: <case>` / `# to: <case>`   the lines whose shown values are checked
#   `# body: <loop>` / `# end: <loop>`  a loop's first and last body line; each
#                      run of the `body:` line begins a round of that loop

def rb_times(n)
  total = 0
  n.times do |i|
    base = i * 10 # stop: rb_times # from: rb_times # body: rb_times
    total = base + total
    twice = total * 2 # end: rb_times
  end
  after = total + 1 # to: rb_times
  after
end

def rb_loop(n)
  i = 0
  total = 0
  loop do
    base = i * 10 # stop: rb_loop # from: rb_loop # body: rb_loop
    total = base + total
    i += 1
    break if i >= n # to: rb_loop # end: rb_loop
  end
  total
end

def rb_for(n)
  total = 0
  for i in 0..(n - 1)
    base = i * 10 # stop: rb_for # from: rb_for # body: rb_for
    total = base + total
    twice = total * 2 # to: rb_for # end: rb_for
  end
  total
end

def rb_for_lines(n)
  total = 0
  for i in
      0..(n - 1)
    base = i * 10 # stop: rb_for_lines # from: rb_for_lines # body: rb_for_lines
    total = base + total # to: rb_for_lines # end: rb_for_lines
  end
  total
end

def rb_each_value(items)
  total = 0
  items.each do |v|
    base = v * 10 # stop: rb_each_value # from: rb_each_value # body: rb_each_value
    total = base + total
    twice = total * 2 # to: rb_each_value # end: rb_each_value
  end
  total
end

def rb_each_with_index(items)
  total = 0
  items.each_with_index do |v, k|
    base = v * k # stop: rb_each_with_index # from: rb_each_with_index # body: rb_each_with_index
    total = base + total # to: rb_each_with_index # end: rb_each_with_index
  end
  total
end

def rb_map(items)
  items.map do |v|
    base = v * 10 # stop: rb_map # from: rb_map # body: rb_map
    base + 1 # to: rb_map # end: rb_map
  end
end

def rb_select(items)
  items.select do |v|
    base = v * 10 # stop: rb_select # from: rb_select # body: rb_select
    base > 40 # to: rb_select # end: rb_select
  end
end

def rb_upto(n)
  total = 0
  1.upto(n) do |i|
    base = i * 10 # stop: rb_upto # from: rb_upto # body: rb_upto
    total = base + total # to: rb_upto # end: rb_upto
  end
  total
end

def rb_step(n)
  total = 0
  0.step(n * 2, 2) do |i|
    base = i * 10 # stop: rb_step # from: rb_step # body: rb_step
    total = base + total # to: rb_step # end: rb_step
  end
  total
end

def rb_each_slice(items)
  total = 0
  items.each_slice(2) do |pair|
    base = pair.sum # stop: rb_each_slice # from: rb_each_slice # body: rb_each_slice
    total = base + total # to: rb_each_slice # end: rb_each_slice
  end
  total
end

def each_twice(items)
  items.each { |v| yield v * 2 }
end

def rb_own_iterator(items)
  total = 0
  each_twice(items) do |w|
    base = w * 10 # stop: rb_own_iterator # from: rb_own_iterator # body: rb_own_iterator
    total = base + total # to: rb_own_iterator # end: rb_own_iterator
  end
  total
end

# A block that runs once.
def rb_once(n)
  n.tap do |t|
    base = t * 10 # stop: rb_once # from: rb_once # body: rb_once
    twice = base * 2 # to: rb_once # end: rb_once
  end
end

def rb_nested(n)
  total = 0
  n.times do |i|
    inner = 0 # from: rb_nested # body: rb_nested_outer
    3.times do |j|
      base = i * 10 + j # stop: rb_nested # body: rb_nested_inner
      inner = base + inner # end: rb_nested_inner
    end
    total = inner + total # to: rb_nested # end: rb_nested_outer
  end
  total
end

# A block that never runs, and the line after it.
def rb_never(items)
  total = 0
  items.each do |v|
    base = v * 10 # from: rb_never # body: rb_never
    total = base + total # end: rb_never
  end
  done = total + 1 # stop: rb_never # to: rb_never
  done
end

# A block on one line.
def rb_one_line(items)
  doubled = items.map { |v| v * 2 } # stop: rb_one_line # from: rb_one_line
  total = doubled.sum # to: rb_one_line
  total
end

# A block on one line that runs in rounds: each run of the line is a round.
def rb_one_line_rounds(n)
  total = 0
  n.times { |i| total += i * 10 } # stop: rb_one_line_rounds # from: rb_one_line_rounds # to: rb_one_line_rounds # body: rb_one_line_rounds # end: rb_one_line_rounds
  total
end

# A block over several lines with one statement.
def rb_one_stmt(n)
  total = 0
  n.times do |i|
    total += i * 10 # stop: rb_one_stmt # from: rb_one_stmt # to: rb_one_stmt # body: rb_one_stmt # end: rb_one_stmt
  end
  total
end

# An empty list must be shown as an empty list.
def rb_empty_list(items)
  none = items.select { |v| v > 100 } # stop: rb_empty_list # from: rb_empty_list
  size = none.size # to: rb_empty_list
  size
end

# Loops with an empty body or only a comment, and the line after them.
def rb_empty(items)
  i = 0
  while i < 0 # from: rb_empty
  end
  items.each do |v|
    # nothing
  end
  for v in items
  end
  done = i + 1 # stop: rb_empty # to: rb_empty
  done
end

puts rb_times(4), rb_loop(4), rb_for(4), rb_for_lines(4), rb_each_value([3, 5, 7, 9]),
     rb_each_with_index([3, 5, 7, 9]), rb_map([1, 2, 3, 4]).sum, rb_select([3, 5, 7, 9]).size,
     rb_upto(4), rb_step(4), rb_each_slice([1, 2, 3, 4, 5, 6, 7, 8]),
     rb_own_iterator([1, 2, 3, 4]), rb_once(7), rb_nested(2), rb_never([]), rb_one_line([1, 2, 3]),
     rb_one_line_rounds(4), rb_empty([1, 2]), rb_empty_list([1, 2, 3]),
     rb_one_stmt(4)
