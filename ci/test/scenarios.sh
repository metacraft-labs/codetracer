#!/usr/bin/env bash
# ci/test/scenarios.sh — CodeTracer's scenario pack: build its tools, lint its
# scenarios, run its lanes.
#
#   ci/test/scenarios.sh build [part…]      the runner and the bindings' programs
#   ci/test/scenarios.sh lint               the scenario linter over every scenario
#   ci/test/scenarios.sh lane <flavour>     one lane: terminal | gpui | zgui | electron | firefox
#                                           (SCENARIO_LANE_SHARD=i/n: one shard of it)
#   ci/test/scenarios.sh run <flavour> <scenario.yaml> [dvs run args…]
#                                           (flavours also nvim, emacs: the terminal
#                                           backend over Neovim + codetracer.nvim /
#                                           Emacs + codetracer.el, ../codetracer.nvim
#                                           and ../codetracer.el, at the test lock's pins)
#   ci/test/scenarios.sh binding-test       the bindings' own tests (bindings/*/*.test.ts)
#   ci/test/scenarios.sh stage-test         the stage tool's own tests (stages/*_test.nim)
#   ci/test/scenarios.sh gui-binding-test   the GPUI binding's own tests (bindings/guiassert/*_test.nim)
#   ci/test/scenarios.sh term-binding-test  the terminal bindings' own tests (bindings/termassert/*_test.nim)
#
# The pack, its scenarios and its lanes are under src/tests/scenarios
# (README.md there). The general-purpose runner and backends are siblings of
# this checkout, at the revisions the TEST lock pins: ci/test/siblings/repro.lock,
# a project of its own nested here (its repro.nim says why it is separate from
# the product's repro.lock). CI clones them from it. `build` refuses a sibling
# checkout at another revision. `run`, `lane` and `lint` rebuild a program
# unless every sibling is still at the revision it was built from, and print
# what each program they reuse was built from. To build against a sibling at
# another revision on purpose, name that revision:
# CT_SCENARIOS_OFF_PIN="DemoVideoScript=<full sha>" (one entry per sibling).
#
#   ../DemoVideoScript               the format, the linter and the one runner
#   ../DemoVideoScript-TermAssert    the terminal backend (over ../TermAssert)
#   ../DemoVideoScript-GuiAssert     the vision backend (over ../GuiAssert)
#   ../DemoVideoScript-Playwright    the desktop arm (Playwright, TypeScript)
#
# Recordings of runs go under build/scenario-runs/<scenario>/<backend>/<run-id>/
# (kept on failure; `--record always` keeps passing ones too). The lane prints
# the directory of every failed run; CI uploads them (the codetracer workflow's
# scenario jobs). How to read one: .agents/codebase-insights.txt, "Scenario
# run recordings".
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${root}"
ws="$(cd "${root}/.." && pwd)"
S=src/tests/scenarios
bin="${root}/build/bin"
nimcache="${CT_NIM_CACHE_ROOT:-${root}/build/nimcache}"
build_dir="${CT_SCENARIO_BUILD:-${root}/build}"

dvs_src="${DVS_SRC:-${ws}/DemoVideoScript/src}"
dta_src="${DVS_TERMASSERT_SRC:-${ws}/DemoVideoScript-TermAssert/src}"
ta_src="${TERM_ASSERT_SRC:-${ws}/TermAssert/src}"
dga_src="${DVS_GUIASSERT_SRC:-${ws}/DemoVideoScript-GuiAssert/src}"
ga_src="${GUIASSERT_SRC:-${ws}/GuiAssert/src}"
dpw_root="${DVS_PLAYWRIGHT_ROOT:-${ws}/DemoVideoScript-Playwright}"

require() {
	local what="$1" path="$2"
	if [ ! -e "${path}" ]; then
		echo "scenarios: ${what} is missing at ${path}" >&2
		echo "  (a sibling checkout at the revision ci/test/siblings/repro.lock pins)" >&2
		exit 2
	fi
}

# A sibling a program is built from must be the revision the test lock pins.
# A sibling checkout three commits behind its pin built a `dvs` whose orphan
# reaper killed rr's replay processes (DemoVideoScript 028ea4f, "leave a
# traced orphan to its tracer"), and every rr scenario that seeks lost its
# replay at random -- while the only sign was a warning in the build log. So
# a build refuses an off-pin sibling, and a program records the revisions it
# was built from (a stamp beside it, stamp_of), which `run`, `lane` and
# `lint` check before using it (built_on_pin).
#
# To build against a sibling's work in progress on purpose, name the exact
# revision of that sibling:
#
#   CT_SCENARIOS_OFF_PIN="DemoVideoScript=<full sha> [<sibling>=<full sha>…]"
#
# (entries separated by spaces or commas). It admits that one revision of that
# one sibling, and the run log names it beside every part built or reused
# under it. CT_SCENARIOS_ALLOW_OFF_PIN=1 used to admit every revision of every
# sibling at once: a local A/B that pointed DemoVideoScript at another commit
# ran a `dvs` built from the pin, and the only off-pin warning in its log was
# about another sibling. It no longer admits a sibling a program is built
# from. It still admits an editor plugin (require_editor_plugin), which is
# loaded, not built, and announced in a box on every run.
test_lock="${root}/ci/test/siblings/repro.lock"
off_pin_allowed() { [ "${CT_SCENARIOS_ALLOW_OFF_PIN:-}" = 1 ]; }

# The entries of CT_SCENARIOS_OFF_PIN (read_off_pin_entries, once the
# siblings are known), each "<sibling>=<full sha>".
off_pin_entries=()

# off_pin_named <name> <rev>: CT_SCENARIOS_OFF_PIN names <rev> of <name>.
off_pin_named() {
	local entry
	for entry in ${off_pin_entries[@]+"${off_pin_entries[@]}"}; do
		[ "${entry}" != "$1=$2" ] || return 0
	done
	return 1
}

# off_pin_with <name> <rev>: a CT_SCENARIOS_OFF_PIN that admits <rev> of
# <name>: the current one's entries for every other sibling, and <rev> in
# place of any it has for <name>. A refusal suggests it, so that following
# the suggestion does not drop what the override already admitted.
off_pin_with() {
	local entry kept=()
	for entry in ${off_pin_entries[@]+"${off_pin_entries[@]}"}; do
		[ "${entry%%=*}" = "$1" ] || kept+=("${entry}")
	done
	kept+=("$1=$2")
	echo "${kept[*]}"
}

# pin_of <name>: the revision the test lock pins <name> at; empty when it
# pins none.
pin_of() {
	[ -f "${test_lock}" ] || return 0
	grep -o "name = \"$1\", coord_kind = \"vcs\", url = \"[^\"]*\", revision = \"[0-9a-f]*\"" "${test_lock}" |
		sed 's/.*revision = "//; s/"$//' | head -n 1 || true
}

# head_of <dir>: the commit checked out at <dir>; "unknown" when <dir> is not
# the top of a git checkout, or nothing is committed there. Only the top
# counts: a directory inside another checkout (a sibling copied into a
# subdirectory of one) would report that checkout's commit, which says
# nothing of what is in the directory. And git is asked about <dir> alone:
# GIT_DIR and the other variables git exports to a hook name a repository,
# which would otherwise answer for every sibling. (`--local-env-vars` is
# git's own list of them; `rev-parse HEAD` alone prints "HEAD" where nothing
# is committed, hence `--verify`.)
head_of() {
	(
		# shellcheck disable=SC2046 # one variable name per word is the point
		unset $(git rev-parse --local-env-vars)
		[ "$(git -C "$1" rev-parse --is-inside-work-tree --show-prefix 2>/dev/null)" = true ] &&
			git -C "$1" rev-parse --verify -q 'HEAD^{commit}'
	) || echo unknown
}

# pin_admits <name> <rev>: a program may be built from, and run from, <rev> of
# <name>: the test lock pins <name> there, or pins no <name>, or
# CT_SCENARIOS_OFF_PIN names <rev> of <name>.
pin_admits() {
	local pinned
	pinned="$(pin_of "$1")"
	[ -z "${pinned}" ] || [ "$2" = "${pinned}" ] || off_pin_named "$1" "$2"
}

# pin_note <name> <rev>: how <rev> of <name> stands to the test lock, for the
# run log.
pin_note() {
	local pinned
	pinned="$(pin_of "$1")"
	if [ -z "${pinned}" ]; then
		echo "(the test lock pins none)"
	elif [ "$2" = "${pinned}" ]; then
		echo "(the test lock's pin)"
	elif off_pin_named "$1" "$2"; then
		echo "OFF ITS PIN (the test lock pins ${pinned:0:11}), admitted by CT_SCENARIOS_OFF_PIN=\"$1=$2\""
	else
		echo "OFF ITS PIN (the test lock pins ${pinned:0:11})"
	fi
}

# refuse_off_pin <name> <dir> <rev> <to do>: stop (exit 3), as <dir> is at
# <rev>, which pin_admits refused, and say how to move it to the pin or to
# <to do> that revision on purpose.
refuse_off_pin() {
	local name="$1" dir="$2" rev="$3" pinned
	pinned="$(pin_of "${name}")"
	if [ "${rev}" = unknown ]; then
		echo "scenarios: ${dir} is not a git checkout, so it cannot be held to the test lock's pin of ${name} (ci/test/siblings/repro.lock: ${pinned:0:11})" >&2
		echo "  put a checkout of ${name} at ${pinned} there" >&2
		exit 3
	fi
	echo "scenarios: ${dir} is at ${rev:0:11}, but the test lock (ci/test/siblings/repro.lock) pins ${name} at ${pinned:0:11}" >&2
	echo "  check it out at the pin (git -C ${dir} checkout --detach ${pinned}), or, to $4 that revision on purpose, set" >&2
	echo "  CT_SCENARIOS_OFF_PIN=\"$(off_pin_with "${name}" "${rev}")\"" >&2
	if off_pin_allowed; then
		echo "  (CT_SCENARIOS_ALLOW_OFF_PIN=1 admits no sibling a program is built from: it admitted every revision of all of them at once)" >&2
	fi
	exit 3
}

# require_on_pin <name> <dir> [<rev>]: refuse a sibling checkout off its pin,
# unless CT_SCENARIOS_OFF_PIN names the revision it is at (<rev>, when the
# caller has read it already).
require_on_pin() {
	local name="$1" dir="$2" head="${3:-}" pinned
	[ -n "${head}" ] || head="$(head_of "${dir}")"
	pin_admits "${name}" "${head}" || refuse_off_pin "${name}" "${dir}" "${head}" "build against"
	pinned="$(pin_of "${name}")"
	if [ -n "${pinned}" ] && [ "${head}" != "${pinned}" ]; then
		echo "scenarios: building against ${dir} at ${head:0:11}, $(pin_note "${name}" "${head}")" >&2
	fi
}

# The plugin an editor flavour loads into the editor: "<name> <dir>". It is
# not built, so no stamp records it, and the binding loads whatever checkout
# it finds (`CODETRACER_NVIM_PLUGIN` / `CODETRACER_EL_PLUGIN`, else the
# sibling). What a scenario checks is what the plugin draws: codetracer.el
# `b5e04d6` moved Emacs's debugger controls to the right edge, and
# editor-hosted/debugger-controls.yaml checks where they are.
editor_plugin_of() {
	case "$1" in
	nvim) echo "codetracer.nvim ${CODETRACER_NVIM_PLUGIN:-${ws}/codetracer.nvim}" ;;
	emacs) echo "codetracer.el ${CODETRACER_EL_PLUGIN:-${ws}/codetracer.el}" ;;
	esac
}

# require_editor_plugin <flavour>: refuse an editor flavour's plugin off the
# revision the test lock pins, and hand the binding the checkout that was
# checked. A lock that pins no plugin refuses too: the check must not pass
# by having nothing to compare against.
require_editor_plugin() {
	local name="" dir="" pinned head
	read -r name dir < <(editor_plugin_of "$1") || true
	[ -n "${name}" ] || return 0
	require "${name}" "${dir}"
	pinned="$(pin_of "${name}")"
	if [ -z "${pinned}" ]; then
		echo "scenarios: the test lock (ci/test/siblings/repro.lock) pins no ${name}, so the $1 flavour cannot tell which plugin it runs" >&2
		exit 3
	fi
	head="$(head_of "${dir}")"
	if [ "${head}" != "${pinned}" ]; then
		if ! off_pin_allowed; then
			echo "scenarios: ${dir} is at ${head:0:11}, but the test lock (ci/test/siblings/repro.lock) pins ${name} at ${pinned:0:11}" >&2
			echo "  check it out at the pin (git -C ${dir} checkout --detach ${pinned}), or set CT_SCENARIOS_ALLOW_OFF_PIN=1 to run against it on purpose" >&2
			exit 3
		fi
		{
			echo "scenarios: ================================================================"
			echo "scenarios: WARNING: the $1 flavour runs ${name} OFF ITS PIN"
			echo "scenarios:   checkout:  ${dir} at ${head:0:11}"
			echo "scenarios:   test lock: ${name} at ${pinned:0:11}"
			echo "scenarios:   (CT_SCENARIOS_ALLOW_OFF_PIN=1). These runs do not show the pinned plugin."
			echo "scenarios: ================================================================"
		} >&2
	fi
	case "$1" in
	nvim) export CODETRACER_NVIM_PLUGIN="${dir}" ;;
	emacs) export CODETRACER_EL_PLUGIN="${dir}" ;;
	esac
}

# Every part `build` builds, in the order it builds them by default.
all_parts=(dvs stage terminal gpui zgui playwright)

# The siblings each part is built from: "<name> <dir>" pairs.
siblings_of() {
	case "$1" in
	dvs) echo "DemoVideoScript $(dirname "${dvs_src}")" ;;
	terminal)
		echo "DemoVideoScript $(dirname "${dvs_src}")"
		echo "DemoVideoScript-TermAssert $(dirname "${dta_src}")"
		echo "TermAssert $(dirname "${ta_src}")"
		echo "TermAssertClient ${ws}/TermAssertClient"
		echo "nim-libvterm ${ws}/nim-libvterm"
		echo "nim-pty ${ws}/nim-pty"
		;;
	gpui | zgui)
		echo "DemoVideoScript $(dirname "${dvs_src}")"
		echo "DemoVideoScript-GuiAssert $(dirname "${dga_src}")"
		echo "GuiAssert $(dirname "${ga_src}")"
		;;
	playwright) echo "DemoVideoScript-Playwright ${dpw_root}" ;;
	esac
}

# sibling_names: every sibling a part is built from, once each.
sibling_names() {
	local part
	for part in "${all_parts[@]}"; do siblings_of "${part}"; done | awk '$1 != "" && !seen[$1]++ { print $1 }'
}

# read_off_pin_entries: CT_SCENARIOS_OFF_PIN into off_pin_entries. Entries
# are separated by spaces or commas; empty ones (a doubled or trailing
# comma) are dropped. Anything else that is not "<sibling>=<full sha>"
# stops the script before it does any work (exit 64): an abbreviated sha is
# not matched as a prefix, so an entry admits one commit and no other; and
# a name that is no sibling's (misspelt, or an editor plugin's) would admit
# nothing while it looked as if it did.
read_off_pin_entries() {
	local entry entries=() known
	known=" $(sibling_names | tr '\n' ' ')"
	IFS=$', \t\n' read -r -d '' -a entries <<<"${CT_SCENARIOS_OFF_PIN:-}" || true
	for entry in ${entries[@]+"${entries[@]}"}; do
		[ -n "${entry}" ] || continue
		if ! [[ ${entry} =~ ^([A-Za-z0-9._-]+)=([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
			echo "scenarios: CT_SCENARIOS_OFF_PIN: '${entry}' is not <sibling>=<full commit sha>" >&2
			exit 64
		fi
		if [[ ${known} != *" ${BASH_REMATCH[1]} "* ]]; then
			echo "scenarios: CT_SCENARIOS_OFF_PIN: '${BASH_REMATCH[1]}' is not a sibling a scenario program is built from:${known% }" >&2
			echo "  (an editor plugin is loaded, not built: CT_SCENARIOS_ALLOW_OFF_PIN=1 admits one off its pin)" >&2
			exit 64
		fi
		off_pin_entries+=("${entry}")
	done
}

# check_siblings <part>: refuse to build <part> from an off-pin sibling that
# CT_SCENARIOS_OFF_PIN does not name.
check_siblings() {
	local name dir
	while read -r name dir; do
		[ -n "${name}" ] && require_on_pin "${name}" "${dir}"
	done < <(siblings_of "$1")
}

# revisions_of <part>: "<name> <revision>" for each sibling <part> is built
# from, at the revision its checkout is at now ("unknown" for a directory
# that is not a git checkout).
revisions_of() {
	local name dir
	while read -r name dir; do
		if [ -n "${name}" ]; then echo "${name} $(head_of "${dir}")"; fi
	done < <(siblings_of "$1")
}

# report_revisions <prefix> <stamp>: a line in the run log for each revision
# <stamp> records, "scenarios: <prefix> <name> <revision> <its standing>", so
# that a reader can tell what a run ran.
report_revisions() {
	local name rev
	while read -r name rev; do
		echo "scenarios: $1 ${name} ${rev} $(pin_note "${name}" "${rev}")" >&2
	done <"$2"
}

# stamp_of <part>: where <part>'s stamp is kept: beside its output. The arm
# is staged under the build directory (CT_SCENARIO_BUILD), so one stamp for
# every build directory would vouch for an arm staged into another.
stamp_of() {
	case "$1" in
	playwright) echo "${build_dir}/scenario-arm/.siblings-playwright" ;;
	*) echo "${bin}/.siblings-$1" ;;
	esac
}

# begin_build <part>: what a build of <part> does before it compiles. It
# reads the revision of each sibling once, refuses one pin_admits does not,
# and keeps them in building_from for stamp_siblings: read before the
# compiler reads a source, so that a checkout which moves during the build
# is caught by the next run, not stamped as what was built. And it removes
# <part>'s stamp, so that a build which fails half way (gpui links two
# programs) leaves no stamp to vouch for what it replaced: the next run
# builds <part> again.
building_from=""
begin_build() {
	local name dir rev
	building_from=""
	while read -r name dir; do
		[ -n "${name}" ] || continue
		rev="$(head_of "${dir}")"
		require_on_pin "${name}" "${dir}" "${rev}"
		building_from+="${name} ${rev}"$'\n'
	done < <(siblings_of "$1")
	rm -f "$(stamp_of "$1")"
}

# stamp_siblings <part>: record the revisions <part> was just built from (as
# begin_build read them), and name them in the run log. The stamp is written
# whole or not at all.
stamp_siblings() {
	local stamp
	stamp="$(stamp_of "$1")"
	mkdir -p "$(dirname "${stamp}")"
	printf '%s' "${building_from}" >"${stamp}.new"
	mv -f "${stamp}.new" "${stamp}"
	report_revisions "built $1 from" "${stamp}"
}

# output_of <part>: what building <part> makes.
output_of() {
	case "$1" in
	dvs) echo "${bin}/dvs" ;;
	terminal) echo "${bin}/dvs-termassert-codetracer" ;;
	gpui) echo "${bin}/dvs-guiassert-codetracer" ;;
	zgui) echo "${bin}/dvs-guiassert-codetracer-zgui" ;;
	playwright) echo "${build_dir}/scenario-arm/src/main.ts" ;;
	esac
}

# built_on_pin <part>: <part>'s program can be run as it is. It was built (its
# output and its stamp exist) from the revisions its siblings' checkouts are
# at now, and pin_admits each of them; what it was built from goes to the run
# log. A program built from any other revision of a sibling is rebuilt,
# whatever the overrides say: a local A/B that pointed DemoVideoScript at
# another commit ran a `dvs` built from the pin, because the stamp was
# compared with the pin alone (and with nothing at all under
# CT_SCENARIOS_ALLOW_OFF_PIN=1). A sibling directory that is not a git
# checkout has no revision to compare, so its program is always rebuilt. A
# current program built from a revision nothing admits is refused, as its
# build would be.
built_on_pin() {
	local part="$1" stamp name dir head stamped stale=""
	stamp="$(stamp_of "${part}")"
	[ -e "$(output_of "${part}")" ] && [ -f "${stamp}" ] || return 1
	while read -r name dir; do
		head="$(head_of "${dir}")"
		stamped="$(awk -v name="${name}" '$1 == name { print $2; exit }' "${stamp}")"
		if [ "${head}" = unknown ]; then
			echo "scenarios: ${dir} is not a git checkout, so nothing ties ${part} to it as it is now: rebuilding ${part}" >&2
			stale=1
		elif [ -z "${stamped}" ]; then
			echo "scenarios: ${stamp} does not say which ${name} ${part} was built from: rebuilding it" >&2
			stale=1
		elif [ "${stamped}" != "${head}" ]; then
			echo "scenarios: ${part} was built from ${name} ${stamped:0:11}, and ${dir} is at ${head:0:11} now: rebuilding it" >&2
			stale=1
		fi
	done < <(siblings_of "${part}")
	if [ -z "${stale}" ] && [ "$(<"${stamp}")" != "$(revisions_of "${part}")" ]; then
		echo "scenarios: ${stamp} lists other siblings than ${part} is built from: rebuilding it" >&2
		stale=1
	fi
	[ -z "${stale}" ] || return 1
	while read -r name dir; do
		head="$(head_of "${dir}")"
		pin_admits "${name}" "${head}" || refuse_off_pin "${name}" "${dir}" "${head}" "run a program built from"
	done < <(siblings_of "${part}")
	report_revisions "reusing ${part}, built from" "${stamp}"
}

# parts_of <flavour>: the parts a flavour's runs use.
parts_of() {
	case "$1" in
	terminal | nvim | emacs) echo "terminal" ;;
	gpui) echo "gpui" ;;
	zgui) echo "zgui" ;;
	electron | firefox) echo "dvs playwright" ;;
	esac
}

# ensure_built <flavour>: every part the flavour uses, built from the
# revisions its siblings are at now (built_on_pin), or built again.
ensure_built() {
	local part
	for part in $(parts_of "$1"); do
		built_on_pin "${part}" || "$0" build "${part}"
	done
}

# Optimised, with assertions and runtime checks kept on by name (a tool's or
# a binding's `assert` must still fail it): the GPUI binding derives a
# surface from every capture, and unoptimised its pixel loops were most of a
# run's time (a call-trace scenario's surfaces 202 s of pixel work against
# 23 s optimised, the same captures).
nim_common=(--hints:off --warnings:off --threads:on -d:release --assertions:on --checks:on
	--path:src/frontend/viewmodel)

build_dvs() {
	require "DemoVideoScript" "${dvs_src}/dvs.nim"
	begin_build dvs
	mkdir -p "${bin}"
	nim c --hints:off --path:"${dvs_src}" -d:release \
		--nimcache:"${nimcache}/scenario-dvs" -o:"${bin}/dvs" "${dvs_src}/dvs.nim"
	stamp_siblings dvs
}

build_stage() {
	nim c "${nim_common[@]}" --nimcache:"${nimcache}/scenario-stage" \
		-o:"${bin}/ct-scenario-stage" "${S}/stages/ct_scenario_stage.nim"
}

build_terminal() {
	require "DemoVideoScript-TermAssert" "${dta_src}/demo_video_script_termassert.nim"
	begin_build terminal
	nim c "${nim_common[@]}" --path:"${ta_src}" --path:../TermAssertClient/src \
		--path:../nim-libvterm/src --path:../nim-pty/src --path:"${dvs_src}" --path:"${dta_src}" \
		--nimcache:"${nimcache}/scenario-termassert" \
		-o:"${bin}/dvs-termassert-codetracer" "${S}/bindings/termassert/dvs_termassert_codetracer.nim"
	stamp_siblings terminal
}

build_gpui() {
	require "DemoVideoScript-GuiAssert" "${dga_src}/demo_video_script_guiassert.nim"
	begin_build gpui
	nim c "${nim_common[@]}" --path:"${ga_src}" --path:"${dvs_src}" --path:"${dga_src}" \
		--nimcache:"${nimcache}/scenario-guiassert" \
		-o:"${bin}/dvs-guiassert-codetracer" "${S}/bindings/guiassert/dvs_guiassert_codetracer.nim"
	# what the binding reads off saved frames (a run's stills), for working on it
	nim c "${nim_common[@]}" --path:"${ga_src}" --path:"${dvs_src}" --path:"${dga_src}" \
		--nimcache:"${nimcache}/scenario-guiassert-surface" \
		-o:"${bin}/ct-gui-surface" "${S}/bindings/guiassert/ct_gui_surface.nim"
	stamp_siblings gpui
}

build_zgui() {
	# The zgui window (`codetracer-zgui`, `just build-zgui`), read by the same
	# GuiAssert backend as the GPUI window, with the zgui binding.
	require "DemoVideoScript-GuiAssert" "${dga_src}/demo_video_script_guiassert.nim"
	begin_build zgui
	nim c "${nim_common[@]}" --path:"${ga_src}" --path:"${dvs_src}" --path:"${dga_src}" \
		--nimcache:"${nimcache}/scenario-guiassert-zgui" \
		-o:"${bin}/dvs-guiassert-codetracer-zgui" "${S}/bindings/guiassert/dvs_guiassert_codetracer_zgui.nim"
	stamp_siblings zgui
}

build_playwright() {
	require "DemoVideoScript-Playwright" "${dpw_root}/src/main.ts"
	begin_build playwright
	# Playwright is the repository's own (node_modules, from the dev shell):
	# the binding imports it from there, and the arm is staged beside a link
	# to the same copy, so both drive one Playwright.
	local pw="${root}/node_modules/playwright-core"
	require "playwright-core (node_modules, from the dev shell)" "${pw}"
	mkdir -p "${build_dir}/scenario-arm/node_modules"
	ln -sfn "${pw}" "${build_dir}/scenario-arm/node_modules/playwright-core"
	rm -rf "${build_dir}/scenario-arm/src"
	cp -r "${dpw_root}/src" "${build_dir}/scenario-arm/src"
	printf '{ "type": "module", "private": true }\n' >"${build_dir}/scenario-arm/package.json"
	stamp_siblings playwright
}

backend_of() {
	case "$1" in
	terminal) echo "termassert" ;;
	nvim | emacs) echo "termassert-$1" ;;
	gpui | zgui) echo "guiassert" ;;
	electron | firefox) echo "cmd:node ${build_dir}/scenario-arm/src/main.ts --binding ${root}/${S}/bindings/playwright/codetracer-binding.ts" ;;
	*)
		echo "scenarios: unknown flavour '$1' (terminal, nvim, emacs, gpui, zgui, electron, firefox)" >&2
		exit 64
		;;
	esac
}

runner_of() {
	case "$1" in
	terminal | nvim | emacs) echo "${bin}/dvs-termassert-codetracer" ;;
	gpui) echo "${bin}/dvs-guiassert-codetracer" ;;
	zgui) echo "${bin}/dvs-guiassert-codetracer-zgui" ;;
	electron | firefox) echo "${bin}/dvs" ;;
	esac
}

# browser_of <flavour>: the flavour's browser, for a scenario served to one
# (`deployment: web`). The firefox flavour is the electron flavour's arm and
# binding with the hosted page opened in Firefox (CT_SCENARIO_BROWSER, read
# by the binding); its lane lists the scenarios that serve a page.
browser_of() {
	case "$1" in
	firefox)
		local engines="${PLAYWRIGHT_BROWSERS_PATH:-${HOME}/.cache/ms-playwright}"
		if ! compgen -G "${engines}/firefox-*" >/dev/null; then
			echo "scenarios: the firefox flavour needs Playwright's Firefox, and ${engines} has none" >&2
			exit 1
		fi
		export CT_SCENARIO_BROWSER=firefox
		;;
	esac
}

read_off_pin_entries

case "${1:-}" in
build)
	# `build [dvs stage terminal gpui zgui playwright]`: all, or the named parts.
	shift
	parts=("$@")
	[ "${#parts[@]}" -gt 0 ] || parts=("${all_parts[@]}")
	for p in "${parts[@]}"; do "build_${p}"; done
	;;
lint)
	built_on_pin dvs || build_dvs
	# Every scenario, against the pack. Warnings (L4 ordinals, L6 timing)
	# are allowed; an error fails. The pack itself is linted first.
	mapfile -t files < <(find "${S}" -name '*.yaml' -not -path '*/pack/*' -not -path '*/lanes/*' \
		-not -path '*/fixtures/*' -not -path '*/lint-must-fail/*' | sort)
	"${bin}/dvs" lint --pack "${S}/pack/codetracer.pack.yaml"
	set +e
	"${bin}/dvs" lint "${files[@]}" --pack "${S}/pack/codetracer.pack.yaml"
	rc=$?
	set -e
	echo "scenarios: linted ${#files[@]} scenario(s), exit ${rc}"
	[ "${rc}" -le 1 ] || exit 1
	# The linter's own control: each of these smuggles code into the steps
	# and MUST be rejected with an error (exit 2). A linter that let one
	# through would pass every scenario above for the wrong reason.
	for f in "${S}"/tests/lint-must-fail/*.yaml; do
		set +e
		out="$("${bin}/dvs" lint "${f}" --pack "${S}/pack/codetracer.pack.yaml" 2>&1)"
		rc=$?
		set -e
		if [ "${rc}" -ne 2 ]; then
			echo "scenarios: ${f} must fail the linter, and it exited ${rc}:" >&2
			echo "${out}" >&2
			exit 1
		fi
		echo "scenarios: rejected as it must be: ${f##*/}: $(echo "${out}" | grep -o 'error\[L[0-9]*\]' | head -1)"
	done
	# The desktop binding is TypeScript that Node loads as source when a run
	# starts: a syntax error in it (8e7d4ce79c8's stray `}`) fails every
	# desktop scenario at start-up, which the scenario lint above never sees.
	# Every Playwright binding file must parse; the Nim bindings are compiled
	# by `build`. The control: the binding with a stray `}` appended must not.
	parse_ts() {
		node -e '
			const src = require("fs").readFileSync(process.argv[1], "utf8");
			try { require("node:module").stripTypeScriptTypes(src); }
			catch (e) { console.error(process.argv[1] + ": " + e.message.split("\n")[0]); process.exit(1); }
		' "$1" 2>&1 | grep -v -e ExperimentalWarning -e 'node --trace-warnings'
		return "${PIPESTATUS[0]}"
	}
	for b in "${S}"/bindings/playwright/*.ts; do
		parse_ts "${b}" || {
			echo "scenarios: ${b} does not parse" >&2
			exit 1
		}
	done
	bad="$(mktemp --suffix=.ts)"
	{
		cat "${S}/bindings/playwright/codetracer-binding.ts"
		printf '\n}\n'
	} >"${bad}"
	if parse_ts "${bad}" >/dev/null 2>&1; then
		rm -f "${bad}"
		echo "scenarios: the binding parse check accepted a binding with a stray '}'" >&2
		exit 1
	fi
	rm -f "${bad}"
	echo "scenarios: the Playwright bindings parse; a stray '}' is rejected as it must be"
	;;
lane)
	flavour="${2:?usage: scenarios.sh lane <terminal|nvim|emacs|gpui|zgui|electron|firefox>}"
	runner="$(runner_of "${flavour}")"
	require_editor_plugin "${flavour}"
	browser_of "${flavour}"
	[ -x "${runner}" ] || "$0" build
	ensure_built "${flavour}"
	# The desktop binding's own tests first: a reader that cannot read the
	# product's large panes in bounded time fails here, by name, rather than as
	# scenarios timing out.
	if [ "${flavour}" = electron ]; then "$0" binding-test || exit 1; fi
	# The same for the GPUI window's binding: what it reads off saved frames
	# (once per lane: in its first shard when it is sharded).
	if [ "${flavour}" = gpui ] && [[ ${SCENARIO_LANE_SHARD:-1/1} == 1/* ]]; then
		"$0" gui-binding-test || exit 1
	fi
	# The editor bindings' readers, before any editor is started.
	if [ "${flavour}" = nvim ] || [ "${flavour}" = emacs ]; then
		"$0" term-binding-test || exit 1
	fi
	"$0" stage-test || exit 1
	lane_file="${S}/lanes/${flavour}.lane.yaml"
	# SCENARIO_LANE_SHARD=i/n runs one shard of the lane: every n-th entry of
	# its `applicable:` list (ci/test/scenario-lane-shard.py), so a CI matrix
	# can split a lane that does not fit one job's time limit. The lane file
	# stays the one list; scenario-lane-shard-test.sh holds the shards to it.
	if [ -n "${SCENARIO_LANE_SHARD:-}" ]; then
		lane_file="$(python3 ci/test/scenario-lane-shard.py "${lane_file}" "${SCENARIO_LANE_SHARD}")"
		trap 'rm -f "${lane_file}"' EXIT
		echo "scenarios: shard ${SCENARIO_LANE_SHARD} of the ${flavour} lane:"
		sed -n '/^applicable:/,/^[^ ]/{s/^ *- /  /p}' "${lane_file}"
	fi
	"${runner}" lane "${lane_file}" --build "${build_dir}"
	;;
run)
	flavour="${2:?usage: scenarios.sh run <flavour> <scenario.yaml> [args]}"
	scenario="${3:?usage: scenarios.sh run <flavour> <scenario.yaml> [args]}"
	shift 3
	# One scenario runs with its lane's time limits, which the lane file says
	# why it needs (a software-rendered window settles slowly; a stage records
	# a program on a cold fixture cache). `run` once copied only the settle
	# limits, so a stage got dvs's default 120 s here and 300 s in the lane: a
	# fresh worktree's first `rr record` of pascal-sudoku took 121 s at load
	# 80 and failed. Arguments after the scenario come later and win.
	limits=()
	for key in settle-timeout stage-timeout; do
		value="$(sed -n "s/^${key}: *\([0-9][0-9]*\) *$/\1/p" "${S}/lanes/${flavour}.lane.yaml" 2>/dev/null | head -1)"
		if [ -n "${value}" ]; then limits+=("--${key}" "${value}"); fi
	done
	require_editor_plugin "${flavour}"
	ensure_built "${flavour}"
	browser_of "${flavour}"
	"$(runner_of "${flavour}")" run "${scenario}" --pack "${S}/pack/codetracer.pack.yaml" \
		--backend "$(backend_of "${flavour}")" --build "${build_dir}" "${limits[@]}" "$@"
	;;
stage-test)
	# The stage tool's own tests (stages/*_test.nim): what a stage decides
	# without a product build (e.g. which fixture-cache entries are whole).
	rc=0
	for t in "${root}/${S}"/stages/*_test.nim; do
		echo "== ${t#"${root}/"}"
		nim c -r "${nim_common[@]}" --nimcache:"${nimcache}/stage-test-$(basename "${t}" .nim)" \
			-o:"${bin}/$(basename "${t}" .nim)" "${t}" || rc=1
	done
	exit "${rc}"
	;;
term-binding-test)
	# The terminal bindings' own tests (bindings/termassert/*_test.nim): what the
	# editor bindings read off an editor's screen and how they spell its keys,
	# without an editor. Built like the binding (`build_terminal`).
	require "DemoVideoScript-TermAssert" "${dta_src}/demo_video_script_termassert.nim"
	check_siblings terminal
	rc=0
	for t in "${root}/${S}"/bindings/termassert/*_test.nim; do
		echo "== ${t#"${root}/"}"
		nim c -r "${nim_common[@]}" --path:"${ta_src}" --path:../TermAssertClient/src \
			--path:../nim-libvterm/src --path:../nim-pty/src --path:"${dvs_src}" --path:"${dta_src}" \
			--nimcache:"${nimcache}/term-binding-test-$(basename "${t}" .nim)" \
			-o:"${bin}/$(basename "${t}" .nim)" "${t}" || rc=1
	done
	exit "${rc}"
	;;
gui-binding-test)
	# The GPUI binding's own tests (bindings/guiassert/*_test.nim): what it reads
	# off committed frames of the window, through the same OCR engine and code a
	# lane run uses, without the window (e.g. that a code-face digit the engine
	# misreads is read by its outline). Built like the binding (`build_gpui`).
	require "DemoVideoScript-GuiAssert" "${dga_src}/demo_video_script_guiassert.nim"
	check_siblings gpui
	rc=0
	for t in "${root}/${S}"/bindings/guiassert/*_test.nim; do
		echo "== ${t#"${root}/"}"
		nim c -r "${nim_common[@]}" --path:"${ga_src}" --path:"${dvs_src}" --path:"${dga_src}" \
			--nimcache:"${nimcache}/gui-binding-test-$(basename "${t}" .nim)" \
			-o:"${bin}/$(basename "${t}" .nim)" "${t}" || rc=1
	done
	exit "${rc}"
	;;
binding-test)
	# The bindings' own tests: what a binding reads from a real page, without a
	# product build (e.g. that a large pane is read in bounded time).
	rc=0
	while IFS= read -r t; do
		echo "== ${t#"${root}/"}"
		node "${t}" || rc=1
	done < <(find "${root}/${S}/bindings" -name '*.test.ts' | sort)
	exit "${rc}"
	;;
*)
	sed -n '2,28p' "$0"
	exit 64
	;;
esac
