//! The cancellation flag of the move running on this thread: a DAP `pause`
//! raises it (`dap_server`'s dispatcher answers the request at once and sets
//! the shared flag), and the walks a move makes through the recording check
//! it at their cancellation points ([`requested`]) and stop where they have
//! got to.
//!
//! THREAD-LOCAL, because the walks are deep inside the trace readers
//! (`TraceReader::step_over_depths_step_id`, the materialized engine's
//! `continue` scan), which know nothing about requests or sessions: the
//! `stable` thread installs the flag for the length of one move
//! ([`set`]) and every walk on that thread sees it, while the flow and
//! tracepoint threads, which run walks of their own, never do.

use std::cell::RefCell;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

thread_local! {
    static CURRENT: RefCell<Option<Arc<AtomicBool>>> = const { RefCell::new(None) };
}

/// Install `flag` as this thread's move cancellation flag (`None`: none).
pub fn set(flag: Option<Arc<AtomicBool>>) {
    CURRENT.with(|current| *current.borrow_mut() = flag);
}

/// Whether the move running on this thread is one a `pause` can stop: a flag
/// is installed for it ([`set`]), raised or not. The rr session asks its
/// native worker whether it can interrupt a motion only before such a move
/// (`recreator_session::ReplayWorker::dispatch_replay_query`): no other
/// motion would use the answer.
pub fn installed() -> bool {
    CURRENT.with(|current| current.borrow().is_some())
}

/// Whether the move running on this thread has been asked to stop.
pub fn requested() -> bool {
    CURRENT.with(|current| {
        current
            .borrow()
            .as_ref()
            .is_some_and(|flag| flag.load(Ordering::Relaxed))
    })
}
