//! What a DAP client set on a task thread, kept so that a reload of the same
//! trace sets it again.
//!
//! # Why
//!
//! A task thread (`dap_server::task_thread`) serves its requests from a
//! session that a `launch` loads. Some launches load it again, replacing the
//! session with a fresh one: the relaunch the refusals ask for after a handler
//! panic poisoned the thread (`dap_server::run_answering_panics`), and a
//! launch that carries a `restoreLocation`. The fresh session holds nothing of
//! what the client had set on the old one: its breakpoints and watchpoints
//! (the `stable` thread), its tracepoints, their results and which of them it
//! switched off (the `tracepoint` thread). The client is not told. A DAP
//! client sends its breakpoints at configuration time, not after every
//! `launch`, and goes on showing them, so a `continue` after the reload ran
//! past a breakpoint the client still showed.
//!
//! # What is kept
//!
//! The requests that set something, each one once it has succeeded, in the
//! order the thread served them. A reload of the same target sends them to
//! the new session again, in that order, so the new session ends up where the
//! client's requests had left the old one. [`ClientSettings::note`] decides:
//!
//! * `setBreakpoints` replaces the breakpoints of one source (the DAP's
//!   replace semantics), so a newer one for the same source, in the same
//!   trace of the session, takes the kept one's place. It goes to the end
//!   rather than into the old one's slot: `setBreakpoints` also clears every
//!   logpoint the replay engine holds (`Handler::clear_tracepoints_for_source`),
//!   so which logpoints survive depends on which request came last.
//! * `setDataBreakpoints` replaces the whole watchpoint set of a trace: only
//!   the newest is kept.
//! * `ct/setup-trace-session`, `ct/tracepoint-toggle` and
//!   `ct/tracepoint-delete` are kept as they come. A toggle flips, so no one
//!   of them stands for another.
//! * `ct/run-tracepoints` makes its tracepoints' tables and fills them with a
//!   sweep over the trace. A newer run that names every tracepoint an older
//!   run named computes all their results again, so the older run is kept as
//!   the `ct/setup-trace-session` it starts with: its tables are still made,
//!   in the same order, but only the newest run sweeps.
//! * A kept `ct/setup-trace-session` whose tables the kept requests before
//!   it already make is dropped: making a table that exists does nothing.
//!   With the rule above, a client that runs the same tracepoints again and
//!   again keeps a record of one run, not one entry per run.
//!
//! A refused request is not kept: the client was told it did not take
//! effect. A launch of another trace or program starts an empty record.
//!
//! # Decisions (2026-12-13)
//!
//! * The record is sent again on every reload of the same target, not only
//!   on the relaunch that clears a poisoned thread: a launch that carries
//!   `restoreLocation` replaces the sessions just the same, and one rule for
//!   both is simpler to predict.
//! * The newest `ct/run-tracepoints` is sent again in full, so a reload of
//!   the tracepoint thread sweeps the trace once more and the client gets
//!   back exactly the results it was showing. On a large trace that slows
//!   the relaunch. Making only the tables and the toggles again, and letting
//!   the client run its tracepoints again, is the alternative kept open.
//!
//! The record decides what to send again; sending it, and what to do when a
//! request sent again fails or panics, is the thread's business
//! (`dap_server::reapply_client_settings`).

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

use serde_json::Value;

use crate::dap;
use crate::session_handler::{TraceSlot, decompose_thread_id};

/// What a `launch` loaded into a task thread's session. A record of client
/// settings belongs to one target and is sent again only to a session loaded
/// from the same one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LaunchTarget {
    /// A recorded trace (or a session manifest): its folder and the trace
    /// file the launch resolved in it.
    Trace { folder: PathBuf, file: PathBuf },
    /// A live program, recorded as it runs: the same program with the same
    /// arguments has the same sources, so the same breakpoints apply.
    Program { program: PathBuf, args: Vec<String> },
}

/// The kept request a newer one replaces: the requests that set a whole set
/// at once.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Replaces {
    /// `setBreakpoints` for the source at `path`, in the session's trace
    /// `slot`.
    SourceBreakpoints { slot: TraceSlot, path: String },
    /// `setDataBreakpoints` for the session's trace `slot`.
    DataBreakpoints { slot: TraceSlot },
}

#[derive(Debug, Clone)]
struct Kept {
    /// Which newer request replaces this one, if one can.
    replaces: Option<Replaces>,
    request: dap::Request,
}

/// What a client set on one task thread's session, for the reloads of the
/// same target. See the module documentation.
#[derive(Debug, Default)]
pub struct ClientSettings {
    /// What the session the requests were served from was loaded from;
    /// `None` before the thread loads anything.
    target: Option<LaunchTarget>,
    kept: Vec<Kept>,
}

impl ClientSettings {
    /// An empty record for a session loaded from `target` (`None`: nothing
    /// loaded yet).
    pub fn new(target: Option<LaunchTarget>) -> Self {
        ClientSettings {
            target,
            kept: Vec::new(),
        }
    }

    /// Keep `request` if it sets something a reload must set again. Call it
    /// only for a request the thread served successfully.
    pub fn note(&mut self, request: &dap::Request) {
        match request.command.as_str() {
            "setBreakpoints" => {
                // A `setBreakpoints` with no source path sets nothing
                // (`Handler::set_breakpoints` answers it with no breakpoints).
                if let Some(path) = request.arguments.pointer("/source/path").and_then(Value::as_str) {
                    self.replace(
                        Replaces::SourceBreakpoints {
                            slot: trace_slot(request),
                            path: path.to_string(),
                        },
                        request,
                    );
                }
            }
            "setDataBreakpoints" => self.replace(
                Replaces::DataBreakpoints {
                    slot: trace_slot(request),
                },
                request,
            ),
            "ct/tracepoint-toggle" | "ct/tracepoint-delete" => self.keep(None, request),
            "ct/setup-trace-session" => {
                self.keep(None, request);
                self.drop_setups_that_make_nothing();
            }
            "ct/run-tracepoints" => {
                if let Some(ids) = tracepoint_ids(request) {
                    self.sweep_only_in_the_newest_run(&ids, trace_slot(request));
                }
                self.keep(None, request);
                self.drop_setups_that_make_nothing();
            }
            _ => {}
        }
    }

    /// The thread's session was loaded again, from `target`. Returns the
    /// kept requests to send to the new session, in order: all of them when
    /// `target` is the one they were set for, none when it is another (the
    /// record then starts again, empty, for `target`).
    pub fn reloaded(&mut self, target: LaunchTarget) -> Vec<dap::Request> {
        if self.target.as_ref() == Some(&target) {
            self.kept.iter().map(|kept| kept.request.clone()).collect()
        } else {
            self.target = Some(target);
            self.kept.clear();
            Vec::new()
        }
    }

    /// Stop keeping `request`: a request that panicked when it was sent
    /// again would poison every later reload, and the client could never get
    /// a working session back.
    pub fn forget(&mut self, request: &dap::Request) {
        self.kept.retain(|kept| kept.request.base.seq != request.base.seq);
    }

    fn keep(&mut self, replaces: Option<Replaces>, request: &dap::Request) {
        self.kept.push(Kept {
            replaces,
            request: request.clone(),
        });
    }

    /// Keep `request` in place of the kept request it replaces (see
    /// [`Replaces`]), at the end.
    fn replace(&mut self, replaces: Replaces, request: &dap::Request) {
        self.kept.retain(|kept| kept.replaces.as_ref() != Some(&replaces));
        self.keep(Some(replaces), request);
    }

    /// A `ct/run-tracepoints` naming the tracepoints `ids`, in the session's
    /// trace `slot`, is about to be kept: every kept run in the same trace
    /// whose tracepoints are all among `ids` keeps only the tables it makes
    /// (as a `ct/setup-trace-session` of the same arguments), because the
    /// new run computes their results again.
    fn sweep_only_in_the_newest_run(&mut self, ids: &HashSet<u64>, slot: TraceSlot) {
        for kept in &mut self.kept {
            let request = &mut kept.request;
            if request.command == "ct/run-tracepoints"
                && trace_slot(request) == slot
                && tracepoint_ids(request).is_some_and(|older| older.is_subset(ids))
            {
                request.command = "ct/setup-trace-session".to_string();
            }
        }
    }

    /// Drop every kept `ct/setup-trace-session` all of whose tables the kept
    /// requests before it make (in the same trace of the session): sent
    /// again, it would make nothing (`EventDb::ensure_tracepoint_table`).
    /// A `ct/tracepoint-delete` empties a table and leaves it, so it makes
    /// no table and unmakes none.
    fn drop_setups_that_make_nothing(&mut self) {
        let mut made: HashMap<TraceSlot, HashSet<u64>> = HashMap::new();
        self.kept.retain(|kept| {
            let request = &kept.request;
            let ids = match request.command.as_str() {
                "ct/setup-trace-session" | "ct/run-tracepoints" => tracepoint_ids(request),
                "ct/tracepoint-toggle" => request
                    .arguments
                    .get("id")
                    .and_then(Value::as_u64)
                    .map(|id| HashSet::from([id])),
                _ => None,
            };
            let Some(ids) = ids else {
                return true;
            };
            let made_in_trace = made.entry(trace_slot(request)).or_default();
            let makes_nothing = request.command == "ct/setup-trace-session" && ids.is_subset(made_in_trace);
            made_in_trace.extend(ids);
            !makes_nothing
        });
    }
}

/// The session trace a request is routed to: the slot of its `threadId`,
/// or the primary trace when it names none, as
/// `dap_server::handle_request_via_session` routes it.
fn trace_slot(request: &dap::Request) -> TraceSlot {
    request
        .arguments
        .get("threadId")
        .and_then(|raw| {
            raw.as_i64()
                .or_else(|| raw.as_u64().and_then(|v| i64::try_from(v).ok()))
        })
        .map_or(0, |thread_id| decompose_thread_id(thread_id).0)
}

/// The ids of the tracepoints a `ct/run-tracepoints` or a
/// `ct/setup-trace-session` names, or `None` when its arguments do not list
/// them (it is then never taken for covered, nor dropped).
fn tracepoint_ids(request: &dap::Request) -> Option<HashSet<u64>> {
    request
        .arguments
        .pointer("/session/tracepoints")?
        .as_array()?
        .iter()
        .map(|tracepoint| tracepoint.get("tracepointId").and_then(Value::as_u64))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session_handler::compose_thread_id;
    use serde_json::json;

    fn request(seq: i64, command: &str, arguments: Value) -> dap::Request {
        dap::Request {
            base: dap::ProtocolMessage {
                seq,
                type_: "request".to_string(),
            },
            command: command.to_string(),
            arguments,
        }
    }

    fn breakpoints(seq: i64, path: &str, line: i64) -> dap::Request {
        request(
            seq,
            "setBreakpoints",
            json!({ "source": { "path": path }, "breakpoints": [{ "line": line }] }),
        )
    }

    fn run(seq: i64, ids: &[u64]) -> dap::Request {
        let tracepoints: Vec<Value> = ids
            .iter()
            .map(|id| json!({ "tracepointId": id, "line": 1, "name": "a.rs", "expression": "log(1)" }))
            .collect();
        request(
            seq,
            "ct/run-tracepoints",
            json!({ "session": { "id": 1, "tracepoints": tracepoints } }),
        )
    }

    fn trace(name: &str) -> LaunchTarget {
        LaunchTarget::Trace {
            folder: PathBuf::from(name),
            file: PathBuf::from(format!("{name}/trace.ct")),
        }
    }

    /// The kept requests, as `(seq, command)`, in the order a reload of the
    /// same target sends them.
    fn sent_again(settings: &mut ClientSettings, target: LaunchTarget) -> Vec<(i64, String)> {
        settings
            .reloaded(target)
            .into_iter()
            .map(|request| (request.base.seq, request.command))
            .collect()
    }

    fn seqs(sent: &[(i64, String)]) -> Vec<i64> {
        sent.iter().map(|(seq, _)| *seq).collect()
    }

    #[test]
    fn a_newer_set_breakpoints_for_a_source_replaces_the_kept_one_at_the_end() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        settings.note(&breakpoints(1, "a.rs", 3));
        settings.note(&breakpoints(2, "b.rs", 4));
        settings.note(&breakpoints(3, "a.rs", 5));
        assert_eq!(seqs(&sent_again(&mut settings, trace("t"))), vec![2, 3]);
    }

    #[test]
    fn set_breakpoints_for_the_same_path_in_another_trace_of_the_session_is_kept_apart() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        let second_trace = compose_thread_id(1, 1).expect("slot 1 composes");
        settings.note(&breakpoints(1, "a.rs", 3));
        settings.note(&request(
            2,
            "setBreakpoints",
            json!({ "source": { "path": "a.rs" }, "breakpoints": [{ "line": 4 }], "threadId": second_trace }),
        ));
        assert_eq!(seqs(&sent_again(&mut settings, trace("t"))), vec![1, 2]);
    }

    #[test]
    fn set_breakpoints_without_a_source_path_is_not_kept() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        settings.note(&request(
            1,
            "setBreakpoints",
            json!({ "source": {}, "breakpoints": [] }),
        ));
        assert!(sent_again(&mut settings, trace("t")).is_empty());
    }

    #[test]
    fn only_the_newest_set_data_breakpoints_is_kept() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        let watch = |seq, name: &str| {
            request(
                seq,
                "setDataBreakpoints",
                json!({ "breakpoints": [{ "dataId": name }] }),
            )
        };
        settings.note(&watch(1, "x"));
        settings.note(&breakpoints(2, "a.rs", 3));
        settings.note(&watch(3, "y"));
        assert_eq!(seqs(&sent_again(&mut settings, trace("t"))), vec![2, 3]);
    }

    fn setup(seq: i64, ids: &[u64]) -> dap::Request {
        let mut request = run(seq, ids);
        request.command = "ct/setup-trace-session".to_string();
        request
    }

    #[test]
    fn tracepoint_requests_are_kept_in_order_and_a_covered_run_only_makes_its_tables() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        settings.note(&setup(1, &[7]));
        settings.note(&run(2, &[7, 8]));
        settings.note(&request(3, "ct/tracepoint-toggle", json!({ "id": 8 })));
        // Names a tracepoint run 2 does not: run 2 keeps its sweep.
        settings.note(&run(4, &[9]));
        settings.note(&request(5, "ct/tracepoint-delete", json!({ "id": 9 })));
        settings.note(&request(6, "ct/tracepoint-toggle", json!({ "id": 8 })));
        assert_eq!(
            sent_again(&mut settings, trace("t")),
            vec![
                (1, "ct/setup-trace-session".to_string()),
                (2, "ct/run-tracepoints".to_string()),
                (3, "ct/tracepoint-toggle".to_string()),
                (4, "ct/run-tracepoints".to_string()),
                (5, "ct/tracepoint-delete".to_string()),
                (6, "ct/tracepoint-toggle".to_string()),
            ]
        );
        // Names every tracepoint of runs 2 and 4: they only make their
        // tables now (each makes one nothing before it makes: 8, then 9),
        // and only run 7 sweeps.
        settings.note(&run(7, &[7, 8, 9]));
        assert_eq!(
            sent_again(&mut settings, trace("t")),
            vec![
                (1, "ct/setup-trace-session".to_string()),
                (2, "ct/setup-trace-session".to_string()),
                (3, "ct/tracepoint-toggle".to_string()),
                (4, "ct/setup-trace-session".to_string()),
                (5, "ct/tracepoint-delete".to_string()),
                (6, "ct/tracepoint-toggle".to_string()),
                (7, "ct/run-tracepoints".to_string()),
            ]
        );
    }

    #[test]
    fn running_the_same_tracepoints_again_keeps_one_run() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        for seq in 1..=5 {
            settings.note(&run(seq, &[7, 8]));
        }
        // Run 1 makes the tables (kept as the setup it starts with); runs 2
        // to 4 would make none, and only run 5 sweeps.
        assert_eq!(
            sent_again(&mut settings, trace("t")),
            vec![
                (1, "ct/setup-trace-session".to_string()),
                (5, "ct/run-tracepoints".to_string()),
            ]
        );
    }

    #[test]
    fn a_setup_is_dropped_only_when_the_requests_before_it_make_its_tables() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        // A toggle makes the table it switches, so setup 2 makes nothing.
        settings.note(&request(1, "ct/tracepoint-toggle", json!({ "id": 7 })));
        settings.note(&setup(2, &[7]));
        // Makes table 8: kept.
        settings.note(&setup(3, &[7, 8]));
        // The same tables in another trace of the session: kept.
        let mut other_trace = setup(4, &[7, 8]);
        other_trace.arguments["threadId"] = json!(compose_thread_id(1, 1).expect("slot 1 composes"));
        settings.note(&other_trace);
        assert_eq!(seqs(&sent_again(&mut settings, trace("t"))), vec![1, 3, 4]);
    }

    #[test]
    fn requests_that_set_nothing_are_not_kept() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        for (seq, command) in [
            (1, "continue"),
            (2, "stackTrace"),
            (3, "scopes"),
            (4, "ct/update-table"),
            (5, "dataBreakpointInfo"),
        ] {
            settings.note(&request(seq, command, json!({})));
        }
        assert!(sent_again(&mut settings, trace("t")).is_empty());
    }

    #[test]
    fn a_reload_of_another_target_starts_an_empty_record_for_it() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        settings.note(&breakpoints(1, "a.rs", 3));
        assert!(sent_again(&mut settings, trace("u")).is_empty());
        // The record now belongs to `u`: nothing of `t` comes back.
        assert!(sent_again(&mut settings, trace("t")).is_empty());
        settings.note(&breakpoints(2, "a.rs", 4));
        assert!(sent_again(&mut settings, trace("u")).is_empty());
    }

    #[test]
    fn a_record_with_no_target_yet_belongs_to_the_first_reload() {
        let mut settings = ClientSettings::new(None);
        settings.note(&breakpoints(1, "a.rs", 3));
        assert!(sent_again(&mut settings, trace("t")).is_empty());
        settings.note(&breakpoints(2, "a.rs", 4));
        assert_eq!(seqs(&sent_again(&mut settings, trace("t"))), vec![2]);
    }

    #[test]
    fn a_reload_keeps_the_record_for_the_next_one() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        settings.note(&breakpoints(1, "a.rs", 3));
        assert_eq!(seqs(&sent_again(&mut settings, trace("t"))), vec![1]);
        assert_eq!(seqs(&sent_again(&mut settings, trace("t"))), vec![1]);
    }

    #[test]
    fn a_forgotten_request_is_not_sent_again() {
        let mut settings = ClientSettings::new(Some(trace("t")));
        settings.note(&breakpoints(1, "a.rs", 3));
        settings.note(&breakpoints(2, "b.rs", 3));
        settings.forget(&breakpoints(1, "a.rs", 3));
        assert_eq!(seqs(&sent_again(&mut settings, trace("t"))), vec![2]);
    }
}
