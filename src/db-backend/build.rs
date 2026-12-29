//! Build script for the codetracer db-backend crate.
//!
//! F5c-1 (Browser-Replay): compile the Nim MCR emulator into a shared
//! library and link it into db-backend so that an `EmulatorReplaySession`
//! can drive MCR traces without spawning ct-native-replay.
//!
//! F5c-2 extends this to wasm32: the WASM build feature set
//! (`browser-transport`) does NOT include `codetracer_trace_writer_nim`,
//! so there is no second Nim runtime to collide with and we can use a
//! plain static archive — much simpler than the .so + version script
//! dance the native build needs.
//!
//! ## Why a shared library on native, a static archive on wasm32
//!
//! db-backend's native build already links `codetracer_trace_writer_nim`,
//! which ships its own Nim runtime (`@psystem.nim.c.o`, `NimMain`,
//! `allocSharedImpl`, ...). Linking a second Nim runtime in via
//! `cc::Build::compile()` produces "multiple definition" errors at the
//! final `rustc -C link` step, because static archives merge all their
//! object files into the consumer's symbol namespace.
//!
//! Shared libraries solve this cleanly: their internal symbols are
//! private to the .so unless explicitly exported, so two independent Nim
//! runtimes can coexist as long as each lives behind its own dynamic
//! library boundary. We compile the emulator's generated C files with
//! `-fvisibility=hidden` and link them into a `cdylib`; only the `mcr*`
//! symbols (and `NimMain`) carry `__attribute__((visibility("default")))`
//! by virtue of Nim's `{.exportc, dynlib.}` semantics — for the others
//! we tighten visibility ourselves via a linker version script.
//!
//! The wasm32 build does not pull in `codetracer_trace_writer_nim`
//! (see the `browser-transport` feature in `Cargo.toml`), so there is
//! exactly one Nim runtime in the final wasm module. A static archive
//! is therefore safe and avoids the cost of building a wasm `cdylib`.

use std::collections::HashMap;
use std::env;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus};

mod path_tools;
use path_tools::{bash_command, which_on_path};

#[derive(Debug, Clone)]
struct PrivateEmulatorBuild {
    emulator_dir: PathBuf,
    native_c_dir: PathBuf,
    wasm_c_dir: PathBuf,
    native_build_script: PathBuf,
    wasm_build_script: PathBuf,
    include_dirs: Vec<PathBuf>,
    extra_sources: Vec<PathBuf>,
    link_name: String,
    exports_file: PathBuf,
    windows_cflags: Vec<String>,
    native_cflags: Vec<String>,
    wasm_cflags: Vec<String>,
}

/// Set for the inner run of this script, the one that builds the emulator.
const EMULATOR_RUN: &str = "CT_DB_BACKEND_BUILD_EMULATOR";

/// The parts of the emulator's build, as a failure names them.
const GENERATING: &str = "generating its C";
const COMPILING: &str = "compiling its C";
const LINKING: &str = "linking its library";
const IMPORT_LIBRARY: &str = "making its import library";

/// Where the inner run records the part it is at, in OUT_DIR.
const EMULATOR_PART: &str = "mcr-emulator-build.part";

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    if env::var_os(EMULATOR_RUN).is_some() {
        build_emulator(&resolve_recorder_root(&manifest_dir));
        return;
    }
    emit_replay_provenance();
    println!("cargo:rerun-if-changed=build.rs");
    // Refuses a missing sibling here, where its remedy is printed.
    resolve_recorder_root(&manifest_dir);
    build_emulator_reported_in_one_line();
}

/// Build the emulator in a second run of this script and report it in one line.
///
/// Everything the emulator's build prints -- its generator, the compilers, the
/// linker, cc, this script's own panics -- goes to `mcr-emulator-build.log` in
/// OUT_DIR, which only this user can read. A failure names the part that failed
/// and its exit code, and, outside a workflow, that file. A success hands
/// cargo the inner run's directives and this script's own warnings, and leaves
/// no log. The second run is what makes this hold for every tool the build
/// starts, on every host. `ci/test/emulator-build-output-test.sh` holds it.
fn build_emulator_reported_in_one_line() {
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let log_path = out_dir.join("mcr-emulator-build.log");
    let directives_path = out_dir.join("mcr-emulator-build.directives");
    let part_path = out_dir.join(EMULATOR_PART);
    let _ = std::fs::remove_file(&part_path);

    let status = Command::new(env::current_exe().expect("this script's own path"))
        .env(EMULATOR_RUN, "1")
        .stdout(create_private_file(&directives_path))
        .stderr(create_private_file(&log_path))
        .status()
        .expect("run this script again");
    let directives = std::fs::read(&directives_path).unwrap_or_default();
    let _ = std::fs::remove_file(&directives_path);

    if status.success() {
        for line in String::from_utf8_lossy(&directives).lines() {
            // This script's directives alone: cc hands every line of a
            // compiler's stderr over as a warning.
            let ours = ["cargo:rerun-if-", "cargo:rustc-", "cargo:warning=db-backend"];
            if ours.iter().any(|directive| line.starts_with(directive)) {
                println!("{line}");
            }
        }
        let _ = std::fs::remove_file(&log_path);
        let _ = std::fs::remove_file(&part_path);
        return;
    }

    // What the tools wrote to stdout belongs in the log too.
    if let Ok(mut log) = std::fs::OpenOptions::new().append(true).open(&log_path) {
        use std::io::Write;
        let _ = log.write_all(&directives);
    }
    let mut part = std::fs::read_to_string(&part_path).unwrap_or_else(|_| "starting".to_owned());
    if !part.ends_with(')') {
        part = format!("{part} ({})", exit_code(status));
    }
    eprintln!("db-backend: the MCR emulator's build failed at: {part}");
    if env::var("GITHUB_ACTIONS").as_deref() != Ok("true") {
        eprintln!("db-backend: its output is in {}", log_path.display());
    }
    std::process::exit(1);
}

/// An empty file that only this user can read.
fn create_private_file(path: &Path) -> std::fs::File {
    // A file left by an earlier run keeps its mode when it is truncated.
    let _ = std::fs::remove_file(path);
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path).expect("create a file in OUT_DIR")
}

fn exit_code(status: ExitStatus) -> String {
    status
        .code()
        .map_or_else(|| "killed by a signal".to_owned(), |code| format!("exit {code}"))
}

/// Record the part of the emulator's build that starts now.
fn begin_part(part: &str) {
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let _ = std::fs::write(out_dir.join(EMULATOR_PART), part);
}

/// Stop unless `status` is a success, recording `part` and the exit code for
/// the one line that is printed; `detail` goes to the log.
fn require_success(status: ExitStatus, part: &str, detail: &str) {
    if !status.success() {
        begin_part(&format!("{part} ({})", exit_code(status)));
        panic!("{detail}: {status}");
    }
}

fn build_emulator(recorder_root: &Path) {
    let target_arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();

    let emulator_dir = recorder_root.join("ct_emulator");
    begin_part("reading its build settings");
    let private_build = load_private_emulator_build(&emulator_dir);

    // Windows: link the real Nim MCR emulator as `mcr_emulator.dll`. The
    // recorder's emulator C generation pipeline (build_native_api.sh)
    // already runs on Windows under Git Bash, and Nim's `--app:lib`
    // mode emits the `mcr*`/`NimMain` symbols with `__declspec(dllexport)`
    // via nimbase.h's `N_LIB_EXPORT`. We link the generated objects into
    // a DLL (with an import library for rustc) and deploy the DLL next
    // to the final binary so the loader can find it at runtime. The
    // previous Windows stub (build_windows_stub) was a placeholder while
    // the Windows bring-up was getting off the ground; it's gone now.
    if target_os == "windows" {
        build_windows(&private_build);
        return;
    }

    if target_arch == "wasm32" {
        build_wasm32(&private_build);
    } else {
        build_native(&private_build, &target_arch);
    }
}

/// Identify the actual working-tree inputs, including edits before a commit.
/// Archives may build without Git; their unknown provenance is explicitly
/// refused by checkout-based real-stack test lanes rather than guessed.
fn emit_replay_provenance() {
    use std::io::Write;
    use std::process::Stdio;
    let root = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap()).join("../..");
    let git = |args: &[&str]| Command::new("git").current_dir(&root).args(args).output();
    for name in ["index", "HEAD"] {
        if let Ok(path) = git(&["rev-parse", "--git-path", name])
            && path.status.success()
        {
            println!(
                "cargo:rerun-if-changed={}",
                root.join(String::from_utf8_lossy(&path.stdout).trim()).display()
            );
        }
    }
    let provenance = (|| -> Option<(String, String)> {
        let revision = git(&["rev-parse", "HEAD"]).ok()?;
        if !revision.status.success() {
            return None;
        }
        let files = git(&["ls-files", "-z", "--", "src/db-backend", "src/libs", "libs"]).ok()?;
        if !files.status.success() {
            return None;
        }
        let paths: Vec<&str> = std::str::from_utf8(&files.stdout)
            .ok()?
            .split('\0')
            .filter(|p| !p.is_empty() && root.join(p).is_file())
            .collect();
        if paths.is_empty() {
            return None;
        }
        for path in &paths {
            println!("cargo:rerun-if-changed={}", root.join(path).display());
        }
        // Keep each argv below Windows' command-line length limit.
        let mut hashes = Vec::new();
        for chunk in paths.chunks(64) {
            let output = Command::new("git")
                .current_dir(&root)
                .args(["hash-object", "--"])
                .args(chunk)
                .output()
                .ok()?;
            if !output.status.success() {
                return None;
            }
            hashes.extend_from_slice(&output.stdout);
        }
        // Include path names: equal-content renames can alter Rust module
        // wiring even though a bare sequence of content hashes is unchanged.
        let mut input = Vec::new();
        for (path, hash) in paths.iter().zip(hashes.split(|b| *b == b'\n')) {
            input.extend_from_slice(path.as_bytes());
            input.push(0);
            input.extend_from_slice(hash);
            input.push(b'\n');
        }
        let mut child = Command::new("git")
            .current_dir(&root)
            .args(["hash-object", "--stdin"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .ok()?;
        child.stdin.take()?.write_all(&input).ok()?;
        let fingerprint = child.wait_with_output().ok()?;
        if !fingerprint.status.success() {
            return None;
        }
        Some((
            String::from_utf8(revision.stdout).ok()?.trim().to_owned(),
            String::from_utf8(fingerprint.stdout).ok()?.trim().to_owned(),
        ))
    })()
    .unwrap_or_else(|| ("unknown".into(), "unknown".into()));
    println!("cargo:rustc-env=CT_REPLAY_REVISION={}", provenance.0);
    println!("cargo:rustc-env=CT_REPLAY_FINGERPRINT={}", provenance.1);
}

/// Locate the sibling `codetracer-native-recorder` checkout that supplies the
/// Nim MCR emulator, or fail with a diagnostic that names the requirement.
///
/// ## Why this is a hard failure rather than a graceful skip
///
/// It used to be a skip: a missing sibling printed one `cargo:warning` and
/// returned early, bypassing the only `cargo:rustc-link-search` /
/// `cargo:rustc-link-lib=dylib=mcr_emulator` emits in this file. That reads
/// like graceful degradation, but nothing on the Rust side degrades with it.
/// `src/lib.rs` declares `pub mod emulator_ffi;` (and `emulator_origin`,
/// `emulator_session`, `data_watch`) UNCONDITIONALLY, and `emulator_ffi.rs`
/// declares eighty `pub fn mcr*` plus `NimMain` in one `unsafe extern "C"`
/// block with no `#[cfg]`. Skipping the link directives therefore did not
/// avoid the dependency — it only deferred it, from a build-script message
/// nobody reads (the build runs cargo as one action and shows its output only
/// on failure) to eighty-one
/// undefined symbols at the final `rustc -C link` step, attributed to the
/// linker rather than to the missing checkout.
///
/// Making the optionality real instead — a `mcr-emulator` cargo feature and a
/// `cargo:rustc-cfg=has_mcr_emulator` gating those modules — would have to
/// gate every consumer too: `EmulatorReplaySession`, the M17/M20 origin tiers
/// and the M22 data-watch surface are referenced from `dap_handler`,
/// `origin_query`, `replay`, `stack_unwinder`, `task`, `main` and eight
/// integration tests. There is no configuration in this repository that wants
/// a db-backend without them, so the honest contract is "required", stated
/// here where the remedy still fits on screen.
///
/// The search order matches `scripts/require-siblings.sh` and
/// `scripts/detect-siblings.sh`: the canonical `CT_<NAME>_SIBLING` override
/// first (cross-repo-builds.md §2.1), then the workspace sibling.
fn resolve_recorder_root(manifest_dir: &Path) -> PathBuf {
    println!("cargo:rerun-if-env-changed=CT_CODETRACER_NATIVE_RECORDER_SIBLING");

    // `../../../` from `<workspace>/codetracer/src/db-backend` is the
    // workspace root.
    let workspace_sibling = manifest_dir.join("../../../codetracer-native-recorder");
    let override_path = env::var_os("CT_CODETRACER_NATIVE_RECORDER_SIBLING").map(PathBuf::from);

    let mut tried: Vec<String> = Vec::new();
    for (source, candidate) in [
        ("CT_CODETRACER_NATIVE_RECORDER_SIBLING", override_path),
        ("workspace sibling", Some(workspace_sibling)),
    ] {
        let Some(candidate) = candidate else { continue };
        // The emulator sources, not merely the directory: a clone that exists
        // but is missing `ct_emulator/` fails later in exactly the same
        // confusing way, so treat it the same as an absent one.
        let emulator_dir = candidate.join("ct_emulator");
        if emulator_dir.is_dir() {
            return candidate
                .canonicalize()
                .expect("canonicalize sibling codetracer-native-recorder repo");
        }
        tried.push(format!("  {source}: {}/ct_emulator", candidate.display()));
    }

    // A raw literal rather than `\`-continuations: continuations strip the
    // leading whitespace of each line, which would flatten the indentation of
    // the copy-pasteable commands below.
    const REMEDY: &str = r#"
That repository supplies the Nim MCR emulator this build script compiles and
links as lib<CT_MCR_EMULATOR_LINK_NAME>.so. Without it the crate does not
merely lose a feature: src/lib.rs exports `emulator_ffi`, `emulator_origin`,
`emulator_session` and `data_watch` unconditionally, so the link step fails
with 81 undefined `mcr*` symbols.

Fix it by completing the workspace:

    cd <workspace> && repro ws enable codetracer

or clone it directly:

    git clone https://github.com/metacraft-labs/codetracer-native-recorder <workspace>/codetracer-native-recorder

If the checkout lives somewhere else, point at it with
CT_CODETRACER_NATIVE_RECORDER_SIBLING=<path>.

`bash scripts/require-siblings.sh` checks this, and every other sibling the
build resolves by relative path, before the build starts."#;

    panic!(
        "db-backend requires the sibling `codetracer-native-recorder` checkout, and it \
         was not found.\n\nLooked for a `ct_emulator/` directory at:\n{}\n{REMEDY}",
        tried.join("\n")
    );
}

// =====================================================================
// Windows target: shared library (DLL + import lib) built from the real
// Nim-generated C. Mirrors `build_native` but skips the GNU-ld version
// script (we use Nim's N_LIB_EXPORT macro, which expands to
// `__declspec(dllexport)` on Windows, to filter the export surface) and
// uses `--out-implib` so rustc has an import library to link against.
// =====================================================================
fn build_windows(private_build: &PrivateEmulatorBuild) {
    let emulator_dir = &private_build.emulator_dir;
    // Windows: reuse the same rerun-if-changed inputs as `build_native`
    // so editing the Nim source or build script forces a rebuild.
    let native_c_dir = private_build.native_c_dir.clone();

    track_nim_inputs(emulator_dir);

    // Windows: if Nim-generated C files are stale or missing, invoke the
    // recorder's build script.  `regenerate_c` has a Windows branch that
    // runs bash directly (no direnv).
    let regenerated = needs_regeneration(emulator_dir, &native_c_dir);
    if regenerated {
        regenerate_c(emulator_dir, &private_build.native_build_script, &native_c_dir);
    }
    track_generated_c(&native_c_dir, regenerated);

    begin_part(COMPILING);
    let nim_lib = read_nim_lib_path(&native_c_dir);

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let obj_dir = out_dir.join(format!("{}_obj", private_build.link_name));
    std::fs::create_dir_all(&obj_dir).expect("create obj_dir");

    // Windows: compile every generated .c TU into an object. We rely on
    // nimbase.h's `N_LIB_EXPORT` -> `__declspec(dllexport)` for the
    // public surface; no extra -fvisibility flags needed (matches the
    // native build's intent of letting the macro drive export choices).
    let mut object_files = Vec::new();
    for entry in std::fs::read_dir(&native_c_dir).expect("read native_c_files dir") {
        let entry = entry.expect("dir entry");
        let path = entry.path();
        if path.extension().is_some_and(|e| e == "c") {
            let obj = compile_c_to_obj_windows(&path, &obj_dir, &nim_lib, private_build);
            object_files.push(obj);
        }
    }
    // Nim records hand-written `{.compile.}` units as cache markers rather
    // than copying their C sources into native_c_files. Compile the private
    // contract's authoritative list explicitly, just as the POSIX build does;
    // otherwise the DLL is missing xxh64, scalar-FP, and x87 symbols.
    for source in &private_build.extra_sources {
        assert!(
            source.is_file(),
            "emulator extra source is missing: {}",
            source.display()
        );
        let obj = compile_c_to_obj_windows(source, &obj_dir, &nim_lib, private_build);
        object_files.push(obj);
    }
    assert!(
        !object_files.is_empty(),
        "no .c files found in {} — did Nim regeneration succeed?",
        native_c_dir.display()
    );

    // Windows: link objects into mcr_emulator.dll + import lib via gcc.
    // `-static-libgcc` is critical here: otherwise the runtime loader
    // needs `libgcc_s_seh-1.dll` next to the executable, which our
    // toolchain doesn't ship. The existing monitor shim build hit the
    // same issue.
    begin_part(LINKING);
    let dll_path = link_shared_windows(&object_files, &out_dir, &private_build.link_name);

    let parent = dll_path.parent().expect("dll has parent");
    println!("cargo:rustc-link-search=native={}", parent.display());
    println!("cargo:rustc-link-lib=dylib={}", private_build.link_name);

    // Windows: deploy mcr_emulator.dll next to the final executable.
    // cargo's `rustc-link-search` only affects link time; at runtime
    // the Windows loader looks in the directory of the EXE (and the
    // search path). OUT_DIR is laid out as
    //   <target>/<profile>/build/<pkg>-<hash>/out
    // so the profile dir is three parents up.
    let out = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let profile_dir = out
        .parent()
        .and_then(|p| p.parent())
        .and_then(|p| p.parent())
        .expect("OUT_DIR has at least three parents (.../target/<profile>/build/<pkg>/out)");
    let dll_name = format!("{}.dll", private_build.link_name);
    let dest = profile_dir.join(&dll_name);
    std::fs::copy(&dll_path, &dest).expect("copy emulator DLL to profile dir");
    // Also drop it into a `deps/` subdir if it exists, where some cargo
    // workspace targets place artifacts (test binaries, etc.).
    let deps_dir = profile_dir.join("deps");
    if deps_dir.exists() {
        let _ = std::fs::copy(&dll_path, deps_dir.join(&dll_name));
    }
    // Windows: drop mcr_emulator.lib (the MSVC import lib) next to the
    // DLL too, so cargo's standard link-search paths (profile dir +
    // profile/deps) resolve `-l mcr_emulator` even when the
    // ``cargo:rustc-link-search`` emit for our OUT_DIR doesn't propagate
    // to the final link command (observed with custom --target-dir
    // values under ``rust-lld``: replay-server's own OUT_DIR is missing
    // from the linker's /LIBPATH list, causing
    // ``could not open 'mcr_emulator.lib': no such file or directory``).
    let implib_msvc_src = out_dir.join(format!("{}.lib", private_build.link_name));
    if cfg!(target_env = "msvc") && implib_msvc_src.exists() {
        let implib_name = format!("{}.lib", private_build.link_name);
        let _ = std::fs::copy(&implib_msvc_src, profile_dir.join(&implib_name));
        if deps_dir.exists() {
            let _ = std::fs::copy(&implib_msvc_src, deps_dir.join(&implib_name));
        }
        // Surface the profile + deps directories as link-search paths
        // so the rustc-driven linker invocation has a stable LIBPATH
        // entry regardless of which build.rs hash cargo settled on.
        println!("cargo:rustc-link-search=native={}", profile_dir.display());
        println!("cargo:rustc-link-search=native={}", deps_dir.display());
    }

    println!(
        "cargo:warning=db-backend: linked Nim MCR emulator ({} TUs)",
        object_files.len()
    );
}

/// Windows: resolve the GCC executable to use for both compilation and
/// linking of the emulator DLL. We invoke gcc directly (not via
/// cc::Build) because the Rust toolchain on this host is
/// `x86_64-pc-windows-msvc`, which makes cc::Build pick MSVC's
/// `cl.exe` — but we need a GNU toolchain to produce a Nim-compatible
/// DLL with `--out-implib` and `-static-libgcc`. gcc lands on PATH via
/// env.ps1 / explicit prepend (D:\metacraft-dev-deps\gcc\15.2.0\bin).
fn resolve_gcc_windows() -> PathBuf {
    if let Ok(p) = env::var("MCR_EMULATOR_CC") {
        return PathBuf::from(p);
    }
    // Search PATH for gcc.exe. We deliberately do not use cc::Build
    // here, because under the MSVC target it returns cl.exe.
    if let Ok(path_var) = env::var("PATH") {
        let sep = if cfg!(windows) { ';' } else { ':' };
        for dir in path_var.split(sep) {
            if dir.is_empty() {
                continue;
            }
            let candidate = Path::new(dir).join("gcc.exe");
            if candidate.is_file() {
                return candidate;
            }
        }
    }
    // Fallback: bare name; will surface a clear "program not found"
    // error on spawn if PATH lookup also fails.
    PathBuf::from("gcc.exe")
}

/// Windows: strip the `\\?\` extended-length prefix from a path so it
/// can be passed to tools that don't understand the prefix (e.g. gcc,
/// lib.exe). Rust's `Path::canonicalize` always returns the `\\?\`
/// form, but most native Windows tools accept the equivalent
/// non-prefixed path just fine.
fn strip_unc_prefix(p: &Path) -> PathBuf {
    let s = p.to_string_lossy().into_owned();
    if let Some(rest) = s.strip_prefix(r"\\?\") {
        // Don't strip UNC server paths (\\?\UNC\server\share\...): they
        // need a different rewrite. We don't expect those here, but be
        // defensive.
        if let Some(server) = rest.strip_prefix(r"UNC\") {
            return PathBuf::from(format!(r"\\{server}"));
        }
        return PathBuf::from(rest);
    }
    PathBuf::from(s)
}

/// Windows: compile a single .c file into an object file by invoking
/// gcc directly. No `-fPIC` (irrelevant on Windows; PEs are inherently
/// position-independent at module load time). No `-fvisibility=hidden`
/// (matches `compile_c_to_obj_native`'s rationale: the `mcr*` exports
/// are filtered by `__declspec(dllexport)` via N_LIB_EXPORT, not by
/// ELF-style visibility attributes).
fn compile_c_to_obj_windows(
    src: &Path,
    obj_dir: &Path,
    nim_lib: &Path,
    private_build: &PrivateEmulatorBuild,
) -> PathBuf {
    let stem = src
        .file_name()
        .expect("src has file_name")
        .to_string_lossy()
        .replace('@', "_");
    let obj = obj_dir.join(format!("{stem}.o"));

    // Windows: gcc chokes on `\\?\` UNC-extended paths; strip the prefix.
    let src_arg = strip_unc_prefix(src);
    let obj_arg = strip_unc_prefix(&obj);
    let nim_lib_arg = strip_unc_prefix(nim_lib);
    let include_dirs: Vec<PathBuf> = private_build.include_dirs.iter().map(|p| strip_unc_prefix(p)).collect();

    let gcc = resolve_gcc_windows();
    let mut cmd = Command::new(&gcc);
    cmd.arg("-c");
    for flag in &private_build.windows_cflags {
        cmd.arg(flag);
    }
    cmd.arg("-I").arg(&nim_lib_arg);
    for include_dir in &include_dirs {
        cmd.arg("-I").arg(include_dir);
    }
    cmd.arg("-o").arg(&obj_arg).arg(&src_arg);
    let status = cmd.status().expect("invoke gcc");
    require_success(
        status,
        COMPILING,
        &format!("failed compiling {} via {}", src.display(), gcc.display()),
    );
    obj
}

/// Windows: link the objects into `mcr_emulator.dll`. We produce two
/// import libraries:
///
///   * `libmcr_emulator.dll.a` — MinGW-format archive, emitted by gcc
///     via `-Wl,--out-implib`. Useful if the consumer's rustc toolchain
///     is `*-windows-gnu`.
///   * `mcr_emulator.lib` — MSVC-format import library. We generate
///     this from a `.def` file (also produced by gcc via
///     `-Wl,--output-def`) using MSVC's `lib.exe`, since rustc with the
///     `*-windows-msvc` target uses MSVC's `link.exe` which only
///     consumes MSVC-format .lib files. If `lib.exe` is unavailable we
///     fall back to MinGW's `dlltool.exe`, which can produce a `.lib`
///     archive that recent MSVC linkers accept.
///
/// `-static-libgcc` is required so the DLL does not pull in
/// `libgcc_s_seh-1.dll` at runtime (which we'd then have to deploy
/// alongside the .exe).
fn link_shared_windows(objects: &[PathBuf], out_dir: &Path, link_name: &str) -> PathBuf {
    let dll_name = format!("{link_name}.dll");
    let dll_path = out_dir.join(&dll_name);
    let implib_a_path = out_dir.join(format!("lib{link_name}.dll.a"));
    let def_path = out_dir.join(format!("{link_name}.def"));
    let implib_msvc_path = out_dir.join(format!("{link_name}.lib"));

    // Windows: strip `\\?\` from every path we pass to gcc/lib.exe.
    let dll_arg = strip_unc_prefix(&dll_path);
    let implib_a_arg = strip_unc_prefix(&implib_a_path);
    let def_arg = strip_unc_prefix(&def_path);
    let implib_msvc_arg = strip_unc_prefix(&implib_msvc_path);

    let gcc = resolve_gcc_windows();
    let mut cmd = Command::new(&gcc);
    cmd.arg("-shared").arg("-static-libgcc").arg("-o").arg(&dll_arg);
    for obj in objects {
        cmd.arg(strip_unc_prefix(obj));
    }
    cmd.arg(format!("-Wl,--out-implib,{}", implib_a_arg.display()));
    cmd.arg(format!("-Wl,--output-def,{}", def_arg.display()));
    // Link against ws2_32 for any Nim networking surface that may end
    // up in the runtime stdlib pieces (sockets, host lookups, …);
    // harmless if unused.
    cmd.arg("-lws2_32");

    let status = cmd.status().expect("invoke gcc linker");
    require_success(
        status,
        LINKING,
        &format!("failed linking {} via {}", dll_path.display(), gcc.display()),
    );

    // Build an MSVC-format import library. Prefer `lib.exe` (cleanest
    // and matches the toolchain rustc is invoking); fall back to
    // `dlltool.exe` if lib.exe isn't on PATH.
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    if target_env == "msvc" {
        if let Some(lib_exe) = which_on_path("lib.exe") {
            let status = Command::new(&lib_exe)
                .arg(format!("/def:{}", def_arg.display()))
                .arg("/machine:x64")
                .arg(format!("/out:{}", implib_msvc_arg.display()))
                .status()
                .expect("invoke lib.exe");
            require_success(
                status,
                IMPORT_LIBRARY,
                &format!(
                    "lib.exe failed to produce {} from {}",
                    implib_msvc_path.display(),
                    def_path.display()
                ),
            );
        } else if let Some(dlltool) = which_on_path("dlltool.exe") {
            let status = Command::new(&dlltool)
                .arg("--dllname")
                .arg(&dll_name)
                .arg("--def")
                .arg(&def_arg)
                .arg("--output-lib")
                .arg(&implib_msvc_arg)
                .arg("--machine")
                .arg("i386:x86-64")
                .status()
                .expect("invoke dlltool");
            require_success(
                status,
                IMPORT_LIBRARY,
                &format!(
                    "dlltool failed to produce {} from {}",
                    implib_msvc_path.display(),
                    def_path.display()
                ),
            );
        } else {
            panic!(
                "neither lib.exe (MSVC Build Tools) nor dlltool.exe (MinGW) is on PATH; \
                 cannot produce an MSVC-format import library for {dll_name}"
            );
        }
    }

    dll_path
}

// =====================================================================
// Native target: shared library + version script.
// =====================================================================

fn build_native(private_build: &PrivateEmulatorBuild, target_arch: &str) {
    let emulator_dir = &private_build.emulator_dir;
    let native_c_dir = private_build.native_c_dir.clone();

    track_nim_inputs(emulator_dir);

    let regenerated = needs_regeneration(emulator_dir, &native_c_dir);
    if regenerated {
        regenerate_c(emulator_dir, &private_build.native_build_script, &native_c_dir);
    }
    track_generated_c(&native_c_dir, regenerated);

    begin_part(COMPILING);
    let nim_lib = read_nim_lib_path(&native_c_dir);

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let obj_dir = out_dir.join(format!("{}_obj", private_build.link_name));
    std::fs::create_dir_all(&obj_dir).expect("create obj_dir");

    let mut object_files = Vec::new();
    for entry in std::fs::read_dir(&native_c_dir).expect("read native_c_files dir") {
        let entry = entry.expect("dir entry");
        let path = entry.path();
        if path.extension().is_some_and(|e| e == "c") {
            let obj = compile_c_to_obj_native(&path, &obj_dir, &nim_lib, private_build);
            object_files.push(obj);
        }
    }
    for extra_src in &private_build.extra_sources {
        println!("cargo:rerun-if-changed={}", extra_src.display());
        if extra_src.exists() {
            object_files.push(compile_c_to_obj_native(extra_src, &obj_dir, &nim_lib, private_build));
        }
    }
    assert!(
        !object_files.is_empty(),
        "no .c files found in {} — did Nim regeneration succeed?",
        native_c_dir.display()
    );

    begin_part(LINKING);
    let so_path = link_shared(&object_files, &out_dir, target_arch, private_build);

    let parent = so_path.parent().expect("so has parent");
    println!("cargo:rustc-link-search=native={}", parent.display());
    println!("cargo:rustc-link-lib=dylib={}", private_build.link_name);
    // THE BINARY FINDS THE LIBRARY BESIDE ITSELF, AND NOWHERE ELSE. Its only
    // run-time search path is its own directory (`$ORIGIN` on Linux,
    // `@loader_path` on macOS), and the library is deployed there: into the
    // profile directory, where `replay-server` is linked, and into `deps/`,
    // where cargo links the test binaries. Whoever installs `replay-server`
    // elsewhere copies the library with it (repro.nim,
    // build_for_extension.sh).
    //
    // There used to be a second entry, `-rpath <OUT_DIR>`, and that is the
    // defect this replaces: a produced binary carried a load path into a
    // build-scratch directory. Measured consequences (codetracer-pm
    // issues/2026-10-05-ui-tup-cargo-targets-collide-across-workspaces-and-compilers.md):
    // macOS's /tmp cleanup emptied that `out/` and an installed
    // `replay-server` stopped loading (2026-10-12); on 2026-11-05 a running
    // test's `replay-server` failed with "libmcr_emulator.so: file too short"
    // while another checkout relinked the library in a shared target, and a
    // completed rewrite would have been loaded silently, as that checkout's
    // emulator under this checkout's server. On macOS the library's own
    // install name was the absolute OUT_DIR path, so the load command itself
    // pointed into scratch; it is `@rpath/<name>` now (link_shared).
    if cfg!(target_os = "macos") {
        println!("cargo:rustc-link-arg=-Wl,-rpath,@loader_path");
    } else {
        println!("cargo:rustc-link-arg=-Wl,-rpath,$ORIGIN");
    }
    deploy_shared_beside_binaries(&so_path);

    println!(
        "cargo:warning=db-backend: linked Nim MCR emulator ({} TUs)",
        object_files.len()
    );
}

/// Compile a single .c file into an object file with hidden-visibility
/// defaults so that the Nim runtime symbols stay private to the .so.
fn compile_c_to_obj_native(
    src: &Path,
    obj_dir: &Path,
    nim_lib: &Path,
    private_build: &PrivateEmulatorBuild,
) -> PathBuf {
    let stem = src
        .file_name()
        .expect("src has file_name")
        .to_string_lossy()
        .replace('@', "_");
    let obj = obj_dir.join(format!("{stem}.o"));

    let mut build = cc::Build::new();
    build.file(src).include(nim_lib);
    for include_dir in &private_build.include_dirs {
        build.include(include_dir);
    }
    for flag in &private_build.native_cflags {
        build.flag_if_supported(flag);
    }
    // Note: we intentionally do NOT pass `-fvisibility=hidden` here. Doing
    // so promotes every Nim-emitted symbol (including the `mcr*` exports)
    // to ELF visibility HIDDEN, which the linker version script then cannot
    // promote back to default. Visibility filtering is done entirely at
    // link time via the version script in `link_shared` below — that
    // approach keeps the explicit `mcr*` allowlist authoritative.

    let compiler = build.get_compiler();
    let mut cmd = compiler.to_command();
    cmd.arg("-c").arg(src).arg("-o").arg(&obj);
    let status = cmd.status().expect("invoke C compiler");
    require_success(status, COMPILING, &format!("failed compiling {}", src.display()));
    obj
}

/// Link the previously-compiled object files into a shared library and
/// return the path to the resulting `lib<name>.so` (or `.dylib`).
/// Linux: copy the emulator next to the final executable, as `build_windows`
/// does for its DLL, so that whatever copies `replay-server` out of the target
/// can copy the library with it. By rename, so that a reader sees the old file
/// or the new one and never a partial one. OUT_DIR is laid out as
/// `<target>/<profile>/build/<pkg>-<hash>/out`.
/// Copy the emulator library into every directory cargo links a binary that
/// loads it: the profile directory (`replay-server`, `virtualization-layers`,
/// ...) and `deps/` (test and bench binaries). Each copy is written beside the
/// build script's output and renamed into place, so a binary starting while
/// another build deploys never maps half a library.
fn deploy_shared_beside_binaries(so_path: &Path) {
    let out = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let profile_dir = out
        .parent()
        .and_then(|p| p.parent())
        .and_then(|p| p.parent())
        .expect("OUT_DIR has at least three parents (.../target/<profile>/build/<pkg>/out)");
    let file_name = so_path.file_name().expect("library has a file name");
    for dir in [profile_dir.to_path_buf(), profile_dir.join("deps")] {
        std::fs::create_dir_all(&dir).expect("create the directory the library is deployed to");
        let dest = dir.join(file_name);
        let partial = out.join(format!("{}.deploy", file_name.to_string_lossy()));
        std::fs::copy(so_path, &partial).expect("copy emulator library beside the binaries");
        std::fs::rename(&partial, &dest).expect("move emulator library beside the binaries");
    }
}

fn link_shared(
    objects: &[PathBuf],
    out_dir: &Path,
    target_arch: &str,
    private_build: &PrivateEmulatorBuild,
) -> PathBuf {
    let so_name = if cfg!(target_os = "macos") {
        format!("lib{}.dylib", private_build.link_name)
    } else {
        format!("lib{}.so", private_build.link_name)
    };
    let so_path = out_dir.join(so_name);

    let version_script = out_dir.join(format!("{}.ver", private_build.link_name));
    write_version_script(&version_script, &read_exported_symbols(&private_build.exports_file));

    let _ = target_arch;

    let cc = env::var("CC").unwrap_or_else(|_| "cc".to_string());
    let mut cmd = Command::new(cc);
    if cfg!(target_os = "macos") {
        // `@rpath/<name>`, not the default (the absolute output path in
        // OUT_DIR, which every binary would then record as its load command).
        // The binary's rpath is `@loader_path` (build_native).
        let file_name = so_path.file_name().expect("library has a file name");
        cmd.arg("-dynamiclib")
            .arg(format!("-Wl,-install_name,@rpath/{}", file_name.to_string_lossy()))
            .arg("-o")
            .arg(&so_path);
    } else {
        cmd.arg("-shared").arg("-fPIC").arg("-o").arg(&so_path);
    }
    for obj in objects {
        cmd.arg(obj);
    }
    cmd.arg("-pthread");
    if !cfg!(target_os = "macos") {
        cmd.arg(format!("-Wl,--version-script,{}", version_script.display()));
    }
    let status = cmd.status().expect("invoke linker");
    require_success(status, LINKING, &format!("failed linking {}", so_path.display()));
    so_path
}

fn read_exported_symbols(exports_file: &Path) -> Vec<String> {
    println!("cargo:rerun-if-changed={}", exports_file.display());
    let contents = std::fs::read_to_string(exports_file)
        .unwrap_or_else(|e| panic!("failed to read emulator export list {}: {e}", exports_file.display()));
    let mut symbols = Vec::new();
    for (index, line) in contents.lines().enumerate() {
        let symbol = line.trim();
        if symbol.is_empty() || symbol.starts_with('#') {
            continue;
        }
        assert!(
            symbol.chars().all(|c| c.is_ascii_alphanumeric() || c == '_'),
            "invalid symbol `{symbol}` at {}:{}",
            exports_file.display(),
            index + 1
        );
        symbols.push(symbol.to_owned());
    }
    assert!(
        !symbols.is_empty(),
        "emulator export list {} did not contain any symbols",
        exports_file.display()
    );
    symbols
}

fn validate_link_name(link_name: &str) {
    assert!(!link_name.is_empty(), "emulator link name must not be empty");
    assert!(
        link_name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_'),
        "invalid emulator link name `{link_name}`"
    );
}

fn write_version_script(version_script: &Path, symbols: &[String]) {
    let mut body = String::from("{\n    global:\n");
    for symbol in symbols {
        body.push_str("        ");
        body.push_str(symbol);
        body.push_str(";\n");
    }
    body.push_str("    local:\n        *;\n};\n");
    std::fs::write(version_script, body).expect("write version script");
}

// =====================================================================
// wasm32 target: plain static archive via cc::Build.
// =====================================================================

fn build_wasm32(private_build: &PrivateEmulatorBuild) {
    let emulator_dir = &private_build.emulator_dir;
    let wasm_c_dir = private_build.wasm_c_dir.clone();

    track_nim_inputs(emulator_dir);
    println!("cargo:rerun-if-changed={}", private_build.wasm_build_script.display());

    let regenerated = needs_regeneration(emulator_dir, &wasm_c_dir);
    if regenerated {
        regenerate_c(emulator_dir, &private_build.wasm_build_script, &wasm_c_dir);
    }
    track_generated_c(&wasm_c_dir, regenerated);

    begin_part(COMPILING);
    let nim_lib = read_nim_lib_path(&wasm_c_dir);

    // wasm-sysroot path lives next to the consumer crate (db-backend),
    // not the recorder, because it is specific to the db-backend wasm
    // build's chosen libc surface.
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let wasm_sysroot_include = manifest_dir.join("wasm-sysroot/include");
    assert!(
        wasm_sysroot_include.exists(),
        "expected wasm-sysroot/include at {}",
        wasm_sysroot_include.display()
    );

    // Collect the generated .c files. The cc::Build call below produces
    // a single static archive `libmcr_emulator.a` in OUT_DIR, which
    // cargo links into the final wasm binary alongside Rust object files.
    let mut sources = Vec::new();
    for entry in std::fs::read_dir(&wasm_c_dir).expect("read wasm_c_files dir") {
        let entry = entry.expect("dir entry");
        let path = entry.path();
        if path.extension().is_some_and(|e| e == "c") {
            sources.push(path);
        }
    }
    for extra_src in &private_build.extra_sources {
        assert!(
            extra_src.exists(),
            "expected private emulator extra source at {}",
            extra_src.display()
        );
        sources.push(extra_src.clone());
    }
    assert!(
        !sources.is_empty(),
        "no .c files found in {} — did Nim regeneration succeed?",
        wasm_c_dir.display()
    );

    // Minimal libc stubs for POSIX process primitives (getpid) that have no
    // provider on wasm32-unknown-unknown. They belong to the db-backend's
    // trimmed wasm libc surface (the wasm-sysroot), so they live and compile
    // alongside it rather than in the recorder's emulator sources. Without a
    // definition wasm-ld leaves getpid an undefined symbol and rejects the
    // link (see wasm-sysroot/src/wasm_libc_stubs.c for the rationale).
    let wasm_libc_stubs = manifest_dir.join("wasm-sysroot/src/wasm_libc_stubs.c");
    assert!(
        wasm_libc_stubs.exists(),
        "expected wasm libc stubs at {}",
        wasm_libc_stubs.display()
    );
    println!("cargo:rerun-if-changed={}", wasm_libc_stubs.display());
    sources.push(wasm_libc_stubs);

    let mut build = cc::Build::new();
    build
        .target("wasm32-unknown-unknown")
        // No host CRT in wasm32; Nim's emitted code only needs
        // <limits.h>, <stddef.h>, <stdbool.h>, <stdint.h>, <stdlib.h>,
        // and <string.h>. The first four come from clang's resource dir;
        // the rest come from our trimmed sysroot.
        .include(&wasm_sysroot_include)
        .include(&nim_lib);
    for include_dir in &private_build.include_dirs {
        build.include(include_dir);
    }
    for flag in &private_build.wasm_cflags {
        build.flag_if_supported(flag);
    }
    build.files(&sources);
    begin_part(COMPILING);
    build.compile(&private_build.link_name);

    println!(
        "cargo:warning=db-backend: linked Nim MCR emulator ({} TUs) into wasm32 static archive",
        sources.len()
    );
}

// =====================================================================
// Shared helpers.
// =====================================================================

fn load_private_emulator_build(emulator_dir: &Path) -> PrivateEmulatorBuild {
    let mut env_map = HashMap::new();
    let env_script = emulator_dir.join("export_build_env.sh");
    println!("cargo:rerun-if-changed={}", env_script.display());

    if env_script.exists() {
        // `resolve_recorder_root` canonicalizes the sibling checkout. On
        // Windows that gives us a `\\?\\D:\\...` path, which Git Bash treats
        // as a literal shell path and cannot open. Use the same conversion as
        // the C-regeneration path below at every Rust -> bash boundary.
        #[cfg(target_os = "windows")]
        let env_script_arg = to_bash_posix_path(&env_script);
        #[cfg(not(target_os = "windows"))]
        let env_script_arg = env_script.to_string_lossy().into_owned();
        let output = bash_command()
            .arg(&env_script_arg)
            .arg("print-env")
            .output()
            .unwrap_or_else(|e| panic!("failed to run {} print-env: {e}", env_script.display()));
        require_success(
            output.status,
            "reading its build settings",
            &format!(
                "{} print-env failed: {}",
                env_script.display(),
                String::from_utf8_lossy(&output.stderr)
            ),
        );
        let stdout = String::from_utf8_lossy(&output.stdout);
        for line in stdout.lines() {
            if let Some((key, value)) = line.split_once('=') {
                env_map.insert(key.to_owned(), value.to_owned());
            }
        }
    }

    let path = |key: &str, default: PathBuf| {
        env_map
            .get(key)
            .filter(|v| !v.is_empty())
            .map(|v| private_env_path(v))
            .unwrap_or(default)
    };
    let path_list = |key: &str, default: Vec<PathBuf>| {
        env_map
            .get(key)
            .filter(|v| !v.is_empty())
            .map(|v| private_env_path_list(v))
            .unwrap_or(default)
    };
    let flags = |key: &str, default: &[&str]| {
        env_map
            .get(key)
            .filter(|v| !v.is_empty())
            .map(|v| v.split_whitespace().map(str::to_owned).collect())
            .unwrap_or_else(|| default.iter().map(|s| (*s).to_owned()).collect())
    };
    let string = |key: &str, default: &str| {
        env_map
            .get(key)
            .filter(|v| !v.is_empty())
            .cloned()
            .unwrap_or_else(|| default.to_owned())
    };

    let link_name = string("CT_MCR_EMULATOR_LINK_NAME", "mcr_emulator");
    validate_link_name(&link_name);

    let recorder_root = emulator_dir.parent().expect("ct_emulator has parent");
    PrivateEmulatorBuild {
        emulator_dir: path("CT_MCR_EMULATOR_ROOT", emulator_dir.to_path_buf()),
        native_c_dir: path(
            "CT_MCR_EMULATOR_NATIVE_C_DIR",
            emulator_dir.join("build/native_c_files"),
        ),
        wasm_c_dir: path("CT_MCR_EMULATOR_WASM_C_DIR", emulator_dir.join("build/wasm_c_files")),
        native_build_script: path(
            "CT_MCR_EMULATOR_NATIVE_BUILD_SCRIPT",
            emulator_dir.join("build_native_api.sh"),
        ),
        wasm_build_script: path(
            "CT_MCR_EMULATOR_WASM_BUILD_SCRIPT",
            emulator_dir.join("build_wasm_api.sh"),
        ),
        include_dirs: path_list(
            "CT_MCR_EMULATOR_INCLUDE_DIRS",
            vec![emulator_dir.join("src/ct_emulator")],
        ),
        // The authoritative extra-source list is provided by
        // `export_build_env.sh` (`CT_MCR_EMULATOR_EXTRA_SOURCES`), which lists
        // the hand-written `{.compile.}` shims (xxh64.c, fma_shim.c, and
        // x87_shim.c on x86). This fallback is only used when that script is
        // absent (public repo without the private recorder), where the emulator
        // is not built anyway.
        extra_sources: path_list(
            "CT_MCR_EMULATOR_EXTRA_SOURCES",
            vec![recorder_root.join("ct_interpose/src/ct_interpose/xxh64.c")],
        ),
        link_name,
        exports_file: path(
            "CT_MCR_EMULATOR_EXPORTS_FILE",
            emulator_dir.join("mcr_emulator.exports"),
        ),
        windows_cflags: flags(
            "CT_MCR_EMULATOR_WINDOWS_CFLAGS",
            &["-w", "-fno-strict-aliasing", "-fno-math-errno", "-O2"],
        ),
        native_cflags: flags(
            "CT_MCR_EMULATOR_NATIVE_CFLAGS",
            &["-w", "-fno-strict-aliasing", "-fno-math-errno", "-fPIC"],
        ),
        wasm_cflags: flags(
            "CT_MCR_EMULATOR_WASM_CFLAGS",
            &[
                "--target=wasm32-unknown-unknown",
                "-w",
                "-fno-strict-aliasing",
                "-fno-math-errno",
                "-fno-exceptions",
                "-Wno-implicit-function-declaration",
            ],
        ),
    }
}

/// Regenerate the recorder's C output by invoking the named helper
/// script. On POSIX we wrap the call in `repro exec` so the Nim
/// toolchain from the recorder's flake lands on PATH. On Windows we
/// run `bash` directly: direnv isn't part of the Windows dev-deps
/// toolchain, and env.ps1 already puts nim/gcc on PATH for the parent
/// `cargo build` process — which `bash` then inherits.
fn regenerate_c(emulator_dir: &Path, script_path: &Path, output_dir: &Path) {
    println!("cargo:rerun-if-env-changed=CODETRACER_DB_BACKEND_SKIP_DIRENV");
    begin_part(GENERATING);
    let script_name = script_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("private emulator build script");
    eprintln!(
        "db-backend build.rs: generated C stale or missing at {}; invoking {}",
        output_dir.display(),
        script_path.display(),
    );

    // Wipe the cache directory before invoking Nim.  Nim's nimcache
    // does its own incremental-build hashing, but historically a stale
    // cache from a prior FFI surface (pre-M17 / pre-M18 / pre-M22)
    // has left orphan .c/.o files behind even when the current Nim
    // source no longer imports those shims.  Worse: when the build
    // graph EXPANDS (new FFI module added), the cached
    // `@memulator_wasm_api.nim.c` from the old graph stays valid
    // from Nim's perspective and the new FFI .c files are NOT
    // produced — leaving `libmcr_emulator.so` short of every newly
    // added `mcr*` export.  On self-hosted CI runners that keep
    // `ct_emulator/build/native_c_files/` between runs, this
    // surfaces as rust-lld undefined-symbol errors for the entire
    // new FFI surface.  Always start from a clean slate when we
    // detect staleness — Nim's recompile time is dominated by the
    // host C compiler (cc::Build), not Nim itself, and the
    // staleness gate above only fires when the source actually
    // changed.
    if output_dir.exists() {
        let _ = std::fs::remove_dir_all(output_dir);
    }
    let _ = std::fs::create_dir_all(output_dir);

    let recorder_root = emulator_dir.parent().expect("emulator_dir has a parent").to_path_buf();

    // Windows: skip direnv (not available); call bash directly with
    // nim/gcc inherited from the parent process PATH. We pass POSIX-
    // style script paths because Git Bash mishandles Windows UNC
    // (\\?\D:\...) paths that `canonicalize()` returns on Windows.
    //
    // We use a compile-time `cfg!` branch rather than a runtime check
    // because `to_bash_posix_path` is only compiled on Windows; a
    // runtime `if cfg!(target_os = "windows")` would still type-check
    // the Windows arm on Linux and fail to resolve the function.
    #[cfg(target_os = "windows")]
    let status = {
        let posix_arg = to_bash_posix_path(script_path);
        bash_command().arg(&posix_arg).status()
    };
    // On POSIX we normally wrap the script in ``repro exec`` so the
    // recorder's Nim/Nimble env loads onto PATH.  Nix builds run in
    // a sandbox where direnv isn't available (and ``use flake`` in
    // the recorder's .envrc would not work even if it were);
    // ``CODETRACER_DB_BACKEND_SKIP_DIRENV=1`` switches to a direct
    // ``bash`` invocation that inherits the caller's PATH, on the
    // assumption that the caller has already arranged for nim and
    // nimble to be on it (e.g. via ``nativeBuildInputs``).
    #[cfg(not(target_os = "windows"))]
    let status = if std::env::var_os("CODETRACER_DB_BACKEND_SKIP_DIRENV").is_some() {
        let _ = recorder_root; // silence the unused-variable lint on this branch
        bash_command().arg(script_path).status()
    } else {
        Command::new("repro")
            .arg("exec")
            .arg(&recorder_root)
            .arg("--")
            .arg("bash")
            .arg(script_path)
            .status()
    };

    match status {
        Ok(s) if s.success() => {}
        Ok(s) => {
            begin_part(&format!("{GENERATING} ({})", exit_code(s)));
            if cfg!(target_os = "windows") {
                panic!(
                    "{script_name} exited with status {s}; \
                     run it manually via `bash {}\\{script_name}` after sourcing env.ps1",
                    emulator_dir.display(),
                );
            } else {
                panic!(
                    "{script_name} exited with status {s}; \
                     run it manually via `repro exec {} -- bash ct_emulator/{script_name}`",
                    recorder_root.display(),
                );
            }
        }
        Err(e) => {
            if cfg!(target_os = "windows") {
                panic!(
                    "failed to spawn `bash` for {script_name}: {e}. \
                     Ensure Git for Windows bash is on PATH and env.ps1 has been sourced."
                );
            } else {
                panic!(
                    "failed to spawn `repro exec` for {script_name}: {e}. \
                     Ensure repro is on PATH and the recorder environment is available."
                );
            }
        }
    }
}

/// Windows: convert a possibly-canonicalized (`\\?\D:\foo\bar`) Windows
/// path to a POSIX-style path Git Bash can use (`/d/foo/bar`).
/// `Path::canonicalize` on Windows returns the `\\?\` UNC form, which
/// Git Bash interprets literally — the leading `\\?` becomes part of
/// the filename. Stripping that prefix and rewriting `D:` → `/d/` plus
/// flipping backslashes yields a path the Git Bash shell will resolve
/// correctly. We do this only at the boundary where we hand a path to
/// `bash`; internal Rust filesystem calls handle UNC fine.
#[cfg(target_os = "windows")]
fn to_bash_posix_path(p: &Path) -> String {
    let s = p.to_string_lossy().replace('\\', "/");
    let trimmed = s.strip_prefix("//?/").or_else(|| s.strip_prefix("//./")).unwrap_or(&s);
    // Drive-letter form (C:/foo) → /c/foo
    if trimmed.len() >= 2 && trimmed.as_bytes()[1] == b':' {
        let drive = trimmed.as_bytes()[0].to_ascii_lowercase() as char;
        let rest = &trimmed[2..];
        return format!("/{drive}{rest}");
    }
    trimmed.to_string()
}

/// Decode a path printed by `export_build_env.sh` back into the host's path
/// syntax. Git Bash prints `M:\foo` as `/m/foo`; passing that spelling to a
/// native Windows process resolves it relative to the current drive instead
/// of naming `M:`. Keep this conversion paired with `to_bash_posix_path`.
#[cfg(target_os = "windows")]
fn private_env_path(value: &str) -> PathBuf {
    let bytes = value.as_bytes();
    if bytes.len() >= 3 && bytes[0] == b'/' && bytes[1].is_ascii_alphabetic() && bytes[2] == b'/' {
        let drive = (bytes[1] as char).to_ascii_uppercase();
        return PathBuf::from(format!("{drive}:\\{}", value[3..].replace('/', "\\")));
    }
    PathBuf::from(value)
}

#[cfg(not(target_os = "windows"))]
fn private_env_path(value: &str) -> PathBuf {
    PathBuf::from(value)
}

#[cfg(target_os = "windows")]
fn private_env_path_list(value: &str) -> Vec<PathBuf> {
    // The producer is Bash, so its list separator is `:` even though the
    // consumer is a native Windows build script whose `env::split_paths`
    // expects `;`.
    value
        .split(':')
        .filter(|item| !item.is_empty())
        .map(private_env_path)
        .collect()
}

#[cfg(not(target_os = "windows"))]
fn private_env_path_list(value: &str) -> Vec<PathBuf> {
    env::split_paths(value).collect()
}

/// Read the Nim stdlib include path written by build_*_api.sh, with a
/// best-effort fallback to `nim dump` if the marker file is missing.
/// Returns `true` when `dir` is a usable Nim stdlib include directory,
/// i.e. it actually contains `nimbase.h` (the header every generated C
/// file `#include`s). A path that fails this check is unusable even if
/// it is non-empty — the emulator's `build_wasm_api.sh` has historically
/// written a stale/wrong `.nim_lib_path` (e.g. `<nim>/nim/lib` instead of
/// `<nim>/lib`), and silently trusting it makes the wasm build fail deep
/// inside cc-rs with `'nimbase.h' file not found`.
fn nim_lib_dir_is_valid(dir: &Path) -> bool {
    !dir.as_os_str().is_empty() && dir.join("nimbase.h").is_file()
}

/// Derive the Nim stdlib include directory from the `nim` executable.
/// `nim` lives at `<nim-root>/bin/nim[.exe]`, and `nimbase.h` sits in
/// `<nim-root>/lib`. This is the canonical layout of every Nim
/// distribution and does not depend on `nim dump` emitting a `lib:` line
/// (newer Nim releases do not).
fn nim_lib_from_executable() -> Option<PathBuf> {
    let nim_exe = which_nim()?;
    let bin_dir = nim_exe.parent()?;
    let nim_root = bin_dir.parent()?;
    let lib = nim_root.join("lib");
    if nim_lib_dir_is_valid(&lib) { Some(lib) } else { None }
}

/// Locate the `nim` executable on PATH (cross-platform: tries `nim` and,
/// on Windows, `nim.exe`).
fn which_nim() -> Option<PathBuf> {
    let path_var = env::var_os("PATH")?;
    let names: &[&str] = if cfg!(windows) { &["nim.exe", "nim"] } else { &["nim"] };
    for dir in env::split_paths(&path_var) {
        for name in names {
            let candidate = dir.join(name);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

/// The four FFI shims, kept as an explicit list only so that
/// `rerun-if-changed` still names something real in a checkout that has no
/// private recorder tree to walk.
///
/// They are NOT the generation's input set, and — despite what the name
/// suggests — only the first of them is an entry point: both
/// `build_native_api.sh` and `build_wasm_api.sh` pass Nim exactly one
/// module, `src/ct_emulator/emulator_wasm_api.nim`, and the other three are
/// reached from it by `import` like any other module.  Nim then pulls in
/// that module's whole transitive closure, and the generated C carries
/// `_Static_assert`s derived from modules nowhere near this list.  See
/// `nim_input_roots` below for why that distinction had to be made
/// load-bearing.
fn nim_input_files(emulator_dir: &Path) -> Vec<PathBuf> {
    let src = emulator_dir.join("src/ct_emulator");
    vec![
        src.join("emulator_wasm_api.nim"),
        src.join("origin_undo_ffi.nim"),
        src.join("omniscient_db_ffi.nim"),
        src.join("data_watch_ffi.nim"),
    ]
}

/// Source TREES that drive C-code regeneration.
///
/// Self-hosted CI runners keep `target/release/build/` and
/// `ct_emulator/build/native_c_files/` across runs, so a "regenerate if
/// the cached C file is missing" check is not enough: the cached C from
/// a previous (pre-M17/M18) build silently shadows fresh Nim source and
/// `libmcr_emulator.so` ends up missing every `mcrUndoMap*` /
/// `mcrLastMileReverseStep*` / `mcrDataWatch*` symbol the version
/// script tries to export.  So the cache is compared by mtime against
/// its inputs.
///
/// **THIS USED TO BE THE FOUR FILES OF `nim_input_files`, AND THAT WAS
/// WRONG** — measured 2026-09-29, on a `just build-once` that had got
/// past every other blocker:
///
/// ```text
/// @pct_events@ssignal_events.nim.c:6:22: error: static assertion failed
///   due to requirement '4 == 3': CT_PS_SIG_PAY_VERSION != SignalDeliveryVersion
/// @pct_events@ssignal_events.nim.c:10:22: error: static assertion failed
///   due to requirement '245 == 216': CT_PS_SIG_PAY_FIXED != SignalDeliveryFixedSizeV3
/// ```
///
/// The generated C was produced on 2026-09-24 from a v3 signal-payload
/// layout; `ct_events/src/ct_events/{signal_events.nim,
/// ct_signal_payload_layout.h}` moved to v4 on 2026-09-28.  The newest
/// file in the hand-maintained list was from 2026-08-26 — OLDER than the
/// cache — so the staleness gate answered "fresh" and handed a v3 C file
/// to a v4 header.  `signal_events.nim` is reached transitively (it is
/// not an FFI shim and never would have been added to that list), and its
/// own `_Static_assert` is what caught the skew: without that assertion
/// the mismatch would have linked.
///
/// A hand-maintained file list cannot express "and everything those
/// import", and the note that used to live here — *"adding a new FFI shim
/// means adding it here too"* — is a rule that has now been broken twice
/// in the direction it warned about.  Walking source TREES
/// over-approximates instead, and an unnecessary regeneration costs one
/// Nim compile whose time is dominated by the C compiler anyway (the
/// argument the clean-slate comment in `regenerate_c` already makes).
///
/// **The tree list below is not hand-picked either: it mirrors the
/// `--path:` block of `build_native_api.sh` / `build_wasm_api.sh`**, which
/// is the set of roots Nim is told to search and therefore the only set
/// the transitive closure can be drawn from.  Keeping the two in
/// correspondence is a check anyone can run — `grep 'path:'
/// ct_emulator/build_native_api.sh` — whereas "the trees I happened to
/// need" is the same unfalsifiable rule that failed above.  Watching a
/// strict subset is NOT merely conservative: it reproduces exactly the
/// stale-cache defect this function exists to prevent, one directory
/// over.  Both scripts declare the same eight in-repo roots; the
/// generated C measured at `4bf4eea1e` draws on five of them
/// (`ct_emulator`, `ct_events`, `ct_instrument`, `ct_interpose`,
/// `ct_time_model` — read off Nim's own `emulator_wasm_api.deps`), and
/// the remaining three are on `--path:` so a future import can reach them
/// without touching this file.
///
/// The ninth `--path:` root is the out-of-repo
/// `../codetracer-trace-format-nim/src` sibling, and it is watched too.
/// It is a mutable sibling checkout like any other, not a pinned store
/// path: `emulator_wasm_api.deps` resolves
/// `codetracer_trace_writer/memwrites_builder.nim` and
/// `codetracer_ctfs/cow_btree.nim` out of that working tree, so a change
/// there reaches the generated C by exactly the route `signal_events.nim`
/// took.  Leaving it out would reproduce the stale-cache defect one
/// repository over — the same mistake as watching a strict subset of the
/// in-repo roots, and the reason this list is derived from `--path:`
/// rather than from the trees that happened to be needed.
fn nim_input_roots(emulator_dir: &Path) -> Vec<PathBuf> {
    let recorder_root = match emulator_dir.parent() {
        Some(p) => p.to_path_buf(),
        None => return Vec::new(),
    };
    let mut roots = vec![emulator_dir.join("src")];
    for sibling in [
        "ct_time_model",
        "ct_events",
        "ct_instrument",
        "ct_recorder",
        "ct_replayer",
        "ct_loader",
        "ct_interpose",
    ] {
        roots.push(recorder_root.join(sibling).join("src"));
    }
    // `$PROJECT_ROOT/../codetracer-trace-format-nim/src` in both scripts.
    if let Some(workspace_root) = recorder_root.parent() {
        roots.push(workspace_root.join("codetracer-trace-format-nim").join("src"));
    }
    roots
}

/// The newest mtime anywhere under `root`, or `None` when it cannot be
/// walked.  `None` is deliberately NOT treated as "unchanged" by the
/// caller — an unreadable input tree is a reason to regenerate, not a
/// reason to trust the cache.
fn newest_mtime_under(root: &Path) -> Option<std::time::SystemTime> {
    let mut newest: Option<std::time::SystemTime> = None;
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let entries = std::fs::read_dir(&dir).ok()?;
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(meta) = entry.metadata() else { continue };
            if meta.is_dir() {
                stack.push(path);
                continue;
            }
            if let Ok(mtime) = meta.modified()
                && newest.map(|n| mtime > n).unwrap_or(true)
            {
                newest = Some(mtime);
            }
        }
    }
    newest
}

fn track_nim_inputs(emulator_dir: &Path) {
    // Cargo walks a directory given to `rerun-if-changed`, so naming the
    // trees here keeps build.rs's own rerun trigger and the staleness gate
    // below reading the same input set.  The four FFI shims stay listed as
    // well: they are cheap, and they keep the trigger working if a tree is
    // absent (public repo without the private recorder).
    for f in nim_input_files(emulator_dir) {
        println!("cargo:rerun-if-changed={}", f.display());
    }
    for root in nim_input_roots(emulator_dir) {
        // Only ABSENT-safe because cargo treats a named path that does not
        // exist as changed on every run — naming a missing tree would make
        // build.rs rerun unconditionally in a checkout without the private
        // recorder, which is exactly where none of this work happens.
        if root.exists() {
            println!("cargo:rerun-if-changed={}", root.display());
        }
    }
    println!(
        "cargo:rerun-if-changed={}",
        emulator_dir.join("build_native_api.sh").display()
    );
}

/// Watch the generated C directory, unless this run generated it.
///
/// Cargo marks a build script stale when a path it named is newer than the
/// script's last start, so naming a directory the script itself has just
/// written makes the NEXT cargo invocation rerun it, relink the emulator and
/// recompile the crate, although nothing changed. In a fresh checkout every
/// first build generates the C, so the second `cargo test` of a CI job paid
/// that rebuild in full: 447 s of 453 locally, about 8 minutes on Windows
/// (run 45736854050). After a generating run the C is an output of inputs
/// `track_nim_inputs` already names (the Nim sources and the generator
/// script), and those are what decide when it is stale; a run that found it
/// up to date watches it as before, so an edit to the C by hand still
/// reruns the script.
fn track_generated_c(c_dir: &Path, regenerated: bool) {
    if !regenerated {
        println!("cargo:rerun-if-changed={}", c_dir.display());
    }
}

/// Returns true iff the cached C is missing or older than any tracked
/// Nim input.
fn needs_regeneration(emulator_dir: &Path, output_dir: &Path) -> bool {
    let cached = output_dir.join("@memulator_wasm_api.nim.c");
    let Ok(cached_meta) = std::fs::metadata(&cached) else {
        return true;
    };
    let Ok(cached_mtime) = cached_meta.modified() else {
        return true;
    };
    let ffi_shim_is_newer = nim_input_files(emulator_dir).iter().any(|src| {
        std::fs::metadata(src)
            .and_then(|m| m.modified())
            .map(|src_mtime| src_mtime > cached_mtime)
            .unwrap_or(false)
    });
    if ffi_shim_is_newer {
        return true;
    }
    nim_input_roots(emulator_dir).iter().any(|root| {
        // An existing tree we cannot read is stale by assumption; an
        // absent one (public repo without the private recorder) is not,
        // because there is nothing there to have changed.
        if !root.exists() {
            return false;
        }
        newest_mtime_under(root)
            .map(|newest| newest > cached_mtime)
            .unwrap_or(true)
    })
}

fn read_nim_lib_path(c_dir: &Path) -> PathBuf {
    // 1. Trust the `.nim_lib_path` marker only when it points at a
    //    directory that actually holds `nimbase.h`.
    let marker = c_dir.join(".nim_lib_path");
    if let Ok(s) = std::fs::read_to_string(&marker) {
        let trimmed = s.trim();
        if !trimmed.is_empty() {
            let candidate = PathBuf::from(trimmed);
            if nim_lib_dir_is_valid(&candidate) {
                return candidate;
            }
            println!(
                "cargo:warning=db-backend build.rs: ignoring stale .nim_lib_path \
                 (it has no nimbase.h); re-deriving from the nim executable"
            );
        }
    }

    // 2. Ask `nim` itself. `nim dump` prints its search paths on stdout
    //    (and a few hints on stderr). Older releases emit an explicit
    //    `lib: <dir>` line; newer ones only list the per-package search
    //    dirs (`<root>/lib/pure`, `<root>/lib/core`, ...). We accept
    //    either: a direct `lib:` value, or any listed path whose
    //    ancestors include a `<root>/lib` directory holding `nimbase.h`.
    if let Ok(output) = Command::new("nim").arg("dump").output() {
        let mut combined = String::new();
        combined.push_str(&String::from_utf8_lossy(&output.stdout));
        combined.push('\n');
        combined.push_str(&String::from_utf8_lossy(&output.stderr));
        for line in combined.lines() {
            let line = line.trim();
            if let Some(rest) = line.strip_prefix("lib: ") {
                let candidate = PathBuf::from(rest.trim());
                if nim_lib_dir_is_valid(&candidate) {
                    return candidate;
                }
            }
            // Walk up each listed path looking for a `<root>/lib`
            // directory that actually contains `nimbase.h`.
            let mut probe = Path::new(line);
            while let Some(parent) = probe.parent() {
                if parent.file_name().map(|n| n == "lib").unwrap_or(false) && nim_lib_dir_is_valid(parent) {
                    return parent.to_path_buf();
                }
                probe = parent;
            }
        }
    }
    // 3. Derive `<nim-root>/lib` from the `nim` executable location —
    //    the canonical layout, independent of `nim dump` output format.
    if let Some(lib) = nim_lib_from_executable() {
        return lib;
    }
    panic!(
        "could not determine Nim stdlib include path: no valid \
         .nim_lib_path marker, `nim dump` did not reveal a lib dir with \
         nimbase.h, and could not locate `nim` on PATH"
    );
}
