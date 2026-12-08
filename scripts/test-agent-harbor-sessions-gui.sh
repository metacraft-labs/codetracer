#!/usr/bin/env bash
# Runs the desktop app's Agent Harbor sessions suite
# (src/tests/gui/tests/session-chrome/agent-harbor-sessions.spec.ts): builds
# nim-agent-harbor's real-server launcher from the sibling checkout, builds
# the app, and runs the spec with the launcher named in
# AGENT_HARBOR_REAL_SERVER_CLI. The spec starts its own private `ah server`
# through the launcher; AH_SERVER_BIN names the `ah` it starts.
# Run inside the dev shell: `repro exec . -- bash scripts/test-agent-harbor-sessions-gui.sh`.
# An argument names another spec that uses the launcher, such as
# tests/session-chrome/session-tab-rows.spec.ts (the caption strip's rows).
set -euo pipefail
repo_root="$(git rev-parse --show-toplevel)"
harbor_root="${NIM_AGENT_HARBOR_REPO:-$repo_root/../nim-agent-harbor}"
everywhere_root="${NIM_EVERYWHERE_REPO:-$repo_root/../nim-everywhere}"
launcher_src="$harbor_root/src/nim_agent_harbor/testing/real_server_cli.nim"
if [ ! -f "$launcher_src" ]; then
	echo "Error: nim-agent-harbor's real-server launcher not found at $launcher_src" >&2
	echo "Set NIM_AGENT_HARBOR_REPO to a nim-agent-harbor checkout at or after fd15e8c." >&2
	exit 2
fi
if [ -z "${AH_SERVER_BIN:-}" ]; then
	echo "Error: no Agent Harbor server: AH_SERVER_BIN must name the one to start." >&2
	exit 2
fi
out_dir="$repo_root/test-results/agent-harbor-sessions"
mkdir -p "$out_dir"
nim c --hints:off --warnings:off \
	--path:"$harbor_root/src" --path:"$everywhere_root/src" \
	--nimcache:"$out_dir/launcher-nimcache" -o:"$out_dir/real_server_cli" \
	"$launcher_src"
just build-once
export AGENT_HARBOR_REAL_SERVER_CLI="$out_dir/real_server_cli"
# `test-gui-prebuilt` runs the spec against the build above, under Xvfb on
# Linux (with the Electron flags CI uses); `test-e2e` alone needs a display.
just test-gui-prebuilt "${1:-tests/session-chrome/agent-harbor-sessions.spec.ts}"
