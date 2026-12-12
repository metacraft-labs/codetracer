# Lint dev shell — the four `ci/lint/*.sh` stages, and nothing else.
#
# ## WHY THIS EXISTS
#
# The whole `lint-*` stage was dying inside `nix develop`, before a single lint
# ran, for an unknown period:
#
#     error: Failed to fetch git repository https://github.com/anza-xyz/crossbeam
#     fatal: could not read Username for 'https://github.com'
#
# `anza-xyz/crossbeam`, `MystenLabs/mysten-sim` and `mystenlabs/tidehunter` are
# transitive Cargo git dependencies of Sui and Solana, reached through
# `nix-blockchain-development` when `devShells.default`'s `nativeBuildInputs`
# are evaluated. To run **bash, shellcheck, python3, node and nimsuggest**, the
# lint jobs were fetching the Cargo git closure of two blockchains.
#
# ## WHY IT IS THE RIGHT FIX EVEN THOUGH THE CAUSE IS NOT SETTLED
#
# Five explanations were proposed for that failure and THREE are dead by
# measurement (checkout's global extraheader — written under a temporary HOME;
# nix `access-tokens` — not applied to plain https git fetches; a rev that no
# longer exists — different error).
#
# A fourth — GitHub metering anonymous git — was listed here as dead on the
# strength of "a git-shaped anonymous probe returns 200". That probe, and every
# other one in `.github/actions/dump-git-fetch-env`, sent only the GET half of
# a fetch (`info/refs`). A fetch is that GET plus a POST to `/git-upload-pack`;
# git prompts for a username on an HTTP 401 and nothing else; and the GET is
# recorded at 200 in the same trace where git is challenged. So the 401 is on
# the POST, which nothing measured until probes F/G were added to that action.
# Treat metering as OPEN, not dead.
#
# What also survives is a THRESHOLD: the failure is intermittent, and the
# repository it dies on MOVES between runs, so it is not attached to any
# repository.
#
# A shell that does not fetch dozens of third-party repositories is immune to a
# threshold if one exists, and is faster, more reproducible and not exposed to
# whatever the real cause is if one does not. THAT IS THE POINT: this fix does
# not depend on winning the argument about the cause.
#
# ## WHAT IS IN IT, AND HOW THE LIST WAS DERIVED
#
# By reading what the lint scripts INVOKE, not what they mention. A name in a
# comment is not a wire — `ci/lint/bash.sh` names `cargo`, `nim` and `node` in
# prose while invoking none of them at the top level. The set below is every
# command in command position across `ci/lint/bash.sh`, `ci/lint/nim.sh`,
# `ci/lib/lint-steps.sh` and every script those two run:
#
#     git (65)  awk (9)  node (7)  diff (6)  python3 (4)  nimsuggest (2)
#     timeout (1)  sha256sum (1)  plus shellcheck and bash themselves
#
# and NOT `nix`, `jq`, `yq` or `cargo`, which appear nowhere in command
# position in that set.
#
# THAT RULE HAS ONE BLIND SPOT AND IT HAS NOW COST A RED LANE: a rule about
# COMMANDS cannot see a LIBRARY. `python3` is in command position and PyYAML
# never is, so the shell had the interpreter and not the module, and
# `ci/verdict/recorder-clone-implies-build.py` could not run. Interpreter
# packages here therefore carry their imports explicitly (see `python3` below),
# and `ci/lint/bash.sh` names the module to `require-tools.sh` so a missing one
# is reported by name in the first step rather than discovered by a suite.
#
# ## WHAT THIS SHELL DELIBERATELY DOES NOT SERVE
#
# `ci/lint/rust.sh` needs the Rust toolchain, clippy, and a Nim compiler to
# generate the emulator's C sources; `ci/lint/nix.sh` runs `nix flake check`,
# which evaluates the flake's outputs by definition and would reach the same
# closure from inside no matter which shell launched it. Those two keep
# `devShells.default` and need their own answer. Claiming this shell serves all
# four would be the "capability that looks present" defect this campaign exists
# to remove.
#
# ## `pkgs` ONLY, AND THAT IS THE LOAD-BEARING PART
#
# This file takes `pkgs` and nothing else — no `self'`, no `inputs'`. Nix is
# lazy, so an attribute never referenced is never forced; taking the flake's
# own package set or a sibling flake's outputs here would drag exactly the
# evaluation this shell exists to avoid back in, silently, and the shell would
# still "work" while being slow and exposed again. If a future edit needs
# something from `self'`, that is a signal to put it in another shell rather
# than to widen this one.
{ pkgs }:
pkgs.mkShell {
  # `hardeningDisable` matches the other shells so a script cannot behave
  # differently here for reasons unrelated to its tools.
  hardeningDisable = [ "all" ];

  packages = with pkgs; [
    # The two the lint stages are *about*.
    bash
    shellcheck

    # Argument-forwarding contract tests execute the real just recipes.
    just

    # Interpreters the contract suites run under.
    #
    # PYTHON CARRIES PyYAML, AND THE REASON IS THE ONE BLIND SPOT IN HOW THIS
    # LIST WAS DERIVED. "Every command in command position" is a rule about
    # COMMANDS, and it cannot see an `import`. `python3` was in command
    # position, so python3 was here; `ci/verdict/recorder-clone-implies-build.py`
    # does `import yaml`, and nothing in that derivation could notice. The
    # result was not a crash but a REFUSAL:
    #
    #     FAIL: PyYAML is not available; this suite cannot run
    #
    # `contract suite: a job that clones a recorder builds it` exited 1 on
    # every run, failing `lint-bash` and skipping every build job behind it —
    # and, worse than the red, its Case 1 runs the guard against the LIVE
    # `.github/workflows/codetracer.yml`, so for as long as the module was
    # missing nothing was checking that today's workflow builds the recorders
    # it clones. The suite refusing to run rather than skipping that case is
    # why this was visible at all.
    #
    # A module dependency is now also declared to `ci/lib/require-tools.sh`
    # (`python3:yaml` in ci/lint/bash.sh), so the NEXT one fails by name in the
    # first step instead of four steps later.
    (python3.withPackages (ps: [ ps.pyyaml ]))
    nodejs

    # `ci/test/nimsuggest-check.sh`. `nim` brings `nimsuggest` with it; this is
    # plain nixpkgs Nim rather than the pinned codetracer toolchain, because
    # the check is "does nimsuggest start", not "does it agree with the
    # product's compiler" — and the toolchain input is one of the heavy ones.
    # `ci/test/chromium-theme-build-dir-test.sh` also compiles one renderer
    # suite with it, to read which file the compiler embedded.
    nim

    # Everything else the scripts call, named individually rather than pulled
    # in as a blanket `coreutils`-plus-hope. `gnugrep`/`gnused`/`gawk` are
    # explicit because the scripts are written against GNU behaviour and a
    # BSD `sed` on a macOS runner is a different program.
    coreutils # sha256sum, timeout, comm, sort, cut, wc, base64, readlink
    diffutils # diff
    gawk
    gnugrep
    gnused
    findutils
    git
    # examples/recordings (codetracer-example-recordings) stores its rr
    # traces in Git LFS: without git-lfs on PATH, a checkout of the submodule
    # and every `git status` over it fail ("git-lfs: command not found").
    git-lfs

    # `ci/test/envrc-flake-overrides-plugin-test.sh` runs the committed .envrc
    # under the real direnv and its stdlib, to prove a plugin that fails to
    # load stops .envrc instead of loading the shell without sibling overrides.
    direnv

    # `ci/test/reachability-prose-guard-test.sh` mutates its fixtures with
    # `perl -0777 -pi` -- slurp mode, deliberately, because the sentence it
    # rewrites is WRAPPED across comment lines and a line-at-a-time substitution
    # silently matched nothing. perl was never listed here, so the suite only
    # ran where the HOST happened to provide one: on a NixOS workstation
    # `command -v perl` answers /run/current-system/sw/bin/perl straight
    # through this shell, and on a runner without it every arm printed
    # `perl: command not found`, changed nothing, and failed lint-nim -- which
    # gates appimage-build and dmg-build like the other three lint jobs.
    perl

    # `ci/test/flake-lock-metadata-test.sh` compares every direct GitHub input's
    # recorded commit date against GitHub's own, and needs authenticated API
    # access to do it: `gh` if it is logged in, else `curl` with GH_TOKEN. The
    # shell carried neither, so in CI the suite had no way to ask -- and it is a
    # HARD failure there by design ("skipping would report a green tick for a
    # check that compared nothing"). It passed on workstations only because a
    # user profile supplied both. `curl` is the lighter of the two; the token
    # comes from the lint-bash job, which already mints one.
    curl

    # `ci/test/stale-artefact-guards-test.sh` issues and inspects real
    # certificates while checking that `browser-replay/setup-certs.sh` asks
    # whether one is in date and covers the right names, rather than whether the
    # file exists. The suite refuses to run without it (exit 3) rather than
    # skipping that section, so the shell has to carry it.
    openssl

    # `ci/test/hook-dispatcher-snapshot-test.sh` drives the REAL python
    # pre-commit (git-hooks.nix's installer here) and the REAL prek (the other
    # hook manager that displaces Reprobuild's dispatcher), because what it pins
    # is how those two tools move each other's files. It refuses to run without
    # them (exit 3). This shell runs no hook installer, so carrying them installs
    # nothing.
    pre-commit
    prek

    # `ci/test/lane-prerequisites-gate-test.sh` kills a TUI lane's
    # prerequisites gate mid-run, as the OOM killer or an operator would, to
    # show that a gate with no verdict stops the run; its fixture finds the
    # runner's file subshell among its ancestors with `ps -o ppid=` and
    # `ps -o args=`.
    # On Linux this is procps-ng; nixpkgs maps it to the platform's own `ps`
    # elsewhere.
    procps
  ];

  shellHook = ''
    # NAMED, so a `nix develop .#lint` that is not this shell is obvious in a
    # log. The lint scripts also assert their tools themselves — see
    # ci/lint/require-tools.sh — because a shell being present is not the same
    # as a shell being complete.
    export CT_LINT_SHELL=1
  '';
}
