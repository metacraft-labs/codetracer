// println!/eprintln! bypass the logger: use the log macros. Output meant for
// the user carries an allow that says so (clippy.toml).
#![deny(clippy::print_stdout, clippy::print_stderr)]
#![allow(clippy::uninlined_format_args)]
#![allow(clippy::expect_used)]
#![allow(dead_code)]
// use std::ffi::{c_char, CStr, CString};
// use std::slice;

// use codetracer_trace_types::EventLogKind;

#[cfg(feature = "browser-transport")]
use wasm_bindgen::prelude::wasm_bindgen;

#[cfg(feature = "browser-transport")]
use wasm_bindgen::JsValue;

#[cfg(feature = "browser-transport")]
use crate::dap::setup_onmessage_callback;

pub mod async_continuation;

// `c_compat` exports `#[no_mangle]` C symbols (`malloc`, `free`, `errno`, …)
// so the wasm-targeted tree-sitter/Nim C objects can link. Those definitions
// must NOT exist on a native target: they override the platform allocator
// with a wasm-shaped one, and the very first C allocation segfaults. Gating
// only on the feature made `cargo test --features browser-transport` on the
// host crash before it reached a single test, which is why the browser DAP
// path had no host-runnable unit tests at all. Gate on the target too.
#[cfg(all(target_arch = "wasm32", feature = "browser-transport"))]
pub mod c_compat;

// Compiled on every target, not only the browser one. The store itself is a
// `HashMap<String, Vec<u8>>` behind a `Mutex` and depends on nothing
// target-specific — only the `wasm_bindgen` exports that let JavaScript write
// into it are `browser-transport`-gated, and they stay that way.
//
// It is unconditional because `expr_loader` now reads source text through it
// (see `expr_loader::vfs_source_text`), and a browser-only module would have
// made that read testable only by building 18 MB of wasm and standing up a
// worker. The comment two blocks up records what that costs: the browser DAP
// path "had no host-runnable unit tests at all". A native build populates
// this store from nowhere, so nothing about native behaviour changes.
pub mod vfs;

// The one clock in this crate. `std::time::{SystemTime, Instant}::now()`
// trap on `wasm32-unknown-unknown`, so nothing outside this module may call
// them; see the module header and `tests/wall_clock_sweep_test.rs`.
pub mod wall_clock;

// User-entered watch expressions, evaluated against a recorded step.
// Deliberately free of tree-sitter: the browser engine is built
// `--no-default-features`, where `tracepoint_interpreter` is a stub that
// answers `vec![]`, so an evaluator built on it would work on the desktop
// and silently answer nothing in a browser. See the module header.
pub mod watch_expression;

pub mod bench_matrix_report;
pub mod calltrace;
// What a client set on a task thread, sent again when a reload replaces the
// thread's session (`dap_server::task_thread`).
pub mod client_settings;
// M25 — Correlation markers (tracepoint-based; no protocol shims).
// Spec: `codetracer-specs/GUI/Debugging-Features/Correlation-Markers.md`.
// The scanner + per-language prefix table + TOML loader live here;
// the pairing index over the general tracepoint cache lives in
// `correlation_index`.
pub mod correlation_index;
pub mod correlation_markers;
// M29 — Cross-process origin chain extender (spec §14.3). Owns the
// receive→send composer the dispatcher applies after the per-backend
// single-trace algorithm. Lives next to `correlation_index` because
// it consumes the M25 pair index.
pub mod cross_process_origin;

#[cfg(feature = "io-transport")]
pub mod core;

pub mod ctfs_trace_reader;
pub mod dap;
pub mod dap_error;
// CodeTracer fields on DAP bodies; kept out of the generated `dap_types`.
pub mod dap_ext;
pub mod dap_handler;
pub mod dap_server;
pub mod dap_types;
pub mod db;
// RV-4 — the materialized-trace DeepReview collector, the second of the two
// collectors `DeepReview-GUI.md` §1.1 names.  See `deepreview/mod.rs`.
pub mod deepreview;
pub mod diff;
pub mod distinct_vec;
pub mod step_table;
// M-DWARF-1: DWARF parsing infrastructure. Compiles on both native and
// wasm32 targets — addr2line/gimli/object are no_std-friendly and contain
// no C dependencies. M-DWARF-2/3/4 will wire this into the recorder,
// emulator session, and stack unwinder respectively.
pub mod dwarf_index;
// The Nim MCR emulator is linked into both the native build (as a shared
// library — see F5c-1) and the wasm32 build (as a plain static archive —
// see F5c-2). The FFI surface and the `EmulatorReplaySession` wrapper
// are identical across targets; build.rs hands the linker a target-
// appropriate artifact in either case.
pub mod emulator_ffi;
// M17 — MCR hybrid origin tier (undo-map last-mile + breakpoint
// fallback). Sits next to the emulator-session module so it can share
// the Nim runtime bring-up state and the per-trace FFI surface.
pub mod emulator_origin;
pub mod emulator_session;
// M22 — WASM emulator data-watch primitive (browser-replay parity).
// Wraps the Nim-side `mcrDataWatch*` FFI surface in a typed Rust
// surface the §6.6 hybrid origin path consumes for pre-window queries
// when no omniscient log is shipped with the trace.
pub mod data_watch;
// Stubs for the few libc symbols that the wasm-targeted Nim runtime
// references but that `c_compat.rs` does not already cover (currently
// just `exit`). Linked only into the wasm32 binary.
#[cfg(all(target_arch = "wasm32", feature = "browser-transport"))]
pub mod emulator_wasm_libc_shims;
pub mod event_db;
pub mod expr_loader;
pub mod flow_preloader;
pub mod flow_supersession;
pub mod in_memory_trace_reader;
pub mod lang;
pub mod macro_sourcemap;
pub mod move_cancel;
// Mixed-Trace implicit-language-switch: the span-driven active-altitude
// resolver (spec `Planned-Features/Mixed-Trace-Implicit-Switch.md`, P1/P3).
pub mod mixed_altitude;
// RV-4 — the one place that answers "open this materialized recording
// directory", shared by the DeepReview collector and (for its test-oracle
// refusal) `dap_server`.
pub mod materialized_source;
pub mod nim_mangling;
// M18 — Omniscient DB trait + FFI-backed default impl. The Nim shim
// at `codetracer-native-recorder/ct_emulator/src/ct_emulator/omniscient_db_ffi.nim`
// owns the storage; this module exposes it through a Rust trait that
// origin queries (M20) and `db.rs::load_history` can consume.
pub mod omniscient_db;
// P0.7 — Lazy omniscient-prep trigger. The first omniscient query
// against a sharded recording whose `omniscient_state == lazy_deferred`
// HTTP-POSTs the Monolith's enqueue endpoint to schedule the per-slice
// + coordinator jobs. The trait surface lives here so the db-backend
// can stay HTTP-client-agnostic; production wires a concrete impl
// via the cluster bootstrap.
pub mod lazy_omniscient_prep_trigger;
// M20 — MCR omniscient origin tier (consumes the M19 metadata
// extension). Sits next to the M17 hybrid module
// ([`emulator_origin`]) and the M18 omniscient surface
// ([`omniscient_db`]); the dispatcher in [`dap_handler`] prefers this
// tier whenever both the omniscient log + originmeta.tc are present.
pub mod omniscient_origin;
// M19 — Origin-metadata streams (opt-in, all TraceKinds). Adds the
// `originmeta.tc` / `source_exprs.tc` / `varwrites.tc` CTFS namespaces,
// the materialized + native indexers that produce them, the reader-side
// decoder, and the per-trace mode toggle (`origin-config.toml`).
pub mod origin_metadata_indexer;
// M21 — Per-trace eager-mode classification (spec §6.8.6 + §3.2.3).
// Reads the trace's `meta_dat/origin-config.toml` + the runtime
// omniscient-DB / metadata-decoder presence to decide whether the
// dispatcher flips `ct/load-history` / `ct/load-flow` / watch /
// editor-hover defaults to eager origin summaries.
pub mod eager_origin_mode;
// Value Origin Tracking — M2 surface: trait + continuation-token codec +
// DAP error codes 6101–6106. The per-backend implementations live next
// to their `ReplaySession` impls (`db.rs`, `emulator_session.rs`,
// `recreator_session.rs`).
pub mod origin_query;
pub mod paths;
pub mod program_search_tool;
// Column-Aware-Tracing-And-Deminification §P3 — per-trace Source Map
// V3 cache.  Owns the `SourcemapIndex` per recorded `PathId` and
// translates step-time (file, line, column) coordinates back to the
// original source.  Lives next to `macro_sourcemap` because both are
// "per-trace position-translation indexes" that hang off the
// `Handler` and are populated at trace-open time.
pub mod query;
pub mod sourcemap_cache;
// Column-Aware-Tracing-And-Deminification §P6.2 — reader for the
// CTFS `srcviews.dat` / `srcviews.off` extension that carries
// recorder-baked formatted views of minified sources.  Sits next to
// `sourcemap_cache` because `Handler::load_source_views` feeds parsed
// records straight into that cache.
pub mod source_views;
// RS-M2 — request/interval spans: `ct/load-request-spans` plus the read-only
// shim that keeps pre-cutover `session_manifest.jsonl` /
// `codetracer_spans.jsonl` sessions opening.  Sits above
// `ctfs_trace_reader::span_stream` (which decodes `spans.dat`) and below the
// DAP surface in `dap_handler`.  Spec:
// `codetracer-specs/Trace-Files/CTFS-Request-Span-Streams.md`.
pub mod request_spans;
// RS-M11 — the same request spans, read over HTTP byte ranges from a container
// that is still growing somewhere else.  Produces the SAME `RequestSpanDelta`
// wire payload as `request_spans`, which is the milestone's central claim: a
// remote live panel needs no new protocol, only a poll loop.  Spec:
// `codetracer-specs/Trace-Files/CTFS-Request-Span-Streams.md`
// §"Streaming and Remote Access".
pub mod remote_request_spans;
// Column-Aware-Tracing-And-Deminification §P4 — auto-format fallback
// for minified sources that ship without a sourcemap.  Self-contained
// module that wraps `prettier` / `black` as subprocesses; the
// `sourcemap_cache` integration calls into it lazily on
// per-path translation requests when no sourcemap is loaded.
pub mod autoformat;
// The missing-prerequisite gate for this crate's own unit tests.
#[cfg(test)]
mod test_prerequisite;
// Column-Aware-Tracing-And-Deminification §P5 — user-provided variable
// rename list.  Loaded at trace open from `<recording-dir>/renames.toml`
// (or via `--rename-list <path>` on the CLI) and composed with the §P3
// sourcemap `names[]` data at value-stream render time.  Self-contained
// module so the parser stays independently testable.
pub mod rename_list;
// Column-Aware-Tracing-And-Deminification §P8 — opt-in catalog
// autoload.  Scans recorded sources at trace-open time, computes
// SHA-256, looks up matches in the curated `codetracer-mapping-catalog`,
// and (when `CT_CATALOG_AUTOLOAD=1`) installs the cataloged rename
// TOML.  Self-contained module so the scanner stays independently
// testable from the rest of the trace-open path.
pub mod catalog_autoload;
// M11 — RR-driver origin chain algorithm (spec §6.3).
// Sits between `recreator_session::RecreatorReplaySession` (which owns
// the worker transport) and `dap_handler::Handler::origin_chain` (which
// dispatches `ct/originChain` requests). Kept in its own module so the
// algorithm stays focused on the watchpoint-loop + stack-slot reuse
// guard + cross-thread guard + operand re-execution helper.
pub mod recreator_origin;
pub mod recreator_session;
pub mod replay;
// M24 — Multi-trace session loading. `session_manifest` owns the
// `session.toml` loader; `session_handler` wraps
// `HashMap<RecordingId, Handler>` and routes DAP requests to the
// owning trace's handler. See spec §14.1 and the M24 milestone.
pub mod session_handler;
pub mod session_manifest;
// Where a replay session may read a recording's source text from: the
// recording's own copies, and the recorded path on this host only when the
// session allows it (the `launch` argument `hostSourceReads`).
pub mod source_access;
// M-DWARF-4: DWARF CFI walker for multi-frame stack unwinding.
// Owns the parsed `.eh_frame` / `.debug_frame` sections and offers an
// `unwind` entry point that the `EmulatorReplaySession::load_callstack`
// integration calls into. Kept separate from `dwarf_index` so the line
// resolver stays focused on PC -> (file, line, function).
pub mod call_run_line_index;
pub mod stack_unwinder;
pub mod step_lines_loader;
pub mod task;
pub mod terminal_lines;
pub mod trace_processor;
pub mod trace_reader;
pub mod tracepoint_interpreter;
pub mod transport;
pub mod transport_endpoint;
pub mod value;
pub mod value_budget;

#[cfg(feature = "browser-transport")]
#[wasm_bindgen(start)]
pub fn _start() {
    console_error_panic_hook::set_once();

    wasm_logger::init(wasm_logger::Config::default());
}

/// Make the engine's handler for `command` panic on purpose, for a test of
/// the browser panic net (`dap.rs`, `browser_panic_net`): no real request is
/// guaranteed to panic, so a test needs a deliberate one. Call it after the
/// module is initialised and before `wasm_start`; nothing calls it in
/// production. The native server is armed by an environment variable
/// instead (`dap_server::TEST_PANIC_ON_COMMAND_ENV`).
#[cfg(feature = "browser-transport")]
#[wasm_bindgen]
pub fn wasm_test_panic_on_command(command: &str) -> Result<(), JsValue> {
    dap_server::arm_test_panic_on_command(command).map_err(|e| JsValue::from_str(&e))
}

/// Write a file into the in-memory VFS so that trace data is accessible to the
/// DAP server before any requests arrive.  Called from JavaScript after the WASM
/// module is initialised but before `wasm_start`.
///
/// `path` is a virtual path. For CTFS-only loading, this is typically the
/// path to a single `.ct` container (e.g. `"recording.ct"`) — there are no
/// loose sidecar files (`trace_metadata.json`, `trace.bin`, etc.) anymore.
/// `data` is the raw file content as a byte slice.
#[cfg(feature = "browser-transport")]
#[wasm_bindgen]
pub fn vfs_write_file(path: &str, data: &[u8]) -> Result<(), JsValue> {
    vfs::vfs_write(path, data.to_vec());
    Ok(())
}

/// Returns `true` when a file exists at `path` inside the in-memory VFS.
/// Useful for JavaScript to verify that trace data was loaded successfully.
#[cfg(feature = "browser-transport")]
#[wasm_bindgen]
pub fn vfs_file_exists(path: &str) -> bool {
    vfs::vfs_exists(path)
}

/// Attempt to load a trace from the in-memory VFS.
///
/// JavaScript should first push all trace files into the VFS via
/// [`vfs_write_file`], then call this function to verify that the data can
/// be parsed.  Returns `true` when the trace is successfully loaded as a
/// CTFS container, `false` otherwise.
///
/// `trace_folder` is the virtual path of the `.ct` container (or a prefix
/// containing one).  Legacy sidecar layouts (`trace_metadata.json` +
/// `trace.bin`/`trace.json`) are no longer supported — only CTFS.
#[cfg(feature = "browser-transport")]
#[wasm_bindgen]
pub fn load_trace_from_vfs(trace_folder: &str) -> bool {
    use log::{error, info};

    info!("load_trace_from_vfs: folder={trace_folder:?}");

    // The CTFS-only loader expects either the .ct container path itself or
    // a folder prefix containing one. setup_from_vfs handles both cases by
    // probing for the CTFS magic.
    let (sender, _receiver) = std::sync::mpsc::channel();
    match dap_server::setup_from_vfs(
        trace_folder,
        trace_folder,
        None, // raw_diff_index
        None, // restore_location
        sender,
        false, // for_launch — skip run_to_entry for validation
        "vfs-validation",
    ) {
        Ok(_handler) => {
            info!("load_trace_from_vfs: successfully loaded trace from VFS");
            true
        }
        Err(e) => {
            error!("load_trace_from_vfs: failed to load trace: {e}");
            false
        }
    }
}

#[cfg(feature = "browser-transport")]
#[wasm_bindgen]
pub fn wasm_start() -> Result<(), JsValue> {
    // Spawn the worker that runs the DAP server logic.

    use wasm_bindgen::{JsCast, JsValue};
    use web_sys::js_sys;
    web_sys::console::log_1(&"wasm worker started".into());

    setup_onmessage_callback().map_err(|e| JsValue::from_str(&format!("{e}")))?;

    let global = js_sys::global();

    let scope: web_sys::DedicatedWorkerGlobalScope = global
        .dyn_into()
        .map_err(|_| wasm_bindgen::JsValue::from_str("Not running inside a DedicatedWorkerGlobalScope"))?;

    scope.post_message(&JsValue::from_str("ready")).unwrap();

    Ok(())
}
