#!/usr/bin/env bash
# =============================================================================
# Contract: `ci/test/scenarios.sh` reuses a scenario program only while every
# sibling it was built from is still checked out at the revision it was built
# from; it refuses a revision off the test lock's pin unless
# CT_SCENARIOS_OFF_PIN names that exact revision of that sibling; and the run
# log says what every reused program was built from.
#
#   bash ci/test/scenarios-build-reuse-test.sh
#
# WHY THIS FILE EXISTS
#   A local A/B pointed the DemoVideoScript sibling at another commit and set
#   CT_SCENARIOS_ALLOW_OFF_PIN=1 to build against it. Both legs ran the `dvs`
#   already in build/bin, built from the pinned commit, which has none of the
#   code the A/B was about: both passed, and the result meant nothing. A
#   program's stamp (build/bin/.siblings-<part>) was compared only with the
#   test lock's pin, never with the checkout it would be rebuilt from, and
#   the blanket override switched even that off, for every sibling at once.
#   The only off-pin warning in the log was about another sibling.
#
# WHAT IT DOES
#   Copies the real `scenarios.sh` into a scratch workspace whose test lock
#   pins a scratch DemoVideoScript at the first of three commits (A, B, C)
#   and a scratch DemoVideoScript-Playwright at the first of two (P1, P2). A
#   `nim` on PATH writes a stand-in program that records, each time it runs,
#   which commit's source it was built from. It then requires:
#     1. at the pins, `run electron` reuses what `build` made, compiles
#        nothing, and prints each reused part's stamped revisions;
#     2. the A/B: DemoVideoScript at B and CT_SCENARIOS_ALLOW_OFF_PIN=1. The
#        dvs built from A does not run: it is rebuilt, which the blanket
#        override does not admit (exit 3, naming the override that would);
#     3. CONTROL: with CT_SCENARIOS_OFF_PIN="DemoVideoScript=<B>", `run`
#        rebuilds dvs from B and runs it, and prints the override beside it
#        (so 2 is the check refusing, not the build failing);
#     4. the same again reuses B's dvs (the override may list other
#        siblings too), and prints B with the override beside it;
#     5. B's dvs with only the blanket override is refused and does not run;
#     6. an override naming another commit or another sibling is refused,
#        and one that abbreviates the sha is refused as malformed (exit 64);
#     7. DemoVideoScript at C, the override still naming B: B's dvs is not
#        reused, and C is refused, with or without the blanket override;
#     8. `build dvs` at C with only the blanket override compiles nothing;
#     9. back at A with no override, `run` rebuilds dvs from A and runs it;
#    10. a sibling the test lock does not pin is staged again when its
#        checkout moves to another commit, and every time when its directory
#        is not a git checkout (no stamp can tie a build to it).
#   SCENARIOS_SH=<path> runs the same checks against another copy of the
#   script. Against the one before this check, 28 of them fail, in every case
#   but 9: the dvs built from A runs with DemoVideoScript at B and at C, with
#   or without an override, and nothing in the log names it.
# =============================================================================
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${SCENARIOS_SH:-${here}/scenarios.sh}"
scratch="$(mktemp -d)"
trap '[ -n "${KEEP_SCRATCH:-}" ] || rm -rf "${scratch}"' EXIT

ws="${scratch}/ws"
root="${ws}/ct"
mkdir -p "${root}/ci/test/siblings" "${root}/node_modules/playwright-core" \
	"${root}/src/tests/scenarios/lanes" "${scratch}/tools"
cp "${script}" "${root}/ci/test/scenarios.sh"
# It runs itself (`"$0" build <part>`), so a copy given as SCENARIOS_SH needs
# the bit too.
chmod +x "${root}/ci/test/scenarios.sh"
printf 'lane: 1\nname: electron\n' >"${root}/src/tests/scenarios/lanes/electron.lane.yaml"

git_in() { git -C "$1" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "${@:2}"; }

# commit_to <repo> <file> <line>: commit <line> as the whole of <file>, and
# print the new commit.
commit_to() {
	mkdir -p "$(dirname "$1/$2")"
	printf '%s\n' "$3" >"$1/$2"
	git_in "$1" add -A
	git_in "$1" commit -q -m "$3"
	git -C "$1" rev-parse HEAD
}

# DemoVideoScript: A (the pin), B (the commit the A/B is about) and C. Each
# commit's source names it, and the stand-in nim builds that name into dvs.
dvs_repo="${ws}/DemoVideoScript"
git init -q "${dvs_repo}"
A="$(commit_to "${dvs_repo}" src/dvs.nim '# built from: A')"
B="$(commit_to "${dvs_repo}" src/dvs.nim '# built from: B')"
C="$(commit_to "${dvs_repo}" src/dvs.nim '# built from: C')"
dvs_at() { git_in "${dvs_repo}" checkout -q --detach "$1"; }
dvs_at "${A}"

# The desktop arm: P1 (the pin) and P2.
arm_repo="${ws}/DemoVideoScript-Playwright"
git init -q "${arm_repo}"
P1="$(commit_to "${arm_repo}" src/main.ts '// arm P1')"
P2="$(commit_to "${arm_repo}" src/main.ts '// arm P2')"
git_in "${arm_repo}" checkout -q --detach "${P1}"

lock_entry() {
	printf '{ name = "%s", coord_kind = "vcs", url = "https://example.invalid/%s", revision = "%s", integrity = "git-sha1:%s" }' \
		"$1" "$1" "$2" "$2"
}
# write_lock [arm-unpinned]: the test lock; `arm-unpinned` leaves the arm out.
write_lock() {
	local entries=("$(lock_entry DemoVideoScript "${A}")")
	[ "${1:-}" = arm-unpinned ] || entries+=("$(lock_entry DemoVideoScript-Playwright "${P1}")")
	local IFS=,
	printf 'deps = [%s]\n' "${entries[*]}" >"${root}/ci/test/siblings/repro.lock"
}
write_lock

# `nim c ... -o:<out> <src>`: a stand-in program at <out> that appends
# "<the commit <src> names> <its arguments>" to runs.log each time it runs.
# Each compile appends "<out> <that commit>" to compiles.log.
compiles="${scratch}/compiles.log"
runs="${scratch}/runs.log"
cat >"${scratch}/tools/nim" <<EOF
#!/usr/bin/env bash
out=""
for a in "\$@"; do case "\$a" in -o:*) out="\${a#-o:}" ;; esac; done
from="\$(sed -n 's/^# built from: //p' "\${!#}" 2>/dev/null | head -n 1)"
echo "\${out} \${from:-?}" >>"${compiles}"
mkdir -p "\$(dirname "\${out}")"
printf '#!/usr/bin/env bash\necho "%s \$*" >>%q\n' "\${from:-?}" "${runs}" >"\${out}"
chmod +x "\${out}"
EOF
chmod +x "${scratch}/tools/nim"
export PATH="${scratch}/tools:${PATH}"
unset CT_SCENARIOS_ALLOW_OFF_PIN CT_SCENARIOS_OFF_PIN DVS_SRC DVS_PLAYWRIGHT_ROOT CT_SCENARIO_BUILD \
	CT_NIM_CACHE_ROOT

failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}
count() { [ -f "$1" ] && wc -l <"$1" || echo 0; }
sh_() { (cd "${root}" && bash ci/test/scenarios.sh "$@"); }
# try <case> <scenarios.sh arguments…>: run it with its output in the case's
# log; its exit status is left in `rc`.
rc=0
try() {
	local log="${scratch}/$1.log"
	shift
	set +e
	sh_ "$@" >"${log}" 2>&1
	rc=$?
	set -e
}
log_of() { cat "${scratch}/$1.log"; }
# says <case> <regex>: a line of the case's log matches <regex>.
says() { grep -qE -- "$2" "${scratch}/$1.log"; }
# last_run: the commit the most recently run dvs was built from.
last_run() { tail -n 1 "${runs}" 2>/dev/null | cut -d' ' -f1; }
arm_staged="${root}/build/scenario-arm/src/main.ts"

# 1. At the pins, `run` reuses what `build` made, and says what that was.
if sh_ build dvs playwright >"${scratch}/1-build.log" 2>&1; then
	before="$(count "${compiles}")"
	try 1 run electron some.yaml
	[ "${rc}" -eq 0 ] || fail "1: run at the pins exited ${rc}: $(log_of 1)"
	[ "$(count "${compiles}")" = "${before}" ] || fail "1: run at the pins compiled again"
	[ "$(last_run)" = A ] || fail "1: run at the pins ran the dvs built from '$(last_run)', not A"
	says 1 "^scenarios: reusing dvs, built from DemoVideoScript ${A} " ||
		fail "1: the log does not say dvs was reused, built from DemoVideoScript ${A}: $(log_of 1)"
	says 1 "^scenarios: reusing playwright, built from DemoVideoScript-Playwright ${P1} " ||
		fail "1: the log does not say the arm was reused, staged from ${P1}: $(log_of 1)"
else
	fail "1: building at the pins failed: $(cat "${scratch}/1-build.log")"
fi

# 2. The A/B: DemoVideoScript at B, with the blanket override.
dvs_at "${B}"
before="$(count "${compiles}")"
runs_before="$(count "${runs}")"
CT_SCENARIOS_ALLOW_OFF_PIN=1 try 2 run electron some.yaml
[ "$(count "${runs}")" = "${runs_before}" ] ||
	fail "2: with DemoVideoScript at B, run ran the dvs built from '$(last_run)': $(log_of 2)"
[ "${rc}" -eq 3 ] || fail "2: the blanket override admitted DemoVideoScript at B (exit ${rc}, not 3): $(log_of 2)"
[ "$(count "${compiles}")" = "${before}" ] || fail "2: a build the blanket override does not admit compiled"
says 2 "dvs was built from DemoVideoScript ${A:0:11}" ||
	fail "2: the log does not name the stale dvs: $(log_of 2)"
says 2 "CT_SCENARIOS_OFF_PIN=\"DemoVideoScript=${B}\"" ||
	fail "2: the refusal does not name the override that admits B: $(log_of 2)"

# 3. CONTROL: naming B rebuilds dvs from B and runs it, and says so.
before="$(count "${compiles}")"
CT_SCENARIOS_OFF_PIN="DemoVideoScript=${B}" try 3 run electron some.yaml
if [ "${rc}" -eq 0 ]; then
	[ "$(count "${compiles}")" = "$((before + 1))" ] || fail "3: run did not rebuild dvs, and only dvs, from B"
	[ "$(last_run)" = B ] || fail "3: run ran the dvs built from '$(last_run)', not B"
	grep -qx "DemoVideoScript ${B}" "${root}/build/bin/.siblings-dvs" ||
		fail "3: the stamp does not name DemoVideoScript ${B}"
	says 3 "^scenarios: built dvs from DemoVideoScript ${B} .*CT_SCENARIOS_OFF_PIN" ||
		fail "3: the log does not name the override beside the dvs it built: $(log_of 3)"
else
	fail "3: run with CT_SCENARIOS_OFF_PIN naming B exited ${rc}: $(log_of 3)"
fi

# 4. The same again, the override listing another sibling as well: B's dvs is
# reused, and the log says what it was built from and what admitted it.
before="$(count "${compiles}")"
CT_SCENARIOS_OFF_PIN="DemoVideoScript-Playwright=${P2}, DemoVideoScript=${B}" try 4 run electron some.yaml
if [ "${rc}" -eq 0 ]; then
	[ "$(count "${compiles}")" = "${before}" ] || fail "4: run rebuilt a dvs built from the checkout as it is"
	[ "$(last_run)" = B ] || fail "4: run ran the dvs built from '$(last_run)', not B"
	says 4 "^scenarios: reusing dvs, built from DemoVideoScript ${B} .*CT_SCENARIOS_OFF_PIN" ||
		fail "4: the log does not name the override beside the reused dvs: $(log_of 4)"
else
	fail "4: run reusing B's dvs exited ${rc}: $(log_of 4)"
fi

# 5. B's dvs, with only the blanket override: refused, and not run.
runs_before="$(count "${runs}")"
CT_SCENARIOS_ALLOW_OFF_PIN=1 try 5 run electron some.yaml
[ "${rc}" -eq 3 ] || fail "5: the blanket override admitted B's dvs (exit ${rc}, not 3): $(log_of 5)"
[ "$(count "${runs}")" = "${runs_before}" ] || fail "5: B's dvs ran under the blanket override"

# 6. An override naming another commit, or another sibling, admits nothing;
# one that abbreviates the sha is malformed.
runs_before="$(count "${runs}")"
CT_SCENARIOS_OFF_PIN="DemoVideoScript=${C}" try 6a run electron some.yaml
[ "${rc}" -eq 3 ] || fail "6: an override naming C admitted DemoVideoScript at B (exit ${rc}, not 3): $(log_of 6a)"
CT_SCENARIOS_OFF_PIN="DemoVideoScript-Playwright=${B}" try 6b run electron some.yaml
[ "${rc}" -eq 3 ] ||
	fail "6: an override naming another sibling admitted DemoVideoScript at B (exit ${rc}, not 3): $(log_of 6b)"
CT_SCENARIOS_OFF_PIN="DemoVideoScript=${B:0:11}" try 6c run electron some.yaml
[ "${rc}" -eq 64 ] || fail "6: an override with an abbreviated sha exited ${rc}, not 64: $(log_of 6c)"
says 6c "DemoVideoScript=${B:0:11}" || fail "6: the refusal does not quote the malformed entry: $(log_of 6c)"
[ "$(count "${runs}")" = "${runs_before}" ] || fail "6: a dvs ran under an override that does not name B"

# 7. DemoVideoScript moves on to C while the override still names B.
dvs_at "${C}"
before="$(count "${compiles}")"
runs_before="$(count "${runs}")"
CT_SCENARIOS_OFF_PIN="DemoVideoScript=${B}" try 7a run electron some.yaml
[ "${rc}" -eq 3 ] || fail "7: with DemoVideoScript at C and B named, run exited ${rc}, not 3: $(log_of 7a)"
says 7a "CT_SCENARIOS_OFF_PIN=\"DemoVideoScript=${C}\"" ||
	fail "7: the refusal does not name the override that admits C: $(log_of 7a)"
CT_SCENARIOS_OFF_PIN="DemoVideoScript=${B}" CT_SCENARIOS_ALLOW_OFF_PIN=1 try 7b run electron some.yaml
[ "${rc}" -eq 3 ] || fail "7: with the blanket override as well, run exited ${rc}, not 3: $(log_of 7b)"
[ "$(count "${runs}")" = "${runs_before}" ] || fail "7: the dvs built from '$(last_run)' ran with DemoVideoScript at C"
[ "$(count "${compiles}")" = "${before}" ] || fail "7: C was compiled though nothing names it"

# 8. `build dvs` at C, with only the blanket override.
before="$(count "${compiles}")"
CT_SCENARIOS_ALLOW_OFF_PIN=1 try 8 build dvs
[ "${rc}" -eq 3 ] || fail "8: the blanket override built dvs from C (exit ${rc}, not 3): $(log_of 8)"
[ "$(count "${compiles}")" = "${before}" ] || fail "8: the blanket override compiled C"

# 9. Back at the pin, with no override: dvs is rebuilt from A and run.
dvs_at "${A}"
before="$(count "${compiles}")"
try 9 run electron some.yaml
if [ "${rc}" -eq 0 ]; then
	[ "$(count "${compiles}")" = "$((before + 1))" ] || fail "9: run did not rebuild dvs from A"
	[ "$(last_run)" = A ] || fail "9: run ran the dvs built from '$(last_run)', not A"
else
	fail "9: run back at the pin exited ${rc}: $(log_of 9)"
fi

# 10. A sibling the lock does not pin still has its build tied to its
# checkout: the arm, moved to P2, is staged again before the run.
write_lock arm-unpinned
git_in "${arm_repo}" checkout -q --detach "${P2}"
try 10a run electron some.yaml
[ "${rc}" -eq 0 ] || fail "10: run with the arm unpinned at P2 exited ${rc}: $(log_of 10a)"
cmp -s "${arm_repo}/src/main.ts" "${arm_staged}" ||
	fail "10: with the arm's checkout at P2, the run used the arm staged from $(cat "${arm_staged}")"
says 10a "^scenarios: built playwright from DemoVideoScript-Playwright ${P2} " ||
	fail "10: the log does not say the arm was staged from ${P2}: $(log_of 10a)"
# A directory that is not a git checkout has no revision to compare: its
# program is built again for every run.
plain="${scratch}/plain-arm"
mkdir -p "${plain}/src"
echo '// plain, first' >"${plain}/src/main.ts"
DVS_PLAYWRIGHT_ROOT="${plain}" try 10b run electron some.yaml
echo '// plain, edited' >"${plain}/src/main.ts"
DVS_PLAYWRIGHT_ROOT="${plain}" try 10c run electron some.yaml
[ "${rc}" -eq 0 ] || fail "10: run with the arm in a plain directory exited ${rc}: $(log_of 10c)"
cmp -s "${plain}/src/main.ts" "${arm_staged}" ||
	fail "10: the run used an arm staged from a plain directory before it was edited"
write_lock

if [ "${failures}" -ne 0 ]; then
	echo "scenarios-build-reuse-test: ${failures} check(s) failed" >&2
	exit 1
fi
echo "scenarios-build-reuse-test: ok"
