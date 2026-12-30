#!/usr/bin/env bash
# The desktop's page rules in real Electron windows (page-policy-window/main.cjs).
# Needs `nim` and `electron`, and `Xvfb` where there is no display. Takes seconds.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/codetracer-page-policy-window.XXXXXX")"
display_server=""
cleanup() {
	[ -z "$display_server" ] || kill "$display_server" 2>/dev/null || true
	rm -rf "$work"
}
trap cleanup EXIT
nim js -d:nodejs --hints:off --warnings:off --nimcache:"$work/nimcache" \
	--out:"$work/policy.js" "$here/page-policy-window/harness.nim"
if [ "$(uname -s)" = Linux ] && [ -z "${DISPLAY:-}" ]; then
	number=$((90 + RANDOM % 900))
	Xvfb ":$number" -screen 0 1280x900x24 -nolisten tcp >/dev/null 2>&1 &
	display_server=$!
	export DISPLAY=":$number"
	unset WAYLAND_DISPLAY
	sleep 1
fi
CT_PAGE_POLICY_MODULE="$work/policy.js" electron --no-sandbox --disable-gpu \
	--user-data-dir="$work/profile" "$here/page-policy-window/main.cjs"
