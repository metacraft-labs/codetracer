#!/usr/bin/env bash
# =============================================================================
# Contract: the ViewModel job clones the trace reader at the commit flake.lock
# locks, read from flake.lock when the job runs, so the two cannot drift.
#
#   bash ci/test/viewmodel-reader-pin-test.sh
#
# WHY THIS FILE EXISTS
#   `.github/workflows/viewmodel-tests.yml` clones codetracer-trace-format-nim
#   beside the checkout, and the request-panel suites read real trace
#   containers through it. The clone named `ref: dev`, a branch tip, while
#   flake.lock (and repro.lock, which ci/test/sibling-provisioning-test.sh
#   holds equal to it) locks one commit of that repository: the suites could
#   read traces through a reader the lock never named. The clone now takes its
#   ref from a step that reads flake.lock, and this suite keeps it that way.
#
# WHAT IT ASSERTS, over the live workflow and this commit's flake.lock
#   1. The `viewmodel-tests` job has exactly one clone-repo step of
#      metacraft-labs/codetracer-trace-format-nim.
#   2. Its ref is `${{ steps.<id>.outputs.<key> }}`. A branch is a tip, not a
#      pin; a literal SHA is a second copy of the pin, stale at the next lock
#      bump.
#   3. Step <id> is in the same job, BEFORE the clone, and cannot be skipped
#      (no `if:`, and no `continue-on-error:` other than `false`); it is a
#      bash `run:` step at the checkout root. A skipped or unresolved step output is the empty
#      string, and clone-repo given an empty ref checks out the repository's
#      default branch without a word: metacraft-github-actions'
#      authenticated-clone.sh only checks out a revision it was given.
#   4. Its script, run here against this commit's flake.lock, writes
#      `<key>=<the commit flake.lock locks for the root input
#      codetracer-trace-format-nim>`.
#   5. Run against a copy of flake.lock that locks the input at another
#      commit, it writes that commit: the revision comes from the lock, not
#      from a copy of it in the script.
#   6. Run against a flake.lock without the input, it fails, rather than hand
#      the clone an empty or "null" ref.
#
# SELF-TEST. Each way of getting that wiring wrong is planted in a scratch
# workflow, against a scratch lock, and must be refused for its own reason;
# a correct scratch workflow must pass. Without that, a parser that matched
# nothing would report the real workflow clean.
#
# Needs bash, awk, jq and coreutils, so it runs on the stock runner of
# `ci-contract-suites` in codetracer.yml.
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly WORKFLOW="$REPO_ROOT/.github/workflows/viewmodel-tests.yml"
readonly LOCK="$REPO_ROOT/flake.lock"
readonly JOB=viewmodel-tests
readonly CLONED_REPO=metacraft-labs/codetracer-trace-format-nim
readonly FLAKE_INPUT=codetracer-trace-format-nim

for tool in awk jq mktemp timeout tr; do
	if ! command -v "$tool" >/dev/null 2>&1; then
		echo "FAIL: '$tool' is not on PATH, so this suite cannot run" >&2
		exit 2
	fi
done

SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT

failures=0
ok() { echo "  ok   $*"; }
fail() {
	local line
	echo "  FAIL $1"
	shift
	for line in "$@"; do echo "         $line"; done
	failures=$((failures + 1))
}

# ---------------------------------------------------------------------------
# flake.lock access
#
# An input declared with `follows` is locked as a PATH of input names walked
# from the root, not as a node key: the same walk as `flake_rev` in
# ci/test/sibling-provisioning-test.sh.
# https://nix.dev/manual/nix/latest/command-ref/new-cli/nix3-flake.html#lock-files
# ---------------------------------------------------------------------------
# shellcheck disable=SC2016 # a jq program: its `$` are jq's
readonly JQ_DEFS='
	def node_of($lock; $ref):
		if ($ref | type) == "string" then $ref
		else reduce $ref[] as $input ($lock.root;
			node_of($lock; $lock.nodes[.].inputs[$input]))
		end;
	def input_node($name):
		. as $lock
		| ($lock.nodes[$lock.root].inputs[$name] // null) as $ref
		| if $ref == null then null else node_of($lock; $ref) end;'

locked_rev() { # $1 = lock, $2 = root input -> the commit it is locked at
	# shellcheck disable=SC2016 # a jq program
	jq -r --arg name "$2" "$JQ_DEFS"'
		input_node($name) as $node
		| if $node == null then empty
		  else (.nodes[$node].locked.rev // empty) end' "$1" 2>/dev/null
}

relock() { # $1 = lock, $2 = root input, $3 = commit, $4 = out
	# shellcheck disable=SC2016 # a jq program
	jq --arg name "$2" --arg rev "$3" "$JQ_DEFS"'
		input_node($name) as $node | .nodes[$node].locked.rev = $rev' \
		"$1" >"$4"
}

unlock() { # $1 = lock, $2 = root input, $3 = out: the lock without it
	jq --arg name "$2" 'del(.nodes[.root].inputs[$name])' "$1" >"$3"
}

# ---------------------------------------------------------------------------
# The workflow's steps
#
# Splits job $JOB of workflow $1 into steps, one record per step, its fields
# separated by \037 (not whitespace, so `read` keeps an empty field):
#
#   index, line, id, uses, with.repo, with.ref, if, continue-on-error,
#   shell, working-directory, run: kind (none | literal | folded | inline)
#
# and writes each step's run: script to $2/<index>.run. Comments and blank
# lines outside a run: block are skipped; a scalar loses its quotes and any
# trailing comment.
# ---------------------------------------------------------------------------
parse_steps() {
	awk -v job="$JOB" -v dir="$2" '
		function indent_of(s) { match(s, /^ */); return RLENGTH }
		function scalar(v) {
			sub(/^[ \t]+/, "", v)
			if (v ~ /^"/) { sub(/^"/, "", v); sub(/".*$/, "", v); return v }
			if (v ~ /^\047/) { sub(/^\047/, "", v); sub(/\047.*$/, "", v); return v }
			sub(/[ \t]+#.*$/, "", v)
			sub(/[ \t]+$/, "", v)
			return v
		}
		function flush() {
			if (open)
				printf "%d\037%d\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n",
					n, at, id, uses, repo, ref, cond, coe, sh, wd, runkind
			open = 0
		}
		function start_step() {
			flush()
			n++; at = NR; open = 1; inwith = 0
			id = uses = repo = ref = cond = coe = sh = wd = ""
			runkind = "none"
		}
		function end_run() {
			if (inrun) close(runfile)
			inrun = 0; held = 0
		}
		{
			line = $0
			ind = indent_of(line)
			text = substr(line, ind + 1)
			blank = (text ~ /^[ \t]*$/)
		}
		# A run: block keeps its blank lines and its comments.
		inrun {
			if (blank) { held++; next }
			if (ind > keyind) {
				if (bodyind < 0) bodyind = ind
				for (; held > 0; held--) print "" > runfile
				print substr(line, bodyind + 1) > runfile
				next
			}
			end_run()
		}
		blank || text ~ /^#/ { next }
		ind == 0 { flush(); injobs = (text ~ /^jobs:[ \t]*$/); injob = 0; next }
		injobs && ind == 2 {
			flush()
			injob = (text ~ ("^" job ":[ \t]*(#.*)?$"))
			stepsind = -1; itemind = -1; stepsdone = 0
			next
		}
		!injob || stepsdone { next }
		stepsind < 0 { if (text ~ /^steps:[ \t]*$/) stepsind = ind; next }
		ind <= stepsind { flush(); stepsdone = 1; next }
		text ~ /^-( |$)/ && (itemind < 0 || ind == itemind) {
			itemind = ind
			start_step()
			text = substr(text, 3)
			ind = itemind + 2
		}
		!open { next }
		ind == itemind + 2 && match(text, /^[A-Za-z_-]+:/) {
			key = substr(text, 1, RLENGTH - 1)
			val = substr(text, RLENGTH + 1)
			inwith = (key == "with")
			if (key == "id") id = scalar(val)
			else if (key == "uses") uses = scalar(val)
			else if (key == "if") { cond = scalar(val); if (cond == "") cond = "(a block)" }
			else if (key == "continue-on-error") coe = scalar(val)
			else if (key == "shell") sh = scalar(val)
			else if (key == "working-directory") wd = scalar(val)
			else if (key == "run") {
				runfile = dir "/" n ".run"
				printf "" > runfile
				v = val
				sub(/^[ \t]+/, "", v); sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v)
				if (v ~ /^[|>][-+0-9]*$/) {
					runkind = (v ~ /^\|/) ? "literal" : "folded"
					inrun = 1; keyind = ind; bodyind = -1; held = 0
				} else {
					runkind = "inline"
					print scalar(val) > runfile
					close(runfile)
				}
			}
			next
		}
		inwith && ind == itemind + 4 && match(text, /^[A-Za-z_-]+:/) {
			key = substr(text, 1, RLENGTH - 1)
			val = substr(text, RLENGTH + 1)
			if (key == "repo") repo = scalar(val)
			else if (key == "ref") ref = scalar(val)
		}
		END { end_run(); flush() }
	' "$1"
}

# A directory that stands in for the checkout root with lock $1 as its
# flake.lock: every other top-level entry is a link to the real one, so a
# script that reads the repository beside flake.lock still finds it.
shadow_checkout() {
	local lock="$1" root entry
	root="$(mktemp -d "$SCRATCH/checkout.XXXXXX")"
	for entry in "$REPO_ROOT"/* "$REPO_ROOT"/.[!.]* "$REPO_ROOT"/..?*; do
		[ -e "$entry" ] || [ -L "$entry" ] || continue
		[ "${entry##*/}" = flake.lock ] && continue
		ln -s "$entry" "$root/${entry##*/}"
	done
	cp "$lock" "$root/flake.lock"
	printf '%s\n' "$root"
}

# Runs pin script $1 the way its step does (`bash -e`, or bash's strict
# form for `shell: bash`, per $4) at a checkout root whose flake.lock is $2,
# and prints the value it writes for output $3. Returns 0 when it exited 0
# and wrote that output, 1 when it exited non-zero (printing the end of what
# it said), 2 when it exited 0 without writing it.
# https://docs.github.com/en/actions/writing-workflows/workflow-syntax-for-github-actions#jobsjob_idstepsshell
# https://docs.github.com/en/actions/writing-workflows/choosing-what-your-workflow-does/workflow-commands-for-github-actions#setting-an-output-parameter
run_pin() {
	local script="$1" key="$3" shell="$4" root out said rc
	local -a cmd=(bash -e)
	[ "$shell" = bash ] && cmd=(bash --noprofile --norc -eo pipefail)
	root="$(shadow_checkout "$2")"
	out="$(mktemp "$SCRATCH/output.XXXXXX")"
	said="$(mktemp "$SCRATCH/said.XXXXXX")"
	(cd "$root" && GITHUB_OUTPUT="$out" timeout 60 "${cmd[@]}" "$script") >"$said" 2>&1
	rc=$?
	if [ "$rc" -ne 0 ]; then
		printf 'exit %s: %s' "$rc" "$(tail -n 2 "$said" | tr '\n' ' ')"
		return 1
	fi
	awk -v k="$key" '
		index($0, k "=") == 1 { v = substr($0, length(k) + 2); found = 1 }
		END { if (!found) exit 1; print v }' "$out" || return 2
}

# ---------------------------------------------------------------------------
# The contract
#
# Prints one line per way workflow $1 lets the reader's clone differ from
# what lock $2 locks, and returns 0 when there is none.
# ---------------------------------------------------------------------------
check_wiring() {
	local wf="$1" lock="$2" dir records want
	dir="$(mktemp -d "$SCRATCH/steps.XXXXXX")"
	if ! records="$(parse_steps "$wf" "$dir")"; then
		echo "awk could not read $wf"
		return 1
	fi
	want="$(locked_rev "$lock" "$FLAKE_INPUT")"
	if ! [[ $want =~ ^[0-9a-f]{40}$ ]]; then
		echo "$lock locks no commit for the root input $FLAKE_INPUT" \
			"('${want:-<none>}'); a lock or parse failure, not a" \
			"statement about the workflow"
		return 1
	fi

	local -A index_of=() line_of=() cond_of=() coe_of=() shell_of=() wd_of=() run_of=()
	local -a clones=() problems=()
	local n at id uses repo ref cond coe sh wd runkind steps=0
	while IFS=$'\037' read -r n at id uses repo ref cond coe sh wd runkind; do
		[ -n "$n" ] || continue
		steps=$((steps + 1))
		if [ -n "$id" ]; then
			[ -z "${index_of[$id]+set}" ] ||
				problems+=("two steps have id '$id' (lines ${line_of[$id]} and $at)")
			index_of[$id]="$n" line_of[$id]="$at" cond_of[$id]="$cond"
			coe_of[$id]="$coe" shell_of[$id]="$sh" wd_of[$id]="$wd"
			run_of[$id]="$runkind"
		fi
		if [[ $uses == */clone-repo@* && $repo == "$CLONED_REPO" ]]; then
			clones+=("$n"$'\037'"$at"$'\037'"$ref")
		fi
	done <<<"$records"

	if [ "$steps" -eq 0 ]; then
		echo "found no steps in job '$JOB' of ${wf##*/}: the job was renamed," \
			"or the parser matched nothing"
		return 1
	fi
	if [ "${#clones[@]}" -ne 1 ]; then
		echo "job '$JOB' has ${#clones[@]} clone-repo steps of $CLONED_REPO;" \
			"expected exactly one"
		return 1
	fi

	local clone_n clone_at where
	IFS=$'\037' read -r clone_n clone_at ref <<<"${clones[0]}"
	where="${wf##*/}:$clone_at"
	local re='^\$\{\{[[:space:]]*steps\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+)[[:space:]]*\}\}$'
	if [[ $ref =~ ^[0-9a-f]{40}$ ]]; then
		echo "$where: the clone names the literal commit $ref, a second copy" \
			"of flake.lock's pin that goes stale when the lock moves; take" \
			"it from a step that reads flake.lock"
		return 1
	elif [[ $ref == *"\${{"* ]] && ! [[ $ref =~ $re ]]; then
		echo "$where: the clone's ref '$ref' is not a step output of this job"
		return 1
	elif ! [[ $ref =~ $re ]]; then
		echo "$where: the clone names '${ref:-<no ref>}', a branch or tag" \
			"tip, not the commit flake.lock locks"
		return 1
	fi
	[[ $ref =~ $re ]]
	local pin="${BASH_REMATCH[1]}" key="${BASH_REMATCH[2]}"
	if [ -z "${index_of[$pin]+set}" ]; then
		echo "$where: the clone's ref reads steps.$pin, but job '$JOB' has" \
			"no step with id '$pin', so the ref is empty and the clone" \
			"takes the default branch"
		return 1
	fi

	local at_pin="${wf##*/}:${line_of[$pin]}"
	[ "${index_of[$pin]}" -lt "$clone_n" ] ||
		problems+=("$at_pin: step '$pin' runs after the clone, which then reads an empty ref and takes the default branch")
	[ -z "${cond_of[$pin]}" ] ||
		problems+=("$at_pin: step '$pin' has an if: (${cond_of[$pin]}); a skipped step's outputs are empty, and so is the clone's ref")
	case "${coe_of[$pin]}" in
	'' | false) ;;
	*) problems+=("$at_pin: step '$pin' has continue-on-error: ${coe_of[$pin]}; when it fails the clone runs with an empty ref") ;;
	esac
	case "${shell_of[$pin]}" in
	'' | bash) ;;
	*) problems+=("$at_pin: step '$pin' runs in '${shell_of[$pin]}'; this suite runs its script in bash, as the step does without a shell:") ;;
	esac
	[ -z "${wd_of[$pin]}" ] ||
		problems+=("$at_pin: step '$pin' sets working-directory: ${wd_of[$pin]}; this suite runs its script at the checkout root, beside flake.lock")
	case "${run_of[$pin]}" in
	literal | inline) ;;
	*) problems+=("$at_pin: step '$pin' has no literal run: script (it has: ${run_of[$pin]})") ;;
	esac
	if [ "${#problems[@]}" -gt 0 ]; then
		printf '%s\n' "${problems[@]}"
		return 1
	fi

	# What its script does, against this lock and two variants of it.
	local script="$dir/${index_of[$pin]}.run" sh_of_pin="${shell_of[$pin]}"
	local got other variant rc
	got="$(run_pin "$script" "$lock" "$key" "$sh_of_pin")"
	rc=$?
	if [ "$rc" -eq 1 ]; then
		problems+=("$at_pin: step '$pin' fails against ${lock##*/}: $got")
	elif [ "$rc" -eq 2 ]; then
		problems+=("$at_pin: step '$pin' did not write $key= against ${lock##*/}")
	elif [ "$got" != "$want" ]; then
		problems+=("$at_pin: step '$pin' writes $key=$got, but flake.lock locks $FLAKE_INPUT at $want")
	fi

	# Every hex digit moved by one, so certainly another commit.
	other="$(printf '%s' "$want" | tr '0123456789abcdef' '123456789abcdef0')"
	variant="$dir/relocked.lock"
	if ! relock "$lock" "$FLAKE_INPUT" "$other" "$variant"; then
		problems+=("could not write a copy of ${lock##*/} that locks $FLAKE_INPUT at $other")
	else
		got="$(run_pin "$script" "$variant" "$key" "$sh_of_pin")"
		rc=$?
		[ "$rc" -eq 0 ] && [ "$got" = "$other" ] ||
			problems+=("$at_pin: step '$pin' does not follow flake.lock: with $FLAKE_INPUT locked at $other it wrote $key=${got:-<nothing>} (status $rc)")
	fi

	variant="$dir/unlocked.lock"
	if ! unlock "$lock" "$FLAKE_INPUT" "$variant"; then
		problems+=("could not write a copy of ${lock##*/} without $FLAKE_INPUT")
	else
		got="$(run_pin "$script" "$variant" "$key" "$sh_of_pin")"
		rc=$?
		[ "$rc" -eq 1 ] ||
			problems+=("$at_pin: with no $FLAKE_INPUT input in flake.lock, step '$pin' exited 0 and wrote $key=${got:-<nothing>}; it must fail instead")
	fi

	if [ "${#problems[@]}" -gt 0 ]; then
		printf '%s\n' "${problems[@]}"
		return 1
	fi
	echo "takes $FLAKE_INPUT at $want from step '$pin', which reads it from flake.lock"
}

# ---------------------------------------------------------------------------
# Self-test: every way of getting the wiring wrong is refused for its reason
# ---------------------------------------------------------------------------
echo "the contract refuses every planted way the clone can leave the lock"

readonly WANT_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
readonly WANT_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
# flake.lock's shape where it matters: the root input, and the same
# repository locked again, at another commit, as another flake's input.
cat >"$SCRATCH/scratch.lock" <<JSON
{
  "nodes": {
    "root": {
      "inputs": {
        "codetracer-trace-format-nim": "codetracer-trace-format-nim",
        "reprobuild": "reprobuild"
      }
    },
    "codetracer-trace-format-nim": {
      "locked": { "type": "github", "owner": "metacraft-labs",
        "repo": "codetracer-trace-format-nim", "rev": "$WANT_A" }
    },
    "reprobuild": {
      "inputs": { "ct-trace-format-src": "ct-trace-format-src" },
      "locked": { "type": "github", "owner": "metacraft-labs",
        "repo": "reprobuild", "rev": "cccccccccccccccccccccccccccccccccccccccc" }
    },
    "ct-trace-format-src": {
      "locked": { "type": "github", "owner": "metacraft-labs",
        "repo": "codetracer-trace-format-nim", "rev": "$WANT_B" }
    }
  },
  "root": "root",
  "version": 7
}
JSON

if [ "$(locked_rev "$SCRATCH/scratch.lock" "$FLAKE_INPUT")" = "$WANT_A" ]; then
	ok "the scratch lock reads back: $FLAKE_INPUT at $WANT_A"
else
	fail "the scratch lock reads back" \
		"locked_rev gave '$(locked_rev "$SCRATCH/scratch.lock" "$FLAKE_INPUT")', not $WANT_A"
fi

# The pin scripts the planted steps run.
# shellcheck disable=SC2016 # scripts for the planted steps, not this shell
{
	readonly GOOD_PIN='set -euo pipefail
rev="$(jq -er '"'"'.nodes[.nodes[.root].inputs["codetracer-trace-format-nim"]].locked.rev'"'"' flake.lock)"
[[ "${rev}" =~ ^[0-9a-f]{40}$ ]] || exit 1
echo "rev=${rev}" >> "${GITHUB_OUTPUT}"'
	readonly COPIED_PIN='echo "rev='"$WANT_A"'" >> "${GITHUB_OUTPUT}"'
	readonly WRONG_NODE_PIN='rev="$(jq -er '"'"'.nodes["ct-trace-format-src"].locked.rev'"'"' flake.lock)"
echo "rev=${rev}" >> "${GITHUB_OUTPUT}"'
	readonly TOLERANT_PIN='rev="$(jq -r '"'"'.nodes[.nodes[.root].inputs["codetracer-trace-format-nim"]].locked.rev'"'"' flake.lock 2>/dev/null || true)"
echo "rev=${rev}" >> "${GITHUB_OUTPUT}"'
}

# A scratch workflow with the real job's shape: $1 = name, $2 = the pin
# step's script, $3 = the clone's ref, $4 = one more line for the pin step
# (or ''), $5 = the order: pin-clone, clone-pin or pin-clone-clone.
plant() {
	local out="$SCRATCH/$1.yml" script="$2" ref="$3" extra="$4" order="$5" line
	local -a pin=("      - name: Read the reader pin" "        id: reader_pin")
	[ -z "$extra" ] || pin+=("        $extra")
	pin+=("        run: |")
	while IFS= read -r line; do pin+=("          $line"); done <<<"$script"
	# shellcheck disable=SC2016 # the path is a workflow expression, kept literal
	local -a clone=(
		"      - name: Clone the reader"
		"        uses: metacraft-labs/metacraft-github-actions/clone-repo@dev"
		"        with:"
		"          repo: $CLONED_REPO"
		"          ref: $ref"
		'          path: ${{ github.workspace }}/../codetracer-trace-format-nim'
	)
	{
		printf '%s\n' "name: scratch" "on:" "  workflow_call:" "jobs:" \
			"  $JOB:" "    runs-on: [self-hosted, linux, x64]" "    steps:" \
			"      - name: Checkout" "        uses: actions/checkout@v5"
		case "$order" in
		pin-clone) printf '%s\n' "${pin[@]}" "${clone[@]}" ;;
		clone-pin) printf '%s\n' "${clone[@]}" "${pin[@]}" ;;
		pin-clone-clone) printf '%s\n' "${pin[@]}" "${clone[@]}" "${clone[@]}" ;;
		esac
		printf '%s\n' "  another-job:" "    runs-on: ubuntu-latest" "    steps:" \
			"      - run: true"
	} >"$out"
	printf '%s\n' "$out"
}

# shellcheck disable=SC2016 # a workflow expression, not this shell's
readonly PIN_REF='${{ steps.reader_pin.outputs.rev }}'
# name | pin script | clone ref | extra pin line | order | the reason it is refused
# (an empty reason: it must pass)
while IFS='|' read -r name script ref extra order reason; do
	[ -n "$name" ] || continue
	case "$script" in
	good) script="$GOOD_PIN" ;;
	copied) script="$COPIED_PIN" ;;
	wrong-node) script="$WRONG_NODE_PIN" ;;
	tolerant) script="$TOLERANT_PIN" ;;
	esac
	[ "$ref" != pin ] || ref="$PIN_REF"
	wf="$(plant "$name" "$script" "$ref" "$extra" "$order")"
	said="$(check_wiring "$wf" "$SCRATCH/scratch.lock")"
	rc=$?
	if [ -z "$reason" ]; then
		if [ "$rc" -eq 0 ]; then
			ok "$name: accepted"
		else
			fail "$name: a correct wiring must be accepted" "$said"
		fi
	elif [ "$rc" -ne 0 ] && [[ $said == *"$reason"* ]]; then
		ok "$name: refused ($reason)"
	else
		fail "$name: must be refused because of: $reason" \
			"check_wiring returned $rc and said: ${said:-<nothing>}"
	fi
done <<'CASES'
correct|good|pin||pin-clone|
branch ref|good|dev||pin-clone|a branch or tag tip
literal commit ref|good|aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa||pin-clone|literal commit
ref from an unknown step|good|${{ steps.no_such_step.outputs.rev }}||pin-clone|no step with id 'no_such_step'
ref from another expression|good|${{ inputs.reader-ref }}||pin-clone|is not a step output
ref names an output the step does not write|good|${{ steps.reader_pin.outputs.sha }}||pin-clone|did not write sha=
pin step after the clone|good|pin||clone-pin|runs after the clone
conditional pin step|good|pin|if: ${{ github.event_name == 'push' }}|pin-clone|has an if:
pin step that may fail|good|pin|continue-on-error: true|pin-clone|continue-on-error: true
pin step in another shell|good|pin|shell: python|pin-clone|runs in 'python'
pin step in another directory|good|pin|working-directory: src|pin-clone|working-directory
pin step that copies the commit|copied|pin||pin-clone|does not follow flake.lock
pin step that reads another node|wrong-node|pin||pin-clone|but flake.lock locks
pin step that tolerates a missing input|tolerant|pin||pin-clone|it must fail instead
two clones of the reader|good|pin||pin-clone-clone|2 clone-repo steps
CASES

# The job and the clone must be found by name, never assumed.
wf="$(plant renamed "$GOOD_PIN" "$PIN_REF" '' pin-clone)"
sed -i "s/^  $JOB:/  renamed-job:/" "$wf"
if ! said="$(check_wiring "$wf" "$SCRATCH/scratch.lock")" &&
	[[ $said == *"found no steps in job"* ]]; then
	ok "renamed job: refused (found no steps)"
else
	fail "renamed job: must be refused because no step was found" "${said:-<nothing>}"
fi
wf="$(plant other-repo "$GOOD_PIN" "$PIN_REF" '' pin-clone)"
sed -i "s|repo: $CLONED_REPO|repo: metacraft-labs/runquota|" "$wf"
if ! said="$(check_wiring "$wf" "$SCRATCH/scratch.lock")" &&
	[[ $said == *"0 clone-repo steps"* ]]; then
	ok "no clone of the reader: refused (0 clone-repo steps)"
else
	fail "no clone of the reader: must be refused" "${said:-<nothing>}"
fi

# ---------------------------------------------------------------------------
# The live workflow against this commit's flake.lock
# ---------------------------------------------------------------------------
echo
echo "${WORKFLOW#"$REPO_ROOT"/} clones the trace reader at flake.lock's commit"
if [ ! -f "$WORKFLOW" ] || [ ! -f "$LOCK" ]; then
	fail "the workflow and flake.lock exist" "missing: $WORKFLOW or $LOCK"
elif said="$(check_wiring "$WORKFLOW" "$LOCK")"; then
	ok "the $JOB clone $said"
else
	mapfile -t lines <<<"$said"
	fail "the $JOB clone of $FLAKE_INPUT is held to flake.lock" "${lines[@]}"
fi

echo
if [ "$failures" -gt 0 ]; then
	echo "$failures failure(s)"
	exit 1
fi
echo "all checks passed"
