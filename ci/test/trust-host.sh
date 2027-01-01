#!/usr/bin/env bash
# Workspace trust under `ct host` (trust-host/main.cjs): the places that start
# a project's program refuse, without asking, in a folder no decision covers.
# Needs `nim` and `node`. Takes a few seconds.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/codetracer-trust-host.XXXXXX")"
trap 'rm -rf "$work"' EXIT
nim js -d:nodejs -d:ctIndex -d:server -d:ctWorkspaceTrust --hints:off --warnings:off \
	--nimcache:"$work/nimcache" --out:"$work/host.js" "$here/trust-host/harness.nim"
CT_TRUST_HOST_MODULE="$work/host.js" node "$here/trust-host/main.cjs"
