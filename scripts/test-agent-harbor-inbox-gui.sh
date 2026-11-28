#!/usr/bin/env bash
# Runs the desktop app's inbox suite
# (src/tests/gui/tests/session-chrome/agent-harbor-inbox.spec.ts): builds the
# fake inbox server (src/frontend/test_support/fake_inbox_harbor_cli.nim),
# builds the app, and runs the spec with the fake named in
# FAKE_INBOX_HARBOR_CLI. No Agent Harbor build serves the inbox's cursor
# routes yet, so the suite runs against the fake; see the spec's header.
# Run inside the dev shell: `repro exec . -- bash scripts/test-agent-harbor-inbox-gui.sh`.
set -euo pipefail
repo_root="$(git rev-parse --show-toplevel)"
out_dir="$repo_root/test-results/agent-harbor-inbox"
mkdir -p "$out_dir"
nim c --hints:off --warnings:off --threads:on \
	--nimcache:"$out_dir/fake-nimcache" -o:"$out_dir/fake_inbox_harbor_cli" \
	"$repo_root/src/frontend/test_support/fake_inbox_harbor_cli.nim"
just build-once
export FAKE_INBOX_HARBOR_CLI="$out_dir/fake_inbox_harbor_cli"
just test-e2e tests/session-chrome/agent-harbor-inbox.spec.ts
