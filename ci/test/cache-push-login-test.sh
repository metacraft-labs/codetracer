#!/usr/bin/env bash
# ci/test/cache-push-login-test.sh -- what cache-push does without an upload login.
#
# Reads .github/workflows/cache-push.yml, runs its first step's script, and
# drives ci/deploy/build-nix-and-push-to-attic.sh with a fake `attic`, `nix`,
# `nix-store` and `jq` on PATH. It holds that:
#   * the job's first step looks at the login, and every later step, the one
#     that mints the App token included, runs only when that step says `build`;
#   * with a login the job builds, on any branch, and says nothing about it;
#   * without one (empty or unset) it builds on dev only, and leaves a warning
#     and one line in the step summary that say what was not done;
#   * the login's value reaches neither the log, the summary nor the outputs;
#   * without a login the script builds every target, runs no attic command and
#     exits 0, and still fails when a build fails; with one it logs in and
#     uploads, and fails when the upload does.
# Negative controls: without the first step, and with any one later step's
# condition removed, the workflow check must name what is wrong.
set -euo pipefail
cd "$(dirname "$0")/../.."
workflow=.github/workflows/cache-push.yml
script=ci/deploy/build-nix-and-push-to-attic.sh
failures=0
fail() {
	echo "  FAIL $*"
	failures=$((failures + 1))
}
ok() { echo "  ok   $*"; }
expect() { # WHAT WANT GOT
	if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: expected '$2', got '$3'"; fi
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# One line per defect of the workflow's steps; none when it is right. A step
# starts at `      - `, its keys sit eight spaces deep.
defects() {
	awk '
		function close_step() {
			if (n == 0) return
			if (n == 1) {
				if (!login_id) print "the first step (" name ") is not the upload_login step"
				if (!login_env) print "the first step (" name ") does not read the upload login"
			} else if (!gated) print "step " n " (" name ") does not depend on the upload_login step"
		}
		/^    steps:/ { in_steps = 1; next }
		!in_steps { next }
		/^      - / {
			close_step()
			n++
			name = $0
			sub(/^      - (name: )?/, "", name)
			gated = login_id = login_env = 0
		}
		$0 == "        id: upload_login" { login_id = 1 }
		$0 == "          UPLOAD_LOGIN: ${{ secrets.ATTIC_TOKEN }}" { login_env = 1 }
		$0 == "        if: steps.upload_login.outputs.build == \047true\047" { gated = 1 }
		END {
			close_step()
			if (n < 2) print "the job has " n + 0 " step(s): nothing was checked"
		}
	' "$1"
}

found="$(defects "$workflow")"
expect "the first step looks at the login and every later step depends on it" "" "$found"

# Control: the workflow without its first step.
awk '
	/^    steps:/ { print; in_steps = 1; next }
	in_steps && /^      - / { n++ }
	in_steps && n == 1 { next }
	{ print }
' "$workflow" >"$work/no-first-step.yml"
if grep -q 'id: upload_login' "$work/no-first-step.yml"; then
	fail "control: the first step was not removed"
elif defects "$work/no-first-step.yml" | grep -c 'is not the upload_login step' >/dev/null; then
	ok "control: a workflow without the first step is refused"
else
	fail "control: a workflow without the first step was accepted"
fi

# Control: each later step without its condition, one at a time.
gates="$(grep -cF "        if: steps.upload_login.outputs.build == 'true'" "$workflow" || true)"
[ "$gates" -gt 0 ] || fail "control: the workflow has no conditional step to change"
for ((i = 1; i <= gates; i++)); do
	awk -v drop="$i" '
		$0 == "        if: steps.upload_login.outputs.build == \047true\047" { if (++n == drop) next }
		{ print }
	' "$workflow" >"$work/ungated.yml"
	expect "control: with condition $i of $gates removed, one step is named" 1 \
		"$(defects "$work/ungated.yml" | grep -c 'does not depend on the upload_login step' || true)"
done

# The first step's script, as the runner gets it.
awk '
	/^      - / { n++ }
	n == 1 && /^        run: \|/ { in_run = 1; next }
	n == 1 && in_run && /^          / { print substr($0, 11); next }
	n == 1 && in_run && /^$/ { print; next }
	{ in_run = 0 }
' <(sed -n '/^    steps:/,$p' "$workflow") >"$work/login-step.sh"
[ -s "$work/login-step.sh" ] || fail "the first step has no script to run"

login='a-login-that-must-not-be-shown'
login_step() { # REF [LOGIN]: runs the step; leaves $work/{log,out,summary}
	: >"$work/out"
	: >"$work/summary"
	(
		unset UPLOAD_LOGIN
		[ "$#" -lt 2 ] || export UPLOAD_LOGIN="$2"
		GITHUB_REF="$1" GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/summary" \
			bash -eo pipefail "$work/login-step.sh"
	) >"$work/log" 2>&1
}
expect_step() { # WHAT BUILD NOTE REF [LOGIN]
	local what="$1" build="$2" note="$3" rc=0
	shift 3
	login_step "$@" || rc=$?
	expect "$what: the step is green" 0 "$rc"
	expect "$what: its output" "build=$build" "$(cat "$work/out")"
	expect "$what: the step summary" "$note" "$(cat "$work/summary")"
	expect "$what: the log" "${note:+::warning::$note}" "$(cat "$work/log")"
	if grep -qF "$login" "$work/log" "$work/out" "$work/summary"; then
		fail "$what: the login was shown"
	fi
}
skipped="NOT BUILT, NOT UPLOADED: no upload login (temporary)"
build_only="BUILD ONLY, NOT UPLOADED: no upload login (temporary)"
expect_step "agents, with a login" true "" refs/heads/agents "$login"
expect_step "dev, with a login" true "" refs/heads/dev "$login"
expect_step "agents, empty login" false "$skipped" refs/heads/agents ""
expect_step "agents, no login" false "$skipped" refs/heads/agents
expect_step "another branch, empty login" false "$skipped" refs/heads/some/dev ""
expect_step "dev, empty login" true "$build_only" refs/heads/dev ""
expect_step "dev, no login" true "$build_only" refs/heads/dev

# The build script, with fakes. nix logs each target it is asked to build and
# fails while $work/nix-fail exists; attic does the same for its commands.
mkdir -p "$work/bin"
cat >"$work/bin/nix" <<EOF
#!/usr/bin/env bash
if [ "\$1" = build ]; then
	echo "\${@: -1}" >>"$work/nix.log"
	[ ! -e "$work/nix-fail" ] || exit 1
	echo /nix/store/built
	exit 0
fi
echo /nix/store/x-codetracer.drv
EOF
cat >"$work/bin/nix-store" <<EOF
#!/usr/bin/env bash
echo "$work"
EOF
cat >"$work/bin/jq" <<EOF
#!/usr/bin/env bash
echo 0123456789abcdef0123456789abcdef01234567
EOF
cat >"$work/bin/attic" <<EOF
#!/usr/bin/env bash
echo "\$1" >>"$work/attic.log"
[ "\$1" != push ] || [ ! -e "$work/attic-fail" ]
EOF
chmod +x "$work/bin/"*

run_script() { # [LOGIN]: leaves $work/{nix,attic}.log; returns the script's status
	: >"$work/nix.log"
	: >"$work/attic.log"
	(
		unset ATTIC_TOKEN
		[ "$#" -lt 1 ] || export ATTIC_TOKEN="$1"
		PATH="$work/bin:$PATH" ATTIC_ENDPOINT=https://cache.invalid ATTIC_CACHE=c \
			ATTIC_RETRY_SLEEP=0 bash "$script"
	) >"$work/log" 2>&1
}
status() { # COMMAND...: prints its exit status
	local rc=0
	"$@" || rc=$?
	echo "$rc"
}

expect "with a login the script succeeds" 0 "$(status run_script "$login")"
cp "$work/nix.log" "$work/targets"
# The script builds a target quietly first and then asks for its path.
targets="$(sort -u "$work/targets" | wc -l | tr -d ' ')"
if [ "$targets" -ge 5 ] && grep -q 'codetracer-tui-component' "$work/targets"; then
	ok "with a login it builds $targets targets"
else
	fail "with a login it built only: $(cat "$work/targets")"
fi
expect "with a login it logs in first" login "$(head -n 1 "$work/attic.log")"
if [ "$(grep -c '^push$' "$work/attic.log")" -ge "$targets" ]; then
	ok "with a login it uploads every target"
else
	fail "with a login it made too few uploads: $(cat "$work/attic.log")"
fi
: >"$work/attic-fail"
expect "with a login a failed upload fails the script" 1 "$(status run_script "$login")"
rm "$work/attic-fail"

expect "with an empty login the script succeeds" 0 "$(status run_script "")"
expect "with an empty login it builds the same targets" "$(cat "$work/targets")" "$(cat "$work/nix.log")"
expect "with an empty login it runs no attic command" "" "$(cat "$work/attic.log")"
expect "without a login the script succeeds" 0 "$(status run_script)"
expect "without a login it runs no attic command" "" "$(cat "$work/attic.log")"
: >"$work/nix-fail"
expect "without a login a failed build fails the script" 1 "$(status run_script)"
rm "$work/nix-fail"

echo
if [ "$failures" -gt 0 ]; then
	echo "$failures failure(s)"
	exit 1
fi
echo "all checks passed"
