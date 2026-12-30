#!/usr/bin/env bash
# The desktop's page rules in real Electron windows (page-policy-window/main.cjs).
# Needs `nim` and `electron`, and on Linux `Xvfb`: its windows never appear on
# a display somebody uses. Takes half a minute.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/own-xvfb.sh
source "$here/../../scripts/lib/own-xvfb.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/codetracer-page-policy-window.XXXXXX")"
trap 'own_xvfb_stop; rm -rf "$work"' EXIT
nim js -d:nodejs --hints:off --warnings:off --nimcache:"$work/nimcache" \
	--out:"$work/policy.js" "$here/page-policy-window/harness.nim"
if [ "$(uname -s)" = Linux ]; then
	unset WAYLAND_DISPLAY XDG_SESSION_TYPE # Electron would follow the login's Wayland session
	own_xvfb_start -screen 0 1280x900x24 -nolisten tcp
fi
CT_PAGE_POLICY_MODULE="$work/policy.js" electron --no-sandbox --disable-gpu \
	--user-data-dir="$work/profile" "$here/page-policy-window/main.cjs"
