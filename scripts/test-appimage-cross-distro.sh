#!/usr/bin/env bash
# =============================================================================
# Smoke-test a CodeTracer AppImage on multiple Linux distros via Docker/Podman.
#
# Why this matters
#   Our AppImage is built inside the Nix dev shell.  Nix-store binaries hard-
#   code RPATHs pointing at /nix/store/... paths that don't exist on other
#   distros.  appimage-scripts/build_appimage.sh patches each binary's
#   interpreter back to /lib64/ld-linux-x86-64.so.2 and RPATH to
#   $ORIGIN/../lib, so the AppImage *should* be self-contained — but only
#   end-to-end testing on a non-Nix host catches a missed binary, a stale
#   patchelf list, or a glibc/libgcc symbol-version regression.
#
#   Without this script, the only cross-distro check is `appimage-lib-check`
#   running `./CodeTracer.AppImage --version` on ubuntu-latest.  That misses
#   anything Ubuntu also happens to ship (e.g. a stray glibc 2.39 symbol
#   wouldn't show until someone tried the binary on Debian 12 / glibc 2.36).
#
# What it does
#   For each distro listed in DEFAULT_DISTROS (or whatever you pass via
#   --distro), spin up a container with that distro's image, install the
#   minimum deps needed for AppImage extraction, copy the AppImage in, and
#   run a series of smoke commands.  We use `--appimage-extract-and-run`
#   throughout so we don't need FUSE inside the container (which most CI
#   container environments do not provide).
#
#   The smoke commands escalate from cheapest to most realistic:
#     1. --version          fast sanity check (fatal: gates portability)
#     2. --help             confirms argument parser loads (fatal)
#     3. bundled-glibc assertion (fatal): the AppImage ships its own glibc and
#        dynamic loader, and a passing --version does not prove they are what
#        got used -- it also passes when the HOST glibc happened to be new
#        enough. Assert on the resolved libc path, via `ld.so --list` and again
#        via LD_DEBUG on the real process.
#     4. record a tiny Noir package and read the recording back
#        (informational, NON-fatal): nargo / codetracer-wasm-recorder /
#        db-backend-record are
#        bundled INSIDE the AppImage, so this is the one record->replay we can
#        run with nothing installed in the container. A failure is reported but
#        does not fail the distro -- a known recorder bug may ship in an
#        internal release and be fixed by a follow-up.
#
# Usage
#   bash scripts/test-appimage-cross-distro.sh path/to/CodeTracer.AppImage
#   bash scripts/test-appimage-cross-distro.sh --distro ubuntu:22.04 path/to/...
#   bash scripts/test-appimage-cross-distro.sh --distro all path/to/...
#
# Environment
#   CONTAINER_RUNTIME    `docker` (default) or `podman`.
#   APPIMAGE_DISTROS     space-separated override for DEFAULT_DISTROS.
# =============================================================================

set -uo pipefail

DEFAULT_DISTROS=(
	"ubuntu:22.04"
	"ubuntu:24.04"
	"debian:12"
	"fedora:40"
	"archlinux:latest"
)

if [ -n "${APPIMAGE_DISTROS:-}" ]; then
	# shellcheck disable=SC2206
	DEFAULT_DISTROS=($APPIMAGE_DISTROS)
fi

CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-docker}"

REQUESTED_DISTROS=()
APPIMAGE_PATH=""

while [ $# -gt 0 ]; do
	case "$1" in
	--distro)
		if [ "$2" = "all" ]; then
			REQUESTED_DISTROS=("${DEFAULT_DISTROS[@]}")
		else
			REQUESTED_DISTROS+=("$2")
		fi
		shift 2
		;;
	-h | --help)
		sed -n '/^# Usage/,/^# ===/p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'
		exit 0
		;;
	*)
		APPIMAGE_PATH="$1"
		shift
		;;
	esac
done

if [ -z "$APPIMAGE_PATH" ]; then
	echo "test-appimage-cross-distro.sh: no AppImage path given" >&2
	echo "usage: $0 [--distro DISTRO] AppImage" >&2
	exit 2
fi
if [ ! -f "$APPIMAGE_PATH" ]; then
	echo "test-appimage-cross-distro.sh: '$APPIMAGE_PATH' not found" >&2
	exit 2
fi
if [ "${#REQUESTED_DISTROS[@]}" -eq 0 ]; then
	REQUESTED_DISTROS=("${DEFAULT_DISTROS[@]}")
fi

if ! command -v "$CONTAINER_RUNTIME" >/dev/null 2>&1; then
	echo "test-appimage-cross-distro.sh: '$CONTAINER_RUNTIME' not on PATH" >&2
	echo "  set CONTAINER_RUNTIME=podman if you don't have docker installed." >&2
	exit 2
fi

APPIMAGE_PATH="$(readlink -f "$APPIMAGE_PATH")"

# Per-distro package install commands.  Each one needs:
#   * `file` (so try_patchelf-style scripts can introspect binaries)
#   * `gzip`/`zstd`/the matching squashfs-tools to unpack the AppImage payload
#   * the basic shared libs the AppImage's patched binaries dlopen (libxcb,
#     fontconfig, etc.).  We err on the side of completeness because a
#     missing runtime library is exactly the kind of regression this script
#     should surface.
install_deps_ubuntu_debian() {
	cat <<'EOF'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends \
  ca-certificates file zstd squashfs-tools \
libfontconfig1 libfreetype6 libxcb1 libxcb-cursor0 libxkbcommon0 \
  libnss3 libgbm1 libdrm2 libatk-bridge2.0-0 libatk1.0-0 libcups2 \
  libpango-1.0-0 libcairo2 libasound2t64 libgtk-3-0 libxss1 \
  >/tmp/apt.log 2>&1
EOF
}

install_deps_fedora() {
	cat <<'EOF'
dnf install -y -q \
  ca-certificates file zstd squashfs-tools \
fontconfig freetype libxcb xcb-util-cursor libxkbcommon \
  nss mesa-libgbm libdrm at-spi2-atk atk cups-libs \
  pango cairo alsa-lib-libs gtk3 libXScrnSaver \
  >/tmp/dnf.log 2>&1
EOF
}

install_deps_arch() {
	cat <<'EOF'
pacman -Sy --noconfirm --needed \
  ca-certificates file zstd squashfs-tools \
fontconfig freetype2 libxcb xcb-util-cursor libxkbcommon \
  nss mesa libdrm at-spi2-core atk cups \
  pango cairo alsa-lib gtk3 libxss \
  >/tmp/pacman.log 2>&1
EOF
}

deps_for() {
	case "$1" in
	ubuntu:* | debian:*) install_deps_ubuntu_debian ;;
	fedora:*) install_deps_fedora ;;
	archlinux:*) install_deps_arch ;;
	*) echo "echo 'no installer for $1' >&2; exit 1" ;;
	esac
}

# The smoke commands run inside the container.  `--appimage-extract-and-run`
# unpacks the squashfs to a temp dir on each invocation, which (a) skips
# FUSE entirely (FUSE is rarely available in container sandboxes) and
# (b) makes failures easier to localise — a missing lib shows the path
# inside squashfs-root, not an opaque FUSE error.
smoke_commands() {
	cat <<'EOF'
set -e
# AppImage is bind-mounted read-only from the host; copy to a writable
# location so --appimage-extract-and-run can stage its squashfs tree.
cp /work/AppImage /tmp/CodeTracer.AppImage
chmod +x /tmp/CodeTracer.AppImage
APPIMAGE=/tmp/CodeTracer.AppImage
cd /tmp

# 1. --version — exercises the core binary's loader path.  Surfaces
#    glibc symbol-version mismatches and missing NEEDED libs (this is
#    what flagged libbpf/libelf as previously-unbundled).
echo "--- $($APPIMAGE --appimage-extract-and-run --version) ---"

# 2. --help — exercises the argument parser, which pulls in more of the
#    Nim runtime than --version does.
$APPIMAGE --appimage-extract-and-run --help >/dev/null

# 3. Prove the bundled glibc is the one actually resolved.
#
#    A green --version is NOT evidence of portability on its own: it also
#    passes on a host whose glibc simply happens to be new enough, which is
#    exactly how "works on Arch, broken on the four other distros we ship to"
#    went unnoticed. Assert on the resolved path instead of on the exit code.
echo "--- verifying the AppImage resolves its OWN glibc ---"
rm -rf /tmp/verify && mkdir -p /tmp/verify && cd /tmp/verify
$APPIMAGE --appimage-extract >/dev/null
APPDIR=/tmp/verify/squashfs-root

LOADER=$(ls "$APPDIR"/bin/ld-linux-*.so.* 2>/dev/null | head -1)
if [ -z "$LOADER" ]; then
	echo "FAIL: no bundled dynamic loader under $APPDIR/bin" >&2
	exit 1
fi
echo "bundled loader: $LOADER"

# (a) Deterministic: ask the bundled loader where it WOULD resolve libc from.
TARGET="$APPDIR/bin/ct_unwrapped.real"
[ -f "$TARGET" ] || TARGET="$APPDIR/bin/ct_unwrapped"
resolved=$("$LOADER" --library-path "$APPDIR/lib" --list "$TARGET" |
	awk '$1=="libc.so.6"{print $3}')
echo "ld.so --list  : libc.so.6 => ${resolved:-<unresolved>}"
case "$resolved" in
"$APPDIR"/*) ;;
*)
	echo "FAIL: libc.so.6 resolves outside the AppDir (${resolved:-<unresolved>})" >&2
	exit 1
	;;
esac

# (b) Reality: the same claim about a process that actually runs. LD_DEBUG
#     reports what the loader really mapped, not what it would have chosen.
#
#     Invoke the LOADER the way the wrapper does, rather than running
#     $APPDIR/bin/ct_unwrapped. That path is now a bash wrapper, so LD_DEBUG
#     would attach to bash first and the first "calling init:" line reported
#     would be BASH's libc -- the host's -- which says nothing about the
#     program. This check failed on debian:12 and ubuntu:22.04 for exactly that
#     reason, on an AppImage that was in fact running correctly: `--version`
#     printed the version on both, which glibc 2.35/2.36 could not have done
#     had the host libc been the one in use.
LD_DEBUG=libs "$LOADER" --library-path "$APPDIR/lib" "$TARGET" --version \
	>/dev/null 2>/tmp/lddbg.txt || true
initpath=$(grep -oE "calling init: [^ ]*libc\.so\.6" /tmp/lddbg.txt | head -1 | sed 's/calling init: //')
echo "LD_DEBUG=libs : libc.so.6 => ${initpath:-<not reported>}"
case "$initpath" in
"$APPDIR"/*) echo "OK: the running process is linked against the bundled glibc" ;;
*)
	echo "FAIL: the running process used a libc outside the AppDir (${initpath:-<not reported>})" >&2
	exit 1
	;;
esac
cd /tmp

# 4. record -> replay a tiny Noir package (INFORMATIONAL, non-fatal).
#    Unlike Python/Ruby, whose recorders are an explicit out-of-AppImage
#    install, Noir's whole toolchain (nargo + codetracer-wasm-recorder + db-backend-record) is
#    bundled inside the AppImage, so this is the record->replay we can run in a
#    bare container. It catches a bundled recorder that was left out or
#    mis-linked -- exactly the packaging regression --version cannot see. It is
#    deliberately NOT allowed to fail the distro: a known recorder bug may ship
#    in an internal release and be fixed by a follow-up.
if record_replay_smoke; then
	echo "record->replay smoke: OK"
else
	echo "record->replay smoke: FAILED (informational, not failing this distro)" >&2
fi

echo "OK"
EOF
}

# Emitted into the container ahead of smoke_commands(): defines the
# record->replay helper so the escalation block above stays readable. Returns
# non-zero on failure; the caller decides it is non-fatal.
record_replay_helper() {
	cat <<'EOF'
record_replay_smoke() {
	local proj trace
	proj="$(mktemp -d)"
	trace="$(mktemp -d)"
	mkdir -p "$proj/src"
	cat >"$proj/Nargo.toml" <<'NARGO'
[package]
name = "ct_smoke"
type = "bin"
authors = [""]

[dependencies]
NARGO
	cat >"$proj/Prover.toml" <<'PROVER'
x = "0"
y = "1"
PROVER
	cat >"$proj/src/main.nr" <<'NR'
fn main(x: Field, y: pub Field) {
    let mut acc = x;
    for _ in 0..3 {
        acc = acc + y;
    }
    assert(acc != x);
}
NR
	echo "--- recording a Noir package with the packaged AppImage ---"
	$APPIMAGE --appimage-extract-and-run record --output-folder "$trace" "$proj/src/main.nr" || return 1
	if [ -z "$(ls -A "$trace" 2>/dev/null)" ]; then
		echo "no trace written to $trace" >&2
		return 1
	fi
	echo "--- reading the recording back (ct print) ---"
	$APPIMAGE --appimage-extract-and-run print "$trace" || return 1
	return 0
}
EOF
}

declare -i PASS=0 FAIL=0
declare -A RESULT_DETAIL
for distro in "${REQUESTED_DISTROS[@]}"; do
	echo "[appimage-cross-distro] $distro"
	log="$(mktemp)"
	script="$(deps_for "$distro")
$(record_replay_helper)
$(smoke_commands)"
	if "$CONTAINER_RUNTIME" run --rm \
		-v "$APPIMAGE_PATH:/work/AppImage:ro" \
		"$distro" \
		bash -c "$script" >"$log" 2>&1; then
		RESULT_DETAIL[$distro]="PASS"
		PASS=$((PASS + 1))
	else
		rc=$?
		RESULT_DETAIL[$distro]="FAIL (exit $rc) — see $log"
		FAIL=$((FAIL + 1))
		echo "  ---- last 30 lines of container output ----" >&2
		tail -30 "$log" >&2
		echo "  -------------------------------------------" >&2
	fi
done

echo
echo "==== AppImage cross-distro smoke summary ===="
for distro in "${REQUESTED_DISTROS[@]}"; do
	printf "  %-22s %s\n" "$distro" "${RESULT_DETAIL[$distro]}"
done
echo "  ---"
printf "  %d passed, %d failed\n" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
