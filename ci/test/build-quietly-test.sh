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
export GITHUB_ACTIONS=true RUNNER_TEMP="$work/runner-temp" HOME="$work/test-home"
kept_here="$HOME/.local/state/codetracer-build-output"
marker=PLANTED-WARNING-7f3a

# The stand-in build: a warning that quotes its source, on both streams.
mkdir -p "$work/bin" "$RUNNER_TEMP" "$HOME"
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
	grep -rqs "$marker" "$kept_here" "$RUNNER_TEMP" || why="$why; the build's output is in no file"
	if [ -z "$why" ]; then ok "$what"; else fail "$what${why}: $(head -c 600 "$out")"; fi
	rm -rf "$work/built" "$RUNNER_TEMP" "$kept_here"
	mkdir -p "$RUNNER_TEMP"
}

for want in 0 7; do
	echo "== a build that exits $want"
	export PLANTED_RC="$want"

	rc=0
	bash ci/lib/build-quietly.sh "a tool" "$work/build" >"$work/out" 2>&1 || rc=$?
	[ "$(wc -l <"$work/out")" -eq 1 ] || fail "build-quietly.sh printed more than one line"
	mode="$(find "$kept_here" "$RUNNER_TEMP" -mindepth 1 -maxdepth 1 -type d ! -perm 700 2>/dev/null)"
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
	# Each build notes how cargo would fetch: only the git program sees the login
	# that a job puts in git's environment settings.
	# shellcheck disable=SC2016 # the recipe's shell expands it
	printf 'build-ct-mcr:\n  @echo "${CARGO_NET_GIT_FETCH_WITH_CLI:-}" >"%s/fetch"; "%s/build"\nbuild:\n  @echo "${CARGO_NET_GIT_FETCH_WITH_CLI:-}" >"%s/fetch"; "%s/build"\nbuild-mcr: build\n' "$work" "$work" "$work" "$work" |
		tee "$ws/codetracer-native-recorder/justfile" >"$ws/codetracer-native-backend/justfile"
	unset CARGO_NET_GIT_FETCH_WITH_CLI
	for pair in "ensure-ct-mcr ct-mcr" "ensure-ct-native-replay ct-native-replay"; do
		read -r recipe name <<<"$pair"
		rm -f "$work/fetch"
		rc=0
		CT_CODETRACER_NATIVE_RECORDER_SIBLING="$ws/codetracer-native-recorder" \
			CT_CODETRACER_NATIVE_BACKEND_SIBLING="$ws/codetracer-native-backend" \
			just "$recipe" >"$work/out" 2>&1 || rc=$?
		reported "just $recipe" "$name" "$rc" "$want" "$work/out"
		[ "$(cat "$work/fetch")" = true ] || fail "just $recipe lets cargo fetch without git's login"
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
# `nix`, and without. The step prints and uploads the suite's log. The build
# runs only when the suite was handed the replay server.
{
	echo 'set -uo pipefail'
	for fn in log timestamp selector_test_location selector_to_rr_test_file run_test; do
		awk -v n="$fn() {" 'index($0, n) == 1 { p = 1 } p { print } p && (/^}/ || (/}$/ && index($0, n) == 1)) { exit }' scripts/run-cross-repo-tests.sh
	done
	# shellcheck disable=SC2016 # expanded by the script written here
	echo 'find_rr_backend_repo() { echo "$BACKEND"; }
warn() { echo "$*" >&2; }
build_replay_server() { echo /planted/replay-server; }
CT_NATIVE_REPLAY_PATH=/none SOFT_MODE= OVERALL_EXIT=0 PASSED=() FAILED=() SKIPPED=()
for selector in "$@"; do run_test "$selector"; done
exit "$OVERALL_EXIT"'
} >"$work/run-suite.sh"
backend="$work/flow-backend"
mkdir -p "$backend" "$work/flow-bin"
# shellcheck disable=SC2016 # expanded by the stand-in
printf '#!/usr/bin/env bash\ngrep -oE "CODETRACER_HOME=[^; ]+" <<<"$* CODETRACER_HOME=${CODETRACER_HOME:-}" | head -n 1 >>"${HOMES:-/dev/null}"\ncase "$* REPLAY_SERVER_BIN=${REPLAY_SERVER_BIN:-}" in\n*REPLAY_SERVER_BIN=/planted/replay-server*) exec "%s/build" ;;\nesac\nexit 9\n' "$work" |
	tee "$work/flow-bin/cargo" >"$work/flow-bin/nix"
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
				CODETRACER_HOME="$work/flow-home" \
				bash "$work/run-suite.sh" "$selector" >"$work/out" 2>&1 || rc=$?
			[ "$rc" -eq 0 ] || rc="$want"
			cat "$work/flow-logs"/*.log >>"$work/out"
			reported "$selector, $shape" "$selector" "$rc" "$want" "$work/out"
		done
	done
	rm -f "$backend/flake.nix"
done
# ct-native-replay counts the free tier's replays in CODETRACER_HOME, so each
# suite of a run gets an empty one, whatever became of the suite before it.
for shape in "without a flake.nix" "with a flake.nix"; do
	[ "$shape" = "without a flake.nix" ] || : >"$backend/flake.nix"
	for want in 0 7; do
		rm -rf "$work/flow-logs" "$work/flow-home" "$work/homes"
		mkdir -p "$work/flow-logs"
		env PLANTED_RC="$want" PATH="$work/flow-bin:$PATH" BACKEND="$backend" REPO_ROOT="$repo" LOG_DIR="$work/flow-logs" \
			CODETRACER_HOME="$work/flow-home" HOMES="$work/homes" \
			bash "$work/run-suite.sh" c-flow d-flow pascal-flow >"$work/out" 2>&1 || :
		homes="$(sed -n "s,^CODETRACER_HOME=$work/flow-home/,,p" "$work/homes" 2>/dev/null | sort -u | tr '\n' ' ')"
		if [ "$homes" = "s0 s1 s2 " ] && [ "$(cd "$work/flow-home" && find . -type f | sort | tr '\n' ' ')" = "./s0/.codetracer-test-home ./s1/.codetracer-test-home ./s2/.codetracer-test-home " ]; then
			ok "three suites that exit $want have three empty homes, $shape"
		else
			fail "three suites that exit $want, $shape: homes '$homes': $(cat "$work/out")"
		fi
	done
	rm -f "$backend/flake.nix"
done

echo "== where a workflow's output is kept"
kept="$work/home/.local/state/codetracer-build-output"
mkdir -p "$kept/old-1-job" "$kept/new-1-job"
touch -d '8 days ago' "$kept/old-1-job"
# shellcheck disable=SC2016 # expanded by the inner bash
(umask 022 && env HOME="$work/home" GITHUB_ACTIONS=true GITHUB_RUN_ID=41 GITHUB_RUN_ATTEMPT=2 GITHUB_JOB=lane RUNNER_TEMP="$work/rt" \
	ci/lib/build-quietly.sh "a tool" bash -c 'echo planted; : >"$1"' made "$work/made") >"$work/out" 2>&1
file="$(find "$kept/41-2-lane" -type f -name 'a-tool.*')"
if [ "$(cat "$file")" = planted ] && [ "$(stat -c %a "$kept" "$kept/41-2-lane" "$file" | tr '\n' ' ')" = "700 700 600 " ] && [ ! -e "$work/rt" ]; then
	ok "one folder for the run and job, for this user alone, outside RUNNER_TEMP"
else
	fail "not kept as described: $(find "$work/home" -printf '%m %P\n')"
fi
if [ ! -e "$kept/old-1-job" ] && [ -e "$kept/new-1-job" ]; then ok "a folder older than seven days is removed, a newer one stays"; else fail "wrong folders removed: $(ls "$kept")"; fi
if [ "$(stat -c %a "$work/made")" = 644 ]; then ok "what the build makes keeps its permissions"; else fail "the build ran with another umask"; fi

# Without a writable home it is a new folder under RUNNER_TEMP.
mkdir -p "$work/rt"
: >"$work/no-home"
HOME="$work/no-home" RUNNER_TEMP="$work/rt" ci/lib/build-quietly.sh "a tool" echo planted >"$work/out" 2>&1
if [ "$(cat "$work/rt"/build-output.*/output.log)" = planted ] && [ "$(stat -c %a "$work/rt"/build-output.*)" = 700 ] && [ "$(wc -l <"$work/out")" -eq 1 ]; then
	ok "without a writable home, a folder for this user alone under RUNNER_TEMP"
else
	fail "without a writable home: $(cat "$work/out")"
fi

echo "== the visual replay's own tests, one line each"
sed -n "/<<'VISUAL_REPLAY_COMMAND'/,/^VISUAL_REPLAY_COMMAND/p" ci/test/visual-replay-gate.sh | sed '1d;$d' >"$work/gate-body.sh"
mkdir -p "$work/gate/scripts" "$work/gate-bin"
# shellcheck disable=SC2016 # the stand-in's own text
echo 'visual_replay_run_nim_suite() { shift; "$@"; }' >"$work/gate-lib.sh"
for tool in nimble just; do printf '#!/usr/bin/env bash\necho %s\n' "$marker" >"$work/gate-bin/$tool"; done
cp "$work/gate-bin/just" "$work/gate/scripts/install-native-replay-companion.sh"
cp "$work/build" "$work/gate-bin/nim"
chmod +x "$work/gate-bin"/* "$work/gate/scripts"/*
for want in 0 7; do
	: >"$work/results"
	rc=0
	(cd "$work/gate" && env PLANTED_RC="$want" PATH="$work/gate-bin:$PATH" REPO_ROOT="$repo" BUILD_QUIETLY="$repo/ci/lib/build-quietly.sh" \
		CODETRACER_VISUAL_REPLAY_GATE_LIB="$work/gate-lib.sh" VISUAL_REPLAY_RESULTS="$work/results" bash "$work/gate-body.sh") >"$work/out" 2>&1 || rc=$?
	names="$(sed -nE "s/^(test_[a-z_]+): (pass|fail) \(exit $want, .*/\1/p" "$work/results" | wc -l)"
	if [ "$rc" -eq "$want" ] && [ "$names" -eq $((want == 0 ? 7 : 1)) ] && [ ! -s "$work/out" ] && ! grep -q "$marker" "$work/results"; then
		ok "exit $want: $names named, nothing printed"
	else
		fail "exit $rc, not $want; $names named: $(cat "$work/out" "$work/results")"
	fi
done
rm -rf "$work/built" "$kept_here"

echo "== the zgui lane's failures"
# lane_excerpt and lane_full_output as the runner defines them.
awk '/^lane_quiet=0/ { p = 1 } p { print } /^lane_full_output/ { e = 1 } e && /^}/ { exit }' ci/lib/run-nim-test-lane.sh >"$work/lane.sh"
for lane in zgui gpui; do
	# shellcheck disable=SC2016 # expanded by the inner bash
	env HOME="$work/home" GITHUB_ACTIONS=true GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=0 GITHUB_JOB="$lane" lane="$lane" repo_root="$repo" bash -c '
		source "$1"
		echo planted-source | lane_excerpt
		lane_full_output a.nim "compiler output" planted-source' lane "$work/lane.sh" >"$work/out" 2>&1
	case "$lane:$(grep -c planted-source "$work/out"):$(cat "$kept/42-0-$lane"/* 2>/dev/null | grep -c planted-source)" in
	zgui:0:1) ok "in a workflow the zgui lane keeps the text" ;;
	gpui:2:0) ok "another lane prints it" ;;
	*) fail "$lane lane: $(cat "$work/out")" ;;
	esac
done
# In the functions that compile, run and score a file or a batch, with pipelines
# joined: the captured text is printed through these functions alone.
prints="$(awk '/^lane_(score_output|run_one_file|run_batch[a-z_]*)\(\)/ { p = 1 } p && !/^[ \t]*#/ { line = line $0; if (sub(/[|\\]$/, "|", line)) next; print line; line = "" } /^}/ { p = 0 }' ci/lib/run-nim-test-lane.sh |
	grep -E 'printf .%s.n. "\$\{(compile_output|output|kf_out)\}"' | grep -vE '="\$\(|\$\(printf|>"\$\{bout\}"$')"
if [ "$(wc -l <<<"$prints")" -ge 10 ] && ! grep -vE 'lane_excerpt *$' <<<"$prints" &&
	! grep -nE "sed .*teardown\.out" ci/lib/run-nim-test-lane.sh &&
	! grep -nE '(echo|printf) .*\$\([^)]*\$\{(compile_output|output|kf_out)' ci/lib/run-nim-test-lane.sh; then
	ok "every excerpt goes through lane_excerpt"
else
	fail "an excerpt goes round lane_excerpt"
fi

echo "== every command that enters one of these repositories"
if python3 -I ci/test/quiet-siblings.py >"$work/out" 2>&1; then ok "$(cat "$work/out")"; else fail "in the open:"$'\n'"$(cat "$work/out")"; fi
# Each way in, planted in a tree of its own, is found.
mkdir -p "$work/tree/ci" "$work/tree/.github/workflows"
: >"$work/tree/justfile"
: >"$work/tree/ci/none"
mkdir "$work/tree/scripts"
: >"$work/tree/scripts/none"
git -C "$work/tree" init -q
cat >"$work/tree/ci/planted.sh" <<'SH'
(cd ../codetracer-native-recorder && just build)
nix develop ../codetracer-native-backend --command cargo test
dir="$PWD/../isonim-zgui"
deep="$dir/rust"
cargo build --manifest-path "$deep/Cargo.toml"
direnv exec "$dir" true
(
	cd "$dir"
	export X=1
	cargo test
)
just --justfile "$dir/justfile" test
cargo build
cd ../isonim && just test
bash ../codetracer-native-recorder/ct_emulator/build_native_api.sh
../codetracer-launcher/build.sh
nim c ../codetracer-native-recorder/ct_cli/src/ct_cli.nim
git -C "$dir" log --oneline -1
git -C "$dir" checkout main
git -C "$dir" checkout --quiet main
(
	cd "$dir"
	bash build.sh
	./build.sh
	python3 x.py
)
echo done
cargo test --manifest-path "$native_backend_repo/Cargo.toml"
echo "run: cd $dir && just test"
echo "$(cd "$dir" && just version)"
SH
# shellcheck disable=SC2016 # a workflow's own expression
printf 'jobs:\n  a:\n    steps:\n      - name: x\n        working-directory: ../codetracer-visual-replay\n        run: just test\n      - run: git -C "${{ github.workspace }}/../codetracer-rr" submodule update\n' >"$work/tree/.github/workflows/planted.yml"
git -C "$work/tree" add -A
python3 -I ci/test/quiet-siblings.py --root "$work/tree" >"$work/out" 2>&1
found="$(grep -oE 'planted\.(sh|yml):[0-9]+' "$work/out" | tr '\n' ' ')"
if [ "$found" = "planted.yml:6 planted.yml:7 $(printf 'planted.sh:%s ' 1 2 5 6 10 12 15 16 17 18 19 23 24 25 28 30)" ]; then
	ok "each planted way in is found, and nothing else"
else
	fail "found: $found"
fi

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
# `quietly` is a function over the wrapper; a
# --print-out-paths line reads the paths of a package built the line before;
# cross-repo-tests.yml's build in codetracer's own shell is the shell trace
# writer's.
# shellcheck disable=SC2016 # patterns over the scripts' own text
in_the_open() {
	local packages='nix build [^|;&]*(#ct-native-replay|#codetracer(-host-image)?["'"'"' ]|#codetracer(-host-image)?$|"\$CT_NIX_PACKAGE"|"\$\{target\}")'
	local recipes='just[^|;&]* build-ct-mcr|just build-mcr|just sign-macos-binary|just "?\$backend_target|\$just_bin.? \$backend_target|cd "\$sibling" && just |backend/target" .*just build'
	local compilers='cargo build --bin ct-native-replay|(CLONE_DIR\}?|rr_repo|zgui_rust\}?)["'"'"'] && [^)]*cargo build|codetracer-visual-replay-shell|-o:ct_mcr\.exe|-o:ct_interpose/|codetracer-launcher-shell|-d:zguiShimPath|lane-provision\.sh: [[:space:]]*nix develop --no-write-lock-file --command bash -c .$|#sessionctl'
	local rest='\$\{?backend\}?" submodule update|(native_replay|CODETRACER_NATIVE_REPLAY)\}?" license generate|visual_(replay|record)_command"$'
	grep -E -- "$packages|$recipes|$compilers|$rest" |
		grep -vE 'build-quietly\.sh|"?\$\{?quietly\}?"|BUILD_QUIETLY|--print-out-paths|^\.github/workflows/cross-repo-tests\.yml: +nix develop \.#devShells|echo |read -r|^scripts/build-siblings\.sh:[^:]*"just build-ct-mcr"|^ci/test/visual-replay-gate\.sh: quietly '
}
files="$(git ls-files .github ci scripts justfile | grep -vE -- '-test\.(sh|py)$|/quiet-siblings\.py$|\.(md|txt|json|tsv)$')"
all="$(while IFS= read -r f; do logical_lines "$f"; done <<<"$files")"

# The scan sees each wrapped build once its wrapper is taken away. The steps
# that fetch the emulator's dependencies or submodules are quiet-siblings.py's, as is the
# recorder's dev shell, and the lane
# runner's `cat` and the definition of the gate's `quietly` build nothing.
# shellcheck disable=SC2016 # patterns over the scripts' own text
wrapped="$(grep -vE "the emulator's (dependencies|library)|the recorder's dev shell|run-nim-test-lane\.sh: .* cat |cargo fetch\" cat |native-backend\" submodule |git submodule update --recursive|\"\\\$@\"" <<<"$all" | grep -cE '(build-quietly\.sh"?|"\$\{?quietly\}?"|"\$BUILD_QUIETLY") +("[^"]*"|[a-z_-]+) ')"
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
