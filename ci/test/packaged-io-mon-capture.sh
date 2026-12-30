#!/usr/bin/env bash
# =============================================================================
# `ct test run` captures its tests' reads from a packaged CodeTracer's own
# io-mon, outside the dev shell.
#
#   ci/test/packaged-io-mon-capture.sh --appimage     an AppDir laid out by the
#                                                     AppImage recipe
#   ci/test/packaged-io-mon-capture.sh --build-tree   a build tree laid out by
#                                                     scripts/build-io-mon.sh,
#                                                     the tree the macOS app
#                                                     and the Windows
#                                                     installer copy
#   ci/test/packaged-io-mon-capture.sh --all          both, from one ct-test
#
# `ct test run` hands the run to `ct-test`, which runs every test process under
# the io-mon monitor it finds beside itself, with the shim from `../lib`, and
# withholds the certificate when a test read an untracked file. A package
# without the monitor, or with it somewhere else, still runs the tests and
# still issues, with `read_set = not-captured`: nothing fails. This check makes
# that a failure.
#
# Each mode puts a real ORC `ct-test` (compiled with the flags
# appimage-scripts/build_with_nim.sh uses; `CT_TEST_BIN` names a prebuilt one)
# in `<root>/bin/` and the monitor where the recipe puts it:
#
#   --appimage    the flake's `ct-io-mon` staged by
#                 appimage-scripts/bundle_io_mon.sh, after the loader and glibc
#                 are bundled from ct-test's PT_INTERP as build_appimage.sh
#                 bundles them from ct_unwrapped's, and ct-test wrapped by
#                 build_appimage.sh's own `wrap_with_bundled_loader`, read out
#                 of that script. So the AppDir's loader, not ct-test, is
#                 /proc/self/exe, as in the AppImage.
#   --build-tree  scripts/build-io-mon.sh from the io-mon checkout beside this
#                 repository (or `IO_MON_REPO`), into the tree.
#
# Then, on a copy of the D unittest fixture (src/ct_test/fixtures/
# d_unittest_project) plus a unittest that reads `scratch_input.txt` when it
# exists, with `$IO_MON` and
# `$REPRO_MONITOR_SHIM_LIB` unset and every PATH directory holding an `io-mon`
# removed, so only the package's monitor can answer:
#
#   * `scratch_input.txt` untracked: the run passes, `read_set = captured`, and
#     the certificate is withheld with `wrUntrackedInput` naming that file
#     alone (`unread.txt`, also untracked, was not read);
#   * without it: `read_set = captured`, issued, `untracked = true`.
#
# Why D: the run must reach a provider that EXECUTES the suite, or nothing is
# captured and nothing is decided. `d unittest/dub` declares it can run a
# project (`providerCapabilities`, src/ct_test/frameworks/d_unittest.nim);
# Python's unittest and pytest providers declare they cannot, and a run of
# them ends `nothing-executed`. dub, the compiler and the test binary are
# dynamically linked and load no JIT, so the capture is complete, where a
# static `go test` or a JIT `node --test` honestly reads `not-captured`. dub
# and ldc come from PATH, else through `nix shell nixpkgs#dub nixpkgs#ldc`
# (the provider's own fallback). Every case also requires `executed > 0`, so
# a run that executes nothing can never pass this check.
#
# Mocks: none. The real ct-test, the real io-mon and shim, a real git
# repository and the real dub and ldc. Touches no real state:
# CODETRACER_HOME and TEST_CERTIFICATES_DIR are scratch.
#
# Linux only. Needs nix, git, python3, patchelf, lddtree and readelf (the
# default dev shell has all of them), and dub and ldc on PATH or from nixpkgs.
#
# Run: bash ci/test/packaged-io-mon-capture.sh --appimage|--build-tree|--all
#      (or: just test-packaged-io-mon-capture)
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MODE="${1:---appimage}"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

case "${MODE}" in
--appimage | --build-tree | --all) ;;
*) fail "usage: $0 --appimage | --build-tree | --all" ;;
esac
[ "$(uname -s)" = Linux ] || fail "this check runs on Linux; the macOS app and the Windows installer are checked by their release builds"
for tool in nix git python3 patchelf readelf; do
	command -v "${tool}" >/dev/null || fail "'${tool}' is not on PATH"
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/packaged-io-mon-capture.XXXXXX")
trap 'chmod -R u+w "${WORK}" 2>/dev/null; rm -rf "${WORK}"' EXIT

# ---- ct-test ----------------------------------------------------------------
if [ -n "${CT_TEST_BIN:-}" ]; then
	ct_test="${CT_TEST_BIN}"
else
	ct_test="${WORK}/ct-test-build/ct-test"
	echo "compiling ct-test (ORC) ..."
	(cd "${ROOT_DIR}" && nim \
		-d:release \
		--mm:orc --threads:on --hints:off --warnings:off \
		--debugInfo --lineDir:on \
		--boundChecks:on --stacktrace:on --linetrace:on \
		--nimcache:"${WORK}/nimcache-ct-test" \
		--out:"${ct_test}" c ./src/ct_test/ct_test.nim)
fi
[ -x "${ct_test}" ] || fail "no ct-test at ${ct_test}"

# --all: both layouts, from the one ct-test.
if [ "${MODE}" = --all ]; then
	for mode in --appimage --build-tree; do
		CT_TEST_BIN="${ct_test}" bash "${BASH_SOURCE[0]}" "${mode}"
	done
	exit 0
fi

# ---- the package's bin/ and lib/ --------------------------------------------
root="${WORK}/root"
mkdir -p "${root}/bin" "${root}/lib"
cp -L "${ct_test}" "${root}/bin/ct-test"
chmod u+w "${root}/bin/ct-test"

case "${MODE}" in
--appimage)
	command -v lddtree >/dev/null || fail "'lddtree' is not on PATH"
	# Read by build_appimage.sh's wrap_with_bundled_loader, eval'd below.
	# shellcheck disable=SC2034
	APP_DIR="${root}"
	SYSTEM=$(nix eval --impure --raw --expr 'builtins.currentSystem')
	# The loader and glibc, bundled the way build_appimage.sh bundles them:
	# from the PT_INTERP of a binary the dev shell compiled.
	GLIBC_LOADER_SRC=$(patchelf --print-interpreter "${root}/bin/ct-test")
	BUNDLED_LOADER=$(basename "${GLIBC_LOADER_SRC}")
	cp -L "${GLIBC_LOADER_SRC}" "${root}/bin/${BUNDLED_LOADER}"
	chmod +x "${root}/bin/${BUNDLED_LOADER}"
	for glibc_lib in libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1; do
		src="$(dirname "${GLIBC_LOADER_SRC}")/${glibc_lib}"
		[ -e "${src}" ] && cp -L "${src}" "${root}/lib/"
	done
	ct_io_mon=$(nix build --no-link --print-out-paths "${ROOT_DIR}#packages.${SYSTEM}.ct-io-mon")
	bash "${ROOT_DIR}/appimage-scripts/bundle_io_mon.sh" "${root}" "${ct_io_mon}"
	# ct-test's own closure, and its interpreter and RPATH, as the AppImage
	# recipe gives every binary in PATCHELF_BINARIES.
	libs=$(lddtree -l "${root}/bin/ct-test" 2>/dev/null | grep -v glibc | grep '^/nix' || true)
	if [ -n "${libs}" ]; then
		# shellcheck disable=SC2086
		cp -n -L ${libs} "${root}/lib/"
	fi
	chmod -R u+w "${root}/lib"
	if [ "$(uname -m)" = aarch64 ]; then
		host_interpreter=/lib/ld-linux-aarch64.so.1
	else
		host_interpreter=/lib64/ld-linux-x86-64.so.2
	fi
	patchelf --set-interpreter "${host_interpreter}" "${root}/bin/ct-test"
	patchelf --remove-rpath "${root}/bin/ct-test"
	# shellcheck disable=SC2016
	patchelf --set-rpath '$ORIGIN/../lib' "${root}/bin/ct-test"
	# build_appimage.sh's wrapper generator, exactly as that script defines it.
	wrapper_src=$(awk '/^wrap_with_bundled_loader\(\) \{$/ {on=1} on {print} on && /^}$/ {exit}' \
		"${ROOT_DIR}/appimage-scripts/build_appimage.sh")
	[ -n "${wrapper_src}" ] || fail "could not read wrap_with_bundled_loader out of build_appimage.sh"
	eval "${wrapper_src}"
	wrap_with_bundled_loader "${root}/bin/ct-test"
	# The shim must reach the monitored programs as io-mon published it.
	runpath=$(LC_ALL=C readelf -d -W "${root}/lib/librepro_monitor_shim.so" | grep '(RUNPATH)' || true)
	[ -z "${runpath}" ] || fail "the staged shim carries a RUNPATH: ${runpath}"
	;;
--build-tree)
	bash "${ROOT_DIR}/scripts/build-io-mon.sh" "${root}" "${WORK}/nimcache-io-mon"
	;;
esac
[ -x "${root}/bin/io-mon" ] || fail "no bin/io-mon beside bin/ct-test"
[ -f "${root}/lib/librepro_monitor_shim.so" ] || fail "no lib/librepro_monitor_shim.so"
echo "ok   ${MODE#--}: bin/io-mon beside bin/ct-test, the shim in lib/"

# ---- a project whose test reads an untracked file ---------------------------
ws="${WORK}/workspace"
cp -r "${ROOT_DIR}/src/ct_test/fixtures/d_unittest_project" "${ws}"
chmod -R u+w "${ws}"
cat >"${ws}/source/reads_input.d" <<'D'
module reads_input;

import std.file : exists, read;

unittest {
    if (exists("scratch_input.txt")) {
        cast(void) read("scratch_input.txt");
    }
}
D
printf '.dub\n*-test-*\ndub.selections.json\n' >"${ws}/.gitignore"
git -C "${ws}" init -q
git -C "${ws}" add -A
git -C "${ws}" -c user.email=ct@example.invalid -c user.name=ct \
	-c commit.gpgsign=false commit -qm fixture

# PATH without any io-mon.
narrow_path=""
IFS=: read -r -a path_dirs <<<"${PATH}"
for dir in "${path_dirs[@]}"; do
	[ -e "${dir}/io-mon" ] || narrow_path="${narrow_path:+${narrow_path}:}${dir}"
done

mkdir -p "${WORK}/home" "${WORK}/certificates"

# run_case <label> -> the summary in "${WORK}/<label>.json"
run_case() {
	local label="$1" code=0
	(cd "${ws}" && env -u IO_MON -u REPRO_MONITOR_SHIM_LIB \
		PATH="${narrow_path}" \
		CODETRACER_HOME="${WORK}/home" TEST_CERTIFICATES_DIR="${WORK}/certificates" \
		"${root}/bin/ct-test" test run --workspace .) \
		>"${WORK}/${label}.json" 2>"${WORK}/${label}.err" || code=$?
	if [ "${code}" -ne 0 ]; then
		cat "${WORK}/${label}.json" "${WORK}/${label}.err" >&2
		fail "ct-test test run (${label}) exited ${code}"
	fi
}

printf 'read by a test\n' >"${ws}/scratch_input.txt"
printf 'read by nobody\n' >"${ws}/unread.txt"
run_case reads-untracked
python3 - "${WORK}/reads-untracked.json" <<'PY' || {
import json, sys
summary = json.load(open(sys.argv[1]))
cert = summary["certificate"]
assert summary["verdict"] == "passed", summary
assert summary["executed"] > 0 and summary["unrunnable"] == 0, summary
assert cert["read_set"] == "captured", cert
assert cert["issued"] is False, cert
assert cert["withheld_reason"] == "wrUntrackedInput", cert
assert cert["untracked_inputs"] == ["scratch_input.txt"], cert
PY
	cat "${WORK}/reads-untracked.err" >&2
	fail "an untracked file a test read did not withhold"
}
echo "ok   an untracked file a test read withholds, read by the package's io-mon"

rm "${ws}/scratch_input.txt"
run_case reads-tracked
python3 - "${WORK}/reads-tracked.json" <<'PY' || fail "a run that read no untracked file did not issue"
import json, sys
summary = json.load(open(sys.argv[1]))
cert = summary["certificate"]
assert summary["verdict"] == "passed", summary
assert summary["executed"] > 0 and summary["unrunnable"] == 0, summary
assert cert["read_set"] == "captured", cert
assert cert["issued"] is True, cert
assert cert["untracked"] is True, cert
PY
echo "ok   an untracked file nobody read issues, with untracked = true"
