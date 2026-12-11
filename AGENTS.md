# Instructions for Codex

## UI design decisions are not yours to undo

`docs/UI-Design-Decisions.md` records the desktop interface's deliberate design
decisions. Read it before changing anything under `src/frontend/styles/` or the
views in `src/frontend/viewmodel/views/`. Do not remove, undo or restyle a recorded
decision as part of a refactor, regression fix, test repair or merge. If one blocks
your task or looks like the cause of a bug, stop and ask Nikolay Fenixov (`fenix-ov`).

After any change or merge touching the frontend, run
`python3 ci/test/ui-design-decisions.py`. If a guard fails, restore the decision.
Do not edit the guard. Git can drop a decision in a merge with no conflict, so
check after every merge.

After any change under `src/frontend/styles/`, also run
`just test-css-token-resolution` in the dev shell. Stylus copies an undefined
variable, or any variable written inside `calc(…)`, into the CSS unchanged; the
browser drops that rule and nothing else reports it. Write such a `calc()` as
`"calc(%s + %s)" % (A B)`. CI runs this check on pull requests and on `dev`;
nothing runs it on `agents`, so run it yourself there.

## Styling with the design system

Colours, type and spacing come from the CodeTracer design system
(`libs/codetracer-design-system`, Figma file `Ytr6Ux4bYZYRUBpgNsSVml`).

- Use the token variables from `src/frontend/styles/generated/`: colours are
  `colors-ui-*` and `colors-editor-*`, type is `type-ui-*` and `type-editor-*`,
  spacing is `gap-*`, `padding-*` and `border-*`. Never write a hex, `rgb()` or
  px value in a component stylesheet. Write sizes in rem or em (root 16px).
- Never edit `generated/`. `scripts/tokens-to-styl.sh` builds it from the
  design-system JSON, and `ci/test/design-tokens-fresh.sh` fails if it is stale.
- Choose colours with `libs/codetracer-design-system/docs/foundations/color.md`:
  every token with what it is for and its Dark and Light value. Missing a token?
  Don't invent a colour. Use the nearest role and ask Nikolay.
- Reuse the shared looks instead of restyling: buttons are the
  `ct-button-<size>-<type>` classes and the `control-button*()` mixins,
  keyboard focus is `key-focus()`, icons are `button-icon()` / `mask-icon()`,
  tooltips are `tooltip-look()` (all in `components/button.styl`); dropdowns are
  `dropdown-surface()` and tabs `segmented-tabs()` (`components/shared_widgets.styl`);
  the checkbox is `.ct-checkmark` (`components/checkmark.styl`).
- Space Grotesk for all interface text; Space Mono only for code and program
  data. Dark theme: no font weight above 300.
- Before building or changing a component, read its page in
  `libs/codetracer-design-system/docs/components/` if one exists (e.g.
  `button.md`), then `docs/UI-Design-Decisions.md` for what you must not undo.

## Where a checkout — or a worktree — has to live

**A checkout of this repo must sit DIRECTLY under the workspace root, beside its
sibling repos.** A `git worktree` is a checkout and this rule is not relaxed for
it: put worktrees at `<workspace>/<name>`, never at `<workspace>/.agent-wt/<name>`
or in any other subdirectory, and never outside the workspace.

```
/path/to/workspace/          # the workspace root
  codetracer/                # the main checkout
  my-feature/                # CORRECT — a worktree, beside the siblings
  isonim/  runquota/  nim-agents/  codetracer-trace-format/  ...
  .agent-wt/
    my-feature/              # WRONG — its parent is `.agent-wt`, which has no siblings
```

The reason is that **the parent directory of the checkout IS the workspace root,
by definition**, for four independent resolvers that reach siblings by the
relative path `../<sibling>`:

| resolver | where | how it fails from the wrong place |
| --- | --- | --- |
| Nim | `config.nims` (`repoRoot.parentDir()`) | `--path` to a missing dir is silently ignored → `cannot open file: runquota_process`, minutes in |
| Cargo | `src/db-backend/Cargo.toml` (`path = "../../../codetracer-trace-format/…"`) | `failed to load manifest` |
| cc | `src/db-backend/build.rs` (`../../../codetracer-native-recorder/ct_emulator`) | 81 undefined `mcr*` symbols at link |
| Repro/Nix | `repro.nim` and native workspace input overrides (`../io-mon`, `../reprobuild`, …) | sibling overrides cannot be resolved |

None of the four can be pointed elsewhere per-worktree, so relocating the
checkout is the only fix. In particular **`runquota`, `io-mon` and
`nim-stackable-hooks` have no override at all** by design — see the tier notes
in `scripts/require-siblings.sh` — so no environment variable can paper over a
badly-placed worktree.

Create one like this, from the main checkout:

```bash
git -C /path/to/workspace/codetracer worktree add /path/to/workspace/<name> <branch>
```

and move a misplaced one like this:

```bash
git worktree move /path/to/workspace/.agent-wt/<name> /path/to/workspace/<name>
```

`scripts/require-siblings.sh` runs before every build (`just build-once`,
`just build`, `just test-gui`, …) and refuses a badly-placed checkout by name.
**Do not answer it with `CODETRACER_SKIP_SIBLING_CHECK=1`**: that escape hatch is
for genuinely different layouts (vendored trees, Nix builds that pre-stage the
paths). Used here it only removes the message — the build still cannot see the
siblings and dies later naming a *module* instead of the real problem.

## Building the full frontend (Nim + Electron)

To rebuild the full CodeTracer frontend (Nim backend CLI, Nim renderer JS, webpack bundles):

```
just build-once
```

This runs the Reprobuild build (`repro build`, incremental) and webpack. Use this after modifying any `.nim` files in
`src/ct/`, `src/frontend/`, or `src/common/`.

## Local dev-env services (`repro up`)

What this repo declares today, and what it does **not**:

```sh
repro up    --activity=frontend   # brings up `browser-replay` (the nginx harness)
repro down  --activity=frontend
repro tasks --activity=frontend
```

That is the whole service graph: **one** service, `browser-replay`, declared in
`repro.nim` under activities `frontend` and `tests`, and described in
[`browser-replay/README.md`](browser-replay/README.md). `repro up` with no
`--activity` starts nothing, because the `default` activity declares no
services — so silence there is the design, not a failure.

**There is no local identity provider in this repo.**
`src/frontend/viewmodel/identity/issuer.nim` opens with "The shared identity
issuer: Zitadel at `login.metacraft-labs.com`" — one issuer, shared across
products, rather than CodeTracer's own. Nothing here stands up a local
equivalent, so a local run has no issuer to talk to unless one is already
running on the machine.

A sibling checkout in the same workspace does run one as part of its own local
stack; if you have that checkout, its `local-dev/README.md` is the authority on
bringing it up and on a known defect where the command exits non-zero on a
session that came up correctly.

**Do not add a second copy of the issuer here to work around that.** Two
definitions of one shared service is the outcome worth avoiding, and the reason
it is not simply factored into something both repos reference is a reprobuild
limitation rather than an oversight: a dev-env service is declared as a name, an
activity list and an opaque metadata string, with no composition and no way to
reference a service declared elsewhere. That gap — and the build-caching
consequence that follows from it — is recorded in the reprobuild specs repo's
`issues/` folder, dated 2026-10-07.

## Launching the TUI / GPUI for the user

The user-facing reference is README.md, "Running the terminal (TUI) and native
(GPUI) front-ends". The agent recipe, from a clean shell at this checkout's root:

1. **Environment.** Run build/record commands as `repro exec . -- <cmd>` (no
   interactive shell, no direnv). The first run in a checkout takes minutes.
2. **Siblings at the pin.** `../isonim-tui` and `../isonim-gpui` must contain the
   revisions `flake.lock` pins (`jq -r '.nodes["isonim-tui"].locked.rev' flake.lock`),
   or the TUI fails to compile with undeclared identifiers from isonim-tui. Do not
   move the user's sibling checkouts; use the `../<repo>-pin` worktree loop from
   README.md and `export ISONIM_TUI_SRC=$PWD/../isonim-tui-pin/src
   ISONIM_GPUI_SRC=$PWD/../isonim-gpui-pin/src` before building.
3. **Build:** `repro exec . -- just build-once` (only if `src/build-debug-repro/bin/ct` or
   `replay-server` is missing), then `repro exec . -- just build-tui`.
4. **A trace.** Reuse `test-logs/tui-fixtures/calc-*/` if `just test-tui` has run
   here, or record one: `repro exec . -- ct record -o /tmp/ct-calc
   test-programs/calc/main.py`. Package-style Python needs
   `repro exec . -- env PYTHONPATH=<pkg-parent> ct record ...` (a `PYTHONPATH`
   exported before `repro exec` is replaced by the environment's).
5. **Check it headless first:** `build/bin/codetracer-tui --headless <trace>`
   prints one screen and exits; the built binaries run without the environment.
6. **Open it in a tmux split for the user** (from inside their tmux session; it
   creates a NEW pane and leaves the others alone, `-d` keeps focus where it is):

   ```bash
   tmux split-window -v -c "$PWD" "build/bin/codetracer-tui <trace> || read"
   ```

   Equivalent through the launcher: `src/build-debug-repro/bin/ct replay --ui=tui <trace>`.
   A dev build finds the `replay-server` of its own checkout, in the order
   `src/common/replay_server_path.nim` defines (the build's published output
   root, then `src/build-debug-repro/bin/`, then cargo's `target/` trees); set
   `REPLAY_SERVER_BIN=<path>` when the engine
   lives elsewhere (for example another worktree's build).
7. **State.** When launching for the user, do NOT set `CODETRACER_TUI_LAYOUT_DIR`:
   they expect their own remembered layout in `$XDG_STATE_HOME/codetracer/`
   (`~/.local/state/codetracer/tui-layout.json`). When YOU drive the TUI for
   testing, always set `CODETRACER_TUI_LAYOUT_DIR=<scratch dir>` so a test never
   rewrites the user's layout or `icons` choice — and a scratch
   `CODETRACER_HOME` (see "Tests never touch your real CodeTracer state"), which
   keeps the trace index, recordings and config out of their profile as well.
8. **Stopping.** The user quits with `q`; closing the pane also ends it. Each
   running TUI owns one `replay-server` child, which exits with it. The
   orphan-sensitive pty suites (`test_real_no_orphans`, `test_real_pty_lifecycle`,
   `test_real_signal_handling`, and the engine counts in `test_plat47_vcs_focus_refresh`
   and `test_plat49_panes`) count only the engines their own sessions started:
   each session carries a per-run token in its environment
   (`CODETRACER_TUI_TEST_RUN_TOKEN`, `real_terminal/lifecycle_support.nim`), and
   the detector matches it in `/proc/<pid>/environ`. The user's open TUI pane and
   other worktrees' engines therefore neither fail them nor hide a leak, so a
   survivor they report is this run's. A new pty suite whose engines are checked
   must spawn through `tuiSession` or call `carryRunMark()` on its builder. Never
   kill a replay-server you did not start.

GPUI: build the windowed shim in the same isonim-gpui checkout the build compiles
against (`repro exec . -- bash -c 'cd rust && cargo build --features gpui-backend'`
inside it), `repro exec . -- just build-gpui`, and launch with
`repro exec . -- bash -c 'LD_LIBRARY_PATH=$CODETRACER_GPUI_RUNTIME_LIB_PATH
src/build-debug-repro/bin/ct replay --ui=gpui <trace>'` from a graphical session. With
no display, use `--report-plan` (same command) to check the build; `--headless`
is TUI-only and `ct` refuses it with `--ui=gpui`. A window launch that cannot
open a window (the featureless shim, or no `DISPLAY` / `WAYLAND_DISPLAY`) exits 3
and names the cause on stderr. Read that line rather than retrying the launch.

## Building the db-backend

```
# inside src/db-backend
cargo build
```

## Running tests

```
# inside src/db-backend
CODETRACER_HOME="$(mktemp -d)" cargo test
```

### Sibling recorders and tools are built by the tests that need them

Suites that drive a recorder or tool from a sibling checkout (BEAM, JS and
Ruby recorders, `ct-native-replay`, `ct-mcr`, `ct-print`, and the `ct-instrument` +
JS recorder + `session-manager` set the materialised cross-process
recordings are made with) provision it themselves: when no override names a
tool, the finder in `tests/test_harness/mod.rs` (and, for `ct-native-replay`,
`ct-mcr` and the Ruby recorder, the backend-manager tests
`real_recording_integration.rs` and `meta_dat_real_mcr_recording.rs`, through
the same `tests/test_harness/sibling_provisioning.rs`) runs
`scripts/build-siblings.sh --only <key>` (or
`scripts/provision-cross-process-recording.sh`) once per test binary, under
a file lock shared by concurrent test binaries, and uses what it built. A
current build costs a stamp check; the first run of a fresh workspace spends
minutes building, with the progress on stderr. The Playwright fixtures
(`src/tests/gui/lib/fixtures.ts`) provision `ct-mcr` through
`src/tests/gui/lib/sibling-provisioning.ts` before `ct record` of a `.nim`
program, under the same override, failure and stamp rules. Their lock is a
separate file (`.tools/gui-test-provisioning.lock`) from the Rust harnesses'
`flock` (`.tools/test-harness-provisioning.lock`), so a Rust test and a
Playwright worker can run `build-siblings.sh` for the same key at once.

- A sibling that is not checked out, or does not build, FAILS the test with
  the remedy. It never skips: the prerequisite is supplied, not waived.
- An override is used as given and never built: the finder's environment
  variable (`CT_NATIVE_REPLAY_PATH`, `CODETRACER_CT_MCR_CMD`, `CODETRACER_JS_RECORDER_PATH`,
  `CODETRACER_BEAM_RECORDER_BIN`, `CODETRACER_RUBY_RECORDER_PATH`,
  `CODETRACER_CT_PRINT`, `CODETRACER_RECORD_WEB_BIN`, …), or a tool on
  `PATH` that is not the sibling's own build output. For `ct-mcr` the
  variables are the two `ct` reads, in its order: `CODETRACER_CT_MCR_CMD`,
  then `CODETRACER_CT_MCR_PATH`; a tool on `PATH` counts only when neither is
  set. A variable naming the sibling's own `ct_cli` (as the dev shell exports
  `CODETRACER_CT_MCR_CMD`) is not an override: that build is refreshed like
  any other.

### rr recordings on hybrid (P-core + E-core) hosts

rr counts branches with the performance counter of the core it records on,
and on an Intel hybrid CPU the E-cores (`cpu_atom`) have a different PMU from
the P-cores (`cpu_core`). The codetracer-rr fork that the backend's dev shell
stages as `codetracer-native-backend/target/debug/rr` counts on both, but an
rr without hybrid support, such as nixpkgs' rr 5.9.0, fails with
`Got 0 branch events, expected at least 500` whenever it lands on an E-core.
`ct-native-replay` records with `$CT_RR_EXE`, else the `rr` beside it, else
the first `rr` on `PATH`, so a test run can get either kind.
So every harness that records with rr (`TestRecording::create`, the
backend-manager real-recording tests, `origin_rr_smoke`) confines the
`ct-native-replay record` child to the P-cores it may run on, through
`src/db-backend/tests/test_harness/rr_cpu_binding.rs`. A run whose CPU
affinity holds no P-core at all (`taskset -c` on E-cores only) is left alone,
and if its rr fails on the counter the error names the host's core topology
and the remedy. A new test that records with rr goes through the same helper;
`src/db-backend/tests/rr_recording_hybrid_cores_test.rs` holds the harness to
this with nixpkgs' rr.

### Tests never touch your real CodeTracer state: `CODETRACER_HOME`

`CODETRACER_HOME` relocates EVERY per-user location CodeTracer has — the trace
index, recordings, config and layouts, native TUI/GPUI state, caches, the
per-run tmp dir, Electron's profile, `ct-native-replay`'s licensing counter —
on every OS, and every child process inherits it. Layout:
`$CODETRACER_HOME/{data,config,state,cache,tmp,launcher}`. Resolvers:
`src/common/ct_home.nim` (Nim) and `libs/ct-home` (Rust); unset, nothing moves.
Full table: codetracer-specs `spec/Architecture/Per-User-State-Locations.md`.

- The harnesses set a scratch one for you: every Nim test program (force-imported
  `test_support/state_isolation.nim`), `ci/lib/run-nim-test-lane.sh` (one per
  file), `just test-rust` / `just test-frontend-js` / the Windows Rust lanes /
  `scripts/run-cross-repo-tests.sh` (`ci/lib/codetracer-home.sh`), the
  db-backend integration harness (`ct_home::isolate_for_tests`), and the
  Playwright fixtures. A bare `cargo test` or `cargo nextest` does NOT — export
  one as above.
- When a suite gives a spawned helper a scratch directory, set
  `CODETRACER_HOME` for it. Never redirect `HOME`/`USERPROFILE`/`XDG_*_HOME`
  instead: `CODETRACER_HOME` outranks them, and missing `USERPROFILE` is how a
  Windows run wrote into a real `trace_index.db` (2026-09-23).
- When YOU drive `ct`, the TUI or the GUI to verify something, export a scratch
  `CODETRACER_HOME` too. When launching for the user, do not.
- `CODETRACER_HOME` does not move a third-party tool's state. Every GUI launch
  starts the Agent Activity pane's agent, `codex-acp`, whose login and session
  list live in `CODEX_HOME` (default `~/.codex`); the Playwright fixtures give
  it a scratch one per worker. When YOU launch the GUI or `ct host` to verify
  something, export a scratch `CODEX_HOME` as well, and to exercise the pane
  put the stub agent on `PATH` (`tests/agent-activity/acp-stub-agent-harness.ts`).
- `src/common/ct_home_isolation_test.nim` fails a harness that stops setting it,
  a suite that redirects a home variable without it, and a resolver that
  ignores it.
- A relative value is resolved once, by the program the user started, against
  its own working directory, and exported as an absolute path before any
  child starts. Each process otherwise resolves it against its own directory,
  and a child started elsewhere uses another profile. A new program that
  users start directly calls `exportAbsoluteCodetracerHome()` (Nim) or
  `ct_home::export_absolute_codetracer_home()` (Rust) first thing, and is
  listed in `EntryPoints` in `src/common/ct_home_export_test.nim`.

## Running the linter

```
# inside src/db-backend
cargo clippy
```

Don't disable the lint: try to fix the code instead first!

## Running Playwright e2e tests

```
# From the repo root (needs Xvfb or a display)
just test-e2e
```

The Playwright suite is `src/tests/gui/`. Its config is `src/tests/gui/playwright.config.ts`,
and the specs live under `src/tests/gui/tests/` (the config's `testDir`). Write a new GUI test
there: `just test-e2e`, `just test-gui` and `just test-gui-prebuilt` all run
`npx playwright test` from `src/tests/gui/`, so a spec anywhere else is run by no recipe and no
CI lane. Spec arguments are relative to `src/tests/gui/`, e.g.
`just test-e2e tests/sudoku/cpp-sudoku.spec.ts`.

The tests launch the real Electron app via the `ct` binary at `$CODETRACER_E2E_CT_PATH` when
that is set (CI points it at the nix build), otherwise at `$CODETRACER_BUILD_DIR/bin/ct` (the
dev shell sets `CODETRACER_BUILD_DIR` to the platform's build output), falling back to
`src/build-debug-repro/bin/ct`; see `src/tests/gui/lib/fixtures.ts`. If you modify frontend Nim
code, run `just build-once` first to rebuild the frontend before running `just test-e2e`;
`just test-gui` runs it for you as a prerequisite.

### Sharing the machine while tests run

The heavy commands of `just test-rust` (its `cargo test`, `cargo build` and
`cargo nextest` runs) and the Playwright command behind `just test-e2e`,
`just test-gui` and `just dev-tools-test-e2e` run under a
[RunQuota](https://github.com/metacraft-labs/reprobuild) lease when `runquota`
is installed. Several checkouts or sessions on one machine then draw from one
CPU budget and run at the width they are granted, instead of each assuming every
core is theirs. Without RunQuota, or when no daemon answers, the commands run as
before. The prefixes are the `rqt`, `rq1` and `rqj` variables at the top of the
`justfile`, which go through `scripts/runquota-bridge.sh`. Set `RQ=` to run a
recipe without the bridge, or `RQ="runquota run --width 2 --"` to pin a width.
A `cargo nextest run` or `cargo test` (`rqt`) takes two leases: the compile runs
first as `--no-run` under a jobserver lease, which cargo and rustc follow
(nextest's own `-j` counts only tests, not compile jobs), then the tests run
under a fixed-width lease that sets `NEXTEST_TEST_THREADS` and
`RUST_TEST_THREADS` from the grant and caps an explicit `-j` or
`--test-threads`. The compile is given only the command's build and filter
options, so runner options such as `--no-fail-fast` and `--max-fail` reach the
tests and never the `--no-run` step, which nextest would refuse. `cargo build`
(`rqj`) takes a jobserver lease. Playwright stays at `--workers=1`; its lease
only records the slot. The sibling
builds `just test-gui` runs first (`just build-siblings`) take a jobserver lease
each, inside the sibling's `repro exec` environment. `go build` gets the granted
width as `-p` through `GOFLAGS` and nim (under nimble) as `--parallelBuild`;
node-gyp's make follows the jobserver as long as nothing gives it a `--jobs`. Inside that lease the sibling's own recipes see
`RQ=` and take no lease of their own. An `RQ` that names a prefix is not applied
to the sibling builds, which always take a jobserver lease; `RQ=` still turns
them off. Inside any lease the bridge never asks for a second `run` lease,
which would wait behind its own parent. Inside a jobserver a nested `run` or
`test` takes its width from the jobserver's tokens (one slot plus the tokens it
can take), so parallel make or cargo jobs share the grant; inside a `run` lease
it first takes a jobserver sub-lease. The width is written into Playwright's
`--workers`, nim's `--parallelBuild` and the nextest and `cargo test` thread
counts. Commands that a parent which takes no tokens starts at once (a
shell's `a & b`, `xargs -P`, a test runner's workers, a `make -jN` or
`ninja -jN` with its own width) each count one slot. Under a `run` lease each
takes a sub-lease up to the whole grant (runquota 0.1.3 does not divide a lease
among its sub-leases). Those cases are bounded one by one, not between them.
Some cases run narrower than they could: a nested call inside another nested
call gets only the tokens the outer one left, often none, and runs at 1; so does
a call whose `MAKEFLAGS` no longer names the lease's FIFO (a `make -jN` in
between serves its own slots); and taking tokens needs bash 4.3 or later
(`{var}` descriptors, and a command in the background that can still be
interrupted), so under an older bash every nested call runs at 1. A nested
`run` of a jobserver client (`make`, `gmake`, `ninja`, or a `cargo` that is not
a test run) takes no tokens, because the client takes them from the jobserver
itself, and its recipes keep the outer width in `RUNQUOTA_RUN_WIDTH`. The client
is recognised by the command's first word only, so one behind a wrapper (`env
... make`, `nix develop -c make`, `just ...`) is not recognised and the bridge
takes tokens for it. GNU make before 4.4 and ninja before 1.13 do not read a
`fifo:` jobserver and run at their own width, which can be wider than the grant.
A call that holds tokens runs its command as a child, forwards TERM, INT and HUP
to it and gives the tokens back when it exits; when the command died of the
forwarded signal, the bridge dies of it too, so a calling shell loop stops. A
SIGKILL of the bridge loses the tokens until the jobserver ends. After
adding a cargo or Playwright command to one of these recipes, give it the same
prefix: `just test-runquota-bridge` fails when a line has lost it.

## Running the cross-language ct_test provider tests

```
# From inside the dev shell (provides nim + the gtest/catch2/cmake/ninja
# toolchain and the CMAKE_PREFIX_PATH / CT_TEST_C{C,XX} the C/C++ providers need)
just test-ct-providers
```

This runs the cross-language `ct_test` provider suites (C/C++ GoogleTest/Catch2/CTest, M11
native, M12 fallback, JavaScript, Ruby) plus the framework gate tests. It first builds the
native (`ct-mcr`), JavaScript and Ruby recorder siblings in their own pinned dev shells
(`repro exec <repo> -- just build`, via `scripts/build-siblings.sh`) so the recording tests run
against real recorders; a missing or failed required sibling fails loudly rather than skipping
(per `codetracer-specs/Working-with-the-CodeTracer-Repos.md` Part 2). Useful overrides:

- `CT_PROVIDERS_SKIP_SIBLINGS=1` — reuse already-built recorders, skip the sibling build step.
- `CT_PROVIDERS_ALLOW_MISSING=1` — run the suites even if a required recorder sibling is
  missing/unbuildable (the recording tests then fail honestly instead of aborting up front).

The recorder binaries are discovered via PATH / the documented env vars
(`CODETRACER_CT_MCR_CMD`, `CODETRACER_JS_RECORDER_PATH`, `CODETRACER_RUBY_RECORDER_PATH`) by
`scripts/detect-siblings.sh`. See `ci/test/ct-providers.sh`.

## Windows local setup (non-Nix)

For Windows development (both x64 and ARM64), use the DIY bootstrap:

### Activate environment (auto-installs tools on first run)
```bash
# Git Bash / MSYS2
source env.sh

# PowerShell
. .\env.ps1
```

### Optional skip flags
Components can be skipped via environment variables (e.g. for satellite repos
that only need a subset):
- `WINDOWS_DIY_SKIP_NARGO=1` — skip Noir compiler
- `WINDOWS_DIY_SKIP_CT_REMOTE=1` — skip ct-remote desktop client
- `WINDOWS_DIY_ENSURE_TTD=0` — skip TTD/WinDbg validation

### Build commands (Windows)
```bash
# Rust components
cd src/db-backend && cargo build && cargo test && cargo clippy
cd src/tui && cargo build && cargo test   # the legacy Rust TUI crate, NOT the terminal front-end (`just build-tui`)
cd src/backend-manager && cargo build

# Full frontend (Nim + webpack), built by Reprobuild
source env.sh && bash scripts/build-once.sh
```

### Version pins
Pinned tool versions are tracked in:
```
non-nix-build/windows/toolchain-versions.env
```

For detailed Windows porting progress, see `windows-porting-initiative-status.md`.

## Nix dev shell and local flake overrides

The Repro shell hook activates the flake through `repro.nim`. Run `repro allow`
once for this checkout, then enter it with the hook installed. For an explicit
command, use `repro exec /path/to/codetracer -- <command>`.

Repro resolves declared workspace siblings as native flake input overrides.
Keep direnv denied; `.envrc` and the old override plugin are not required for
this activation path. Changes to the recipe require renewed Repro authorization.

### Blockchain recorder tools (circom, forc)

The Nix dev shell supplies the toolchains declared by the CodeTracer flake.
Build recorder siblings through `scripts/build-siblings.sh`; each recorder's
`repro.nim` activates its own pinned environment. See the helper's per-repository
logs when a required tool or sibling build fails.

### Inspecting a Nix environment directly

To diagnose an individual flake input independently of shell activation, use an
explicit Nix invocation without changing direnv trust:

```bash
nix develop '.?submodules=1' --override-input nix-blockchain-development path:../nix-blockchain-development -c bash
```

### Capturing the development environment for repeated commands

Prefer `repro exec . -- <command>` for normal work. When a diagnostic workflow
needs a reusable capture, use the guarded recipe from this checkout:

```bash
just capture-dev-env /tmp/codetracer-dev-env.sh
bash -c 'source "$1" && command -v node npm Xvfb' captured-env /tmp/codetracer-dev-env.sh
bash -c 'source "$1" && just build-once' captured-env /tmp/codetracer-dev-env.sh
```

These commands work when your outer shell is zsh: the capture is evaluated in
Bash. Keep `&&` so a failed source stops the requested command, and leave stderr
visible. A capture is checkout-specific and temporary; regenerate it after
changing the checkout, flake inputs or garbage-collecting its Nix store paths.
It records the checkout it was taken in and runs the shell hook there, so
sourcing it from any directory gives that checkout's PATH (`node_modules/.bin`
included) and build directory, and leaves you in the directory you sourced it
from. If that checkout has been moved or removed, sourcing returns 1 before
changing anything.

Raw `nix print-dev-env` output is Bash code. Do not source it directly from zsh
or remove its `LINENO=` assignment: zsh treats `LINENO` as read-only and stops
before PATH and the shell hook, while other Bash semantics can differ too.
`just capture-dev-env` prepends a refusal before any Nix assignment and only
replaces the destination after Nix succeeds. A non-Bash source returns 1 with
an instruction to use Bash. Check this workflow with `just test-captured-dev-env`
on a Linux host with Nix, Bash and zsh.

### Cadence Go helper

The `detect-siblings.sh` script auto-builds `cadence-trace-helper` from
`codetracer-flow-recorder/go-helper/` when the flow recorder sibling is
present and `go` is available. The built binary is exported via
`CADENCE_HELPER_BIN` and added to PATH.

# Keeping notes

In the `.agents/codebase-insights.txt` file, we try to maintain useful tips that may help
you in your development tasks. When you discover something important or surprising about
the codebase, add a remark in a comment near the relevant code or in the codebase-insights
file. ALWAYS remove older remarks if they are no longer true.

You can consult this file before starting your coding tasks.

# Code quality guidelines

- ALWAYS strive to achieve high code quality.
- ALWAYS write secure code.
- ALWAYS make sure the code is well tested and edge cases are covered. Design the code for testability and be extremely thorough.
- ALWAYS write defensive code and make sure all potential errors are handled.
- ALWAYS strive to write highly reusable code with routines that have high fan in and low fan out.
- ALWAYS keep the code DRY.
- Aim for low coupling and high cohesion. Encapsulate and hide implementation details.
- When creating executable, ALWAYS make sure the functionality can also be used as a library.
  To achieve this, avoid global variables, raise/return errors instead of terminating the program, and think whether the use case of the library requires more control over logging
  and metrics from the application that integrates the library.

# Code commenting guidelines

- Document public APIs and complex modules using standard code documentation conventions.
- Comment the intention behind your code extensively. Omit comments only for very obvious
  facts that almost any developer would know.
- Maintain the comments together with the code to keep them meaningful and current.
- When the code is based on specific formats, standards or well-specified behavior of
  other software, always make sure to include relevant links (URLs) that provide the
  necessary technical details.

# Writing git commit messages

- You MUST use multiline git commit messages.
- Use the conventional commits style for the first line of the commit message.
- Use the summary section of your final response as the remaining lines in the commit message.

# Stories, StoryBook and the IsoNim Editor instance

<!-- Keep this section last: the editor's agent sessions are given only the
first and last 2 KB of this file as project context. -->

Every StoryBook story is declared once, in
`src/frontend/stories/codetracer_stories.nim`. `just storybook-stories` writes
StoryBook's story files from it into the git-ignored
`storybook/stories/generated/` (the StoryBook recipes run it), and the IsoNim
Editor instance (`just isonim-editor-codetracer`, port 6106; `--smoke` checks
it) shows the same stories. Add, rename or remove a story there, never in a
`*.stories.js` file.
After changing a story, a fixture or a view a story mounts, run
`just storybook-check-render`: it renders every story and fails on a
placeholder (nothing but an empty, loading or error message counts as one),
an empty panel, a panel or a conversation message at another type size than
the app's, a character drawn as the missing-glyph box (or a font face that
failed to load), a caption-bar icon with no visible mark, a variable name cut
with no ellipsis, or a console error. `tools/visual-review/capture-storybook.mjs` shoots only stories that
check passes; check a capture directory with `just check-storybook-captures <dir>`. A story shows realistic data
unless it declares `state = "empty"` / `"loading"` / `"error"`.

When you are an agent session of the editor instance and the operator asks you
to act on review comments: the comments arrive in the editor context
(`reviewAnnotations`, with the selected story). Record each one in the design
brief that covers the story, under a heading for the operator's review
comments, then act on them, then re-check the story. The Agent Harbor stories'
brief is private: its path is in the environment variable
`CODETRACER_AGENT_HARBOR_BRIEF` (set only where the private design directory
is checked out). Write those comments there and nowhere in this repository,
and never copy that brief, or anything from beside it, into this repository.
