<?php
// PHP port of motion_reference: one corner case of a debugger's stepping
// motions per phase, called from main() in a fixed order, with the same
// phases, calls and marker ids as every other port.
require_once __DIR__ . '/motion_helper.php'; // @m:import_helper

// C4: a leaf function with a one-line body.
function leaf($value) { // @m:leaf_def
    return $value + 1; // @m:leaf_return
}

// C2: a simple call.
function simple($value) { // @m:simple_def
    $doubled = $value * 2; // @m:simple_body
    return $doubled; // @m:simple_return
}

// C3: three frames deep.
function inner($value) { // @m:inner_def
    return $value * 3; // @m:inner_return
}

function middle($value) { // @m:middle_def
    $tripled = inner($value); // @m:middle_call_inner
    return $tripled + 1; // @m:middle_return
}

function outer($value) { // @m:outer_def
    $result = middle($value); // @m:outer_call_middle
    return $result + 10; // @m:outer_return
}

// C5: sibling calls and a call whose arguments are calls.
function left($value) { // @m:left_def
    return $value - 1; // @m:left_return
}

function right($value) { // @m:right_def
    return $value + 1; // @m:right_return
}

function combine($a, $b) { // @m:combine_def
    return $a * $b; // @m:combine_return
}

// C6: direct and mutual recursion.
function fact($n) { // @m:fact_def
    if ($n <= 1) { // @m:fact_base_test
        return 1; // @m:fact_base_return
    }
    return $n * fact($n - 1); // @m:fact_recurse
}

function is_even($n) { // @m:even_def
    if ($n === 0) { // @m:even_base_test
        return true; // @m:even_base_return
    }
    return is_odd($n - 1); // @m:even_recurse
}

function is_odd($n) { // @m:odd_def
    if ($n === 0) { // @m:odd_base_test
        return false; // @m:odd_base_return
    }
    return is_even($n - 1); // @m:odd_recurse
}

// C7: an early return and a branch that is never taken.
function classify($value) { // @m:classify_def
    if ($value < 0) { // @m:classify_negative_test
        return "negative"; // @m:classify_early_return
    }
    if ($value === 0) { // @m:classify_zero_test
        return "zero"; // @m:classify_zero_return
    }
    return "positive"; // @m:classify_final_return
}

// C9: a helper that calls the callable it is given.
function apply_twice(callable $fn, $value) { // @m:apply_def
    $once = $fn($value); // @m:apply_first_call
    return $fn($once); // @m:apply_second_call
}

// C10: an exception thrown two frames below the handler.
function deep_throw($value) { // @m:deep_throw_def
    throw new InvalidArgumentException((string) $value); // @m:deep_throw_raise
}

function mid_pass($value) { // @m:mid_pass_def
    deep_throw($value); // @m:mid_pass_call
    return $value; // @m:mid_pass_unreached
}

function catch_site($value) { // @m:catch_site_def
    try { // @m:catch_try
        mid_pass($value); // @m:catch_call
        return "no error"; // @m:catch_unreached
    } catch (InvalidArgumentException $e) { // @m:catch_except
        return "caught"; // @m:catch_handler
    }
}

function phase_straight_line() { // @m:phase_straight_def
    // C1: straight-line statements.
    $a = 1; // @m:straight_a
    $b = $a + 2; // @m:straight_b
    $c = $a + $b; // @m:straight_c
    return $c; // @m:straight_return
}

function phase_calls() { // @m:phase_calls_def
    // C2, C4: a simple call and a leaf call.
    $before = 5; // @m:call_before
    $s = simple($before); // @m:call_simple
    $after = $s + 1; // @m:after_simple
    $lv = leaf($after); // @m:call_leaf
    return $lv; // @m:after_leaf
}

function phase_nested() { // @m:phase_nested_def
    // C3: outer -> middle -> inner.
    $n = outer(2); // @m:call_outer
    return $n; // @m:after_outer
}

function phase_siblings() { // @m:phase_siblings_def
    // C5: left() and right() run before combine() on the same line.
    $product = combine(left(4), right(4)); // @m:call_combine
    return $product; // @m:after_combine
}

function phase_recursion() { // @m:phase_recursion_def
    // C6: fact(3) recurses twice; is_even(3) alternates with is_odd.
    $f = fact(3); // @m:call_fact
    $parity = is_even(3); // @m:call_even
    return [$f, $parity]; // @m:after_recursion
}

function phase_branches() { // @m:phase_branches_def
    // C7: one early return, one fall-through.
    $first = classify(-1); // @m:call_classify_negative
    $second = classify(7); // @m:call_classify_positive
    return [$first, $second]; // @m:after_classify
}

function phase_loops() { // @m:phase_loops_def
    // C8: continue, break, a nested loop and a loop that never runs.
    $total = 0; // @m:loop_init
    for ($i = 0; $i < 5; $i++) { // @m:loop_head
        if ($i === 1) { // @m:loop_continue_test
            continue; // @m:loop_continue
        }
        if ($i === 3) { // @m:loop_break_test
            break; // @m:loop_break
        }
        $total += $i; // @m:loop_body
    }
    for ($row = 0; $row < 2; $row++) { // @m:nested_outer_head
        for ($col = 0; $col < 2; $col++) { // @m:nested_inner_head
            $total += $row * $col; // @m:nested_body
        }
    }
    for ($k = 0; $k < 0; $k++) { // @m:zero_loop_head
        $total += 100; // @m:zero_loop_body
    }
    return $total; // @m:after_loops
}

function phase_closures() { // @m:phase_closures_def
    // C9: a closure passed to a helper that calls it twice.
    $offset = 3; // @m:closure_capture
    $add = fn($v) => $v + $offset; // @m:closure_body
    $result = apply_twice($add, 1); // @m:call_apply
    return $result; // @m:after_apply
}

function phase_exceptions() { // @m:phase_exceptions_def
    // C10: the exception unwinds deep_throw and mid_pass into catch_site.
    $outcome = catch_site(9); // @m:call_catch_site
    return $outcome; // @m:after_catch_site
}

function phase_multi_file() { // @m:phase_multi_file_def
    // C11: a call into another file.
    $scaled = helper_scale(6); // @m:call_helper
    return $scaled; // @m:after_helper
}

function phase_same_line() { // @m:phase_same_line_def
    // C12: three statements on one line.
    $x = 1; $y = $x + 1; $z = $x + $y; // @m:same_line
    return $z; // @m:after_same_line
}

function main() { // @m:main_def
    phase_straight_line(); // @m:main_straight
    phase_calls(); // @m:main_calls
    phase_nested(); // @m:main_nested
    phase_siblings(); // @m:main_siblings
    phase_recursion(); // @m:main_recursion
    phase_branches(); // @m:main_branches
    phase_loops(); // @m:main_loops
    phase_closures(); // @m:main_closures
    phase_exceptions(); // @m:main_exceptions
    phase_multi_file(); // @m:main_multi_file
    phase_same_line(); // @m:main_same_line
    echo "done\n"; // @m:main_last
}

main(); // @m:program_entry
