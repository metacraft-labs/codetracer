//! The values beside Move code are those of the loop pass the debugger is in.
//!
//! # The defect
//!
//! The expression loader chose a file's language by its extension and did not
//! know `.move` (nor `.cdc`). Such a file was read with the Rust grammar and
//! the node names of no language, so no loop was ever registered. The flow the
//! replay server sent then had no loop: every pass of a `while` stood in the
//! one table of the code outside loops, and the editor, which chooses a
//! line's step through the pass of its loop, showed another pass's value.
//!
//! # What is compared with what
//!
//! A real `sui replay` trace, recorded by the Move recorder and opened by the
//! real DAP server. The expected values come from the recorded transaction:
//! four validators with stakes 5000, 2500, 1500 and 1000, so the total after
//! each pass of `sum_stakes` is known without reading the recording.
//!
//! # No mocks
//!
//! The recording is committed (`fixtures/move/vault_payout`, with the source
//! the recorder kept in `files/`), so the test needs no recorder and no
//! network.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

mod test_harness;

use std::path::{Path, PathBuf};
use std::time::Duration;

use db_backend::dap::DapMessage;
use db_backend::task::{CtLoadFlowArguments, FlowMode};
use serde_json::Value;
use test_harness::DapStdioTestClient;

const SOURCE: &str = "/tmp/ct-film-vault/move_pkg/sources/vault_payout.move";

/// Stops at `line` for the `hit`th time and returns the stop's tick with the
/// flow of the call it is in.
fn flow_at(line: u32, hit: u32) -> (i64, Value) {
    let trace = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/move/vault_payout");
    let mut client = DapStdioTestClient::start().expect("start the DAP server");
    client
        .initialize_and_launch_trace(&trace)
        .expect("launch the recording");
    client
        .set_breakpoint(Path::new(SOURCE), line)
        .expect("set the breakpoint");
    let mut location = client.continue_to_breakpoint().expect("reach the breakpoint");
    for _ in 1..hit {
        location = client.continue_to_breakpoint().expect("reach the breakpoint again");
    }
    assert_eq!(location.line, i64::from(line));
    let tick = location.rr_ticks.0;
    let arguments = CtLoadFlowArguments {
        flow_mode: FlowMode::Call,
        location,
    };
    client
        .send_request("ct/load-flow", serde_json::to_value(arguments).unwrap())
        .expect("ask for the flow");
    let answer = client
        .read_until_event_msg("ct/updated-flow", Duration::from_secs(30))
        .expect("the flow");
    let DapMessage::Event(event) = answer else {
        panic!("expected an event, got {answer:?}");
    };
    (tick, event.body["viewUpdates"][0].clone())
}

/// The position in `loops` of the loop whose header is on line `first`.
fn loop_at(flow: &Value, first: i64) -> usize {
    flow["loops"]
        .as_array()
        .expect("loops")
        .iter()
        .position(|l| l["first"].as_i64() == Some(first))
        .unwrap_or_else(|| panic!("the flow has no loop at line {first}: {}", flow["loops"]))
}

/// The step a pass of a loop holds for `line`.
fn step_of(flow: &Value, loop_index: usize, pass: usize, line: i64) -> Option<&Value> {
    let step = flow["loopIterationSteps"][loop_index][pass]["table"][line.to_string()].as_u64()?;
    let step = &flow["steps"][usize::try_from(step).unwrap()];
    assert_eq!(
        step["position"].as_i64(),
        Some(line),
        "the table names a step of another line"
    );
    Some(step)
}

/// What the step's line assigned to `name`.
fn value(step: &Value, name: &str) -> i64 {
    [&step["afterValues"][name], &step["beforeValues"][name]]
        .iter()
        .find_map(|v| v["i"].as_str())
        .unwrap_or_else(|| panic!("no value of {name} in {step}"))
        .parse()
        .expect("a number")
}

/// The pass the debugger's tick lies in.
fn pass_at(flow: &Value, loop_index: usize, tick: i64) -> usize {
    flow["loops"][loop_index]["rrTicksForIterations"]
        .as_array()
        .expect("the ticks the passes begin at")
        .iter()
        .rposition(|began| began.as_i64().unwrap() <= tick)
        .expect("a pass that has begun")
}

#[test]
fn each_pass_of_a_move_while_loop_holds_its_own_values() {
    // The third time on `total = total + positions[i].stake;`.
    let (tick, flow) = flow_at(38, 3);
    let sum = loop_at(&flow, 37);
    assert_eq!(flow["loops"][sum]["last"].as_i64(), Some(40));
    for (pass, total) in [5000, 7500, 9000, 10_000].into_iter().enumerate() {
        let add = step_of(&flow, sum, pass, 38).unwrap_or_else(|| panic!("pass {pass} ran line 38"));
        let next = step_of(&flow, sum, pass, 39).unwrap_or_else(|| panic!("pass {pass} ran line 39"));
        assert_eq!(value(add, "total"), total, "total after pass {pass}");
        assert!(
            add["afterValues"].get("i").is_none(),
            "line 38 reads `i`; what line 39 makes of it is not its value: {add}"
        );
        assert_eq!(
            value(next, "i"),
            i64::try_from(pass).unwrap() + 1,
            "i after pass {pass}"
        );
    }
    assert_eq!(pass_at(&flow, sum, tick), 2, "the stop is in the third pass");
}

/// The body of this loop calls functions, spreads a statement over lines
/// 78..80 and holds an `if` on one line.
#[test]
fn a_move_loop_with_calls_and_long_statements_keeps_its_passes() {
    let (tick, flow) = flow_at(74, 2);
    let settle = loop_at(&flow, 66);
    for (pass, stake) in [5000, 2500, 1500, 1000].into_iter().enumerate() {
        for line in [67, 68, 69, 70, 71, 72, 74, 75, 76, 81] {
            let step = step_of(&flow, settle, pass, line).unwrap_or_else(|| panic!("pass {pass} ran line {line}"));
            assert_eq!(step["iteration"].as_u64(), Some(pass as u64), "line {line}");
        }
        let read = step_of(&flow, settle, pass, 69).unwrap();
        assert_eq!(value(read, "stake"), stake, "stake in pass {pass}");
        let next = step_of(&flow, settle, pass, 81).unwrap();
        assert_eq!(
            value(next, "i"),
            i64::try_from(pass).unwrap() + 1,
            "i after pass {pass}"
        );
    }
    assert_eq!(pass_at(&flow, settle, tick), 1, "the stop is in the second pass");
}
