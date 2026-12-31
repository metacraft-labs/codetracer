#!/usr/bin/env bash
# The installation dialog in real Electron windows (install-dialog-window/main.cjs):
# the main process's `index/install.nim` and `index/window_routing.nim`, and the
# dialog's own page. Nothing is installed: nobody listens to the Install button.
# It runs twice: at the usual size of the text, and with everything twice as
# large, when the display has less room than the dialog's window asks for.
# Needs `nim` and `electron`, and on Linux `Xvfb`: its windows never appear on
# a display somebody uses. Takes about two minutes.
#   CT_INSTALL_DIALOG_PICTURES=<folder>  also saves pictures of the dialog there,
#                                        in the folders scale-1 and scale-2
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
# shellcheck source=scripts/lib/own-xvfb.sh
source "$repo/scripts/lib/own-xvfb.sh"
for tool in nim electron; do
	command -v "$tool" >/dev/null || {
		echo "install-dialog-window.sh: needs $tool" >&2
		exit 2
	}
done
work="$(mktemp -d "${TMPDIR:-/tmp}/codetracer-install-dialog-window.XXXXXX")"
trap 'own_xvfb_stop; rm -rf "$work"' EXIT
# The compiled modules lie outside the repository: this is where Node finds the packages.
ln -s "$repo/node_modules" "$work/node_modules"
app="$work/app"
mkdir -p "$app/bin" "$app/share" "$app/frontend/styles" "$work/home/.config/codetracer"
: >"$app/share/monitor.bpf.o" # on Linux the dialog then has all its boxes
nim js -d:nodejs -d:ctIndex --hints:off --warnings:off --nimcache:"$work/nimcache" \
	--out:"$work/install.js" "$here/install-dialog-window/harness.nim"
nim js -d:chronicles_enabled=off -d:ctRenderer --hints:off --warnings:off \
	--nimcache:"$work/nimcache-page" --out:"$app/subwindow.js" "$repo/src/frontend/subwindow.nim"
cp "$repo/src/frontend/subwindow.html" "$app/"
ln -s "$repo/src/public" "$app/public"
echo '<!doctype html><title>main</title><p>main</p>' >"$app/main.html"
node "$repo/node_modules/.bin/stylus" -o "$app/frontend/styles/" "$repo/src/frontend/styles/subwindow.styl"
if [ "$(uname -s)" = Linux ]; then
	unset WAYLAND_DISPLAY XDG_SESSION_TYPE # Electron would follow the login's Wayland session
	own_xvfb_start -screen 0 1280x900x24 -nolisten tcp
fi
unset CODETRACER_HOME XDG_CONFIG_HOME XDG_DATA_HOME APPIMAGE CODETRACER_DEV_TOOLS
result=0
for scale in 1 2; do
	echo "Display scale $scale"
	pictures="${CT_INSTALL_DIALOG_PICTURES:+$CT_INSTALL_DIALOG_PICTURES/scale-$scale}"
	if [ -n "$pictures" ]; then mkdir -p "$pictures"; fi
	HOME="$work/home" CODETRACER_PREFIX="$app" CT_INSTALL_MODULE="$work/install.js" \
		CT_INSTALL_DIALOG_PICTURES="$pictures" \
		electron --no-sandbox --disable-gpu --user-data-dir="$work/profile-$scale" \
		--force-device-scale-factor="$scale" \
		"$here/install-dialog-window/main.cjs" || result=$?
done
exit "$result"
