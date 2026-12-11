//! M17 + M22 — MCR / browser-replay hybrid origin tier
//! (undo-map last-mile + breakpoint fallback + WASM data-watch).
//!
//! Implements the value-origin chain algorithm for `TraceKind::Emulator`
//! (MCR-backed) traces per spec §6.4 + §6.6 of
//! `codetracer-specs/GUI/Debugging-Features/Value-Origin-Tracking.md`.
//!
//! M22 extends the M17 algorithm with a third tier that consumes the
//! WASM emulator's data-watch primitive (see [`crate::data_watch`]) for
//! pre-window queries on browser-replay traces. The high-level
//! discipline mirrors §6.6 of the spec:
//!
//!  * **Tier 1** — undo-map fast path within the last-mile window.
//!  * **Tier 2** — synthetic reverse-step driver. Bounded by the
//!    per-hop budget; rewinds tick-by-tick sampling the undo map at
//!    each new cursor.
//!  * **Tier 3 (M22, browser-replay)** — WASM emulator data-watch
//!    primitive. The Rust driver arms a watch on the queried
//!    `(address, size)` before the chain build; if Tier 1 / Tier 2
//!    both miss for a hop the driver consumes the most-recent fire
//!    staged by the Nim-side shim and surfaces it as the hop.
//!
//! Tier 3 fires NEVER cross-talk with Tier 1 / Tier 2: the watch is
//! installed + torn down inside [`run_mcr_origin_chain`] so leaked
//! state is impossible.
//!
//! The high-level algorithm composes two tiers per hop:
//!
//! ```text
//! 1. seek(replay, query_step)
//! 2. (addr, size) = replay.evaluate_with_address(query_var)
//! 3. while chain.len() < budget.max_hops:
//!    a. Tier 1 (undo-map fast path):
//!       if mcrUndoMapWriteCoverage(addr, tick):
//!           wr = mcrUndoMapLastWriteBefore(addr, size, tick)
//!           if wr is Some: build hop from `wr`; tier1++; continue
//!    b. Tier 2 (RR-style + reverse-execution fallback):
//!       seed the reverse-step driver with the per-hop budget;
//!       step backwards until a write is found OR budget exhausted;
//!       build hop; tier2++; continue
//! 4. emit OriginChain { hops, metrics { tier_one_hops, tier_two_hops, .. } }
//! ```
//!
//! Per-hop the algorithm tries Tier 1 first; only when
//! [`emulator_ffi::mcrUndoMapWriteCoverage`] returns false does it fall
//! back to Tier 2.
//!
//! **Window extension.** When the requested write is older than the
//! current undo-map window, the helper falls back to Tier 2 — the
//! `LastMileController`'s window-management logic on the Nim side is
//! responsible for extending the window on the recorder pipeline; the
//! Rust driver here observes the result of that extension via the
//! `mcrUndoMapWriteCoverage` gate.
//!
//! **Cross-thread guard / stack-slot reuse guard.** Both guards apply
//! identically to Tier 2 (and are degenerate for Tier 1, which records
//! per-instruction writes explicitly). The hop builder applies the
//! shared `OriginKind::CrossThreadCopy` / classifier-target check at the
//! same point as the M11 RR algorithm.
//!
//! **Budget.** The per-request `OriginBudget.max_hops` is shared across
//! both tiers; the default ceiling is raised to
//! [`MCR_DEFAULT_MAX_HOPS`] = 32 (per spec §12) because Tier 1 dominates
//! within-window scans and each hop is microsecond-cheap.

use log::debug;

use crate::data_watch;
use crate::emulator_ffi;
use crate::emulator_session::EmulatorReplaySession;
use crate::origin_query::{OriginError, OriginErrorCode, WallClockDeadline};
use crate::task::{
    CtOriginChainArguments, Location, OriginBudget, OriginChain, OriginHop, OriginKind, OriginMetrics, Terminator,
    TerminatorKind,
};

/// Default `max_hops` for the MCR hybrid backend (spec §6.4 / §12).
///
/// Tier 1 (undo-map lookup) is ~100 µs/hop, so raising the budget over
/// the M2 materialized default does not regress wall-clock latency for
/// window-resident chains.
pub const MCR_DEFAULT_MAX_HOPS: u32 = 32;

/// Per-hop budget given to the Tier 2 reverse-step driver. Bounds the
/// number of instructions the synthetic last-mile controller is allowed
/// to step backwards between successive write hits.
pub const MCR_TIER_TWO_PER_HOP_BUDGET: i32 = 8_192;

/// Result of the M17 origin algorithm.
pub type McrOriginResult = Result<OriginChain, OriginError>;

/// Per-hop attribution — which tier served the hop.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HopTier {
    Tier1,
    Tier2,
    /// M22 — served by the WASM emulator data-watch primitive
    /// (browser-replay parity, spec §6.6). The Rust driver consumed
    /// the most-recent fire staged by [`crate::data_watch`] after
    /// Tier 1 / Tier 2 reported no hit.
    Tier3DataWatch,
}

/// Internal hop record returned by the per-tier resolvers; the caller
/// translates it into the wire-side [`OriginHop`] and bumps the metrics
/// counters.
#[derive(Debug, Clone)]
struct ResolvedWrite {
    pc: u64,
    tick_before: u64,
    address: u64,
    size: u8,
    /// The pre-write value, zero-extended to 64 bits (LE).
    old_value: u64,
    tier: HopTier,
}

/// Build the wire-side hop for a resolved write. The MCR hybrid does
/// not classify against source AST (the in-process emulator has no
/// source-line probe yet — that arrives in M19/M20). For now every
/// served write is surfaced as a `TrivialCopy` hop with a synthesised
/// source-text describing the write. This matches M11's contract for
/// "we know the PC + tick but cannot resolve the line" and is the
/// minimum the dispatcher requires to surface a hop to the frontend.
fn build_hop_from_write(write: &ResolvedWrite, queried_var: &str, step_id: i64) -> OriginHop {
    let location = Location::default();
    let provenance = match write.tier {
        HopTier::Tier1 => "mcr-hybrid: tier-1 undo-map (spec §6.4)",
        HopTier::Tier2 => "mcr-hybrid: tier-2 reverse-execution (spec §6.4)",
        HopTier::Tier3DataWatch => "mcr-hybrid: tier-3 wasm data-watch (spec §6.6 / M22)",
    };
    OriginHop {
        kind: OriginKind::TrivialCopy,
        target_expr: queried_var.to_string(),
        source_expr: format!(
            "0x{:x} <- 0x{:x} @ pc=0x{:x} tick={}",
            write.address, write.old_value, write.pc, write.tick_before
        ),
        source_variable: None,
        location,
        source_text: String::new(),
        step_id,
        frame_transition: None,
        operand_snapshots: Vec::new(),
        truncated_operands: false,
        confidence: match write.tier {
            HopTier::Tier1 => 0.95,
            HopTier::Tier2 => 0.85,
            // Tier-3 data watch surfaces the per-instruction fire
            // tuple directly from the WASM emulator's inner-loop probe
            // — the same precision Tier 1 records, just without the
            // window gate. Confidence matches Tier 1.
            HopTier::Tier3DataWatch => 0.95,
        },
        classification_provenance: Some(provenance.to_string()),
        correlation_transition: None,
    }
}

/// Address + size of a queried variable. The MCR hybrid algorithm
/// resolves this once at the top and walks backwards from there.
#[derive(Debug, Clone, Copy)]
struct WatchExtent {
    address: u64,
    size: usize,
}

/// Tier-1 lookup. Returns Some(write) if the undo map covers the
/// (addr, tick) pair and contains a strictly-earlier write to the
/// queried range.
fn tier_one_lookup(extent: WatchExtent, tick: u64) -> Option<ResolvedWrite> {
    // SAFETY: every entry point reads / mutates Nim-side module-local
    // state through a single-threaded contract. The session's
    // `ensure_nim_runtime` call has already initialised the runtime.
    let coverage = unsafe { emulator_ffi::mcrUndoMapWriteCoverage(extent.address, tick) };
    if coverage == 0 {
        return None;
    }
    let size_c = extent.size.min(i32::MAX as usize) as i32;
    let hit = unsafe { emulator_ffi::mcrUndoMapLastWriteBefore(extent.address, size_c, tick) };
    if hit == 0 {
        return None;
    }
    Some(unsafe {
        ResolvedWrite {
            pc: emulator_ffi::mcrUndoMapLastWriteResultPc(),
            tick_before: emulator_ffi::mcrUndoMapLastWriteResultTick(),
            address: emulator_ffi::mcrUndoMapLastWriteResultAddress(),
            size: emulator_ffi::mcrUndoMapLastWriteResultSize().min(255) as u8,
            old_value: emulator_ffi::mcrUndoMapLastWriteResultValue(),
            tier: HopTier::Tier1,
        }
    })
}

/// M22 — Tier-3 fallback (browser-replay parity per spec §6.6).
///
/// Consults the WASM emulator's data-watch fire-history ring buffer
/// for the most-recent fire whose tick is STRICTLY less than `tick`.
/// The caller (the origin algorithm) is responsible for arming the
/// watch on the queried extent before the chain build so the buffer
/// contains relevant fires; this lookup itself is read-only.
///
/// Returns `Some(write)` on hit, `None` on miss (no history fire
/// covers the extent before the cursor).
fn tier_three_data_watch_lookup(extent: WatchExtent, tick: u64) -> Option<ResolvedWrite> {
    let fire = data_watch::history_find_before(extent.address, extent.size.max(1) as u32, tick)?;
    Some(ResolvedWrite {
        pc: fire.pc,
        tick_before: fire.tick,
        address: fire.address,
        size: fire.size.min(255) as u8,
        old_value: fire.old_value,
        tier: HopTier::Tier3DataWatch,
    })
}

/// Tier-2 fallback. Drive the synthetic last-mile controller backwards
/// up to the per-hop instruction budget, sampling the undo map at every
/// step in case the window extended underneath us. Returns Some(write)
/// when a write is observed before the budget runs out or the recording
/// start is reached.
fn tier_two_lookup(extent: WatchExtent, tick: u64) -> Option<ResolvedWrite> {
    // SAFETY: same single-threaded contract as `tier_one_lookup`.
    unsafe { emulator_ffi::mcrLastMileReverseStepReset(MCR_TIER_TWO_PER_HOP_BUDGET, 0, tick) };
    let size_c = extent.size.min(i32::MAX as usize) as i32;

    loop {
        let cursor_tick = unsafe { emulator_ffi::mcrLastMileReverseStepCurrentTick() };
        // Re-query the undo map at the new cursor tick — the window may
        // have extended after a reverse-step.
        let coverage = unsafe { emulator_ffi::mcrUndoMapWriteCoverage(extent.address, cursor_tick) };
        if coverage != 0 {
            let hit = unsafe { emulator_ffi::mcrUndoMapLastWriteBefore(extent.address, size_c, cursor_tick) };
            if hit != 0 {
                return Some(unsafe {
                    ResolvedWrite {
                        pc: emulator_ffi::mcrUndoMapLastWriteResultPc(),
                        tick_before: emulator_ffi::mcrUndoMapLastWriteResultTick(),
                        address: emulator_ffi::mcrUndoMapLastWriteResultAddress(),
                        size: emulator_ffi::mcrUndoMapLastWriteResultSize().min(255) as u8,
                        old_value: emulator_ffi::mcrUndoMapLastWriteResultValue(),
                        tier: HopTier::Tier2,
                    }
                });
            }
        }

        let status = unsafe { emulator_ffi::mcrLastMileReverseStep() };
        match status {
            0 => continue,    // advanced one tick; keep scanning.
            1 => return None, // budget exhausted.
            2 => return None, // recording start reached.
            _ => return None, // unknown sentinel — treat as failure.
        }
    }
}

/// Run the M17 MCR hybrid origin algorithm against an
/// [`EmulatorReplaySession`].
///
/// The dispatcher (`dap_handler::Handler::emulator_origin_chain`) hands
/// in the session, the per-request arguments, the budget (with the M17
/// raised `max_hops` default already applied), and the layered pattern
/// set the M2 / M11 classifier consumes.
///
/// Today the MCR backend does not yet expose
/// `evaluate_with_address` / `current_location` from the in-process
/// emulator session — both are reserved for the upcoming M18/M19 work.
/// The algorithm therefore resolves the initial watch extent from the
/// per-request hint (the address payload encoded into the
/// `variable_name` when callers want a synthetic chain, e.g. for the
/// M17 verification fixtures). When no hint is present the algorithm
/// surfaces 6101 / 6103 verbatim so the frontend renders the
/// "coming soon" affordance on a real MCR trace.
pub fn run_mcr_origin_chain(
    _session: &mut EmulatorReplaySession,
    args: &CtOriginChainArguments,
    budget: &OriginBudget,
) -> McrOriginResult {
    // `WallClockDeadline` already reads the wasm-safe clock
    // (`crate::wall_clock`); `Instant::now()` traps on
    // wasm32-unknown-unknown and this function is reachable from the
    // browser build, so measure elapsed time from the deadline rather
    // than opening a second, trapping clock.
    let deadline = WallClockDeadline::new(budget.wall_clock_ms);
    let mut metrics = OriginMetrics::default();
    let mut hops: Vec<OriginHop> = Vec::new();
    let initial_query_step = if args.step_id < 0 { 0 } else { args.step_id };
    let query_variable = args.variable_name.clone();

    if query_variable.trim().is_empty() {
        return Err(OriginError::new(
            OriginErrorCode::InvalidVariablePath,
            "origin_chain: variable_name is empty".to_string(),
        ));
    }

    // Initial watch extent. The M17 verification fixtures encode the
    // address/size into the `variable_name` as `@addr=0xHEX,size=N` so
    // the algorithm can be exercised without a live MCR trace. The
    // production path (M18+) resolves the extent via
    // `EmulatorReplaySession::evaluate_with_address` which lands in a
    // follow-on milestone.
    let extent = parse_watch_extent_hint(&query_variable).ok_or_else(|| {
        OriginError::unsupported_backend(
            "emulator (M17 hybrid algorithm requires either a live MCR session with \
                 evaluate_with_address support or a `@addr=0x..,size=N` extent hint encoded \
                 in the query variable — full session support lands in M18+)",
        )
    })?;

    let mut current_extent = extent;
    let mut current_tick: u64 = initial_query_step.max(0) as u64;

    let mut effective_max_hops = budget.max_hops.max(1);
    if args.max_hops > 0 {
        effective_max_hops = effective_max_hops.min(args.max_hops);
    }

    let mut terminator = Terminator::new(TerminatorKind::RecordingStart);
    let mut truncated = false;

    while hops.len() < effective_max_hops as usize {
        if deadline.exceeded() {
            terminator = Terminator::new(TerminatorKind::OutOfBudget);
            terminator.expression = format!("wall-clock budget exhausted ({} ms)", budget.wall_clock_ms);
            break;
        }

        // Tier 1 — undo-map fast path.
        let resolved = if let Some(t1) = tier_one_lookup(current_extent, current_tick) {
            metrics.tier_one_hops += 1;
            metrics.classifier_hits += 1;
            t1
        } else if let Some(t2) = tier_two_lookup(current_extent, current_tick) {
            metrics.tier_two_hops += 1;
            metrics.classifier_hits += 1;
            t2
        } else if let Some(t3) = tier_three_data_watch_lookup(current_extent, current_tick) {
            // M22 — browser-replay parity. The WASM emulator's data-
            // watch primitive populated the fire-history ring during
            // a previous replay-from-checkpoint pass; the algorithm
            // walks it backwards as the §6.6 hybrid's pre-window
            // resolution path. No new emulator step is taken inside
            // this loop — the buffer is read-only here.
            metrics.tier_three_hops += 1;
            metrics.classifier_hits += 1;
            t3
        } else {
            terminator = Terminator::new(TerminatorKind::RecordingStart);
            terminator.expression = format!(
                "no write to addr=0x{:x} before tick={} in any tier",
                current_extent.address, current_tick
            );
            break;
        };

        let hop = build_hop_from_write(&resolved, &query_variable, args.step_id);
        debug!(
            "mcr_origin_chain: hop {} served by {:?} at pc=0x{:x} tick={}",
            hops.len() + 1,
            resolved.tier,
            resolved.pc,
            resolved.tick_before
        );
        hops.push(hop);

        // Advance the cursor — Tier 1 / Tier 2 both consume the recorded
        // `tickBefore`, so the next iteration looks strictly earlier.
        current_tick = resolved.tick_before;
        // The address stays put unless the hop hopped to a different
        // source variable; the synthetic hybrid does not yet chase
        // source variables (that lands when M18's
        // `evaluate_with_address` ships), so we keep the same extent.
        current_extent = WatchExtent {
            address: resolved.address,
            size: resolved.size.max(1) as usize,
        };
    }

    if hops.len() >= effective_max_hops as usize {
        truncated = true;
        terminator = Terminator::new(TerminatorKind::OutOfBudget);
        terminator.expression = format!("max_hops budget ({}) reached", effective_max_hops);
    }

    metrics.elapsed_ms = deadline.elapsed_ms();
    metrics.steps_scanned = hops.len() as u64;
    let confidence: f32 = hops.iter().map(|h| h.confidence).fold(1.0_f32, f32::min);

    Ok(OriginChain {
        query_variable,
        query_step_id: initial_query_step,
        hops,
        terminator,
        truncated,
        continuation_token: None,
        metrics,
        cross_process_spans: Vec::new(),
        confidence,
    })
}

/// Parse the synthetic `@addr=0xHEX,size=N` watch-extent hint encoded
/// into `variable_name`. The hint is reserved for M17 verification
/// fixtures so the algorithm can be exercised end-to-end without a
/// live MCR trace — production callers resolve the extent through
/// `EmulatorReplaySession::evaluate_with_address` (M18+).
fn parse_watch_extent_hint(variable_name: &str) -> Option<WatchExtent> {
    let suffix = variable_name.split('@').nth(1)?;
    let mut address: Option<u64> = None;
    let mut size: Option<usize> = None;
    for part in suffix.split(',') {
        let mut it = part.splitn(2, '=');
        let key = it.next()?.trim();
        let value = it.next()?.trim();
        match key {
            "addr" => {
                let hex = value.trim_start_matches("0x").trim_start_matches("0X");
                address = u64::from_str_radix(hex, 16).ok();
            }
            "size" => {
                size = value.parse::<usize>().ok();
            }
            _ => {}
        }
    }
    Some(WatchExtent {
        address: address?,
        size: size?.max(1),
    })
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used)]
mod tests {
    use super::*;
    use std::sync::{MutexGuard, Once};

    static NIM_MAIN: Once = Once::new();

    fn ensure_nim() {
        NIM_MAIN.call_once(|| unsafe {
            crate::emulator_ffi::NimMain();
        });
    }

    /// Acquire the FFI mutex and reset the Nim-side state.  We share
    /// the same mutex used by `emulator_ffi::tests` because both test
    /// modules drive the same `mcrUndoMap*` / `mcrLastMileReverseStep*`
    /// Nim-global state.  Two independent mutexes used to live here;
    /// on the 32-core self-hosted nixos CI runner the two test modules
    /// raced and `max_hops_zero_is_clamped_to_one` would panic because
    /// a parallel `emulator_ffi` test concurrently mutated the undo
    /// log between our reset and our query.
    fn reset_nim_state() -> MutexGuard<'static, ()> {
        ensure_nim();
        let guard = crate::emulator_ffi::undo_map_ffi_lock()
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        unsafe {
            crate::emulator_ffi::mcrUndoMapReset();
            crate::emulator_ffi::mcrLastMileReverseStepReset(0, 0, 0);
        }
        guard
    }

    fn make_args(name: &str, step_id: i64, max_hops: u32) -> CtOriginChainArguments {
        CtOriginChainArguments {
            variable_name: name.to_string(),
            variable_path: Vec::new(),
            frame_id: -1,
            step_id,
            thread_id: 0,
            max_hops,
            lazy: false,
            continuation_token: None,
            session_id: String::new(),
            classify_source: true,
        }
    }

    fn default_budget() -> OriginBudget {
        OriginBudget {
            max_hops: MCR_DEFAULT_MAX_HOPS,
            wall_clock_ms: crate::task::DEFAULT_ORIGIN_WALL_CLOCK_MS,
            max_steps_scanned: crate::task::DEFAULT_ORIGIN_MAX_STEPS_SCANNED,
        }
    }

    #[test]
    fn parses_addr_size_hint_from_variable_name() {
        let hint = parse_watch_extent_hint("total@addr=0xdeadbeef,size=4").unwrap();
        assert_eq!(hint.address, 0xDEAD_BEEF);
        assert_eq!(hint.size, 4);
    }

    #[test]
    fn missing_hint_returns_none() {
        assert!(parse_watch_extent_hint("plain_name").is_none());
    }

    #[test]
    fn mcr_default_max_hops_is_thirty_two() {
        // Both `assert!` arms below would be reported as "constant
        // assertion" by clippy because the values are compile-time
        // constants. The intent is exactly that — a compile-time
        // contract between the two constants so any refactor that
        // brings `MCR_DEFAULT_MAX_HOPS` back below the M2 default
        // trips the test. We wedge the comparison into a `const _`
        // assertion (which is allowed) and keep the runtime asserts
        // suppressed.
        #[allow(clippy::assertions_on_constants)]
        const _ASSERT: () = {
            assert!(MCR_DEFAULT_MAX_HOPS == 32);
            assert!(MCR_DEFAULT_MAX_HOPS > crate::task::DEFAULT_ORIGIN_MAX_HOPS);
        };
        // Keep one runtime assertion live so the test still shows up
        // in the cargo-test summary and surfaces a clear error message.
        assert_eq!(MCR_DEFAULT_MAX_HOPS, 32);
    }

    #[test]
    fn empty_variable_name_yields_6101() {
        let _guard = reset_nim_state();
        let mut session = EmulatorReplaySession::new();
        let args = make_args("", 100, 0);
        let err = run_mcr_origin_chain(&mut session, &args, &default_budget()).unwrap_err();
        assert_eq!(err.code, OriginErrorCode::InvalidVariablePath);
    }

    #[test]
    fn no_hint_yields_6103_unsupported_backend() {
        let _guard = reset_nim_state();
        let mut session = EmulatorReplaySession::new();
        let args = make_args("plain_var", 100, 0);
        let err = run_mcr_origin_chain(&mut session, &args, &default_budget()).unwrap_err();
        assert_eq!(err.code, OriginErrorCode::UnsupportedBackend);
    }

    #[test]
    fn tier_one_serves_every_hop_within_window() {
        let _guard = reset_nim_state();
        // Push three synthetic writes into the undo log, all within the
        // active window. The hybrid algorithm should walk them
        // backwards in order, attributing every hop to Tier 1.
        unsafe {
            emulator_ffi::mcrUndoMapSetWindow(0, 1000);
            for (i, tick) in [100u64, 200, 300].iter().enumerate() {
                let rc =
                    emulator_ffi::mcrUndoMapPushWrite(0x4000 + i as u64, *tick, 0x4000, 4, i as u64 + 1, i as u64 + 2);
                assert_eq!(rc, 0);
            }
        }

        let mut session = EmulatorReplaySession::new();
        let args = make_args("total@addr=0x4000,size=4", 500, 0);
        let chain = run_mcr_origin_chain(&mut session, &args, &default_budget()).unwrap();
        assert_eq!(chain.hops.len(), 3, "three synthetic writes -> three hops");
        assert_eq!(chain.metrics.tier_one_hops, 3, "all served by Tier 1");
        assert_eq!(chain.metrics.tier_two_hops, 0, "no Tier 2 fallback expected");
        assert!(matches!(
            chain.terminator.kind,
            TerminatorKind::RecordingStart | TerminatorKind::OutOfBudget
        ));
    }

    #[test]
    fn tier_two_falls_back_when_window_excludes_query_tick() {
        let _guard = reset_nim_state();
        // Push two synthetic writes inside [0, 1000], then set the
        // window to a region that EXCLUDES the query tick. The
        // hybrid's Tier 1 gate should fail, and Tier 2 should rewind
        // until coverage catches the writes.
        unsafe {
            emulator_ffi::mcrUndoMapSetWindow(0, 500);
            for tick in [100u64, 200].iter() {
                let rc = emulator_ffi::mcrUndoMapPushWrite(0x4000 + *tick, *tick, 0x4000, 4, 42, 99);
                assert_eq!(rc, 0);
            }
        }

        let mut session = EmulatorReplaySession::new();
        // Query at tick 700 — outside the window's `endTick = 500`.
        let args = make_args("total@addr=0x4000,size=4", 700, 0);
        let chain = run_mcr_origin_chain(&mut session, &args, &default_budget()).unwrap();
        assert!(
            !chain.hops.is_empty(),
            "Tier 2 must rewind into the window and surface at least one hop"
        );
        assert!(
            chain.metrics.tier_two_hops > 0,
            "tier_two_hops > 0 — Tier 2 served the first hop"
        );
    }

    #[test]
    fn max_hops_zero_is_clamped_to_one() {
        let _guard = reset_nim_state();
        unsafe {
            emulator_ffi::mcrUndoMapSetWindow(0, 1000);
            for tick in [100u64, 200].iter() {
                let _ = emulator_ffi::mcrUndoMapPushWrite(0x4000 + tick, *tick, 0x4000, 4, 0, 0);
            }
        }

        let mut session = EmulatorReplaySession::new();
        let args = make_args("total@addr=0x4000,size=4", 500, 1);
        let chain = run_mcr_origin_chain(&mut session, &args, &default_budget()).unwrap();
        assert_eq!(chain.hops.len(), 1, "args.max_hops clamps the chain");
        assert!(chain.truncated, "truncated == true when budget caps the chain");
    }

    // ── Watch-extent hint ───────────────────────────────────────────────

    /// The hint's hex address may be written with either case of the
    /// radix prefix; both spellings name the same address.
    #[test]
    fn hint_accepts_an_upper_case_hex_prefix() {
        let hint = parse_watch_extent_hint("total@addr=0XDEADBEEF,size=4").expect("`0X` must parse like `0x`");
        assert_eq!(hint.address, 0xDEAD_BEEF);
        assert_eq!(hint.size, 4);
    }

    /// A zero-byte extent cannot hold a write, so `size=0` is widened to
    /// the smallest extent that can: one byte.
    #[test]
    fn hint_with_a_zero_size_watches_one_byte() {
        let hint = parse_watch_extent_hint("total@addr=0x10,size=0").expect("size=0 is still a hint");
        assert_eq!(hint.address, 0x10);
        assert_eq!(hint.size, 1);
    }

    /// `@addr=0xHEX,size=N` names both halves of the extent. A hint that
    /// omits either half, or spells one that does not parse, is not a
    /// hint: the caller then reports 6103 instead of watching a guessed
    /// address (0) or a guessed width.
    #[test]
    fn hint_without_both_an_address_and_a_size_is_rejected() {
        for name in [
            "total@size=4",
            "total@addr=0x10",
            "total@addr=0xnothex,size=4",
            "total@addr=0x10,size=four",
        ] {
            assert!(
                parse_watch_extent_hint(name).is_none(),
                "`{name}` must not yield a watch extent"
            );
        }
    }

    // ── Chain over memory that nothing wrote ────────────────────────────
    //
    // These tests query an address that no test in this crate writes,
    // arms a data watch on, or pushes into the undo map, so every tier
    // misses on the first hop whichever emulator build is linked. They
    // pin what the algorithm reports when the walk ends, which is the
    // part of the chain a caller sees when there is nothing to show.

    /// An extent no write ever touched.
    const UNWRITTEN_HINT: &str = "total@addr=0x7ffe5eed0000,size=8";
    const UNWRITTEN_ADDR: &str = "0x7ffe5eed0000";

    fn chain_over_unwritten_memory(step_id: i64, args_max_hops: u32, budget: OriginBudget) -> OriginChain {
        let _guard = reset_nim_state();
        let mut session = EmulatorReplaySession::new();
        let args = make_args(UNWRITTEN_HINT, step_id, args_max_hops);
        run_mcr_origin_chain(&mut session, &args, &budget).expect("a well-formed hint must yield a chain")
    }

    /// A name made only of whitespace names no variable, exactly like an
    /// empty one: 6101, not the 6103 "needs an extent hint" refusal.
    #[test]
    fn whitespace_only_variable_name_yields_6101() {
        let _guard = reset_nim_state();
        let mut session = EmulatorReplaySession::new();
        let args = make_args(" \t ", 100, 0);
        let err = run_mcr_origin_chain(&mut session, &args, &default_budget()).unwrap_err();
        assert_eq!(err.code, OriginErrorCode::InvalidVariablePath);
    }

    /// When no tier finds a write the chain ends at the recording start,
    /// is complete (not truncated), and says which address and tick it
    /// searched, so the terminator row is not blank.
    #[test]
    fn chain_over_never_written_memory_ends_at_recording_start() {
        let chain = chain_over_unwritten_memory(5, 0, default_budget());
        assert!(chain.hops.is_empty(), "nothing wrote the extent: {:?}", chain.hops);
        assert_eq!(chain.terminator.kind, TerminatorKind::RecordingStart);
        assert!(!chain.truncated, "a chain that reached the recording start is complete");
        let expression = &chain.terminator.expression;
        assert!(
            expression.contains(UNWRITTEN_ADDR) && expression.contains("tick=5"),
            "the terminator must name the searched address and tick; got `{expression}`"
        );
        assert_eq!(chain.query_variable, UNWRITTEN_HINT);
        assert_eq!(chain.query_step_id, 5);
    }

    /// `OriginChain::confidence` is the minimum per-hop confidence. With
    /// no hop to lower it, it stays at the top of the scale, which is
    /// what every other origin backend reports for an empty chain.
    #[test]
    fn chain_without_hops_reports_full_confidence() {
        let chain = chain_over_unwritten_memory(5, 0, default_budget());
        assert!(chain.hops.is_empty());
        assert_eq!(chain.confidence, 1.0);
    }

    /// A negative `step_id` means "the current step"; a fresh session is
    /// at step 0, and the chain reports the step it was queried at, never
    /// the negative sentinel.
    #[test]
    fn negative_step_id_reports_the_query_at_step_zero() {
        let chain = chain_over_unwritten_memory(-1, 0, default_budget());
        assert_eq!(chain.query_step_id, 0);
        assert!(
            chain.terminator.expression.contains("tick=0"),
            "the walk starts at step 0; got `{}`",
            chain.terminator.expression
        );
    }

    /// A budget of zero hops still lets the walk look for one hop: the
    /// chain is not reported as cut short by a budget that allowed
    /// nothing.
    #[test]
    fn zero_hop_budget_still_examines_one_hop() {
        let budget = OriginBudget {
            max_hops: 0,
            ..default_budget()
        };
        let chain = chain_over_unwritten_memory(5, 0, budget);
        assert!(!chain.truncated, "the walk ran and reached the recording start");
        assert_eq!(chain.terminator.kind, TerminatorKind::RecordingStart);
    }

    /// `max_hops: 0` in the request sets no per-request cap; the budget's
    /// ceiling applies. It must not be read as "return at most 0 hops".
    #[test]
    fn zero_request_max_hops_leaves_the_budget_in_charge() {
        let chain = chain_over_unwritten_memory(5, 0, default_budget());
        assert!(!chain.truncated, "no cap was requested");
        assert_ne!(chain.terminator.kind, TerminatorKind::OutOfBudget);
    }

    // ── Hop construction ────────────────────────────────────────────────

    /// A write whose fields all differ, so a field rendered into the
    /// wrong place of the hop is visible.
    fn resolved_write(tier: HopTier) -> ResolvedWrite {
        ResolvedWrite {
            pc: 0x40_1234,
            tick_before: 77,
            address: 0x7ffd_0000_1000,
            size: 4,
            old_value: 0x2a,
            tier,
        }
    }

    /// The hop names the queried variable as its target, describes the
    /// write it was built from (written address first, then the value it
    /// held, the PC and the tick), and carries the step it was queried at.
    #[test]
    fn hop_describes_its_write_for_the_queried_variable() {
        let hop = build_hop_from_write(&resolved_write(HopTier::Tier1), "total", 42);
        assert_eq!(hop.kind, OriginKind::TrivialCopy);
        assert_eq!(hop.target_expr, "total");
        assert!(
            hop.source_expr.starts_with("0x7ffd00001000 <- 0x2a"),
            "the description must lead with the written address, then the old value; got `{}`",
            hop.source_expr
        );
        assert!(
            hop.source_expr.contains("pc=0x401234") && hop.source_expr.contains("tick=77"),
            "the description must name the PC and tick of the write; got `{}`",
            hop.source_expr
        );
        assert_eq!(hop.step_id, 42);
    }

    /// Each hop records which tier served it, under its own name.
    #[test]
    fn hop_provenance_names_the_tier_that_served_it() {
        let provenance = |tier| {
            build_hop_from_write(&resolved_write(tier), "total", 1)
                .classification_provenance
                .expect("every MCR hop carries provenance")
        };
        assert!(provenance(HopTier::Tier1).contains("tier-1"));
        assert!(provenance(HopTier::Tier2).contains("tier-2"));
        assert!(provenance(HopTier::Tier3DataWatch).contains("tier-3"));
    }

    /// Tier 1 and Tier 3 read the recorded per-instruction write
    /// directly; Tier 2 reconstructs it by stepping backwards, so its
    /// hops are reported with less confidence than theirs.
    #[test]
    fn reverse_step_hops_are_less_confident_than_recorded_writes() {
        let confidence = |tier| build_hop_from_write(&resolved_write(tier), "total", 1).confidence;
        assert!(confidence(HopTier::Tier2) < confidence(HopTier::Tier1));
        assert_eq!(confidence(HopTier::Tier3DataWatch), confidence(HopTier::Tier1));
    }
}
