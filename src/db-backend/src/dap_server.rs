use serde_json::{Value, json};
// use std::collections::{HashMap, HashSet};
use std::error::Error;
use std::fmt;
#[cfg(all(feature = "io-transport", unix))]
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::thread;
use std::time::Duration;

use ct_home::tool_lookup::{configured_tool, find_tool};
use log::{debug, error, info, warn};

use crate::dap::{self, Capabilities, DapMessage, Event, ProtocolMessage, Response};
use crate::dap_types;

use crate::dap_handler::Handler;
use crate::db::Db;
use crate::flow_supersession::{FlowCancel, FlowSuperseded, FlowSupersession};
use crate::macro_sourcemap::UpdateExpansionArgs;
#[cfg(not(windows))]
use crate::paths::CODETRACER_PATHS;
use crate::recreator_session::{RecreatorArgs, ReplayWorkerStartError, refused_worker};
// M24 — multi-trace session loading. The dap_server holds onto a
// `SessionHandler` instead of (or rather: wrapping) a single
// `Handler` so requests can route per-thread to the owning trace.
use crate::session_handler::{SessionHandler, TraceSlot, compose_thread_id, decompose_thread_id};
use crate::session_manifest::SessionManifest;
use crate::source_access::{HostSourceReads, SourceAccess};
use crate::task;
use crate::task::{
    Action, CallSearchArg, CalltraceLoadArgs, CollapseCallsArgs, CtLoadFlowArguments, CtLoadLocalsArguments,
    FunctionLocation, GoToTicksArguments, LoadHistoryArg, LoadStepLinesArg, LocalStepJump, Location, ProgramEvent,
    RunTracepointsArg, SourceCallJumpTarget, SourceLocation, StepArg, TraceKind, TracepointId, UpdateTableArgs,
};
use crate::transport_endpoint::DapEndpoint;
#[cfg(not(windows))]
use crate::transport_endpoint::unix_socket_path_for_pid;
#[cfg(windows)]
use crate::transport_endpoint::windows_named_pipe_path_for_pid;

use crate::ctfs_trace_reader::{CTFSTraceReader, ctfs_container::CtfsReader};
use crate::trace_reader::TraceReader;

use crate::transport::DapTransport;

#[cfg(feature = "browser-transport")]
use crate::transport::{DapResult, WorkerTransport};

pub const DAP_SOCKET_NAME: &str = "ct_dap_socket";

// in the future: maybe refactor in a more thread-aware way?
//   or if not: delete

// #[cfg(feature = "io-transport")]
// pub fn make_io_transport() -> Result<(BufReader<std::io::StdinLock<'static>>, std::io::Stdout), Box<dyn Error>> {
//     use std::io::BufReader;

//     let stdin = std::io::stdin();
//     let stdout = std::io::stdout();
//     let reader = BufReader::new(stdin.lock());
//     Ok((reader, stdout))
// }

// #[cfg(feature = "io-transport")]
// pub fn make_socket_transport(
//     socket_path: &PathBuf,
// ) -> Result<(std::io::BufReader<UnixStream>, UnixStream), Box<dyn Error>> {
//     use std::io::BufReader;

//     let stream = UnixStream::connect(socket_path)?;
//     let reader = BufReader::new(stream.try_clone()?);
//     let writer = stream;
//     Ok((reader, writer))
// }

#[cfg(feature = "browser-transport")]
pub fn make_transport() -> DapResult<WorkerTransport> {
    WorkerTransport::new()
}

#[allow(clippy::unwrap_used)] // Mutex poisoning indicates unrecoverable state
#[cfg(unix)]
pub fn socket_path_for(pid: usize) -> PathBuf {
    unix_socket_path_for_pid(
        &CODETRACER_PATHS.lock().unwrap().tmp_path,
        DAP_SOCKET_NAME,
        pid,
        Some("sock"),
    )
}

#[cfg(windows)]
pub fn socket_path_for(pid: usize) -> PathBuf {
    PathBuf::from(windows_named_pipe_path_for_pid(DAP_SOCKET_NAME, pid))
}

#[cfg(not(any(unix, windows)))]
#[allow(clippy::unwrap_used)] // Mutex poisoning indicates unrecoverable state
pub fn socket_path_for(pid: usize) -> PathBuf {
    unix_socket_path_for_pid(
        &CODETRACER_PATHS.lock().unwrap().tmp_path,
        DAP_SOCKET_NAME,
        pid,
        Some("sock"),
    )
}

/// The replay worker that a launch request names, judged as a setting is: a
/// relative path is refused, a bare name is looked up. A refusal is kept
/// ([`refused_worker`]), so that nothing else is looked for in its place.
fn launch_argument_exe(path: &Path) -> PathBuf {
    configured_tool("the launch argument ctRRWorkerExe", &path.to_string_lossy()).unwrap_or_else(|refused| {
        error!("{refused}");
        refused_worker(&refused.to_string())
    })
}

/// Resolve the `ct-native-replay` binary path from the launch arguments,
/// falling back to environment variable and PATH search when the provided
/// path is empty or absent.
///
/// The fallback chain mirrors the discovery logic used in backend-manager's
/// `ct/open-trace` handler:
///   1. Use the value from the DAP launch `ctRRWorkerExe` argument (if non-empty)
///   2. Check the `CODETRACER_CT_NATIVE_REPLAY_CMD` environment variable
///   3. Search for `ct-native-replay` on `PATH`
///
/// This is necessary because the Nim/Electron frontend's config loader
/// does not auto-discover `ct-native-replay` (the auto-discovery in
/// `common/config.nim` only runs in the native CLI context), so the
/// frontend typically sends an empty `ctRRWorkerExe` in the DAP launch
/// request for RR-based traces.
fn resolve_recreator_exe(from_launch_args: Option<PathBuf>) -> PathBuf {
    // 1. Use the provided path if it's non-empty.
    if let Some(ref path) = from_launch_args
        && !path.as_os_str().is_empty()
    {
        info!("ct-native-replay: using path from launch args: {}", path.display());
        return launch_argument_exe(path);
    }

    // 2. Check the CODETRACER_CT_NATIVE_REPLAY_CMD environment variable.
    const NATIVE_REPLAY_CMD_VAR: &str = "CODETRACER_CT_NATIVE_REPLAY_CMD";
    if let Ok(env_path) = std::env::var(NATIVE_REPLAY_CMD_VAR)
        && !env_path.is_empty()
    {
        info!(
            "ct-native-replay: using path from {}: {}",
            NATIVE_REPLAY_CMD_VAR, env_path
        );
        return configured_tool(NATIVE_REPLAY_CMD_VAR, &env_path).unwrap_or_else(|refused| {
            error!("{refused}");
            refused_worker(&refused.to_string())
        });
    }

    // 3. Search for ct-native-replay on PATH.
    if let Some(path) = find_tool("ct-native-replay") {
        info!("ct-native-replay: discovered on PATH: {}", path.display());
        return path;
    }

    warn!(
        "ct-native-replay: not found via launch args, environment, or PATH; \
         RR-based traces will fail to replay"
    );
    PathBuf::new()
}

#[cfg(feature = "io-transport")]
pub fn run_stdio() -> Result<(), Box<dyn Error>> {
    run_stdio_with_options(None)
}

/// §P5.4 — same as [`run_stdio`] but accepts a CLI-supplied default
/// rename list path.  When provided, the path applies to every trace
/// the server opens unless overridden by a per-launch
/// `LaunchRequestArguments.renameList`.
#[cfg(feature = "io-transport")]
pub fn run_stdio_with_options(cli_default_rename_list: Option<PathBuf>) -> Result<(), Box<dyn Error>> {
    run_with_endpoint_options(DapEndpoint::Stdio, cli_default_rename_list)
}

#[cfg(feature = "io-transport")]
pub fn run(socket_path: &Path) -> Result<(), Box<dyn Error>> {
    run_with_options(socket_path, None)
}

/// §P5.4 — same as [`run`] but accepts a CLI-supplied default rename
/// list path.  See [`run_stdio_with_options`] for the contract.
#[cfg(feature = "io-transport")]
pub fn run_with_options(socket_path: &Path, cli_default_rename_list: Option<PathBuf>) -> Result<(), Box<dyn Error>> {
    #[cfg(windows)]
    {
        // On Windows, the backend-manager passes a TCP address like
        // "127.0.0.1:12345" as the socket path.  Detect this by checking
        // if the path contains a colon followed by digits (host:port format).
        let path_str = socket_path.to_string_lossy();
        if looks_like_tcp_address(&path_str) {
            run_with_endpoint_options(DapEndpoint::TcpSocket(path_str.into_owned()), cli_default_rename_list)
        } else {
            run_with_endpoint_options(
                DapEndpoint::WindowsNamedPipe(path_str.into_owned()),
                cli_default_rename_list,
            )
        }
    }

    #[cfg(not(windows))]
    run_with_endpoint_options(
        DapEndpoint::UnixSocket(socket_path.to_path_buf()),
        cli_default_rename_list,
    )
}

/// Returns true if the string looks like a TCP address (e.g. "127.0.0.1:12345").
fn looks_like_tcp_address(s: &str) -> bool {
    // A simple heuristic: contains a colon and the part after the last colon
    // is a valid port number.
    if let Some(colon_pos) = s.rfind(':') {
        let port_part = &s[colon_pos + 1..];
        port_part.parse::<u16>().is_ok()
    } else {
        false
    }
}

#[cfg(feature = "io-transport")]
pub fn run_with_endpoint(endpoint: DapEndpoint) -> Result<(), Box<dyn Error>> {
    run_with_endpoint_options(endpoint, None)
}

/// §P5.4 — endpoint-level entry point with the CLI-supplied default
/// rename list path.  See [`run_stdio_with_options`] for the contract.
#[cfg(feature = "io-transport")]
pub fn run_with_endpoint_options(
    endpoint: DapEndpoint,
    cli_default_rename_list: Option<PathBuf>,
) -> Result<(), Box<dyn Error>> {
    use std::io::BufReader;

    match endpoint {
        DapEndpoint::Stdio => {
            let stdin = std::io::stdin();
            let stdout = std::io::stdout();
            run_with_stream_options(BufReader::new(stdin), stdout, cli_default_rename_list)
        }
        DapEndpoint::UnixSocket(socket_path) => {
            #[cfg(unix)]
            {
                let stream = UnixStream::connect(&socket_path)?;
                let writer = stream.try_clone()?;
                info!("stream ok out of thread");
                let reader = BufReader::new(stream);
                run_with_stream_options(reader, writer, cli_default_rename_list)
            }
            #[cfg(not(unix))]
            {
                Err(format!(
                    "unix socket transport is not supported on this platform: {}",
                    socket_path.display()
                )
                .into())
            }
        }
        DapEndpoint::WindowsNamedPipe(pipe_path) => {
            #[cfg(windows)]
            {
                let stream = connect_windows_named_pipe(&pipe_path)?;
                let writer = stream.try_clone().map_err(|e| {
                    format!("connected to named pipe '{pipe_path}', but failed to clone stream handle: {e}")
                })?;
                let reader = BufReader::new(stream);
                run_with_stream_options(reader, writer, cli_default_rename_list)
            }

            #[cfg(not(windows))]
            {
                Err(format!("windows named-pipe transport is not supported on this platform: {pipe_path}").into())
            }
        }
        DapEndpoint::TcpSocket(addr) => {
            info!("Connecting to backend-manager via TCP at {addr}");
            let stream = std::net::TcpStream::connect(&addr)
                .map_err(|e| format!("failed to connect to TCP endpoint {addr}: {e}"))?;
            let writer = stream
                .try_clone()
                .map_err(|e| format!("connected to TCP {addr}, but failed to clone stream: {e}"))?;
            let reader = BufReader::new(stream);
            run_with_stream_options(reader, writer, cli_default_rename_list)
        }
    }
}

#[cfg(all(feature = "io-transport", windows))]
fn connect_windows_named_pipe(pipe_path: &str) -> Result<std::fs::File, Box<dyn Error>> {
    use std::ffi::OsStr;
    use std::fs::OpenOptions;
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::GetLastError;
    use windows_sys::Win32::System::Pipes::WaitNamedPipeW;

    let pipe_path_wide: Vec<u16> = OsStr::new(pipe_path).encode_wide().chain(std::iter::once(0)).collect();

    unsafe {
        // Wait briefly so startup races produce a clear timeout instead of a generic open failure.
        if WaitNamedPipeW(pipe_path_wide.as_ptr(), 5_000) == 0 {
            let err = GetLastError();
            return Err(format!(
                "failed waiting for Windows named pipe '{pipe_path}' (error code {err}); ensure the DAP listener is running and using the same pipe path"
            )
            .into());
        }

        OpenOptions::new().read(true).write(true).open(pipe_path).map_err(|e| {
            let err = GetLastError();
            format!(
                "failed to connect to Windows named pipe '{pipe_path}' after WaitNamedPipeW success (error code {err}): {e}"
            )
            .into()
        })
    }
}

#[cfg(feature = "io-transport")]
pub fn run_with_stream<R, W>(reader: R, writer: W) -> Result<(), Box<dyn Error>>
where
    R: std::io::BufRead + Send + 'static,
    W: std::io::Write + Send + 'static,
{
    run_with_stream_options(reader, writer, None)
}

/// §P5.4 — same as [`run_with_stream`] but accepts a CLI-supplied
/// default rename list path.
#[cfg(feature = "io-transport")]
pub fn run_with_stream_options<R, W>(
    reader: R,
    writer: W,
    cli_default_rename_list: Option<PathBuf>,
) -> Result<(), Box<dyn Error>>
where
    R: std::io::BufRead + Send + 'static,
    W: std::io::Write + Send + 'static,
{
    let (receiving_sender, receiving_receiver) = mpsc::channel();
    let builder = thread::Builder::new().name("receiving".to_string());
    let receiving_thread = builder.spawn(move || -> Result<(), String> {
        info!("receiving thread");
        let mut reader = reader;

        loop {
            info!("waiting for new DAP message");
            match dap::read_dap_message_from_reader(&mut reader) {
                Ok(msg) => {
                    receiving_sender.send(msg).map_err(|e| {
                        error!("send error: {e:?}");
                        format!("send error: {e:?}")
                    })?;
                }
                Err(e) => {
                    error!("error from read_dap_message_from_reader: {e:?}");
                    break;
                }
            }
        }
        Ok(())
    })?;

    handle_client(receiving_receiver, &receiving_thread, writer, cli_default_rename_list)
}

/// A recording this build structurally cannot open, refused on the container
/// version, or the `meta.dat` schema version, the reader found in it.
///
/// **Why this is a type and not a formatted string.** `launch_failure_text`
/// renders anything it cannot downcast with `{err:?}`, so a refusal boxed as a
/// `String` reaches the user as an escaped Rust debug literal. The precedent
/// here is [`ReplayWorkerStartError`], which exists for the same reason: a
/// caller must be able to branch on *why* the launch failed instead of
/// substring-matching a rendered message.
///
/// **Why it is distinct from every other open failure.** `refuse_unreadable_ctfs_version`
/// already separates the three states `setup` can be in — not a container at
/// all, a container this build reads, and a container whose VERSION it refuses
/// — and it does so structurally, off six header bytes, with no reader and no
/// text matching. What it could not do is get its answer to a user: it returned
/// a `String`, which `launch_failure_text` renders with `{err:?}`, and the only
/// carrier out was a `ct/notification` that no handshake can key on. So the
/// refusal reached the engine's log and stopped there, and the front-ends
/// reported a stall or a timeout for a recording whose reason was already
/// known. This type is that answer made carryable.
///
/// A version-refused recording is **not** a corrupt one, and must never be
/// reported as such: the bytes are intact and were written correctly by an
/// older recorder. The only remedy is re-recording the program; nothing can be
/// done to the file.
#[derive(Debug, Clone)]
pub struct ContainerVersionRefusal {
    /// The container the reader refused.
    pub container: PathBuf,
    /// The reader's own refusal, verbatim — the one place the container
    /// version it found, the versions it requires, and the re-record remedy are
    /// all written down. It is quoted rather than paraphrased because a
    /// paraphrase here would be a second vocabulary for the same fact, free to
    /// drift from the reader that produced it.
    pub reader_refusal: String,
}

impl fmt::Display for ContainerVersionRefusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{}: this recording cannot be opened by this build: {}. The file itself is \
             intact and there is nothing that can be changed about it to make this build \
             read it.",
            self.container.display(),
            self.reader_refusal
        )
    }
}

impl Error for ContainerVersionRefusal {}

/// Thread-safe result of the disk-I/O and container-decoding phase of trace
/// setup. Keeping this phase pure (`Send`) lets [`setup_session`] open
/// multi-client sessions (e.g. 6–8 heterogeneous `rr` + `mcr` + `ctfs` traces)
/// concurrently across scoped threads without requiring `ReplaySession: Send`.
enum PreparedTrace {
    JsBoundary {
        reader: Box<CTFSTraceReader>,
    },
    MaterializedCtfs {
        reader: Box<CTFSTraceReader>,
        origin_decoder: Option<crate::origin_metadata_indexer::OriginMetadataDecoder>,
    },
    LegacyBinary {
        reader: Box<CTFSTraceReader>,
    },
    ReplayWorker {
        replay_path: PathBuf,
        terminal_events: Vec<crate::db::DbRecordEvent>,
    },
}

type PreparedTraceResult = Result<PreparedTrace, Box<dyn Error + Send + Sync>>;

/// Phase 1 of trace setup: format detection, container version validation,
/// CTFS/legacy-binary/MCR disk I/O and stream decoding. Safe to run in parallel
/// across multiple traces in a `session.toml`.
fn prepare_trace(trace_folder: &Path, trace_file: &Path) -> PreparedTraceResult {
    info!("run setup() for {:?}", trace_folder);
    let trace_path = trace_folder.join(trace_file);

    // A JS boundary recording (codetracer-pm CTFS-Binary-Format.md §4.8) is a
    // container of `meta.dat` and the `jsbound.*` members, with no trace
    // streams. This reader does not replay boundary logs (a replay worker
    // materialises a separate JavaScript trace from one,
    // JS-Boundary-Recording.md §12), so it opens one as a trace with no
    // steps, as the format's unknown-member rule promises, instead of taking
    // a non-MCR container without `steps.dat` for a native recording and
    // failing inside the replay worker. The kind is recognised the way the
    // spec declares it: `jsbound.log` present and a
    // `codetracer-js-boundary/` recorder id.
    for candidate in [trace_folder, trace_path.as_path()] {
        if jsbound::container::is_boundary_recording_file(candidate) {
            info!(
                "JS boundary recording: {} has no steps (open its materialised trace to step through it)",
                candidate.display()
            );
            let workdir = candidate.parent().map(Path::to_path_buf).unwrap_or_default();
            let reader = CTFSTraceReader::from_events(Vec::new(), &workdir)
                .map_err(|e| -> Box<dyn Error + Send + Sync> { e.to_string().into() })?;
            return Ok(PreparedTrace::JsBoundary {
                reader: Box::new(reader),
            });
        }
    }

    // Materialized traces are CTFS-only. Native MCR traces are also CTFS
    // containers, but they carry recorder streams such as `t00000000000`
    // instead of DB trace files and must fall through to the replay-worker
    // path below.
    //
    // We try several candidate paths because different callers pass trace info
    // differently:
    //   - `trace_folder` itself may be a .ct file (ct-dap-client test runner)
    //   - `trace_path` (trace_folder / trace_file) may be the .ct file
    //   - `trace_folder` may be a *directory* holding the container, which
    //     is what recorders emitting a trace bundle produce (the JS
    //     recorder writes `<program>.ct` next to a `files/` source tree)
    let ctfs_candidate = if trace_folder.is_file() && is_codetracer_ctfs_file(trace_folder) {
        Some(trace_folder.to_path_buf())
    } else if trace_path.exists() && is_codetracer_ctfs_file(&trace_path) {
        Some(trace_path.clone())
    } else {
        find_ctfs_container_in_dir(trace_folder)
    };

    // A CTFS container of another version is refused here, by name, rather
    // than falling through to the replay-worker path as if it were not a
    // container at all (`ctfs-container.md` §2, "Older versions are refused").
    for candidate in [trace_folder, trace_path.as_path()] {
        if candidate.is_file() {
            refuse_unreadable_ctfs_version(candidate)?;
        }
    }

    if let Some(ctfs_path) = ctfs_candidate {
        info!("detected CTFS container: {}", ctfs_path.display());
        // A container this build reads whose `meta.dat` schema version it
        // refuses is refused here, by name, for the same reason as the
        // container-version probe above: the open below would fail, and its
        // failure would be swallowed by the fall-through to the replay-worker
        // path, which then tries a DB trace as an rr recording.
        refuse_unreadable_meta_dat_version(&ctfs_path)?;
        match CTFSTraceReader::open(&ctfs_path) {
            Ok(ctfs_reader) => {
                info!(
                    "CTFS trace loaded: {} steps, {} calls, {} events",
                    ctfs_reader.step_count(),
                    ctfs_reader.call_count(),
                    ctfs_reader.event_count(),
                );
                let origin_decoder = load_materialized_origin_metadata_decoder_from_path(&ctfs_path);
                return Ok(PreparedTrace::MaterializedCtfs {
                    reader: Box::new(ctfs_reader),
                    origin_decoder,
                });
            }
            Err(e) => {
                // Not a valid CTFS materialised trace — fall through to
                // MCR native replay or rr replay-worker handling below.
                info!(
                    "CTFS open as materialised trace failed for {}: {e} — trying replay-worker path",
                    ctfs_path.display()
                );
            }
        }
    }

    // A `trace.json` event stream is what the pure-Python and pure-Ruby
    // test oracles write; it is compared against `ct print`, never opened.
    // Refuse it by name instead of letting it fall through to the
    // replay-worker path, whose error would say nothing about why.
    if crate::materialized_source::is_test_oracle_output(trace_folder)
        || crate::materialized_source::is_test_oracle_output(&trace_path)
    {
        let shown = if trace_folder.is_file() {
            trace_folder
        } else {
            trace_path.as_path()
        };
        return Err(crate::materialized_source::test_oracle_refusal(shown.display()).into());
    }

    // Legacy `runtime_tracing` binary materialized layout: a `trace.bin`
    // file holding the capnp `BinaryV0` event stream (the Python recorder
    // emits this).  It shares the `C0 DE 72 AC E2` magic prefix with a
    // CTFS container but is NOT one — `CtfsReader::open` rejects it on the
    // version byte (0x00 vs the CTFS-required 2..4), so `setup` would
    // otherwise fall through to the rr replay-worker path and fail with
    // "program path has no file name".  Read the events, then run the
    // shared `from_events` postprocessing pipeline.
    let legacy_bin_path = {
        let direct = trace_folder.join("trace.bin");
        if direct.is_file() {
            Some(direct)
        } else if trace_folder.is_file() && trace_folder.file_name().map(|n| n == "trace.bin").unwrap_or(false) {
            Some(trace_folder.to_path_buf())
        } else {
            None
        }
    };
    if let Some(bin_path) = legacy_bin_path {
        info!(
            "detected legacy runtime_tracing binary materialized trace: {}",
            bin_path.display()
        );
        use codetracer_trace_reader::trace_readers::TraceReader as _;
        let mut bin_reader = codetracer_trace_reader::trace_readers::BinaryTraceReader {};
        let events = bin_reader
            .load_trace_events(&bin_path)
            .map_err(|e| format!("failed to parse legacy trace.bin at {}: {e}", bin_path.display()))?;
        // Workdir: prefer `trace_metadata.json` next to `trace.bin`,
        // else fall back to the trace folder itself.
        let meta_workdir = bin_path
            .parent()
            .map(|d| d.join("trace_metadata.json"))
            .filter(|p| p.is_file())
            .and_then(|p| std::fs::read(&p).ok())
            .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok())
            .and_then(|v| v.get("workdir").and_then(|w| w.as_str()).map(PathBuf::from));
        let workdir = meta_workdir.unwrap_or_else(|| {
            bin_path
                .parent()
                .map(|d| d.to_path_buf())
                .unwrap_or_else(|| PathBuf::from("."))
        });
        let reader = CTFSTraceReader::from_events(events, &workdir)
            .map_err(|e| -> Box<dyn Error + Send + Sync> { e.to_string().into() })?;
        info!(
            "legacy binary materialized trace loaded: {} steps, {} calls, {} events",
            reader.step_count(),
            reader.call_count(),
            reader.event_count(),
        );
        return Ok(PreparedTrace::LegacyBinary {
            reader: Box::new(reader),
        });
    }

    info!("not a CTFS materialized trace; trying replay-worker (MCR / rr / TTD .run) path");
    if let Some(path) = resolve_replay_trace_path(trace_folder, trace_file) {
        let mut terminal_events = Vec::new();
        if path.extension().is_some_and(|ext| ext == std::ffi::OsStr::new("ct")) {
            refuse_unreadable_ctfs_version(&path)?;
            match CTFSTraceReader::load_native_terminal_events_from_path(&path) {
                Ok(events) if !events.is_empty() => {
                    info!(
                        "native replay-worker setup: loaded {} terminal events from {}",
                        events.len(),
                        path.display()
                    );
                    terminal_events = events;
                }
                Ok(_) => {}
                Err(e) => {
                    return Err(format!("native event log of {}: {e}", path.display()).into());
                }
            }
        }
        Ok(PreparedTrace::ReplayWorker {
            replay_path: path,
            terminal_events,
        })
    } else {
        Err("problem with reading metadata or trace files and no replay-worker trace path was found".into())
    }
}

/// Phase 2 of trace setup: wrap a [`PreparedTrace`] in a [`Handler`], load
/// sourcemaps/source-views/rename-lists, and optionally run to the launch
/// position.
#[allow(clippy::too_many_arguments)]
fn finalize_prepared_trace(
    prepared: PreparedTrace,
    trace_folder: &Path,
    raw_diff_index: Option<String>,
    recreator_exe: &Path,
    restore_location: Option<Location>,
    sender: Sender<DapMessage>,
    for_launch: bool,
    thread_name: &str,
    rename_list_path: Option<&Path>,
    host_reads: HostSourceReads,
) -> Result<Handler, Box<dyn Error>> {
    let source_access = SourceAccess {
        host_reads,
        ..SourceAccess::default()
    };
    match prepared {
        PreparedTrace::JsBoundary { reader } => {
            let reader: Arc<dyn TraceReader> = Arc::new(*reader);
            let mut handler = Handler::construct_with_reader_and_source_access(
                TraceKind::Materialized,
                RecreatorArgs {
                    name: thread_name.to_string(),
                    ..RecreatorArgs::default()
                },
                reader,
                false,
                source_access,
            );
            handler.raw_diff_index = raw_diff_index;
            handler.set_trace_folder(trace_folder);
            if for_launch {
                handler.run_to_launch_position(restore_location, sender)?;
            }
            handler.initialized = true;
            Ok(handler)
        }
        PreparedTrace::MaterializedCtfs { reader, origin_decoder } => {
            let reader: Arc<dyn TraceReader> = Arc::new(*reader);
            let mut handler = Handler::construct_with_reader_and_source_access(
                TraceKind::Materialized,
                RecreatorArgs {
                    name: thread_name.to_string(),
                    ..RecreatorArgs::default()
                },
                reader,
                false,
                source_access,
            );
            if let Some(decoder) = origin_decoder {
                handler.install_materialized_origin_metadata_decoder(decoder);
            }
            handler.raw_diff_index = raw_diff_index;
            handler.set_trace_folder(trace_folder);
            handler.load_macro_sourcemaps(trace_folder);
            handler.load_sourcemaps(trace_folder);
            handler.load_source_views(trace_folder);
            handler.load_bundled_sources(trace_folder);
            handler.load_crossing_spans(trace_folder);
            handler.load_rename_list(trace_folder, rename_list_path);
            if for_launch {
                handler.run_to_launch_position(restore_location, sender)?;
            }
            handler.initialized = true;
            Ok(handler)
        }
        PreparedTrace::LegacyBinary { reader } => {
            let reader: Arc<dyn TraceReader> = Arc::new(*reader);
            let mut handler = Handler::construct_with_reader_and_source_access(
                TraceKind::Materialized,
                RecreatorArgs {
                    name: thread_name.to_string(),
                    ..RecreatorArgs::default()
                },
                reader,
                false,
                source_access,
            );
            handler.raw_diff_index = raw_diff_index;
            handler.set_trace_folder(trace_folder);
            handler.load_macro_sourcemaps(trace_folder);
            handler.load_sourcemaps(trace_folder);
            handler.load_rename_list(trace_folder, rename_list_path);
            if for_launch {
                handler.run_to_launch_position(restore_location, sender)?;
            }
            handler.initialized = true;
            Ok(handler)
        }
        PreparedTrace::ReplayWorker {
            replay_path,
            terminal_events,
        } => {
            let mut db = Db::new(&PathBuf::from(""));
            if !terminal_events.is_empty() {
                db.events.extend(terminal_events);
            }
            let ct_rr_args = RecreatorArgs {
                worker_exe: PathBuf::from(recreator_exe),
                rr_trace_folder: replay_path,
                name: thread_name.to_string(),
                // M-REC-11: recording_id plumbing is incremental.  The
                // setup path here does not yet read meta.dat to obtain the
                // UUIDv7; passing an empty string keeps the legacy
                // PID-derived run-id rendezvous for now.  Tracked as part
                // of M-REC-11 follow-up cleanup.
                recording_id: String::new(),
                ..RecreatorArgs::default()
            };
            info!("ct_rr_args {:?}", ct_rr_args);
            let mut handler = Handler::construct_with_reader_and_source_access(
                TraceKind::Recreator,
                ct_rr_args,
                Arc::new(crate::in_memory_trace_reader::InMemoryTraceReader::new(db)),
                false,
                source_access,
            );
            handler.raw_diff_index = raw_diff_index;
            handler.set_trace_folder(trace_folder);
            handler.load_macro_sourcemaps(trace_folder);
            handler.load_sourcemaps(trace_folder);
            handler.load_rename_list(trace_folder, rename_list_path);
            if for_launch {
                log::debug!("setup: running to the launch position");
                handler.run_to_launch_position(restore_location, sender)?;
                log::debug!("setup: reached the launch position");
            }
            handler.initialized = true;
            Ok(handler)
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn setup(
    trace_folder: &Path,
    trace_file: &Path,
    raw_diff_index: Option<String>,
    recreator_exe: &Path,
    restore_location: Option<Location>,
    sender: Sender<DapMessage>,
    for_launch: bool,
    thread_name: &str,
    rename_list_path: Option<&Path>,
    host_reads: HostSourceReads,
) -> Result<Handler, Box<dyn Error>> {
    let prepared = prepare_trace(trace_folder, trace_file).map_err(|e| -> Box<dyn Error> { e })?;
    finalize_prepared_trace(
        prepared,
        trace_folder,
        raw_diff_index,
        recreator_exe,
        restore_location,
        sender,
        for_launch,
        thread_name,
        rename_list_path,
        host_reads,
    )
}

/// File name of a multi-recording session manifest. Mirrored on the Nim
/// side by `ct/src/ct/trace/trace_container.nim::SESSION_MANIFEST_FILE`.
/// Spec: `codetracer-specs/Trace-Files/Session-Manifest.md` §5.
pub const SESSION_MANIFEST_FILE: &str = "session.toml";

/// Returns true when the launch's `trace_folder`/`trace_file` resolves
/// to a `session.toml` manifest. The check is path-shaped — we accept
/// the manifest either as `trace_folder` itself (the typical CLI
/// invocation: `replay-server dap-server <session.toml>`) or as the
/// concatenation `trace_folder/trace_file`. The latter mirrors the
/// existing `.ct` autodetect in `handle_message`.
fn is_session_manifest_path(path: &Path) -> bool {
    if !path.is_file() {
        return false;
    }
    path.extension().is_some_and(|ext| ext == "toml")
        && path
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| name == SESSION_MANIFEST_FILE)
}

/// Resolve a `launch` request's effective `trace_file` from its
/// `trace_folder` and its optional explicit `trace_file`.
///
/// There are two `launch` handlers — the initial one in
/// `handle_message` and the one the stable thread runs for re-launches —
/// and they must agree exactly, or a session opens as a session on one
/// path and as one of its members on the other. This is the single
/// implementation both call.
///
/// Resolution order:
///
/// 1. an explicit `trace_file` always wins;
/// 2. a `trace_folder` that *is* a `session.toml` needs no trace file —
///    the manifest declares its own trace list (M24);
/// 3. a `trace_folder` that *contains* a `session.toml` is a session:
///    naming the manifest routes the launch through `setup_session`
///    (M41). Auto-detecting a single trace file here instead would open
///    one arbitrary member and silently show a fraction of the program;
/// 4. otherwise auto-detect, preferring CTFS containers, then a legacy
///    `trace.bin`, then test-oracle `trace.json` (which `setup` refuses);
/// 5. failing that, default to `trace.ct` so `setup`'s error message
///    points at the canonical name.
fn resolve_launch_trace_file(folder: &Path, explicit: Option<&PathBuf>) -> PathBuf {
    if let Some(trace_file) = explicit {
        return trace_file.clone();
    }
    if is_session_manifest_path(folder) {
        return PathBuf::new();
    }
    if is_session_manifest_path(&folder.join(SESSION_MANIFEST_FILE)) {
        return SESSION_MANIFEST_FILE.into();
    }
    match auto_detect_materialized_trace_file(folder) {
        Some(trace_path) => trace_path
            .strip_prefix(folder)
            .map(|p| p.to_path_buf())
            .unwrap_or_else(|_| trace_path.file_name().map(PathBuf::from).unwrap_or(trace_path)),
        None => "trace.ct".into(),
    }
}

/// Resolve the path the launch's `trace_folder` + `trace_file` point
/// at. Returns the candidate when it looks like a session manifest,
/// otherwise `None`. Kept distinct from `is_session_manifest_path` so
/// callers can also use the helper for the `Ctx::launch_trace_folder`
/// shape (which may itself be the manifest path).
fn resolve_session_manifest_path(trace_folder: &Path, trace_file: &Path) -> Option<PathBuf> {
    if is_session_manifest_path(trace_folder) {
        return Some(trace_folder.to_path_buf());
    }
    let joined = trace_folder.join(trace_file);
    if is_session_manifest_path(&joined) {
        return Some(joined);
    }
    None
}

/// Upper bound on concurrent threads used by [`setup_session`] during the
/// parallel disk-I/O + CTFS/MCR container decoding phase. Keeps opening 6–8
/// heterogeneous Ethereum clients fast while bounding thread fan-out for
/// large (`N=256`) manifests.
const MAX_PARALLEL_SESSION_OPEN_THREADS: usize = 8;

/// M24 — load a `session.toml` manifest and build a
/// [`SessionHandler`]. Runs the thread-safe I/O and container-decoding
/// phase ([`prepare_trace`]) in parallel across traces when the manifest
/// has more than one entry, resolves `ct-native-replay` once on demand
/// if any trace is a native (`rr` / `mcr` / `.run`) recording, and then
/// finalises each trace's [`Handler`] in manifest order.
#[allow(clippy::too_many_arguments)]
fn setup_session(
    manifest_path: &Path,
    raw_diff_index: Option<String>,
    recreator_exe: &Path,
    restore_location: Option<Location>,
    sender: Sender<DapMessage>,
    for_launch: bool,
    thread_name: &str,
    rename_list_path: Option<&Path>,
    host_reads: HostSourceReads,
) -> Result<SessionHandler, Box<dyn Error>> {
    info!("setup_session: loading manifest from {}", manifest_path.display());
    let manifest = SessionManifest::load(manifest_path)
        .map_err(|e| -> Box<dyn Error> { format!("failed to load session manifest: {e}").into() })?;

    let resolved_paths: Vec<PathBuf> = manifest
        .traces
        .iter()
        .map(|trace| manifest.resolved_trace_path(trace))
        .collect();

    for (idx, (trace, resolved)) in manifest.traces.iter().zip(resolved_paths.iter()).enumerate() {
        info!(
            "setup_session: loading trace [{idx}] role={} recording_id={} from {}",
            trace.role,
            trace.recording_id,
            resolved.display()
        );
    }

    // Phase 1: open/decode all trace containers in parallel (for N > 1) so
    // heterogeneous 6–8 client sessions (rr + mcr + ctfs) overlap disk I/O
    // and CTFS indexing instead of serialising every trace.
    let prepared_results: Vec<PreparedTraceResult> = if resolved_paths.len() <= 1 {
        resolved_paths
            .iter()
            .map(|resolved| prepare_trace(resolved, Path::new("")))
            .collect()
    } else {
        let total = resolved_paths.len();
        let worker_count = total.min(MAX_PARALLEL_SESSION_OPEN_THREADS);
        let next_idx = std::sync::atomic::AtomicUsize::new(0);
        let slots: Vec<std::sync::Mutex<Option<PreparedTraceResult>>> =
            (0..total).map(|_| std::sync::Mutex::new(None)).collect();

        std::thread::scope(|scope| {
            for _ in 0..worker_count {
                scope.spawn(|| {
                    loop {
                        let idx = next_idx.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                        if idx >= total {
                            break;
                        }
                        let res = prepare_trace(&resolved_paths[idx], Path::new(""));
                        if let Ok(mut guard) = slots[idx].lock() {
                            *guard = Some(res);
                        }
                    }
                });
            }
        });

        slots
            .into_iter()
            .enumerate()
            .map(|(idx, slot)| {
                slot.into_inner().ok().flatten().unwrap_or_else(|| {
                    Err(format!("setup_session: trace [{idx}] worker did not produce a result").into())
                })
            })
            .collect()
    };

    // Unwrap results in manifest order so diagnostics remain deterministic.
    let mut prepared_traces: Vec<PreparedTrace> = Vec::with_capacity(manifest.traces.len());
    for (idx, (trace, (resolved, res))) in manifest
        .traces
        .iter()
        .zip(resolved_paths.iter().zip(prepared_results))
        .enumerate()
    {
        let prepared = res.map_err(|e| -> Box<dyn Error> {
            format!(
                "failed to load trace [{idx}] (role={}) from {}: {e}",
                trace.role,
                resolved.display()
            )
            .into()
        })?;
        prepared_traces.push(prepared);
    }

    // Resolve `ct-native-replay` once on demand only if at least one trace
    // in the manifest requires the native replay-worker path (rr / mcr / .run).
    // Pure CTFS/DB multi-trace sessions never probe PATH for ct-native-replay.
    let has_native_trace = prepared_traces
        .iter()
        .any(|p| matches!(p, PreparedTrace::ReplayWorker { .. }));
    let effective_recreator_exe: PathBuf = if has_native_trace {
        if !recreator_exe.as_os_str().is_empty() {
            recreator_exe.to_path_buf()
        } else {
            resolve_recreator_exe(None)
        }
    } else {
        PathBuf::new()
    };

    // Phase 2: construct Handlers in manifest order; only slot 0 pays the
    // run-to-entry cost while secondary traces initialize lazily on demand.
    let mut handlers: Vec<Handler> = Vec::with_capacity(manifest.traces.len());
    for (idx, (trace, (resolved, prepared))) in manifest
        .traces
        .iter()
        .zip(resolved_paths.iter().zip(prepared_traces))
        .enumerate()
    {
        let per_trace_thread_name = format!("{}-{}", thread_name, trace.recording_id);
        let trace_for_launch = for_launch && idx == 0;
        let mut handler = finalize_prepared_trace(
            prepared,
            resolved,
            raw_diff_index.clone(),
            &effective_recreator_exe,
            if idx == 0 { restore_location.clone() } else { None },
            sender.clone(),
            trace_for_launch,
            &per_trace_thread_name,
            rename_list_path,
            host_reads,
        )
        .map_err(|e| -> Box<dyn Error> {
            format!(
                "failed to load trace [{idx}] (role={}) from {}: {e}",
                trace.role,
                resolved.display()
            )
            .into()
        })?;
        // Its stops name the thread `threads` lists it under, so a client
        // (VS Code's call stack and editor) follows a stop into this
        // recording rather than showing the first recording's.
        if let Some(composed) = compose_thread_id(idx as TraceSlot, crate::dap_handler::REPLAYED_THREAD_ID) {
            handler.dap_client.stopped_thread_id = composed;
        }
        handlers.push(handler);
    }
    let session = SessionHandler::new(manifest, handlers)
        .map_err(|e| -> Box<dyn Error> { format!("failed to build session handler: {e}").into() })?;
    Ok(session)
}

/// M24 backwards-compat helper: wrap a single freshly-loaded
/// [`Handler`] inside a synthetic single-trace [`SessionHandler`] so
/// downstream code routes uniformly through the session layer. The
/// synthetic manifest carries one `[[trace]]` entry whose
/// `default_thread_prefix` is empty, so the single-trace DAP surface
/// (thread id `1`, thread name `<thread 1>`) is preserved
/// byte-for-byte. This is the M24
/// `test_session_handler_single_trace_backcompat` contract.
pub fn wrap_single_trace_as_session(handler: Handler, trace_path: PathBuf) -> Result<SessionHandler, Box<dyn Error>> {
    let manifest = SessionManifest::single_trace(trace_path);
    SessionHandler::new(manifest, vec![handler])
        .map_err(|e| -> Box<dyn Error> { format!("failed to wrap single trace as session: {e}").into() })
}

/// Build the DAP `threads` response from a SessionHandler. The
/// aggregated thread list is built from each trace's own thread
/// descriptors (`Handler::collect_thread_descriptors`), applies each
/// trace's manifest prefix and surfaces composed thread ids — see
/// `session_handler::compose_thread_id`.
fn build_session_threads_response(
    session: &mut SessionHandler,
) -> Result<Vec<crate::dap_types::Thread>, Box<dyn Error>> {
    let aggregated = session
        .thread_list()
        .map_err(|e| -> Box<dyn Error> { format!("session threads aggregation failed: {e}").into() })?;
    Ok(aggregated
        .into_iter()
        .map(|t| crate::dap_types::Thread {
            id: t.composed_thread_id,
            name: t.name,
        })
        .collect())
}
/// M49 — answer `ct/pairIndexLookup` from the session-wide pair index.
///
/// Mirrors `Handler::pair_index_lookup`'s response shape exactly (a
/// `{"counterparts": [...]}` object of `PairIndexCounterpart`) so the
/// frontend's single row-mapper works whether the request was served by
/// a single-trace launch or by a session; the only difference is the
/// index it reads, which here spans every loaded recording.
fn build_session_pair_index_lookup_response(
    session: &mut SessionHandler,
    req: &dap::Request,
) -> Result<Value, Box<dyn Error>> {
    let args: crate::dap_handler::PairIndexLookupArguments = req.load_args()?;
    let direction =
        crate::correlation_markers::MarkerDirection::parse(&args.direction).ok_or_else(|| -> Box<dyn Error> {
            format!(
                "ct/pairIndexLookup: unknown direction `{}` (expected `send` or `recv`)",
                args.direction
            )
            .into()
        })?;

    let index = session.pair_index();
    let counterparts: Vec<crate::dap_handler::PairIndexCounterpart> = index
        .get(&args.boundary_id, direction.opposite())
        .iter()
        .filter(|view| view.payload.key_value == args.key_value)
        .map(|view| {
            let role = session
                .slot_for_recording_id(&crate::session_manifest::RecordingId(view.recording_id.clone()))
                .and_then(|slot| session.trace(slot))
                .map(|loaded| loaded.entry.role.clone());
            crate::dap_handler::PairIndexCounterpart {
                recording_id: view.recording_id.clone(),
                role,
                step_id: view.step_id,
                source_path: view.source_path.clone(),
                source_line: view.source_line,
                marker_id: view.payload.marker_id,
                boundary_id: view.payload.boundary_id.clone(),
                direction: view.payload.direction.as_str().to_string(),
                key_text: view.payload.key_text.clone(),
                key_value: view.payload.key_value.clone(),
                show_text: view.payload.show_text.clone(),
                show_value: view.payload.show_value.clone(),
                format: view.payload.format.clone(),
            }
        })
        .collect();

    Ok(serde_json::json!({ "counterparts": counterparts }))
}

/// Answer `ct/sequence-diagram-load` from the session-wide cached
/// [`crate::sequence_diagram::StreamingSequenceModel`].
///
/// Strictly windowed: the backend enforces `MAX_WINDOW_COUNT` (200) and
/// computes `currentPlayheadIndex` via O(log N) lookup against the active
/// trace slot's current step/tick (unless overridden in request arguments).
fn build_session_sequence_diagram_load_response(
    session: &mut SessionHandler,
    req: &dap::Request,
) -> Result<Value, Box<dyn Error>> {
    let args: crate::sequence_diagram::SequenceDiagramLoadArgs = if req.arguments.is_null() {
        crate::sequence_diagram::SequenceDiagramLoadArgs::default()
    } else {
        req.load_args()?
    };

    let active_slot = extract_thread_id_from_request(req)
        .map(|tid| decompose_thread_id(tid).0)
        .filter(|&slot| (slot as usize) < session.trace_count())
        .unwrap_or(0);

    let default_playhead = session
        .trace(active_slot)
        .map(|loaded| crate::sequence_diagram::PlayheadRef {
            process_id: Some(loaded.entry.recording_id.0.clone()),
            tick: Some(loaded.handler.step_id.0),
            step_id: Some(loaded.handler.step_id.0),
            timestamp_ns: None,
        });

    let model = session.sequence_diagram_model_with_config(args.config.as_deref());
    let response = model.query(&args, default_playhead.as_ref());
    Ok(serde_json::to_value(response)?)
}

/// Answer `ct/sequence-diagram-stats` from the session-wide cached
/// [`crate::sequence_diagram::StreamingSequenceModel`].
fn build_session_sequence_diagram_stats_response(
    session: &mut SessionHandler,
    req: &dap::Request,
) -> Result<Value, Box<dyn Error>> {
    let args: crate::sequence_diagram::SequenceDiagramStatsArgs = if req.arguments.is_null() {
        crate::sequence_diagram::SequenceDiagramStatsArgs::default()
    } else {
        req.load_args()?
    };
    let model = session.sequence_diagram_model_with_config(args.config.as_deref());
    let response = model.stats(&args);
    Ok(serde_json::to_value(response)?)
}

/// Answer `ct/sequence-diagram-jump-match` via O(log N) counter stepping on the
/// session-wide cached [`crate::sequence_diagram::StreamingSequenceModel`].
fn build_session_sequence_diagram_jump_match_response(
    session: &mut SessionHandler,
    req: &dap::Request,
) -> Result<Value, Box<dyn Error>> {
    let args: crate::sequence_diagram::SequenceDiagramJumpMatchArgs = if req.arguments.is_null() {
        crate::sequence_diagram::SequenceDiagramJumpMatchArgs::default()
    } else {
        req.load_args()?
    };
    let model = session.sequence_diagram_model_with_config(args.config.as_deref());
    let response = model.jump_match(&args);
    Ok(serde_json::to_value(response)?)
}

/// Build the `ct/listProcesses` payload. Each entry carries the
/// manifest role, recording id, thread count, and the composed thread
/// ids the frontend uses to drive cross-trace navigation.
///
/// The `displayName` field is the basename of the trace's filesystem
/// path (or the recording id when no path is available). It is what
/// the M29 spec example shows the frontend rendering in the process
/// tree row label.
///
/// This builder is shared by the `ct/listProcesses` *request* response
/// path (see [`handle_request_via_session`]) and the
/// `ct/listProcesses` *event* dispatched at session-load (see
/// [`dispatch_session_load_event`]); both surfaces carry the same wire
/// shape so the frontend has a single deserialiser.
fn build_ct_list_processes_response(session: &mut SessionHandler) -> Result<Value, Box<dyn Error>> {
    let processes = session
        .process_list()
        .map_err(|e| -> Box<dyn Error> { format!("session list_processes failed: {e}").into() })?;
    let processes_json: Vec<Value> = processes
        .into_iter()
        .enumerate()
        .map(|(slot_idx, p)| {
            // Resolve the display name from the manifest entry — this
            // is the basename the spec § M29 5.2 example shows ("frontend.ct").
            // Fall back to the recording id when the path is empty so
            // the wire shape always carries a non-empty label.
            let slot = slot_idx as TraceSlot;
            let display_name = session
                .trace(slot)
                .and_then(|loaded| {
                    loaded
                        .entry
                        .path
                        .file_name()
                        .and_then(|os| os.to_str())
                        .map(|s| s.to_string())
                })
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| p.recording_id.clone());
            json!({
                "recordingId": p.recording_id,
                "role": p.role,
                "displayName": display_name,
                "defaultThreadPrefix": p.default_thread_prefix,
                "threadCount": p.thread_count,
                "threadIds": p.thread_ids,
            })
        })
        .collect();
    Ok(json!({ "processes": processes_json }))
}

/// M29 §5.2 — dispatch a `ct/listProcesses` DAP **event** carrying the
/// freshly-loaded session's process list. Called once at session-load
/// (after every `setup_session` / `wrap_single_trace_as_session`
/// call) so the frontend's process tree populates without having to
/// race a follow-up request.
///
/// The event body is byte-for-byte equivalent to the
/// `ct/listProcesses` request response — the frontend can route both
/// through the same deserialiser. The contract is **idempotent**:
/// every call rebuilds the full snapshot, so re-loading the session
/// (e.g. a fresh `launch` request with new `[[trace]]` entries) yields
/// a complete refreshed process list that supersedes the previous
/// one. Consumers MUST treat each event as a total snapshot, not a
/// delta.
///
/// Errors building the payload are logged but never surfaced to the
/// caller — emission is best-effort; a missing event must not block
/// session bring-up.
///
/// Takes `&mut` because each trace reports its own processes through
/// `Handler::collect_thread_descriptors`, which may query the trace's
/// replay worker.
pub fn dispatch_session_load_event(session: &mut SessionHandler, sender: &Sender<DapMessage>) {
    let body = match build_ct_list_processes_response(session) {
        Ok(b) => b,
        Err(e) => {
            warn!("ct/listProcesses event: failed to build payload: {e}");
            return;
        }
    };
    let event = DapMessage::Event(dap::Event {
        base: dap::ProtocolMessage {
            // Sequence number is patched by `write_dap_messages` before
            // the event reaches the wire — passing 0 here matches the
            // existing pattern used by the `initialized` event.
            seq: 0,
            type_: "event".to_string(),
        },
        event: "ct/listProcesses".to_string(),
        body,
    });
    if let Err(e) = sender.send(event) {
        warn!("ct/listProcesses event: failed to enqueue on sender: {e}");
    }
}

/// Extract the `threadId` argument from a DAP request, when present.
/// Returns `None` for requests that have no thread context (most
/// `ct/` request types). The session-aware dispatcher uses the result
/// to route requests; missing thread ids default to slot 0 (the
/// primary trace), matching the single-trace surface.
fn extract_thread_id_from_request(req: &dap::Request) -> Option<i64> {
    if let Some(raw) = req.arguments.get("threadId") {
        if let Some(v) = raw.as_i64() {
            return Some(v);
        }
        if let Some(v) = raw.as_u64() {
            return i64::try_from(v).ok();
        }
    }
    None
}

/// A `ct/` request with the session's routing `threadId` taken out of its
/// arguments.
///
/// After the user switches the recording a multi-process session shows, the
/// renderer names that recording on every request by stamping its composed
/// thread id (`dap.nim` `dispatchCtRequest`). The router reads it to choose
/// the trace; the trace's handler does not take it. Most `ct/` argument types
/// refuse unknown fields, so `ct/load-locals`, `ct/load-flow` and
/// `ct/load-calltrace-section` were refused ("unknown field `threadId`") and
/// the switched-to recording showed no variables and kept the previous call
/// trace. The standard DAP requests keep it: their arguments carry a thread
/// by definition, and `stackTrace` reads its inner part.
fn without_routing_thread_id(mut req: dap::Request) -> dap::Request {
    if req.command.starts_with("ct/")
        && let Some(arguments) = req.arguments.as_object_mut()
    {
        arguments.remove("threadId");
    }
    req
}

/// Route a single DAP request through the SessionHandler. The
/// composed thread id selects the trace; requests without a thread id
/// default to slot 0 (the primary trace). The existing
/// `handle_request` then dispatches the request to the selected
/// trace's single-trace `Handler` unchanged.
fn handle_request_via_session(
    session: &mut SessionHandler,
    req: dap::Request,
    sender: Sender<DapMessage>,
) -> Result<(), Box<dyn Error>> {
    // `ct/listProcesses` is the only request handled at the session
    // layer itself — everything else routes down to a per-trace
    // `Handler` exactly as before.
    if req.command == "ct/listProcesses" {
        let body = build_ct_list_processes_response(session)?;
        let response = dap::DapMessage::Response(dap::Response {
            base: dap::ProtocolMessage {
                seq: 0,
                type_: "response".to_string(),
            },
            request_seq: req.base.seq,
            success: true,
            command: req.command.clone(),
            message: None,
            body,
        });
        sender.send(response)?;
        return Ok(());
    }
    // M49 — `ct/pairIndexLookup` is a *cross-trace* question and must
    // be answered from the session-wide pair index.
    //
    // The per-trace `Handler::pair_index_lookup` walks
    // `build_local_pair_index`, which sees only its own recording's
    // marker firings. That is the right answer for a single-trace
    // launch and the wrong one for a session: a correlation marker's
    // whole purpose is that its counterpart is in *another* process,
    // so routing the lookup down to one trace guarantees an empty
    // result for precisely the case the feature exists to serve. The
    // Event Log's boundary chip is the user-visible consequence —
    // clicking it resolved no counterpart and so rotated nothing.
    if req.command == "ct/pairIndexLookup" {
        let body = build_session_pair_index_lookup_response(session, &req)?;
        let response = dap::DapMessage::Response(dap::Response {
            base: dap::ProtocolMessage {
                seq: 0,
                type_: "response".to_string(),
            },
            request_seq: req.base.seq,
            success: true,
            command: req.command.clone(),
            message: None,
            body,
        });
        sender.send(response)?;
        return Ok(());
    }
    if req.command == "ct/sequence-diagram-load" {
        let body = build_session_sequence_diagram_load_response(session, &req)?;
        let response = dap::DapMessage::Response(dap::Response {
            base: dap::ProtocolMessage {
                seq: 0,
                type_: "response".to_string(),
            },
            request_seq: req.base.seq,
            success: true,
            command: req.command.clone(),
            message: None,
            body,
        });
        sender.send(response)?;
        return Ok(());
    }
    if req.command == "ct/sequence-diagram-stats" {
        let body = build_session_sequence_diagram_stats_response(session, &req)?;
        let response = dap::DapMessage::Response(dap::Response {
            base: dap::ProtocolMessage {
                seq: 0,
                type_: "response".to_string(),
            },
            request_seq: req.base.seq,
            success: true,
            command: req.command.clone(),
            message: None,
            body,
        });
        sender.send(response)?;
        return Ok(());
    }
    if req.command == "ct/sequence-diagram-jump-match" {
        let body = build_session_sequence_diagram_jump_match_response(session, &req)?;
        let response = dap::DapMessage::Response(dap::Response {
            base: dap::ProtocolMessage {
                seq: 0,
                type_: "response".to_string(),
            },
            request_seq: req.base.seq,
            success: true,
            command: req.command.clone(),
            message: None,
            body,
        });
        sender.send(response)?;
        return Ok(());
    }
    // `threads` is special: the single-trace `Handler::threads` only
    // knows about its own trace; for sessions we want the aggregated
    // list. We answer at the session layer rather than per-trace.
    if req.command == "threads" {
        let threads = build_session_threads_response(session)?;
        let body = crate::dap_types::ThreadsResponseBody { threads };
        let response = dap::DapMessage::Response(dap::Response {
            base: dap::ProtocolMessage {
                seq: 0,
                type_: "response".to_string(),
            },
            request_seq: req.base.seq,
            success: true,
            command: req.command.clone(),
            message: None,
            body: serde_json::to_value(body)?,
        });
        sender.send(response)?;
        return Ok(());
    }
    let thread_id = extract_thread_id_from_request(&req).unwrap_or_else(|| {
        // Default to slot 0 + inner thread 1 (the legacy single-thread
        // surface) when the request carries no thread context. This is
        // both the backwards-compat path and the natural default for
        // requests like `restart`, `disconnect`, `ct/setup-trace-session`
        // that aren't thread-scoped.
        compose_thread_id(0, 1).unwrap_or(1)
    });
    let (slot, _) = decompose_thread_id(thread_id);
    if (slot as usize) >= session.trace_count() {
        return Err(format!(
            "DAP {} request: threadId {} references unknown trace slot {}",
            req.command, thread_id, slot
        )
        .into());
    }
    let req = without_routing_thread_id(req);
    // M29 §14.3 — `ct/originChain` is the one *per-trace* request the
    // session layer must post-process: after the owning trace's
    // single-trace walk finishes, the chain may end on a receive marker
    // whose matching send lives in a sibling recording. Only the session
    // layer can see the sibling handlers, so the composer runs here.
    //
    // Sessions with a single trace fall through to the plain per-trace
    // path so the single-recording behaviour stays bit-identical.
    if req.command == "ct/originChain" && session.trace_count() > 1 {
        return handle_origin_chain_via_session(session, slot, req, sender);
    }
    let handler = session
        .handler_for_thread_id_mut(thread_id)
        .ok_or_else(|| -> Box<dyn Error> { "session router: handler lookup failed".into() })?;
    handle_request(handler, req, sender)
}

/// Session-scoped `ct/originChain` dispatch — the production wiring of
/// the M29 cross-process composer (spec §14.3).
///
/// Flow:
///
/// 1. Run the owning trace's ordinary single-trace origin walk through
///    [`Handler::compute_origin_chain`] — the exact same code path a
///    single-recording session takes.
/// 2. Snapshot the session-wide [`PairIndex`] from every loaded trace's
///    marker firings ([`SessionHandler::pair_index`]).
/// 3. Hand both to [`cross_process_origin::apply_cross_process_clause`]
///    along with a resolver that runs step 1 again on whichever sibling
///    trace the matched send marker names. The composer recurses, so a
///    three-recording chain (backend → frontend-js → frontend-wasm)
///    resolves in one request.
/// 4. Respond with the (possibly extended) chain through the owning
///    trace's handler so the wire shape — including the companion
///    `ct/updated-origin-chain` event — is unchanged.
///
/// The resolver deliberately reuses `compute_origin_chain`: a sibling
/// hop sequence is then *by construction* identical to what a direct
/// query against that sibling would return, which is what makes the
/// per-hop assertions in the cross-process tests meaningful.
fn handle_origin_chain_via_session(
    session: &mut SessionHandler,
    slot: TraceSlot,
    req: dap::Request,
    sender: Sender<DapMessage>,
) -> Result<(), Box<dyn Error>> {
    use crate::cross_process_origin::{
        CrossProcessExtension, CrossProcessOutcome, SiblingContinuation, TraceIdentity, apply_cross_process_clause,
    };

    let args = req.load_args::<crate::task::CtOriginChainArguments>()?;

    // The identity of the trace the query targets. Both fields come
    // from the manifest so the spans the composer emits carry exactly
    // the recording ids and roles `ct/listProcesses` advertises.
    let current_identity = {
        let loaded = session
            .trace(slot)
            .ok_or_else(|| -> Box<dyn Error> { "origin-chain router: unknown trace slot".into() })?;
        TraceIdentity::new(loaded.entry.recording_id.0.clone(), loaded.entry.role.clone())
    };

    // Step 1 — the owning trace's single-trace chain.
    let base_result = {
        let handler = session
            .handler_for_slot_mut(slot)
            .ok_or_else(|| -> Box<dyn Error> { "origin-chain router: handler lookup failed".into() })?;
        handler.compute_origin_chain(&args)
    };

    // Step 2 — owned snapshot of the session-wide pair index. Owning it
    // (rather than borrowing through `session`) is what frees the
    // resolver closure below to take `&mut session`.
    let pair_index = session.pair_index();

    // Step 3 — compose. The closure borrows `session` mutably for the
    // duration of the walk, so it lives in its own scope; the borrow
    // must end before we can re-borrow a handler to answer the request.
    let composed = {
        let session_ref = &mut *session;
        let mut resolver =
            |sibling_recording_id: &str, step_id: i64, display_variable: Option<&str>| -> Option<SiblingContinuation> {
                let recording = crate::session_manifest::RecordingId(sibling_recording_id.to_string());
                let sibling_slot = session_ref.slot_for_recording_id(&recording)?;
                let sibling_identity = {
                    let loaded = session_ref.trace(sibling_slot)?;
                    TraceIdentity::new(loaded.entry.recording_id.0.clone(), loaded.entry.role.clone())
                };
                // M36b — the send marker named no binding (no `show=`
                // declaration, and none synthesised by the recorder). There
                // is nothing to walk in the sibling, and inventing a name
                // would turn "the sender did not say" into "CodeTracer
                // looked for X and did not find it". Report the identity so
                // the composer can still show which recording the value came
                // from, and no hops; the composer supplies the terminator.
                let Some(display_variable) = display_variable else {
                    return Some(SiblingContinuation {
                        sibling_identity,
                        sibling_hops: Vec::new(),
                        sibling_terminator: crate::task::Terminator::new(crate::task::TerminatorKind::UnknownSource),
                        sibling_truncated: false,
                    });
                };
                // Continue on the send-side display variable at the marker's
                // step — the marker's `show=` text, i.e. the name of the
                // sibling-side binding that carried the value across the
                // boundary.
                let sibling_args = crate::task::CtOriginChainArguments {
                    variable_name: display_variable.to_string(),
                    step_id,
                    // A fresh query on the sibling: no frame pin, no
                    // continuation cursor, and the caller's hop budget.
                    frame_id: -1,
                    continuation_token: None,
                    ..args.clone()
                };
                let sibling_handler = session_ref.handler_for_slot_mut(sibling_slot)?;
                match sibling_handler.compute_origin_chain(&sibling_args) {
                    Ok(sibling_chain) => {
                        if sibling_chain.hops.is_empty() {
                            // The boundary matched but the sibling had nothing
                            // to say. Almost always this means the marker named
                            // a binding that does not exist at that step in the
                            // sending recording — a mismatch between the
                            // marker's `show` name and the program's actual
                            // variable. Worth saying out loud: the resulting
                            // chain still renders a boundary hop, so from the
                            // UI it looks like the feature half-worked.
                            log::warn!(
                                "cross-process origin: sibling `{sibling_recording_id}` returned no hops \
                             for `{display_variable}` @step {step_id} — does that binding exist there?"
                            );
                        }
                        Some(SiblingContinuation {
                            sibling_identity,
                            sibling_hops: sibling_chain.hops,
                            sibling_terminator: sibling_chain.terminator,
                            sibling_truncated: sibling_chain.truncated,
                        })
                    }
                    // A sibling-side failure is not a request-level failure:
                    // the composer treats `None` as "missing correlation" and
                    // terminates the chain cleanly at the boundary, which is
                    // the spec §14.3 behaviour for an unresolvable sibling.
                    Err(err) => {
                        warn!(
                            "cross-process origin: sibling `{}` chain for `{}` @ step {} failed: {:?}",
                            sibling_recording_id, display_variable, step_id, err
                        );
                        None
                    }
                }
            };
        match base_result {
            Ok(chain) => {
                let extension = CrossProcessExtension {
                    current_identity: current_identity.clone(),
                    pair_index: &pair_index,
                    resolver: &mut resolver,
                };
                let (chain, outcome) = apply_cross_process_clause(
                    chain,
                    &extension.current_identity,
                    extension.pair_index,
                    extension.resolver,
                );
                match outcome {
                    CrossProcessOutcome::NoBoundaryFound => {
                        // The chain stayed inside one recording. That is
                        // normal for a value with no cross-process history,
                        // but it is also what a *misconfigured* boundary
                        // looks like, and the two are indistinguishable
                        // from the outside. Log enough to tell them apart:
                        // where the walk ended, and which receive markers
                        // were available to match against.
                        let tail = chain
                            .hops
                            .last()
                            .map(|h| format!("{}:{} @step {}", h.location.path, h.location.line, h.step_id))
                            .unwrap_or_else(|| "<no hops>".to_string());
                        let recv_markers: Vec<String> = pair_index
                            .buckets()
                            .filter(|((_, direction), _)| {
                                *direction == crate::correlation_markers::MarkerDirection::Recv
                            })
                            .flat_map(|((boundary, _), events)| {
                                events.iter().map(move |e| {
                                    format!(
                                        "{boundary}@{}:{} step {} in {}",
                                        e.source_path, e.source_line, e.step_id, e.recording_id
                                    )
                                })
                            })
                            .collect();
                        // Deliberately on stderr, not just the log file:
                        // this is the diagnostic an operator needs when a
                        // cross-process chain mysteriously stops, and the
                        // log file lives under a per-run temp dir that is
                        // awkward to find after the fact. Only reachable
                        // for multi-recording sessions, so it does not
                        // add noise to ordinary single-trace debugging.
                        log::info!(
                            "cross-process origin: no boundary crossed. chain tail {tail}; \
                             receive markers visible: [{}]",
                            recv_markers.join(", ")
                        );
                    }
                    other => {
                        debug!(
                            "cross-process origin: outcome {other:?} across {} span(s)",
                            chain.cross_process_spans.len()
                        );
                    }
                }
                Ok(chain)
            }
            Err(err) => Err(err),
        }
    };

    // Step 4 — respond through the owning trace's handler.
    let handler = session
        .handler_for_slot_mut(slot)
        .ok_or_else(|| -> Box<dyn Error> { "origin-chain router: handler lookup failed".into() })?;
    handler.respond_origin_chain(req, composed, sender)
}

fn default_live_recording_dir(program: &Path, thread_name: &str) -> PathBuf {
    let program_name = program
        .file_stem()
        .and_then(|name| name.to_str())
        .filter(|name| !name.is_empty())
        .unwrap_or("program");
    std::env::temp_dir().join(format!(
        "codetracer-live-{}-{}-{}",
        std::process::id(),
        thread_name,
        program_name
    ))
}

struct LiveProgramSetup {
    program: PathBuf,
    program_args: Vec<String>,
    cwd: Option<PathBuf>,
    live_recording_dir: Option<PathBuf>,
}

fn setup_live_program(
    live_setup: LiveProgramSetup,
    recreator_exe: &Path,
    sender: Sender<DapMessage>,
    for_launch: bool,
    thread_name: &str,
    rename_list_path: Option<&Path>,
    host_reads: HostSourceReads,
) -> Result<Handler, Box<dyn Error>> {
    let live_recording_dir = live_setup
        .live_recording_dir
        .unwrap_or_else(|| default_live_recording_dir(&live_setup.program, thread_name));
    info!(
        "run setup_live_program() for {} with sink {}",
        live_setup.program.display(),
        live_recording_dir.display()
    );
    std::fs::create_dir_all(&live_recording_dir)?;
    let db = Db::new(&PathBuf::from(""));
    let ct_rr_args = RecreatorArgs {
        worker_exe: PathBuf::from(recreator_exe),
        rr_trace_folder: live_recording_dir.clone(),
        name: thread_name.to_string(),
        live_program: Some(live_setup.program),
        live_program_args: live_setup.program_args,
        live_cwd: live_setup.cwd,
        live_recording_dir: Some(live_recording_dir.clone()),
        recording_id: String::new(),
    };
    info!("live ct_rr_args {:?}", ct_rr_args);
    // The launch's source-reading rule, as for a recording: the program's
    // sources are read from this host only when the client allowed it.
    let reader: Arc<dyn TraceReader> = Arc::new(crate::in_memory_trace_reader::InMemoryTraceReader::new(db));
    let mut handler = Handler::construct_with_reader_and_source_access(
        TraceKind::Recreator,
        ct_rr_args,
        reader,
        false,
        SourceAccess {
            host_reads,
            ..SourceAccess::default()
        },
    );
    // RS-M2 — remember the recording directory so
    // `ct/load-request-spans` can find the container (and any
    // pre-cutover sidecar beside it).  Stores a path only: the
    // span stream is deliberately not read at trace-open time.
    handler.set_trace_folder(&live_recording_dir);
    handler.load_macro_sourcemaps(&live_recording_dir);
    // P3 — load Source Map V3 indexes for every recorded source.
    handler.load_sourcemaps(&live_recording_dir);
    // §P5 — user-provided variable rename list.
    handler.load_rename_list(&live_recording_dir, rename_list_path);
    if for_launch {
        handler.run_to_entry(dap::Request::default(), None, sender)?;
    }
    handler.initialized = true;
    Ok(handler)
}

/// Browser/WASM-specific setup path that reads trace data from the in-memory
/// VFS instead of the real filesystem.
///
/// In the browser WASM build, the `.ct` CTFS container is pushed into the VFS
/// via `vfs_write_file` from JavaScript before any DAP messages arrive. CTFS
/// is the only supported materialized-trace format — legacy
/// `trace_metadata.json` + `trace.bin` / `trace.json` sidecar layouts are no
/// longer accepted.
///
/// MCR (live recording) traces are detected here via the `meta.dat`
/// `FlagHasMcrFields` bit and rejected with a loud, actionable error.
/// They require an MCR-aware replay engine: the native `setup` path
/// forwards them to the `ct-native-replay` subprocess, but the WASM
/// browser-replay client cannot fork and the in-process emulator is not
/// yet wired into this build (tracked separately under
/// `Browser-Replay.status.org §F5a`). Returning an explicit error here
/// is preferable to letting `CTFSTraceReader::from_bytes` succeed with
/// zero materialised events, which would surface to users as a silent
/// "empty trace" regression.
#[cfg(feature = "browser-transport")]
pub fn setup_from_vfs(
    trace_folder: &str,
    trace_file: &str,
    raw_diff_index: Option<String>,
    restore_location: Option<Location>,
    sender: Sender<DapMessage>,
    for_launch: bool,
    thread_name: &str,
) -> Result<Handler, Box<dyn Error>> {
    info!("setup_from_vfs: folder={trace_folder:?}, file={trace_file:?}");

    // Resolve the effective trace file path within the VFS.
    // The VFS uses forward-slash virtual paths (no OS path separators).
    let join_vfs = |folder: &str, file: &str| -> String {
        if folder.is_empty() {
            file.to_string()
        } else {
            format!("{}/{}", folder.trim_end_matches('/'), file)
        }
    };

    let trace_vfs_path = join_vfs(trace_folder, trace_file);

    // Try every candidate VFS path that could contain the .ct payload:
    //   - `trace_folder` itself when JS pushes the container under the
    //     folder name (e.g. "recording.ct").
    //   - `trace_folder/trace_file` when both are passed.
    let ctfs_candidates = [trace_folder.to_string(), trace_vfs_path];
    for candidate in &ctfs_candidates {
        if !crate::vfs::vfs_exists(candidate) {
            continue;
        }
        let bytes = match crate::vfs::vfs_read(candidate) {
            Some(b) => b,
            None => continue,
        };
        // Check CTFS magic: [C0 DE 72 AC E2]
        if bytes.len() >= 5 && bytes[..5] == [0xC0, 0xDE, 0x72, 0xAC, 0xE2] {
            info!("setup_from_vfs: detected CTFS container at VFS path {candidate:?}");

            // Probe the CTFS container for an MCR live-recording trace.
            // MCR traces declare `FlagHasMcrFields` in `meta.dat` and do
            // NOT ship a materialised events/steps DB — instead they
            // carry per-thread checkpoint streams the in-process Nim
            // emulator can replay. We route those through
            // `EmulatorReplaySession` (F5c-1/2/3); only materialised
            // (non-MCR) traces fall through to the DB-backed
            // `CTFSTraceReader::from_bytes` code path below.
            //
            // Cost note: parsing the meta.dat header is O(meta.dat size)
            // — a few hundred bytes for typical traces — so this adds
            // negligible startup overhead for the materialised-DB code
            // path that flows through immediately afterwards.
            match CtfsReader::from_bytes(bytes.clone()) {
                Ok(mut probe) => {
                    if is_mcr_ctfs_container(&mut probe) {
                        info!("setup_from_vfs: MCR-bearing CTFS at {candidate:?} — routing to EmulatorReplaySession");
                        let emulator =
                            crate::emulator_session::EmulatorReplaySession::new_from_ctfs_bytes(bytes.clone())?;
                        // The emulator owns its own state machine; the
                        // Handler's `reader` field is only consulted by
                        // code paths that key off
                        // `TraceKind::Materialized`, so an empty
                        // `InMemoryTraceReader` is a safe placeholder.
                        let placeholder_reader: Arc<dyn TraceReader> =
                            Arc::new(crate::in_memory_trace_reader::InMemoryTraceReader::new(
                                crate::db::Db::new(&PathBuf::from("")),
                            ));
                        let mut handler = Handler::construct_with_replay(
                            TraceKind::Emulator,
                            RecreatorArgs {
                                name: thread_name.to_string(),
                                ..RecreatorArgs::default()
                            },
                            placeholder_reader,
                            Box::new(emulator),
                            false,
                        );
                        handler.raw_diff_index = raw_diff_index;
                        if for_launch {
                            handler.run_to_entry(dap::Request::default(), restore_location, sender)?;
                        }
                        handler.initialized = true;
                        return Ok(handler);
                    }
                }
                Err(e) => {
                    info!(
                        "setup_from_vfs: CTFS probe failed for {candidate:?}: {e} \
                         — passing through to CTFSTraceReader for a typed error"
                    );
                }
            }

            let origin_metadata_decoder = load_materialized_origin_metadata_decoder_from_bytes(bytes.clone());
            let bundled_source_bytes = bytes.clone();
            match CTFSTraceReader::from_bytes(bytes) {
                Ok(ctfs_reader) => {
                    info!(
                        "CTFS trace loaded from VFS: {} steps, {} calls, {} events",
                        ctfs_reader.step_count(),
                        ctfs_reader.call_count(),
                        ctfs_reader.event_count(),
                    );
                    let reader: Arc<dyn TraceReader> = Arc::new(ctfs_reader);
                    let mut handler = Handler::construct_with_reader(
                        TraceKind::Materialized,
                        RecreatorArgs {
                            name: thread_name.to_string(),
                            ..RecreatorArgs::default()
                        },
                        reader,
                        false,
                    );
                    if let Some(decoder) = origin_metadata_decoder {
                        handler.install_materialized_origin_metadata_decoder(decoder);
                    }
                    // §5.2 — the browser counterpart of the `load_bundled_sources`
                    // call the native `setup()` makes. That function is filesystem
                    // -bound end to end (see its doc comment) and calling it here
                    // would be three no-ops in a row; this reads the same kind-0
                    // srcviews out of the container bytes we already hold and
                    // writes them into the VFS, so a container that ships its own
                    // sources is reachable in a browser too. Additive: a trace with
                    // no srcviews leaves `bundled_sources_root` `None` and every
                    // source read takes the path it took before.
                    handler.load_bundled_sources_from_vfs(candidate, bundled_source_bytes);
                    handler.raw_diff_index = raw_diff_index;
                    if for_launch {
                        handler.run_to_entry(dap::Request::default(), restore_location, sender)?;
                    }
                    handler.initialized = true;
                    return Ok(handler);
                }
                Err(e) => {
                    info!("CTFS from_bytes failed for VFS path {candidate:?}: {e}");
                    return Err(format!("CTFS from_bytes failed for {candidate:?}: {e}").into());
                }
            }
        }
    }

    // A `trace.json` is test-oracle output from the pure Python and Ruby
    // recorders, never a recording; refuse it by name rather than with the
    // generic "nothing found" below.
    for candidate in [
        join_vfs(trace_folder, trace_file),
        join_vfs(trace_folder, crate::materialized_source::TEST_ORACLE_TRACE_FILE),
    ] {
        let is_oracle = candidate.rsplit('/').next() == Some(crate::materialized_source::TEST_ORACLE_TRACE_FILE);
        if is_oracle && crate::vfs::vfs_exists(&candidate) {
            return Err(crate::materialized_source::test_oracle_refusal(&candidate).into());
        }
    }

    Err("setup_from_vfs: no CTFS (.ct) container found in VFS".into())
}

/// Returns true when `dir` itself is an `rr` trace directory (for
/// example, a `session.toml` entry pointing straight at `./nimbus/rr`
/// rather than its parent folder).
fn is_direct_rr_trace_dir(dir: &Path) -> bool {
    if !dir.is_dir() {
        return false;
    }
    (dir.join("version").is_file() && dir.join("events").is_file()) || dir.join("latest-trace").exists()
}

/// Returns true when `path` begins with the 5-byte CTFS magic header
/// (`C0 DE 72 AC E2`).
fn has_ctfs_magic(path: &Path) -> bool {
    use std::io::Read;
    let Ok(mut file) = std::fs::File::open(path) else {
        return false;
    };
    let mut magic = [0u8; 5];
    file.read_exact(&mut magic).is_ok() && magic == [0xC0, 0xDE, 0x72, 0xAC, 0xE2]
}

fn resolve_replay_trace_path(trace_folder: &Path, trace_file: &Path) -> Option<PathBuf> {
    // MCR traces: if trace_folder itself is a .ct file, use it directly.
    // The ct-dap-client test runner passes the .ct file path as trace_folder
    // for MCR traces. ct-native-replay detects .ct files and routes them to
    // the MCR debugserver.
    if trace_folder.is_file()
        && trace_folder
            .extension()
            .is_some_and(|ext| ext == std::ffi::OsStr::new("ct"))
    {
        return Some(trace_folder.to_path_buf());
    }

    // Legacy rr trace: a directory `rr/` inside the trace folder means this
    // was produced by `ct-native-replay record` (no --backend mcr). Since
    // M-REC-1.5/M-REC-11 the recorder now drops a CTFS metadata sidecar
    // (`trace.ct`) into the same folder; that file carries only the recording
    // manifest, NOT the recorder streams the MCR debugserver expects.  If we
    // routed such a folder through the `.ct` branch below, ct-native-replay
    // would treat the sidecar as an MCR container, spawn the MCR debugserver,
    // and immediately fail with `ct-mcr binary not found`. We therefore check
    // for the rr subdirectory first and prefer it whenever it exists — MCR
    // recordings never produce a sibling `rr/` directory, so this disambiguates
    // safely without affecting genuine MCR traces.
    let legacy_rr_path = trace_folder.join("rr");
    if legacy_rr_path.is_dir() {
        return Some(legacy_rr_path);
    }

    // Direct rr recording directory (e.g. `path = "./nimbus/rr"` in
    // `session.toml`). Checked before scanning for `.ct`/`.run` files.
    if is_direct_rr_trace_dir(trace_folder) {
        return Some(trace_folder.to_path_buf());
    }

    let explicit_trace_path = trace_folder.join(trace_file);

    // MCR traces in a directory: check if trace_file resolves to a .ct file
    if explicit_trace_path
        .extension()
        .is_some_and(|ext| ext == std::ffi::OsStr::new("ct"))
        && explicit_trace_path.exists()
    {
        return Some(explicit_trace_path);
    }

    if explicit_trace_path
        .extension()
        .is_some_and(|ext| ext == std::ffi::OsStr::new("run"))
        && explicit_trace_path.exists()
    {
        return Some(explicit_trace_path);
    }

    // Windows TTD recordings produced via `ct record` may not pass an explicit
    // `trace_file` launch argument. In that case, discover a `.run` file in the
    // trace folder and route replay through the worker path.
    if let Ok(entries) = std::fs::read_dir(trace_folder) {
        let mut newest_run: Option<(std::time::SystemTime, PathBuf)> = None;
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().is_none_or(|ext| ext != std::ffi::OsStr::new("run")) {
                continue;
            }
            let modified = entry
                .metadata()
                .ok()
                .and_then(|meta| meta.modified().ok())
                .unwrap_or(std::time::SystemTime::UNIX_EPOCH);
            if newest_run.as_ref().is_none_or(|(current, _)| modified > *current) {
                newest_run = Some((modified, path));
            }
        }
        if let Some((_, path)) = newest_run {
            return Some(path);
        }
    }

    // MCR recordings placed in a directory (e.g. `path = "./nethermind-mcr"`
    // in `session.toml` with no explicit `trace_file` and no `rr/` subdir):
    // discover a native MCR `.ct` container in `trace_folder`.
    if trace_folder.is_dir()
        && trace_file.as_os_str().is_empty()
        && let Some(ct_path) = find_ct_file_in_dir(trace_folder)
        && has_ctfs_magic(&ct_path)
        && !is_codetracer_ctfs_file(&ct_path)
    {
        return Some(ct_path);
    }

    if legacy_rr_path.exists() {
        Some(legacy_rr_path)
    } else {
        None
    }
}

/// Check whether `path` is a CTFS binary container by reading the first
/// 5 bytes and comparing against the CTFS magic: `[C0 DE 72 AC E2]`.
///
/// Returns `false` for non-existent files, files smaller than 5 bytes,
/// or any I/O error.  This is intentionally a quick check (no full parse)
/// so it can be used as a cheap format-detection gate before attempting
/// the more expensive `CTFSTraceReader::open`.
/// Find the first `.ct` file in a directory, if any.
///
/// The shell recorder (and potentially other recorders using the Nim CTFS
/// writer) names the `.ct` file after the recorded program rather than using
/// a fixed name like `trace.ct`. This helper scans the directory for any file
/// with a `.ct` extension so the auto-detect logic can find it regardless of
/// the naming convention used by the recorder.
fn find_ct_file_in_dir(dir: &Path) -> Option<PathBuf> {
    let entries = std::fs::read_dir(dir).ok()?;
    let mut subdirs = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_file() {
            if path.extension().is_some_and(|ext| ext == "ct") {
                return Some(path);
            }
        } else if path.is_dir()
            && path
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|name| !name.starts_with('.'))
        {
            subdirs.push(path);
        }
    }
    for subdir in subdirs {
        if let Ok(entries) = std::fs::read_dir(&subdir) {
            for entry in entries.flatten() {
                let path = entry.path();
                if path.extension().is_some_and(|ext| ext == "ct") && path.is_file() {
                    return Some(path);
                }
            }
        }
    }
    None
}

fn legacy_materialized_trace_file_in_dir(dir: &Path) -> Option<PathBuf> {
    let candidate = dir.join(crate::materialized_source::LEGACY_BINARY_TRACE_FILE);
    candidate.is_file().then_some(candidate)
}

/// Pick the file a launch of `folder` opens.  Test-oracle output is picked
/// too, last, so that `setup` refuses it by name rather than reporting a
/// missing `trace.ct`.
fn auto_detect_materialized_trace_file(folder: &Path) -> Option<PathBuf> {
    find_ct_file_in_dir(folder)
        .or_else(|| legacy_materialized_trace_file_in_dir(folder))
        .or_else(|| {
            let oracle = folder.join(crate::materialized_source::TEST_ORACLE_TRACE_FILE);
            oracle.is_file().then_some(oracle)
        })
}

/// Whether the launch names a file `setup` handles without a replay worker:
/// a legacy `trace.bin`, or test-oracle output, which `setup` refuses.
fn is_legacy_materialized_trace(folder: &Path, trace_file: &Path) -> bool {
    let handled = |name: &str| {
        name == crate::materialized_source::LEGACY_BINARY_TRACE_FILE
            || name == crate::materialized_source::TEST_ORACLE_TRACE_FILE
    };
    if folder.is_file() {
        return folder.file_name().and_then(|name| name.to_str()).is_some_and(handled);
    }

    let trace_path = folder.join(trace_file);
    trace_path.is_file()
        && trace_path
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(handled)
}

/// Determine whether the trace in `folder` is a DB-based trace (JavaScript,
/// Python, Ruby, etc.) that does NOT require an rr replay worker.
///
/// Most materialized traces are CTFS containers, but a few checked-in legacy
/// fixtures still use a `trace.bin` event stream, and test-oracle
/// `trace.json` output must reach `setup`'s refusal.  Detect both so neither
/// path incorrectly starts an rr replay worker.
///
/// For CTFS, this reduces to detecting whether the folder (or the resolved
/// trace file) is a CodeTracer DB CTFS container with materialized contents
/// (`steps.dat`).
/// Native MCR traces also use CTFS magic but their stream layout is handled
/// by ct-native-replay; `is_codetracer_ctfs_file` distinguishes the two by
/// looking for the DB stream files inside the container.
///
/// This check prevents `resolve_recreator_exe` from auto-discovering
/// `ct-native-replay` on PATH for DB traces, which would cause the rr replay
/// worker to start and fail.
fn is_db_trace(folder: &Path, trace_file: &Path) -> bool {
    if folder.is_file() && is_codetracer_ctfs_file(folder) {
        return true;
    }
    let trace_path = folder.join(trace_file);
    if trace_path.exists() && is_codetracer_ctfs_file(&trace_path) {
        return true;
    }
    is_legacy_materialized_trace(folder, trace_file)
}

/// Refuse, naming both versions, a file that is a CTFS container of a
/// version this backend does not read. Version bytes 0 and 1 are not
/// containers: the legacy `runtime_tracing` binary shares the magic with
/// version 0.
/// The refusal is returned as a TYPED [`ContainerVersionRefusal`] and not as a
/// `String`, because the type is what carries it the rest of the way to the
/// user. `launch_failure_text` renders anything it cannot downcast with
/// `{err:?}`, which turns this sentence into an escaped Rust literal; and the
/// front-ends' handshakes need to be able to tell a stated refusal from an
/// engine that went quiet, which they do by the event this error's `Display`
/// ends up on. Returning a string here left both of those broken while the
/// diagnosis itself was already correct — the engine knew, and said so only to
/// its own log.
fn refuse_unreadable_ctfs_version(path: &Path) -> Result<(), ContainerVersionRefusal> {
    use std::io::Read;
    let mut header = [0u8; 6];
    let Ok(mut file) = std::fs::File::open(path) else {
        return Ok(());
    };
    if file.read_exact(&mut header).is_err() || header[..5] != [0xC0, 0xDE, 0x72, 0xAC, 0xE2] {
        return Ok(());
    }
    match header[5] {
        0 | 1 => Ok(()),
        version => crate::ctfs_trace_reader::ctfs_container::check_container_version(version).map_err(|e| {
            warn!("refusing {}: {e}", path.display());
            ContainerVersionRefusal {
                container: path.to_path_buf(),
                reader_refusal: e.to_string(),
            }
        }),
    }
}

/// Refuse, with the reader's own sentence, a DB-trace container whose
/// `meta.dat` carries a schema version this backend does not read
/// (`codetracer-trace-format-spec/internal-files.md` § "Version History":
/// "Readers refuse every other version, naming it").
///
/// `refuse_unreadable_ctfs_version` answers off the CONTAINER header, so a
/// container at a readable version passes it whatever its `meta.dat` says. A
/// recorder linked against the previous trace writer produces exactly that:
/// a version-5 container holding a version-6 `meta.dat`. `CTFSTraceReader::open`
/// refuses it, but `setup` treats an open failure as "not a materialised
/// trace" and falls through to the replay-worker path, which tried the DB
/// trace as an rr recording and reported `worker start FAILED: … NotFound`
/// — naming neither the version nor the remedy.
///
/// Only the version is refused here, and as the typed
/// [`ContainerVersionRefusal`] so `launch_failure_text` delivers the sentence
/// rather than its debug rendering: it is the one open failure whose remedy
/// is known (re-record) and that is not corruption. Every other `meta.dat`
/// problem (missing, short, bad magic, unknown flags) is left to the reader,
/// which reports it from the open itself. The version is read by the same
/// parser the reader uses, so the two cannot disagree about which versions
/// are readable.
///
/// A `meta.dat` that declares MCR fields belongs to the replay-worker path
/// and is not refused here: a native recording's version is that path's to
/// judge. The flag word sits at bytes 6..8 in every schema version, so it
/// can be read from a header the parser refuses.
fn refuse_unreadable_meta_dat_version(path: &Path) -> Result<(), ContainerVersionRefusal> {
    use crate::ctfs_trace_reader::meta_dat::{FLAG_HAS_MCR_FIELDS, MetaDatError, parse_meta_dat};
    let Ok(mut ctfs) = CtfsReader::open(path) else {
        return Ok(());
    };
    let Ok(bytes) = ctfs.read_file("meta.dat") else {
        return Ok(());
    };
    match parse_meta_dat(&bytes) {
        Err(e @ MetaDatError::UnsupportedVersion(_)) => {
            let flags = bytes.get(6..8).map_or(0, |f| u16::from_le_bytes([f[0], f[1]]));
            if flags & FLAG_HAS_MCR_FIELDS != 0 {
                return Ok(());
            }
            warn!("refusing {}: {e}", path.display());
            Err(ContainerVersionRefusal {
                container: path.to_path_buf(),
                reader_refusal: e.to_string(),
            })
        }
        _ => Ok(()),
    }
}

/// Classify a CTFS container as a DB (materialized) trace this backend can
/// serve: one that carries `steps.dat`, the split-stream format every recorder
/// writes, and is not a native MCR recording.
///
/// A container carrying a member that is not part of the trace format
/// (`events.log`, `events.fmt`) is classified as a DB trace too, whatever else
/// it carries: `CTFSTraceReader::open` refuses it, naming the member, which is
/// the answer the user needs.
fn is_codetracer_ctfs_file(path: &Path) -> bool {
    let Ok(mut reader) = CtfsReader::open(path) else {
        return false;
    };
    if crate::ctfs_trace_reader::retired_members::refuse_retired_members(&reader).is_err() {
        return true;
    }
    if is_mcr_ctfs_container(&mut reader) {
        return false;
    }
    reader.has_file("steps.dat")
}

/// Find the single CTFS container inside a trace *directory*.
///
/// Several recorders emit a bundle rather than a bare file: a directory
/// holding `<program>.ct` alongside a `files/` copy of the recorded
/// sources. Users — and `session.toml` manifests — naturally name the
/// directory, so the loader has to look inside it.
///
/// Only an unambiguous match counts. A directory containing several
/// containers is a multi-thread native bundle, which belongs to the
/// replay-worker path further down; picking one arbitrarily would load a
/// fragment of a recording and present it as the whole thing.
fn find_ctfs_container_in_dir(dir: &Path) -> Option<PathBuf> {
    if !dir.is_dir() {
        return None;
    }
    let mut found: Option<PathBuf> = None;
    for entry in std::fs::read_dir(dir).ok()? {
        let Ok(entry) = entry else { continue };
        let path = entry.path();
        if !path.is_file() || path.extension().is_none_or(|ext| ext != "ct") {
            continue;
        }
        if !is_codetracer_ctfs_file(&path) {
            continue;
        }
        if found.is_some() {
            // Ambiguous — leave it to the replay-worker path.
            return None;
        }
        found = Some(path);
    }
    found
}

fn load_materialized_origin_metadata_decoder_from_path(
    path: &Path,
) -> Option<crate::origin_metadata_indexer::OriginMetadataDecoder> {
    let mut ctfs = CtfsReader::open(path).ok()?;
    load_materialized_origin_metadata_decoder(&mut ctfs)
}

fn load_materialized_origin_metadata_decoder_from_bytes(
    bytes: Vec<u8>,
) -> Option<crate::origin_metadata_indexer::OriginMetadataDecoder> {
    let mut ctfs = CtfsReader::from_bytes(bytes).ok()?;
    load_materialized_origin_metadata_decoder(&mut ctfs)
}

fn load_materialized_origin_metadata_decoder(
    ctfs: &mut CtfsReader,
) -> Option<crate::origin_metadata_indexer::OriginMetadataDecoder> {
    let originmeta_bytes = ctfs
        .read_file(crate::origin_metadata_indexer::CTFS_ORIGINMETA_FILE)
        .ok()?;
    let source_exprs_bytes = match ctfs.read_file(crate::origin_metadata_indexer::CTFS_SOURCE_EXPRS_FILE) {
        Ok(bytes) => bytes,
        Err(e) => {
            warn!(
                "materialized trace has {} but not {}: {e}",
                crate::origin_metadata_indexer::CTFS_ORIGINMETA_FILE,
                crate::origin_metadata_indexer::CTFS_SOURCE_EXPRS_FILE
            );
            return None;
        }
    };
    match crate::origin_metadata_indexer::OriginMetadataDecoder::load(&originmeta_bytes, &source_exprs_bytes) {
        Some(decoder) => Some(decoder),
        None => {
            warn!(
                "could not parse materialized {} / {}; falling back to source classifier",
                crate::origin_metadata_indexer::CTFS_ORIGINMETA_FILE,
                crate::origin_metadata_indexer::CTFS_SOURCE_EXPRS_FILE
            );
            None
        }
    }
}

/// Returns true if the CTFS container contains a `meta.dat` declaring
/// MCR fields (`FlagHasMcrFields = 0x1`). Such traces require the
/// MCR-native replay engine and cannot be served by the materialized
/// DB-trace reader.
///
/// The native `dap_server::setup` path falls back to the
/// `ct-native-replay` subprocess for MCR traces. The WASM
/// `setup_from_vfs` path errors loudly because browsers cannot fork and
/// the in-process emulator is not yet wired into this build (see
/// `Browser-Replay.status.org §F5a`).
///
/// This helper is intentionally tolerant of containers without a
/// `meta.dat` (legacy materialised traces): a missing or unparseable
/// `meta.dat` is treated as "not classifiable as MCR" rather than an
/// error so the caller can fall through to its normal open path.
fn is_mcr_ctfs_container(ctfs: &mut CtfsReader) -> bool {
    // The binary `meta.dat` carries an explicit `FLAG_HAS_MCR_FIELDS`
    // bit. Legacy `meta.json` sidecars are no longer supported.
    if let Ok(bytes) = ctfs.read_file("meta.dat")
        && let Ok(meta) = crate::ctfs_trace_reader::meta_dat::parse_meta_dat(&bytes)
    {
        return meta.mcr.is_some();
    }
    false
}

fn patch_message_seq(message: &DapMessage, seq: i64) -> DapMessage {
    match message {
        DapMessage::Request(r) => {
            let mut r_with_seq = r.clone();
            r_with_seq.base.seq = seq;
            DapMessage::Request(r_with_seq)
        }
        DapMessage::Response(r) => {
            let mut r_with_seq = r.clone();
            r_with_seq.base.seq = seq;
            DapMessage::Response(r_with_seq)
        }
        DapMessage::Event(e) => {
            let mut e_with_seq = e.clone();
            e_with_seq.base.seq = seq;
            DapMessage::Event(e_with_seq)
        }
    }
}

#[derive(Debug, Clone)]
struct CtDapError {
    message: String,
}

impl CtDapError {
    pub fn new(message: &str) -> Self {
        CtDapError {
            message: message.to_string(),
        }
    }
}

impl fmt::Display for CtDapError {
    fn fmt(&self, formatter: &mut fmt::Formatter) -> fmt::Result {
        write!(formatter, "Ct dap error: {}", self.message)
    }
}

type IsReverseAction = bool;

/// The DAP commands of the eight core stepping motions, and the
/// `(Action, reverse)` pair each one runs.
///
/// The motions form a 2 x 4 matrix, Direction x Depth rule (codetracer-pm
/// `spec/GUI/Debugging-Features/Debugger-Controls.md`, "Core Stepping
/// Motion Semantics", DM-REQ1). From a stop at call depth `d`:
///
/// * **Step Over** — `next` → `(Next, false)`: forward to the first step at
///   depth <= d on a distinct line (or another frame/path), so the steps of
///   a callee are passed over.
/// * **Reverse Step Over** — `stepBack` → `(Next, true)`: the same rule,
///   backward.
/// * **Step Into** — `stepIn` → `(StepIn, false)`: forward one logical source
///   step at any depth, entering a call made on this line.
/// * **Reverse Step Into** — `ct/reverseStepIn` → `(StepIn, true)`: backward
///   one logical source step at any depth. Right after a return that is the
///   returned call's LAST step, so it enters that call.
/// * **Step Out** — `stepOut` → `(StepOut, false)`: forward to the first step
///   at depth < d, the caller right after the return.
/// * **Reverse Step Out** — `ct/reverseStepOut` → `(StepOut, true)`: backward
///   to the first step at depth < d, the caller's call site.
/// * **Continue** — `continue` → `(Continue, false)`: forward to the next
///   breakpoint/watchpoint hit, else the end of the trace.
/// * **Reverse Continue** — `reverseContinue` → `(Continue, true)`: backward
///   to the previous hit, else the start of the trace.
///
/// In a recording with source positions, records without one (markers) are
/// no stops for the step motions (`trace_reader::motion_may_stop_on`). If no
/// step in the motion's direction meets its rule, the motion ends at the last
/// step that way that a motion may stop on: Step Out of the outermost frame
/// runs to the end, and Step Over a call that never returns ends inside it.
/// From that boundary a motion keeps its position; both are reported
/// (`Handler::notify_record_limits`).
///
/// `next`, `stepBack`, `stepIn` and `stepOut` are intercepted earlier in
/// [`handle_request`] (granularity, formatted views, native instruction
/// motions); every other arm reaches `Handler::step` through here. The
/// intercepted ones end in the same `Handler` motions, except under an active
/// formatted view, whose walks follow the same depth rules on formatted lines.
fn dap_command_to_step_action(command: &str) -> Result<(Action, IsReverseAction), CtDapError> {
    match command {
        "stepIn" => Ok((Action::StepIn, false)),
        "stepOut" => Ok((Action::StepOut, false)),
        "next" => Ok((Action::Next, false)),
        "continue" => Ok((Action::Continue, false)),
        "stepBack" => Ok((Action::Next, true)),
        "reverseContinue" => Ok((Action::Continue, true)),
        // custom for codetracer
        "ct/reverseStepIn" => Ok((Action::StepIn, true)),
        "ct/reverseStepOut" => Ok((Action::StepOut, true)),
        _ => Err(CtDapError::new(&format!("not a recognized dap step action: {command}"))),
    }
}

/// The DAP command dispatch.
///
/// `pub` so integration tests can assert which commands this backend
/// actually dispatches, rather than inferring it.  That distinction is
/// not academic: `setDataBreakpoints` had no arm here for the whole
/// life of the watchpoint feature, and the only thing that noticed was
/// a user whose `continue_forward()` ran off the end of the trace.
pub fn handle_request(
    handler: &mut Handler,
    req: dap::Request,
    sender: Sender<DapMessage>,
) -> Result<(), Box<dyn Error>> {
    // Native instruction motions bypass source/formatted-line stepping.
    // The same capability is published with the engine's stops; sessions
    // without native instruction history retain their existing line fallback.
    let instruction_action = match req.command.as_str() {
        "next" => Some((Action::NextI, false)),
        "stepIn" => Some((Action::StepI, false)),
        "stepBack" => Some((Action::NextI, true)),
        "ct/reverseStepIn" => Some((Action::StepI, true)),
        _ => None,
    };
    if req
        .arguments
        .get("granularity")
        .and_then(Value::as_str)
        .is_some_and(|g| g.eq_ignore_ascii_case("instruction"))
        && let Some((action, reverse)) = instruction_action
        && handler.replay.supports_instruction_stepping()
    {
        return handler.step(req, StepArg::new(action, reverse), sender);
    }
    match req.command.as_str() {
        "scopes" => handler.scopes(
            req.clone(),
            req.load_args::<dap_types::ScopesArguments>()?,
            sender.clone(),
        )?,
        "threads" => handler.threads(req.clone(), sender.clone())?,
        // DAP `source` — CTUI-4. Until this arm existed the request fell
        // through to `dap_command_to_step_action` and was answered
        // `command source not supported here`, so no front-end could obtain
        // source text through DAP at all; the desktop only worked because
        // Electron reads the file itself. See `Handler::source`.
        "source" => handler.source(
            req.clone(),
            req.load_args::<crate::dap_ext::SourceArgumentsExt>()?,
            sender.clone(),
        )?,
        "stackTrace" => handler.stack_trace(
            req.clone(),
            req.load_args::<dap_types::StackTraceArguments>()?,
            sender.clone(),
        )?,
        "variables" => handler.variables(
            req.clone(),
            req.load_args::<dap_types::VariablesArguments>()?,
            sender.clone(),
        )?,
        "restart" => handler.run_to_entry_request(req.clone(), sender.clone())?,
        "setBreakpoints" => handler.set_breakpoints(
            req.clone(),
            req.load_args::<dap_types::SetBreakpointsArguments>()?,
            sender.clone(),
        )?,
        // Data breakpoints (watchpoints).  These two arms are the
        // whole reason `Trace.add_watchpoint` can work at all: before
        // they existed the command fell through to
        // `dap_command_to_step_action` and came back as the free-text
        // `command setDataBreakpoints not supported here`, while the
        // daemon's mock backend — the only implementation in the tree
        // — answered `verified: true` for everything.  See
        // `ct_data_breakpoints` for what a data breakpoint means over
        // a recording and what it genuinely cannot mean.
        "setDataBreakpoints" => handler.set_data_breakpoints(
            req.clone(),
            req.load_args::<dap_types::SetDataBreakpointsArguments>()?,
            sender.clone(),
        )?,
        "dataBreakpointInfo" => handler.data_breakpoint_info(
            req.clone(),
            req.load_args::<dap_types::DataBreakpointInfoArguments>()?,
            sender.clone(),
        )?,
        "ct/load-locals" => {
            handler.load_locals(req.clone(), req.load_args::<CtLoadLocalsArguments>()?, sender.clone())?
        }
        "ct/update-table" => handler.update_table(req.clone(), req.load_args::<UpdateTableArgs>()?, sender.clone())?,
        "ct/event-load" => handler.event_load(req.clone(), sender.clone())?,
        "ct/load-terminal" => handler.load_terminal(req.clone(), sender.clone())?,
        "ct/load-terminal-lines" => handler.load_terminal_lines(req.clone(), sender.clone())?,
        "ct/collapse-calls" => {
            handler.collapse_calls(req.clone(), req.load_args::<CollapseCallsArgs>()?, sender.clone())?
        }
        "ct/expand-calls" => {
            handler.expand_calls(req.clone(), req.load_args::<CollapseCallsArgs>()?, sender.clone())?
        }
        // NOT `req.load_args::<Location>()`. `Location` is `#[serde(default)]`
        // at container level, so that call succeeds on ANY JSON object and
        // hands the handler a zeroed location — `rr_ticks == 0`, which
        // `location_jump` seeks to as step 0 while the response says
        // `success`. See `task::location_from_jump_arguments` for the full
        // account (codetracer#698).
        "ct/calltrace-jump" => handler.calltrace_jump(
            req.clone(),
            task::location_from_jump_arguments(&req.command, &req.arguments)?,
            sender.clone(),
        )?,
        "ct/event-jump" => handler.event_jump(req.clone(), req.load_args::<ProgramEvent>()?, sender.clone())?,
        "ct/load-history" => handler.load_history(req.clone(), req.load_args::<LoadHistoryArg>()?, sender.clone())?,
        "ct/load-step-lines" => {
            handler.load_step_lines(req.clone(), req.load_args::<LoadStepLinesArg>()?, sender.clone())?
        }
        // Value Origin Tracking — `ct/originChain` (spec §5.3) and
        // `ct/originSummary` (spec §5.3.2 batch placeholder fill).
        "ct/originChain" => handler.origin_chain(
            req.clone(),
            req.load_args::<crate::task::CtOriginChainArguments>()?,
            sender.clone(),
        )?,
        "ct/originSummary" => handler.origin_summary(
            req.clone(),
            req.load_args::<crate::task::CtOriginSummaryArguments>()?,
            sender.clone(),
        )?,
        // M21 — State Pane settings sub-menu indicator (spec §3.7 +
        // M21 deliverable #4). Returns the active trace's eager-mode
        // class as a string ("on" / "lazy" / "off" / "unavailable").
        "ct/originMode" => handler.origin_mode(req.clone(), sender.clone())?,
        // M25b — Event Log correlation-marker counterpart lookup.
        // Returns the cached counterparts of a `(boundary_id,
        // direction, key_value)` triple via the per-handler pair
        // index. The Event Log surface uses this on a Send marker
        // row's click to render the `→ recv (role:thread)` jump
        // button per spec §5.3.
        "ct/pairIndexLookup" => handler.pair_index_lookup(
            req.clone(),
            req.load_args::<crate::dap_handler::PairIndexLookupArguments>()?,
            sender.clone(),
        )?,
        "ct/sequence-diagram-load" => handler.sequence_diagram_load(req.clone(), sender.clone())?,
        "ct/sequence-diagram-stats" => handler.sequence_diagram_stats(req.clone(), sender.clone())?,
        "ct/sequence-diagram-jump-match" => handler.sequence_diagram_jump_match(req.clone(), sender.clone())?,
        // Same guard, and this is the command the defect was filed against:
        // two of its three callers sent payloads with no field in common with
        // `Location`, and every "Jump back" and every origin-chain hop seek
        // landed on step 0 and reported success.
        "ct/history-jump" => handler.history_jump(
            req.clone(),
            task::location_from_jump_arguments(&req.command, &req.arguments)?,
            sender.clone(),
        )?,
        "ct/load-symbols" => handler.load_symbols(req.clone(), sender.clone())?,
        "ct/load-value-elements" => handler.load_value_elements(
            req.clone(),
            req.load_args::<task::LoadValueElementsArguments>()?,
            sender.clone(),
        )?,
        "ct/load-flow-value-elements" => handler.load_flow_value_elements(
            req.clone(),
            req.load_args::<task::LoadFlowValueElementsArguments>()?,
            sender.clone(),
        )?,
        "ct/search-calltrace" => {
            handler.calltrace_search(req.clone(), req.load_args::<CallSearchArg>()?, sender.clone())?
        }
        "ct/source-line-jump" => {
            handler.source_line_jump(req.clone(), req.load_args::<SourceLocation>()?, sender.clone())?
        }
        "ct/source-call-jump" => {
            handler.source_call_jump(req.clone(), req.load_args::<SourceCallJumpTarget>()?, sender.clone())?
        }
        "ct/goto-ticks" => handler.goto_ticks(req.clone(), req.load_args::<GoToTicksArguments>()?, sender.clone())?,
        "ct/local-step-jump" => {
            handler.local_step_jump(req.clone(), req.load_args::<LocalStepJump>()?, sender.clone())?
        }
        "ct/tracepoint-toggle" => {
            handler.tracepoint_toggle(req.clone(), req.load_args::<TracepointId>()?, sender.clone())?
        }
        "ct/tracepoint-delete" => {
            handler.tracepoint_delete(req.clone(), req.load_args::<TracepointId>()?, sender.clone())?
        }
        "ct/trace-jump" => handler.trace_jump(req.clone(), req.load_args::<ProgramEvent>()?, sender.clone())?,
        "ct/timeline-seek" => {
            let args = req.load_args::<Value>()?;
            let raw_ticks = args
                .get("rrTicks")
                .or_else(|| args.get("ticks"))
                .ok_or("ct/timeline-seek requires rrTicks")?;
            let ticks = if let Some(ticks) = raw_ticks.as_i64() {
                ticks
            } else if let Some(ticks) = raw_ticks.as_u64() {
                i64::try_from(ticks).map_err(|_| "ct/timeline-seek rrTicks does not fit in i64")?
            } else {
                return Err("ct/timeline-seek rrTicks must be an integer".into());
            };
            handler.goto_ticks(req.clone(), GoToTicksArguments { thread_id: 0, ticks }, sender.clone())?
        }
        "ct/load-flow" => handler.load_flow(req.clone(), req.load_args::<CtLoadFlowArguments>()?, sender.clone())?,
        "ct/run-to-entry" => handler.run_to_entry_request(req.clone(), sender.clone())?,
        "ct/mcr-live-step" => handler.mcr_live_step(
            req.clone(),
            req.load_args::<crate::dap_handler::McrLiveStepArguments>()?,
            sender.clone(),
        )?,
        "ct/mcr-get-recording-head" => handler.mcr_get_recording_head(req.clone(), sender.clone())?,
        "ct/mcr-restore-at" | "ct/live-restore-at" => handler.mcr_restore_at(
            req.clone(),
            req.load_args::<crate::dap_handler::McrRestoreAtArguments>()?,
            sender.clone(),
        )?,
        // RS-M2 — HTTP Request Panel: page through the recording's request
        // spans, with method / status-class / URL-substring filters.  Served
        // from the container's `spans.dat` stream when it has one and from a
        // legacy `session_manifest.jsonl` / `codetracer_spans.jsonl` sidecar
        // otherwise, so pre-cutover sessions keep working.  Spec:
        // codetracer-specs/Trace-Files/CTFS-Request-Span-Streams.md
        // §"Reader and Frontend Surface".
        "ct/load-request-spans" => handler.load_request_spans(
            req.clone(),
            // The three arguments are all optional (no filters, no paging is a
            // valid "give me everything" request), so a request with no
            // `arguments` at all must not be an error.  It must not swallow a
            // MALFORMED `arguments` either: that would answer a narrow filtered
            // query with the whole recording and report success.
            req.load_args_or_default::<crate::request_spans::LoadRequestSpansArguments>()?,
            sender.clone(),
        )?,
        // RS-M3 — HTTP Request Panel, live: return only the request spans
        // appended since the client's cursor, and emit them as a
        // `ct/updated-http-requests` event.  The handler holds the span-stream
        // reader across calls so a poll decodes only the chunks the recording
        // gained.  Spec:
        // codetracer-specs/Trace-Files/CTFS-Request-Span-Streams.md
        // §"Reader and Frontend Surface".
        "ct/load-request-spans-since" => handler.load_request_spans_since(
            req.clone(),
            // `cursor` is optional: a first poll with no `arguments` at all is
            // a valid "give me the snapshot" request.  A malformed `cursor`,
            // however, must not silently replay the whole span stream as if it
            // were a first poll.
            req.load_args_or_default::<crate::request_spans::LoadRequestSpansSinceArguments>()?,
            sender.clone(),
        )?,
        "ct/seek-to-geid" => handler.seek_to_geid(
            req.clone(),
            req.load_args::<crate::dap_handler::SeekToGeidArguments>()?,
            sender.clone(),
        )?,
        "ct/run-tracepoints" => {
            handler.run_tracepoints(req.clone(), req.load_args::<RunTracepointsArg>()?, sender.clone())?
        }
        "ct/setup-trace-session" => {
            handler.setup_trace_session(req.clone(), req.load_args::<RunTracepointsArg>()?, sender.clone())?
        }
        "ct/load-calltrace-section" => {
            // TODO: log this when logging logic is properly abstracted
            // info!("load_calltrace_section");

            // it's ok for this to fail with serialization null errors for example
            //   when there are `null` fields in `location`. this can happen when
            //   there is no high level file open/debuginfo for the current location
            //   in this case, the code calling `handle_request` should handle the error
            //   and usually for the client to just not receive a new callstack/calltrace
            //   (maybe to receive a clear error in the future?)
            handler.load_calltrace_section(req.clone(), req.load_args::<CalltraceLoadArgs>()?, sender.clone())?
        }
        "ct/load-asm-function" => {
            handler.load_asm_function(req.clone(), req.load_args::<FunctionLocation>()?, sender.clone())?
        }
        "ct/update-expansion" => {
            handler.update_expansion(req.clone(), req.load_args::<UpdateExpansionArgs>()?, sender.clone())?
        }
        "ct/set-active-source-view" => {
            // M3 — Column-Aware-Replay-Navigation §M3.  Toggle the
            // formatted-view step-over runner: when ``viewPath`` is a
            // non-empty string the handler treats subsequent DAP
            // ``next`` requests as formatted-view step-overs (advance
            // one formatted line/statement per press); when ``null``
            // or omitted the runner falls back to the legacy minified-
            // coordinate behaviour.
            let args = req.load_args::<Value>()?;
            let view_path = args
                .get("viewPath")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string());
            handler.set_active_source_view(view_path);
            handler.respond_dap(req, 0, sender.clone())?;
        }
        "ct/install-source-view" => {
            // M3 — test-only entry point that injects a synthetic
            // SourceView under a recorded path.  Used by the headless
            // ViewModel and GUI Playwright tests so the formatted-view
            // runner can be exercised without depending on the JS
            // recorder's autoformat step (which would tie the M3
            // contract to ``prettier`` availability at test time).
            //
            // Production code uses [`Handler::load_source_views`] which
            // reads ``srcviews.dat`` from the CTFS container — the
            // installed indexes flow through the exact same
            // ``sourcemap_cache`` slot the test hook writes to, so
            // both paths exercise the same downstream runner code.
            let args = req.load_args::<Value>()?;
            let recorded_path = args
                .get("recordedPath")
                .and_then(|v| v.as_str())
                .ok_or("ct/install-source-view requires recordedPath")?;
            let formatted_view_path = args
                .get("formattedViewPath")
                .and_then(|v| v.as_str())
                .ok_or("ct/install-source-view requires formattedViewPath")?;
            let sourcemap_v3_json = args
                .get("sourcemapV3Json")
                .and_then(|v| v.as_str())
                .ok_or("ct/install-source-view requires sourcemapV3Json")?;
            handler.install_source_view_for_test(recorded_path, formatted_view_path, sourcemap_v3_json.as_bytes())?;
            handler.respond_dap(req, 0, sender.clone())?;
        }
        _ => {
            // M2 — `next` carries an optional `granularity` field that
            // the legacy `dap_command_to_step_action` dispatch dropped
            // on the floor (the comment `for now ignoring arguments`
            // refers exactly to this).  We MUST read it here so the
            // statement-granularity runner gets activated when the
            // client opts in. Native instruction requests were dispatched
            // above; engines without that capability keep their legacy
            // fallback for instruction/line/None.
            //
            // Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M2.
            //
            // The motion each step command performs (Step Over, Reverse
            // Step Over, Step Into, ...) is the contract documented on
            // `dap_command_to_step_action`.
            if req.command == "next" {
                let granularity = req
                    .load_args::<dap_types::NextArguments>()
                    .ok()
                    .and_then(|args| args.granularity);
                handler.next_dap(req, granularity, sender.clone())?;
                return Ok(());
            }
            // M7 — `stepBack` carries the same optional `granularity`
            // field (DAP §StepBackArguments).  Symmetric to the M2
            // forward dispatch: we MUST read it here so the
            // column-aware backward statement runner gets activated
            // when the client opts in; after the native-instruction
            // dispatch above, line / instruction / None keep routing
            // through the legacy reverse-`next` path so
            // existing reverse-step UX (F9 / Ctrl+Shift+F10 / etc.)
            // remains bit-for-bit identical.
            //
            // Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M7.
            if req.command == "stepBack" {
                let granularity = req
                    .load_args::<dap_types::StepBackArguments>()
                    .ok()
                    .and_then(|args| args.granularity);
                handler.step_back_dap(req, granularity, sender.clone())?;
                return Ok(());
            }
            // M8 — `stepIn` / `stepOut` are the formatted-view
            // counterparts of the M3 `next` dispatch.  We intercept
            // them here so the active-source-view-aware runner can
            // project each candidate step through the sourcemap_cache
            // and stop at a formatted (line, column) boundary instead
            // of advancing by minified coordinates.  Without an active
            // source view the M8 dispatcher transparently falls
            // through to the legacy `step_in` / `step_out` (via
            // `dap_command_to_step_action`) so back-compat is
            // bit-for-bit identical for clients that haven't opted
            // in.  Reverse-direction `ct/reverseStepIn` /
            // `ct/reverseStepOut` continue to flow through the
            // legacy path — reverse-formatted projection is out of
            // M8 scope, matching M7's stance on reverse-step-back.
            //
            // Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M8.
            if req.command == "stepIn" {
                handler.step_in_dap(req, sender.clone())?;
                return Ok(());
            }
            if req.command == "stepOut" {
                handler.step_out_dap(req, sender.clone())?;
                return Ok(());
            }
            match dap_command_to_step_action(&req.command) {
                Ok((action, is_reverse)) => {
                    // for now ignoring arguments: they contain threadId, but
                    // we assume we have a single thread here for now
                    // we also don't use the other args currently
                    handler.step(req, StepArg::new(action, is_reverse), sender.clone())?;
                }
                Err(_e) => {
                    // TODO: eventually support? or if this is the last  branch
                    // in the top `match`
                    // assume all request left here are unsupported
                    // error!("unsupported dap command: {}", req.command);
                    return Err(format!("command {} not supported here", req.command).into());
                }
            }
        }
    }
    Ok(())
    // write_dap_messages_from_thread(sender, handler, seq)
}

#[derive(Debug, Clone)]
pub struct Ctx {
    pub seq: i64,
    // pub handler: Option<Handler>,
    // pub received_launch: bool,
    pub launch_request: Option<dap::Request>,
    pub launch_trace_folder: PathBuf,
    pub launch_trace_file: PathBuf,
    pub launch_raw_diff_index: Option<String>,
    /// Column-Aware-Tracing-And-Deminification §P5.4 — explicit path to
    /// a user-provided rename list (TOML).  When `Some(_)` the trace-
    /// open hook uses this path; when `None` it falls back to the
    /// CLI default (`cli_default_rename_list`) or the sibling lookup
    /// `<recording-dir>/renames.toml`.
    pub launch_rename_list: Option<PathBuf>,
    /// The `launch` argument `hostSourceReads`: the session's source-reading
    /// rule (see `crate::source_access`).
    pub launch_host_source_reads: HostSourceReads,
    /// CLI-supplied default rename list path
    /// (`replay-server dap-server --rename-list <p>`).  Applies to
    /// every trace the server opens unless overridden by a per-launch
    /// `LaunchRequestArguments.renameList`.
    pub cli_default_rename_list: Option<PathBuf>,
    pub launch_program: Option<PathBuf>,
    pub launch_program_args: Vec<String>,
    pub launch_cwd: Option<PathBuf>,
    pub launch_live_recording_dir: Option<PathBuf>,
    pub recreator_exe: PathBuf,
    pub restore_location: Option<Location>,
    pub received_configuration_done: bool,

    pub to_stable_sender: Option<Sender<dap::Request>>,
    pub to_flow_sender: Option<Sender<dap::Request>>,
    pub to_tracepoint_sender: Option<Sender<dap::Request>>,
    pub disconnect_response_written: Arc<AtomicBool>,
    pub should_terminate: bool,
    /// The newest `ct/load-flow` of each mode and the flow running on the
    /// `flow` thread, shared by the dispatcher and that thread so a newer
    /// request supersedes a running flow (`flow_supersession`).
    pub flow_supersession: Arc<FlowSupersession>,
    /// Set by a DAP `pause` request, which the dispatcher answers at once
    /// rather than queue behind the move it is meant to stop; read by the
    /// move running on the `stable` thread at its next cancellation point
    /// (`move_cancel::requested`; an rr move signals its worker), and
    /// cleared there once that move has been answered.
    pub move_cancel: Arc<AtomicBool>,
}

impl Default for Ctx {
    fn default() -> Self {
        Self {
            seq: 1i64,
            // handler: None,
            // received_launch: false,
            launch_request: None,
            launch_trace_folder: PathBuf::from(""),
            launch_trace_file: PathBuf::from(""),
            launch_raw_diff_index: None,
            launch_rename_list: None,
            launch_host_source_reads: HostSourceReads::default(),
            cli_default_rename_list: None,
            launch_program: None,
            launch_program_args: Vec::new(),
            launch_cwd: None,
            launch_live_recording_dir: None,
            recreator_exe: PathBuf::from(""),
            restore_location: None,
            received_configuration_done: false,

            to_stable_sender: None,
            to_flow_sender: None,
            to_tracepoint_sender: None,
            disconnect_response_written: Arc::new(AtomicBool::new(false)),
            should_terminate: false,
            flow_supersession: Arc::new(FlowSupersession::default()),
            move_cancel: Arc::new(AtomicBool::new(false)),
        }
    }
}

impl Ctx {
    fn write_dap_messages(
        // <T: DapTransport>(
        &mut self,
        sender: Sender<DapMessage>, // transport: &mut T,
        messages: &[DapMessage],
    ) -> Result<(), Box<dyn Error>> {
        for message in messages {
            let message_with_seq = patch_message_seq(message, self.seq);
            self.seq += 1;
            sender.send(message_with_seq)?;
        }
        Ok(())
    }
}

/// Queue the `disconnect` response. Shared by the native server loop and the
/// browser handler so the two cannot answer teardown differently.
fn write_disconnect_response(
    req: &dap::Request,
    sender: Sender<DapMessage>,
    ctx: &mut Ctx,
) -> Result<(), Box<dyn Error>> {
    let response = DapMessage::Response(dap::Response {
        base: dap::ProtocolMessage {
            seq: ctx.seq,
            type_: "response".to_string(),
        },
        request_seq: req.base.seq,
        success: true,
        command: req.command.clone(),
        message: None,
        body: serde_json::to_value(dap::DisconnectResponseBody {})?,
    });
    ctx.write_dap_messages(sender, &[response])
}

pub fn handle_message(msg: &DapMessage, sender: Sender<DapMessage>, ctx: &mut Ctx) -> Result<(), Box<dyn Error>> {
    debug!("Handling message: {:?}", msg);

    if let DapMessage::Request(req) = msg {
        info!("handle request {}", req.command);
    } else {
        warn!(
            "handle other kind of message: unexpected; expected a request, but handles: {:?}",
            msg
        );
    }

    match msg {
        DapMessage::Request(req) if req.command == "initialize" => {
            let capabilities = Capabilities {
                supports_stepping_granularity: Some(false),
                supports_loaded_sources_request: Some(false),
                supports_step_back: Some(true),
                supports_configuration_done_request: Some(true),
                supports_disassemble_request: Some(true),
                supports_log_points: Some(true),
                supports_restart_request: Some(true),
                // Watchpoints. Unlike the column bits below, this one
                // does NOT depend on the loaded trace: the commands are
                // dispatched unconditionally, and a backend that cannot
                // honour them (MCR/emulator, recreator — neither keeps a
                // per-step value table) refuses per entry with
                // `BackendLacksValueHistory` from the closed set.  A
                // per-entry refusal a client can read is strictly better
                // here than a missing capability bit that hides the
                // affordance and explains nothing.
                supports_data_breakpoints: Some(true),
                // M-capability-flags: the `initialize` response is
                // sent before any trace has been loaded, so we can't
                // know yet whether per-column affordances should be
                // exposed.  Leave the capability bits absent (the
                // serde wrapper skips `None` so the JSON keys are
                // omitted entirely) and let the per-trace launch
                // path overwrite them.  GUI consumers treat absent
                // = false (the safe back-compat default).
                supports_column_breakpoints: None,
                supports_column_motions: None,
                ct_build_revision: crate::dap::reported_build_revision(),
            };
            let resp = DapMessage::Response(Response {
                base: ProtocolMessage {
                    seq: ctx.seq,
                    type_: "response".to_string(),
                },
                request_seq: req.base.seq,
                success: true,
                command: "initialize".to_string(),
                message: None,
                body: serde_json::to_value(capabilities)?,
            });
            ctx.write_dap_messages(sender.clone(), &[resp])?;

            let event = DapMessage::Event(Event {
                base: ProtocolMessage {
                    seq: ctx.seq,
                    type_: "event".to_string(),
                },
                event: "initialized".to_string(),
                body: json!({}),
            });
            ctx.write_dap_messages(sender, &[event])?;
        }
        DapMessage::Request(req) if req.command == "launch" => {
            // ctx.received_launch = true;
            //
            // Launch arguments this build cannot parse (an unknown field from
            // a newer client, a wrong type) are refused with a launch
            // response naming the reason, for the same reason as the
            // `traceSource` refusal below: the native loop only logs an
            // `Err`, so returning one leaves the client waiting for a
            // response that never comes.
            let args = match req.load_args::<dap::LaunchRequestArguments>() {
                Ok(args) => args,
                Err(e) => {
                    let reason = format!(
                        "launch arguments not understood by this replay server: {e}; \
                         a field it does not know usually means the client is newer than the server"
                    );
                    warn!("refusing launch: {reason}");
                    let resp = DapMessage::Response(Response {
                        base: ProtocolMessage {
                            seq: ctx.seq,
                            type_: "response".to_string(),
                        },
                        request_seq: req.base.seq,
                        success: false,
                        command: "launch".to_string(),
                        message: Some(reason),
                        body: json!({}),
                    });
                    ctx.seq += 1;
                    sender.send(resp)?;
                    return Ok(());
                }
            };

            // A `traceSource` the engine cannot open must be refused by name,
            // with a launch response — not swallowed. Both halves of that
            // matter: the native loop only `error!`s an `Err` from here, so
            // returning one leaves the client with no response at all, which
            // is the same permanent hang the browser handshake bug produced.
            //
            // Note this runs *before* `ctx.launch_request` is stored, so a
            // refused launch cannot later be replayed by the
            // `configurationDone` arm as though it had been accepted.
            if let Some(source) = &args.trace_source
                && args.trace_folder.is_none()
                && let Some(reason) = source.unsupported_reason()
            {
                warn!("refusing launch: {reason}");
                let resp = DapMessage::Response(Response {
                    base: ProtocolMessage {
                        seq: ctx.seq,
                        type_: "response".to_string(),
                    },
                    request_seq: req.base.seq,
                    success: false,
                    command: "launch".to_string(),
                    message: Some(reason),
                    body: json!({}),
                });
                ctx.seq += 1;
                sender.send(resp)?;
                return Ok(());
            }

            ctx.launch_request = Some(req.clone());
            if let Some(folder) = &args.trace_folder {
                ctx.launch_trace_folder = folder.clone();
                ctx.launch_program = None;
                ctx.launch_program_args.clear();
                ctx.launch_cwd = None;
                ctx.launch_live_recording_dir = None;
                ctx.launch_trace_file = resolve_launch_trace_file(folder, args.trace_file.as_ref());

                // TODO: log this when logging logic is properly abstracted
                //info!("stored launch trace folder: {0:?}", ctx.launch_trace_folder)

                ctx.launch_raw_diff_index = args.raw_diff_index.clone();
                // §P5.4: per-launch arg wins; fall back to CLI default
                // when the DAP `launch.renameList` field is unset.
                ctx.launch_rename_list = args.rename_list.clone().or_else(|| ctx.cli_default_rename_list.clone());
                ctx.launch_host_source_reads = HostSourceReads::from_launch_argument(args.host_source_reads);

                // Only resolve the replay-worker executable for non-DB traces.
                // DB-based traces (JavaScript, Python, Ruby, etc.) never use
                // the rr replay worker; auto-discovering ct-native-replay on
                // PATH for these traces would cause a spurious worker start
                // that fails and blocks trace loading.
                ctx.recreator_exe =
                    if resolve_session_manifest_path(&ctx.launch_trace_folder, &ctx.launch_trace_file).is_some() {
                        // Preserve any explicit `recreator_exe` passed in the
                        // launch request; `setup_session` resolves on PATH
                        // lazily if any manifest entry is a native (rr/mcr)
                        // recording and no explicit path was supplied.
                        args.recreator_exe
                            .filter(|path| !path.as_os_str().is_empty())
                            .map(|path| launch_argument_exe(&path))
                            .unwrap_or_default()
                    } else if is_db_trace(&ctx.launch_trace_folder, &ctx.launch_trace_file) {
                        info!("DB-based trace detected — skipping replay-worker resolution");
                        PathBuf::new()
                    } else {
                        resolve_recreator_exe(args.recreator_exe)
                    };
                ctx.restore_location = args.restore_location.clone();

                if ctx.received_configuration_done
                    && let Some(to_stable_sender) = ctx.to_stable_sender.clone()
                {
                    to_stable_sender.send(req.clone())?;
                }
            } else if let Some(program) = &args.program {
                ctx.launch_program = Some(PathBuf::from(program));
                ctx.launch_program_args = args.args.clone().unwrap_or_default();
                ctx.launch_cwd = args.cwd.as_ref().map(PathBuf::from);
                ctx.launch_live_recording_dir = args.live_recording_dir.clone();
                ctx.launch_trace_folder = PathBuf::new();
                ctx.launch_trace_file = PathBuf::new();
                ctx.launch_raw_diff_index = args.raw_diff_index.clone();
                ctx.launch_rename_list = args.rename_list.clone().or_else(|| ctx.cli_default_rename_list.clone());
                ctx.launch_host_source_reads = HostSourceReads::from_launch_argument(args.host_source_reads);
                ctx.recreator_exe = resolve_recreator_exe(args.recreator_exe);
                ctx.restore_location = args.restore_location.clone();

                if ctx.received_configuration_done
                    && let Some(to_stable_sender) = ctx.to_stable_sender.clone()
                {
                    to_stable_sender.send(req.clone())?;
                }
            }
            info!(
                "received launch; configuration done? {0:?}; req: {1:?}",
                ctx.received_configuration_done, req
            );

            let resp = DapMessage::Response(Response {
                base: ProtocolMessage {
                    seq: ctx.seq,
                    type_: "response".to_string(),
                },
                request_seq: req.base.seq,
                success: true,
                command: "launch".to_string(),
                message: None,
                body: json!({}),
            });
            ctx.seq += 1;
            sender.send(resp)?;
        }
        DapMessage::Request(req) if req.command == "configurationDone" => {
            // TODO: run to entry/continue here, after setting the `launch` field
            ctx.received_configuration_done = true;
            let resp = DapMessage::Response(Response {
                base: ProtocolMessage {
                    seq: ctx.seq,
                    type_: "response".to_string(),
                },
                request_seq: req.base.seq,
                success: true,
                command: "configurationDone".to_string(),
                message: None,
                body: json!({}),
            });
            ctx.seq += 1;
            sender.send(resp)?;

            // TODO: log this when logging logic is properly abstracted
            info!(
                "configuration done sent response; launch_request: {:?}",
                ctx.launch_request,
            );
            if let Some(launch_request) = ctx.launch_request.clone()
                && let Some(to_stable_sender) = ctx.to_stable_sender.clone()
            {
                to_stable_sender.send(launch_request)?;
            }
        }
        DapMessage::Request(req) if req.command == "disconnect" => {
            write_disconnect_response(req, sender, ctx)?;

            // Wait briefly until the sending thread confirms the framed
            // disconnect response was written, then terminate the server loop.
            //
            // This wait belongs to the *native* server loop, which hands the
            // response to a separate writer thread. `handle_message_browser`
            // deliberately does not reuse it: there is no writer thread in the
            // browser, so `disconnect_response_written` is never set and the
            // loop below would spin to its timeout — except that it cannot
            // even do that, because `thread::sleep` is unimplemented on
            // wasm32-unknown-unknown and its panic compiles to an
            // `unreachable` trap that kills the worker. Every session teardown
            // sends a `disconnect`, so routing the browser through here was a
            // guaranteed crash on close, masked only because callers terminate
            // the worker immediately afterwards and never notice the engine
            // died rather than shut down.
            const DISCONNECT_WRITE_TIMEOUT_MS: usize = 2000;
            let mut waited_ms = 0usize;
            while !ctx.disconnect_response_written.load(Ordering::SeqCst) {
                if waited_ms >= DISCONNECT_WRITE_TIMEOUT_MS {
                    return Err("disconnect response was not written before shutdown timeout".into());
                }
                thread::sleep(Duration::from_millis(5));
                waited_ms += 5;
            }
            ctx.should_terminate = true;
        }
        DapMessage::Request(req) => {
            if let Some(to_stable_sender) = ctx.to_stable_sender.clone()
                && let Err(send_err) = to_stable_sender.send(req.clone())
            {
                // The stable task-thread's ``from_stable_receiver``
                // has been dropped: the thread has ended.  A handler
                // panic no longer does that (`run_answering_panics`
                // answers it and the thread refuses later requests by
                // name until a relaunch), so this arm now covers the
                // thread failing outside a request (its cached-launch
                // setup, a panic in the loop itself).
                // Surface an error DAP response
                // to the client so its ``customRequest`` promise
                // resolves immediately instead of waiting the full
                // 30 s for nothing (see the Leo deep-test
                // ``can search the calltrace`` failure pattern:
                // the assertion in ``calltrace::load_callstack``
                // panicked on a step with ``call_key == NO_KEY``,
                // the stable thread died silently, and subsequent
                // requests timed out).
                error!(
                    "to_stable_sender.send({}) failed -- stable task-thread is gone ({send_err:?}); \
                     replying success=false so the DAP client doesn't hang",
                    req.command,
                );
                let error_response = DapMessage::Response(dap::Response {
                    base: dap::ProtocolMessage {
                        seq: ctx.seq,
                        type_: "response".to_string(),
                    },
                    request_seq: req.base.seq,
                    success: false,
                    command: req.command.clone(),
                    message: Some(format!(
                        "stable task-thread has exited (likely panicked); cannot service {}",
                        req.command,
                    )),
                    body: json!({}),
                });
                ctx.seq += 1;
                if let Err(reply_err) = sender.send(error_response) {
                    error!("could not send error response for {}: {reply_err:?}", req.command);
                }
            }
        }
        _ => {}
    }

    Ok(())
}

/// Re-run the VFS trace-file auto-detect for the folder `launch` stored.
///
/// The native auto-detect uses `Path::is_file()`, which always returns
/// false under wasm32, so the browser path re-detects against the in-memory
/// [`crate::vfs`] instead.  Materialized traces are CTFS-only.
///
/// Returns an error when the folder holds a multi-recording session
/// manifest: `setup_from_vfs` has no session branch, and the probe below
/// would happily latch onto a `trace.ct` sitting beside the
/// manifest and open a fraction of the program with no error at all — the
/// exact silent failure the native launch path was fixed for.
#[cfg(feature = "browser-transport")]
fn browser_detect_trace_file_in_vfs(ctx: &mut Ctx) -> Result<(), Box<dyn Error>> {
    let folder = ctx.launch_trace_folder.to_string_lossy().to_string();

    let session_vfs_path = if folder.is_empty() {
        SESSION_MANIFEST_FILE.to_string()
    } else {
        format!("{}/{}", folder.trim_end_matches('/'), SESSION_MANIFEST_FILE)
    };
    if crate::vfs::vfs_exists(&session_vfs_path) {
        return Err(format!(
            "{session_vfs_path} is a multi-recording session manifest; \
             browser replay opens a single recording only. Launch one \
             of the manifest's `[[trace]]` paths directly."
        )
        .into());
    }

    // `trace.ct` is the canonical CTFS container.  A `trace.json` is probed
    // too, last, only so that `setup_from_vfs` refuses it by name as
    // test-oracle output instead of reporting that nothing was found.
    let candidates = ["trace.ct", crate::materialized_source::TEST_ORACLE_TRACE_FILE];
    for name in &candidates {
        let vfs_path = if folder.is_empty() {
            (*name).to_string()
        } else {
            format!("{}/{}", folder.trim_end_matches('/'), name)
        };
        if crate::vfs::vfs_exists(&vfs_path) {
            ctx.launch_trace_file = PathBuf::from(*name);
            info!("handle_message_browser: VFS auto-detect found trace file: {vfs_path}");
            break;
        }
    }
    Ok(())
}

/// Build the [`Handler`] from the VFS once *both* halves of the handshake
/// have arrived, in whichever order the client chose to send them.
///
/// This is the browser counterpart of the native path's order-independence.
/// Natively, `launch` re-sends itself to the stable thread when
/// `received_configuration_done` is already set
/// (`handle_message`'s launch arm), and `configurationDone` replays
/// `ctx.launch_request` when it arrives second. The browser path used to
/// have neither fallback: `setup_from_vfs` ran only from the
/// `configurationDone` arm, so a client that sent
/// `initialize → configurationDone → launch` (the order
/// `src/frontend/viewmodel/store/debugger_session.nim` sends) got three
/// `success: true` responses and then silence — every later request was
/// dropped by the `no handler yet` arm with no response at all, hanging the
/// ViewModel's future forever.
///
/// Calling this from both arms means the setup fires exactly once, on
/// whichever of the two requests completes the pair.
#[cfg(feature = "browser-transport")]
fn browser_setup_from_vfs_when_ready(
    sender: Sender<DapMessage>,
    ctx: &mut Ctx,
    handler: &mut Option<Handler>,
) -> Result<(), Box<dyn Error>> {
    if handler.is_some() {
        return Ok(());
    }
    if !ctx.received_configuration_done {
        // `launch` arrived first; wait for `configurationDone`.
        return Ok(());
    }
    if ctx.launch_trace_folder.as_os_str().is_empty() {
        // `configurationDone` arrived first; wait for `launch` to name a
        // folder. A `launch` with neither `traceFolder` nor `program` also
        // lands here, exactly as before.
        return Ok(());
    }

    let folder = ctx.launch_trace_folder.to_string_lossy().to_string();
    let file = ctx.launch_trace_file.to_string_lossy().to_string();
    info!("handle_message_browser: handshake complete — setting up from VFS: folder={folder:?}, file={file:?}");

    match setup_from_vfs(
        &folder,
        &file,
        ctx.launch_raw_diff_index.clone(),
        ctx.restore_location.clone(),
        sender,
        true, // for_launch — run_to_entry
        "browser-stable",
    ) {
        Ok(h) => {
            info!(
                "handle_message_browser: VFS setup succeeded — step_count={}, step_id={:?}",
                h.reader.step_count(),
                h.step_id
            );
            *handler = Some(h);
            Ok(())
        }
        Err(e) => {
            error!("handle_message_browser: VFS setup failed: {e}");
            Err(e)
        }
    }
}

/// Answer one half of the browser handshake (`launch` or `configurationDone`)
/// AFTER running the setup it may complete, so a setup that fails is reported
/// on that request instead of after it.
///
/// `handle_message` answers both requests `success: true` before any trace is
/// opened. Natively that is followed, on failure, by `ct/launch-failed`
/// (see [`send_launch_failure_notification`]). The browser path had nothing:
/// `setup_from_vfs`'s error left `handle_message_browser` through `?`, and the
/// worker's message loop posted a SECOND response to the same request —
/// after the client had already settled it on the `success: true`. A page
/// handed a container this engine refuses (a `meta.dat` version it does not
/// read, say) therefore reached its ready state with live controls whose
/// requests were then refused one by one, and no step said why.
///
/// So the protocol response is held until `setup` has run:
/// * on success, it is sent first and the setup's own messages (the stop
///   events of `run_to_entry`) after it, the order the client saw before;
/// * on failure, that same response is sent as `success: false` with the
///   setup error as its `message`, followed by `ct/notification` and
///   [`LAUNCH_FAILED_EVENT`] carrying the same sentence, as natively. The
///   failure is then handled: no second response is posted for it.
///
/// A failure of `handle_message` itself is still propagated, as before.
#[cfg(feature = "browser-transport")]
fn browser_handshake_request(
    msg: &DapMessage,
    req: &dap::Request,
    sender: Sender<DapMessage>,
    ctx: &mut Ctx,
    handler: &mut Option<Handler>,
    setup: impl FnOnce(&mut Ctx, Sender<DapMessage>, &mut Option<Handler>) -> Result<(), Box<dyn Error>>,
) -> Result<(), Box<dyn Error>> {
    let (protocol_sender, protocol_messages) = std::sync::mpsc::channel::<DapMessage>();
    handle_message(msg, protocol_sender, ctx)?;
    let mut protocol: Vec<DapMessage> = protocol_messages.try_iter().collect();

    let (setup_sender, setup_messages) = std::sync::mpsc::channel::<DapMessage>();
    let outcome = setup(ctx, setup_sender, handler);
    let setup_messages: Vec<DapMessage> = setup_messages.try_iter().collect();

    let failure = match outcome {
        Ok(()) => None,
        Err(e) => {
            let text = e.to_string();
            error!(
                "handle_message_browser: `{}` could not open the trace: {text}",
                req.command
            );
            let mut answered = false;
            for message in &mut protocol {
                if let DapMessage::Response(response) = message
                    && response.request_seq == req.base.seq
                    && response.command == req.command
                {
                    response.success = false;
                    response.message = Some(text.clone());
                    answered = true;
                }
            }
            if !answered {
                // `handle_message` always answers these two requests, so this
                // is not expected; answer here rather than leave the request
                // without one.
                protocol.push(DapMessage::Response(Response {
                    base: ProtocolMessage {
                        seq: 0,
                        type_: "response".to_string(),
                    },
                    request_seq: req.base.seq,
                    success: false,
                    command: req.command.clone(),
                    message: Some(text.clone()),
                    body: json!({}),
                }));
            }
            Some(text)
        }
    };

    for message in protocol.into_iter().chain(setup_messages) {
        sender.send(message)?;
    }
    if let Some(text) = failure {
        send_launch_failure_notification(&sender, &text);
    }
    Ok(())
}

/// Browser/WASM message handler that maintains a [`Handler`] inline.
///
/// In the browser build, threads are unavailable and all DAP messages are
/// processed synchronously in the JS event loop. This function combines the
/// roles of [`handle_message`] (protocol negotiation) and [`task_thread`]
/// (request dispatch) into a single entry point.
///
/// The `handler` parameter is an `Option<Handler>` owned by the caller's
/// closure. It starts as `None` and is populated by
/// [`browser_setup_from_vfs_when_ready`] as soon as both `launch` and
/// `configurationDone` have been seen — in either order, matching what the
/// native path accepts.  Subsequent DAP requests (step, variables, etc.)
/// are dispatched directly to this handler.
#[cfg(feature = "browser-transport")]
pub fn handle_message_browser(
    msg: &DapMessage,
    sender: Sender<DapMessage>,
    ctx: &mut Ctx,
    handler: &mut Option<Handler>,
) -> Result<(), Box<dyn Error>> {
    debug!("handle_message_browser: {:?}", msg);

    // Protocol-level messages (initialize, launch, configurationDone,
    // disconnect) are handled exactly like the native path.
    match msg {
        DapMessage::Request(req) if req.command == "initialize" => {
            // Delegate to the shared protocol handler — it only sends
            // initialize + initialized responses.
            handle_message(msg, sender, ctx)?;
        }
        DapMessage::Request(req) if req.command == "launch" => {
            // Store launch parameters in ctx (same as native path), then, in
            // the browser, re-detect the trace file from the VFS: the native
            // auto-detect uses `Path::is_file()`, which always returns false
            // in WASM. Materialized traces are CTFS-only.
            //
            // `configurationDone` may already have arrived — the SDK's
            // `DebuggerSession.launch` sends it *before* `launch`. Setting
            // up here is the browser counterpart of the native launch
            // arm's `if ctx.received_configuration_done { to_stable_sender
            // .send(req) }`; without it the handler is never built and
            // every later request is dropped with no response at all.
            browser_handshake_request(msg, req, sender, ctx, handler, |ctx, sender, handler| {
                browser_detect_trace_file_in_vfs(ctx)?;
                browser_setup_from_vfs_when_ready(sender, ctx, handler)
            })?;
        }
        DapMessage::Request(req) if req.command == "configurationDone" => {
            // Perform the actual trace setup from VFS, if `launch` has
            // already named a folder. This is the browser counterpart of
            // the native configurationDone arm's `to_stable_sender
            // .send(ctx.launch_request)` replay.
            browser_handshake_request(msg, req, sender, ctx, handler, |ctx, sender, handler| {
                browser_setup_from_vfs_when_ready(sender, ctx, handler)
            })?;
        }
        DapMessage::Request(req) if req.command == "disconnect" => {
            // NOT `handle_message`: its disconnect arm waits for a writer
            // thread that does not exist here, using a `thread::sleep` that
            // traps on wasm32 and kills the worker on every session close.
            // The browser transport writes synchronously — the closure in
            // `dap::setup_onmessage_callback` drains the channel and
            // `postMessage`s each message as soon as this returns — so the
            // response is already on its way out and there is nothing to
            // wait for.
            write_disconnect_response(req, sender, ctx)?;
            ctx.should_terminate = true;
            *handler = None;
        }
        DapMessage::Request(req) => {
            // All other requests are dispatched to the handler once it is
            // initialized.
            //
            // When it is not, we must still answer. A dropped request is a
            // future in the renderer that never settles: the ViewModel waits
            // forever with nothing in the log but a `warn!` inside the
            // worker. That is how the handshake-order defect above presented
            // — three `success: true` responses and then permanent silence —
            // so the ordering fix ships with the diagnostic that would have
            // named it in one step.
            //
            // The message must also distinguish the two ways to arrive here
            // with no handler. "Before the handshake" and "after the session
            // was torn down" are opposite problems with opposite fixes, and
            // after a `disconnect` the handshake flags are both still set —
            // so reporting the handshake state alone would tell a caller its
            // handshake was incomplete when in fact it had completed and
            // then ended. That is the same kind of misdirection the dropped
            // request was.
            let handshake_error = |ctx: &Ctx| -> String {
                if ctx.should_terminate {
                    return format!(
                        "no trace is open: the session was disconnected, so `{}` cannot be \
                         serviced. Start a new session (`initialize`, `launch` with a \
                         `traceFolder`, `configurationDone`).",
                        req.command,
                    );
                }
                // What decides THIS branch is `handler` being `None`, and the
                // only thing that installs a handler is
                // `browser_setup_from_vfs_when_ready`. So the message must
                // report that function's preconditions, not the handshake
                // flags: it returns early without `configurationDone`, and
                // without a `launch` that named a trace folder, and it leaves
                // `handler` unset when `setup_from_vfs` fails.
                //
                // `launch_request.is_some()` is the wrong witness and was the
                // bug here. It is set for ANY accepted launch — including a
                // `program`-style one, which *clears* `launch_trace_folder` —
                // and it is never read by the browser setup path at all. It
                // let the message print `launch=true, configurationDone=true`
                // while asserting in the same sentence that the request
                // "arrived before the launch handshake completed", and then
                // advise sending the two things the caller had just sent.
                //
                // `launch_trace_folder` is the value that actually gates the
                // path, so it is the one reported.
                // Note the asymmetry: three of these four cases genuinely ARE
                // an incomplete launch handshake, and say so. Only the fourth
                // — both preconditions met, handler still absent — must not,
                // because that is the case the old message got wrong.
                let awaiting_configuration_done = !ctx.received_configuration_done;
                let awaiting_trace_folder = ctx.launch_trace_folder.as_os_str().is_empty();
                let reason = match (awaiting_configuration_done, awaiting_trace_folder) {
                    (true, true) => "the launch handshake is incomplete: neither `configurationDone` nor a \
                         `launch` naming a `traceFolder` has arrived yet. Send both (in either \
                         order)"
                        .to_string(),
                    (true, false) => "the launch handshake is incomplete: a `launch` named a `traceFolder`, \
                         but `configurationDone` has not arrived yet. Send `configurationDone`"
                        .to_string(),
                    (false, true) => "the launch handshake is incomplete: `configurationDone` arrived, but no \
                         `launch` has named a `traceFolder` — note that a `launch` carrying only \
                         `program` does not name one. Send `launch` with a `traceFolder`"
                        .to_string(),
                    (false, false) => format!(
                        "`configurationDone` and a `launch` naming `traceFolder` {:?} both \
                         arrived, so the handshake is COMPLETE and opening the trace from the \
                         virtual filesystem is what failed. Check that the folder was written to \
                         the VFS before `launch`; the worker log carries the setup error",
                        ctx.launch_trace_folder.to_string_lossy(),
                    ),
                };
                format!("no trace is open: `{}` cannot be serviced — {reason}.", req.command)
            };
            let failure: Option<String> = match handler {
                Some(h) if h.initialized => {
                    if let Err(e) = handle_request(h, req.clone(), sender.clone()) {
                        warn!("handle_message_browser: request {} error: {e}", req.command);
                        Some(format!("{e}"))
                    } else {
                        None
                    }
                }
                Some(_) => {
                    warn!(
                        "handle_message_browser: handler not initialized, refusing {:?}",
                        req.command
                    );
                    Some(format!(
                        "the trace handler exists but is not initialized; cannot service `{}`",
                        req.command
                    ))
                }
                None => {
                    warn!("handle_message_browser: no handler yet, refusing {:?}", req.command);
                    Some(handshake_error(ctx))
                }
            };
            if let Some(message) = failure {
                let error_response = DapMessage::Response(Response {
                    base: ProtocolMessage {
                        seq: 0,
                        type_: "response".to_string(),
                    },
                    request_seq: req.base.seq,
                    success: false,
                    command: req.command.clone(),
                    message: Some(message),
                    body: json!({}),
                });
                sender.send(error_response)?;
            }
        }
        _ => {}
    }

    Ok(())
}

/// The text a failed `launch` should show the user.
///
/// #689: a replay worker that refuses to start now returns a typed
/// [`ReplayWorkerStartError`], whose `Display` renders the licensing spec's own
/// wording for a quota refusal
/// (`codetracer-specs/Planned-Features/CodeTracer-End-User-Licensing.md`
/// §3.6 step 4). Every other failure keeps the `Debug` rendering the logs have
/// always carried, because it is a developer-facing diagnostic with no
/// specified user-facing form.
///
/// The downcast walks the error as it was boxed by
/// `ReplayWorker::start`; the intervening `?`s (`ensure_active_stable`,
/// `run_to_entry`, `setup`) all pass a `Box<dyn Error>` through unchanged, so
/// the concrete type survives to here. If a future caller wraps it in a
/// `format!`, this downcast stops matching and the test named below goes red.
fn launch_failure_text(err: &(dyn Error + 'static)) -> String {
    if let Some(worker_error) = err.downcast_ref::<ReplayWorkerStartError>() {
        return worker_error.to_string();
    }
    // A container the reader refuses ON VERSION is the one launch failure whose
    // user-facing wording is already decided — by the reader that refused it.
    // `Display`, not `{err:?}`: the debug rendering would reach the user as an
    // escaped Rust literal, and the sentence it mangles is the only place the
    // version found, the version required and the re-record remedy are
    // written down.
    if let Some(version_refusal) = err.downcast_ref::<ContainerVersionRefusal>() {
        return version_refusal.to_string();
    }
    format!("launch error: {err:?}")
}

/// The event that says, unambiguously, "the `launch` I acknowledged cannot
/// succeed, and here is why".
///
/// **Why a second event and not just the notification.** A client waiting for
/// the handshake's `stopped` has to be able to stop waiting when the launch
/// has failed, and `ct/notification` of kind `Error` cannot tell it that:
/// `dap_handler::complete_move` emits one for a trace that opened PERFECTLY
/// WELL whose first step carries a recorded error event ("recorded error on
/// step #N: …"). A handshake that aborted on every error notification would
/// refuse working recordings — the same conflation this whole change exists to
/// undo, pointing the other way.
///
/// So the carrier for the GUI is left exactly as it was — `ct/notification`,
/// rendered into the status bar by `src/frontend/ui/status.nim`, same shape,
/// same kind — and the handshake signal is a separate event beside it. Clients
/// that do not know this event ignore it, as DAP requires; the two carry the
/// same sentence so there is one wording, not two.
pub const LAUNCH_FAILED_EVENT: &str = "ct/launch-failed";

/// Tell the DAP client that a `launch` it asked for cannot succeed.
///
/// #689: before this, every failure inside `task_thread`'s launch branch left
/// the function through `?`. That returns from the worker thread, which nobody
/// joins, so the *only* trace of the failure was an `error!` line in the
/// backend's own log. The client had already been told `launch` succeeded by
/// `handle_message` (which answers `success: true` before any trace is
/// opened), and then waited forever for a `stopped` event no worker would ever
/// send — the C-language symptom in issue #689, "nothing happens at all".
///
/// A second `launch` response is not the fix: `request_seq` has already been
/// answered, and two responses to one request is a protocol violation. The
/// carriers are `ct/notification`, the route the frontend already consumes —
/// `src/frontend/middleware.nim` forwards it and `src/frontend/ui/status.nim`
/// subscribes to `CtNotification` and renders every one into the status bar —
/// and [`LAUNCH_FAILED_EVENT`], which the handshake waits key on. See that
/// constant for why one of them could not do both jobs.
fn send_launch_failure_notification(sender: &Sender<DapMessage>, text: &str) {
    let notification = task::Notification::new(task::NotificationKind::Error, text, false);
    let body = match serde_json::to_value(&notification) {
        Ok(body) => body,
        Err(err) => {
            error!("failed to serialize launch-failure notification: {err:?}");
            return;
        }
    };
    for (name, body) in [
        ("ct/notification", body),
        (LAUNCH_FAILED_EVENT, json!({ "message": text })),
    ] {
        let event = DapMessage::Event(Event {
            base: ProtocolMessage {
                // Patched by the sending thread, like every other message queued
                // on this channel (see `patch_message_seq`).
                seq: 0,
                type_: "event".to_string(),
            },
            event: name.to_string(),
            body,
        });
        if let Err(send_err) = sender.send(event) {
            error!("failed to send launch-failure event {name}: {send_err:?}");
        }
    }
}

/// M29 §5.2 — announce a freshly loaded session to the client with a
/// `ct/listProcesses` event, from the task thread that announces sessions.
///
/// Every task thread (`stable`, `flow`, `tracepoint`) loads the launched
/// trace into a session of its own, but only the `stable` one serves the
/// client's requests, so only its snapshot is the one the client acts on.
/// The others must not announce theirs: building the snapshot asks each
/// trace for its processes (`Handler::collect_thread_descriptors`), which
/// would start a replay worker in the `flow` and `tracepoint` threads that
/// they never otherwise use — a whole extra `rr replay` per thread — and the
/// client would receive three copies of one snapshot. (Those workers used to
/// collide on one socket with the first flow or history worker, too; worker
/// indices are now reserved process-wide by
/// `crate::paths::reserve_worker_index`, which removes the collision itself.)
fn announce_session_load(announces_session: bool, session: &mut SessionHandler, sender: &Sender<DapMessage>) {
    if announces_session {
        dispatch_session_load_event(session, sender);
    }
}

/// Run one request's handler, catching a panic inside it.
///
/// The Debug Adapter Protocol requires a response to every request
/// (<https://microsoft.github.io/debug-adapter-protocol/overview#requests>);
/// one that cannot be carried out is answered `success: false` with a
/// `message`. [`task_thread`] answers a handler's `Err` that way, but a handler
/// that *panicked* used to unwind out of `task_thread` and end the thread: the
/// request that panicked was never answered, so its client waited out its own
/// timeout. This returns the handler's own result as `Ok`, and a panic as
/// `Err` carrying the text the request is answered with: the command, its
/// `seq` and the panic message.
///
/// # Why a panic poisons the session
///
/// `AssertUnwindSafe` asserts that whatever `handle` borrows mutably (the
/// task thread's session) may be touched after an unwind. It may be touched,
/// but it cannot be trusted: a handler can panic halfway through a change.
/// `run_tracepoints`, for one, disables the user's breakpoints and moves the
/// replay before it evaluates anything, and restores both only on the way
/// out. The panics a client can provoke with a bad argument are refused by
/// name before anything changes, so a panic that still reaches this function
/// is a defect whose effect on the session is unknown. [`task_thread`]
/// therefore stops serving from that session ([`ThreadPoison`]): every later
/// request is refused by name until a `launch` loads the trace again. That is
/// the same contract `std::sync::Mutex` keeps after a panic, and it is what
/// keeps a defect from turning into wrong answers that look right.
///
/// Where a panic aborts instead of unwinding (`panic = "abort"`, or
/// `wasm32-unknown-unknown`, where the browser build dispatches inline) this
/// function never sees the panic; the browser build answers from its panic
/// hook instead (`browser_panic_net` in `dap.rs`).
fn run_answering_panics<F>(
    thread_name: &str,
    request: &dap::Request,
    handle: F,
) -> Result<Result<(), Box<dyn Error>>, String>
where
    F: FnOnce() -> Result<(), Box<dyn Error>>,
{
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        panic_if_test_hook_names(&request.command);
        handle()
    }))
    .map_err(|payload| {
        let reason = panic_payload_text(&*payload);
        error!(
            "the '{thread_name}' thread's handler for {} (seq {}) panicked: {reason}",
            request.command, request.base.seq
        );
        format!(
            "the replay server's handler for {} (seq {}) panicked: {reason}",
            request.command, request.base.seq
        )
    })
}

/// The environment variable that makes the native replay server panic, on
/// purpose, in the handler of the command it names.
///
/// It exists for one reason: the panic net above must be tested through the
/// shipping binary, and a deliberate panic is the only panic a test can rely
/// on. Every panic a client could provoke with a bad argument is refused by
/// name before it happens, so no real request is left that is guaranteed to
/// panic, and a test that depended on one would stop testing anything the day
/// that request was fixed. Unset (always, outside tests) it changes nothing.
pub const TEST_PANIC_ON_COMMAND_ENV: &str = "CODETRACER_REPLAY_SERVER_TEST_PANIC_ON_COMMAND";

/// The command whose handler panics on purpose, decided once per process: by
/// [`arm_test_panic_on_command`] when it is called before the first request,
/// otherwise by [`TEST_PANIC_ON_COMMAND_ENV`].
static TEST_PANIC_COMMAND: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();

/// Make the handler of `command` panic on purpose, for a test. This is how a
/// test arms the panic in the browser build, which has no environment; it has
/// to be called before the engine serves its first request, and refuses once
/// the choice has been made.
pub fn arm_test_panic_on_command(command: &str) -> Result<(), String> {
    TEST_PANIC_COMMAND
        .set(Some(command.to_string()))
        .map_err(|_| "the test panic is decided once, before the first request, and it already was".to_string())
}

/// Panic if a test armed a panic for `command` (see [`TEST_PANIC_COMMAND`]).
/// Called inside the panic net, just before the handler runs.
// A panic is this function's whole purpose, and it happens only when a test
// armed it.
#[allow(clippy::panic)]
pub(crate) fn panic_if_test_hook_names(command: &str) {
    let named = TEST_PANIC_COMMAND.get_or_init(|| std::env::var(TEST_PANIC_ON_COMMAND_ENV).ok());
    if named.as_deref() == Some(command) {
        panic!("a test armed a panic for {command}: deliberate panic");
    }
}

/// The message a panic was raised with: `panic!` and `expect` carry a `&str`
/// or a `String`; anything else (`std::panic::panic_any`) has no text to show.
pub(crate) fn panic_payload_text(payload: &(dyn std::any::Any + Send)) -> String {
    if let Some(text) = payload.downcast_ref::<&str>() {
        (*text).to_string()
    } else if let Some(text) = payload.downcast_ref::<String>() {
        text.clone()
    } else {
        "a panic payload that is not a string".to_string()
    }
}

/// Answer `request` with `success: false` and `message`. The response's own
/// `seq` is filled in by the sending thread (see `patch_message_seq`).
fn send_failed_response(sender: &Sender<DapMessage>, request: &dap::Request, message: String) {
    let response = DapMessage::Response(Response {
        base: ProtocolMessage {
            seq: 0,
            type_: "response".to_string(),
        },
        request_seq: request.base.seq,
        success: false,
        command: request.command.clone(),
        message: Some(message),
        body: json!({}),
    });
    if let Err(send_err) = sender.send(response) {
        error!(
            "failed to send the failure response for {}: {send_err:?}",
            request.command
        );
    }
}

/// Why a task thread no longer serves from its session: the panic that
/// poisoned it (see [`run_answering_panics`]). Cleared by a `launch` that
/// loads the trace again.
struct ThreadPoison {
    panic: String,
}

impl ThreadPoison {
    /// The refusal every request gets while the thread is poisoned.
    fn refusal(&self, thread_name: &str, command: &str) -> String {
        format!(
            "the replay server's '{thread_name}' session cannot serve {command}: it stopped serving after {}; \
             launch the trace again to reload it",
            self.panic
        )
    }
}

/// The `flowMode` of a `ct/load-flow` request, or `None` for any other
/// request and for a `ct/load-flow` whose arguments do not parse (that one is
/// left to its handler, which refuses it by name).
fn load_flow_mode(request: &dap::Request) -> Option<task::FlowMode> {
    if request.command != "ct/load-flow" {
        return None;
    }
    request
        .load_args::<CtLoadFlowArguments>()
        .ok()
        .map(|args| args.flow_mode)
}

/// The next request a task thread should run, blocking until one arrives.
///
/// Requests that arrived while the thread was busy are moved from `receiver`
/// into `backlog` first, so the thread sees everything queued behind the
/// request it just finished. A `ct/load-flow` that a newer `ct/load-flow` of
/// the same `flowMode` follows in that queue is not run: it is answered
/// `success: false`, naming the request that superseded it, and no
/// `ct/updated-flow` is sent for it. The answer's `message` starts with
/// `superseded`, which is how clients tell it from a failure.
///
/// Why: a client asks for the flow of every stop, and one flow can take
/// seconds on a native recording, so with one `flow` thread serving them in
/// order the flow of the stop the user is looking at waited behind the flows
/// of every stop it had already left. Only requests that have not started
/// are superseded here; a flow already running is superseded through
/// [`FlowSupersession`], which `task_thread` consults around each flow. The
/// order of every other request is kept, and a `diff` flow is never
/// superseded by a `call` flow or the other way round: the two answer
/// different questions.
///
/// Returns `Err` when the channel is closed and nothing is left to run.
fn next_task_request(
    receiver: &Receiver<dap::Request>,
    backlog: &mut std::collections::VecDeque<dap::Request>,
    sender: &Sender<DapMessage>,
) -> Result<dap::Request, mpsc::RecvError> {
    loop {
        backlog.extend(receiver.try_iter());
        let request = match backlog.pop_front() {
            Some(request) => request,
            None => {
                // Nothing queued: wait for the next request, and look again
                // with whatever arrived with it.
                backlog.push_back(receiver.recv()?);
                continue;
            }
        };
        let newer = load_flow_mode(&request).and_then(|mode| {
            backlog
                .iter()
                .rev()
                .find(|queued| load_flow_mode(queued) == Some(mode))
                .map(|queued| queued.base.seq)
        });
        match newer {
            Some(newer_seq) => {
                info!(
                    "ct/load-flow {} superseded by queued ct/load-flow {newer_seq}",
                    request.base.seq
                );
                send_failed_response(
                    sender,
                    &request,
                    FlowSuperseded {
                        newer_seq,
                        started: false,
                    }
                    .to_string(),
                );
            }
            None => return Ok(request),
        }
    }
}

/// The moves a DAP `pause` can stop: the ones that traverse the recording
/// until something is found, for as long as that takes.
fn is_cancellable_move(command: &str) -> bool {
    matches!(
        command,
        "continue"
            | "reverseContinue"
            | "next"
            | "stepBack"
            | "stepIn"
            | "stepOut"
            | "ct/reverseStepIn"
            | "ct/reverseStepOut"
    )
}

/// Put the move about to run on this thread under the cancellation flag (or
/// take it out from under it, `None`): every engine's walks read it where
/// they run (`move_cancel::requested`) — the materialized engine's step
/// walks, and the rr session's wait for the native worker's answer, which
/// signals the worker to interrupt the replay.
fn set_move_cancel(_session: &mut SessionHandler, cancel: Option<Arc<AtomicBool>>) {
    crate::move_cancel::set(cancel);
}

/// Put every handler of `session` under `cancel`, the token of the
/// `ct/load-flow` about to run (or none after it).
fn set_flow_cancel(session: &mut SessionHandler, cancel: Option<FlowCancel>) {
    for slot in 0..session.trace_count() {
        if let Ok(slot) = TraceSlot::try_from(slot)
            && let Some(handler) = session.handler_for_slot_mut(slot)
        {
            // The preloader holds the token for one walk; dropping it after
            // the flow also releases the worker sockets it registered.
            if cancel.is_none() {
                handler.flow_preloader.cancel = None;
            }
            handler.flow_cancel = cancel.clone();
        }
    }
}

/// Serve the requests routed to one task thread (`name`) against the session
/// it loads on `launch`. `announces_session` is true for the one thread whose
/// session answers the client — see [`announce_session_load`].
fn task_thread(
    name: &str,
    from_thread_receiver: Receiver<dap::Request>,
    sender: Sender<DapMessage>,
    ctx_with_cached_launch: &Ctx,
    cached_launch: bool,
    run_to_entry: bool,
    announces_session: bool,
) -> Result<(), Box<dyn Error>> {
    // Track the trace folder + file currently loaded into `session` so we can
    // skip a redundant `setup()` reload when the renderer issues a duplicate
    // launch for the SAME trace.  Without this, every materialized DB trace
    // pays the full CTFS Db population cost twice (once from
    // backend-manager's dap_init and once from the renderer's
    // `dap-replay-selected` handshake), which can stretch ct-host startup
    // to 80+ seconds for non-trivial traces and time out tests waiting on
    // `ct/event-load` and `ct/load-calltrace-section` responses that are
    // queued behind the second reload.
    let mut loaded_trace_folder: Option<PathBuf> = None;
    let mut loaded_trace_file: Option<PathBuf> = None;
    let mut loaded_raw_diff_index: Option<String> = None;
    // The source-reading rule the loaded trace was set up with: a launch
    // that asks for a different one reloads rather than reusing it.
    let mut loaded_host_reads = HostSourceReads::default();

    // M24 — every dispatch path routes through a [`SessionHandler`].
    // The single-trace flow synthesises a one-entry session via
    // [`wrap_single_trace_as_session`] so the per-request routing
    // surface is the same whether the launch points at a `.ct` file
    // or a `session.toml`.
    let mut session: SessionHandler = if cached_launch {
        let for_launch = false;
        let cached_path = ctx_with_cached_launch.launch_trace_folder.clone();
        // First try the session.toml path. When the cached launch
        // points at a `session.toml`, route through `setup_session`;
        // otherwise fall back to the legacy single-trace flow.
        let session_manifest_path = if ctx_with_cached_launch.launch_program.is_none() {
            resolve_session_manifest_path(
                &ctx_with_cached_launch.launch_trace_folder,
                &ctx_with_cached_launch.launch_trace_file,
            )
        } else {
            None
        };
        let mut s = if let Some(manifest_path) = session_manifest_path {
            setup_session(
                &manifest_path,
                ctx_with_cached_launch.launch_raw_diff_index.clone(),
                &ctx_with_cached_launch.recreator_exe,
                ctx_with_cached_launch.restore_location.clone(),
                sender.clone(),
                for_launch,
                name,
                ctx_with_cached_launch.launch_rename_list.as_deref(),
                ctx_with_cached_launch.launch_host_source_reads,
            )
            .map_err(|e| {
                error!("launch error (session): {e:?}");
                format!("launch error: {e:?}")
            })?
        } else {
            let h = if let Some(program) = &ctx_with_cached_launch.launch_program {
                setup_live_program(
                    LiveProgramSetup {
                        program: program.clone(),
                        program_args: ctx_with_cached_launch.launch_program_args.clone(),
                        cwd: ctx_with_cached_launch.launch_cwd.clone(),
                        live_recording_dir: ctx_with_cached_launch.launch_live_recording_dir.clone(),
                    },
                    &ctx_with_cached_launch.recreator_exe,
                    sender.clone(),
                    for_launch,
                    name,
                    ctx_with_cached_launch.launch_rename_list.as_deref(),
                    ctx_with_cached_launch.launch_host_source_reads,
                )
            } else {
                setup(
                    &ctx_with_cached_launch.launch_trace_folder,
                    &ctx_with_cached_launch.launch_trace_file,
                    ctx_with_cached_launch.launch_raw_diff_index.clone(),
                    &ctx_with_cached_launch.recreator_exe,
                    ctx_with_cached_launch.restore_location.clone(),
                    sender.clone(),
                    for_launch,
                    name,
                    ctx_with_cached_launch.launch_rename_list.as_deref(),
                    ctx_with_cached_launch.launch_host_source_reads,
                )
            }
            .map_err(|e| {
                error!("launch error: {e:?}");
                format!("launch error: {e:?}")
            })?;
            // M24 backwards-compat: wrap the freshly-loaded
            // single-trace `Handler` in a synthetic `SessionHandler`
            // so the per-request routing surface is uniform.
            wrap_single_trace_as_session(h, cached_path.clone())
                .map_err(|e| -> String { format!("launch error (session wrap): {e:?}") })?
        };
        if ctx_with_cached_launch.launch_program.is_none() {
            loaded_trace_folder = Some(ctx_with_cached_launch.launch_trace_folder.clone());
            loaded_trace_file = Some(ctx_with_cached_launch.launch_trace_file.clone());
            loaded_raw_diff_index = ctx_with_cached_launch.launch_raw_diff_index.clone();
            loaded_host_reads = ctx_with_cached_launch.launch_host_source_reads;
        }
        // M29 §5.2 — emit `ct/listProcesses` on session-load. The
        // cached-launch path has just built a productive
        // SessionHandler (manifest-driven or single-trace wrap); the
        // frontend's process tree consumes this event without having
        // to race a follow-up request. Idempotent on re-load — every
        // launch dispatches a fresh snapshot.
        announce_session_load(announces_session, &mut s, &sender);
        s
    } else {
        // No cached launch yet → synthesise an empty single-trace
        // session whose underlying Handler has `.initialized == false`.
        // Requests are dropped until a `launch` arrives.
        // M29 §5.2 — no event is dispatched here: the placeholder
        // carries no real recording, and emitting at this point would
        // surface a misleading "no processes loaded" snapshot. The
        // event will fire from the subsequent `launch` branch once
        // the real session.toml / single-trace is materialised.
        let placeholder = Handler::new(
            TraceKind::Materialized,
            RecreatorArgs {
                name: name.to_string(),
                ..RecreatorArgs::default()
            },
            Box::new(Db::new(&PathBuf::from(""))),
        );
        wrap_single_trace_as_session(placeholder, PathBuf::from(""))
            .map_err(|e| -> String { format!("placeholder session wrap error: {e:?}") })?
    };

    // Set when a handler panics; while set, this thread refuses every request
    // but `launch` (see [`run_answering_panics`]).
    let mut poison: Option<ThreadPoison> = None;
    // Requests that arrived while this thread was busy; see
    // [`next_task_request`].
    let mut backlog = std::collections::VecDeque::new();

    loop {
        info!("waiting for new message from DAP server");
        let request = next_task_request(&from_thread_receiver, &mut backlog, &sender).map_err(|e| {
            error!("{name} thread recv error: {e:?}");
            format!("{name} thread recv error: {e:?}")
        })?;

        info!("  try to handle {:?}", request.command);
        if request.command == "launch" {
            // #689: every `?` below used to return from `task_thread`, killing
            // this worker thread with no message of any kind on the wire. The
            // body is therefore run as a closure so a failed launch becomes a
            // reported failure *and* the thread survives to serve the next
            // request — which is how the non-launch branch below has always
            // treated a failed request.
            //
            // The closure also runs under `catch_unwind` (see
            // [`run_answering_panics`]): a panic during setup would otherwise
            // end this thread just as the `?`s used to, and report nothing.
            // `session_loaded` says whether it replaced the session, which is
            // what clears a poisoned thread.
            let mut session_loaded = false;
            let launch_result = run_answering_panics(name, &request, || {
                let args = request.load_args::<dap::LaunchRequestArguments>()?;
                if let Some(folder) = &args.trace_folder {
                    let launch_trace_folder = folder.clone();
                    let launch_trace_file = resolve_launch_trace_file(folder, args.trace_file.as_ref());

                    info!("stored launch trace folder: {0:?}", launch_trace_folder);

                    let launch_raw_diff_index = args.raw_diff_index.clone();
                    let launch_host_reads = HostSourceReads::from_launch_argument(args.host_source_reads);
                    let session_manifest_path = resolve_session_manifest_path(&launch_trace_folder, &launch_trace_file);
                    // Only resolve the replay-worker executable for non-DB traces
                    // (see the parallel comment in the initial launch handler).
                    let recreator_exe = if session_manifest_path.is_some() {
                        // Preserve any explicit `recreator_exe` passed in the
                        // launch request; `setup_session` resolves on PATH
                        // lazily if any manifest entry is a native (rr/mcr)
                        // recording and no explicit path was supplied.
                        args.recreator_exe
                            .as_deref()
                            .filter(|path| !path.as_os_str().is_empty())
                            .map(launch_argument_exe)
                            .unwrap_or_default()
                    } else if is_db_trace(&launch_trace_folder, &launch_trace_file) {
                        info!("DB-based trace detected — skipping replay-worker resolution");
                        PathBuf::new()
                    } else {
                        resolve_recreator_exe(args.recreator_exe.clone())
                    };
                    let restore_location = args.restore_location.clone();

                    // Skip a redundant `setup()` reload when this launch targets
                    // the exact trace that the existing handler already serves.
                    // Comparison is conservative: same folder + same trace file +
                    // same raw_diff_index, and the previous setup completed,
                    // and the previous run was already a session-or-single-trace
                    // initialised cleanly.  When the launch carries a
                    // restore_location we still rerun setup so the position is
                    // applied via run_to_entry's restore branch.
                    let session_initialized = session.trace(0).map(|t| t.handler.initialized).unwrap_or(false);
                    let same_trace = loaded_trace_folder.as_ref() == Some(&launch_trace_folder)
                        && loaded_trace_file.as_ref() == Some(&launch_trace_file)
                        && loaded_raw_diff_index == launch_raw_diff_index
                        && loaded_host_reads == launch_host_reads
                        && session_initialized
                        && restore_location.is_none();

                    if same_trace {
                        info!(
                            "skipping duplicate launch for already-loaded trace {launch_trace_folder:?}/{launch_trace_file:?}"
                        );
                        // The renderer expects the launch acknowledgement to
                        // happen at the protocol level (handled by the receiving
                        // thread/main thread). We only need to avoid re-running
                        // the expensive CTFS Db population here.
                    } else if let Some(manifest_path) = session_manifest_path {
                        // M24 session.toml launch
                        let for_launch = run_to_entry;
                        // §P5.4 — per-launch arg wins; CLI default fills in.
                        let effective_rename_list = args
                            .rename_list
                            .clone()
                            .or_else(|| ctx_with_cached_launch.cli_default_rename_list.clone());
                        session = setup_session(
                            &manifest_path,
                            launch_raw_diff_index.clone(),
                            &recreator_exe,
                            restore_location,
                            sender.clone(),
                            for_launch,
                            name,
                            effective_rename_list.as_deref(),
                            launch_host_reads,
                        )
                        // #689: `inspect_err`, not `map_err` to a `String` — the
                        // formatting would destroy the concrete
                        // `ReplayWorkerStartError` that `launch_failure_text`
                        // downcasts to, and the quota refusal would arrive as an
                        // opaque blob again.
                        .inspect_err(|e| error!("session launch error: {e:?}"))?;
                        // M29 §5.2 — emit `ct/listProcesses` on
                        // session.toml re-load. Idempotent: each launch
                        // produces a fresh full snapshot.
                        announce_session_load(announces_session, &mut session, &sender);
                        session_loaded = true;
                        loaded_trace_folder = Some(launch_trace_folder);
                        loaded_trace_file = Some(launch_trace_file);
                        loaded_raw_diff_index = launch_raw_diff_index;
                        loaded_host_reads = launch_host_reads;
                    } else {
                        let for_launch = run_to_entry;
                        // §P5.4 — per-launch arg wins; CLI default fills in.
                        let effective_rename_list = args
                            .rename_list
                            .clone()
                            .or_else(|| ctx_with_cached_launch.cli_default_rename_list.clone());
                        let handler = setup(
                            &launch_trace_folder,
                            &launch_trace_file,
                            launch_raw_diff_index.clone(),
                            &recreator_exe,
                            restore_location,
                            sender.clone(),
                            for_launch,
                            name,
                            effective_rename_list.as_deref(),
                            launch_host_reads,
                        )
                        // #689: see the `inspect_err` note above — the concrete
                        // error type must survive to `launch_failure_text`.
                        .inspect_err(|e| error!("launch error: {e:?}"))?;
                        session = wrap_single_trace_as_session(handler, launch_trace_folder.clone())
                            .map_err(|e| -> String { format!("session wrap error: {e:?}") })?;
                        // M29 §5.2 — emit `ct/listProcesses` on single-
                        // trace launch. The synthetic single-trace
                        // session yields a one-entry process list with the
                        // recorded `.ct` file as `displayName`.
                        announce_session_load(announces_session, &mut session, &sender);
                        session_loaded = true;
                        loaded_trace_folder = Some(launch_trace_folder);
                        loaded_trace_file = Some(launch_trace_file);
                        loaded_raw_diff_index = launch_raw_diff_index;
                        loaded_host_reads = launch_host_reads;
                    }
                }
                if let Some(program) = &args.program
                    && args.trace_folder.is_none()
                {
                    let for_launch = run_to_entry;
                    let recreator_exe = resolve_recreator_exe(args.recreator_exe.clone());
                    // §P5.4 — per-launch arg wins; CLI default fills in.
                    let effective_rename_list = args
                        .rename_list
                        .clone()
                        .or_else(|| ctx_with_cached_launch.cli_default_rename_list.clone());
                    let handler = setup_live_program(
                        LiveProgramSetup {
                            program: PathBuf::from(program),
                            program_args: args.args.clone().unwrap_or_default(),
                            cwd: args.cwd.as_ref().map(PathBuf::from),
                            live_recording_dir: args.live_recording_dir.clone(),
                        },
                        &recreator_exe,
                        sender.clone(),
                        for_launch,
                        name,
                        effective_rename_list.as_deref(),
                        HostSourceReads::from_launch_argument(args.host_source_reads),
                    )
                    // #689: see the `inspect_err` note above — the concrete error
                    // type must survive to `launch_failure_text`.
                    .inspect_err(|e| error!("live launch error: {e:?}"))?;
                    session = wrap_single_trace_as_session(handler, PathBuf::from(""))
                        .map_err(|e| -> String { format!("live session wrap error: {e:?}") })?;
                    // M29 §5.2 — emit `ct/listProcesses` on live-program
                    // launch. Single-entry process list whose
                    // `displayName` falls back to the recording id (path
                    // is empty for live recordings until the recorder
                    // finishes).
                    announce_session_load(announces_session, &mut session, &sender);
                    session_loaded = true;
                    loaded_trace_folder = None;
                    loaded_trace_file = None;
                    loaded_raw_diff_index = None;
                }
                Ok(())
            });
            match launch_result {
                Ok(Ok(())) => {
                    if session_loaded {
                        poison = None;
                    }
                }
                Ok(Err(e)) => {
                    error!("launch error: {e:?}");
                    send_launch_failure_notification(&sender, &launch_failure_text(&*e));
                }
                Err(panic_text) => {
                    // The launch reports its failure with an event, not a
                    // response (the protocol-level `launch` response has
                    // already been sent), so the panic is reported the same
                    // way. A panic part-way through setup can leave the
                    // session half-replaced: poison it, and forget which trace
                    // was loaded so that the next `launch` reloads instead of
                    // taking the duplicate-launch shortcut.
                    send_launch_failure_notification(&sender, &panic_text);
                    poison = Some(ThreadPoison { panic: panic_text });
                    loaded_trace_folder = None;
                    loaded_trace_file = None;
                    loaded_raw_diff_index = None;
                }
            }
        } else if let Some(poison) = &poison {
            // A handler panicked on this thread earlier; its session is not
            // trusted until a `launch` loads the trace again (see
            // [`run_answering_panics`]).
            warn!("  '{name}' thread is poisoned, refusing {:?}", request.command);
            send_failed_response(&sender, &request, poison.refusal(name, &request.command));
        } else {
            // Any session whose primary trace is initialized is
            // dispatched through the session router. The router
            // delegates each request to the owning trace's
            // single-trace Handler (unchanged code path) per M24.
            let primary_initialized = session.trace(0).map(|t| t.handler.initialized).unwrap_or(false);
            // A `ct/load-flow` runs under a cancellation token, unless a newer
            // request of its mode reached the dispatcher before it could
            // start (`flow_supersession`).
            let flow_cancel = match load_flow_mode(&request).filter(|_| primary_initialized) {
                Some(mode) => match ctx_with_cached_launch.flow_supersession.begin(request.base.seq, mode) {
                    Ok(cancel) => Some(cancel),
                    Err(newer_seq) => {
                        info!(
                            "ct/load-flow {} superseded by ct/load-flow {newer_seq} before it started",
                            request.base.seq
                        );
                        send_failed_response(
                            &sender,
                            &request,
                            FlowSuperseded {
                                newer_seq,
                                started: false,
                            }
                            .to_string(),
                        );
                        continue;
                    }
                },
                None => None,
            };
            if primary_initialized {
                set_flow_cancel(&mut session, flow_cancel.clone());
                let is_move = is_cancellable_move(&request.command);
                if is_move {
                    set_move_cancel(&mut session, Some(ctx_with_cached_launch.move_cancel.clone()));
                }
                let res = run_answering_panics(name, &request, || {
                    handle_request_via_session(&mut session, request.clone(), sender.clone())
                });
                if is_move {
                    // A pause is for the move it was sent during: once that
                    // move is answered, it is spent.
                    set_move_cancel(&mut session, None);
                    ctx_with_cached_launch.move_cancel.store(false, Ordering::SeqCst);
                }
                if flow_cancel.is_some() {
                    set_flow_cancel(&mut session, None);
                    ctx_with_cached_launch.flow_supersession.finish(request.base.seq);
                }
                // A flow superseded while it ran is answered as superseded
                // whatever its walk made of the stopped replay (an error, or
                // a partial result `Handler::load_flow` did not deliver).
                let res = match (res, flow_cancel.as_ref().and_then(FlowCancel::superseded_by)) {
                    (Ok(Err(_)), Some(newer_seq)) => Ok(Err(Box::new(FlowSuperseded {
                        newer_seq,
                        started: true,
                    }) as Box<dyn Error>)),
                    (res, _) => res,
                };
                match res {
                    Ok(Ok(())) => {}
                    Ok(Err(e)) => {
                        warn!("  handle_request error in thread: {e:?}");
                        // Send an error response back to the daemon so it does not
                        // wait indefinitely for events that will never arrive
                        // (e.g., a `stopped` event after an unrecognized
                        // navigation command like `ct/goto-ticks`). The thread
                        // goes on serving: a handler that returns `Err` is
                        // expected to leave its session consistent.
                        send_failed_response(&sender, &request, format!("{e}"));
                    }
                    Err(panic_text) => {
                        // Answer the request that panicked, then stop serving
                        // from a session the panic may have left half-changed.
                        // The trace is forgotten so that a `launch` of the same
                        // trace reloads it.
                        send_failed_response(&sender, &request, panic_text.clone());
                        poison = Some(ThreadPoison { panic: panic_text });
                        loaded_trace_folder = None;
                        loaded_trace_file = None;
                        loaded_raw_diff_index = None;
                    }
                }
            } else {
                // #689: this branch used to drop the request silently, and
                // that was survivable only because a failed launch KILLED this
                // thread — `handle_message`'s dead-channel arm (:2714-2745)
                // then answered every later request `success: false`. Now that
                // a failed launch leaves the thread alive and uninitialized,
                // dropping here would turn a previously-answered request into
                // an unanswered one, which is the very hang this milestone
                // exists to remove. Answer it instead, the same way the
                // initialized-but-failing arm above does.
                warn!("  handler NOT initialized, refusing {:?}", request.command);
                send_failed_response(
                    &sender,
                    &request,
                    format!(
                        "no trace is loaded in the '{name}' thread; cannot service {}",
                        request.command
                    ),
                );
            }
        }
    }
    // Ok(())
}

#[cfg(feature = "io-transport")]
fn handle_client<W>(
    receiver: Receiver<DapMessage>,
    _receiving_thread: &thread::JoinHandle<Result<(), String>>,
    writer: W,
    cli_default_rename_list: Option<PathBuf>,
) -> Result<(), Box<dyn Error>>
where
    W: std::io::Write + Send + 'static,
{
    use log::error;

    let mut ctx = Ctx {
        cli_default_rename_list,
        ..Ctx::default()
    };

    // TODO: start stable/other threads here

    let (sending_sender, sending_receiver) = mpsc::channel();

    let builder = thread::Builder::new().name("sending".to_string());
    let disconnect_response_written = ctx.disconnect_response_written.clone();
    let _sending_thread = builder.spawn(move || -> Result<(), String> {
        let mut send_seq = 0i64;
        let mut transport: Box<dyn DapTransport> = Box::new(writer);
        loop {
            info!("wait for next message from dap server/task threads");
            let msg: DapMessage = sending_receiver.recv().map_err(|e| {
                error!("sending thread: recv error: {e:?}");
                format!("sending thread: recv error: {e:?}")
            })?;
            let msg_with_seq = patch_message_seq(&msg, send_seq);
            send_seq += 1;
            transport.send(&msg_with_seq).map_err(|e| {
                error!("transport send error: {e:}");
                format!("transport send error: {e:}")
            })?;
            if let DapMessage::Response(resp) = &msg_with_seq
                && resp.command == "disconnect"
            {
                disconnect_response_written.store(true, Ordering::SeqCst);
            }
        }
    })?;

    let (to_stable_sender, from_stable_receiver) = mpsc::channel::<dap::Request>();
    ctx.to_stable_sender = Some(to_stable_sender);
    let stable_sending_sender = sending_sender.clone();
    let stable_ctx = ctx.clone();

    info!("create stable thread");
    let cached_launch = false;
    let run_to_entry = true;
    let announces_session = true;
    let builder = thread::Builder::new().name("stable".to_string());
    let _stable_thread_handle = builder.spawn(move || -> Result<(), String> {
        task_thread(
            "stable",
            from_stable_receiver,
            stable_sending_sender,
            &stable_ctx,
            cached_launch,
            run_to_entry,
            announces_session,
        )
        .map_err(|e| {
            error!("task_thread error: {e:?}");
            format!("task_thread error: {e:?}")
        })?;
        Ok(())
    })?;

    // start flow here; send to it
    // or start new each time; send to it?

    let (to_flow_sender, from_flow_receiver) = mpsc::channel::<dap::Request>();
    ctx.to_flow_sender = Some(to_flow_sender);
    let flow_sending_sender = sending_sender.clone();
    let flow_ctx = ctx.clone();

    info!("create flow thread");
    let cached_launch = false;
    let run_to_entry = false;
    let announces_session = false;
    let builder = thread::Builder::new().name("flow".to_string());
    let _flow_thread_handle = builder.spawn(move || -> Result<(), String> {
        task_thread(
            "flow",
            from_flow_receiver,
            flow_sending_sender,
            &flow_ctx,
            cached_launch,
            run_to_entry,
            announces_session,
        )
        .map_err(|e| {
            error!("task_thread error: {e:?}");
            format!("task_thread error: {e:?}")
        })?;
        Ok(())
    })?;

    let (to_tracepoint_sender, from_tracepoint_receiver) = mpsc::channel::<dap::Request>();
    ctx.to_tracepoint_sender = Some(to_tracepoint_sender);
    let tracepoint_sending_sender = sending_sender.clone();
    let tracepoint_ctx = ctx.clone();

    info!("create tracepoint thread");
    let cached_launch = false;
    let run_to_entry = false;
    let announces_session = false;
    let builder = thread::Builder::new().name("tracepoint".to_string());
    let _tracepoint_thread_handle = builder.spawn(move || -> Result<(), String> {
        task_thread(
            "tracepoint",
            from_tracepoint_receiver,
            tracepoint_sending_sender,
            &tracepoint_ctx,
            cached_launch,
            run_to_entry,
            announces_session,
        )
        .map_err(|e| {
            error!("task_thread error: {e:?}");
            format!("task_thread error: {e:?}")
        })?;
        Ok(())
    })?;

    loop {
        info!("waiting for new message from receiver");
        let msg = receiver.recv()?;
        // for now only handle requests here
        if let DapMessage::Request(request) = msg.clone() {
            // setups other worker threads
            if request.command == "launch" {
                if let Some(to_flow_sender) = ctx.to_flow_sender.clone()
                    && let Err(e) = to_flow_sender.send(request.clone())
                {
                    error!("flow send launch error: {e:?}");
                }

                if let Some(to_tracepoint_sender) = ctx.to_tracepoint_sender.clone()
                    && let Err(e) = to_tracepoint_sender.send(request.clone())
                {
                    error!("tracepoint send launch error: {e:?}");
                }
            }

            // handle all requests here: including `launch` from actually stable thread
            match request.command.as_str() {
                // A PAUSE IS ANSWERED HERE, never queued: the move it stops is
                // running on the `stable` thread, and a request queued behind
                // it would be read only once the move had landed. The move
                // stops at its next cancellation point and lands where it got
                // to, answered as moves always are (`stopped`,
                // `ct/complete-move`, its response).
                "pause" => {
                    ctx.move_cancel.store(true, Ordering::SeqCst);
                    let response = DapMessage::Response(dap::Response {
                        base: dap::ProtocolMessage {
                            seq: 0,
                            type_: "response".to_string(),
                        },
                        request_seq: request.base.seq,
                        success: true,
                        command: request.command.clone(),
                        message: None,
                        body: serde_json::json!({}),
                    });
                    if let Err(e) = sending_sender.send(response) {
                        error!("pause response send error: {e:?}");
                    }
                }
                // The flow thread's handler keeps the uncut values behind the
                // flows it sent, so their continuation is answered there too.
                "ct/load-flow" | "ct/load-flow-value-elements" => {
                    // A `ct/load-flow` is announced before it is forwarded:
                    // from now on it is the newest of its mode, and a flow of
                    // that mode running on the flow thread is stopped and
                    // answered as superseded (`flow_supersession`). A request
                    // whose arguments do not parse supersedes nothing; its
                    // handler refuses it. A value-elements continuation has
                    // no flow mode (`load_flow_mode`) and supersedes nothing.
                    if let Some(mode) = load_flow_mode(&request) {
                        ctx.flow_supersession.arrived(request.base.seq, mode);
                    }
                    if let Some(to_flow_sender) = ctx.to_flow_sender.clone()
                        && let Err(e) = to_flow_sender.send(request.clone())
                    {
                        error!("flow send request error: {e:?}");
                    }
                }
                "ct/event-load"
                | "ct/run-tracepoints"
                | "ct/setup-trace-session"
                | "ct/update-table"
                | "ct/load-terminal"
                | "ct/load-terminal-lines"
                | "ct/tracepoint-toggle"
                | "ct/tracepoint-delete"
                | "ct/load-history" => {
                    // TODO: separate load-history
                    if let Some(to_tracepoint_sender) = ctx.to_tracepoint_sender.clone()
                        && let Err(e) = to_tracepoint_sender.send(request.clone())
                    {
                        error!("tracepoint send request error: {e:?}");
                    }
                }
                _ => {
                    // processes or sends to stable
                    // including `launch` again
                    let res = handle_message(&msg, sending_sender.clone(), &mut ctx);
                    if let Err(e) = res {
                        error!("handle_message error: {e:?}");
                    }
                    if ctx.should_terminate {
                        break;
                    }
                }
            }
        }
    }

    Ok(())
}

// ── Tests ──────────────────────────────────────────────────────────────
//
// These tests pin the MCR-detection behaviour added in F5a Phase B for
// the WASM browser-replay path. They drive `is_mcr_ctfs_container`
// directly with crafted CTFS containers because constructing a fully
// initialised `Handler` (the return type of `setup_from_vfs`) requires
// a live DAP message channel and a populated VFS — both heavyweight
// for a unit test.
#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;
    use crate::ctfs_trace_reader::ctfs_container::{CtfsReader, write_minimal_ctfs};
    use crate::ctfs_trace_reader::meta_dat::{
        FLAG_HAS_MCR_FIELDS, META_DAT_VERSION, McrFields, MetaDat, serialize_meta_dat,
    };
    use crate::materialized_source::TEST_ORACLE_OUTPUT_ERROR;

    /// Build a `meta.dat` payload with the `FlagHasMcrFields` bit set.
    /// The MCR sub-block is filled with plausible-but-arbitrary values:
    /// we only care that the bit is set so the parser exposes
    /// `mcr.is_some()`.
    fn mcr_meta_dat_bytes() -> Vec<u8> {
        serialize_meta_dat(&MetaDat {
            version: META_DAT_VERSION,
            flags: FLAG_HAS_MCR_FIELDS,
            recording_id: "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb".to_owned(),
            program: "/usr/bin/example".to_owned(),
            args: vec!["arg0".to_owned()],
            workdir: "/tmp/run".to_owned(),
            recorder_id: "mcr".to_owned(),
            ext_flags: 0,
            mcr: Some(McrFields {
                tick_source: 1,
                total_threads: 1,
                atomic_mode: 0,
                total_events: 0,
                total_checkpoints: 0,
                start_time_unix_us: 0,
                platform: "linux-x86_64".to_owned(),
                tick_granularity: "instruction".to_owned(),
                tick_source_str: "rdtsc".to_owned(),
                atomic_mode_str: "seq_cst".to_owned(),
                start_time_str: "1970-01-01T00:00:00Z".to_owned(),
                hook_profile: String::new(),
                hook_strategies: Vec::new(),
            }),
            replay_launch: None,
            layout_snapshot: None,
            filter_provenance: Vec::new(),
            has_filter_provenance: false,
        })
    }

    /// Build a `meta.dat` payload for a materialised (non-MCR) trace.
    fn non_mcr_meta_dat_bytes() -> Vec<u8> {
        serialize_meta_dat(&MetaDat {
            version: META_DAT_VERSION,
            flags: 0,
            recording_id: "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb".to_owned(),
            program: "/usr/bin/ruby".to_owned(),
            args: vec!["script.rb".to_owned()],
            workdir: "/srv/proj".to_owned(),
            recorder_id: "ruby".to_owned(),
            ext_flags: 0,
            mcr: None,
            replay_launch: None,
            layout_snapshot: None,
            filter_provenance: Vec::new(),
            has_filter_provenance: false,
        })
    }

    /// Read a fixture container into an in-memory `CtfsReader`.
    fn read_ctfs(path: &Path) -> CtfsReader {
        let bytes = std::fs::read(path).unwrap();
        CtfsReader::from_bytes(bytes).unwrap()
    }

    /// Positive case: a CTFS container whose `meta.dat` has the MCR
    /// flag bit set must be classified as MCR. This mirrors what a live
    /// recording produced by `codetracer-native-recorder` writes.
    #[test]
    fn is_mcr_ctfs_container_detects_flag_has_mcr_fields() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("mcr.ct");

        let dat = mcr_meta_dat_bytes();
        // Live MCR traces ship per-thread streams instead of materialised
        // DB files; include a placeholder thread stream to exercise the
        // realistic file layout, even though `is_mcr_ctfs_container`
        // only inspects `meta.dat`.
        write_minimal_ctfs(&ct_path, &[("meta.dat", &dat), ("t00000000000", b"")]).unwrap();

        let mut ctfs = read_ctfs(&ct_path);
        assert!(
            is_mcr_ctfs_container(&mut ctfs),
            "expected meta.dat with FlagHasMcrFields to be classified as MCR",
        );
    }

    /// A container of another version is refused by name, not routed on as if
    /// it were no container (`ctfs-container.md` §2).
    #[test]
    fn a_container_of_another_version_is_refused_by_name() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("old.ct");
        write_minimal_ctfs(&ct_path, &[("meta.dat", &non_mcr_meta_dat_bytes())]).unwrap();
        assert!(refuse_unreadable_ctfs_version(&ct_path).is_ok());

        let mut bytes = std::fs::read(&ct_path).unwrap();
        bytes[5] = 4;
        std::fs::write(&ct_path, &bytes).unwrap();
        // `.to_string()` because the refusal is now a typed
        // [`ContainerVersionRefusal`] rather than a `String`. The assertion is
        // unchanged and still reads the same sentence: the type exists so the
        // sentence survives `launch_failure_text`'s `{err:?}` and can be told
        // apart from an engine that went quiet, neither of which a `String`
        // could do. What it SAYS was already right.
        let err = refuse_unreadable_ctfs_version(&ct_path).unwrap_err().to_string();
        assert!(err.contains("version 4") && err.contains("versions 5 and 6"), "{err}");

        // The legacy runtime_tracing binary shares the magic with version 0.
        bytes[5] = 0;
        std::fs::write(&ct_path, &bytes).unwrap();
        assert!(refuse_unreadable_ctfs_version(&ct_path).is_ok());
    }

    /// Stamp a superseded schema version over serialized `meta.dat` bytes
    /// (u16 LE at bytes 4..6, after the `CTMD` magic). The serializer cannot
    /// write a superseded version, that being what the bump means; v6 and v7
    /// differ only in this field (`internal-files.md`, "v7").
    fn with_meta_dat_version(mut bytes: Vec<u8>, version: u16) -> Vec<u8> {
        assert_eq!(&bytes[0..4], b"CTMD");
        bytes[4..6].copy_from_slice(&version.to_le_bytes());
        bytes
    }

    /// A readable container whose `meta.dat` schema version this build
    /// refuses is refused by name, with the reader's own sentence — not left
    /// to fail the open and fall through to the replay-worker path.
    #[test]
    fn a_meta_dat_of_another_version_is_refused_by_name() {
        let dir = tempfile::tempdir().unwrap();

        // CONTROL: the current version passes, so the arm below discriminates
        // on the version rather than refusing every container.
        let current = dir.path().join("current.ct");
        write_minimal_ctfs(&current, &[("meta.dat", &non_mcr_meta_dat_bytes()), ("steps.dat", b"")]).unwrap();
        assert!(refuse_unreadable_meta_dat_version(&current).is_ok());

        let old = dir.path().join("v6.ct");
        let v6 = with_meta_dat_version(non_mcr_meta_dat_bytes(), 6);
        write_minimal_ctfs(&old, &[("meta.dat", &v6), ("steps.dat", b"")]).unwrap();
        assert!(
            refuse_unreadable_ctfs_version(&old).is_ok(),
            "the container header is at a readable version; only meta.dat is superseded"
        );
        let refusal = refuse_unreadable_meta_dat_version(&old).unwrap_err();
        assert_eq!(refusal.container, old);
        let err = refusal.to_string();
        assert!(
            err.contains("meta.dat: version 6 is not readable")
                && err.contains(&format!("reads version {META_DAT_VERSION} only")),
            "{err}"
        );
        assert!(err.contains("Re-record"), "{err}");
    }

    /// A `meta.dat` problem that is not its version is the reader's to
    /// report from the open, and a native (MCR) recording is the replay
    /// worker's to judge: neither is refused by the version probe.
    #[test]
    fn the_meta_dat_version_probe_refuses_only_a_non_mcr_version() {
        let dir = tempfile::tempdir().unwrap();

        let mcr_v6 = dir.path().join("mcr-v6.ct");
        let bytes = with_meta_dat_version(mcr_meta_dat_bytes(), 6);
        write_minimal_ctfs(&mcr_v6, &[("meta.dat", &bytes), ("steps.dat", b"")]).unwrap();
        assert!(refuse_unreadable_meta_dat_version(&mcr_v6).is_ok());

        let corrupt = dir.path().join("corrupt.ct");
        write_minimal_ctfs(&corrupt, &[("meta.dat", &[0u8; 4]), ("steps.dat", b"")]).unwrap();
        assert!(refuse_unreadable_meta_dat_version(&corrupt).is_ok());

        let no_meta = dir.path().join("no-meta.ct");
        write_minimal_ctfs(&no_meta, &[("steps.dat", b"")]).unwrap();
        assert!(refuse_unreadable_meta_dat_version(&no_meta).is_ok());

        let not_a_container = dir.path().join("plain.ct");
        std::fs::write(&not_a_container, b"not a container").unwrap();
        assert!(refuse_unreadable_meta_dat_version(&not_a_container).is_ok());
    }

    /// MCR native recordings may carry stream names that overlap with
    /// materialised DB traces. The DAP launch classifier must still send them
    /// to the native replay-worker path instead of opening them as DB traces,
    /// where source locations collapse to `<unknown>`.
    #[test]
    fn mcr_ctfs_with_steps_dat_is_not_db_trace() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("mcr-with-steps.ct");

        let dat = mcr_meta_dat_bytes();
        write_minimal_ctfs(
            &ct_path,
            &[
                ("meta.dat", &dat),
                ("steps.dat", b"native stream placeholder"),
                ("t00000000000", b""),
            ],
        )
        .unwrap();

        assert!(
            !is_codetracer_ctfs_file(&ct_path),
            "MCR traces must not be classified as materialised DB CTFS containers even when steps.dat is present",
        );
        assert!(
            !is_db_trace(dir.path(), Path::new("mcr-with-steps.ct")),
            "MCR traces must resolve through the replay-worker path, not the DB trace path",
        );
    }

    /// A container carrying a member that is not part of the trace format
    /// (`events.log`, `events.fmt`) is sent to the DB trace path — whatever
    /// else it carries, MCR fields included — so that opening it refuses it
    /// by name instead of starting a replay worker that cannot read it either.
    #[test]
    fn ctfs_carrying_a_retired_member_is_routed_to_its_refusal() {
        let dir = tempfile::tempdir().unwrap();
        for (meta, label) in [(non_mcr_meta_dat_bytes(), "plain"), (mcr_meta_dat_bytes(), "mcr")] {
            for member in ["events.log", "events.fmt"] {
                let name = format!("{label}-{member}.ct");
                let ct_path = dir.path().join(&name);
                write_minimal_ctfs(&ct_path, &[("meta.dat", &meta), (member, b"")]).unwrap();
                assert!(
                    is_db_trace(dir.path(), Path::new(&name)),
                    "{name}: a container carrying {member} must reach the DB reader's refusal",
                );
                let err = match crate::ctfs_trace_reader::CTFSTraceReader::open(&ct_path) {
                    Ok(_) => panic!("{name}: the DB reader opened a container carrying {member}"),
                    Err(e) => e.to_string(),
                };
                assert!(
                    err.contains(member),
                    "{name}: the refusal does not name {member}: {err}"
                );
            }
        }
    }

    /// Negative case: a materialised trace
    /// with `meta.dat` but no MCR fields must NOT be classified as MCR
    /// — otherwise we would regress every existing browser-replay user.
    #[test]
    fn is_mcr_ctfs_container_rejects_materialized_trace() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("materialized.ct");

        let dat = non_mcr_meta_dat_bytes();
        write_minimal_ctfs(&ct_path, &[("meta.dat", &dat), ("steps.dat", b"placeholder")]).unwrap();

        let mut ctfs = read_ctfs(&ct_path);
        assert!(
            !is_mcr_ctfs_container(&mut ctfs),
            "materialised trace without FlagHasMcrFields must not be classified as MCR",
        );
    }

    /// A `.ct` container with no metadata files at all must not be
    /// classified as MCR — the helper has to be tolerant of missing
    /// metadata so callers can fall through to their normal open path
    /// without seeing spurious errors.
    #[test]
    fn is_mcr_ctfs_container_handles_no_metadata() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("empty.ct");

        // Provide a single placeholder file so the CTFS container is
        // valid but carries neither `meta.dat` nor `meta.json`.
        write_minimal_ctfs(&ct_path, &[("t00000000000", b"")]).unwrap();

        let mut ctfs = read_ctfs(&ct_path);
        assert!(
            !is_mcr_ctfs_container(&mut ctfs),
            "a .ct with no metadata must not classify as MCR",
        );
    }

    /// A corrupted `meta.dat` is treated as "not classifiable as MCR"
    /// rather than as an error: `setup_from_vfs` will then call
    /// `CTFSTraceReader::from_bytes` which produces a typed error
    /// surfaced to the user. We verify that the helper itself does not
    /// panic on garbage input.
    #[test]
    fn is_mcr_ctfs_container_tolerates_corrupt_meta_dat() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("corrupt.ct");

        // Bytes too short to even contain the 8-byte header — guarantees
        // a `MetaDatError::TooShort` from the parser.
        let bad_dat = [0u8; 4];
        write_minimal_ctfs(&ct_path, &[("meta.dat", &bad_dat)]).unwrap();

        let mut ctfs = read_ctfs(&ct_path);
        assert!(
            !is_mcr_ctfs_container(&mut ctfs),
            "corrupt meta.dat must be treated as not-MCR so the typed error surfaces later",
        );
    }

    // ── Launch trace-file resolution ───────────────────────────────────
    //
    // `launch` is handled in more than one place: `handle_message`
    // stores the resolution on `Ctx` (which the flow and tracepoint
    // worker threads then replay through their cached launch), and
    // `task_thread` re-resolves it from the request arguments for the
    // stable thread. If the two disagree about what a *folder holding a
    // `session.toml`* means, the failure is silent: the stable thread
    // opens the whole session while the workers open one member, or
    // vice versa, and nothing errors.
    //
    // `cross_process_three_trace_dap_test::a_session_folder_launches_as_the_whole_session`
    // covers the `task_thread` side end to end against the real fixture.
    // The tests below cover the shared resolver and, specifically, the
    // `handle_message` side — which that integration test does *not*
    // exercise, as reverting it alone leaves the suite green.

    /// Minimal on-disk session: a `session.toml` next to a member that
    /// would auto-detect as a single trace if the manifest were ignored.
    fn write_session_fixture(dir: &Path) {
        std::fs::write(dir.join(SESSION_MANIFEST_FILE), "version = 1\n").unwrap();
        std::fs::write(dir.join("trace.ct"), b"").unwrap();
    }

    /// Build a DAP `launch` request naming `folder` as `traceFolder`,
    /// exactly as `src/frontend/middleware.nim` sends it.
    fn launch_request_for_folder(folder: &Path) -> dap::Request {
        dap::Request {
            base: ProtocolMessage {
                seq: 1,
                type_: "request".to_string(),
            },
            command: "launch".to_string(),
            arguments: json!({ "traceFolder": folder }),
        }
    }

    #[test]
    fn resolve_launch_trace_file_prefers_a_session_manifest_over_a_member() {
        let dir = tempfile::tempdir().unwrap();
        write_session_fixture(dir.path());
        assert_eq!(
            resolve_launch_trace_file(dir.path(), None),
            PathBuf::from(SESSION_MANIFEST_FILE),
            "a folder carrying a session.toml must launch as the session, not as the trace.ct beside it",
        );
        assert!(
            resolve_session_manifest_path(dir.path(), Path::new(SESSION_MANIFEST_FILE)).is_some(),
            "the resolved pair must route through setup_session",
        );
    }

    #[test]
    fn resolve_launch_trace_file_accepts_the_manifest_path_itself() {
        let dir = tempfile::tempdir().unwrap();
        write_session_fixture(dir.path());
        let manifest = dir.path().join(SESSION_MANIFEST_FILE);
        assert_eq!(
            resolve_launch_trace_file(&manifest, None),
            PathBuf::new(),
            "a traceFolder that IS the manifest needs no per-launch trace file",
        );
    }

    #[test]
    fn resolve_launch_trace_file_honours_an_explicit_trace_file() {
        let dir = tempfile::tempdir().unwrap();
        write_session_fixture(dir.path());
        let explicit = PathBuf::from("other.ct");
        assert_eq!(
            resolve_launch_trace_file(dir.path(), Some(&explicit)),
            explicit,
            "an explicit trace_file always wins",
        );
    }

    #[test]
    fn resolve_launch_trace_file_auto_detects_a_single_recording() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("recording.ct"), b"").unwrap();
        assert_eq!(
            resolve_launch_trace_file(dir.path(), None),
            PathBuf::from("recording.ct"),
        );

        let empty = tempfile::tempdir().unwrap();
        assert_eq!(
            resolve_launch_trace_file(empty.path(), None),
            PathBuf::from("trace.ct"),
            "with nothing to detect, fall back to the canonical name so setup()'s error names it",
        );
    }

    /// The `handle_message` launch handler must reach the same
    /// conclusion the stable thread does. Reverting it to a plain
    /// auto-detect leaves `a_session_folder_launches_as_the_whole_session`
    /// green, so this is the only guard on that half.
    #[test]
    fn handle_message_launch_resolves_a_session_folder_to_its_manifest() {
        let dir = tempfile::tempdir().unwrap();
        write_session_fixture(dir.path());

        let (sender, _receiver) = std::sync::mpsc::channel::<DapMessage>();
        let mut ctx = Ctx::default();
        let request = launch_request_for_folder(dir.path());
        handle_message(&DapMessage::Request(request), sender, &mut ctx).unwrap();

        assert_eq!(
            ctx.launch_trace_file,
            PathBuf::from(SESSION_MANIFEST_FILE),
            "handle_message must store the manifest, not an auto-detected member",
        );
        assert!(
            resolve_session_manifest_path(&ctx.launch_trace_folder, &ctx.launch_trace_file).is_some(),
            "the stored launch must route the cached-launch worker threads through setup_session",
        );
        assert_eq!(
            ctx.recreator_exe,
            PathBuf::new(),
            "a session resolves its replay-worker exe per member, so the session-level value stays unset",
        );
    }

    /// The same handler must keep resolving an ordinary single
    /// recording, so the session branch cannot be "fixed" by making
    /// every folder look like a session.
    #[test]
    fn handle_message_launch_still_auto_detects_a_single_recording() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("recording.ct"), b"").unwrap();

        let (sender, _receiver) = std::sync::mpsc::channel::<DapMessage>();
        let mut ctx = Ctx::default();
        let request = launch_request_for_folder(dir.path());
        handle_message(&DapMessage::Request(request), sender, &mut ctx).unwrap();

        assert_eq!(ctx.launch_trace_file, PathBuf::from("recording.ct"));
        assert!(resolve_session_manifest_path(&ctx.launch_trace_folder, &ctx.launch_trace_file).is_none(),);
    }

    /// A well-formed `trace.json` event stream: the shape the pure-Python
    /// and pure-Ruby test oracles write.  Well-formed on purpose, so a
    /// refusal below is a refusal of the format and not a parse error.
    fn oracle_trace_json() -> Vec<u8> {
        use codetracer_trace_types::{
            CallRecord, FunctionId, FunctionRecord, Line, PathId, StepRecord, TraceLowLevelEvent,
        };
        let events: Vec<TraceLowLevelEvent> = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/oracle/main.py")),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "<module>".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(1),
            }),
        ];
        serde_json::to_vec(&events).unwrap()
    }

    fn setup_error(trace_folder: &Path, trace_file: &Path) -> String {
        let (sender, _receiver) = std::sync::mpsc::channel::<DapMessage>();
        match setup(
            trace_folder,
            trace_file,
            None,
            Path::new(""),
            None,
            sender,
            false,
            "oracle-test",
            None,
            HostSourceReads::Allowed,
        ) {
            Ok(_) => panic!("{} was opened as a recording", trace_folder.join(trace_file).display()),
            Err(e) => e.to_string(),
        }
    }

    #[test]
    fn the_debugger_refuses_a_trace_json_folder_as_test_oracle_output() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("trace.json"), oracle_trace_json()).unwrap();
        let launched_as = resolve_launch_trace_file(dir.path(), None);
        let message = setup_error(dir.path(), &launched_as);
        assert!(message.contains(TEST_ORACLE_OUTPUT_ERROR), "got: {message}");
        assert!(
            message.contains(&dir.path().display().to_string()),
            "the refusal must name the path; got: {message}"
        );
    }

    #[test]
    fn the_debugger_refuses_a_trace_json_file_as_test_oracle_output() {
        let dir = tempfile::tempdir().unwrap();
        let json = dir.path().join("trace.json");
        std::fs::write(&json, oracle_trace_json()).unwrap();
        let message = setup_error(&json, Path::new(""));
        assert!(message.contains(TEST_ORACLE_OUTPUT_ERROR), "got: {message}");
    }

    // ── A container version this build refuses ───────────────────────
    //
    // `refuse_unreadable_ctfs_version` decided this correctly already; what it
    // could not do was get the answer out. These arms pin the two steps that
    // carry it: the refusal survives as a TYPE, and `launch_failure_text`
    // renders that type's sentence rather than its debug form. See
    // [`ContainerVersionRefusal`].

    /// A container at a version this build does not read is refused, TYPED,
    /// and the text a client receives is the sentence and not an escaped Rust
    /// literal.
    ///
    /// Hermetic: the container is five header bytes written here, so the arm
    /// depends on no committed fixture and cannot be quietly turned into a
    /// test of nothing by a re-recording. Version 4 because that is the
    /// version the recordings in the field carry; the assertion is on what the
    /// refusal SAYS, so it holds for any version outside the readable set.
    #[test]
    fn a_container_version_this_build_cannot_read_is_refused_by_name_and_by_type() {
        let dir = tempfile::tempdir().unwrap();
        let container = dir.path().join("trace.ct");
        // Magic, then the version byte. Nothing else is read before the
        // version gate, which is the point of probing the header rather than
        // asking a reader that will not open it.
        std::fs::write(&container, [0xC0u8, 0xDE, 0x72, 0xAC, 0xE2, 4, 0, 0]).unwrap();

        let typed = refuse_unreadable_ctfs_version(&container)
            .expect_err("a container at an unreadable version must be refused");

        let boxed: Box<dyn Error> = Box::new(typed.clone());
        let user_facing = launch_failure_text(&*boxed);
        assert_eq!(
            user_facing,
            typed.to_string(),
            "the user-facing text must be the type's `Display`. With the downcast removed it is \
             `{{err:?}}`, and the sentence reaches the user as an escaped Rust literal."
        );
        assert!(
            !user_facing.contains('\\'),
            "a debug-escaped message has reached the user: {user_facing}"
        );
        assert!(
            user_facing.contains("container version 4"),
            "the version FOUND must reach the user: {user_facing}"
        );
        assert!(
            user_facing.contains(&container.display().to_string()),
            "the refusal must name the recording it is about: {user_facing}"
        );
        assert!(
            !user_facing.to_lowercase().contains("corrupt"),
            "an intact recording from an older recorder is not corrupt: {user_facing}"
        );
    }

    /// THE CONTROL. The probe refuses one thing, not everything: a container
    /// at a version this build reads is not refused, and neither is a file
    /// that is not a container at all.
    ///
    /// Without this, the arm above is satisfied by a probe that refuses every
    /// path it is handed — which would take every working recording, and every
    /// legacy `trace.bin`, off the paths that serve them.
    #[test]
    fn the_version_probe_refuses_only_an_unreadable_container() {
        use crate::ctfs_trace_reader::ctfs_container::CTFS_VERSION;
        let dir = tempfile::tempdir().unwrap();

        let readable = dir.path().join("readable.ct");
        std::fs::write(&readable, [0xC0u8, 0xDE, 0x72, 0xAC, 0xE2, CTFS_VERSION, 0, 0]).unwrap();
        assert!(
            refuse_unreadable_ctfs_version(&readable).is_ok(),
            "a container at the version this build writes must not be refused"
        );

        // Version byte 0 is the legacy `runtime_tracing` binary stream, which
        // shares the magic and is NOT a container; it has its own loader
        // further down `setup` and must reach it.
        let legacy = dir.path().join("trace.bin");
        std::fs::write(&legacy, [0xC0u8, 0xDE, 0x72, 0xAC, 0xE2, 0, 0, 0]).unwrap();
        assert!(
            refuse_unreadable_ctfs_version(&legacy).is_ok(),
            "the legacy binary stream is not a container and must not be refused as one"
        );

        let not_a_container = dir.path().join("notes.txt");
        std::fs::write(&not_a_container, b"this is not a recording").unwrap();
        assert!(
            refuse_unreadable_ctfs_version(&not_a_container).is_ok(),
            "a file that is not a CTFS container must not be refused on version"
        );

        let absent = dir.path().join("absent.ct");
        assert!(
            refuse_unreadable_ctfs_version(&absent).is_ok(),
            "a path that does not exist is not a version refusal; `setup`'s own error owns it"
        );
    }

    /// A folder with no container at all still reaches the replay-worker
    /// path's own error, so the refusal above has not been turned into a
    /// catch-all for every way a launch can fail.
    #[test]
    fn a_folder_with_no_container_still_reaches_the_replay_worker_path() {
        let dir = tempfile::tempdir().unwrap();
        let message = setup_error(dir.path(), Path::new("trace.ct"));
        assert!(
            !message.contains("container version"),
            "a folder with no container must not be reported as a version refusal: {message}"
        );
        assert!(
            message.contains("replay-worker"),
            "the fall-through to the replay-worker path must be intact: {message}"
        );
    }

    // ── Browser handshake order-independence ──────────────────────────
    //
    // `handle_message_browser` used to build its `Handler` only from the
    // `configurationDone` arm, which reads the folder that only `launch`
    // populates.  A client sending `initialize → configurationDone →
    // launch` (what `src/frontend/viewmodel/sdk/debugger_session.nim`
    // sends) therefore got three `success: true` responses and then
    // permanent silence: no handler existed, so every later request was
    // dropped by the fallthrough arm with no response at all and the
    // renderer's future never settled.
    //
    // The native path tolerates both orders (`handle_message`'s launch arm
    // checks `received_configuration_done`; its configurationDone arm
    // replays `ctx.launch_request`).  These tests pin the same property on
    // the browser path, driving BOTH orders end to end through a real
    // `setup_from_vfs` against a real trace in the VFS.
    #[cfg(feature = "browser-transport")]
    mod browser_handshake {
        use super::*;
        use codetracer_trace_types::{
            CallRecord, FunctionId, FunctionRecord, Line, PathId, StepRecord, TraceLowLevelEvent,
        };

        /// A `.ct` container holding `events`, built in memory by the same
        /// pure-Rust writer the web recorders use.
        fn container_bytes(events: Vec<TraceLowLevelEvent>) -> Vec<u8> {
            use codetracer_trace_writer::{ctfs_writer::CtfsTraceWriter, trace_writer::TraceWriter};
            let mut writer = CtfsTraceWriter::new_in_memory("main", &[]);
            TraceWriter::begin_writing_trace_events(&mut writer, Path::new("trace")).unwrap();
            for event in events {
                TraceWriter::add_event(&mut writer, event);
            }
            TraceWriter::finish_writing_trace_events(&mut writer).unwrap();
            writer.take_container_bytes().expect("in-memory writer")
        }

        /// The smallest trace `setup_from_vfs` will open: one path, one
        /// function, one call, three steps.
        fn minimal_trace_events() -> Vec<TraceLowLevelEvent> {
            vec![
                TraceLowLevelEvent::Path(PathBuf::from("/browser/handshake/main.nr")),
                TraceLowLevelEvent::Function(FunctionRecord {
                    path_id: PathId(0),
                    line: Line(1),
                    name: "main".to_string(),
                }),
                TraceLowLevelEvent::Call(CallRecord {
                    function_id: FunctionId(0),
                    args: vec![],
                }),
                TraceLowLevelEvent::Step(StepRecord {
                    path_id: PathId(0),
                    line: Line(1),
                }),
                TraceLowLevelEvent::Step(StepRecord {
                    path_id: PathId(0),
                    line: Line(2),
                }),
                TraceLowLevelEvent::Step(StepRecord {
                    path_id: PathId(0),
                    line: Line(3),
                }),
            ]
        }

        /// Seed the process-wide VFS with `<folder>/trace.ct`, the
        /// container the in-browser replay engine is handed.  Each test
        /// uses its own folder name so the shared static store never makes
        /// two tests interfere.
        fn seed_vfs(folder: &str) {
            crate::vfs::vfs_write(&format!("{folder}/trace.ct"), container_bytes(minimal_trace_events()));
        }

        /// A `trace.json` in the VFS is test-oracle output.  Well-formed on
        /// purpose, so the refusal is a refusal of the format.
        fn setup_from_vfs_error(folder: &str, trace_file: &str) -> String {
            let (sender, _receiver) = std::sync::mpsc::channel::<DapMessage>();
            match setup_from_vfs(folder, trace_file, None, None, sender, false, "oracle-test") {
                Ok(_) => panic!("{folder}/{trace_file} was opened as a recording"),
                Err(e) => e.to_string(),
            }
        }

        #[test]
        fn a_trace_json_in_the_vfs_is_refused_as_test_oracle_output() {
            let folder = "browser-oracle-named";
            crate::vfs::vfs_write(
                &format!("{folder}/trace.json"),
                serde_json::to_vec(&minimal_trace_events()).unwrap(),
            );
            let message = setup_from_vfs_error(folder, "trace.json");
            assert!(message.contains(TEST_ORACLE_OUTPUT_ERROR), "got: {message}");
            assert!(
                message.contains(folder),
                "the refusal must name the path; got: {message}"
            );
        }

        #[test]
        fn a_folder_holding_only_a_trace_json_is_refused_as_test_oracle_output() {
            let folder = "browser-oracle-detected";
            crate::vfs::vfs_write(
                &format!("{folder}/trace.json"),
                serde_json::to_vec(&minimal_trace_events()).unwrap(),
            );
            let mut ctx = Ctx {
                launch_trace_folder: PathBuf::from(folder),
                ..Ctx::default()
            };
            browser_detect_trace_file_in_vfs(&mut ctx).unwrap();
            let file = ctx.launch_trace_file.to_string_lossy().to_string();
            let message = setup_from_vfs_error(folder, &file);
            assert!(message.contains(TEST_ORACLE_OUTPUT_ERROR), "got: {message}");
        }

        fn request(seq: i64, command: &str, arguments: serde_json::Value) -> DapMessage {
            DapMessage::Request(dap::Request {
                base: ProtocolMessage {
                    seq,
                    type_: "request".to_string(),
                },
                command: command.to_string(),
                arguments,
            })
        }

        /// Every response in `received`, as `(command, success)`.
        fn responses(received: &[DapMessage]) -> Vec<(String, bool)> {
            received
                .iter()
                .filter_map(|m| match m {
                    DapMessage::Response(r) => Some((r.command.clone(), r.success)),
                    _ => None,
                })
                .collect()
        }

        /// Drive a whole session through `handle_message_browser` and
        /// return the handler plus everything the engine sent back.
        ///
        /// `commands` is the ordered handshake; a `stackTrace` is appended
        /// so the test observes what a *post-handshake* request actually
        /// gets — the exact place the defect showed up as silence.
        fn drive(folder: &str, commands: &[(&str, serde_json::Value)]) -> (Option<Handler>, Vec<DapMessage>) {
            seed_vfs(folder);
            let (sender, receiver) = std::sync::mpsc::channel::<DapMessage>();
            let mut ctx = Ctx::default();
            let mut handler: Option<Handler> = None;
            for (i, (command, arguments)) in commands.iter().enumerate() {
                let msg = request(i as i64 + 1, command, arguments.clone());
                handle_message_browser(&msg, sender.clone(), &mut ctx, &mut handler)
                    .unwrap_or_else(|e| panic!("handle_message_browser({command}) failed: {e}"));
            }
            drop(sender);
            (handler, receiver.into_iter().collect())
        }

        /// The order the engine already accepted. Kept so a "fix" that
        /// merely moves the setup from one arm to the other fails here.
        #[test]
        fn launch_before_configuration_done_opens_the_trace() {
            let folder = "browser-handshake-launch-first";
            let (handler, received) = drive(
                folder,
                &[
                    ("initialize", json!({ "clientID": "test", "adapterID": "codetracer" })),
                    ("launch", json!({ "traceFolder": folder })),
                    ("configurationDone", json!({})),
                    ("stackTrace", json!({ "threadId": 1 })),
                ],
            );

            let handler = handler.expect("launch → configurationDone must build a Handler");
            assert!(handler.initialized);
            assert_eq!(handler.reader.step_count(), 3);

            let stack = responses(&received)
                .into_iter()
                .find(|(command, _)| command == "stackTrace")
                .expect("stackTrace must get a response");
            assert!(stack.1, "stackTrace after a completed handshake must succeed");
        }

        /// The order `DebuggerSession.launch` actually sends. Before the
        /// fix this produced three `success: true` responses and then
        /// nothing at all.
        #[test]
        fn configuration_done_before_launch_opens_the_trace() {
            let folder = "browser-handshake-config-first";
            let (handler, received) = drive(
                folder,
                &[
                    ("initialize", json!({ "clientID": "test", "adapterID": "codetracer" })),
                    ("configurationDone", json!({})),
                    ("launch", json!({ "traceFolder": folder })),
                    ("stackTrace", json!({ "threadId": 1 })),
                ],
            );

            let handler = handler.expect(
                "configurationDone → launch must build a Handler too; the SDK sends the \
                 handshake in this order and the native path accepts it",
            );
            assert!(handler.initialized);
            assert_eq!(handler.reader.step_count(), 3);

            let stack = responses(&received)
                .into_iter()
                .find(|(command, _)| command == "stackTrace")
                .expect(
                    "stackTrace must get a response — a dropped request is a renderer future \
                     that never settles",
                );
            assert!(stack.1, "stackTrace after a completed handshake must succeed");
        }

        /// Both orders must produce the same handshake responses, so the
        /// only observable difference is the order the client chose.
        #[test]
        fn both_orders_answer_every_handshake_request_with_success() {
            for (folder, commands) in [
                (
                    "browser-handshake-parity-launch-first",
                    vec![
                        ("initialize", json!({})),
                        (
                            "launch",
                            json!({ "traceFolder": "browser-handshake-parity-launch-first" }),
                        ),
                        ("configurationDone", json!({})),
                    ],
                ),
                (
                    "browser-handshake-parity-config-first",
                    vec![
                        ("initialize", json!({})),
                        ("configurationDone", json!({})),
                        (
                            "launch",
                            json!({ "traceFolder": "browser-handshake-parity-config-first" }),
                        ),
                    ],
                ),
            ] {
                let (handler, received) = drive(folder, &commands);
                assert!(handler.is_some(), "{folder}: handshake must open the trace");
                for (command, _) in &commands {
                    let hit = responses(&received)
                        .into_iter()
                        .find(|(c, _)| c == command)
                        .unwrap_or_else(|| panic!("{folder}: no response for {command}"));
                    assert!(hit.1, "{folder}: {command} must succeed");
                }
            }
        }

        /// A request that arrives before the handshake completes must be
        /// *answered* with a failure, never dropped. A dropped request is
        /// the failure signature this whole finding is about: the caller
        /// waits forever with no error anywhere.
        #[test]
        fn a_request_before_the_handshake_is_refused_not_dropped() {
            let folder = "browser-handshake-premature";
            let (handler, received) = drive(
                folder,
                &[("initialize", json!({})), ("stackTrace", json!({ "threadId": 1 }))],
            );
            assert!(handler.is_none(), "no launch was sent, so no trace should be open");

            let stack = responses(&received)
                .into_iter()
                .find(|(command, _)| command == "stackTrace")
                .expect("a premature request must still get a response");
            assert!(!stack.1, "a premature request must be refused, not silently succeed");

            let message = received
                .iter()
                .find_map(|m| match m {
                    DapMessage::Response(r) if r.command == "stackTrace" => r.message.clone(),
                    _ => None,
                })
                .expect("the refusal must carry a message");
            assert!(
                message.contains("launch handshake"),
                "the refusal must name the handshake, got: {message}",
            );
        }

        /// Teardown must answer. `WorkerBackendService.disconnect` sends one
        /// of these on every session close; routing it through
        /// `handle_message`'s arm made it wait on a writer thread that does
        /// not exist in the browser, via a `thread::sleep` that traps on
        /// wasm32 and kills the worker. The failure was invisible because
        /// callers terminate the worker straight afterwards — so the engine
        /// dying and the engine shutting down looked identical.
        #[test]
        fn disconnect_is_answered_without_waiting_for_a_writer_thread() {
            let folder = "browser-handshake-disconnect";
            let started_ms = crate::wall_clock::monotonic_ms();
            let (handler, received) = drive(
                folder,
                &[
                    ("initialize", json!({})),
                    ("configurationDone", json!({})),
                    ("launch", json!({ "traceFolder": folder })),
                    ("disconnect", json!({})),
                ],
            );

            let disconnect = responses(&received)
                .into_iter()
                .find(|(command, _)| command == "disconnect")
                .expect("disconnect must get a response");
            assert!(disconnect.1, "disconnect must succeed");
            assert!(handler.is_none(), "disconnect must release the trace handler",);
            // The native arm's flush wait is a 2s busy-loop that can never be
            // satisfied on this path. Anything near it means the browser arm
            // is delegating to `handle_message` again.
            let elapsed_ms = crate::wall_clock::monotonic_ms().saturating_sub(started_ms);
            assert!(
                elapsed_ms < 500,
                "disconnect took {elapsed_ms}ms — the browser path must not run the \
                 native writer-thread flush wait",
            );
        }

        /// A request after teardown must be refused with the *right*
        /// reason. Both handshake flags are still set once `disconnect` has
        /// run, so a refusal that only reports them would tell the caller
        /// its handshake was incomplete when it had in fact completed and
        /// then ended — sending them to debug the wrong end of the session.
        #[test]
        fn a_request_after_disconnect_names_the_teardown_not_the_handshake() {
            let folder = "browser-handshake-after-disconnect";
            let (_handler, received) = drive(
                folder,
                &[
                    ("initialize", json!({})),
                    ("configurationDone", json!({})),
                    ("launch", json!({ "traceFolder": folder })),
                    ("disconnect", json!({})),
                    ("threads", json!({})),
                ],
            );

            let message = received
                .iter()
                .find_map(|m| match m {
                    DapMessage::Response(r) if r.command == "threads" => {
                        Some((r.success, r.message.clone().unwrap_or_default()))
                    }
                    _ => None,
                })
                .expect("a post-teardown request must still be answered");
            assert!(!message.0, "a post-teardown request must be refused");
            assert!(
                message.1.contains("disconnected"),
                "the refusal must name the teardown, got: {}",
                message.1,
            );
            assert!(
                !message.1.contains("before the launch handshake"),
                "the refusal must not blame the handshake, got: {}",
                message.1,
            );
        }

        /// #187. The disconnect case above was guarded; this one was not.
        ///
        /// A `launch` carrying `program` instead of `traceFolder` is
        /// *accepted* — it sets `launch_request` and CLEARS
        /// `launch_trace_folder` — so after `configurationDone` both
        /// handshake halves read as received while no handler is ever
        /// built. The old refusal reported `launch_request.is_some()`, a
        /// value the browser setup path never consults, and so printed
        /// `launch=true, configurationDone=true` inside a sentence
        /// asserting the request "arrived before the launch handshake
        /// completed" — contradicting itself, then advising the caller to
        /// send the two things it had just sent.
        ///
        /// The refusal must instead name the thing that actually gates the
        /// path: no `traceFolder`.
        #[test]
        fn a_program_launch_is_refused_for_the_missing_trace_folder_not_the_handshake() {
            let folder = "browser-handshake-program-only";
            let (handler, received) = drive(
                folder,
                &[
                    ("initialize", json!({})),
                    ("launch", json!({ "program": "/tmp/some-binary" })),
                    ("configurationDone", json!({})),
                    ("threads", json!({})),
                ],
            );
            assert!(
                handler.is_none(),
                "a `program` launch names no trace folder, so no trace can be open",
            );

            let message = received
                .iter()
                .find_map(|m| match m {
                    DapMessage::Response(r) if r.command == "threads" => {
                        Some((r.success, r.message.clone().unwrap_or_default()))
                    }
                    _ => None,
                })
                .expect("the request must still be answered");
            assert!(!message.0, "the request must be refused");
            assert!(
                message.1.contains("traceFolder"),
                "the refusal must name the missing `traceFolder`, got: {}",
                message.1,
            );
            // The self-contradiction, pinned directly: both halves arrived,
            // so nothing may claim the handshake was incomplete.
            assert!(
                !message.1.contains("before the launch handshake"),
                "both handshake halves arrived — the refusal must not claim otherwise, got: {}",
                message.1,
            );
            assert!(
                !message.1.contains("configurationDone="),
                "reporting `launch=`/`configurationDone=` flags is what made this message \
                 self-contradictory; they do not decide this branch. got: {}",
                message.1,
            );
        }

        /// The session-manifest refusal must survive the refactor that
        /// moved the VFS probe into its own function.
        #[test]
        fn a_session_manifest_in_the_vfs_is_refused() {
            let folder = "browser-handshake-session";
            crate::vfs::vfs_write(&format!("{folder}/{SESSION_MANIFEST_FILE}"), b"version = 1\n".to_vec());
            crate::vfs::vfs_write(&format!("{folder}/trace.ct"), container_bytes(minimal_trace_events()));

            let (sender, receiver) = std::sync::mpsc::channel::<DapMessage>();
            let mut ctx = Ctx::default();
            let mut handler: Option<Handler> = None;
            handle_message_browser(
                &request(1, "launch", json!({ "traceFolder": folder })),
                sender,
                &mut ctx,
                &mut handler,
            )
            .expect("the refusal is the launch's answer, not an engine error");
            assert!(handler.is_none(), "a session manifest must be refused, not degraded");
            let received: Vec<DapMessage> = receiver.try_iter().collect();
            let launch = launch_responses(&received);
            assert_eq!(launch.len(), 1, "exactly one answer to `launch`: {launch:?}");
            assert!(!launch[0].0, "the launch must be refused");
            assert!(
                launch[0].1.contains("session manifest"),
                "the refusal must name the manifest, got: {}",
                launch[0].1,
            );
        }

        /// Every `launch` response in `received`, as `(success, message)`.
        fn launch_responses(received: &[DapMessage]) -> Vec<(bool, String)> {
            received
                .iter()
                .filter_map(|m| match m {
                    DapMessage::Response(r) if r.command == "launch" => {
                        Some((r.success, r.message.clone().unwrap_or_default()))
                    }
                    _ => None,
                })
                .collect()
        }

        /// The names of the events in `received`, in order.
        fn event_names(received: &[DapMessage]) -> Vec<String> {
            received
                .iter()
                .filter_map(|m| match m {
                    DapMessage::Event(e) => Some(e.event.clone()),
                    _ => None,
                })
                .collect()
        }

        /// A container this engine refuses — a `meta.dat` of a schema version
        /// it does not read, the case a page met with a writer one version
        /// behind — is refused ON THE REQUEST THAT COMPLETES THE HANDSHAKE,
        /// with the reader's own sentence. It used to be answered
        /// `success: true` there and then reported in a second response to the
        /// same request, which a client had already settled, so the page went
        /// ready and learned nothing.
        ///
        /// Both orders: the SDK sends `configurationDone` first, so `launch`
        /// completes the handshake; the other order completes it on
        /// `configurationDone`.
        #[test]
        fn a_refused_container_fails_the_request_that_completes_the_handshake() {
            let dir = tempfile::tempdir().unwrap();
            let ct = dir.path().join("v6.ct");
            let v6 = with_meta_dat_version(non_mcr_meta_dat_bytes(), 6);
            write_minimal_ctfs(&ct, &[("meta.dat", &v6), ("steps.dat", b"")]).unwrap();
            let bytes = std::fs::read(&ct).unwrap();

            for (folder, order) in [
                ("browser-refused-configuration-first", ["configurationDone", "launch"]),
                ("browser-refused-launch-first", ["launch", "configurationDone"]),
            ] {
                crate::vfs::vfs_write(&format!("{folder}/trace.ct"), bytes.clone());
                let (sender, receiver) = std::sync::mpsc::channel::<DapMessage>();
                let mut ctx = Ctx::default();
                let mut handler: Option<Handler> = None;
                for (i, command) in ["initialize"].iter().chain(order.iter()).enumerate() {
                    let arguments = match *command {
                        "initialize" => json!({ "clientID": "test", "adapterID": "codetracer" }),
                        "launch" => json!({ "traceFolder": folder }),
                        _ => json!({}),
                    };
                    handle_message_browser(
                        &request(i as i64 + 1, command, arguments),
                        sender.clone(),
                        &mut ctx,
                        &mut handler,
                    )
                    .unwrap_or_else(|e| panic!("{folder}: {command} must be answered, not fail: {e}"));
                }
                drop(sender);
                let received: Vec<DapMessage> = receiver.into_iter().collect();
                assert!(handler.is_none(), "{folder}: a refused container opens no session");

                let completing = order[1];
                let answers: Vec<(bool, String)> = received
                    .iter()
                    .filter_map(|m| match m {
                        DapMessage::Response(r) if r.command == completing => {
                            Some((r.success, r.message.clone().unwrap_or_default()))
                        }
                        _ => None,
                    })
                    .collect();
                assert_eq!(
                    answers.len(),
                    1,
                    "{folder}: exactly one answer to `{completing}`: {answers:?}"
                );
                assert!(!answers[0].0, "{folder}: `{completing}` must be refused: {answers:?}");
                assert!(
                    answers[0].1.contains("meta.dat: version 6 is not readable"),
                    "{folder}: the refusal must carry the reader's sentence, got: {}",
                    answers[0].1
                );
                // The request that did NOT complete the handshake opened
                // nothing and is answered as it always was.
                let first = order[0];
                assert!(
                    received
                        .iter()
                        .any(|m| matches!(m, DapMessage::Response(r) if r.command == first && r.success)),
                    "{folder}: `{first}` is still acknowledged"
                );
                assert!(
                    event_names(&received).iter().any(|e| e == LAUNCH_FAILED_EVENT),
                    "{folder}: the native failure event is sent too: {:?}",
                    event_names(&received)
                );
            }
        }

        // ── Run-to-line on the browser path ───────────────────────────
        //
        // WHAT THESE PIN, AND WHY THEY ARE NOT TESTS OF
        // `breakpoint_suppression`.
        //
        // `MaterializedReplaySession::{disable,enable}_breakpoints` carry a
        // `breakpoint_suppression` high-water threshold (see `db.rs`) so an
        // internal run-to-line bracket suppresses the breakpoints that
        // existed when it opened while its own temporary target still
        // fires.  That machinery is real and unit-tested in `db.rs`, but it
        // is NOT reachable from the browser, and these tests do not pretend
        // otherwise:
        //
        //   * the browser opens the in-browser Noir tracer's `trace.ct` as
        //     `TraceKind::Materialized` (`setup_from_vfs`);
        //   * `Handler::source_line_jump` answers a Materialized trace with
        //     a direct index jump, and enters the
        //     `disable_breakpoints ... enable_breakpoints` bracket only in
        //     its `else` arm;
        //   * so `disable_breakpoints` is never called on this path and
        //     `breakpoint_suppression` stays `None` for the whole session.
        //
        // What a browser user gets is therefore a jump that ignores
        // breakpoints because no Continue ever runs — not because anything
        // was suppressed.  These tests assert THAT, the observed behaviour,
        // driven through `handle_message_browser`, which is the exact
        // function the wasm `onmessage` callback dispatches into.
        //
        // The day someone unifies the two arms — the TODO in
        // `source_line_jump` openly contemplates it — the suppression
        // threshold becomes load-bearing right here, and these tests are
        // what will say whether it still behaves.

        /// The source path used by [`trace_with_lines`].
        const RUN_TO_LINE_PATH: &str = "/browser/runtoline/main.nr";

        /// A `.ct` container with one step per line, `1..=line_count`, which
        /// the browser path opens as `TraceKind::Materialized`.
        fn trace_with_lines(line_count: i64) -> Vec<u8> {
            let mut events: Vec<TraceLowLevelEvent> = vec![
                TraceLowLevelEvent::Path(PathBuf::from(RUN_TO_LINE_PATH)),
                TraceLowLevelEvent::Function(FunctionRecord {
                    path_id: PathId(0),
                    line: Line(1),
                    name: "main".to_string(),
                }),
                TraceLowLevelEvent::Call(CallRecord {
                    function_id: FunctionId(0),
                    args: vec![],
                }),
            ];
            for line in 1..=line_count {
                events.push(TraceLowLevelEvent::Step(StepRecord {
                    path_id: PathId(0),
                    line: Line(line),
                }));
            }
            container_bytes(events)
        }

        /// Like [`drive`], but the caller chooses the trace bytes instead
        /// of always getting the 3-step handshake fixture.
        fn drive_against(folder: &str, trace: Vec<u8>, commands: &[(&str, serde_json::Value)]) -> Vec<DapMessage> {
            crate::vfs::vfs_write(&format!("{folder}/trace.ct"), trace);
            let (sender, receiver) = std::sync::mpsc::channel::<DapMessage>();
            let mut ctx = Ctx::default();
            let mut handler: Option<Handler> = None;
            for (i, (command, arguments)) in commands.iter().enumerate() {
                let msg = request(i as i64 + 1, command, arguments.clone());
                handle_message_browser(&msg, sender.clone(), &mut ctx, &mut handler)
                    .unwrap_or_else(|e| panic!("handle_message_browser({command}) failed: {e}"));
            }
            drop(sender);
            receiver.into_iter().collect()
        }

        /// The `line` of the topmost stack frame of every `stackTrace`
        /// response, in order.  Asserting on these is the point: a
        /// `success: true` response tells you a command was dispatched,
        /// not where the session actually came to rest.
        fn stack_trace_lines(received: &[DapMessage]) -> Vec<i64> {
            received
                .iter()
                .filter_map(|m| match m {
                    DapMessage::Response(r) if r.command == "stackTrace" => Some(r),
                    _ => None,
                })
                .map(|r| {
                    r.body["stackFrames"][0]["line"]
                        .as_i64()
                        .unwrap_or_else(|| panic!("a stackTrace response must carry a top frame line, got: {}", r.body))
                })
                .collect()
        }

        /// The handshake every browser session starts with.
        fn handshake(folder: &str) -> Vec<(&str, serde_json::Value)> {
            vec![
                ("initialize", json!({ "clientID": "test", "adapterID": "codetracer" })),
                ("launch", json!({ "traceFolder": folder })),
                ("configurationDone", json!({})),
            ]
        }

        /// Set one line breakpoint, exactly as the renderer's
        /// `dapSetBreakpoints` does.
        fn set_breakpoint_at(line: i64) -> (&'static str, serde_json::Value) {
            (
                "setBreakpoints",
                json!({
                    "source": { "path": RUN_TO_LINE_PATH },
                    "breakpoints": [ { "line": line } ],
                }),
            )
        }

        /// CONTROL ARM — without this the headline test below is vacuous.
        ///
        /// A breakpoint that was never registered would trivially "not
        /// stop" a run-to-line, and the headline assertion would pass
        /// while proving nothing.  This pins that a breakpoint set over
        /// the browser transport IS live: a plain `continue` stops the
        /// session ON it, at the line asked for.
        #[test]
        fn a_breakpoint_set_from_the_browser_stops_a_continue() {
            let folder = "browser-run-to-line-control";
            let mut commands = handshake(folder);
            commands.push(set_breakpoint_at(3));
            commands.push(("continue", json!({ "threadId": 1 })));
            commands.push(("stackTrace", json!({ "threadId": 1 })));

            let received = drive_against(folder, trace_with_lines(5), &commands);

            let verified = received
                .iter()
                .find_map(|m| match m {
                    DapMessage::Response(r) if r.command == "setBreakpoints" => {
                        Some(r.body["breakpoints"][0]["verified"].as_bool().unwrap_or(false))
                    }
                    _ => None,
                })
                .expect("setBreakpoints must be answered");
            assert!(
                verified,
                "the breakpoint must be registered, or every later assertion is vacuous"
            );

            assert_eq!(
                stack_trace_lines(&received),
                vec![3],
                "a Continue must come to rest ON the breakpoint the browser set",
            );
        }

        /// THE HEADLINE ASSERTION.
        ///
        /// A run-to-line issued from the browser must land on the line the
        /// user asked for, NOT on a breakpoint that happens to sit between
        /// here and there.  Line 3 carries a live breakpoint (proved by the
        /// control arm above); the jump targets line 5 and must reach it.
        ///
        /// On this branch that holds because a Materialized trace takes the
        /// index-jump arm and never runs a Continue at all.  If the arms
        /// are ever unified, it will hold only because
        /// `breakpoint_suppression` suppresses the line-3 breakpoint while
        /// letting the bracket's own temporary target at line 5 fire —
        /// which is exactly the property `db.rs`'s
        /// `bracket_temporary_breakpoint_fires_while_others_are_suppressed`
        /// pins at the unit level.
        #[test]
        fn run_to_line_from_the_browser_does_not_stop_at_a_pre_existing_breakpoint() {
            let folder = "browser-run-to-line-jump";
            let mut commands = handshake(folder);
            commands.push(set_breakpoint_at(3));
            commands.push(("ct/source-line-jump", json!({ "path": RUN_TO_LINE_PATH, "line": 5 })));
            commands.push(("stackTrace", json!({ "threadId": 1 })));

            let received = drive_against(folder, trace_with_lines(5), &commands);

            let lines = stack_trace_lines(&received);
            assert_eq!(
                lines,
                vec![5],
                "run-to-line must reach the requested line 5; landing on 3 means the \
                 pre-existing breakpoint hijacked the jump",
            );
        }

        /// The jump must not consume the user's breakpoint either.
        ///
        /// This is the "restore-all is not restore" half, asserted where a
        /// user can feel it: after a run-to-line, the breakpoint the user
        /// set is still there and still stops a later Continue.  A bracket
        /// that cleared or stomped `enabled` on the way through would
        /// redden here.
        #[test]
        fn a_pre_existing_breakpoint_still_fires_after_a_run_to_line() {
            let folder = "browser-run-to-line-survives";
            let mut commands = handshake(folder);
            commands.push(set_breakpoint_at(3));
            commands.push(("ct/source-line-jump", json!({ "path": RUN_TO_LINE_PATH, "line": 5 })));
            commands.push(("stackTrace", json!({ "threadId": 1 })));
            // Back to the start, then run again: the breakpoint must still
            // be armed.
            commands.push(("restart", json!({})));
            commands.push(("continue", json!({ "threadId": 1 })));
            commands.push(("stackTrace", json!({ "threadId": 1 })));

            let received = drive_against(folder, trace_with_lines(5), &commands);

            assert_eq!(
                stack_trace_lines(&received),
                vec![5, 3],
                "the jump must reach line 5, and the user's line-3 breakpoint must still \
                 stop the Continue that follows it",
            );
        }
    }

    /// `run_answering_panics` is what keeps a task thread alive through a
    /// handler panic (`tests/handler_panic_is_answered_test.rs` drives it
    /// through the shipping binary). These pin its contract directly, with
    /// closures that panic on purpose: no handler path is mocked, the
    /// closure *is* the unit under test's input.
    mod run_answering_panics_contract {
        use super::*;

        fn request(command: &str, seq: i64) -> dap::Request {
            dap::Request {
                base: ProtocolMessage {
                    seq,
                    type_: "request".to_string(),
                },
                command: command.to_string(),
                arguments: json!({}),
            }
        }

        fn panic_text(result: Result<Result<(), Box<dyn Error>>, String>) -> String {
            match result {
                Err(text) => text,
                Ok(handled) => panic!(
                    "a panic must come back as the outer Err, got the handler's own result {:?}",
                    handled.map_err(|e| e.to_string())
                ),
            }
        }

        #[test]
        fn a_panic_becomes_a_message_naming_the_command_seq_and_reason() {
            let req = request("scopes", 41);
            let message = panic_text(run_answering_panics("stable", &req, || {
                panic!("load_dap_scopes: invalid call_key")
            }));
            assert!(message.contains("scopes"), "{message}");
            assert!(message.contains("seq 41"), "{message}");
            assert!(message.contains("panicked"), "{message}");
            assert!(message.contains("load_dap_scopes: invalid call_key"), "{message}");
        }

        #[test]
        fn a_formatted_panic_message_is_kept() {
            let req = request("stackTrace", 2);
            let id = 7;
            let message = panic_text(run_answering_panics("flow", &req, || panic!("no step {id}")));
            assert!(message.contains("no step 7"), "{message}");
        }

        #[test]
        fn a_non_string_payload_still_answers() {
            let req = request("ct/load-flow", 3);
            let message = panic_text(run_answering_panics("flow", &req, || std::panic::panic_any(17_u32)));
            assert!(
                message.contains("ct/load-flow") && message.contains("panicked"),
                "{message}"
            );
        }

        /// A handler's own result is not a panic: success and a refusal both
        /// come back unchanged as the inner result, so `task_thread` answers a
        /// refusal and keeps serving instead of poisoning the session.
        #[test]
        fn success_and_errors_pass_through_unchanged() {
            let req = request("threads", 4);
            assert!(matches!(run_answering_panics("stable", &req, || Ok(())), Ok(Ok(()))));
            match run_answering_panics("stable", &req, || Err("plain refusal".into())) {
                Ok(Err(e)) => assert_eq!(e.to_string(), "plain refusal"),
                other => panic!(
                    "an Err must pass through as the handler's result, got {:?}",
                    other.map(|r| r.map_err(|e| e.to_string()))
                ),
            }
        }

        /// The refusal a poisoned thread gives every later request names the
        /// thread, the refused command, the panic that poisoned it, and the
        /// way out.
        #[test]
        fn a_poisoned_thread_refuses_by_name() {
            let poison = ThreadPoison {
                panic: "the replay server's handler for scopes (seq 6) panicked: boom".to_string(),
            };
            let refusal = poison.refusal("stable", "stackTrace");
            assert!(refusal.contains("'stable'"), "{refusal}");
            assert!(refusal.contains("stackTrace"), "{refusal}");
            assert!(refusal.contains("scopes (seq 6) panicked: boom"), "{refusal}");
            assert!(refusal.contains("launch"), "{refusal}");
        }
    }

    /// `next_task_request`: what a task thread runs next when requests
    /// queued while it was busy. The channel and the response sender are the
    /// ones `task_thread` uses; nothing is mocked, the requests are the unit's
    /// input and the answers on the sender are its output.
    mod stale_load_flow_coalescing {
        use super::*;
        use std::collections::VecDeque;

        fn request(seq: i64, command: &str, arguments: Value) -> dap::Request {
            dap::Request {
                base: ProtocolMessage {
                    seq,
                    type_: "request".to_string(),
                },
                command: command.to_string(),
                arguments,
            }
        }

        fn load_flow(seq: i64, mode: &str, line: i64) -> dap::Request {
            let location = Location {
                line,
                ..Location::default()
            };
            request(seq, "ct/load-flow", json!({ "flowMode": mode, "location": location }))
        }

        /// `(request_seq, success, message)` of every response sent.
        fn answers(rx: &Receiver<DapMessage>) -> Vec<(i64, bool, String)> {
            rx.try_iter()
                .map(|message| match message {
                    DapMessage::Response(r) => (r.request_seq, r.success, r.message.unwrap_or_default()),
                    other => panic!("only responses are expected, got {other:?}"),
                })
                .collect()
        }

        #[test]
        fn only_the_newest_of_the_flows_queued_behind_a_running_one_runs() {
            let (to_thread, from_dispatcher) = mpsc::channel::<dap::Request>();
            let (sender, responses) = mpsc::channel::<DapMessage>();
            let mut backlog = VecDeque::new();

            // The slow flow: taken while nothing else is queued, so it runs.
            to_thread.send(load_flow(10, "call", 136)).unwrap();
            let running = next_task_request(&from_dispatcher, &mut backlog, &sender).unwrap();
            assert_eq!(running.base.seq, 10);
            // While it runs, the client stops three more times and asks for
            // each stop's flow.
            for (seq, line) in [(11, 137), (12, 140), (13, 11)] {
                to_thread.send(load_flow(seq, "call", line)).unwrap();
            }

            let next = next_task_request(&from_dispatcher, &mut backlog, &sender).unwrap();
            assert_eq!(next.base.seq, 13, "the newest flow runs next");
            assert!(backlog.is_empty(), "nothing is left queued: {backlog:?}");
            let answered = answers(&responses);
            assert_eq!(
                answered.iter().map(|(seq, ok, _)| (*seq, *ok)).collect::<Vec<_>>(),
                vec![(11, false), (12, false)],
                "the two superseded flows are each answered once, as failures: {answered:?}"
            );
            for (_, _, message) in &answered {
                assert!(
                    message.contains("superseded") && message.contains("request 13"),
                    "the answer names the request that superseded it: {message}"
                );
            }
        }

        #[test]
        fn other_requests_keep_their_order_and_a_flow_of_another_mode_is_kept() {
            let (to_thread, from_dispatcher) = mpsc::channel::<dap::Request>();
            let (sender, responses) = mpsc::channel::<DapMessage>();
            let mut backlog = VecDeque::new();
            for queued in [
                load_flow(1, "call", 5),
                request(2, "launch", json!({})),
                load_flow(3, "diff", 0),
                load_flow(4, "call", 7),
                request(5, "ct/event-load", json!({})),
            ] {
                to_thread.send(queued).unwrap();
            }
            drop(to_thread);

            let mut ran = Vec::new();
            while let Ok(next) = next_task_request(&from_dispatcher, &mut backlog, &sender) {
                ran.push(next.base.seq);
            }
            assert_eq!(
                ran,
                vec![2, 3, 4, 5],
                "only the call flow a newer call flow follows is skipped; the diff flow \
                 and the other requests run in the order they came"
            );
            let answered = answers(&responses);
            assert_eq!(answered.len(), 1, "{answered:?}");
            assert_eq!((answered[0].0, answered[0].1), (1, false));
        }

        #[test]
        fn a_flow_alone_in_the_queue_runs_and_is_not_answered_here() {
            let (to_thread, from_dispatcher) = mpsc::channel::<dap::Request>();
            let (sender, responses) = mpsc::channel::<DapMessage>();
            let mut backlog = VecDeque::new();
            to_thread.send(load_flow(7, "call", 3)).unwrap();
            to_thread
                .send(request(8, "ct/load-flow", json!({ "bogus": true })))
                .unwrap();
            // An unparseable `ct/load-flow` neither supersedes nor is
            // superseded: its handler refuses it by name.
            assert_eq!(
                next_task_request(&from_dispatcher, &mut backlog, &sender)
                    .unwrap()
                    .base
                    .seq,
                7
            );
            assert_eq!(
                next_task_request(&from_dispatcher, &mut backlog, &sender)
                    .unwrap()
                    .base
                    .seq,
                8
            );
            assert!(answers(&responses).is_empty());
        }
    }

    mod multiclient_session_open {
        use super::*;

        fn write_minimal_ctfs_container(path: &Path, include_steps_dat: bool) {
            let mut writer = codetracer_ctfs::CtfsWriter::create(path, 4096, 31).expect("create ctfs container");
            if include_steps_dat {
                writer.add_file("steps.dat").expect("add empty steps.dat");
            } else {
                // Native MCR containers carry stream members like `t00000000000`
                // and no `steps.dat`.
                writer.add_file("t00000000000").expect("add mcr stream");
            }
            writer.close().expect("close ctfs container");
        }

        #[test]
        fn resolve_replay_trace_path_handles_rr_subdir_direct_rr_and_mcr_layouts() {
            let tmp = tempfile::tempdir().expect("tempdir");

            // 1. Recording folder with `rr/` subdir (e.g. `./nimbus-cl`).
            let rr_parent = tmp.path().join("nimbus-cl");
            std::fs::create_dir_all(rr_parent.join("rr")).unwrap();
            assert_eq!(
                resolve_replay_trace_path(&rr_parent, Path::new("")),
                Some(rr_parent.join("rr"))
            );

            // 2. Direct `rr/` trace directory (e.g. `./lighthouse-cl/rr`).
            let rr_direct = tmp.path().join("lighthouse-rr");
            std::fs::create_dir_all(&rr_direct).unwrap();
            std::fs::write(rr_direct.join("version"), b"5\n").unwrap();
            std::fs::write(rr_direct.join("events"), b"").unwrap();
            assert_eq!(
                resolve_replay_trace_path(&rr_direct, Path::new("")),
                Some(rr_direct.clone())
            );

            // 3. Direct MCR `.ct` file (e.g. `./nethermind.ct`).
            let mcr_file = tmp.path().join("nethermind.ct");
            write_minimal_ctfs_container(&mcr_file, false);
            assert_eq!(
                resolve_replay_trace_path(&mcr_file, Path::new("")),
                Some(mcr_file.clone())
            );

            // 4. Directory containing an MCR `.ct` file with no `rr/` subdir.
            let mcr_dir = tmp.path().join("nethermind-dir");
            std::fs::create_dir_all(&mcr_dir).unwrap();
            let nested_mcr = mcr_dir.join("trace.ct");
            write_minimal_ctfs_container(&nested_mcr, false);
            assert_eq!(resolve_replay_trace_path(&mcr_dir, Path::new("")), Some(nested_mcr));
        }

        #[test]
        fn setup_session_opens_six_heterogeneous_traces_in_parallel_without_spawning_idle_workers() {
            let tmp = tempfile::tempdir().expect("tempdir");

            // Build 6 heterogeneous trace layouts:
            //   0: rr subdir (nimbus-cl)
            //   1: direct rr dir (lighthouse-cl)
            //   2: rr subdir (prysm-cl)
            //   3: legacy trace.bin / empty CTFS-like fallback -> rr subdir (geth-el)
            //   4: direct MCR .ct (nethermind-el)
            //   5: MCR directory (reth-el)
            let nimbus_dir = tmp.path().join("nimbus-cl");
            std::fs::create_dir_all(nimbus_dir.join("rr")).unwrap();

            let lh_dir = tmp.path().join("lighthouse-rr");
            std::fs::create_dir_all(&lh_dir).unwrap();
            std::fs::write(lh_dir.join("version"), b"5\n").unwrap();
            std::fs::write(lh_dir.join("events"), b"").unwrap();

            let prysm_dir = tmp.path().join("prysm-cl");
            std::fs::create_dir_all(prysm_dir.join("rr")).unwrap();

            let geth_dir = tmp.path().join("geth-el");
            std::fs::create_dir_all(geth_dir.join("rr")).unwrap();

            let nm_ct = tmp.path().join("nethermind-el.ct");
            write_minimal_ctfs_container(&nm_ct, false);

            let reth_dir = tmp.path().join("reth-mcr");
            std::fs::create_dir_all(&reth_dir).unwrap();
            write_minimal_ctfs_container(&reth_dir.join("trace.ct"), false);

            let manifest_path = tmp.path().join("session.toml");
            let manifest_text = r#"
version = 1

[[trace]]
recording_id = "rec-nimbus"
path = "./nimbus-cl"
role = "nimbus-cl"
default_thread_prefix = "nimbus"

[[trace]]
recording_id = "rec-lighthouse"
path = "./lighthouse-rr"
role = "lighthouse-cl"
default_thread_prefix = "lh"

[[trace]]
recording_id = "rec-prysm"
path = "./prysm-cl"
role = "prysm-cl"
default_thread_prefix = "prysm"

[[trace]]
recording_id = "rec-geth"
path = "./geth-el"
role = "geth-el"
default_thread_prefix = "geth"

[[trace]]
recording_id = "rec-nethermind"
path = "./nethermind-el.ct"
role = "nethermind-el"
default_thread_prefix = "nm"

[[trace]]
recording_id = "rec-reth"
path = "./reth-mcr"
role = "reth-el"
default_thread_prefix = "reth"
"#;
            std::fs::write(&manifest_path, manifest_text).unwrap();

            let (tx, _rx) = mpsc::channel();
            let fake_recreator = Path::new("/nonexistent/ct-native-replay");
            let mut session = setup_session(
                &manifest_path,
                None,
                fake_recreator,
                None,
                tx,
                false,
                "stable",
                None,
                HostSourceReads::default(),
            )
            .expect("setup_session should open all 6 heterogeneous traces");

            assert_eq!(session.trace_count(), 6);
            let roles: Vec<&str> = (0..6)
                .map(|slot| session.trace(slot as TraceSlot).unwrap().entry.role.as_str())
                .collect();
            assert_eq!(
                roles,
                vec![
                    "nimbus-cl",
                    "lighthouse-cl",
                    "prysm-cl",
                    "geth-el",
                    "nethermind-el",
                    "reth-el",
                ]
            );
            // Every native trace received the explicit `recreator_exe` rather
            // than an empty PathBuf.
            for slot in 0..6u8 {
                let loaded = session.trace(slot).unwrap();
                assert_eq!(loaded.handler.ct_rr_args.worker_exe, fake_recreator);
                assert!(loaded.handler.replay.has_unstarted_worker());
            }

            // Secondary slots (1..6) must NOT attempt to spawn `/nonexistent/ct-native-replay`
            // during `process_list()` — slot 0 tries and falls back cleanly, while
            // slots 1..6 return the lightweight default immediately.
            let processes = session.process_list().expect("process_list");
            assert_eq!(processes.len(), 6);
            assert_eq!(processes[4].role, "nethermind-el");
            assert_eq!(processes[5].role, "reth-el");
        }
    }
}
