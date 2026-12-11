//! `collector::collect` over recordings written for each case.
//!
//! Every expectation below is a promise of the collector's documentation
//! (`collector.rs` and `json.rs` headers, `DeepReview-GUI.md` as they quote
//! it), checked against the events the case recorded.

use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

use super::super::collector::{CollectOptions, CollectReport, collect};
use super::super::json::{CallNodeData, DeepReviewData};
use super::{Recording, coverage, file, options, patch_adding, unreadable_recording};

/// The reviewed source: an extension no tree-sitter grammar claims (see the
/// module header of `recording_tests`).
const SOURCE: &str = "app.review";

fn collect_ok(options: &CollectOptions) -> (DeepReviewData, CollectReport) {
    collect(options).expect("collect never fails on readable recordings")
}

/// `<name>(<children>)`, so a whole call tree compares as one string.
fn shape(nodes: &[CallNodeData]) -> String {
    nodes
        .iter()
        .map(|node| {
            assert_eq!(node.execution_count, 1, "one node is one invocation");
            if node.children.is_empty() {
                node.name.clone()
            } else {
                format!("{}({})", node.name, shape(&node.children))
            }
        })
        .collect::<Vec<_>>()
        .join(",")
}

fn call_tree(data: &DeepReviewData) -> String {
    shape(&data.call_trace.as_ref().expect("a call tree").nodes)
}

fn count_nodes(nodes: &[CallNodeData]) -> usize {
    nodes.iter().map(|node| 1 + count_nodes(&node.children)).sum()
}

#[test]
fn coverage_counts_each_execution_and_neither_the_entry_step_nor_a_step_without_a_line() {
    // `is_entry_step`: the step `start` emits marks where the recording began
    // and is not an execution of line 1. A step on line 0 has no source
    // position. A line-only trace has no columns, so two consecutive steps on
    // line 5 in one frame are two executions of it (a one-line loop).
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    let recording = Recording::start(&root.path().join("run"), &source)
        .step(2)
        .call("main", 3)
        .step(4)
        .step(5)
        .step(5)
        .step(0)
        .step(6)
        .ret()
        .step(7)
        .finish();

    let (data, _) = collect_ok(&options(vec![recording], &patch_adding(SOURCE, 4, 5)));

    let reviewed = file(&data, SOURCE);
    assert_eq!(coverage(reviewed), vec![(2, 1), (4, 1), (5, 2), (6, 1), (7, 1)]);
    for line in &reviewed.coverage {
        // A materialized trace records every step, so the samples ARE the
        // executions, and a trace never claims a line unreachable.
        assert_eq!(line.sample_count, line.execution_count, "line {}", line.line);
        assert!(line.executed, "line {}", line.line);
        assert!(!line.unreachable, "line {}", line.line);
        assert!(!line.partial, "one recording cannot be partial: line {}", line.line);
    }
}

#[test]
fn a_file_no_recording_ran_is_unreachable_and_kept_while_a_file_one_ran_is_not() {
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    let recording = Recording::start(&root.path().join("run"), &source)
        .step(2)
        .call("main", 3)
        .step(4)
        .finish();
    let patch = format!("{}{}", patch_adding(SOURCE, 4, 4), patch_adding("unused.review", 1, 2));

    let (data, report) = collect_ok(&options(vec![recording], &patch));

    assert_eq!(
        data.files.len(),
        2,
        "a file is reported, not dropped, when nothing ran it"
    );
    assert_eq!((report.files_in_diff, report.files_with_coverage), (2, 1));

    let ran = file(&data, SOURCE);
    assert!(ran.flags.has_coverage && ran.flags.has_symbols);
    assert!(!ran.flags.is_unreachable);

    let unused = file(&data, "unused.review");
    assert!(unused.coverage.is_empty() && unused.functions.is_empty() && unused.flow.is_empty());
    assert!(!unused.flags.has_coverage && !unused.flags.has_symbols && !unused.flags.has_flow);
    assert!(unused.flags.is_unreachable);
    assert_eq!(unused.diff.lines_added, 2, "the file still carries its diff");
}

#[test]
fn symbols_are_the_functions_that_ran_with_their_call_counts_and_toplevel_is_not_one() {
    // `<toplevel>`'s function record sits at the entry point, inside the
    // reviewed file, but it is the call tree's root, not a symbol.
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    let recording = Recording::start(&root.path().join("run"), &source)
        .step(2)
        .call("main", 3)
        .step(4)
        .call("helper", 10)
        .step(11)
        .ret()
        .step(5)
        .call("helper", 10)
        .step(11)
        .ret()
        .step(6)
        .call("helper", 10)
        .step(11)
        .ret()
        .step(7)
        .call("setup", 20)
        .step(21)
        .ret()
        .step(8)
        .finish();

    // Only `helper`'s body changed, so `main` and `setup` get no flow: their
    // ranges come from the recording alone.
    let (data, _) = collect_ok(&options(vec![recording], &patch_adding(SOURCE, 11, 11)));

    let reviewed = file(&data, SOURCE);
    let symbols: Vec<(&str, &str, &str, &str)> = reviewed
        .symbols
        .iter()
        .map(|s| {
            (
                s.name.as_str(),
                s.kind.as_str(),
                s.type_desc.as_str(),
                s.visibility.as_str(),
            )
        })
        .collect();
    assert_eq!(
        symbols,
        vec![
            ("helper", "function", "", ""),
            ("main", "function", "", ""),
            ("setup", "function", "", ""),
        ]
    );
    let calls: Vec<(&str, u32)> = reviewed
        .functions
        .iter()
        .map(|f| (f.name.as_str(), f.call_count))
        .collect();
    assert_eq!(calls, vec![("helper", 3), ("main", 1), ("setup", 1)]);

    // A function that got no flow still starts where it was defined, not at
    // line 0, which would read as a line rather than as "not known".
    let start = |name: &str| reviewed.symbols.iter().find(|s| s.name == name).expect(name).start_line;
    assert_eq!((start("main"), start("setup")), (3, 20));
    let function_start = |name: &str| {
        reviewed
            .functions
            .iter()
            .find(|f| f.name == name)
            .expect(name)
            .start_line
    };
    assert_eq!((function_start("main"), function_start("setup")), (3, 20));
}

#[test]
fn trace_contexts_number_the_recordings_collected_and_name_each_one() {
    // A recording directory's name is its id only when it is a UUID; the
    // context ids index the recordings that were collected, so a recording
    // that could not be read leaves no gap.
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    let runs = root.path().join("runs");
    let uuid = "0193a9f2-7c1e-7d4b-9a3f-0123456789ab";
    let not_hex = "zzzzzzzz-zzzz-zzzz-zzzz-zzzzzzzzzzzz";
    let readable = |name: &str| Recording::start(&runs.join(name), &source).step(2).finish();
    let broken = unreadable_recording(&runs.join("broken"));
    let recordings = vec![
        readable(uuid),
        broken.clone(),
        readable("nightly-run"),
        readable(not_hex),
    ];

    let (data, report) = collect_ok(&options(recordings, &patch_adding(SOURCE, 2, 2)));

    let contexts: Vec<(u32, &str, &str)> = data
        .trace_contexts
        .iter()
        .map(|c| (c.id, c.label.as_str(), c.recording_id.as_str()))
        .collect();
    assert_eq!(
        contexts,
        vec![(0, uuid, uuid), (1, "nightly-run", ""), (2, not_hex, "")]
    );
    assert_eq!(data.recording_count, 3, "recordings actually collected from");
    assert_eq!(report.recordings_collected, 3);
    let failed: Vec<&PathBuf> = report.recordings_failed.iter().map(|(path, _)| path).collect();
    assert_eq!(
        failed,
        vec![&broken],
        "the unreadable recording is reported, not dropped"
    );
    assert!(!report.recordings_failed[0].1.is_empty(), "with the reason");
    // Its coverage still counts the three recordings that were read.
    assert_eq!(coverage(file(&data, SOURCE)), vec![(2, 3)]);
}

#[test]
fn a_line_or_file_only_some_recordings_ran_is_partial() {
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    let other = root.path().join("other.review");
    let both = Recording::start(&root.path().join("a"), &source)
        .step(2)
        .step(4)
        .step(5)
        .step_at(&other, 3)
        .finish();
    let one = Recording::start(&root.path().join("b"), &source)
        .step(2)
        .step(4)
        .finish();
    let patch = format!("{}{}", patch_adding(SOURCE, 4, 5), patch_adding("other.review", 3, 3));

    let (data, _) = collect_ok(&options(vec![both, one], &patch));

    let reviewed = file(&data, SOURCE);
    let lines: Vec<(u32, u32, bool)> = reviewed
        .coverage
        .iter()
        .map(|line| (line.line, line.execution_count, line.partial))
        .collect();
    assert_eq!(lines, vec![(2, 2, false), (4, 2, false), (5, 1, true)]);
    assert!(!reviewed.flags.is_partial, "both recordings ran this file");

    let other = file(&data, "other.review");
    assert_eq!(coverage(other), vec![(3, 1)]);
    assert!(other.coverage[0].partial);
    assert!(other.flags.is_partial, "one of the two recordings ran this file");
}

/// `main` calls `work` twice and `log` once; `work` holds the changed line 11.
fn record_work_twice(dir: &Path, source: &Path) -> PathBuf {
    Recording::start(dir, source)
        .step(2)
        .call("main", 3)
        .step(4)
        .step(5)
        .call("work", 10)
        .step(11)
        .int("x", 1)
        .int("fits", 12345)
        .int("too_long", 123456)
        .step(12)
        .int("x", 2)
        .ret()
        .step(6)
        .call("work", 10)
        .step(11)
        .int("x", 3)
        .step(12)
        .int("x", 4)
        .ret()
        .step(7)
        .call("log", 20)
        .step(21)
        .ret()
        .step(8)
        .finish()
}

#[test]
fn flow_is_collected_for_each_call_that_ran_a_changed_line_and_for_no_other() {
    // A call is anchored when one of its own steps lands on a changed line, so
    // `work` gets one flow per execution and `main`, which only calls it, and
    // `log`, which the diff does not touch, get none.
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    let recording = record_work_twice(&root.path().join("run"), &source);

    let mut options = options(vec![recording], &patch_adding(SOURCE, 11, 11));
    options.max_value_chars = 5;
    let (data, report) = collect_ok(&options);

    let reviewed = file(&data, SOURCE);
    let flows: Vec<(&str, u32)> = reviewed
        .flow
        .iter()
        .map(|flow| (flow.function_key.as_str(), flow.execution_index))
        .collect();
    assert_eq!(flows, vec![("work", 0), ("work", 1)]);
    assert_eq!((report.flow_executions, report.files_with_flow), (2, 1));
    assert!(reviewed.flags.has_flow);

    let executions: Vec<(&str, u32, u32)> = reviewed
        .functions
        .iter()
        .map(|f| (f.name.as_str(), f.call_count, f.execution_count))
        .collect();
    assert_eq!(executions, vec![("log", 1, 0), ("main", 1, 0), ("work", 2, 2)]);

    // `rrTicks` carries the trace position (the `StepId`), which is global to
    // the recording: the second execution starts after the first one ended.
    let ticks = |index: usize| -> Vec<i64> { reviewed.flow[index].steps.iter().map(|s| s.rr_ticks).collect() };
    let (first, second) = (ticks(0), ticks(1));
    assert!(first.windows(2).all(|pair| pair[0] < pair[1]), "{first:?}");
    assert!(first.last() < second.first(), "{first:?} then {second:?}");
    for flow in &reviewed.flow {
        let counts: Vec<u32> = flow.steps.iter().map(|s| s.step_count).collect();
        assert_eq!(
            counts,
            (0..flow.steps.len() as u32).collect::<Vec<_>>(),
            "steps number from 0"
        );
    }

    // The changed line of the first execution, as the editor annotates it: the
    // value AFTER the line ran (`x` became 2 on the next step), each name once,
    // and a rendering longer than `max_value_chars` cut and marked.
    let changed = reviewed.flow[0]
        .steps
        .iter()
        .find(|step| step.line == 11)
        .expect("the changed line is in the flow");
    let values: Vec<(&str, &str, bool)> = changed
        .values
        .iter()
        .map(|v| (v.name.as_str(), v.value.as_str(), v.truncated))
        .collect();
    assert_eq!(
        values,
        vec![("fits", "12345", false), ("too_long", "12345", true), ("x", "2", false)]
    );
    for value in &changed.values {
        assert_eq!(value.kind, "int");
        assert!(value.structured.is_some(), "the structure travels with the rendering");
    }

    // No loop ran, so none is reported: the flow's sentinel loop entry is not
    // a loop spanning line -1.
    assert!(reviewed.loops.is_empty(), "{:?}", reviewed.loops);
}

#[test]
fn the_flow_budget_bounds_how_many_executions_of_one_function_get_flow() {
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    let recording = record_work_twice(&root.path().join("run"), &source);

    let mut options = options(vec![recording], &patch_adding(SOURCE, 11, 11));
    options.max_flows_per_function = 1;
    let (data, report) = collect_ok(&options);

    let reviewed = file(&data, SOURCE);
    assert_eq!(reviewed.flow.len(), 1);
    assert_eq!(report.flow_executions, 1);
    let work = reviewed.functions.iter().find(|f| f.name == "work").expect("work");
    assert_eq!(
        (work.call_count, work.execution_count),
        (2, 1),
        "every call counted, one with flow"
    );
}

/// `<toplevel>` → `main` → `a`, `b`; `a` → `a1`; `b` → `b1`: six nodes.
fn record_two_branches(dir: &Path, source: &Path) -> PathBuf {
    Recording::start(dir, source)
        .step(2)
        .call("main", 3)
        .step(4)
        .call("a", 10)
        .step(11)
        .step(12)
        .call("a1", 30)
        .step(31)
        .ret()
        .ret()
        .step(5)
        .call("b", 20)
        .step(21)
        .step(22)
        .call("b1", 40)
        .step(41)
        .ret()
        .ret()
        .finish()
}

#[test]
fn the_call_tree_is_the_recordings_calls_from_toplevel_down() {
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    let recording = record_two_branches(&root.path().join("run"), &source);

    let (data, report) = collect_ok(&options(vec![recording], &patch_adding(SOURCE, 4, 4)));

    assert_eq!(call_tree(&data), "<toplevel>(main(a(a1),b(b1)))");
    assert!(!report.call_tree_truncated);
}

#[test]
fn a_truncated_call_tree_keeps_the_top_levels_and_says_it_was_truncated() {
    // Breadth-first, so the nodes the budget keeps are the top of the call
    // structure: with five nodes, both of `main`'s children are kept and only
    // one grandchild, rather than one branch followed all the way down.
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    let recording = record_two_branches(&root.path().join("run"), &source);

    let mut options = options(vec![recording], &patch_adding(SOURCE, 4, 4));
    options.max_call_nodes = 5;
    let (data, report) = collect_ok(&options);

    assert_eq!(call_tree(&data), "<toplevel>(main(a(a1),b))");
    assert!(report.call_tree_truncated, "truncation is reported, never silent");
}

#[test]
fn the_call_node_budget_is_shared_by_all_the_recordings_of_a_collection() {
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    // `<toplevel>` → `main` → `f`: three nodes each.
    let record = |name: &str| {
        Recording::start(&root.path().join(name), &source)
            .step(2)
            .call("main", 3)
            .step(4)
            .call("f", 10)
            .step(11)
            .finish()
    };
    let recordings = vec![record("first"), record("second")];

    // Four nodes: the first recording's three, then the second one's root.
    let mut four = options(recordings.clone(), &patch_adding(SOURCE, 4, 4));
    four.max_call_nodes = 4;
    let (data, report) = collect_ok(&four);
    let nodes = &data.call_trace.as_ref().expect("a call tree").nodes;
    assert_eq!(count_nodes(nodes), 4);
    assert_eq!(shape(nodes), "<toplevel>(main(f)),<toplevel>");
    assert!(report.call_tree_truncated);

    // Two nodes: the first recording is cut, and the second, which gets no
    // budget at all, does not clear the flag the first one raised.
    let mut two = options(recordings, &patch_adding(SOURCE, 4, 4));
    two.max_call_nodes = 2;
    let (data, report) = collect_ok(&two);
    assert_eq!(call_tree(&data), "<toplevel>(main)");
    assert!(report.call_tree_truncated);
}

#[test]
fn a_recorded_path_is_matched_to_the_review_file_on_whole_components_longest_first() {
    // The patch names files relative to the repository; the recording names
    // them however the program ran. `xmain.review` is not `main.review`, and a
    // path ending in `src/a/main.review` belongs to that file, not to a review
    // file that is merely called `main.review`.
    let root = tempfile::tempdir().expect("tempdir");
    let project = root.path().join("project");
    let recording = Recording::start(&root.path().join("run"), &project.join("main.review"))
        .step_at(&project.join("src/a/main.review"), 3)
        .step_at(&project.join("xmain.review"), 7)
        .step_at(&project.join("main.review"), 9)
        .finish();
    let patch = format!(
        "{}{}",
        patch_adding("main.review", 9, 9),
        patch_adding("src/a/main.review", 3, 3)
    );

    let (data, _) = collect_ok(&options(vec![recording], &patch));

    assert_eq!(coverage(file(&data, "main.review")), vec![(9, 1)]);
    assert_eq!(coverage(file(&data, "src/a/main.review")), vec![(3, 1)]);
}

fn sha256_hex(text: &str) -> String {
    Sha256::digest(text.as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

#[cfg(unix)] // the recording's `files/` copy mirrors a POSIX absolute path
#[test]
fn the_reviewed_source_is_the_working_tree_file_then_the_recordings_copy() {
    // Read from the working tree first (that is what the review is OF), then
    // from the copy the recording kept of what the program actually ran.
    let root = tempfile::tempdir().expect("tempdir");
    let repo = root.path().join("repo");
    let working_tree = "fn reviewed() {}\n";
    // The hash is hex with two digits a byte; this content has a byte below
    // 0x10, so a digest written without zero padding would differ from it.
    assert!(Sha256::digest(working_tree.as_bytes()).iter().any(|b| *b < 0x10));
    std::fs::create_dir_all(&repo).expect("mkdir repo");
    std::fs::write(repo.join(SOURCE), working_tree).expect("write the working tree file");

    // The program ran from a build directory that no longer exists; the
    // recording kept its own copy under `files/<absolute path>`.
    let ran_from = root.path().join("build").join(SOURCE);
    let recording = Recording::start(&root.path().join("run"), &ran_from).step(2).finish();
    let copy = recording
        .join("files")
        .join(ran_from.to_string_lossy().trim_start_matches('/'));
    let recorded = "fn as_recorded() {}\n";
    std::fs::create_dir_all(copy.parent().expect("parent")).expect("mkdir files/");
    std::fs::write(&copy, recorded).expect("write the recorded copy");

    let patch = patch_adding(SOURCE, 2, 2);
    let mut with_repo = options(vec![recording.clone()], &patch);
    with_repo.repo_root = Some(repo.clone());
    let (data, _) = collect_ok(&with_repo);
    let reviewed = file(&data, SOURCE);
    assert_eq!(reviewed.source_content, working_tree);
    assert_eq!(reviewed.content_hash, sha256_hex(working_tree));

    let (data, _) = collect_ok(&options(vec![recording], &patch));
    let reviewed = file(&data, SOURCE);
    assert_eq!(reviewed.source_content, recorded);
    assert_eq!(reviewed.content_hash, sha256_hex(recorded));

    // Neither readable: both empty, never a placeholder.
    let bare = Recording::start(&root.path().join("bare"), &ran_from).step(2).finish();
    let (data, _) = collect_ok(&options(vec![bare], &patch));
    let reviewed = file(&data, SOURCE);
    assert_eq!(
        (reviewed.source_content.as_str(), reviewed.content_hash.as_str()),
        ("", "")
    );
}

#[test]
fn the_dataset_carries_the_commits_and_title_it_was_given_and_invents_none() {
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join(SOURCE);
    let recording = Recording::start(&root.path().join("run"), &source).step(2).finish();
    let patch = patch_adding(SOURCE, 2, 2);

    let mut given = options(vec![recording.clone()], &patch);
    given.commit_sha = "1111111111111111111111111111111111111111".to_string();
    given.base_commit_sha = "2222222222222222222222222222222222222222".to_string();
    given.session_title = "Loop change".to_string();
    let (data, _) = collect_ok(&given);
    assert_eq!(data.commit_sha, given.commit_sha);
    assert_eq!(data.base_commit_sha, given.base_commit_sha);
    assert_eq!(data.session_title, "Loop change");
    assert!(data.test_results.is_empty() && data.session.is_none());

    let (data, _) = collect_ok(&options(vec![recording], &patch));
    assert_eq!(
        (
            data.commit_sha.as_str(),
            data.base_commit_sha.as_str(),
            data.session_title.as_str()
        ),
        ("", "", "")
    );
}

/// The loop is found in the parsed source, so this case reviews Python, whose
/// grammar the `syntax-highlight` feature supplies.
#[cfg(feature = "syntax-highlight")]
#[test]
fn a_loop_reports_its_iterations_summed_over_every_execution_collected() {
    // "Several executions of the same function share one loop; the review
    // reports the total across them."
    let root = tempfile::tempdir().expect("tempdir");
    let source = root.path().join("loop.py");
    let program = "\
def work(n):
    total = 0
    for i in range(n):
        total += i
    return total


work(2)
work(2)
";
    std::fs::write(&source, program).expect("write the reviewed source");
    let mut recording = Recording::start(&root.path().join("run"), &source);
    for call_site in [8, 9] {
        recording = recording.step(call_site).call("work", 1).step(2);
        for line in [3, 4, 3, 4, 3] {
            recording = recording.step(line);
        }
        recording = recording.step(5).ret();
    }
    let recording = recording.finish();

    let loops = |flows: usize| {
        let mut options = options(vec![recording.clone()], &patch_adding("loop.py", 4, 4));
        options.max_flows_per_function = flows;
        let (data, _) = collect_ok(&options);
        let reviewed = file(&data, "loop.py");
        assert_eq!(reviewed.flow.len(), flows);
        let loops: Vec<(u32, u32)> = reviewed
            .loops
            .iter()
            .map(|l| (l.start_line, l.total_iterations))
            .collect();
        loops
    };
    let one = loops(1);
    let both = loops(2);
    assert_eq!(one.len(), 1, "one loop, at line 3: {one:?}");
    assert_eq!(one[0].0, 3);
    assert!(one[0].1 > 0, "{one:?}");
    assert_eq!(both, vec![(3, 2 * one[0].1)], "the second execution adds to the first");
}
