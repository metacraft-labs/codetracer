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
#   pins a scratch DemoVideoScript at the first of three commits (A, B, C), a
#   scratch DemoVideoScript-Playwright at the first of two (P1, P2) and a
#   scratch GuiAssert at the first of two (G1, G2). A `nim` on PATH writes a
#   stand-in program that records, each time it runs, which commit's source
#   it was built from. It then requires:
#     1. at the pins, `run electron` reuses what `build` made, compiles
#        nothing, and prints each reused part's stamped revisions; the same
#        with GIT_DIR naming another repository, as git exports it to a hook;
#     2. the A/B: DemoVideoScript at B and CT_SCENARIOS_ALLOW_OFF_PIN=1. The
#        dvs built from A does not run, by `run`, `lint` or `lane`: it is
#        rebuilt, which the blanket override does not admit (exit 3, naming
#        the override that would);
#     3. CONTROL: with CT_SCENARIOS_OFF_PIN="DemoVideoScript=<B>", `run`
#        rebuilds dvs from B and runs it, and prints the override beside it
#        (so 2 is the check refusing, not the build failing);
#     4. the same again, by `run`, `lint` and `lane`, reuses B's dvs (the
#        override may list other siblings, and empty entries), and prints B
#        with the override beside it;
#     5. B's dvs with only the blanket override is refused, by `run`, `lint`
#        and `lane`, and does not run;
#     6. an override naming another commit or another sibling is refused,
#        and the refusal's suggestion keeps the override's other entries; one
#        that abbreviates the sha, or names no sibling (misspelt, or an
#        editor plugin's name), is refused as malformed (exit 64);
#     7. DemoVideoScript at C, the override still naming B: B's dvs is not
#        reused, and C is refused, with or without the blanket override;
#     8. `build dvs` at C with only the blanket override compiles nothing;
#     9. back at A with no override, `run` rebuilds dvs from A and runs it;
#    10. a stamp that lists a sibling the part is not built from is rebuilt;
#    11. a checkout that moves while its part compiles is stamped with the
#        revision it was at when the build began, so the next run rebuilds;
#    12. gpui, built from three siblings: GuiAssert moving off its pin is
#        not reused but refused, and rebuilt once the override names it; a
#        build that fails half way (the runner linked, the surface tool not)
#        leaves no stamp, so the next run builds both again;
#    13. a sibling the test lock does not pin is staged again when its
#        checkout moves to another commit; an arm staged into another build
#        directory (CT_SCENARIO_BUILD) does not vouch for the default one;
#        and a directory that is not the top of a git checkout (a plain
#        one, or one inside another checkout) is staged for every run, as no
#        stamp can tie a build to it.
#   SCENARIOS_SH=<path> runs the same checks against another copy of the
#   script. Against the one before this check, 57 of them fail, in every case
#   but 9: the dvs built from A runs with DemoVideoScript at B and at C, with
#   or without an override, and nothing in the log names it.
# =============================================================================
set -euo pipefail
# Forget the repository a caller's environment names: under a git hook or
# `git rebase --exec`, GIT_DIR (and its siblings) would point every git
# command below at that repository instead of the scratch ones made here.
# `--local-env-vars` is git's own list of them.
# shellcheck disable=SC2046 # one variable name per word is the point
unset $(git rev-parse --local-env-vars)

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${SCENARIOS_SH:-${here}/scenarios.sh}"
scratch="$(mktemp -d)"
trap '[ -n "${KEEP_SCRATCH:-}" ] || rm -rf "${scratch}"' EXIT

ws="${scratch}/ws"
root="${ws}/ct"
pack="${root}/src/tests/scenarios"
mkdir -p "${root}/ci/test/siblings" "${root}/node_modules/playwright-core" \
	"${pack}/lanes" "${pack}/stages" "${pack}/tests/lint-must-fail" "${scratch}/tools"
cp "${script}" "${root}/ci/test/scenarios.sh"
# It runs itself (`"$0" build <part>`), so a copy given as SCENARIOS_SH needs
# the bit too.
chmod +x "${root}/ci/test/scenarios.sh"
for flavour in electron gpui; do
	printf 'lane: 1\nname: %s\n' "${flavour}" >"${pack}/lanes/${flavour}.lane.yaml"
done
# What `lint` and `lane` use besides the runner: a scenario the linter must
# reject (the stand-in rejects it), and a stage test for `lane` to build.
printf 'name: smuggles code\n' >"${pack}/tests/lint-must-fail/smuggled.yaml"
printf '# a stage test\n' >"${pack}/stages/noop_test.nim"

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

# The GPUI backend's siblings: DemoVideoScript-GuiAssert, which the lock does
# not pin, and GuiAssert: G1 (the pin) and G2.
git init -q "${ws}/DemoVideoScript-GuiAssert"
commit_to "${ws}/DemoVideoScript-GuiAssert" src/demo_video_script_guiassert.nim '# the GPUI backend' >/dev/null
ga_repo="${ws}/GuiAssert"
git init -q "${ga_repo}"
G1="$(commit_to "${ga_repo}" src/guiassert.nim '# GuiAssert G1')"
G2="$(commit_to "${ga_repo}" src/guiassert.nim '# GuiAssert G2')"
ga_at() { git_in "${ga_repo}" checkout -q --detach "$1"; }
ga_at "${G1}"

lock_entry() {
	printf '{ name = "%s", coord_kind = "vcs", url = "https://example.invalid/%s", revision = "%s", integrity = "git-sha1:%s" }' \
		"$1" "$1" "$2" "$2"
}
# write_lock [arm-unpinned]: the test lock; `arm-unpinned` leaves the arm out.
write_lock() {
	local entries=("$(lock_entry DemoVideoScript "${A}")" "$(lock_entry GuiAssert "${G1}")")
	[ "${1:-}" = arm-unpinned ] || entries+=("$(lock_entry DemoVideoScript-Playwright "${P1}")")
	local IFS=,
	printf 'deps = [%s]\n' "${entries[*]}" >"${root}/ci/test/siblings/repro.lock"
}
write_lock

# `nim c ... -o:<out> <src>`: a stand-in program at <out> that appends
# "<the commit <src> names> <its arguments>" to runs.log each time it runs
# (and, as the linter, rejects a scenario under lint-must-fail/). Each
# compile appends "<out> <that commit>" to compiles.log. NIM_FAILS_FOR=<name>
# fails the compile of the program named <name>; NIM_MOVES_DVS_TO=<commit>
# moves DemoVideoScript's checkout to <commit> while a program compiles,
# after its source was read.
compiles="${scratch}/compiles.log"
runs="${scratch}/runs.log"
cat >"${scratch}/tools/nim" <<EOF
#!/usr/bin/env bash
out=""
for a in "\$@"; do case "\$a" in -o:*) out="\${a#-o:}" ;; esac; done
from="\$(sed -n 's/^# built from: //p' "\${!#}" 2>/dev/null | head -n 1)"
echo "\${out} \${from:-?}" >>"${compiles}"
if [ "\$(basename "\${out}")" = "\${NIM_FAILS_FOR:-}" ]; then
	echo "nim: \${out}: Error: a stand-in compile failure" >&2
	exit 1
fi
mkdir -p "\$(dirname "\${out}")"
printf '#!/usr/bin/env bash\necho "%s \$*" >>%q\ncase "\$*" in *lint-must-fail*) exit 2 ;; esac\n' "\${from:-?}" "${runs}" >"\${out}"
chmod +x "\${out}"
if [ -n "\${NIM_MOVES_DVS_TO:-}" ]; then git -C "${dvs_repo}" checkout -q --detach "\${NIM_MOVES_DVS_TO}"; fi
EOF
chmod +x "${scratch}/tools/nim"
export PATH="${scratch}/tools:${PATH}"
unset CT_SCENARIOS_ALLOW_OFF_PIN CT_SCENARIOS_OFF_PIN DVS_SRC DVS_PLAYWRIGHT_ROOT CT_SCENARIO_BUILD \
	CT_NIM_CACHE_ROOT DVS_GUIASSERT_SRC GUIASSERT_SRC NIM_FAILS_FOR NIM_MOVES_DVS_TO

failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}
count() { [ -f "$1" ] && wc -l <"$1" || echo 0; }
# compiled <program>: how many times build/bin/<program> was compiled.
compiled() {
	if [ -f "${compiles}" ]; then grep -c -- "/build/bin/$1 " "${compiles}" || true; else echo 0; fi
}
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
# last_run: the commit the most recently run program was built from.
last_run() { tail -n 1 "${runs}" 2>/dev/null | cut -d' ' -f1; }
# ran_since <count>: the commits the programs run after the first <count>
# runs were built from, each once, space-separated.
ran_since() { tail -n +"$(($1 + 1))" "${runs}" | cut -d' ' -f1 | sort -u | tr '\n' ' '; }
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
	# GIT_DIR naming another repository, as git exports it to a hook, does
	# not answer for the siblings: each is read from its own checkout.
	elsewhere="${scratch}/elsewhere"
	git init -q "${elsewhere}"
	commit_to "${elsewhere}" README 'another repository' >/dev/null
	GIT_DIR="${elsewhere}/.git" try 1g run electron some.yaml
	[ "${rc}" -eq 0 ] || fail "1: run at the pins with GIT_DIR naming another repository exited ${rc}: $(log_of 1g)"
	[ "$(count "${compiles}")" = "${before}" ] || fail "1: GIT_DIR naming another repository made run compile again"
	[ "$(last_run)" = A ] || fail "1: with GIT_DIR set, run ran the dvs built from '$(last_run)', not A"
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
# `lint` and `lane` use the same dvs, and do not run it either.
CT_SCENARIOS_ALLOW_OFF_PIN=1 try 2l lint
[ "${rc}" -eq 3 ] || fail "2: lint with DemoVideoScript at B and the blanket override exited ${rc}, not 3: $(log_of 2l)"
CT_SCENARIOS_ALLOW_OFF_PIN=1 try 2n lane electron
[ "${rc}" -eq 3 ] || fail "2: lane with DemoVideoScript at B and the blanket override exited ${rc}, not 3: $(log_of 2n)"
[ "$(count "${runs}")" = "${runs_before}" ] ||
	fail "2: lint or lane ran the dvs built from '$(last_run)' with DemoVideoScript at B"
[ "$(count "${compiles}")" = "${before}" ] || fail "2: lint or lane compiled what the blanket override does not admit"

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

# 4. The same again, the override listing another sibling as well (and empty
# entries, from stray commas): B's dvs is reused, and the log says what it
# was built from and what admitted it.
before="$(count "${compiles}")"
CT_SCENARIOS_OFF_PIN=", DemoVideoScript-Playwright=${P2},, DemoVideoScript=${B}," try 4 run electron some.yaml
if [ "${rc}" -eq 0 ]; then
	[ "$(count "${compiles}")" = "${before}" ] || fail "4: run rebuilt a dvs built from the checkout as it is"
	[ "$(last_run)" = B ] || fail "4: run ran the dvs built from '$(last_run)', not B"
	says 4 "^scenarios: reusing dvs, built from DemoVideoScript ${B} .*CT_SCENARIOS_OFF_PIN" ||
		fail "4: the log does not name the override beside the reused dvs: $(log_of 4)"
else
	fail "4: run reusing B's dvs exited ${rc}: $(log_of 4)"
fi
# `lint` and `lane` reuse it the same way. (What `lint` does after the
# linter, the desktop bindings' parse check, needs a node that strips types,
# and is not this test's business: its exit status is not checked.)
runs_before="$(count "${runs}")"
dvs_before="$(compiled dvs)"
CT_SCENARIOS_OFF_PIN="DemoVideoScript=${B}" try 4l lint
[ "${rc}" -ne 3 ] || fail "4: lint refused B's dvs: $(log_of 4l)"
says 4l "^scenarios: reusing dvs, built from DemoVideoScript ${B} " ||
	fail "4: lint does not say it reused B's dvs: $(log_of 4l)"
if ! { says 4l "^scenarios: linted 0 scenario\(s\), exit 0" && says 4l "rejected as it must be: smuggled.yaml"; }; then
	fail "4: lint did not run its linter: $(log_of 4l)"
fi
CT_SCENARIOS_OFF_PIN="DemoVideoScript=${B}" try 4n lane electron
[ "${rc}" -eq 0 ] || fail "4: lane reusing B's dvs exited ${rc}: $(log_of 4n)"
[[ "$(tail -n 1 "${runs}")" == "B lane "* ]] || fail "4: lane did not run B's dvs last: $(tail -n 1 "${runs}")"
[ "$(compiled dvs)" = "${dvs_before}" ] || fail "4: lint or lane rebuilt a dvs built from the checkout as it is"
[ "$(ran_since "${runs_before}")" = "B " ] ||
	fail "4: lint and lane ran dvs built from '$(ran_since "${runs_before}")', not B alone"

# 5. B's dvs, with only the blanket override: refused, and not run.
runs_before="$(count "${runs}")"
CT_SCENARIOS_ALLOW_OFF_PIN=1 try 5 run electron some.yaml
[ "${rc}" -eq 3 ] || fail "5: the blanket override admitted B's dvs (exit ${rc}, not 3): $(log_of 5)"
CT_SCENARIOS_ALLOW_OFF_PIN=1 try 5l lint
[ "${rc}" -eq 3 ] || fail "5: lint under the blanket override exited ${rc}, not 3: $(log_of 5l)"
CT_SCENARIOS_ALLOW_OFF_PIN=1 try 5n lane electron
[ "${rc}" -eq 3 ] || fail "5: lane under the blanket override exited ${rc}, not 3: $(log_of 5n)"
[ "$(count "${runs}")" = "${runs_before}" ] || fail "5: B's dvs ran under the blanket override"

# 6. An override naming another commit, or another sibling, admits nothing;
# one that abbreviates the sha, or names no sibling, is malformed.
runs_before="$(count "${runs}")"
CT_SCENARIOS_OFF_PIN="DemoVideoScript=${C}" try 6a run electron some.yaml
[ "${rc}" -eq 3 ] || fail "6: an override naming C admitted DemoVideoScript at B (exit ${rc}, not 3): $(log_of 6a)"
CT_SCENARIOS_OFF_PIN="DemoVideoScript-Playwright=${B}" try 6b run electron some.yaml
[ "${rc}" -eq 3 ] ||
	fail "6: an override naming another sibling admitted DemoVideoScript at B (exit ${rc}, not 3): $(log_of 6b)"
says 6b "CT_SCENARIOS_OFF_PIN=\"DemoVideoScript-Playwright=${B} DemoVideoScript=${B}\"" ||
	fail "6: the refusal suggests an override without the entry the current one has: $(log_of 6b)"
CT_SCENARIOS_OFF_PIN="DemoVideoScript=${B:0:11}" try 6c run electron some.yaml
[ "${rc}" -eq 64 ] || fail "6: an override with an abbreviated sha exited ${rc}, not 64: $(log_of 6c)"
says 6c "DemoVideoScript=${B:0:11}" || fail "6: the refusal does not quote the malformed entry: $(log_of 6c)"
CT_SCENARIOS_OFF_PIN="DemoVideoscript=${B}" try 6d run electron some.yaml
[ "${rc}" -eq 64 ] || fail "6: an override naming no sibling exited ${rc}, not 64: $(log_of 6d)"
says 6d "'DemoVideoscript' is not a sibling" || fail "6: the refusal does not name the misspelt sibling: $(log_of 6d)"
CT_SCENARIOS_OFF_PIN="codetracer.el=${B}" try 6e run electron some.yaml
[ "${rc}" -eq 64 ] || fail "6: an override naming an editor plugin exited ${rc}, not 64: $(log_of 6e)"
says 6e "CT_SCENARIOS_ALLOW_OFF_PIN=1 admits one off its pin" ||
	fail "6: the refusal does not say how an editor plugin is admitted: $(log_of 6e)"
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

# 10. A stamp that lists a sibling dvs is not built from is not dvs's stamp.
printf 'nim-pty %s\n' "${A}" >>"${root}/build/bin/.siblings-dvs"
before="$(count "${compiles}")"
try 10 run electron some.yaml
[ "${rc}" -eq 0 ] || fail "10: run with an extra line in dvs's stamp exited ${rc}: $(log_of 10)"
[ "$(count "${compiles}")" = "$((before + 1))" ] ||
	fail "10: run reused a dvs whose stamp lists a sibling dvs is not built from"
says 10 "lists other siblings than dvs is built from" ||
	fail "10: the log does not say why dvs was rebuilt: $(log_of 10)"

# 11. DemoVideoScript moves to B while dvs compiles from A: the stamp says A,
# and the next run, with the checkout at B, builds B's dvs.
NIM_MOVES_DVS_TO="${B}" try 11a build dvs
[ "${rc}" -eq 0 ] || fail "11: building dvs at the pin exited ${rc}: $(log_of 11a)"
grep -qx "DemoVideoScript ${A}" "${root}/build/bin/.siblings-dvs" ||
	fail "11: dvs compiled from A is stamped '$(tr '\n' ' ' <"${root}/build/bin/.siblings-dvs")'"
CT_SCENARIOS_OFF_PIN="DemoVideoScript=${B}" try 11b run electron some.yaml
[ "${rc}" -eq 0 ] || fail "11: run with DemoVideoScript at B, named, exited ${rc}: $(log_of 11b)"
[ "$(last_run)" = B ] || fail "11: with DemoVideoScript at B, run ran the dvs built from '$(last_run)'"
dvs_at "${A}"

# 12. gpui is built from DemoVideoScript, DemoVideoScript-GuiAssert and
# GuiAssert, into two programs: the runner and the surface tool.
gpui_stamp="${root}/build/bin/.siblings-gpui"
gpui_compiles() { echo "$(($(compiled dvs-guiassert-codetracer) + $(compiled ct-gui-surface)))"; }
if sh_ build gpui >"${scratch}/12-build.log" 2>&1; then
	before="$(gpui_compiles)"
	try 12a run gpui some.yaml
	[ "${rc}" -eq 0 ] || fail "12: run gpui at the pins exited ${rc}: $(log_of 12a)"
	[ "$(gpui_compiles)" = "${before}" ] || fail "12: run gpui at the pins compiled again"
	says 12a "^scenarios: reusing gpui, built from GuiAssert ${G1} " ||
		fail "12: the log does not say gpui was reused, built from GuiAssert ${G1}: $(log_of 12a)"
	# GuiAssert moves off its pin: the runner built from G1 does not run, and
	# G2 is refused until the override names it.
	ga_at "${G2}"
	runs_before="$(count "${runs}")"
	try 12b run gpui some.yaml
	[ "${rc}" -eq 3 ] || fail "12: run gpui with GuiAssert at G2 exited ${rc}, not 3: $(log_of 12b)"
	[ "$(count "${runs}")" = "${runs_before}" ] || fail "12: the gpui runner built from G1 ran with GuiAssert at G2"
	says 12b "gpui was built from GuiAssert ${G1:0:11}" || fail "12: the log does not name the stale runner: $(log_of 12b)"
	says 12b "CT_SCENARIOS_OFF_PIN=\"GuiAssert=${G2}\"" ||
		fail "12: the refusal does not name the override that admits G2: $(log_of 12b)"
	before="$(gpui_compiles)"
	CT_SCENARIOS_OFF_PIN="GuiAssert=${G2}" try 12c run gpui some.yaml
	[ "${rc}" -eq 0 ] || fail "12: run gpui with GuiAssert at G2, named, exited ${rc}: $(log_of 12c)"
	[ "$(gpui_compiles)" = "$((before + 2))" ] || fail "12: run did not rebuild both gpui programs from G2"
	grep -qx "GuiAssert ${G2}" "${gpui_stamp}" || fail "12: the gpui stamp does not name GuiAssert ${G2}"
	# Back at G1, a build that fails half way: the runner is linked from G1,
	# the surface tool fails. No stamp may be left to vouch for that runner
	# as G2's when GuiAssert is back at G2.
	ga_at "${G1}"
	NIM_FAILS_FOR=ct-gui-surface try 12d build gpui
	[ "${rc}" -eq 1 ] || fail "12: the gpui build whose surface tool failed exited ${rc}, not 1: $(log_of 12d)"
	[ ! -e "${gpui_stamp}" ] ||
		fail "12: a gpui build that failed half way left the stamp '$(tr '\n' ' ' <"${gpui_stamp}")'"
	ga_at "${G2}"
	before="$(gpui_compiles)"
	CT_SCENARIOS_OFF_PIN="GuiAssert=${G2}" try 12e run gpui some.yaml
	[ "${rc}" -eq 0 ] || fail "12: run gpui after a failed build exited ${rc}: $(log_of 12e)"
	[ "$(gpui_compiles)" = "$((before + 2))" ] ||
		fail "12: after a build that failed half way, run used a runner linked with GuiAssert at G1"
	ga_at "${G1}"
else
	fail "12: building gpui at the pins failed: $(cat "${scratch}/12-build.log")"
fi

# 13. A sibling the lock does not pin still has its build tied to its
# checkout: the arm, moved to P2, is staged again before the run.
write_lock arm-unpinned
git_in "${arm_repo}" checkout -q --detach "${P2}"
try 13a run electron some.yaml
[ "${rc}" -eq 0 ] || fail "13: run with the arm unpinned at P2 exited ${rc}: $(log_of 13a)"
cmp -s "${arm_repo}/src/main.ts" "${arm_staged}" ||
	fail "13: with the arm's checkout at P2, the run used the arm staged from $(cat "${arm_staged}")"
says 13a "^scenarios: built playwright from DemoVideoScript-Playwright ${P2} " ||
	fail "13: the log does not say the arm was staged from ${P2}: $(log_of 13a)"
# The arm moves back to P1 and is staged into another build directory. That
# does not vouch for the arm in the default one, which is still P2's.
git_in "${arm_repo}" checkout -q --detach "${P1}"
CT_SCENARIO_BUILD="${scratch}/other-build" try 13b run electron some.yaml
[ "${rc}" -eq 0 ] || fail "13: run with CT_SCENARIO_BUILD exited ${rc}: $(log_of 13b)"
cmp -s "${arm_repo}/src/main.ts" "${scratch}/other-build/scenario-arm/src/main.ts" ||
	fail "13: the arm was not staged into CT_SCENARIO_BUILD"
try 13c run electron some.yaml
[ "${rc}" -eq 0 ] || fail "13: run in the default build directory exited ${rc}: $(log_of 13c)"
cmp -s "${arm_repo}/src/main.ts" "${arm_staged}" ||
	fail "13: with the arm's checkout at P1, the run used the default build's arm staged from $(cat "${arm_staged}")"
# A directory that is not a git checkout has no revision to compare: its
# program is built again for every run.
plain="${scratch}/plain-arm"
mkdir -p "${plain}/src"
echo '// plain, first' >"${plain}/src/main.ts"
DVS_PLAYWRIGHT_ROOT="${plain}" try 13d run electron some.yaml
echo '// plain, edited' >"${plain}/src/main.ts"
DVS_PLAYWRIGHT_ROOT="${plain}" try 13e run electron some.yaml
[ "${rc}" -eq 0 ] || fail "13: run with the arm in a plain directory exited ${rc}: $(log_of 13e)"
cmp -s "${plain}/src/main.ts" "${arm_staged}" ||
	fail "13: the run used an arm staged from a plain directory before it was edited"
# Nor has a directory inside another checkout: that checkout's commit says
# nothing of what is in the directory.
host="${scratch}/host"
git init -q "${host}"
commit_to "${host}" arm/src/main.ts '// in another checkout, first' >/dev/null
DVS_PLAYWRIGHT_ROOT="${host}/arm" try 13f run electron some.yaml
echo '// in another checkout, edited' >"${host}/arm/src/main.ts"
DVS_PLAYWRIGHT_ROOT="${host}/arm" try 13g run electron some.yaml
[ "${rc}" -eq 0 ] || fail "13: run with the arm inside another checkout exited ${rc}: $(log_of 13g)"
cmp -s "${host}/arm/src/main.ts" "${arm_staged}" ||
	fail "13: the run used an arm staged from inside another checkout before it was edited"
write_lock

if [ "${failures}" -ne 0 ]; then
	echo "scenarios-build-reuse-test: ${failures} check(s) failed" >&2
	exit 1
fi
echo "scenarios-build-reuse-test: ok"
