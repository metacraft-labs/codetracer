# ct CLI Reference

CodeTracer command-line interface for recording executions, time-travel replay, LiveDiff code review, workspace test certificates, and CI automation.

## `ct`

Time-travel debugger CLI — record once, replay anywhere.

```sh
ct
```

### Options
- `--cwd`: Working directory for CodeTracer (useful when launched via macOS 'open' which starts with cwd=/)
- `--env-file`: Environment file(s) to load (newline-separated KEY=VALUE format). Can be specified multiple times; later files override earlier ones.
- `--env0-file`: Environment file(s) to load (null-separated KEY=VALUE format from 'env -0'). Can be specified multiple times; later files override earlier ones.
- `--tmp-env-file`: Temporary environment file(s) to load (newline-separated KEY=VALUE format). Files are deleted after loading.
- `--tmp-env0-file`: Temporary environment file(s) to load (null-separated KEY=VALUE format from 'env -0'). Files are deleted after loading.
- `--new-tab`: Open trace as a new tab in the existing window (overrides config)
- `--new-window`: Open trace in a new Electron window (overrides config)

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct record`

Record a program execution into a CodeTracer trace container.

```sh
ct record <record-program>
```

### Options
- `--lang`: Language of the recording (auto-detected from the program path).
- `--output-folder, -o`: Output folder for the recording
- `--backend`: Native recording backend. MCR is the default on every host, and `mcr` also pins it. Linux additionally accepts `rr`; Windows accepts `ttd`. A value this host cannot honour is refused, never silently downgraded. Not a language selector: see --lang.
- `--export, -e`: Export zip file for the recording
- `--stylus-trace, -t`: Path to a stylus emv trace json file
- `--address, -a`: Address when we are recording in ci mode/environment
- `--socket`: Path to socket for sending the trace events metadata when in ci mode/environment
- `--with-diff`: Record a diff related to this trace and produce a multitrace. Arg can be `last-commit`, path to a diff file (must be from the current repo!) or a valid `git diff <arg>` arg
- `--upload`: upload the trace directly after recording and processing it
- `--use-interpose`: Record graphics API calls for visual replay (MCR backend only).
- `--server`: Record a long-lived server. The recording stays readable while it runs, so `ct replay -t <folder>` in another terminal shows requests arriving live; stop it with Ctrl-C.
- `--portable`: Make the trace replayable on another machine, or later after its files change: the MCR backend bundles every file the program mapped, their debug symbols and the platform description into the trace, and the rr backend packs the files the trace mapped into it. A backend that cannot do this yet refuses the flag. Also honors CODETRACER_PORTABLE=on|off; --upload implies it, and warns where it is not implemented.

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct replay`

Open and replay a recorded trace in the Desktop GUI, Terminal UI, or Web UI.

```sh
ct replay
```

### Options
- `--id`: a recording id (UUIDv7) — accepts 8+ char short prefix
- `--trace-folder, -t`: the trace output folder or a multitrace archive
- `--interactive, -i`: explicit flag for interactively choosing a trace
- `--thread-sync-order`: Thread synchronization order the replay enforces on a Windows native recording: 'total' or 'per-object' (env CT_THREAD_SYNC_ORDER; the flag wins). Unset: the replay backend's default
- `--os-simulation`: Replay mode for a native recording: 'weak-userspace', 'strong-userspace' or 'strong-kernel' (env CT_OS_SIMULATION; the flag wins). Unset: the replay backend's default
- `--follow-request-spans`: Follow requests in a growing container: '1' or '0' (env CT_FOLLOW_REQUEST_SPANS; the flag wins). Default off

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct run`

Record a program (or open an existing trace path/ID) and immediately launch the replay UI.

```sh
ct run <run-trace-path-or-id>
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct host`

Serve a recorded trace over HTTP to a local or remote browser tab.

```sh
ct host
```

### Options
- `--port`: Port to listen on (default: auto-assign; CODETRACER_HOST_PORT)
- `--bind`: Interface to bind (default: 127.0.0.1; CODETRACER_HOST_BIND)
- `--backend-socket-port`: Port to listen on for backend socket
- `--frontend-socket`: Port to listen on for frontend socket
- `--frontend-socket-parameters`: Parameters to forward to frontend socket
- `--idle-timeout`: Host idle timeout (e.g., 30s, 5m, 1h). Default 10m. Use 0/never to disable.
- `--trace-path`: Path to a .ct file, trace folder, or local trace-storage manifest to auto-import and host. Skips the need for a separate ct import.
- `--manifest`: Path to a local shared trace-storage or recording manifest to host.
- `--storage-base-url`: Base URL for storage-server manifest object reads. Also honors CODETRACER_STORAGE_BASE_URL.
- `--storage-tenant-id`: Tenant id for storage-server object reads. Also honors CODETRACER_STORAGE_TENANT_ID.
- `--storage-token`: Replay credential bearer token for storage-server object reads. Also honors CODETRACER_STORAGE_REPLAY_TOKEN.
- `--storage-protocol`: Storage protocol selector (default local-storage). Also honors CODETRACER_STORAGE_PROTOCOL.

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct print`

Stream or verify recorded trace events directly on the command line.

```sh
ct print <print-path>
```

### Options
- `--filter, -f`: Filter events (e.g. 'calls', 'steps', 'http', 'errors')
- `--function`: Show only events for this function name
- `--limit, -n`: Maximum number of events to print
- `--format`: Output format: text (default), json, csv
- `--verify`: Verify recording quality (exit 0 if valid, 1 if not). Checks: trace files exist, events present, HTTP requests found.
- `--follow, -F`: Follow mode: watch for new events (like tail -f)

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct review`

Open a LiveDiff review dataset (`review.json` directory) in the Desktop GUI.

```sh
ct review
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct review collect`

Build a self-contained LiveDiff review dataset (`review.json`) from a git diff and recorded traces.

```sh
ct review collect
```

### Options
- `--repo`: Path to the git repository root.
- `--diff`: Git revision range to diff (e.g. `main..HEAD`). Mutually exclusive with `--diff-file`.
- `--diff-file`: Path to a unified diff file. Mutually exclusive with `--diff`.
- `--recordings`: Directory containing recorded traces to index into the review dataset.
- `--output, -o`: Output directory where `review.json` and `manifest.dr` are written.

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct review inspect`

Inspect a native `rr` LiveDiff review dataset from the terminal.

```sh
ct review inspect <path>
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct test`

Discover workspace tests, run tests with content-bound test certificates, verify coverage, or run trace-based incremental test selection.

```sh
ct test
```

### Options
- `--incremental`: Run only tests whose recorded traces touch modified source lines.
- `--language`: Recorder language for `--incremental` test selection.
- `--program`: Target test suite entry point for `--incremental` runs.

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct test discover`

List test suites discovered from `.codetracer/test.toml` in a workspace.

```sh
ct test discover
```

### Options
- `--workspace`: Workspace root directory.

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct test run`

Run discovered workspace tests via `ct-test` and issue a content-bound test certificate on pass.

```sh
ct test run
```

### Options
- `--workspace`: Workspace root directory.
- `--no-certificate`: Run tests without writing a certificate to the local certificate store.

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct test verify`

Verify that a valid passing test certificate covers the staged tree, worktree, or a specific commit.

```sh
ct test verify
```

### Options
- `--staged`: Verify certificates against the git index (staged tree).
- `--worktree`: Verify certificates against the current working tree.
- `--commit`: Verify certificates against a specific git commit SHA or ref.

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct trace`

Post-process `.ct` trace containers (extract graphics streams, export portable bundles, prepare OmniscientDB).

```sh
ct trace
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct trace extract-gfx`

Run `ct extract-gfx`.

```sh
ct trace extract-gfx <trace-extract-gfx-path>
```

### Options
- `--output-dir, -o`: Directory to extract the graphics stream into. Required.

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct trace export`

Run `ct export`.

```sh
ct trace export <trace-export-path>
```

### Options
- `--portable`: Produce a portable export with embedded binaries and debug symbols, for a recording made by ct record on this machine.
- `--output, -o`: Output path for the exported trace (required).

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct trace omniscient-prep`

Run `ct omniscient-prep`.

```sh
ct trace omniscient-prep <trace-omniscient-prep-path>
```

### Options
- `--mode`: OmniscientDB preparation mode.

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct gfx-replay`

Launch the Visual Replay graphics player on an extracted graphics stream directory.

```sh
ct gfx-replay
```

### Options
- `--gfx-stream`: Path to the extracted graphics-stream directory (required).
- `--http`: Start the player as an HTTP server (used by the GUI).
- `--port`: Port for the HTTP player (only meaningful with --http).
- `--backend`: Rendering backend selector (e.g. 'software' or 'hardware').

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct upload`

Upload a recorded trace or LiveDiff review dataset to CodeTracer Cloud (supports client-side encryption).

```sh
ct upload
```

### Options
- `--id`: a recording id (UUIDv7) — accepts 8+ char short prefix
- `--trace-folder, -t`: the trace output folder
- `--interactive, -i`: explicit flag for interactively choosing a trace
- `--org`: organization to upload to
- `--token`: bearer token (uses stored token if omitted)
- `--base-url`: override the remote server URL
- `--no-portable`: skip adding portable binaries/symbols to MCR traces before upload
- `--no-split-upload`: skip pre-split slice detection and force full trace upload even when slices are present
- `--omniscient-db`: how the server prepares the omniscient-DB artefacts for the uploaded slice (off | on | lazy | pre-prepared; default off). See spec §6.8.6 / M31.
- `--artifact`: path of a local artifact to share (a recording folder, or a review dataset directory produced by `ct review collect`)
- `--kind`: what --artifact holds (recording | review-dataset); only needed when it cannot be recognised from the path itself
- `--encrypt`: encrypt the payload on this computer before uploading. The password is never sent to the service, and a lost password cannot be recovered — not by you and not by CodeTracer
- `--password-file`: read the encryption password from this file instead of prompting. Passing a password as a command-line argument is not supported: it would be visible to every process on the machine
- `--password-stdin`: read the encryption password from standard input (for scripts and CI). Mutually exclusive with --password-file
- `--visibility`: who may read the stored artifact: 'tenant' (members of the owning organisation, the default) or 'tenant-or-invite' (those, plus anyone holding an invite link)

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct download`

Download a shared trace or review dataset by URL.

```sh
ct download <trace-download-url>
```

### Options
- `--token`: bearer token (uses stored token if omitted)
- `--base-url`: override the remote server URL
- `--password-file`: read the decryption password from this file, when the artifact turns out to be encrypted
- `--password-stdin`: read the decryption password from standard input (for scripts and CI). Mutually exclusive with --password-file

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct ci`

Manage CodeTracer CI runs, BPF process monitoring, and recorded CI jobs.

```sh
ct ci
```

### Options
- `--token`: CI API token (uses CODETRACER_TOKEN env var if omitted)
- `--base-url`: Override the remote server URL

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct ci start`

Run `ct start`.

```sh
ct ci start
```

### Options
- `--repo`: Repository URL (auto-detected from git remote if omitted)
- `--commit`: Git commit SHA (auto-detected from HEAD if omitted)
- `--branch`: Git branch name (auto-detected if omitted)
- `--base-commit`: Base commit SHA for diffing
- `--label`: Human-readable label for the run
- `--monitor-processes`: Uploads the process tree of the command to the CI server, including each process's environment variables with their values.

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct ci attach`

Run `ct attach`.

```sh
ct ci attach <ci-attach-run-id>
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct ci exec`

Run `ct exec`.

```sh
ct ci exec <ci-exec-program>
```

### Options
- `--monitor-processes`: Uploads the process tree of the command to the CI server, including each process's environment variables with their values.
- `--record`: Record the command with ct record and upload the recording to the CI run

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct ci finish`

Run `ct finish`.

```sh
ct ci finish
```

### Options
- `--status`: Override run status (passed/failed/error)

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct ci run`

Record a program (or open an existing trace path/ID) and immediately launch the replay UI.

```sh
ct ci run <ci-run-program>
```

### Options
- `--repo`: Repository URL (auto-detected from git remote if omitted)
- `--commit`: Git commit SHA (auto-detected from HEAD if omitted)
- `--branch`: Git branch name (auto-detected if omitted)
- `--base-commit`: Base commit SHA for diffing
- `--label`: Human-readable label for the run
- `--monitor-processes`: Uploads the process tree of the command to the CI server, including each process's environment variables with their values.
- `--record`: Record the command with ct record and upload the recording to the CI run

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct ci log`

Run `ct log`.

```sh
ct ci log <ci-log-message>
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct ci status`

Run `ct status`.

```sh
ct ci status
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct ci cancel`

Run `ct cancel`.

```sh
ct ci cancel
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct list`

List local or remote recordings in text or JSON format.

```sh
ct list <target>
```

### Options
- `--format`: text or json

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct doctor`

Probe installed language recorders or check terminal graphics/Unicode capabilities.

```sh
ct doctor
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct login`

Authenticate `ct` with a CodeTracer Cloud or self-hosted server and optionally set a default organization.

```sh
ct login
```

### Options
- `--default-org`: set a default organization for uploads
- `--base-url`: override the remote server URL

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct install`

Install `ct` onto PATH, register desktop entries, and configure optional BPF/Agent Harbor components.

```sh
ct install
```

### Options
- `--path, -p`: Add ct to PATH (pass --no-path to skip)
- `--desktop, -d`: Install .desktop file (pass --no-desktop to skip, Linux only)
- `--bpf`: Set up BPF monitoring (--no-bpf to skip)
- `--agent-harbor`: Install Agent Harbor (pass --no-agent-harbor to skip)
- `--json`: Output newline-delimited JSON progress events

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct plugins`

Inspect installed CodeTracer plugins, permissions, load status, and recent faults.

```sh
ct plugins
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.

## `ct completion`

Print a shell's completion script

```sh
ct completion <completion-shell>
```

### Exit Codes
- `0` (`OK`): Command completed successfully (or verification passed).
- `1` (`RUNTIME_ERROR`): Recording, replay, upload, or quality verification failed.
- `2` (`USAGE_ERROR`): Invalid command-line flags, missing required argument, or mutually exclusive options.
