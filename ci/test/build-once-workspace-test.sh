#!/usr/bin/env bash
# =============================================================================
# Contract: a CI job that runs `just build-once` provisions the workspace that
# `scripts/require-siblings.sh` requires, and the preflight that says so cannot
# fail silently.
#
# # Why this file exists
#
# `just build-once` -> `scripts/build-once.sh` -> `scripts/require-siblings.sh`
# is the first thing that happens in every desktop-core build, and it refuses
# to start when a repo the Nim/Cargo/cc resolvers reach by RELATIVE PATH is not
# checked out beside this one. That refusal is correct. What has no guard is the
# other side of it: a WORKFLOW that runs `just build-once` in a job whose
# `Setup dev env` clones a workspace the preflight will refuse.
#
# `launcher-recorder-e2e` was exactly that, from the day it was written. It
# provisions the three repos the GATE spans -- codetracer-launcher, one
# recorder, codetracer-trace-format-nim -- and then asks for a desktop core
# that needs eight more. Every run of it that ever reached the build step
# failed there, on all three matrix arms identically, 0.45 seconds in:
#
#     bash scripts/build-once.sh
#     Cannot start the CodeTracer build: 8 required sibling repo(s) are missing.
#       * isonim ... * nim-agents ... * nim-agent-harbor ... * nim-acp
#       * nim-everywhere ... * codetracer-trace-format
#       * codetracer-native-recorder ... * runquota
#     error: Recipe `build-once` failed on line 5 with exit code 1
#
# Nothing language-specific, nothing to do with the workspace lock, and no
# compiler ever started. It is a workspace-shape defect, and a workspace shape
# is a static property of the workflow file -- which is what makes it checkable
# here, in a bash-only lane, instead of on a self-hosted runner forty minutes
# into a queue.
#
# The gate's own "Check the workspace has the shape the driver expects" step
# looks like it would have caught this and does not: it probes the four repos
# the GATE spans, which is a different set from the eleven the BUILD needs. A
# check that validates the repos under test is not a check that the build can
# start.
#
# # What is asserted
#
#   1. The required-sibling table is still parseable out of
#      `scripts/require-siblings.sh` and is non-empty, so a rename cannot turn
#      this suite into a vacuous pass.
#   2. Every workflow job containing a step that runs `just build-once` or
#      `bash scripts/build-once.sh` provisions every name in that table --
#      through a `siblings:` block, through one of this repo's
#      `.github/actions/setup-*-siblings` composites, or through a `clone-repo`
#      step -- except for pairs recorded in KNOWN_GAPS below.
#      A job counts when a non-comment line runs `scripts/build-once.sh` or
#      `just <recipe>` for `build-once` or any justfile recipe whose
#      prerequisites reach it (`test-gui`, ...), read from the justfile.
#      SCOPE, stated rather than implied: a job that reaches build-once through
#      a wrapper SCRIPT is out of its reach. `visual-replay-regression-gate` is
#      the one such job today -- it names `just build-once` only in prose and
#      drives it from ci/, and it happens to provision all nine anyway. A
#      wrapper script is therefore a way to escape this check; adding the
#      wrapper's name to the pattern is how to close that.
#   3. KNOWN_GAPS is shrink-only: a recorded gap that has been fixed must be
#      deleted from the list rather than left to rot, so the exception list
#      cannot quietly become the specification.
#   4. `scripts/require-siblings.sh` PRINTS its diagnosis when it refuses. The
#      script runs under `set -euo pipefail`, and a `grep -c` inside it exits 1
#      when its count is zero -- which killed the script at an assignment, with
#      no output at all, in precisely the environment CI provides (submodules
#      initialised, so the count IS zero). A refusal nobody can read is worse
#      than the late compiler error the whole file exists to pre-empt: the
#      launcher-recorder-e2e logs for d05e45f9 contain the recipe failure and
#      not one word of the report above.
#   5. Every sibling the `ct` compile imports (io-mon, nim-stackable-hooks, via
#      src/ct_test/incremental/io_mon_capture.nim; nim-pty, via
#      src/common/shell_session.nim) is in the REQUIRED tier: the import chain
#      from src/ct/codetracer.nim to the importing module still holds, and the
#      preflight accepts a workspace of exactly the required siblings and
#      refuses one missing any of those repos, by name, even when only the
#      repo's `*_SRC` variable (which a build's environment may not carry) points at a copy.
#
# # No mocks
#
# Assertions 1-3 read `.github/workflows/*.yml` and `scripts/require-siblings.sh`
# as committed. Assertion 4 EXECUTES the real script against a throwaway git
# repository built to reproduce the CI condition exactly -- zero uninitialised
# submodules, no dev-shell markers -- rather than asserting anything about its
# text.
#
# Run: bash ci/test/build-once-workspace-test.sh
# Lane: a step of the `ci-contract-suites` job (stock ubuntu-latest, bash only
#       -- no Nix, no dev shell), alongside ci/test/sibling-provisioning-test.sh.
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly REPO_ROOT
readonly WORKFLOW_DIR="$REPO_ROOT/.github/workflows"
readonly ACTIONS_DIR="$REPO_ROOT/.github/actions"
readonly PREFLIGHT="$REPO_ROOT/scripts/require-siblings.sh"

# -----------------------------------------------------------------------------
# The recorded exceptions: (workflow file | job id | sibling name).
#
# SHRINK-ONLY. Each line is a sibling a build-once job does not provision and
# cannot yet, with the reason. Assertion 3 fails if a line here is no longer a
# real gap, so closing one forces its deletion; adding one is a deliberate,
# reviewed act. There is no ceiling and no wildcard: an unlisted gap fails.
#
# THE TWO launcher-recorder-e2e GAPS THAT WERE HERE ARE CLOSED (defect #152).
# They were recorded as un-closable because the `codetracer` project in
# metacraft-labs/metacraft-manifests declares neither `isonim` nor `runquota`,
# so a BARE entry fails `Setup dev env` with "the workspace lock for
# codetracer@<sha> pins no revision for these sibling(s)" -- and both ways of
# spelling around it looked shut: the planner refuses a `<name>=<ref>` entry,
# and a branch-tip pin would breach the shrink-only ceiling in
# ci/test/sibling-provisioning-test.sh.
#
# Both of those are narrower than they read. The planner's `=<ref>` guard
# covers the THREE REPOS UNDER TEST it emits itself, not the literal block
# beside it; and the ceiling counts BRANCH TIPS, which a 40-hex commit SHA is
# not -- that suite's own classify_ref calls it `sha` and accepts it. So
# launcher-recorder-e2e.yml now pins both to the revisions this repo's
# flake.lock already pins them to, which is also the only value that keeps the
# relative-path resolver (which reads ../isonim and ../runquota) and the nix
# driver (which reads flake.lock) on one tree. The remedy below is still the right end state
# and is still owed; the SHAs are a bridge, and deleting them once the manifest
# declares the two repos is a one-line change.
#
# REMEDY, and it is a change in another repository: declare `isonim` and
# `runquota` in codetracer's project manifest, publish a lock
# (`repro workspace lock --trigger-repo=codetracer`, in a workspace whose
# `.repro/manifests` is a real git checkout -- where it is a plain directory
# the lock is generated and then silently dropped), then drop the `=<sha>` from
# the two entries in launcher-recorder-e2e.yml's `siblings:` block.
#
# THE WINDOWS-INSTALLER ENTRIES ARE A DIFFERENT CASE and are recorded as
# FOUND, not as accepted. This suite's first run reported them, they are static
# facts about the workflow file, and no CI run has yet corroborated them because
# `windows-installer-build` is release-gated and reports `skipped`. They are
# listed rather than fixed because fixing them means editing a job this change
# cannot exercise; each line says what is missing and what would close it.
# (Two viewmodel-tests entries stood here too; they closed once that job
# provisioned the lock-pinned siblings, and the suite asked for their removal.)
KNOWN_GAPS=(

	# windows-installer-build runs `bash scripts/build-once.sh` directly with an
	# `env-flavor: windows-diy` setup-dev-env whose siblings: block carries only
	# the three db-backend repos. The preflight is driver-agnostic -- it runs
	# before the build driver is even selected -- so the Windows leg
	# needs the same workspace as the Linux one. Four of these six close with a
	# bare entry; isonim and runquota need the manifest change above.
	"codetracer.yml|windows-installer-build|isonim"
	# isonim-tui became required on 2026-09-25 (the editor model imports
	# `isonim_tui/text/width`). Same shape as isonim above: the windows-diy
	# siblings: block carries only the db-backend repos, and closing it needs
	# the same manifest change.
	"codetracer.yml|windows-installer-build|isonim-tui"
	"codetracer.yml|windows-installer-build|nim-agents"
	"codetracer.yml|windows-installer-build|nim-agent-harbor"
	"codetracer.yml|windows-installer-build|nim-acp"
	"codetracer.yml|windows-installer-build|nim-everywhere"
	"codetracer.yml|windows-installer-build|runquota"

)

assertions=0
failures=0

ok() {
	assertions=$((assertions + 1))
	echo "  ok   $1"
}

fail() {
	assertions=$((assertions + 1))
	failures=$((failures + 1))
	echo "  FAIL $1"
	shift
	local line
	for line in "$@"; do
		echo "         $line"
	done
}

# -----------------------------------------------------------------------------
# 1. The required-sibling table.
#
# Parsed out of the shell array rather than duplicated here: a second copy of
# the list is a second thing to forget to update, and this suite's whole value
# is that the two cannot drift.
# -----------------------------------------------------------------------------
echo "the required-sibling table is readable from the preflight"

required_names=""
if [ -f "$PREFLIGHT" ]; then
	required_names="$(awk '
		/^required_siblings=\(/ { inblock = 1; next }
		inblock && /^\)/        { inblock = 0 }
		inblock {
			line = $0
			sub(/^[ \t]*/, "", line)
			if (line ~ /^#/ || line == "") next
			# Entries are quoted "name|probe|overrides|reason" rows; the name is
			# everything up to the first "|" with the opening quote removed.
			sub(/^["'\'']/, "", line)
			split(line, parts, "|")
			if (parts[1] != "") print parts[1]
		}
	' "$PREFLIGHT")"
fi

required_count="$(printf '%s\n' "$required_names" | grep -c '[^[:space:]]')"
if [ "$required_count" -ge 5 ]; then
	ok "read $required_count required siblings from scripts/require-siblings.sh ($(printf '%s' "$required_names" | tr '\n' ' '))"
else
	fail "read the required_siblings table from scripts/require-siblings.sh" \
		"got $required_count entries; the array was renamed or its row format changed," \
		"so every assertion below would pass over an empty list."
	echo
	echo "$failures of $assertions assertions failed"
	exit 1
fi

# -----------------------------------------------------------------------------
# 2. Which sibling names a composite action provisions.
#
# A job can reach its siblings through one of this repo's composites instead of
# an inline block, and a checker that only reads inline blocks would report
# every such job as broken. Read each composite's own `siblings:` block once.
# -----------------------------------------------------------------------------
sibling_names_in_block() { # <file> ; echoes one bare repo name per line
	awk '
		{
			line = $0
			stripped = line
			sub(/^[ \t]*/, "", stripped)
			indent = length(line) - length(stripped)
			if (inblock) {
				if (stripped == "" || indent <= key_indent) { inblock = 0 }
				else {
					sub(/#.*/, "", stripped)
					n = split(stripped, toks, /[ \t]+/)
					for (i = 1; i <= n; i++) {
						t = toks[i]
						if (t == "" || t ~ /\$\{\{/) continue
						sub(/=.*/, "", t)     # name=ref -> name
						sub(/!$/, "", t)      # name!    -> name
						sub(/^.*\//, "", t)   # owner/name -> name
						if (t != "") print t
					}
					next
				}
			}
			if (stripped ~ /^siblings:/) { inblock = 1; key_indent = indent }
		}
	' "$1"
}

declare -A COMPOSITE_PROVIDES=()
for _act in "$ACTIONS_DIR"/*/action.yml; do
	[ -f "$_act" ] || continue
	_dir="${_act%/action.yml}"
	COMPOSITE_PROVIDES["${_dir##*/}"]="$(sibling_names_in_block "$_act" | tr '\n' ' ')"
done
unset _act _dir

# `provision-repro-lock-siblings` has no `siblings:` block to read, and that is
# not an oversight in the action -- it is the point of it. It runs
#
#     repro develop --all --only=<build inputs> --reset --into=<siblings root>
#
# where <build inputs> is what `ci/repro-lock-build-input-siblings.sh` derives
# from this repo's own `repro.lock`: the members of the develop set that the
# lock also solves as packages. Its predecessor, `setup-isonim-siblings`,
# hand-wrote a NINE-repo list resolved against the workspace lock in
# metacraft-manifests -- a repo set that reflected whatever the last pusher
# happened to have checked out.
#
# The names are therefore read through that same selector rather than
# restated here. That keeps this check falsifiable in the direction that
# matters: if a repo stops being a build input, the action stops cloning it,
# and this suite must report the jobs that need it as broken.
#
# This read the WHOLE develop set (every `deps` entry) until 2026-10-22, three
# weeks after `04e2812fd` narrowed the action to `--only=<build inputs>`. From
# then on it credited the action with siblings it no longer cloned --
# `codetracer-trace-format` and `codetracer-native-recorder` among them -- and
# reported the two KNOWN_GAPS entries for `viewmodel-tests` as spent while that
# job still provisioned neither: the "provisioned" it was written never to
# say about a repo the action had stopped providing.
repro_lock_deps() { # echoes one bare repo name per line
	[ -f "$REPO_ROOT/repro.lock" ] || return 0
	local inputs
	inputs="$(bash "$REPO_ROOT/ci/repro-lock-build-input-siblings.sh" "$REPO_ROOT/repro.lock")" || return 0
	printf '%s\n' "${inputs//,/$'\n'}"
}

_repro_provides="$(repro_lock_deps | tr '\n' ' ')"
if [ -d "$ACTIONS_DIR/provision-repro-lock-siblings" ]; then
	if [ -z "${_repro_provides// /}" ]; then
		fail "provision-repro-lock-siblings exists but repro.lock declares no deps" \
			"Every job relying on it provisions nothing, and this suite cannot" \
			"tell that apart from the action having been deleted."
		echo
		echo "$failures of $assertions assertions failed"
		exit 1
	fi
	COMPOSITE_PROVIDES["provision-repro-lock-siblings"]="$_repro_provides"
fi
unset _repro_provides

# -----------------------------------------------------------------------------
# 3. Every build-once job provisions the table.
#
# Jobs are the unit, not files: `codetracer.yml` holds dozens of jobs and only
# some of them build the core. A job is everything from its 2-space-indented id
# under `jobs:` up to the next one.
# -----------------------------------------------------------------------------
echo "every job that runs 'just build-once' provisions the required siblings"

# The `just` recipes that run build-once: `build-once` itself and every recipe
# whose prerequisites reach it, transitively, read from the justfile. A job
# running `just test-gui` (`test-gui *args: build-once build-siblings`) starts
# the same preflight as one running `just build-once`, and matching only the
# literal let `test-ui-tests-rr` clone three repos and pass this check
# (codetracer-pm issue 2026-11-08-ct-core-imports-nim-pty-which-the-sibling-
# check-calls-optional).
build_once_recipes() { # <justfile> ; echoes one recipe name per line
	awk '
		# A recipe header: `[@]name [params...]: [deps...]` at column 0. Skip
		# assignments (`x := ...`), settings, attributes and comments. Quoted
		# strings are blanked first: a parameter default (`port="3000"`) or a
		# dependency argument may hold `=`, `:` or `#`, and an earlier pattern
		# that refused any `=` before the colon silently skipped every recipe
		# with a defaulted parameter.
		{
			line = $0
			gsub(/"[^"]*"/, "\"\"", line); gsub(/\047[^\047]*\047/, "\"\"", line)
		}
		line ~ /^[@A-Za-z0-9_-]+([ \t][^:]*)?:([ \t]|$)/ && line !~ /:=/ {
			name = line; sub(/[ \t:].*/, "", name); sub(/^@/, "", name)
			deps = line; sub(/^[^:]*:/, "", deps); sub(/#.*/, "", deps)
			n = split(deps, toks, /[ \t]+/)
			for (i = 1; i <= n; i++) {
				t = toks[i]; gsub(/[()]/, "", t)
				if (t != "" && t !~ /^&&$/) edges[name] = edges[name] " " t
			}
			names[name] = 1
		}
		END {
			reach["build-once"] = 1
			do {
				changed = 0
				for (r in names) {
					if (r in reach) continue
					n = split(edges[r], toks, " ")
					for (i = 1; i <= n; i++) if (toks[i] in reach) { reach[r] = 1; changed = 1; break }
				}
			} while (changed)
			for (r in reach) print r
		}
	' "$1"
}

BUILD_ONCE_RECIPES="$(build_once_recipes "$REPO_ROOT/justfile" | sort)"
if ! grep -qx 'test-gui' <<<"$BUILD_ONCE_RECIPES"; then
	fail "the justfile recipes that run build-once are readable" \
		"recipe test-gui (whose prerequisites name build-once) is not among them:" \
		"$(tr '\n' ' ' <<<"$BUILD_ONCE_RECIPES")" \
		"the recipe parser regressed, so jobs that reach build-once through a" \
		"recipe would silently drop out of this scan."
fi
build_once_pattern="scripts/build-once\\.sh|just[[:space:]]+(-[^[:space:]]+[[:space:]]+)*($(tr '\n' '|' <<<"$BUILD_ONCE_RECIPES" | sed 's/|$//'))([[:space:]\"'\'']|$)"

gaps_seen=()
missing_reports=()
build_once_jobs=0

for wf in "$WORKFLOW_DIR"/*.yml; do
	[ -f "$wf" ] || continue
	wf_name="${wf##*/}"
	# Job ids, in file order.
	job_ids="$(awk '
		/^jobs:[ \t]*$/ { injobs = 1; next }
		injobs && /^[^ \t#]/ { injobs = 0 }
		injobs && /^  [A-Za-z0-9_-]+:[ \t]*$/ {
			id = $0; sub(/^  /, "", id); sub(/:.*/, "", id); print id
		}
	' "$wf")"
	[ -n "$job_ids" ] || continue

	while IFS= read -r job_id; do
		[ -n "$job_id" ] || continue
		job_body="$(awk -v want="  $job_id:" '
			$0 ~ "^" want "[ \t]*$" { injob = 1; print; next }
			injob && /^  [A-Za-z0-9_-]+:[ \t]*$/ { injob = 0 }
			injob { print }
		' "$wf")"

		# Match the COMMAND, never the prose. Both `#` YAML comments and `#`
		# shell comments inside a `run: |` block are dropped first: this suite's
		# own wiring step in codetracer.yml describes the defect in a comment
		# that says "just build-once", and a scanner that reads comments
		# promptly reported the `ci-verdict` job -- a bash-only lane that builds
		# nothing -- as an under-provisioned build job.
		# WHOLE comment lines only. Truncating each line at its first `#` looks
		# equivalent and is not: the real invocation is
		# `nix develop .#devShells.x86_64-linux.default --command just build-once`,
		# and cutting at the `#` of `.#devShells` deletes the very command being
		# looked for -- which silently dropped three of the six build-once jobs
		# from this scan.
		job_code="$(printf '%s\n' "$job_body" | grep -vE '^[[:space:]]*#')"
		# HERESTRING, NOT A PIPE, and the difference is not stylistic.
		#
		# This script runs under `set -uo pipefail`. `grep -q` exits on its
		# FIRST match, which closes the pipe; if `printf` has not finished
		# writing by then it dies of SIGPIPE, and `pipefail` makes the whole
		# pipeline report that failure. So `printf ... | grep -q ... || continue`
		# skips the job precisely WHEN THE PATTERN MATCHES -- the exact
		# inversion of what it is written to do.
		#
		# It has been surviving on a race it usually wins: a job body smaller
		# than the 64 KiB pipe buffer is written in full before `grep` can exit,
		# so `printf` never sees EPIPE. The jobs in this file are near that size
		# and growing, and the failure is silent when it comes -- a dropped job
		# is one this suite then never checks, while still reporting a pass over
		# the jobs it did reach. The same defect elsewhere in this repo
		# fabricated two of three failures in a gate that gates every build.
		#
		# A herestring feeds `grep` from a temporary file: no pipe, no writer,
		# no EPIPE, and the exit status is `grep`'s own in every case.
		grep -qE "$build_once_pattern" <<<"$job_code" || continue
		build_once_jobs=$((build_once_jobs + 1))

		# What this job provisions: its own inline blocks, plus the blocks of
		# every composite it `uses:`, plus any `clone-repo` destinations.
		job_tmp="$(mktemp)"
		printf '%s\n' "$job_body" >"$job_tmp"
		provided=" $(sibling_names_in_block "$job_tmp" | tr '\n' ' ') "
		rm -f "$job_tmp"
		# A composite counts only when a `uses:` line of the job's code names
		# it. Matching anywhere in the body credited `test-ui-tests-rr` with
		# setup-db-backend-siblings' siblings because a comment in its
		# `siblings:` block cites that action's file for the refresh rule.
		for comp in "${!COMPOSITE_PROVIDES[@]}"; do
			if grep -qE "^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*[^#[:space:]]*actions/$comp([@/[:space:]]|\$)" <<<"$job_code"; then
				provided="${provided}${COMPOSITE_PROVIDES[$comp]} "
			fi
		done
		# `clone-repo`-style steps name the repo as `owner/name`; take the leaf.
		while IFS= read -r repo_line; do
			leaf="${repo_line##*/}"
			[ -n "$leaf" ] && provided="${provided}${leaf} "
		done < <(printf '%s\n' "$job_code" | sed -n 's/^[ \t]*repo:[ \t]*\([A-Za-z0-9_.-]*\/[A-Za-z0-9_.-]*\).*$/\1/p')

		while IFS= read -r name; do
			[ -n "$name" ] || continue
			case "$provided" in
			*" $name "*) continue ;;
			esac
			key="$wf_name|$job_id|$name"
			gaps_seen+=("$key")
			is_known=0
			for known in "${KNOWN_GAPS[@]}"; do
				[ "$known" = "$key" ] && is_known=1 && break
			done
			if [ "$is_known" -eq 0 ]; then
				missing_reports+=("$wf_name job '$job_id' runs build-once but never provisions '$name'")
			fi
		done <<<"$required_names"
	done <<<"$job_ids"
done

if [ "$build_once_jobs" -eq 0 ]; then
	fail "found at least one job that runs build-once" \
		"no workflow job matched 'just build-once' or 'scripts/build-once.sh';" \
		"the scanner regressed and every assertion here is vacuous."
elif [ "${#missing_reports[@]}" -eq 0 ]; then
	ok "all $build_once_jobs build-once job(s) provision every required sibling (${#KNOWN_GAPS[@]} recorded gap(s))"
else
	fail "every build-once job provisions every required sibling" \
		"${missing_reports[@]}" \
		"" \
		"scripts/build-once.sh runs scripts/require-siblings.sh first, so this job" \
		"cannot start a compile at all -- it fails in under a second with" \
		"'Cannot start the CodeTracer build: N required sibling repo(s) are missing.'" \
		"Add the name to the job's siblings: block (bare, so the workspace lock" \
		"pins it), or record it in KNOWN_GAPS here with the reason it cannot be."
fi

# -----------------------------------------------------------------------------
# 4. KNOWN_GAPS is shrink-only.
# -----------------------------------------------------------------------------
echo "the recorded gaps are all still real"

stale=()
for known in "${KNOWN_GAPS[@]}"; do
	found=0
	for seen in ${gaps_seen[@]+"${gaps_seen[@]}"}; do
		[ "$seen" = "$known" ] && found=1 && break
	done
	[ "$found" -eq 0 ] && stale+=("$known")
done

if [ "${#stale[@]}" -eq 0 ]; then
	ok "all ${#KNOWN_GAPS[@]} recorded gap(s) are still outstanding"
else
	fail "every recorded gap is still outstanding" \
		"${stale[@]}" \
		"" \
		"These are provisioned now, so the exception is spent. Delete the line(s)" \
		"from KNOWN_GAPS -- an exception list that outlives its exceptions stops" \
		"being a record of debt and becomes the specification."
fi

# -----------------------------------------------------------------------------
# 5. The preflight prints its refusal.
#
# The defect being pinned: `set -euo pipefail` plus `grep -c`, which EXITS 1
# when it counts zero. A CI checkout has its submodules initialised, so the
# count is zero, so the pipeline "fails", so `-e` killed the script at the
# assignment -- before a single line of the several-hundred-line report. Exit
# code 1 either way; the difference is entirely in whether anyone can read why.
#
# The fixture reproduces that environment rather than describing it: a real git
# repo, no submodules (hence a zero count), no dev-shell markers (hence a
# failing toolchain-pins delegate), and an empty parent so the sibling table is
# unsatisfied and the script has something to report.
# -----------------------------------------------------------------------------
echo "the preflight prints its refusal instead of dying silently"

if ! command -v git >/dev/null 2>&1; then
	fail "exercise the preflight" "git is unavailable, so this assertion cannot run"
else
	fixture="$(mktemp -d)"
	trap 'rm -rf "$fixture"' EXIT
	ws="$fixture/workspace"
	repo="$ws/codetracer"
	mkdir -p "$repo/scripts"
	cp "$PREFLIGHT" "$repo/scripts/require-siblings.sh"
	cp "$REPO_ROOT/scripts/toolchain-pins.sh" "$repo/scripts/toolchain-pins.sh" 2>/dev/null || true
	# Both preflights source the shared submodule count.
	mkdir -p "$repo/scripts/lib"
	cp "$REPO_ROOT/scripts/lib/uninit-submodules.sh" "$repo/scripts/lib/uninit-submodules.sh"
	# `.envrc` is what makes the dev-shell delegate FAIL: `toolchain-pins.sh
	# --devshell-init` only looks for the generated `.pre-commit-config.yaml`
	# when a `.envrc` is present, and without a failing delegate the branch
	# holding the defect is never entered at all. Leaving this out made an
	# earlier version of this assertion a vacuous pass -- it reported success
	# against a mutant with the fix removed.
	printf 'use flake\n' >"$repo/.envrc"
	git -C "$repo" init -q 2>/dev/null
	git -C "$repo" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m init 2>/dev/null

	# The condition that mattered: no submodules at all, so `grep -c '^-'`
	# counts zero and exits 1.
	uninit="$(git -C "$repo" submodule status 2>/dev/null | grep -c '^-')" || uninit=0
	delegate_rc=0
	bash "$repo/scripts/toolchain-pins.sh" --devshell-init >/dev/null 2>&1 || delegate_rc=$?
	out="$(cd "$repo" && bash scripts/require-siblings.sh 2>&1)"
	rc=$?

	if [ "${uninit:-0}" -ne 0 ]; then
		fail "the fixture reproduces the CI condition" \
			"the throwaway repo reports $uninit uninitialised submodule(s); it was built to" \
			"have none, which is the whole point -- the silent path needs a ZERO count."
	elif [ "$delegate_rc" -eq 0 ]; then
		fail "the fixture reproduces the CI condition" \
			"toolchain-pins.sh --devshell-init PASSED in the throwaway repo, so" \
			"require-siblings.sh never enters the branch that holds the defect and this" \
			"assertion proves nothing. The fixture must present a checkout the dev shell" \
			"has demonstrably not initialised."
	elif [ "$rc" -eq 0 ]; then
		fail "the preflight refuses an empty workspace" \
			"it exited 0 with no siblings present, so assertion 4 proves nothing about" \
			"a refusal that never happened."
	elif [ -z "${out//[[:space:]]/}" ]; then
		fail "the preflight prints its refusal" \
			"it exited $rc having printed NOTHING. This is the regression: a 'grep -c'" \
			"that counts zero exits 1, pipefail propagates it, and 'set -e' kills the" \
			"script at the assignment before any report is emitted. Capture the count" \
			"with a trailing '|| true' and default an empty capture to 0."
	elif grep -q "required sibling repo(s) are missing" <<<"$out"; then
		ok "the preflight exited $rc and named the missing repos ($(printf '%s' "$out" | wc -l | tr -d ' ') lines)"
	else
		fail "the preflight names the missing repos" \
			"it exited $rc and printed output, but nothing matching" \
			"'required sibling repo(s) are missing'. First line: $(printf '%s' "$out" | head -1)"
	fi
fi

# -----------------------------------------------------------------------------
# 6. Every sibling the `ct` compile imports is in the REQUIRED tier.
#
# The defects being pinned:
#
#   * codetracer-pm issue 2026-10-30-require-siblings-calls-io-mon-advisory-
#     but-build-once-cannot-compile-ct-without-it: io-mon and
#     nim-stackable-hooks sat in the ADVISORY tier, so a workspace without them
#     passed the preflight ("optional sibling repo(s) are missing ... The build
#     continues") and then failed in the compile on `cannot open file: io_mon/depfile`.
#     `src/ct_test/incremental/io_mon_capture.nim` imports both
#     unconditionally and is reached from every `ct` build.
#   * codetracer-pm issue 2026-11-08-ct-core-imports-nim-pty-which-the-
#     sibling-check-calls-optional: the same mistake for nim-pty. Since
#     4e856d570 `src/common/shell_session.nim` imports `nim_pty`, and `ct`
#     compiles it for `ct shell-session` (src/ct/codetracer.nim ->
#     shell_session_command -> ../common/shell_session). The preflight still
#     called nim-pty a TUI-only advisory sibling, the launcher-recorder-e2e
#     workflow did not clone it, and its `Build the codetracer-desktop core`
#     step died on `shell_session.nim(40, 8) Error: cannot open file: nim_pty`.
#
# Statically checked first: each row carries the chain of imports from
# src/ct/codetracer.nim to the module that imports the sibling, and every link
# is verified against the source -- the importing file names the next module,
# and that module resolves to the next file in the chain. So a row cannot
# outlive the imports it stands for, and a reader can see WHY `ct` needs it.
#
# Then executed, not grepped: the real preflight runs against a throwaway
# workspace holding the probe file of every REQUIRED row and nothing else. It
# must
#   a. accept that workspace (the control -- otherwise b proves nothing, and it
#      also pins that nim-shm-gset, which `ct`'s `io_mon/depfile` closure does
#      not reach, is NOT required), without naming nim-shm-queue, which
#      nothing here uses, even in strict mode;
#   b. refuse it, naming the repo, once one of CT_IMPORT_SIBLINGS is removed;
#   c. still refuse when only the repo's *_SRC variable points at a copy,
#      because the preflight requires the checkout the relative-path resolvers
#      read; a variable that only some builds carry does not stand in for it.
#      nim-pty has no such variable (config.nims reaches it only as
#      ../nim-pty/src), so its row leaves the column empty and c does
#      not apply to it.
# -----------------------------------------------------------------------------
echo "every sibling the ct compile imports is a REQUIRED sibling"

# repo | module the chain's last file imports | env var the preflight does not honour
#   (empty: none exists) | import chain
#
# The chain is space-separated `<file>:<import spelling>` links, starting at
# src/ct/codetracer.nim. Each spelling, resolved against its file's directory,
# must name the next link's file; the last link's spelling is the sibling's
# module.
CT_IMPORT_SIBLINGS=(
	"io-mon|io_mon/depfile|IO_MON_SRC|src/ct/codetracer.nim:../ct_test/incremental_cli src/ct_test/incremental_cli.nim:incremental/io_mon_capture src/ct_test/incremental/io_mon_capture.nim:io_mon/depfile"
	"nim-stackable-hooks|stackable_hooks/propagation|NIM_STACKABLE_HOOKS_SRC|src/ct/codetracer.nim:../ct_test/incremental_cli src/ct_test/incremental_cli.nim:incremental/io_mon_capture src/ct_test/incremental/io_mon_capture.nim:stackable_hooks/propagation"
	"nim-pty|nim_pty||src/ct/codetracer.nim:shell_session_command src/ct/shell_session_command.nim:../common/shell_session src/common/shell_session.nim:nim_pty"
)

# True when <file> imports <spelling>: on a non-comment line, as a whole token
# of an `import` statement, a bracketed `std/[...]` list, or a line of a
# multi-line `import` block (src/ct/codetracer.nim uses one). Indentation is
# allowed, because `ct shell-session` is imported under `when not defined(js)`.
file_imports() { # <file> <spelling>
	local pattern
	pattern="$(printf '%s' "$2" | sed 's/[.]/\\./g')"
	# Herestring, not a pipe: `grep -q` stops at its first match, and under
	# `pipefail` the SIGPIPE that kills a still-writing `sed` would turn a
	# match into a failure (see the note on job scanning in assertion 3).
	grep -qE "(^|[[:space:],\[])${pattern}([[:space:],]|\]|$)" <<<"$(sed 's/#.*//' "$1")"
}

# Echoes "" when the chain holds, else the first broken link, described.
check_import_chain() { # <module> <chain>
	local module="$1" link file spelling expected="" prev_dir=""
	local -a links
	read -r -a links <<<"$2"
	for link in "${links[@]}"; do
		file="${link%%:*}"
		spelling="${link#*:}"
		if [ -n "$expected" ] && [ "$file" != "$expected" ]; then
			printf '%s' "the chain jumps: the previous link resolves to $expected, not $file"
			return
		fi
		if [ ! -f "$REPO_ROOT/$file" ]; then
			printf '%s' "$file does not exist"
			return
		fi
		if ! file_imports "$REPO_ROOT/$file" "$spelling"; then
			printf '%s' "$file no longer imports $spelling"
			return
		fi
		prev_dir="$(dirname "$file")"
		expected="$(realpath -m --relative-to="$REPO_ROOT" "$REPO_ROOT/$prev_dir/$spelling.nim")"
	done
	if [ "$spelling" != "$module" ]; then
		printf '%s' "the chain ends at $spelling, not at the sibling module $module"
	fi
}

# Build a workspace with every REQUIRED row's probe present, minus $2 (a repo
# name, or empty). Echoes the workspace root.
required_rows="$(awk '
	/^required_siblings=\(/ { inblock = 1; next }
	inblock && /^\)/        { inblock = 0 }
	inblock {
		line = $0
		sub(/^[ \t]*/, "", line)
		if (line ~ /^#/ || line == "") next
		sub(/^["'\'']/, "", line)
		split(line, parts, "|")
		if (parts[1] != "") print parts[1] "|" parts[2]
	}
' "$PREFLIGHT")"

tier_fixture_root="$(mktemp -d)"
trap 'rm -rf "${fixture:-}" "$tier_fixture_root"' EXIT
make_tier_workspace() { # <label> <omit-name> ; echoes the workspace root
	local ws_dir="$tier_fixture_root/$1" row name probe
	mkdir -p "$ws_dir/codetracer/scripts/lib"
	cp "$PREFLIGHT" "$ws_dir/codetracer/scripts/require-siblings.sh"
	cp "$REPO_ROOT/scripts/lib/uninit-submodules.sh" "$ws_dir/codetracer/scripts/lib/uninit-submodules.sh"
	while IFS= read -r row; do
		[ -n "$row" ] || continue
		IFS='|' read -r name probe <<<"$row"
		[ "$name" = "$2" ] && continue
		case "$probe" in
		*.*) mkdir -p "$ws_dir/$name/$(dirname "$probe")" && : >"$ws_dir/$name/$probe" ;;
		*) mkdir -p "$ws_dir/$name/$probe" ;;
		esac
	done <<<"$required_rows"
	printf '%s' "$ws_dir"
}

# Run the preflight with no inherited override or bypass, so the developer's
# own dev shell (which seeds IO_MON_SRC and friends) cannot green the check.
run_tier_preflight() { # <workspace root> [VAR=value...]
	local ws_dir="$1"
	shift
	(cd "$ws_dir/codetracer" && env -u CODETRACER_SKIP_SIBLING_CHECK \
		-u CODETRACER_STRICT_SIBLING_CHECK -u IO_MON_SRC \
		-u NIM_STACKABLE_HOOKS_SRC "$@" bash scripts/require-siblings.sh 2>&1)
}

for entry in "${CT_IMPORT_SIBLINGS[@]}"; do
	IFS='|' read -r name module _ chain <<<"$entry"
	broken="$(check_import_chain "$module" "$chain")"
	if [ -z "$broken" ]; then
		ok "src/ct/codetracer.nim still reaches \`import $module\` (from $name): ${chain// / -> }"
	else
		fail "src/ct/codetracer.nim still reaches \`import $module\` (from $name)" \
			"$broken." \
			"This entry of CT_IMPORT_SIBLINGS no longer stands for what it says: re-trace" \
			"the chain, or, if \`ct\` really stopped importing $module, drop the entry and" \
			"reconsider $name's tier in the preflight."
	fi
done

control_ws="$(make_tier_workspace control "")"
control_out="$(run_tier_preflight "$control_ws")"
control_rc=$?
if [ "$control_rc" -eq 0 ]; then
	ok "the preflight accepts a workspace holding exactly the required siblings (no nim-shm-gset)"
else
	fail "the preflight accepts a workspace holding exactly the required siblings" \
		"it exited $control_rc, so the refusals below would prove nothing. First line:" \
		"$(printf '%s' "$control_out" | head -1)"
fi

# nim-shm-queue is not even advisory: io-mon dropped it (io-mon 34306f1, which
# the io-mon revision repro.lock pins carries) and nothing in this repository
# imports `shm_queue`, so the preflight neither requires it nor warns that it
# is missing -- not even in the strict mode that promotes every advisory row.
if grep -q 'nim-shm-queue' <<<"$control_out"; then
	fail "the preflight does not ask for nim-shm-queue" \
		"its output names it:" \
		"$(grep 'nim-shm-queue' <<<"$control_out" | head -3)"
else
	ok "the preflight does not ask for nim-shm-queue"
fi
strict_out="$(run_tier_preflight "$control_ws" CODETRACER_STRICT_SIBLING_CHECK=1)"
if grep -q 'nim-shm-queue' <<<"$strict_out"; then
	fail "the strict preflight does not require nim-shm-queue" \
		"its output names it:" \
		"$(grep 'nim-shm-queue' <<<"$strict_out" | head -3)"
else
	ok "the strict preflight does not require nim-shm-queue"
fi

for entry in "${CT_IMPORT_SIBLINGS[@]}"; do
	IFS='|' read -r name module var _ <<<"$entry"
	omit_ws="$(make_tier_workspace "without-$name" "$name")"
	omit_out="$(run_tier_preflight "$omit_ws")"
	omit_rc=$?
	if [ "$omit_rc" -ne 0 ] && grep -q "required sibling repo(s) are missing" <<<"$omit_out" &&
		grep -qE "^[[:space:]]*\*[[:space:]]+$name([[:space:]]|$)" <<<"$omit_out" &&
		grep -qF "git clone" <<<"$omit_out"; then
		ok "the preflight refuses a workspace without $name and names it"
	else
		fail "the preflight refuses a workspace without $name and names it" \
			"exit $omit_rc. \`ct\` cannot compile without \`$module\`, so a zero exit here is" \
			"the defect: the build proceeds and dies in the compile on \`cannot open file: $module\`." \
			"First line: $(printf '%s' "$omit_out" | head -1)"
	fi

	# A copy of the repo reachable ONLY through the *_SRC variable.
	if [ -z "$var" ]; then
		echo "  skip $name has no *_SRC override variable to test (the build reaches it only as ../$name/src)"
		continue
	fi
	alias_dir="$tier_fixture_root/alias-$name/src"
	mkdir -p "$alias_dir/$(dirname "$module")"
	: >"$alias_dir/$module.nim"
	alias_out="$(run_tier_preflight "$omit_ws" "$var=$alias_dir")"
	alias_rc=$?
	if [ "$alias_rc" -ne 0 ] && grep -qE "^[[:space:]]*\*[[:space:]]+$name([[:space:]]|$)" <<<"$alias_out"; then
		ok "$var alone does not satisfy the $name requirement (the checkout is required)"
	else
		fail "$var alone does not satisfy the $name requirement" \
			"exit $alias_rc with $var=$alias_dir and no ../$name checkout. The" \
			"preflight requires the checkout, because a build whose environment" \
			"does not carry $var still fails on \`$module\`."
	fi
done

# -----------------------------------------------------------------------------
# 7. The submodule count leaves out exactly `examples/recordings`.
#
# Both preflights (`toolchain-pins.sh --devshell-init`, `require-siblings.sh`)
# refuse a checkout with uninitialised submodules, through one shared count
# (scripts/lib/uninit-submodules.sh). `examples/recordings` holds committed
# recordings, not build input, so it alone is left out, by its full path; every
# other uninitialised submodule still stops the build -- including one whose
# path merely starts with the same words.
#
# The fixture is a real parent repo with three real submodules (local file
# remotes), cloned without them, so `git submodule status` marks all three `-`.
# -----------------------------------------------------------------------------
echo
echo "the submodule count leaves out exactly examples/recordings"

if ! command -v git >/dev/null 2>&1; then
	fail "exercise the submodule count" "git is unavailable, so this assertion cannot run"
else
	sm_root="$(mktemp -d)"
	trap 'rm -rf "${fixture:-}" "$tier_fixture_root" "$sm_root"' EXIT
	g() { git -c user.email=t@t -c user.name=t -c commit.gpgsign=false \
		-c protocol.file.allow=always -c init.defaultBranch=main "$@"; }
	g init -q "$sm_root/sub" && g -C "$sm_root/sub" commit -q --allow-empty -m s
	g init -q "$sm_root/parent"
	for p in libs/needed examples/recordings examples/recordings-more; do
		g -C "$sm_root/parent" submodule add -q "$sm_root/sub" "$p" >/dev/null 2>&1
	done
	g -C "$sm_root/parent" commit -q -m p
	g clone -q "$sm_root/parent" "$sm_root/checkout"
	checkout="$sm_root/checkout"
	mkdir -p "$checkout/scripts/lib"
	cp "$REPO_ROOT/scripts/toolchain-pins.sh" "$checkout/scripts/toolchain-pins.sh"
	cp "$REPO_ROOT/scripts/lib/uninit-submodules.sh" "$checkout/scripts/lib/uninit-submodules.sh"
	# shellcheck source=scripts/lib/uninit-submodules.sh
	. "$REPO_ROOT/scripts/lib/uninit-submodules.sh"

	all_dash="$(git -C "$checkout" submodule status 2>/dev/null | grep -c '^-')" || all_dash=0
	if [ "$all_dash" -ne 3 ]; then
		fail "the fixture has three uninitialised submodules" \
			"git submodule status marks $all_dash with '-'; every case below would be vacuous"
	else
		ok "the fixture has three uninitialised submodules"
	fi

	# Case 1: the needed one and the near-miss count; examples/recordings does not.
	n="$(ct_uninit_build_submodules "$checkout")"
	if [ "$n" = 2 ]; then
		ok "all three uninitialised: the count is 2 (examples/recordings left out)"
	else
		fail "all three uninitialised: the count is 2" "it is '$n'"
	fi
	report="$(cd "$checkout" && bash scripts/toolchain-pins.sh --devshell-init 2>&1)"
	if grep -qF 'MISSING  2 uninitialised submodule(s)' <<<"$report"; then
		ok "toolchain-pins --devshell-init reports the 2"
	else
		fail "toolchain-pins --devshell-init reports the 2" "$(grep -F 'submodule' <<<"$report" | head -3)"
	fi

	# Case 2: only examples/recordings left uninitialised: nothing is missing.
	g -C "$checkout" submodule update -q --init libs/needed examples/recordings-more >/dev/null 2>&1
	left="$(git -C "$checkout" submodule status 2>/dev/null | awk '/^-/{print $2}')"
	if [ "$left" != "examples/recordings" ]; then
		fail "only examples/recordings is left uninitialised" "still uninitialised: '$left'"
	else
		ok "only examples/recordings is left uninitialised"
	fi
	n="$(ct_uninit_build_submodules "$checkout")"
	if [ "$n" = 0 ]; then
		ok "examples/recordings alone: the count is 0"
	else
		fail "examples/recordings alone: the count is 0" "it is '$n'"
	fi
	report="$(cd "$checkout" && bash scripts/toolchain-pins.sh --devshell-init 2>&1)"
	if grep -qF 'all submodules are initialised' <<<"$report" &&
		! grep -qF 'uninitialised submodule(s)' <<<"$report"; then
		ok "toolchain-pins --devshell-init reports no missing submodule"
	else
		fail "toolchain-pins --devshell-init reports no missing submodule" \
			"$(grep -F 'submodule' <<<"$report" | head -3)"
	fi

	# Case 3: any OTHER submodule uninitialised still counts.
	g -C "$checkout" submodule deinit -q -f examples/recordings-more >/dev/null 2>&1
	n="$(ct_uninit_build_submodules "$checkout")"
	if [ "$n" = 1 ]; then
		ok "examples/recordings-more uninitialised again: the count is 1"
	else
		fail "examples/recordings-more uninitialised again: the count is 1" "it is '$n'"
	fi
fi

echo
if [ "$failures" -eq 0 ]; then
	echo "all $assertions assertions passed"
	exit 0
fi
echo "$failures of $assertions assertions failed"
exit 1
