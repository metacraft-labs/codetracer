#!/usr/bin/env bash
# =============================================================================
# Contract: `ci/test/scenarios.sh` builds the scenario runner only from the
# sibling revisions the test lock pins, and does not run a program built from
# any other.
#
#   bash ci/test/scenarios-sibling-pin-test.sh
#
# WHY THIS FILE EXISTS
#   A sibling checkout three commits behind its pin built a `dvs` without
#   DemoVideoScript 028ea4f ("leave a traced orphan to its tracer"). That
#   `dvs`'s orphan reaper SIGKILLed rr's replay processes after every seek,
#   so rr scenarios lost their replay at random ("Tracee was killed") for
#   days, and the runs were written off as host noise. `build` had said so,
#   once, as a warning in its log.
#
# WHAT IT DOES
#   Copies the real `scenarios.sh` into a scratch workspace with a test lock
#   that pins a scratch DemoVideoScript git checkout at its first commit, and
#   a `nim` on PATH that writes a stand-in program wherever `-o:` says (the
#   stand-in records that it ran). It then requires:
#     1. at the pin, `build dvs` builds, and records the revision it used;
#     2. one commit off the pin, `build dvs` exits 3 naming the sibling and
#        its pin, and compiles nothing;
#     3. CONTROL: with CT_SCENARIOS_OFF_PIN naming that revision the same
#        build goes ahead (so 2 is the check refusing, not the build
#        failing), and says it is off the pin;
#     4. `run` with that off-pin `dvs` and no override refuses it (exit 3),
#        and the off-pin program does not run;
#     5. back at the pin, `run` rebuilds `dvs` from the pin and runs it,
#        with the lane file's settle and stage limits (a stage given dvs's
#        default 120 s instead of the lane's 300 s failed a first recording);
#     6. CONTROL: an argument after the scenario overrides the lane's limit.
#   And for the editor flavours, whose plugin is loaded, not built (a scratch
#   codetracer.el and codetracer.nvim, two commits each, the lock pinning the
#   first; a stand-in terminal runner that records the plugin it was given):
#     7. at the pin, `run emacs` and `run nvim` run, handed the checked plugin;
#     8. one commit off the pin, `run emacs` exits 3 naming codetracer.el and
#        its pin, and the runner does not run;
#     9. a plugin named by CODETRACER_EL_PLUGIN off the pin is refused too;
#    10. CONTROL: with CT_SCENARIOS_ALLOW_OFF_PIN=1 it runs, with a loud
#        warning (so 8 is the check refusing, not the run failing);
#    11. `lane emacs` refuses the off-pin plugin before it runs anything;
#    12. a test lock that pins no codetracer.el refuses `run emacs`.
#   SCENARIOS_SH=<path> runs the same checks against another copy of the
#   script: against the `scenarios.sh` before this check, the off-pin build
#   of 2 compiles, and nothing records what a build used; against the one
#   before the editor-plugin check, every one of 7 to 12 fails.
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
mkdir -p "${root}/ci/test/siblings" "${root}/node_modules/playwright-core" \
	"${root}/src/tests/scenarios/pack" "${root}/src/tests/scenarios/lanes" "${scratch}/tools"
cp "${script}" "${root}/ci/test/scenarios.sh"
chmod +x "${root}/ci/test/scenarios.sh"
printf 'lane: 1\nname: electron\nsettle-timeout: 15000\nstage-timeout: 300000\n' \
	>"${root}/src/tests/scenarios/lanes/electron.lane.yaml"

git_in() { git -C "$1" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "${@:2}"; }

# The sibling: two commits; the lock pins the first.
dvs_repo="${ws}/DemoVideoScript"
mkdir -p "${dvs_repo}/src"
git init -q "${dvs_repo}"
echo 'echo "dvs"' >"${dvs_repo}/src/dvs.nim"
git_in "${dvs_repo}" add -A
git_in "${dvs_repo}" commit -q -m pinned
pinned="$(git -C "${dvs_repo}" rev-parse HEAD)"
echo '# later work' >>"${dvs_repo}/src/dvs.nim"
git_in "${dvs_repo}" commit -q -am later
later="$(git -C "${dvs_repo}" rev-parse HEAD)"
git_in "${dvs_repo}" checkout -q --detach "${pinned}"

# The desktop arm, at its pin throughout.
arm_repo="${ws}/DemoVideoScript-Playwright"
mkdir -p "${arm_repo}/src"
git init -q "${arm_repo}"
echo '// arm' >"${arm_repo}/src/main.ts"
git_in "${arm_repo}" add -A
git_in "${arm_repo}" commit -q -m arm
arm_pinned="$(git -C "${arm_repo}" rev-parse HEAD)"

# The editor plugins: two commits each; the lock pins the first.
plugin_repo() {
	local repo="${ws}/$1"
	mkdir -p "${repo}"
	git init -q "${repo}"
	echo ";; $1" >"${repo}/plugin"
	git_in "${repo}" add -A
	git_in "${repo}" commit -q -m pinned
	git -C "${repo}" rev-parse HEAD >"${scratch}/$1.pinned"
	echo ";; later" >>"${repo}/plugin"
	git_in "${repo}" commit -q -am later
	git -C "${repo}" rev-parse HEAD >"${scratch}/$1.later"
	git_in "${repo}" checkout -q --detach "$(cat "${scratch}/$1.pinned")"
}
plugin_repo codetracer.el
plugin_repo codetracer.nvim
el_repo="${ws}/codetracer.el"
el_pinned="$(cat "${scratch}/codetracer.el.pinned")"
el_later="$(cat "${scratch}/codetracer.el.later")"
nvim_pinned="$(cat "${scratch}/codetracer.nvim.pinned")"

lock_entry() {
	printf '{ name = "%s", coord_kind = "vcs", url = "https://example.invalid/%s", revision = "%s", integrity = "git-sha1:%s" }' \
		"$1" "$1" "$2" "$2"
}
# write_lock [no-el]: the test lock; `no-el` leaves codetracer.el unpinned.
write_lock() {
	local entries=("$(lock_entry DemoVideoScript "${pinned}")" "$(lock_entry DemoVideoScript-Playwright "${arm_pinned}")")
	[ "${1:-}" = no-el ] || entries+=("$(lock_entry codetracer.el "${el_pinned}")")
	entries+=("$(lock_entry codetracer.nvim "${nvim_pinned}")")
	local IFS=,
	printf 'deps = [%s]\n' "${entries[*]}" >"${root}/ci/test/siblings/repro.lock"
}
write_lock

# `nim c ... -o:<out> <src>`: a stand-in program at <out>, built from the
# source revision; it records each run.
compiles="${scratch}/compiles.log"
runs="${scratch}/runs.log"
cat >"${scratch}/tools/nim" <<EOF
#!/usr/bin/env bash
out=""
for a in "\$@"; do case "\$a" in -o:*) out="\${a#-o:}" ;; esac; done
echo "\$out" >>"${compiles}"
mkdir -p "\$(dirname "\$out")"
printf '#!/usr/bin/env bash\necho "\$0 \$*" >>%q\n' "${runs}" >"\$out"
chmod +x "\$out"
EOF
chmod +x "${scratch}/tools/nim"
export PATH="${scratch}/tools:${PATH}"
unset CT_SCENARIOS_ALLOW_OFF_PIN CT_SCENARIOS_OFF_PIN DVS_SRC DVS_PLAYWRIGHT_ROOT CT_SCENARIO_BUILD \
	CODETRACER_EL_PLUGIN CODETRACER_NVIM_PLUGIN

failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}
count() { [ -f "$1" ] && wc -l <"$1" || echo 0; }
sh_() { (cd "${root}" && bash ci/test/scenarios.sh "$@"); }

# 1. At the pin.
if sh_ build dvs >"${scratch}/1.log" 2>&1; then
	grep -q "DemoVideoScript ${pinned}" "${root}/build/bin/.siblings-dvs" 2>/dev/null ||
		fail "1: the build did not record DemoVideoScript ${pinned:0:11}"
else
	fail "1: building at the pin failed: $(cat "${scratch}/1.log")"
fi

# 2. Off the pin.
git_in "${dvs_repo}" checkout -q --detach "${later}"
before="$(count "${compiles}")"
set +e
sh_ build dvs >"${scratch}/2.log" 2>&1
rc=$?
set -e
[ "${rc}" -eq 3 ] || fail "2: an off-pin build exited ${rc}, not 3"
grep -q "pins DemoVideoScript at ${pinned:0:11}" "${scratch}/2.log" ||
	fail "2: the refusal does not name the sibling and its pin: $(cat "${scratch}/2.log")"
[ "$(count "${compiles}")" = "${before}" ] || fail "2: the off-pin build compiled something"

# 3. CONTROL: the opt-out, naming the revision, builds against the same
# checkout.
if CT_SCENARIOS_OFF_PIN="DemoVideoScript=${later}" sh_ build dvs >"${scratch}/3.log" 2>&1; then
	grep -q "building against .* OFF ITS PIN" "${scratch}/3.log" ||
		fail "3: the opt-out build did not say it is off the pin: $(cat "${scratch}/3.log")"
	grep -q "DemoVideoScript ${later}" "${root}/build/bin/.siblings-dvs" ||
		fail "3: the opt-out build did not record ${later:0:11}"
else
	fail "3: the opt-out build failed: $(cat "${scratch}/3.log")"
fi

# 4. `run` with the off-pin dvs and no opt-out.
before="$(count "${runs}")"
set +e
sh_ run electron some.yaml >"${scratch}/4.log" 2>&1
rc=$?
set -e
[ "${rc}" -eq 3 ] || fail "4: run with a dvs built off the pin exited ${rc}, not 3: $(cat "${scratch}/4.log")"
[ "$(count "${runs}")" = "${before}" ] || fail "4: the off-pin dvs ran"

# 5. Back at the pin, `run` rebuilds and runs.
git_in "${dvs_repo}" checkout -q --detach "${pinned}"
if sh_ run electron some.yaml >"${scratch}/5.log" 2>&1; then
	grep -q "DemoVideoScript ${pinned}" "${root}/build/bin/.siblings-dvs" ||
		fail "5: run did not rebuild dvs from the pin"
	grep -q "/dvs run some.yaml" "${runs}" || fail "5: dvs did not run"
	grep -q -- "--settle-timeout 15000 --stage-timeout 300000" <<<"$(tail -n 1 "${runs}")" ||
		fail "5: run did not pass the lane's limits: $(tail -n 1 "${runs}")"
else
	fail "5: run at the pin failed: $(cat "${scratch}/5.log")"
fi

# 6. CONTROL: a limit given after the scenario comes last, so dvs takes it.
if sh_ run electron some.yaml --stage-timeout 1000 >"${scratch}/6.log" 2>&1; then
	grep -q -- "--stage-timeout 300000 --stage-timeout 1000$" <<<"$(tail -n 1 "${runs}")" ||
		fail "6: the caller's limit does not come after the lane's: $(tail -n 1 "${runs}")"
else
	fail "6: run with a limit failed: $(cat "${scratch}/6.log")"
fi

# The editor flavours run the terminal runner. It is built here from scratch
# checkouts of its siblings (DemoVideoScript at its pin, the others pinned by
# no lock here), so `run` uses it as it is: a program is reused only while
# each sibling is at the revision it was built from. The stand-in nim's
# program is then replaced by one that records the plugin each run was
# handed.
for sibling in DemoVideoScript-TermAssert TermAssert TermAssertClient nim-libvterm nim-pty; do
	mkdir -p "${ws}/${sibling}/src"
	git init -q "${ws}/${sibling}"
	echo "# ${sibling}" >"${ws}/${sibling}/src/demo_video_script_termassert.nim"
	git_in "${ws}/${sibling}" add -A
	git_in "${ws}/${sibling}" commit -q -m "${sibling}"
done
sh_ build terminal >"${scratch}/terminal.log" 2>&1 ||
	fail "the terminal runner did not build: $(cat "${scratch}/terminal.log")"
editor_runs="${scratch}/editor-runs.log"
# shellcheck disable=SC2016 # the stand-in expands them when it runs
printf '#!/usr/bin/env bash\necho "$1 el=${CODETRACER_EL_PLUGIN:-} nvim=${CODETRACER_NVIM_PLUGIN:-}" >>%q\n' \
	"${editor_runs}" >"${root}/build/bin/dvs-termassert-codetracer"
chmod +x "${root}/build/bin/dvs-termassert-codetracer"
for ed in emacs nvim; do
	printf 'lane: 1\nname: %s\napplicable:\n  - some.yaml\n' "${ed}" >"${root}/src/tests/scenarios/lanes/${ed}.lane.yaml"
done

# 7. At the pins, both editors run, handed the checkout that was checked.
before="$(count "${editor_runs}")"
if sh_ run emacs some.yaml >"${scratch}/7e.log" 2>&1 && sh_ run nvim some.yaml >"${scratch}/7n.log" 2>&1; then
	[ "$(count "${editor_runs}")" = "$((before + 2))" ] || fail "7: the editor runs did not run the runner"
	grep -q "^run el=${el_repo} " "${editor_runs}" ||
		fail "7: run emacs was not handed ${el_repo}: $(cat "${editor_runs}")"
	grep -q "nvim=${ws}/codetracer.nvim$" "${editor_runs}" ||
		fail "7: run nvim was not handed ${ws}/codetracer.nvim: $(cat "${editor_runs}")"
else
	fail "7: a run at the plugins' pins failed: $(cat "${scratch}/7e.log" "${scratch}/7n.log" 2>/dev/null)"
fi

# 8. The plugin one commit off its pin.
git_in "${el_repo}" checkout -q --detach "${el_later}"
before="$(count "${editor_runs}")"
set +e
sh_ run emacs some.yaml >"${scratch}/8.log" 2>&1
rc=$?
set -e
[ "${rc}" -eq 3 ] || fail "8: run emacs with an off-pin codetracer.el exited ${rc}, not 3"
grep -q "pins codetracer.el at ${el_pinned:0:11}" "${scratch}/8.log" ||
	fail "8: the refusal does not name codetracer.el and its pin: $(cat "${scratch}/8.log")"
[ "$(count "${editor_runs}")" = "${before}" ] || fail "8: the runner ran with the off-pin plugin"

# 9. An off-pin plugin named by the variable, with the sibling at the pin.
other="${scratch}/other-el"
git clone -q "${el_repo}" "${other}"
git_in "${el_repo}" checkout -q --detach "${el_pinned}"
before="$(count "${editor_runs}")"
set +e
CODETRACER_EL_PLUGIN="${other}" sh_ run emacs some.yaml >"${scratch}/9.log" 2>&1
rc=$?
set -e
[ "${rc}" -eq 3 ] || fail "9: an off-pin CODETRACER_EL_PLUGIN exited ${rc}, not 3"
[ "$(count "${editor_runs}")" = "${before}" ] || fail "9: the runner ran with the off-pin plugin the variable named"

# 10. CONTROL: the opt-out runs the same off-pin plugin, and says so loudly.
if CT_SCENARIOS_ALLOW_OFF_PIN=1 CODETRACER_EL_PLUGIN="${other}" sh_ run emacs some.yaml >"${scratch}/10.log" 2>&1; then
	grep -q "WARNING: the emacs flavour runs codetracer.el OFF ITS PIN" "${scratch}/10.log" ||
		fail "10: the opt-out run did not warn: $(cat "${scratch}/10.log")"
	grep -q "^run el=${other} " <<<"$(tail -n 1 "${editor_runs}")" ||
		fail "10: the opt-out run was not handed ${other}: $(tail -n 1 "${editor_runs}")"
else
	fail "10: the opt-out run failed: $(cat "${scratch}/10.log")"
fi

# 11. The lane refuses the off-pin plugin before it runs anything.
git_in "${el_repo}" checkout -q --detach "${el_later}"
before="$(count "${editor_runs}")"
set +e
sh_ lane emacs >"${scratch}/11.log" 2>&1
rc=$?
set -e
[ "${rc}" -eq 3 ] || fail "11: lane emacs with an off-pin codetracer.el exited ${rc}, not 3: $(cat "${scratch}/11.log")"
[ "$(count "${editor_runs}")" = "${before}" ] || fail "11: the lane ran with the off-pin plugin"
git_in "${el_repo}" checkout -q --detach "${el_pinned}"

# 12. A lock that pins no codetracer.el.
write_lock no-el
before="$(count "${editor_runs}")"
set +e
sh_ run emacs some.yaml >"${scratch}/12.log" 2>&1
rc=$?
set -e
[ "${rc}" -eq 3 ] || fail "12: run emacs under a lock that pins no codetracer.el exited ${rc}, not 3"
grep -q "pins no codetracer.el" "${scratch}/12.log" ||
	fail "12: the refusal does not say the lock pins no codetracer.el: $(cat "${scratch}/12.log")"
[ "$(count "${editor_runs}")" = "${before}" ] || fail "12: the runner ran with an unpinned plugin"
write_lock

if [ "${failures}" -ne 0 ]; then
	echo "scenarios-sibling-pin-test: ${failures} check(s) failed" >&2
	exit 1
fi
echo "scenarios-sibling-pin-test: ok"
