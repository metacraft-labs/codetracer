#!/usr/bin/env bash
#
# config-write-boundary-test.sh — the contract suite for
# ci/test/config-write-boundary.sh: each rule is planted in a synthetic tree
# and the gate must FAIL on it (and pass on the clean tree and on the
# marked exemption), so the gate is never trusted without being seen to fire.
#
# No mocks: the real gate script runs over real temporary directories.

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
gate="$here/config-write-boundary.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/config-write-boundary-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

pass=0
failed=0
ok() {
	echo "  [OK] $*"
	pass=$((pass + 1))
}
bad() {
	echo "  [FAILED] $*"
	failed=$((failed + 1))
}

# The routed writers, read from the gate itself so the two cannot disagree.
mapfile -t routed < <(sed -n '/^ROUTED_WRITERS=(/,/^)/p' "$gate" | sed '1d;$d' | tr -d '\t ')

fresh_tree() {
	local t="$work/$1"
	rm -rf "$t"
	mkdir -p "$t/src/common"
	echo 'proc writeConfigFile*(path, text: string) = discard' >"$t/src/common/config_file_write.nim"
	for f in "${routed[@]}"; do
		mkdir -p "$t/$(dirname "$f")"
		printf 'let p = ctConfigDir() / "x"\ndiscard writeConfigFile(p, "")\n' >"$t/$f"
	done
	echo "$t"
}

run_gate() { CONFIG_WRITE_LOCATION_FLOOR="${FLOOR:-1}" bash "$gate" --root "$1" 2>&1; }

expect_pass() {
	local name="$1" tree="$2" out
	if out="$(run_gate "$tree")"; then ok "$name"; else
		bad "$name"
		echo "$out"
	fi
}
expect_fail() {
	local name="$1" tree="$2" needle="$3" out
	if out="$(run_gate "$tree")"; then
		bad "$name (the gate passed)"
		echo "$out"
	elif grep -qF -- "$needle" <<<"$out"; then ok "$name"; else
		bad "$name (failed without naming '$needle')"
		echo "$out"
	fi
}

echo "[Suite] config-write-boundary"

t="$(fresh_tree clean)"
expect_pass "a tree whose writers all route through the module passes" "$t"

t="$(fresh_tree raw)"
printf 'import std/os\nproc save() =\n  writeFile(ctConfigDir() / "keybindings.json", "[]")\n' >"$t/src/new_writer.nim"
expect_fail "a raw writeFile in a file naming the config dir fails, by file:line" "$t" "src/new_writer.nim:3"

t="$(fresh_tree rename)"
printf 'proc save() =\n  let p = nativeStateRoot() / "keymap"\n  writeFile(p & ".new", "vim")\n  moveFile(p & ".new", p)\n' >"$t/src/staged.nim"
expect_fail "a staged rename over a state document fails" "$t" "src/staged.nim:4"

t="$(fresh_tree node)"
printf 'proc save() =\n  let p = userLayoutDir / "default_layout.json"\n  fs.renameSync(cstring(p & ".new"), cstring(p))\n' >"$t/src/main_process.nim"
expect_fail "Node's renameSync in a file naming the layout dir fails" "$t" "src/main_process.nim:3"

t="$(fresh_tree marked)"
printf 'proc dump() =\n  discard ctStateDir()\n  # config-write-boundary: not a config file (a probe output the caller names)\n  writeFile(probePath, "{}")\n' >"$t/src/probe.nim"
expect_pass "a marked raw write passes" "$t"

t="$(fresh_tree allowed)"
printf 'proc dump() =\n  discard ctStateDir()\n  writeFile(probePath, "{}")\n' >"$t/src/probe.nim"
mkdir -p "$t/ci/test"
printf 'src/probe.nim\twriteFile(probePath, "{}")\ta probe report\n' >"$t/ci/test/config-write-boundary.allow"
expect_pass "a raw write listed in the allowlist, with a reason, passes" "$t"

t="$(fresh_tree stale-allow)"
mkdir -p "$t/ci/test"
printf 'src/gone.nim\twriteFile(probePath, "{}")\ta probe report\n' >"$t/ci/test/config-write-boundary.allow"
expect_fail "an allowlist line that matches no write is stale" "$t" "stale entry"

t="$(fresh_tree unreasoned)"
printf 'proc dump() =\n  discard ctStateDir()\n  writeFile(probePath, "{}")\n' >"$t/src/probe.nim"
mkdir -p "$t/ci/test"
printf 'src/probe.nim\twriteFile(probePath, "{}")\n' >"$t/ci/test/config-write-boundary.allow"
expect_fail "an allowlist line without a reason fails" "$t" "has no reason"

t="$(fresh_tree far)"
printf 'proc dump() =\n  discard ctStateDir()\n  # config-write-boundary: not a config file (too far above)\n\n\n\n\n  writeFile(probePath, "{}")\n' >"$t/src/probe.nim"
expect_fail "a marker more than the window above does not cover the write" "$t" "src/probe.nim:8"

t="$(fresh_tree comment)"
printf '## Writes through config_file_write, never writeFile or moveFile.\nlet p = ctConfigDir()\n' >"$t/src/doc_only.nim"
expect_pass "a comment that names writeFile is not a write" "$t"

t="$(fresh_tree test-source)"
mkdir -p "$t/src/x/tests"
printf 'writeFile(ctConfigDir() / "a", "")\n' >"$t/src/x/tests/fixture.nim"
printf 'writeFile(ctConfigDir() / "a", "")\n' >"$t/src/x/thing_test.nim"
expect_pass "test sources (which build fixtures) are out of scope" "$t"

t="$(fresh_tree unrouted)"
printf 'let p = ctConfigDir() / "x"\nproc keep() = discard\n' >"$t/${routed[0]}"
expect_fail "a routed writer that stops routing fails by name" "$t" "${routed[0]}: no longer writes through"

t="$(fresh_tree missing-writer)"
rm "$t/${routed[1]}"
expect_fail "a routed writer that disappears fails by name" "$t" "${routed[1]}: a routed writer is missing"

t="$(fresh_tree no-module)"
rm "$t/src/common/config_file_write.nim"
expect_fail "a tree without the module fails" "$t" "config_file_write.nim is missing"

t="$(fresh_tree floor)"
FLOOR=1000 expect_fail "a scan below the floor fails (the token list stopped matching)" "$t" "floor 1000"

echo "config-write-boundary-test: $pass passed, $failed failed"
((failed == 0))
