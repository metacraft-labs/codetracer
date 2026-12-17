// Call-entry frame attribution probe for the debugger's Step Over and
// Reverse Step Over motions. A three-deep call chain, called twice from
// the top level, so every call site has a caller line before and after it.
// The trailing marker comments name the lines the motion tests assert on; the
// tests read them from this file instead of hard-coding line numbers.

function inner(value) { // @m:inner_def
  return value * 2; // @m:inner_body
}

function middle(value) { // @m:middle_def
  const doubled = inner(value); // @m:middle_call
  return doubled + 1; // @m:middle_after
}

function outer(value) { // @m:outer_def
  const result = middle(value); // @m:outer_call
  return result + 100; // @m:outer_after
}

const first = outer(3); // @m:top_call
const second = outer(4); // @m:top_after
console.log(first + second); // @m:top_print
