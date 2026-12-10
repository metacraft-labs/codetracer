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
#     gate first, everywhere (a --compile-only run included), and stops on
#     its failure.
#
# Pure bash, git (for `git config -f .gitmodules`) and python3 (the runner's
# known-failure ledger). Hermetic; a few seconds.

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
suite alpha >"${work}/${tests}/test_alpha_pane.nim"
suite beta >"${work}/${tests}/test_beta_pane.nim"
suite gamma >"${work}/${tests}/test_gamma_pane.nim"
suite zeta >"${work}/${tests}/test_zeta_pane.nim"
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
# in its words, with its remedies.
cat >"${work}/${gate}" <<'FIX'
#!/usr/bin/env bash
archive=build/grammars/libcodetracer_tui_grammars.a
echo "[Suite] CTUI-0: TUI build prerequisites"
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
# looks at. `fresh` is built from every grammar, after every source; `stale`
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
# in ${scratch}/NAME.out, the files it compiled in ${scratch}/NAME.nim; prints
# its exit status. SHARD is i/n, or "" for none.
run() {
	local name="$1" shard="$2"
	shift 2
	: >"${scratch}/${name}.nim"
	(
		cd "${work}" || exit 2
		env -u CODETRACER_HOME -u CODETRACER_TUI_LAYOUT_DIR -u XDG_STATE_HOME \
			-u XDG_DATA_HOME -u XDG_CONFIG_HOME -u GITHUB_ACTIONS -u CT_LANE_JOBS \
			-u NIM_TEST_LANE_SHARD ${shard:+NIM_TEST_LANE_SHARD="${shard}"} \
			HOME="${scratch}/home" TMPDIR="${scratch}/tmp" CT_USER_STATE_SANDBOX=0 \
			PATH="${scratch}/bin:${PATH}" CT_NIM_CACHE_ROOT="${scratch}/cache/${name}" \
			STUB_NIM_LOG="${scratch}/${name}.nim" \
			timeout 120 bash ci/lib/run-nim-test-lane.sh "$@"
	) >"${scratch}/${name}.out" 2>&1
	echo $?
}
# compiled NAME — the files the stub compiled, in order, on one line.
compiled() { tr '\n' ' ' <"${scratch}/$1.nim" | sed 's/ $//'; }
# runner_error NAME — the runner's own stop message, from its ERROR line on.
runner_error() { sed -n "/^ERROR: lane '/,\$p" "${scratch}/$1.out"; }

# stopped_at_gate NAME RC LANE WHAT — the assertions every stopped run makes.
stopped_at_gate() {
	local name="$1" rc="$2" lane="$3" what="$4" err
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
}

echo "lane-prerequisites-gate-test:"

echo "-- the scenario is the defect's"
set_archive stale
# Captured first: the stub's exit status is 1 by design, and under pipefail it
# would decide a pipeline into grep.
probe="$(cd "${work}" && STUB_NIM_LOG=/dev/null "${scratch}/bin/nim" c \
	"-d:isonimTuiGrammarArchive=${work}/${archive}" -o:"${scratch}/probe" \
	"${tests}/test_alpha_pane.nim" 2>&1)"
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
want_s1="${tests}/test_alpha_pane.nim ${tests}/test_gamma_pane.nim ${tests}/test_zeta_pane.nim"
want_s2="${tests}/test_beta_pane.nim ${gate}"
if [ "${s1}" = "${want_s1}" ] && [ "${s2}" = "${want_s2}" ]; then
	ok "shard 1/2 lists three suites and not the gate; 2/2 lists the gate (--list-shard is the lane's split, gate or no gate)"
else
	bad "--list-shard: 1/2 '${s1}', 2/2 '${s2}' (lane: ${whole_lane})"
fi

echo "-- a stale archive stops every run up front"
rc="$(run shard-stale 1/2 tui)"
stopped_at_gate shard-stale "${rc}" tui "tui shard 1/2"
rc="$(run file-stale "" tui --file "${tests}/test_alpha_pane.nim")"
stopped_at_gate file-stale "${rc}" tui "tui --file test_alpha_pane.nim"
rc="$(run whole-stale "" tui)"
stopped_at_gate whole-stale "${rc}" tui "the whole tui lane (the gate sorts fourth)"
rc="$(run compile-only-stale 1/2 tui --compile-only)"
stopped_at_gate compile-only-stale "${rc}" tui "tui shard 1/2 --compile-only (the gate is run, not only compiled)"
rc="$(run tier2-stale 1/1 tui-real-terminal)"
stopped_at_gate tier2-stale "${rc}" tui-real-terminal "tui-real-terminal shard 1/1"
rc="$(run native-stale "" tui-native --file "${tests}/test_native_pane.nim")"
stopped_at_gate native-stale "${rc}" tui-native "tui-native --file test_native_pane.nim"
set_archive older
rc="$(run shard-older 1/2 tui)"
if [ "${rc}" = 1 ] && [ "$(compiled shard-older)" = "${gate}" ] &&
	runner_error shard-older | grep -qF 'just tui-prereqs'; then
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

echo "-- a fresh archive: the gate first, then the run's own files, counted as before"
set_archive fresh
rc="$(run shard-fresh 1/2 tui)"
if [ "${rc}" = 0 ] && [ "$(compiled shard-fresh)" = "${gate} ${want_s1}" ]; then
	ok "shard 1/2 compiles the gate first, then its three suites, and passes"
else
	bad "shard 1/2, fresh: exit ${rc}, compiled '$(compiled shard-fresh)'"
	show "${scratch}/shard-fresh.out"
fi
if grep -qE '^NIM-LANE-COUNTS: lane=tui files=3 files-failed=0 case-ok=3 ' "${scratch}/shard-fresh.out"; then
	ok "shard 1/2 counts its own three files, not the gate it ran for them"
else
	bad "shard 1/2 counts: $(grep '^NIM-LANE-COUNTS' "${scratch}/shard-fresh.out")"
fi
rc="$(run own-fresh 2/2 tui)"
if [ "${rc}" = 0 ] && [ "$(compiled own-fresh)" = "${gate} ${tests}/test_beta_pane.nim" ] &&
	[ "$(grep -c "^  ${gate} \.\.\. " "${scratch}/own-fresh.out")" = 1 ] &&
	grep -qE '^NIM-LANE-COUNTS: lane=tui files=2 files-failed=0 case-ok=3 ' "${scratch}/own-fresh.out"; then
	ok "shard 2/2, which holds the gate, runs it once, first, and counts it"
else
	bad "shard 2/2: exit ${rc}, compiled '$(compiled own-fresh)'; $(grep '^NIM-LANE-COUNTS' "${scratch}/own-fresh.out")"
	show "${scratch}/own-fresh.out"
fi
rc="$(run file-fresh "" tui --file "${tests}/test_zeta_pane.nim")"
if [ "${rc}" = 0 ] && [ "$(compiled file-fresh)" = "${gate} ${tests}/test_zeta_pane.nim" ] &&
	grep -qE '^NIM-LANE-COUNTS: lane=tui files=1 files-failed=0 case-ok=1 ' "${scratch}/file-fresh.out"; then
	ok "--file test_zeta_pane.nim runs the gate, then the file, and counts the file alone"
else
	bad "--file, fresh: exit ${rc}, compiled '$(compiled file-fresh)'"
	show "${scratch}/file-fresh.out"
fi

echo "-- a declared gate that is missing is refused by name"
mv "${work}/${gate}" "${scratch}/gate.saved"
rc="$(run no-gate "" tui --file "${tests}/test_alpha_pane.nim")"
mv "${scratch}/gate.saved" "${work}/${gate}"
if [ "${rc}" = 2 ] && [ ! -s "${scratch}/no-gate.nim" ] && grep -qF "${gate}" "${scratch}/no-gate.out"; then
	ok "a missing gate fails the run (exit 2) by name, before any compile"
else
	bad "a missing gate: exit ${rc}, compiled '$(compiled no-gate)'"
	show "${scratch}/no-gate.out"
fi

echo
if [ "${failures}" -eq 0 ]; then
	echo "lane-prerequisites-gate: all ${passes} assertions passed"
	exit 0
fi
echo "lane-prerequisites-gate: ${failures} of $((passes + failures)) assertions failed"
exit 1
