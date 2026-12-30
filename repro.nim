import repro_dsl_stdlib/foreign_env
import std/[os, strutils]

import repro_dsl_stdlib
# The shell actions' tools the stdlib does not define (see the `uses:` block).
when not defined(windows):
  import ./repro_support/shell_tools
when defined(linux):
  import ./repro_support/linux_shell_tools
when defined(macosx):
  import ./repro_support/darwin_shell_tools

when defined(windows):
  import "../reprobuild-packages/packages/contributions/tree-sitter-generation/repro"
  import "../reprobuild-packages/packages/contributions/rustup/repro"




const
  PublicResourceRoot = "src/public"

# Reprobuild's output root — codetracer's override of reprobuild's cargo-like
# default (see codetracer-specs Architecture/Build-Outputs-And-Path-Resolution.md
# and reprobuild-specs Standard-Configurations.md).
#
# ``src/build-<buildType>-repro`` on ALL platforms, Linux included. Reprobuild
# is the only build system; the ``-repro`` suffix dates from the retired tup
# build, whose ``src/build-debug`` variant dir the outputs had to stay out of,
# and is kept so every recorded path stays valid.
#
# ``buildType`` is a reprobuild VARIANT — a tracked solver input that is part
# of the graph cache key, unlike a runtime ``getEnv`` (which is silently
# ignored when the lowered graph is served from cache, ``providerInvocations:
# 0``). ``repro build --release`` / ``--variant buildType=release`` selects
# ``src/build-release-repro``. It is declared at module scope (not inside the
# ``config:`` block) so the top-level ``buildDebugPath`` proc below can read
# its resolved value; the ``package`` macro's ``finalizeVariants()`` resolves
# it before the build graph is emitted.
let buildType = block:
  let info = instantiationInfo(fullPaths = true)
  let s = newSourceSite(info.filename, info.line, info.column, ckDefault)
  declareVariant[string](
    defaultValue = "debug", scopeName = "buildType",
    description = "Build configuration: debug or release.",
    explicitId = "", descriptionFile = info.filename,
    descriptionLine = info.line, descriptionColumn = 0, site = s)

# Hot reload in the renderer: "on" only for `just build` (`scripts/build.sh`),
# which starts the LiveReload server the page then connects to. It is a variant
# of its own and not `buildType`, because the packages are built in the debug
# configuration too. `scripts/check-shipped-renderer.py` refuses to package a
# renderer that has it.
let hotReload = block:
  let info = instantiationInfo(fullPaths = true)
  let s = newSourceSite(info.filename, info.line, info.column, ckDefault)
  declareVariant[string](
    defaultValue = "off", scopeName = "hotReload",
    description = "Hot reload in the renderer: on or off.",
    explicitId = "", descriptionFile = info.filename,
    descriptionLine = info.line, descriptionColumn = 0, site = s)

proc hotReloadOn(): bool =
  try: hotReload.value == "on"
  except EVariantNotResolved: false

proc resolvedBuildType(): string =
  ## The resolved ``buildType`` variant; ``debug`` if read before finalisation.
  try: buildType.value
  except EVariantNotResolved: "debug"

proc buildDebugRoot(): string =
  ## ``src/build-<buildType>-repro``. Reads the resolved ``buildType``
  ## variant; falls back to ``debug`` if read before finalisation.
  "src/build-" & resolvedBuildType() & "-repro"

proc activeBuildRoot(): string =
  ## The build output dir the dev shells name as ``CODETRACER_BUILD_DIR``, as
  ## ``nix/shells/ci-base.nix`` does: ``buildDebugRoot()`` on every platform.
  buildDebugRoot()

# Windows: extra C/linker flags so the bundled libzip C sources compile under
# MinGW UCRT (the Windows branch of the Nim C and linker flags). zlib lives at the vendored DIY path because env.ps1 does not
# yet install a system zlib; -Wno-implicit-function-declaration demotes the
# getpid/unlink/mkstemp implicit-decl errors to warnings so MinGW's import
# library can wire the names at link time.
const
  CodeTracerDevEnvInputFiles = [
    ".envrc",
    ".env",
    "flake.nix",
    "flake.lock",
    "justfile",
    "nix/pre-commit.nix",
    "nix/shells/default.nix",
    "nix/shells/main.nix",
    "nix/shells/armShell.nix",
    "node-packages/package.json",
    "node-packages/yarn.lock",
    "package.json",
    "scripts/build.sh",
    "scripts/build-once.sh",
    "scripts/detect-siblings.sh",
    "scripts/developer-setup.sh",
    "non-nix-build/env.sh",
    "non-nix-build/windows/setup-codetracer-runtime-env.sh"
  ]
  CodeTracerKnownSiblingDirs = [
    "codetracer-native-backend",
    "codetracer-native-recorder",
    "codetracer-native-test-programs",
    "codetracer-python-recorder",
    "codetracer-ruby-recorder",
    "codetracer-js-recorder",
    "codetracer-beam-recorder",
    "codetracer-elixir-recorder",
    "codetracer-shell-recorders",
    "codetracer-wasm-recorder",
    "codetracer-trace-format",
    "codetracer-trace-format-nim",
    "codetracer-visual-replay",
    "codetracer-cairo-recorder",
    "codetracer-cardano-recorder",
    "codetracer-circom-recorder",
    "codetracer-evm-recorder",
    "codetracer-flow-recorder",
    "codetracer-fuel-recorder",
    "codetracer-leo-recorder",
    "codetracer-miden-recorder",
    "codetracer-move-recorder",
    "codetracer-polkavm-recorder",
    "codetracer-solana-recorder",
    "codetracer-ton-recorder",
    "nix-blockchain-development",
    "noir",
    "runquota",
    "reprobuild"
  ]
  CodeTracerNixSiblingInputs = [
    ("codetracer-python-recorder", "codetracer-python-recorder"),
    ("codetracer-ruby-recorder", "codetracer-ruby-recorder"),
    ("codetracer-js-recorder", "codetracer-js-recorder"),
    ("codetracer-shell-recorders", "codetracer-shell-recorders"),
    ("codetracer-wasm-recorder", "wazero"),
    ("codetracer-trace-format", "codetracer-trace-format"),
    ("nix-blockchain-development", "nix-blockchain-development"),
    ("runquota", "runquota"),
    ("reprobuild", "reprobuild")
  ]
  CodeTracerRepoEnvAliases = [
    ("codetracer-native-backend", "CODETRACER_NATIVE_BACKEND_REPO_PATH"),
    # Second alias for the SAME sibling: the RR-era variable name is what
    # `just test` and check_rr_prerequisites still gate on. Keyed on
    # "codetracer-rr-backend" until now, i.e. on a directory that never
    # exists, so the dev shell never set it. The loop over this table is flat,
    # so two entries for one repo simply export both names.
    ("codetracer-native-backend", "CODETRACER_RR_BACKEND_PATH"),
    ("codetracer-native-recorder", "CODETRACER_NATIVE_RECORDER_REPO_PATH"),
    ("codetracer-native-test-programs", "CODETRACER_NATIVE_TEST_PROGRAMS_PATH"),
    ("codetracer-python-recorder", "CODETRACER_PYTHON_RECORDER_REPO_PATH"),
    ("codetracer-ruby-recorder", "CODETRACER_RUBY_RECORDER_REPO_PATH"),
    ("codetracer-js-recorder", "CODETRACER_JS_RECORDER_REPO_PATH"),
    ("codetracer-beam-recorder", "CODETRACER_BEAM_RECORDER_PATH"),
    ("codetracer-elixir-recorder", "CODETRACER_ELIXIR_RECORDER_PATH"),
    ("codetracer-shell-recorders", "CODETRACER_SHELL_RECORDERS_REPO_PATH"),
    ("codetracer-wasm-recorder", "CODETRACER_WASM_RECORDER_REPO_PATH"),
    ("codetracer-trace-format", "CODETRACER_TRACE_FORMAT_REPO_PATH"),
    ("codetracer-trace-format-nim", "CODETRACER_TRACE_FORMAT_NIM_REPO_PATH"),
    ("codetracer-visual-replay", "CODETRACER_VISUAL_REPLAY_REPO_PATH"),
    ("nix-blockchain-development", "CODETRACER_NIX_BLOCKCHAIN_DEVELOPMENT_REPO_PATH"),
    ("runquota", "RUNQUOTA_SRC"),
    ("reprobuild", "CODETRACER_REPROBUILD_REPO_PATH")
  ]
  # Relative to the Windows DIY install root. `non-nix-build/windows/
  # ensure-zlib.ps1` and `ensure-zstd.ps1` install into `$Root/zlib/<ver>` and
  # `$Root/zstd/<ver>` where `$Root` is whatever `Get-DefaultInstallRoot`
  # resolved — so these READERS have to follow that root rather than pin one.
  # They used to hard-code `D:/metacraft-dev-deps/...`, which was already
  # wrong on any machine whose root is not D: and only stayed invisible
  # because the bootstrap died earlier, at Ensure-Ttd.
  WindowsZlibRelative = "zlib/1.3.1"
  WindowsZstdRelative = "zstd/1.5.6/zstd-v1.5.6-win64"
  # The historical default, kept verbatim so a developer box with a real D:
  # dev drive resolves exactly as before.
  WindowsDefaultInstallRoot = "D:/metacraft-dev-deps"

# NOTE: `getEnv` here is a RUNTIME read and therefore not a tracked solver
# input — see the buildType note at the top of this file. That is acceptable
# for this one value because it names a per-MACHINE toolchain location rather
# than anything that changes what is built, and because no CI lane exercises
# it (the Windows jobs do not run this Nim build; `just build-once`
# runs only on the Linux and macOS legs).
let
  WindowsInstallRoot = block:
    let fromEnv = getEnv("WINDOWS_DIY_INSTALL_ROOT").strip()
    if fromEnv.len > 0: fromEnv.replace('\\', '/').strip(leading = false, chars = {'/'})
    else: WindowsDefaultInstallRoot
  WindowsZlibRoot = WindowsInstallRoot & "/" & WindowsZlibRelative
  WindowsZstdRoot = WindowsInstallRoot & "/" & WindowsZstdRelative
  WindowsExtraPassC = @[
    "-I" & WindowsZlibRoot & "/include",
    "-I" & WindowsZstdRoot & "/include",
    "-Wno-implicit-function-declaration",
    "-Wno-error=implicit-function-declaration"
  ]
  WindowsExtraPassL = @[
    "-L" & WindowsZlibRoot & "/lib",
    "-L" & WindowsZstdRoot & "/dll",
    "-lz",
    "-lzstd"
  ]

const
  CtConfigHeader = """
#ifndef REPROBUILD_CT_SUBSET_CONFIG_H
#define REPROBUILD_CT_SUBSET_CONFIG_H
#define REPROBUILD_CT_SUBSET_GENERATED 1
#endif
"""
  CommonNimDefines = @[
    "chronicles_sinks=json",
    "chronicles_line_numbers=true",
    "chronicles_timestamps=UnixTime",
    "ssl",
    "nimNoLentIterators",
    "debug"
  ]
  RendererDefines = @[
    "chronicles_enabled=off",
    "ctRenderer"
  ]
  HmrRendererDefines = RendererDefines & @[
    "ctHmr",
    "isonimHmr"
  ]
  NativeDefines = @[
    "chronicles_sinks=json",
    "chronicles_line_numbers=true",
    "chronicles_timestamps=UnixTime",
    "ssl",
    "nimNoLentIterators",
    "debug",
    "testing",
    "ctEntrypoint",
    "ctDevTree",
    "useOpenssl3",
    "ssl"
  ]
  DisabledNimHints = @[
    "Processing]:off",
    "Conf]:off",
    "CC]:off",
    "Pattern]:off",
    "XDeclaredButNotUsed]:off",
    "XCannotRaiseY]:off"
  ]
  DisabledCaseTransitionWarning = @["CaseTransition]:off"]
  projectRootPath = parentDir(currentSourcePath())
  workspaceRootPath = parentDir(projectRootPath)
  CodeTracerNimPaths = @[
    projectRootPath / "src/frontend",
    projectRootPath / "libs/NimYAML",
    projectRootPath / "libs/asynctools",
    projectRootPath / "libs/nim",
    projectRootPath / "libs/nim-chronicles",
    projectRootPath / "libs/nim-faststreams",
    projectRootPath / "libs/nim-json-serialization",
    projectRootPath / "libs/nim-prompt",
    projectRootPath / "libs/nim-serialization",
    projectRootPath / "libs/nim-stew",
    projectRootPath / "libs/nim-unicodedb/src",
    projectRootPath / "libs/nim-regex/src",
    projectRootPath / "libs/poly",
    projectRootPath / "libs/quicktest",
    projectRootPath / "libs/chronos",
    projectRootPath / "libs/parsetoml/src",
    projectRootPath / "libs/nim-result",
    projectRootPath / "libs/nim-confutils",
    projectRootPath / "libs/nim-cli-spec/src",
    projectRootPath / "libs/ct-docking-layout/src",
    projectRootPath / "libs/nimcrypto",
    projectRootPath / "libs/zip",
    projectRootPath / "libs/jsony/src",
    projectRootPath / "libs/nim-uuid4/src"
  ]
  StylusCssEntryPoints = @[
    # `renderer.nim`'s `loadTheme` asks for `{name}_theme_electron.css`, so the
    # `_electron` suffix is part of the contract rather than decoration.
    #
    # This list carried `default_white_theme`, which is a PALETTE — `@import
    # "defaults"` plus colour variables, with no `@import "codetracer"` and so
    # no rules at all. It compiled to a 0-byte file every time, silently, and
    # the light theme was never built by `just build-once`.
    # `toolbar-marks-contrast.spec.ts` had to carry a note telling readers the
    # stylesheet its own error message asks for cannot be produced on macOS.
    #
    # `default_white_theme_electron` is the entry point that pairs that palette
    # with `codetracer.styl`. Same fix in `nix/packages/default.nix`, which had
    # the identical substitution in the packaged build.
    "default_white_theme_electron",
    "default_dark_theme_electron",
    "default_dark_theme_extension",
    "loader",
    "subwindow",
    # The editor pane's rules alone (`editor_pane.styl`), for the zgui window,
    # whose own chrome would be restyled by the whole bundle. Removed when the
    # zgui window's chrome becomes the desktop's.
    "editor_pane_dark_theme",
    "editor_pane_white_theme"
  ]

when defined(windows):
  const ExeSuffix = ".exe"
else:
  const ExeSuffix = ""

# The Cargo target directory of this checkout's repro build, relative to the
# checkout. It used to be the host-global `/tmp/codetracer` (`C:/tmp/...`),
# and two measured failures came from that alone: another account owned the directory, so `.cargo-lock` could not be opened
# (2026-10-27), and macOS's /tmp cleanup emptied an `out/` a built
# `replay-server` still loaded `libmcr_emulator.dylib` from (2026-10-12).
#
# It is a CONSTANT, not a per-compiler path, because the graph is: reprobuild reuses the provider snapshot and the lowered-graph
# cache across invocations that differ only in the ambient environment
# (reprobuild docs/user-guide/idiomatic-reprobuild.md §4.4), so a compiler
# probed here would be frozen at the first build. The compiler binding happens
# when the build RUNS instead: `repro-cargo-target-slot` below, an uncacheable
# action ordered before both Cargo actions, runs
# `ci/lib/repro-cargo-slot.sh`, which checks the slot's owner marker and swaps
# in a directory for the compiler about to run when it names another one.
const ReproCargoSlot = "build/repro-cargo-targets/active"

when defined(linux) or defined(macosx):
  const NativeDynlibOverrides = @[
    # Nim 2.2's static OpenSSL wrapper path currently expands to `gimportc`,
    # which is rejected as an invalid pragma. Keep OpenSSL dynamic on POSIX,
    # while still linking the same libraries through NativePassL.
    "sqlite3",
    "pcre",
    "libzip"
  ]
else:
  const NativeDynlibOverrides = @[
    "libcrypto",
    "libssl",
    "sqlite3",
    "pcre",
    "libzip"
  ]

when defined(macosx):
  proc deriveNativeLibFlags(): seq[string] {.compileTime.} =
    let libraryPath = getEnv("LIBRARY_PATH")
    for dir in libraryPath.split(':'):
      if dir.len == 0:
        continue
      result.add("-L" & dir)
      result.add("-Wl,-rpath," & dir)
    result.add("-lssl")
    result.add("-lcrypto")
    result.add("-lsqlite3")
    result.add("-lpcre")
    result.add("-lzip")

  const NativePassL = deriveNativeLibFlags()
else:
  const NativePassL = @[
    "-lssl",
    "-lcrypto",
    "-lsqlite3",
    "-lpcre",
    "-lzip"
  ]

# The nix-wrapped GCC injects `/usr/include` via `NIX_CFLAGS_COMPILE` as
# `-idirafter /usr/include`.  The reprobuild daemon inherits env from its
# start-up shell: when it was started before the nix dev shell entered,
# NIX_CFLAGS_COMPILE is absent and headers like `<bpf/libbpf.h>` — which
# live at `/usr/include/bpf/libbpf.h` on NixOS via the compat layer — are
# not found by the C compile step.  Add the path unconditionally for Linux
# native edges so the build is independent of the daemon's start-up env.
# `-idirafter` has lower priority than any `-I` path, so it cannot shadow
# a header that reprobuild supplies through a tool-identity realisation.
when defined(linux):
  const NativePassC = @["-idirafter /usr/include"]
else:
  const NativePassC = @[]

proc codeTracerWorkspaceRoot(projectRoot: string): string =
  for candidate in [projectRoot.parentDir, projectRoot.parentDir.parentDir]:
    if candidate.len == 0:
      continue
    for sibling in CodeTracerKnownSiblingDirs:
      if dirExists(candidate / sibling):
        return normalizedPath(candidate)

proc siblingPath(workspaceRoot, repoName: string): string =
  if workspaceRoot.len == 0:
    return ""
  let candidate = normalizedPath(workspaceRoot / repoName)
  if dirExists(candidate):
    return candidate

proc metacraftScriptsPath(projectRoot, workspaceRoot: string): string =
  for candidate in [workspaceRoot, projectRoot.parentDir,
      projectRoot.parentDir.parentDir]:
    if candidate.len == 0:
      continue
    let scripts = normalizedPath(candidate / "scripts")
    if dirExists(scripts):
      return scripts

proc buildDebugPath(path: string): string =
  # Force forward slashes — the result is interpolated into POSIX-style
  # shell commands (bash via the reprobuild ``shell`` action) where
  # backslashes are escape characters. On Windows, Nim's ``/`` operator
  # yields ``src\build-debug\foo`` which bash sees as ``srcbuild-debugfoo``
  # after escape processing, breaking ``cp`` and friends.
  (buildDebugRoot() / path).replace('\\', '/')

proc nativeLibraryPathEnvName(): string =
  when defined(macosx):
    "DYLD_LIBRARY_PATH"
  else:
    "LD_LIBRARY_PATH"

package codeTracer:
  # macOS / Linux: the Nix dev shell provisions every tool listed in
  # ``uses:`` below into ``/nix/store`` and the engine picks them up via the
  # cakNix adapter. Windows has no Nix; the codetracer DIY toolchain
  # bootstrap (``non-nix-build/windows/`` driven by ``env.ps1``) populates
  # PATH with the same set, and ``scripts/build-once.sh`` switches the
  # invocation to ``--tool-provisioning=path`` on that branch. We can't
  # express ``when defined(windows): defaultToolProvisioning "path"`` here
  # because the package DSL macro does not recognize ``when`` at the
  # package-body root (see reprobuild ``libs/repro_project_dsl/src/
  # repro_project_dsl/macros_a.nim``'s ``parsePackageDef``: it only
  # dispatches on ``calleeName``, treating any nnkWhenStmt as an
  # unrecognized identifier and emitting it back verbatim).
  defaultToolProvisioning "nix"

  uses:
    # Cross-platform build tools. Each one has matching provisioning
    # entries in the reprobuild stdlib's package definitions at
    # libs/repro_dsl_stdlib/packages/<tool>.nim:
    #   * ``nixPackage`` for cakNix on Linux / macOS, and
    #   * ``scoopApp`` for cakScoop on Windows (and non-Nix Linux).
    # A Windows operator can therefore run ``repro build .
    # --tool-provisioning=scoop`` and the engine drives a real
    # ``scoop install bucket/app@<version>`` for every tool that doesn't
    # already satisfy the constraint locally. ``capnp`` is on
    # ScoopInstaller/Main as the upstream `capnp` package (added below
    # in libs/repro_dsl_stdlib/packages/capnp.nim).
    "bash >=4"
    "capnp >=0"
    "cargo >=1"
    "cargo-nextest >=0"
    "emcc >=0"
    "gcc >=10"
    "git >=2"
    "just >=1"
    "mdbook >=0"
    "nim >=1.6 <3.0"
    "nimble >=0"
    "node >=20"
    "npx >=0"
    "python3 >=3"
    "rustc >=1"
    "rustup >=1"
    "sh >=1"
    # The Windows generator uses the catalog's pinned upstream archive.
    when defined(windows):
      "tree-sitter ==0.27.0"
    else:
      "tree-sitter >=0"
    "wasm-opt >=0"
    # Zstandard's DEVELOPMENT channel -- `zstd.h` on the include path and
    # `libzstd` on the library path. NOT the same thing as `zstd` (declared
    # further down, under the POSIX-only block): that selector is the CLI
    # TOOL, and under nix provisioning it realizes only nixpkgs' default
    # output for this derivation, which is `bin` -- `bin/zstd` and nothing
    # else. `zstd.h` is in the `dev` output and `libzstd` in `out`.
    #
    # This build compiles against the header, so it must say so. The
    # `codetracer-trace-format-nim` sources declared below are consumed as
    # SOURCE (the SC-11 `nimPathDirs` channel), which means THIS project's
    # `nim c` is what compiles `codetracer_ctfs/zstd_bindings.nim`,
    # `codetracer_trace_writer/record_chunk.nim` and
    # `codetracer_trace_writer/span_stream.nim` -- each of whose generated C
    # `#include`s `<zstd.h>`. Measured 2026-10-14 on aarch64-darwin against
    # codetracer `4e2201692`: all three died at the C stage with
    # `'zstd.h' file not found` while `uses: "zstd >=0"` was the only zstd
    # declaration here.
    #
    # It is unconditional, unlike `zstd`, because every platform compiles
    # those three modules. On Windows `zstd-dev` realizes the same
    # facebook/zstd v1.5.6 archive the `zstd` selector does and selects
    # `include/zstd.h` out of it.
    "zstd-dev >=0"

    # Sibling library dependencies (SC-11 develop-mode from-source consumption)
    "isonim >=0"
    # `isonim_tui/text/width` -- the grapheme segmenter the editor model's
    # whole coordinate system rests on -- is imported by
    # src/frontend/viewmodel/editor/{selection,selection_ops,wrap}.nim, so
    # this is a real dependency and has to be pinned by the lock like the
    # others (provision-repro-lock-siblings clones only what the lock pins;
    # its header asks for exactly this once isonim-tui became one).
    "isonim-tui >=0"
    # `codetracer-trace-format-nim` is consumed exactly as the siblings above
    # are, and for the same two reasons.
    #
    # It was the odd one out: its importable `src/` reached this build only
    # through `config.nims:76`
    # (`addPathIfDir(workspaceRoot / "codetracer-trace-format-nim" / "src")`),
    # a hand-maintained `--path:` outside the build graph. That is precisely
    # the splice the SC-11 Nim library-source channel exists to replace
    # (Cross-Repo-Source-Consumption.md §4.2a): the producer already declares
    # `library codetracer_trace_format_nim`
    # (`codetracer-trace-format-nim/repro.nim:302`), so a bare `uses:` entry
    # threads its `src/` onto this project's `nim c --path:` through the
    # `nimPathDirs` aux channel, in develop mode AND in lock-pinned mode.
    #
    # The second reason is that `config.nims` CANNOT FAIL LOUDLY.
    # `addPathIfDir` is by construction a no-op on a missing directory, so a
    # checkout without the sibling got silence at configure time and
    # `cannot open file: codetracer_ctfs/...` much later, attributed to the
    # compile rather than to the missing dependency. A `uses:` entry is
    # admitted and materialized before the edge runs, so the same situation
    # is a named resolution failure.
    #
    # (Unlike `isonim-tui`'s case above, lock PINNING was already covered:
    # `codetracer-trace-format-nim` is a flake input of this repo and is
    # already listed in this repo's `repro.lock` `depends`. What was missing
    # was the in-graph DECLARATION, not the pin.)
    #
    # !! THIS DECLARATION DOES NOT BUILD YET, and the reason is worth reading
    # before you either delete it or refresh the lock to make it pass.
    #
    # Declaring the producer imports the PRODUCER'S OWN version constraints
    # into this project's solve. `codetracer-trace-format-nim/repro.nim:291`
    # declares `"nim >=2.2 <3.0"` (mirroring its nimble `requires`), and this
    # repo's committed `repro.lock` pins `nim` to `2.0.0`, so the solve is
    # refused before any compile runs (measured 2026-10-14 against
    # `reprobuild` `agents` `f24884244`):
    #
    #   Error: the committed lock '.../codetracer/repro.lock' pins 'nim' to
    #   2.0.0, but package 'codetracer_trace_format_nim' declares
    #   `uses: nim >=2.2 <3.0`, which 2.0.0 does not satisfy. [ELockConflict]
    #
    # RESOLVED 2026-10-15 by correcting the single pin, NOT by a re-solve.
    #
    # `2.0.0` was stale rather than chosen. The lock's `version` field records
    # the SOLVED version, and the solver grounds an unbounded-above constraint
    # at the HIGHEST FLOOR the develop set declares — measured against this
    # repo's own lock at `4e2201692`: `python3 = 3.9.0` is `isonim`'s and
    # `nim-agents`' `"python3 >=3.9"`, `cargo = 1.85.0` is the recorders'
    # `"cargo >=1.85"`, `bash = 4.0.0` is this file's `"bash >=4"`. For `nim`
    # the highest floor WAS 2.0 (`isonim`, `isonim-tui`, `nim-everywhere`,
    # `nim-agent-harbor`, `nim-agents`, `nim-acp` all declare `"nim >=2.0"`),
    # and declaring the producer above raises it to 2.2, because
    # `codetracer-trace-format-nim/repro.nim:291` says `"nim >=2.2 <3.0"`.
    # So the pin is now `2.2.0`.
    #
    # This is the third time this exact correction has been made by hand in
    # this lock — `4b237ac16` for `cargo`, `4fceba7e4` for `python3` — and for
    # the same reason both of those give: the remedy the error prints,
    # `repro lock refresh`, re-solves EVERY pin in the lock (79 version pins
    # plus 39 sibling revision pins — a "118" quoted for this lock elsewhere
    # is those two counts added together, not 118 versions) and PUBLISHES the
    # result. That is a project-wide change as the price of declaring one
    # dependency, so the single conflicting entry is corrected instead.
    #
    # The toolchain the build actually provisions is unchanged by this and is
    # NOT 2.2.0. Under this project's default `tool-provisioning=nix` it is
    # `nixpkgs#nim`, measured 2026-10-15 from the compile's own command line
    # as `/nix/store/4m0ffd42…-nim-unwrapped-2.2.4`. (An earlier note here
    # named `tool-store/prefixes/nim_2.2.10/…/bin/nim`; that prefix exists on
    # this host but is the TARBALL realization, which this project does not
    # select by default.) The lock's version space is the CONSTRAINT space,
    # not the realization space — which is also why `zstd = 0.0.0` sits beside
    # a realization of zstd 1.5.7.
    #
    # NOTE, so the next reader does not mistake what this fixed: this does
    # NOT by itself resolve the `'zstd.h' file not found` failure in
    # `zstd_bindings.nim.c` / `record_chunk.nim.c` / `span_stream.nim.c`.
    # That was a separate defect — `uses: "zstd >=0"` under nix provisioning
    # realizes zstd's `bin` OUTPUT, which carries no `include/`, and zstd's
    # headers live in the `dev` output nothing asked for. It is closed by
    # the `uses: "zstd-dev >=0"` entry above, which names the development
    # channel as a selector of its own; see
    # `repro_dsl_stdlib/packages/zstd_dev.nim`.
    "codetracer-trace-format-nim >=0"
    "nim-everywhere >=0"
    "nim-agent-harbor >=0"
    "nim-agents >=0"
    # The Agent Harbor viewmodels and their fixture data source, which the
    # StoryBook components bundle (src/frontend/storybook_components.nim) and
    # the IsoNim Editor instance compile against through `config.nims`. Until
    # it was declared here no lane could provision it, and no lock recorded
    # which revision StoryBook was built against (codetracer-pm
    # issues/2026-11-05-codetracer-imports-nim-agents-isonim-viewmodels-
    # without-declaring-it.md).
    "nim-agents-isonim-viewmodels >=0"
    "nim-acp >=0"
    # The test-certificate standard's reference library (test-certificates-tools,
    # `library test_certificates`, stdlib only). `ct` links it in
    # src/ct_test/certificate_local_store.nim and
    # certificate_store_roots_native.nim, reached from every `ct` build. Like
    # the siblings above it is consumed as SOURCE through the SC-11 Nim
    # library-source channel, and this line and its `repro.lock` entry are ONE
    # change: a `uses:` with neither a develop override nor a committed
    # `LockedDep` falls through to PATH and fails. The pin is the revision
    # flake.nix's `test-certificates-tools` input names; move both together
    # (`repro lock update test-certificates-tools --to <rev>`).
    "test-certificates-tools >=0"
    # `ct` imports `io_mon/depfile` and `stackable_hooks/propagation`
    # unconditionally (src/ct_test/incremental/io_mon_capture.nim), so these two
    # are REQUIRED siblings (scripts/require-siblings.sh) and every `ct` build
    # reaches them. Declared here, as source inputs, so that the lock solves
    # them as packages: that is what makes
    # .github/actions/provision-repro-lock-siblings clone them, with no list to
    # edit, in every job that takes its Nim siblings from that action. flake.nix
    # names both as inputs; `repro lock update <name>` moves both locks together.
    "io-mon >=0"
    "nim-stackable-hooks >=0"
    # The parity gate compiles the FLIP producer's C ABI; declare its source
    # package so the sibling revision participates in dependency locking.
    # Named by its repository, as every workspace producer above is
    # (`isonim-tui`, whose package is `isonim_tui`): the repro.lock dep is
    # `codetracer-image-diff`, and its package `image_diff` resolves from it.
    "codetracer-image-diff >=0"

    # EVERY ENTRY BELOW IS A PUBLIC SIBLING THIS REPOSITORY'S BUILD, TESTS OR
    # CI READ FROM A CHECKOUT BESIDE IT. `uses:` is the only place a dependency
    # is declared and `repro.lock` is derived from it (reprobuild 5a1326957), so
    # a sibling a job checks out by bare name -- `provision-repro-lock-siblings`,
    # `setup-db-backend-siblings`' `extra-siblings`, a `siblings:` block -- but
    # that this list omits is a sibling the lock cannot pin. Each names its
    # consumer. Siblings that build nothing carry a minimal `repro.nim` so they
    # can be named here.
    #
    # Only repositories that can be read without credentials are named: this
    # file is public, and so is `repro.lock`, so a private sibling can be
    # neither declared nor pinned here. The lanes that need one provision it
    # themselves (`extra-siblings`, a `siblings:` block with an explicit
    # revision).
    #
    # NOT DECLARED, though a lane reads them:
    #   * the test lanes' scenario runner, its backends and the terminal harness
    #     (DemoVideoScript*, GuiAssert, TermAssert, TermAssertClient,
    #     nim-libvterm) -- ci/test/siblings/repro.nim declares them for the
    #     test lock that provision-repro-lock-siblings clones `test-siblings`
    #     from. TermAssert and TermAssertClient also stay out of this lock
    #     because they depend on nim-libvterm, and nim-libvterm cannot be
    #     solved here: its libvterm_sdk_contribution.nim contributes the
    #     `gcc` package, which this recipe's own tool resolution also
    #     provisions, and the solver stops with "ambiguous nix provisioning
    #     for package gcc";
    #   * codetracer-circom-recorder and codetracer-evm-recorder: their
    #     tools/source_inputs.nim are compiled into the same provider nimcache
    #     as another declared recorder's, and the provider link then fails
    #     ("undefined reference", "hidden symbol eqdestroy"). The test lock
    #     (ci/test/siblings/repro.nim) pins both, with noir, for the lanes
    #     that build them through scripts/build-siblings.sh.
    #
    # Read from source by config.nims (`../<name>/src` on the Nim path), so
    # every `ct` build reaches them; also named in the deploy-web-codetracer
    # and launcher-recorder-e2e `siblings:` blocks.
    "isonim-gpui >=0"
    "isonim-render-serve >=0"
    "nim-termctl >=0"
    "nim-pty >=0"
    # `ct` imports `runquota_process` (config.nims; the "Clone runquota
    # sibling" steps in codetracer.yml).
    "runquota >=0"
    # io-mon's capture half, put on the Nim path by config.nims and cloned by
    # the codetracer.yml jobs that compile it. io-mon no longer uses
    # nim-shm-queue (io-mon 34306f1), so nothing here declares it.
    "nim-shm-gset >=0"
    # The db-backend and backend-manager Cargo path dependencies
    # (src/db-backend/Cargo.toml, src/backend-manager/Cargo.toml,
    # .github/actions/setup-db-backend-siblings, scripts/build-siblings.sh,
    # scripts/detect-siblings.sh); scripts/test-sibling-cargo-locks.sh
    # requires this pin in `repro.lock`.
    "codetracer-trace-format >=0"
    # The recorders the GUI / launcher / cross-process lanes record with, built
    # from `../<name>` by `just build-recorder-siblings`
    # (.github/sibling-repos, scripts/detect-siblings.sh,
    # scripts/build-siblings.sh, ci/test/build-recorder-siblings.sh,
    # launcher-recorder-e2e*.yml, beam-flow.yml,
    # request-panel-sidecar-retirement.yml, cross-repo-tests.yml).
    "codetracer-python-recorder >=0"
    "codetracer-ruby-recorder >=0"
    "codetracer-js-recorder >=0"
    "codetracer-beam-recorder >=0"
    "codetracer-wasm-recorder >=0"
    "codetracer-wasm-instrumenter >=0"
    "codetracer-cairo-recorder >=0"
    "codetracer-cardano-recorder >=0"
    "codetracer-flow-recorder >=0"
    "codetracer-leo-recorder >=0"
    "codetracer-miden-recorder >=0"
    "codetracer-move-recorder >=0"
    # The `isonim-review` daemon: IsoNim's `isonim-review-build` compiles it
    # with `--path:../nim-faststreams` and `--path:../nim-stew` (codetracer.yml
    # `extra-siblings`); also the book-isonim nim.cfg (ci/lib/book-isonim-nimcfg.sh).
    "nim-faststreams >=0"
    "nim-stew >=0"
    # The HCR flame scenarios' coordinator driver, patchable-profile emitter
    # and in-target agent (codetracer.yml's desktop scenario `siblings:`), and
    # ci/reprobuild/macos-daemon-build.sh.
    "reprobuild >=0"

    # Windows-only build tools. ``nsis`` (the Nullsoft Scriptable
    # Install System compiler) is what the ``windows-installer``
    # build action invokes to produce ``CodeTracer-Setup.exe``.
    # Linux + macOS use the existing ``appimage-scripts/`` and
    # ``macos-dmg`` paths instead.
    when defined(windows):
      "nsis >=3"

    # macOS-only build tools. ``create-dmg`` produces the .dmg in the
    # ``dmg`` target; it is a Darwin-only nixpkgs package (its
    # ``meta.platforms`` is the two darwin systems), so declaring it in the
    # shared ``not defined(windows)`` block below makes tool resolution fail
    # on Linux (``create-dmg ... is not available on the requested
    # hostPlatform x86_64-linux``). Linux packages instead via
    # ``appimage-scripts/`` / ``nix bundle`` (see ``build-app-image``).
    when defined(macosx):
      "create-dmg >=1"
      # The Mach-O debug-info pass. `nim c` with `debugInfo = true` compiles
      # and links through `clang` and then shells out AGAIN, by bare name, to
      # `dsymutil` to build the `.dSYM` bundle. Both `ct` and
      # `db-backend-record` go through the `ctNative` template below, which
      # declares tool refs and is therefore hermetic, so the second tool has
      # to be declared exactly as the first one is.
      #
      # It is NOT reachable through `clang`: measured 2026-10-16 on
      # aarch64-darwin, the realized `clang-wrapper-21.1.8/bin` carries 17
      # binaries and `dsymutil` is not among them. It comes from
      # `nixpkgs#llvm` (reprobuild `repro_dsl_stdlib/packages/dsymutil.nim`).
      "dsymutil >=0"
      # cctools' `lipo`: clang runs it by bare name to merge the arm64 and
      # arm64e slices of io-mon's shim in `ct-io-mon` (see
      # repro_support/darwin_shell_tools.nim).
      "lipo"

    # POSIX-only / Nix-only tools — guarded off the Windows branch.
    when not defined(windows):
      "attic-client >=0"
      "clang >=1"
      "ctags >=0"
      "curl >=0"
      "electron >=0"
      "flake8 >=0"
      "gh >=0"
      "llvm-config >=0"
      "nix >=2"
      "openssl >=0"
      "pcre-config >=0"
      "pkg-config >=0"
      "playwright >=0"
      "rg >=0"
      "ruby >=0"
      "rust-analyzer >=0"
      "rustfmt >=1"
      "shellcheck >=0"
      "sqlite3 >=0"
      "tmux >=0"
      "vim >=0"
      "wasm-pack >=0"
      "webpack-cli >=0"
      "wget >=0"
      "yarn >=1"
      "zstd >=0"

    # The programs this package's `shell(...)` actions run. Since reprobuild
    # 6f749bbd3 a shell action's PATH is made only of the directories of the
    # tools declared here, so a command its script runs by bare name and
    # that is not on this list is `command not found` inside the action
    # (at 49d27ae8cc8 `frontend-wasm-panes` died on `dirname` and
    # `repro-cargo-target-slot` on `sed`). The list was taken by running every
    # Linux shell action (`frontend-wasm-panes`, `repro-cargo-target-slot`,
    # each `codetracer.gate.*`, `docs-book-build`) under `strace -f -e execve`
    # and keeping the programs found through PATH, plus a reading of the
    # paths those runs did not take (`ci/lib/repro-cargo-slot.sh`,
    # `ci/lib/nim-cache-root.sh`, `ci/lib/web-core-build.sh`) and of
    # `docs-book-assets`' capture script. The Windows branch is left out, as
    # in reprobuild's own recipe: there `bash` resolves into Git's `usr/bin`,
    # which carries these utilities beside it. The names the reprobuild stdlib
    # does not define are defined in repro_support/shell_tools.nim and
    # repro_support/linux_shell_tools.nim.
    when not defined(windows):
      "awk"
      "basename"
      "cat"
      "chmod"
      "cksum"
      "cmp"
      "comm"
      "cp"
      "cut"
      "dirname"
      "env"
      "find"
      "grep"
      "gzip"
      "head"
      "id"
      "jq"
      "ln"
      "ls"
      "mkdir"
      "mktemp"
      "mv"
      "paste"
      "readlink"
      "realpath"
      "rm"
      "rmdir"
      "sed"
      "seq"
      "sha256sum"
      "sleep"
      "sort"
      "tail"
      "timeout"
      "touch"
      "tr"
      "wc"
      # Not this package's scripts but emcc's: nixpkgs' emscripten wrapper
      # sources `share/emscripten/locate_cache.sh`, which derives EM_CACHE
      # from `$(dirname $(which emcc))` (with `basename` and `realpath`).
      "which"
    when defined(linux):
      # util-linux's and procps': `ci/lib/repro-cargo-slot.sh` and the
      # build-alignment gate (see repro_support/linux_shell_tools.nim).
      "flock"
      "pgrep"
      "setsid"
      "bpftrace >=0"
      "bpftool >=0"
      "dpkg >=0"
      "xdotool >=0"
      "xvfb-run >=0"

  devEnv:
    when not defined(windows):
      useFlakeDevShell(flakeRef = ".?submodules=1")

    activity "default"
    activity "frontend"
    activity "backend"
    activity "tests"
    activity "recorders"
    activity "docs"
    activity "bpf"

    let projectRoot = getCurrentDir()
    let workspaceRoot = codeTracerWorkspaceRoot(projectRoot)
    var nixOverrideFlags: seq[string] = @[]
    let workspaceParent = normalizedPath(projectRoot / "..")

    setWorkingDirectory "."
    providerDirectoryInput("..")
    if workspaceRoot.len > 0 and workspaceRoot != workspaceParent:
      providerDirectoryInput(workspaceRoot)

    for inputFile in CodeTracerDevEnvInputFiles:
      if fileExists(projectRoot / inputFile):
        discard readDevEnvFile(inputFile)

    setEnv "CODETRACER_REPO_ROOT_PATH", projectRoot
    # CODETRACER_PREFIX stays unset: `ct` resolves its prefix from its own
    # location, so an export here would point every `ct` in the env at one
    # tree (Build-Outputs-And-Path-Resolution.md §4.1).
    setEnv "CODETRACER_BUILD_DIR", projectRoot / activeBuildRoot()
    setEnv "CODETRACER_DEV_TOOLS", "0"
    setEnv "CODETRACER_LOG_LEVEL", "INFO"
    setEnv "RUST_LOG", "info"
    setEnv "PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS", "true"
    setEnv "REPROBUILD_USE_SYSTEM_HASH_LIBS", "1"
    appendPath "NODE_PATH", projectRoot / "node_modules"
    prependPath "PATH", projectRoot / "node_modules" / ".bin"
    prependPath "PATH", projectRoot / activeBuildRoot() / "bin"

    let metacraftScripts = metacraftScriptsPath(projectRoot, workspaceRoot)
    if metacraftScripts.len > 0:
      setEnv "METACRAFT_WORKSPACE_PRESENT", "1"
      setEnv "METACRAFT_WORKSPACE_SCRIPTS", metacraftScripts
      prependPath "PATH", metacraftScripts

    for (repoName, envName) in CodeTracerRepoEnvAliases:
      let path = siblingPath(workspaceRoot, repoName)
      if path.len > 0:
        setEnv envName, path
        if repoName == "reprobuild":
          setEnv "REPROBUILD_SOURCE_ROOT", path

    let nativeReplay = siblingPath(workspaceRoot, "codetracer-native-backend") /
      "target" / "debug"
    if fileExists(nativeReplay / "ct-native-replay"):
      prependPath "PATH", nativeReplay

    let nativeRecorder = siblingPath(workspaceRoot, "codetracer-native-recorder")
    let nativeRecorderBin =
      when defined(macosx):
        if fileExists(nativeRecorder / "ct_cli" / "ct_cli-debug"):
          nativeRecorder / "ct_cli" / "ct_cli-debug"
        else:
          nativeRecorder / "ct_cli" / "ct_cli"
      else:
        nativeRecorder / "ct_cli" / "ct_cli"
    if fileExists(nativeRecorderBin):
      setEnv "CODETRACER_CT_MCR_CMD", nativeRecorderBin
      prependPath "PATH", nativeRecorder / "ct_cli"

    let pythonRecorder = siblingPath(workspaceRoot, "codetracer-python-recorder")
    if dirExists(pythonRecorder / "codetracer-python-recorder"):
      setEnv "CODETRACER_PYTHON_RECORDER_SRC",
        pythonRecorder / "codetracer-python-recorder"
      setEnv "CODETRACER_PYTHON_PURE_RECORDER_SRC",
        pythonRecorder / "codetracer-pure-python-recorder"

    let rubyRecorder = siblingPath(workspaceRoot, "codetracer-ruby-recorder")
    if dirExists(rubyRecorder / "gems"):
      setEnv "RUBY_RECORDER_ROOT", rubyRecorder
      let rubyRecorderBin =
        rubyRecorder / "gems" / "codetracer-ruby-recorder" / "bin"
      if fileExists(rubyRecorderBin / "codetracer-ruby-recorder"):
        prependPath "PATH", rubyRecorderBin

    let jsRecorder = siblingPath(workspaceRoot, "codetracer-js-recorder")
    if fileExists(jsRecorder / "node_modules" / ".bin" /
        "codetracer-js-recorder"):
      prependPath "PATH", jsRecorder / "node_modules" / ".bin"

    let shellRecorders = siblingPath(workspaceRoot, "codetracer-shell-recorders")
    if dirExists(shellRecorders / "bash-recorder"):
      prependPath "PATH", shellRecorders / "zsh-recorder"
      prependPath "PATH", shellRecorders / "bash-recorder"

    let wasmRecorder = siblingPath(workspaceRoot, "codetracer-wasm-recorder")
    if fileExists(wasmRecorder / "wazero"):
      prependPath "PATH", wasmRecorder

    let traceFormat = siblingPath(workspaceRoot, "codetracer-trace-format") /
      "target" / "release"
    if dirExists(traceFormat):
      prependPath nativeLibraryPathEnvName(), traceFormat

    # The BUILD-time half of this dependency is declared, not hand-rolled:
    # `uses: "codetracer-trace-format-nim >=0"` above threads the producer's
    # `src/` onto `nim c --path:` through the SC-11 `nimPathDirs` channel, and
    # its realized library dir through SC-3's `libDirs`.
    #
    # What remains here is the DEV-SHELL RUNTIME half, which no build channel
    # covers: the aux channels are spliced into build ACTIONS, while this is
    # `devEnv:`, the interactive shell a developer types `ct` into. The
    # already-built `libcodetracer_trace_writer.{dylib,so}` has to be on the
    # dynamic loader's search path for that process to start. Deleting this
    # on the strength of the `uses:` entry above would break `ct` in the dev
    # shell while every build still passed.
    let traceFormatNim = siblingPath(workspaceRoot,
      "codetracer-trace-format-nim")
    let traceWriterLib =
      when defined(macosx):
        "libcodetracer_trace_writer.dylib"
      else:
        "libcodetracer_trace_writer.so"
    if fileExists(traceFormatNim / traceWriterLib):
      prependPath nativeLibraryPathEnvName(), traceFormatNim

    for recorderName in [
        "cairo", "cardano", "circom", "evm", "flow", "fuel", "leo",
        "miden", "move", "polkavm", "solana", "ton", "native"]:
      let recorderRepo = siblingPath(workspaceRoot,
        "codetracer-" & recorderName & "-recorder")
      let recorderBin = recorderRepo / "target" / "release" /
        ("codetracer-" & recorderName & "-recorder")
      if fileExists(recorderBin):
        prependPath "PATH", recorderRepo / "target" / "release"

    for (repoName, inputName) in CodeTracerNixSiblingInputs:
      let path = siblingPath(workspaceRoot, repoName)
      if path.len > 0:
        nixOverrideFlags.add("--override-input " & inputName & " path:" & path)
    if nixOverrideFlags.len > 0:
      setEnv "CODETRACER_NIX_OVERRIDE_FLAGS", nixOverrideFlags.join(" ")

    # The browser-replay edge, so `repro up` brings it up instead of a developer
    # remembering `browser-replay/start-server.sh`.
    #
    # `--foreground` because `repro up` is a SUPERVISOR: it tracks the process it
    # started, and the default (daemonising) mode returns immediately, which a
    # supervisor cannot distinguish from a service that died.
    #
    # Readiness is a MARKER FILE, not an HTTP probe, and the reason is specific:
    # the supervisor's `httpGet` kind speaks plain HTTP to a HOST:PORT, and this
    # listener is TLS-only -- so an http probe would never go ready against a
    # perfectly healthy server. The marker is written by `start-server.sh` after a
    # real connect to 8443 succeeds, not after the spawn, because nginx writes its
    # pid file before it begins accepting and a pid-file probe would report ready
    # while the first request still fails.
    #
    # Scoped to the `frontend` and `tests` activities: a developer working on a
    # recorder has no reason to be running an nginx.
    servicePlaceholder "browser-replay",
      metadata = """{
        "schemaId": "reprobuild.dev-session.service.v1",
        "command": ["bash", "browser-replay/start-server.sh", "--foreground"],
        "cwd": ".",
        "readiness": {
          "kind": "fileExists",
          "path": ".repro/browser-replay/ready",
          "timeoutMs": 60000
        },
        "resources": [
          {"kind": "directory", "path": ".repro/browser-replay"}
        ]
      }""",
      activities = ["frontend", "tests"]

    task "build", command = "just build-once",
      description = "Build the CodeTracer development binaries"
    task "watch", command = "just build",
      description = "Run the continuous development build",
      activities = ["frontend"]
    task "nix-develop",
      command = "nix develop '.?submodules=1#full' ${CODETRACER_NIX_OVERRIDE_FLAGS:-} -c bash",
      description = "Enter the Nix shell with the detected sibling overrides"
    task "test", command = "just test",
      description = "Run the non-GUI test suite",
      activities = ["tests"]
    task "test-gui", command = "just test-gui",
      description = "Run the Playwright GUI suite under a virtual display",
      activities = ["tests"]
    task "test-e2e", command = "just test-e2e",
      description = "Run the Playwright GUI suite on the current display",
      activities = ["tests"]
    task "test-rust", command = "just test-rust",
      description = "Run db-backend and backend-manager Rust tests",
      activities = ["tests"]
    task "db-backend-build", command = "cd src/db-backend && cargo build",
      description = "Build the Rust db-backend",
      activities = ["backend"]
    task "db-backend-clippy",
      command = "cd src/db-backend && cargo clippy --all-targets -- -D warnings",
      description = "Run db-backend clippy checks",
      activities = ["backend"]
    task "frontend-tests", command = "just test-frontend-js",
      description = "Run the frontend JavaScript tests",
      activities = ["tests"]
    task "storybook", command = "just storybook",
      description = "Run Storybook",
      activities = ["frontend"]
    task "docs", command = "just build-docs",
      description = "Build the documentation book",
      activities = ["docs"]
    task "developer-setup", command = "just developer-setup",
      description = "Install local development capabilities such as BPF setup",
      activities = ["bpf"]
    task "test-bpf", command = "just test-bpf",
      description = "Run BPF monitor tests",
      activities = ["bpf"]

    diagnostic "CodeTracer dev environment definition loaded"

  build:
    nim.nimRepropathsConfig()

    template ctNimJs(definesValue: seq[string];
                     outputPath, sourcePath: string;
                     extraInputsValue: openArray[string] = [];
                     extraOutputsValue: openArray[string] = [];
                     debugInfoOnValue = false;
                     sourcemapOnValue = false): BuildActionDef =
      # NOTE: `hotCodeReloadingOn` is deliberately absent, and must stay
      # absent.  On the JS backend `--hotCodeReloading:on` switches symbol
      # mangling to `idOrSig`, which hashes a routine's *type* and owning
      # module but not its name, and disambiguates collisions with a
      # CountTable created fresh for every Nim module — while the backend
      # emits one bundle with one global scope.  Two routines with the same
      # signature and owner, emitted while two different modules are being
      # generated, then get byte-identical JS names and the later `function`
      # declaration silently replaces the earlier one.  Closures inside
      # generic procs collide this way by construction: every instantiation's
      # inner lambda has the same `proc ()` type and the same owner, so
      # `createMemo[A]`'s closure and `createMemo[B]`'s closure become one
      # function carrying one instantiation's type info.  That took the whole
      # renderer down at startup with "Cannot read properties of undefined
      # (reading 'slice')" out of `nimCopy`.  Nim hot code reloading is also
      # explicitly a non-goal of CodeTracer's HMR design — see
      # isonim-specs/Hot-Module-Reload.md — so nothing
      # here needs it.  The same flag had to be removed from the three other
      # build definitions that compile these sources (`justfile`,
      # `build_for_extension.sh`);
      # `src/frontend/tests/renderer_js_symbol_uniqueness_test.nim` guards all
      # of them.
      nim.js(
        defines = definesValue,
        mm = "refc",
        hintsOff = true,
        warningsOff = true,
        disabledHints = DisabledNimHints,
        disabledWarnings = DisabledCaseTransitionWarning,
        debugInfo = true,
        debugInfoOn = debugInfoOnValue,
        lineDirOn = true,
        stacktraceOn = true,
        linetraceOn = true,
        sourcemapOn = sourcemapOnValue,
        output = outputPath,
        extraInputs = extraInputsValue,
        extraOutputs = extraOutputsValue,
        paths = CodeTracerNimPaths,
        source = sourcePath)

    template ctNative(outputPath, sourcePath, nimcachePath: string):
        BuildActionDef =
      # ZSTD IS NAMED PER ACTION, NOT ONLY PER PACKAGE.
      #
      # `uses: "zstd-dev >=0"` in the package block above is necessary and not
      # sufficient. `scopedToolArtifact` realizes only the tool identities the
      # SELECTED ACTIONS reference — measured 2026-10-15 on aarch64-darwin,
      # `repro build ct-binary` printed `selected tool identities: 1/61` and
      # `.repro/build/repro/nix-tool-identities.inspect.json` held exactly one
      # profile, `nim`. So a package-level declaration alone puts NOTHING on
      # this edge's CPATH, and the C stage died on `'zstd.h' file not found`
      # with the package-level entry already in place.
      #
      # `appendRegisteredActionToolIdentityRefs` is the recipe-facing way to
      # say "this edge uses that tool", and it is what `nim.c` itself uses for
      # the two sub-tools it knows about: `openssl` on a `-d:ssl` edge, and the
      # backend C compiler (`repro_dsl_stdlib/packages/nim.nim:716,757`).
      # gosti's `repro.nim` spells it the same way for `pcre-config`.
      # An unmatched ref is inert — the resolver returns `none` for a name no
      # `uses:` entry declares — so this is a no-op on a tree whose package
      # block does not declare `zstd-dev`.
      #
      # It belongs on EVERY native edge rather than on `ct` alone:
      # `codetracer_ctfs/zstd_bindings.nim` arrives through
      # `CodeTracerNimPaths`, so any `src/ct*` entry point that reaches the
      # CTFS reader or the trace writer compiles those same three modules.
      # Windows: drop the Linux/Nix dynlibOverride+passL set (no system
      # libssl/libcrypto/libsqlite3/libpcre/libzip available on the DIY
      # toolchain); pin -lz + zlib include/lib paths via passC/passL so the
      # bundled libzip C sources compile (see WindowsExtraPassC/PassL above).
      # The DSL output role for nim.c does NOT auto-append .exe on Windows;
      # add it explicitly so the cache lookup and downstream consumers see the
      # real file path emitted by the Nim compiler.
      block:
        let ctNativeAction =
          when defined(windows):
            nim.c(
              defines = NativeDefines,
              mm = "refc",
              hintsOff = true,
              warningsOff = true,
              disabledHints = DisabledNimHints,
              disabledWarnings = DisabledCaseTransitionWarning,
              debugInfo = true,
              lineDirOn = true,
              stacktraceOn = true,
              linetraceOn = true,
              boundChecksOn = true,
              warningsOn = true,
              hintsOn = true,
              passC = WindowsExtraPassC,
              passL = WindowsExtraPassL,
              nimcache = nimcachePath,
              paths = CodeTracerNimPaths,
              output = outputPath & ".exe",
              source = sourcePath)
          else:
            nim.c(
              defines = NativeDefines,
              mm = "refc",
              hintsOff = true,
              warningsOff = true,
              disabledHints = DisabledNimHints,
              disabledWarnings = DisabledCaseTransitionWarning,
              debugInfo = true,
              lineDirOn = true,
              stacktraceOn = true,
              linetraceOn = true,
              boundChecksOn = true,
              warningsOn = true,
              hintsOn = true,
              dynlibOverrides = NativeDynlibOverrides,
              passC = NativePassC,
              passL = NativePassL,
              nimcache = nimcachePath,
              paths = CodeTracerNimPaths,
              output = outputPath,
              source = sourcePath)
        # NAMING ANY REF MAKES THIS EDGE'S `PATH` HERMETIC, SO IT MUST ALSO
        # NAME THE C COMPILER.
        #
        # `actionPathDecision` (repro_cli_support.nim:1579) states the rule:
        # "DECLARING A TOOL REF IS THE OPT-IN TO A HERMETIC `PATH`. An edge
        # that names what it runs gets a value composed only of the
        # directories those tools resolved into … An edge that names nothing
        # has stated nothing to compose from, so it inherits."
        #
        # Before this, `ctNative`'s edge named NOTHING, so it inherited the
        # developer's `$PATH` and found a C compiler there by luck. Measured
        # 2026-10-15 on aarch64-darwin: adding `zstd-dev` alone fixed the
        # three `'zstd.h' file not found` errors and replaced them with nine
        # `/bin/sh: clang: command not found`, exit 127 — the edge had become
        # hermetic and the compiler it shells out to was not declared.
        #
        # `nim c` does not emit machine code; it emits C and shells out to a
        # bare `clang`/`gcc`. `repro_dsl_stdlib/packages/nim.nim:757` declares
        # exactly this for the edges IT lowers, with the same per-platform
        # default and the same reasoning ("THE C BACKEND IS A SUB-TOOL, AND IT
        # HAS TO SAY SO"). That append sits on nim.nim's `binary`-shorthand
        # overload, which this recipe does not call — it passes `output =` —
        # so the declaration has to be made here.
        #
        # The platform split mirrors nim's own default C backend: `gcc` on
        # Linux and on the mingw toolchain, `clang` on macOS. Declaring the
        # wrong one injects the wrong directory and the edge dies with
        # `<compiler>: command not found` even though the compiler is
        # installed.
        #
        # Inheriting the ambient `PATH` was not merely untidy: it made this
        # edge's inputs depend on the developer's login shell, which is the
        # unkeyed channel `actionPathDecision` exists to close. Becoming
        # hermetic here is a gain, not a cost — but it is a REAL behaviour
        # change, and anything else this compile shells out to by bare name
        # has to be declared beside the two below.
        const CtBackendCompiler =
          when defined(macosx): "clang"
          else: "gcc"
        appendRegisteredActionToolIdentityRefs(ctNativeAction.id,
          [CtBackendCompiler, "zstd-dev"])
        # THE DEBUG-INFO PASS IS A SECOND SUB-TOOL, AND ONLY ON MACOS.
        #
        # `debugInfo = true` above is not free on darwin. The linker leaves
        # DWARF in the object files and writes only a debug map; `dsymutil`
        # is the separate pass that turns that map into `ct.dSYM`. `nim c`
        # runs it by BARE NAME after the link, so on a hermetic edge it is
        # subject to exactly the same rule as `clang` three lines up.
        #
        # This failure mode reads unlike the compiler one and is worth
        # recognising: the action has ALREADY WRITTEN A WORKING BINARY when
        # it dies. Measured 2026-10-16 on aarch64-darwin, `ct` existed at
        # 11,389,600 bytes and answered `ct --version` -> `26.10.1(debug)`,
        # while `ct.dSYM` was empty and the edge exited non-zero. Do not read
        # "the binary is there" as "the edge succeeded".
        #
        # Gated on macOS because it is a Mach-O concern: ELF and PE builds
        # keep their debug info in the image and never invoke it. On Linux
        # and Windows the ref would be inert anyway (the resolver returns
        # `none` for a name no `uses:` entry declares, and the entry above is
        # itself `when defined(macosx)`), but saying so here keeps the
        # declaration honest rather than accidentally harmless.
        when defined(macosx):
          appendRegisteredActionToolIdentityRefs(ctNativeAction.id,
            ["dsymutil"])
        ctNativeAction

    template ctStylus(name: string): BuildActionDef =
      # Project-local ``yarn install`` drops ``node_modules/stylus/bin/stylus``
      # as a Node script. Invoke that script through the ``node`` typed tool on
      # every platform instead of declaring a separate ``stylus`` tool. This
      # keeps the build tied to package.json/package-lock.json, avoids a second
      # NPM/Nix provisioning path for the same compiler, and on Windows keeps
      # the direct-CreateProcess shape that avoids Git-Bash fork emulation under
      # the fs-snoop shim.
      let inputStyl = "src/frontend/styles/" & name & ".styl"
      let outputCss = buildDebugPath("frontend/styles/" & name & ".css")
      #
      # CACHEABLE ONLY THIS WAY. Through the typed `node(...)` call every
      # stylus edge re-ran on every build: repro refused to publish its record
      # for two reasons ("cache-publish-skipped: reasons=unblessed-entropy,
      # monitor-loss"), measured with `repro internal io monitor run` on node
      # 20.20.2:
      #   * monitor-loss: V8's JIT maps writable executable pages, and the
      #     monitor cannot scan code written into them for inline syscalls, so
      #     it reports an unknown-scope loss. `--jitless` runs the interpreter
      #     only; the loss is gone and the CSS is byte-identical.
      #   * entropy: node draws `getentropy` at start-up on every run (even
      #     `node -e 1`; `--random-seed` / `--hash-seed` do not remove it).
      #     Stylus compiles a .styl file to CSS deterministically and never
      #     puts a random value into its output, so the draw is blessed for
      #     these edges only. The typed `node` wrapper cannot carry a per-edge
      #     blessing by design, hence `buildAction` with the call written out.
      buildAction(
        id = "stylus-" & name,
        call = inlineExecCall(@["node", "--jitless",
          "node_modules/stylus/bin/stylus",
          "-o", outputCss,
          inputStyl]),
        inputs = @[inputStyl],
        outputs = @[outputCss],
        nonDeterminism = ndpEntropyBlessed,
        nonDeterminismJustification =
          "node draws getentropy at start-up on every run (V8 and OpenSSL " &
          "seeding); stylus compiles one .styl file to CSS and writes no " &
          "random value into it, so the CSS depends only on the monitored " &
          "inputs. Measured: --jitless output is byte-identical to the JIT " &
          "build's, and two builds produce the same bytes.",
        toolIdentityRefs = @["node"])

    template ctShell(actionIdValue, commandValue: string;
                     extraInputsValue: openArray[string] = [];
                     extraOutputsValue: openArray[string] = [];
                     afterValue: openArray[BuildActionDef] = [];
                     cacheableValue = true;
                     extraEnvValue: openArray[(string, string)] = []): BuildActionDef =
      shell(
        command = commandValue,
        actionId = actionIdValue,
        extraInputs = extraInputsValue,
        extraOutputs = extraOutputsValue,
        after = afterValue,
        cacheable = cacheableValue,
        extraEnv = extraEnvValue)

    let generatedConfigHeader = fs.writeText(
      output = "build/generated/ct_config.h",
      text = CtConfigHeader)
    target("generate-config-header", generatedConfigHeader)

    let buildCDir = fs.ensureDir(path = "build/c")
    target("build-c-dir", buildCDir)

    let ipcRegistryTest = ctNimJs(
      definesValue = CommonNimDefines & HmrRendererDefines,
      outputPath = buildDebugPath("tests/ipc_registry_test.js"),
      sourcePath = "src/frontend/tests/ipc_registry_test.nim",
      extraInputsValue = @[
        "src/frontend/index/ipc_registry.nim",
        "src/frontend/lib/jslib.nim"
      ],
      debugInfoOnValue = true)
    target("nim-js-ipc-registry-test", ipcRegistryTest)

    let reloadReconnectTest = ctNimJs(
      definesValue = CommonNimDefines & HmrRendererDefines,
      outputPath = buildDebugPath("tests/reload_reconnect.js"),
      sourcePath = "src/frontend/tests/test_suites/reload_reconnect.nim",
      debugInfoOnValue = true)
    target("nim-js-reload-reconnect-test", reloadReconnectTest)

    let reloadBootstrapHost = fs.copyFile(
      source = "src/frontend/tests/test_suites/reload_bootstrap_host.js",
      output = buildDebugPath("tests/reload_bootstrap_host.js"))
    target("reload-bootstrap-host-js", reloadBootstrapHost)

    # `hotCodeReloadingOn` is OFF for the renderer on purpose.
    #
    # Under `--hotCodeReloading`, jsgen names a routine with
    # `idOrSig` (compiler/sighashes.nim) instead of `mangleProcNameExt`.
    # `idOrSig` is a hash of the routine's OWN signature plus a
    # MODULE-LOCAL collision counter, and it appends the module name only
    # for `ccInline` procs.  An anonymous `proc()` closure inside a
    # generic — `createMemo`'s `initialFn`/`wrappedFn` in
    # `isonim/core/computation.nim` — therefore hashes identically in
    # every module that instantiates `createMemo[T]` (the closure's type
    # is `proc()`, independent of `T`), gets the same `_2` counter in
    # each, and is emitted as several top-level functions sharing one JS
    # name.  JS keeps the LAST declaration, so `createMemo[CapabilityRung]`
    # in one module ran another module's `createMemo[T']` body and copied
    # the value with the WRONG type descriptor: `nimCopy` walked an enum
    # as a 7-field tuple, read an absent `path` field as `undefined`, and
    # threw `undefined.slice(0)` out of `nimCopy`'s `tyString` branch —
    # inside `createUIComponents`, so the editor never mounted.
    #
    # Without HCR, `mangleProcNameExt` names every routine
    # `__<module>_u<itemId>`, which is unique across modules.
    # The renderer's variables pane, Call Trace, event log and the rest of
    # the panel host's panes are drawn by the WebAssembly ViewModel core
    # (`-d:ctWasmPanes`, `web_core/renderer_transport.nim`), which loads
    # from `wasm-panes/` beside `ui.js`; `frontend-wasm-panes` builds it.
    let frontendUiJs = ctNimJs(
      definesValue = CommonNimDefines &
        (if hotReloadOn(): HmrRendererDefines else: RendererDefines) &
        @["ctWasmPanes"],
      outputPath = buildDebugPath("ui.js"),
      sourcePath = "src/frontend/ui_js.nim",
      debugInfoOnValue = true)
    target("frontend-ui-js", frontendUiJs)

    # The core (`core_wasm.js` and its `.wasm`) and its host files.
    # Not cacheable: its inputs are the whole ViewModel tree and IsoNim's
    # web renderer; the wasm object cache (`ci/lib/wasm-dev-profile.sh`
    # keys each object on its preprocessed source) makes a rebuild with
    # nothing changed a link.
    let frontendWasmPanes = ctShell(
      actionIdValue = "frontend-wasm-panes",
      commandValue = "CT_WEB_CORE_RELEASE=1 bash ci/lib/web-core-build.sh " & buildDebugPath("wasm-panes"),
      extraInputsValue = ["ci/lib/web-core-build.sh", "ci/lib/nim-cache-root.sh",
                          "ci/lib/em-cache.sh"],
      extraOutputsValue = [buildDebugPath("wasm-panes/core_wasm.js"),
                           buildDebugPath("wasm-panes/core_wasm.wasm")],
      cacheableValue = false,
      # Emscripten's cache, declared: under this checkout's `.repro/build`,
      # not emcc's default under /tmp, whose symlink on macOS breaks the
      # system-library builds (`ci/lib/em-cache.sh` says how, and resolves
      # the path and keys it by Emscripten when the action runs). Relative,
      # so the value is the recipe's and not the host's; declaring it also
      # keeps an EM_CACHE the caller exported from reaching the action.
      extraEnvValue = [("CT_EM_CACHE_ROOT", ".repro/build/emscripten-cache")])
    target("frontend-wasm-panes", frontendWasmPanes)

    let frontendPublicUiJs = fs.copyFile(
      source = buildDebugPath("ui.js"),
      output = buildDebugPath("public/ui.js"))
    target("frontend-public-ui-js", frontendPublicUiJs)

    let frontendIndexJs = ctNimJs(
      definesValue = CommonNimDefines & @["ctIndex", "nodejs"],
      outputPath = buildDebugPath("index.js"),
      extraOutputsValue = @[buildDebugPath("index.js.map")],
      sourcePath = "src/frontend/index.nim",
      sourcemapOnValue = true)
    target("frontend-index-js", frontendIndexJs)

    let frontendSrcIndexJs = fs.copyFile(
      source = buildDebugPath("index.js"),
      output = buildDebugPath("src/index.js"))
    target("frontend-src-index-js", frontendSrcIndexJs)

    let frontendServerIndexJs = ctNimJs(
      definesValue = CommonNimDefines & @["ctIndex", "server", "nodejs"],
      outputPath = buildDebugPath("server_index.js"),
      extraOutputsValue = @[buildDebugPath("server_index.js.map")],
      sourcePath = "src/frontend/index.nim",
      sourcemapOnValue = true)
    target("frontend-server-index-js", frontendServerIndexJs)

    # The main process's content-id worker (`index/content_id_worker.nim`): a
    # `worker_thread` that computes the certificate indicator's content ids
    # so neither the renderer nor main's event loop waits for git. Built with
    # the main process's defines into its own bundle, beside `index.js` and
    # `server_index.js` — `content_id_service.defaultWorkerScript` looks for
    # it beside whichever of them is running, in `<prefix>/` or
    # `<prefix>/src/`, so it is shipped in both.
    let frontendContentIdWorkerJs = ctNimJs(
      definesValue = CommonNimDefines & @["ctIndex", "nodejs"],
      outputPath = buildDebugPath("content_id_worker.js"),
      sourcePath = "src/frontend/index/content_id_worker.nim")
    target("frontend-content-id-worker-js", frontendContentIdWorkerJs)

    let frontendSrcContentIdWorkerJs = fs.copyFile(
      source = buildDebugPath("content_id_worker.js"),
      output = buildDebugPath("src/content_id_worker.js"))
    target("frontend-src-content-id-worker-js", frontendSrcContentIdWorkerJs)

    let frontendUiMcpServerMjs = fs.copyFile(
      source = "src/frontend/index/codetracer_ui_mcp_server.mjs",
      output = buildDebugPath("codetracer_ui_mcp_server.mjs"))
    target("frontend-ui-mcp-server-mjs", frontendUiMcpServerMjs)

    let frontendSrcUiMcpServerMjs = fs.copyFile(
      source = buildDebugPath("codetracer_ui_mcp_server.mjs"),
      output = buildDebugPath("src/codetracer_ui_mcp_server.mjs"))
    target("frontend-src-ui-mcp-server-mjs", frontendSrcUiMcpServerMjs)

    let frontendSubwindowJs = ctNimJs(
      definesValue = CommonNimDefines & RendererDefines,
      outputPath = buildDebugPath("subwindow.js"),
      extraOutputsValue = @[buildDebugPath("subwindow.js.map")],
      sourcePath = "src/frontend/subwindow.nim",
      debugInfoOnValue = true,
      sourcemapOnValue = true)
    target("frontend-subwindow-js", frontendSubwindowJs)

    let frontendSrcSubwindowJs = fs.copyFile(
      source = buildDebugPath("subwindow.js"),
      output = buildDebugPath("src/subwindow.js"))
    target("frontend-src-subwindow-js", frontendSrcSubwindowJs)

    let frontendIndexHtml = fs.copyFile(
      source = "src/frontend/index.html",
      output = buildDebugPath("index.html"))
    target("frontend-index-html", frontendIndexHtml)

    let frontendSubwindowHtml = fs.copyFile(
      source = "src/frontend/subwindow.html",
      output = buildDebugPath("subwindow.html"))
    target("frontend-subwindow-html", frontendSubwindowHtml)

    let frontendRootHelpersJs = fs.copyFile(
      source = "src/helpers.js",
      output = buildDebugPath("helpers.js"))
    target("frontend-helpers-js", frontendRootHelpersJs)

    let frontendHelpersJs = fs.copyFile(
      source = buildDebugPath("helpers.js"),
      output = buildDebugPath("src/helpers.js"))
    target("frontend-src-helpers-js", frontendHelpersJs)

    let defaultDarkThemeExtensionCss =
      ctStylus("default_dark_theme_extension")
    var styleActions: seq[BuildActionDef] = @[defaultDarkThemeExtensionCss]
    for name in StylusCssEntryPoints:
      if name != "default_dark_theme_extension":
        styleActions.add(ctStylus(name))
    let defaultDarkThemeCss = fs.copyFile(
      source = buildDebugPath("frontend/styles/default_dark_theme_extension.css"),
      output = buildDebugPath("frontend/styles/default_dark_theme.css"),
      after = @[defaultDarkThemeExtensionCss])
    styleActions.add(defaultDarkThemeCss)
    let frontendStyles = aggregate("frontend-styles", actions = styleActions)

    let publicResources = fs.preserveTree(
      sourceRoot = PublicResourceRoot,
      outputRoot = buildDebugPath("public"),
      excludePrefixes = @["dist"])
    target("frontend-public-resources", publicResources)

    var frontendExtraActions: seq[BuildActionDef] = @[]
    if fileExists("webpack.config.js") and
        fileExists("src/frontend/frontend_imports.js"):
      # Invoke ``node`` DIRECTLY on webpack's CLI entry point. The
      # previous ``ctShell`` formulation went through ``sh -c "...
      # node_modules/.bin/webpack ..."`` which wraps in Git Bash's
      # MSYS2/Cygwin fork-emulation layer; the shim's CREATE_SUSPENDED
      # + LoadLibraryW + Resume injection collides with that fork
      # emulation and the bash sub-process never spawns its child node.
      # Reprobuild's design is to invoke target binaries directly via
      # CreateProcessW, so the ``node`` typed-tool call achieves that
      # — one CreateProcessW, no shell wrapper, no fork emulation.
      # ``mkdir -p src/public/dist`` is handled via the ``ensureDir``
      # builtin instead of an inline shell line.
      # webpack's only emitted artifact is the ``src/public/dist`` tree
      # (see ``webpack.config.js``'s ``output.path``); it does not write a
      # marker file. Declaring a ``.webpack-dist-built.stamp`` output here
      # therefore made the action fail post-run output validation on Linux
      # ("No such file or directory: .../.webpack-dist-built.stamp") because
      # nothing ever creates that stamp. Track the directory tree itself as
      # the output — repro snapshots directory outputs (the Windows
      # ``windows-app`` target relies on the same) and the downstream
      # ``frontend-public-dist`` action already consumes ``src/public/dist``
      # directly, so the stamp was redundant as well as absent.
      let webpackDist = node(
        args = @["scripts/webpack-build.cjs"],
        actionId = "frontend-webpack-dist",
        extraInputs = @[
          "scripts/webpack-build.cjs",
          "webpack.config.js",
          "package.json",
          "src/frontend/frontend_imports.js"
        ],
        extraOutputs = @[
          "src/public/dist"
        ])
      target("frontend-webpack-dist", webpackDist)
      frontendExtraActions.add(webpackDist)

      # Mirror src/public/dist into build-debug/public/dist via a one-
      # shot ``node -e`` script. The previous shell formulation used
      # ``sh -c "rm -rf … mkdir -p … cp -a … touch …"`` which spawned
      # rm/mkdir/cp/touch as ~4 grandchildren and hit the same Git-Bash
      # fork-emulation wedge as webpack. ``node -e`` does the entire
      # copy in-process: one CreateProcessW, no shell, no wedge.
      let publicDistTarget = buildDebugPath("public/dist")
      let publicDistStamp = buildDebugPath(".public-dist.stamp")
      let publicDistScript =
        "const fs=require('node:fs'),path=require('node:path');" &
        "const src='src/public/dist',dst='" & publicDistTarget.replace('\\', '/') & "';" &
        "fs.rmSync(dst,{recursive:true,force:true});" &
        "fs.cpSync(src,dst,{recursive:true,dereference:false});" &
        "fs.closeSync(fs.openSync('" & publicDistStamp.replace('\\', '/') & "','w'));"
      let publicDist = node(
        args = @["-e", publicDistScript],
        actionId = "frontend-public-dist",
        extraInputs = @["src/public/dist"],
        extraOutputs = @[publicDistTarget, publicDistStamp],
        after = @[webpackDist])
      target("frontend-public-dist", publicDist)
      frontendExtraActions.add(publicDist)

    var frontendActions = @[
      frontendUiJs,
      frontendWasmPanes,
      frontendPublicUiJs,
      frontendIndexJs,
      frontendSrcIndexJs,
      frontendServerIndexJs,
      frontendContentIdWorkerJs,
      frontendSrcContentIdWorkerJs,
      frontendUiMcpServerMjs,
      frontendSrcUiMcpServerMjs,
      frontendSubwindowJs,
      frontendSrcSubwindowJs,
      frontendIndexHtml,
      frontendSubwindowHtml,
      frontendRootHelpersJs,
      frontendHelpersJs,
      reloadReconnectTest,
      reloadBootstrapHost,
      publicResources
    ]
    frontendActions.add(frontendExtraActions)

    let frontend = aggregate("frontend",
      actions = frontendActions,
      targets = @[frontendStyles])

    var codetracerActions: seq[BuildActionDef] = @[]

    # The files `ct` READS ON STARTUP, as opposed to the ones the product
    # merely ships. `ct` resolves them under `<prefix>/config/` (`configDir`
    # in src/common/config.nim), and on a profile with no
    # `~/.config/codetracer/.config.yaml` yet, `loadConfig` COPIES
    # `default_config.yaml` there before doing anything else — so a tree
    # without them does not degrade, it dies with an uncaught OSError on the
    # first command that loads config. They are collected here so the `ct`
    # target below can name them; see the comment at that call.
    var ctStartupAssets: seq[BuildTargetDef] = @[]

    if fileExists("src/config/default_layout.json"):
      let defaultLayout = fs.copyFile(
        source = "src/config/default_layout.json",
        output = buildDebugPath("config/default_layout.json"))
      ctStartupAssets.add(target("config-default-layout-json", defaultLayout))
      codetracerActions.add(defaultLayout)

    if fileExists("src/config/default_config.yaml"):
      let defaultConfig = fs.copyFile(
        source = "src/config/default_config.yaml",
        output = buildDebugPath("config/default_config.yaml"))
      ctStartupAssets.add(target("config-default-config-yaml", defaultConfig))
      codetracerActions.add(defaultConfig)

    let hasFrontendInputs =
      fileExists("src/frontend/ui_js.nim") and
      fileExists("src/frontend/index.nim") and
      fileExists("src/frontend/subwindow.nim") and
      fileExists("src/frontend/index.html") and
      fileExists("src/frontend/subwindow.html") and
      fileExists("src/helpers.js")
    let hasDbBackendRecordInput = fileExists("src/ct/db_backend_record.nim")
    let hasCtInput = fileExists("src/ct/codetracer.nim")

    # See ReproCargoSlot. Two steps, because the compiler the Cargo actions
    # run is not on a shell action's PATH: the engine provisions it onto the
    # Cargo edge alone, as a sub-tool.
    #
    # 1. The PROBE, built by the same `cargo.build` machinery as the real
    #    crates, so it gets the same provisioned toolchain. Its build script
    #    records the absolute path of the rustc Cargo resolved
    #    (ci/lib/repro-cargo-probe/build.rs). Cacheable: the engine keys it on
    #    the cargo tool's identity, so it rebuilds when the toolchain changes,
    #    which is exactly when its answer changes. Its target is inside the
    #    slot root but is not a slot, so nothing rotates or reaps it.
    # 2. The SLOT, uncacheable so it runs on every build before either real
    #    Cargo action can write into the slot: the refusals (a link, another
    #    user's directory, an object the build did not put there, another
    #    checkout's marker) must hold every time, and a compiler change must
    #    be seen before Cargo mixes two compilers' artefacts in one target.
    const reproCargoProbeBinary =
      "build/repro-cargo-targets/probe/debug/ct-repro-cargo-probe" & ExeSuffix
    let reproCargoProbe = cargo.build(
      locked = true,
      manifestPath = "ci/lib/repro-cargo-probe/Cargo.toml",
      targetDir = "build/repro-cargo-targets/probe",
      actionId = "repro-cargo-compiler-probe",
      extraInputs = @[
        "ci/lib/repro-cargo-probe/Cargo.toml",
        "ci/lib/repro-cargo-probe/Cargo.lock",
        "ci/lib/repro-cargo-probe/build.rs",
        "ci/lib/repro-cargo-probe/src/main.rs"
      ],
      extraOutputs = @[reproCargoProbeBinary])
    let reproCargoTargetSlot = ctShell(
      actionIdValue = "repro-cargo-target-slot",
      commandValue = "bash ci/lib/repro-cargo-slot.sh --rustc-probe " &
        reproCargoProbeBinary & " .",
      extraInputsValue = ["ci/lib/repro-cargo-slot.sh", "ci/lib/nim-cache-root.sh",
        reproCargoProbeBinary],
      afterValue = [reproCargoProbe],
      cacheableValue = false)

    if fileExists("src/backend-manager/Cargo.toml"):
      let sessionManagerBinary =
        ReproCargoSlot & "/backend_manager_target/release/session-manager" &
          ExeSuffix
      let sessionManagerBuild = cargo.build(
        locked = true,
        release = true,
        manifestPath = "src/backend-manager/Cargo.toml",
        targetDir = ReproCargoSlot & "/backend_manager_target",
        actionId = "backend-session-manager-cargo",
        after = @[reproCargoTargetSlot],
        extraInputs = @[
          "src/backend-manager/Cargo.toml",
          "src/backend-manager/Cargo.lock"
        ],
        extraOutputs = @[sessionManagerBinary])
      let sessionManager = fs.copyFile(
        source = sessionManagerBinary,
        output = buildDebugPath("bin/session-manager" & ExeSuffix),
        actionId = "backend-session-manager",
        after = @[sessionManagerBuild])
      target("session-manager", sessionManager)
      codetracerActions.add(sessionManager)

    if fileExists("src/db-backend/Cargo.toml"):
      let replayServerBinary =
        ReproCargoSlot & "/db_backend_target/debug/replay-server" & ExeSuffix
      # The emulator library `replay-server` links. Its only run-time search
      # path is its own directory (`$ORIGIN` / `@loader_path`, set in
      # src/db-backend/build.rs, which deploys the library beside the binary
      # in the profile directory), so the installed copy below needs the
      # library installed beside it too. It used to find it through an
      # rpath into the Cargo target's `out/` (`/tmp/codetracer/...` here),
      # which macOS's /tmp cleanup emptied (2026-10-12).
      const emulatorLibraryName =
        when defined(windows): "mcr_emulator.dll"
        elif defined(macosx): "libmcr_emulator.dylib"
        else: "libmcr_emulator.so"
      let emulatorLibrary =
        ReproCargoSlot & "/db_backend_target/debug/" & emulatorLibraryName
      let replayServerBuild = cargo.build(
        locked = true,
        manifestPath = "src/db-backend/Cargo.toml",
        targetDir = ReproCargoSlot & "/db_backend_target",
        actionId = "db-replay-server-cargo",
        after = @[reproCargoTargetSlot],
        extraInputs = @[
          "src/db-backend/Cargo.toml",
          "src/db-backend/Cargo.lock",
          "src/db-backend/build.rs",
          "libs/tree-sitter-nim/grammar.js",
          "libs/tree-sitter-nim/src/parser.c",
          "libs/tree-sitter-nim/src/scanner.c"
        ],
        extraOutputs = @[replayServerBinary, emulatorLibrary])
      let replayServer = fs.copyFile(
        source = replayServerBinary,
        output = buildDebugPath("bin/replay-server" & ExeSuffix),
        actionId = "db-replay-server",
        after = @[replayServerBuild])
      let replayServerEmulator = fs.copyFile(
        source = emulatorLibrary,
        output = buildDebugPath("bin/" & emulatorLibraryName),
        actionId = "db-replay-server-emulator-library",
        after = @[replayServerBuild])
      # `replay-server` names a replay-server THAT STARTS: the binary and the
      # library it loads from beside itself.
      target("replay-server", [replayServer, replayServerEmulator])
      codetracerActions.add(replayServer)
      codetracerActions.add(replayServerEmulator)

    # Nim cache dirs. Both platforms derive the root from the ambient
    # temporary directory (``%TEMP%`` on Windows, ``$TMPDIR`` on POSIX,
    # falling back to ``/tmp`` when unset or empty) rather than hardcoding
    # one host-global path. Hardcoding ``/tmp/ct-nim-cache`` made every
    # checkout, worktree and sandboxed build on the machine share a single
    # object directory keyed only by target name, so two builds of the same
    # target from different source roots overwrote each other's ``.o`` files
    # and produced undefined-reference link failures. The nimcache path is
    # consumed raw by nim.exe (not via bash), so backslash mixing is OK.
    #
    # HONOURING ``$TMPDIR`` WAS NOT ENOUGH, and the paragraph above used to
    # stop there and claim the defect fixed. ``$TMPDIR`` is per-USER on macOS
    # and usually unset on Linux, so on the machine this is developed on it
    # resolves to one directory for every checkout — which is the collision it
    # was supposed to end, with an extra step. It helps only the callers that
    # already scope their own temp directory (sandboxes, some CI runners), and
    # those are not the common case.
    #
    # So the checkout itself is in the key. ``getCurrentDir()`` is the source
    # root the build is running in — the same discrimination
    # ``ci/lib/nim-cache-root.sh`` makes for the shell gates, which see the
    # identical problem from the identical cause.
    #
    # FNV-1a WRITTEN OUT RATHER THAN ``std/hashes``: this value names a
    # directory that must be found again on the next build, and ``hash()``
    # offers no cross-version stability guarantee — a Nim upgrade would
    # silently orphan every cache. This is fixed by definition. It is not a
    # security boundary and does not need to be; it needs to differ when the
    # path differs.
    let ctNimCacheKey = block:
      var h: uint64 = 0xcbf29ce484222325'u64
      for ch in getCurrentDir():
        h = h xor uint64(ord(ch))
        h = h * 0x100000001b3'u64
      toHex(h, 16).toLowerAscii()

    let ctNimCacheBase =
      when defined(windows):
        (getEnv("TEMP") / "ct-nim-cache").replace('\\', '/')
      else:
        (if getEnv("TMPDIR").len > 0: getEnv("TMPDIR") else: "/tmp") /
          "ct-nim-cache"

    # The basename is kept alongside the digest only so that a human reading
    # the directory listing can tell the checkouts apart; the digest is what
    # makes them distinct.
    let ctNimCacheRoot =
      ctNimCacheBase / (getCurrentDir().lastPathPart & "-" & ctNimCacheKey)

    if fileExists("src/ct/db_backend_record.nim"):
      let dbBackendRecord = ctNative(
        nimcachePath = ctNimCacheRoot & "/db_backend_record_codetracer_binary",
        outputPath = buildDebugPath("bin/db-backend-record"),
        sourcePath = "src/ct/db_backend_record.nim")
      target("db-backend-record", dbBackendRecord)
      codetracerActions.add(dbBackendRecord)

    if fileExists("src/ct/codetracer.nim"):
      let ct = ctNative(
        nimcachePath = ctNimCacheRoot & "/codetracer_codetracer_binary",
        outputPath = buildDebugPath("bin/ct"),
        sourcePath = "src/ct/codetracer.nim")
      # `ct` names a ct THAT STARTS: the binary plus the startup assets it
      # reads out of `<prefix>/config/`. The name used to be attached to the
      # compile alone, so `repro build ct` scheduled exactly one action and
      # produced a `bin/ct` with no `config/` beside it. That is how
      # reprobuild's Test job — `CODETRACER_REPROBUILD_TARGET=ct`, then
      # `$CT_BIN test --incremental` — kept turning its mainline red on
      # scripts/require-runtime-assets.sh, which runs at the end of EVERY
      # build-once.sh build and is right to: the tree it was handed could not
      # run `ct`.
      #
      # Fixed here rather than by letting callers name the three targets
      # themselves. The guard applies to every build regardless of target, so
      # "ask for `ct`, get something that cannot start" is a trap for the next
      # caller as much as it was for this one, and the composition it would
      # have to spell is not discoverable from the target list.
      #
      # `ct-binary` keeps a handle on the compile alone — for "relink the
      # binary, skip the copies" — and is the id the build progress line
      # shows for that action.
      target("ct-binary", ct)
      aggregate("ct", actions = @[ct], targets = ctStartupAssets)
      codetracerActions.add(ct)

    var auxiliaryActionIds: seq[string] = @[]

    if fileExists("src/ct_test/ct_test.nim"):
      # The standalone cross-language test driver (`ct-test test discover` /
      # `ct-test test run`). The same engine is reachable as `ct test …`, but
      # `ct` links the whole CodeTracer product (Electron-facing frontend
      # plumbing, db-backend bridges, the recorder stack); consumers that only
      # want discovery/run — CI, sibling repos, reprobuild's dev shell — should
      # not have to build and ship that closure. Hence a separate, small
      # binary from the same sources.
      #
      # CTC-3i: this target IS part of the shipped product. `ct test run`
      # hands the run to the `ct-test` installed beside `ct`
      # (src/ct_test/ct_test_delegate.nim), so it joins `codetracerActions`
      # below: the default `codetracer` aggregate builds it into the same
      # `bin/` as `ct`, and `macos-app` / `windows-app`, whose `after` is
      # `codetracerActions`, copy it into the bundle with the rest of that
      # tree. It used to be kept out as "an auxiliary tool", which is why no
      # package could run `ct test run`. It stays in `auxiliaryActionIds` for
      # the source-subset graph below only, where it remains opt-in;
      # `repro build ct-test` builds it alone.
      #
      # The `target()` call below is not what makes that selector resolve —
      # the output's basename already contributes the same implicit name, and
      # `repro build ct-test` keeps working with the call renamed. It is here
      # so the name this binary is built by is stated at its declaration
      # rather than inferred from a path, and so renaming the output cannot
      # silently rename the target.
      #
      # It does NOT go through `ctNative`, and both departures are load-bearing:
      #
      #   * `--mm:orc`, not `ctNative`'s `--mm:refc`. `test run` executes the
      #     discovered tests on a worker pool (`run_orchestration.runUnits`),
      #     and the workers share the `RunUnit`/`TestItem` sequences with the
      #     spawning thread. Under refc every thread owns a private heap, so
      #     that sharing is undefined behaviour — a refc build of this exact
      #     source SIGSEGVs inside the worker loop on the first `test run`,
      #     before a single result exists, while `test discover`
      #     (single-threaded) survives. ORC shares one heap, so the workers run
      #     and a summary comes out. (This is also why the `ct` binary, which
      #     is refc for the rest of CodeTracer's sake, hands `test run` to
      #     this binary rather than running it.)
      #
      #     ORC used to be only the precondition and not the whole of it: with
      #     21 or more workers the process also aborted in the allocator while
      #     `runUnits` tore down, after the summary had been written. That was
      #     a lifetime bug, not a collector choice — worker-allocated results
      #     were freed after their threads had exited — and it is fixed at the
      #     source by `run_orchestration.runUnits`' `ResultHandoff`. No
      #     `--threads` cap is needed or wanted: `test run` is expected to exit
      #     0 at any thread count on this ORC build.
      #
      #   * no `NativeDefines`, no `NativePassL`, no `NativeDynlibOverrides`.
      #     Those carry `-lssl -lcrypto -lsqlite3 -lpcre -lzip` and the
      #     chronicles/ctDevTree/ssl define set that the CodeTracer product needs;
      #     `ct-test` links none of them (its whole non-stdlib dependency set
      #     is `src/ct_test/**` plus runquota's process/host libraries). Pulling
      #     them in only made this target unbuildable anywhere CodeTracer's full
      #     native library set is absent — e.g. reprobuild's dev shell, which is
      #     exactly where this tool is meant to run.
      let ctTest = nim.c(
        mm = "orc",
        threadsOn = true,
        hintsOff = true,
        warningsOff = true,
        disabledHints = DisabledNimHints,
        disabledWarnings = DisabledCaseTransitionWarning,
        debugInfo = true,
        lineDirOn = true,
        stacktraceOn = true,
        linetraceOn = true,
        boundChecksOn = true,
        nimcache = ctNimCacheRoot & "/ct_test_codetracer_binary",
        paths = CodeTracerNimPaths,
        output = buildDebugPath("bin/ct-test" & (when defined(windows): ".exe" else: "")),
        extraOutputs = when defined(macosx):
          @[buildDebugPath("bin/ct-test.dSYM")]
        else:
          @[],
        source = "src/ct_test/ct_test.nim")
      # THE C BACKEND AND THE DEBUG-INFO PASS ARE SUB-TOOLS HERE TOO.
      #
      # Same rule as `ctNative` above (see its "NAMING ANY REF MAKES THIS
      # EDGE'S `PATH` HERMETIC" note): `nim c` shells out to a bare
      # `clang`/`gcc`, and on macOS runs `dsymutil` after the link. Without
      # these refs the edge inherited the developer's `PATH`, found
      # `/usr/bin/clang` (the xcode-select shim, a SIP binary), and the
      # monitor substituted the real Command Line Tools clang with `SDKROOT`
      # scrubbed. Measured 2026-10-28 on aarch64-darwin (CLT selected):
      # `repro build ct-test` died on `'string.h' file not found`. Naming the
      # Nix clang gives the edge the wrapped compiler that carries its own
      # libc/SDK include paths, exactly as `ct-binary` already gets.
      block:
        const CtTestBackendCompiler =
          when defined(macosx): "clang"
          else: "gcc"
        appendRegisteredActionToolIdentityRefs(ctTest.id,
          [CtTestBackendCompiler])
        when defined(macosx):
          appendRegisteredActionToolIdentityRefs(ctTest.id, ["dsymutil"])
      target("ct-test", ctTest)
      codetracerActions.add(ctTest)
      auxiliaryActionIds.add(ctTest.id)

    # The io-mon file monitor `ct test run` captures the files its tests read
    # with: the `io-mon` CLI and its interpose shim, built into this build
    # tree's `bin/` and `lib/`, where `ct-test` and io-mon look for them
    # (scripts/build-io-mon.sh names both lookups). It joins
    # `codetracerActions`, so `macos-app` and `windows-app`, which copy this
    # whole tree, put both in the `.app` and the installer beside `ct-test`,
    # and a development `ct test run` finds them too. Without them a packaged
    # `ct test run` cannot tell which files its tests read: it issues every
    # certificate with `read_set = not-captured` and `untracked = true`, and can
    # never withhold one for an untracked file a test read.
    #
    # scripts/build-io-mon.sh builds them by io-mon's own recipe from the
    # io-mon checkout beside this one, which is the revision `repro.lock` pins
    # (the lanes provision siblings from it). The Nix package and the AppImage
    # build the same pair with the same recipe (`ct-io-mon`,
    # nix/packages/default.nix).
    #
    # Left out when io-mon or a library it builds on is not checked out beside
    # this repository, so a checkout without them still builds `ct`.
    # `macos-app` and `windows-app` then refuse to stage a bundle without the
    # monitor, naming what is missing, rather than ship one whose
    # `ct test run` silently captures nothing.
    var ioMonMissingSiblings: seq[string]
    for sibling in ["io-mon", "nim-stackable-hooks", "nim-shm-gset"]:
      if siblingPath(workspaceRootPath, sibling).len == 0:
        ioMonMissingSiblings.add(sibling)
    # What `macos-app` and `windows-app` say when the tree has no monitor:
    # the siblings this checkout lacks, by name, or (when none is missing) the
    # action that builds it.
    let ioMonRefusalReason =
      if ioMonMissingSiblings.len > 0:
        "not checked out beside this repository: " &
          ioMonMissingSiblings.join(", ") &
          "; the ct-io-mon action builds the monitor from them"
      else:
        "the ct-io-mon action did not build it"
    block ctIoMonMonitor:
      if ioMonMissingSiblings.len > 0:
        break ctIoMonMonitor
      const
        ioMonShimFile =
          when defined(windows): "librepro_monitor_shim.dll"
          elif defined(macosx): "librepro_monitor_shim.dylib"
          else: "librepro_monitor_shim.so"
        ioMonBackendCompiler = (when defined(macosx): "clang" else: "gcc")
      # The shim's C backend and its compiler and linker executables bound to
      # the declared tool, as io-mon's own repro.nim binds them.
      const ioMonShimArgs = "--cc:" & ioMonBackendCompiler &
        " --" & ioMonBackendCompiler & ".exe:" & ioMonBackendCompiler &
        " --" & ioMonBackendCompiler & ".linkerexe:" & ioMonBackendCompiler
      let ioMonBuild = ctShell(
        "ct-io-mon",
        "bash scripts/build-io-mon.sh " & buildDebugRoot() &
          " build/io-mon-nimcache",
        extraInputsValue = @["scripts/build-io-mon.sh"],
        extraOutputsValue = @[
          buildDebugPath("bin/io-mon" & ExeSuffix),
          buildDebugPath("lib/" & ioMonShimFile)
        ],
        extraEnvValue = @[("IO_MON_SHIM_ARGS", ioMonShimArgs)])
      # The tools io-mon's own repro.nim declares for these two builds: the
      # scripts run bash, Nim and its C backend inside the action's isolated
      # PATH. Each name must also be a package this recipe defines: a
      # reference to a name no package defines resolves to nothing, and the
      # action runs without it.
      appendRegisteredActionToolIdentityRefs(ioMonBuild.id,
        ["bash", "nim", ioMonBackendCompiler, "mkdir"])
      when defined(windows):
        appendRegisteredActionToolIdentityRefs(ioMonBuild.id, ["install-file"])
      else:
        appendRegisteredActionToolIdentityRefs(ioMonBuild.id,
          ["dirname", "uname"])
      when defined(linux):
        appendRegisteredActionToolIdentityRefs(ioMonBuild.id,
          ["mv", "rmdir", "sed", "readelf"])
      when defined(macosx):
        # The shim is built for arm64 and arm64e; clang merges the two
        # slices with `lipo` (repro_support/darwin_shell_tools.nim).
        appendRegisteredActionToolIdentityRefs(ioMonBuild.id, ["lipo"])
      target("ct-io-mon", ioMonBuild)
      codetracerActions.add(ioMonBuild)

    if fileExists("src/plugin-host/engine/Cargo.toml"):
      # The WebAssembly plugin host (Extensibility-Model.md §11.9): its engine
      # layer, wasmi only, as a static library, then `ct-plugin-host` linked
      # against it, into the build output's `bin/` beside the front-ends that
      # find it there (src/common/plugin_host_path.nim). The macOS app and the
      # product parity check (ci/build/linux-products-baseline.txt) take it
      # from there.
      let pluginEngineLib =
        ReproCargoSlot & "/plugin_host_engine_target/release/" &
          (when defined(windows): "ct_plugin_engine.lib"
           else: "libct_plugin_engine.a")
      let pluginEngineBuild = cargo.build(
        locked = true,
        release = true,
        noDefaultFeatures = true,
        features = "wasmi",
        manifestPath = "src/plugin-host/engine/Cargo.toml",
        targetDir = ReproCargoSlot & "/plugin_host_engine_target",
        actionId = "plugin-host-engine-cargo",
        after = @[reproCargoTargetSlot],
        extraInputs = @[
          "src/plugin-host/engine/Cargo.toml",
          "src/plugin-host/engine/Cargo.lock",
          "src/plugin-host/engine/src/lib.rs"
        ],
        extraOutputs = @[pluginEngineLib])
      let pluginHost = nim.c(
        mm = "orc",
        threadsOn = true,
        hintsOff = true,
        warningsOff = true,
        defines = @["release", "ctPluginEngineLib=" & pluginEngineLib],
        nimcache = ctNimCacheRoot & "/ct_plugin_host",
        paths = CodeTracerNimPaths & @["src/frontend/viewmodel"],
        output = buildDebugPath("bin/ct-plugin-host" & ExeSuffix),
        extraInputs = @[pluginEngineLib],
        after = @[pluginEngineBuild],
        source = "src/plugin-host/ct_plugin_host.nim")
      block:
        const PluginHostBackendCompiler =
          when defined(macosx): "clang"
          else: "gcc"
        appendRegisteredActionToolIdentityRefs(pluginHost.id,
          [PluginHostBackendCompiler])
      target("ct-plugin-host", pluginHost)
      codetracerActions.add(pluginHost)

    if hasFrontendInputs and hasDbBackendRecordInput and hasCtInput:
      let codetracer = aggregate("codetracer",
        actions = codetracerActions,
        targets = @[frontend])
      defaultBuildAction(codetracer)

      when defined(macosx):
        let macosApp = ctShell(
          "macos-app",
          "set -eu\n" &
          "APP_ROOT=non-nix-build/CodeTracer.app\n" &
          "CONTENTS=\"$APP_ROOT/Contents\"\n" &
          "MACOS=\"$CONTENTS/MacOS\"\n" &
          "RESOURCES=\"$CONTENTS/Resources\"\n" &
          "rm -rf \"$APP_ROOT\"\n" &
          "mkdir -p \"$MACOS\" \"$RESOURCES\"\n" &
          "python3 scripts/check-shipped-renderer.py " & buildDebugPath("ui.js") & "\n" &
          "cp -a " & buildDebugPath(".") & "/. \"$MACOS\"/\n" &
          # The io-mon monitor `ct test run` captures its tests' reads with
          # (`ct-io-mon` above): `bin/io-mon` beside `ct-test`, the shim in
          # `lib/`. A bundle without it would install cleanly and never
          # capture a read, so it is refused here, before it is staged.
          "if [ ! -x \"$MACOS/bin/io-mon\" ] || " &
            "[ ! -f \"$MACOS/lib/librepro_monitor_shim.dylib\" ]; then\n" &
          "  echo 'macos-app: the build tree has no io-mon monitor " &
            "(bin/io-mon, lib/librepro_monitor_shim.dylib): " &
            ioMonRefusalReason & ".' >&2\n" &
          "  exit 1\n" &
          "fi\n" &
          "mkdir -p \"$MACOS/bin\" \"$MACOS/src\"\n" &
          "cp resources/electron \"$MACOS/bin/electron\"\n" &
          "cp src/helpers.js \"$MACOS/src/helpers.js\"\n" &
          "cp src/helpers.js \"$MACOS/helpers.js\"\n" &
          # `cp -a node_modules` used to sit here, and `cp -a` implies `-d`:
          # it preserves symlinks. In a Nix dev shell `node_modules` IS a
          # symlink into the store (nix/shells/ci-base.nix and
          # scripts/build-once.sh both create it that way), so the .app shipped
          # to users carried
          #
          #   Contents/MacOS/node_modules
          #     -> /nix/store/dfpgz…-node-modules-derivation/bin/node_modules
          #
          # an ABSOLUTE path into the build machine's store. Measured on the
          # published `CodeTracer-latest-arm64.dmg` (downloaded 2026-09-03,
          # built 2026-08-30): 566 regular files in the whole bundle, no
          # dependency tree at all. It resolved on the builder and on the
          # `dmg-lib-check` runner because those are the same self-hosted
          # aarch64-darwin host, which is why no release check ever saw it.
          #
          # The stager copies the CONTENTS, pruned to the production closure —
          # both halves, because dereferencing alone would ship the development
          # tree (measured here: 550 packages / 26,452 files / 297.6 MB outside
          # the closure) that the AppImage stopped shipping in 0d5ad67d.
          "if [ -e node_modules ]; then\n" &
          "  python3 scripts/stage-desktop-node-modules.py stage " &
            "node_modules \"$MACOS/node_modules\"\n" &
          "fi\n" &
          "if [ -e \"$MACOS/bin/ct\" ]; then\n" &
          "  mv \"$MACOS/bin/ct\" \"$MACOS/bin/ct_unwrapped\"\n" &
          "  cat >\"$MACOS/bin/ct\" <<'EOF'\n" &
          "#!/usr/bin/env bash\n" &
          "HERE=$(cd \"$(dirname \"$(dirname \"$0\")\")\" && pwd)\n" &
          "export CODETRACER_PREFIX=\"$HERE\"\n" &
          "export PATH=\"$HERE/bin:${PATH}\"\n" &
          "exec \"$HERE/bin/ct_unwrapped\" \"$@\"\n" &
          "EOF\n" &
          "  chmod +x \"$MACOS/bin/ct\"\n" &
          "fi\n" &
          "if [ -n \"${CT_SANDBOX_TOOLS_DIR:-}\" ] && " &
            "{ [ -x \"$CT_SANDBOX_TOOLS_DIR/usr/bin/iconutil\" ] || " &
              "[ -x \"$CT_SANDBOX_TOOLS_DIR/bin/iconutil\" ]; }; then\n" &
          "  iconutil -c icns resources/Icon.iconset --output \"$RESOURCES/CodeTracer.icns\"\n" &
          "else\n" &
          "  python3 - \"$RESOURCES/CodeTracer.icns\" <<'PY'\n" &
          "import struct\n" &
          "import sys\n" &
          "from pathlib import Path\n" &
          "\n" &
          "# Fallback for hosts without a non-SIP iconutil drop-in. When\n" &
          "# CT_SANDBOX_TOOLS_DIR contains iconutil, the branch above uses the\n" &
          "# normal macOS tool and lets the monitor rewrite it through\n" &
          "# nim-stackable-hooks/io-mon sandbox-tools propagation.\n" &
          "iconset = Path('resources/Icon.iconset')\n" &
          "entries = [\n" &
          "    ('icp4', 'icon_16x16.png'),\n" &
          "    ('icp5', 'icon_32x32.png'),\n" &
          "    ('icp6', 'icon_32x32@2x.png'),\n" &
          "    ('ic07', 'icon_128x128.png'),\n" &
          "    ('ic08', 'icon_256x256.png'),\n" &
          "    ('ic09', 'icon_512x512.png'),\n" &
          "    ('ic10', 'icon_512x512@2x.png'),\n" &
          "]\n" &
          "payload = bytearray()\n" &
          "for code, name in entries:\n" &
          "    data = (iconset / name).read_bytes()\n" &
          "    payload += code.encode('ascii') + struct.pack('>I', len(data) + 8) + data\n" &
          "Path(sys.argv[1]).write_bytes(b'icns' + struct.pack('>I', len(payload) + 8) + payload)\n" &
          "PY\n" &
          "fi\n" &
          "YEAR=$(sed -n 's/.*CodeTracerYear\\* = //p' src/ct/version.nim | head -n1)\n" &
          "MONTH=$(printf '%02d' \"$(sed -n 's/.*CodeTracerMonth\\* = //p' src/ct/version.nim | head -n1)\")\n" &
          "BUILD=$(sed -n 's/.*CodeTracerBuild\\* = //p' src/ct/version.nim | head -n1)\n" &
          "VERSION=\"$YEAR.$MONTH.$BUILD\"\n" &
          "cp resources/Info.plist \"$CONTENTS/Info.plist\"\n" &
          "sed \"s/CFBundleShortVersionString.*/CFBundleShortVersionString<\\/key><string>$VERSION<\\/string>/g\" \"$CONTENTS/Info.plist\" >\"$CONTENTS/Info.plist.tmp\"\n" &
          "mv \"$CONTENTS/Info.plist.tmp\" \"$CONTENTS/Info.plist\"\n" &
          "sed \"s/CFBundleVersion.*/CFBundleVersion<\\/key><string>$VERSION<\\/string>/g\" \"$CONTENTS/Info.plist\" >\"$CONTENTS/Info.plist.tmp\"\n" &
          "mv \"$CONTENTS/Info.plist.tmp\" \"$CONTENTS/Info.plist\"\n" &
          "rm -f \"$CONTENTS/node_modules\"\n" &
          "ln -s MacOS/node_modules \"$CONTENTS/node_modules\"\n" &
          "ELECTRON_APP=\"$MACOS/node_modules/electron/dist/Electron.app\"\n" &
          "if [ -d \"$ELECTRON_APP\" ]; then\n" &
          "  cp \"$CONTENTS/Info.plist\" \"$ELECTRON_APP/Contents/Info.plist\"\n" &
          "  cp \"$RESOURCES/CodeTracer.icns\" \"$ELECTRON_APP/Contents/Resources/\"\n" &
          "  sed 's/<string>bin\\/ct/<string>Electron/g' \"$ELECTRON_APP/Contents/Info.plist\" >\"$ELECTRON_APP/Contents/Info.plist.tmp\"\n" &
          "  mv \"$ELECTRON_APP/Contents/Info.plist.tmp\" \"$ELECTRON_APP/Contents/Info.plist\"\n" &
          "fi\n" &
          "FRAMEWORKS=\"$CONTENTS/Frameworks\"\n" &
          "mkdir -p \"$FRAMEWORKS\"\n" &
          "is_bundle_dep() { case \"$1\" in /nix/store/*|/tmp/*) return 0 ;; *) return 1 ;; esac; }\n" &
          "copy_bundle_dep() {\n" &
          "  dep=\"$1\"\n" &
          "  base=$(basename \"$dep\")\n" &
          "  dest=\"$FRAMEWORKS/$base\"\n" &
          "  if [ ! -e \"$dest\" ]; then\n" &
          "    cp -L \"$dep\" \"$dest\"\n" &
          "    chmod u+w \"$dest\"\n" &
          "    printf '%s\\n' \"$dest\" >>\"$FRAMEWORKS/.deps.queue\"\n" &
          "  fi\n" &
          "}\n" &
          "bundle_deps_for() {\n" &
          "  otool -L \"$1\" 2>/dev/null | awk '/^[[:space:]]*\\/(nix\\/store|tmp)\\// { print $1 }'\n" &
          "}\n" &
          ": >\"$FRAMEWORKS/.deps.queue\"\n" &
          # `lib/` as well as `bin/`: io-mon's shim lives there (its own
          # discovery reads `<bin>/../lib`), and it is a Mach-O like the
          # programs beside it, so its load commands are rewritten and it is
          # re-signed with them. `lib/` is the same depth below `Contents`
          # as `bin/`, so the same `../../Frameworks` prefix reaches it.
          "find \"$MACOS/bin\" \"$MACOS/lib\" -type f -print | while IFS= read -r binary; do\n" &
          "  [ -x \"$binary\" ] || continue\n" &
          "  bundle_deps_for \"$binary\" | while IFS= read -r dep; do copy_bundle_dep \"$dep\"; done\n" &
          "done\n" &
          "while [ -s \"$FRAMEWORKS/.deps.queue\" ]; do\n" &
          "  queue=\"$FRAMEWORKS/.deps.queue\"\n" &
          "  next=\"$FRAMEWORKS/.deps.next\"\n" &
          "  mv \"$queue\" \"$next\"\n" &
          "  : >\"$queue\"\n" &
          "  while IFS= read -r dylib; do\n" &
          "    bundle_deps_for \"$dylib\" | while IFS= read -r dep; do copy_bundle_dep \"$dep\"; done\n" &
          "  done <\"$next\"\n" &
          "  rm -f \"$next\"\n" &
          "done\n" &
          "rm -f \"$FRAMEWORKS/.deps.queue\"\n" &
          "rewrite_macho_deps() {\n" &
          "  file=\"$1\"\n" &
          "  prefix=\"$2\"\n" &
          "  bundle_deps_for \"$file\" | while IFS= read -r dep; do\n" &
          "    base=$(basename \"$dep\")\n" &
          "    if [ -e \"$FRAMEWORKS/$base\" ]; then\n" &
          "      install_name_tool -change \"$dep\" \"$prefix/$base\" \"$file\"\n" &
          "    fi\n" &
          "  done\n" &
          "}\n" &
          # `../../`, NOT `../`. These binaries live in `Contents/MacOS/bin`,
          # so one level up is `Contents/MacOS` and the Frameworks directory is
          # two. The published 2026-08-30 dmg shipped `../` and every native
          # program in it died before main():
          #
          #   dyld[65642]: Library not loaded:
          #       @executable_path/../Frameworks/libcrypto.3.dylib
          #     Reason: tried: '.../Contents/MacOS/Frameworks/libcrypto.3.dylib'
          #       (no such file)
          #
          # The library was never missing -- all ten were in Contents/Frameworks
          # the whole time. Only the load command was wrong, which is why a gate
          # that walks symlinks and file trees could not see it;
          # ci/test/macho-closure.py reads the load commands themselves.
          #
          # `@loader_path` rather than `@executable_path`: for a main executable
          # the two are identical, but this loop rewrites whatever in `bin/` has
          # the exec bit, and if a dylib ever lands there @executable_path would
          # silently mean some other program's directory. @loader_path is the
          # file's own directory in every case.
          "find \"$MACOS/bin\" \"$MACOS/lib\" -type f -print | while IFS= read -r binary; do\n" &
          "  [ -x \"$binary\" ] || continue\n" &
          # Copied from the Nix store, which is 0555/0444, and install_name_tool
          # writes in place -- the same read-only trap that stopped patchelf in
          # the AppImage closure pass (1f7ca8dd).
          "  chmod u+w \"$binary\"\n" &
          "  rewrite_macho_deps \"$binary\" '@loader_path/../../Frameworks'\n" &
          "done\n" &
          "find \"$FRAMEWORKS\" -type f -print | while IFS= read -r dylib; do\n" &
          "  chmod u+w \"$dylib\"\n" &
          "  install_name_tool -id \"@rpath/$(basename \"$dylib\")\" \"$dylib\" 2>/dev/null || true\n" &
          "  rewrite_macho_deps \"$dylib\" '@loader_path'\n" &
          "done\n" &
          # Re-sign LAST, after every load-command edit. Editing a Mach-O
          # invalidates the signature it was carrying, and on arm64 an invalid
          # signature is not a link error -- the kernel kills the process, which
          # looks nothing like the dyld message above and sends the next reader
          # hunting the wrong defect. The shipped binaries are `adhoc,
          # linker-signed`, so ad-hoc (`-s -`) is what restores them in kind.
          #
          # Not `--deep`: it is deprecated and it re-signs nested code that this
          # loop already covers file by file. Frameworks first, then bin/, so a
          # signature is never invalidated by a later edit to something it
          # contains.
          "find \"$FRAMEWORKS\" -type f -print | while IFS= read -r dylib; do\n" &
          "  codesign -s - --force \"$dylib\" 2>/dev/null || true\n" &
          "done\n" &
          "find \"$MACOS/bin\" \"$MACOS/lib\" -type f -print | while IFS= read -r binary; do\n" &
          "  [ -x \"$binary\" ] || continue\n" &
          "  codesign -s - --force \"$binary\" 2>/dev/null || true\n" &
          "done\n" &
          # The design system's font files, into the bundle beside its
          # stylesheets, and the stylesheets and pages pointed at them.  The
          # stylesheets name the fonts by the development tree's path
          # (`../../../../libs/...`), which from `Contents/MacOS/frontend/styles`
          # lands on `CodeTracer.app/libs` — not part of the bundle — so the
          # published app drew every text in a stand-in face.  One script for
          # every package (see its header); it fails the build if a font is
          # missing rather than ship a bundle without them.
          "pages=\"\"\n" &
          "for page in index.html subwindow.html src/index.html src/subwindow.html; do\n" &
          "  if [ -f \"$MACOS/$page\" ]; then pages=\"$pages $MACOS/$page\"; fi\n" &
          "done\n" &
          "python3 scripts/package-design-system-fonts.py \"$MACOS/frontend/styles\" $pages\n" &
          # Shell completion: the scripts the bundle's own `ct completion
          # <shell>` prints, under the prefix's share/ (`Contents/MacOS` is
          # CODETRACER_PREFIX): share/bash-completion/completions/ct,
          # share/zsh/site-functions/_ct and
          # share/fish/vendor_completions.d/ct.fish, as the AppImage carries
          # them under its usr/share. A drag-installed .app has no install
          # step, so no shell reads them there; they are in the bundle for
          # whatever installs it to copy out. After the re-signing above:
          # an arm64 binary whose signature an edit invalidated is killed,
          # and the `ct` that prints them must be the one that ships.
          "sh scripts/release/ct-stage-completion.sh \"$MACOS/share\" \"$MACOS/bin/ct\"\n" &
          # LAST, because it has to see the finished tree.
          #
          # Six of the .app's eight symlinks come from `src/public/third_party/`
          # — committed links whose `../../../..` counts levels from the BUILD
          # TREE to the repository root. Copied into the bundle that same count
          # lands on `CodeTracer.app` itself, which has no `node_modules`, so
          # they are broken in the published dmg on every machine including the
          # builder's. `relink` re-aims them at the staged tree and FAILS on any
          # symlink it cannot resolve inside the bundle, so a future asset that
          # points outside is a red build rather than a missing panel.
          "python3 scripts/stage-desktop-node-modules.py relink " &
            "\"$APP_ROOT\" \"$MACOS/node_modules\"",
          extraInputsValue = @[
            "resources/electron",
            "resources/Icon.iconset",
            "resources/Info.plist",
            "src/ct/version.nim",
            "src/helpers.js",
            "node_modules",
            "scripts/build-once.sh",
            "scripts/release/ct-stage-completion.sh",
            # The stager and everything it reads: it computes the production
            # closure from the workspace manifest + lockfile through the same
            # module `ci/test/electron-supply-chain.sh` checks the artefact
            # against, so a change to any of them changes this bundle.
            "scripts/stage-desktop-node-modules.py",
            "ci/test/electron-supply-chain-closure.py",
            "node-packages/package.json",
            "node-packages/yarn.lock",
            # The fonts packaged into the bundle, and the script that does it.
            "scripts/package-design-system-fonts.py",
            "libs/codetracer-design-system"
          ],
          extraOutputsValue = @["non-nix-build/CodeTracer.app"],
          afterValue = codetracerActions & frontendActions & styleActions)
        target("macos-app", macosApp)

        # A process action, not `fs.preserveTree`. preserveTree mirrors a
        # SOURCE tree and lists that tree when this recipe is evaluated, but
        # CodeTracer.app is generated in this very build by `macos-app`
        # above. So it mirrored the PREVIOUS build's .app: on a fresh checkout
        # it staged nothing, and once the asset step dropped a file it failed
        # with `preserveTree source file disappeared before execution`
        # (`…/debug/continue_dark.svg`). It also wrote through what an older
        # staging had left: `dmg-staging/…/MacOS/node_modules` was a symlink
        # into /nix/store, and the copy followed it and died with `Permission
        # denied` on a tree only root could delete. Reprobuild refuses, when
        # the recipe is evaluated, a preserveTree whose source an `after`
        # action generates.
        #
        # So the staging is done afresh on every run, the way `macos-app`
        # builds the .app itself: `rm -rf` clears the previous staging
        # without following its links (a stale store symlink is unlinked,
        # its target untouched), and `cp -a` copies the finished bundle with
        # its symlinks and modes intact -- the relinked third-party links and
        # the exec bits on `MacOS/bin` that `macos-app` set up.
        let stagingApp = ctShell(
          "stage-app-for-dmg",
          "set -eu\n" &
          "STAGING=non-nix-build/dmg-staging\n" &
          "rm -rf \"$STAGING\"\n" &
          "mkdir -p \"$STAGING\"\n" &
          "cp -a non-nix-build/CodeTracer.app \"$STAGING/CodeTracer.app\"",
          extraInputsValue = @["non-nix-build/CodeTracer.app"],
          extraOutputsValue = @["non-nix-build/dmg-staging"],
          afterValue = @[macosApp])

        # No `rm -f CodeTracer.dmg` here, unlike `non-nix-build/build_dmg.sh`:
        # create-dmg's final `hdiutil convert` refuses an existing image
        # (`hdiutil: convert failed - File exists`), and the `create_dmg` typed
        # tool declares the .dmg as an output the engine removes before the
        # edge runs.
        let macosDmg = create_dmg(
          volname = "CodeTracer",
          background = "non-nix-build/dmg_background.png",
          windowPos = @["200", "120"],
          windowSize = @["600", "400"],
          iconSize = "100",
          icon = @["CodeTracer.app", "150", "200"],
          appDropLink = @["450", "200"],
          sandboxSafe = true,
          dmg = "non-nix-build/CodeTracer.dmg",
          src = "non-nix-build/dmg-staging",
          actionId = "macos-dmg",
          extraInputs = @[
            "non-nix-build/dmg_background.png"
          ],
          after = @[stagingApp]
        )
        target("dmg", macosDmg)


      when defined(windows):
        # Windows app staging — assembles the prebuilt CodeTracer tree
        # the NSIS installer bundles. The shape mirrors `macos-app`:
        # binaries land at `bin/`, the frontend bundle + Electron
        # runtime + node_modules live alongside, and the launcher
        # `ct.bat` is a thin wrapper that exports CODETRACER_PREFIX +
        # extends PATH before invoking the real `ct.exe`. The
        # installer's `File /r` then mirrors the staged tree under
        # `$PROGRAMFILES64\CodeTracer` so end-user paths match the
        # build-debug layout exactly.
        # windows-app staging — one ``node -e`` script in lieu of the
        # earlier ``ctShell("sh -c '...rm...mkdir...cp...mv...cat...'")``
        # to avoid the Git-Bash fork-emulation wedge. Each file op
        # runs in-process inside a single node.exe (one CreateProcessW
        # the shim handles cleanly; no bash sub-fork).
        let appRoot = "non-nix-build/CodeTracer-win"
        let buildDebugRootPath = buildDebugRoot()   # forward slashes
        let ctBatContents =
          "@echo off\r\n" &
          "setlocal\r\n" &
          "set \"HERE=%~dp0..\"\r\n" &
          "set \"CODETRACER_PREFIX=%HERE%\"\r\n" &
          "set \"PATH=%HERE%\\bin;%PATH%\"\r\n" &
          "\"%HERE%\\bin\\ct_unwrapped.exe\" %*\r\n"
        let windowsAppScript =
          "const fs=require('node:fs'),path=require('node:path');" &
          "const APP_ROOT=" & escape(appRoot) & ";" &
          "fs.rmSync(APP_ROOT,{recursive:true,force:true});" &
          "fs.mkdirSync(path.join(APP_ROOT,'bin'),{recursive:true});" &
          "fs.mkdirSync(path.join(APP_ROOT,'src'),{recursive:true});" &
          "fs.cpSync(" & escape(buildDebugRootPath) & ",APP_ROOT,{recursive:true});" &
          # The io-mon monitor `ct test run` captures its tests' reads with
          # (`ct-io-mon` above), refused here when absent, as `macos-app` does.
          "for(const p of ['bin/io-mon.exe','lib/librepro_monitor_shim.dll']){" &
            "if(!fs.existsSync(path.join(APP_ROOT,p)))" &
              "throw new Error('windows-app: the build tree has no io-mon " &
                "monitor ('+p+'): " & ioMonRefusalReason & ".');" &
          "}" &
          "fs.copyFileSync('src/helpers.js',path.join(APP_ROOT,'src/helpers.js'));" &
          "fs.copyFileSync('src/helpers.js',path.join(APP_ROOT,'helpers.js'));" &
          # node_modules is NOT copied here any more. `dereference:false` had
          # the same shape as macOS's `cp -a`: it preserves symlinks, and
          # `node_modules` in a configured checkout is one
          # (`non-nix-build/env.sh:88` links it at `node-packages/node_modules`,
          # `scripts/build-once.sh:322` at the Nix store path). The installer's
          # `File /r "${STAGING_DIR}\*.*"` would then pack a link whose target
          # is nowhere on the user's machine — the same defect measured in the
          # published macOS dmg, on a platform where dangling symlinks are worse
          # because creating them needs a privilege the installer may not have.
          #
          # `scripts/stage-desktop-node-modules.py` does the copy instead, so
          # both desktop bundles get the same dereferenced, production-pruned
          # tree from one implementation. `python3` is a declared tool of this
          # recipe on every platform (see the `uses:` block above), unlike the
          # POSIX-only entries next to it.
          "fs.copyFileSync('resources/CodeTracer.ico',path.join(APP_ROOT,'CodeTracer.ico'));" &
          "const ctExe=path.join(APP_ROOT,'bin','ct.exe');" &
          "if(fs.existsSync(ctExe)){" &
            # PowerShell completion: the script the staged `ct.exe` prints
            # for `ct completion powershell`, at
            # `share\ct\completions\ct.ps1` under the install root (the
            # installer's `File /r` puts it at
            # `$INSTDIR\share\ct\completions\ct.ps1`), the place a Windows
            # installer keeps a program's PowerShell completion. Run with the
            # environment `ct.bat` gives it (CODETRACER_PREFIX, and `bin\`
            # first on PATH for its DLLs), before the rename below, so the
            # program that prints it is the one that ships. This action only
            # runs on a Windows build host (`when defined(windows)`), so the
            # binary always runs here. A script that does not call
            # `__complete` fails the action rather than shipping. Bash, Zsh
            # and Fish files are not staged: no shell on Windows reads a
            # directory an installer writes.
            "const ctEnv=Object.assign({},process.env);" &
            "const ctPathKey=Object.keys(ctEnv).find(k=>k.toUpperCase()==='PATH')||'PATH';" &
            "ctEnv[ctPathKey]=path.resolve(APP_ROOT,'bin')+path.delimiter+(ctEnv[ctPathKey]||'');" &
            "ctEnv.CODETRACER_PREFIX=path.resolve(APP_ROOT);" &
            "const ctPs1=require('node:child_process').execFileSync(ctExe," &
              "['completion','powershell'],{env:ctEnv,encoding:'utf8'});" &
            "if(!ctPs1.includes('__complete'))" &
              "throw new Error('windows-app: ct completion powershell printed " &
                "no script that calls ct __complete');" &
            "fs.mkdirSync(path.join(APP_ROOT,'share','ct','completions'),{recursive:true});" &
            "fs.writeFileSync(path.join(APP_ROOT,'share','ct','completions','ct.ps1'),ctPs1);" &
            "fs.renameSync(ctExe,path.join(APP_ROOT,'bin','ct_unwrapped.exe'));" &
            "fs.writeFileSync(path.join(APP_ROOT,'bin','ct.bat')," &
              escape(ctBatContents) & ");" &
          "}" &
          # `execFileSync`, not a shell: this action is `node -e` rather than a
          # `ctShell` precisely to keep every child a single CreateProcessW and
          # stay clear of the Git-Bash fork-emulation wedge documented above.
          # `python3` first, then `python`, because Windows Python installs
          # publish the latter and reprobuild's tool provisioning resolves the
          # declared `python3` on POSIX.
          "const cp=require('node:child_process');" &
          "function py(args){" &
            "for(const exe of ['python3','python']){" &
              "try{cp.execFileSync(exe,args,{stdio:'inherit'});return;}" &
              "catch(e){if(e.code==='ENOENT')continue;throw e;}" &
            "}" &
            "throw new Error('windows-app: no python3/python on PATH; " &
              "cannot stage node_modules');" &
          "}" &
          "const NM=path.join(APP_ROOT,'node_modules');" &
          "if(fs.existsSync('node_modules'))" &
            "py(['scripts/stage-desktop-node-modules.py','stage','node_modules',NM]);" &
          "py(['scripts/stage-desktop-node-modules.py','relink',APP_ROOT,NM]);" &
          # The design system's font files beside the stylesheets, as in the
          # macOS bundle (see `macos-app` and the script's header): the
          # stylesheets' development-tree paths reach above the app folder.
          "const PAGES=['index.html','subwindow.html','src/index.html','src/subwindow.html']" &
            ".map(p=>path.join(APP_ROOT,p)).filter(p=>fs.existsSync(p));" &
          "py(['scripts/check-shipped-renderer.py',path.join(APP_ROOT,'ui.js')]);" &
          "py(['scripts/package-design-system-fonts.py'," &
            "path.join(APP_ROOT,'frontend','styles'),...PAGES]);"
        let windowsApp = node(
          args = @["-e", windowsAppScript],
          actionId = "windows-app",
          extraInputs = @[
            "resources/CodeTracer.ico",
            "src/ct/version.nim",
            "src/helpers.js",
            "node_modules",
            "scripts/stage-desktop-node-modules.py",
            "ci/test/electron-supply-chain-closure.py",
            "node-packages/package.json",
            "node-packages/yarn.lock",
            # The fonts packaged into the app, and the script that does it.
            "scripts/package-design-system-fonts.py",
            "libs/codetracer-design-system"
          ],
          extraOutputs = @[appRoot],
          after = codetracerActions & frontendActions & styleActions)
        target("windows-app", windowsApp)

        # NSIS installer — compiles `resources/CodeTracer.nsi` against
        # the staged tree and emits `non-nix-build/CodeTracer-Setup.exe`.
        # The version string is reassembled from `src/ct/version.nim`
        # so the installer's Add/Remove Programs entry tracks the
        # codetracer release. ``makensis`` is provisioned through the
        # ``nsis`` package declared in this recipe's Windows ``uses:``
        # clause above, so the action shells out to the resolved
        # binary on PATH (no out-of-band ``scoop install`` step).
        # windows-installer — parse version.nim and spawn makensis in
        # one ``node -e`` step. spawnSync(makensis) goes through a
        # single CreateProcessW that the shim handles fine (makensis
        # is a native binary with no fork emulation, unlike Git Bash).
        let installerScript =
          "const fs=require('node:fs');" &
          "const cp=require('node:child_process');" &
          "const path=require('node:path');" &
          "const ver=fs.readFileSync('src/ct/version.nim','utf8');" &
          "const match=(r)=>{const m=ver.match(r);if(!m)" &
            "throw new Error('version field missing: '+r);return m[1].trim();};" &
          "const Y=match(/CodeTracerYear[*][ ]*=[ ]*([0-9]+)/);" &
          "const M=String(parseInt(match(/CodeTracerMonth[*][ ]*=[ ]*([0-9]+)/),10))" &
            ".padStart(2,'0');" &
          "const B=match(/CodeTracerBuild[*][ ]*=[ ]*([0-9]+)/);" &
          "const VERSION=Y+'.'+M+'.'+B;" &
          "const REPO_ROOT=process.cwd();" &
          "const STAGING=path.join(REPO_ROOT,'non-nix-build','CodeTracer-win');" &
          "const OUT=path.join(REPO_ROOT,'non-nix-build','CodeTracer-Setup.exe');" &
          "try{fs.unlinkSync(OUT);}catch(e){if(e.code!=='ENOENT')throw e;}" &
          "const r=cp.spawnSync('makensis',['-NOCD'," &
            "'-DAPP_VERSION='+VERSION," &
            "'-DSTAGING_DIR='+STAGING," &
            "'-DOUT_FILE='+OUT," &
            "'-DICON_PATH='+path.join(REPO_ROOT,'resources','CodeTracer.ico')," &
            "'-DLICENSE_PATH='+path.join(REPO_ROOT,'LICENSE')," &
            "'resources/CodeTracer.nsi'" &
          "],{stdio:'inherit',shell:false});" &
          "process.exit(r.status||0);"
        let windowsInstaller = node(
          args = @["-e", installerScript],
          actionId = "windows-installer",
          extraInputs = @[
            "non-nix-build/CodeTracer-win",
            "resources/CodeTracer.nsi",
            "resources/CodeTracer.ico",
            "LICENSE",
            "src/ct/version.nim"
          ],
          extraOutputs = @["non-nix-build/CodeTracer-Setup.exe"],
          after = @[windowsApp])
        target("windows-installer", windowsInstaller)

    let cSudokuObjectTup = gcc(
      source = "test-programs/c_sudoku_solver/main.c",
      output = "build/c/main.tup.o",
      pic = true,
      debug3 = true,
      compileOnly = true,
      after = @[buildCDir])
    target("c-sudoku-object-tup", cSudokuObjectTup)

    let cSudokuObjectWithGeneratedHeader = gcc(
      source = "test-programs/c_sudoku_solver/main.c",
      output = "build/c/main.with-header.o",
      pic = true,
      debug3 = true,
      compileOnly = true,
      includes = @["build/generated/ct_config.h"],
      after = @[buildCDir])
    target("c-sudoku-object-with-generated-header",
      cSudokuObjectWithGeneratedHeader)

    # ---------------------------------------------------------------------
    # CodeTracer's self-contained gate scripts as build-graph edges.
    #
    # WHY. Every gate below is reached today only through a `just` recipe
    # and a CI workflow step, so reprobuild cannot see any of them: it can
    # neither cache a green verdict nor skip a gate whose inputs did not
    # move. A full `repro build` of this project schedules 44 actions and
    # not one of them is a test. One edge per gate is the smallest change
    # that fixes that, and per-gate is the granularity that pays: the
    # engine monitors each script's reads, so editing `flake.lock` re-runs
    # exactly the gates that read it and leaves the rest cached. It is the
    # same property the `docs-book` edges below were declared for -- "a
    # tracked graph input instead of a side effect of one shell script".
    #
    # NON-DESTRUCTIVE, DELIBERATELY. The scripts stay authoritative and
    # unmodified: the edge runs the same `bash <script>` the recipe runs,
    # from the same working directory, and the process's exit status is
    # the verdict -- so the node cannot disagree with the script it
    # mirrors. `ci/test/shell-gate-coverage.sh` measures reachability from
    # CI WORKFLOW LANES (workflows, and the `just` recipes those lanes
    # call), so these edges neither satisfy that guard nor disturb it: a
    # gate wired here is still required to be wired there.
    #
    # THE COLLECTION SPLIT follows reprobuild-specs/Build-Graph-Collections
    # .md, which distinguishes `test` ("every test-binary run-edge in the
    # project") from `lint` ("static-analysis and quality-gate checks ...
    # lint failures often gate merge but do not exercise behavior"). The
    # assertion suites drive a routine through pass AND failure arms and
    # count what they asserted, so they are tests; the consistency and
    # coverage guards compare declarations across the tree and exercise no
    # behaviour, so they are lint.
    #
    # NEITHER COLLECTION IS REACHABLE FROM A BARE `repro build`. The
    # default build action is the `codetracer` aggregate declared above,
    # and every id here is added to `auxiliaryActionIds` so the
    # source-subset fallback at the bottom of this file does not schedule
    # them either. That is what Build-Graph-Collections.md's Generic Build
    # Exclude Rules require: these edges fire only when their collection
    # (or the edge's own target name) is selected explicitly.
    #
    # SELECT THEM AS `repro build .#test` / `repro build .#lint`. The
    # fragment form is REQUIRED for `test`, not decoration: this repo has a
    # `test/` directory, and the CLI's path-vs-name classifier resolves a
    # bare selector that names an existing on-disk path as that path (see
    # Build-Graph-Collections.md §"CLI Resolution" rule 1). `lint` has no
    # such directory today, but is spelled the same way so the two lines
    # cannot drift apart the day one is added. Each edge also carries its
    # own `target(...)` name so a single gate can be run on its own.
    #
    # NO EXISTENCE GUARD, ON PURPOSE. A missing gate script must be a loud
    # failure naming the path, not an edge that silently disappears from
    # the graph -- the exact failure mode `ci/test/test-lane-coverage.sh`
    # and `ci/test/shell-gate-coverage.sh` were both written to prevent.
    #
    # `cacheable = true` under `ctShell`'s default automatic-monitor
    # policy: the engine records every file each gate actually reads, so a
    # verdict is keyed on observed evidence rather than on the declared
    # list. The declared inputs are the script itself plus the data files
    # it is pointless to rediscover; they make the edge order correctly
    # before any monitored run of it exists.
    #
    # PYTHONHASHSEED=0 ON EVERY GATE. NOT A BLESSING -- THE OPPOSITE OF ONE.
    #
    # Five of these gates run `python3`, and a bare CPython start reads the
    # OS entropy pool once to seed `hash()` for `str`/`bytes`. Measured, on
    # this build graph: `python3 -c 'print(1)'` emits one io-mon
    # `non-deterministic` record; `PYTHONHASHSEED=0 python3 -c 'print(1)'`
    # emits NONE. The engine graded the former `unblessed-entropy` and
    # withheld the capture, so those five gates could never cache.
    #
    # The obvious-looking remedy -- adding `python3` to the per-image
    # entropy blessing table next to `mktemp` and `git` -- WOULD BE
    # UNSOUND, and this comment exists so the next reader does not reach
    # for it. A blessing says "this tool's entropy cannot reach its
    # output". That is true of `mktemp` (the random suffix names a file
    # nobody's verdict depends on) and of `git` (its entropy seeds
    # internal hashing, not what it prints). It is FALSE of the hash seed:
    # the seed decides `set` and `dict` iteration order, which is exactly
    # the kind of thing a script prints, sorts by, or picks a "first"
    # element out of. Entropy that genuinely can reach output must not be
    # waived.
    #
    # So the nondeterminism is REMOVED instead of waived. Pinning the seed
    # makes CPython skip the entropy read altogether -- there is no record
    # left to grade -- and simultaneously makes the iteration order the
    # gates observe a function of the recipe rather than of the run. The
    # cache key improves because the RUN became deterministic, not because
    # the evidence was silenced. That distinction is the whole rule:
    # uncacheable is safe, falsely-cacheable is not.
    #
    # ON EVERY GATE, NOT ONLY THE ONES THAT RUN PYTHON TODAY. The property
    # being asserted is about the family -- "no gate's verdict depends on
    # CPython's hash seed" -- not about today's call sites. A gate that
    # grows a `python3` line later would otherwise silently stop caching,
    # and the person who added the line would have no reason to connect
    # the two. Declaring it costs nothing where python is never spawned:
    # `shell`'s `extraEnv` folds the (name, value) pair into the action's
    # weak fingerprint, and a constant pair shifts every key once and then
    # never again.
    #
    # DECLARED, not merely exported, and that matters twice over: a
    # declared variable REPLACES the inherited one, so a developer with
    # `PYTHONHASHSEED` set in their shell gets the same gate run as CI;
    # and because it is declared it is part of the key, so a future change
    # of this value cannot serve a result computed under the old one.
    const GateEnv = [("PYTHONHASHSEED", "0")]
    let gateFlakePinAlignment = ctShell(
      actionIdValue = "codetracer.gate.flake-pin-alignment",
      commandValue = "bash ci/test/flake-pin-alignment-test.sh",
      # A CONTRACT SUITE, so its inputs are itself and the guard it drives
      # over fixtures -- NOT this repo's `flake.nix` / `flake.lock`, which it
      # never reads. Declaring those would have made every lock bump re-run a
      # suite whose verdict cannot depend on it.
      extraInputsValue = @[
        "ci/test/flake-pin-alignment-test.sh",
        "scripts/test-flake-pin-alignment.sh"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-flake-pin-alignment", gateFlakePinAlignment)

    # Its sibling contract suite: this repo's repro.lock pins of reprobuild's
    # own dependencies may not be behind the pinned reprobuild's. Same input
    # reasoning: the suite builds its own throwaway repos and fixture locks and
    # never reads this repo's flake.lock / repro.lock.
    let gateReprobuildDependencyPins = ctShell(
      actionIdValue = "codetracer.gate.reprobuild-dependency-pins",
      commandValue = "bash ci/test/reprobuild-dependency-pins-test.sh",
      extraInputsValue = @[
        "ci/test/reprobuild-dependency-pins-test.sh",
        "scripts/test-reprobuild-dependency-pins.sh"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-reprobuild-dependency-pins", gateReprobuildDependencyPins)

    # The real tree's two locks agree on every sibling both pin. A GATE over
    # the real files, so they are its inputs: a lock bump re-runs it.
    let gateReproLockAgreement = ctShell(
      actionIdValue = "codetracer.gate.repro-lock-flake-lock-agreement",
      commandValue = "bash ci/test/repro-lock-flake-lock-agreement.sh",
      extraInputsValue = @[
        "ci/test/repro-lock-flake-lock-agreement.sh",
        "flake.lock",
        "repro.lock"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-repro-lock-flake-lock-agreement", gateReproLockAgreement)

    # The two nix files are inputs because the suite reads them: it asserts
    # that the dev shell's hook exports CT_DEV_SHELL and that the lint shell
    # does not. Without them, deleting that export would be served the cached
    # pass of the tree that still had it.
    let gatePythonVersionAlignment = ctShell(
      actionIdValue = "codetracer.gate.python-version-alignment",
      commandValue = "bash ci/test/python-version-alignment-test.sh",
      extraInputsValue = @[
        "ci/test/python-version-alignment-test.sh",
        "nix/shells/ci-base.nix",
        "nix/shells/lint.nix",
        "scripts/test-python-version-alignment.sh"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-python-version-alignment", gatePythonVersionAlignment)

    let gateRequireRuntimeAssets = ctShell(
      actionIdValue = "codetracer.gate.require-runtime-assets",
      commandValue = "bash ci/test/require-runtime-assets-test.sh",
      extraInputsValue = @[
        "ci/test/require-runtime-assets-test.sh",
        "scripts/require-runtime-assets.sh"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-require-runtime-assets", gateRequireRuntimeAssets)

    let gateTestLaneReport = ctShell(
      actionIdValue = "codetracer.gate.test-lane-report",
      commandValue = "bash ci/test/test-lane-report-test.sh",
      extraInputsValue = @[
        "ci/test/test-lane-report-test.sh", "ci/lib/test-lane-report.sh"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-test-lane-report", gateTestLaneReport)

    let gateTestLaneCoverageContract = ctShell(
      actionIdValue = "codetracer.gate.test-lane-coverage-contract",
      commandValue = "bash ci/test/test-lane-coverage-test.sh",
      extraInputsValue = @[
        "ci/test/test-lane-coverage-test.sh", "ci/test/test-lane-coverage.sh"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-test-lane-coverage-contract", gateTestLaneCoverageContract)

    let gateSiblingPins = ctShell(
      actionIdValue = "codetracer.gate.sibling-pins",
      commandValue = "bash ci/test/sibling-pins-test.sh",
      extraInputsValue = @[
        "ci/test/sibling-pins-test.sh", "scripts/sibling-pins.sh"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-sibling-pins", gateSiblingPins)

    let gateKnownFailures = ctShell(
      actionIdValue = "codetracer.gate.known-failures",
      commandValue = "bash ci/test/known-failures-gate.sh",
      # The ledger this drives is a fixture the gate writes into a temp dir;
      # `ci/lib/known-test-failures.tsv` is deliberately NOT declared because
      # the gate never reads it.
      extraInputsValue = @[
        "ci/test/known-failures-gate.sh", "ci/lib/known_failures.py"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-known-failures", gateKnownFailures)

    # THE ONE GATE THAT STILL CANNOT PUBLISH, AND WHY -- so the next reader
    # measures something else instead of re-deriving this.
    #
    # `run_port_busy_scenario` is a real TCP test: a `python3` holder binds and
    # listens on 127.0.0.1:<port>, and `scripts/build.sh`'s OWN LiveReload
    # preflight -- `exec 3<>/dev/tcp/127.0.0.1/$port`, the behaviour the (H)
    # contracts exist to pin -- connects to it. Measured: three successful
    # AF_INET connects, one `ipc peer outside monitored tree pid=... peer=0`
    # event loss, `mcIncomplete`, capture withheld.
    #
    # `peer=0` is not a gap io-mon could close by trying harder. `SO_PEERCRED`
    # returns a pid for AF_UNIX and nothing for INET, and BOTH layers treat
    # that as final on purpose: io-mon's exemption requires `peer != 0`, and
    # repro_build_engine's `resolvePeerAttribution` states it as rule 4 -- "a
    # network peer is therefore unattributable and stays unattributable no
    # matter what this set contains". Making this gate publish means relaxing
    # that rule so a connect counts as in-tree on weaker evidence than a
    # kernel-supplied peer identity. That is the same class of act as blessing
    # `sh` for entropy, and it is refused here for the same reason:
    # uncacheable is safe, falsely-cacheable is not.
    #
    # The available honest move, if this miss ever costs enough to matter, is
    # to SPLIT the port-busy scenario into its own `cacheable = false` edge --
    # which relocates the uncacheable work rather than pretending it is not
    # there. Not done here; nine of ten is the correct number while the tenth
    # genuinely talks to a socket.
    let gateBuildAlignment = ctShell(
      actionIdValue = "codetracer.gate.build-alignment",
      commandValue = "bash scripts/test-build-alignment.sh",
      extraInputsValue = @["scripts/test-build-alignment.sh", "repro.lock",
        "locks/arm64-macosx.lock"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-build-alignment", gateBuildAlignment)

    let gateBuildPlatformLock = ctShell(
      actionIdValue = "codetracer.gate.build-platform-lock",
      commandValue = "bash scripts/test-build-once-platform-lock.sh",
      extraInputsValue = @["scripts/test-build-once-platform-lock.sh",
        "scripts/build-once.sh", "scripts/check-platform-lock-pins.sh",
        "ci/lib/build-freshness.sh", "ci/lib/sha256.sh", "repro.lock",
        "locks/arm64-macosx.lock", "flake.lock"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-build-platform-lock", gateBuildPlatformLock)

    let gateRustTestCrateCoverage = ctShell(
      actionIdValue = "codetracer.gate.rust-test-crate-coverage",
      commandValue = "bash ci/test/rust-test-crate-coverage.sh",
      extraInputsValue = @[
        "ci/test/rust-test-crate-coverage.sh",
        "ci/test/rust-test-crate-coverage.known-dark.txt",
        "ci/test/rust-test-crate-coverage.fixture.txt"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-rust-test-crate-coverage", gateRustTestCrateCoverage)

    let gateTestLaneCoverage = ctShell(
      actionIdValue = "codetracer.gate.test-lane-coverage",
      commandValue = "bash ci/test/test-lane-coverage.sh",
      extraInputsValue = @[
        "ci/test/test-lane-coverage.sh", "ci/lib/test-lane-files.sh"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-test-lane-coverage", gateTestLaneCoverage)

    # THE TWO REAL-TREE SIBLING-PIN GUARDS. `gate-sibling-pins` above drives
    # `scripts/sibling-pins.sh` over fixtures; these two read the COMMITTED
    # workflows and locks and fail when a sibling pin spelled in a workflow
    # disagrees with the revision `flake.lock` locks. `agents` has no CI, so
    # before these edges the only place either ran was CI on `dev`, and a
    # `flake.lock` move whose workflows did not follow landed on `agents`
    # twice in two days (codetracer 40a5ea82b/f8b94ae92, then eba07b914/
    # e2bc8336c) and was caught only at promotion.
    #
    # They compare declarations across the tree and exercise no behaviour, so
    # they are `lint` by the criterion above. And UNLIKE the contract suites,
    # the lock and workflow files ARE their inputs, so they are declared:
    # editing `flake.lock` must re-run exactly these, which is the point.
    #
    # The workflow/action list is every file `sibling-provisioning-test.sh`
    # globs (`.github/workflows/*.yml`, `.github/actions/*/action.yml`) as of
    # writing. A file added later is still read and recorded by the monitor;
    # the declaration only orders the edge before its first monitored run.
    const SiblingProvisioningWorkflowInputs = [
      ".github/workflows/beam-flow.yml",
      ".github/workflows/codetracer.yml",
      ".github/workflows/cross-repo-tests.yml",
      ".github/workflows/deploy-get.yml",
      ".github/workflows/deploy-web-codetracer.yml",
      ".github/workflows/dev-coverage-schedule.yml",
      ".github/workflows/docs-preview-cleanup.yml",
      ".github/workflows/elixir-flow-dap.yml",
      ".github/workflows/launcher-recorder-e2e-desktop-edge.yml",
      ".github/workflows/launcher-recorder-e2e.yml",
      ".github/workflows/mcr-dap-flow.yml",
      ".github/workflows/release.yml",
      ".github/workflows/request-panel-sidecar-retirement.yml",
      ".github/workflows/scenario-lanes.yml",
      ".github/workflows/test-ui-tests.yml",
      ".github/workflows/windows-headless-test.yml",
      ".github/workflows/windows-msys2-provision-check.yml",
      ".github/actions/dump-git-fetch-env/action.yml",
      ".github/actions/provision-repro-lock-siblings/action.yml",
      ".github/actions/refresh-github-token/action.yml",
      ".github/actions/setup-db-backend-siblings/action.yml",
      ".github/actions/setup-nix/action.yml"]
    let gateSiblingProvisioning = ctShell(
      actionIdValue = "codetracer.gate.sibling-provisioning",
      commandValue = "bash ci/test/sibling-provisioning-test.sh",
      extraInputsValue = @[
        "ci/test/sibling-provisioning-test.sh",
        "ci/repro-lock-build-input-siblings.sh",
        "flake.lock", "repro.lock"] & @SiblingProvisioningWorkflowInputs,
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-sibling-provisioning", gateSiblingProvisioning)

    let gateSiblingInputBranch = ctShell(
      actionIdValue = "codetracer.gate.sibling-input-branch",
      commandValue = "bash ci/test/sibling-input-branch-test.sh",
      extraInputsValue = @[
        "ci/test/sibling-input-branch-test.sh",
        "flake.nix", "flake.lock", ".github/workflows/codetracer.yml"],
      cacheableValue = true,
      extraEnvValue = GateEnv)
    target("gate-sibling-input-branch", gateSiblingInputBranch)

    let ctGateTestActions = @[
      gateFlakePinAlignment,
      gateReprobuildDependencyPins,
      gatePythonVersionAlignment,
      gateRequireRuntimeAssets,
      gateTestLaneReport,
      gateTestLaneCoverageContract,
      gateSiblingPins,
      gateKnownFailures]
    let ctGateLintActions = @[
      gateBuildAlignment,
      gateBuildPlatformLock,
      gateRustTestCrateCoverage,
      gateTestLaneCoverage,
      gateSiblingProvisioning,
      gateSiblingInputBranch,
      gateReproLockAgreement]

    for gateAction in ctGateTestActions:
      auxiliaryActionIds.add(gateAction.id)
    for gateAction in ctGateLintActions:
      auxiliaryActionIds.add(gateAction.id)

    discard collect("test", ctGateTestActions)
    discard collect("lint", ctGateLintActions)

    # ---------------------------------------------------------------------
    # Documentation (docs/book-isonim) as build-graph edges.
    #
    # The book is an isonim-docs SSG site whose build needs eight sibling
    # source trees on the Nim path.  `ci/deploy/docs.sh` discovers those and
    # writes a `nim.cfg` immediately before building, then deletes it -- which
    # means the path set exists only for the duration of that script and
    # nothing else (an editor, a test run, a developer typing `just build`)
    # can reproduce it.  Declaring it here makes the same set a tracked
    # graph input instead of a side effect of one shell script.
    #
    # Editing a single `content/*.md` re-runs the SSG and the two suites that
    # need a rendered `public/`, and nothing else -- which is the property
    # that makes regenerable documentation assets practical rather than a
    # thing everyone skips.
    #
    # The book is SKIPPED rather than failed when its siblings are absent:
    # isonim-docs is a recent addition to the codetracer project manifest, so
    # a workspace synced before that lands has no checkout to build against.
    block docsBookIsonim:
      let bookDir = "docs/book-isonim"
      # Use `projectRootPath`, not `projectRoot`.  `projectRoot` is a `let`
      # local to the devEnv activity block above and is NOT in scope here in
      # `build:`; the file-level `projectRootPath`
      # (`parentDir(currentSourcePath())`) is the same directory and is what the
      # rest of the recipe uses outside that block.  Reaching for the shorter
      # name here is a compile error, and an easy one to reintroduce because
      # the two names denote the same path.
      if not dirExists(projectRootPath / bookDir):
        break docsBookIsonim
      let ws = codeTracerWorkspaceRoot(projectRootPath)
      if ws.len == 0:
        break docsBookIsonim

      # The nine paths ci/deploy/docs.sh writes, in its order.  A missing
      # sibling aborts the whole block: half a path set produces a confusing
      # "cannot open file" deep inside the SSG rather than an honest skip.
      #
      # `codetracer-design-system/nim` supplies `metacraft_docs_theme`, which
      # `src/theme_tokens.nim` imports.  It was missing from this list while
      # `ci/deploy/docs.sh:284` had it, so the deploy lane built the book and
      # the `docs-book` action did not: it failed with
      # `cannot open file: metacraft_docs_theme`.  The two path sets are the
      # same set by contract -- keep them in the same order so a diff of this
      # list against docs.sh's heredoc stays a one-to-one read.
      const BookSiblingPaths = [
        ("isonim-docs", "src"), ("codetracer-design-system", "nim"),
        ("isonim", "src"),
        ("nim-everywhere", "src"), ("nim-faststreams", ""),
        ("nim-stew", ""), ("isonim", "vendor/chronicles"),
        ("isonim", "vendor/serialization"),
        ("isonim", "vendor/json_serialization")]
      var cfgLines: seq[string] = @[]
      var missingSibling = false
      for (repoName, subPath) in BookSiblingPaths:
        let repoRoot = siblingPath(ws, repoName)
        if repoRoot.len == 0:
          missingSibling = true
          break
        let full = if subPath.len > 0: repoRoot / subPath else: repoRoot
        # Force forward slashes, for the same reason as ``buildDebugPath``:
        # the value is interpolated into a file whose parser treats ``\`` as
        # an escape introducer.  Here that parser is Nim's own cfg reader,
        # which lexes the ``"..."`` as a string literal -- so on Windows
        # ``--path:"M:\m\blocktracer\isonim-docs\src"`` dies at the first
        # backslash pair with ``nim.cfg(1, 12) Error: invalid character
        # constant`` (``\m``), or ``expected a hex digit`` under ``C:\Users``
        # (``\U``).  That kills the whole ``docs-book`` action before the
        # book is built.  ``nim`` accepts forward slashes in ``--path`` on
        # Windows (``nim dump`` shows all nine registered), and POSIX repo
        # paths carry no backslashes, so this is a no-op off Windows.
        cfgLines.add("--path:\"" & full.replace('\\', '/') & "\"")
      if missingSibling:
        break docsBookIsonim

      let bookNimCfg = fs.writeText(
        output = bookDir & "/nim.cfg",
        text = cfgLines.join("\n") & "\n")
      target("docs-book-nim-cfg", bookNimCfg)

      # `src/build.nim` shells out to a nested `nim js` for the client bundle,
      # and that child inherits the path set only through nim.cfg -- which is
      # why the config has to be a real file on disk rather than -p: flags on
      # this command line.
      let bookSite = ctShell(
        actionIdValue = "docs-book-build",
        commandValue = "cd " & bookDir & " && nim c -r --hints:off " &
          "-o:build/build src/build.nim",
        extraInputsValue = @[bookDir & "/nim.cfg"],
        afterValue = @[bookNimCfg])
      target("docs-book", bookSite)

      # Regenerating the book's screenshots is a SEPARATE target, deliberately
      # not a dependency of `docs-book`.  The capture drives a real GL trace
      # through the real visual-replay player, so it needs a GPU-capable
      # player and two recorder siblings; making the doc build depend on that
      # would make the docs unpublishable whenever the capture environment is
      # unavailable.  The images are therefore checked in, and this is the
      # documented way to refresh them.
      #
      # The images cannot silently rot: the book's own suite resolves every
      # `/assets/...` link against the static tree, so a page may only
      # reference an image that exists.
      let bookAssets = ctShell(
        actionIdValue = "docs-book-assets",
        commandValue = "CODETRACER_BOOK_SCREENSHOT_DIR=$PWD/" & bookDir &
          "/static/img/visual_recordings " &
          "CODETRACER_REAL_VISUAL_TRACE=$PWD/examples/recordings/mcr/linux-x86_64/visual-gl-scene/trace.ct " &
          "bash scripts/docs/capture-visual-recording-screenshots.sh",
        extraInputsValue =
          @["scripts/docs/capture-visual-recording-screenshots.sh"],
        cacheableValue = false)
      target("docs-book-assets", bookAssets)

    if not (hasFrontendInputs and hasDbBackendRecordInput and hasCtInput):
      # A source-subset checkout intentionally exposes every action whose
      # inputs were materialised. Preserve that legacy no-target graph while
      # keeping auxiliary tools opt-in: without an explicit default,
      # reprobuild's compatibility fallback would also schedule `ct-test`.
      var sourceSubsetActions: seq[BuildActionDef] = @[]
      for action in registeredBuildActions():
        if action.id notin auxiliaryActionIds:
          sourceSubsetActions.add(action)
      let codetracer = aggregate("codetracer",
        actions = sourceSubsetActions)
      defaultBuildAction(codetracer)
