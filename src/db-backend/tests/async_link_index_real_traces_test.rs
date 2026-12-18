//! The async link index over REAL recordings, through the production
//! `CTFSTraceReader` and `AsyncLinkIndex`. No mocks: every container below was
//! written by a real recorder and is committed.
//!
//! * `gdscript/gf_coroutine` — the patched Godot engine's coroutine markers
//!   (`ct-async-suspend/resume:gdscript-coroutine`), two `await`s.
//! * `request-panel/fixtures/js_express` — the JavaScript recorder over an
//!   Express app; it maps every Node async context onto a thread, so its
//!   `ThreadStart` / `ThreadSwitch` records become async-task spawn links.
//! * `request-panel/fixtures/elixir_plug` — the BEAM recorder announces
//!   processes (`ThreadStart`) but writes no switch that runs a step, so it
//!   yields no thread link.
//!
//! Each fixture is opened from a TEMPORARY COPY, so the `async_links.jsonl`
//! cache the index writes never lands in the repository.

use std::path::{Path, PathBuf};

use db_backend::async_continuation::{
    AsyncLinkIndex, AsyncLinkOutcome, ConcurrencyModel, LinkType, ThreadEventKind, cache_path_for, model_for_reader,
    thread_links,
};
use db_backend::ctfs_trace_reader::CTFSTraceReader;
use db_backend::trace_reader::TraceReader;

fn manifest() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
}

/// Copy `container` into a fresh scratch directory and open the copy.
fn open_copy(container: &Path, tag: &str) -> (CTFSTraceReader, PathBuf) {
    assert!(
        container.is_file(),
        "committed fixture missing at {} — this test must not skip",
        container.display()
    );
    let dir = std::env::temp_dir().join(format!("ct-async-real-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let copy = dir.join(container.file_name().unwrap());
    std::fs::copy(container, &copy).unwrap();
    let reader = CTFSTraceReader::open(&copy).unwrap_or_else(|e| panic!("open {}: {e}", copy.display()));
    (reader, dir)
}

#[test]
fn gdscript_coroutine_awaits_link_and_cache_stays_out_of_the_fixture() {
    let fixture_dir = manifest().join("tests/fixtures/gdscript/gf_coroutine");
    let (reader, dir) = open_copy(&fixture_dir.join("gdscript_trace.ct"), "gdscript");

    let index = AsyncLinkIndex::build(&reader, Some(&dir));
    assert!(!index.from_cache);
    let linked: Vec<_> = index
        .summaries
        .iter()
        .filter(|s| s.outcome == "linked")
        .map(|s| {
            (
                s.registration_function.as_str(),
                s.registration_line,
                s.continuation_function.as_str(),
                s.continuation_line,
                s.link_type.as_str(),
            )
        })
        .collect();
    assert_eq!(
        linked,
        vec![
            ("work", 45, "work", 46, "await"),
            ("work", 45, "_initialize", 52, "await")
        ],
        "{:#?}",
        index.summaries
    );
    assert!(index.groups.is_empty(), "awaits are not fork-join branches");
    for link in &index.links {
        let cont = reader
            .step(link.continuation.step_id)
            .expect("continuation step exists");
        assert!(cont.line.0 > 0);
    }

    // The cache went to the copy, with its header, and is reused.
    assert!(cache_path_for(&dir).is_file());
    assert!(
        !cache_path_for(&fixture_dir).exists(),
        "a test wrote async_links.jsonl into the committed fixture directory"
    );
    let again = AsyncLinkIndex::build(&reader, Some(&dir));
    assert!(again.from_cache);
    assert_eq!(again.links, index.links);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn javascript_async_contexts_become_spawn_links() {
    let container = manifest().join("../tests/gui/tests/request-panel/fixtures/js_express/index.ct");
    let (reader, dir) = open_copy(&container, "js");
    assert_eq!(model_for_reader(&reader), ConcurrencyModel::AsyncTask);

    let events = reader.thread_events();
    assert!(
        events.iter().filter(|e| e.kind == ThreadEventKind::Start).count() >= 2,
        "the JS recording carries real ThreadStart records: {events:?}"
    );
    let index = AsyncLinkIndex::build(&reader, None);
    let linked: Vec<_> = index
        .links
        .iter()
        .filter(|l| l.outcome == AsyncLinkOutcome::Linked)
        .collect();
    assert!(linked.len() >= 5, "{:#?}", index.summaries);
    assert!(index.links.iter().all(|l| l.link_type == LinkType::Spawn));
    assert!(index.summaries.iter().all(|s| s.concurrency_model == "async_task"));
    // Every link moves forward in time, lands on a positioned step, and no
    // two threads are credited with the same first step.
    let mut continuations = std::collections::HashSet::new();
    for link in &linked {
        assert!(link.continuation.step_id.0 > link.registration.step_id.0);
        assert!(reader.step(link.continuation.step_id).unwrap().line.0 > 0);
        assert!(
            continuations.insert(link.continuation.step_id.0),
            "two async contexts share continuation step {:?}",
            link.continuation.step_id
        );
    }
    // The first request context: registered while `buildApp` (app.js:97)
    // ran, resumed at the route handler on app.js:43.
    let first = &index.summaries[0];
    assert_eq!(
        (
            first.registration_function.as_str(),
            first.registration_line,
            first.continuation_line
        ),
        ("buildApp", 97, 43),
        "{first:#?}"
    );

    // Negative control: without the switch records nothing links — the links
    // above come from the recorded switches, not from the start records alone.
    let starts_only: Vec<_> = events
        .iter()
        .copied()
        .filter(|e| e.kind != ThreadEventKind::Switch)
        .collect();
    assert!(thread_links(&starts_only, ConcurrencyModel::AsyncTask).is_empty());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn beam_processes_without_switches_yield_no_thread_links() {
    let container = manifest().join("../tests/gui/tests/request-panel/fixtures/elixir_plug/app.ct");
    let (reader, dir) = open_copy(&container, "beam");
    let events = reader.thread_events();
    assert!(events.iter().any(|e| e.kind == ThreadEventKind::Start));
    let index = AsyncLinkIndex::build(&reader, None);
    assert!(index.links.is_empty(), "{:#?}", index.summaries);
    let _ = std::fs::remove_dir_all(&dir);
}
