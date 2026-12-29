# Loops whose passes contain a statement over several lines. The recorder
# never steps on these loops' header lines again from the body; the parser
# registers a Ruby loop at its first body line, which runs at every pass.
#
# Driven by `tests/flow_loop_pass_split_test.rs`, which finds each case by
# the `# case:`, `# loop:` and `# stop:` markers below, so lines may move but
# the markers must stay.

def rb_while(n) # case: rb_while
  i = 0
  total = 0
  while i < n # loop: rb_while
    base = i * 10 # stop: rb_while
    total = [base,
             total + 1].max
    i += 1
  end
  total
end

# `while true`: the loop's first statement is its exit.
def rb_forever(n) # case: rb_forever
  i = 0
  total = 0
  while true # loop: rb_forever
    break if i >= n
    base = i * 10 # stop: rb_forever
    total = [base,
             total + 1].max
    i += 1
  end
  total
end

def rb_until(n) # case: rb_until
  i = 0
  total = 0
  until i >= n # loop: rb_until
    base = i * 10 # stop: rb_until
    total = [base,
             total + 1].max
    i += 1
  end
  total
end

def rb_each(items) # case: rb_each
  total = 0
  items.each do |i| # loop: rb_each
    base = i * 10 # stop: rb_each
    total = [base,
             total + 1].max
  end
  total
end

puts rb_while(4), rb_forever(4), rb_until(4), rb_each([0, 1, 2, 3])
