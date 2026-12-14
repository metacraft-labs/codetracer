#!/usr/bin/env bash
# =============================================================================
# Contract: every public repository `scripts/build-siblings.sh` builds is
# pinned by one of the two locks the provisioning action reads, and a sibling
# that is not checked out is named, with that lock, BEFORE anything is built
# (and refuses the run under --require-all).
#
#   bash ci/test/build-siblings-lane-locks-test.sh
#
# WHY THIS FILE EXISTS
#   A Linux parity run of `just test-gui` in a workspace provisioned from the
#   lock could not reproduce the lane: `build-siblings` needed six recorders
#   (circom, evm, fuel, polkavm, solana, ton) and noir that no recipe or lock
#   declared, so nothing provisioned them, and the only sign was a MISSING row
#   in the summary printed after every other build (codetracer-pm issue
#   2026-11-24-the-linux-parity-lanes-need-uv-and-seven-repos-no-recipe-or-
#   lock-declares). The lane's repo set is the union of `repro.lock` and
#   `ci/test/siblings/repro.lock`, which
#   .github/actions/provision-repro-lock-siblings clones from; a repository
#   build-siblings.sh builds and neither lock pins is a repository no
#   provisioned workspace has.
#
# WHAT IT CHECKS
#   A. The real tree. `build-siblings.sh --list` prints every entry with the
#      lock that pins its repository. Each must be `pinned`, or `private`
#      (PRIVATE_SIBLINGS: a public lock cannot name a private repository; the
#      lane clones those itself). A PRIVATE_SIBLINGS name that a lock does pin
#      is a stale entry and fails too. Control: the same --list on a copy of
#      the tree whose test lock lost one recorder's record must report that
#      recorder `unpinned`, so a check that matched nothing cannot pass.
#   B. The preflight, in a scratch workspace with its own two locks: one
#      recorder checked out (it builds), one missing that the test lock pins,
#      one missing that no lock pins. Required:
#        1. default: exit 0; each missing recorder named on a MISSING line
#           with its provenance (the test lock and the pinned revision for
#           the first, "pinned by NO lock" for the second), and both lines
#           come BEFORE the first build starts; the summary still lists them;
#        2. --require-all: exit 1 with a refusal naming both, and no build
#           and no toolchain lookup ran (the stub `repro` was never called);
#        3. BUILD_SIBLINGS_REQUIRE_ALL=1 with no flag: as 2;
#        4. --require-all when every selected sibling is checked out: exit 0,
#           and the present recorder built.
#   Needs bash, git and just. No network, no Nix, a few seconds.
#
# Mocks: one. `repro` is a stub. For the toolchain lookup (`repro exec` on the
#   scratch codetracer) it prints four placeholder values instead of entering
#   a dev shell; any other `repro exec <dir> -- <cmd>` runs <cmd> as is. Each
#   call is appended to a log, which is how B.2 shows that nothing ran. What
#   this file checks is which siblings the script names and when, not how an
#   environment is activated. The recorder build itself is a real `just`
#   recipe in a real git checkout.
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/build-siblings.sh"

failures=0
pass() { echo "  ok   $*"; }
fail() {
	echo "  FAIL $*" >&2
	failures=$((failures + 1))
}

for tool in just git; do
	if ! command -v "$tool" >/dev/null 2>&1; then
		echo "FAIL: '$tool' is not on PATH; run this test inside codetracer's dev shell (just test-build-siblings-lane-locks)" >&2
		exit 1
	fi
done

SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT

# ---------------------------------------------------------------------------
# A. Every entry of the real tree is pinned, or private.
# ---------------------------------------------------------------------------
echo "== build-siblings: every repository it builds is pinned by a lane lock"

# check_list <list output> <label>: fails for each `unpinned` row.
check_list() {
	local list="$1" label="$2" key repo kind lock rows=0 bad=0
	while IFS=$'\t' read -r key repo kind lock; do
		[ -n "$key" ] || continue
		rows=$((rows + 1))
		case "$kind" in
		pinned | private) ;;
		*)
			fail "$label: $repo (entry $key) is pinned by neither repro.lock nor ci/test/siblings/repro.lock, so a workspace provisioned from the locks never has it; declare it in repro.nim (a build input) or ci/test/siblings/repro.nim (a test sibling) and refresh that lock"
			bad=$((bad + 1))
			;;
		esac
	done <"$list"
	if [ "$rows" -eq 0 ]; then
		fail "$label: --list printed no entries: $(head -c 300 "$list")"
		return
	fi
	[ "$bad" -eq 0 ] && pass "$label: all $rows entries are pinned or private"
}

list="$SCRATCH/list.tsv"
if bash "$SCRIPT" --list >"$list" 2>"$SCRATCH/list.err"; then
	check_list "$list" "real tree"
else
	fail "real tree: build-siblings.sh --list failed: $(cat "$SCRATCH/list.err")"
fi

# The PRIVATE_SIBLINGS list holds only what no lock pins.
private_line="$(grep -m1 -E '^PRIVATE_SIBLINGS=' "$SCRIPT")" || private_line=""
if [ -z "$private_line" ]; then
	fail "build-siblings.sh has no PRIVATE_SIBLINGS= line"
else
	private_names="${private_line#PRIVATE_SIBLINGS=}"
	private_names="${private_names//\"/}"
	stale=0
	for name in $private_names; do
		for lock in repro.lock ci/test/siblings/repro.lock; do
			if grep -qF "{ name = \"$name\", coord_kind = \"vcs\"" "$REPO_ROOT/$lock"; then
				fail "PRIVATE_SIBLINGS names $name, which $lock pins; drop it from the list"
				stale=$((stale + 1))
			fi
		done
	done
	[ "$stale" -eq 0 ] && pass "no PRIVATE_SIBLINGS entry is pinned by a lock ($private_names)"
fi

# Control: drop one recorder's record from a copy of the test lock; --list on
# that copy must report the recorder unpinned.
CTRL="$SCRATCH/control/codetracer"
mkdir -p "$CTRL/scripts" "$CTRL/ci/test/siblings"
cp "$SCRIPT" "$CTRL/scripts/build-siblings.sh"
cp "$REPO_ROOT/scripts/runquota-bridge.sh" "$CTRL/scripts/runquota-bridge.sh"
cp "$REPO_ROOT/repro.lock" "$CTRL/repro.lock"
grep -vF '{ name = "codetracer-ton-recorder", coord_kind = "vcs"' \
	"$REPO_ROOT/ci/test/siblings/repro.lock" >"$CTRL/ci/test/siblings/repro.lock"
if grep -qF '"codetracer-ton-recorder", coord_kind' "$CTRL/ci/test/siblings/repro.lock"; then
	fail "control: could not remove codetracer-ton-recorder's record from the copied test lock (is the lock still one record per line?)"
elif grep -qxF "$(printf 'codetracer-ton-recorder\tcodetracer-ton-recorder\tunpinned\t-')" \
	<<<"$(bash "$CTRL/scripts/build-siblings.sh" --list 2>/dev/null)"; then
	pass "control: a recorder whose record is removed from the test lock is reported unpinned"
else
	fail "control: removing codetracer-ton-recorder from the test lock did not make --list report it unpinned"
fi

# ---------------------------------------------------------------------------
# B. The preflight names missing siblings before building, and --require-all
#    refuses.
# ---------------------------------------------------------------------------
WS="$SCRATCH/ws"
CT="$WS/codetracer"
mkdir -p "$CT/scripts" "$CT/ci/test/siblings" "$SCRATCH/bin"
cp "$SCRIPT" "$CT/scripts/build-siblings.sh"
cp "$REPO_ROOT/scripts/runquota-bridge.sh" "$CT/scripts/runquota-bridge.sh"
TON_REV=0123456789abcdef0123456789abcdef01234567
CAIRO_REV=89abcdef0123456789abcdef0123456789abcdef
cat >"$CT/repro.lock" <<EOF
deps = [
  { name = "codetracer-cairo-recorder", coord_kind = "vcs", url = "https://example.invalid/cairo", revision = "$CAIRO_REV", integrity = "git-sha1:$CAIRO_REV", version = "", visibility = "public", participation = "", depends = "", tags = "" },
]
EOF
cat >"$CT/ci/test/siblings/repro.lock" <<EOF
deps = [
  { name = "codetracer-ton-recorder", coord_kind = "vcs", url = "https://example.invalid/ton", revision = "$TON_REV", integrity = "git-sha1:$TON_REV", version = "", visibility = "public", participation = "", depends = "", tags = "" },
]
EOF

REPRO_LOG="$SCRATCH/repro-calls.log"
cat >"$SCRATCH/bin/repro" <<EOF
#!/usr/bin/env bash
# repro exec <dir> -- <cmd...>
printf '%s\n' "\$*" >>'$REPRO_LOG'
[ "\${1:-}" = exec ] || { echo "repro stub: only 'exec' is supported" >&2; exit 2; }
dir="\$2"
shift 2
[ "\${1:-}" = -- ] && shift
if [ "\$dir" = '$CT' ]; then
	# The toolchain lookup: nim dir, nimble dir, zstd cflags, zstd libs.
	printf '%s\0' /nonexistent/nim-bin /nonexistent/nim-bin '' ''
	exit 0
fi
exec "\$@"
EOF
chmod +x "$SCRATCH/bin/repro"

dir="$WS/codetracer-cairo-recorder"
mkdir -p "$dir"
printf 'build-release:\n  mkdir -p target/release && printf "#!/bin/sh\\n" >target/release/codetracer-cairo-recorder && chmod +x target/release/codetracer-cairo-recorder\n' >"$dir/justfile"
if ! {
	git -C "$dir" init -q &&
		git -C "$dir" add justfile &&
		git -C "$dir" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm init
}; then
	echo "FAIL: cannot create the scratch sibling codetracer-cairo-recorder" >&2
	exit 1
fi

line_of() { # <out> <fixed string>: first line number, or empty
	grep -nF -m1 -- "$2" "$1" | cut -d: -f1
}

summary_has() { # <out> <state> <key>
	grep -Eq "^  $2 +$3 " <<<"$(sed -n '/^==== build-siblings summary ====$/,$p' "$1")"
}

echo "== build-siblings: missing siblings are named before the first build"
out="$SCRATCH/default.out"
: >"$REPRO_LOG"
{
	env PATH="$SCRATCH/bin:$PATH" BUILD_SIBLINGS_KEEP_GOING= BUILD_SIBLINGS_REQUIRE_ALL= \
		bash "$CT/scripts/build-siblings.sh" --force --only -recorder >"$out" 2>&1
} && rc=0 || rc=$?
if [ "$rc" -eq 0 ]; then
	pass "default: exit 0 with siblings missing"
else
	fail "default: expected exit 0, got $rc: $(tail -n 5 "$out" | tr '\n' ' ')"
fi
ton_line="$(line_of "$out" "build-siblings.sh: MISSING codetracer-ton-recorder (needed by codetracer-ton-recorder): not checked out at $WS/codetracer-ton-recorder; pinned by ci/test/siblings/repro.lock at ${TON_REV:0:12}")"
evm_line="$(line_of "$out" "build-siblings.sh: MISSING codetracer-evm-recorder (needed by codetracer-evm-recorder): not checked out at $WS/codetracer-evm-recorder; pinned by NO lock")"
build_line="$(line_of "$out" "[build-siblings] codetracer-cairo-recorder: building")"
if [ -n "$ton_line" ]; then
	pass "default: the missing, test-lock-pinned recorder is named with its lock and revision"
else
	fail "default: no MISSING line names codetracer-ton-recorder with ci/test/siblings/repro.lock at ${TON_REV:0:12}: $(grep -F MISSING "$out" | head -5)"
fi
if grep -qF "cd '$CT/ci/test/siblings' && repro develop --all --only=codetracer-ton-recorder --into='$WS'" \
	<<<"$(grep -F "build-siblings.sh: MISSING codetracer-ton-recorder" "$out")"; then
	pass "default: the MISSING line gives the command that clones it from the test lock"
else
	fail "default: the MISSING line for codetracer-ton-recorder does not give the repro develop command"
fi
if [ -n "$evm_line" ]; then
	pass "default: the missing recorder no lock pins is named as pinned by no lock"
else
	fail "default: no MISSING line names codetracer-evm-recorder as pinned by NO lock: $(grep -F MISSING "$out" | head -5)"
fi
if [ -z "$build_line" ]; then
	fail "default: the present recorder never started building: $(tail -n 5 "$out" | tr '\n' ' ')"
elif [ -n "$ton_line" ] && [ -n "$evm_line" ] && [ "$ton_line" -lt "$build_line" ] && [ "$evm_line" -lt "$build_line" ]; then
	pass "default: both MISSING lines come before the first build"
else
	fail "default: a MISSING line comes after the first build (ton:${ton_line:-none} evm:${evm_line:-none} build:$build_line)"
fi
if summary_has "$out" MISSING codetracer-ton-recorder && summary_has "$out" PASS codetracer-cairo-recorder; then
	pass "default: the summary lists ton MISSING and cairo PASS"
else
	fail "default: unexpected summary: $(sed -n '/==== build-siblings summary/,$p' "$out")"
fi

# check_refused <label> <out> <rc>
check_refused() {
	local label="$1" out="$2" rc="$3"
	if [ "$rc" -eq 1 ]; then
		pass "$label: exit 1"
	else
		fail "$label: expected exit 1, got $rc: $(tail -n 5 "$out" | tr '\n' ' ')"
	fi
	local refusal
	refusal="$(grep -F 'build-siblings.sh: refusing to build:' "$out")"
	if [[ $refusal == *codetracer-ton-recorder* && $refusal == *codetracer-evm-recorder* ]]; then
		pass "$label: the refusal names both missing recorders"
	else
		fail "$label: no refusal line names both missing recorders: ${refusal:-<none>}"
	fi
	if grep -qF '[build-siblings]' "$out" || grep -qF '==== build-siblings summary' "$out"; then
		fail "$label: a build ran or a summary was printed after the refusal: $(grep -F '[build-siblings]' "$out" | head -3)"
	else
		pass "$label: nothing was built"
	fi
	if [ -s "$REPRO_LOG" ]; then
		fail "$label: repro was called before the refusal: $(head -3 "$REPRO_LOG")"
	else
		pass "$label: no toolchain lookup and no sibling build ran"
	fi
}

echo "== build-siblings --require-all"
out="$SCRATCH/require.out"
: >"$REPRO_LOG"
{
	env PATH="$SCRATCH/bin:$PATH" BUILD_SIBLINGS_KEEP_GOING= BUILD_SIBLINGS_REQUIRE_ALL= \
		bash "$CT/scripts/build-siblings.sh" --force --only -recorder --require-all >"$out" 2>&1
} && rc=0 || rc=$?
check_refused "--require-all" "$out" "$rc"

echo "== BUILD_SIBLINGS_REQUIRE_ALL=1"
out="$SCRATCH/require-env.out"
: >"$REPRO_LOG"
{
	env PATH="$SCRATCH/bin:$PATH" BUILD_SIBLINGS_KEEP_GOING= BUILD_SIBLINGS_REQUIRE_ALL=1 \
		bash "$CT/scripts/build-siblings.sh" --force --only -recorder >"$out" 2>&1
} && rc=0 || rc=$?
check_refused "BUILD_SIBLINGS_REQUIRE_ALL=1" "$out" "$rc"

echo "== build-siblings --require-all with every selected sibling present"
out="$SCRATCH/require-present.out"
: >"$REPRO_LOG"
{
	env PATH="$SCRATCH/bin:$PATH" BUILD_SIBLINGS_KEEP_GOING= BUILD_SIBLINGS_REQUIRE_ALL= \
		bash "$CT/scripts/build-siblings.sh" --force --only cairo-recorder --require-all >"$out" 2>&1
} && rc=0 || rc=$?
if [ "$rc" -eq 0 ] && summary_has "$out" PASS codetracer-cairo-recorder; then
	pass "--require-all, all present: exit 0 and the recorder built"
else
	fail "--require-all, all present: expected exit 0 and cairo PASS, got $rc: $(tail -n 8 "$out" | tr '\n' ' ')"
fi
if grep -qF 'build-siblings.sh: MISSING' "$out"; then
	fail "--require-all, all present: a MISSING line was printed: $(grep -F MISSING "$out" | head -2)"
else
	pass "--require-all, all present: no MISSING line"
fi

echo
if [ "$failures" -ne 0 ]; then
	echo "build-siblings lane locks: $failures check(s) failed" >&2
	exit 1
fi
echo "build-siblings lane locks: all checks passed"
