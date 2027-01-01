{ inputs, ... }:
{
  perSystem =
    {
      system,
      pkgs,
      ...
    }:
    let
      inherit (pkgs) stdenv;

      # The Node.js and Electron these packages carry, and the brotli their curl
      # links: those versions are chosen there, not by the nixpkgs pin.
      shipped = import ./shipped-runtimes.nix { inherit pkgs; };

      # THE PACKAGES' SOURCE: an explicit list, never "the repository minus X".
      # With the whole checkout here, every commit -- a scenario, a test, a CI
      # script -- changed every package's derivation, so the cache never held
      # a build of the tree a CI run had (run 44081496736's nixos leg rebuilt
      # codetracer and its front-end bundles from source). Left out: ci/,
      # .github/, docs/ and src/tests/, which no package build reads (the
      # scenario packs, page objects, stages and Playwright suites, and the
      # CI scripts), and nix/, whose expressions Nix reads while evaluating,
      # not a build while it runs (an edit there that changes a package
      # changes its derivation anyway; one that does not, such as a dev
      # shell's, no longer rebuilds every package) -- except
      # docs/agent-prompt/deepreview-evidence.md, which
      # `ct agent` embeds with `staticRead` (src/ct/agent_cli.nim). A path
      # added at the top level, or directly under src/, is left out until it
      # is listed here; ci/test/package-src-completeness.nix fails a package
      # module that `staticRead`s or `slurp`s a file the list leaves out, and
      # ci/test/package-src-invariance-test.sh holds that an edit under
      # src/tests, ci/, docs/, .github/ or a dev shell's file in nix/ leaves
      # the packages' derivations as they were. db-backend narrows further (see below).
      src =
        let
          root = ../../.;
          topLevel = [
            ".agents"
            ".ah"
            ".babelrc"
            ".cargo"
            ".config"
            ".cspell.json"
            ".devcontainer"
            ".editorconfig"
            ".env.example"
            ".envrc"
            ".gitattributes"
            ".gitignore"
            ".gitlab-ci.yml"
            ".gitmodules"
            ".markdownlint-cli2.yaml"
            ".projectile"
            ".shellcheckrc"
            "0005-python-recorder-db-backend-integration.md"
            "0006-ct-host-reload-resilience.md"
            "0007-ct-host-heartbeat-and-idle-timeout.md"
            "AGENTS.md"
            "CHANGELOG.md"
            "CODE_OF_CONDUCT.md"
            "CONTRIBUTING.md"
            "COPYRIGHT"
            "LICENSE"
            "PLAN_OPEN_DIR.md"
            "README.md"
            "SECURITY.md"
            "SUPPORT.md"
            "THIRD_PARTY_NOTICES.md"
            "appimage-scripts"
            "bench-results"
            "browser-replay"
            "build_for_extension.sh"
            "config.nims"
            "config.toml"
            "ct-dap.md"
            "ct-host-heartbeat-and-idle-timeout-implementation-plan.md"
            "ct-host-heartbeat-status.md"
            "ct-host-reload-resilience-implementation-plan.md"
            "ct-host-reload-status.md"
            "env.ps1"
            "env.sh"
            "examples"
            "flake.lock"
            "flake.nix"
            "funding.json"
            "get"
            "icon.svg"
            "install-on-distributions.sh"
            "install.ps1"
            "issues"
            "justfile"
            "libs"
            "locks"
            "media"
            "node-packages"
            "non-nix-build"
            "package.json"
            "packaging"
            "project-words.txt"
            "python-api"
            "python-recorder-db-backend-implementation-plan.md"
            "python-recorder-part2-status.md"
            "refs"
            "release_checklist.md"
            "repro.lock"
            "repro.nim"
            "reprobuild"
            "resources"
            "schema"
            "scripts"
            "signatures"
            "storybook"
            "test"
            "test-programs"
            "tests"
            "tools"
            "views"
            "wdio.conf.js"
            "webpack.config.js"
            "windows-porting-initiative-status.md"
          ];
          underSrc = [
            ".cargo"
            "backend-manager"
            "bpf-monitor"
            "build-debug"
            "build-release"
            "codetracer-bench"
            "common"
            "config"
            "ct"
            "ct_incremental_adapter.nim"
            "ct_test"
            "db-backend"
            "db_connector"
            "frontend"
            "helpers.js"
            "helpers.ts"
            "lsp.nim"
            "lsp"
            "plugin-host"
            "public"
            "shell-integrations"
            "tools"
            "tracer"
            "tui"
          ];
          extra = [ "docs/agent-prompt/deepreview-evidence.md" ];
        in
        pkgs.lib.fileset.toSource {
          inherit root;
          # maybeMissing: libs/ and refs/ hold submodules, present only when the
          # flake is evaluated with `?submodules=1`, as every package build is.
          fileset = pkgs.lib.fileset.unions (
            map (p: pkgs.lib.fileset.maybeMissing (root + "/${p}")) (
              topLevel ++ map (p: "src/" + p) underSrc ++ extra
            )
          );
        };

      # Nim and other toolchains from the shared codetracer-toolchains flake.
      toolchainsPkgs = inputs."codetracer-toolchains".packages.${system};

      # Import multiple Rust versions via fenix
      rustVersions = import ../rust-versions {
        inherit pkgs;
        fenix = inputs.fenix;
      };

      # The Python interpreter, forwarded from `codetracer-python-recorder`'s
      # own `.python-version` through ../python.nix — the same file
      # `nix/shells/ci-base.nix` reads, so the package set and the dev shells
      # cannot pick different interpreters, and neither can pick one the
      # recorder does not build for.
      pythonEnv = import ../python.nix { inherit pkgs inputs; };

      # The sibling checkouts a workspace reaches through codetracer's
      # ``nim.cfg`` ``path:"../isonim/src"`` directives, named ONCE. The staging
      # commands and the ``--path:`` flags below are both derived from this
      # list, so the set that gets copied and the set that gets made importable
      # cannot drift apart -- and the flake-input attribute name is the
      # directory name, which is what makes deriving both possible.
      isonimSiblings = [
        "isonim"
        "isonim-tui"
        "isonim-gpui"
        "nim-everywhere"
        "nim-termctl"
        "nim-pty"
        "nim-acp"
        "nim-agent-harbor"
        "nim-agents"
        "nim-agents-isonim-viewmodels"
      ];

      # Stage those sources in a writable sibling layout that mirrors
      # ``../isonim`` etc.  The flake inputs come from /nix/store and are
      # read-only, but ``isonim/dsl/tailwind.nim`` does
      # ``staticRead("<isonim-root>/build/tailwind-styles.json")``; the JS-target
      # branch tries to fall back to ``"{}"`` on failure but ``staticRead``
      # raises a compile-time Error that ``try/except`` cannot catch, so we seed
      # an empty ``build/tailwind-styles.json`` next to the staged isonim
      # sources before invoking nim.  The fallback ``{}`` lookup map is enough
      # for the codetracer UI -- there are no Tailwind utility classes consumed
      # through this code path; the real CSS comes from
      # codetracer/src/public/styles.
      prepareIsonimSiblings = ''
        export ISONIM_STAGE="$NIX_BUILD_TOP/isonim-stage"
        mkdir -p "$ISONIM_STAGE"
      ''
      + pkgs.lib.concatMapStrings (name: ''
        cp -a ${inputs.${name}} "$ISONIM_STAGE/${name}"
      '') isonimSiblings
      + ''
        chmod -R u+w "$ISONIM_STAGE"
        mkdir -p "$ISONIM_STAGE/isonim/build"
        [ -f "$ISONIM_STAGE/isonim/build/tailwind-styles.json" ] || \
          echo '{}' > "$ISONIM_STAGE/isonim/build/tailwind-styles.json"
      '';

      # Shell completion for `ct` in Bash, Zsh and Fish, installed under
      # `$out/share` where Nix-managed shells find a profile's completions
      # with no setup: bash-completion and fish through `XDG_DATA_DIRS`
      # (`<dir>/bash-completion/completions/ct`,
      # `<dir>/fish/vendor_completions.d/ct.fish`), zsh through `fpath`
      # (`share/zsh/site-functions/_ct`, which NixOS's
      # `programs.zsh.enableCompletion` and Home Manager put on it). nixpkgs'
      # documented pattern: https://nixos.org/manual/nixpkgs/stable/#installshellfiles
      #
      # The scripts are printed by the `ct` just installed (`ct completion
      # <shell>`), so they always match it. They are thin: each asks
      # `ct __complete` for the candidates on every Tab and holds no knowledge
      # of the command line itself, so they never go stale when the commands
      # change. `ct completion` only prints; it reads no configuration and
      # writes nothing, so it runs in the build sandbox (HOME is
      # /homeless-shelter).
      #
      # This runs after `fixupPhase` (the package's `postPhases`), so it runs
      # the wrapper `postFixup` wrote: the unwrapped binary loads openssl and
      # the other libraries the wrapper puts on `LD_LIBRARY_PATH` at start-up
      # and cannot start without them. Each script is written to a file and
      # checked before it is installed, so a failing or empty
      # `ct completion` fails the build instead of installing an empty
      # script. `--name ct` for Bash: `--cmd ct` alone
      # names the file `ct.bash`, and the unsuffixed name is the one
      # bash-completion's on-demand loader looks for first. A cross build
      # cannot run the host's `ct` and installs no completion.
      #
      # `codetracer-host` copies this package's tree, so it carries the same
      # files. Requires `installShellFiles` in `nativeBuildInputs`.
      ctShellCompletionInstall = pkgs.lib.optionalString (stdenv.buildPlatform.canExecute stdenv.hostPlatform) ''
        for shell in bash zsh fish; do
          "$out/bin/ct" completion "$shell" > "$TMPDIR/ct-completion.$shell"
          grep -q __complete "$TMPDIR/ct-completion.$shell" || {
            echo "ct completion $shell printed no script that calls ct __complete" >&2
            exit 1
          }
        done
        installShellCompletion --cmd ct \
          --bash --name ct "$TMPDIR/ct-completion.bash" \
          --zsh "$TMPDIR/ct-completion.zsh" \
          --fish "$TMPDIR/ct-completion.fish"
      '';

      # The ``--path:`` flags that make those staged sources importable, as one
      # space-separated string a call site can drop in front of its own flags.
      #
      # This list used to be written out per derivation, four times -- and the
      # FIFTH site, the ``codetracer`` derivation that compiles ``ct`` itself,
      # did not have it at all. That is what `nix build
      # '.?submodules=1#codetracer'` died on:
      #
      #   src/ct/review_session.nim(270, 10) Error: cannot open file: nim_everywhere
      #
      # ``review_session.nim``'s ``when not defined(js)`` branch imports
      # ``nim_everywhere`` and ``nim_agents``. In a workspace those resolve
      # through ``nim.cfg``; inside the sandbox they resolve through these flags
      # and nothing else. Every derivation that compiles Nim from this tree
      # needs them, so there is one copy now.
      isonimNimPaths = pkgs.lib.concatMapStringsSep " " (
        name: ''--path:"$ISONIM_STAGE/${name}/src"''
      ) isonimSiblings;

      # What every NATIVE Nim front-end (`codetracer-tui`, `codetracer-gpui`,
      # `codetracer-zgui`) compiles against, written once: the staged isonim
      # siblings, the Yoga sources the staged ``isonim`` lacks, and the sibling
      # libraries ``config.nims`` reads from ``*_SRC`` variables. Each derivation
      # appends only what is its own (the TUI's grammar archive, a shim path).
      # A package's shared library, as a link line names it: the ELF file
      # (`linuxName`, often a versioned soname) on Linux, `<base>.dylib` on
      # macOS, where no `.so` exists. The Linux path is exactly what the call
      # sites named before, so their Linux derivations are unchanged.
      sharedLib =
        drv: base: linuxName:
        "${drv}/lib/${if stdenv.hostPlatform.isDarwin then "${base}.dylib" else linuxName}";

      nativeFrontEndPrelude = prepareIsonimSiblings + ''
        # YOGA, WHICH THE STAGED ``isonim`` DOES NOT CARRY.
        #
        # ``prepareIsonimSiblings`` copies the ``isonim`` flake input, and
        # that input is a ``github:`` TARBALL: submodule content is not in
        # it, so ``src/isonim/layout/yoga`` arrives empty and
        # ``yoga_bindings.nim``'s 40-odd ``{.compile.}`` pragmas fail on
        # the first file. See the ``isonim-yoga`` input in flake.nix for
        # why it is pinned by sha and why ``isonim`` itself was not
        # refetched with ``submodules=1``.
        #
        # Staged HERE rather than in ``prepareIsonimSiblings`` because only
        # the native front-ends compile the C++ branch; the JS-target
        # derivations that share that helper would pay for a copy they
        # never read.
        mkdir -p "$ISONIM_STAGE/isonim/src/isonim/layout/yoga"
        cp -a ${inputs.isonim-yoga}/. \
          "$ISONIM_STAGE/isonim/src/isonim/layout/yoga/"
        chmod -R u+w "$ISONIM_STAGE/isonim/src/isonim/layout/yoga"
        # Fail HERE, naming the input, rather than 40 lines into a nim
        # compile that reports a missing file and not a missing pin.
        if [ ! -f "$ISONIM_STAGE/isonim/src/isonim/layout/yoga/yoga/YGConfig.cpp" ]; then
          echo "the isonim-yoga input does not look like a Yoga checkout:" >&2
          echo "  no yoga/YGConfig.cpp under ${inputs.isonim-yoga}" >&2
          exit 1
        fi

        # The sibling libraries config.nims puts on the path from these
        # variables, as the codetracer package sets them: a native front-end's
        # import chain reaches src/ct_test (certificate_content_id_native.nim ->
        # `import runquota_process`), and without RUNQUOTA_SRC the build
        # stopped at "cannot open file: runquota_process".
        export RUNQUOTA_SRC="${inputs.runquota}"
        export CODETRACER_TRACE_FORMAT_NIM_SRC="${inputs.codetracer-trace-format-nim}/src"
        export CODETRACER_RESULTS_SRC="${inputs.nim-results}"
        export IO_MON_SRC="${inputs.io-mon}/src"
        export NIM_STACKABLE_HOOKS_SRC="${inputs.nim-stackable-hooks}/src"
        export TEST_CERTIFICATES_TOOLS_SRC="${inputs.test-certificates-tools}/src"
      '';

      # The native front-ends whose `meta.platforms` is aarch64-darwin alone.
      # They stay in the package set (they read its other packages), but the
      # flake exports them on that system only: exported elsewhere, `nix flake
      # check` evaluates them and stops ("is not available on the requested
      # hostPlatform"), and allowing unsupported systems would hide that the
      # packages do not build there.
      darwinOnlyPackages = [
        "codetracer-gpui"
        "codetracer-zgui"
      ];
      exportForSystem =
        set: if system == "aarch64-darwin" then set else builtins.removeAttrs set darwinOnlyPackages;

      allPackages = rec {
        # Nim versions for testing with different compilers
        inherit (toolchainsPkgs) nim-1_6 nim-2_0 nim-2_2;

        # Rust versions for testing with different compilers
        inherit (rustVersions)
          rust-stable
          rust-nightly
          rust-1_75
          rust-1_80
          ;

        # nim2 (Nim 2.2.x) is used for building CodeTracer itself.
        # Provides both 'nim' and 'nim2' binaries.
        # Wraps all Nim tools with NIM_CONFIG_PATH so they can find the
        # stdlib in the nix store (nim-unwrapped alone doesn't set this).
        nim-codetracer = toolchainsPkgs.nim-2_2.overrideAttrs (old: {
          nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.makeWrapper ];
          postInstall = (old.postInstall or "") + ''
            ln -sf $out/nim/bin/nim $out/bin/nim2
            for tool in nim nim2 nimsuggest nimgrep nimpretty testament nim_dbg; do
              [ -f "$out/bin/$tool" ] || [ -L "$out/bin/$tool" ] && wrapProgram $out/bin/$tool --set NIM_CONFIG_PATH $out/nim/config
            done
          '';
        });

        # Keep backward compat alias for anything that still references this
        upstream-nim-codetracer = nim-codetracer;

        # ── The metacraft-labs/nim fork (codetracer-nim, Nim 2.3.1 devel) ──
        #
        # `nim-codetracer` above is stock nixpkgs Nim (2.2.8 at the current
        # toolchains pin). This is OUR compiler: the `codetracer` branch of
        # metacraft-labs/nim, which is where the Nim-side fixes CodeTracer
        # needs actually live. What it carries that stock 2.2.x does not:
        #
        #   * `ee749d18a` "unittest: a failing check in a helper proc fails its
        #     test" — metacraft-labs/codetracer issue #643. On stock Nim,
        #     `check` inside a helper proc records a failure that the enclosing
        #     `test` block never notices, so the suite reports [OK] for a test
        #     whose assertion did not hold. Every ViewModel lane in this repo
        #     (`just test-vm-native`, `just test-vm-js`, and the recorder-gated
        #     variants) is std/unittest, and their helper procs are exactly the
        #     shape that bug swallows. This is a correctness fix, so adopting
        #     it can turn a green test red; when it does, the test was already
        #     failing and nobody was being told.
        #   * `0b5b5ec50` "fix(unittest): support JS hot-code reloading" —
        #     std/unittest under the JS HCR transform. An initialized local
        #     could make the transform absorb the following `try` and emit an
        #     orphaned `finally`, which is reachable from the renderer build.
        #   * `61765fd66` + `864c36ebc` "render the reported location
        #     canonically": the source location `check` / `require` / `expect`
        #     plant into the expanded body is rendered package-anchored
        #     (`tests/a/t.nim`) rather than absolute. Those literals are hashed
        #     into every test's `--list-json` `bodyHash`, so before it a catalog
        #     changed with the checkout directory and two hosts building the
        #     same commit agreed about nothing. `5c5e55b58` "sighashes: stop a
        #     body hash from depending on its neighbours" is the other half:
        #     adding an assertion above a test no longer moves that test's hash.
        #   * A compiler effect-inference fix that lets `std/streams` and
        #     `std/json` compile under `--mm:orc -d:useNimRtl` (stock 2.2.x
        #     rejects them), plus CodeTracer's column-aware tracer.
        #
        # PROVENANCE OF THE PIN. We deliberately do NOT re-declare the fork's
        # source inputs here. `reprobuild` already pins the fork
        # (`nim-fork-src`) and already builds it koch-boot-free together with
        # the three deps its compiler imports (trace-writer / stew / results)
        # in `reprobuild/nix/nim-fork.nix`; it exports the result as
        # `packages.nim-fork`. Re-deriving that here would mean a second copy
        # of a five-input pin set with nothing keeping the two in step — the
        # exact failure mode `scripts/test-flake-pin-alignment.sh` exists to
        # catch for `runquota`. Consuming reprobuild's package instead means
        # the Nim that builds CodeTracer and the Nim that builds `repro` are
        # the same revision by construction, and the pin moves in one place.
        #
        # It is built against REPROBUILD's nixpkgs, not this repo's: the
        # `reprobuild` input in `flake.nix` takes no `follows`, so this is the
        # same derivation `packages.nim-fork` of the organisation's reprobuild
        # pin gives every other consumer, and its zstd / pcre / openssl come
        # from reprobuild's nixpkgs.
        #
        # The revision reached through the pinned reprobuild (35c5754a, the
        # pin `flake.nix` carries as of 2026-09-21) is
        # `0b5b5ec507d2d9c731d222184c625851377a02c8`, the current tip of
        # `origin/codetracer`.
        #
        # TODO(nim-fork pin): the fork carries a further LOCAL, UNPUSHED commit
        # — `fix(js): give every symbol a unique name under --hotCodeReloading`,
        # the JS-backend symbol-collision fix, sitting one commit ahead of
        # `origin/codetracer` in the workspace's `codetracer-nim` checkout. A
        # flake pin can only name a published revision, so it cannot be
        # referenced yet. Once it is on `origin/codetracer`, advance
        # reprobuild's `nim-fork-src` to it and mirror the reprobuild pin here
        # the usual way (the org pin, then `flake.nix`). Nothing in
        # this repository depends on it today: the renderer no longer passes
        # `--hotCodeReloading:on` at all (see the
        # `ctNimJs` note in `repro.nim`), so the fix is belt-and-braces.
        # Deliberately NOT naming a SHA here: the workspace checkout gets
        # rebased and the SHA in this comment rotted once already.
        nim-fork = inputs.reprobuild.packages.${system}.nim-fork;

        # The Nim language server the desktop starts for Nim sources: the
        # metacraft-labs/langserver fork that `flake.nix`'s overlay puts in
        # `pkgs` (it carries `nim/traceStaticBlock` and `nim/traceExpandMacro`).
        # Exported so the AppImage bundles the same build the Nix package
        # names, and so `ci/test/packaged-nim-tracing.sh` can build it.
        nimlangserver = pkgs.nimlangserver;

        # `nargo` and friends, built HERE from the `noir` source input rather
        # than taken from a `packages.default` that input exports.
        #
        # WHY THIS IS PACKAGED LOCALLY.  The `noir` input used to be
        # `flake = true` and this line used to read
        # `inputs.noir.packages.${system}.default`. That was not an
        # implementation detail: 50 of the 63 refs on `metacraft-labs/noir`
        # carry a `flake.nix` and all 50 are the 2023-24 legacy lineage that
        # `codetracer-temp` is the newest of, while the modern `codetracer`
        # line — the one whose tracer emits the `.ct` CTFS container
        # `db_backend_record.nim` accepts as its only materialized-trace
        # bundle — has none. So "the input must be a flake" and "the input
        # must be a branch that produces a usable trace" were in direct
        # contradiction, and the flake requirement was winning: `ct record` on
        # Noir was pinned to a tracer writing the retired trace.json sidecar
        # triplet.
        #
        # The two ways out were to port `flake.nix`/`noir.nix`/`shell.nix`
        # forward onto `codetracer`, or to stop needing a flake. This is the
        # second. It was chosen on cost, and the cost is asymmetric:
        #
        #   * Forward-porting is not a copy. `codetracer-temp`'s `noir.nix` is
        #     a `buildRustPackage` whose `cargoLock.outputHashes` name
        #     `plonky2`, `plonky2_u32` and `runtime_tracing` — a dependency set
        #     that does not exist on `codetracer`, which uses
        #     `codetracer_trace_types` instead. Every line of it would be
        #     rewritten. It would also have to grow, inside the noir fork, the
        #     Nim-FFI provisioning that `codetracer_trace_writer_nim`'s
        #     build.rs needs (`CODETRACER_TRACE_FORMAT_NIM_DIR`, the nimble
        #     skip, the `stew`/`results` paths) — machinery THIS repository
        #     already has, for its own `db-backend` derivation further down
        #     this file. And it would add permanent Nix carry to a fork whose
        #     stated strategy (`tooling/tracer/CARRY-VS-UPSTREAM.md`) is to
        #     shrink its delta against upstream toward zero.
        #
        #   * Packaging locally costs this attribute and nothing else. It is
        #     the house pattern: sixteen inputs in `flake.nix` are already
        #     `flake = false`, and `trace-writer-ffi` below already builds a
        #     Rust package from one of them the same way.
        #
        # The trade is real and is stated rather than hidden: this repository
        # now owns noir's build recipe, so a change to noir's build (a new
        # native dependency, a new required env var) lands here as a break
        # instead of arriving pre-solved from the fork. That is the price of
        # the fork not carrying Nix, and it is a price this repository is
        # already paying sixteen times over.
        #
        # ## MEASURED, and every figure names the binary that produced it
        #
        # `nix build .#packages.aarch64-darwin.noir` on 2026-09-03 produced
        # `/nix/store/0yki0k9gzfqg0js2wprmisrfr87sriqi-Noir`, whose `bin/nargo`
        # self-reports `nargo version = 1.0.0-beta.26` (against the previous
        # pin's `beta.2`). Six binaries: `nargo`, `acvm`, `noir-inspector`,
        # `noir-profiler` — the four the flake-supplied package installed — plus
        # `noir-execute` and `noir-ssa`. Everything below was run from that
        # absolute path, NOT from a dev shell, because `detect-siblings.sh`
        # prepends `../noir/target/release` to PATH and a figure from a sibling
        # working copy is attributable to no revision this commit names.
        #
        #   * `nargo trace --out-dir` on the bundled template writes ONE file,
        #     `hello_noir.ct`. That is the whole point of the move: the
        #     previous pin's `store_trace` wrote `trace.json` +
        #     `trace_metadata.json` + `trace_paths.json`, and
        #     `db_backend_record.nim` reads none of the three. Noir recording
        #     through `ct record` was broken and is not any more.
        #
        #   * `nargo info --json` on the same template reports
        #     `main: 17 opcodes`, `directive_invert: 9`,
        #     `directive_integer_quotient: 8`. Those are exactly the numbers
        #     `src/common/noir_constraints.nim` records for the WASM module and
        #     that `test_noir_live_constraints.nim` asserts. The two engines
        #     said 15 and 17 before this move; they now both say 17. Two
        #     engines disagreeing about one circuit was a defect, and it is the
        #     one this move closes.
        #
        #   * The template compiles and its five tests pass with `§` and an em
        #     dash in a comment. `codetracer-temp` refused that
        #     ("Invalid comment character: only ASCII is currently supported",
        #     `noirc_frontend/src/lexer/errors.rs`); upstream removed the check
        #     in `93bb72f8` "feat!: allow UTF-8 in comments (#12699)", which
        #     `codetracer` contains and `codetracer-temp` does not. The
        #     ASCII-only restriction on the bundled template is retirable.
        noir = pkgs.rustPlatform.buildRustPackage {
          pname = "noir";
          # Kept as `Noir` so the store path keeps the name the previous
          # (flake-supplied) package produced; nothing should be matching on
          # it, but a rename is a change nobody asked for.
          name = "Noir";
          version = "unstable";

          src = inputs.noir;

          cargoLock = {
            lockFile = "${inputs.noir}/Cargo.lock";
            # One entry per git-sourced package in noir's `Cargo.lock`.
            # Packages that share a repository share a hash, because the hash
            # is of the fetched tree, not of the package.
            #
            # `codetracer_trace_types` and `codetracer_trace_writer_nim` are
            # git dependencies in noir's workspace (they used to be
            # `../codetracer-trace-format` PATH dependencies, which a flake
            # input cannot supply at all — that conversion is what made this
            # package possible). `clap-markdown` and `sancov` are upstream
            # noir's own git dependencies and have nothing to do with
            # CodeTracer.
            #
            # The trace-format hash is that of
            # https://github.com/metacraft-labs/codetracer-trace-format at the
            # revision noir's Cargo.lock names (c8e57b1), a public URL. It was
            # computed as `nix hash path` of `git archive <rev>`, a method
            # checked against the previous revision's recorded hash. The URL is
            # public. A sandboxed `fetchgit` from github.com can still fail with
            # "could not read Username" when GitHub turns away an anonymous
            # fetch from a stripped build environment; that happens for any
            # public repository and says nothing about this one. Where it does,
            # add the source with `nix-store --add-fixed --recursive sha256`
            # and the hash above.
            outputHashes = {
              "codetracer_ctfs-0.1.0" = "sha256-YYzJVb0JE6kMcTYrv3KtO0iq7p+UNDtpTuE57XiOa70=";
              "codetracer_trace_format_capnp-0.19.0" = "sha256-YYzJVb0JE6kMcTYrv3KtO0iq7p+UNDtpTuE57XiOa70=";
              "codetracer_trace_format_cbor_zstd-0.19.0" = "sha256-YYzJVb0JE6kMcTYrv3KtO0iq7p+UNDtpTuE57XiOa70=";
              "codetracer_trace_reader-0.19.0" = "sha256-YYzJVb0JE6kMcTYrv3KtO0iq7p+UNDtpTuE57XiOa70=";
              "codetracer_trace_types-0.19.0" = "sha256-YYzJVb0JE6kMcTYrv3KtO0iq7p+UNDtpTuE57XiOa70=";
              "codetracer_trace_writer-0.19.0" = "sha256-YYzJVb0JE6kMcTYrv3KtO0iq7p+UNDtpTuE57XiOa70=";
              "codetracer_trace_writer_nim-0.1.0" = "sha256-YYzJVb0JE6kMcTYrv3KtO0iq7p+UNDtpTuE57XiOa70=";
              "clap-markdown-0.1.3" = "sha256-2vG7x+7T7FrymDvbsR35l4pVzgixxq9paXYNeKenrkQ=";
              "sancov-0.1.0" = "sha256-D2q3Xtq64fYKIL0W1bXntyIIXsk6015c0fDHVlam/n4=";
              "sancov-sys-0.1.0" = "sha256-D2q3Xtq64fYKIL0W1bXntyIIXsk6015c0fDHVlam/n4=";
            };
          };

          nativeBuildInputs = [
            # `codetracer_trace_writer_nim`'s build.rs compiles a Nim static
            # library and links it. `nargo_cli` turns that crate on via
            # `noir_tracer/nim-writer`, so nim is a BUILD input here, not an
            # optional extra.
            nim-codetracer
            pkgs.gcc
          ];

          # RUSTC_BOOTSTRAP: noir's crates use nightly-only features under a
          # stable toolchain; upstream's own packaging sets this too.
          RUSTC_BOOTSTRAP = 1;
          # nargo stamps these into `nargo --version`. The source arrives here
          # as a Nix store path with no `.git`, so there is nothing truthful to
          # read; say so rather than let the build script guess.
          GIT_COMMIT = "false";
          GIT_DIRTY = "false";

          # `codetracer_trace_writer_nim`'s build.rs defaults to looking for
          # the `codetracer-trace-format-nim` repository as a SIBLING of the
          # trace-format checkout. Inside a cargo *git* checkout there is no
          # such sibling, and inside the Nix sandbox there is no sibling of
          # anything — so point it at the flake input explicitly. This is the
          # one consumer obligation noir's path-to-git conversion created, and
          # it is discharged here.
          CODETRACER_TRACE_FORMAT_NIM_DIR = inputs.codetracer-trace-format-nim;
          # ...and the same two knobs db-backend uses below: `nimble install`
          # needs network access the sandbox does not have, and
          # `requires "results" / "stew"` has to resolve without a nimble
          # package store: `results` from the standalone package, `stew/*`
          # from the nim-stew pin (see `nim-results` in `flake.nix`).
          CODETRACER_TRACE_FORMAT_NIM_SKIP_NIMBLE_INSTALL = "1";
          CODETRACER_TRACE_FORMAT_NIM_EXTRA_PATHS = "${inputs.nim-results}:${inputs.nim-stew}";

          # WHAT GETS BUILT is noir's workspace `default-members` — the six CLI
          # crates `nargo_cli`, `acvm_cli`, `artifact_cli`, `ssa_cli`,
          # `profiler`, `inspector` — because that is what a bare
          # `cargo build --release` at the workspace root selects, and there is
          # deliberately no `cargoBuildFlags` narrowing it. The previous
          # (flake-supplied) package installed four binaries — `nargo`, `acvm`,
          # `noir-inspector`, `noir-profiler` — and this is a superset of them,
          # so nothing that resolved before stops resolving. Everything else in
          # the workspace (`compiler/wasm`, `tooling/tracer_wasm`, the fuzzers)
          # stays unbuilt: `ci/deploy/noir-wasm.pin` builds the wasm halves from
          # a different revision for a different consumer.

          # noir's test suite drives `nargo` against `test_programs/` and wants
          # a writable cargo home and a network; it is not what this
          # derivation is for.
          doCheck = false;
        };

        wazero = inputs.wazero.packages.${system}.default;

        # `.override { inherit pkgs; }`, and NOT the bare attribute, because the
        # crates.io CDN overlay this flake installs CANNOT REACH A FOREIGN
        # FLAKE'S PACKAGE SET.
        #
        # `nix-blockchain-development` builds its own package set from a bare
        # `import nixpkgs { config.allowUnfree = true; }` with NO overlays
        # (its `flake.nix`, `perSystem._module.args.pkgs`). Our
        # `nixpkgs.follows` makes it the same nixpkgs REVISION, which is why
        # every stock derivation it produces is byte-identical to ours -- but
        # `follows` shares the input, not the overlays, so `pkgs.fetchurl`
        # inside that set is nixpkgs' unpatched one and every crate
        # `importCargoLock` fetches goes to the crates.io API host that now
        # answers 403 to `curl/*`. Measured on that set:
        #
        #   metacraft-labs.cargo-stylus closure -> 546 crates.io API URLs, 0 CDN
        #
        # That is not academic: it is what broke CI. `cargo-stylus` is a
        # metacraft-labs package, so it is NOT in cache.nixos.org; any runner
        # that cannot reach the private Attic cache must build it from source,
        # and then all 546 fetches 403. Runs 34834104633 (js edge,
        # `alloy-core-1.3.1`) and 34834129051 (ruby edge, `alloy-eip2930-0.2.1`)
        # both died exactly there, in `nix develop '.?submodules=1#ci'`.
        #
        # `ci/test/crates-io-download-url-test.sh` used to record this reach
        # limit as deliberately-not-asserted, on the ground that the
        # unreachable fetches "are all substitutable from cache.nixos.org".
        # For stock nixpkgs build tools that is true; for this repository's
        # OWN vendor's packages it is false, and the suite now asserts the
        # `cargo-stylus` vendor directory directly.
        #
        # WHY `.override` AND NOT AN OVERLAY. Three narrower mechanisms were
        # measured and all three are inert here:
        #   - `legacyPackages.${system}.extend` -- that attrset is a plain
        #     flake output, not a nixpkgs fix-point: it has neither `extend`
        #     nor `__unfix__`.
        #   - `pkgs.appendOverlays [ inputs.nix-blockchain-development.overlays.default ]`
        #     -- flake-parts' `easyOverlay` does re-evaluate `perSystem` with
        #     `pkgs = prev`, but that flake's `overlayAttrs` is
        #     `inherit (self'.legacyPackages) metacraft-labs`, and `self'` is
        #     bound to the UN-extended per-system outputs. Probed with an
        #     overlay whose `fetchurl` is `throw`: the throw is visible in the
        #     extended set and invisible in `metacraft-labs.cargo-stylus`,
        #     whose `.drv` path is unchanged.
        #   - overriding the shared nixpkgs pin -- the durable fix, and it
        #     belongs in `metacraft-labs/nix-codetracer-toolchains`, not here.
        #
        # `cargo-stylus/default.nix` in that repo takes `{ pkgs, ... }` and is
        # instantiated as `callPackage ./cargo-stylus/default.nix { inherit pkgs; }`,
        # so `makeOverridable`'s `override` re-runs it against ours.
        #
        # COST: NONE. `pkgs` and their `pkgs` are the same nixpkgs revision,
        # and neither the `allowBroken`/`allowUnfree` `config` difference nor
        # the two overlays this flake installs (crates.io URLs -- fixed-output,
        # so path-neutral; `nimlangserver` -- not in this closure) can change a
        # derivation here. The suite asserts the resulting store path is the
        # one the un-overridden attribute produces, so a future divergence is
        # a loud failure rather than a silent rebuild of everything downstream.
        #
        # `circom` below needs no such treatment and deliberately does not get
        # it: it is built through `craneLib`, whose registry base already is
        # `static.crates.io` (measured: 130 CDN URLs, and the 23 remaining
        # legacy ones are stock nixpkgs build tools, substitutable from
        # cache.nixos.org). Applying `.override` there would change its store
        # path for no gain.
        cargo-stylus =
          inputs.nix-blockchain-development.outputs.legacyPackages.${system}.metacraft-labs.cargo-stylus.override
            { inherit pkgs; };

        circom = inputs.nix-blockchain-development.outputs.legacyPackages.${system}.metacraft-labs.circom;

        forc = inputs.nix-blockchain-development.outputs.legacyPackages.${system}.metacraft-labs.forc;

        miden = inputs.nix-blockchain-development.outputs.legacyPackages.${system}.metacraft-labs.miden;

        cargo-build-sbf =
          inputs.nix-blockchain-development.outputs.legacyPackages.${system}.metacraft-labs.cargo-build-sbf;

        # TODO: Point this back at `nix-blockchain-development` when all composed
        # Metacraft flakes share nixos-modules and inherit nixpkgs through it.
        sui = inputs.nix-blockchain-development-sui.outputs.legacyPackages.${system}.metacraft-labs.sui;

        codex-acp =
          let
            # Pick a recent nightly (post-1.88) so dependencies like `home`
            # accept the compiler version and we can still opt into unstable
            # `File::lock` support.
            nightly = inputs.fenix.packages.${system}.default;
            nightlyPlatform = pkgs.makeRustPlatform {
              inherit (nightly) cargo rustc;
            };
          in
          nightlyPlatform.buildRustPackage rec {
            pname = "codex-acp";
            version = "0.7.4";

            src = pkgs.fetchFromGitHub {
              owner = "zed-industries";
              repo = "codex-acp";
              rev = "v${version}";
              hash = "sha256-QGK4CkcH3eaOsjBwCoUSIYglFQ7pw0KtIfJAR9tTpbI=";
              sha256 = "";
            };

            cargoHash = "sha256-Cojr5+ZZTpnOYA0QJ622UFlMhiEbdkkxvnVQqkFxBEI=";

            nativeBuildInputs = [
              pkgs.pkg-config
              pkgs.patchelf
            ];
            buildInputs = [ pkgs.openssl ];

            # The binary links libssl.so.3 and libcrypto.so.3 but was linked
            # without a RUNPATH that names openssl, so the loader cannot find
            # them. Record the openssl library directory explicitly. ELF only:
            # patchelf cannot rewrite the Mach-O binary on darwin.
            postFixup = pkgs.lib.optionalString stdenv.isLinux ''
              patchelf --add-rpath ${pkgs.lib.makeLibraryPath [ pkgs.openssl ]} $out/bin/codex-acp
            '';

            doCheck = false;

            # Allow unstable APIs (File::lock) even though this is a nightly
            # build; some crates also gate on minimum rustc versions.
            RUSTC_BOOTSTRAP = "1";

            meta = with pkgs.lib; {
              description = "An ACP-compatible coding agent powered by Codex";
              homepage = "https://github.com/zed-industries/codex-acp";
              changelog = "https://github.com/zed-industries/codex-acp/releases/tag/v${version}";
              license = licenses.asl20;
              maintainers = with maintainers; [ ];
              platforms = platforms.unix;
              sourceProvenance = with sourceTypes; [ fromSource ];
              mainProgram = "codex-acp";
            };
          };

        # build_appimage.sh copies these two into the AppImage.
        inherit (shipped) curl;
        shipped-nodejs = shipped.nodejs;
        shipped-electron = shipped.electron;

        inherit (pkgs)
          sqlite
          pcre
          libzip
          openssl
          libuv
          ;

        chromedriver-102 = pkgs.chromedriver.overrideAttrs (_: {
          version = "102.0.5005.27";
          src = builtins.fetchurl {
            url = "https://chromedriver.storage.googleapis.com/102.0.5005.27/chromedriver_linux64.zip";
            sha256 = "sha256:1978xwj9kf8nihgakmnzgibizq6wp74qp2d2fxgrsgggjy1clmbv";
          };

          # this was added by Peter and it's needed
          # in nix channel 23.11
          # for now we're on 22.11, so commented out
          # temporarily:
          # Older version of chromedriver are placed at the root of the zip file,
          # but newer versions are placed in a directory that includes the
          # platform suffix. This is a workaround for that. It should be removed
          # when upgrading to 115.0.5790.98 or newer version. See:
          # https://github.com/NixOS/nixpkgs/commit/f61f5a8a40f7722f38a798c08040cbd3d807e8d4
          buildPhase = ''
            if [ -f chromedriver ]; then
              mkdir -p chromedriver-linux64
              mv chromedriver chromedriver-linux64/
            fi
          '';
        });

        # shellLinksDeps = pkgs.symlinkJoin {
        #   name = "shellLinksDeps";

        #   inherit src;

        #   # unpackPhase = ''
        #   #   echo "ENTERING UNPACK PHASE"
        #   #   cp -Lr ${src}/* .
        #   # '';

        #   paths = [
        #     pkgs.which
        #     pkgs.bash
        #     pkgs.go
        #     pkgs.nodejs-18_x
        #     pkgs.zip
        #     pkgs.unzip
        #     pkgs.curl
        #     pkgs.unixtools.script
        #     pkgs.diffutils
        #     pkgs.gcc
        #     pkgs.ruby
        #     pkgs.python3
        #     pkgs.gdb.outPath
        #     pkgs.electron_19

        #     # pkgs.electron == pkgs.electron.out == pkgs.electron.outPath

        #     chromedriver-102
        #     codetracer-rust
        #     upstream-nim-codetracer
        #     rr-codetracer.outPath
        #     treeSitterLibrary

        #     # ./libs
        #   ];
        # };

        staticDeps = pkgs.symlinkJoin {
          name = "staticDeps";
          paths = [
            pkgs.which

            # pkgs.nodejs-18_x
            # `npm` comes from `shipped.nodejs` below. `pkgs.nodePackages.npm` is
            # nixpkgs' alias for the default Node.js with its main program
            # set to npm, a separate derivation that cache.nixos.org does not
            # build for aarch64-darwin, so it cost every macOS build a Node.js
            # compiled from source -- for links that this one's, joined
            # first, already shadowed.
            shipped.nodejs
            pkgs.bashInteractive
            pkgs.zip
            pkgs.unzip
            shipped.curl
            pkgs.tree

            pkgs.gcc # gcc, g++
            pkgs.rustup
            # pkgs.rustc
            # pkgs.go
            nim-codetracer

            # sourcemap-and-macros-nim-codetracer
          ];
          postBuild = ''
            echo links to staticDeps added
          '';
        };

        indexJavascript = stdenv.mkDerivation {
          name = "index.js";
          pname = "index.js";

          inherit src;

          nativeBuildInputs = [
            nim-codetracer
          ];

          # See uiJavascript comment about isonim staging — the
          # frontend ``index.nim`` and ``server_index.nim`` transitively
          # import ``isonim`` modules through middleware/hmr_runtime.
          buildPhase = prepareIsonimSiblings + ''
            ${nim-codetracer.out}/bin/nim2 \
              --warnings:off --sourcemap:on \
              ${isonimNimPaths} \
              -d:nimNoLentIterators \
              -d:chronicles_line_numbers=true -d:chronicles_timestamps=UnixTime \
              -d:ssl -d:debug --mm:refc \
              -d:ctIndex -d:chronicles_sinks=json \
              -d:nodejs --out:./index.js js src/frontend/index.nim

            ${nim-codetracer.out}/bin/nim2 \
              --warnings:off --sourcemap:on \
              ${isonimNimPaths} \
              -d:nimNoLentIterators \
              -d:chronicles_line_numbers=true -d:chronicles_timestamps=UnixTime \
              -d:ssl -d:debug --mm:refc \
              -d:ctIndex -d:server -d:chronicles_sinks=json \
              -d:nodejs --out:./server_index.js js src/frontend/index.nim

            # The main process's content-id worker thread
            # (`src/frontend/index/content_id_worker.nim`); shipped beside
            # index.js and server_index.js, where the main process looks.
            ${nim-codetracer.out}/bin/nim2 \
              --warnings:off \
              ${isonimNimPaths} \
              -d:nimNoLentIterators \
              -d:chronicles_line_numbers=true -d:chronicles_timestamps=UnixTime \
              -d:ssl -d:debug --mm:refc \
              -d:ctIndex -d:chronicles_sinks=json \
              -d:nodejs --out:./content_id_worker.js js src/frontend/index/content_id_worker.nim
          '';

          installPhase = ''
            mkdir -p $out/bin

            cp ./server_index.js $out/bin/
            cp ./index.js $out/bin/
            cp ./content_id_worker.js $out/bin/
            cp ./src/frontend/index/codetracer_ui_mcp_server.mjs $out/bin/
          '';
        };

        subwindowJavascript = stdenv.mkDerivation {
          name = "subwindow.js";
          pname = "subwindow.js";

          inherit src;

          nativeBuildInputs = [
            nim-codetracer
          ];

          # See uiJavascript comment about isonim staging.
          buildPhase = prepareIsonimSiblings + ''

            ${nim-codetracer}/bin/nim2 \
                --hints:off --warnings:off \
                ${isonimNimPaths} \
              -d:nimNoLentIterators \
                -d:chronicles_enabled=off  \
                -d:ctRenderer \
                --out:./subwindow.js js src/frontend/subwindow.nim

          '';

          installPhase = ''
            mkdir -p $out/bin

            cp ./subwindow.js $out/bin/
          '';
        };

        uiJavascript = stdenv.mkDerivation {
          name = "ui.js";

          inherit src;

          nativeBuildInputs = [
            nim-codetracer
          ];

          # ``nim.cfg`` adds ``path:"../isonim/src"`` etc. so dev-shell
          # builds pick up the sibling checkouts.  Inside the Nix
          # sandbox there is no ``../isonim`` for nim to find; stage
          # the flake inputs into a writable sibling layout (see
          # ``prepareIsonimSiblings`` above) and pass the staged paths
          # to nim with ``--path:`` so the same imports resolve here.
          buildPhase = prepareIsonimSiblings + ''
            ${nim-codetracer.out}/bin/nim2 \
              --hints:off --warnings:off \
              ${isonimNimPaths} \
              -d:nimNoLentIterators \
              -d:chronicles_enabled=off  \
              -d:ctRenderer \
              -d:ctWasmPanes \
              --out:./ui.js js src/frontend/ui_js.nim
          '';

          installPhase = ''
            mkdir -p $out/bin
            cp ./ui.js $out/bin/
          '';
        };

        # The renderer's WebAssembly panes (`ci/lib/web-core-build.sh`): the
        # ViewModel core built for wasm32 with Emscripten, and its host files,
        # in `wasm-panes/` — what a `-d:ctWasmPanes` `ui.js` loads from beside
        # itself. Release: what ships.
        wasmPanes = stdenv.mkDerivation {
          name = "codetracer-wasm-panes";

          inherit src;

          nativeBuildInputs = [
            nim-codetracer
            pkgs.emscripten
          ];

          buildPhase = prepareIsonimSiblings + ''
            # The build script and the library it sources are outside the
            # package source set (which is the product's tree, not ci/);
            # copied in rather than widening that set, whose hash every
            # other package's build keys on.
            mkdir -p ci/lib
            cp ${../../ci/lib/web-core-build.sh} ci/lib/web-core-build.sh
            cp ${../../ci/lib/nim-cache-root.sh} ci/lib/nim-cache-root.sh
            cp ${../../ci/lib/em-cache.sh} ci/lib/em-cache.sh
            export HOME="$TMPDIR"
            # Emscripten writes its system-library cache beside itself
            # unless told otherwise; the store copy is read-only.
            export EM_CACHE="$TMPDIR/emscripten-cache"
            cp -r ${pkgs.emscripten}/share/emscripten/cache "$EM_CACHE"
            chmod -R u+w "$EM_CACHE"
            export CT_NIM_CACHE_ROOT="$TMPDIR/nimcache"
            export ISONIM_SRC="$ISONIM_STAGE/isonim/src"
            export CT_WEB_CORE_RELEASE=1
            export CT_WEB_CORE_NIM_FLAGS="${
              pkgs.lib.concatMapStringsSep " " (name: "--path:$ISONIM_STAGE/${name}/src") isonimSiblings
            }"
            bash ci/lib/web-core-build.sh ./wasm-panes
          '';

          installPhase = ''
            mkdir -p $out
            cp -r ./wasm-panes $out/
          '';
        };

        # tree-sitter-nim's generated parser, unpacked from the copy in
        # ./tree-sitter-nim-parser (update.sh there renews it). Generating it
        # needs more memory than a 10 GiB runner has, and a job that cannot
        # read our cache would generate it itself.
        # `src/parser.c` (and `src/node-types.json`) are generated
        # from `grammar.js` and not in the grammar's own repository, so every
        # fresh checkout -- every CI runner's dev shell, and db-backend's and
        # backend-manager's builds -- ran `tree-sitter generate`: about 6
        # minutes at a 7.6 GB
        # peak RSS on each garm shard of run 44269676398, over a third of the
        # runner's 20 GiB cap. Its only inputs are the grammar and the CLI:
        # `grammar.js` (which `require`s nothing), `tree-sitter.json` and
        # `package.json`, and the same `pkgs.tree-sitter` the dev shells carry.
        # `grammar.js.sha256` records the grammar it was generated from; the
        # dev shell copies the parser only when the checkout's grammar has
        # that hash, and generates it as before otherwise
        # (non-nix-build/ensure_tree_sitter_nim_parser.sh).
        # ci/test/tree-sitter-nim-parser-test.sh holds that the copy equals
        # what `tree-sitter generate` writes for the pinned grammar.
        tree-sitter-nim-parser = pkgs.stdenvNoCC.mkDerivation {
          name = "tree-sitter-nim-parser";
          # The grammar is FETCHED at the submodule's gitlink, not read from
          # libs/tree-sitter-nim: a flake evaluated without ?submodules=1 --
          # every CI job's plain `nix develop` -- has no submodule contents, so
          # a submodule-sourced package either failed evaluation or (gated on
          # pathExists) dropped out of the shell, and run 44384977215's shards
          # all ran `tree-sitter generate` at 7.6 GB again. Fetched, the
          # package is the same with or without submodules, and the shells'
          # cache push carries it. ci/test/tree-sitter-nim-parser-test.sh holds
          # `rev` equal to the gitlink; if they ever differ, the shell's gate
          # sees another grammar.js hash and generates, never copies a stale
          # parser.
          src = pkgs.fetchFromGitHub {
            owner = "metacraft-labs";
            repo = "tree-sitter-nim";
            rev = "89d44d5fd3acb2d4d904b0c716654afa0898f00d";
            hash = "sha256-xbT3SoMKQJX3LL2ORxlhI1C9CVWz+S2Zh2pKbrS2y+c=";
          };
          # Only the generation's inputs, so nothing else in the grammar
          # repository reaches the derivation's build.
          postUnpack = ''
            mkdir grammar-inputs
            for f in grammar.js tree-sitter.json package.json; do
              if [ -e "$sourceRoot/$f" ]; then cp "$sourceRoot/$f" grammar-inputs/; fi
            done
            sourceRoot=grammar-inputs
          '';
          nativeBuildInputs = [
            pkgs.tree-sitter
            pkgs.nodejs_20
          ];
          dontConfigure = true;
          buildPhase = ''
            runHook preBuild
            test -f grammar.js || {
              echo "the fetched tree-sitter-nim has no grammar.js" >&2
              exit 1
            }
            # What a generated parser depends on. The repository's copy is used
            # only when all of it is the same; anything else generates.
            {
              for f in grammar.js tree-sitter.json package.json; do
                if [ -e "$f" ]; then sha256sum "$f"; fi
              done
              tree-sitter --version
            } >generated-from.txt
            if cmp -s generated-from.txt ${./tree-sitter-nim-parser/generated-from.txt}; then
              mkdir -p src
              xz -dc ${./tree-sitter-nim-parser/parser.c.xz} >src/parser.c
              xz -dc ${./tree-sitter-nim-parser/node-types.json.xz} >src/node-types.json
              echo repository >origin
            else
              echo "the repository's parser is of another grammar or tree-sitter: generating (8 GB, several minutes)"
              tree-sitter generate
              echo generated >origin
            fi
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            mkdir -p $out/src
            cp src/parser.c src/node-types.json $out/src/
            sha256sum grammar.js | cut -d' ' -f1 >$out/grammar.js.sha256
            tree-sitter --version >$out/tree-sitter.version
            cp generated-from.txt origin $out/
            runHook postInstall
          '';
        };

        db-backend =
          let
            # ONLY what the build reads, as an explicit union -- never "the
            # repository minus X". With the whole checkout as `src`, every
            # commit changed db-backend's derivation, so no cache push could
            # ever cover it and every CI run rebuilt it from source for over
            # 100 minutes (run 44081496736's nixos leg was cancelled at its
            # 150-minute limit still compiling it). Now a commit outside these
            # paths leaves the derivation, and its cached output, as it was;
            # ci/test/package-src-invariance-test.sh holds that, and
            # ci/test/db-backend-package-inputs.nix that every path dependency
            # the crate's manifests reach is here.
            #
            # The libraries are the crate's path dependencies, transitively
            # (its Cargo.toml, then theirs); libs/nim-stew is what the native
            # build environment's shell hook puts on the ct_emulator Nim path
            # (../backend-native-env.nix). codetracer-trace-format, -nim and
            # codetracer-native-recorder come from flake inputs (postUnpack).
            dbBackendLibs = [
              "ct-dap-client"
              "ct-flow-wire"
              "ct-data-breakpoints"
              "ct-home"
              "ct-lang"
              "ct-open-beneath"
              "jsbound"
              "nim-stew"
              "origin-classifier"
              "tree-sitter-aiken"
              "tree-sitter-cadence"
              "tree-sitter-cairo"
              "tree-sitter-circom"
              "tree-sitter-leo"
              "tree-sitter-masm"
              "tree-sitter-move-on-aptos"
              "tree-sitter-nim"
              "tree-sitter-sway"
              "tree-sitter-tolk"
            ];
            dbBackendSrc = pkgs.lib.fileset.toSource {
              root = ../../.;
              fileset = pkgs.lib.fileset.unions (
                # maybeMissing: the submodule libraries exist only when the
                # flake is evaluated with `?submodules=1`, as every build of
                # it is; without them the build fails, as it did before.
                [ ../../src/db-backend ]
                ++ map (lib: pkgs.lib.fileset.maybeMissing (../../libs + "/${lib}")) dbBackendLibs
              );
            };
            nativeBackendEnv = import ../backend-native-env.nix {
              inherit pkgs inputs;
              nimCompiler = nim-codetracer;
            };
          in
          pkgs.stdenv.mkDerivation {
            name = "db-backend";
            pname = "db-backend";

            src = dbBackendSrc;

            inherit (nativeBackendEnv) nativeBuildInputs;

            buildInputs = [ ];

            nativeCheckInputs = [
              # deepreview::cli's tests make a repository and read its diff.
              pkgs.gitMinimal
              pkgs.python3
              pkgs.ruby
              noir
            ];

            # ``CODETRACER_DB_BACKEND_SKIP_DIRENV=1`` makes
            # ``src/db-backend/build.rs::regenerate_c`` call ``bash``
            # directly instead of ``direnv exec``.
            #
            # ``CODETRACER_TRACE_FORMAT_NIM_SKIP_NIMBLE_INSTALL=1`` makes
            # ``codetracer_trace_writer_nim/build.rs`` skip the
            # ``nimble install`` step, which needs network access.
            #
            # ``CT_EMULATOR_EXTRA_NIM_PATHS`` and
            # ``CODETRACER_TRACE_FORMAT_NIM_EXTRA_PATHS`` inject
            # sibling-libs paths into the ``nim c`` invocations so
            # ``requires "results" / "stew"`` resolve without a nimble
            # pkg store.
            inherit (nativeBackendEnv.environment)
              CODETRACER_DB_BACKEND_SKIP_DIRENV
              CODETRACER_TRACE_FORMAT_NIM_SKIP_NIMBLE_INSTALL
              ;

            postUnpack = ''
              # tree-sitter-nim's parser, from tree-sitter-nim-parser above
              # (generated once from this same grammar) rather than a
              # `tree-sitter generate` of its own.
              if [ ! -f $sourceRoot/libs/tree-sitter-nim/src/parser.c ]; then
                cp ${tree-sitter-nim-parser}/src/parser.c ${tree-sitter-nim-parser}/src/node-types.json \
                  $sourceRoot/libs/tree-sitter-nim/src/
                chmod u+w $sourceRoot/libs/tree-sitter-nim/src/parser.c $sourceRoot/libs/tree-sitter-nim/src/node-types.json
              fi

              # Materialize codetracer-trace-format as a sibling of $sourceRoot
              # so the cargo path deps in src/db-backend/Cargo.toml resolve.
              # Outside the Nix sandbox the workspace .envrc provides a real
              # checkout; inside the sandbox only the flake input is available.
              cp -r ${inputs.codetracer-trace-format} $sourceRoot/../codetracer-trace-format
              chmod -R u+w $sourceRoot/../codetracer-trace-format

              # ``codetracer_trace_writer_nim``'s build.rs (inside the
              # trace-format workspace) reads the Nim FFI entry point
              # from ``../codetracer-trace-format-nim``; ``src/db-backend/build.rs``
              # also canonicalises ``../../../codetracer-native-recorder``
              # to locate Nim ct_emulator sources.  Seed both from the
              # flake inputs.
              cp -r ${inputs.codetracer-trace-format-nim} $sourceRoot/../codetracer-trace-format-nim
              chmod -R u+w $sourceRoot/../codetracer-trace-format-nim
              cp -r ${inputs.codetracer-native-recorder} $sourceRoot/../codetracer-native-recorder
              chmod -R u+w $sourceRoot/../codetracer-native-recorder

              # Copy Cargo.lock to root for cargoSetupHook
              cp $sourceRoot/src/db-backend/Cargo.lock $sourceRoot/Cargo.lock
            '';

            preBuild = nativeBackendEnv.shellHook + ''
              cd src/db-backend
            '';

            buildPhase = ''
              runHook preBuild
              cargo build --release --offline
              runHook postBuild
            '';

            installPhase = ''
              mkdir -p $out/bin $out/lib
              cp target/release/replay-server $out/bin/
              cp target/release/virtualization-layers $out/bin/
              cp target/release/schema-generator $out/bin/

              # ``cargo:rustc-link-arg=-Wl,-rpath,<out_dir>/...`` in
              # ``src/db-backend/build.rs`` embeds the sandbox
              # ``/build/...`` path into the binary's RPATH so it
              # could dlopen ``libmcr_emulator.so`` at runtime from the
              # cargo target dir.  Nix's fixupPhase then rejects the
              # binary because /build/ is not allowed in store paths.
              #
              # Copy the .so into ``$out/lib`` and rewrite the RPATH so
              # the runtime lookup uses an ``$ORIGIN/../lib`` reference
              # instead of the sandbox path.
            ''
            + (
              if stdenv.isDarwin then
                ''
                  # macOS: build.rs links the binaries with an
                  # ``@loader_path`` rpath and names the library
                  # ``@rpath/libmcr_emulator.dylib``, so nothing names the
                  # sandbox; the library goes to ``$out/lib`` and each binary
                  # gains ``@loader_path/../lib``. patchelf rewrites ELF only,
                  # and failed here on every darwin build of this package.
                  find target/release/build -name 'libmcr_emulator.dylib' -exec cp {} $out/lib/ \;
                  [ -f $out/lib/libmcr_emulator.dylib ] || {
                    echo "cargo built no libmcr_emulator.dylib" >&2
                    exit 1
                  }
                  for bin in replay-server virtualization-layers schema-generator; do
                    install_name_tool -add_rpath '@loader_path/../lib' "$out/bin/$bin"
                  done
                ''
              else
                ''
                  find target/release/build -name 'libmcr_emulator.so' -exec cp {} $out/lib/ \;
                  for bin in replay-server virtualization-layers schema-generator; do
                    ${pkgs.patchelf}/bin/patchelf \
                      --set-rpath '$ORIGIN/../lib' \
                      "$out/bin/$bin"
                  done
                ''
            );

            doCheck = true;
            checkPhase = ''
              # nargo needs a writable HOME for its git-dependencies cache lock
              export HOME=$(mktemp -d)
              # Run only the in-crate unit tests (``--lib --bins``), not
              # the cross-language end-to-end integration tests under
              # ``tests/*_flow_*.rs``.  Those exercise sibling-language
              # recorders (codetracer-ruby-recorder,
              # codetracer-shell-recorders, codetracer-js-recorder,
              # codetracer-beam-recorder, codetracer-flow-recorder for
              # noir) through the DAP wire protocol; they require both
              # the recorder binaries AND a matching language runtime
              # (ruby/bash/zsh/node/elixir/erlang/nargo).  The
              # codetracer-only Nix derivation has neither -- the
              # Cross-Repo Integration Tests workflow exercises the same
              # code paths with the recorders + runtimes actually
              # installed.  ``--bins`` keeps the in-binary unit tests
              # (e.g. the noir_executor handshake fixtures) in scope so
              # nothing besides cross-repo plumbing gets dropped here.
              cargo test --release --offline --lib --bins -- \
                --skip tracepoint_interpreter::tests::array_indexing \
                --skip tracepoint_interpreter::tests::log_array \
                --skip backend_dap_server
            '';

            cargoDeps = pkgs.rustPlatform.importCargoLock {
              lockFile = ../../src/db-backend/Cargo.lock;
            };
          };

        backend-manager = pkgs.rustPlatform.buildRustPackage {
          name = "backend-manager";
          pname = "backend-manager";

          # Include the crate and its local path dependencies:
          # ``../../libs/ct-home``, ``../../libs/ct-data-breakpoints``,
          # ``../../libs/ct-open-beneath`` and ``../../../codetracer-trace-format``
          # (``ci/test/backend-manager-package-inputs.nix`` checks that every
          # path dependency in the manifests is present).
          # Preserve their relative layout so Cargo can resolve them.
          # The script executor security tests also copy the real Python API
          # from ``../../python-api``. Include that fixture without pulling in
          # the rest of the checkout: no ``scripts/``, browser or network --
          # see ``checkPhase`` below.
          #
          # ``replay_server_and_daemon_socket_checks_test`` reads the real
          # db-backend crate at ``../db-backend``: its manifest, and a scan
          # of every path dependency it builds down to the grammars' C
          # sources. So db-backend and its path dependencies are included
          # too (the inputs test checks the list against its manifests), and
          # tree-sitter-nim's ``parser.c``, which the grammar does not
          # commit, is generated as the db-backend derivation does.
          src =
            let
              dbBackendLibs = [
                "ct-dap-client"
                "ct-flow-wire"
                "ct-lang"
                "jsbound"
                "origin-classifier"
                "tree-sitter-aiken"
                "tree-sitter-cadence"
                "tree-sitter-cairo"
                "tree-sitter-circom"
                "tree-sitter-leo"
                "tree-sitter-masm"
                "tree-sitter-move-on-aptos"
                "tree-sitter-nim"
                "tree-sitter-sway"
                "tree-sitter-tolk"
              ];
            in
            pkgs.runCommand "backend-manager-src"
              {
                # ``tree-sitter generate`` evaluates grammar.js with node,
                # as in the db-backend environment.
                nativeBuildInputs = [
                  pkgs.tree-sitter
                  pkgs.nodejs_20
                ];
              }
              ''
                mkdir -p $out/codetracer/src $out/codetracer/libs
                cp -r ${../../src/backend-manager} $out/codetracer/src/backend-manager
                cp -r ${../../src/db-backend} $out/codetracer/src/db-backend
                cp -r ${../../libs/ct-home} $out/codetracer/libs/ct-home
                cp -r ${../../libs/ct-data-breakpoints} $out/codetracer/libs/ct-data-breakpoints
                cp -r ${../../libs/ct-open-beneath} $out/codetracer/libs/ct-open-beneath
                ${pkgs.lib.concatMapStrings (lib: ''
                  cp -r ${../../libs + "/${lib}"} $out/codetracer/libs/${lib}
                '') dbBackendLibs}
                cp -r ${../../python-api} $out/codetracer/python-api
                cp -r ${inputs.codetracer-trace-format} $out/codetracer-trace-format
                chmod -R u+w $out/codetracer/libs/tree-sitter-nim
                if [ ! -f $out/codetracer/libs/tree-sitter-nim/src/parser.c ]; then
                  cp ${tree-sitter-nim-parser}/src/parser.c ${tree-sitter-nim-parser}/src/node-types.json \
                    $out/codetracer/libs/tree-sitter-nim/src/
                fi
              '';
          sourceRoot = "backend-manager-src/codetracer/src/backend-manager";

          # ``codetracer_trace_format_capnp`` (a dependency of the CTFS trace
          # writer ``record-web`` records with) compiles its schema with
          # ``capnp`` at build time, as it does for db-backend above.
          nativeBuildInputs = [ pkgs.capnproto ];

          # script_executor tests start a real isolated Python interpreter;
          # the MCP source-confinement test starts the real replay server.
          # script_confinement's a_mount_over_the_root_is_refused re-runs the
          # test binary under unshare(1) in a new user and mount namespace,
          # and fails rather than skips without it.
          nativeCheckInputs = [
            pkgs.python3
            db-backend
          ]
          ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.util-linux ];
          CODETRACER_REPLAY_SERVER_CMD = "${db-backend}/bin/replay-server";

          cargoLock = {
            lockFile = ../../src/backend-manager/Cargo.lock;
          };

          doCheck = true;
          checkPhase = ''
            runHook preCheck

            # The real children the tests start (replay server, Python) keep
            # their state inside this build, as the checkout test harnesses do.
            export CODETRACER_HOME="$(mktemp -d)"

            # ``buildRustPackage`` runs the crate's whole test suite here,
            # and since 2026-08-01 one of those tests cannot run in a build
            # sandbox at all:
            #
            #   browser_stream_host::tests::
            #     a_real_browser_recording_is_a_ct_with_a_complete_boundary_log
            #
            # It reads a *real* browser recording, and that recording is
            # deliberately not committed -- commit 5dc395c1 replaced the
            # committed fixtures with ``scripts/materialize-recording.sh``,
            # which records the three-tier demo from the tree under test:
            # build the WASM tier, instrument it with
            # ``codetracer-wasm-instrumenter``, bundle it, run the JS tier
            # through ``codetracer-js-recorder``, and drive headless
            # Chromium. The rationale for producing rather than committing
            # is sound and is not in question; the consequence is that the
            # test needs the repository, two sibling checkouts, a cargo
            # wasm32 target, node and a browser.
            #
            # This sandbox has none of them and cannot be given them: it is
            # network-isolated by construction and its source is the crate.
            # Until this phase was written the failure showed up as
            #
            #   could not run /scripts/materialize-recording.sh:
            #     No such file or directory (os error 2)
            #
            # -- the test's repo-root walk (``CARGO_MANIFEST_DIR/../..``)
            # landing on ``/`` -- which took out ``backend-manager.drv`` and
            # with it every job that builds the app: nix-build, dev-build,
            # appimage-build, dmg-build, test-ui-tests, test-ui-tests-rr.
            # Reproduced locally with ``nix build .#backend-manager`` and in
            # CI runs 30726348404 / 31385899773.
            #
            # The test is NOT weakened and NOT skipped: it keeps every
            # assertion, and it keeps running under ``test-non-gui``
            # (``just test`` -> ``just test-rust`` -> ``cargo nextest run
            # --release`` inside the checkout), which is a REQUIRED job in
            # ci/verdict/required-jobs.txt. What changes is only that a
            # *packaging* derivation stops pretending to be a lane that can
            # host it. This mirrors the ``db-backend`` derivation above,
            # which excludes its cross-language flow tests for the same
            # reason and points at the job that does run them.
            #
            # ``--target`` is not optional here. ``cargoBuildHook`` builds
            # with ``--target ${pkgs.stdenv.targetPlatform.rust.rustcTarget}``
            # (nixpkgs' cargo-build-hook.sh passes ``--target @rustcTarget@``),
            # which puts its artefacts under ``target/<triple>/release``. A
            # bare ``cargo test --release`` here uses ``target/release``
            # instead, shares nothing with the build that just finished, and
            # recompiles the entire crate graph a second time -- 86 crates
            # rather than 9 -- in every one of the six jobs that depend on
            # this derivation. Passing the same triple makes the check phase
            # reuse the build phase's output, which is what an unoverridden
            # ``cargoCheckHook`` would have done.
            #
            # The reason to fix it is those 77 redundant compiles: CPU, disk
            # and cache pressure across six jobs. It is NOT wall-clock -- A/B
            # on one machine measured 3m08s against 2m50s, an 18s saving,
            # because the dependency compiles parallelise and the critical
            # path is linking the test binary either way.
            cargoTargetTriple=${pkgs.stdenv.targetPlatform.rust.rustcTarget}

            # ---------------------------------------------------------------
            # Second exclusion: the WHOLE test target
            # ``tests/real_recording_integration.rs``.
            #
            # The one above drops a single test. This one drops a target,
            # because every one of its 75 non-ignored tests fails here for the
            # same structural reason, and none of them can be fixed by
            # anything this derivation is allowed to do.
            #
            # That file's tests each need a REAL recording pipeline --
            # ``replay-server``, ``ct-native-replay``, ``rr``, ``nargo`` or the
            # native Ruby recorder -- and its prerequisite gate
            # (``enforce_prereq_present``) makes a missing prerequisite a hard
            # PANIC rather than a skip. That policy is correct and is not
            # weakened here: it was adopted because the previous default
            # reported ``75 passed`` in 0.33s having touched no trace at all,
            # and, in its own words, "reporting that as a pass would be a lie
            # about coverage".
            #
            # A nix build sandbox is network-isolated and its source is the
            # CRATE, so it has no sibling checkouts, no ``rr``, no recorded
            # session and no ``CODETRACER_RR_BACKEND_PATH``. The prerequisites
            # are not merely absent, they are unprovidable. Observed in CI run
            # 32995542998 (job nix-build):
            #
            #   MISSING PREREQUISITE: CODETRACER_RR_BACKEND_PATH is not set
            #   test result: FAILED. 4 passed; 75 failed; 7 ignored
            #   error: test failed, to rerun pass `--test real_recording_integration`
            #
            # -- which took out ``backend-manager.drv`` and with it nix-build,
            # test-ui-tests, test-ui-tests-rr, dev-build, the appimage/dmg
            # builds and push-to-attic, i.e. everything downstream of the app
            # build.
            #
            # The honest accounting, which the commit message and PR repeat
            # rather than bury here: excluding this target from THIS lane
            # loses no coverage this lane ever had (it had none -- the tests
            # only ever panicked here). It does NOT give the target a working
            # home, because it has none. ``test-non-gui`` runs it
            # (``ci/test/non-gui.sh`` -> ``just test`` -> ``just test-rust`` ->
            # ``cargo nextest run --release`` in this crate), but that script
            # deliberately runs it with ``CODETRACER_RR_BACKEND_PATH=``
            # ``CODETRACER_RR_BACKEND_PRESENT=0`` so cross-repo tests stay out
            # of that lane -- which trips the very same gate. And
            # ``test-ui-tests-rr``, the one job that sets
            # ``CODETRACER_RR_BACKEND_PATH`` to a real path, runs only ``just
            # test-gui`` and never enters this crate. Giving these 48 rr tests
            # a lane that can actually satisfy them is a separate change to
            # CI, tracked separately; it is not something this derivation can
            # do, and pretending otherwise by leaving the target here only
            # converts "no coverage" into "no builds".
            #
            # One real cost, stated rather than buried: of that target's 86
            # tests, 4 need no prerequisites and DID pass here -- the gate's
            # own unit tests (prereq_gate_hard_fails_by_default,
            # prereq_gate_downgrades_only_under_the_documented_opt_out,
            # allow_missing_resolution_is_hard_failure_by_default) and the
            # source-scanning meta test
            # every_skip_site_is_routed_through_the_prerequisite_gate. Dropping
            # the target drops those 4 from this lane too. They are tests of
            # the test file's own policy rather than of the product, and
            # keeping only them would mean naming 82 tests to skip -- a list
            # that goes stale the first time anyone adds a test. Splitting them
            # into their own target would be the real fix, but they call
            # private helpers in this file and each tests/*.rs is its own
            # crate, so that is a test-file refactor and not a packaging
            # change.
            excludedTarget=real_recording_integration
            if [ ! -f "tests/$excludedTarget.rs" ]; then
              echo "ERROR: tests/$excludedTarget.rs does not exist." >&2
              echo "The target exclusion below would silently filter nothing. If the" >&2
              echo "target was renamed, rename it here; if it was deleted, delete this" >&2
              echo "exclusion and let the target selection fall back to plain" >&2
              echo "'cargo test'." >&2
              exit 1
            fi

            # The KEPT targets are DISCOVERED, never enumerated. Writing out
            # ``--test dive_in_url_fetch_test --test mcp_origin_test ...`` would
            # mean a newly added ``tests/<name>.rs`` silently never runs here,
            # which is the same class of quiet coverage loss the accounting
            # guard below exists to prevent. Globbing keeps new targets opted
            # IN by default; only the one named above is opted out.
            #
            # ``--bins`` and not ``--lib``: this crate is binary-only (no
            # ``[lib]``, no ``src/lib.rs``), its unit tests live in
            # ``src/main.rs``, and ``cargo test --lib`` would error out with
            # "no library targets found".
            cargoTestTargets="--bins"
            for testFile in tests/*.rs; do
              testTarget=$(basename "$testFile" .rs)
              if [ "$testTarget" = "$excludedTarget" ]; then
                continue
              fi
              cargoTestTargets="$cargoTestTargets --test $testTarget"
            done

            # ---------------------------------------------------------------
            # Third exclusion: ONE test of ``tests/meta_dat_real_mcr_recording.rs``,
            #
            #   a_native_recording_and_each_of_its_slices_name_the_recording
            #
            # It records a C program with a real ``ct-mcr``, and whether a real
            # recording succeeds depends on what the builder's CPU and kernel
            # let the recorder do -- when this was observed, ``ct-mcr record``
            # refused a host without CPUID faulting
            # (``arch_prctl(ARCH_SET_CPUID, 0)``) -- not on the platform
            # (``system``) this derivation declares. Nix schedules the
            # derivation on any builder of that platform, so with the test here
            # the package built or failed by machine. Observed: codetracer
            # ``agents`` 9670eb831, job 128586976683 on high-mem-server-mcl-003
            # (no CPUID faulting) failed it --
            #
            #   [ct_interpose] FATAL (cpu input): this host refused CPUID
            #     faulting (arch_prctl(ARCH_SET_CPUID, 0)); ...
            #
            # -- and took out runtime-deps and codetracer with it, while the
            # same inputs passed on gpu-server-002-mcl-003. A rerun on the same
            # runner fails the same way.
            #
            # The test is NOT weakened and NOT skipped: it still fails rather
            # than skips where ct-mcr cannot record, and it runs in
            # ``mcr-dap-flow`` (``just test-mcr-dap-flow``), the lane
            # ``ci/test/non-gui-not-provided.linux.txt`` assigns it. The 39
            # other tests of that target -- the meta_dat / trace_metadata unit
            # tests it compiles in through ``#[path]`` -- need nothing and keep
            # running here, which is why this is a test and not a target.
            #
            # Declaring the capability instead (``requiredSystemFeatures``) was
            # rejected: no builder advertises a CPUID-faulting feature today,
            # so the app package would become unbuildable everywhere, and once
            # one did, every consumer building the app would be confined to
            # those builders for the sake of one test. With the test gone, this
            # derivation no longer builds a recorder for its check phase at
            # all.

            # Two guards keep the single-test exclusions honest -- each must
            # stay exactly one test wide, and none may become a no-op.
            # ``$cargoTestTargets`` is deliberately unquoted: it is a list of
            # arguments, not one argument.
            # shellcheck disable=SC2086
            listing=$(cargo test --release --offline --target "$cargoTargetTriple" \
              $cargoTestTargets -- --list)
            listed=$(printf '%s\n' "$listing" | grep -c ': test$')

            # ---------------------------------------------------------------
            # Fourth exclusion: FOUR tests of ``tests/mcp_digest_test.rs``,
            #
            #   digest_and_failure_path_on_a_{python,c,rust,nim}_recording
            #
            # Each records a real program -- the Python one with
            # ``codetracer_python_recorder``, the C, Rust and Nim ones with
            # ``ct-native-replay`` -- and the suite's prerequisite gate fails a
            # test whose recorder is missing (``DIGEST_TESTS_ALLOW_MISSING``
            # is the local opt-out). This sandbox has neither recorder and
            # cannot be given them, so since the suite landed (cbd2f0827) every
            # build of this package, and so of ``codetracer``, failed here:
            #
            #   missing prerequisite: ct-native-replay (CT_NATIVE_REPLAY_PATH,
            #     PATH, or the codetracer-native-backend sibling)
            #   test result: FAILED. 1 passed; 4 failed; 1 ignored
            #
            # The tests are NOT weakened and NOT made to pass on a missing
            # recorder: they still fail where one is missing. Unlike the
            # exclusions above, NO LANE RUNS THESE YET; see codetracer-pm
            # issues/2026-12-03-codetracer-nix-package-fails-its-backend-manager-check-phase-on-mcp-digest-test.md.
            # The suite's other tests stay here: the allow-list test needs no
            # recorder and runs, and the Ruby one is ``#[ignore]``d in source.
            excludedTests=(
              browser_stream_host::tests::a_real_browser_recording_is_a_ct_with_a_complete_boundary_log
              a_native_recording_and_each_of_its_slices_name_the_recording
              digest_and_failure_path_on_a_python_recording
              digest_and_failure_path_on_a_c_recording
              digest_and_failure_path_on_a_rust_recording
              digest_and_failure_path_on_a_nim_recording
            )
            skipArgs=()
            for excluded in "''${excludedTests[@]}"; do
              # Here-strings, not ``printf | grep -q``: setup runs this phase
              # under pipefail, and on output this size the early grep exit
              # breaks printf's pipe (ci/test/grep-q-pipefail-gate.sh).
              if ! grep -qx "$excluded: test" <<<"$listing"; then
                echo "ERROR: $excluded is not in this crate's test list." >&2
                echo "Its exclusion would silently filter nothing. If the test was" >&2
                echo "renamed, rename it here; if it was deleted, delete its exclusion." >&2
                exit 1
              fi
              skipArgs+=(--skip "$excluded")
            done

            # shellcheck disable=SC2086
            output=$(cargo test --release --offline --target "$cargoTargetTriple" \
              $cargoTestTargets -- "''${skipArgs[@]}" 2>&1) || {
              printf '%s\n' "$output"
              exit 1
            }
            printf '%s\n' "$output"

            # The excluded TARGET must really be gone from the run. Without
            # this, a future ``cargo test`` that ignores ``--test`` selection,
            # or a stray re-addition, would put the 75 unsatisfiable tests back
            # in this lane and the accounting guard below would not notice --
            # it counts only targets that reported ``test result: ok.``, and a
            # panicking target reports FAILED.
            if grep -q "Running tests/$excludedTarget.rs" <<<"$output"; then
              echo "ERROR: tests/$excludedTarget.rs ran in this lane after all." >&2
              echo "It cannot pass in a build sandbox; see the comment above." >&2
              exit 1
            fi

            # The accounting guard below compares the run against the LISTING
            # OF THE SAME SELECTION, so it is structurally blind to a target
            # dropping out of that selection: both sides shrink together and
            # stay consistent with each other. Before target selection existed
            # this could not happen -- a bare ``cargo test`` always ran
            # everything, so the listing was the whole truth -- but selecting
            # targets is exactly what reopens it, and it is the one way this
            # exclusion could still grow quietly. So check the selection
            # against the crate's files on disk, which is the only source of
            # truth this sandbox has. (Verified by mutation M5 in
            # ci/test/backend-manager-check-phase-test.sh, which narrows the
            # discovery glob and which the accounting guard alone does NOT
            # catch.)
            targetsOnDisk=$(ls tests/*.rs | wc -l)
            keptOnDisk=$((targetsOnDisk - 1))
            keptRan=$(printf '%s\n' "$output" | grep -c 'Running tests/')
            if [ "$keptRan" -ne "$keptOnDisk" ]; then
              echo "ERROR: ran $keptRan integration-test targets, expected $keptOnDisk" >&2
              echo "(= all $targetsOnDisk tests/*.rs, minus $excludedTarget)." >&2
              echo "A test target dropped out of the selection. Coverage in this" >&2
              echo "lane must not shrink quietly." >&2
              exit 1
            fi
            if ! grep -q 'Running unittests' <<<"$output"; then
              echo "ERROR: the crate's own unit tests did not run." >&2
              echo "'--bins' dropped out of the target selection. Coverage in this" >&2
              echo "lane must not shrink quietly." >&2
              exit 1
            fi

            # ``--list`` counts ``#[ignore]``d tests too, so account for them
            # explicitly rather than letting them look like lost coverage.
            accounted=$(printf '%s\n' "$output" |
              sed -n 's/^test result: ok\. \([0-9]*\) passed; [0-9]* failed; \([0-9]*\) ignored.*/\1 \2/p' |
              awk '{ total += $1 + $2 } END { print total + 0 }')
            expected=$((listed - ''${#excludedTests[@]}))
            if [ "$accounted" -ne "$expected" ]; then
              echo "ERROR: accounted for $accounted tests, expected $expected" >&2
              echo "(= $listed listed, minus the ''${#excludedTests[@]} excluded by name above)." >&2
              echo "The exclusion has grown, or tests stopped reporting. Coverage in" >&2
              echo "this lane must not shrink quietly." >&2
              exit 1
            fi

            runHook postCheck
          '';
        };

        ctRemote = stdenv.mkDerivation rec {
          pname = "ct-remote";
          version = "83d7053";

          src = pkgs.fetchurl {
            url = "https://downloads.codetracer.com/DesktopClient.App/DesktopClient.App-linux-x64-${version}.tar.gz";
            sha256 = "sha256-qRja6e+uaM+vfYPXnHIa2L7xTeQvuTqoBIHGP7bexnY=";
          };

          dontUnpack = true;
          nativeBuildInputs = [
            pkgs.gnutar
            pkgs.patchelf
          ];

          installPhase = ''
            mkdir -p $out/bin
            tar -xzf $src
            mv DesktopClient.App $out/bin/ct-remote
            chmod +x $out/bin/ct-remote
            patchelf \
              --set-interpreter ${pkgs.glibc}/lib/ld-linux-x86-64.so.2 \
              --set-rpath ${pkgs.lib.makeLibraryPath [ pkgs.glibc ]} \
              $out/bin/ct-remote
          '';

          meta = {
            description = "Prebuilt ct-remote client binary distributed with Codetracer";
            platforms = [ "x86_64-linux" ];
            mainProgram = "ct-remote";
          };
        };

        # because of `/nix/store/-dispatcher/bin/dispatcher`
        # `/nix/store/<hash2>-task_process/bin/task_process`
        # ..
        # we do symlinkJoin to get
        # `/nix/store/<hash3>-runtime-deps/bin/:
        #  dispatcher
        #  task_process
        #  ..
        # ```

        # Pure-Ruby recorder package. Uses flake input source when available,
        # falls back to submodule path for backward compatibility.
        ruby-recorder-pure =
          let
            rubyRecorderSrc = inputs.codetracer-ruby-recorder;
          in
          stdenv.mkDerivation rec {
            name = "ruby-recorder-pure";
            pname = name;

            src = rubyRecorderSrc;

            dontInstall = true;

            buildPhase = ''

              # Preserve the gems/ path component so that the recorder's
              # self-ignore filter ('gems/') works correctly.  Without this,
              # TracePoint callbacks fire for kernel_patches.rb inside the
              # recorder itself, causing a ~100x slowdown.
              #
              # The entry script uses File.expand_path('../lib', __dir__) to
              # find its lib directory, so bin/ and lib/ must stay as siblings.
              mkdir -p $out/gems/bin $out/gems/lib

              cp -Lr \
              ./gems/codetracer-pure-ruby-recorder/bin/codetracer-pure-ruby-recorder \
              $out/gems/bin/

              cp -Lr \
              ./gems/codetracer-pure-ruby-recorder/lib/* \
              $out/gems/lib/

              # Create top-level bin/ symlink so runtimeDeps symlinkJoin picks it up
              mkdir -p $out/bin
              ln -s $out/gems/bin/codetracer-pure-ruby-recorder $out/bin/codetracer-pure-ruby-recorder

            '';
          };

        # Built from the codetracer-ruby-recorder flake input, using our pkgs.ruby
        # to ensure ABI compatibility (the native .so must match the Ruby that loads it).
        ruby-recorder-native = inputs.codetracer-ruby-recorder.lib.mkRubyRecorderPackage pkgs pkgs.ruby;

        # C FFI static library + header for codetracer_trace_writer.
        # Allows Go (cgo) and other C-compatible languages to produce traces
        # using the Rust trace format crates.
        #
        # The trace-format source lives in a git submodule whose content isn't
        # available during `nix flake check`.  We fetch it via a dedicated flake
        # input (codetracer-trace-format) so nix can resolve src and Cargo.lock
        # at evaluation time.
        trace-writer-ffi = pkgs.rustPlatform.buildRustPackage {
          name = "trace-writer-ffi";
          pname = "trace-writer-ffi";

          src = inputs.codetracer-trace-format;

          nativeBuildInputs = [
            pkgs.capnproto
          ];

          buildPhase = ''
            cargo build --release -p codetracer_trace_writer_ffi --offline
          '';

          doCheck = false;

          installPhase = ''
            mkdir -p $out/lib $out/include
            cp target/release/libcodetracer_trace_writer_ffi.a $out/lib/
            cp target/release/libcodetracer_trace_writer_ffi.so $out/lib/ || true
            cp target/release/libcodetracer_trace_writer_ffi.dylib $out/lib/ || true
            if [ -f codetracer_trace_writer_ffi/codetracer_trace_writer.h ]; then
              cp codetracer_trace_writer_ffi/codetracer_trace_writer.h $out/include/
            fi
          '';

          cargoLock = {
            lockFile = "${inputs.codetracer-trace-format}/Cargo.lock";
          };
        };

        resources-derivation = stdenv.mkDerivation rec {
          name = "resources-derivation";
          pname = name;

          inherit src;

          buildPhase = ''

            mkdir -p $out/resources

            echo "RESOURCES derivation"
            ls -la
            cp -Lr ./resources/* $out/resources

          '';

        };

        # ------------------------------------------------------------------
        # WD2: THE HOSTING CLOSURE, and why it is a PAIR rather than a subset.
        #
        # `ct host` needs two directories and they are not the same one.
        # Measured against the built package rather than read off this
        # expression, because the expression does not show it:
        #
        #   * `ct` is compiled with `-d:ctEntrypoint`, so `paths.nim` gives it
        #     `codetracerExeDir = getAppDir().parentDir` — the CODETRACER
        #     PACKAGE. `hostCommand` spawns `codetracerExeDir / "server_index.js"`,
        #     and that file exists at the package root.
        #   * the index process it spawns is `js` WITHOUT `ctEntrypoint`, so the
        #     same name resolves from `CODETRACER_PREFIX` — the symlinkJoin
        #     below. There `server_index.js` is under `src/`, and `public/`,
        #     `views/`, `ui.js` and `node_modules` are what it serves.
        #
        # An image carrying only the prefix has every asset and no entry point
        # to launch; one carrying only the package launches and serves nothing.
        # Two directories behind one name, decided by a compile-time define.
        #
        # WHAT THIS DROPS relative to `runtimeDeps`, and why each is safe:
        # `shipped.electron` (the host serves a browser, it does not open a
        # window), `pkgs.ruby` / `ruby-recorder-native` / `noir` / `wazero` /
        # `pkgs.universal-ctags` / `cargo-stylus` (recorders and language
        # tooling — hosting REPLAYS a trace someone else recorded), and
        # `ctRemote`. What it keeps is the replay path (`db-backend`,
        # `backend-manager`), the served bundle (`indexJavascript`,
        # `uiJavascript`, `codetracer-electron`, `node-modules-derivation`,
        # `resources-derivation`) and `staticDeps` for `node` itself, which
        # `nodeExe()` resolves through `findTool` and which no other path
        # supplies.
        hostingDeps = pkgs.symlinkJoin {
          name = "hosting-deps";

          paths = [
            resources-derivation
            db-backend
            backend-manager
            node-modules-derivation
            indexJavascript
            uiJavascript

            # `codetracer-electron` is DELIBERATELY ABSENT from this list and
            # its files are copied below instead. Linking the derivation makes
            # this join reference it, and it references `stdenv-linux`,
            # `gcc-wrapper` and `gcc` — **1 GiB of C toolchain**, measured in
            # the built image, in an artifact the substrate holds once per
            # project. Its `installPhase` does `cp -Lr src/* $out/src/` over the
            # whole source tree, which is where the reference comes from.
            #
            # Hosting needs four things out of it and none of them is a build
            # input, so copying is both smaller and more honest about what is
            # actually served.

            # `node` AND NOTHING ELSE FROM THE TOOLCHAIN. `nodeExe()` is
            # `findTool("node")`, so the interpreter has to be on `PATH` and
            # nothing else supplies it — but `staticDeps.paths` was the wrong
            # way to get it. Measured: pulling that set in left `bin/` at
            # **380 MB** (gcc, rustup, nim, npm, webpack) and the whole closure
            # at 751 MB against `runtimeDeps`' 853 MB — a 12% saving on a
            # derivation whose entire purpose is to be the small one.
            #
            # `which` because `findTool` resolves through it.
            shipped.nodejs
            pkgs.which
          ];

          # The same shape `runtimeDeps` builds, minus the Electron entry
          # points. `index.js` and `subwindow.js` are the desktop window's;
          # `server_index.js` is the one `ct host` spawns.
          postBuild = ''
            mkdir -p $out/src

            cp -L ${indexJavascript}/bin/server_index.js $out/src/
            cp -L ${indexJavascript}/bin/content_id_worker.js $out/src/
            cp -L ${indexJavascript}/bin/codetracer_ui_mcp_server.mjs $out/src/
            ln -sf ${node-modules-derivation.out}/bin/node_modules $out/node_modules
            cp -L ${uiJavascript}/bin/ui.js $out/
            # The renderer's WebAssembly panes, which ui.js loads from beside itself.
            cp -Lr ${wasmPanes}/wasm-panes $out/

            # COPIED, so this join does not reference `codetracer-electron`.
            # See the note beside `paths`.
            cp -L ${codetracer-electron}/src/helpers.js $out/src/helpers.js
            cp -L ${codetracer-electron}/src/helpers.js $out/helpers.js
            mkdir -p $out/frontend/styles $out/public $out/views
            cp -Lr ${codetracer-electron}/styles/. $out/frontend/styles/
            cp -Lr ${codetracer-electron}/public/. $out/public/
            cp -Lr ${codetracer-electron}/views/. $out/views/ 2>/dev/null || true
            chmod -R u+w $out/public $out/views $out/frontend
          '';
        };

        runtimeDeps = pkgs.symlinkJoin {
          name = "runtime-deps";

          paths = [
            cargo-stylus
            resources-derivation
            db-backend
            backend-manager
            # The WASM plugin host: the prefix's `bin/ct-plugin-host`, which
            # the desktop's main process and `ct host` resolve (§11.9).
            ct-plugin-host
          ]
          ++ pkgs.lib.optionals (pkgs.lib.meta.availableOn stdenv.hostPlatform ctRemote) [
            # Published only as a prebuilt x86_64-linux binary (its
            # `meta.platforms`), so other platforms go without it rather than
            # failing to evaluate.
            ctRemote
          ]
          ++ [
            codetracer-electron
            node-modules-derivation
            stdenv.cc
            shipped.electron
            pkgs.ruby
            indexJavascript
            uiJavascript
            noir
            wazero
            ruby-recorder-native
            pkgs.universal-ctags
          ]
          ++ staticDeps.paths;

          postBuild = ''

            mkdir -p $out/src

            # Copy over electron entrypoint files
            cp -L ${indexJavascript}/bin/index.js $out/src/
            cp -L ${indexJavascript}/bin/server_index.js $out/src/
            cp -L ${indexJavascript}/bin/content_id_worker.js $out/src/
            cp -L ${indexJavascript}/bin/codetracer_ui_mcp_server.mjs $out/src/

            cp -L ${subwindowJavascript}/bin/subwindow.js $out/src/

            # Link system and native JS dependencies
            ln -sf ${node-modules-derivation.out}/bin/node_modules $out/node_modules

            # index.html file
            cp -L ${codetracer-electron.out}/src/frontend/index.html $out/
            # Its font preloads name the development tree too (`../../libs/...`):
            # point them at the packaged copies (see `design-system-fonts` in
            # the codetracer-electron derivation).
            chmod u+w $out/index.html
            sed -i 's|\.\./\.\./libs/codetracer-design-system/|frontend/styles/design-system-fonts/|g' $out/index.html

            # subwindow.html file
            cp -L ${codetracer-electron.out}/src/frontend/subwindow.html $out/

            # Ruby
            # cp -Lr ${ruby-recorder-pure.out}/bin/codetracer-pure-ruby-recorder \
            # $out/bin/

            ln -sf ${codetracer-electron.out}/src/helpers.js $out/src/helpers.js

            # The compiled renderer (ui.js) and CSS are loaded relative
            # to CODETRACER_PREFIX by the Electron renderer process via index.html.
            # ui.js uses require('./helpers') so helpers.js must also be at the root.
            cp -L ${uiJavascript}/bin/ui.js $out/
            # The renderer's WebAssembly panes, which ui.js loads from beside itself.
            cp -Lr ${wasmPanes}/wasm-panes $out/
            cp -L ${codetracer-electron}/src/helpers.js $out/helpers.js
            # index.html references frontend/styles/ but codetracer-electron
            # installs CSS to styles/ — create the expected path.
            mkdir -p $out/frontend/styles
            cp -Lr ${codetracer-electron}/styles/* $out/frontend/styles/

          '';

          postInstallPhase = ''
            echo "runtimeDeps ", $out;
          '';
        };

        # node-gyp (lzma-native) needs setuptools + distutils, which stopped
        # being bundled with CPython in 3.12. The interpreter itself is NOT
        # chosen here — it comes from ../python.nix, which forwards the
        # recorder repo's declaration. (The commented-out `pkgs.python311`
        # line that used to sit above this was a stale fourth opinion about
        # the version and is gone with it.)
        yarn-python3 = pythonEnv.package.withPackages (p: [
          p.setuptools
          p.distutils
        ]);

        darwin-lzma-native-sed = pkgs.writeShellScriptBin "sed" ''
          if [ "$1" = "-i" ] && [ "''${2-}" = "" ]; then
            shift 2
            exec ${pkgs.gnused}/bin/sed -i "$@"
          fi

          exec ${pkgs.gnused}/bin/sed "$@"
        '';

        darwin-lzma-native-cxx = pkgs.writeShellScriptBin "clang++" ''
          dir=$PWD
          while [ "$dir" != "/" ]; do
            header="$dir/node_modules/node-addon-api/napi.h"
            if [ -f "$header" ]; then
              ${pkgs.gnused}/bin/sed -i \
                's/static const napi_typedarray_type unknown_array_type = static_cast<napi_typedarray_type>(-1);/static const napi_typedarray_type unknown_array_type = napi_int8_array;/' \
                "$header"
              break
            fi
            dir=$(dirname "$dir")
          done

          exec ${stdenv.cc}/bin/c++ "$@"
        '';

        darwin-lzma-native-clang = pkgs.runCommand "darwin-lzma-native-clang" { } ''
          mkdir -p $out/bin
          ln -s ${darwin-lzma-native-cxx}/bin/clang++ $out/bin/clang++
          ln -s ${darwin-lzma-native-cxx}/bin/clang++ $out/bin/c++
        '';

        node-modules-derivation =
          let
            project =
              pkgs.callPackage ../../node-packages/yarn-project.nix
                {
                  inherit (shipped) nodejs;
                }
                {
                  src = ../../node-packages;
                };
          in
          project.overrideAttrs (oldAttrs: {
            name = "node-modules-derivation";
            pname = "node-modules-derivation";

            nativeBuildInputs = [
              pkgs.typescript
              yarn-python3
            ]
            ++ pkgs.lib.optionals stdenv.isDarwin [
              darwin-lzma-native-sed
              darwin-lzma-native-clang
              pkgs.darwin.cctools
            ];
            buildInputs = oldAttrs.buildInputs ++ [
              yarn-python3
              pkgs.typescript
            ];

            installPhase = oldAttrs.installPhase + ''
              ls -al $out
              # mkdir -p $out/bin

              ln -sf $out/libexec/$name/node_modules $out/bin/node_modules

              echo "after"

              ls -al $out
            '';
          });

        codetracer-electron = stdenv.mkDerivation {
          name = "codetracer-electron";
          pname = "codetracer-electron";

          inherit src;

          nativeBuildInputs = [
            # pkgs.nodejs-18_x
            shipped.nodejs
            node-modules-derivation
            # Runs scripts/package-design-system-fonts.py (installPhase).
            pkgs.python3
          ];

          buildPhase = ''
            echo "Transpiling native helpers"
            ln -sf ${node-modules-derivation.out}/bin/node_modules node_modules

            stylus=${node-modules-derivation.out}/bin/node_modules/.bin/stylus
            webpack=${node-modules-derivation.out}/bin/node_modules/.bin/webpack

            echo "Compiling typescript: helper.ts"
            ${pkgs.typescript}/bin/tsc src/helpers.ts

            echo "Transpiling .styl into .css files using stylus"
            # `renderer.nim`'s `loadTheme` resolves a theme to
            # `frontend/styles/{name}_theme_electron.css`, so these two names are
            # the contract — the `_electron` suffix is not decoration.
            #
            # `default_white_theme.styl` was being built in the light theme's
            # place, and it is a palette: `@import "defaults"` and a list of
            # colour variables, with no `@import "codetracer"` and therefore no
            # rules.  It compiled to a 0-byte file, every time, silently.
            #
            # What shipped was a deployment with exactly one stylesheet in it.
            # Asking for any other theme fetched a path that does not exist,
            # which the static host answers with the SPA's index.html under
            # `content-type: text/html` and `X-Content-Type-Options: nosniff`, so
            # the browser refuses it as a stylesheet and the window renders
            # unstyled. Confirmed against noirstudio.dev: `default_white`,
            # `default_black` and `mac_classic` all returned `text/html`.
            #
            # `default_white_theme_electron.styl` is the entry point that pairs
            # the white palette with `codetracer.styl`; it compiles to 330 KB.
            node $stylus src/frontend/styles/default_white_theme_electron.styl
            node $stylus src/frontend/styles/default_dark_theme_electron.styl
            # The web and extension shells link `default_dark_theme_extension.css`,
            # and web/server mode additionally expects `default_dark_theme.css`.
            # `repro.nim` builds both (the second as a copy of the
            # first); this derivation built neither, so the nix-packaged deployment
            # shipped without the two stylesheets those surfaces actually load, and
            # the build-panel / footer-visibility stylesheet guards failed on the
            # Linux leg while passing on the macOS one. Keep this list in step
            # with `StylusCssEntryPoints` in `repro.nim`.
            node $stylus src/frontend/styles/default_dark_theme_extension.styl
            cp src/frontend/styles/default_dark_theme_extension.css \
              src/frontend/styles/default_dark_theme.css
            node $stylus src/frontend/styles/loader.styl
            node $stylus src/frontend/styles/subwindow.styl
            # The editor pane's rules alone, for the zgui window (`editor_pane.styl`).
            node $stylus src/frontend/styles/editor_pane_dark_theme.styl
            node $stylus src/frontend/styles/editor_pane_white_theme.styl

            # The stylesheet guards' stamp (src/tests/gui/lib/built-theme-css.cjs):
            # a store path's mtime is the epoch, so the guards judge this CSS by
            # the digest of the .styl sources it was compiled from instead.
            (cd src/frontend/styles && find . -type f -name '*.styl' | LC_ALL=C sort | xargs sha256sum) \
              | sha256sum | cut -d' ' -f1 > src/frontend/styles/styl-sources.sha256

            echo "Packaging frontend using webpack"
            node $webpack
          '';

          installPhase = ''
            # The design system's font files, shipped beside the stylesheets.
            #
            # The stylesheets name every font by the development tree's path,
            # `../../../../libs/codetracer-design-system/...`, which from
            # `<package>/frontend/styles/` is above the package itself, so no
            # font file loaded and the whole interface was drawn in a stand-in
            # face: the browser's serif, on Linux (Nikolay, 2026-12-10).  The
            # shared script copies the files the stylesheets name into
            # `design-system-fonts/` beside them and points the stylesheets at
            # the copies; it fails the build when a font is missing.  The
            # macOS app, the Windows app and the AppImage run the same script.
            #
            # FIRST in this phase, and in the build tree, on purpose.  The
            # stylesheets leave this derivation twice: `cp -Lr src/*` below
            # puts them in `$out/src/frontend/styles`, which is what the
            # `codetracer` package installs, and the `mv` further down puts
            # them in `$out/styles`, which is what the `runtime-deps` join
            # installs.  Done after either copy, one of the two packages
            # ships the untouched stylesheets and no font file.
            #
            # The pages' preloads are pointed at the copies where each package
            # installs `index.html` (below), because only there is it known
            # where the page sits relative to the stylesheets.
            python3 scripts/package-design-system-fonts.py src/frontend/styles

            mkdir -p $out/src/
            mv src/helpers.js $out/src/
            cp src/public/dist/frontend_bundle.js $out/src
            # ``src/db-backend/test-programs/{erlang,elixir}`` etc. are
            # workspace-relative symlinks to sibling repos (e.g.
            # ``../../../../codetracer-beam-recorder/test-programs/erlang``).
            # Inside the nix sandbox those targets don't exist and
            # ``cp -L`` (follow symlinks) aborts with ``cannot stat``.
            # Strip dangling symlinks from the source tree before the
            # bulk copy so the package builds without those siblings.
            # The runtime path resolves sibling sources directly from
            # the dev shell, so dropping them from the packaged output
            # is harmless for the distribution path.
            find src -xtype l -delete 2>/dev/null || true
            cp -Lr src/* $out/src/

            mkdir -p $out/public/
            cp -Lr src/public/* $out/public

            # golden-layout: Copyright (c) 2016 deepstream.io (MIT License)
            # https://github.com/golden-layout/golden-layout/blob/master/LICENSE
            # rm -rf $out/public/third_party/golden-layout
            # mkdir -p $out/public/third_party/golden-layout/
            # mkdir -p $out/public/third_party/golden-layout/dist/css
            # cp -r src/public/third_party/golden-layout/dist/css/* $out/public/third_party/golden-layout/dist/css/
            # mkdir -p $out/public/third_party/golden-layout/dist/img
            # cp -r src/public/third_party/golden-layout/dist/img/* $out/public/third_party/golden-layout/dist/img/

            # file-icons-js: Copyright (c) 2020 Xuanbo (MIT License)
            # https://github.com/exuanbo/file-icons-js?tab=MIT-1-ov-file#readme
            # rm -rf $out/public/third_party/@exuanbo
            # mkdir -p $out/public/third_party/@exuanbo/file-icons-js/
            # cp src/public/third_party/@exuanbo/file-icons-js/LICENSE $out/public/third_party/@exuanbo/file-icons-js/LICENSE
            # mkdir -p $out/public/third_party/@exuanbo/file-icons-js/dist/css
            # cp -r src/public/third_party/@exuanbo/file-icons-js/dist/css/* $out/public/third_party/@exuanbo/file-icons-js/dist/css/

            mkdir -p $out/styles
            mv src/frontend/styles/*.css $out/styles/
            mv src/frontend/styles/styl-sources.sha256 $out/styles/

            # The font files those stylesheets name: packaged at the top of this
            # phase, beside the stylesheets in the build tree.
            cp -r src/frontend/styles/design-system-fonts $out/styles/

            mkdir -p $out/views
            mv views/* $out/views/

            mkdir -p $out/config
            mv src/config/* $out/config/
          '';
        };

        # node-modules-derivation = stdenv.mkDerivation {
        #   name = "node-modules-derivation";
        #   pname = "node-modules-derivation";

        #   inherit src;

        #   nativeBuildInputs = [codetracer-electron];

        # };

        # codetracer-electron = let
        #   yarnDeps = pkgs.mkYarnModules {
        #     pname = "codetracer-electron-modules";
        #     version = "unstable-7";
        #     packageJSON = "${root}/package.json";
        #     yarnLock = "${root}/yarn.lock";
        #   };

        #   node-19-headers = builtins.fetchurl {
        #     url = "https://www.electronjs.org/headers/v19.0.0/node-v19.0.0-headers.tar.gz";
        #     sha256 = "sha256:13f45mjflhw23h0vlxjb43f3vmhy2xn1c9c5z6axlbia0hmc20s5";
        #   };
        # in
        #   stdenv.mkDerivation {
        #     pname = "codetracer-electron";
        #     version = "unstable-7";
        #     inherit src;

        #     nativeBuildInputs = with pkgs; [
        #       python3
        #       nodejs
        #       electron_19
        #     ];

        #     npm_config_tarball = "${node-19-headers}";
        #     GYP_TARBALL = "${node-19-headers}";

        #     buildPhase = ''
        #       cp ${root}/package.json ./
        #       echo "outPath ", ${yarnDeps.outPath}
        #       ls -al ${yarnDeps.out}/
        #     '';

        #     installPhase = ''
        #       mkdir -p $out/src
        #       chmod +r -R $out/src
        #       # cp -r ./deps ./node_modules ./package.json $out
        #       cp ./package.json $out/src/
        #     '';
        #   };

        # The io-mon file monitor that `ct test run` captures its read set
        # with (CTC-3g, `src/ct_test/run_read_capture.nim`): the standalone
        # `io-mon` CLI and the interpose shim `librepro_monitor_shim`. Built
        # from the `io-mon` input by io-mon's OWN recipe (`just build`, as its
        # flake's `packages.default` does), against the stackable-hooks and
        # shared-memory and clispec sources this flake pins, the ones repro.lock
        # names, so the shipped monitor is the one io-mon tests. Without it a packaged
        # `ct test run` cannot know which files its tests read, and in the
        # default `reads` mode issues every certificate with
        # `untracked = true` and `read_set = not-captured` (conforming, but
        # it cannot withhold for an untracked input it never saw).
        # The AppImage ships this same build (appimage-scripts/build_appimage.sh
        # stages it with bundle_io_mon.sh); scripts/build-io-mon.sh builds the
        # same pair, by the same recipe, for the trees Nix does not build.
        ct-io-mon = pkgs.stdenv.mkDerivation {
          pname = "ct-io-mon";
          version = "0";
          src = inputs.io-mon;

          nativeBuildInputs = [
            pkgs.just
            pkgs.nim2
          ];

          STACKABLE_HOOKS_SRC = "${inputs.nim-stackable-hooks}/src";
          SHM_GSET_SRC = "${inputs.nim-shm-gset}/src";
          # From io-mon efe6dc5 on, the `io-mon` binary's command line is a
          # clispec description (`src/io_mon/cli.nim`); io-mon's `config.nims`
          # resolves the library through this variable. An io-mon older than
          # that ignores it; flake.nix says which nim-cli-spec the newer one
          # needs. `ci/test/ct-io-mon-source-inputs.sh` holds this list to the
          # variables io-mon's `config.nims` reads.
          CLI_SPEC_SRC = "${inputs.nim-cli-spec}/src";

          postPatch = ''
            patchShebangs scripts/build_shim.sh
          '';

          buildPhase = ''
            runHook preBuild
            export HOME="$TMPDIR"
            just build
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall
            mkdir -p "$out/bin" "$out/lib"
            install -m755 build/bin/io-mon "$out/bin/io-mon"
            found=0
            for lib in build/lib/librepro_monitor_shim.*; do
              [ -e "$lib" ] || continue
              install -m755 "$lib" "$out/lib/$(basename "$lib")"
              found=1
            done
            if [ "$found" -ne 1 ]; then
              echo "io-mon's build produced no librepro_monitor_shim" >&2
              exit 1
            fi
            runHook postInstall
          '';
        };

        # native build inputs: e.g. gcc upstream-nim
        # build : runtime inputs: e.g. gcc, rustc others
        # move from shell.nix some deps
        # temporary: shell.nix: get codetracer's deps and put them here
        # TODO: eventually try to reuse tup commands
        codetracer = stdenv.mkDerivation rec {
          name = "codetracer";

          inherit src;

          nativeBuildInputs = with pkgs; [
            nim-codetracer
            staticDeps
            runtimeDeps
            node-modules-derivation
            makeWrapper
            installShellFiles
          ];
          buildInputs = [
            cargo-stylus
            pkgs.rustc
            pkgs.sqlite
            pkgs.libzip
            pkgs.openssl
            pkgs.libuv
          ]
          # The BPF backend modules are Linux-only, and so are libbpf and
          # elfutils (their `meta.platforms`): taking them on darwin stops the
          # whole package at evaluation, before anything is built.
          ++ pkgs.lib.optionals stdenv.hostPlatform.isLinux [
            pkgs.libbpf
            pkgs.elfutils
          ]
          ++ [
            pkgs.zstd
            # pkgs.zip
          ];

          buildPhase =
            prepareIsonimSiblings
            + ''
              ls -al ${pkgs.sqlite.out}/lib/
              ls -al ${staticDeps.outPath}/bin
              echo ${runtimeDeps.outPath}/bin
              ls -al ${runtimeDeps.outPath}/bin

            ''
            + pkgs.lib.optionalString stdenv.hostPlatform.isLinux ''
              # Ensure the C compiler can find libbpf headers for BPF backend modules
              export C_INCLUDE_PATH="${pkgs.libbpf}/include''${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}"
              export LIBRARY_PATH="${pkgs.libbpf.out}/lib:${pkgs.elfutils.out}/lib''${LIBRARY_PATH:+:$LIBRARY_PATH}"
            ''
            + ''

              # `ct` is compiled with -d:ctTest and therefore imports the
              # incremental test runner.  In a normal workspace these are sibling
              # repos reached through src/ct_test/nim.cfg; in the Nix sandbox the
              # flake inputs are the only available source layout.
              export RUNQUOTA_SRC="${inputs.runquota}"
              export CODETRACER_TRACE_FORMAT_NIM_SRC="${inputs.codetracer-trace-format-nim}/src"
              export CODETRACER_RESULTS_SRC="${inputs.nim-results}"
              export IO_MON_SRC="${inputs.io-mon}/src"
              export NIM_STACKABLE_HOOKS_SRC="${inputs.nim-stackable-hooks}/src"
              export TEST_CERTIFICATES_TOOLS_SRC="${inputs.test-certificates-tools}/src"

              ${nim-codetracer.out}/bin/nim2 \
                ${isonimNimPaths} \
                -d:debug -d:asyncBackend=asyncdispatch \
                --mm:refc --hints:off --warnings:off \
                --debugInfo --lineDir:on \
                --boundChecks:on --stacktrace:on --linetrace:on \
                -d:chronicles_sinks=json -d:chronicles_line_numbers=true \
                -d:chronicles_timestamps=UnixTime \
                -d:ssl \
                -d:ctTest -d:testing --hint[XDeclaredButNotUsed]:off \
                -d:codetracerPrefixConst=${runtimeDeps.outPath}/ \
                ${pkgs.lib.optionalString stdenv.hostPlatform.isLinux "-d:libcPath=${pkgs.glibc.out}"} \
                -d:builtWithNix \
                -d:ctEntrypoint \
                -d:pathToNodeModules=${node-modules-derivation.outPath}/bin/node_modules \
                --passL:${sharedLib pkgs.sqlite.out "libsqlite3" "libsqlite3.so.0"} \
                --nimcache:nimcache \
                --out:ct c ./src/ct/codetracer.nim

              ${nim-codetracer.out}/bin/nim2 \
                ${isonimNimPaths} \
                -d:debug -d:asyncBackend=asyncdispatch \
                --mm:refc --hints:off --warnings:off \
                --debugInfo --lineDir:on \
                --boundChecks:on --stacktrace:on --linetrace:on \
                -d:chronicles_sinks=json -d:chronicles_line_numbers=true \
                -d:chronicles_timestamps=UnixTime \
                -d:ssl \
                -d:ctTest -d:testing --hint[XDeclaredButNotUsed]:off \
                -d:codetracerPrefixConst=${runtimeDeps.outPath}/ \
                ${pkgs.lib.optionalString stdenv.hostPlatform.isLinux "-d:libcPath=${pkgs.glibc.out}"} \
                -d:builtWithNix \
                -d:ctEntrypoint \
                --passL:${sharedLib pkgs.sqlite.out "libsqlite3" "libsqlite3.so.0"} \
                --passL:${sharedLib pkgs.openssl.out "libssl" "libssl.so"} \
                --passL:${sharedLib pkgs.openssl.out "libcrypto" "libcrypto.so"} \
                --nimcache:nimcache \
                --out:db-backend-record c ./src/ct/db_backend_record.nim

              # CTC-3i: the ORC test runner, installed beside `ct`. `ct test run`
              # hands the run to it (src/ct_test/ct_test_delegate.nim), because
              # the parallel runner is unsafe under the refc `ct` above. Same
              # flags as `repro build ct-test` (repro.nim) and the AppImage
              # (appimage-scripts/build_with_nim.sh); it links none of `ct`'s
              # native libraries. Its own nimcache: refc and ORC C output for the
              # same modules must not share one.
              ${nim-codetracer.out}/bin/nim2 \
                --mm:orc --threads:on --hints:off --warnings:off \
                --debugInfo --lineDir:on \
                --boundChecks:on --stacktrace:on --linetrace:on \
                --nimcache:nimcache-ct-test \
                --out:ct-test c ./src/ct_test/ct_test.nim
            '';

          installPhase = ''

            mkdir -p $out/bin
            mkdir -p $out/src
            mkdir -p $out/share/codetracer
            mkdir -p $out/tools
            mkdir -p $out/views
            mkdir -p $out/public
            mkdir -p $out/config
            mkdir -p $out/frontend/styles


            cp ./ct $out/bin/
            # The About dialog's license notices, where the native front ends
            # look beside their bin/ (`host/native_notices.noticesCandidates`).
            cp ./resources/third-party-notices.json $out/share/codetracer/
            # The WASM plugin host, under the prefix the desktop's main process
            # and `ct host` resolve it from (`$CODETRACER_PREFIX/bin`).
            cp ${ct-plugin-host}/bin/ct-plugin-host $out/bin/

            # Codetracer web
            cp -L ${codetracer-electron}/views/server_index.ejs $out/views
            cp -L ${indexJavascript}/bin/server_index.js $out/server_index.js
            cp -L ${indexJavascript}/bin/index.js $out/index.js
            cp -L ${indexJavascript}/bin/index.js $out/src/index.js
            cp -L ${indexJavascript}/bin/content_id_worker.js $out/content_id_worker.js
            cp -L ${indexJavascript}/bin/content_id_worker.js $out/src/content_id_worker.js
            cp -L ${indexJavascript}/bin/codetracer_ui_mcp_server.mjs $out/codetracer_ui_mcp_server.mjs
            cp -L ${indexJavascript}/bin/codetracer_ui_mcp_server.mjs $out/src/codetracer_ui_mcp_server.mjs

            cp -L ${codetracer-electron}/src/helpers.js $out/

            # UI static resources
            cp -Lr ${codetracer-electron}/src/public/* $out/public/
            # tree ${codetracer-electron}/src/public/third_party/golden-layout
            # tree $out/public/third_party/golden-layout/

            cp -Lr ${codetracer-electron}/src/frontend/styles/* $out/frontend/styles/

            # Config files
            cp -Lr ${codetracer-electron}/src/config/* $out/config

            # The UI itself
            cp -Lr ${uiJavascript}/bin/ui.js $out/
            # The renderer's WebAssembly panes, which ui.js loads from beside itself.
            cp -Lr ${wasmPanes}/wasm-panes $out/

            cp -L ${subwindowJavascript}/bin/subwindow.js $out/src/
            cp -L ${subwindowJavascript}/bin/subwindow.js $out/

            cp $out/ui.js $out/public
            cp -L ${codetracer-electron}/src/helpers.ts $out/

            # Link system and native JS dependencies
            ln -sf ${node-modules-derivation}/bin/node_modules $out/node_modules
            # makes it easier for codetracer.nim: just pass `codetracerExeDir`
            #   for now to electron as folder: TODO maybe it's ok to just pass
            #   `codetracerExeDir / "src"` ? node_module/others?
            cp -L ${codetracer-electron}/src/helpers.js $out/src/helpers.js
            # ln -sf ${codetracer-electron}/src/public/ $out/public

            cp ./ct $out/bin
            cp ./db-backend-record $out/bin
            # Beside `ct`, which is where `ct test run` looks for it first.
            cp ./ct-test $out/bin
            # The io-mon monitor `ct-test` captures its read set with: a private
            # helper, so it is installed under `libexec/codetracer/`, not in
            # the package's `bin/` and `lib/`. A profile links those two
            # directories, and other tools ship io-mon's shim at the same
            # `lib/librepro_monitor_shim.*` path, so a profile holding both
            # would refuse to build. The CLI and the shim stay a pair, in
            # `bin/` and `lib/` of that prefix, which is where io-mon's own
            # discovery looks for its shim (`<bin>/../lib`). `ct-test`'s
            # wrapper names both, through the pins `findSnoopCli` (`IO_MON`)
            # and io-mon's `findShimLibrary` (`REPRO_MONITOR_SHIM_LIB`) honour
            # first, so the pair that shipped together is the one used.
            # `--set-default`: a pin the caller sets still wins.
            mkdir -p $out/libexec/codetracer/bin $out/libexec/codetracer/lib
            cp ${ct-io-mon}/bin/io-mon $out/libexec/codetracer/bin/
            cp ${ct-io-mon}/lib/librepro_monitor_shim.* $out/libexec/codetracer/lib/
            wrapProgram $out/bin/ct-test \
              --set-default IO_MON $out/libexec/codetracer/bin/io-mon \
              --set-default REPRO_MONITOR_SHIM_LIB $out/libexec/codetracer/lib/librepro_monitor_shim${stdenv.hostPlatform.extensions.sharedLibrary}
            ${pkgs.lib.optionalString (pkgs.lib.meta.availableOn stdenv.hostPlatform ctRemote) "cp -L ${ctRemote}/bin/ct-remote $out/bin/"}

            cp -r src/frontend/index.html $out/
            # Its font preloads name the development tree (`../../libs/...`):
            # point them at the packaged copies (see `design-system-fonts` in
            # the codetracer-electron derivation).
            chmod u+w $out/index.html
            sed -i 's|\.\./\.\./libs/codetracer-design-system/|frontend/styles/design-system-fonts/|g' $out/index.html
            cp -r src/frontend/subwindow.html $out/

          '';

          meta.mainProgram = "ct";

          # For `ci/test/nix-package-bin-slice.nix`, which lays out the same
          # `bin/` and `libexec/codetracer/` without the heavy runtime closure.
          passthru.ctIoMon = ct-io-mon;

          # Nim tracing (Trace Static Block / Trace Macro Execution) needs the
          # fork's language server and a nimsuggest that answers the trace
          # queries. The desktop starts `CODETRACER_NIM_LS_COMMAND` (else
          # `nimlangserver` on PATH), and that server, like the terminal and
          # GPUI front-ends, uses the nimsuggest `CODETRACER_NIMSUGGEST` names
          # when nothing configures one. Outside the dev shell neither was set
          # and neither was in this closure, so an installed CodeTracer could
          # not trace Nim at all. `--set-default`: a user's own value wins.
          # `ci/test/packaged-nim-tracing.sh` runs this wrapper's environment.
          #
          # `ct replay` starts the desktop with the `electron` it finds on
          # PATH (`electronExe`, src/common/paths.nim), and this package put
          # none there: `runtimeDeps` carries `shipped.electron`, but only
          # `$out/bin` was on the wrapper's PATH, so an installed `ct replay`
          # exec'd an empty path and exited 1 with no message. The same
          # `shipped.electron` now goes on PATH after `$out/bin`.
          #
          # The libraries `ct` loads with dlopen go on the loader's search
          # path: `LD_LIBRARY_PATH` on Linux. On macOS dyld reads neither that
          # nor the Linux names, so they go on `DYLD_FALLBACK_LIBRARY_PATH`,
          # which dyld consults only when a library is not found otherwise, so
          # the processes `ct` starts (Electron among them) keep loading their
          # own and the system's libraries. Setting it replaces dyld's default
          # fallback, so that default (`/usr/local/lib:/usr/lib`) is appended.
          # The Linux wrapper is unchanged.
          postFixup = ''
            wrapProgram $out/bin/ct \
              --set-default CODETRACER_NIMSUGGEST ${nim-fork}/libexec/nimsuggest \
              --set-default CODETRACER_NIM_LS_COMMAND ${pkgs.nimlangserver}/bin/nimlangserver \
              --prefix PATH : $out/bin:${
                pkgs.lib.makeBinPath [
                  cargo-stylus
                  shipped.electron
                ]
              } \
              --prefix ${
                if stdenv.hostPlatform.isDarwin then "DYLD_FALLBACK_LIBRARY_PATH" else "LD_LIBRARY_PATH"
              } : ${
                pkgs.lib.makeLibraryPath [
                  pkgs.openssl
                  pkgs.sqlite
                  pkgs.pcre
                  pkgs.glib
                  pkgs.libzip
                  stdenv.cc.cc.lib
                ]
              } \${pkgs.lib.optionalString stdenv.hostPlatform.isDarwin "\n              --suffix DYLD_FALLBACK_LIBRARY_PATH : /usr/local/lib:/usr/lib \\"}
              --set CODETRACER_PREFIX ${runtimeDeps.outPath}
          '';

          # After `fixupPhase`, so it runs the wrapper `postFixup` wrote. A
          # phase of its own rather than more of `postFixup`:
          # `ci/test/packaged-nim-tracing.nix` replays `postFixup` over a
          # stub `ct` and must get the wrapper and nothing else.
          postPhases = [ "installCtShellCompletionPhase" ];
          installCtShellCompletionPhase = ctShellCompletionInstall;

        };

        # ------------------------------------------------------------------
        # The WebAssembly plugin host (Extensibility-Model.md §11.9): the
        # engine layer (src/plugin-host/engine, Rust, wasmi only) as a static
        # library, and `ct-plugin-host` linked against it. Every front-end that
        # runs plugins finds it beside its own binary or under
        # `$CODETRACER_PREFIX/bin` (src/common/plugin_host_path.nim), so the
        # terminal, its component and the `codetracer` package each carry a
        # copy in their `bin/`.
        ct-plugin-host = stdenv.mkDerivation {
          name = "ct-plugin-host";
          pname = "ct-plugin-host";

          inherit src;

          nativeBuildInputs = [
            nim-codetracer
            pkgs.cargo
            pkgs.rustc
            pkgs.rustPlatform.cargoSetupHook
          ];

          # The engine crate is its own Cargo workspace with its own lock.
          cargoRoot = "src/plugin-host/engine";
          cargoDeps = pkgs.rustPlatform.importCargoLock {
            lockFile = ../../src/plugin-host/engine/Cargo.lock;
          };

          buildPhase = prepareIsonimSiblings + ''
            engine_target="$PWD/engine-target"
            ( cd src/plugin-host/engine &&
              cargo build --release --offline --lib \
                --no-default-features --features wasmi \
                --target-dir "$engine_target" )
            ${nim-codetracer.out}/bin/nim2 \
              ${isonimNimPaths} \
              --threads:on --mm:orc -d:release --hints:off --warnings:off \
              "-d:ctPluginEngineLib=$engine_target/release/libct_plugin_engine.a" \
              --path:src/frontend/viewmodel \
              --nimcache:nimcache \
              --out:ct-plugin-host \
              c ./src/plugin-host/ct_plugin_host.nim
          '';

          installPhase = ''
            mkdir -p $out/bin
            cp ./ct-plugin-host $out/bin/
          '';

          meta.mainProgram = "ct-plugin-host";
        };

        # ------------------------------------------------------------------
        # CTUI-12: the terminal front-end, and the launcher component bundle
        # that makes `ct tui <trace>` work from a packaged install.
        #
        # TWO DERIVATIONS, NOT ONE, and the split follows the one the launcher
        # already imposes on the desktop.  `codetracer-tui` is a plain program:
        # a binary in `$out/bin` plus, in `$out/share`, the capability file it
        # is declared by.  `codetracer-tui-component` is the INSTALL LAYOUT the
        # router discovers -- `<name>@<version>/capabilities` beside
        # `<name>@<version>/bin/<bin-name>` (CodeTracer-Launcher.md §2.2/§2.3)
        # -- and it is produced by running the repository's own
        # `scripts/build-tui-component.sh`, not by re-deriving the layout here.
        #
        # That is deliberate.  `src/tests/launcher/test_launcher_routes_tui.nim`
        # and `src/frontend/tui/tests/real_terminal/test_real_launcher_exec.nim`
        # both assert against bundles that script assembles; a Nix expression
        # that laid the directory out itself would ship a layout no test covers,
        # and the two would drift the first time either changed.  The script
        # derives the component name, the binary name and the version from
        # `packaging/codetracer-tui.caps` and `src/ct/version.nim`, so this
        # expression names none of the three.
        codetracer-tui = stdenv.mkDerivation {
          name = "codetracer-tui";
          pname = "codetracer-tui";

          inherit src;

          nativeBuildInputs = [
            nim-codetracer
            pkgs.makeWrapper
            pkgs.tree-sitter # the CLI: tree-sitter-nim ships no parser.c
            pkgs.git # scripts/build-tui-grammars.sh reads .gitmodules
            pkgs.python3 # ... and realpaths the CLI with it
            pkgs.pkg-config
          ];
          buildInputs = [
            pkgs.tree-sitter # the runtime: the link line ends in -ltree-sitter
            pkgs.zstd # the trace codecs: `codetracer_ctfs/zstd_bindings.nim` includes `zstd.h`
          ];

          buildPhase = nativeFrontEndPrelude + ''
            # WHY THE OVERRIDE IS SET RATHER THAN LEFT TO THE PROBE.
            # `scripts/build-tui-grammars.sh` resolves the tree-sitter runtime
            # through four routes and refuses to guess; `CT_TREE_SITTER_LIB_DIR`
            # is route 1, the sanctioned escape hatch, and it is the only one
            # that cannot depend on what the sandbox happens to export.  It is
            # still VALIDATED by the script (`_probe_lib_dir`), so a wrong value
            # fails here and not at link time.
            export CT_TREE_SITTER_LIB_DIR=${pkgs.tree-sitter}/lib

            # The grammar archive.  `libs/` carries eleven tree-sitter grammars as
            # submodules, so this needs `?submodules=1` on the flake ref -- the
            # same requirement `nix build '.?submodules=1#codetracer'` already
            # has.  The script fails by name on a missing one rather than
            # archiving ten of eleven.
            bash scripts/build-tui-grammars.sh

            # Read the resolved flags rather than recomputing them, exactly as
            # the `build-tui` just recipe does, so the packaged binary and the
            # developer's link against the same runtime.
            read -r -a ts_flags < <(sed 's/^/--passL:/; s/ / --passL:/g' \
              build/grammars/tui-link-flags.txt)

            ${nim-codetracer.out}/bin/nim2 \
              ${isonimNimPaths} \
              --mm:orc -d:release --hints:off --warnings:off \
              --path:src/frontend/viewmodel \
              "-d:isonimTuiGrammarArchive=$PWD/build/grammars/libcodetracer_tui_grammars.a" \
              "''${ts_flags[@]}" \
              --nimcache:nimcache \
              --out:codetracer-tui \
              c ./src/frontend/tui/main.nim
          '';

          installPhase = ''
            mkdir -p $out/bin $out/share/codetracer-tui $out/share/codetracer
            cp ./codetracer-tui $out/bin/
            # The About dialog's license notices (`host/native_notices.noticesCandidates`).
            cp ./resources/third-party-notices.json $out/share/codetracer/
            # Beside the binary, where the terminal looks for it (§11.9).
            cp ${ct-plugin-host}/bin/ct-plugin-host $out/bin/
            # The capability file travels WITH the binary, verbatim.  A
            # packager that had only the binary could not declare it to the
            # launcher, and one that re-typed the declaration would ship a
            # different routing contract from the one the tests assert.
            cp ./packaging/codetracer-tui.caps $out/share/codetracer-tui/
            # The terminal finds `replay-server` through
            # `src/common/replay_server_path.nim`: an override, or the
            # checkout it was compiled in, which an installed binary does
            # not have, so without this it opened no recording at all
            # ("no replay-server found"). `--set-default`, so a user's own
            # REPLAY_SERVER_BIN wins. `codetracer-tui-component` publishes
            # the unwrapped binary, as before.
            wrapProgram $out/bin/codetracer-tui \
              --set-default REPLAY_SERVER_BIN ${db-backend}/bin/replay-server
          '';

          # The installed terminal opens a recording on a machine that has no
          # checkout and whose only `ct` is on `PATH`. The sources are still in
          # the build folder here, so the marker by which a checkout is known
          # (`replay_server_path.codetracerCheckoutRoot`) is moved away first.
          # The real `ct` would bring the whole desktop build into this check,
          # so a stand-in answers the one question an open asks it
          # (`ct trace-metadata`) and notes that it was asked. The recording is
          # a generated one (`gen_span_fixtures.nim`).
          doInstallCheck = true;
          installCheckPhase = ''
            runHook preInstallCheck
            check="$(mktemp -d)"
            mkdir -p "$check/bin" "$check/home" "$check/recording"
            cp src/db-backend/tests/fixtures/span_stream/no_spans.ct "$check/recording/"
            printf '%s\n' '#!${pkgs.runtimeShell}' \
              "echo \"\$*\" >> ''${check@Q}/asked" \
              "echo '{\"ownRecording\":false}'" > "$check/bin/ct"
            chmod +x "$check/bin/ct"
            mv justfile "$check/justfile"
            if ! env -u CT_BIN HOME="$check/home" CODETRACER_HOME="$check/home/ct" \
              CODETRACER_RUNTIME_DIR="$check/run" CODETRACER_TUI_HANDSHAKE_MS=120000 \
              PATH="$check/bin:$PATH" \
              $out/bin/codetracer-tui --headless "$check/recording" > "$check/screen" 2>&1; then
              cat "$check/screen"
              echo "the installed codetracer-tui does not open a recording without a checkout" >&2
              exit 1
            fi
            if ! grep -q '^trace-metadata ' "$check/asked"; then
              cat "$check/screen"
              echo "the installed codetracer-tui did not find the ct on PATH" >&2
              exit 1
            fi
            mv "$check/justfile" justfile
            runHook postInstallCheck
          '';

          meta.mainProgram = "codetracer-tui";
        };

        codetracer-tui-component = stdenv.mkDerivation {
          name = "codetracer-tui-component";
          pname = "codetracer-tui-component";

          inherit src;

          nativeBuildInputs = [ codetracer-tui ];

          dontBuild = true;

          installPhase = ''
            mkdir -p $out/components
            # `--copy`, not `--link`: a store path holding a symlink to another
            # store path is fine, but a components root is something a user
            # copies or rsyncs to a machine, and a dangling `bin/` entry there
            # would present as `ct: execv failed` with nothing naming the cause.
            bash ./scripts/build-tui-component.sh \
              --out-root $out/components \
              --tui-bin ${codetracer-tui}/bin/.codetracer-tui-wrapped \
              --plugin-host ${ct-plugin-host}/bin/ct-plugin-host \
              --copy

            # A launcher pointed at $out/components finds exactly one component
            # and it is this one.  Asserted here rather than trusted, because
            # the directory NAME is what the router matches and it is derived
            # from the capability file two steps away.
            found=$(find $out/components -mindepth 1 -maxdepth 1 -type d | wc -l)
            if [ "$found" != "1" ]; then
              echo "expected one component bundle, found $found" >&2
              exit 1
            fi
          '';

          meta.description =
            "codetracer-tui as a `ct` launcher component: point "
            + "CODETRACER_COMPONENTS_ROOT at $out/components";
        };

        # THE GPUI FRONT-END (`codetracer-gpui`, src/frontend/gpui/), as the
        # `build-gpui` just recipe builds it, plus the two things that recipe
        # leaves to the developer's checkout: the Rust shim it loads, and the
        # design system's faces (`design_fonts.nim` looks in
        # `<exe dir>/../share/codetracer/fonts`, where this installs them).
        #
        # The shim is isonim-gpui's `gpui-nim-shim` crate with `gpui-backend`,
        # the windowed launch path; that feature carries
        # `gpui_platform/runtime_shaders`, so no Metal toolchain is needed at
        # build time (the shaders compile when the window opens). Built here
        # because isonim-gpui's flake exports no package for it; its lock
        # holds crates.io sources only, so no cargo hashes are needed. The
        # binary records the shim's store path (`-d:gpuiShimPath`), so it
        # never searches the loader path for one.
        #
        # `REPLAY_SERVER_BIN` is set by the wrapper because the front-end
        # finds `replay-server` through `src/common/replay_server_path.nim`,
        # whose candidates are an override and the checkout the binary was
        # compiled in; an installed binary has no checkout, so without it no
        # recording would open. `--set-default`, so a user's own override wins.
        #
        # macOS only for now: on Linux the windowed shim also needs the
        # Wayland, X11 and Vulkan runtime set the dev shell carries
        # (`CODETRACER_GPUI_RUNTIME_LIB_PATH`), and no Linux build of this
        # package has been made. ci/test/flake-packages-built-test.sh lists it
        # as an exception until one is.
        codetracer-gpui =
          let
            # Fenix's stable Rust, as isonim-gpui's own dev shell builds with:
            # gpui-pre 0.3.5 uses library features newer than nixpkgs' rustc
            # (`slice_as_array`, stable since 1.93), and it tracks stable.
            rustPlatformStable = pkgs.makeRustPlatform {
              cargo = rustVersions.rust-stable;
              rustc = rustVersions.rust-stable;
            };
            shim = rustPlatformStable.buildRustPackage {
              pname = "gpui-nim-shim";
              version = "0.0.1";
              src = "${inputs.isonim-gpui}/rust";
              cargoLock.lockFile = "${inputs.isonim-gpui}/rust/Cargo.lock";
              buildAndTestSubdir = "gpui-nim-shim";
              buildFeatures = [ "gpui-backend" ];
              # bindgen (core-video's and the font stack's bindings) needs libclang.
              nativeBuildInputs = [
                pkgs.pkg-config
                rustPlatformStable.bindgenHook
              ];
              doCheck = false;
              # Only the C library is the product; the rlib is for the crate's tests.
              postInstall = ''
                mkdir -p $out/lib
                find target -name 'libgpui_nim_shim.dylib' -path '*release*' \
                  -exec cp {} $out/lib/ \; -quit
                [ -f $out/lib/libgpui_nim_shim.dylib ] || {
                  echo "cargo built no libgpui_nim_shim.dylib" >&2
                  exit 1
                }
              '';
              meta.platforms = [ "aarch64-darwin" ];
            };
          in
          stdenv.mkDerivation {
            pname = "codetracer-gpui";
            version = "0.0.1";

            inherit src;

            nativeBuildInputs = [
              nim-codetracer
              pkgs.makeWrapper
            ];
            # The trace codecs the front-end links compress with zstd
            # (`codetracer_ctfs/zstd_bindings.nim` includes `zstd.h` and links
            # `-lzstd`); the development shell provides it, a Nix build only
            # what is listed here.
            buildInputs = [ pkgs.zstd ];

            buildPhase = nativeFrontEndPrelude + ''
              # `agent_harbor/ah_theme.nim` embeds golden-layout's close icon
              # through the tracked symlink
              # `src/public/third_party/golden-layout/dist` ->
              # `node_modules/golden-layout/dist`, so the repository's
              # node_modules must be where a checkout has them: the same
              # derivation (and so the same yarn.lock versions) the Electron
              # front-end is built from.
              ln -sf ${node-modules-derivation.out}/bin/node_modules node_modules

              # The recipe's flags are `bf_gpui_nim_args`
              # (ci/lib/build-freshness.sh). ci/ is not in this source (see
              # `src` above), so they are restated here; keep the two equal,
              # but for `-d:ctCheckoutFonts`: a package installs its fonts.
              ${nim-codetracer.out}/bin/nim2 \
                ${isonimNimPaths} \
                --mm:orc -d:release --path:src/frontend/viewmodel \
                --hints:off --warnings:off \
                -d:gpuiShimPath=${shim}/lib/libgpui_nim_shim.dylib \
                --nimcache:nimcache \
                --out:codetracer-gpui \
                c ./src/frontend/gpui/main.nim
            '';

            installPhase = ''
              mkdir -p $out/bin $out/share/codetracer/fonts
              cp ./codetracer-gpui $out/bin/
              cp ./resources/third-party-notices.json $out/share/codetracer/
              # The faces `design_fonts.nim` registers, flat, under the names
              # it asks for; a missing one fails the build rather than the window.
              fonts=libs/codetracer-design-system/SpaceGrotesk_Complete/Fonts
              for f in SpaceGrotesk-Light.otf SpaceGrotesk-Regular.otf \
                       SpaceGrotesk-Medium.otf SpaceGrotesk-SemiBold.otf \
                       SpaceGrotesk-Bold.otf; do
                cp "$fonts/SpaceGrotesk_OTF/$f" $out/share/codetracer/fonts/
              done
              for f in SpaceMono-Regular.ttf SpaceMono-Bold.ttf \
                       SpaceMono-Italic.ttf SpaceMono-BoldItalic.ttf; do
                cp "$fonts/Space_Mono/$f" $out/share/codetracer/fonts/
              done
              wrapProgram $out/bin/codetracer-gpui \
                --set-default REPLAY_SERVER_BIN ${db-backend}/bin/replay-server
            '';

            passthru = { inherit shim; };
            meta.mainProgram = "codetracer-gpui";
            meta.platforms = [ "aarch64-darwin" ];
          };

        # THE ZGUI FRONT-END (`codetracer-zgui`, src/frontend/zgui/), as the
        # `build-zgui` just recipe builds it, against isonim-zgui's own shim
        # package (the `isonim-zgui` input in flake.nix says why it is a flake
        # input). The binary records the shim's store path (`-d:zguiShimPath`).
        # `REPLAY_SERVER_BIN` as for `codetracer-gpui`. The editor's sheets
        # (`installEditorSheets`: Monaco's and the editor pane's) are read from
        # a build root, `$CODETRACER_BUILD_ROOT` when `--build-root` is not
        # given; the wrapper defaults it to the `codetracer` package, whose
        # tree is the layout the sheets are compiled for (`frontend/styles`
        # beside `public`, which their `url()`s name relatively). macOS only
        # for now, as `codetracer-gpui`.
        codetracer-zgui =
          let
            shim = inputs.isonim-zgui.packages.${system}.shim;
            shimLib = "${shim}/lib/libzgui_nim_shim.${if stdenv.isDarwin then "dylib" else "so"}";
          in
          stdenv.mkDerivation {
            pname = "codetracer-zgui";
            version = "0.0.1";

            inherit src;

            nativeBuildInputs = [
              nim-codetracer
              pkgs.makeWrapper
            ];
            # The trace codecs the front-end links compress with zstd
            # (`codetracer_ctfs/zstd_bindings.nim` includes `zstd.h` and links
            # `-lzstd`); the development shell provides it, a Nix build only
            # what is listed here.
            buildInputs = [ pkgs.zstd ];

            buildPhase = nativeFrontEndPrelude + ''
              # src/frontend/zgui/config.nims adds isonim-zgui's sources from
              # this variable when no workspace checkout is beside the tree.
              export ISONIM_ZGUI_SRC="${inputs.isonim-zgui}/src"
              ${nim-codetracer.out}/bin/nim2 \
                ${isonimNimPaths} \
                --mm:orc -d:release --hints:off --warnings:off \
                --path:src/frontend/viewmodel \
                -d:zguiShimPath=${shimLib} \
                --nimcache:nimcache \
                --out:codetracer-zgui \
                c ./src/frontend/zgui/main.nim
            '';

            installPhase = ''
              mkdir -p $out/bin $out/share/codetracer
              cp ./codetracer-zgui $out/bin/
              cp ./resources/third-party-notices.json $out/share/codetracer/
              wrapProgram $out/bin/codetracer-zgui \
                --set-default REPLAY_SERVER_BIN ${db-backend}/bin/replay-server \
                --set-default CODETRACER_BUILD_ROOT ${codetracer}
            '';

            passthru = { inherit shim; };
            meta.mainProgram = "codetracer-zgui";
            meta.platforms = [ "aarch64-darwin" ];
          };

        # AppImage-based package for end-user distribution.
        # Wraps the pre-built AppImage with desktop integration and bundles
        # a copy of bpftrace for capabilities-based process monitoring.
        # Build with: nix build .#codetracer-appimage
        #
        # For NixOS systems, use the companion module at
        # nix/packages/codetracer-appimage/nixos-module.nix to configure
        # security.wrappers for bpftrace capabilities.
        codetracer-appimage =
          let
            appimageChannelPkgs = inputs.appimage-channel.legacyPackages.${system};
          in
          appimageChannelPkgs.callPackage ./codetracer-appimage { };

        # ------------------------------------------------------------------
        # WD2: `ct host` re-pointed at the hosting closure.
        #
        # Not a second build of the product — the SAME `codetracer` package,
        # with one environment variable changed. `postFixup` there sets
        # `CODETRACER_PREFIX` with `--set`, which overrides whatever the
        # container's environment says, so an image cannot redirect the prefix
        # by declaring `Env`. It has to be rewrapped, and rewrapping is all
        # this does.
        codetracer-host = pkgs.stdenv.mkDerivation {
          name = "codetracer-host";
          dontUnpack = true;
          nativeBuildInputs = [ pkgs.makeWrapper ];
          # COPIED, NOT SYMLINKED, and the closure is the whole reason.
          #
          # Symlinking `${codetracer}` makes this derivation REFERENCE it, and
          # `codetracer` references `runtimeDeps` — so the fat prefix this
          # milestone exists to drop comes back through the side door.
          # Measured: with symlinks, `codetracer-host`'s closure was **4.0 GiB**
          # while `hostingDeps`' own was 1.9 GiB, and the image carried
          # `binutils-wrapper` and `audit-tmpdir.sh`.
          #
          # `du` on the symlinkJoin said 529 MB and that number was worthless:
          # it measures what the links POINT AT, not the transitive closure.
          # `nix path-info -S` is the metric.
          #
          # Exactly ONE file carries the reference — `bin/ct`, the wrapper
          # script `postFixup` wrote, whose `--set CODETRACER_PREFIX` names
          # `runtimeDeps` literally. The `.ct-wrapped` ELF does not, and
          # neither do `server_index.js`, `index.js` or `ui.js`; that was
          # measured with `grep -a` over the built package rather than assumed.
          # So copying everything and replacing that one file is enough.
          installPhase = ''
            mkdir -p $out/bin
            # Everything the ENTRYPOINT context resolves by
            # `getAppDir().parentDir` has to sit beside `bin/`: `hostCommand`
            # spawns `$out/server_index.js`, and `ct` reads `$out/config`,
            # `$out/views` and the rest by the same rule.
            cp -a ${codetracer}/. $out/
            chmod -R u+w $out
            rm -f $out/bin/ct
            # THE LIBRARY PATH IS NOT OPTIONAL, and dropping it is how this
            # package shipped a `ct` that could not start.
            #
            # `.ct-wrapped` `dlopen`s openssl and friends BY SONAME — the
            # desktop `ct` wrapper carries exactly this list for that reason
            # (`postFixup`, a few hundred lines up). Re-making the wrapper from
            # scratch to repoint `CODETRACER_PREFIX` silently dropped it, and
            # the symptom is only visible when the binary actually RUNS:
            #
            #   could not load: libcrypto.so(.3|.1.1|...)
            #
            # Measured inside a container launched from the published image,
            # 2026-10-01. Everything upstream of that was green — the package
            # built, the image built, the publication imported and the substrate
            # RESOLVED it — because nothing in that chain starts `ct`.
            #
            # The comment is HERE and not among the flags: these are
            # backslash-continued lines, so a `#` between them is an argument
            # to `makeWrapper` rather than a comment.
            makeWrapper $out/bin/.ct-wrapped $out/bin/ct \
              --prefix PATH : $out/bin:${hostingDeps}/bin \
              --prefix LD_LIBRARY_PATH : ${
                pkgs.lib.makeLibraryPath [
                  pkgs.openssl
                  pkgs.sqlite
                  pkgs.pcre
                  pkgs.glib
                  pkgs.libzip
                  stdenv.cc.cc.lib
                ]
              } \
              --set CODETRACER_PREFIX ${hostingDeps}
          '';
          meta.mainProgram = "ct";
          meta.description =
            "codetracer with CODETRACER_PREFIX pointed at the hosting "
            + "closure — the replay path and the served bundle, without "
            + "Electron, Ruby, noir, wazero or ctags";
        };

        codetracer-host-image = pkgs.dockerTools.buildLayeredImage {
          name = "codetracer-host";
          tag = "latest";
          # `contents` rather than a hand-built rootfs: the layered builder
          # already computes the closure, and the closure is the point —
          # §5 of the substrate spec makes the runtime contract an image
          # reference, and what is IN it is this product's business.
          contents = [
            codetracer-host
            pkgs.bashInteractive
            pkgs.coreutils
            pkgs.cacert
            # THE TWO THE INCUS FORM NEEDS, and they are here rather than in
            # the converter because a closure is the image's to declare.
            #
            # An OCI runtime starts `Entrypoint` and hands the container a
            # configured network. An Incus container boots `/sbin/init` and
            # gets an interface with NO address — a managed bridge hands those
            # out over DHCP to a client INSIDE the container (D-S12, and
            # `isonim-platform/session/src/image.nim` carries the same pair for
            # the same reason). `ci/publish-host-image.sh` writes the init; it
            # cannot conjure the binaries, so they travel with the image and
            # both forms stay startable in their own runtime.
            pkgs.iproute2
            pkgs.dhcpcd
          ];
          config = {
            # `--bind 0.0.0.0` is the EXPLICIT choice WD1a's loopback default
            # exists to force, and inside a container it is the right one: the
            # container is its own network namespace, so binding its own
            # loopback would make the server unreachable by the substrate that
            # allocated it. D-S12 is what gives it an interface at all.
            Entrypoint = [
              "/bin/ct"
              "host"
              "--bind"
              "0.0.0.0"
            ];
            Env = [
              "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
              "PATH=/bin"
            ];
            WorkingDir = "/workspace";
          };
        };

        default = codetracer;
      }
      # Linux-only: it is a NixOS VM (Incus is a Linux daemon, and the VM
      # needs /dev/kvm). See the file's header for what it is for.
      // pkgs.lib.optionalAttrs stdenv.hostPlatform.isLinux {
        codetracer-incus-vm = import ./incus-vm.nix { inherit pkgs; };
      }
      # The pinned Agent Harbor inputs of the CTF-M13 suites, which
      # `scripts/ah-test-inputs.sh` builds for `just test-tui` and
      # `just test-gpui-shell` (x86_64-linux only, as the tarballs are).
      // pkgs.lib.optionalAttrs (system == "x86_64-linux") (import ../ah-test-kit.nix { inherit pkgs; });
    in
    {
      packages = exportForSystem allPackages;
    };
}
