#!/usr/bin/env bash
# =============================================================================
# Each CodeTracer package carries ct's shell completion at the platform's
# location, and the files are what the packaged `ct completion <shell>`
# prints.
#
#   ci/test/cs-m8d-packages-carry-completion-files.sh
#       builds a stand-in AppImage (below), then the .deb and .rpm from it
#       with scripts/release/ct-build-packages.sh, and checks all three
#   ci/test/cs-m8d-packages-carry-completion-files.sh \
#       --appimage CodeTracer.AppImage --deb <.deb> --rpm <.rpm>
#       checks built release packages instead (the release workflow does,
#       on the AppImage build_appimage.sh made)
#
# What is checked, per package:
#
#   AppImage  usr/share/bash-completion/completions/ct
#             usr/share/zsh/site-functions/_ct
#             usr/share/fish/vendor_completions.d/ct.fish   (inside the image)
#   .deb      /usr/share/bash-completion/completions/ct
#             /usr/share/zsh/vendor-completions/_ct
#             /usr/share/fish/vendor_completions.d/ct.fish
#   .rpm      /usr/share/bash-completion/completions/ct
#             /usr/share/zsh/site-functions/_ct
#             /usr/share/fish/vendor_completions.d/ct.fish
#
# Each file must be listed in the package's payload (`dpkg-deb -c`,
# `rpm -qlp`; the AppImage's squashfs, unpacked by
# scripts/release/appimage-extract.sh), be a regular 0644 file, and equal,
# byte for byte, what `ct completion <shell>` prints, where `ct` is the
# package's own (the unpacked AppImage's AppRun). Then the .deb and the .rpm
# are unpacked into scratch roots and real bash (with bash-completion), zsh
# and fish, reading only those roots' usr/share, complete `ct rec<Tab>` and
# `ct compl<Tab>` (src/tests/cli/e2e_cs_m8d_package_root_completes.nim).
#
# The macOS .app and the Windows installer cannot be built on Linux, so for
# them this checks the build steps instead (static): that
# non-nix-build/build_mac_app.sh and repro.nim's `macos-app` action run
# scripts/release/ct-stage-completion.sh into the bundle's share/ with the
# bundle's own ct, and that repro.nim's `windows-app` action writes
# `ct completion powershell` to share/ct/completions/ct.ps1 in the tree
# resources/CodeTracer.nsi installs whole. Those outputs themselves are not
# built or read here.
#
# The stand-in AppImage. build_appimage.sh builds the whole product and is
# the release workflow's job, so locally this builds an AppImage whose AppDir
# holds AppRun and bin/ct exactly as build_appimage.sh writes them (read out
# of the script), a bin/ct_unwrapped that execs a real `ct` (CT_BIN, or the
# Nix package's bin/ct built from ci/test/nix-package-bin-slice.nix), the
# desktop entry and icon, and then runs build_appimage.sh's own completion
# step: the line that calls ct-stage-completion.sh, read out of the script
# and run with its APP_DIR and ROOT_PATH. So a build script that stops
# staging the files, or a packager that stops installing one, fails here.
# appimagetool packs it, as in build_appimage.sh. Only the compiled program
# behind bin/ct_unwrapped differs from a release AppImage, and the completion
# scripts come from that program either way.
#
# Needs: bash, od, unsquashfs (squashfs-tools), dpkg-deb, rpm, rpmbuild,
# rpm2cpio, cpio, appimagetool (stand-in mode), nix (stand-in mode without
# CT_BIN), nim, zsh, fish and bash-completion. The dev shell has all but
# rpm and squashfs-tools:
#
#   nix shell nixpkgs#rpm nixpkgs#squashfsTools -c \
#       bash ci/test/cs-m8d-packages-carry-completion-files.sh
#
# Touches no real state: everything is under a scratch directory.
# =============================================================================
# The checks below match the build scripts' text, `$VAR`s and all, so their
# patterns are single-quoted on purpose.
# shellcheck disable=SC2016
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
appimage=''
deb=''
rpm=''
while [ $# -gt 0 ]; do
	case "$1" in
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
	*)
		echo "usage: $0 [--appimage <AppImage> --deb <deb> --rpm <rpm>]" >&2
		exit 2
		;;
	esac
done

# The checks below change directory, so a package named relative to the caller's
# directory, as release.yml does, is made absolute first.
for package in appimage deb rpm; do
	case "${!package}" in
	'' | /*) ;;
	*) printf -v "$package" '%s/%s' "$PWD" "${!package}" ;;
	esac
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ct-packages-completion.XXXXXX")"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

failures=0
ok() { echo "ok   $*"; }
bad() {
	echo "FAIL $*"
	failures=$((failures + 1))
}

for tool in od unsquashfs dpkg-deb rpm rpm2cpio cpio nim; do
	command -v "$tool" >/dev/null || {
		echo "cs-m8d-packages-carry-completion-files: '$tool' is not on PATH" >&2
		exit 1
	}
done

# ── the macOS and Windows build steps (static) ──────────────────────────────
static_has() { # static_has <file> <fixed string> <what>
	if grep -qF -- "$2" "$REPO_ROOT/$1"; then ok "$1: $3"; else bad "$1: $3 (no line with: $2)"; fi
}
static_has non-nix-build/build_mac_app.sh \
	'scripts/release/ct-stage-completion.sh "$DIST_DIR/share" "$DIST_DIR/bin/ct"' \
	'stages bash/zsh/fish completion under CodeTracer.app/Contents/MacOS/share from the bundle'"'"'s ct'
static_has repro.nim \
	'"sh scripts/release/ct-stage-completion.sh \"$MACOS/share\" \"$MACOS/bin/ct\"\n"' \
	'macos-app stages bash/zsh/fish completion under Contents/MacOS/share from the bundle'"'"'s ct'
static_has repro.nim '"scripts/release/ct-stage-completion.sh",' \
	'macos-app declares the staging script as an input'
# After the re-signing loop: an arm64 binary edited after it is killed.
if awk '/codesign -s - --force \\"\$binary\\"/ {signed=NR} /ct-stage-completion.sh \\"\$MACOS/ {staged=NR} END {exit !(signed && staged > signed)}' "$REPO_ROOT/repro.nim"; then
	ok 'repro.nim: macos-app stages completion after re-signing the binaries'
else
	bad 'repro.nim: macos-app stages completion after re-signing the binaries'
fi
static_has repro.nim "\"const ctPs1=require('node:child_process').execFileSync(ctExe,\" &" \
	'windows-app runs the staged ct.exe'
static_has repro.nim "\"['completion','powershell'],{env:ctEnv,encoding:'utf8'});\" &" \
	'windows-app asks it for `completion powershell`'
static_has repro.nim "\"fs.writeFileSync(path.join(APP_ROOT,'share','ct','completions','ct.ps1'),ctPs1);\" &" \
	'windows-app writes share/ct/completions/ct.ps1 into the staged tree'
static_has resources/CodeTracer.nsi 'File /r "${STAGING_DIR}\*.*"' \
	'the installer installs the whole staged tree (so $INSTDIR\share\ct\completions\ct.ps1)'

# ── the packages ─────────────────────────────────────────────────────────────
version='26.11.1'
if [ -z "$appimage$deb$rpm" ]; then
	command -v appimagetool >/dev/null || {
		echo "cs-m8d-packages-carry-completion-files: 'appimagetool' is not on PATH" >&2
		exit 1
	}
	if [ -n "${CT_BIN:-}" ]; then
		ct_bin="$CT_BIN"
	else
		echo "building the codetracer package's bin/ (ct) ..."
		nix build --impure -L \
			--expr "import $REPO_ROOT/ci/test/nix-package-bin-slice.nix { repo = \"$REPO_ROOT\"; }" \
			--out-link "$WORK/package"
		ct_bin="$(readlink -f "$WORK/package")/bin/ct"
	fi
	[ -x "$ct_bin" ] || {
		echo "cs-m8d-packages-carry-completion-files: no executable ct at $ct_bin" >&2
		exit 1
	}
	echo "ct behind the stand-in AppImage: $ct_bin"

	APP_DIR="$WORK/AppDir"
	ROOT_PATH="$REPO_ROOT"
	mkdir -p "$APP_DIR/bin"
	# heredoc <file under APP_DIR>: the text build_appimage.sh writes there.
	heredoc() {
		awk -v target="$1" '
			$0 == "cat <<'"'"'EOF'"'"' >\"${APP_DIR}/" target "\"" {on=1; next}
			on && /^EOF$/ {exit}
			on' "$REPO_ROOT/appimage-scripts/build_appimage.sh"
	}
	heredoc AppRun >"$APP_DIR/AppRun"
	heredoc bin/ct >"$APP_DIR/bin/ct"
	grep -q 'exec ${HERE}/bin/ct "$@"' "$APP_DIR/AppRun" ||
		{
			echo "could not read AppRun out of build_appimage.sh" >&2
			exit 1
		}
	grep -q 'bin/ct_unwrapped' "$APP_DIR/bin/ct" ||
		{
			echo "could not read bin/ct out of build_appimage.sh" >&2
			exit 1
		}
	printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$ct_bin" >"$APP_DIR/bin/ct_unwrapped"
	chmod +x "$APP_DIR/AppRun" "$APP_DIR/bin/ct" "$APP_DIR/bin/ct_unwrapped"
	cp "$REPO_ROOT/resources/codetracer.desktop" "$APP_DIR/"
	cp "$REPO_ROOT/resources/Icon.iconset/icon_256x256.png" "$APP_DIR/codetracer.png"
	# One hicolor icon: the rpm's %files names them by glob.
	mkdir -p "$APP_DIR/usr/share/icons/hicolor/256x256/apps"
	cp "$REPO_ROOT/resources/Icon.iconset/icon_256x256.png" "$APP_DIR/usr/share/icons/hicolor/256x256/apps/codetracer.png"

	# build_appimage.sh's completion step, exactly as it is written there.
	stage_lines="$(grep -E '^[^#]*ct-stage-completion\.sh' "$REPO_ROOT/appimage-scripts/build_appimage.sh" || true)"
	if [ "$(printf '%s' "$stage_lines" | grep -c .)" != 1 ]; then
		bad "appimage-scripts/build_appimage.sh: one line runs scripts/release/ct-stage-completion.sh (found: ${stage_lines:-none})"
	else
		echo "running build_appimage.sh's step: $stage_lines"
		(export APP_DIR ROOT_PATH && eval "$stage_lines") ||
			bad 'build_appimage.sh: its completion step failed'
	fi
	appimage="$WORK/CodeTracer.AppImage"
	# --no-appstream: the AppDir has no metainfo, as build_appimage.sh's has
	# none; appimagetool then only warns.
	ARCH=x86_64 appimagetool --no-appstream "$APP_DIR" "$appimage" >"$WORK/appimagetool.log" 2>&1 || {
		tail -20 "$WORK/appimagetool.log" >&2
		echo "appimagetool failed" >&2
		exit 1
	}
	ok "built the stand-in AppImage"

	# One ecosystem at a time, so a failure of one leaves the other checked.
	mkdir -p "$WORK/out"
	for eco in deb rpm; do
		if sh "$REPO_ROOT/scripts/release/ct-build-packages.sh" --version "$version" \
			--appimage "$appimage" --out "$WORK/out" --ecosystem "$eco" </dev/null >"$WORK/build-$eco.log" 2>&1; then
			ok "ct-build-packages.sh built the .$eco"
		else
			tail -5 "$WORK/build-$eco.log"
			bad "ct-build-packages.sh failed to build the .$eco"
		fi
	done
	deb="$WORK/out/codetracer_${version}-1_amd64.deb"
	rpm="$WORK/out/codetracer-${version}-1.x86_64.rpm"
fi

# The reference: what the package's own ct prints.
img_tree="$WORK/appimage-tree"
sh "$REPO_ROOT/scripts/release/appimage-extract.sh" "$appimage" "$img_tree"
for shell in bash zsh fish; do
	"$img_tree/AppRun" completion "$shell" >"$WORK/expected.$shell" ||
		{
			echo "the AppImage's ct completion $shell failed" >&2
			exit 1
		}
	grep -q __complete "$WORK/expected.$shell" ||
		{
			echo "the AppImage's ct completion $shell printed no script" >&2
			exit 1
		}
done

# AppImage: inside the image, under the AppDir's usr/share. Their mode is
# not checked there: build_appimage.sh leaves the AppDir 0777, and the
# packages normalise it.
for pair in bash:usr/share/bash-completion/completions/ct zsh:usr/share/zsh/site-functions/_ct \
	fish:usr/share/fish/vendor_completions.d/ct.fish; do
	shell="${pair%%:*}" rel="${pair#*:}"
	if [ ! -f "$img_tree/$rel" ]; then
		bad "AppImage: $rel is not in the image"
	elif cmp -s "$img_tree/$rel" "$WORK/expected.$shell"; then
		ok "AppImage: $rel is what \`ct completion $shell\` prints"
	else
		bad "AppImage: $rel differs from \`ct completion $shell\`"
	fi
done

# .deb and .rpm: listed in the payload, 0644, and the same bytes.
check_package() { # check_package <deb|rpm> <package file> <zsh dir>
	local eco="$1" pkg="$2" zdir="$3" listing root rel shell mode
	if [ ! -f "$pkg" ]; then
		bad ".$eco: no package to check (${pkg##*/})"
		return
	fi
	root="$WORK/$eco-root"
	mkdir -p "$root"
	if [ "$eco" = deb ]; then
		dpkg-deb -c "$pkg" | awk '{print $1, $NF}' | sed 's| \./| /|' >"$WORK/$eco.list"
		dpkg-deb -x "$pkg" "$root"
	else
		mkdir -p "$WORK/rpmdb"
		rpm --dbpath "$WORK/rpmdb" -qlpv "$pkg" | awk '{print $1, $NF}' >"$WORK/$eco.list"
		(cd "$root" && rpm2cpio "$pkg" | cpio -idm --quiet)
	fi
	for pair in bash:/usr/share/bash-completion/completions/ct "zsh:/usr/share/zsh/$zdir/_ct" \
		fish:/usr/share/fish/vendor_completions.d/ct.fish; do
		shell="${pair%%:*}" rel="${pair#*:}"
		listing="$(awk -v p="$rel" '$2 == p {print $1}' "$WORK/$eco.list")"
		if [ -z "$listing" ]; then
			bad ".$eco: $rel is not in the payload"
			continue
		fi
		case "$listing" in
		-rw-r--r--) mode=644 ;;
		*) mode="$listing" ;;
		esac
		if [ "$mode" != 644 ]; then
			bad ".$eco: $rel is $listing in the payload, not -rw-r--r--"
		elif cmp -s "$root$rel" "$WORK/expected.$shell"; then
			ok ".$eco: $rel is in the payload, 0644, and is what \`ct completion $shell\` prints"
		else
			bad ".$eco: $rel differs from \`ct completion $shell\`"
		fi
	done
}
check_package deb "$deb" vendor-completions
check_package rpm "$rpm" site-functions

# ── e2e: real shells complete ct from the unpacked packages ─────────────────
driver="$WORK/e2e_cs_m8d_package_root_completes"
nim c --hints:off --warnings:off --mm:orc --nimcache:"$WORK/nimcache" \
	-o:"$driver" "$REPO_ROOT/src/tests/cli/e2e_cs_m8d_package_root_completes.nim" >/dev/null
mkdir -p "$WORK/tmp"
for eco in deb rpm; do
	root="$WORK/$eco-root"
	[ -x "$root/usr/bin/ct" ] || {
		bad ".$eco: the unpacked package has no usr/bin/ct; its shells were not run"
		continue
	}
	# The package's /usr/bin/ct, pointed at the scratch root.
	mkdir -p "$WORK/$eco-bin"
	sed "s|/usr/lib/codetracer/|$root/usr/lib/codetracer/|g" "$root/usr/bin/ct" >"$WORK/$eco-bin/ct"
	chmod +x "$WORK/$eco-bin/ct"
	# The shells' PATH is this directory and the shells: AppRun and the bin/
	# wrappers also need the coreutils any host has.
	for tool in readlink dirname; do
		ln -sf "$(command -v "$tool")" "$WORK/$eco-bin/$tool"
	done
	zdir=vendor-completions
	[ "$eco" = deb ] || zdir=site-functions
	if TMPDIR="$WORK/tmp" CT_PACKAGE_ROOT="$root" CT_PACKAGE_ZSH_DIR="$zdir" \
		CT_PACKAGE_BIN="$WORK/$eco-bin" CT_PACKAGE_LABEL=".$eco" "$driver"; then
		ok ".$eco: bash, zsh and fish complete ct from the unpacked package"
	else
		bad ".$eco: the shells did not complete ct from the unpacked package"
	fi
done

if [ "$failures" -gt 0 ]; then
	echo "RESULT: FAILED ($failures check(s))"
	exit 1
fi
echo "RESULT: OK"
