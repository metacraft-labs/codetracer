//! `cli::run`, the `replay-server review-collect` entry point: it finds the
//! recordings, reads the patch (a patch file, or `git diff` over a commit
//! range), and writes `<output>/review.json`, or refuses before writing
//! anything.

use std::path::{Path, PathBuf};
use std::process::Command;

use super::super::cli::{REVIEW_JSON_NAME, ReviewCollectArgs, run};
use super::super::json::DeepReviewData;
use super::{Recording, file, patch_adding, unreadable_recording};

const SOURCE: &str = "app.review";

/// The dataset `ct review <output>` would open.
fn read_dataset(output: &Path) -> DeepReviewData {
    let text = std::fs::read_to_string(output.join(REVIEW_JSON_NAME)).expect("review.json was written");
    serde_json::from_str(&text).expect("review.json is a DeepReview dataset")
}

/// `main` calls `work` twice and `work` runs line 11.
fn record_work_twice(recordings: &Path, ran_from: &Path) -> PathBuf {
    Recording::start(&recordings.join("run"), ran_from)
        .step(2)
        .call("main", 3)
        .step(4)
        .call("work", 10)
        .step(11)
        .ret()
        .step(5)
        .call("work", 10)
        .step(11)
        .ret()
        .step(6)
        .finish()
}

/// Run `args`, which must be refused, and return why; nothing may be written.
fn refusal(args: &ReviewCollectArgs) -> String {
    let error = run(args).expect_err("the run must be refused").to_string();
    assert!(
        !args.output.join(REVIEW_JSON_NAME).exists(),
        "a refused run wrote a dataset anyway: {error}"
    );
    error
}

#[test]
fn a_patch_file_run_writes_the_dataset_with_the_given_title_and_the_repositorys_sources() {
    let root = tempfile::tempdir().expect("tempdir");
    // The program ran from a build directory; the review is of the checkout.
    let repo = root.path().join("checkout");
    std::fs::create_dir_all(&repo).expect("mkdir checkout");
    std::fs::write(repo.join(SOURCE), "fn work() {}\n").expect("write the reviewed source");
    let recordings = root.path().join("recordings");
    record_work_twice(&recordings, &root.path().join("build").join(SOURCE));
    let patch = root.path().join("change.patch");
    std::fs::write(&patch, patch_adding(SOURCE, 11, 11)).expect("write the patch");
    let output = root.path().join("out");

    let report = run(&ReviewCollectArgs {
        repo: Some(repo),
        diff_file: Some(patch),
        recordings,
        output: output.clone(),
        preset: Some("minimal".to_string()),
        session_title: Some("Loop change".to_string()),
        ..ReviewCollectArgs::default()
    })
    .expect("the run collects");

    assert_eq!(report.recordings_collected, 1);
    let data = read_dataset(&output);
    assert_eq!(data.session_title, "Loop change");
    // A patch file names no commits, so the dataset carries none.
    assert_eq!((data.commit_sha.as_str(), data.base_commit_sha.as_str()), ("", ""));
    let reviewed = file(&data, SOURCE);
    assert_eq!(
        reviewed.source_content, "fn work() {}\n",
        "read from the repository given"
    );
    // `--preset minimal` keeps one execution per function.
    assert_eq!((report.flow_executions, reviewed.flow.len()), (1, 1));
    let work = reviewed.functions.iter().find(|f| f.name == "work").expect("work");
    assert_eq!((work.call_count, work.execution_count), (2, 1));
}

#[test]
fn an_unknown_preset_is_refused_by_name() {
    let root = tempfile::tempdir().expect("tempdir");
    let recordings = root.path().join("recordings");
    record_work_twice(&recordings, &root.path().join(SOURCE));
    let patch = root.path().join("change.patch");
    std::fs::write(&patch, patch_adding(SOURCE, 11, 11)).expect("write the patch");

    let error = refusal(&ReviewCollectArgs {
        diff_file: Some(patch),
        recordings,
        output: root.path().join("out"),
        preset: Some("thorough".to_string()),
        ..ReviewCollectArgs::default()
    });
    assert!(error.contains("thorough"), "{error}");
}

#[test]
fn a_run_without_recordings_is_refused() {
    let root = tempfile::tempdir().expect("tempdir");
    let patch = root.path().join("change.patch");
    std::fs::write(&patch, patch_adding(SOURCE, 1, 1)).expect("write the patch");
    let args = |recordings: PathBuf| ReviewCollectArgs {
        diff_file: Some(patch.clone()),
        recordings,
        output: root.path().join("out"),
        ..ReviewCollectArgs::default()
    };

    let missing = refusal(&args(root.path().join("nowhere")));
    assert!(missing.contains("no recordings directory"), "{missing}");

    let empty = root.path().join("empty");
    std::fs::create_dir_all(empty.join("not-a-recording")).expect("mkdir");
    let none = refusal(&args(empty));
    assert!(none.contains("no materialized recordings"), "{none}");
}

#[test]
fn a_run_over_an_empty_diff_is_refused() {
    let root = tempfile::tempdir().expect("tempdir");
    let recordings = root.path().join("recordings");
    record_work_twice(&recordings, &root.path().join(SOURCE));
    let patch = root.path().join("empty.patch");
    std::fs::write(&patch, "").expect("write the patch");

    let error = refusal(&ReviewCollectArgs {
        diff_file: Some(patch),
        recordings,
        output: root.path().join("out"),
        ..ReviewCollectArgs::default()
    });
    assert!(error.contains("the diff is empty"), "{error}");
}

#[test]
fn a_run_where_no_recording_could_be_read_writes_nothing_and_names_each_one() {
    let root = tempfile::tempdir().expect("tempdir");
    let recordings = root.path().join("recordings");
    unreadable_recording(&recordings.join("broken"));
    let patch = root.path().join("change.patch");
    std::fs::write(&patch, patch_adding(SOURCE, 1, 1)).expect("write the patch");

    let error = refusal(&ReviewCollectArgs {
        diff_file: Some(patch),
        recordings,
        output: root.path().join("out"),
        ..ReviewCollectArgs::default()
    });
    assert!(error.contains("none of the 1 recordings"), "{error}");
    assert!(error.contains("broken"), "{error}");
}

/// Run `git` in `repo` for a fixture. The identity is the fixture's own and
/// signing is off, so the user's configuration cannot change the commits.
fn git(repo: &Path, args: &[&str]) -> String {
    let output = Command::new("git")
        .arg("-C")
        .arg(repo)
        .args(["-c", "commit.gpgsign=false"])
        .args(args)
        .env("GIT_AUTHOR_NAME", "deepreview-test")
        .env("GIT_AUTHOR_EMAIL", "deepreview-test@example.invalid")
        .env("GIT_COMMITTER_NAME", "deepreview-test")
        .env("GIT_COMMITTER_EMAIL", "deepreview-test@example.invalid")
        .output()
        .expect("run git");
    assert!(
        output.status.success(),
        "git {args:?} failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8_lossy(&output.stdout).trim().to_string()
}

const HEAD_SOURCE: &str = "fn main() {\n    work(3);\n}\n";

/// A repository with three commits of `app.review`, oldest first, and a
/// subdirectory; the working tree is the last commit.
fn repository(dir: &Path) -> Vec<String> {
    std::fs::create_dir_all(dir.join("sub")).expect("mkdir the repository");
    std::fs::write(dir.join("sub/notes.txt"), "notes\n").expect("write notes");
    git(dir, &["init", "-q"]);
    let mut commits = vec![];
    for text in ["fn main() {}\n", "fn main() {\n    work(1);\n}\n", HEAD_SOURCE] {
        std::fs::write(dir.join(SOURCE), text).expect("write the source");
        git(dir, &["add", "-A"]);
        git(dir, &["commit", "-q", "-m", "change"]);
        commits.push(git(dir, &["rev-parse", "HEAD"]));
    }
    commits
}

#[test]
fn a_commit_range_names_the_commit_reviewed_and_the_one_it_is_against() {
    let root = tempfile::tempdir().expect("tempdir");
    let repo = root.path().join("repo");
    let commits = repository(&repo);
    let recordings = root.path().join("recordings");
    Recording::start(&recordings.join("run"), &repo.join(SOURCE))
        .step(2)
        .finish();

    // `BASE..` and a bare `BASE` both mean "up to HEAD".
    let cases = [
        ("HEAD~1..HEAD", &commits[2], &commits[1]),
        ("HEAD~1..", &commits[2], &commits[1]),
        ("HEAD~1", &commits[2], &commits[1]),
        ("HEAD~2..HEAD~1", &commits[1], &commits[0]),
    ];
    for (index, (spec, reviewed, base)) in cases.into_iter().enumerate() {
        let output = root.path().join(format!("out-{index}"));
        run(&ReviewCollectArgs {
            repo: Some(repo.clone()),
            diff_spec: Some(spec.to_string()),
            recordings: recordings.clone(),
            output: output.clone(),
            ..ReviewCollectArgs::default()
        })
        .unwrap_or_else(|e| panic!("{spec}: {e}"));
        let data = read_dataset(&output);
        assert_eq!(
            (&data.commit_sha, &data.base_commit_sha),
            (reviewed, base),
            "--diff {spec}"
        );
    }
}

#[test]
fn a_repository_given_by_a_subdirectory_is_read_from_its_top_level() {
    // `git diff` names paths from the top of the repository, so that is
    // where the reviewed sources are read from.
    let root = tempfile::tempdir().expect("tempdir");
    let repo = root.path().join("repo");
    repository(&repo);
    let recordings = root.path().join("recordings");
    Recording::start(&recordings.join("run"), &root.path().join("build").join(SOURCE))
        .step(2)
        .finish();
    let output = root.path().join("out");

    run(&ReviewCollectArgs {
        repo: Some(repo.join("sub")),
        diff_spec: Some("HEAD~1..HEAD".to_string()),
        recordings,
        output: output.clone(),
        ..ReviewCollectArgs::default()
    })
    .expect("the run collects");

    let data = read_dataset(&output);
    let reviewed = file(&data, SOURCE);
    assert_eq!(reviewed.source_content, HEAD_SOURCE);
    assert_eq!(reviewed.diff.status, "M");
    assert_eq!(coverage_lines(&data), vec![2]);
}

fn coverage_lines(data: &DeepReviewData) -> Vec<u32> {
    file(data, SOURCE).coverage.iter().map(|line| line.line).collect()
}
