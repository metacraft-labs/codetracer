//! The replay server keeps its run directory private to the user when nothing
//! names a per-user location for it (#694).
//!
//! `replay-server` creates its run directory, `run-<pid>/` (its log, and its
//! replay workers' sockets and logs), at startup under the first of
//! `$CODETRACER_RUNTIME_DIR`, `$XDG_RUNTIME_DIR/codetracer` and, as the
//! fallback, `$CODETRACER_HOME/tmp`. With none of the three usable (a service
//! or CI runner without a login session, `sudo`, a container), the fallback
//! used to be `<tmp>/codetracer`: one directory for every account on the
//! machine, owned by whichever account created it first, with the default
//! mode. It is now `<tmp>/ct-<euid>`, created mode 0700; an existing one that
//! is a symlink or open to other users stops the server, which names it. One
//! owned by another user is refused the same way, but making such a directory
//! needs root, so that case is covered by the unit tests in
//! `src/paths.rs` (`tests::fallback_runtime_base_dir`).
//!
//! Each test starts the real `replay-server` binary with `--help`: the run
//! directory and the log in it are created before the command line is parsed,
//! and `--help` then exits. `TMPDIR` names the test's own temporary
//! directory, so everything the server writes stays inside it, and the three
//! variables are removed (or given values the server treats as absent):
//! `CODETRACER_HOME` included, because its absence is the case under test.

#![cfg(unix)]

use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

/// The variables that name a per-user location for the run directories.
const LOCATION_VARS: [&str; 3] = ["CODETRACER_RUNTIME_DIR", "XDG_RUNTIME_DIR", "CODETRACER_HOME"];

fn euid() -> u32 {
    // SAFETY: geteuid has no preconditions and cannot fail.
    unsafe { libc::geteuid() }
}

/// How the three variables are made unusable.
#[derive(Clone, Copy, Debug)]
enum Unusable {
    /// None of them is in the environment.
    Unset,
    /// All are present, with values the server treats as absent: an empty
    /// `CODETRACER_RUNTIME_DIR` and `CODETRACER_HOME`, and an
    /// `XDG_RUNTIME_DIR` naming a directory that does not exist.
    Empty,
}

/// A temporary directory holding the `TMPDIR` the server is given.
struct Scratch {
    dir: tempfile::TempDir,
}

impl Scratch {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("create temp dir");
        std::fs::create_dir(dir.path().join("tmp")).expect("create TMPDIR");
        Self { dir }
    }

    /// The server's system temporary directory (`TMPDIR`).
    fn system_tmp(&self) -> PathBuf {
        self.dir.path().join("tmp")
    }

    /// Where the run directories must go: the user's private directory.
    fn private_base(&self) -> PathBuf {
        self.system_tmp().join(format!("ct-{}", euid()))
    }

    /// The directory every account shares, which must not receive them.
    fn shared_base(&self) -> PathBuf {
        self.system_tmp().join("codetracer")
    }

    /// Start `replay-server --help` with the three variables unusable, and
    /// wait for it. Returns its pid and its output.
    fn start_replay_server(&self, unusable: Unusable) -> (u32, Output) {
        let mut command = Command::new(env!("CARGO_BIN_EXE_replay-server"));
        command
            .arg("--help")
            .env("TMPDIR", self.system_tmp())
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped());
        match unusable {
            Unusable::Unset => {
                for var in LOCATION_VARS {
                    command.env_remove(var);
                }
            }
            Unusable::Empty => {
                command
                    .env("CODETRACER_RUNTIME_DIR", "")
                    .env("CODETRACER_HOME", "")
                    .env("XDG_RUNTIME_DIR", self.dir.path().join("no-such-runtime-dir"));
            }
        }
        let child = command.spawn().expect("start replay-server");
        let pid = child.id();
        let output = child.wait_with_output().expect("wait for replay-server");
        (pid, output)
    }

    /// Everything under the scratch directory, for failure messages.
    fn listing(&self) -> Vec<String> {
        listing(self.dir.path())
    }
}

/// Every entry under `dir`, relative to it, without following symlinks
/// (empty when `dir` does not exist).
fn listing(dir: &Path) -> Vec<String> {
    let mut found = Vec::new();
    let mut pending = vec![dir.to_path_buf()];
    while let Some(next) = pending.pop() {
        let Ok(entries) = std::fs::read_dir(&next) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            found.push(path.strip_prefix(dir).unwrap_or(&path).display().to_string());
            if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                pending.push(path);
            }
        }
    }
    found.sort();
    found
}

/// The `run-*` entries directly in `dir` (none when it does not exist).
fn run_dirs_in(dir: &Path) -> Vec<String> {
    std::fs::read_dir(dir)
        .map(|entries| {
            entries
                .flatten()
                .filter_map(|entry| entry.file_name().into_string().ok())
                .filter(|name| name.starts_with("run-"))
                .collect()
        })
        .unwrap_or_default()
}

/// With all three variables unusable, unset or empty, the server's run
/// directory and its log are in `<tmp>/ct-<euid>`, a real directory owned by
/// the user with mode 0700, and nothing is put in the shared `<tmp>/codetracer`.
#[test]
fn without_a_per_user_location_the_run_directory_is_in_a_directory_private_to_the_user() {
    for unusable in [Unusable::Unset, Unusable::Empty] {
        let scratch = Scratch::new();
        let (pid, output) = scratch.start_replay_server(unusable);
        assert!(
            output.status.success(),
            "{unusable:?}: `replay-server --help` failed ({}): {}",
            output.status,
            String::from_utf8_lossy(&output.stderr)
        );

        let base = scratch.private_base();
        let metadata = std::fs::symlink_metadata(&base).unwrap_or_else(|error| {
            panic!(
                "{unusable:?}: no private directory at {} ({error}); the server wrote {:?}",
                base.display(),
                scratch.listing()
            )
        });
        assert!(
            metadata.file_type().is_dir(),
            "{unusable:?}: {} is not a directory",
            base.display()
        );
        assert_eq!(
            metadata.uid(),
            euid(),
            "{unusable:?}: {} is not the user's",
            base.display()
        );
        assert_eq!(
            metadata.mode() & 0o7777,
            0o700,
            "{unusable:?}: {} is open to other users",
            base.display()
        );
        let log = base.join(format!("run-{pid}")).join("replay-server.log");
        assert!(
            log.is_file(),
            "{unusable:?}: the server's log is not at {}; it wrote {:?}",
            log.display(),
            scratch.listing()
        );
        assert_eq!(
            run_dirs_in(&scratch.shared_base()),
            Vec::<String>::new(),
            "{unusable:?}: run directories in the shared {}",
            scratch.shared_base().display()
        );
    }
}

/// A symlink planted where the private directory goes stops the server at
/// startup, naming the directory; nothing is written through the symlink, and
/// the shared directory is not used instead.
#[test]
fn a_symlink_planted_in_place_of_the_private_directory_stops_the_server() {
    let scratch = Scratch::new();
    // A target that would itself pass every check, so the symlink alone is
    // what the server refuses.
    let elsewhere = scratch.dir.path().join("elsewhere");
    std::fs::create_dir(&elsewhere).expect("create symlink target");
    std::fs::set_permissions(&elsewhere, std::fs::Permissions::from_mode(0o700)).expect("chmod symlink target");
    std::os::unix::fs::symlink(&elsewhere, scratch.private_base()).expect("plant symlink");

    let (_, output) = scratch.start_replay_server(Unusable::Unset);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        !output.status.success(),
        "the server started with a symlink as its run directories' base; it wrote {:?}",
        scratch.listing()
    );
    assert!(
        stderr.contains(&scratch.private_base().display().to_string()) && stderr.contains("not a directory"),
        "the server must name the refused directory: {stderr}"
    );
    assert_eq!(listing(&elsewhere), Vec::<String>::new(), "written through the symlink");
    assert_eq!(
        run_dirs_in(&scratch.shared_base()),
        Vec::<String>::new(),
        "run directories in the shared {}",
        scratch.shared_base().display()
    );
}

/// An existing private directory open to other users stops the server the
/// same way and is left as it was: the server reports it rather than taking
/// it over.
#[test]
fn an_existing_directory_open_to_other_users_stops_the_server() {
    let scratch = Scratch::new();
    let base = scratch.private_base();
    std::fs::create_dir(&base).expect("create open directory");
    std::fs::set_permissions(&base, std::fs::Permissions::from_mode(0o777)).expect("open it to others");

    let (_, output) = scratch.start_replay_server(Unusable::Unset);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        !output.status.success(),
        "the server used a directory open to other users; it wrote {:?}",
        scratch.listing()
    );
    assert!(
        stderr.contains(&base.display().to_string()) && stderr.contains("open to other users"),
        "the server must name the refused directory: {stderr}"
    );
    assert_eq!(
        run_dirs_in(&base),
        Vec::<String>::new(),
        "a run directory was made in it"
    );
    assert_eq!(
        std::fs::symlink_metadata(&base).expect("still there").mode() & 0o7777,
        0o777,
        "its mode was changed"
    );
    assert_eq!(
        run_dirs_in(&scratch.shared_base()),
        Vec::<String>::new(),
        "run directories in the shared {}",
        scratch.shared_base().display()
    );
}
