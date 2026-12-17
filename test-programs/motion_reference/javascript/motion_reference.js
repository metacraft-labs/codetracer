// JavaScript port of motion_reference: one corner case of a debugger's
// stepping motions per phase, called from main() in a fixed order, with the
// same phases, calls and marker ids as every other port.
const { helperScale } = require("./motion_helper"); // @m:import_helper

// C4: a leaf function with a one-line body.
function leaf(value) { // @m:leaf_def
  return value + 1; // @m:leaf_return
}

// C2: a simple call.
function simple(value) { // @m:simple_def
  const doubled = value * 2; // @m:simple_body
  return doubled; // @m:simple_return
}

// C3: three frames deep.
function inner(value) { // @m:inner_def
  return value * 3; // @m:inner_return
}

function middle(value) { // @m:middle_def
  const tripled = inner(value); // @m:middle_call_inner
  return tripled + 1; // @m:middle_return
}

function outer(value) { // @m:outer_def
  const result = middle(value); // @m:outer_call_middle
  return result + 10; // @m:outer_return
}

// C5: sibling calls and a call whose arguments are calls.
function left(value) { // @m:left_def
  return value - 1; // @m:left_return
}

function right(value) { // @m:right_def
  return value + 1; // @m:right_return
}

function combine(a, b) { // @m:combine_def
  return a * b; // @m:combine_return
}

// C6: direct and mutual recursion.
function fact(n) { // @m:fact_def
  if (n <= 1) { // @m:fact_base_test
    return 1; // @m:fact_base_return
  }
  return n * fact(n - 1); // @m:fact_recurse
}

function isEven(n) { // @m:even_def
  if (n === 0) { // @m:even_base_test
    return true; // @m:even_base_return
  }
  return isOdd(n - 1); // @m:even_recurse
}

function isOdd(n) { // @m:odd_def
  if (n === 0) { // @m:odd_base_test
    return false; // @m:odd_base_return
  }
  return isEven(n - 1); // @m:odd_recurse
}

// C7: an early return and a branch that is never taken.
function classify(value) { // @m:classify_def
  if (value < 0) { // @m:classify_negative_test
    return "negative"; // @m:classify_early_return
  }
  if (value === 0) { // @m:classify_zero_test
    return "zero"; // @m:classify_zero_return
  }
  return "positive"; // @m:classify_final_return
}

// C9: a helper that calls the function it is given.
function applyTwice(fn, value) { // @m:apply_def
  const once = fn(value); // @m:apply_first_call
  return fn(once); // @m:apply_second_call
}

// C10: an exception thrown two frames below the handler.
function deepThrow(value) { // @m:deep_throw_def
  throw new Error(String(value)); // @m:deep_throw_raise
}

function midPass(value) { // @m:mid_pass_def
  deepThrow(value); // @m:mid_pass_call
  return value; // @m:mid_pass_unreached
}

function catchSite(value) { // @m:catch_site_def
  try { // @m:catch_try
    midPass(value); // @m:catch_call
    return "no error"; // @m:catch_unreached
  } catch (error) { // @m:catch_except
    return "caught"; // @m:catch_handler
  }
}

function phaseStraightLine() { // @m:phase_straight_def
  // C1: straight-line statements.
  const a = 1; // @m:straight_a
  const b = a + 2; // @m:straight_b
  const c = a + b; // @m:straight_c
  return c; // @m:straight_return
}

function phaseCalls() { // @m:phase_calls_def
  // C2, C4: a simple call and a leaf call.
  const before = 5; // @m:call_before
  const s = simple(before); // @m:call_simple
  const after = s + 1; // @m:after_simple
  const lv = leaf(after); // @m:call_leaf
  return lv; // @m:after_leaf
}

function phaseNested() { // @m:phase_nested_def
  // C3: outer -> middle -> inner.
  const n = outer(2); // @m:call_outer
  return n; // @m:after_outer
}

function phaseSiblings() { // @m:phase_siblings_def
  // C5: left() and right() run before combine() on the same line.
  const product = combine(left(4), right(4)); // @m:call_combine
  return product; // @m:after_combine
}

function phaseRecursion() { // @m:phase_recursion_def
  // C6: fact(3) recurses twice; isEven(3) alternates with isOdd.
  const f = fact(3); // @m:call_fact
  const parity = isEven(3); // @m:call_even
  return [f, parity]; // @m:after_recursion
}

function phaseBranches() { // @m:phase_branches_def
  // C7: one early return, one fall-through.
  const first = classify(-1); // @m:call_classify_negative
  const second = classify(7); // @m:call_classify_positive
  return [first, second]; // @m:after_classify
}

function phaseLoops() { // @m:phase_loops_def
  // C8: continue, break, a nested loop and a loop that never runs.
  let total = 0; // @m:loop_init
  for (let i = 0; i < 5; i++) { // @m:loop_head
    if (i === 1) { // @m:loop_continue_test
      continue; // @m:loop_continue
    }
    if (i === 3) { // @m:loop_break_test
      break; // @m:loop_break
    }
    total += i; // @m:loop_body
  }
  for (let row = 0; row < 2; row++) { // @m:nested_outer_head
    for (let col = 0; col < 2; col++) { // @m:nested_inner_head
      total += row * col; // @m:nested_body
    }
  }
  for (let k = 0; k < 0; k++) { // @m:zero_loop_head
    total += 100; // @m:zero_loop_body
  }
  return total; // @m:after_loops
}

function phaseClosures() { // @m:phase_closures_def
  // C9: an arrow function passed to a helper that calls it twice.
  const offset = 3; // @m:closure_capture
  const add = (v) => v + offset; // @m:closure_body
  const result = applyTwice(add, 1); // @m:call_apply
  return result; // @m:after_apply
}

function phaseExceptions() { // @m:phase_exceptions_def
  // C10: the exception unwinds deepThrow and midPass into catchSite.
  const outcome = catchSite(9); // @m:call_catch_site
  return outcome; // @m:after_catch_site
}

function phaseMultiFile() { // @m:phase_multi_file_def
  // C11: a call into another file.
  const scaled = helperScale(6); // @m:call_helper
  return scaled; // @m:after_helper
}

function phaseSameLine() { // @m:phase_same_line_def
  // C12: three statements on one line.
  const x = 1; const y = x + 1; const z = x + y; // @m:same_line
  return z; // @m:after_same_line
}

function main() { // @m:main_def
  phaseStraightLine(); // @m:main_straight
  phaseCalls(); // @m:main_calls
  phaseNested(); // @m:main_nested
  phaseSiblings(); // @m:main_siblings
  phaseRecursion(); // @m:main_recursion
  phaseBranches(); // @m:main_branches
  phaseLoops(); // @m:main_loops
  phaseClosures(); // @m:main_closures
  phaseExceptions(); // @m:main_exceptions
  phaseMultiFile(); // @m:main_multi_file
  phaseSameLine(); // @m:main_same_line
  console.log("done"); // @m:main_last
}

main(); // @m:program_entry
