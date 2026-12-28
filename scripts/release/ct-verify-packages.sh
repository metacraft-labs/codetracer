#!/bin/sh
# Prove the native packages carry the release AppImage intact, and that every
# release file opens a recording on a clean system.
#
#   ct-verify-packages.sh --version 26.09.1 --appimage CodeTracer.AppImage \
#       --deb codetracer_26.09.1-1_amd64.deb --rpm codetracer-26.09.1-1.x86_64.rpm \
#       [--recording <dir> --expect <path:line> --expect-text <source text>] \
#       [--screenshots <dir>]
#
# Two halves, both fatal:
#
# 1. Identical tree. The AppImage's embedded tree and each package's
#    /usr/lib/codetracer are listed entry by entry: type, path, and the SHA-256
#    of every regular file (the target of every symlink). The lists must be
#    equal. A package that dropped a directory, or carried different bytes,
#    fails here, before anyone installs it.
#
# 2. The installed program works. ct-check-installed.sh runs in a clean
#    container per release file and system: the .deb in $CT_DEB_IMAGES
#    (debian:12 ubuntu:24.04), the .rpm in $CT_RPM_IMAGES (fedora:40), and the
#    AppImage in all of them. There `ct --version` names this release, every
#    shipped program and library finds its libraries, and a recording opens
#    twice: through the shipped replay-server, and in the desktop window as an
#    ordinary user starts it. Both must stop at the recording's first step.
#    Every combination runs, and all that fail are named at the end.
#
# The recording is a fixture of the commit being released, because its format
# changes with the program: src/db-backend/trace, which keeps its source files
# in files/ as a recorded program does. It starts in `main`, line 18.
#
# Needs: od, unsquashfs, dpkg-deb, rpm, rpm2cpio, cpio, sha256sum, GNU find, and
# docker or podman (CONTAINER_RUNTIME picks one explicitly).
set -eu

HERE_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
version=''
appimage=''
deb=''
rpm=''
deb_images="${CT_DEB_IMAGES:-debian:12 ubuntu:24.04}"
rpm_images="${CT_RPM_IMAGES:-fedora:40}"
recording="$HERE_DIR/../../src/db-backend/trace"
expect='test_code/rust_struct_test.rs:18'
expect_text='fn main() {'
screenshots=''

log() { printf 'ct-verify-packages: %s\n' "$*" >&2; }
die() {
	printf 'ct-verify-packages: ERROR: %s\n' "$*" >&2
	exit 1
}

while [ $# -gt 0 ]; do
	case "$1" in
	--version)
		version="$2"
		shift 2
		;;
	--appimage)
		appimage="$2"
		shift 2
		;;
	--deb)
		deb="$2"
		shift 2
		;;
	--rpm)
		rpm="$2"
		shift 2
		;;
	--recording)
		recording="$2"
		shift 2
		;;
	--expect)
		expect="$2"
		shift 2
		;;
	--expect-text)
		expect_text="$2"
		shift 2
		;;
	--screenshots)
		screenshots="$2"
		shift 2
		;;
	*) die "unknown argument: $1" ;;
	esac
done
[ -n "$version" ] && [ -f "$appimage" ] || die '--version and an existing --appimage are required'
[ -n "$deb$rpm" ] || die 'nothing to verify: pass --deb and/or --rpm'
for f in "$deb" "$rpm"; do [ -z "$f" ] || [ -f "$f" ] || die "$f does not exist"; done

[ -d "$recording" ] || die "the recording $recording does not exist"

abspath() { printf '%s/%s\n' "$(CDPATH='' cd -- "$(dirname -- "$1")" && pwd)" "$(basename -- "$1")"; }
appimage="$(abspath "$appimage")"
[ -z "$deb" ] || deb="$(abspath "$deb")"
[ -z "$rpm" ] || rpm="$(abspath "$rpm")"
recording="$(CDPATH='' cd -- "$recording" && pwd)"
if [ -n "$screenshots" ]; then
	mkdir -p "$screenshots"
	screenshots="$(CDPATH='' cd -- "$screenshots" && pwd)"
fi

work="$(mktemp -d)"
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT INT TERM

# manifest <dir>: one line per entry, sorted: "<type> <path> <sha256|target>".
manifest() {
	(cd "$1" && {
		find . -mindepth 1 ! -type f -printf '%y %p %l\n'
		find . -type f -print0 | xargs -0 -r sha256sum | sed -E 's/^([0-9a-f]{64})  (.*)$/f \2 \1/'
	}) | LC_ALL=C sort
}

log "listing the AppImage tree"
sh "$HERE_DIR/appimage-extract.sh" "$appimage" "$work/appimage"
manifest "$work/appimage" >"$work/appimage.manifest"
n="$(wc -l <"$work/appimage.manifest" | tr -d ' ')"
[ "$n" -gt 0 ] || die 'the AppImage tree is empty'

check_tree() { # check_tree <label> <extracted-root>
	_r="$2"
	[ -d "$_r/usr/lib/codetracer" ] || die "$1 does not install /usr/lib/codetracer"
	[ -x "$_r/usr/bin/ct" ] || die "$1 does not install an executable /usr/bin/ct"
	grep -q '/usr/lib/codetracer/AppRun' "$_r/usr/bin/ct" || die "$1's /usr/bin/ct does not run /usr/lib/codetracer/AppRun"
	manifest "$_r/usr/lib/codetracer" >"$work/pkg.manifest"
	if ! diff -u "$work/appimage.manifest" "$work/pkg.manifest" >"$work/pkg.diff"; then
		head -40 "$work/pkg.diff" >&2
		die "$1 does not install the AppImage's tree intact under /usr/lib/codetracer"
	fi
	_ww="$(find "$_r/usr" -perm -o+w ! -type l | head -5)"
	[ -z "$_ww" ] || die "$1 installs world-writable files under /usr, e.g.: $_ww"
	log "ok  $1: $n entries, identical to the AppImage"
}

if [ -n "$deb" ]; then
	dpkg-deb -x "$deb" "$work/deb"
	check_tree "$(basename "$deb")" "$work/deb"
fi
if [ -n "$rpm" ]; then
	mkdir -p "$work/rpm"
	(cd "$work/rpm" && rpm2cpio "$rpm" | cpio -idm --quiet)
	check_tree "$(basename "$rpm")" "$work/rpm"
fi

# ── the installed program works ───────────────────────────────────────────────
runtime="${CONTAINER_RUNTIME:-}"
if [ -z "$runtime" ]; then
	if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
		runtime=docker
	elif command -v podman >/dev/null 2>&1; then
		runtime=podman
	else
		die 'neither a working docker nor podman is available for the install check'
	fi
fi
log "install check with $runtime"

# check_installed <image> <format> <release file> <what to install for the window>
#
# Everything is mounted read-only, except the directory for screenshots.
# Chromium keeps its shared memory in /dev/shm, of which a container gets 64 MB
# by default.
failures=''
runs=0
check_installed() {
	runs=$((runs + 1))
	_name="$(basename -- "$3")"
	log "checking $_name in $1"
	set -- "$1" "$2" "$3" "$4" "$(printf '%s' "$_name in $1" | tr -c 'A-Za-z0-9.' '-').png"
	if "$runtime" run --rm --shm-size 1g \
		-v "$(dirname -- "$3"):/pkgs:ro" -v "$HERE_DIR:/check:ro" -v "$recording:/recording:ro" \
		${screenshots:+-v "$screenshots:/screenshots" -e "SCREENSHOT=/screenshots/$5"} \
		-e "WANT=$version" -e "WINDOW_PACKAGES=$4" \
		-e RECORDING=/recording -e "EXPECT=$expect" -e "EXPECT_TEXT=$expect_text" \
		-e OPEN_RECORDING=/check/ct-open-recording.py \
		"$1" sh /check/ct-check-installed.sh "$2" "/pkgs/$_name" </dev/null; then
		log "ok  $_name works in $1"
	else
		log "FAILED  $_name does not work in $1"
		failures="$failures
  $_name in $1"
	fi
}

# need_runs <number so far> <what>: an empty list of images must not pass.
need_runs() { [ "$runs" -gt "$1" ] || die "no system was named to check the $2 on"; }

# A package gets nothing beside its own hard dependencies, so an incomplete list
# fails here. The AppImage can declare nothing; it gets the dependencies of the
# package for the same system.
if [ -n "$deb" ]; then
	before="$runs"
	deb_depends="$(dpkg-deb -f "$deb" Depends)"
	for image in $deb_images; do
		check_installed "$image" deb "$deb" ''
		check_installed "$image" appimage "$appimage" "$deb_depends"
	done
	need_runs "$before" .deb
fi
if [ -n "$rpm" ]; then
	before="$runs"
	rpm_requires="$(rpm -qp --nosignature --requires "$rpm" | grep -v '^rpmlib(' | tr '\n' ' ')"
	for image in $rpm_images; do
		check_installed "$image" rpm "$rpm" ''
		check_installed "$image" appimage "$appimage" "$rpm_requires"
	done
	need_runs "$before" .rpm
fi
[ -z "$failures" ] || die "these release files do not open a recording on a clean system:$failures"
log "all release files verified: $runs installs on clean systems"
