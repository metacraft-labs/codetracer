//! The test harness's JavaScript recorder finder
//! (`test_harness::find_js_recorder`) reads `CODETRACER_JS_RECORDER_PATH` as
//! the path of the recorder's built CLI file, normally
//! `<repo>/packages/cli/dist/index.js`, and uses a file it names as given. A
//! value that names a directory, or nothing at all, is invalid: the finder
//! fails, naming the variable and the value, rather than returning it or
//! falling back to another recorder. An empty value counts as unset, as it
//! does for `scripts/js-recorder-path.sh`.
//!
//! The finder used to accept any path that existed. A directory, such as the
//! recorder's checkout, passed that check, was returned as the recorder and
//! was then run as `node <dir> record …`, which failed much later with a Node
//! module-resolution error that named neither the variable nor its value. A
//! path to nothing was skipped with a warning, in favour of whichever recorder
//! came next. `scripts/js-recorder-path.sh`, the shell side of the same
//! variable, already refused a directory.
//!
//! No mock is involved: the values are real files and directories in a
//! temporary directory outside the workspace, and the finder is the harness's
//! own. A finder that accepted an invalid value would return it, and one that
//! skipped it would return a recorder from `PATH` or provision the workspace
//! sibling (or panic naming that build's remedy), so the assertions below fail
//! either way.
//!
//! The cases change the process environment, which is safe only while no
//! other test runs in the process. So they run sequentially, in the one
//! `#[test]` of this binary, and the environment is restored at the end. (A
//! test inside the harness module would be compiled into, and run by, every
//! suite that includes the harness.)

mod test_harness;

use std::env;
use std::ffi::OsStr;
use std::fs;
use std::panic;
use std::path::Path;

/// The variable under test. It is spelled out here rather than taken from the
/// harness, so that the test also pins the name every producer and consumer
/// of the variable shares.
const VAR: &str = "CODETRACER_JS_RECORDER_PATH";

/// Set (`Some`) or remove (`None`) the environment variable `name`.
fn set_env(name: &str, value: Option<&OsStr>) {
    // SAFETY: this binary has one test, so no other thread reads the
    // environment while it is changed.
    unsafe {
        match value {
            Some(value) => env::set_var(name, value),
            None => env::remove_var(name),
        }
    }
}

/// Run the finder with `CODETRACER_JS_RECORDER_PATH` set to `value`, which it
/// must refuse, and return the message it panicked with.
fn refusal_of(value: &Path) -> String {
    set_env(VAR, Some(value.as_os_str()));
    match panic::catch_unwind(test_harness::find_js_recorder) {
        Ok(found) => panic!(
            "{VAR}='{}' must be refused as invalid, but the finder returned {found:?}",
            value.display()
        ),
        Err(payload) => payload
            .downcast_ref::<String>()
            .cloned()
            .or_else(|| payload.downcast_ref::<&str>().map(|s| s.to_string()))
            .unwrap_or_default(),
    }
}

/// Assert that `message` refuses `value` by name as an invalid
/// `CODETRACER_JS_RECORDER_PATH`, and gives `reason` as the cause.
fn assert_refused(message: &str, value: &Path, reason: &str) {
    let shown = value.display().to_string();
    for expected in [VAR, shown.as_str(), "is invalid", reason] {
        assert!(
            message.contains(expected),
            "the refusal of {VAR}='{shown}' must contain {expected:?}; got: {message}"
        );
    }
}

/// Put a stand-in `codetracer-js-recorder` command in `bin`, where a `PATH`
/// lookup finds it: an executable file on Unix, a `.cmd` file on Windows. The
/// finder only looks it up; it never runs it.
fn stand_in_recorder_on_path(bin: &Path) {
    fs::create_dir_all(bin).expect("create the stand-in recorder's directory");
    let command = bin.join("codetracer-js-recorder");
    fs::write(&command, "#!/bin/sh\nexit 0\n").expect("write the stand-in recorder");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&command, fs::Permissions::from_mode(0o755))
            .expect("make the stand-in recorder executable");
    }
    #[cfg(windows)]
    {
        fs::write(bin.join("codetracer-js-recorder.cmd"), "@exit /b 0\r\n").expect("write the stand-in recorder");
    }
}

#[test]
fn js_recorder_finder_refuses_a_directory_or_missing_path_and_uses_a_cli_file_as_given() {
    let saved = (env::var_os(VAR), env::var_os("PATH"));
    let dir = tempfile::tempdir().expect("create a temporary directory");
    assert!(
        !dir.path().starts_with(test_harness::workspace_root()),
        "the temporary directory {} must lie outside the workspace, or the finder could \
         mistake it for the sibling",
        dir.path().display()
    );

    // A recorder checkout laid out like the real one: the repository
    // directory, and its built CLI file. The CLI is never run.
    let checkout = dir.path().join("codetracer-js-recorder");
    let cli = checkout.join("packages/cli/dist/index.js");
    fs::create_dir_all(cli.parent().expect("the CLI path has a parent")).expect("create the checkout");
    fs::write(&cli, "// never run: the finder only checks that this is a file\n").expect("write the CLI");

    // 1. The repository directory: refused by name. It used to be returned as
    //    the recorder and run as `node <dir>`.
    let message = refusal_of(&checkout);
    assert_refused(&message, &checkout, "is a directory");

    // 2. The CLI of a checkout that was never built, a path to nothing:
    //    refused by name, not skipped in favour of another recorder.
    let unbuilt = dir.path().join("unbuilt-checkout/packages/cli/dist/index.js");
    let message = refusal_of(&unbuilt);
    assert_refused(&message, &unbuilt, "does not exist");

    // 3. The built CLI file: used exactly as given.
    set_env(VAR, Some(cli.as_os_str()));
    assert_eq!(test_harness::find_js_recorder(), Some(cli.clone()));

    // 4. An empty value counts as unset: the finder goes on to `PATH`, where a
    //    stand-in recorder outside the workspace comes first. (Were the empty
    //    value refused, the finder would panic here, naming the variable.)
    let bin = dir.path().join("bin");
    stand_in_recorder_on_path(&bin);
    let mut search = vec![bin.clone()];
    search.extend(saved.1.iter().flat_map(env::split_paths));
    let search = env::join_paths(search).expect("join the PATH entries");
    set_env("PATH", Some(&search));
    set_env(VAR, Some(OsStr::new("")));
    let found = test_harness::find_js_recorder().expect("the finder returns a recorder or panics");
    let canonical = |path: &Path| fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    assert!(
        canonical(&found).starts_with(canonical(&bin)),
        "with {VAR} empty, the finder must use the recorder on PATH in {}; it returned {}",
        bin.display(),
        found.display()
    );

    set_env(VAR, saved.0.as_deref());
    set_env("PATH", saved.1.as_deref());
}
