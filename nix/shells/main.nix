# Default (developer) dev shell.
#
# Composed as `ci-base + developer-only extras`. The CI base is
# everything a CI step actually needs to build / test codetracer's
# components — kept in ./ci-base.nix so `devShells.ci` and
# `devShells.default` consume the same source of truth. The extras
# below are tools that improve a developer's interactive session but
# add nothing for an automated CI step:
#   - codex-acp + agent-toolchain (AI assistant integration)
#   - reprobuild + runquota (Reprobuild MVP — pre-commit-style hooks
#     that aren't run in CI)
#   - LSP / editor integrations (nim-langserver, rust-analyzer, …)
#   - Multi-language compilers we don't yet exercise in any CI lane
#     (lean4, fpc, gfortran, ldc, crystal, gnat, gprbuild — keep them
#     here so `ct record` works locally for these languages; circom,
#     cargo-stylus, forc, miden, cargo-build-sbf and sui are in `devShells.full`, see
#     `contractCompilers` below). The ones that build on
#     Darwin (fpc, gfortran, ldc, crystal) are in the shared list;
#     the rest stay gated behind `!stdenv.isDarwin` with per-item
#     reasons below.
#   - AppImage build (appimagekit, create-dmg)
#   - tmux / vim / pstree / viddy / hexdump / delta — pure
#     interactive-session conveniences
#   - pre-commit hooks installer + Python-recorder venv setup
#     + workspace + sibling-repo detection (shellHook tail)
{
  pkgs,
  inputs,
  inputs',
  self',
  config,
  # circom, cargo-stylus, forc, miden, cargo-build-sbf and sui. On a machine
  # that has to build this shell, the last four are 5,560 of its 6,613 packages
  # and the first two some 580 of the rest (measured in run 52652192322), and
  # only the lanes that compile contracts use them. So they
  # are in `devShells.full` and not in `devShells.default`; .envrc enters `full`.
  # ci/test/dev-shell-contract-compilers-test.sh
  contractCompilers ? false,
}:
let
  base = import ./ci-base.nix {
    inherit
      pkgs
      inputs
      inputs'
      self'
      ;
  };
  ourPkgs = self'.packages;
  preCommit = config.pre-commit;
  pythonEnv = import ../python.nix { inherit pkgs inputs; };
  # The hooks that are Python packages are built for nixpkgs' default Python,
  # not the pin, like pre-commit itself; see the package list below.
  preCommitPythonHooks = builtins.filter (p: p ? pythonModule) preCommit.settings.enabledPackages;
  preCommitOtherHooks = builtins.filter (p: !(p ? pythonModule)) preCommit.settings.enabledPackages;
  toolchainsPkgs = inputs'."codetracer-toolchains".packages;
in
with pkgs;
mkShell {
  hardeningDisable = [ "all" ];

  packages =
    base.packages
    ++ [
      # Developer convenience CLI tools.
      delta
      universal-ctags
      pstree
      viddy
      hexdump
      tmux
      vim
      unixtools.script
      dash
      lesspipe

      # Inspect built .deb packages locally during release work.
      dpkg

      # Docs build (mdbook). Not run by any CI lane today.
      mdbook

      # AI agent client — Codex's Agent Client Protocol bridge. Used
      # by nim-acp / nim-agent-harbor integrations during local
      # development. Never invoked by any CI lane; building it pulls a
      # ~25-GB Rust workspace, so it intentionally stays out of CI.
      ourPkgs.codex-acp

      # LSP / editor integrations.
      nimlsp
      nimlangserver
      rust-analyzer

      # Ruby experimental support — only `ct record`able locally.
      libyaml
      ruby
      ruby-lsp

      # Lean 4 — theorem prover + functional lang. No CI lane traces
      # Lean programs yet.
      lean4

      # (The tree-sitter CLI moved to ci-base.nix's package list alongside the
      # parser regen it serves. Leaving it here would have kept it out of
      # `devShells.ci`, where the regen now runs.)

      # Extra native-language compiler coverage. Not exercised by any
      # current CI lane — kept so `ct record` works locally for programs
      # written in these languages. These four build cleanly on
      # aarch64-darwin (verified 2026-06-22), so they live in the shared
      # list and ship in the macOS dev shell. The remaining toolchains
      # (gnat, gprbuild) and the blockchain runtimes stay gated below.
      toolchainsPkgs.fpc # Free Pascal compiler
      toolchainsPkgs.gfortran # GNU Fortran compiler
      toolchainsPkgs.ldc # LLVM-based D compiler
      toolchainsPkgs.crystal # Crystal compiler
    ]
    ++ pkgs.lib.optionals (!stdenv.isDarwin) [
      # BPF process monitoring (used by `just developer-setup` Phase 2).
      # Linux-kernel-only (eBPF): these tools target the Linux kernel BPF
      # subsystem and have no aarch64-darwin build. Revisit only if/when
      # CodeTracer grows a macOS process-monitoring backend (e.g.
      # EndpointSecurity) — there is no eBPF on Darwin to revisit toward.
      bpftrace
      libbpf
      bpftools

      # GNAT (Ada) + gprbuild stay Linux-only.
      # fails on aarch64-darwin: `error: Unsupported system:
      # aarch64-darwin` from the gnat-wrapper derivation — nixpkgs does
      # not provide a GNAT bootstrap for aarch64-darwin (gprbuild depends
      # on gnat and fails the same way). Verified against
      # codetracer-toolchains 942c995a (2026-06-22). Revisit when nixpkgs
      # ships an aarch64-darwin GNAT or codetracer-toolchains bumps to a
      # nixpkgs that does.
      toolchainsPkgs.gnat
      toolchainsPkgs.gprbuild

      # AppImage build (local release artifacts).
      inputs'.appimage-channel.legacyPackages.appimagekit
      appimage-run
      # lddtree is built for nixpkgs' default Python; see `binariesOnly` in
      # ../python.nix.
      (pythonEnv.binariesOnly "pax-utils-bin" [ pax-utils ])
    ]
    ++ pkgs.lib.optionals contractCompilers [
      ourPkgs.circom # codetracer-circom-recorder runtime
      ourPkgs.cargo-stylus # deploys a Stylus contract to record its fixture
    ]
    ++ pkgs.lib.optionals (contractCompilers && !stdenv.isDarwin) [
      # Blockchain recorder runtimes — not packaged for Darwin.
      # fails on aarch64-darwin: `error: attribute '<pkg>' missing` —
      # nix-blockchain-development's
      # `legacyPackages.aarch64-darwin.metacraft-labs` set does not define
      # forc / miden / cargo-build-sbf / sui (only the x86_64/aarch64-linux
      # sets do). Verified against nix-blockchain-development a702258d
      # (2026-06-22). Revisit when nix-blockchain-development packages
      # these for aarch64-darwin.
      ourPkgs.forc # Sway/Fuel compiler (codetracer-fuel-recorder)
      ourPkgs.miden # Miden compiler (codetracer-miden-recorder)
      ourPkgs.cargo-build-sbf # Solana BPF compiler (codetracer-solana-recorder)
      ourPkgs.sui # Sui compiler (codetracer-move-recorder)
    ]
    ++ pkgs.lib.optionals stdenv.isDarwin [
      # macOS DMG build (local release artefacts).
      create-dmg
    ]
    # Pre-commit hooks (dev-only — CI runs `pre-commit run` explicitly
    # against the staged diff, it doesn't need the hook scripts staged
    # into .git/hooks).
    #
    # pre-commit and its Python hooks are built for nixpkgs' default Python,
    # not the pin. Listed directly, their interpreter's setup hook replaced the
    # pinned one's and PYTHONPATH held 3.13 site-packages only, which the
    # pinned interpreter then imported. So only their executables go on PATH;
    # see `binariesOnly` in ../python.nix.
    ++ [
      (pythonEnv.binariesOnly "pre-commit-bin" ([ preCommit.settings.package ] ++ preCommitPythonHooks))
    ]
    ++ preCommitOtherHooks;

  # Compose: build-critical exports from ci-base, then dev-only tail. The tail
  # runs with its stdout sent to stderr, for the reason ci-base.nix gives at
  # `hookOnStderr`: its banners, the venv rebuild notices, the workspace line
  # and everything detect-siblings.sh reports are diagnostics, and
  # `nix develop --command` callers read stdout as the command's output.
  shellHook = base.shellHook + ''
    {
    # Every path below is anchored to ROOT_PATH, which ci-base's hook (composed
    # above) sets to the top level of the CodeTracer checkout the shell was
    # entered from, and to "" when the current directory is not inside one. A
    # dev shell can be entered from any subdirectory, and a relative path then
    # resolves against THAT directory rather than the checkout. For
    # `.pre-commit-config.yaml` the failure is indirect and hard to read: a
    # nested copy makes prek run the Rust hooks with the nested directory as
    # cwd, so `--manifest-path src/db-backend/Cargo.toml` resolves to
    # `src/db-backend/src/db-backend/Cargo.toml` and surfaces as "No such file
    # or directory" on a path that reads as correct. The hooks in
    # nix/pre-commit.nix each `cd` to the toplevel to survive that.
    #
    # With ROOT_PATH empty the repository setup below (hook installation, the
    # config link, sibling detection, the Python recorder venv) is skipped:
    # entered from another repository the shell writes nothing there.
    # ci/test/dev-shell-writes-nothing-elsewhere-test.sh

    ${import ../git-hooks.nix {
      inherit preCommit;
      inherit (pkgs) lib writeShellScript flock;
      repro = inputs'.reprobuild.packages.reprobuild;
    }}

    # Manual pre-commit commands can use the per-worktree config link. Installed
    # shared hooks read the immutable configFile directly, so a fresh worktree
    # needs no shell entry or copied symlink to run its checks.
    if [ -n "$ROOT_PATH" ]; then
      ln -sf ${preCommit.settings.configFile} "$ROOT_PATH/.pre-commit-config.yaml"
    fi

    export RUST_LOG=info

    # (The tree-sitter-nim parser regen used to sit here, guarded by "local
    # checkout — CI clones with submodules: false and skips this". That
    # premise was false: `launcher-recorder-e2e.yml` checks this repo out WITH
    # submodules and builds it in `devShells.ci`, which composes ci-base's
    # shellHook and never ran this dev-only tail -- so every arm of that gate
    # died on the missing `src/parser.c`. It now lives in ci-base.nix's
    # shellHook, which BOTH shells compose, and calls the shared
    # `non-nix-build/ensure_tree_sitter_nim_parser.sh` rather than
    # `just generate`.)

    # Workspace + sibling-repo detection — used by interactive dev
    # to wire up overlays between the host checkout and adjacent
    # sibling clones. CI doesn't need this (each repo is cloned
    # separately into a known path).
    WORKSPACE_ROOT=""
    if [ -n "$ROOT_PATH" ]; then
      WORKSPACE_ROOT="$(cd "$ROOT_PATH/.." 2>/dev/null && pwd)"
    fi
    METACRAFT_SCRIPTS=""
    if [ -n "$WORKSPACE_ROOT" ] && [ -d "$WORKSPACE_ROOT/scripts" ]; then
      METACRAFT_SCRIPTS="$WORKSPACE_ROOT/scripts"
    fi
    if [ -z "$METACRAFT_SCRIPTS" ] && [ -n "$WORKSPACE_ROOT" ]; then
      METACRAFT_PARENT="$(cd "$WORKSPACE_ROOT/.." 2>/dev/null && pwd)"
      if [ -n "$METACRAFT_PARENT" ] && [ -d "$METACRAFT_PARENT/scripts" ]; then
        METACRAFT_SCRIPTS="$METACRAFT_PARENT/scripts"
      fi
    fi
    if [ -n "$METACRAFT_SCRIPTS" ]; then
      export METACRAFT_WORKSPACE_PRESENT=1
      export METACRAFT_WORKSPACE_SCRIPTS="$METACRAFT_SCRIPTS"
      export PATH="$METACRAFT_SCRIPTS:$PATH"
    fi

    if [ -n "$ROOT_PATH" ]; then
      source "$ROOT_PATH/scripts/detect-siblings.sh" "$ROOT_PATH"
    fi

    # Flake-input fallback for the codetracer-trace-format-nim source.
    #
    # detect-siblings.sh only exports CODETRACER_TRACE_FORMAT_NIM_SRC when an
    # adjacent `codetracer-trace-format-nim/src` sibling checkout exists. CI
    # lanes that enter this devShell without cloning that sibling (e.g.
    # appimage-build, which uses provision-repro-lock-siblings and does NOT
    # clone it)
    # then have no way to resolve `import codetracer_trace_writer/span_stream`
    # (config.nims:67), so the nim compile of src/ct/cli/print_trace.nim fails
    # with `cannot open file: codetracer_trace_writer/span_stream`.
    #
    # Mirror the proven-good nix-sandbox package path (nix/packages/default.nix
    # exports these SRC vars from the flake inputs) so the devShell always
    # resolves the modules even without sibling checkouts. This is additive: a
    # real adjacent sibling still wins because detect-siblings.sh /
    # config.nims's workspaceRoot lookups take precedence; only lanes without
    # the siblings reach these fallbacks.
    #
    # The set here matches nix/packages/default.nix:1300-1303 (minus RUNQUOTA_SRC,
    # already exported by ci-base.nix, and CODETRACER_RESULTS_SRC, resolved from
    # the libs/nim-stew submodule by config.nims:29). Beyond print_trace.nim's
    # `codetracer_trace_writer/span_stream`, the `-d:ctTest` build compiles
    # src/ct_test/incremental, which imports `io_mon/depfile` (needs io-mon) and
    # the stackable-hooks propagation helpers.
    if [ -z "''${CODETRACER_TRACE_FORMAT_NIM_SRC:-}" ]; then
      export CODETRACER_TRACE_FORMAT_NIM_SRC="${inputs.codetracer-trace-format-nim}/src"
    fi
    # io-mon and the three libraries it builds on go in as ONE set, or not at
    # all: IO_MON_SRC, plus STACKABLE_HOOKS_SRC, SHM_GSET_SRC and CLI_SPEC_SRC,
    # the names io-mon's config.nims reads. reprobuild resolves each of the four
    # on its own, and a name left unset resolves to the engine's own copy. With
    # IO_MON_SRC alone exported, the engine compiled io-mon from this flake's
    # pin against its own copies of the other three and refused ("refusing to
    # compile one package against a library from another revision set").
    # So: when the caller set none of the four, export all four from this
    # repository's pins; when it set any, export none and leave its choice
    # whole. CLI_SPEC_SRC is this checkout's libs/nim-cli-spec submodule, the
    # clispec config.nims compiles ct against (scripts/build-once.sh says why a
    # second clispec path breaks the compile), and the nim-cli-spec input,
    # pinned at the same revision (flake.nix), only without a checkout.
    # .envrc applies the same rule to the sibling checkouts;
    # ci/test/dev-shell-io-mon-src-set-test.sh holds both.
    if [ -z "''${IO_MON_SRC:-}''${STACKABLE_HOOKS_SRC:-}''${SHM_GSET_SRC:-}''${CLI_SPEC_SRC:-}" ]; then
      export IO_MON_SRC="${inputs.io-mon}/src"
      export STACKABLE_HOOKS_SRC="${inputs.nim-stackable-hooks}/src"
      export SHM_GSET_SRC="${inputs.nim-shm-gset}/src"
      if [ -n "$ROOT_PATH" ] && [ -d "$ROOT_PATH/libs/nim-cli-spec/src" ]; then
        export CLI_SPEC_SRC="$ROOT_PATH/libs/nim-cli-spec/src"
      else
        export CLI_SPEC_SRC="${inputs.nim-cli-spec}/src"
      fi
    fi
    if [ -z "''${NIM_STACKABLE_HOOKS_SRC:-}" ]; then
      export NIM_STACKABLE_HOOKS_SRC="${inputs.nim-stackable-hooks}/src"
    fi
    if [ -z "''${TEST_CERTIFICATES_TOOLS_SRC:-}" ]; then
      export TEST_CERTIFICATES_TOOLS_SRC="${inputs.test-certificates-tools}/src"
    fi

    RECORDER_SRC="''${CODETRACER_PYTHON_RECORDER_SRC:-}"

    # ---------------------------------------------------------------------
    # Python recorder venv (used by `ct record` for Python tracing in local
    # dev). CI lanes that need Python recording set up their own venv as a
    # separate step.
    #
    # THE INTERPRETER IS NOT RESOLVED FROM PATH. It is $CODETRACER_PYTHON_CMD,
    # exported by ci-base.nix from the single pin in nix/python.nix. This line
    # used to read `python3 -m venv`, and that bare name is where the split
    # entered: `python3Packages.flake8` put nixpkgs' default interpreter
    # (3.13) on the PATH ahead of the pinned 3.12, so the venv came out 3.13
    # while `scripts/build-siblings.sh` built the recorder's extension as
    # `codetracer_python_recorder.cpython-312-*.so`. A CPython extension is
    # ABI-locked to its minor version, so the result was
    #
    #   error: Python module `codetracer_python_recorder` is not installed
    #          for interpreter: …/.python-recorder-venv/bin/python
    #
    # from `ct record`, and a red `record-python-happy-path` E2E edge.
    # ---------------------------------------------------------------------
    RECORDER_VENV="$ROOT_PATH/.python-recorder-venv"
    PURE_RECORDER_SRC="''${CODETRACER_PYTHON_PURE_RECORDER_SRC:-}"

    # A venv is only usable if it was built from the pinned interpreter. An
    # existing venv at the wrong minor version is not "already set up" — it is
    # precisely the failure this block exists to prevent — so it is rebuilt
    # rather than reused. That is what makes the fix self-healing on a tree
    # that already carries a stale 3.13 venv.
    #
    # THE MINOR VERSION IS NOT THE PIN, AND TREATING IT AS ONE COST TWO DAYS.
    #
    # Measured 2026-10-12 on aarch64-darwin. This checkout's venv had been
    # built from
    #
    #   /nix/store/mdwccx73f2r9jdpvl8794zqq5lbbfqds-python3-3.12.13-env
    #
    # (registered 2026-09-29), while $CODETRACER_PYTHON_CMD had since moved to
    #
    #   /nix/store/jnf5kir20pw7ydyykfksiabacvi6v4aq-python3-3.12.13-env
    #
    # Both are 3.12, so the comparison below said "matches the pin" and the
    # venv was reused — for weeks. That matters because the venv is built
    # `--system-site-packages`: it carries only the PURE-Python recorder, and
    # the ABI-locked native `codetracer_python_recorder` is resolved out of
    # the site-packages of WHICHEVER INTERPRETER THE VENV WAS BUILT FROM. So
    # the store path in `pyvenv.cfg` is not an implementation detail of the
    # venv — it *selects the recorder*, and with it the CTFS container version
    # that `ct record` writes. The stale env's recorder wrote container v4;
    # the current `replay-server` reads 5 and 6 only, and refused every
    # freshly recorded fixture with
    #
    #   CTFS container version 4 is not readable: this reader reads versions 5 and 6
    #
    # which reads as an engine defect and is not one. A minor-version
    # comparison cannot see any of this: the two paths it must distinguish
    # differ in the store hash and agree in every digit of the version.
    #
    # So the pin is the INTERPRETER, compared by path, and the version check
    # is kept only because it produces the better message in the (still real)
    # 3.13-vs-3.12 case. `pyvenv.cfg`'s `home` is used as the record of what
    # the venv was built from rather than a stamp file of our own: it is
    # written by `venv` itself, so it cannot drift from the thing it
    # describes, and an existing venv already carries it — which makes this
    # check self-healing on a tree that predates it instead of needing one
    # throwaway rebuild to start working.
    _ct_venv_python_version() {
      [ -x "$RECORDER_VENV/bin/python" ] || return 1
      "$RECORDER_VENV/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null
    }
    # The directory `venv` recorded as the interpreter it was created from,
    # physically resolved so a symlinked store path compares equal to itself.
    _ct_venv_python_home() {
      [ -f "$RECORDER_VENV/pyvenv.cfg" ] || return 1
      local home
      home=$(sed -n 's/^[[:space:]]*home[[:space:]]*=[[:space:]]*//p' \
               "$RECORDER_VENV/pyvenv.cfg" | head -1)
      [ -n "$home" ] || return 1
      ( cd "$home" 2>/dev/null && pwd -P )
    }
    # Where $CODETRACER_PYTHON_CMD lives, resolved the same way.
    _ct_pinned_python_home() {
      [ -n "''${CODETRACER_PYTHON_CMD:-}" ] || return 1
      ( cd "$(dirname "$CODETRACER_PYTHON_CMD")" 2>/dev/null && pwd -P )
    }
    _ct_venv_matches_pin() {
      [ "$(_ct_venv_python_version)" = "''${CODETRACER_PYTHON_VERSION:-}" ] || return 1
      local want have
      want=$(_ct_pinned_python_home) || return 1
      have=$(_ct_venv_python_home) || return 1
      [ "$want" = "$have" ]
    }
    # Why the venv does not match, in one line, for the rebuild notice. The
    # version arm and the interpreter arm are different failures and a reader
    # who is shown the wrong one goes looking in the wrong place.
    _ct_venv_mismatch_reason() {
      local v="''${CODETRACER_PYTHON_VERSION:-}"
      if [ "$(_ct_venv_python_version)" != "$v" ]; then
        echo "it is Python $(_ct_venv_python_version), the pin is $v"
      else
        echo "it is Python $v built from $(_ct_venv_python_home), the pin is $(_ct_pinned_python_home)"
      fi
    }

    # Failure reporting. This is deliberately NOT `exit 1`.
    #
    # This shell is entered for hundreds of tasks that never touch Python —
    # every Nim build, every Rust test, every frontend run — and it is entered
    # non-interactively by `nix develop --command`, where a hook that exits
    # takes the whole command with it. Making a Python-recorder problem fatal
    # would convert "Python tracing is unavailable" into "nothing in this repo
    # builds", which is a worse failure than the one being fixed.
    #
    # What the old code did wrong was not that it continued; it is that it
    # continued *quietly and then lied*: it printed one grey WARNING line into
    # a wall of shell-hook output and then exported
    # CODETRACER_PYTHON_INTERPRETER anyway, pointing `ct` at a venv that could
    # not serve it. So instead of exiting we do three things that a warning
    # alone does not:
    #
    #   1. print an unmissable framed banner on STDERR (stdout is parsed by
    #      callers of `nix develop --command`),
    #   2. leave CODETRACER_PYTHON_INTERPRETER UNSET and the broken venv off
    #      PATH, so `ct record x.py` falls back to the pinned interpreter that
    #      does carry a matching recorder, and any remaining failure names a
    #      real interpreter instead of a poisoned one,
    #   3. record the reason in $RECORDER_VENV/.broken, which
    #      `scripts/test-python-version-alignment.sh` reads and FAILS on — so
    #      the condition is caught by a test rather than by a human noticing
    #      a line of scrollback.
    _ct_python_recorder_broken() {
      mkdir -p "$RECORDER_VENV" 2>/dev/null || true
      printf '%s\n' "$1" > "$RECORDER_VENV/.broken" 2>/dev/null || true
      {
        echo ""
        echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        echo "  !!  PYTHON RECORDER UNAVAILABLE IN THIS SHELL                   !!"
        echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        echo "  !!  $1"
        echo "  !!"
        echo "  !!  \`ct record <file>.py\` will not use the sibling checkout."
        echo "  !!  CODETRACER_PYTHON_INTERPRETER has been left UNSET rather than"
        echo "  !!  pointed at a venv that cannot serve it."
        echo "  !!"
        echo "  !!  Diagnose with:  just test-python-version-alignment"
        echo "  !!  Retry with:     rm -rf $RECORDER_VENV && exit  # then re-enter"
        echo "  !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        echo ""
      } >&2
    }

    if [ -z "$ROOT_PATH" ]; then
      : # not inside a CodeTracer checkout: no venv is created
    elif [ -n "$PURE_RECORDER_SRC" ] && [ -d "$PURE_RECORDER_SRC" ]; then
      if ! _ct_venv_matches_pin \
        || ! "$RECORDER_VENV/bin/python" -c "import codetracer_pure_python_recorder" 2>/dev/null; then
        if [ -d "$RECORDER_VENV" ] && ! _ct_venv_matches_pin; then
          echo "Rebuilding Python recorder venv: $(_ct_venv_mismatch_reason)."
          rm -rf "$RECORDER_VENV"
        fi
        echo "Setting up Python recorder venv (first time or module needs rebuild)..."
        rm -f "$RECORDER_VENV/.broken" 2>/dev/null || true
        # --system-site-packages exposes the flake-built, ABI-matched
        # `codetracer_python_recorder` from $CODETRACER_PYTHON_CMD's own
        # environment, which is the module `src/ct/trace/record.nim` requires
        # of CODETRACER_PYTHON_INTERPRETER. Without it this venv carried only
        # the pure recorder and `ct record` refused to run.
        "$CODETRACER_PYTHON_CMD" -m venv --system-site-packages "$RECORDER_VENV"
        "$RECORDER_VENV/bin/pip" install --quiet "$PURE_RECORDER_SRC" 2>&1 | tail -5
      fi
      if "$RECORDER_VENV/bin/python" -c "import codetracer_pure_python_recorder" 2>/dev/null; then
        rm -f "$RECORDER_VENV/.broken" 2>/dev/null || true
        export CODETRACER_PYTHON_INTERPRETER="$RECORDER_VENV/bin/python"
        export PATH="$RECORDER_VENV/bin:$PATH"
      else
        _ct_python_recorder_broken "codetracer_pure_python_recorder failed to install into $RECORDER_VENV"
      fi
    elif [ -n "$RECORDER_SRC" ] && [ -d "$RECORDER_SRC" ]; then
      if command -v maturin &>/dev/null; then
        if ! _ct_venv_matches_pin \
          || ! "$RECORDER_VENV/bin/python" -c "import codetracer_python_recorder" 2>/dev/null; then
          if [ -d "$RECORDER_VENV" ] && ! _ct_venv_matches_pin; then
            echo "Rebuilding Python recorder venv: $(_ct_venv_mismatch_reason)."
            rm -rf "$RECORDER_VENV"
          fi
          echo "Setting up Python recorder venv (Rust-backed, first time or module needs rebuild)..."
          rm -f "$RECORDER_VENV/.broken" 2>/dev/null || true
          "$CODETRACER_PYTHON_CMD" -m venv --system-site-packages "$RECORDER_VENV"
          "$RECORDER_VENV/bin/pip" install --quiet "$RECORDER_SRC" 2>&1 | tail -5
        fi
        if "$RECORDER_VENV/bin/python" -c "import codetracer_python_recorder" 2>/dev/null; then
          rm -f "$RECORDER_VENV/.broken" 2>/dev/null || true
          export CODETRACER_PYTHON_INTERPRETER="$RECORDER_VENV/bin/python"
          export PATH="$RECORDER_VENV/bin:$PATH"
        else
          _ct_python_recorder_broken "codetracer_python_recorder failed to install into $RECORDER_VENV"
        fi
      else
        _ct_python_recorder_broken "maturin is not on PATH, so the Rust-backed recorder cannot be built from $RECORDER_SRC (and no pure-Python recorder source was found)."
      fi
    fi

    if [ "''${METACRAFT_WORKSPACE_PRESENT:-}" = "1" ]; then
      echo "  workspace: detected (shared scripts at $METACRAFT_WORKSPACE_SCRIPTS)"
    fi
    } >&2
  '';
}
