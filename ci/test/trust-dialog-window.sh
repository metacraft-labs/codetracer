#!/usr/bin/env bash
# The workspace trust dialog in real Electron windows (trust-dialog-window/main.cjs).
# Needs `nim` and `electron`, and on Linux `Xvfb`: its windows never appear on
# a display somebody uses. Takes about half a minute.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/own-xvfb.sh
source "$here/../../scripts/lib/own-xvfb.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/codetracer-trust-dialog-window.XXXXXX")"
trap 'own_xvfb_stop; rm -rf "$work"' EXIT
nim js -d:nodejs -d:ctIndex -d:ctWorkspaceTrust --hints:off --warnings:off \
	--nimcache:"$work/nimcache" --out:"$work/trust.js" "$here/trust-dialog-window/harness.nim"
if [ "$(uname -s)" = Linux ]; then
	unset WAYLAND_DISPLAY XDG_SESSION_TYPE # Electron would follow the login's Wayland session
	own_xvfb_start -screen 0 1280x900x24 -nolisten tcp
fi
CT_TRUST_DIALOG_MODULE="$work/trust.js" electron --no-sandbox --disable-gpu \
	--user-data-dir="$work/profile" "$here/trust-dialog-window/main.cjs"
