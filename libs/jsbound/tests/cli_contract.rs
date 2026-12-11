//! The `ct-jsbound` command line's documented contract (`src/cli.rs`): usage
//! errors exit 2 and name the problem, a staging directory contributes its
//! regular files only, `events --limit` takes 1 to 2000, and every document
//! written to a file is one line ending in a newline.
//!
//! Every case runs the real binary, as the ingest's finaliser does.

mod support;

use std::fs;
use std::path::{Path, PathBuf};

use serde_json::Value;
use support::*;

/// Stage the fixture session under `dir/batches` and assemble it into
/// `dir/recording.ct`; returns the recording's path.
fn recording(dir: &Path) -> PathBuf {
    let staged = stage(&dir.join("batches"), &session_batches());
    let out = dir.join("recording.ct");
    assemble_files(&out, &staged, &[]);
    out
}

fn path(p: &Path) -> &str {
    p.to_str().unwrap()
}

/// `ct-jsbound assemble` with `extra` options before the batch paths.
fn assemble_status(out: &Path, inputs: &[PathBuf], extra: &[&str]) -> (i32, String) {
    let mut args = vec![
        "assemble",
        "--recording-id",
        RECORDING_ID,
        "--out",
        path(out),
    ];
    args.extend_from_slice(extra);
    args.extend(inputs.iter().map(|p| path(p)));
    let (code, _, stderr) = ct_jsbound(&args);
    (code, stderr)
}

/// `--idle` and `--session-cap` choose how an unended session ends, so they
/// are exclusive and each is given once: two of them is a usage error (exit
/// 2), not the last one silently winning, and nothing is written.
#[test]
fn idle_and_session_cap_are_exclusive() {
    let tmp = tempfile::tempdir().unwrap();
    let mut unended = session_batches();
    unended.pop();
    let staged = stage(&tmp.path().join("b"), &unended);
    let out = tmp.path().join("x.ct");
    // Negative control: either one alone ends the session and exits 0.
    for one in ["--idle", "--session-cap"] {
        assert_eq!(assemble_status(&out, &staged, &[one]).0, 0, "{one}");
        fs::remove_file(&out).unwrap();
    }
    for both in [
        ["--idle", "--session-cap"],
        ["--session-cap", "--idle"],
        ["--idle", "--idle"],
    ] {
        let (code, stderr) = assemble_status(&out, &staged, &both);
        assert_eq!(code, 2, "{both:?}: {stderr}");
        assert!(stderr.contains("exclusive"), "{both:?}: {stderr}");
        assert!(!out.exists(), "{both:?}: a usage error wrote the recording");
    }
}

/// An option `assemble` does not know is a usage error that names it (exit
/// 2), never a batch path to read (which would exit 1 with a read error).
#[test]
fn assemble_refuses_an_unknown_option_by_name() {
    let tmp = tempfile::tempdir().unwrap();
    let staged = stage(&tmp.path().join("b"), &session_batches());
    let out = tmp.path().join("x.ct");
    let (code, stderr) = assemble_status(&out, &staged, &["--verbose"]);
    assert_eq!(code, 2, "{stderr}");
    assert!(stderr.contains("unknown option --verbose"), "{stderr}");
    assert!(!out.exists());
}

/// A staging directory contributes its regular files: a subdirectory in it
/// (for instance one a staging tool keeps its own state in) is not a batch
/// and does not fail the assembly.
#[test]
fn a_staging_directory_contributes_only_its_regular_files() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("staging");
    stage(&dir, &session_batches());
    fs::create_dir(dir.join("nested")).unwrap();
    fs::write(dir.join("nested").join("4"), b"not a batch").unwrap();
    let out = tmp.path().join("x.ct");
    let (code, stderr) = assemble_status(&out, std::slice::from_ref(&dir), &[]);
    assert_eq!(code, 0, "{stderr}");
    // The same recording as from the batch files themselves.
    let direct = tmp.path().join("direct.ct");
    let files: Vec<PathBuf> = (0..4).map(|b| dir.join(b.to_string())).collect();
    assert_eq!(
        fs::read(&out).unwrap(),
        assemble_files(&direct, &files, &[])
    );
}

/// `events --limit` takes 1 to 2000 (`MAX_EVENTS`) inclusive: 2000 itself
/// is served.
#[test]
fn events_accepts_the_largest_limit() {
    let tmp = tempfile::tempdir().unwrap();
    let ct = recording(tmp.path());
    let (code, stdout, stderr) = ct_jsbound(&["events", path(&ct), "--limit", "2000"]);
    assert_eq!(code, 0, "{stderr}");
    let page: Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(page["truncated"], false);
    // Header, Env, 12 seqs and End.
    assert_eq!(page["events"].as_array().unwrap().len(), 15);
    for refused in ["2001", "0"] {
        assert_eq!(ct_jsbound(&["events", path(&ct), "--limit", refused]).0, 2);
    }
}

/// A document written to a file (`narrate --out`, `events --out`, `assemble
/// --summary`) is one line of JSON ending in one newline: for `narrate` and
/// `events`, exactly what the command prints without `--out`.
#[test]
fn documents_written_to_files_end_in_one_newline() {
    let tmp = tempfile::tempdir().unwrap();
    let ct = recording(tmp.path());
    for command in ["narrate", "events"] {
        let out = tmp.path().join(format!("{command}.json"));
        let (code, stdout, stderr) = ct_jsbound(&[command, path(&ct)]);
        assert_eq!(code, 0, "{stderr}");
        let document = stdout.strip_suffix('\n').expect("stdout ends in a newline");
        assert!(!document.contains('\n'), "{command}: one line");
        let (code, _, stderr) = ct_jsbound(&[command, path(&ct), "--out", path(&out)]);
        assert_eq!(code, 0, "{stderr}");
        assert_eq!(
            fs::read_to_string(&out).unwrap(),
            format!("{document}\n"),
            "{command}"
        );
    }

    let staged = stage(&tmp.path().join("b2"), &session_batches());
    let summary = tmp.path().join("summary.json");
    let (code, stderr) = assemble_status(
        &tmp.path().join("again.ct"),
        &staged,
        &["--summary", path(&summary)],
    );
    assert_eq!(code, 0, "{stderr}");
    let text = fs::read_to_string(&summary).unwrap();
    let line = text
        .strip_suffix('\n')
        .expect("the summary ends in a newline");
    assert!(!line.contains('\n'), "the summary is one line: {text:?}");
    serde_json::from_str::<Value>(line).unwrap();
}
