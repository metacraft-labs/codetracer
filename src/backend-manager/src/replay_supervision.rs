//! What the session manager keeps about each replay it started, so that a
//! replay server that stops without being asked to is restarted alone, in
//! its own slot, with the session it was serving set up again.
//!
//! An exit is abnormal when the replay's slot is still registered: the
//! manager removes a slot before it stops the process (`ct/stop-replay`,
//! `ct/close-trace`, a window closing), so a normal close never reaches the
//! supervisor. Any exit status counts, `0` included.
//!
//! The policy is pure (no processes, no clock reads of its own) so that the
//! retry bounds are tested without starting anything.

use std::collections::BTreeMap;
use std::process::ExitStatus;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

/// How many times one slot is restarted within [`RESTART_WINDOW`].
pub const MAX_RESTARTS: usize = 3;

/// The window [`MAX_RESTARTS`] is counted over.
pub const RESTART_WINDOW: Duration = Duration::from_secs(10 * 60);

/// The wait before restart attempt `n` (1-based): at once, then 1 s, then 5 s.
pub fn restart_delay(attempt: usize) -> Duration {
    match attempt {
        0 | 1 => Duration::ZERO,
        2 => Duration::from_secs(1),
        _ => Duration::from_secs(5),
    }
}

/// The first `seq` the manager uses for the requests it sends a restarted
/// replay itself. Their responses are the manager's, never a client's: the
/// relays drop every response whose `request_seq` is at or above it.
pub const INTERNAL_SEQ_BASE: i64 = 1 << 40;

/// Whether `message` answers one of the manager's own setup requests.
pub fn is_internal_reply(message: &Value) -> bool {
    message.get("type").and_then(Value::as_str) == Some("response")
        && message
            .get("request_seq")
            .and_then(Value::as_i64)
            .is_some_and(|seq| seq >= INTERNAL_SEQ_BASE)
}

/// How a replay process ended, as the session log and the front end are told.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ExitDescription {
    Code(i32),
    Signal(i32),
    Unknown(String),
}

impl ExitDescription {
    pub fn of(status: &ExitStatus) -> Self {
        if let Some(code) = status.code() {
            return Self::Code(code);
        }
        #[cfg(unix)]
        {
            use std::os::unix::process::ExitStatusExt;
            if let Some(signal) = status.signal() {
                return Self::Signal(signal);
            }
        }
        Self::Unknown(status.to_string())
    }

    /// `exit code 3`, `signal 9 (SIGKILL)`.
    pub fn describe(&self) -> String {
        match self {
            Self::Code(code) => format!("exit code {code}"),
            Self::Signal(signal) => format!("signal {signal} ({})", signal_name(*signal)),
            Self::Unknown(text) => text.clone(),
        }
    }

    /// The event's `exit` field.
    pub fn to_json(&self) -> Value {
        match self {
            Self::Code(code) => json!({ "code": code }),
            Self::Signal(signal) => json!({ "signal": signal, "signalName": signal_name(*signal) }),
            Self::Unknown(text) => json!({ "status": text }),
        }
    }
}

fn signal_name(signal: i32) -> &'static str {
    match signal {
        1 => "SIGHUP",
        2 => "SIGINT",
        3 => "SIGQUIT",
        4 => "SIGILL",
        6 => "SIGABRT",
        7 => "SIGBUS",
        8 => "SIGFPE",
        9 => "SIGKILL",
        11 => "SIGSEGV",
        13 => "SIGPIPE",
        14 => "SIGALRM",
        15 => "SIGTERM",
        _ => "signal",
    }
}

/// What the supervisor does about one abnormal exit.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Decision {
    /// Restart attempt `attempt` (1-based) after `delay`.
    Restart { attempt: usize, delay: Duration },
    /// The slot has been restarted [`MAX_RESTARTS`] times within the window:
    /// it is closed, and the front end is told it was not restarted.
    GiveUp { attempts: usize },
}

/// One replay slot: how it was started, the requests that set its session
/// up, and when it was last restarted.
#[derive(Clone, Debug)]
pub struct ReplaySlot {
    pub command: String,
    pub args: Vec<String>,
    /// `initialize`, `launch` / `attach` and `configurationDone`, the latest
    /// of each, in the order the client first sent them.
    setup: Vec<(String, Value)>,
    /// The latest `setBreakpoints` per source path.
    breakpoints: BTreeMap<String, Value>,
    restarts: Vec<Instant>,
    /// A restart that is due at the given time, with its attempt number and
    /// the exit that caused it.
    pub pending: Option<(Instant, usize, ExitDescription)>,
}

const SETUP_COMMANDS: [&str; 4] = ["initialize", "launch", "attach", "configurationDone"];

impl ReplaySlot {
    pub fn new(command: &str, args: &[&str]) -> Self {
        Self {
            command: command.to_string(),
            args: args.iter().map(|a| a.to_string()).collect(),
            setup: Vec::new(),
            breakpoints: BTreeMap::new(),
            restarts: Vec::new(),
            pending: None,
        }
    }

    /// Notes a request a client sent this replay, if it is one that sets the
    /// session up.
    pub fn remember(&mut self, message: &Value) {
        if message.get("type").and_then(Value::as_str) != Some("request") {
            return;
        }
        let Some(command) = message.get("command").and_then(Value::as_str) else {
            return;
        };
        if command == "setBreakpoints" {
            let source = message
                .pointer("/arguments/source/path")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            self.breakpoints.insert(source, message.clone());
        } else if SETUP_COMMANDS.contains(&command) {
            match self.setup.iter_mut().find(|(name, _)| name == command) {
                Some(entry) => entry.1 = message.clone(),
                None => self.setup.push((command.to_string(), message.clone())),
            }
        }
    }

    /// The requests that set the session up again on a restarted replay, in
    /// order, numbered from `first_seq` (at or above [`INTERNAL_SEQ_BASE`]).
    /// `configurationDone` goes last, after the breakpoints, as a client
    /// sends it.
    pub fn replay_requests(&self, first_seq: i64) -> Vec<Value> {
        let mut out: Vec<Value> = Vec::new();
        let mut done: Option<Value> = None;
        for (name, message) in &self.setup {
            if name == "configurationDone" {
                done = Some(message.clone());
            } else {
                out.push(message.clone());
            }
        }
        out.extend(self.breakpoints.values().cloned());
        out.extend(done);
        for (i, message) in out.iter_mut().enumerate() {
            if let Some(object) = message.as_object_mut() {
                object.insert("seq".to_string(), json!(first_seq + i as i64));
            }
        }
        out
    }

    /// The policy's answer for an abnormal exit observed at `now`.
    pub fn decide(&mut self, now: Instant) -> Decision {
        self.restarts
            .retain(|at| now.saturating_duration_since(*at) < RESTART_WINDOW);
        if self.restarts.len() >= MAX_RESTARTS {
            return Decision::GiveUp {
                attempts: self.restarts.len(),
            };
        }
        let attempt = self.restarts.len() + 1;
        Decision::Restart {
            attempt,
            delay: restart_delay(attempt),
        }
    }

    /// Records that a restart was made at `at`.
    pub fn restarted(&mut self, at: Instant) {
        self.restarts.push(at);
    }
}

/// The event a front end is sent for one abnormal exit (Desktop-Self-
/// Diagnostics §3): which replay, how it ended, and whether it was restarted.
pub fn failure_event(
    replay_id: usize,
    what: &str,
    exit: &ExitDescription,
    restarted: bool,
    attempt: usize,
) -> Value {
    let message = if restarted {
        format!(
            "the replay server for {what} stopped ({}) and was restarted",
            exit.describe()
        )
    } else {
        format!(
            "the replay server for {what} stopped ({}) and could not be restarted ({attempt} attempts)",
            exit.describe()
        )
    };
    json!({
        "type": "event",
        "event": "ct/replay-failed",
        "body": {
            "replayId": replay_id,
            "exit": exit.to_json(),
            "restarted": restarted,
            "attempt": attempt,
            "maxAttempts": MAX_RESTARTS,
            "message": message,
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request(command: &str, seq: i64, arguments: Value) -> Value {
        json!({"type": "request", "command": command, "seq": seq, "arguments": arguments})
    }

    #[test]
    fn a_slot_is_restarted_three_times_in_ten_minutes_and_then_given_up() {
        let mut slot = ReplaySlot::new("replay-server", &["dap-server"]);
        let t0 = Instant::now();
        for (n, delay) in [(1, 0), (2, 1), (3, 5)] {
            assert_eq!(
                slot.decide(t0),
                Decision::Restart {
                    attempt: n,
                    delay: Duration::from_secs(delay)
                }
            );
            slot.restarted(t0);
        }
        assert_eq!(slot.decide(t0), Decision::GiveUp { attempts: 3 });
        // Outside the window the count starts again.
        let later = t0 + RESTART_WINDOW + Duration::from_secs(1);
        assert_eq!(
            slot.decide(later),
            Decision::Restart {
                attempt: 1,
                delay: Duration::ZERO
            }
        );
    }

    #[test]
    fn the_session_is_set_up_again_with_the_clients_latest_requests() {
        let mut slot = ReplaySlot::new("replay-server", &[]);
        slot.remember(&request("initialize", 1, json!({"clientID": "ct"})));
        slot.remember(&request("launch", 2, json!({"traceFolder": "/t"})));
        slot.remember(&request(
            "setBreakpoints",
            3,
            json!({"source": {"path": "a.nim"}, "breakpoints": [{"line": 1}]}),
        ));
        slot.remember(&request("configurationDone", 4, json!({})));
        slot.remember(&request(
            "setBreakpoints",
            5,
            json!({"source": {"path": "a.nim"}, "breakpoints": [{"line": 7}]}),
        ));
        slot.remember(&request("stackTrace", 6, json!({})));
        let replay = slot.replay_requests(INTERNAL_SEQ_BASE);
        let commands: Vec<&str> = replay
            .iter()
            .map(|m| m["command"].as_str().unwrap())
            .collect();
        assert_eq!(
            commands,
            [
                "initialize",
                "launch",
                "setBreakpoints",
                "configurationDone"
            ]
        );
        assert_eq!(replay[2]["arguments"]["breakpoints"][0]["line"], 7);
        assert_eq!(replay[0]["seq"], INTERNAL_SEQ_BASE);
        assert_eq!(replay[3]["seq"], INTERNAL_SEQ_BASE + 3);
        assert!(
            replay
                .iter()
                .all(|m| m["seq"].as_i64().unwrap() >= INTERNAL_SEQ_BASE)
        );
    }

    #[test]
    fn only_responses_to_the_managers_own_requests_are_internal() {
        assert!(is_internal_reply(
            &json!({"type": "response", "request_seq": INTERNAL_SEQ_BASE + 2})
        ));
        assert!(!is_internal_reply(
            &json!({"type": "response", "request_seq": 12})
        ));
        assert!(!is_internal_reply(
            &json!({"type": "event", "request_seq": INTERNAL_SEQ_BASE})
        ));
    }

    #[test]
    fn the_event_names_the_exit_and_whether_the_replay_was_restarted() {
        let event = failure_event(2, "/t", &ExitDescription::Signal(9), true, 1);
        assert_eq!(event["event"], "ct/replay-failed");
        assert_eq!(event["body"]["exit"]["signalName"], "SIGKILL");
        assert_eq!(event["body"]["restarted"], true);
        assert_eq!(event["body"]["maxAttempts"], MAX_RESTARTS);
        let failed = failure_event(2, "/t", &ExitDescription::Code(3), false, 3);
        assert!(
            failed["body"]["message"]
                .as_str()
                .unwrap()
                .contains("could not be restarted (3 attempts)")
        );
    }
}
