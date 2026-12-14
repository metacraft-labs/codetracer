#!/usr/bin/env bash
# =============================================================================
# release-recipes-ship-io-mon.sh -- fail, BY NAME, on any release recipe that
# does not put the io-mon monitor where `ct test run` looks for it.
#
# `ct test run` captures the files its tests read with io-mon: `ct-test` looks
# for the `io-mon` CLI beside its own executable, and for the interpose shim in
# `<dir of its executable>/../lib` (io-mon's own discovery, which `ct-test`
# calls, and which io-mon uses itself). A package that ships `ct-test` without
# both, at those two places, issues every certificate with
# `read_set = not-captured` and can never withhold one for an untracked file a
# test read. Nothing in the package build notices.
#
# THE RULE, per recipe:
#
#   1. Discovery. Read from the source of the two lookups, so a change to
#      either makes this check re-derive the layout instead of passing on a
#      stale one: `findSnoopCli` (src/ct_test/incremental/io_mon_capture.nim)
#      must look beside the executable for `io-mon`, and io-mon's
#      `candidateShimLibraries` (src/io_mon/shim_discovery.nim of the io-mon
#      checkout) must try `<appDir>/../lib/librepro_monitor_shim.<ext>` first
#      on Linux, macOS and Windows.
#   2. AppImage (appimage-scripts/build_appimage.sh): builds the flake's
#      `ct-io-mon` package and stages it with appimage-scripts/bundle_io_mon.sh,
#      after glibc is bundled and before the closure pass; that script puts the
#      CLI at `bin/io-mon` and the shim in `lib/`; and the RPATH rewrite skips
#      the shim (a preloaded library must carry no RUNPATH).
#   3. macOS app and Windows installer (repro.nim): a `ct-io-mon` action runs
#      scripts/build-io-mon.sh into the build tree and is one of
#      `codetracerActions`, which both stagers copy; the script writes
#      `<tree>/bin/io-mon[.exe]` and the shim into `<tree>/lib`; and
#      `macos-app` / `windows-app` refuse a tree without either.
#   4. Homebrew macOS build (non-nix-build/build_with_nim.sh): runs
#      scripts/build-io-mon.sh into `$DIST_DIR`, the directory whose `bin/`
#      holds `ct-test`.
#
# NOT checked here: that the bundles WORK. ci/test/packaged-io-mon-capture.sh
# runs `ct test run` from an AppImage-shaped tree and from a build tree laid
# out by scripts/build-io-mon.sh, on Linux. The macOS app and the Windows
# installer are verified only by their release builds.
#
# Mocks: none. This reads the real recipes and the real discovery code.
#
# The io-mon checkout is the first argument, `IO_MON_REPO`, or the `../io-mon`
# sibling. A missing checkout is a failure, not a skip.
#
# Run: bash ci/test/release-recipes-ship-io-mon.sh [io-mon checkout]
#      (or: just test-release-recipes-ship-io-mon)
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IO_MON_CHECKOUT="${1:-${IO_MON_REPO:-$REPO_ROOT/../io-mon}}"

exec python3 - "$REPO_ROOT" "$IO_MON_CHECKOUT" <<'PY'
import re
import sys
from pathlib import Path

repo = Path(sys.argv[1])
io_mon = Path(sys.argv[2])
failures = []


def read(path, what):
    """The file's text; a missing file is a named failure, and the checks on
    it then fail too, so one run lists every problem."""
    try:
        return path.read_text()
    except OSError as exc:
        failures.append(f"cannot read {what} at {path}: {exc.strerror}")
        return ""


def need(cond, message):
    if not cond:
        failures.append(message)


# ---- 1. Discovery -----------------------------------------------------------
capture = read(repo / "src/ct_test/incremental/io_mon_capture.nim",
               "ct-test's io-mon lookup")
snoop = re.search(r"^proc findSnoopCli\*\(\): string =\n(.*?)^\S", capture,
                  re.S | re.M)
need(snoop is not None, "io_mon_capture.nim: no `proc findSnoopCli`")
if snoop:
    need(re.search(r"getAppDir\(\)\s*/\s*addFileExt\(IoMonSnoopBinaryName", snoop.group(1)),
         "findSnoopCli no longer looks beside the running executable "
         "(`getAppDir() / addFileExt(IoMonSnoopBinaryName, ExeExt)`); "
         "the packages put io-mon in bin/ beside ct-test")
need(re.search(r'IoMonSnoopBinaryName\* = "io-mon"', capture),
     "io_mon_capture.nim: IoMonSnoopBinaryName is no longer \"io-mon\"")

discovery = read(io_mon / "src/io_mon/shim_discovery.nim",
                 "io-mon's shim discovery (name an io-mon checkout as the "
                 "first argument or IO_MON_REPO)")
for ext in ("dll", "so", "dylib"):
    need(re.search(r'appDir / "\.\." / "lib" / "librepro_monitor_shim\.' + ext + '"',
                   discovery),
         f"io-mon's candidateShimLibraries no longer tries "
         f"<appDir>/../lib/librepro_monitor_shim.{ext}; the packages put the "
         f"shim in lib/ beside bin/")
# ...and that candidate is the FIRST one of each platform's list.
for block in re.findall(r"result = @\[(.*?)\]", discovery, re.S):
    entries = [e.strip() for e in block.split(",") if e.strip()]
    need(entries and entries[0].startswith('appDir / ".." / "lib"'),
         f"io-mon's candidateShimLibraries tries {entries[0] if entries else '<nothing>'} "
         f"before <appDir>/../lib")

# ---- 2. AppImage ------------------------------------------------------------
appimage = read(repo / "appimage-scripts/build_appimage.sh", "the AppImage recipe")
bundle_call = re.search(
    r'^CT_IO_MON=\$\(nix build --no-link --print-out-paths '
    r'"\$\{ROOT_PATH\}#packages\.\$\{CURRENT_NIX_SYSTEM\}\.ct-io-mon"\)\n'
    r'bash "\$\{ROOT_PATH\}"/appimage-scripts/bundle_io_mon\.sh "\$\{APP_DIR\}" "\$\{CT_IO_MON\}"$',
    appimage, re.M)
need(bundle_call is not None,
     "build_appimage.sh does not build `ct-io-mon` and stage it with "
     "appimage-scripts/bundle_io_mon.sh")
if bundle_call:
    glibc = appimage.find("GLIBC_LOADER_SRC=")
    closure = appimage.find("bundle_closure_of() {")
    need(0 <= glibc < bundle_call.start() < closure,
         "build_appimage.sh stages io-mon outside the window between bundling "
         "glibc (its loader is reused) and the closure pass")
bundled_libs = re.search(r"BUNDLED_LIBS=\(\)\n(.*?)\ndone\n", appimage, re.S)
need(bundled_libs is not None and
     re.search(r"^\s*librepro_monitor_shim\*\)\n\s*continue", bundled_libs.group(1), re.M),
     "build_appimage.sh rewrites the RPATH of io-mon's shim (it must skip "
     "librepro_monitor_shim*: a preloaded library must carry no RUNPATH)")

bundle = read(repo / "appimage-scripts/bundle_io_mon.sh", "the AppImage io-mon stager")
need('cp -L "${CT_IO_MON}/bin/io-mon" "${APP_DIR}/bin/io-mon"' in bundle,
     "bundle_io_mon.sh does not put the io-mon CLI at bin/io-mon")
need(re.search(r'^SHIM_NAME=librepro_monitor_shim\.so$', bundle, re.M) and
     'cp -L "${CT_IO_MON}/lib/${SHIM_NAME}" "${APP_DIR}/lib/${SHIM_NAME}"' in bundle,
     "bundle_io_mon.sh does not put librepro_monitor_shim.so in lib/")

packages = read(repo / "nix/packages/default.nix", "the Nix packages")
need(re.search(r"^ {8}ct-io-mon = pkgs\.stdenv\.mkDerivation \{", packages, re.M),
     "nix/packages/default.nix no longer defines the `ct-io-mon` package "
     "build_appimage.sh builds")

# ---- 3. macOS app and Windows installer (repro.nim) -------------------------
recipe = read(repo / "repro.nim", "repro.nim")
action = re.search(r'let ioMonBuild = ctShell\(\n\s*"ct-io-mon",\n(.*?)\n\s*\)\n', recipe, re.S)
need(action is not None, 'repro.nim has no `ct-io-mon` action')
if action:
    body = action.group(1)
    need('"bash scripts/build-io-mon.sh " & buildDebugRoot()' in body,
         "repro.nim's ct-io-mon does not run scripts/build-io-mon.sh into the build tree")
    need('buildDebugPath("bin/io-mon" & ExeSuffix)' in body and
         'buildDebugPath("lib/" & ioMonShimFile)' in body,
         "repro.nim's ct-io-mon does not declare bin/io-mon and lib/<shim> as outputs")
need(re.search(r"^\s*codetracerActions\.add\(ioMonBuild\)$", recipe, re.M),
     "repro.nim's ct-io-mon is not one of codetracerActions, which macos-app "
     "and windows-app copy")
need('"cp -a " & buildDebugPath(".") & "/. \\"$MACOS\\"/\\n"' in recipe,
     "macos-app no longer copies the build tree into Contents/MacOS")
need('[ ! -x \\"$MACOS/bin/io-mon\\" ]' in recipe and
     '[ ! -f \\"$MACOS/lib/librepro_monitor_shim.dylib\\" ]' in recipe,
     "macos-app does not refuse a bundle without bin/io-mon and lib/librepro_monitor_shim.dylib")
need("for(const p of ['bin/io-mon.exe','lib/librepro_monitor_shim.dll'])" in recipe,
     "windows-app does not refuse a tree without bin/io-mon.exe and lib/librepro_monitor_shim.dll")

script = read(repo / "scripts/build-io-mon.sh", "scripts/build-io-mon.sh")
need('IO_MON_SHIM_OUT_DIR="${OUT_ROOT}/lib"' in script,
     "scripts/build-io-mon.sh does not build the shim into <tree>/lib")
need('--out:"${OUT_ROOT}/bin/io-mon${exe_suffix}"' in script,
     "scripts/build-io-mon.sh does not build the CLI into <tree>/bin")
need("bash scripts/build_shim.sh" in script and "cmd/io_mon_snoop.nim" in script,
     "scripts/build-io-mon.sh no longer builds with io-mon's own entry points")

# ---- 4. Homebrew macOS build ------------------------------------------------
homebrew = read(repo / "non-nix-build/build_with_nim.sh", "the Homebrew macOS build")
need('--out:"$DIST_DIR/bin/ct-test"' in homebrew and
     re.search(r'^bash "\$GIT_ROOT/scripts/build-io-mon\.sh" "\$DIST_DIR"$', homebrew, re.M),
     "non-nix-build/build_with_nim.sh does not build io-mon into $DIST_DIR beside bin/ct-test")

if failures:
    for f in failures:
        print(f"FAIL: {f}")
    print(f"FAIL: {len(failures)} release-recipe problem(s): a packaged `ct test run` "
          "would not find io-mon")
    sys.exit(1)
print("ok: the AppImage, the macOS app, the Windows installer and the Homebrew "
      "macOS build put io-mon at bin/io-mon and its shim in lib/, where "
      "ct-test and io-mon look")
PY
