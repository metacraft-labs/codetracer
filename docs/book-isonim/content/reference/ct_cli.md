---
title: ct CLI Reference
order: 101
---
## ct CLI Reference

The `ct` command is the main CodeTracer CLI. It records program executions, replays traces, and manages the CodeTracer environment.

### Synopsis

```
ct <command> [options] [<program>] [<args>]
```

### Commands

#### Recording and Replay

| Command                                       | Description                                                          |
| --------------------------------------------- | -------------------------------------------------------------------- |
| `ct run <program> [args]`                     | Record and immediately open in the GUI                               |
| `ct record <program> [args]`                  | Record a trace to disk                                               |
| `ct replay`                                   | Open a trace in the GUI                                              |
| `ct import <trace-folder>`                    | Import a trace from a folder                                         |
| `ct trace extract-gfx -o <dir> <trace>`       | Extract the graphics stream from a `.ct` container                   |
| `ct trace export --portable -o <out> <trace>` | Export a portable trace (embeds binaries and debug symbols)          |
| `ct gfx-replay --gfx-stream <dir>`            | Replay an extracted graphics stream (used by the visual replay GUI)  |

#### DeepReview

| Command                      | Description                                                          |
| ---------------------------- | -------------------------------------------------------------------- |
| `ct review <PATH>`           | Open a review over an exported review dataset                        |
| `ct review collect [options]`| Produce a review dataset from recordings + a diff                    |
| `ct review inspect <PATH>`   | Summarise a dataset without opening a GUI                            |
| `ct agent evidence <PATH>`   | Hand a review dataset to CodeTracer from inside an agent session     |
| `ct agent end-of-turn`       | Run `ct review collect` then `ct agent evidence`, for a project hook |
| `ct agent prompt`            | Print the prompt text that teaches an agent the pair                 |

See the [DeepReview](/deep_review) section for the workflow.

#### Testing

| Command                               | Description                                            |
| ------------------------------------- | ------------------------------------------------------ |
| `ct test discover --workspace <path>` | List the tests in a workspace                          |
| `ct test run --workspace <path>`      | Run the tests; a passing run issues a test certificate |
| `ct test verify <state>`              | Ask whether your test certificates cover a state       |

See [ct test](#ct-test) below.

#### Stylus / EVM

| Command           | Description                                       |
| ----------------- | ------------------------------------------------- |
| `ct arb deploy`   | Deploy a Stylus contract to a local devnode       |
| `ct arb explorer` | Open the transaction explorer for recorded traces |
| `ct arb record`   | Record a Stylus contract execution                |
| `ct arb replay`   | Replay a Stylus trace                             |

#### CI Integration

| Command        | Description                           |
| -------------- | ------------------------------------- |
| `ct ci start`  | Start a CI recording session          |
| `ct ci attach` | Attach to a running CI session        |
| `ct ci exec`   | Execute a command within a CI session |
| `ct ci finish` | Finalize a CI session                 |
| `ct ci run`    | Run a command with CI recording       |
| `ct ci log`    | View CI session logs                  |
| `ct ci status` | Check CI session status               |
| `ct ci cancel` | Cancel a CI session                   |

#### Utility

| Command               | Description                                                                       |
| --------------------- | --------------------------------------------------------------------------------- |
| `ct install`          | Install the CLI tools                                                             |
| `ct version`          | Print the CodeTracer version                                                      |
| `ct help`             | Display help information                                                          |
| `ct list`             | List recorded traces                                                              |
| `ct console`          | Open the interactive console                                                      |
| `ct doctor [<lang>]`  | Check that `ct record` can record each language here (`--json` for CI)            |

#### Online Sharing

| Command       | Description                           |
| ------------- | ------------------------------------- |
| `ct upload`   | Upload a trace                        |
| `ct download` | Download a trace                      |
| `ct login`    | Authenticate with the sharing service |

### ct record

Records the execution of a program into a trace.

```
ct record [options] <program> [-- <program-args>]
```

**Options:**

| Flag                          | Description                                                  |
| ----------------------------- | ------------------------------------------------------------ |
| `--lang <LANG>`               | Override language detection (e.g., `noir`, `python`, `ruby`) |
| `-o, --output-folder <DIR>`   | Output directory for trace files                             |
| `--backend <BACKEND>`         | Recording backend (e.g., `plonky2` for Noir)                 |
| `-e, --export <ZIP>`          | Export trace as a zip archive                                |
| `-c, --cleanup-output-folder` | Remove the output folder after export                        |
| `--trace-kind <KIND>`         | Trace kind: `db` (default), `rr`, or `ttd`                   |
| `--rr-support-path <PATH>`    | (internal) Override path for the RR-backend DAP binary       |
| `--python-interpreter <PATH>` | Path to the Python interpreter to use                        |
| `--pytest [ARGS]`             | Run pytest with the given arguments                          |
| `--unittest [ARGS]`           | Run unittest with the given arguments                        |
| `-t, --stylus-trace <PATH>`   | Path to a Stylus trace file                                  |
| `-a, --address <ADDR>`        | Contract address (Stylus)                                    |
| `--socket <PATH>`             | Unix socket path for event reporting                         |
| `--use-interpose`             | Record graphics API calls for visual replay (MCR backend only) |
| `--portable`                  | Make the trace replayable on another machine, or later after its files change (MCR backend; see below) |

**Language detection:** When `--lang` is not provided, `ct` detects the language from the file extension or project structure:

| Extension / Marker              | Language                  |
| ------------------------------- | ------------------------- |
| `.py`                           | Python                    |
| `.rb`                           | Ruby                      |
| `.nr` or `Nargo.toml`           | Noir                      |
| `.wasm`                         | WASM                      |
| `.small`                        | Small                     |
| `Cargo.toml` with wasm32 target | Rust WASM                 |
| `Cargo.toml`                    | Rust (native, via rr/TTD) |

:::note
Blockchain-specific languages (Circom, Cairo, Aiken, Cadence, Move, Sway, Miden, PolkaVM, Leo, Tolk) use their own recorder binaries. See the [Getting Started](/getting_started) guides for each language.
:::

:::note
**Portable traces:** A native recording refers to the files the program used (its libraries, and any file it mapped) by content hash, so it replays only where those files still exist unchanged. `ct record --portable` makes the trace carry them instead, together with their debug symbols and a description of the recording machine, so it replays on another machine or after the files change. The MCR and rr backends implement it (rr by packing the files the trace mapped into it); a backend that does not yet refuses `--portable` rather than producing a trace that would fail elsewhere. `--upload` implies it for MCR and rr recordings; with a backend that cannot make a portable trace yet, `--upload` still uploads but warns that the trace replays only where the files it used still exist. `CODETRACER_PORTABLE=on|off` sets it from the environment.

Visual recordings for native graphics programs are MCR `.ct` traces produced with `ct record --use-interpose`. CodeTracer opens these traces in the GUI and starts the visual replay player automatically. See [Visual recordings](../usage_guide/visual_recordings.md).
:::

### ct replay

Opens a previously recorded trace in the CodeTracer GUI.

```
ct replay [options] [<program-name>]
```

**Options:**

| Flag                   | Description                                 |
| ---------------------- | ------------------------------------------- |
| `<program-name>`       | Open the most recent trace for this program |
| `--id=<TRACE_ID>`      | Open a trace by its numeric ID              |
| `--trace-folder=<DIR>` | Open a trace from a specific directory      |

When called without arguments, `ct replay` opens an interactive dialog to choose from recent traces.

### ct run

Records a program and immediately opens the trace in the GUI. Equivalent to `ct record` followed by `ct replay`.

```
ct run [options] <program> [-- <program-args>]
```

Accepts the same options as `ct record`.

### ct review

Opens a review over an exported review dataset — the diff, its recorded
executions, coverage and flow. See
[Reading a review](/deep_review/reading).

```
ct review <PATH>
```

| Argument | Description                                                                            |
| -------- | --------------------------------------------------------------------------------------- |
| `<PATH>` | A `review.json` file, or the directory `ct review collect` wrote it into. Required.     |

`ct review` is an ordinary `ct` command, so `ct`'s global options (`--cwd`,
`--inspect`, `--remote-debugging-port`, the `--env-file` family) work with it.
A path that does not exist is diagnosed by `ct` rather than by the renderer.

`ct review` on its own — and `ct review --help` — prints the whole group's
usage, not just the launch form.

:::note
`ct --deepreview <PATH>` and the `ct-native-replay deepreview
{collect,export,inspect}` subcommands are retired. They fail with a message
naming the `ct review` replacement rather than being kept as aliases.
:::

### ct review collect

Produces a review dataset from a set of recordings and a diff. The collector is
chosen by **inspecting the recordings** — native/rr recordings go to the native
replay backend, materialized traces (Python, Ruby, JavaScript, Noir, …) go to
the db-backend collector. There is no `--backend` flag.

```
ct review collect (--repo <DIR> --diff <BASE..HEAD> | --diff-file <PATH>) \
                  --recordings <DIR> --output <DIR> \
                  [--preset <NAME>] [--progress]
```

**Options:**

| Flag                   | Required                       | Default   | Description                                                                      |
| ---------------------- | ------------------------------ | --------- | ---------------------------------------------------------------------------------- |
| `--repo <DIR>`         | Yes (unless `--diff-file`)     | —         | Git repository the diff is read from                                             |
| `--diff <BASE..HEAD>`  | Yes (unless `--diff-file`)     | —         | Diff specification, e.g. `main..HEAD`. Must contain `..`                         |
| `--diff-file <PATH>`   | Yes (unless `--repo`+`--diff`) | —         | A unified diff file instead of `--repo`/`--diff`. Cannot be combined with either |
| `--recordings <DIR>`   | Yes                            | —         | Directory holding the recordings, one subdirectory per run                       |
| `--output <DIR>`, `-o` | Yes                            | —         | Directory the dataset is written to                                              |
| `--preset <NAME>`      | No                             | `default` | Collection preset: `default`, `minimal` or `comprehensive`                       |
| `--progress`           | No                             | off       | Emit JSON Lines progress events on stderr                                        |

Both `--output DIR` and `--output=DIR` are accepted. `collect` takes no
positional arguments.

`collect` writes `review.json` into `--output` beside the collector's own
chunks, so `ct review <the same DIR>` opens exactly what it produced. If the
export half fails, the command says so and exits non-zero rather than reporting
a partial success.

**Presets** differ in sampling intensity only: `minimal` keeps one sample per
line and one execution per function (fastest, smallest); `default` keeps 3 and
10; `comprehensive` keeps 10 and 50 with a deeper value limit.

**Progress events** (`--progress`) are one JSON object per line on stderr:

```
{"fileCount":1,"recordingCount":2,"type":"collection_started"}
{"percentage":0.0,"recordingIndex":0,"recordingTotal":2,"type":"recording_progress"}
{"percentage":50.0,"recordingIndex":1,"recordingTotal":2,"type":"recording_progress"}
{"coverageLines":8,"flowSteps":42,"path":"src/main.nr","symbols":1,"type":"file_collected"}
{"elapsedMs":68,"fileCount":1,"totalFlowSteps":42,"type":"collection_completed"}
```

One `recording_progress` is emitted per recording, before that recording is
collected, so the stream is as long as `--recordings` is deep.

**Diagnostics.** A recordings directory that mixes native and materialized
recordings is refused with a message naming both kinds. An empty directory, a
directory holding no recordings, and a `--recordings` path that does not exist
each get their own message and a non-zero status — never a silently empty
dataset.

### ct review inspect

Reads a dataset and prints summary statistics without opening a GUI.

```
ct review inspect <PATH> [--format text|json]
```

| Flag                | Default | Description                            |
| ------------------- | ------- | -------------------------------------- |
| `<PATH>`            | —       | The dataset directory. Required.       |
| `--format <FORMAT>` | `text`  | `text` (human-readable) or `json`      |

:::note
`inspect` reads the **native** collector's dataset layout (the directory
containing `manifest.dr`) and delegates to the native replay backend. A dataset
produced from a materialized trace is a single `review.json` with no chunks, so
`inspect` reports the missing `manifest.dr`; open it with `ct review`, or read
the JSON directly.
:::

### ct agent evidence

Hands a review dataset to CodeTracer from inside an agent session.

```
ct agent evidence <PATH> [--session <ID>] [--task <ID>] [--workspace <DIR>]
```

| Flag                | Description                                                                         |
| ------------------- | ------------------------------------------------------------------------------------- |
| `<PATH>`            | The dataset: a directory from `ct review collect`, or the `review.json` in it. Required. |
| `--session <ID>`    | The agent session this evidence belongs to                                          |
| `--task <ID>`       | The task the session is working on                                                  |
| `--workspace <DIR>` | The workspace the session is working in                                             |

All three are read from `CODETRACER_AGENT_SESSION_ID`,
`CODETRACER_AGENT_TASK_ID` and `CODETRACER_AGENT_WORKSPACE` — the variables the
agent harness already exports — and the flags override them. The session falls
back to the reference `ct review collect` stamped into the dataset. If none of
the three names a session, the command exits non-zero and says which to supply;
it never invents an id.

The changeset, the recordings and the status the notification carries are read
from the dataset, not restated by the agent.

### ct agent end-of-turn

Runs the two ordinary commands, in order, printing each as it runs it — for use
as a project's end-of-turn hook.

```
ct agent end-of-turn [collect options] [--session <ID>] [--task <ID>] [--workspace <DIR>]
```

It accepts all of `ct review collect`'s options (`--repo`, `--diff`,
`--diff-file`, `--recordings`, `--output`/`-o`, `--preset`, `--progress`) plus
the three above, and fills unset ones from the environment so a hook line can be
bare:

| Variable                       | Fills in       | Default        |
| ------------------------------ | -------------- | -------------- |
| `CODETRACER_REVIEW_REPO`       | `--repo`       | the workspace  |
| `CODETRACER_REVIEW_DIFF`       | `--diff`       | —              |
| `CODETRACER_REVIEW_DIFF_FILE`  | `--diff-file`  | —              |
| `CODETRACER_REVIEW_RECORDINGS` | `--recordings` | `.ct/runs`     |
| `CODETRACER_REVIEW_OUTPUT`     | `--output`     | `.ct/review`   |

### ct agent prompt

Prints the prompt text that teaches an agent the collect-then-hand-over pair.
Install it into a project's agent instructions with:

```bash
ct agent prompt >> AGENTS.md
```

The text describes only commands that ship. It teaches the order *test, then
commit*: run the tests, and commit exactly what was tested once they pass. A
passing run's test certificate already covers that commit, so the text tells
the agent not to run the tests again after committing.

### ct test

Discovers and runs a workspace's tests, and checks whether a state of the
repository has already been tested. A passing `ct test run` issues a **test
certificate**: a record saying which test files passed, on which platform,
against which content of the tracked files.

```
ct test discover (--workspace <path> | --file <path>) [--json]
ct test run --workspace <path> [options]
ct test verify (--staged | --worktree | --commit <rev>) [options]
```

:::note
`ct test run` hands the run to `ct-test`, the test runner every CodeTracer
package installs beside `ct`, with the same options, working directory and
environment; its output, exit status and certificate are `ct-test`'s own.
`ct` looks for `ct-test` next to its own executable (after resolving symlinks),
then in the installation's `tools` directory, then on `PATH`. If it finds none,
it refuses the run and lists the places it looked. `ct test discover` and
`ct test verify` run in `ct` itself.
:::

`ct test discover` prints the tests it finds as JSON. By default it looks only
at the workspace's own files; `--scope auto|vcs|walk|unscoped` (or the
`CT_TEST_SCOPE` environment variable) selects the rule, and `--unscoped`, short
for `--scope unscoped`, also includes vendored and ignored trees.

#### What a certificate covers

A certificate is bound to the **content of the tracked files** as the tests ran
against them, not to a commit. Run the tests on your working tree as it is: you
do not need to commit first, and a commit that records exactly the tested
content is covered with no second run. A later commit with the same content (an
amended message, a cherry-pick that lands on identical content) is covered too.

A commit is covered only when it records what was tested. These do not:

- committing only part of what you tested (`git add -p`);
- a new file the tests used that was not `git add`ed before the run — untracked
  files are not part of the content;
- a commit hook that reformats or regenerates tracked files — run such steps
  before `ct test run`, not at commit time.

If anything changes after the tests pass, run the tests again before
committing.

#### ct test run options

| Flag                              | Description                                                                                 |
| --------------------------------- | ------------------------------------------------------------------------------------------- |
| `--workspace <path>`              | The workspace to discover and run tests in. Required.                                       |
| `--file <f>`                      | Run only the tests in one file                                                              |
| `--partition file:<path>`         | Run only the tests the allow-list file names                                                |
| `--threads N`                     | Worker threads (default: `REPRO_TEST_THREADS`, else the CPU count)                          |
| `--json`                          | Accepted; the run summary on stdout is JSON either way                                      |
| `--summary <path>`                | Also write the run summary to `<path>`                                                      |
| `--no-certificate`                | Issue no certificate and write nothing to the certificate store                             |
| `--untracked <mode>`              | `reads` or `strict`: how untracked files affect the certificate (see below); overrides `.codetracer/test.toml` |
| `--sign-key <path>`               | Sign the certificate with this OpenSSH ed25519 private key. Signing is off unless given.    |
| `--key-id <id>`                   | The key id recorded with the signature. Required with `--sign-key`, and only with it.       |

There is no option to write a certificate to a path of your choice: every
certificate goes to the local certificate store (below). To have one as a file,
ask the test-certificates helper tool for its path (see "Certificates as files,
and with a push" below), or copy it out of the store.

`ct test run` exits `0` when tests ran and all passed, `1` when tests ran and
one did not (or the command line was rejected), and `2` when **no test ran at
all**. Whether a certificate was issued never changes the exit status. The run
summary carries a `certificate` object either way: the issued record and where
it was written, or `withheld_reason`, `message` and `remedy`.

#### The local certificate store

Certificates never go into your repository: a file in the working tree would
change the very content it describes. `ct test run` writes each certificate to
your **local certificate store**, a per-user directory outside every
repository, which CodeTracer's status bar and `ct test verify` read.

The store has two roots, and readers search both. `ct test run` writes only the
**user root**:

| Platform                   | User root                                                                                              |
| -------------------------- | ------------------------------------------------------------------------------------------------------ |
| any                        | `$TEST_CERTIFICATES_DIR`, when set to an absolute path                                                  |
| Linux and other Unix-likes | `$XDG_STATE_HOME/test-certificates` when `XDG_STATE_HOME` is absolute, else `~/.local/state/test-certificates` |
| macOS                      | `~/Library/Application Support/test-certificates`                                                       |
| Windows                    | `%LOCALAPPDATA%\test-certificates`                                                                      |

The **system root** is your partition of a machine-wide directory, written by
privileged test services that run under their own account:

| Platform                   | System root                                                     |
| -------------------------- | --------------------------------------------------------------- |
| any                        | `$TEST_CERTIFICATES_SYSTEM_DIR/<uid>` (`<SID>` on Windows), when set to an absolute path |
| Linux and other Unix-likes | `/var/lib/test-certificates/<uid>`                              |
| macOS                      | `/Library/Application Support/test-certificates/<uid>`          |
| Windows                    | `%ProgramData%\test-certificates\<SID>`                         |

A relative value of any of these variables is ignored. A user root that
resolves inside the repository being tested is refused: the certificate is
issued but not written, and the run says so on stderr.

Inside a root, a certificate is stored at
`v1/<algorithm>/<digest>/<payload-hash>.toml`, keyed by the content it
describes, so a certificate issued in one clone or worktree is found from
another holding the same content. Several certificates for the same content
(other platforms, other partial runs) sit side by side.

The store is a cache. Each run that writes keeps the 20 most recently written
content directories, plus those for the current `HEAD`'s content (for the whole
repository and for every scope the repository declares for its certificates),
and removes the rest. A removed certificate is re-issued by running the tests
again.

A user root owned by another account is refused before anything is written,
and certificate files are created readable by you only. When the content ids
of `HEAD` cannot be computed, the store is not trimmed at all on that run.

Readers search both roots. When one cannot be searched (its location cannot
be resolved, or it exists and cannot be read), a certificate found in the
other still counts, but "no certificate found" is never claimed: `ct test
verify` exits `2` and the status bar reads *Unverifiable*, naming the root.

#### Certificates as files, and with a push

`ct test` writes certificates only to your local store and pushes them
nowhere. The [test-certificates helper
tool](https://github.com/metacraft-labs/test-certificates-tools) (`test-certificates`,
not part of CodeTracer) works on the same store:

- **A certificate as a file.** `test-certificates find --worktree` (or
  `--staged`, or `--commit <rev>`) prints the paths of the certificates stored
  for that state's content, from both roots; copy the one you need.
  `test-certificates put <file>` puts a certificate you were given into your
  store, under its content-addressed name.
- **Certificates with every push.** `test-certificates hook install` installs a
  `pre-push` hook (when the repository has none) whose body,
  `test-certificates hook pre-push`, copies the certificates for the commits a
  push introduces into the shared git notes ref
  `refs/notes/test-certificates/certificates` and pushes it. It never fails the
  push. A repository that already has a `pre-push` hook calls
  `test-certificates hook pre-push "$@"` from it; the tool's [user
  guide](https://github.com/metacraft-labs/test-certificates-tools/blob/stable/docs/users/README.md)
  shows how to share the hook's standard input.

:::note
Earlier versions of `ct test` wrote certificates to `.ct/certificates/` inside
the workspace. That directory is no longer read or written, and is safe to
delete. Keep `.ct/.gitignore`: `ct review collect` and `ct record -o` write it
so that CodeTracer's own files under `.ct/` never appear as untracked files.
:::

#### When no certificate is issued

The tests still run, and the exit status is theirs; only the certificate is
withheld. `ct test run` prints `no certificate issued — <why>` and the remedy
on stderr, and the summary carries the same `withheld_reason`, `message` and
`remedy`.

| `withheld_reason`           | Why                                                                                     | What to do                                                                                     |
| --------------------------- | --------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| `wrAttestationDisabled`     | `--no-certificate` was given                                                            | Leave it out                                                                                   |
| `wrNoTestsExecuted`         | No test executed, or every test that finished was skipped                               | Check the workspace and any `--partition` list; un-skip at least one test                      |
| `wrTestsFailed`             | A test did not pass                                                                     | Fix the failing tests and run again                                                            |
| `wrNoTargets`               | The tests that ran had no file to attribute them to                                     | Check that the tests are discovered from test files in the workspace                           |
| `wrVcsUndeterminable`       | Not a git repository, or git could not answer                                           | Run the tests inside a git repository, with git working                                        |
| `wrContentChanged`          | Tracked files changed while the tests ran                                               | Finish the edit first; run formatters and code generators before the tests, not from inside them; have tests write only ignored or temporary files |
| `wrUnmergedEntries`         | The index has unresolved merge conflicts                                                | Resolve the conflicts and `git add` the files, or `git merge --abort`                          |
| `wrIndexHidesWorktree`      | A file is marked `assume-unchanged`, or `skip-worktree` while present                   | `git update-index --no-assume-unchanged` / `--no-skip-worktree` on the named files             |
| `wrSubmoduleModified`       | A submodule has uncommitted changes                                                     | Commit or revert the changes inside the submodule                                              |
| `wrUntrackedInput`          | Untracked files, as the untracked mode decides (below)                                  | `git add` the files the tests need; ignore or delete the rest                                  |
| `wrUntrackedModeUnresolved` | `.codetracer/test.toml` exists and cannot be used, and `--untracked` was not given      | Fix the file, or pass `--untracked`                                                            |
| `wrSigningFailed`           | `--sign-key` was given and signing failed                                               | Check that the key exists and is an OpenSSH private key, and that `ssh-keygen` is on `PATH`    |

Once the cause is dealt with, run the tests again. Any other reason is a
defect in `ct test` itself, and its remedy says so.

#### Untracked files

Untracked files are not part of the content a certificate describes. The
untracked mode decides when they withhold one. It is `--untracked` when given,
else `[certificate] untracked` in `.codetracer/test.toml`, else `reads`:

- **`reads`** withholds only when the run captured the files its tests read and
  one of them is untracked. When untracked files exist as a run starts, `ct
  test run` runs the processes its tests launch under the io-mon file monitor
  and records what they read (`read_set = captured`). The Nix package installs
  the monitor beside `ct-test`. Where it cannot watch — the monitor is not
  installed, or a process escaped it (a statically linked test binary, such as
  Go's; a JIT runtime such as node, whose generated code the monitor cannot
  vouch for; on macOS, a system-protected binary for which no unprotected copy
  is on `PATH`) — it does not guess: it issues, records `untracked = true`, and
  its summary says `read_set = not-captured` and why.
- **`strict`** withholds whenever an untracked file that git does not ignore
  exists, and names the files.

An unknown `--untracked` value is a usage error before any test runs.

#### .codetracer/test.toml

A project can commit `ct test`'s configuration as `.codetracer/test.toml` in the
workspace:

```toml
schema = "codetracer.test.v1"

[certificate]
targets = ["tests/parser_test.nim", "tests/eval_test.nim"]
untracked = "strict"
```

| Key                       | Meaning                                                                                                    |
| ------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `schema`                  | Required: `"codetracer.test.v1"`                                                                           |
| `[certificate] targets`   | The test files `ct test verify` requires by default: workspace-relative paths, not empty, at most 1024     |
| `[certificate] untracked` | `"reads"` (the default) or `"strict"`; see above                                                           |

Both `[certificate]` keys are optional. Any other key, a missing or unknown
schema, or a malformed value makes the file unusable: unless `--untracked` is
given, `ct test run` warns before the tests run and withholds the certificate;
unless `--targets` is given, `ct test verify` exits `2`. The file is data only;
nothing in it is executed.

#### ct test verify

Answers one question: do the certificates in your local certificate store (both
roots) cover this state?

| Flag                                | Description                                                                                       |
| ----------------------------------- | ------------------------------------------------------------------------------------------------- |
| `--staged`                          | The index being committed — exactly the tree the next commit will record, also inside a pre-commit hook |
| `--worktree`                        | The tracked files as they are now                                                                 |
| `--commit <rev>`                    | A commit's content                                                                                |
| `--workspace <path>`                | The workspace (default: the current directory)                                                    |
| `--targets <t>[,<t>...]`            | The test files that must be covered                                                               |
| `--platform <p>[,<p>...]`           | The platforms that must be covered, as `os/arch` (default: this machine's, e.g. `linux/amd64`)   |
| `--json`                            | Also print the full report on stdout                                                              |

Exactly one of `--staged`, `--worktree` and `--commit` is required. The test
files that must be covered are `--targets` when given; else
`[certificate] targets` in `.codetracer/test.toml` **as the evaluated state has
it** (the staged file for `--staged`, the commit's for `--commit`); else every
test file `ct test discover` reports that can run on this machine. Only
certificates `ct test` issued are considered; others are reported as ignored.
Coverage may be split across several certificates.

| Exit | Meaning                                                                                                                                        |
| ---- | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| `0`  | Covered                                                                                                                                        |
| `1`  | Not covered: no certificate exists for this content, or some exist and none covers what is required. The message says which. Run the tests.   |
| `2`  | Could not decide: a state with no content id, a certificate it cannot evaluate that might have covered the gap, a search that could not cover one of the store's two roots (when what was searched does not cover the state), an unreadable `.codetracer/test.toml`, an empty requirement, or a command line it cannot act on |

It always prints exactly one line on stderr saying which, and why.

#### A pre-commit hook

To have `git commit` refuse content the tests have not passed on, put this one
line **last** in `.git/hooks/pre-commit`:

```sh
ct test verify --staged
```

Run it last: it must come after every hook step that rewrites or stages files,
or the commit records content the check never saw. It is an early answer, not
enforcement: `git commit --no-verify` skips it. `ct test` installs no hook
itself.

### ct trace origin

Prints the backward dataflow chain (an "origin chain") for a variable.
Walks assignments / parameter passes / return captures / field-or-index
accesses backward from the queried `(variable, step, frame)` until a
terminator (computational expression, literal, parameter at the
recording boundary, etc.) is reached. Drives the same `ct/originChain`
DAP request as the `Trace.value_origin(...)` Python binding and the
`get_value_origin` MCP tool.

```
ct trace origin <trace-path> --variable <NAME> [options]
```

**Options:**

| Flag                              | Description                                                                                       |
| --------------------------------- | ------------------------------------------------------------------------------------------------- |
| `<trace-path>`                    | Path to the trace directory (required positional argument).                                       |
| `--variable <NAME>`               | Variable identifier to query. V1 is identifier-only; dotted paths are reserved. **Required.**     |
| `--step <N>`                      | Step id at which to query. Defaults to the trace's current execution point.                       |
| `--frame <N>`                     | DAP frame id at which to query. Defaults to the topmost frame.                                    |
| `--max-hops <N>`                  | Maximum hops in this batch. Default: `16`.                                                        |
| `--format <json\|markdown\|text>` | Output renderer. Default: `text`.                                                                 |
| `--lazy`                          | Allow the backend to return a `continuationToken` instead of walking the full chain in one shot.  |

**Formats:**

- `text` — ASCII layout matching spec §3.2 (newest hop first, terminator
  at the bottom, frame-transition glyphs inline). Good for terminal
  copy-paste.
- `markdown` — fenced chain with classification badges and a per-hop
  table. Paste straight into a bug report.
- `json` — canonical `OriginChain` wire schema, pretty-printed. Use for
  scripting or downstream tooling.

**Example:**

```bash
ct trace origin /traces/my-bug.ct --variable total --step 137 --format text
```

For multi-step agent workflows that need to compose origin lookups with
locals/history/breakpoints, prefer `ct trace exec --script <file.py>
<trace-path>` and call `trace.value_origin(...)` inside the script — the
trace stays loaded across calls and the classifier's pattern cache is
reused.

See [Value Origin Tracking](../usage_guide/value-origin-tracking.md) for
the user-facing walkthrough.

### ct trace extract-gfx

Extracts the graphics stream from a `.ct` trace container into a directory the visual replay player can consume.

```
ct trace extract-gfx -o <output-dir> <trace>
```

**Options:**

| Flag                       | Description                                                            |
| -------------------------- | ---------------------------------------------------------------------- |
| `<trace>`                  | Path to the `.ct` trace container to extract (required positional).    |
| `-o, --output-dir <DIR>`   | Directory to extract the graphics stream into. Required.               |

See [Visual recordings](../usage_guide/visual_recordings.md) for the full workflow.

### ct trace export

Exports a recorded trace to a single file, optionally producing a portable bundle with embedded binaries and debug symbols.

```
ct trace export [--portable] -o <output> <trace>
```

**Options:**

| Flag                  | Description                                                        |
| --------------------- | ------------------------------------------------------------------ |
| `<trace>`             | Path to the source trace to export (required positional).          |
| `--portable`          | Produce a portable export with embedded binaries and debug symbols.|
| `-o, --output <PATH>` | Output path for the exported trace (required).                     |

### ct gfx-replay

Replays an extracted graphics stream. The CodeTracer GUI launches this automatically when opening a visual `.ct` trace; running it directly is useful for diagnostics.

```
ct gfx-replay --gfx-stream <dir> [--http --port <N>] [--backend <BACKEND>]
```

**Options:**

| Flag                  | Description                                                                |
| --------------------- | -------------------------------------------------------------------------- |
| `--gfx-stream <DIR>`  | Path to the extracted graphics-stream directory (required).                |
| `--http`              | Start the player as an HTTP server (used by the GUI).                      |
| `--port <N>`          | Port for the HTTP player (only meaningful with `--http`).                  |
| `--backend <BACKEND>` | Rendering backend selector — e.g. `software` or `hardware`.                |

### ct doctor

Checks that `ct record` can record each language on this machine. For each language it looks for the recorder, and for the language runtime the recorder runs under, where `ct record` would look; runs the recorder's version mode, which has 10 seconds to answer; and says what is missing and how to fix it. Native languages (C, C++, Rust, Go, ...) report `ct-native-replay` and the backend it records them with.

```
ct doctor [<language>] [--lang <language>] [--json]
```

**Arguments:**

| Argument     | Description                                                                                                              |
| ------------ | ------------------------------------------------------------------------------------------------------------------------ |
| `<language>` | Probe only this language, as `--lang` does. `ct doctor terminal` prints the terminal's capability report instead.        |

**Options:**

| Option              | Environment          | Description                                                                                                         |
| ------------------- | -------------------- | ------------------------------------------------------------------------------------------------------------------- |
| `--lang <language>` | `CODETRACER_LANG`    | Probe only this language. Every `ct record --lang` spelling works (`python`, `py`, `ruby`, `js`, `rust`, `wasm`). |
| `--json`            | `CODETRACER_JSON=on` | Print the report as one JSON object on stdout, and nothing else.                                                  |

Without a language every language `ct record` can record is probed. The exit code is 0 when every probed language is ready, 1 when at least one is not, and 2 for an argument error such as an unknown language.

The JSON report has a `schema` (1), a `ready` flag and one entry per language:

```json
{"schema":1,"ready":true,"languages":[{"language":"bash","ready":true,"checks":[
  {"category":"recorder-presence","status":"pass","detail":"/usr/bin/codetracer-bash-recorder"},
  {"category":"recorder-version","status":"pass","detail":"codetracer-bash-recorder 0.1.0"}]}]}
```

A check's `category` is `recorder-presence`, `recorder-version`, `language-runtime` or `backend-reachability`; its `status` is `pass`, `fail` or `skip` (with the reason in `detail`). A failed check also has a `reason` (`not-found`, `timeout`, `bad-version-output` or `unreachable`) and a `remedy`. A language is ready when none of its checks failed.

Run this when `ct record` cannot find a recorder, or in CI before recording, to see which interpreter and recorders `ct` will use.

### ct trace exec

Runs a Python replay-script against a recording. The script body is the
same one consumed by the MCP `exec_script` tool, so the same logic runs
from a terminal session and from an agent workflow.

```
ct trace exec --script <file.py> <trace-path>
```

Inside the script a `trace` object is pre-bound to the loaded recording.
Methods include `trace.locals()`, `trace.history()`, navigation
(`trace.step_over()` etc.), and `trace.value_origin(...)` for origin
chains. See the
[Python API reference](https://github.com/metacraft-labs/codetracer/tree/main/python-api)
for the full surface.

### Environment Variables

| Variable                        | Description                                                             |
| ------------------------------- | ----------------------------------------------------------------------- |
| `CODETRACER_PYTHON_INTERPRETER` | Path to the Python interpreter for recording                            |
| `CODETRACER_NOIR_EXE_PATH`      | Path to the Noir tracer binary                                          |
| `CODETRACER_WASM_VM_PATH`       | Path to the WASM VM binary (wazero)                                     |
| `CODETRACER_RECORDING`          | Set to `1` during recording                                             |
| `CODETRACER_CALLTRACE_MODE`     | Call trace mode: `FullRecord`, `RawRecordNoValues`, `NoInstrumentation` |
| `CODETRACER_SHELL_ID`           | Shell session ID (for CodeTracer Shell)                                 |
| `CODETRACER_CT_MCR_CMD`         | Override the internal MCR binary that `ct trace extract-gfx` invokes     |
| `CODETRACER_PORTABLE`           | `on`/`off`: default for `ct record --portable` (the flag wins)          |
| `CODETRACER_CT_GFX_PLAYER_CMD`  | Override the internal player binary that `ct gfx-replay` launches        |
| `CODETRACER_CT_GFX_PLAYER_BACKEND` | Default backend for `ct gfx-replay` (equivalent to `--backend`), for example `software` |
| `CODETRACER_NATIVE_REPLAY_PATH` | Path to the `ct-native-replay` binary used by native `ct review collect` / `ct review inspect` |
| `CODETRACER_AGENT_SESSION_ID`   | Agent session `ct agent evidence` and `ct review collect` attribute a review to |
| `CODETRACER_AGENT_TASK_ID`      | Task the agent session is working on                                    |
| `CODETRACER_AGENT_WORKSPACE`    | Workspace the agent session is working in                               |
| `CODETRACER_REVIEW_REPO`        | `ct agent end-of-turn` default for `--repo`                             |
| `CODETRACER_REVIEW_DIFF`        | `ct agent end-of-turn` default for `--diff`                             |
| `CODETRACER_REVIEW_DIFF_FILE`   | `ct agent end-of-turn` default for `--diff-file`                        |
| `CODETRACER_REVIEW_RECORDINGS`  | `ct agent end-of-turn` default for `--recordings` (falls back to `.ct/runs`) |
| `CODETRACER_REVIEW_OUTPUT`      | `ct agent end-of-turn` default for `--output` (falls back to `.ct/review`) |

### Output Format

All recordings produce a trace directory containing:

| File                        | Description                                             |
| --------------------------- | ------------------------------------------------------- |
| `trace.bin` or `trace.json` | The trace data (binary or JSON format)                  |
| `trace_metadata.json`       | Metadata about the trace (language, program, timestamp) |
| `trace_paths.json`          | Source file paths referenced in the trace               |
| `symbols.json`              | Extracted symbols (for Noir and some languages)         |
