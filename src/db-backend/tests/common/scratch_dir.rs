//! Scratch directories for integration tests that write files, and the check
//! that a test binary leaves nothing behind in the temp directory.
//!
//! A test crate pulls this file in with
//!
//! ```ignore
//! #[path = "common/scratch_dir.rs"]
//! mod scratch_dir;
//! ```
//!
//! and with it gets this module's two tests: the first holds every test of that
//! binary to the rule below, the second holds [`scratch_dir`] to it when a test
//! fails.
//!
//! ## Why not `std::env::temp_dir().join(...)`
//!
//! A test that names its directory `<temp>/<name>_<pid>` and removes it only
//! *before* creating it never removes it: the process id makes each run's name
//! new, so every run of the suite adds its directories to the shared temp
//! directory for good, one more set per run on a CI or build host.
//! [`scratch_dir`] returns a [`tempfile::TempDir`] instead. Dropping it removes
//! the directory and everything in it, both when the test returns and when it
//! unwinds from a failed assertion. So bind it for the whole test,
//! `let dir = scratch_dir(...);`, and hand `dir.path()` on: `let _ = ...` would
//! drop it at once.
//!
//! ## Keeping the directories to debug a test
//!
//! `CT_KEEP_TEST_SCRATCH_DIRS=1` keeps every directory [`scratch_dir`] creates
//! and prints its path on stderr, which libtest shows for a failing test, or for
//! every test under `--nocapture`. Nothing sets it by default.

use std::path::PathBuf;
use std::process::Command;

/// Set to `1`, keeps the directories [`scratch_dir`] creates.
pub const KEEP_ENV: &str = "CT_KEEP_TEST_SCRATCH_DIRS";

/// Marks the child process that [`tests_leave_nothing_in_the_temp_dir`] starts.
const CHILD_ENV: &str = "CT_SCRATCH_DIR_CHECK_CHILD";

/// A new, empty directory in the system temp directory, named `prefix` plus a
/// random suffix. Dropping the returned guard removes it with everything in
/// it, unless [`KEEP_ENV`] is `1`.
pub fn scratch_dir(prefix: &str) -> tempfile::TempDir {
    let keep = std::env::var_os(KEEP_ENV).is_some_and(|value| value == "1");
    let dir = create(prefix, keep);
    if keep {
        eprintln!("{KEEP_ENV}=1: keeping {}", dir.path().display());
    }
    dir
}

fn create(prefix: &str, keep: bool) -> tempfile::TempDir {
    tempfile::Builder::new()
        .prefix(prefix)
        .disable_cleanup(keep)
        .tempdir()
        .unwrap_or_else(|error| {
            panic!(
                "cannot create a scratch directory `{prefix}*` in {}: {error}",
                std::env::temp_dir().display()
            )
        })
}

/// Runs every other test of this binary in a child process with a temp
/// directory of its own, and fails unless that directory is empty again once
/// they have all passed.
///
/// A child process, because the temp directory is process-wide. The child is
/// given a new, empty one through the variables `std::env::temp_dir()`, and
/// with it `tempfile`, reads (`TMPDIR` on Unix; `TMP`, then `TEMP` on Windows:
/// <https://doc.rust-lang.org/std/env/fn.temp_dir.html>), so whatever is left
/// in it was left by the child's tests, and tests running concurrently in this
/// process cannot add to it.
#[test]
fn tests_leave_nothing_in_the_temp_dir() {
    // The child skips this test by name. Were the filter ever to miss, the
    // child would start a child of its own, and so on without end; fail instead.
    assert!(
        std::env::var_os(CHILD_ENV).is_none(),
        "`--skip tests_leave_nothing_in_the_temp_dir` did not skip this test in the child process"
    );
    let temp = create("tests_leave_nothing_in_the_temp_dir_", false);
    let binary = std::env::current_exe().expect("locate this test binary");
    let child = Command::new(&binary)
        .args(["--skip", "tests_leave_nothing_in_the_temp_dir"])
        .env(CHILD_ENV, "1")
        .env("TMPDIR", temp.path())
        .env("TMP", temp.path())
        .env("TEMP", temp.path())
        .env_remove(KEEP_ENV)
        .output()
        .unwrap_or_else(|error| panic!("cannot run {}: {error}", binary.display()));
    let output = format!(
        "--- stdout of {}\n{}\n--- stderr\n{}",
        binary.display(),
        String::from_utf8_lossy(&child.stdout),
        String::from_utf8_lossy(&child.stderr)
    );
    assert!(
        child.status.success(),
        "the other tests of this binary failed ({}), so whether they clean up is unknown\n{output}",
        child.status
    );
    let mut left: Vec<String> = std::fs::read_dir(temp.path())
        .expect("list the child's temp directory")
        .map(|entry| {
            let entry = entry.expect("read an entry of the child's temp directory");
            entry.file_name().to_string_lossy().into_owned()
        })
        .collect();
    left.sort();
    assert!(
        left.is_empty(),
        "the tests of this binary left {} entries in their temp directory, which nothing \
         will remove: {left:?}\n{output}",
        left.len()
    );
}

/// A failed assertion unwinds the test, and unwinding drops the guard, so the
/// directory goes then too, with what the test wrote into it.
#[test]
fn a_scratch_dir_is_removed_when_its_test_panics() {
    let outcome: Result<(), _> = std::panic::catch_unwind(|| {
        let dir = create("a_scratch_dir_is_removed_when_its_test_panics_", false);
        std::fs::create_dir(dir.path().join("sourcemap-translate")).expect("create a subdirectory");
        std::fs::write(dir.path().join("trace.ct"), b"x").expect("write a file");
        std::panic::panic_any(dir.path().to_path_buf());
    });
    let payload = outcome.expect_err("the closure panics");
    let path = payload
        .downcast::<PathBuf>()
        .expect("the panic carries the directory's path");
    assert!(
        !path.exists(),
        "{} outlived the panic of the test that created it",
        path.display()
    );
}
