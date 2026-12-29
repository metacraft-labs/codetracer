#!/usr/bin/env bash
# =============================================================================
# Fail unless each recorder in a finished AppDir makes a recording.
#
#   appimage-scripts/check_recorders.sh <APP_DIR>
#
# The AppImage, and the .deb and .rpm that carry its tree, ship recorders for
# Ruby (`ruby` and `codetracer-ruby-recorder`), Noir (`nargo`) and WebAssembly
# (`wazero`). Each is run here with the command `ct record` runs it with
# (`recorderInvocation`, src/ct/trace/recorder_dispatch.nim), on a program of
# its language, and has to leave a `.ct` file. That a recorder is there, or
# answers `--version`, says less than it seems: a Ruby recorder without its
# native extension is a complete-looking directory, and a `wazero` built
# without cgo runs every program and refuses only to record one.
#
# They run from a copy at another place that nobody can write, as an AppImage
# is mounted and a .deb is installed. The tree itself is not touched: on one it
# can write, the Ruby recorder replaces its extension by a link to an absolute
# path (`load_extension!`), which works here and nowhere else.
#
# The recorders get an environment of their own: PATH holds the AppDir's bin/
# and what its wrapper scripts need, and no library path is handed on, so a
# recorder or a library of the machine that builds cannot stand in for a
# missing one.
#
# NOT checked: whether they run on another machine. The build machine's
# /nix/store is still there, so a path into it still resolves.
# scripts/test-appimage-cross-distro.sh starts the AppImage without one.
#
# Needs rustc with the wasm32-wasip1 target (the dev shell has it) for the
# WebAssembly program, the example of docs/book/src/getting_started/wasm.md, and
# room for a copy of bin/, lib/, ruby/ and the recorder in TMPDIR.
# Every recorder is checked before this fails, so one run names them all.
# =============================================================================
set -euo pipefail

[ "$#" -eq 1 ] && [ -d "$1/bin" ] || {
	echo "usage: $0 <APP_DIR>" >&2
	exit 2
}
tree="$(cd "$1" && pwd)"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-recorders.XXXXXX")"
trap 'chmod -R u+w "${work}"; rm -rf "${work}"' EXIT

app_dir="${work}/package"
mkdir "${app_dir}"
for part in bin lib ruby codetracer-ruby-recorder; do
	[ ! -e "${tree}/${part}" ] || cp -a "${tree}/${part}" "${app_dir}/"
done
chmod -R a-w "${app_dir}"

# `/usr/bin/env bash`, `readlink` and `dirname`, for the wrapper scripts.
tools="$(dirname "$(command -v bash)"):$(dirname "$(command -v readlink)")"
failed=()

# A link to an absolute path in the tree would still lead there from the copy.
tied="$(find "${app_dir}" -type l -lname "${tree}/*" -printf '  %P -> %l\n')"
if [ -n "${tied}" ]; then
	failed+=("links into the build directory")
	printf 'ERROR: links that are broken once the package leaves this machine:\n%s\n' "${tied}" >&2
fi

# records <name> <directory to run in> <command...>: runs the command, with
# `--out-dir <dir>` already in it, and looks for the recording.
records() {
	local name="$1" dir="$2" status=0
	shift 2
	(cd "${dir}" && env -i HOME="${work}" PATH="${app_dir}/bin:${tools}" "$@") \
		</dev/null >"${work}/${name}.log" 2>&1 || status=$?
	if [ "${status}" -eq 0 ] &&
		[ -n "$(find "${work}/${name}.out" -name '*.ct' -size +0c -print -quit 2>/dev/null)" ]; then
		echo "check-recorders: ${name}: recorded"
		return
	fi
	failed+=("${name}")
	{
		echo "ERROR: the package's ${name} recorder made no recording (exit ${status}):"
		echo "  $*"
		tail -n 15 "${work}/${name}.log" | sed 's/^/  | /'
	} >&2
}

mkdir "${work}/Ruby.out" "${work}/Noir.out" "${work}/WebAssembly.out"

printf 'def add(a, b)\n  a + b\nend\nputs add(1, 2)\n' >"${work}/add.rb"
records Ruby "${work}" "${app_dir}/bin/ruby" "${app_dir}/bin/codetracer-ruby-recorder" \
	--out-dir "${work}/Ruby.out" "${work}/add.rb"

# A copy: `nargo` writes beside the program.
cp -r "${root}/test-programs/noir_example" "${work}/noir_example"
chmod -R u+w "${work}/noir_example"
records Noir "${work}/noir_example" "${app_dir}/bin/nargo" trace --out-dir "${work}/Noir.out"

rustc --target=wasm32-wasip1 -g --cap-lints=allow -o "${work}/sample_atomic.wasm" \
	"${root}/examples/wasm_sample_atomic/sample_atomic.rs" ||
	echo "ERROR: rustc could not compile the WebAssembly program; it needs the wasm32-wasip1 target" >&2
records WebAssembly "${work}" "${app_dir}/bin/wazero" run --out-dir "${work}/WebAssembly.out" \
	"${work}/sample_atomic.wasm"

if [ "${#failed[@]}" -gt 0 ]; then
	echo "ERROR: no package is made without its recorders; not working: ${failed[*]}" >&2
	exit 1
fi
