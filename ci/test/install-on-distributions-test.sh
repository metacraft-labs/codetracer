#!/usr/bin/env bash
# ci/test/install-on-distributions-test.sh -- run the public installer,
# install-on-distributions.sh, against a local folder of release files.
#
# The installer is what `curl -fsSL https://get.codetracer.com/sh | sh` runs,
# and push-install-script publishes it on every push to dev, stable and main.
# This runs it for real, with --dry-run, and with a stub `curl` first on PATH
# that answers each https URL from a folder built here: nothing is downloaded
# and nothing on the host is installed or changed. `gpg` is kept off PATH.
#
# What it checks:
#   1. --method appimage: the newest version is read from the releases API,
#      the AppImage is checked against SHA256SUMS, and with no gpg it goes on
#      only because CODETRACER_INSTALL_ALLOW_UNVERIFIED=1 says so; it ends at
#      its dry-run install line and writes nothing into HOME.
#   2. The same with the AppImage's bytes changed: refused, as not matching
#      SHA256SUMS.
#   3. The same with no gpg and no opt-in: refused, because the signature
#      cannot be checked.
#   4. --method apt: a repository key that is not the one the installer pins
#      is refused before anything is written.
#   5. --method nix: nothing is installed; the flake to use is printed.
#   6. Every request went to https, and the stub served every one it was
#      asked for in case 1 (so case 1 really reached the download steps).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
INSTALLER="$PWD/install-on-distributions.sh"

checks=0 failures=0
ok() {
	checks=$((checks + 1))
	echo "  ok   $1"
}
fail() {
	checks=$((checks + 1)) failures=$((failures + 1))
	echo "  FAIL $1"
	shift
	for l in "$@"; do echo "       $l"; done
}

work="$(mktemp -d "${TMPDIR:-/tmp}/install-on-distributions-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# --- the tools the installer may use, without gpg, and the stub curl --------
mkdir -p "$work/bin"
# The coreutils come from the directory `cat` really lives in, not from the
# first match on PATH, which a host may have wrapped.
coreutils="$(dirname "$(readlink -f "$(command -v cat)")")"
for tool in uname id mktemp rm cp mkdir cat head cut tr sha256sum dirname \
	basename ls install env sort; do
	[ -x "$coreutils/$tool" ] || {
		echo "install-on-distributions-test: no '$tool' beside cat ($coreutils)" >&2
		exit 2
	}
	ln -s "$coreutils/$tool" "$work/bin/$tool"
done
for tool in sh bash sed awk grep; do
	path="$(command -v "$tool")" || {
		echo "install-on-distributions-test: '$tool' is not on PATH" >&2
		exit 2
	}
	ln -s "$path" "$work/bin/$tool"
done
# --method apt looks for apt-get before it fetches the key; a dry run never
# runs it, so this one fails the run if it is ever executed.
printf '#!/bin/sh\necho "apt-get was run: $*" >&2\nexit 99\n' >"$work/bin/apt-get"
chmod +x "$work/bin/apt-get"
cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Stub curl: `-o <dest> <url>`; serves https://<host>/<path> from
# $STUB_ROOT/<host>/<path> and logs every URL to $STUB_LOG. A missing file is
# curl -f's exit 22.
set -euo pipefail
dest="" url=""
while [ $# -gt 0 ]; do
	case "$1" in
	-o)
		dest="$2"
		shift 2
		;;
	--proto | --retry) shift 2 ;;
	-*) shift ;;
	*)
		url="$1"
		shift
		;;
	esac
done
printf '%s\n' "$url" >>"$STUB_LOG"
case "$url" in
https://*) ;;
*) exit 1 ;;
esac
file="$STUB_ROOT/${url#https://}"
[ -f "$file" ] || exit 22
cp "$file" "$dest"
STUB
chmod +x "$work/bin/curl"

# --- the release folder -------------------------------------------------------
version="99.1.2"
asset="CodeTracer-$version-amd64.AppImage"
root="$work/served"
rel="$root/github.example/releases/download/$version"
mkdir -p "$rel" "$root/api.example/releases" "$root/deb.example/keys"
printf '{\n  "tag_name": "v%s",\n  "name": "CodeTracer %s"\n}\n' "$version" "$version" \
	>"$root/api.example/releases/latest"
printf 'not really an AppImage\n' >"$rel/$asset"
(cd "$rel" && sha256sum "$asset" >SHA256SUMS)
printf 'not the Metacraft Labs archive key\n' >"$root/deb.example/keys/metacraft-labs-archive-keyring.asc"

# run_installer <label> <installer args...>: sets rc, out; HOME is fresh.
run_installer() {
	local label="$1"
	shift
	home="$work/home-$label"
	mkdir -p "$home"
	: >"$work/log-$label"
	set +e
	out="$(env -i PATH="$work/bin" HOME="$home" TMPDIR="$work" \
		STUB_ROOT="$root" STUB_LOG="$work/log-$label" \
		CODETRACER_RELEASES_URL=https://github.example/releases \
		CODETRACER_RELEASES_API=https://api.example/releases \
		CODETRACER_DEB_URL=https://deb.example \
		CODETRACER_KEYS_URL=https://deb.example/keys \
		CODETRACER_DOWNLOADS_URL=https://downloads.example \
		${ALLOW_UNVERIFIED:+CODETRACER_INSTALL_ALLOW_UNVERIFIED=1} \
		sh "$INSTALLER" --dry-run "$@" 2>&1)"
	rc=$?
	set -e
}

echo "== the installer, run against a local release folder"

# 1. the happy path, as far as a host without gpg goes with the opt-in
ALLOW_UNVERIFIED=1 run_installer appimage --method appimage
if [ "$rc" -eq 0 ] &&
	grep -qF "$asset matches SHA256SUMS" <<<"$out" &&
	grep -qF "DRY-RUN would install $asset as $home/.local/bin/ct" <<<"$out" &&
	[ ! -e "$home/.local" ]; then
	ok "--method appimage resolves $version, checks the AppImage against SHA256SUMS, and stops at its dry-run install"
else
	fail "--method appimage resolves the version, checks SHA256SUMS and stops at its dry-run install" "exit $rc" "$out"
fi
served="$(sort -u "$work/log-appimage" | tr '\n' ' ')"
want="https://api.example/releases/latest https://github.example/releases/download/$version/$asset https://github.example/releases/download/$version/SHA256SUMS "
if [ "$served" = "$want" ]; then
	ok "...and it asked for exactly the releases API, the AppImage and SHA256SUMS, over https"
else
	fail "...and it asked for exactly the releases API, the AppImage and SHA256SUMS" "asked: $served" "want:  $want"
fi

# 2. a changed AppImage is refused
cp "$rel/$asset" "$work/asset.orig"
printf 'tampered\n' >>"$rel/$asset"
ALLOW_UNVERIFIED=1 run_installer tampered --method appimage
cp "$work/asset.orig" "$rel/$asset"
if [ "$rc" -ne 0 ] && grep -qF "$asset does not match SHA256SUMS" <<<"$out" &&
	! grep -qF "DRY-RUN would install" <<<"$out"; then
	ok "an AppImage that does not match SHA256SUMS is refused"
else
	fail "an AppImage that does not match SHA256SUMS is refused" "exit $rc" "$out"
fi

# 3. no gpg and no opt-in: refused
ALLOW_UNVERIFIED='' run_installer nogpg --method appimage
if [ "$rc" -ne 0 ] && grep -qF "gpg is not installed, so the signature on SHA256SUMS cannot be checked" <<<"$out" &&
	! grep -qF "DRY-RUN would install" <<<"$out"; then
	ok "without gpg, and without CODETRACER_INSTALL_ALLOW_UNVERIFIED=1, it refuses"
else
	fail "without gpg, and without the opt-in, it refuses" "exit $rc" "$out"
fi

# 4. a repository key that is not the pinned one is refused before any write
ALLOW_UNVERIFIED='' run_installer apt --method apt
if [ "$rc" -ne 0 ] && grep -qF "the repository key does not match the one this installer pins" <<<"$out" &&
	! grep -qF "DRY-RUN would" <<<"$out"; then
	ok "--method apt refuses a repository key that is not the pinned one, before writing anything"
else
	fail "--method apt refuses a repository key that is not the pinned one" "exit $rc" "$out"
fi

# 5. NixOS: nothing installed, the flake printed
ALLOW_UNVERIFIED='' run_installer nix --method nix
if [ "$rc" -eq 0 ] && grep -qF "nix profile install github:metacraft-labs/codetracer" <<<"$out" &&
	[ ! -s "$work/log-nix" ]; then
	ok "--method nix downloads nothing and prints the flake to use"
else
	fail "--method nix downloads nothing and prints the flake to use" "exit $rc" "$out"
fi

echo
if [ "$failures" -eq 0 ]; then
	echo "install-on-distributions-test: all $checks checks passed"
else
	echo "install-on-distributions-test: $failures of $checks checks failed"
	exit 1
fi
