# Shared base for `devShells.ci` and `devShells.default`. Returns an
# attrset `{ packages, shellHook }` containing everything CI needs to
# build `ct`, link the db-backend Rust crate, run cargo / Playwright
# tests, and exercise the recorders covered by today's CI lanes.
#
# `main.nix` consumes this attrset and adds developer-only extras
# (codex-acp, the agent-toolchain, LSPs, AppImage tooling, the
# Reprobuild + Python-recorder venv setup, etc.). Keep dev-only items
# OUT of this file — they bloat CI runner disk + wall time without
# any test ever exercising them.
{
  pkgs,
  inputs,
  inputs',
  self',
}:
let
  ourPkgs = self'.packages;

  # The Python interpreter, read from the repo that owns it: ../python.nix
  # forwards `codetracer-python-recorder`'s own `.python-version` declaration
  # through the flake input. Nothing in this file may name a Python version.
  pythonEnv = import ../python.nix { inherit pkgs inputs; };

  toolchainsPkgs = inputs'."codetracer-toolchains".packages;
  runquotaPkgs = inputs'.runquota.packages;
  reprobuildPkgs = inputs'.reprobuild.packages;

  # ONE EMSCRIPTEN FOR BOTH BUILD PATHS (codetracer-pm 944e1823). build-once's
  # `frontend-wasm-panes` action links the WebAssembly core with the `emcc`
  # codetracer's `uses: "emcc >=0"` provisions: reprobuild's stdlib package,
  # `nixpkgs#emscripten` at reprobuild's CanonicalNixpkgsRev. This shell's
  # `emcc` (`just build-wasm-panes`, every hand-run `ci/lib/web-core-build.sh`)
  # came from this flake's nixpkgs, a different Emscripten (4.0.12 against
  # 4.0.21), so a core that passed every dev-shell check failed in Electron.
  # The shell now takes Emscripten from the very nixpkgs revision the pinned
  # reprobuild names, read from its source, so the two cannot drift apart;
  # `ci/test/emscripten-agreement-test.sh` checks the built core against it.
  canonicalNixpkgs =
    let
      pinFile = builtins.readFile "${inputs.reprobuild}/libs/repro_dsl_stdlib/src/repro_dsl_stdlib/nixpkgs_pin.nim";
      field = name: builtins.head (builtins.match ".*${name}\\* = \"([^\"]+)\".*" pinFile);
    in
    import (builtins.fetchTarball {
      url = "https://github.com/NixOS/nixpkgs/archive/${field "CanonicalNixpkgsRev"}.tar.gz";
      sha256 = field "CanonicalNixpkgsNarHash";
    }) { inherit (pkgs.stdenv.hostPlatform) system; };

  # The recorder's Cargo.toml uses ../../codetracer-trace-format path
  # dependencies. Materialise all three locked repositories in that exact
  # relative layout; using the recorder's inner source directory by itself
  # makes Cargo escape the Nix build directory and look under /.
  pythonRecorderSource = pkgs.runCommand "codetracer-python-recorder-layout" { } ''
    mkdir -p "$out/codetracer-python-recorder"
    cp -R \
      ${inputs."codetracer-python-recorder"}/codetracer-python-recorder \
      "$out/codetracer-python-recorder/codetracer-python-recorder"
    cp -R ${inputs.codetracer-trace-format} "$out/codetracer-trace-format"
    cp -R ${inputs.codetracer-trace-format-nim} "$out/codetracer-trace-format-nim"
  '';

  # Built by the recorder repo for the interpreter IT declares. This used to
  # be `mkCodetracerPackages pkgs pkgs.python312` — this repo asserting a
  # version at the repo that owns the ABI, which is the inversion that let the
  # two drift. `mkCodetracerPackagesDefault` takes no interpreter argument, so
  # there is nothing here left to disagree with.
  upstreamPythonRecorderPkg = pythonEnv.recorderPackages.codetracer-python-recorder;
  pythonRecorderPkg = upstreamPythonRecorderPkg.overrideAttrs (old: {
    src = pythonRecorderSource;
    sourceRoot = "codetracer-python-recorder-layout/codetracer-python-recorder/codetracer-python-recorder";
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ ourPkgs.nim-codetracer ];
    propagatedBuildInputs = (old.propagatedBuildInputs or [ ]) ++ [ pythonEnv.pythonPackages.black ];

    # writer_nim normally asks nimble to fetch these dependencies. Nix builds
    # are network-isolated, so supply both from flake inputs: the standalone
    # `results` package that trace-format-nim requires, and the nim-stew
    # gitlink revision for its `stew/*` imports. `${inputs.nim-stew}/stew` is
    # deliberately NOT on the path: it would expose stew's older
    # `stew/results.nim` as a second `results` module, whose `unsafeError`
    # does not compile on the writer's `Result[void, E]` values under
    # upstream Nim 2.2 (see `nim-results` in `flake.nix`).
    CODETRACER_TRACE_FORMAT_NIM_SKIP_NIMBLE_INSTALL = "1";
    CODETRACER_TRACE_FORMAT_NIM_EXTRA_PATHS = "${inputs.nim-results}:${inputs.nim-stew}";

    # The recorder's own package links a PREBUILT Nim writer archive
    # (`CODETRACER_TRACE_WRITER_NIM_PREBUILT`), built from the recorder flake's
    # OWN `codetracer-trace-format-nim` input. This override compiles the Rust
    # from OUR trace-format pair (`pythonRecorderSource`), so that archive is
    # the other half of a different pair: when our lock moved past it, the
    # Rust called `trace_writer_mark_current_call_as_entry` and the archive did
    # not define it, and the dev shell did not build (codetracer-pm
    # issues/2026-11-05-codetracer-dev-shell-links-the-python-recorder-
    # against-an-older-trace-writer-ffi.md). Unset, `build.rs` compiles the
    # writer from the layout's `codetracer-trace-format-nim` with the Nim and
    # paths supplied above, so both halves come from our lock. It is unset in
    # the build rather than set to null here: a null attribute is exported as
    # an empty string, which `build.rs` reads as set.
    postPatch = (old.postPatch or "") + ''
      unset CODETRACER_TRACE_WRITER_NIM_PREBUILT
    '';
  });
  pythonWithRecorder = pythonEnv.package.withPackages (ps: [
    ps.black
    ps.pytest
    pythonRecorderPkg
  ]);

  # Rust toolchain matches main.nix exactly: native build + wasm32-{
  # unknown-unknown, unknown-emscripten, wasip1 } targets needed by
  # ct, db-backend, the browser replay bundle and the MCR emulator
  # test programs.
  fenixPkgs = inputs.fenix.packages.${pkgs.system};
  rustToolchain = fenixPkgs.combine [
    fenixPkgs.stable.cargo
    fenixPkgs.stable.clippy
    fenixPkgs.stable.rust-src
    fenixPkgs.stable.rustc
    fenixPkgs.stable.rustfmt
    fenixPkgs.targets.wasm32-unknown-unknown.stable.rust-std
    fenixPkgs.targets.wasm32-unknown-emscripten.stable.rust-std
    fenixPkgs.targets.wasm32-wasip1.stable.rust-std
    fenixPkgs.targets.x86_64-unknown-linux-gnu.stable.rust-std
  ];

  # FONTS FOR THE HEADLESS BROWSER, and this is a correctness input rather
  # than a cosmetic one.
  #
  # `playwright-driver.browsers` ships Chromium and nothing that tells it where
  # a font lives. On a nix runner there is no /etc/fonts and no system font
  # directory, so fontconfig matches NOTHING, Chromium lays out every string
  # with zero glyphs, and `element.innerText` — which is defined over the
  # RENDERED text and not over the DOM — comes back empty for a page whose
  # markup is perfectly correct.
  #
  # That is not a hypothetical. `ci/test/web-renderer-mounts.sh` measured a
  # Noir Studio bundle whose DOM was byte-identical to the one that renders
  # correctly on a developer's machine (2337 bytes of markup, 46 elements, the
  # renderer's own `.welcome-screen-root`, five start options, both panels) and
  # reported `only 0 characters of text are on screen`, because the runner's
  # browser could not draw a single letter. The screenshot it saved shows the
  # welcome screen's boxes with every label missing.
  #
  # Two Latin families are enough for a UI check and cost ~10 MB; `noto-fonts`
  # is deliberately not here (hundreds of MB for coverage no gate asserts).
  # DejaVu supplies the serif/sans/mono generics, Liberation the Arial /
  # Times / Courier metric aliases that web CSS asks for by name.
  fontPackages = [
    pkgs.dejavu_fonts
    pkgs.liberation_ttf
  ];
  fontsConf = pkgs.makeFontsConf { fontDirectories = fontPackages; };

  # Runs a shellHook body with its STDOUT sent to stderr.
  #
  # `nix develop --command <cmd>` writes the hook's stdout and <cmd>'s stdout
  # to the same stream, so a caller that captures `$(nix develop … --command
  # …)` reads every progress line the hook printed as part of the command's
  # answer. That is not hypothetical: "  workspace: detected (…)" and the
  # tree-sitter-nim helper's "src/parser.c is up to date" were prepended to
  # CODETRACER_REPO_ROOT_PATH in ci/test/dev-shell-writes-nothing-elsewhere-test.sh
  # (codetracer-pm issues/2026-10-22-codetracer-dev-shell-hook-writes-
  # diagnostics-to-stdout.md). A hook has no output of its own -- only
  # exports and diagnostics -- so the whole body goes to stderr, and the
  # helpers and sourced scripts it runs (detect-siblings.sh, the git-hook
  # installer, pip, the tree-sitter helper) are covered without each of them
  # having to remember a `>&2`.
  #
  # A `{ …; }` group, not a subshell: the body's exports, functions and
  # PATH edits must still land in the shell the user gets. A `$(…)` inside the
  # body is unaffected -- command substitution gives its command a stdout of
  # its own.
  hookOnStderr = body: ''
    {
    ${body}
    } >&2
  '';
in
with pkgs;
{
  packages = [
    # Source control + scripting basics every step touches.
    git
    # examples/recordings (codetracer-example-recordings) stores its rr
    # traces in Git LFS: without git-lfs on PATH, a checkout of the submodule
    # and every `git status` over it fail ("git-lfs: command not found").
    git-lfs
    coreutils
    gnugrep
    gawk
    wget
    ripgrep
    killall
    bashInteractive
    which
    procps

    # The shells `ct completion <shell>` writes scripts for, and
    # bash-completion's loader: src/tests/cli/cs_m8d_ct_completion_test.nim
    # (lane `cli-record`) completes `ct` in each of them on a
    # pseudo-terminal, and fails when one is missing rather than skipping.
    # The loader is found through XDG_DATA_DIRS, which this shell fills
    # from its packages' `share/`.
    zsh
    fish
    bash-completion

    # direnv is a hard build dependency, not a developer convenience:
    # src/db-backend/build.rs shells out to `direnv exec <recorder-root>
    # bash ct_emulator/build_native_api.sh` to materialise the generated
    # C sources before the Rust build, and scripts/build-siblings.sh
    # builds every sibling repo through `direnv exec` so each one gets
    # its own flake's toolchain. The lint-rust CI job also runs
    # `nix develop ... -c direnv allow <recorder>`.
    #
    # It was never declared here, so those calls only ever worked by
    # accident, when the self-hosted runner happened to leak a direnv
    # from its ambient PATH. Once that stopped, lint-rust died with
    # `direnv: not found` / exit 127 (observed in run 30726348404, where
    # `Setup dev env` had otherwise succeeded in every job) — and because
    # test-non-gui and every build job used to declare `needs: lint-rust`,
    # that single missing binary silently skipped the entire test suite.
    direnv

    # ssh-keygen makes the signing keys the ct-test certificate suites sign
    # with (`certificate_issuance_test.generateSigningKey`). Undeclared, it
    # came from the runner: a NixOS host's own binary passed, and a stock
    # Ubuntu GARM slot's /usr/bin/ssh-keygen loaded this shell's OpenSSL
    # through LD_LIBRARY_PATH and died on `GLIBC_2.38' not found`, so the
    # lane's verdict was a property of which runner picked it up.
    openssh

    # jq parses the `needs` payload in ci/verdict/required-jobs.sh. That
    # gate runs on a stock GitHub-hosted runner (where jq is preinstalled)
    # precisely so it does not depend on this shell — but `ci/lint/bash.sh`
    # lints ci/**/*.sh from in here, and anyone reproducing a CI script
    # locally does so from in here too. Declaring it keeps this shell able
    # to run the repo's own CI scripts, which is the whole point of the
    # exercise that added direnv above.
    jq

    # C/C++ + linkers used by nim's gcc backend, and Rust crates
    # with native dependencies. CMake/Ninja/GTest/Catch2 are exercised by
    # `just test-ct-providers`' real C/C++ provider fixtures.
    gcc
    clang
    binutils
    cmake
    ninja
    pkg-config
    gtest.dev
    catch2_3

    # Rust toolchain (see `rustToolchain` above) + nextest runner.
    rustToolchain
    cargo-nextest

    # Wasm toolchain: emscripten for wasm32-unknown-emscripten, llvm /
    # binaryen / wasm-pack for the browser-replay bundle. Emscripten is
    # build-once's (see `canonicalNixpkgs` above).
    canonicalNixpkgs.emscripten
    binaryen
    wasm-pack
    llvm
    llvmPackages_21.clang-unwrapped

    # Capnp serialisation (db-backend FFI + recorder writers).
    capnproto

    # ── Nim: the fork is the compiler, nixpkgs Nim is the tool bag ──
    #
    # `ourPkgs.nim-fork` is the metacraft-labs/nim fork (Nim 2.3.1 devel,
    # branch `codetracer`) — see the long note beside its definition in
    # `nix/packages/default.nix` for what it carries and why the pin is
    # reached through `reprobuild` rather than re-declared here. The one
    # sentence version: it fixes std/unittest so a failing `check` inside a
    # HELPER PROC fails its test (codetracer issue #643), and every Nim test
    # lane in this repo is std/unittest driven through a bare `nim` off PATH
    # (`ci/lib/run-nim-test-lane.sh` builds `nim c` / `nim js` command
    # vectors, it does not go through reprobuild's tool provisioning).
    #
    # ORDER IS LOAD-BEARING, so do not sort this list. `mkShell` composes
    # $PATH in package order, so the FIRST entry that ships a given binary
    # wins. `nim-fork` therefore supplies `nim`, `nimpretty` and `nim-gdb`
    # (its `bin/` holds exactly those three), and
    # `nim-codetracer` — kept immediately below — supplies everything the
    # fork derivation does not put on PATH: `nimsuggest` (ci/lint/nim.sh,
    # ci/test/nimsuggest-check.sh, and the editor LSP path), `nim2`,
    # `nimgrep`, `testament` and `nim_dbg`.
    #
    # `nimpretty` deliberately comes from the fork too, and for the same
    # reason the compiler does: a formatter rewrites sources IN PLACE, so one
    # whose parser is a different program from the compiler's parser can
    # mangle code the compiler accepts. No script in this repo invokes
    # `nimpretty` today — it is reached by hand and by editors — which is
    # exactly why the pairing should be right by construction rather than by
    # a reviewer noticing. The fork builds its own `nimpretty` from the same
    # lexer/parser/layouter sources as its `nim`, so there is no skew to
    # notice.
    #
    # The fork also builds a trace-enabled `nimsuggest`, but it is installed
    # under `libexec/`, off PATH: it crashes under this repo's root
    # `config.nims` (the failure ci/test/nimsuggest-check.sh documents), so it
    # must not replace the stock nimsuggest that lint and the editors use. The
    # shellHook below points `CODETRACER_NIMSUGGEST` at it for the PLAT-65
    # real-stack suites, the only consumers of its `traceExpand` /
    # `tracestatic` queries. `nimsuggest`, `nim2`, `nimgrep`, `testament` and
    # `nim_dbg` still come from `nim-codetracer`: release Nim 2.2.8 as the
    # toolchains build it (nixpkgs' recipe plus their excpt-cstring and
    # goto-exceptions-exit-procs patches).
    ourPkgs.nim-fork
    ourPkgs.nim-codetracer
    # nimble from the toolchains, NOT the `nimble` this `with pkgs;` scope
    # would resolve to (nixpkgs' own). A git hook or `git bisect run` exports
    # GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, GIT_PREFIX and GIT_EXEC_PATH,
    # and git reads GIT_DIR before the working directory, so nixpkgs' nimble
    # records the exported repository's revision in the `nimblemeta.json` of
    # a package it installs from its own directory; a second install of the
    # same pinned version then lands under a different checksum, and the
    # compiler refuses the duplicate. The toolchains build carries
    # nimble-scrub-git-env.patch, which clears those variables when nimble
    # starts. ci/test/dev-shell-nimble-test.sh holds this.
    toolchainsPkgs.nimble

    # Build runner (Linux only — `mkOptionals` below).
    just

    # tree-sitter CLI, for the `libs/tree-sitter-nim/src/parser.c` regen in
    # the shellHook below. BUILD-CRITICAL, not developer convenience: that
    # file is `.gitignore`d in the submodule and generated from `grammar.js`,
    # and `src/db-backend`'s `tree-sitter-nim` path dependency compiles it
    # directly (`bindings/rust/build.rs` does not generate it). Without the
    # CLI here the regen falls back to an `npm install tree-sitter-cli` over
    # the network. It used to live in main.nix's dev-only package tail, which
    # is precisely why `devShells.ci` could not run the regen.
    tree-sitter

    # Frontend: webpack bundle + Electron host + Yarn package mgmt.
    nodejs_22
    nodePackages.webpack-cli
    corepack
    yarn
    yarn2nix
    electron

    # Runtime libraries that get -l'd by Nim / Rust crates at link
    # time inside the build's hermetic action environment.
    sqlite
    pcre
    glib
    libelf
    openssl
    libzip
    zstd
    curl

    # Linting / Python build-deps used by both lint lanes and the
    # node-module install step (lzma-native needs distutils on
    # Linux/ARM).
    #
    # These MUST come from `pythonEnv.pythonPackages`, not from
    # `pkgs.python3Packages`. A `buildPythonPackage` propagates the
    # interpreter it was built for, so the `pkgs.python3Packages` forms put
    # nixpkgs' DEFAULT python (3.13 on the current pin) into this shell —
    # and, sitting above `pythonWithRecorder` in this list, ahead of the
    # pinned 3.12 in the PATH search. `main.nix`'s venv setup then picked it
    # up, producing a 3.13 venv that could not load the recorder's
    # `cpython-312` extension. See ../python.nix.
    #
    # `pythonWithRecorder` MUST stay ahead of them. Taking them from
    # `pythonEnv.pythonPackages` settles the version, but they still propagate
    # the bare pinned interpreter, which has no recorder. Ahead of the env on
    # PATH, that same-version interpreter is the `python3` a shell without the
    # venv runs. In `devShells.default`, whose PYTHONPATH then held only 3.13
    # paths (see `binariesOnly` in ../python.nix), `ct record x.py` died with
    #
    #   cannot import codetracer_python_recorder: ModuleNotFoundError
    #
    # (`devShells.ci` masked it: its PYTHONPATH names this env.)
    # `scripts/test-python-version-alignment.sh` (I) fails if it wins again.
    pythonWithRecorder
    pythonEnv.pythonPackages.flake8
    pythonEnv.pythonPackages.distutils
    shellcheck

    # Attic cache push + GitHub CLI + AWS artifact upload — used by
    # several CI steps (attic push at the end of a successful nix
    # build, gh for dispatch/observe, awscli2 for artifact storage).
    # awscli2 is built for nixpkgs' default Python, not the pin, so only its
    # executables go on PATH; see `binariesOnly` in ../python.nix.
    attic-client
    gh
    (pythonEnv.binariesOnly "awscli2-bin" [ awscli2 ])

    # Cloudflare Pages deploy. ONE wrangler, TWO Pages projects — `dev` and
    # `stable` each grew this entry independently, with the same package and
    # different rationales; both consumers are live, so the entry is kept once
    # and both are recorded here.
    #
    #   * `web-codetracer` — `wrangler pages deploy` publishes the
    #     browser-replay bundle (browser-replay/dist) on merges to `cloud`.
    #     See .github/workflows/deploy-web-codetracer.yml.
    #   * `get.codetracer.com` — publishes the installer site built by
    #     get/build-get.sh. See .github/workflows/deploy-get.yml.
    #
    # We do NOT preinstall node/npx on the eph-* runners; wrangler is pinned by
    # flake.lock and every deploy command runs inside `nix develop .#ci`
    # (never an ad-hoc npx / `nix run nixpkgs#wrangler`), mirroring the proven
    # metacraft-labs/web-site pattern. (nixpkgs pin: wrangler 4.x.)
    wrangler

    # Playwright (M5 lane + codetracer's own TS e2e suite).
    playwright-driver.browsers
    playwright

    # ...and something for it to render text WITH. See `fontsConf` above:
    # without these the browser is present, starts, loads the page, builds the
    # DOM, and draws no letters.
    fontconfig
  ]
  ++ fontPackages
  ++ [

    # Recorders whose runtime compiler IS exercised today by the
    # CI lanes that ship in this repo. Add new ones here as they
    # come online; keep the dev-only lang compilers in main.nix.
    ourPkgs.noir # codetracer-noir-recorder runtime
    ourPkgs.circom # codetracer-circom-recorder runtime
    ourPkgs.cargo-stylus # M28 (Stylus three-way parity)
    ourPkgs.wazero # wasm + Stylus replay recorder (origin and flow tests)
    foundry # M28: cast / forge / anvil
    solc # codetracer-evm-recorder compiles Solidity (the Solidity scenarios record with it)

    # Reprobuild MVP CLI — `just build-once`'s scripts/build-once.sh
    # invokes `repro` on Linux as a hard requirement. Sibling/public
    # flakes expose the same binaries developers run locally, so the
    # ci and default shells materialise identical reprobuild closures.
    runquotaPkgs.runquota
    reprobuildPkgs.reprobuild
    toolchainsPkgs.go-default # Go programs in record/replay tests
  ]
  ++ pkgs.lib.optionals (!stdenv.isDarwin) [
    # ctRemote is the codetracer remote replay helper used by some
    # CI lanes' integration tests. Not currently packaged for
    # Darwin shells.
    ourPkgs.ctRemote

    # gdb, for the backtrace in an engine stall's dump
    # (src/frontend/viewmodel/backend/engine_stall_dump.nim: a
    # `replay-server` that stops answering is attached with
    # `gdb -batch -ex "thread apply all bt"` before it is torn down). It
    # adds nothing to the closure: this gdb is already in it, as the
    # debugger the nixpkgs Nim wrapper (`nim-wrapper-2.2.4`) references for
    # its `nim-gdb`. It was only off PATH, so
    # CI's dumps read "(eu-stack is not on PATH)" where the backtrace goes.
    gdb

    # glibc_multi resolves -m32 builds that Nim's csources still
    # produces in some configurations.
    glibc_multi

    # The zgui front-end's shim (`just build-zgui` builds isonim-zgui's
    # `zgui-nim-shim` from the sibling checkout, with this shell's compiler
    # and C library): zgui's Wayland platform links libxkbcommon and
    # libwayland-client, found through pkg-config.
    libxkbcommon
    wayland

    # Headless display stack for Playwright / WDIO / Xephyr-based
    # multi-window e2e tests.
    xvfb-run
    xorg.xorgserver
    xdotool

    # PLAT-37 — THE GPUI WINDOW LANE. `ci/test/plat37-window-frame.sh`
    # opens a real `codetracer-gpui` window on a real compositor and reads
    # the pixels back, and the four packages below are the whole of what
    # that needs. Each is here for a reason that was MEASURED rather than
    # assumed, so none of them is a "might as well":
    #
    #   sway + wayland-utils  headless **sway** is the only compositor GPUI
    #                         has been observed to render under here.
    #                         `weston --backend=headless-backend.so`
    #                         advertises no `wl_seat` and GPUI's Wayland
    #                         client unwraps that `None`
    #                         (gpui_linux/src/linux/wayland/client.rs), so
    #                         every GPUI process dies at startup under it;
    #                         `isonim-gpui/scripts/wayland-run-test.sh`
    #                         refuses it by name. Xvfb — which is already
    #                         above — cannot substitute either, but NOT for
    #                         the reason this comment carried until
    #                         2026-09-22. It said Xvfb *"has no DRI3, so wgpu
    #                         never gets a surface and the window reaches
    #                         `IsViewable` and paints nothing"*. Re-measured
    #                         with the windowed shim: **it paints** — the X
    #                         framebuffer goes from 3.7e-05 non-NUL with no
    #                         client to 0.62 with `codetracer-gpui` running,
    #                         and the frame is the whole front-end. The
    #                         `libEGL DRI3` warning is still printed; wgpu
    #                         falls back to a software Vulkan device. What
    #                         Xvfb cannot do is be CAPTURED here: `grim`
    #                         speaks a Wayland protocol that does not exist
    #                         on an X display, and this shell's `ffmpeg` has
    #                         no `x11grab`. `wayland-info` is what that
    #                         script uses to assert `wl_seat` and
    #                         `zwlr_screencopy_manager_v1` are advertised
    #                         BEFORE it runs anything.
    #   grim                  the `zwlr_screencopy_manager_v1` client that
    #                         reads the output back.
    #                         `isonim-gpui/scripts/wayland-capture-frame.sh`
    #                         runs `grim -t ppm`. NOT GuiAssert's
    #                         `capture.recordScreen`, which records VIDEO
    #                         (`wf-recorder`, stopped by SIGINT) and would
    #                         need a decode pass to get a frame back.
    #   ffmpeg                GuiAssert's `decodeGray` shells out to
    #                         `ffprobe` then `ffmpeg -f rawvideo -pix_fmt
    #                         gray`, which is what lets it read `grim`'s
    #                         binary PPM without GuiAssert learning a
    #                         format. `ffmpeg` and not `ffmpeg-full`: the
    #                         pnm decoder is in the default build, and the
    #                         extra codecs buy this lane nothing.
    #   tesseract             GuiAssert's `runOcr` shells out to it for the
    #                         OCR join. Its `flake.nix` pins nixpkgs
    #                         `b6018f87` and names NO version string for
    #                         either binary, so an OCR figure is only
    #                         meaningful with a nixpkgs rev beside it —
    #                         which is why the lane prints the resolved
    #                         `tesseract --version` into its manifest
    #                         rather than quoting a version from anywhere.
    #
    # THIS IS A DECLARED CROSS-REPO EDGE, not a discovered one. The suite
    # imports `gui_assert` from the workspace sibling `../GuiAssert/src`
    # (its own `config.nims` convention), and GuiAssert is NOT a build
    # dependency of `codetracer` — nothing else in this tree imports it.
    # The edge buys four pure-over-a-file entry points (`decodeGray`,
    # `computeSsim`, `edgeChangeRatio`, `runOcr`) and costs this lane a
    # sibling checkout, which `ci/test/plat37-window-frame.sh` refuses by
    # name when it is absent rather than skipping.
    sway
    wayland-utils
    grim
    ffmpeg
    tesseract

    # PLAT-38 — THE KEY LANE. `ci/test/plat38-keystroke.sh` sends a REAL key
    # into a focused `codetracer-gpui` window and reads the Rust-side element
    # store back, and `wtype` is the whole difference between that and a
    # synthesised call into `gpui_dispatch_event` (which would test the
    # binding against itself — PLAT-38's gate says so in as many words).
    #
    # `wtype` is a Wayland client speaking `zwp_virtual_keyboard_manager_v1`.
    # wlroots — and therefore the `sway` above — implements it, so the
    # keyboard it creates is attached to the compositor's own `wl_seat` and
    # its keys are routed to the focused surface exactly as a physical
    # keyboard's would be.
    #
    # `ydotool` is deliberately NOT here and is not an alternative: it
    # injects through `uinput`, which needs a privileged daemon and a device
    # node a CI container does not have — and a key that never reached the
    # compositor would be a different experiment wearing the same name.
    #
    # A MEASURED USAGE NOTE, because it cost an afternoon and is invisible:
    # a `wtype` invocation with no leading `-s <ms>` sends its keystroke
    # before the compositor has processed the new virtual keyboard's keymap,
    # and the key is LOST — silently, with `wtype` exiting 0. Every
    # invocation in this repo's lanes leads with `-s`.
    wtype
  ]
  ++ pkgs.lib.optionals stdenv.isDarwin [
    # `setsid`, and nothing else from util-linux. The `ct host` end-to-end
    # suites (src/tests/ct_host/ct_host_harness.nim `startHost`, and
    # src/tests/ct_host_manifest/) start the server as
    # `/usr/bin/env setsid bash -c ...`, so that stopping its session stops
    # the node index it starts. Linux hosts ship `setsid` in util-linux;
    # macOS has none, so on macOS `env` exited 127, `ct host` never ran, and
    # every case failed with "printed no CODETRACER_HOST_URL". nixpkgs builds
    # util-linux's `setsid` for darwin (it calls setsid(2), which macOS has).
    # Only that one binary is exposed: util-linux's `kill`, `getopt`,
    # `script`, `hexdump`, `column`, ... would otherwise shadow the macOS
    # tools of the same names for every command run in this shell.
    (pkgs.runCommand "setsid-${pkgs.util-linux.version}" { } ''
      mkdir -p "$out/bin"
      ln -s ${pkgs.util-linux.bin}/bin/setsid "$out/bin/setsid"
    '')
  ];

  # Build-critical environment exports only. Developer convenience
  # (pre-commit install, Python-recorder venv setup, workspace +
  # sibling-repo detection, reprobuild ASP solver paths) lives in
  # main.nix's shellHook.
  shellHook = hookOnStderr ''
    # NAMED, so that this shell can be told from a run outside it without
    # reading what it is supposed to provide. devShells.default and
    # devShells.ci both compose this hook.
    # `scripts/test-python-version-alignment.sh` fails a shell carrying this
    # marker when its CODETRACER_PYTHON_* exports are missing, and reports `n/a`
    # without it. IN_NIX_SHELL cannot say this: it is also set in `.#lint`,
    # `.#pre-commit` and every unrelated Nix shell, none of which export them.
    # Nor can CODETRACER_REPO_ROOT_PATH: the env.sh / env.ps1 DIY lanes set it
    # with no such exports, and it is unset in a shell entered outside a
    # checkout, which still has them.
    export CT_DEV_SHELL=1

    # The trace-enabled nimsuggest the PLAT-65 real-stack suites
    # (tui/tests/real_terminal/test_plat65_nim_tracing_pty.nim,
    # gpui/tests/test_plat65_gpui_nim_tracing.nim) drive. They skip with
    # `MISSING-PREREQ SKIP` when this is unset. The PATH nimsuggest is the
    # stock one, which has no trace queries.
    export CODETRACER_NIMSUGGEST="${ourPkgs.nim-fork}/libexec/nimsuggest"

    # A STOCK Nim compiler, nixpkgs' at this flake's pin: the scenarios that
    # record a Nim program the way a user without CodeTracer's fork would
    # (`record-program { nim: stock }`; its C carries `#line` directives and
    # no source map) record with it. The fork on PATH is not one.
    export GENC_STOCK_NIM="${pkgs.nim}/bin/nim"

    # PLAT-37 — THE GPUI RUNTIME LIBRARY PATH, exported under its OWN name
    # rather than prepended to `LD_LIBRARY_PATH`.
    #
    # A shim built with `--features gpui-backend` is a 544 MB cdylib whose
    # `ldd` closure is EIGHT entries where the feature-less one's is FOUR
    # (re-measured 2026-09-22 from the artefacts themselves, which is the
    # reading `build/plat37/shim/<config>/ldd.txt` records and the gate
    # asserts). **The four that appear are `libxcb.so.1`,
    # `libxkbcommon.so.0`, `libxkbcommon-x11.so.0` and `libm.so.6`** — an
    # earlier spelling of this comment named only the two xkbcommon entries
    # and was wrong about the set while right about the count, which is
    # exactly the kind of figure that survives because nothing re-takes it.
    #
    # EIGHT IS THE READING WITH NOTHING ON `LD_LIBRARY_PATH`, and three of the
    # eight say `not found` there. With this variable prepended the same file
    # reports ELEVEN, because a resolved `libxcb.so.1` pulls in `libXau.so.6`,
    # `libXdmcp.so.6` and `libxcb-xkb.so.1` behind it and `ldd` cannot recurse
    # through a library it did not find. Two true numbers for one artefact, so
    # the condition is stated wherever either is quoted.
    #
    # Everything wgpu and GPUI reach for after that (`libGL`, the Vulkan
    # loader, `libwayland-client`) is `dlopen`ed at run time and so never
    # shows up in `ldd` at all. Without them the front-end fails at START with
    # `could not load: …/libgpui_nim_shim.so`, which names the shim and not the
    # library that is actually missing.
    #
    # WHY NOT `LD_LIBRARY_PATH` DIRECTLY. That variable is consulted by every
    # process this shell starts — `cargo`, `node`, Electron, the recorders'
    # own loaders — and putting a GL / Vulkan / Wayland stack in front of all
    # of them to serve one lane is how an unrelated test starts resolving a
    # different `libGL`. The processes that need it prepend it themselves: the
    # window captures and probes under `ci/test/` (`plat37-window-frame.sh`,
    # `plat38-keystroke.sh`, the `*-window.sh` scripts, through
    # `ci/lib/gpui-window-capture.sh` too), the GPUI test suites for the
    # `codetracer-gpui` they start (`src/frontend/gpui/tests/gpui_child_env.nim`),
    # and the Nim test lanes whose suites load the shim in-process
    # (`test_lane_run_library_path` in `ci/lib/test-lane-files.sh`).
    # LINUX ONLY, and the guard is not cosmetic: every package in this list
    # is a Linux graphics library. `pkgs.wayland`, `pkgs.mesa`,
    # `pkgs.libglvnd`, `pkgs.vulkan-loader` and the `xorg.*` set all declare
    # `meta.platforms` that exclude `aarch64-darwin`, and `makeLibraryPath`
    # forces each one's `outPath`. Ungated, that made the **whole dev shell
    # fail to evaluate on macOS** —
    #
    #   error: Package 'wayland-1.24.0' ... is not available on the requested
    #     hostPlatform: hostPlatform.system = "aarch64-darwin"
    #
    # — which takes out every lane a macOS developer can run, not just the
    # GPUI ones: `just test-vm-native`, `just test-vm-js` and `just
    # build-once` all start with `nix develop`. Every consumer
    # named above treats it as optional, and the shim needs none of these
    # libraries on Darwin, so leaving it unset there loses nothing.
    ${pkgs.lib.optionalString (!stdenv.isDarwin) ''
      export CODETRACER_GPUI_RUNTIME_LIB_PATH="${
        pkgs.lib.makeLibraryPath [
          pkgs.libxkbcommon
          pkgs.libGL
          pkgs.libglvnd
          pkgs.mesa
          pkgs.vulkan-loader
          pkgs.wayland
          pkgs.fontconfig.lib
          pkgs.freetype
          pkgs.xorg.libX11
          pkgs.xorg.libxcb
          pkgs.xorg.libXcursor
          pkgs.xorg.libXi
          pkgs.xorg.libXrandr
        ]
      }"
    ''}

    # Wasm target sysroot used by build_wasm.sh + db-backend.
    export CPPFLAGS_wasm32_unknown_unknown="--target=wasm32 --sysroot=$(pwd)/src/db-backend/wasm-sysroot -isystem $(pwd)/src/db-backend/wasm-sysroot/include"
    export CFLAGS_wasm32_unknown_unknown="-I$(pwd)/src/db-backend/wasm-sysroot/include -DNDEBUG -Wbad-function-cast -Wcast-function-type -fno-builtin"

    # ROOT_PATH is the CodeTracer checkout this shell prepares, and only ever
    # that. Everything below that writes (the `node_modules` link, the
    # tree-sitter parser) or points the build somewhere (CODETRACER_BUILD_DIR,
    # CODETRACER_REPO_ROOT_PATH) is anchored to it. The checkout is the git
    # toplevel of the current directory WHEN that toplevel is a CodeTracer
    # checkout, recognised by files only this repository has at its top level.
    # Entered from anywhere else (`nix develop /path/to/codetracer` run in the
    # workspace root or a sibling repository) ROOT_PATH is empty and the
    # repository setup is skipped: the shell must write nothing into a
    # directory it does not own. A `node_modules` link planted at the workspace
    # root is found by node and tsc from every repository below it.
    # ci/test/dev-shell-writes-nothing-elsewhere-test.sh
    ROOT_PATH="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -z "$ROOT_PATH" ] \
      || [ ! -f "$ROOT_PATH/nix/shells/ci-base.nix" ] \
      || [ ! -f "$ROOT_PATH/ci/dev/should-install-git-hooks.sh" ]; then
      echo "codetracer dev shell: $PWD is not inside a CodeTracer checkout; skipping repository setup." >&2
      ROOT_PATH=""
    fi

    # tree-sitter-nim's generated parser. BUILD-CRITICAL, and it lives here --
    # in the shellHook BOTH shells compose -- rather than in main.nix's
    # dev-only tail, which is where it used to live and where `devShells.ci`
    # never reached it.
    #
    # `libs/tree-sitter-nim/.gitignore` line 2 is literally `src/parser.c`:
    # the file is generated from `grammar.js` by `tree-sitter generate` and is
    # NEVER committed. `bindings/rust/build.rs` does not generate it either --
    # it goes straight to `cc::Build::new().file(src_dir.join("parser.c"))` --
    # so `src/db-backend`'s path dependency on that crate fails on a fresh
    # checkout with a clang error naming a C file and nothing else:
    #
    #   clang: error: no such file or directory: '.../src/parser.c'
    #   clang: error: no input files
    #   error: failed to run custom build command for `tree-sitter-nim v0.1.0`
    #
    # That is what failed every arm of `launcher-recorder-e2e (desktop edge)`
    # (runs 33983224255, 33991455608). It was invisible to everyone locally
    # because the file survives in a long-lived checkout as an untracked
    # artefact once any `devShells.default` entry has generated it.
    #
    # THE GUARD IS ON `grammar.js`, NOT ON THE DIRECTORY. Lanes that check out
    # with `submodules: false` still get an EMPTY `libs/tree-sitter-nim/`
    # mount point, so a directory test passes there and the script below would
    # then exit 1 on the missing grammar -- failing every such lane at shell
    # entry. `grammar.js` present is the precise statement "the submodule is
    # really checked out, so the parser both can and must be generated".
    #
    # The work itself is delegated to the SHARED gate the non-Nix Unix and
    # Windows flows already call (non-nix-build/build_db_backend.sh,
    # setup_node_deps.sh, non-nix-build/windows/env.sh). It regenerates only
    # when `src/parser.c` is missing or older than `grammar.js`, so re-entering
    # the shell is a stat comparison, not a 42 MB rebuild. Reusing it is the
    # point: three hand-rolled `tree-sitter generate` copies already exist
    # (three powershell jobs in codetracer.yml, and nix/packages/default.nix),
    # and a fourth is how the next path gets missed.
    #
    # CT_TREE_SITTER_NIM_PARSER is the parser generated ONCE by the
    # tree-sitter-nim-parser package and substituted from the cache: the gate
    # copies it when the checkout's grammar.js is the one it was generated
    # from, rather than running `tree-sitter generate` (about 6 minutes at a
    # 7.6 GB peak on a fresh CI runner), and generates as before otherwise.
    # The package fetches its grammar at the submodule's gitlink, so it is
    # the same whether or not the flake was evaluated with submodules.
    if [ -n "$ROOT_PATH" ] && [ -f "$ROOT_PATH/libs/tree-sitter-nim/grammar.js" ]; then
      CT_TREE_SITTER_NIM_PARSER="${ourPkgs.tree-sitter-nim-parser}" \
        ROOT_DIR="$ROOT_PATH" bash "$ROOT_PATH/non-nix-build/ensure_tree_sitter_nim_parser.sh"
    fi

    # CT_LD_LIBRARY_PATH is consumed at runtime by `ct` itself
    # (passed through to child processes). gcc.cc.lib is needed by
    # better-sqlite3 (Node native module) which depends on a recent
    # libstdc++.so. zstd is required for the trace writer.
    export CT_LD_LIBRARY_PATH="${sqlite.out}/lib/:${pcre.out}/lib:${glib.out}/lib:${openssl.out}/lib:${gcc.cc.lib}/lib:${libzip.out}/lib:${zstd.out}/lib";
    export CODETRACER_LD_LIBRARY_PATH="$CT_LD_LIBRARY_PATH"

    # libpcre's directory, from this shell's pinned nixpkgs, for
    # scripts/detect-siblings.sh: the codetracer-nim sibling's bin/nim
    # dlopen()s libpcre (pcre1; Nim's std/re does not bind pcre2) and the
    # floating `nixpkgs` registry no longer carries it.
    export CT_PCRE_LIB_DIR="${pcre.out}/lib";

    # LIBRARY_PATH = compile-time -L search path. Set so the build's
    # hermetic linker steps resolve -lssl / -lcrypto / -lsqlite3 / -lpcre /
    # -lzip / -lzstd when Nim uses --dynlibOverride + --passL (the build's
    # action environment strips NIX_LDFLAGS).
    export LIBRARY_PATH="${openssl.out}/lib:${sqlite.out}/lib:${pcre.out}/lib:${libzip.out}/lib:${zlib.out}/lib:${zstd.out}/lib${
      pkgs.lib.optionalString (!stdenv.isDarwin) ":${libbpf.out}/lib:${elfutils.out}/lib"
    }''${LIBRARY_PATH:+:$LIBRARY_PATH}";

    # NO SELF-RPATH. stdenv's setup appends `-rpath $out/lib` to NIX_LDFLAGS,
    # which is right for a package build, whose libraries land in $out/lib. In
    # a dev shell $out is `<checkout>/outputs/out`, which nothing populates, so
    # every binary linked here carried a run-time search path into the
    # checkout that never exists. Measured on replay-server: RUNPATH
    # `$ORIGIN:<checkout>/outputs/out/lib` from `cargo build` in this shell,
    # against `$ORIGIN` alone from a build that does not export NIX_LDFLAGS.
    # src/db-backend/build.rs gives replay-server exactly one search path, its
    # own directory (codetracer-pm issue 2026-10-05, the 2026-10-12 addendum:
    # a produced binary carries no load path into a build directory); this is
    # the one entry the shell added behind its back. Only that flag is
    # removed; anything else in NIX_LDFLAGS stays.
    if [ -n "''${out:-}" ]; then
      NIX_LDFLAGS="''${NIX_LDFLAGS//-rpath $out\/lib/}"
      export NIX_LDFLAGS
    fi

    # C_INCLUDE_PATH so Nim's direct gcc invocations see
    # #include <bpf/libbpf.h> when the build runs its actions hermetically.
    ${pkgs.lib.optionalString (!stdenv.isDarwin) ''
      export C_INCLUDE_PATH="${libbpf}/include''${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}";
    ''}

    # C/C++ provider fixtures build real GoogleTest/Catch2/CTest projects.
    # Keep their toolchain independent from the user's profile so `just
    # test-ct-providers` works the same in `devShells.default` and
    # `devShells.ci`.
    export CT_TEST_CC="${clang}/bin/clang"
    export CT_TEST_CXX="${clang}/bin/clang++"
    export CMAKE_PREFIX_PATH="${gtest.dev}:${catch2_3}''${CMAKE_PREFIX_PATH:+:$CMAKE_PREFIX_PATH}"

    # Frontend node_modules: bundled via Nix so the build picks them up
    # deterministically. The symlink is recreated every shell entry
    # so a stale local one never wins.
    export NIX_NODE_PATH="${ourPkgs.node-modules-derivation}/bin/node_modules"
    export NODE_PATH="$NODE_PATH:$NIX_NODE_PATH"
    if [ -n "$ROOT_PATH" ]; then
      rm -rf "$ROOT_PATH/node_modules"
      ln -s "$NIX_NODE_PATH" "$ROOT_PATH/node_modules"
    fi

    # Playwright (M5 + codetracer's own TS e2e).
    export PLAYWRIGHT_BROWSERS_PATH=${pkgs.playwright-driver.browsers}
    export PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS=true

    # The font path for that browser. Only Linux reads it — macOS Chromium
    # goes through CoreText and has the system's fonts either way, which is
    # exactly why a check that passes on a laptop failed on a runner.
    # Respect an existing FONTCONFIG_FILE (NixOS sets one) rather than
    # overriding a host configuration that already works.
    export FONTCONFIG_FILE="''${FONTCONFIG_FILE:-${fontsConf}}"

    # Active build output directory: the reprobuild build on every platform
    # (src/build-<config>-repro). CODETRACER_CONFIG (debug|release) selects
    # the configuration. We deliberately do NOT export CODETRACER_PREFIX: ct
    # and its sibling/test binaries resolve their prefix self-relatively from
    # their own location (paths.nim's getAppDir().parentDir fallback when
    # CODETRACER_PREFIX is unset), so a binary run from any build output dir
    # uses that dir's assets. CODETRACER_PREFIX stays an explicit override for
    # packaged installs. See codetracer-specs Architecture/
    # Build-Outputs-And-Path-Resolution.md.
    if [ -n "$ROOT_PATH" ]; then
      _ct_config="''${CODETRACER_CONFIG:-debug}"
      _ct_build_dir="$ROOT_PATH/src/build-''${_ct_config}-repro"
      export CODETRACER_BUILD_DIR="''${CODETRACER_BUILD_DIR:-$_ct_build_dir}"
      export CODETRACER_REPO_ROOT_PATH=$ROOT_PATH
    fi

    # Materialized Python origin-DAP tests must not depend on a runner-global
    # Python or an adjacent checkout. This absolute interpreter contains the
    # Rust-backed recorder built from the flake-locked input above.
    export CODETRACER_PYTHON_CMD="${pythonWithRecorder}/bin/python3"

    # The declared interpreter — `codetracer-python-recorder`'s own
    # `.python-version`, reached through ../python.nix — published so that
    # shell code never has to resolve `python3` from PATH (which is how
    # `.python-recorder-venv` came to be built with a different minor version
    # than the recorder's compiled extension) and never has to restate the
    # version as a literal. The recorder's own dev shell exports the same three
    # names, so a script that reads them works in either.
    #
    #   CODETRACER_PYTHON_VERSION  "3.12"       — derived from package.version
    #   CODETRACER_PYTHON_ABI_TAG  "cpython-312" — the tag a compiled
    #                                              extension module must carry
    #
    # `nix/shells/main.nix` builds the venv from CODETRACER_PYTHON_CMD, and
    # `scripts/test-python-version-alignment.sh` compares the venv, the
    # recorder's built `.so` and the recorder's `requires-python` against
    # these. Both read them; neither hardcodes a version.
    export CODETRACER_PYTHON_VERSION="${pythonEnv.version}"
    export CODETRACER_PYTHON_ABI_TAG="${pythonEnv.abiTag}"

    if [ -n "''${CODETRACER_BUILD_DIR:-}" ]; then
      export PATH=$CODETRACER_BUILD_DIR/bin:$PATH
    fi
    if [ -n "$ROOT_PATH" ]; then
      export PATH=$ROOT_PATH/node_modules/.bin/:$PATH
    fi
    export CODETRACER_DEV_TOOLS=0
    export CODETRACER_LOG_LEVEL=INFO
    # The cargo shim (reprobuild `repro-cargo-shim`, installed as
    # libexec/repro-cargo-shim/cargo beside the `repro` that ships it) records which
    # units of the target directory a build keeps live, so the daily `repro cargo gc`
    # can free the rest; without a recorded live set gc never touches a target
    # directory. reprobuild docs/cargo-gc.md.
    # Only where the shim exists (a `repro` older than the one that ships it leaves
    # the shell unchanged) and only on Linux until the shim is verified on macOS;
    # REPRO_CARGO_SHIM_DIR names the directory explicitly and opts in on any host.
    # REPRO_CARGO_RECORD=0 switches recording off at run time.
    _cargo_shim_dir="''${REPRO_CARGO_SHIM_DIR:-}"
    if [ -z "$_cargo_shim_dir" ] && [ "$(uname -s)" = Linux ]; then
      if _cargo_shim_repro="$(command -v repro 2>/dev/null)" \
         && _cargo_shim_repro="$(readlink -f "$_cargo_shim_repro" 2>/dev/null)"; then
        _cargo_shim_dir="$(dirname "$(dirname "$_cargo_shim_repro")")/libexec/repro-cargo-shim"
      fi
    fi
    if [ -x "$_cargo_shim_dir/cargo" ]; then
      export PATH="$_cargo_shim_dir:$PATH"
    fi
    unset _cargo_shim_dir _cargo_shim_repro


    # Reprobuild expects to compile the project provider + interface
    # extractor against the SAME source the `repro` binary itself was
    # built from. The flake input already follows the local sibling
    # via the `.envrc` override. `scripts/build-once.sh` calls `repro`
    # which reads these.
    export REPROBUILD_SOURCE_ROOT=${inputs.reprobuild}
    # The package catalog every `uses:` name in `repro.nim` that reprobuild's
    # stdlib no longer bundles resolves from — `shellcheck` and `sqlite3` at
    # codetracer 845e390fb2 (see the `reprobuild-packages` input in flake.nix).
    # When it is set, reprobuild consults no other location, so this is also
    # the catalog every lane of this shell agrees on — and a name it lacks
    # means the recipe does not compile in this shell, whatever a sibling
    # checkout holds. `scripts/test-reprobuild-catalog-coverage.sh` enforces
    # that the pinned catalog covers the recipe.
    export REPROBUILD_PACKAGES_ROOT=${inputs.reprobuild-packages}
    export REPROBUILD_USE_SYSTEM_HASH_LIBS=1
    export BLAKE3_PREFIX=${pkgs.libblake3}
    export RUNQUOTA_SRC=${inputs.runquota}
    export XXHASH_PREFIX=${pkgs.xxHash}
    # codetracer-trace-format-nim's recipe reads its tool paths from the
    # schema-1 manifest its `toolPathsFile` variant selects, and that repo's
    # flake publishes it. scripts/build-once.sh passes it to the reprobuild
    # build; without it the recipe's provider refuses to start.
    export CODETRACER_TRACE_FORMAT_NIM_TOOL_PATHS=${inputs'.codetracer-trace-format-nim.packages.repro-tool-paths}

    # repro's ASP solver dlopen()s libclingo by leaf name; ensure
    # the platform loader can find it. Match the flake-pinned clingo
    # so the ABI lines up with repro itself.
    ${pkgs.lib.optionalString stdenv.isDarwin ''
      export DYLD_LIBRARY_PATH="${pkgs.clingo}/lib''${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
    ''}

    # macOS: Rust links through the wrapped clang, never through `cc`.
    #
    # rustc's default linker driver on Darwin is `cc`, and in this shell `cc`
    # is the gcc-wrapper (GCC 14.3.0): `gcc` precedes `clang` in the package
    # list above, and Nim's gcc backend relies on that order. GCC's Darwin
    # driver passes `-no_compact_unwind`, so the Mach-O it links has no
    # `__TEXT,__unwind_info`, Apple's libunwind finds no unwind info, and
    # EVERY unwinding panic aborts with
    #
    #     fatal runtime error: failed to initiate panic, error 5, aborting
    #
    # A passing `#[should_panic]` or `catch_unwind` test then fails, and a
    # failing assertion prints nothing.
    #
    # The repository's `.cargo/config.toml` already names `clang` for these
    # targets, but cargo reads that file only for invocations under this
    # checkout. A crate anywhere else built in this shell -- a sibling
    # repository, or the scratch projects `ct test`'s rust-libtest provider
    # tests create under the temp directory -- linked through `cc` and
    # aborted (codetracer-pm issues/2026-11-01-darwin-dev-shell-cargo-tests-
    # abort-on-any-unwinding-panic.md). The environment variable applies to
    # every cargo invocation in the shell and outranks config files
    # (https://doc.rust-lang.org/cargo/reference/config.html#targettriplelinker).
    # It names the WRAPPED clang, which supplies the SDK and libiconv paths
    # Rust's std links against. `ci/test/dev-shell-rust-unwinds-test.sh` is
    # the regression guard.
    ${pkgs.lib.optionalString stdenv.isDarwin ''
      export CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER="${clang}/bin/clang"
      export CARGO_TARGET_X86_64_APPLE_DARWIN_LINKER="${clang}/bin/clang"
    ''}
    ${pkgs.lib.optionalString stdenv.isLinux ''
      export LD_LIBRARY_PATH="${pkgs.clingo}/lib''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    ''}
  '';
}
