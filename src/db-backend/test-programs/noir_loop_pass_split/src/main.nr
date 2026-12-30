// A loop whose pass contains a call over several lines.
//
// Driven by `tests/flow_loop_pass_split_test.rs`, which finds the case by the
// `// case:`, `// loop:` and `// stop:` markers below.

unconstrained fn main(n: u32) -> pub u32 { // case: nr_for
    let mut total: u32 = 0;
    for i in 0..n { // loop: nr_for
        let base = i * 10; // stop: nr_for
        total = larger(
            base,
            total + 1,
        );
    }
    total
}

fn larger(a: u32, b: u32) -> u32 {
    if a > b { a } else { b }
}
