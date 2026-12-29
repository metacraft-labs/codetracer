#!/usr/bin/env bash
# ci/test/build-quietly-test.sh -- a build of the replay and recording tools is
# reported by name, pass or fail, exit status and duration, and by nothing it
# printed.
#
# Each case plants a compiler warning carrying a marker in a stand-in build and
# runs the SHIPPED script or recipe over it, once passing and once failing. The
# marker must be in the build's own output file and nowhere in what the step
# prints. The last case reads every workflow, script and recipe for a build of
# these tools that goes round ci/lib/build-quietly.sh.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
repo="$PWD"
failures=0
ok() { echo "  ok   $*"; }
fail() {
	echo "  FAIL $*"
	failures=$((failures + 1))
}

command -v just >/dev/null || {
	echo "FAIL: 'just' is not on PATH; run this test inside codetracer's dev shell" >&2
	exit 1
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export GITHUB_ACTIONS=true RUNNER_TEMP="$work/runner-temp"
marker=PLANTED-WARNING-7f3a

# The stand-in build: a warning that quotes its source, on both streams.
mkdir -p "$work/bin" "$RUNNER_TEMP"
cat >"$work/build" <<SH
#!/usr/bin/env bash
echo "src/planted.c:12:3: warning: unused variable '$marker'"
echo "   12 |   int $marker = 1;" >&2
echo built >>"$work/built"
exit "\${PLANTED_RC:-0}"
SH
chmod +x "$work/build"

# reported WHAT NAME RC WANT_RC OUTPUT: the exit status is the build's, the
# build's line is there, the build really ran, and nothing it printed is there.
reported() {
	local what="$1" name="$2" rc="$3" want="$4" out="$5" verdict=pass why=""
	[ "$want" -eq 0 ] || verdict=fail
	[ "$rc" -eq "$want" ] || why="$why; exit status $rc, not $want"
	grep -qE "^$name: $verdict \(exit $want, [0-9]+ s\)\$" "$out" || why="$why; no '$name: $verdict (exit $want, N s)' line"
	[ -s "$work/built" ] || why="$why; the planted build did not run"
	! grep -q "$marker" "$out" || why="$why; the build's output is in the step's output"
	grep -rq "$marker" "$RUNNER_TEMP" || why="$why; the build's output is in no file"
	if [ -z "$why" ]; then ok "$what"; else fail "$what${why}: $(head -c 600 "$out")"; fi
	rm -rf "$work/built" "$RUNNER_TEMP"
	mkdir -p "$RUNNER_TEMP"
}

for want in 0 7; do
	echo "== a build that exits $want"
	export PLANTED_RC="$want"

	rc=0
	bash ci/lib/build-quietly.sh "a tool" "$work/build" >"$work/out" 2>&1 || rc=$?
	[ "$(wc -l <"$work/out")" -eq 1 ] || fail "build-quietly.sh printed more than one line"
	mode="$(find "$RUNNER_TEMP" -mindepth 1 -maxdepth 1 -type d ! -perm 700)"
	[ -z "$mode" ] || fail "the output folder can be read by others: $mode"
	reported "build-quietly.sh" "a tool" "$rc" "$want" "$work/out"

	rc=0
	env -u GITHUB_ACTIONS bash ci/lib/build-quietly.sh "a tool" "$work/build" >"$work/out" 2>&1 || rc=$?
	named="$(sed -n '1s/^a tool: output in //p' "$work/out")"
	if [ -n "$named" ] && grep -q "$marker" "$named"; then
		ok "outside a workflow the output's file is named"
	else
		fail "outside a workflow the output's file is not named first: $(cat "$work/out")"
	fi
	reported "build-quietly.sh outside a workflow" "a tool" "$rc" "$want" "$work/out"

	# visual-replay-tools.sh, its three siblings and `nix` standing in.
	ws="$work/ws"
	rm -rf "$ws"
	mkdir -p "$ws/codetracer-visual-replay" "$ws/codetracer-native-backend/target/debug" "$ws/codetracer-native-recorder/ct_cli"
	for tool in nix git; do printf '#!/usr/bin/env bash\nexec "%s/build"\n' "$work" >"$work/bin/$tool"; done
	cat >"$ws/codetracer-native-backend/target/debug/ct-native-replay" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do [ "$1" = --env-file ] && : >"$2"; shift; done
SH
	chmod +x "$work/bin/nix" "$work/bin/git" "$ws/codetracer-native-backend/target/debug/ct-native-replay"
	tools() {
		env PATH="$work/bin:$PATH" CT_VISUAL_REPLAY_TOOLS_PREBUILT= \
			CODETRACER_VISUAL_REPLAY_REPO_PATH="$ws/codetracer-visual-replay" \
			CODETRACER_NATIVE_BACKEND_REPO_PATH="$ws/codetracer-native-backend" \
			NATIVE_RECORDER_REPO="$ws/codetracer-native-recorder" \
			bash ci/test/visual-replay-tools.sh "$work/tools.env" >"$work/out" 2>&1
	}
	rc=0
	tools || rc=$?
	reported "visual-replay-tools.sh: ct_gfx_player and ct-mcr" "ct_gfx_player and ct-mcr" "$rc" "$want" "$work/out"
	rm "$ws/codetracer-native-backend/target/debug/ct-native-replay"
	rc=0
	tools || rc=$?
	if [ "$want" -eq 0 ]; then
		# The stand-in leaves no binary, so the script stops after the build.
		[ "$rc" -ne 0 ] && rc=0
		reported "visual-replay-tools.sh: ct-native-replay" ct-native-replay "$rc" 0 "$work/out"
	else
		reported "visual-replay-tools.sh: the submodules" "ct-native-replay's submodules" "$rc" "$want" "$work/out"
	fi

	# The two recipes every other lane reaches the same builds through: first
	# siblings without .envrc and flake.nix, whose own `just` is taken, then a
	# backend with a flake.nix, which is built inside its dev shell.
	printf 'build-ct-mcr:\n  @"%s/build"\nbuild:\n  @"%s/build"\nbuild-mcr:\n  @"%s/build"\n' "$work" "$work" "$work" |
		tee "$ws/codetracer-native-recorder/justfile" >"$ws/codetracer-native-backend/justfile"
	for pair in "ensure-ct-mcr ct-mcr" "ensure-ct-native-replay ct-native-replay"; do
		read -r recipe name <<<"$pair"
		rc=0
		CT_CODETRACER_NATIVE_RECORDER_SIBLING="$ws/codetracer-native-recorder" \
			CT_CODETRACER_NATIVE_BACKEND_SIBLING="$ws/codetracer-native-backend" \
			just "$recipe" >"$work/out" 2>&1 || rc=$?
		reported "just $recipe" "$name" "$rc" "$want" "$work/out"
	done
	: >"$ws/codetracer-native-backend/flake.nix"
	cat >"$work/bin/nix" <<SH
#!/usr/bin/env bash
# The recipe's probes of the dev shell; anything else is the build.
[ "\${!#}" != true ] || exit 0
touch "$work/in-shell"
exec "$work/build"
SH
	rc=0
	env PATH="$work/bin:$PATH" CT_CODETRACER_NATIVE_BACKEND_SIBLING="$ws/codetracer-native-backend" \
		just ensure-ct-native-replay >"$work/out" 2>&1 || rc=$?
	[ -e "$work/in-shell" ] || fail "just ensure-ct-native-replay did not build in the backend's dev shell"
	rm -f "$work/in-shell"
	reported "just ensure-ct-native-replay, in the dev shell" ct-native-replay "$rc" "$want" "$work/out"
done

echo "== the suites run-cross-repo-tests.sh runs inside the native backend"
# run_test and its two lookups as the script defines them, over a backend
# whose `cargo test` is the planted build: with a flake.nix, through a stand-in
# `nix`, and without. The step prints and uploads the suite's log.
{
	echo 'set -uo pipefail'
	for fn in log timestamp selector_test_location selector_to_rr_test_file run_test; do
		awk -v n="$fn() {" 'index($0, n) == 1 { p = 1 } p { print } p && (/^}/ || (/}$/ && index($0, n) == 1)) { exit }' scripts/run-cross-repo-tests.sh
	done
	# shellcheck disable=SC2016 # expanded by the script written here
	echo 'find_rr_backend_repo() { echo "$BACKEND"; }
warn() { echo "$*" >&2; }
CT_NATIVE_REPLAY_PATH=/none SOFT_MODE= OVERALL_EXIT=0 PASSED=() FAILED=() SKIPPED=()
run_test "$1"
exit "$OVERALL_EXIT"'
} >"$work/run-suite.sh"
backend="$work/flow-backend"
mkdir -p "$backend" "$work/flow-bin"
printf '#!/usr/bin/env bash\nexec "%s/build"\n' "$work" | tee "$work/flow-bin/cargo" >"$work/flow-bin/nix"
chmod +x "$work/flow-bin/cargo" "$work/flow-bin/nix"
for want in 0 7; do
	export PLANTED_RC="$want"
	for shape in "without a flake.nix" "with a flake.nix"; do
		[ "$shape" = "without a flake.nix" ] || : >"$backend/flake.nix"
		for selector in c-flow cpp-flow d-flow pascal-flow; do
			rm -rf "$work/flow-logs"
			mkdir -p "$work/flow-logs"
			rc=0
			env PATH="$work/flow-bin:$PATH" BACKEND="$backend" REPO_ROOT="$repo" LOG_DIR="$work/flow-logs" \
				bash "$work/run-suite.sh" "$selector" >"$work/out" 2>&1 || rc=$?
			[ "$rc" -eq 0 ] || rc="$want"
			cat "$work/flow-logs"/*.log >>"$work/out"
			reported "$selector, $shape" "$selector" "$rc" "$want" "$work/out"
		done
	done
	rm -f "$backend/flake.nix"
done

echo "== every build of these tools goes through build-quietly.sh"
# logical_lines FILE: one line for each command, continuations joined, comments
# dropped.
logical_lines() {
	awk -v f="$1" '
		/^[ \t]*#/ { next }
		{ line = line $0; if (sub(/\\$/, "", line)) next; print f ": " line; line = "" }' "$1"
}
# in_the_open: the lines of stdin that build one of these tools and are not run
# by the wrapper. build-siblings.sh's table entry is run by its own logging,
# which ci/test/sibling-build-failure-test.sh holds; the replay gate's
# `just build-ct-mcr` is inside the one command it runs quietly; a
# --print-out-paths line reads the paths of a package built the line before;
# cross-repo-tests.yml's build in codetracer's own shell is the shell trace
# writer's.
# shellcheck disable=SC2016 # patterns over the scripts' own text
in_the_open() {
	local packages='nix build [^|;&]*(#ct-native-replay|#codetracer(-host-image)?["'"'"' ]|#codetracer(-host-image)?$|"\$\{target\}")'
	local recipes='just[^|;&]* build-ct-mcr|just build-mcr|just sign-macos-binary|just "?\$backend_target|\$just_bin.? \$backend_target|cd "\$sibling" && just |backend/target" .*just build'
	local compilers='cargo build --bin ct-native-replay|(CLONE_DIR\}?|rr_repo|zgui_rust\}?)["'"'"'] && [^)]*cargo build|codetracer-visual-replay-shell|-o:ct_mcr\.exe|-o:ct_interpose/|codetracer-launcher-shell|-d:zguiShimPath|lane-provision\.sh: [[:space:]]*nix develop --no-write-lock-file --command bash -c .$|#sessionctl'
	local rest='\$\{?backend\}?" submodule update|(native_replay|CODETRACER_NATIVE_REPLAY)\}?" license generate|visual_(replay|record)_command"$'
	grep -E -- "$packages|$recipes|$compilers|$rest" |
		grep -vE 'build-quietly\.sh|"?\$\{?quietly\}?"|BUILD_QUIETLY|--print-out-paths|^\.github/workflows/cross-repo-tests\.yml: +nix develop \.#devShells|echo |read -r|^scripts/build-siblings\.sh:[^:]*"just build-ct-mcr"|^ci/test/visual-replay-gate\.sh: just build-ct-mcr$'
}
files="$(git ls-files .github ci scripts justfile | grep -vE -- '-test\.(sh|py)$|\.(md|txt|json|tsv)$')"
all="$(while IFS= read -r f; do logical_lines "$f"; done <<<"$files")"

# The scan sees each wrapped build once its wrapper is taken away.
# shellcheck disable=SC2016 # patterns over the scripts' own text
wrapped="$(grep -cE '(build-quietly\.sh"?|"\$\{?quietly\}?"|"\$BUILD_QUIETLY") +("[^"]*"|[a-z_-]+) ' <<<"$all")"
# shellcheck disable=SC2016 # patterns over the scripts' own text
bare="$(sed -E 's/(bash )?[^ ]*(build-quietly\.sh"?|"\$\{?quietly\}?"|"\$BUILD_QUIETLY") +("[^"]*"|[a-z_-]+) +//' <<<"$all" | in_the_open | wc -l)"
if [ "$wrapped" -ge 20 ] && [ "$bare" -eq "$wrapped" ]; then
	ok "without its wrapper each of the $wrapped builds is found"
else
	fail "of $wrapped wrapped builds the scan finds $bare once the wrapper is taken away"
fi

loud="$(in_the_open <<<"$all")"
if [ -z "$loud" ]; then
	ok "no workflow, script or recipe builds them in the open"
else
	fail "these builds print what the compiler prints:"$'\n'"$(cut -c1-220 <<<"$loud")"
fi

# The launcher's build log and the capability check's are quoted outside a
# workflow only.
quoted="$(grep -nE '(launcher-build|caps-check-build)\.log" (>&2|\| sed)' ci/test/launcher-recorder-e2e.sh ci/test/desktop-component-bundle.sh)"
# shellcheck disable=SC2016 # patterns over the scripts' own text
if [ "$(wc -l <<<"$quoted")" -eq 3 ] && ! grep -qvF '[[ ${GITHUB_ACTIONS:-} == true ]] || ' <<<"$quoted"; then
	ok "a workflow does not quote the launcher's build log"
else
	fail "a workflow quotes the launcher's build log:"$'\n'"$quoted"
fi

# The output build-siblings.sh keeps in its log files is not uploaded either.
uploads="$(awk '/build-siblings-logs\/$/ { n++ } /!\.tools\/build-siblings-logs\/codetracer-(native-backend|native-recorder|visual-replay)\*$/ { x++ } END { print n + 0, x + 0 }' .github/workflows/*.yml)"
read -r n x <<<"$uploads"
if [ "$x" -eq $((3 * n)) ]; then
	ok "an upload of build-siblings.sh's logs leaves these siblings' logs out"
else
	fail "$n upload(s) of build-siblings.sh's logs, $x exclusions, not $((3 * n))"
fi

[ "$failures" -eq 0 ] || {
	echo "build-quietly-test: $failures check(s) failed in $repo"
	exit 1
}
echo "build-quietly-test: all checks passed"
