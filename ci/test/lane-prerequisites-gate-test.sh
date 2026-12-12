#!/usr/bin/env bash
#
# lane-prerequisites-gate-test.sh — a Nim test lane that links `isonim_tui`
# runs its prerequisites gate FIRST, in every shard and every --file run, and
# a stale grammar archive stops the run there, naming `just tui-prereqs`,
# before a single suite is compiled.
#
# THE DEFECT
# ----------
# Every suite of the `tui`, `tui-native` and `tui-real-terminal` lanes links
# `isonim_tui`, and so links build/grammars/libcodetracer_tui_grammars.a.
# An archive built before a grammar was added (tree-sitter-toml, say) fails
# each of them at the link step, on its own:
#
#     undefined reference to `tree_sitter_toml'
#     collect2: error: ld returned 1 exit status
#
# The suite that names the cause and its remedy,
# src/frontend/tui/tests/test_tui_build_prerequisites.nim, was just one file
# of the `tui` lane (152nd of 203 at 67e14451a). So it ran in one shard of a
# NIM_TEST_LANE_SHARD=i/n run only, and in no --file run: every other shard
# reported a row of unrelated-looking link failures and no diagnosis.
#
# WHAT THIS RUNS
# --------------
# The real runner and the real lane data (ci/lib, copied into a scratch
# repository) over a scratch tree: a `tui` lane of four suites and the gate,
# which sorts after three of them; a `tui-native` and a `tui-real-terminal`
# suite; and a `gpui-shell` suite, the lane that must link no terminal
# renderer. `.gitmodules` declares three grammars. A stub `nim` stands in for
# the compiler, and logs every file it is asked to compile, so "nothing but
# the gate was compiled" is read from that log rather than inferred:
#
#   * a fixture that says `# import isonim_tui` links the archive the lane's
#     `-d:isonimTuiGrammarArchive=` names, and fails the way ld does for each
#     declared grammar that has no member there;
#   * the gate fixture checks the archive as the real gate does (newer than
#     every grammar source; one `ct_ts_<lang>_parser.o` per declared grammar)
#     and reports it in the real gate's words. The real gate is Nim and needs
#     a compiler; what is under test here is the RUNNER — that it runs the
#     gate first, everywhere (a --compile-only run and a pooled run
#     included), exactly once, counted only in the run it belongs to, and
#     stops on its failure;
#   * asked to (a `gate-signal` file naming a signal), the gate fixture sends
#     that signal to the runner's file subshell that is running it, as the
#     OOM killer or an operator's `kill` would. A gate whose run was killed
#     reached no verdict, and must stop the run as a failure does;
#   * the known-failure ledger registers the stale archive's two failing gate
#     checks, each with its reason, and settles them (it says so): the gate is
#     still FAILED and the run still stops, while the same ledger settles an
#     ordinary suite's registered red;
#   * the lane data, overridden in the scratch copy, makes a lane that
#     declares the gate compile-only by construction (by declaration, and by a
#     js-browser backend): the runner refuses it at startup, exit 2, before
#     anything is compiled.
#
# Each run's exact compile list, the files its report gives a verdict, its
# NIM-LANE-COUNTS line and its timings table are asserted, not only its exit
# status.
#
# Pure bash, git (for `git config -f .gitmodules`), python3 (the runner's
# known-failure ledger) and ps (to find the subshell to signal). Hermetic; a
# few seconds.

set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/lane-prereq-gate.XXXXXX")"
trap 'rm -rf "${scratch}"' EXIT

passes=0
failures=0
ok() {
	passes=$((passes + 1))
	echo "  ok   $*"
}
bad() {
	failures=$((failures + 1))
	echo "  FAIL $*"
}
# show FILE — the tail of a run's report, under a failed assertion.
show() { tail -25 "$1" | sed 's/^/       | /'; }

work="${scratch}/repo"
tests=src/frontend/tui/tests
gate="${tests}/test_tui_build_prerequisites.nim"
alpha="${tests}/test_alpha_pane.nim"
beta="${tests}/test_beta_pane.nim"
gamma="${tests}/test_gamma_pane.nim"
zeta="${tests}/test_zeta_pane.nim"
archive=build/grammars/libcodetracer_tui_grammars.a
mkdir -p "${work}/ci" "${work}/${tests}/real_terminal" "${work}/src/frontend/gpui/tests" \
	"${work}/build/grammars" "${scratch}/bin" "${scratch}/home" "${scratch}/tmp"
cp -r "${repo}/ci/lib" "${work}/ci/lib"
# The real ledger registers failures of the real lanes' files, which this tree
# does not have; its whole-lane audit would fail every run over that alone.
: >"${work}/ci/lib/known-test-failures.tsv"

# The declared grammars, read by the gate and the stub linker alike, as the
# real gate and scripts/build-tui-grammars.sh read them.
langs="nim python toml"
for lang in ${langs}; do
	mkdir -p "${work}/libs/tree-sitter-${lang}/src"
	echo "/* parser for ${lang} */" >"${work}/libs/tree-sitter-${lang}/src/parser.c"
	printf '[submodule "libs/tree-sitter-%s"]\n\tpath = libs/tree-sitter-%s\n\turl = https://example.invalid/tree-sitter-%s\n' \
		"${lang}" "${lang}" "${lang}" >>"${work}/.gitmodules"
done

# A stub `nim`: `nim c … -o:<artifact> <file>`, where every fixture is a shell
# script and the artifact is a copy of it.
cat >"${scratch}/bin/nim" <<'NIM'
#!/usr/bin/env bash
out="" src="" archive=""
for a in "$@"; do
	case "${a}" in
	-o:*) out="${a#-o:}" ;;
	-d:isonimTuiGrammarArchive=*) archive="${a#-d:isonimTuiGrammarArchive=}" ;;
	-*) ;;
	c) ;;
	*) src="${a}" ;;
	esac
done
printf '%s\n' "${src}" >>"${STUB_NIM_LOG}"
if grep -q '^# import isonim_tui' "${src}"; then
	missing=""
	for g in $(git config -f .gitmodules --get-regexp '^submodule\..*\.path$' |
		awk '{print $2}' | grep '^libs/tree-sitter-'); do
		lang="${g#libs/tree-sitter-}"
		grep -qaF "ct_ts_${lang}_parser.o" "${archive:-/nonexistent}" 2>/dev/null ||
			missing="${missing} ${lang}"
	done
	if [ -n "${missing}" ]; then
		for lang in ${missing}; do
			echo "ld: highlighter.nim.c.o: in function \`languageFor':"
			echo "highlighter.nim.c:(.text+0x3b59): undefined reference to \`tree_sitter_${lang}'"
		done
		echo "collect2: error: ld returned 1 exit status"
		echo "Error: execution of an external program failed: 'cc -o ${out}'"
		exit 1
	fi
fi
mkdir -p "$(dirname "${out}")"
cp "${src}" "${out}" && chmod +x "${out}"
NIM
chmod +x "${scratch}/bin/nim"

# suite NAME — a fixture suite that links isonim_tui and passes.
suite() {
	cat <<FIX
#!/usr/bin/env bash
# import isonim_tui
echo "[Suite] $1"
echo "  [OK] $1 renders"
FIX
}
suite alpha >"${work}/${alpha}"
suite beta >"${work}/${beta}"
suite gamma >"${work}/${gamma}"
suite zeta >"${work}/${zeta}"
suite tier2 >"${work}/${tests}/real_terminal/test_tier2_pty.nim"
# The rr half of Tier 1 is selected by what a suite imports; the line sits
# after the script's exit, where only the lane's discovery reads it.
{
	suite native
	echo "exit 0"
	echo "import ./fixtures/native_recording"
} >"${work}/${tests}/test_native_pane.nim"
# A GPUI suite: links no terminal renderer, so no grammar archive.
cat >"${work}/src/frontend/gpui/tests/test_gpui_shell_pane.nim" <<'FIX'
#!/usr/bin/env bash
echo "[Suite] gpui"
echo "  [OK] gpui projects the dock"
FIX

# The gate: what test_tui_build_prerequisites.nim asserts about the archive,
# in its words, with its remedies. With a `gate-signal` file it instead sends
# the signal named there to the runner's file subshell that is running it.
cat >"${work}/${gate}" <<'FIX'
#!/usr/bin/env bash
archive=build/grammars/libcodetracer_tui_grammars.a
echo "[Suite] CTUI-0: TUI build prerequisites"
if [ -f gate-signal ]; then
	# The runner's processes among this one's ancestors, outermost first: its
	# own shell, then the file subshell running this gate (then, when bash
	# forked one, the command substitution capturing this output).
	runners=""
	pid="${PPID}"
	while [ -n "${pid}" ] && [ "${pid}" -gt 1 ]; do
		case "$(ps -o args= -p "${pid}")" in
		"bash ci/lib/run-nim-test-lane.sh "*) runners="${pid} ${runners}" ;;
		esac
		pid="$(ps -o ppid= -p "${pid}" | tr -d ' ')"
	done
	set -- ${runners}
	if [ $# -lt 2 ]; then
		echo "  [FAILED] gate-signal: no runner file subshell among this gate's ancestors"
		exit 1
	fi
	kill -s "$(cat gate-signal)" "$2"
	exit 0
fi
rc=0 stale="" found=0 total=0 missing=""
for g in $(git config -f .gitmodules --get-regexp '^submodule\..*\.path$' |
	awk '{print $2}' | grep '^libs/tree-sitter-'); do
	total=$((total + 1))
	if [ "${g}/src/parser.c" -nt "${archive}" ]; then stale="${stale} ${g}/src/parser.c"; fi
	lang="${g#libs/tree-sitter-}"
	if grep -qaF "ct_ts_${lang}_parser.o" "${archive}" 2>/dev/null; then
		found=$((found + 1))
	else
		missing="${missing} ct_ts_${lang}_parser.o"
	fi
done
if [ -f "${archive}" ] && [ -z "${stale}" ]; then
	echo "  [OK] the grammar archive exists and is newer than every grammar source"
else
	echo "    grammar sources newer than the archive:${stale} — run \`just tui-prereqs\`"
	echo "  [FAILED] the grammar archive exists and is newer than every grammar source"
	rc=1
fi
if [ "${found}" -eq "${total}" ] && [ "${total}" -gt 0 ]; then
	echo "  [OK] the archive carries one member per declared grammar"
else
	for m in ${missing}; do
		echo "    archive has no member ${m} — run \`bash scripts/build-tui-grammars.sh --force\`"
	done
	echo "    archive members matched: ${found}/${total}"
	echo "  [FAILED] the archive carries one member per declared grammar"
	rc=1
fi
exit "${rc}"
FIX

# The archive: an `ar` magic and the member names, which is all either reader
# looks at. Every one is stamped, so no case depends on the wall clock.
# `fresh` is built from every grammar, after every source; `stale`
# predates tree-sitter-toml, as an archive built before it was added does;
# `older` has every member and a source newer than it.
build_archive() { # MEMBER-LANGS...
	local lang
	{
		printf '!<arch>\n'
		for lang in "$@"; do printf 'ct_ts_%s_parser.o/\n' "${lang}"; done
	} >"${work}/${archive}"
}
sources_at() { # TOUCH-T-STAMP
	local lang
	for lang in ${langs}; do touch -t "$1" "${work}/libs/tree-sitter-${lang}/src/parser.c"; done
}
set_archive() {
	case "$1" in
	fresh)
		sources_at 202601010000
		# shellcheck disable=SC2086 # the list of grammar names
		build_archive ${langs}
		touch -t 202601020000 "${work}/${archive}"
		;;
	stale)
		sources_at 202601010000
		build_archive nim python
		touch -t 202601020000 "${work}/${archive}"
		touch -t 202601030000 "${work}/libs/tree-sitter-toml/src/parser.c"
		;;
	older)
		sources_at 202601010000
		# shellcheck disable=SC2086 # the list of grammar names
		build_archive ${langs}
		touch -t 202601020000 "${work}/${archive}"
		touch -t 202601030000 "${work}/libs/tree-sitter-python/src/parser.c"
		;;
	esac
}

# run NAME SHARD LANE [ARGS...] — the runner in the scratch tree, its report
# in ${scratch}/NAME.out, the files it compiled in ${scratch}/NAME.nim, the
# timings table it wrote in ${scratch}/NAME.timings; prints its exit status.
# SHARD is i/n, or "" for none. ${run_env[@]} adds to its environment.
run_env=()
run() {
	local name="$1" shard="$2" rc
	shift 2
	: >"${scratch}/${name}.nim"
	rm -f "${work}"/test-logs/*.timings.tsv
	(
		cd "${work}" || exit 2
		env -u CODETRACER_HOME -u CODETRACER_TUI_LAYOUT_DIR -u XDG_STATE_HOME \
			-u XDG_DATA_HOME -u XDG_CONFIG_HOME -u GITHUB_ACTIONS -u CT_LANE_JOBS \
			-u NIM_TEST_LANE_SHARD ${shard:+NIM_TEST_LANE_SHARD="${shard}"} \
			HOME="${scratch}/home" TMPDIR="${scratch}/tmp" CT_USER_STATE_SANDBOX=0 \
			PATH="${scratch}/bin:${PATH}" CT_NIM_CACHE_ROOT="${scratch}/cache/${name}" \
			STUB_NIM_LOG="${scratch}/${name}.nim" ${run_env[@]+"${run_env[@]}"} \
			timeout 120 bash ci/lib/run-nim-test-lane.sh "$@"
	) >"${scratch}/${name}.out" 2>&1
	rc=$?
	cat "${work}"/test-logs/*.timings.tsv >"${scratch}/${name}.timings" 2>/dev/null
	echo "${rc}"
}
# compiled NAME — the files the stub compiled, in order, on one line.
compiled() { tr '\n' ' ' <"${scratch}/$1.nim" | sed 's/ $//'; }
# reported NAME — the files the run's report gives a verdict line, in order.
reported() {
	sed -n 's/^  \(src\/[^ ]*\.nim\) \.\.\. .*/\1/p' "${scratch}/$1.out" | tr '\n' ' ' | sed 's/ $//'
}
# counts NAME — the run's NIM-LANE-COUNTS line, from `lane=` to `case-ok=`.
counts() {
	sed -n 's/^NIM-LANE-COUNTS: \(lane=[^ ]* files=[0-9]* files-failed=[0-9]* case-ok=[0-9]*\) .*/\1/p' \
		"${scratch}/$1.out"
}
# timings NAME — the rows of the run's timings table, FILE:OUTCOME in order.
timings() {
	awk -F'\t' '$1 != "file" { printf "%s%s:%s", sep, $1, $2; sep = " " }' "${scratch}/$1.timings"
}
# runner_error NAME — the runner's own stop message, from its ERROR line on.
runner_error() { sed -n "/^ERROR: lane '/,\$p" "${scratch}/$1.out"; }

# stopped_at_gate NAME RC LANE WHAT HELD — the assertions every stopped run
# makes. HELD is the message's count of the files it did not compile ("None
# of its … was compiled."), or "" when the run had no other file.
stopped_at_gate() {
	local name="$1" rc="$2" lane="$3" what="$4" held="$5" err got
	err="$(runner_error "${name}")"
	if [ "${rc}" = 1 ] && [ "$(compiled "${name}")" = "${gate}" ]; then
		ok "${what}: stops after the gate (exit 1) and compiles nothing else"
	else
		bad "${what}: exit ${rc}, compiled '$(compiled "${name}")' (want exit 1 and only the gate)"
		show "${scratch}/${name}.out"
	fi
	if grep -qF "lane '${lane}'" <<<"${err}" && grep -qF "${gate}" <<<"${err}" &&
		grep -qF 'just tui-prereqs' <<<"${err}"; then
		ok "${what}: the runner's message names the gate and \`just tui-prereqs\`"
	else
		bad "${what}: no runner message naming lane '${lane}', the gate and \`just tui-prereqs\`"
		show "${scratch}/${name}.out"
	fi
	if grep -qF '[FAILED] the grammar archive exists and is newer than every grammar source' \
		"${scratch}/${name}.out" &&
		grep -qF 'archive has no member ct_ts_toml_parser.o' "${scratch}/${name}.out"; then
		ok "${what}: the gate's report, naming the stale archive and its missing member, is in the output"
	else
		bad "${what}: the gate's report is not in the output"
		show "${scratch}/${name}.out"
	fi
	if grep -q 'undefined reference' "${scratch}/${name}.out"; then
		bad "${what}: a link error was reported (a suite was linked against the stale archive)"
	else
		ok "${what}: no link error reaches the report"
	fi
	got="$(sed -n 's/^ *\(None of its .* was compiled\.\)$/\1/p' <<<"${err}")"
	if [ "${got}" = "${held}" ]; then
		ok "${what}: the message counts what it held back: '${held:-no line, there was none}'"
	else
		bad "${what}: the message says '${got}' of what it held back, want '${held}'"
	fi
}

# fresh_run NAME RC WHAT COMPILED REPORTED COUNTS TIMINGS — a run that passes:
# exit 0, and exactly these compiles, verdict lines, counts and timing rows.
fresh_run() {
	local name="$1" rc="$2" what="$3" i all=1
	local -a part=(compiled reported counts timings) want=("$4" "$5" "$6" "$7") got
	got=("$(compiled "${name}")" "$(reported "${name}")" "$(counts "${name}")" "$(timings "${name}")")
	[ "${rc}" = 0 ] || all=0
	for i in 0 1 2 3; do
		[ "${got[i]}" = "${want[i]}" ] || all=0
	done
	if [ "${all}" = 1 ]; then
		ok "${what}"
		return
	fi
	bad "${what}: exit ${rc}"
	for i in 0 1 2 3; do
		[ "${got[i]}" = "${want[i]}" ] && continue
		echo "       ${part[i]}: got  '${got[i]}'"
		echo "       ${part[i]}: want '${want[i]}'"
	done
	show "${scratch}/${name}.out"
}

echo "lane-prerequisites-gate-test:"

echo "-- the scenario is the defect's"
set_archive stale
# Captured first: the stub's exit status is 1 by design, and under pipefail it
# would decide a pipeline into grep.
probe="$(cd "${work}" && STUB_NIM_LOG=/dev/null "${scratch}/bin/nim" c \
	"-d:isonimTuiGrammarArchive=${work}/${archive}" -o:"${scratch}/probe" \
	"${alpha}" 2>&1)"
probe_rc=$?
if [ "${probe_rc}" = 1 ] && grep -qF "undefined reference to \`tree_sitter_toml'" <<<"${probe}"; then
	ok "a suite linked against the stale archive fails: undefined reference to tree_sitter_toml"
else
	bad "the stub linker does not fail on the stale archive (exit ${probe_rc}), so nothing below would prove anything"
fi
whole_lane="$(cd "${work}" && bash ci/lib/run-nim-test-lane.sh tui --list-shard 2>&1 |
	tr '\n' ' ')"
s1="$(cd "${work}" && NIM_TEST_LANE_SHARD=1/2 bash ci/lib/run-nim-test-lane.sh tui --list-shard |
	tr '\n' ' ' | sed 's/ $//')"
s2="$(cd "${work}" && NIM_TEST_LANE_SHARD=2/2 bash ci/lib/run-nim-test-lane.sh tui --list-shard |
	tr '\n' ' ' | sed 's/ $//')"
want_s1="${alpha} ${gamma} ${zeta}"
want_s2="${beta} ${gate}"
if [ "${s1}" = "${want_s1}" ] && [ "${s2}" = "${want_s2}" ]; then
	ok "shard 1/2 lists three suites and not the gate; 2/2 lists the gate (--list-shard is the lane's split, gate or no gate)"
else
	bad "--list-shard: 1/2 '${s1}', 2/2 '${s2}' (lane: ${whole_lane})"
fi

echo "-- a stale archive stops every run up front"
rc="$(run shard-stale 1/2 tui)"
stopped_at_gate shard-stale "${rc}" tui "tui shard 1/2" "None of its 3 file(s) was compiled."
rc="$(run file-stale "" tui --file "${alpha}")"
stopped_at_gate file-stale "${rc}" tui "tui --file test_alpha_pane.nim" "None of its 1 file(s) was compiled."
rc="$(run whole-stale "" tui)"
stopped_at_gate whole-stale "${rc}" tui "the whole tui lane (the gate sorts fourth)" \
	"None of its other 4 file(s) was compiled."
rc="$(run gate-file-stale "" tui --file "${gate}")"
stopped_at_gate gate-file-stale "${rc}" tui "tui --file of the gate itself" ""
rc="$(run compile-only-stale 1/2 tui --compile-only)"
stopped_at_gate compile-only-stale "${rc}" tui "tui shard 1/2 --compile-only (the gate is run, not only compiled)" \
	"None of its 3 file(s) was compiled."
if grep -qF "(except the lane's prerequisites gate, which is run first" "${scratch}/compile-only-stale.out"; then
	ok "a --compile-only run's banner says the gate is the one file it runs"
else
	bad "a --compile-only run's banner does not say that the gate is run"
	show "${scratch}/compile-only-stale.out"
fi
run_env=(CT_LANE_JOBS=2)
rc="$(run pool-stale 1/2 tui)"
run_env=()
stopped_at_gate pool-stale "${rc}" tui "tui shard 1/2, CT_LANE_JOBS=2 (the gate runs before the pool starts)" \
	"None of its 3 file(s) was compiled."
rc="$(run tier2-stale 1/1 tui-real-terminal)"
stopped_at_gate tier2-stale "${rc}" tui-real-terminal "tui-real-terminal shard 1/1" "None of its 1 file(s) was compiled."
rc="$(run native-stale "" tui-native --file "${tests}/test_native_pane.nim")"
stopped_at_gate native-stale "${rc}" tui-native "tui-native --file test_native_pane.nim" "None of its 1 file(s) was compiled."
set_archive older
rc="$(run shard-older 1/2 tui)"
if [ "${rc}" = 1 ] && [ "$(compiled shard-older)" = "${gate}" ] &&
	grep -qF 'just tui-prereqs' <<<"$(runner_error shard-older)"; then
	ok "an archive older than a grammar source (every member present) stops shard 1/2 too"
else
	bad "an archive older than a grammar source: exit ${rc}, compiled '$(compiled shard-older)'"
	show "${scratch}/shard-older.out"
fi

echo "-- a lane that links no terminal renderer is not held by the TUI gate"
set_archive stale
rc="$(run gpui-stale "" gpui-shell)"
if [ "${rc}" = 0 ] && [ "$(compiled gpui-stale)" = "src/frontend/gpui/tests/test_gpui_shell_pane.nim" ]; then
	ok "gpui-shell runs its suite under a stale TUI archive and compiles no gate"
else
	bad "gpui-shell: exit ${rc}, compiled '$(compiled gpui-stale)'"
	show "${scratch}/gpui-stale.out"
fi

echo "-- a fresh archive: the gate first and once, then the run's own files, counted as before"
set_archive fresh
rc="$(run whole-fresh "" tui)"
fresh_run whole-fresh "${rc}" \
	"the whole lane: the gate first (it sorts fourth), each file once, all five counted and timed in that order" \
	"${gate} ${alpha} ${beta} ${gamma} ${zeta}" "${gate} ${alpha} ${beta} ${gamma} ${zeta}" \
	"lane=tui files=5 files-failed=0 case-ok=6" \
	"${gate}:passed ${alpha}:passed ${beta}:passed ${gamma}:passed ${zeta}:passed"
if grep -qx 'tui: 5 file(s) passed, 0 failed, 6 case(s)' "${scratch}/whole-fresh.out"; then
	ok "the whole lane's summary counts the gate among its five files"
else
	bad "the whole lane's summary: $(grep '^tui: ' "${scratch}/whole-fresh.out" | head -1)"
fi
rc="$(run gate-file-fresh "" tui --file "${gate}")"
fresh_run gate-file-fresh "${rc}" "--file of the gate: compiled and run once, and counted" \
	"${gate}" "${gate}" "lane=tui files=1 files-failed=0 case-ok=2" "${gate}:passed"
rc="$(run shard-fresh 1/2 tui)"
fresh_run shard-fresh "${rc}" \
	"shard 1/2: the gate first, reported, and neither counted nor timed; then its three suites" \
	"${gate} ${want_s1}" "${gate} ${want_s1}" "lane=tui files=3 files-failed=0 case-ok=3" \
	"${alpha}:passed ${gamma}:passed ${zeta}:passed"
rc="$(run own-fresh 2/2 tui)"
fresh_run own-fresh "${rc}" "shard 2/2, which holds the gate: it runs once, first, and is counted and timed" \
	"${gate} ${beta}" "${gate} ${beta}" "lane=tui files=2 files-failed=0 case-ok=3" \
	"${gate}:passed ${beta}:passed"
rc="$(run file-fresh "" tui --file "${zeta}")"
fresh_run file-fresh "${rc}" "--file test_zeta_pane.nim: the gate, then the file, which alone is counted" \
	"${gate} ${zeta}" "${gate} ${zeta}" "lane=tui files=1 files-failed=0 case-ok=1" "${zeta}:passed"
rc="$(run compile-only-fresh 1/2 tui --compile-only)"
fresh_run compile-only-fresh "${rc}" \
	"shard 1/2 --compile-only: the gate is run, its three suites are only compiled (no case runs)" \
	"${gate} ${want_s1}" "${gate} ${want_s1}" "lane=tui files=3 files-failed=0 case-ok=0" \
	"${alpha}:passed ${gamma}:passed ${zeta}:passed"
if grep -qxF "  ${gate} ... OK (2 tests)" "${scratch}/compile-only-fresh.out" &&
	[ "$(grep -c ' \.\.\. COMPILES (not executed)$' "${scratch}/compile-only-fresh.out")" = 3 ]; then
	ok "shard 1/2 --compile-only: the gate ran its two cases; its three suites were compiled, not executed"
else
	bad "shard 1/2 --compile-only: the gate did not run, or a suite was executed"
	show "${scratch}/compile-only-fresh.out"
fi
run_env=(CT_LANE_JOBS=2)
rc="$(run pool-fresh "" tui)"
run_env=()
pool_sorted="$(sort "${scratch}/pool-fresh.nim" | tr '\n' ' ' | sed 's/ $//')"
want_sorted="$(printf '%s\n' "${gate}" "${alpha}" "${beta}" "${gamma}" "${zeta}" | sort | tr '\n' ' ' | sed 's/ $//')"
if [ "$(head -1 "${scratch}/pool-fresh.nim")" = "${gate}" ] && [ "${pool_sorted}" = "${want_sorted}" ]; then
	ok "the whole lane, CT_LANE_JOBS=2: the gate is compiled first, before the pool, and each file once"
else
	bad "the whole lane, CT_LANE_JOBS=2: compiled '$(compiled pool-fresh)'"
fi
fresh_run pool-fresh "${rc}" "the whole lane, CT_LANE_JOBS=2: reported, counted and timed in the lane's order, gate first" \
	"$(compiled pool-fresh)" "${gate} ${alpha} ${beta} ${gamma} ${zeta}" \
	"lane=tui files=5 files-failed=0 case-ok=6" \
	"${gate}:passed ${alpha}:passed ${beta}:passed ${gamma}:passed ${zeta}:passed"

echo "-- a gate whose run is killed reached no verdict, and stops the run"
set_archive fresh
for sig in TERM KILL; do
	echo "${sig}" >"${work}/gate-signal"
	rc="$(run "killed-${sig}" 1/2 tui)"
	rm -f "${work}/gate-signal"
	err="$(runner_error "killed-${sig}")"
	if [ "${rc}" = 1 ] && [ "$(compiled "killed-${sig}")" = "${gate}" ]; then
		ok "SIG${sig} to the gate's file subshell: the run stops (exit 1) and compiles nothing else"
	else
		bad "SIG${sig} to the gate's file subshell: exit ${rc}, compiled '$(compiled "killed-${sig}")'"
		show "${scratch}/killed-${sig}.out"
	fi
	if grep -qF "its prerequisites gate ended without a verdict" <<<"${err}" &&
		grep -qF "(exit status $((128 + $(kill -l "${sig}")))" <<<"${err}"; then
		ok "SIG${sig}: the message says the gate ended without a verdict, and how its run ended"
	else
		bad "SIG${sig}: no message that the gate ended without a verdict (status $((128 + $(kill -l "${sig}"))))"
		show "${scratch}/killed-${sig}.out"
	fi
done

echo "-- a gate that this platform skips does not hold the run"
# As any file declared for another platform is skipped: here, by the lane
# data's own declaration, overridden in the scratch copy for this one run.
cp "${work}/ci/lib/test-lane-files.sh" "${scratch}/lane-data.saved"
cat >>"${work}/ci/lib/test-lane-files.sh" <<'SH'

test_lane_file_skip_reason() {
	case "$1" in
	src/frontend/tui/tests/test_tui_build_prerequisites.nim) printf '%s\n' elsewhere-only ;;
	esac
	return 0
}
SH
rc="$(run gate-skipped 1/2 tui)"
cp "${scratch}/lane-data.saved" "${work}/ci/lib/test-lane-files.sh"
fresh_run gate-skipped "${rc}" "shard 1/2, the gate skipped on this platform: reported as skipped, then its three suites" \
	"${want_s1}" "${gate} ${want_s1}" "lane=tui files=3 files-failed=0 case-ok=3" \
	"${alpha}:passed ${gamma}:passed ${zeta}:passed"

echo "-- a declared gate that is missing is refused by name, in every kind of run"
mv "${work}/${gate}" "${scratch}/gate.saved"
rc_file="$(run no-gate-file "" tui --file "${alpha}")"
rc_shard="$(run no-gate-shard 1/2 tui)"
rc_whole="$(run no-gate-whole "" tui)"
mv "${scratch}/gate.saved" "${work}/${gate}"
for arm in "no-gate-file:${rc_file}:--file test_alpha_pane.nim" "no-gate-shard:${rc_shard}:shard 1/2" \
	"no-gate-whole:${rc_whole}:the whole lane"; do
	name="${arm%%:*}" rest="${arm#*:}"
	rc="${rest%%:*}" what="${rest#*:}"
	if [ "${rc}" = 2 ] && [ ! -s "${scratch}/${name}.nim" ] && grep -qF "${gate}" "${scratch}/${name}.out"; then
		ok "a missing gate fails ${what} (exit 2) by name, before any compile"
	else
		bad "a missing gate, ${what}: exit ${rc}, compiled '$(compiled "${name}")'"
		show "${scratch}/${name}.out"
	fi
done

echo "-- the known-failure ledger never excuses the gate"
# Registered as the ledger requires: the case's exact name, and a signature
# its own output carries. The ledger SETTLES these rows (it prints so), which
# is what makes the arm worth anything: the runner must still fail the gate.
ledger="${work}/ci/lib/known-test-failures.tsv"
set_archive stale
{
	printf 'tui\t%s\t%s\t%s\n' "${gate}" \
		"the grammar archive exists and is newer than every grammar source" \
		"grammar sources newer than the archive"
	printf 'tui\t%s\t%s\t%s\n' "${gate}" \
		"the archive carries one member per declared grammar" \
		"archive has no member ct_ts_toml_parser.o"
} >"${ledger}"
rc="$(run ledger-gate 1/2 tui)"
: >"${ledger}"
stopped_at_gate ledger-gate "${rc}" tui "tui shard 1/2, both of the gate's reds registered" \
	"None of its 3 file(s) was compiled."
if grep -qF '2 registered known failure(s), each failing for its registered reason' \
	"${scratch}/ledger-gate.out" &&
	grep -qF "but this is the lane's prerequisites gate, which the ledger cannot" \
		"${scratch}/ledger-gate.out" &&
	grep -qF "its prerequisites gate failed, so this run stopped" "${scratch}/ledger-gate.out"; then
	ok "the ledger settles the gate's two registered reds, and the gate is failed anyway, saying why"
else
	bad "the registered gate: no settle line, no 'cannot excuse' line, or no 'gate failed' stop message"
	show "${scratch}/ledger-gate.out"
fi
# The control: the same ledger, the same lane and run shape, an ordinary
# suite. Its registered red is settled and counted passed, so it is the role
# of the file, and nothing about the rows, that keeps the gate failed.
set_archive fresh
cat >"${work}/${alpha}" <<'FIX'
#!/usr/bin/env bash
# import isonim_tui
echo "[Suite] alpha"
echo "  [OK] alpha renders"
echo "    alpha drew the wrong border"
echo "  [FAILED] alpha draws its border"
exit 1
FIX
printf 'tui\t%s\t%s\t%s\n' "${alpha}" "alpha draws its border" "alpha drew the wrong border" >"${ledger}"
rc="$(run ledger-suite "" tui --file "${alpha}")"
: >"${ledger}"
suite alpha >"${work}/${alpha}"
fresh_run ledger-suite "${rc}" "control: --file test_alpha_pane.nim with its one red registered is settled and passes" \
	"${gate} ${alpha}" "${gate} ${alpha}" "lane=tui files=1 files-failed=0 case-ok=1" "${alpha}:passed"
if grep -qF '1 registered known failure(s), each failing for its registered reason' \
	"${scratch}/ledger-suite.out"; then
	ok "control: the ledger says it settled the ordinary suite's registered red"
else
	bad "control: the ledger did not settle the ordinary suite's registered red"
	show "${scratch}/ledger-suite.out"
fi

echo "-- a lane that never executes its files cannot declare a gate"
# The lane data, overridden in the scratch copy: `tui` made compile-only by
# its own declaration, then by a js-browser backend. The archive is fresh, so
# a gate that ran would pass and the run would go on: only the refusal stops
# it, and before anything is compiled.
set_archive fresh
cp "${work}/ci/lib/test-lane-files.sh" "${scratch}/lane-data.saved"
cat >>"${work}/ci/lib/test-lane-files.sh" <<'SH'

test_lane_is_compile_only() {
	case "$1" in
	tui) echo 1 ;;
	*) echo 0 ;;
	esac
}
SH
rc_shard="$(run never-runs-shard 1/2 tui)"
rc_file="$(run never-runs-file "" tui --file "${alpha}")"
cp "${scratch}/lane-data.saved" "${work}/ci/lib/test-lane-files.sh"
cat >>"${work}/ci/lib/test-lane-files.sh" <<'SH'

test_lane_backend() {
	case "$1" in
	tui) echo js-browser ;;
	*) echo c ;;
	esac
}
SH
rc_whole="$(run never-runs-browser "" tui)"
cp "${scratch}/lane-data.saved" "${work}/ci/lib/test-lane-files.sh"
for arm in "never-runs-shard:${rc_shard}:test_lane_is_compile_only declares it compile-only:shard 1/2" \
	"never-runs-file:${rc_file}:test_lane_is_compile_only declares it compile-only:--file test_alpha_pane.nim" \
	"never-runs-browser:${rc_whole}:its backend is js-browser:the whole lane, js-browser"; do
	name="${arm%%:*}" rest="${arm#*:}"
	rc="${rest%%:*}" rest="${rest#*:}"
	why="${rest%%:*}" what="${rest#*:}"
	if [ "${rc}" = 2 ] && [ ! -s "${scratch}/${name}.nim" ] &&
		grep -qF "lane 'tui' declares the prerequisites gate" "${scratch}/${name}.out" &&
		grep -qF "${gate}" "${scratch}/${name}.out" &&
		grep -qF "never executes its files: ${why}" "${scratch}/${name}.out"; then
		ok "${what}: a gate on a lane that never executes its files is refused (exit 2), before any compile"
	else
		bad "${what}: exit ${rc}, compiled '$(compiled "${name}")' (want exit 2, nothing compiled, the gate and '${why}' named)"
		show "${scratch}/${name}.out"
	fi
done

echo
if [ "${failures}" -eq 0 ]; then
	echo "lane-prerequisites-gate: all ${passes} assertions passed"
	exit 0
fi
echo "lane-prerequisites-gate: ${failures} of $((passes + failures)) assertions failed"
exit 1
