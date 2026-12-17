# frozen_string_literal: true

# Call-entry frame attribution probe for the debugger's Step Over and
# Reverse Step Over motions. A three-deep call chain, called twice from
# the top level, so every call site has a caller line before and after it.
# The trailing marker comments name the lines the motion tests assert on; the
# tests read them from this file instead of hard-coding line numbers.

def inner(value) # @m:inner_def
  value * 2 # @m:inner_body
end # @m:inner_end

def middle(value) # @m:middle_def
  doubled = inner(value) # @m:middle_call
  doubled + 1 # @m:middle_after
end # @m:middle_end

def outer(value) # @m:outer_def
  result = middle(value) # @m:outer_call
  result + 100 # @m:outer_after
end # @m:outer_end

first = outer(3) # @m:top_call
second = outer(4) # @m:top_after
puts first + second # @m:top_print
