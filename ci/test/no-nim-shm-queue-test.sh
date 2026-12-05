#!/usr/bin/env bash
# =============================================================================
# no-nim-shm-queue-test.sh — nothing CodeTracer compiles needs nim-shm-queue,
# and nothing puts it on a compile path or requires a checkout of it.
#
# nim-shm-queue reached this repository only as a dependency of io-mon's
# capture half. io-mon dropped it (io-mon 34306f1: no io-mon module has
# imported `shm_queue` since its dependency channel moved to nim-shm-gset),
# and the io-mon revision repro.lock pins carries that. No module here
# imports `shm_queue` either. A path entry, an env override or a sibling check
# for it is therefore dead weight: it makes a build reach for a tree nothing
# reads, and a workspace or CI job without the checkout is refused for no
# reason.
#
# What it runs, against the real tools and this checkout:
#
#   1. `nim dump` of the two Nim entry points (`src/ct/codetracer.nim`, which
#      reads the repo-root `config.nims`, and `src/ct_test/ct_test.nim`,
#      which also reads `src/ct_test/nim.cfg`) with SHM_QUEUE_SRC naming an
#      existing directory: no search path is that directory or lies in a
#      nim-shm-queue checkout. `src/ct_test/nim.cfg` is then read alone
#      (`--skipParentCfg`) and held to the same rule.
#   2. scripts/build-io-mon.sh builds the io-mon CLI and its interpose shim
#      in a scratch workspace holding io-mon, nim-stackable-hooks,
#      nim-shm-gset and nim-cli-spec at the revisions repro.lock pins
#      (exported from the sibling checkouts' object stores) and NO
#      nim-shm-queue, with SHM_QUEUE_SRC naming a directory that does not
#      exist.
#
# Mocks: none. Real nim, the real build script, the real io-mon recipe and
# the real pinned sources. The scratch workspace is a copy, not a stand-in:
# the build must run where a missing `../nim-shm-queue` is really missing,
# which the developer's own workspace may not be.
#
# Needs nim, a C compiler, git and python3 (the dev shell has them), and the
# io-mon, nim-stackable-hooks, nim-shm-gset and nim-cli-spec siblings with
# their pinned revisions present (the io-mon lanes provision them).
# Linux and macOS; about a minute, most of it the shim and CLI compiles.
#
# Run: bash ci/test/no-nim-shm-queue-test.sh   (or: just test-no-nim-shm-queue)
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
WORKSPACE_ROOT="$(cd "$REPO_ROOT/.." && pwd -P)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT

failures=0
ok() { echo "  ok   $1"; }
fail() {
	echo "  FAIL $1" >&2
	shift
	for line in "$@"; do echo "         $line" >&2; done
	failures=$((failures + 1))
}

# A directory that exists, so `addPathIfDir` / `--path:` would take it.
DECOY="$SCRATCH/shm-queue-decoy/src"
mkdir -p "$DECOY/shm_queue"
: >"$DECOY/shm_queue.nim"

# The search paths `nim dump` reports for <entry> with [extra nim args], one
# per line, that are the decoy or inside a nim-shm-queue checkout.
shm_queue_paths() { # <entry> [nim args...]
	local entry="$1"
	shift
	(cd "$REPO_ROOT" && SHM_QUEUE_SRC="$DECOY" nim dump --dump.format:json \
		--hints:off "$@" "$entry" 2>/dev/null) |
		python3 -c '
import json, sys
decoy = sys.argv[1]
for p in json.load(sys.stdin)["lib_paths"]:
    if p.rstrip("/") == decoy.rstrip("/") or "nim-shm-queue" in p.split("/"):
        print(p)
' "$DECOY"
}

echo "1. no Nim search path reaches nim-shm-queue"
for entry in src/ct/codetracer.nim src/ct_test/ct_test.nim; do
	if ! found="$(shm_queue_paths "$entry")"; then
		fail "\`nim dump $entry\` ran" "it failed; is nim on PATH?"
	elif [ -n "$found" ]; then
		fail "$entry is compiled with no nim-shm-queue path" "found:" "$found"
	else
		ok "$entry is compiled with no nim-shm-queue path (SHM_QUEUE_SRC set)"
	fi
done
if ! found="$(shm_queue_paths src/ct_test/ct_test.nim --skipParentCfg)"; then
	fail "nim dump --skipParentCfg of src/ct_test/ct_test.nim ran" "it failed"
elif [ -n "$found" ]; then
	fail "src/ct_test/nim.cfg adds no nim-shm-queue path" "found:" "$found"
else
	ok "src/ct_test/nim.cfg adds no nim-shm-queue path"
fi

echo "2. scripts/build-io-mon.sh builds without nim-shm-queue"
# The revision repro.lock pins for <name>.
locked_rev() {
	sed -n "s/^  { name = \"$1\", coord_kind = \"vcs\", url = \"[^\"]*\", revision = \"\([0-9a-f]\{40\}\)\".*/\1/p" \
		"$REPO_ROOT/repro.lock" | head -1
}
ws="$SCRATCH/ws"
mkdir -p "$ws"
staged=1
for name in io-mon nim-stackable-hooks nim-shm-gset nim-cli-spec; do
	rev="$(locked_rev "$name")"
	if [ -z "$rev" ]; then
		fail "repro.lock pins $name" "no revision found"
		staged=0
		continue
	fi
	if ! git -C "$WORKSPACE_ROOT/$name" cat-file -e "${rev}^{commit}" 2>/dev/null; then
		fail "the $name sibling holds its pinned revision $rev" \
			"run: git -C $WORKSPACE_ROOT/$name fetch origin $rev"
		staged=0
		continue
	fi
	mkdir -p "$ws/$name"
	git -C "$WORKSPACE_ROOT/$name" archive "$rev" | tar -x -C "$ws/$name"
done
if [ "$staged" = 1 ]; then
	out="$SCRATCH/io-mon-out"
	# The siblings, and only they, are what the build may read: no
	# engine-seeded or dev-shell source override, and an SHM_QUEUE_SRC that
	# names nothing, so a build that still reaches for nim-shm-queue fails.
	if log="$(env -u STACKABLE_HOOKS_SRC -u SHM_GSET_SRC -u CLI_SPEC_SRC \
		-u IO_MON_SHIM_ARGS SHM_QUEUE_SRC="$SCRATCH/no-such-nim-shm-queue/src" \
		IO_MON_REPO="$ws/io-mon" \
		bash "$REPO_ROOT/scripts/build-io-mon.sh" "$out" "$SCRATCH/nimcache" 2>&1)"; then
		shim="$(find "$out/lib" -maxdepth 1 -name 'librepro_monitor_shim.*' | head -1)"
		if [ -x "$out/bin/io-mon" ] && [ -n "$shim" ]; then
			ok "io-mon and its shim build from a workspace without nim-shm-queue"
		else
			fail "io-mon and its shim build from a workspace without nim-shm-queue" \
				"the script succeeded but left no bin/io-mon or lib/librepro_monitor_shim.*"
		fi
	else
		fail "io-mon and its shim build from a workspace without nim-shm-queue" \
			"$(printf '%s\n' "$log" | tail -15)"
	fi
fi

if [ "$failures" -ne 0 ]; then
	echo "FAIL: $failures check(s) failed" >&2
	exit 1
fi
echo "ok: nothing CodeTracer compiles needs nim-shm-queue"
