#!/usr/bin/env bash
#
# wasm-dev-profile-sysroot-test.sh — the wasm32 developer profile compiles
# against an Emscripten cache whose sysroot is empty.
#
# `ci/lib/wasm-cc.sh` compiles each C file with Emscripten's clang directly,
# using the flags `emcc --cflags` prints. Those name `--sysroot=<EM_CACHE>/
# sysroot`, but printing them does not populate that directory: only an `emcc`
# compile or link, or `embuilder`, does. Emscripten's default cache lives under
# /tmp (`/tmp/<emscripten>_cache`), so after the host's tmp cleaner or a
# reboot emptied it, every vm-unit-wasm compile failed on
# `fatal error: 'string.h' file not found` until something happened to run
# emcc (measured 2026-12-09/10 on the Linux workstation, Emscripten 4.0.21).
#
# The test points EM_CACHE at a fresh, empty directory, sets the profile up
# and compiles a C file that includes <string.h> through `wasm-cc.sh`. The
# compile must succeed and the sysroot must then hold the header.
#
# It also checks the lane's half: `run-nim-test-lane.sh` prepares EM_CACHE
# through `ci/lib/em-cache.sh` before the profile, so the cache it uses is a
# physical directory outside /tmp unless the caller chose one.
#
# Needs `emcc` (the dev shell's Emscripten). Without it the test says SKIP.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${repo_root}"

if ! command -v emcc >/dev/null 2>&1; then
	echo "SKIP: emcc is not on the PATH (run inside the dev shell)"
	exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
fail=0
# check <what> <command...>: runs the command and reports it.
check() {
	local what="$1"
	shift
	if "$@"; then
		echo "  ok   ${what}"
	else
		echo "  FAIL ${what}"
		fail=1
	fi
}

# 1. An empty cache: the profile must still compile a file that needs libc.
export EM_CACHE="${work}/empty-cache"
mkdir -p "${EM_CACHE}"
unset CT_WASM_CC CT_WASM_CLANG CT_WASM_CFLAGS CT_WASM_OBJ_CACHE
# shellcheck source=ci/lib/wasm-dev-profile.sh
source ci/lib/wasm-dev-profile.sh
profile_rc=0
ct_wasm_dev_profile "" || profile_rc=$?
check "the profile sets up over an empty cache" test "${profile_rc}" -eq 0
cat >"${work}/uses_libc.c" <<'C'
#include <string.h>
int ct_probe_len(const char *s) { return (int)strlen(s); }
C
compile_rc=0
bash ci/lib/wasm-cc.sh -c "${work}/uses_libc.c" -o "${work}/uses_libc.o" \
	>"${work}/compile.log" 2>&1 || compile_rc=$?
compiled=1
[ "${compile_rc}" -eq 0 ] && [ -s "${work}/uses_libc.o" ] && compiled=0
check "a C file including <string.h> compiles through wasm-cc.sh" test "${compiled}" -eq 0
[ "${compile_rc}" -eq 0 ] || sed 's/^/       /' "${work}/compile.log" | head -5
check "the sysroot holds string.h afterwards" test -f "${EM_CACHE}/sysroot/include/string.h"

# 2. The lane prepares the cache through em-cache.sh before the profile.
prepared_before_profile() {
	awk '/ct_em_cache_prepare/ { if (!p) p = NR }
	     /ct_wasm_dev_profile "/ { if (!w) w = NR }
	     END { exit !(p && w && p < w) }' ci/lib/run-nim-test-lane.sh
}
check "run-nim-test-lane.sh prepares EM_CACHE through em-cache.sh for wasm" prepared_before_profile

if [ "${fail}" -ne 0 ]; then
	echo "wasm-dev-profile-sysroot-test: FAILED"
	exit 1
fi
echo "wasm-dev-profile-sysroot-test: ok"
