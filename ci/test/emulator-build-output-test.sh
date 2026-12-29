#!/usr/bin/env bash
# ci/test/emulator-build-output-test.sh -- src/db-backend/build.rs reports the
# MCR emulator's build in one line: the part that failed and its exit code, and
# nothing a tool printed.
#
# It runs the SHIPPED build script over a stand-in recorder, through the script
# the AppImage and the release build use (appimage-scripts/build_db_backend.sh).
# The crate around it is a stand-in too, with cc as its only dependency, so the
# test costs seconds. Every tool of the stand-in prints a marker; the marker
# must be in the build's own log and nowhere in what cargo prints. Cases: the
# generator, the compiler and the linker failing, the wasm32 build failing
# (where cc prints the compiler's lines itself), and a build that passes.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
repo="$PWD"
failures=0
ok() { echo "  ok   $*"; }
fail() {
	echo "  FAIL $*"
	failures=$((failures + 1))
}

command -v cargo >/dev/null || {
	echo "FAIL: 'cargo' is not on PATH; run this test inside codetracer's dev shell" >&2
	exit 1
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
marker=PLANTED-WARNING-51c9
private=planted-recorder
crate="$work/src/db-backend"
emulator="$work/$private/ct_emulator"
extra="$work/$private/ct_interpose/src/ct_interpose"
mkdir -p "$extra" "$crate/src" "$emulator/src/ct_emulator" "$work/nim-lib" "$work/bin" "$work/prefix/bin"

# The crate: the shipped build script, and the shipped cc version.
cp src/db-backend/build.rs src/db-backend/path_tools.rs "$crate/"
cp -R src/db-backend/wasm-sysroot "$crate/"
cc_version="$(grep -A1 '^name = "cc"$' src/db-backend/Cargo.lock | sed -n 's/^version = "\(.*\)"/\1/p')"
cat >"$crate/Cargo.toml" <<TOML
[package]
name = "replay-server"
version = "0.1.0"
edition = "2024"

[build-dependencies]
cc = "=$cc_version"

[features]
io-transport = []

[workspace]
TOML
echo 'fn main() {}' >"$crate/src/main.rs"

# The recorder: a generator and a compiler that both print the marker.
echo '/* nimbase */' >"$work/nim-lib/nimbase.h"
echo 'int planted_extra(void) { return 0; }' >"$extra/xxh64.c"
echo NimMain >"$emulator/mcr_emulator.exports"
cat >"$emulator/build_native_api.sh" <<'SH'
#!/usr/bin/env bash
echo "ct_emulator/src/planted.nim(3, 5) Warning: $PLANTED_MARKER"
echo "    3 | let $PLANTED_MARKER = 1" >&2
echo "cargo:warning=$PLANTED_MARKER"
[ "$PLANTED_FAILURE" != generator ] || exit 7
out="$(cd "$(dirname "$0")" && pwd)/build/${PLANTED_C_DIR:-native_c_files}"
mkdir -p "$out"
echo "$PLANTED_NIM_LIB" >"$out/.nim_lib_path"
echo 'void NimMain(void) {}' >"$out/@memulator_wasm_api.nim.c"
SH
sed 's/native_c_files/wasm_c_files/' "$emulator/build_native_api.sh" >"$emulator/build_wasm_api.sh"
real_cc="$(command -v cc || command -v gcc || command -v clang)"
cat >"$work/bin/planted-cc" <<SH
#!/usr/bin/env bash
echo "src/planted.c:12:3: warning: unused variable '\$PLANTED_MARKER'" >&2
echo "   12 |   int \$PLANTED_MARKER = 1;" >&2
case "\$PLANTED_FAILURE:\$*" in
compiler:*@memulator*) exit 9 ;;
linker:*-shared* | linker:*-dynamiclib*) exit 11 ;;
esac
exec "$real_cc" "\$@"
SH
chmod +x "$work/bin/planted-cc"

export PLANTED_MARKER="$marker" PLANTED_NIM_LIB="$work/nim-lib"
export CT_CODETRACER_NATIVE_RECORDER_SIBLING="$work/$private"
export CODETRACER_DB_BACKEND_SKIP_DIRENV=1 CC="$work/bin/planted-cc" CC_wasm32_unknown_unknown="$work/bin/planted-cc"
unset CARGO_TARGET_DIR CARGO_BUILD_TARGET CARGO_ENCODED_RUSTFLAGS

# build WHAT WORKFLOW COMMAND...: one build from a clean tree, into $work/out.
build() {
	local workflow="$2"
	export PLANTED_FAILURE="$1"
	shift 2
	rm -rf "$crate/target" "$emulator/build"
	rc=0
	GITHUB_ACTIONS="$workflow" "$@" >"$work/out" 2>&1 || rc=$?
}
release_build() { ROOT_PATH="$work" CODETRACER_PREFIX="$work/prefix" bash "$repo/appimage-scripts/build_db_backend.sh"; }
wasm_build() { (cd "$crate" && cargo build --target wasm32-unknown-unknown); }

# silent WHAT: no marker and no path of the recorder in what was printed.
silent() {
	if grep -qE "$marker|$private|planted\.(c|nim)" "$work/out"; then
		fail "$1: the build's own output was printed: $(grep -E "$marker|$private|planted\.(c|nim)" "$work/out" | head -n 3)"
	else
		ok "$1: nothing a tool printed, and no path of the recorder, is in the output"
	fi
}

for case in "generator|generating its C (exit 7)" "compiler|compiling its C (exit 9)" "linker|linking its library (exit 11)"; do
	what="${case%%|*}"
	build "$what" true release_build
	if [ "$rc" -ne 0 ] && grep -qF "the MCR emulator's build failed at: ${case#*|}" "$work/out"; then
		ok "$what fails the release build, named with its exit code"
	else
		fail "$what: exit $rc, or no line naming '${case#*|}': $(tail -n 12 "$work/out")"
	fi
	silent "$what"
	log="$(find "$crate/target" -name mcr-emulator-build.log)"
	if [ -n "$log" ] && grep -q "$marker" "$log" && [ -z "$(find "$log" -perm /077)" ]; then
		ok "$what: the output is in a file in OUT_DIR that only this user can read"
	else
		fail "$what: no log with the output in OUT_DIR, or others can read it: $(ls -l "$log" 2>&1)"
	fi
done

build generator "" release_build
named="$(sed -n 's/.*its output is in //p' "$work/out")"
if [ -f "$named" ]; then ok "outside a workflow the log is named"; else fail "outside a workflow the log is not named"; fi
export PLANTED_C_DIR=wasm_c_files
build compiler true wasm_build
if [ "$rc" -ne 0 ] && grep -qE "the MCR emulator's build failed at: compiling its C \(exit [0-9]+\)" "$work/out"; then
	ok "a compiler that fails for wasm32 is named with an exit code"
else
	fail "wasm32: exit $rc, or no line naming the part: $(tail -n 12 "$work/out")"
fi
silent "wasm32, compiler"
if grep -rqs --include=mcr-emulator-build.log "unused variable '$marker'" "$crate/target"; then
	ok "wasm32: the compiler's lines are in the log"
else
	fail "wasm32: the compiler's lines are in no log"
fi

unset PLANTED_C_DIR
build none true release_build
if [ "$rc" -eq 0 ] && grep -qF "db-backend: linked Nim MCR emulator (" "$work/out" &&
	[ -n "$(find "$work/prefix/lib" -name 'libmcr_emulator.*' 2>/dev/null)" ]; then
	ok "a build that passes says so and delivers the library"
else
	fail "a build that passes: exit $rc, or no line, or no library: $(tail -n 12 "$work/out")"
fi
silent "a build that passes"
left="$(find "$crate/target" -name 'mcr-emulator-build.*')"
if [ -z "$left" ]; then ok "a build that passes leaves no log"; else fail "a build that passes left $left"; fi

echo "== the library on its own (ci/build/emulator-library.sh)"
mkdir -p "$work/dest" "$work/none"
build none true bash ci/build/emulator-library.sh "$work/dest"
if [ "$rc" -eq 0 ] && [ "$(find "$work/dest" -type f -printf '%f\n' | sed 's/\.[a-z]*$//')" = libmcr_emulator ]; then
	ok "it builds the library and puts it, and nothing else, in the folder named"
else
	fail "exit $rc, in the folder: $(ls "$work/dest"); $(tail -n 3 "$work/out")"
fi
silent "the library alone"
build compiler true bash ci/build/emulator-library.sh "$work/none"
if [ "$rc" -ne 0 ] && [ -z "$(ls "$work/none")" ]; then ok "a failed compile fails it and leaves no library"; else fail "a failed compile: exit $rc, in the folder: $(ls "$work/none")"; fi
silent "the library alone, failing"

[ "$failures" -eq 0 ] || {
	echo "emulator-build-output-test: $failures check(s) failed"
	exit 1
}
echo "emulator-build-output-test: all checks passed"
