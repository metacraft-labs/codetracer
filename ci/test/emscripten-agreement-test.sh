#!/usr/bin/env bash
# ci/test/emscripten-agreement-test.sh [<wasm-panes dir>]
#
# build-once and the dev shell link the WebAssembly core with ONE Emscripten
# (codetracer-pm issues/2026-11-29-build-once-and-the-dev-shell-link-the-
# webassembly-core-with-two-emscriptens.md). Each path used to get its own:
# build-once's `frontend-wasm-panes` action the `emcc` reprobuild provisions
# (nixpkgs#emscripten at its CanonicalNixpkgsRev, 4.0.21), the shell this
# flake's (4.0.12). 4.0.21 refused Electron's renderer and 4.0.12 did not, so
# the core users got failed while every dev-shell check passed.
#
# nix/shells/ci-base.nix now takes the shell's Emscripten from the revision
# the pinned reprobuild names. This holds the result: the core build-once
# linked (`ci/lib/web-core-build.sh` records `emcc --version` beside it) and
# this shell's `emcc` must be the same release. Run it in the dev shell after
# `just build-once`.
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
panes="${1:-${CODETRACER_BUILD_DIR:-${repo_root}/src/build-debug-repro}/wasm-panes}"

# `emcc --version`'s first line names the release:
#   emcc (Emscripten gcc/clang-like replacement + linker emulating GNU ld) 4.0.21 (…)
release() { sed -n 's/^emcc (Emscripten[^)]*) \([0-9][0-9.]*\).*/\1/p' <<<"$1"; }

# The comparison's own control: two releases must differ and one must match
# itself, or a parser that answers "" for both would pass every tree.
a="$(release 'emcc (Emscripten gcc/clang-like replacement + linker emulating GNU ld) 4.0.21 (b2c3d1e)')"
b="$(release 'emcc (Emscripten gcc/clang-like replacement + linker emulating GNU ld) 4.0.12 (f00ba44)')"
if [ "${a}" != "4.0.21" ] || [ "${b}" != "4.0.12" ]; then
	echo "FAIL: the version parser read '${a}' and '${b}', not 4.0.21 and 4.0.12" >&2
	exit 1
fi

recorded="${panes}/emcc-version.txt"
if [ ! -f "${recorded}" ]; then
	echo "FAIL: ${recorded} is missing: the core was not built by ci/lib/web-core-build.sh, or before it recorded its linker" >&2
	exit 1
fi
built="$(release "$(cat "${recorded}")")"
shell="$(release "$(emcc --version | head -1)")"
if [ -z "${built}" ] || [ -z "${shell}" ]; then
	echo "FAIL: could not read a release from '$(cat "${recorded}")' or from this shell's emcc" >&2
	exit 1
fi
if [ "${built}" != "${shell}" ]; then
	echo "FAIL: build-once linked the WebAssembly core with Emscripten ${built}, this dev shell's emcc is ${shell}." >&2
	echo "      The two build paths must use one Emscripten (nix/shells/ci-base.nix, canonicalNixpkgs)." >&2
	exit 1
fi
echo "ok: build-once and the dev shell link the WebAssembly core with Emscripten ${built}"
