#!/usr/bin/env bash
# =============================================================================
# Bundle the io-mon file monitor into an AppDir: the `io-mon` CLI and its
# interpose shim, which `ct test run` captures the files its tests read with.
#
#   appimage-scripts/bundle_io_mon.sh <APP_DIR> <CT_IO_MON>
#
#   CT_IO_MON  the flake's `ct-io-mon` package: io-mon built by io-mon's own
#              recipe from the revision flake.lock pins (`bin/io-mon`,
#              `lib/librepro_monitor_shim.so`). The Nix package ships the same
#              build.
#
# Lays out
#
#   <APP_DIR>/bin/io-mon                       loader wrapper -> io-mon.real
#   <APP_DIR>/lib/librepro_monitor_shim.so     the shim, byte for byte
#
# which is where the two lookups find them:
#
#   * `ct-test` looks for `io-mon` beside its own executable
#     (`findSnoopCli`, src/ct_test/incremental/io_mon_capture.nim), then on
#     PATH;
#   * io-mon looks for the shim in `<dir of its executable>/../lib` first
#     (`findShimLibrary`, io-mon's src/io_mon/shim_discovery.nim).
#
# Both read the directory of their executable from /proc/self/exe. A program
# started through the bundled loader sees the LOADER there, and
# build_appimage.sh keeps that loader in <APP_DIR>/bin for exactly this reason,
# so the wrapped `ct-test` and the wrapped `io-mon` both resolve to
# <APP_DIR>/bin and the shim to <APP_DIR>/lib.
#
# Without them a `ct test run` from the AppImage cannot tell which files its
# tests read. It still issues certificates, with `read_set = not-captured` and
# `untracked = true`, but it can never withhold one for an untracked file a test
# read.
#
# WHY THE SHIM IS NOT REWRITTEN. The shim is LD_PRELOADed into the programs the
# tests run, which come from the user's machine, not from this AppDir. Its C
# runtime must resolve through the program that loads it, and any DT_RUNPATH on
# it stops that (io-mon's scripts/build_shim.sh refuses to publish a shim that
# carries one, and says why). build_appimage.sh rewrites the RPATH of every
# other library in lib/, so it skips this one, and this script fails if the shim
# it copied carries a RUNPATH or needs anything but the C runtime.
#
# Runs after build_appimage.sh has bundled glibc into the AppDir, and copies the
# loader and libc itself when they are not there yet (the AppDir that
# ci/test/packaged-io-mon-capture.sh stages has nothing else in it).
# =============================================================================
set -euo pipefail

APP_DIR="$1"
CT_IO_MON="$2"

SHIM_NAME=librepro_monitor_shim.so

[ -x "${CT_IO_MON}/bin/io-mon" ] || {
	echo "bundle_io_mon.sh: ${CT_IO_MON} has no bin/io-mon" >&2
	exit 1
}
[ -f "${CT_IO_MON}/lib/${SHIM_NAME}" ] || {
	echo "bundle_io_mon.sh: ${CT_IO_MON} has no lib/${SHIM_NAME}" >&2
	exit 1
}

mkdir -p "${APP_DIR}/bin" "${APP_DIR}/lib"
cp -L "${CT_IO_MON}/bin/io-mon" "${APP_DIR}/bin/io-mon"
cp -L "${CT_IO_MON}/lib/${SHIM_NAME}" "${APP_DIR}/lib/${SHIM_NAME}"
chmod u+w "${APP_DIR}/bin/io-mon" "${APP_DIR}/lib/${SHIM_NAME}"

# The shim, as io-mon published it: no RUNPATH, and only C-runtime NEEDED
# entries, which the loading program supplies.
shim_runpath=$(LC_ALL=C readelf -d -W "${APP_DIR}/lib/${SHIM_NAME}" |
	sed -n 's/.*(RUNPATH).*Library runpath: \[\(.*\)\]/\1/p')
if [ -n "${shim_runpath}" ]; then
	echo "bundle_io_mon.sh: ${SHIM_NAME} carries DT_RUNPATH ${shim_runpath}; a preloaded library must carry none" >&2
	exit 1
fi
while IFS= read -r needed; do
	case "${needed}" in
	libc.so.6 | libm.so.6 | libdl.so.2 | libpthread.so.0 | librt.so.1 | ld-linux*) ;;
	*)
		echo "bundle_io_mon.sh: ${SHIM_NAME} needs ${needed}, which a program outside the AppImage cannot be relied on to provide" >&2
		exit 1
		;;
	esac
done < <(LC_ALL=C readelf -d -W "${APP_DIR}/lib/${SHIM_NAME}" | sed -n 's/.*(NEEDED).*Shared library: \[\(.*\)\]/\1/p')

# The loader and libc `io-mon` was linked against: the matched pair
# build_appimage.sh bundles from ct_unwrapped's PT_INTERP. The flake builds both
# against the same toolchain glibc; copy them only when the AppDir has none.
LOADER_SRC=$(patchelf --print-interpreter "${APP_DIR}/bin/io-mon")
LOADER=$(basename "${LOADER_SRC}")
GLIBC_DIR=$(dirname "${LOADER_SRC}")
if [ ! -e "${APP_DIR}/bin/${LOADER}" ]; then
	cp -L "${LOADER_SRC}" "${APP_DIR}/bin/${LOADER}"
	chmod +x "${APP_DIR}/bin/${LOADER}"
	for glibc_lib in libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1; do
		if [ -e "${GLIBC_DIR}/${glibc_lib}" ]; then
			cp -n -L "${GLIBC_DIR}/${glibc_lib}" "${APP_DIR}/lib/"
		fi
	done
fi

# io-mon's own libraries, glibc excluded (it is the loader's matched pair).
libs=$(lddtree -l "${APP_DIR}/bin/io-mon" 2>/dev/null | grep -v glibc | grep '^/nix' || true)
if [ -n "${libs}" ]; then
	# shellcheck disable=SC2086
	cp -n -L ${libs} "${APP_DIR}/lib/" 2>/dev/null || true
fi
chmod -R u+w "${APP_DIR}/lib"

# The host's loader path, as build_appimage.sh sets on everything it bundles:
# a binary run directly, bypassing its wrapper, then degrades instead of
# failing to exec.
if [ "$(uname -m)" = "aarch64" ]; then
	HOST_INTERPRETER=/lib/ld-linux-aarch64.so.1
else
	HOST_INTERPRETER=/lib64/ld-linux-x86-64.so.2
fi

binary="${APP_DIR}/bin/io-mon"
patchelf --set-interpreter "${HOST_INTERPRETER}" "${binary}"
patchelf --remove-rpath "${binary}"
# shellcheck disable=SC2016
patchelf --set-rpath '$ORIGIN/../lib' "${binary}"
mv "${binary}" "${binary}.real"
cat >"${binary}" <<EOF
#!/bin/sh
# GENERATED by appimage-scripts/bundle_io_mon.sh -- do not edit.
# Runs io-mon.real against the glibc bundled in the AppImage, through the
# loader in this directory, so /proc/self/exe names this directory and io-mon
# finds its shim in ../lib. No CODETRACER_APP_FILENAME: io-mon does not read
# it, and everything io-mon exports reaches the programs it monitors.
# This script's own tools come from the absolute folders of PATH, never from the
# working directory, which may be a project somebody else prepared. PATH itself
# stays as it is for CodeTracer and what it starts.
_ctw_path() (
  rest="\$PATH:" folders=
  while [ -n "\$rest" ]; do
    case \${rest%%:*} in /*) folders="\$folders\${folders:+:}\${rest%%:*}" ;; esac
    rest=\${rest#*:}
  done
  printf %s "\${folders:-/nonexistent}"
)
_ctw_self=\$(PATH=\$(_ctw_path); readlink -f "\$0") || exit 1
_ctw_here=\${_ctw_self%/*}
exec "\${_ctw_here}/${LOADER}" --argv0 "\${_ctw_here}/io-mon" --library-path "\${_ctw_here}/../lib" "\${_ctw_here}/io-mon.real" "\$@"
EOF
chmod +x "${binary}"
echo "Bundled io-mon: ${APP_DIR}/bin/io-mon, ${APP_DIR}/lib/${SHIM_NAME}"
