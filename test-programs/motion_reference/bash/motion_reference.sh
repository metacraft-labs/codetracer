#!/usr/bin/env bash
# shellcheck disable=SC2034  # the locals assigned after each call only give the phase a line to step onto
# Bash port of motion_reference: one corner case of a debugger's stepping
# motions per phase, called from main in a fixed order, with the same phases,
# calls and marker ids as every other port. Functions hand results back
# through the global RESULT, the usual Bash idiom for a numeric return value.
# shellcheck source=motion_helper.sh disable=SC1091  # resolved next to this script at run time
source "$(dirname "${BASH_SOURCE[0]}")/motion_helper.sh" # @m:import_helper

# C4: a leaf function with a one-line body.
leaf() {            # @m:leaf_def
	RESULT=$(($1 + 1)) # @m:leaf_return
}

# C2: a simple call.
simple() {                 # @m:simple_def
	local doubled=$(($1 * 2)) # @m:simple_body
	RESULT=$doubled           # @m:simple_return
}

# C3: three frames deep.
inner() {           # @m:inner_def
	RESULT=$(($1 * 3)) # @m:inner_return
}

middle() {              # @m:middle_def
	inner "$1"             # @m:middle_call_inner
	RESULT=$((RESULT + 1)) # @m:middle_return
}

outer() {                # @m:outer_def
	middle "$1"             # @m:outer_call_middle
	RESULT=$((RESULT + 10)) # @m:outer_return
}

# C5: sibling calls and a call whose arguments are calls.
left() {          # @m:left_def
	echo $(($1 - 1)) # @m:left_return
}

right() {         # @m:right_def
	echo $(($1 + 1)) # @m:right_return
}

combine() {          # @m:combine_def
	RESULT=$(($1 * $2)) # @m:combine_return
}

# C6: direct and mutual recursion.
fact() {              # @m:fact_def
	if (($1 <= 1)); then # @m:fact_base_test
		RESULT=1            # @m:fact_base_return
		return
	fi
	fact $(($1 - 1))
	RESULT=$(($1 * RESULT)) # @m:fact_recurse
}

is_even() {           # @m:even_def
	if (($1 == 0)); then # @m:even_base_test
		RESULT=1            # @m:even_base_return
		return
	fi
	is_odd $(($1 - 1)) # @m:even_recurse
}

is_odd() {            # @m:odd_def
	if (($1 == 0)); then # @m:odd_base_test
		RESULT=0            # @m:odd_base_return
		return
	fi
	is_even $(($1 - 1)) # @m:odd_recurse
}

# C7: an early return and a branch that is never taken.
classify() {         # @m:classify_def
	if (($1 < 0)); then # @m:classify_negative_test
		RESULT=negative
		return # @m:classify_early_return
	fi
	if (($1 == 0)); then # @m:classify_zero_test
		RESULT=zero
		return # @m:classify_zero_return
	fi
	RESULT=positive # @m:classify_final_return
}

# C9: a helper that calls the function it is given by name.
add_offset() {           # @m:closure_def
	RESULT=$(($1 + OFFSET)) # @m:closure_body
}

apply_twice() { # @m:apply_def
	"$1" "$2"      # @m:apply_first_call
	"$1" "$RESULT" # @m:apply_second_call
}

phase_straight_line() { # @m:phase_straight_def
	# C1: straight-line statements.
	local a=1          # @m:straight_a
	local b=$((a + 2)) # @m:straight_b
	local c=$((a + b)) # @m:straight_c
	RESULT=$c          # @m:straight_return
}

phase_calls() { # @m:phase_calls_def
	# C2, C4: a simple call and a leaf call.
	local before=5              # @m:call_before
	simple "$before"            # @m:call_simple
	local after=$((RESULT + 1)) # @m:after_simple
	leaf "$after"               # @m:call_leaf
	local lv=$RESULT            # @m:after_leaf
}

phase_nested() { # @m:phase_nested_def
	# C3: outer -> middle -> inner.
	outer 2         # @m:call_outer
	local n=$RESULT # @m:after_outer
}

phase_siblings() { # @m:phase_siblings_def
	# C5: left and right run (in command substitutions) before combine.
	combine "$(left 4)" "$(right 4)" # @m:call_combine
	local product=$RESULT            # @m:after_combine
}

phase_recursion() { # @m:phase_recursion_def
	# C6: fact 3 recurses twice; is_even 3 alternates with is_odd.
	fact 3               # @m:call_fact
	is_even 3            # @m:call_even
	local parity=$RESULT # @m:after_recursion
}

phase_branches() { # @m:phase_branches_def
	# C7: one early return, one fall-through.
	classify -1          # @m:call_classify_negative
	classify 7           # @m:call_classify_positive
	local second=$RESULT # @m:after_classify
}

phase_loops() { # @m:phase_loops_def
	# C8: continue, break, a nested loop and a loop that never runs.
	local total=0 # @m:loop_init
	local i row col
	for ((i = 0; i < 5; i++)); do # @m:loop_head
		if ((i == 1)); then          # @m:loop_continue_test
			continue                    # @m:loop_continue
		fi
		if ((i == 3)); then # @m:loop_break_test
			break              # @m:loop_break
		fi
		total=$((total + i)) # @m:loop_body
	done
	for ((row = 0; row < 2; row++)); do  # @m:nested_outer_head
		for ((col = 0; col < 2; col++)); do # @m:nested_inner_head
			total=$((total + row * col))       # @m:nested_body
		done
	done
	for ((i = 0; i < 0; i++)); do # @m:zero_loop_head
		total=$((total + 100))       # @m:zero_loop_body
	done
	RESULT=$total # @m:after_loops
}

phase_closures() { # @m:phase_closures_def
	# C9: a function passed by name to a helper that calls it twice.
	OFFSET=3                 # @m:closure_capture
	apply_twice add_offset 1 # @m:call_apply
	local result=$RESULT     # @m:after_apply
}

phase_multi_file() { # @m:phase_multi_file_def
	# C11: a call into another file.
	helper_scale 6       # @m:call_helper
	local scaled=$RESULT # @m:after_helper
}

phase_same_line() { # @m:phase_same_line_def
	# C12: three statements on one line.
	local x=1
	local y=$((x + 1))
	local z=$((x + y)) # @m:same_line
	RESULT=$z          # @m:after_same_line
}

main() {             # @m:main_def
	phase_straight_line # @m:main_straight
	phase_calls         # @m:main_calls
	phase_nested        # @m:main_nested
	phase_siblings      # @m:main_siblings
	phase_recursion     # @m:main_recursion
	phase_branches      # @m:main_branches
	phase_loops         # @m:main_loops
	phase_closures      # @m:main_closures
	phase_multi_file    # @m:main_multi_file
	phase_same_line     # @m:main_same_line
	echo "done"         # @m:main_last
}

main # @m:program_entry
