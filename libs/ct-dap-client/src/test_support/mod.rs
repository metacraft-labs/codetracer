pub mod comparison;
pub mod flow_runner;
pub mod tracepoint_runner;

use std::collections::hash_map::RandomState;
use std::ffi::OsStr;
use std::hash::{BuildHasher, Hasher};
use std::io;
use std::path::{Path, PathBuf};

pub use comparison::{
    ExpectedTrace, assert_tracepoint_results_match, parse_trace_output, terminal_events_to_string,
};
pub use flow_runner::{
    BreakpointCheck, CallStackTestConfig, FlowData, FlowTestConfig, FlowTestRunner,
    MultiBreakpointTestConfig, StepAction, SteppingTestConfig,
};
pub use tracepoint_runner::{TracepointSpec, TracepointTestRunner};

type BoxError = Box<dyn std::error::Error + Send + Sync>;

/// How many names [`PrivateTempDir::new_in`] tries before it gives up. Each
/// name carries 64 random bits, so a second try is needed only when another
/// entry already holds the first name.
const PRIVATE_TEMP_DIR_ATTEMPTS: usize = 16;

/// The start of the name of each wrapper directory [`prepare_trace_folder`]
/// makes in the system temporary directory.
const TRACE_WRAPPER_PREFIX: &str = "ct-dap-trace-";

/// A directory this process made for itself in a temporary location, the way
/// `mkdtemp(3)` makes one (<https://pubs.opengroup.org/onlinepubs/9799919799/functions/mkdtemp.html>):
///
/// - **Fresh.** It is created with an exclusive `mkdir`, which fails when
///   anything already holds the name — a directory, a file or a symbolic
///   link, whoever made it — so an existing entry is never taken over.
/// - **Hard to guess.** The name ends in 64 bits from a randomly seeded
///   source (see [`random_u64`]), so nobody else can easily create it first.
///   That only keeps creation from failing: the exclusive `mkdir` is what
///   keeps an existing entry from being used, whether or not its name was
///   guessed.
/// - **Private.** On Unix it is made with mode `0700` (narrowed further by
///   the umask, never widened), so only this user can list it or add to it.
///   On Windows it takes the access rules of the directory it is made in,
///   and the temporary directory there is per-user.
///
/// Dropping it removes the directory and everything in it. A symbolic link
/// inside is removed as a link: [`std::fs::remove_dir_all`] does not follow
/// symbolic links, so what a link points at is left alone.
///
/// This uses `std` alone rather than the `tempfile` crate because other
/// workspaces build this crate by path (`src/db-backend` here, and
/// `codetracer-native-backend` through a `[patch.crates-io]` entry), and
/// Cargo writes a path dependency's own dependencies into their lock files.
/// A new registry crate here would be one their committed locks do not pin,
/// which `ci/test/cargo-lock-pin-guard.py` fails.
#[derive(Debug)]
#[must_use = "dropping a PrivateTempDir removes the directory"]
pub(crate) struct PrivateTempDir {
    path: PathBuf,
}

impl PrivateTempDir {
    /// Create a new private directory in `parent`, named `prefix` followed by
    /// 16 random hex digits. `parent` must exist: a missing one is an error,
    /// never created here, since a directory made on the way would be
    /// neither fresh nor private.
    pub(crate) fn new_in(parent: &Path, prefix: &str) -> io::Result<Self> {
        Self::create_first_free(
            parent,
            (0..PRIVATE_TEMP_DIR_ATTEMPTS).map(|_| format!("{prefix}{:016x}", random_u64())),
        )
    }

    /// Create the directory under the first of `names` that nothing in
    /// `parent` holds yet. A name that is taken is skipped and its entry left
    /// as it is; any other failure ends the search.
    fn create_first_free(
        parent: &Path,
        names: impl IntoIterator<Item = String>,
    ) -> io::Result<Self> {
        #[cfg(unix)]
        let builder = {
            use std::os::unix::fs::DirBuilderExt;
            let mut builder = std::fs::DirBuilder::new();
            builder.mode(0o700);
            builder
        };
        #[cfg(not(unix))]
        let builder = std::fs::DirBuilder::new();
        let mut tried = 0;
        for name in names {
            tried += 1;
            let path = parent.join(name);
            // Not recursive: one `mkdir` of the last component, which fails
            // with `AlreadyExists` for any existing entry, a dangling symbolic
            // link included, rather than accepting it.
            match builder.create(&path) {
                Ok(()) => return Ok(PrivateTempDir { path }),
                Err(err) if err.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(err) => {
                    return Err(io::Error::new(
                        err.kind(),
                        format!("cannot create the directory {}: {err}", path.display()),
                    ));
                }
            }
        }
        Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            format!(
                "cannot create a private directory in {}: all {tried} names tried are taken",
                parent.display()
            ),
        ))
    }

    /// The directory's path.
    pub(crate) fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for PrivateTempDir {
    fn drop(&mut self) {
        // Best effort: a directory left behind is litter, not a test failure.
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

/// 64 bits that are hard for anyone else to guess, from `std` alone: the hash
/// of an empty input under a new [`RandomState`]. `HashMap`'s `RandomState`
/// is "randomly seeded" from a source of randomness the host provides
/// (<https://doc.rust-lang.org/std/collections/struct.HashMap.html>), and
/// each `RandomState::new()` has different keys, so each call gives a
/// different value. `std` promises neither the hash function nor how hard its
/// output is to predict, and nothing here relies on it: a guessed name can
/// only make [`PrivateTempDir::new_in`] fail, never make it use an entry
/// someone else made.
fn random_u64() -> u64 {
    RandomState::new().build_hasher().finish()
}

/// A private scratch root for one test, removed when it is dropped, so that
/// no test writes a fixed name into the shared temporary directory.
#[cfg(test)]
pub(crate) fn scratch_root() -> PrivateTempDir {
    PrivateTempDir::new_in(&std::env::temp_dir(), "ct-dap-client-test-").unwrap()
}

/// Prepare the trace folder for db-backend.
///
/// If `rr_trace_dir`'s parent already contains an `rr` entry pointing to it,
/// use the parent directly. Otherwise create a wrapper directory with an `rr`
/// symlink: a new [`PrivateTempDir`] of this call's own in the system
/// temporary directory, returned as the second element. Keep it alive while
/// db-backend reads the trace; dropping it removes the wrapper and its link,
/// never the trace.
///
/// On Windows, TTD traces are `.run` files (not directories).  When the path
/// points to a `.run` file, pass its parent directory directly — db-backend's
/// `resolve_replay_trace_path` will discover the `.run` file automatically.
pub(crate) fn prepare_trace_folder(
    rr_trace_dir: &Path,
) -> Result<(PathBuf, Option<PrivateTempDir>), BoxError> {
    prepare_trace_folder_in(&std::env::temp_dir(), rr_trace_dir)
}

/// [`prepare_trace_folder`], making its wrapper directory in `temp_root`
/// rather than the system temporary directory, so tests can use a scratch
/// one.
fn prepare_trace_folder_in(
    temp_root: &Path,
    rr_trace_dir: &Path,
) -> Result<(PathBuf, Option<PrivateTempDir>), BoxError> {
    // Case 0a (Windows TTD): if the path is a .run file, use the parent dir.
    // db-backend discovers .run files by scanning the trace folder.
    if rr_trace_dir.extension().and_then(|e| e.to_str()) == Some("run") && rr_trace_dir.is_file() {
        if let Some(parent) = rr_trace_dir.parent() {
            return Ok((parent.to_path_buf(), None));
        }
    }

    // Case 0b (MCR): if the path is a .ct file, pass it directly as the trace path.
    // db-backend detects .ct files by extension or CTFS magic bytes and routes
    // them to ct-native-replay which spawns ct-mcr debugserver.
    if rr_trace_dir.extension().and_then(|e| e.to_str()) == Some("ct") && rr_trace_dir.is_file() {
        return Ok((rr_trace_dir.to_path_buf(), None));
    }

    // Case 1: parent/rr == rr_trace_dir (uncached layout)
    if let Some(parent) = rr_trace_dir.parent() {
        let rr_child = parent.join("rr");
        if rr_child.exists() && rr_child == rr_trace_dir {
            return Ok((parent.to_path_buf(), None));
        }
    }

    // Case 2: a wrapper directory holding an `rr` symlink to the trace. It is
    // a new private directory for this call alone. A fixed name in the shared
    // temporary directory could already exist and belong to someone else,
    // and parallel tests in one process would all share it.
    let wrapper = PrivateTempDir::new_in(temp_root, TRACE_WRAPPER_PREFIX)?;
    let rr_link = wrapper.path().join("rr");
    #[cfg(unix)]
    std::os::unix::fs::symlink(rr_trace_dir, &rr_link)?;
    #[cfg(windows)]
    std::os::windows::fs::symlink_dir(rr_trace_dir, &rr_link)?;
    Ok((wrapper.path().to_path_buf(), Some(wrapper)))
}

/// The repository whose build output `ct-native-replay` is.
const NATIVE_BACKEND_REPO: &str = "codetracer-native-backend";

/// Environment variables that name a `ct-native-replay` override, in priority
/// order. db-backend's test harness reads this same list
/// (`src/db-backend/tests/test_harness/mod.rs`, `find_ct_native_replay`), so
/// whichever of them are set, a test replays with the worker the harness
/// recorded with.
pub const CT_NATIVE_REPLAY_OVERRIDE_VARS: &[&str] = &[
    "CT_NATIVE_REPLAY_PATH",
    "CT_RR_SUPPORT_PATH",
    "CT_NATIVE_REPLAY_BIN",
    "CODETRACER_CT_NATIVE_REPLAY_CMD",
];

/// The workspace directory this crate's own checkout sits in, side by side
/// with the `codetracer-native-backend` sibling.
///
/// Taken from this crate's COMPILE-TIME manifest directory
/// (`<workspace>/codetracer/libs/ct-dap-client`), the way db-backend's harness
/// takes it from its own (`sibling_provisioning.rs`, `workspace_root`). The
/// RUNTIME `CARGO_MANIFEST_DIR` cannot be used for this: cargo sets it to the
/// package under test, which for db-backend is `codetracer/src/db-backend`,
/// so its parent is `codetracer/src`, not the workspace.
fn source_workspace_root() -> Option<PathBuf> {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .map(Path::to_path_buf)
}

/// Canonicalize `path` for comparing locations, keeping it as given when it
/// cannot be canonicalized (it does not exist).
fn canonical(path: &Path) -> PathBuf {
    path.canonicalize().unwrap_or_else(|_| path.to_path_buf())
}

/// Find the ct-native-replay binary (needed by db-backend as replay-worker).
///
/// Resolves the worker db-backend's test harness resolves (and, when no
/// override names one, has just built), so a test records and replays with
/// one binary. Search order:
/// 1. The override environment variables in [`CT_NATIVE_REPLAY_OVERRIDE_VARS`]
/// 2. The consumer's own build, which exists only when the package under test
///    is codetracer-native-backend itself: its tests replay with the build
///    they test, never with another `ct-native-replay` on `PATH`. That is
///    `debug/` under `CARGO_TARGET_DIR` when it is set (cargo builds there
///    instead), else the consumer's `target/debug`
/// 3. `ct-native-replay` on `PATH`, unless the hit is the workspace sibling's
///    own build (step 4 finds that)
/// 4. The `codetracer-native-backend` sibling of the workspace this crate is
///    checked out in
/// 5. A `codetracer-native-backend` next to the consumer
///
/// Steps 1, 3 and 4 follow the harness's own finder. Step 2 never matches
/// for a db-backend test (`codetracer/src/db-backend/target/debug` holds no
/// `ct-native-replay`), so it does not change what db-backend resolves.
pub(crate) fn find_ct_native_replay() -> Result<PathBuf, BoxError> {
    let overrides = CT_NATIVE_REPLAY_OVERRIDE_VARS
        .iter()
        .filter_map(|var| std::env::var_os(var).map(PathBuf::from));
    let consumer_manifest_dir = std::env::var_os("CARGO_MANIFEST_DIR").map(PathBuf::from);
    let cargo_target_dir = std::env::var_os("CARGO_TARGET_DIR").map(PathBuf::from);
    resolve_ct_native_replay(
        overrides,
        std::env::var_os("PATH").as_deref(),
        source_workspace_root().as_deref(),
        consumer_manifest_dir.as_deref(),
        cargo_target_dir.as_deref(),
    )
    .ok_or_else(|| {
        format!(
            "ct-native-replay binary not found (set CT_NATIVE_REPLAY_BIN or build {NATIVE_BACKEND_REPO})"
        )
        .into()
    })
}

/// The search [`find_ct_native_replay`] performs, over explicit inputs so it
/// can be tested against a scratch workspace: the override paths in priority
/// order, the `PATH` value, the workspace whose sibling to use, the manifest
/// directory of the package under test, and `CARGO_TARGET_DIR` (relative to
/// that manifest directory when relative).
fn resolve_ct_native_replay(
    overrides: impl IntoIterator<Item = PathBuf>,
    path_var: Option<&OsStr>,
    workspace_root: Option<&Path>,
    consumer_manifest_dir: Option<&Path>,
    cargo_target_dir: Option<&Path>,
) -> Option<PathBuf> {
    let exe_name = format!("ct-native-replay{}", std::env::consts::EXE_SUFFIX);
    let build_output = |repo_dir: &Path| repo_dir.join("target/debug").join(&exe_name);

    // 1. Explicit overrides, used as given; one naming no file is skipped.
    if let Some(p) = overrides.into_iter().find(|p| p.is_file()) {
        return Some(p);
    }

    // 2. The consumer's own build: codetracer-native-backend testing itself,
    //    in CARGO_TARGET_DIR when one is set.
    let own_target_build = consumer_manifest_dir
        .zip(cargo_target_dir)
        .map(|(manifest, target)| manifest.join(target).join("debug").join(&exe_name));
    if let Some(own) = own_target_build
        .into_iter()
        .chain(consumer_manifest_dir.map(build_output))
        .find(|p| p.is_file())
    {
        return Some(own);
    }

    // 3. PATH, unless the hit lies in the workspace sibling.
    let sibling_dir = workspace_root.map(|ws| ws.join(NATIVE_BACKEND_REPO));
    let in_sibling = |p: &Path| {
        sibling_dir
            .as_deref()
            .is_some_and(|dir| canonical(p).starts_with(canonical(dir)))
    };
    if let Some(hit) = path_var.and_then(|paths| {
        std::env::split_paths(paths)
            .map(|dir| dir.join(&exe_name))
            .find(|p| p.is_file())
    }) {
        if !in_sibling(&hit) {
            return Some(hit);
        }
    }

    // 4. The workspace sibling; 5. a sibling of the consumer.
    let consumer_sibling = consumer_manifest_dir
        .and_then(Path::parent)
        .map(|parent| parent.join(NATIVE_BACKEND_REPO));
    sibling_dir
        .into_iter()
        .chain(consumer_sibling)
        .map(|dir| build_output(&dir))
        .find(|p| p.is_file())
}

#[cfg(test)]
mod tests {
    //! The finder runs against scratch workspaces under the system temp
    //! directory: real directories and files, no mocks. Every test works in
    //! a private scratch root of its own (`scratch_root`), so none of them
    //! writes a fixed name into the shared temporary directory.

    use super::*;

    /// A scratch workspace laid out like the real one: a codetracer checkout
    /// with db-backend at `codetracer/src/db-backend`, and a
    /// `codetracer-native-backend` sibling whose debug build exists. It sits
    /// in a scratch root of its own, and goes when it is dropped.
    struct ScratchWorkspace {
        root: PathBuf,
        _scratch: PrivateTempDir,
    }

    impl ScratchWorkspace {
        fn new(name: &str) -> Self {
            let scratch = scratch_root();
            let root = scratch.path().join(name);
            std::fs::create_dir_all(root.join("codetracer/src/db-backend")).unwrap();
            let ws = ScratchWorkspace {
                root,
                _scratch: scratch,
            };
            touch(&ws.sibling_build());
            ws
        }

        fn db_backend_manifest(&self) -> PathBuf {
            self.root.join("codetracer/src/db-backend")
        }

        fn sibling_build(&self) -> PathBuf {
            self.root
                .join(NATIVE_BACKEND_REPO)
                .join("target/debug")
                .join(exe())
        }

        /// Resolve with no override and the given PATH, as a db-backend test
        /// in this workspace would.
        fn resolve_from_db_backend(&self, path_var: Option<&OsStr>) -> Option<PathBuf> {
            resolve_ct_native_replay(
                Vec::new(),
                path_var,
                Some(&self.root),
                Some(&self.db_backend_manifest()),
                None,
            )
        }
    }

    fn exe() -> String {
        format!("ct-native-replay{}", std::env::consts::EXE_SUFFIX)
    }

    fn touch(file: &Path) {
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, b"").unwrap();
    }

    /// The defect this guards (codetracer-pm issue
    /// `2026-11-01-ct-dap-client-looks-for-the-ct-native-replay-sibling-under-codetracer-src.md`):
    /// for a db-backend test cargo sets `CARGO_MANIFEST_DIR` to
    /// `codetracer/src/db-backend`, and the finder looked for the sibling
    /// next to that, under `codetracer/src`, so it never found the build the
    /// harness had just made.
    #[test]
    fn finds_the_workspace_sibling_from_a_db_backend_test() {
        let ws = ScratchWorkspace::new("db-backend");
        assert_eq!(ws.resolve_from_db_backend(None), Some(ws.sibling_build()));
    }

    /// The real workspace root is the directory that holds this codetracer
    /// checkout, which is where db-backend's harness builds the sibling.
    #[test]
    fn source_workspace_root_is_the_parent_of_this_codetracer_checkout() {
        let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
        let codetracer = manifest.parent().and_then(Path::parent).unwrap();
        assert!(
            codetracer.join("src/db-backend/Cargo.toml").is_file(),
            "{} is not a codetracer checkout",
            codetracer.display()
        );
        assert_eq!(source_workspace_root().as_deref(), codetracer.parent());
    }

    #[test]
    fn an_override_wins_over_the_sibling_and_a_missing_one_is_skipped() {
        let ws = ScratchWorkspace::new("override");
        let custom = ws.root.join("custom").join(exe());
        touch(&custom);
        let found = resolve_ct_native_replay(
            vec![ws.root.join("missing").join(exe()), custom.clone()],
            None,
            Some(&ws.root),
            Some(&ws.db_backend_manifest()),
            None,
        );
        assert_eq!(found, Some(custom));
    }

    /// The harness uses a tool on PATH that is not the sibling's own build as
    /// given, so the runner must replay with that same tool.
    #[test]
    fn a_tool_on_path_outside_the_sibling_wins_over_the_sibling() {
        let ws = ScratchWorkspace::new("path-foreign");
        let installed_dir = ws.root.join("installed/bin");
        touch(&installed_dir.join(exe()));
        let path_var = std::env::join_paths([&installed_dir]).unwrap();
        assert_eq!(
            ws.resolve_from_db_backend(Some(&path_var)),
            Some(installed_dir.join(exe()))
        );
    }

    #[test]
    fn the_sibling_on_path_resolves_to_the_sibling() {
        let ws = ScratchWorkspace::new("path-sibling");
        let path_var = std::env::join_paths([ws.sibling_build().parent().unwrap()]).unwrap();
        assert_eq!(
            ws.resolve_from_db_backend(Some(&path_var)),
            Some(ws.sibling_build())
        );
    }

    /// codetracer-native-backend consumes this crate too; its own tests find
    /// its own build.
    #[test]
    fn the_backend_repo_finds_its_own_build() {
        let ws = ScratchWorkspace::new("backend-itself");
        let backend = ws.root.join(NATIVE_BACKEND_REPO);
        let found = resolve_ct_native_replay(Vec::new(), None, None, Some(&backend), None);
        assert_eq!(found, Some(ws.sibling_build()));
    }

    /// With `CARGO_TARGET_DIR` set, cargo builds the backend there, and its
    /// tests replay with that build, absolute or relative to the backend. A
    /// `target/debug` left from before still loses to it.
    #[test]
    fn the_backend_repo_finds_its_build_in_cargo_target_dir() {
        let ws = ScratchWorkspace::new("backend-target-dir");
        let backend = ws.root.join(NATIVE_BACKEND_REPO);
        let elsewhere = ws.root.join("builds/native");
        touch(&elsewhere.join("debug").join(exe()));
        for target in [elsewhere.clone(), PathBuf::from("../builds/native")] {
            let found =
                resolve_ct_native_replay(Vec::new(), None, None, Some(&backend), Some(&target));
            assert_eq!(
                found.map(|p| canonical(&p)),
                Some(canonical(&elsewhere.join("debug").join(exe()))),
                "CARGO_TARGET_DIR={}",
                target.display()
            );
        }
    }

    /// The backend's tests test the build they sit next to: a different
    /// `ct-native-replay` on `PATH` (an installed CodeTracer, say) must not
    /// replace it, whether or not the backend checkout is the sibling of
    /// this crate's workspace.
    #[test]
    fn the_backend_repo_prefers_its_own_build_to_a_tool_on_path() {
        let ws = ScratchWorkspace::new("backend-vs-path");
        let backend = ws.root.join(NATIVE_BACKEND_REPO);
        let installed_dir = ws.root.join("installed/bin");
        touch(&installed_dir.join(exe()));
        let path_var = std::env::join_paths([&installed_dir]).unwrap();
        for workspace_root in [None, Some(ws.root.join("elsewhere"))] {
            let found = resolve_ct_native_replay(
                Vec::new(),
                Some(&path_var),
                workspace_root.as_deref(),
                Some(&backend),
                None,
            );
            assert_eq!(found, Some(ws.sibling_build()));
        }
    }

    #[test]
    fn nothing_built_is_not_found() {
        let ws = ScratchWorkspace::new("nothing");
        std::fs::remove_file(ws.sibling_build()).unwrap();
        assert_eq!(ws.resolve_from_db_backend(None), None);
    }

    // The wrapper directory of `prepare_trace_folder` and the
    // `PrivateTempDir` it is made with. The tests that make symbolic links
    // are Unix-only: on Windows that needs a privilege a test host may not
    // have.

    /// An `rr` trace directory like the one a recorder leaves, with a data
    /// file in it.
    #[cfg(unix)]
    fn recorded_trace(scratch: &PrivateTempDir, name: &str) -> PathBuf {
        let trace = scratch.path().join("recordings").join(name);
        touch(&trace.join("data"));
        trace
    }

    /// The permission bits of `path` itself (a symbolic link is not followed).
    #[cfg(unix)]
    fn mode_of(path: &Path) -> u32 {
        use std::os::unix::fs::PermissionsExt;
        let metadata = std::fs::symlink_metadata(path).unwrap();
        metadata.permissions().mode() & 0o777
    }

    /// The wrapper used to be `<temp>/codetracer/dap-trace-wrappers/wrapper_<pid>`,
    /// a name anyone on the machine can create first, and a directory already
    /// there was used as it was. One made in advance, writable by everyone and
    /// holding an `rr` link to a different trace, must now be neither used
    /// nor changed: the wrapper is a new directory, and its `rr` leads to the
    /// trace that was asked for. Who owns the directory made in advance makes
    /// no difference to code that never takes over an existing entry, so the
    /// test needs no second account.
    #[cfg(unix)]
    #[test]
    fn a_directory_made_in_advance_at_the_old_wrapper_path_is_not_used() {
        use std::os::unix::fs::PermissionsExt;

        let scratch = scratch_root();
        let trace = recorded_trace(&scratch, "asked-for");
        let other_trace = recorded_trace(&scratch, "another");
        let old_wrapper = scratch
            .path()
            .join("codetracer")
            .join("dap-trace-wrappers")
            .join(format!("wrapper_{}", std::process::id()));
        std::fs::create_dir_all(&old_wrapper).unwrap();
        std::fs::set_permissions(&old_wrapper, std::fs::Permissions::from_mode(0o777)).unwrap();
        std::os::unix::fs::symlink(&other_trace, old_wrapper.join("rr")).unwrap();

        let (folder, wrapper) = prepare_trace_folder_in(scratch.path(), &trace).unwrap();

        let wrapper = wrapper.expect("a trace directory not named `rr` gets a wrapper");
        assert_eq!(folder, wrapper.path());
        assert!(
            !folder.starts_with(scratch.path().join("codetracer")),
            "the wrapper {} is under the old fixed path",
            folder.display()
        );
        assert_eq!(std::fs::read_link(folder.join("rr")).unwrap(), trace);
        assert_eq!(
            std::fs::read_link(old_wrapper.join("rr")).unwrap(),
            other_trace,
            "the directory made in advance was changed"
        );
        assert_eq!(mode_of(&old_wrapper), 0o777);
    }

    /// Two wrappers for the same trace in one process are two directories:
    /// parallel tests no longer share one, and each is the caller's own.
    #[cfg(unix)]
    #[test]
    fn each_wrapper_is_a_new_private_directory() {
        let scratch = scratch_root();
        let trace = recorded_trace(&scratch, "trace");

        let (first_folder, first) = prepare_trace_folder_in(scratch.path(), &trace).unwrap();
        let (second_folder, second) = prepare_trace_folder_in(scratch.path(), &trace).unwrap();

        assert_ne!(first_folder, second_folder, "two calls share one wrapper");
        for folder in [&first_folder, &second_folder] {
            assert_eq!(folder.parent(), Some(scratch.path()));
            let name = folder.file_name().unwrap().to_str().unwrap();
            assert!(name.starts_with(TRACE_WRAPPER_PREFIX), "{name}");
            assert_eq!(
                mode_of(folder) & 0o077,
                0,
                "{} is open to other users",
                folder.display()
            );
            assert_eq!(std::fs::read_link(folder.join("rr")).unwrap(), trace);
        }
        assert!(first.is_some() && second.is_some());
    }

    /// Dropping the wrapper removes it with its `rr` link, and nothing of the
    /// trace the link leads to.
    #[cfg(unix)]
    #[test]
    fn dropping_the_wrapper_removes_it_and_leaves_the_trace() {
        let scratch = scratch_root();
        let trace = recorded_trace(&scratch, "trace");
        let (folder, wrapper) = prepare_trace_folder_in(scratch.path(), &trace).unwrap();
        assert!(folder.join("rr").join("data").is_file());

        drop(wrapper);

        assert!(
            std::fs::symlink_metadata(&folder).is_err(),
            "{} was left behind",
            folder.display()
        );
        assert!(
            trace.join("data").is_file(),
            "removing the wrapper removed the trace's data"
        );
    }

    /// When the `rr` link cannot be made, the call fails and takes its new
    /// wrapper directory with it: nothing is left in the temporary directory.
    #[cfg(unix)]
    #[test]
    fn a_wrapper_whose_link_cannot_be_made_is_removed() {
        let scratch = scratch_root();
        // Longer than any target a symbolic link may have (PATH_MAX is 4096
        // bytes on Linux and 1024 on macOS), so symlink(2) fails with
        // ENAMETOOLONG after the wrapper directory has been made.
        let unlinkable = scratch.path().join("t".repeat(6000));

        let result = prepare_trace_folder_in(scratch.path(), &unlinkable);

        assert!(
            result.is_err(),
            "a link to {} was made",
            unlinkable.display()
        );
        let left: Vec<_> = std::fs::read_dir(scratch.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert!(left.is_empty(), "left behind: {left:?}");
    }

    /// A name that is already taken, by a directory, a file or a dangling
    /// symbolic link, is skipped and its entry left as it was; the first free
    /// name becomes the directory.
    #[test]
    fn a_private_temp_dir_skips_names_that_are_taken() {
        let scratch = scratch_root();
        let parent = scratch.path();
        touch(&parent.join("taken-dir").join("marker"));
        std::fs::write(parent.join("taken-file"), b"kept").unwrap();
        let mut names = vec!["taken-dir", "taken-file"];
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(parent.join("link-target"), parent.join("taken-link"))
                .unwrap();
            names.push("taken-link");
        }
        names.push("free");

        let dir =
            PrivateTempDir::create_first_free(parent, names.into_iter().map(String::from)).unwrap();

        assert_eq!(dir.path(), parent.join("free"));
        assert!(dir.path().is_dir());
        assert!(parent.join("taken-dir").join("marker").is_file());
        assert_eq!(std::fs::read(parent.join("taken-file")).unwrap(), b"kept");
        #[cfg(unix)]
        {
            assert_eq!(
                std::fs::read_link(parent.join("taken-link")).unwrap(),
                parent.join("link-target")
            );
            assert!(
                std::fs::symlink_metadata(parent.join("link-target")).is_err(),
                "a directory was made where the dangling link points"
            );
        }
    }

    #[test]
    fn a_private_temp_dir_fails_when_every_name_is_taken() {
        let scratch = scratch_root();
        std::fs::create_dir(scratch.path().join("a")).unwrap();
        std::fs::create_dir(scratch.path().join("b")).unwrap();

        let err = PrivateTempDir::create_first_free(scratch.path(), ["a", "b"].map(String::from))
            .unwrap_err();

        assert_eq!(err.kind(), io::ErrorKind::AlreadyExists);
        assert!(
            err.to_string().contains("all 2 names tried are taken"),
            "{err}"
        );
    }

    /// A missing parent is an error naming the path, and is not created.
    #[test]
    fn a_private_temp_dir_is_not_made_in_a_missing_parent() {
        let scratch = scratch_root();
        let missing = scratch.path().join("missing");

        let err = PrivateTempDir::new_in(&missing, "p-").unwrap_err();

        assert_eq!(err.kind(), io::ErrorKind::NotFound);
        assert!(
            err.to_string().contains(&missing.display().to_string()),
            "{err}"
        );
        assert!(std::fs::symlink_metadata(&missing).is_err());
    }

    #[test]
    fn a_private_temp_dir_has_a_new_random_name_and_is_removed_when_dropped() {
        let scratch = scratch_root();
        let first = PrivateTempDir::new_in(scratch.path(), "p-").unwrap();
        let second = PrivateTempDir::new_in(scratch.path(), "p-").unwrap();

        assert_ne!(first.path(), second.path());
        for dir in [&first, &second] {
            assert!(dir.path().is_dir());
            assert_eq!(dir.path().parent(), Some(scratch.path()));
            let name = dir.path().file_name().unwrap().to_str().unwrap();
            let digits = name.strip_prefix("p-").unwrap();
            assert_eq!(digits.len(), 16, "{name}");
            assert!(digits.bytes().all(|b| b.is_ascii_hexdigit()), "{name}");
            #[cfg(unix)]
            assert_eq!(mode_of(dir.path()) & 0o077, 0, "{name} is open to others");
        }

        let first_path = first.path().to_path_buf();
        drop(first);
        assert!(std::fs::symlink_metadata(&first_path).is_err());
        assert!(second.path().is_dir());
    }
}
