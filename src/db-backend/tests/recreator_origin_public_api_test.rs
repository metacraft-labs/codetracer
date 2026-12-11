#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]
//! `db_backend::recreator_origin` through its public API, in-process: the
//! per-hop cap ([`HopReissueCap`]) and what `run_rr_origin_chain` decides
//! before its replay has answered anything.
//!
//! The session here never starts its replay worker. Every replay query it is
//! asked fails at once ("the replay worker is not connected"), and nothing is
//! spawned or written. The requests ask at the current step (`stepId` -1),
//! which keeps the walk away from the materialization gate, the one call on
//! this path that would start a worker. What the walk does once a replay
//! answers is covered by the scripted-worker tests in
//! `src/recreator_session.rs` and end to end by `tests/origin_rr_dap_test.rs`
//! (rr hosts).

use std::path::PathBuf;

use db_backend::expr_loader::ExprLoader;
use db_backend::origin_query::{OriginError, OriginErrorCode};
use db_backend::recreator_origin::{
    HopReissueCap, RR_PER_HOP_MIN_REISSUES, RR_PER_HOP_WALL_CLOCK_MS, run_rr_origin_chain,
};
use db_backend::recreator_session::{RecreatorArgs, RecreatorReplaySession};
use db_backend::task::{CoreTrace, CtOriginChainArguments, OriginBudget};
use origin_classifier::PatternSet;

/// A session whose replay worker was never started (and never will be: no
/// query below reaches the code that starts one).
fn session_without_a_worker() -> RecreatorReplaySession {
    RecreatorReplaySession::new(
        "recreator-origin-api-test",
        0,
        RecreatorArgs {
            worker_exe: PathBuf::from("/nonexistent/ct-native-replay"),
            rr_trace_folder: PathBuf::from("/nonexistent/trace"),
            ..RecreatorArgs::default()
        },
    )
}

/// The error `run_rr_origin_chain` returns for `variable_name`, asked at the
/// current step of a session without a worker.
fn refusal_for(variable_name: &str) -> OriginError {
    let mut session = session_without_a_worker();
    let mut expr_loader = ExprLoader::new(CoreTrace::default());
    let patterns = PatternSet::built_in();
    let args = CtOriginChainArguments {
        variable_name: variable_name.to_string(),
        step_id: -1,
        ..CtOriginChainArguments::default()
    };
    run_rr_origin_chain(
        &mut session,
        &args,
        &OriginBudget::default(),
        &mut expr_loader,
        &patterns,
        None,
    )
    .expect_err("a replay that was never started cannot answer an origin query")
}

/// The per-hop cap is measured against the SLOWEST reverse continue the hop
/// has issued (see [`HopReissueCap`]), so a fast continue after a slow one
/// does not take back the time the slow one earned.
#[test]
fn the_per_hop_cap_follows_the_slowest_reverse_continue_not_the_latest() {
    // The slow continue earns a cap above the 1,500 ms wall-clock value
    // (1,200 x 8 = 9,600 ms); the fast one alone would not (100 x 8 = 800 ms),
    // so a cap that followed the latest continue falls back to 1,500 ms.
    let slow_ms: u64 = 1_200;
    let fast_ms: u64 = 100;
    assert!(slow_ms * RR_PER_HOP_MIN_REISSUES > u64::from(RR_PER_HOP_WALL_CLOCK_MS));
    assert!(fast_ms * RR_PER_HOP_MIN_REISSUES < u64::from(RR_PER_HOP_WALL_CLOCK_MS));

    let mut cap = HopReissueCap::new(RR_PER_HOP_WALL_CLOCK_MS);
    cap.record_reverse_continue(slow_ms);
    cap.record_reverse_continue(fast_ms);
    assert_eq!(
        cap.effective_cap_ms(),
        slow_ms * RR_PER_HOP_MIN_REISSUES,
        "a fast reverse continue after a slow one must not shrink the cap back to the wall-clock value"
    );
    let past_the_wall_clock_value = u64::from(RR_PER_HOP_WALL_CLOCK_MS) + 500;
    assert!(
        cap.allows_reissue(past_the_wall_clock_value),
        "the hop keeps the time the slow reverse continue earned it"
    );

    // The order the reverse continues come in does not matter.
    let mut cap = HopReissueCap::new(RR_PER_HOP_WALL_CLOCK_MS);
    cap.record_reverse_continue(fast_ms);
    cap.record_reverse_continue(slow_ms);
    assert_eq!(cap.effective_cap_ms(), slow_ms * RR_PER_HOP_MIN_REISSUES);
}

/// A blank variable name has no origin: it is refused (6101) as an empty
/// name, not sent to the replay to resolve. In this session both paths end
/// in 6101, so the test checks which refusal it is.
#[test]
fn a_blank_variable_name_is_refused_before_the_replay_is_asked() {
    for blank in ["", "   ", "\t"] {
        let err = refusal_for(blank);
        assert_eq!(err.code, OriginErrorCode::InvalidVariablePath, "{blank:?}: {err:?}");
        assert!(
            err.message.contains("variable_name is empty"),
            "{blank:?} must be refused as an empty name, not sent to the replay to resolve: {err:?}"
        );
    }
}

/// A named variable is resolved through the replay (`EvaluateWithAddress`,
/// the first step of the walk in the module docs). The replay here cannot
/// answer, so the walk fails, and it fails there.
#[test]
fn a_named_variable_is_resolved_through_the_replay() {
    let err = refusal_for("x");
    assert_eq!(err.code, OriginErrorCode::InvalidVariablePath, "{err:?}");
    assert!(
        err.message.contains("EvaluateWithAddress(`x`)"),
        "the walk asks the replay for `x`'s storage: {err:?}"
    );
    assert!(
        !err.message.contains("variable_name is empty"),
        "`x` is not an empty name: {err:?}"
    );
}
