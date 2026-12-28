//! `replay-server review-collect` — the materialized half of
//! `ct review collect`.
//!
//! `ct` (Nim) can only reach a collector as a subprocess, and RV-3's dispatch
//! chooses this one by inspecting the recordings
//! (`src/ct/review_cli.nim::routeReviewCollect`).  The flag set is therefore
//! deliberately the *same* as the one `ct review collect` accepts and the same
//! one the native collector's hidden `review-data collect` group accepts —
//! `--repo` / `--diff` / `--diff-file` / `--recordings` / `--output` /
//! `--preset` / `--progress` — so ct's translation is a rename of the verb and
//! nothing else, and so a user who reads `CLI-Reference.md` gets the same
//! answers whichever collector runs.
//!
//! One documented difference, and it is a fix rather than a divergence:
//! `--repo` + `--diff` work here on a stock build.  The native collector reads
//! a repository only when it was compiled with its optional `git2-support`
//! Cargo feature (RV-1 judgement call 4), so its CI templates were rewritten
//! to generate a patch and pass `--diff-file`.  This collector shells out to
//! `git`, which is already a hard requirement of `ct record --with-diff`.

use std::error::Error;
use std::path::{Path, PathBuf};
use std::process::Command;

use crate::materialized_source::is_materialized_recording;

use super::collector::{CollectOptions, CollectReport, collect};
use super::unified_diff::parse_unified_diff;

/// The file `ct review <DIR>` opens.  Mirrored on the ct side by
/// `review_cli.ReviewDatasetJsonName`.
pub const REVIEW_JSON_NAME: &str = "review.json";

/// Parsed `review-collect` arguments.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct ReviewCollectArgs {
    pub repo: Option<PathBuf>,
    pub diff_spec: Option<String>,
    pub diff_file: Option<PathBuf>,
    pub recordings: PathBuf,
    pub output: PathBuf,
    /// Accepted and recorded so the flag is not silently dropped; see
    /// [`apply_preset`] for what each one changes.
    pub preset: Option<String>,
    pub progress: bool,
    pub session_title: Option<String>,
    /// Recordings whose sources may also be read at their recorded paths on
    /// this host (`CollectOptions::host_reads_for`).
    pub host_reads_for: Vec<PathBuf>,
}

/// Collection detail levels, matching the native collector's names.
///
/// The knob a materialized collection actually has is how much flow it keeps:
/// coverage is exhaustive and costs nothing extra, flow is a replay per
/// function execution.  A preset that changed nothing would be a lie, and one
/// that dropped coverage would make the review useless, so the presets scale
/// the flow budget and the value-rendering cap.
pub fn apply_preset(options: &mut CollectOptions, preset: &str) -> Result<(), Box<dyn Error>> {
    match preset {
        "minimal" => {
            options.max_flows_per_function = 1;
            options.max_call_nodes = 2_000;
            options.max_value_chars = 64;
        }
        "default" => {}
        "comprehensive" => {
            options.max_flows_per_function = 128;
            options.max_call_nodes = 200_000;
            options.max_value_chars = 1_024;
        }
        other => {
            return Err(format!("unknown --preset '{other}': expected default, minimal or comprehensive").into());
        }
    }
    Ok(())
}

/// Recording directories inside `dir`, sorted, excluding anything that is not
/// a materialized recording.
///
/// Sorted so a dataset collected twice from the same directory has its
/// recordings in the same order on every filesystem — the trace-context list
/// the GUI shows is built from it.
pub fn discover_recordings(dir: &Path) -> Result<Vec<PathBuf>, Box<dyn Error>> {
    if !dir.is_dir() {
        return Err(format!("no recordings directory at '{}'", dir.display()).into());
    }
    let mut found: Vec<PathBuf> = std::fs::read_dir(dir)?
        .filter_map(|entry| entry.ok())
        .map(|entry| entry.path())
        .filter(|path| path.is_dir() && is_materialized_recording(path))
        .collect();
    // A `--recordings` pointed straight at one recording is a natural thing to
    // type and costs nothing to accept.
    if found.is_empty() && is_materialized_recording(dir) {
        found.push(dir.to_path_buf());
    }
    found.sort();
    Ok(found)
}

/// Options that make `git` answer by itself; the same as `quietGitArgs` in
/// `common/git_args.nim`, which says what each one is for.
const QUIET_OPTIONS: &[&str] = &[
    "core.fsmonitor=false",
    "log.showSignature=false",
    "core.hooksPath=/dev/null",
    "credential.helper=",
    "protocol.allow=never",
    "protocol.ssh.allow=never",
    "protocol.ext.allow=never",
    "protocol.fd.allow=never",
    "protocol.file.allow=never",
    "protocol.git.allow=never",
    "protocol.http.allow=never",
    "protocol.https.allow=never",
    "protocol.ftp.allow=never",
    "protocol.ftps.allow=never",
];

/// Why nothing is read with the git that printed `version`; the rule and the
/// words of `gitRefusal` in `common/git_args.nim`.
fn git_refusal(version: &str) -> Option<String> {
    let mut numbers = version
        .strip_prefix("git version ")
        .unwrap_or("")
        .split(['.', ' ', '-', '\n', '\r'])
        .map(|number| number.parse::<u16>().ok());
    let found = match (numbers.next().flatten(), numbers.next().flatten()) {
        (Some(major), Some(minor)) if (major, minor) >= (2, 36) => return None,
        (Some(major), Some(minor)) => format!("found git {major}.{minor}"),
        _ => "the git found here does not say which version it is".to_string(),
    };
    Some(format!("CodeTracer needs git 2.36 or newer, and {found}"))
}

/// The options that give each filter of the repository empty, as
/// `common/git_args.nim` does: their names are asked first.
fn without_filters(repo: &Path) -> Result<Vec<String>, Box<dyn Error>> {
    let keys = git(repo, &["config", "-z", "--name-only", "--list"])?;
    let mut options = Vec::new();
    for key in keys.split('\0') {
        let Some(name) = key
            .strip_prefix("filter.")
            .and_then(|rest| rest.rsplit_once('.'))
            .map(|(name, _)| name)
        else {
            continue;
        };
        if name.contains('=') {
            return Err("the repository has a filter whose name holds `=`".into());
        }
        for setting in ["clean=", "smudge=", "process=", "required=false"] {
            options.push("-c".to_string());
            options.push(format!("filter.{name}.{setting}"));
        }
    }
    Ok(options)
}

/// Run `git` inside `repo` and return its stdout, or an error naming the
/// command that failed.
fn git(repo: &Path, args: &[&str]) -> Result<String, Box<dyn Error>> {
    let output = Command::new("git")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_ALLOW_PROTOCOL", ":")
        .arg("-C")
        .arg(repo)
        .arg("--no-pager")
        .args(QUIET_OPTIONS.iter().flat_map(|option| ["-c", option]))
        .args(args)
        .output()
        .map_err(|e| format!("could not run git: {e}"))?;
    if !output.status.success() {
        return Err(format!(
            "git {} failed in {}: {}",
            args.join(" "),
            repo.display(),
            String::from_utf8_lossy(&output.stderr).trim()
        )
        .into());
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}

/// Resolve a `BASE..HEAD` spec into the two commit SHAs it names.
///
/// Failure is not fatal: a review whose commit SHAs are unknown is still a
/// review, and the dataset says so by carrying empty strings rather than a run
/// of zeros.
fn resolve_commits(repo: &Path, spec: &str) -> (String, String) {
    let (base, head) = match spec.split_once("..") {
        Some((base, head)) => (base, if head.is_empty() { "HEAD" } else { head }),
        None => (spec, "HEAD"),
    };
    let resolve = |rev: &str| {
        git(repo, &["rev-parse", rev])
            .map(|text| text.trim().to_string())
            .unwrap_or_default()
    };
    (resolve(head), resolve(base))
}

/// The patch a collection is over, and whatever commit identity came with it.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct DiffSource {
    /// Unified diff text.
    pub patch: String,
    /// Repository root the patch's relative paths are against, when known.
    pub repo_root: Option<PathBuf>,
    /// Commit the review is of, or `""`.
    pub commit_sha: String,
    /// Commit the review is against, or `""`.
    pub base_commit_sha: String,
}

/// Read the patch a collection is over.
fn read_diff(args: &ReviewCollectArgs) -> Result<DiffSource, Box<dyn Error>> {
    if let Some(path) = &args.diff_file {
        let patch = std::fs::read_to_string(path)
            .map_err(|e| format!("could not read --diff-file '{}': {e}", path.display()))?;
        // A patch file names no commits, so the dataset carries none.  The
        // repository is still useful when one was given, because the patch's
        // paths are relative to it.
        return Ok(DiffSource {
            patch,
            repo_root: args.repo.clone(),
            ..DiffSource::default()
        });
    }
    let (Some(repo), Some(spec)) = (&args.repo, &args.diff_spec) else {
        return Err("a diff is required: pass --repo <DIR> with --diff <BASE..HEAD>, or --diff-file <PATH>".into());
    };
    let root = git(repo, &["rev-parse", "--show-toplevel"])
        .map(|text| PathBuf::from(text.trim()))
        .unwrap_or_else(|_| repo.clone());
    if let Some(refusal) = git_refusal(&git(repo, &["--version"])?) {
        return Err(refusal.into());
    }
    let filters = without_filters(repo)?;
    let mut diff: Vec<&str> = filters.iter().map(String::as_str).collect();
    diff.extend([
        "diff",
        "--no-ext-diff",
        "--no-textconv",
        "--submodule=short",
        "--ignore-submodules=dirty",
        spec,
    ]);
    let patch = git(repo, &diff)?;
    let (commit_sha, base_commit_sha) = resolve_commits(repo, spec);
    Ok(DiffSource {
        patch,
        repo_root: Some(root),
        commit_sha,
        base_commit_sha,
    })
}

/// Execute a `review-collect` run: collect, then write `<output>/review.json`.
///
/// Writing the JSON here rather than in a separate export step is the same
/// property RV-1 established for the native path: one command in, one command
/// out, and `ct review <the same DIR>` opens what was just produced.
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
pub fn run(args: &ReviewCollectArgs) -> Result<CollectReport, Box<dyn Error>> {
    let recordings = discover_recordings(&args.recordings)?;
    if recordings.is_empty() {
        return Err(format!(
            "no materialized recordings in '{}': a recording is a directory holding a *.ct container \
             or a trace.bin",
            args.recordings.display()
        )
        .into());
    }

    let source = read_diff(args)?;
    let diff = parse_unified_diff(&source.patch);
    if diff.files.is_empty() {
        return Err("the diff is empty: there is nothing to review".into());
    }

    let mut options = CollectOptions {
        recordings,
        diff,
        repo_root: source.repo_root,
        commit_sha: source.commit_sha,
        base_commit_sha: source.base_commit_sha,
        session_title: args.session_title.clone().unwrap_or_default(),
        progress: args.progress,
        host_reads_for: args.host_reads_for.clone(),
        ..CollectOptions::default()
    };
    if let Some(preset) = &args.preset {
        apply_preset(&mut options, preset)?;
    }

    let (data, report) = collect(&options)?;
    if report.recordings_collected == 0 {
        let detail = report
            .recordings_failed
            .iter()
            .map(|(path, error)| format!("\n    {}: {error}", path.display()))
            .collect::<String>();
        return Err(format!(
            "none of the {} recordings in '{}' could be read, so no dataset was written:{detail}",
            report.recordings_failed.len(),
            args.recordings.display()
        )
        .into());
    }

    std::fs::create_dir_all(&args.output)?;
    let json_path = args.output.join(REVIEW_JSON_NAME);
    let text = serde_json::to_string_pretty(&data)?;
    std::fs::write(&json_path, text)?;

    println!(
        "LiveDiff collect complete: {} recordings collected, {} files, {} with coverage, {} function executions",
        report.recordings_collected, report.files_in_diff, report.files_with_coverage, report.flow_executions
    );
    for (path, error) in &report.recordings_failed {
        eprintln!("warning: skipped recording '{}': {error}", path.display());
    }
    if report.call_tree_truncated {
        eprintln!("warning: the call tree was truncated at the node budget; raise it with --preset comprehensive");
    }
    println!("Review dataset ready: {}", json_path.display());
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn presets_scale_the_flow_budget_and_nothing_silently() {
        let mut minimal = CollectOptions::default();
        apply_preset(&mut minimal, "minimal").expect("minimal");
        let mut default = CollectOptions::default();
        apply_preset(&mut default, "default").expect("default");
        let mut comprehensive = CollectOptions::default();
        apply_preset(&mut comprehensive, "comprehensive").expect("comprehensive");

        assert!(minimal.max_flows_per_function < default.max_flows_per_function);
        assert!(default.max_flows_per_function < comprehensive.max_flows_per_function);
        assert!(minimal.max_value_chars < comprehensive.max_value_chars);
    }

    #[test]
    fn an_unknown_preset_is_refused_by_name() {
        let mut options = CollectOptions::default();
        let error = apply_preset(&mut options, "thorough").expect_err("must refuse");
        let text = error.to_string();
        assert!(text.contains("thorough"), "{text}");
        assert!(text.contains("comprehensive"), "{text}");
    }

    #[test]
    fn a_diff_needs_a_repo_and_a_spec_or_a_patch_file() {
        let error = read_diff(&ReviewCollectArgs::default()).expect_err("must refuse");
        assert!(error.to_string().contains("--diff-file"), "{error}");
    }

    /// `git` answers without the repository's helper; a plain `git status` in
    /// the same repository uses it.
    #[test]
    fn an_old_or_unreadable_git_is_refused_by_its_version() {
        for version in [
            "git version 2.36.0\n",
            "git version 2.39.5 (Apple Git-154)\n",
            "git version 3.0",
        ] {
            assert_eq!(git_refusal(version), None, "{version}");
        }
        for (version, found) in [
            ("git version 2.35.8\n", "found git 2.35"),
            ("git version 2.\n", "does not say"),
            ("hello\n", "does not say"),
            ("", "does not say"),
        ] {
            let refusal = git_refusal(version).expect(version);
            assert!(refusal.contains(found) && refusal.contains("2.36"), "{refusal}");
        }
    }

    #[test]
    #[cfg(unix)]
    fn git_answers_by_itself() {
        let dir = std::env::temp_dir().join(format!("deepreview_git_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("a scratch directory");
        let script = r#"
            set -e
            cd "$1"
            git -c init.defaultBranch=main init -q .
            git config user.name t
            git config user.email t@test.invalid
            printf 'one\n' > a.txt
            git add a.txt
            git commit -q -m one
            printf 'two\n' > a.txt
            printf '#!/bin/sh\necho x >> "%s/.git/started"\n' "$PWD" > .git/start.sh
            chmod +x .git/start.sh
            printf '*.txt diff=named filter=named\n' > .git/info/attributes
            git config filter.named.clean "$PWD/.git/start.sh"
            git config diff.named.textconv "$PWD/.git/start.sh"
            git config diff.external "$PWD/.git/start.sh"
            git config core.fsmonitor "$PWD/.git/start.sh"
        "#;
        let made = Command::new("sh")
            .args(["-c", script, "sh"])
            .arg(&dir)
            .status()
            .expect("sh runs");
        assert!(made.success());
        let marker = dir.join(".git/started");
        let _ = std::fs::remove_file(&marker);

        let args = ReviewCollectArgs {
            repo: Some(dir.clone()),
            diff_spec: Some("HEAD".to_string()),
            ..Default::default()
        };
        let patch = read_diff(&args).expect("the diff is read");
        assert!(patch.patch.contains("+two"), "{}", patch.patch);
        assert!(!marker.exists(), "the repository's helper was used");

        let control = Command::new("git").arg("-C").arg(&dir).arg("status").output();
        assert!(control.expect("git runs").status.success());
        assert!(marker.exists(), "the control must use it");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
