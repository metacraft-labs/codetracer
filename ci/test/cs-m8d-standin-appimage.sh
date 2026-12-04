#!/usr/bin/env bash
# =============================================================================
# Builds the stand-in CodeTracer AppImage the completion tests package and
# install when no release AppImage is given:
#
#   ci/test/cs-m8d-standin-appimage.sh <ct> <work-dir> <out.AppImage>
#
# appimage-scripts/build_appimage.sh builds the whole product and is the
# release workflow's job. The stand-in is an AppImage whose AppDir holds
# AppRun and bin/ct exactly as build_appimage.sh writes them (read out of the
# script), a bin/ct_unwrapped that execs <ct> (a real, built `ct`), the
# desktop entry and icon, and whatever build_appimage.sh's own completion
# step stages: the one line that calls scripts/release/ct-stage-completion.sh,
# read out of the script and run with its APP_DIR and ROOT_PATH. So a build
# script that stops staging the completion files makes an image without
# them. appimagetool packs it, as in build_appimage.sh. Only the compiled
# program behind bin/ct_unwrapped differs from a release AppImage, and the
# completion scripts come from that program either way.
#
# Used by ci/test/cs-m8d-packages-carry-completion-files.sh (the .deb and
# .rpm are built from it) and ci/test/e2e-cs-m8d-nix-installed-tool-completes.sh
# (the AppImage's Nix package wraps it).
#
# appimagetool is the one on PATH, or else the upstream 1.9.1 release and
# type-2 runtime 20251108 pinned by ci/test/appimagetool.nix (built with
# the flake's nixpkgs; run with --appimage-extract-and-run, so no FUSE).
#
# Exit status: 0 built; 3 built, but build_appimage.sh's completion step is
# missing, ambiguous or failed (the image then lacks the files, and a FAIL
# line says why); 1 anything else (nothing to check).
# =============================================================================
# The heredoc and staging-line matches below are build_appimage.sh's text,
# `$VAR`s and all, so their patterns are single-quoted on purpose.
# shellcheck disable=SC2016
set -euo pipefail

[ $# -eq 3 ] || {
	echo "usage: $0 <ct> <work-dir> <out.AppImage>" >&2
	exit 1
}
ct_bin="$1"
work="$2"
out="$3"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

[ -x "$ct_bin" ] || {
	echo "cs-m8d-standin-appimage: no executable ct at $ct_bin" >&2
	exit 1
}
mkdir -p "$work"

if command -v appimagetool >/dev/null; then
	appimagetool=appimagetool
else
	echo "appimagetool is not on PATH; building the pinned one (ci/test/appimagetool.nix) ..."
	nix build --impure \
		--expr "import $REPO_ROOT/ci/test/appimagetool.nix { repo = \"$REPO_ROOT\"; }" \
		--out-link "$work/appimagetool"
	appimagetool="$work/appimagetool/bin/appimagetool"
fi

APP_DIR="$work/AppDir"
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
staged=0
stage_lines="$(grep -E '^[^#]*ct-stage-completion\.sh' "$REPO_ROOT/appimage-scripts/build_appimage.sh" || true)"
if [ "$(printf '%s' "$stage_lines" | grep -c .)" != 1 ]; then
	echo "FAIL appimage-scripts/build_appimage.sh: one line runs scripts/release/ct-stage-completion.sh (found: ${stage_lines:-none})"
	staged=3
else
	echo "running build_appimage.sh's step: $stage_lines"
	if ! (export APP_DIR ROOT_PATH && eval "$stage_lines"); then
		echo 'FAIL build_appimage.sh: its completion step failed'
		staged=3
	fi
fi

# --no-appstream: the AppDir has no metainfo, as build_appimage.sh's has
# none; appimagetool then only warns.
ARCH=x86_64 "$appimagetool" --no-appstream "$APP_DIR" "$out" >"$work/appimagetool.log" 2>&1 || {
	tail -20 "$work/appimagetool.log" >&2
	echo "appimagetool failed" >&2
	exit 1
}
exit "$staged"
