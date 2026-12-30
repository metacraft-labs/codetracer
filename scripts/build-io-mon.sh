#!/usr/bin/env bash
# =============================================================================
# Build the io-mon file monitor into a CodeTracer tree, by io-mon's own recipe.
#
#   scripts/build-io-mon.sh <OUT_ROOT> [<NIMCACHE_ROOT>]
#
# Produces
#
#   <OUT_ROOT>/bin/io-mon[.exe]                          the io-mon CLI
#   <OUT_ROOT>/lib/librepro_monitor_shim.{so,dylib,dll}  its interpose shim
#                                                        (and, on Windows, the
#                                                        32-bit companions
#                                                        io-mon builds beside it)
#
# which is the layout `ct test run` finds them in: `ct-test` looks for `io-mon`
# beside its own executable (`findSnoopCli`,
# src/ct_test/incremental/io_mon_capture.nim), and io-mon looks for its shim in
# `<dir of its executable>/../lib` first (`findShimLibrary`, io-mon's
# src/io_mon/shim_discovery.nim). `ct test run` captures the files its tests
# read with them; without them it cannot withhold a certificate for an
# untracked file a test read.
#
# The io-mon checkout is `IO_MON_REPO`, else the `io-mon` sibling of this
# repository, which is the revision repro.lock pins wherever siblings are
# provisioned from it. It is built the way io-mon builds itself:
#
#   * the shim by io-mon's `scripts/build_shim.sh`, through the two variables
#     it offers a consumer (`IO_MON_SHIM_OUT_DIR`, `IO_MON_SHIM_NIMCACHE_DIR`),
#     so nothing is written into the io-mon checkout;
#   * the CLI by the compile of io-mon's `build-snoop` (its Justfile and
#     repro.nim), with `--out:` and `--nimcache:` here for the same reason.
#
# Both run from the io-mon checkout, so io-mon's `config.nims` finds the
# libraries it builds on as its own siblings (`../nim-stackable-hooks`,
# `../nim-shm-gset`; io-mon no longer uses nim-shm-queue, from io-mon 34306f1
# on). `nim-cli-spec` (the CLI's command-line library) is `CLI_SPEC_SRC` when
# set, else the `nim-cli-spec` sibling, else this repository's
# `libs/nim-cli-spec`, the revision io-mon's own flake.lock builds against.
#
# Extra arguments for the shim's compile (`--cc:gcc --gcc.exe:gcc ...`, as
# io-mon's repro.nim binds the C backend to its declared tool) go in
# `IO_MON_SHIM_ARGS`, split on spaces.
#
# The Nix package and the AppImage build the same pair with io-mon's `just
# build` from the revision flake.lock pins (`ct-io-mon` in
# nix/packages/default.nix); this script is the build for every tree that is
# not built by Nix: repro.nim's `ct-io-mon` action (the macOS app and the
# Windows installer copy its output) and the Homebrew macOS build.
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
	echo "usage: $0 <OUT_ROOT> [<NIMCACHE_ROOT>]" >&2
	exit 2
fi

# A path Nim accepts on every host: absolute, and on MSYS/Git Bash in the
# `C:/...` form, because a native Windows `nim` cannot read `/c/...`.
# The directory must exist.
native_dir() {
	local abs
	abs="$(cd "$1" && pwd)"
	if command -v cygpath >/dev/null 2>&1; then
		abs="$(cygpath -m "${abs}")"
	fi
	printf '%s\n' "${abs}"
}

mkdir -p "$1/bin" "$1/lib" "${2:-${REPO_ROOT}/build/io-mon-nimcache}"
OUT_ROOT="$(native_dir "$1")"
NIMCACHE_ROOT="$(native_dir "${2:-${REPO_ROOT}/build/io-mon-nimcache}")"

IO_MON_REPO="${IO_MON_REPO:-${REPO_ROOT}/../io-mon}"
missing=()
[ -f "${IO_MON_REPO}/scripts/build_shim.sh" ] || missing+=("io-mon (${IO_MON_REPO})")
for lib in nim-stackable-hooks nim-shm-gset; do
	[ -d "${IO_MON_REPO}/../${lib}/src" ] || missing+=("${lib} (${IO_MON_REPO}/../${lib})")
done
if [ ${#missing[@]} -gt 0 ]; then
	echo "build-io-mon.sh: cannot build the io-mon monitor; not checked out:" >&2
	printf '  %s\n' "${missing[@]}" >&2
	exit 1
fi

if [ -z "${CLI_SPEC_SRC:-}" ]; then
	if [ -d "${IO_MON_REPO}/../nim-cli-spec/src" ]; then
		CLI_SPEC_SRC="$(native_dir "${IO_MON_REPO}/../nim-cli-spec/src")"
	elif [ -d "${REPO_ROOT}/libs/nim-cli-spec/src" ]; then
		CLI_SPEC_SRC="$(native_dir "${REPO_ROOT}/libs/nim-cli-spec/src")"
	else
		echo "build-io-mon.sh: no nim-cli-spec: neither ${IO_MON_REPO}/../nim-cli-spec nor the libs/nim-cli-spec submodule is checked out" >&2
		exit 1
	fi
fi
export CLI_SPEC_SRC

exe_suffix=""
case "${OSTYPE:-}" in
msys* | cygwin* | win32) exe_suffix=".exe" ;;
esac

# shellcheck disable=SC2206 # split on spaces, as documented above
shim_args=(${IO_MON_SHIM_ARGS:-})

cd "${IO_MON_REPO}"
echo "build-io-mon.sh: ${IO_MON_REPO} -> ${OUT_ROOT}"

IO_MON_SHIM_OUT_DIR="${OUT_ROOT}/lib" \
	IO_MON_SHIM_NIMCACHE_DIR="${NIMCACHE_ROOT}/shim" \
	bash scripts/build_shim.sh ${shim_args[@]+"${shim_args[@]}"}

nim c --path:../nim-stackable-hooks/src --path:src --threads:on \
	--nimcache:"${NIMCACHE_ROOT}/cli" \
	--out:"${OUT_ROOT}/bin/io-mon${exe_suffix}" \
	cmd/io_mon_snoop.nim
