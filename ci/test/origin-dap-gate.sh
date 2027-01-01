#!/usr/bin/env bash

# Contract tests for scripts/test-origin-dap.sh. The execution tests use a
# fake cargo program so selector, manifest and SKIPPED-sentinel behaviour are
# validated without building db-backend twice. The real gate subsequently
# runs the Rust policy target and the materialized suites.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_DIR
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
readonly REPO_ROOT
readonly GATE="$REPO_ROOT/scripts/test-origin-dap.sh"
# The workflow these Windows-YAML assertions read. Overridden only by this
# script's own whole-gate cases below, which feed it a mutated copy.
# Without the override: codetracer.yml with the jobs it calls inlined (both
# origin-DAP Windows jobs live in reusable workflows of their own).
if [ -n "${ORIGIN_DAP_GATE_WORKFLOW:-}" ]; then
	WORKFLOW="$ORIGIN_DAP_GATE_WORKFLOW"
else
	WORKFLOW="$(mktemp "${TMPDIR:-/tmp}/codetracer-inlined.XXXXXX.yml")"
	trap 'rm -f "$WORKFLOW"' EXIT
	# python3, else python: a Windows runner's gate (`just test-origin-dap`
	# under Git Bash) has only the job's venv `python`.
	inline_python="$(command -v python3 || command -v python || true)"
	if [ -z "$inline_python" ] ||
		! "$inline_python" "$REPO_ROOT/ci/lib/inline-codetracer-workflow.py" >"$WORKFLOW"; then
		echo "origin-DAP shell contract test failed: could not inline codetracer.yml's called workflows" >&2
		exit 1
	fi
fi
readonly WORKFLOW

fail() {
	echo "origin-DAP shell contract test failed: $*" >&2
	exit 1
}

expect_plan() {
	local selector="$1" expected="$2" actual
	actual="$(CT_TEST_LANGS="$selector" CT_ORIGIN_DAP_REQUIRED=0 "$GATE" --plan)"
	[ "$actual" = "$expected" ] ||
		fail "selector '$selector' planned '$actual'; expected '$expected'"
}

expect_rejected() {
	local selector="$1" fragment="$2" output status
	set +e
	output="$(CT_TEST_LANGS="$selector" CT_ORIGIN_DAP_REQUIRED=0 "$GATE" --plan 2>&1)"
	status=$?
	set -e
	[ "$status" -ne 0 ] || fail "selector '$selector' unexpectedly succeeded"
	grep -Fq "$fragment" <<<"$output" ||
		fail "selector '$selector' did not report '$fragment': $output"
}

expected_all=$'origin_python_dap_test\norigin_ruby_dap_test\norigin_javascript_dap_test'
actual_unset="$(
	unset CT_TEST_LANGS
	export CT_ORIGIN_DAP_REQUIRED=0
	"$GATE" --plan
)"
[ "$actual_unset" = "$expected_all" ] || fail "unset selector did not route all documented suites"

expect_plan "all" "$expected_all"
expect_plan " PY, python,py " "origin_python_dap_test"
expect_plan "Ruby,rb,RUBY" "origin_ruby_dap_test"
expect_plan "javascript,JS,node" "origin_javascript_dap_test"
expect_plan "py, rb, node, python" "$expected_all"

expect_rejected "" "explicitly empty"
expect_rejected "   " "explicitly empty"
expect_rejected "rust" "unknown CT_TEST_LANGS selector 'rust'"
expect_rejected "python,rust" "unknown CT_TEST_LANGS selector 'rust'"
expect_rejected ",python" "empty selector token"
expect_rejected "python,,ruby" "empty selector token"
expect_rejected "python," "empty selector token"
expect_rejected "python, ,ruby" "empty selector token"
expect_rejected "all,python" "cannot be mixed"

required_python_plan="$(CT_TEST_LANGS=python CT_ORIGIN_DAP_REQUIRED=1 "$GATE" --plan)"
[ "$required_python_plan" = "origin_python_dap_test" ] ||
	fail "required mode did not accept the documented Python-only route"

set +e
required_route_error="$(CT_TEST_LANGS=ruby CT_ORIGIN_DAP_REQUIRED=1 "$GATE" --plan 2>&1)"
required_route_status=$?
set -e
[ "$required_route_status" -ne 0 ] || fail "required mode accepted a non-Python route"
grep -Fq "strict Python-only" <<<"$required_route_error" ||
	fail "required non-Python route reported the wrong error"

# Keep the active Windows workflow aligned with the same router contract. A
# stale `python,rust` selector used to pass through as a warning and silently
# omitted Rust, while the job names still claimed TTD and MCP/CLI coverage.
workflow_job() {
	local job="$1"
	awk -v job="$job" '
    $0 == "  " job ":" { active = 1; print; next }
    active && $0 ~ /^  [A-Za-z0-9_-]+:$/ { exit }
    active { print }
  ' "$WORKFLOW"
}

# Reads its input to the END instead of exiting at the next step: callers pipe
# a whole job into it with printf, and an early `exit` closes the pipe while
# printf is still writing, so printf dies of SIGPIPE, `pipefail` makes that the
# pipeline's status (141) and `set -e` ends this script without a word. `done`
# stops the printing for good, as the `exit` did.
workflow_step() {
	local step="$1"
	awk -v step="$step" '
    done { next }
    $0 == "      - name: " step { active = 1; print; next }
    active && $0 ~ /^      - name: / { active = 0; done = 1; next }
    active { print }
  '
}

windows_per_pr="$(workflow_job origin-dap-windows)"
windows_nightly="$(workflow_job origin-dap-windows-nightly)"

# The eph-win-x64 image provides Windows PowerShell but not PowerShell Core.
# Every PowerShell step in the required job must therefore use the compatible
# GitHub Actions shell name; retaining even one `pwsh` step only moves the same
# command-not-found failure later in the job.
if grep -Fq 'shell: pwsh' <<<"$windows_per_pr"; then
	fail "Windows per-PR origin-DAP job must not require unavailable PowerShell Core"
fi
[ "$(printf '%s\n' "$windows_per_pr" | grep -c 'shell: powershell$')" -eq 12 ] ||
	fail "Windows per-PR origin-DAP job must run all twelve PowerShell steps with Windows PowerShell"

[ "$(printf '%s\n' "$windows_per_pr" | grep -c 'CT_TEST_LANGS: python$')" -eq 1 ] ||
	fail "Windows per-PR origin-DAP job must select Python exactly once"
[ "$(printf '%s\n' "$windows_per_pr" | grep -c 'CT_ORIGIN_DAP_REQUIRED: "1"$')" -eq 1 ] ||
	fail "Windows per-PR origin-DAP job must enable required mode exactly once"
[ "$(printf '%s\n' "$windows_nightly" | grep -c 'CT_TEST_LANGS: python,javascript$')" -eq 1 ] ||
	fail "Windows nightly origin-DAP job must select the languages it provisions, Python and JavaScript, exactly once"

if grep -Eiq 'python[[:space:]]*\+[[:space:]]*rust|python,rust|full matrix|all languages|MCP/CLI smoke' \
	<<<"$windows_per_pr"$'\n'"$windows_nightly"; then
	fail "Windows origin-DAP jobs retain a rejected selector or a false coverage claim"
fi
if grep -Eiq 'choco(latey)?([.]exe)?([[:space:]]|$)' <<<"$windows_per_pr"; then
	fail "Windows per-PR origin-DAP job must not depend on Chocolatey"
fi

# actions/checkout cannot honor recursive submodules through its REST fallback.
# Keep the self-hosted Windows job's discovery-first Git bootstrap ahead of
# checkout, while preserving the authenticated recursive checkout contract.
# 1-based line of the step named $1 within $windows_per_pr, empty if absent.
#
# The `|| true` is the entire point. These lookups used to inline the grep
# directly into the assignment, and under `set -e` + `pipefail` a grep that
# matches NOTHING takes the whole script down with status 1 having printed not
# one byte -- the empty capture is its only trace. So the guard immediately
# below, whose whole job is to report a missing step, could never fire: the
# abort happened one line before it.
#
# That is not hypothetical. Commit 57ef307d (2026-08-12) renamed the Windows
# step `Ensure Git supports recursive checkout` to `Ensure Git and Git Bash are
# on PATH` and did not update this file. This gate aborted silently on that
# line from then on, and `just test-origin-dap` reported nothing whatsoever
# beyond `exit code 1` -- on every platform, because these Windows-YAML
# assertions gate the macOS and Linux runs too.
#
# Deliberately NOT a `trap ... ERR`: this script runs intentional failures
# inside `set +e` regions (see the required-mode route check above), and an ERR
# trap fires there as well -- `set +e` suppresses the exit, not the trap.
step_line() {
	{ grep -m1 -nFx -- "      - name: $1" <<<"$windows_per_pr" || true; } | cut -d: -f1
}

token_line="$(step_line 'Generate CI token')"
git_bootstrap_line="$(step_line 'Ensure Git and Git Bash are on PATH')"
checkout_line="$(step_line 'Checkout')"
toolchain_line="$(step_line 'Provision verified origin-DAP toolchain')"
recorder_install_line="$(step_line 'Install and verify locked Rust-backed Python recorder')"
required_gate_line="$(step_line 'Run required materialized Python origin-DAP gate')"

# Report WHICH step is missing. The old message listed all five categories and
# left the reader to work out which one, which is most of the diagnosis.
missing_steps=""
[ -n "$token_line" ] || missing_steps="$missing_steps 'Generate CI token'"
[ -n "$git_bootstrap_line" ] || missing_steps="$missing_steps 'Ensure Git and Git Bash are on PATH'"
[ -n "$checkout_line" ] || missing_steps="$missing_steps 'Checkout'"
[ -n "$toolchain_line" ] || missing_steps="$missing_steps 'Provision verified origin-DAP toolchain'"
[ -n "$recorder_install_line" ] || missing_steps="$missing_steps 'Install and verify locked Rust-backed Python recorder'"
[ -n "$required_gate_line" ] || missing_steps="$missing_steps 'Run required materialized Python origin-DAP gate'"
[ -z "$missing_steps" ] ||
	fail "Windows per-PR job is missing these steps (renamed or removed?):$missing_steps"
[ "$git_bootstrap_line" -lt "$token_line" ] && [ "$token_line" -lt "$checkout_line" ] ||
	fail "Windows Git bootstrap must run before credentials are minted and checkout begins"
[ "$checkout_line" -lt "$toolchain_line" ] &&
	[ "$toolchain_line" -lt "$recorder_install_line" ] &&
	[ "$recorder_install_line" -lt "$required_gate_line" ] ||
	fail "Windows verified toolchain must precede recorder installation and the strict gate"

git_bootstrap="$(printf '%s\n' "$windows_per_pr" | workflow_step 'Ensure Git and Git Bash are on PATH')"
checkout_step="$(printf '%s\n' "$windows_per_pr" | workflow_step 'Checkout')"
toolchain_step="$(
	printf '%s\n' "$windows_per_pr" |
		workflow_step 'Provision verified origin-DAP toolchain'
)"
bootstrap_contract_step="$(
	printf '%s\n' "$windows_per_pr" |
		workflow_step 'Verify Windows bootstrap and private recorder authentication contracts'
)"
required_gate_step="$(printf '%s\n' "$windows_per_pr" | workflow_step 'Run required materialized Python origin-DAP gate')"

# The repository is unavailable before checkout, so retrieve the reviewed
# helper from the exact immutable workflow revision. The helper itself owns
# discovery, pinned provisioning, version verification and PATH propagation;
# the workflow must call that same file, not retain an untested inline clone.
# shellcheck disable=SC2016 # Match the literal GitHub Actions expression.
grep -Fq 'CODETRACER_GIT_BOOTSTRAP_REVISION: ${{ github.sha }}' <<<"$git_bootstrap" ||
	fail "Windows Git bootstrap must be tied to the immutable workflow revision"
grep -Fq "'^[0-9a-f]{40}$'" <<<"$git_bootstrap" ||
	fail "Windows Git bootstrap must validate the immutable revision"
grep -Fq 'https://raw.githubusercontent.com/metacraft-labs/codetracer/' <<<"$git_bootstrap" ||
	fail "Windows Git bootstrap must retrieve only the CodeTracer helper"
# shellcheck disable=SC2016 # Match literal inline PowerShell.
grep -Fq '"$revision/ci/ensure-git-for-checkout.ps1"' <<<"$git_bootstrap" ||
	fail "Windows Git bootstrap helper URL must contain the validated revision"
grep -Fq '/ci/ensure-git-for-checkout.ps1' <<<"$git_bootstrap" ||
	fail "Windows Git bootstrap must retrieve the tested helper path"
# shellcheck disable=SC2016 # Match literal inline PowerShell.
grep -Fq '& $bootstrapScript' <<<"$git_bootstrap" ||
	fail "Windows Git bootstrap must invoke the downloaded tested helper"
grep -Fq 'Invoke-WebRequest' <<<"$git_bootstrap" ||
	fail "Windows Git bootstrap must retrieve the helper before checkout"
# The installation token is reserved for authenticated checkout and later
# private recorder fetches. The public immutable helper fetch must not receive
# it. Matched by SHAPE (`steps.<any-id>.outputs.token`) rather than by the id
# of the day: this check previously named `app-token` literally and would have
# gone quietly blind the moment that step was renamed, which is exactly what
# the consolidation onto a single `ci_token` mint step did.
if grep -Eq 'steps\.[A-Za-z0-9_-]+\.outputs\.token|SIBLING_TOKEN|[Aa]uthorization|[Hh]eader' <<<"$git_bootstrap"; then
	fail "Windows Git bootstrap must not receive or transmit repository credentials"
fi
# shellcheck disable=SC2016 # Match literal inline PowerShell.
grep -Fq 'Remove-Item -LiteralPath $bootstrapScript' <<<"$git_bootstrap" ||
	fail "Windows Git bootstrap must clean the downloaded helper"
if grep -Fq 'choco.exe' <<<"$git_bootstrap"; then
	fail "Windows Git bootstrap must not require an absent package manager"
fi

[ -f "$REPO_ROOT/ci/ensure-git-for-checkout.ps1" ] ||
	fail "Windows Git bootstrap helper is missing"
[ -f "$REPO_ROOT/ci/test/ensure-git-for-checkout.ps1" ] ||
	fail "Windows Git bootstrap behavioral test is missing"
grep -Fq 'v2.55.0.windows.3/PortableGit-2.55.0.3-64-bit.7z.exe' \
	"$REPO_ROOT/ci/ensure-git-for-checkout.ps1" ||
	fail "Windows Git bootstrap must pin the reviewed official PortableGit asset"
grep -Fq 'ab00566336b5472120f9a52d34f2e79c5406535792acb0548001ffd0bd090e5d' \
	"$REPO_ROOT/ci/ensure-git-for-checkout.ps1" ||
	fail "Windows Git bootstrap must pin the reviewed PortableGit SHA256"
grep -Fq '"GIT_CONFIG_KEY_0=core.longpaths"' \
	"$REPO_ROOT/ci/ensure-git-for-checkout.ps1" ||
	fail "Windows Git bootstrap must propagate long-path support to recursive checkout"
grep -Fq '"GIT_CONFIG_PARAMETERS="' \
	"$REPO_ROOT/ci/ensure-git-for-checkout.ps1" ||
	fail "Windows Git bootstrap must neutralize inherited inline Git configuration"
grep -Fq './ci/test/ensure-git-for-checkout.ps1' <<<"$bootstrap_contract_step" ||
	fail "Windows job must run the Git bootstrap behavioral contract"

# Post-checkout compiler/build-tool provisioning uses only reviewed official
# immutable assets. The helper owns exact digest, layout and version checks,
# transactional activation, PATH propagation and rollback; the workflow calls
# it once and runs its hermetic behavioral contract before the real gate.
[ -f "$REPO_ROOT/ci/ensure-origin-dap-windows-toolchain.ps1" ] ||
	fail "Windows origin-DAP toolchain helper is missing"
[ -f "$REPO_ROOT/ci/test/ensure-origin-dap-windows-toolchain.ps1" ] ||
	fail "Windows origin-DAP toolchain behavioral test is missing"
[ "$(printf '%s\n' "$toolchain_step" | grep -c 'run: ./ci/ensure-origin-dap-windows-toolchain.ps1$')" -eq 1 ] ||
	fail "Windows job must invoke the reviewed origin-DAP toolchain helper exactly once"
[ "$(printf '%s\n' "$toolchain_step" | grep -c 'shell: powershell$')" -eq 1 ] ||
	fail "Windows toolchain provisioning must remain Windows PowerShell 5.1 compatible"
grep -Fq './ci/test/ensure-origin-dap-windows-toolchain.ps1' <<<"$bootstrap_contract_step" ||
	fail "Windows job must run the origin-DAP toolchain behavioral contract"
grep -Fq 'JUST_WIN_X64_SHA256=f0acf3f8ccbcf360b481baae9cae4c921774c89d5d932012481d3e0bda78ab39' \
	"$REPO_ROOT/non-nix-build/windows/toolchain-versions.env" ||
	fail "Windows pins must contain the reviewed official Just SHA256"
grep -Fq 'NIMBLE_VERSION=0.20.1' \
	"$REPO_ROOT/non-nix-build/windows/toolchain-versions.env" ||
	fail "Windows pins must contain the nimble version bundled with Nim 2.2.8"
for reviewed_digest in \
	2c503361f8bf26fa9e7caccb6db04d6b271d5f0ad3da0616cf40e9a51335c89c \
	11fe2415a64a791b899cc78e2eeacdde93b5f122f2fabc447db36d38002bfb8c \
	f0acf3f8ccbcf360b481baae9cae4c921774c89d5d932012481d3e0bda78ab39; do
	grep -Fq "$reviewed_digest" "$REPO_ROOT/non-nix-build/windows/toolchain-versions.env" ||
		fail "Windows pins omitted reviewed digest $reviewed_digest"
done
for required_companion in capnpc-c++.exe capnpc-capnp.exe nimble.exe; do
	grep -Fq "Name = \"$required_companion\"" \
		"$REPO_ROOT/ci/ensure-origin-dap-windows-toolchain.ps1" ||
		fail "Windows origin-DAP toolchain omitted $required_companion"
done

# The job checks out WITHOUT submodules and fetches the ones it uses itself
# (a recursive checkout cloned all 37 one by one, 13 of a 20-minute Checkout
# on an ephemeral runner). What `submodules: recursive` used to protect
# against is actions/checkout's REST-API fallback, which cannot fetch
# submodules and leaves no .git. Three things together keep that protection:
#   (a) Git is installed before actions/checkout, so there is no fallback;
#   (b) exactly the listed submodules are fetched explicitly after checkout;
#   (c) the step right after checkout fails the job when there is no .git.
# check_windows_checkout_contract prints the first one a job lacks and
# returns 1; the cases below prove it refuses each missing piece.
readonly WINDOWS_PER_PR_SUBMODULES="libs/nim-result
libs/nim-stew
libs/tree-sitter-aiken
libs/tree-sitter-cadence
libs/tree-sitter-cairo
libs/tree-sitter-circom
libs/tree-sitter-leo
libs/tree-sitter-masm
libs/tree-sitter-move-on-aptos
libs/tree-sitter-nim
libs/tree-sitter-sway
libs/tree-sitter-tolk"

check_windows_checkout_contract() {
	local job="$1" names git_n co_n verify_n fetch_n co_text verify_text fetch_text fetched
	names="$(printf '%s\n' "$job" | sed -n 's/^      - name: //p')"
	git_n="$({ grep -m1 -nFx 'Ensure Git and Git Bash are on PATH' <<<"$names" || true; } | cut -d: -f1)"
	co_n="$({ grep -m1 -nFx 'Checkout' <<<"$names" || true; } | cut -d: -f1)"
	verify_n="$({ grep -m1 -nFx 'Verify the checkout is a Git repository' <<<"$names" || true; } | cut -d: -f1)"
	fetch_n="$({ grep -m1 -nFx 'Fetch the submodules this job uses' <<<"$names" || true; } | cut -d: -f1)"
	if [ -z "$git_n" ] || [ -z "$co_n" ] || [ "$git_n" -ge "$co_n" ]; then
		echo "(a) Git must be installed before actions/checkout"
		return 1
	fi
	co_text="$(printf '%s\n' "$job" | workflow_step 'Checkout')"
	if ! grep -q '^          submodules: false$' <<<"$co_text"; then
		echo "(b) actions/checkout must not fetch submodules itself (submodules: false)"
		return 1
	fi
	if [ -z "$fetch_n" ] || [ "$fetch_n" -le "$co_n" ]; then
		echo "(b) the submodules must be fetched explicitly after checkout"
		return 1
	fi
	fetch_text="$(printf '%s\n' "$job" | workflow_step 'Fetch the submodules this job uses')"
	fetched="$({ grep -oE '"libs/[A-Za-z0-9_.-]+"' <<<"$fetch_text" || true; } | tr -d '"' | sort -u)"
	if ! grep -q 'submodule update --init' <<<"$fetch_text" ||
		[ "$fetched" != "$WINDOWS_PER_PR_SUBMODULES" ]; then
		echo "(b) the explicit fetch must fetch exactly the listed submodules"
		return 1
	fi
	verify_text="$(printf '%s\n' "$job" | workflow_step 'Verify the checkout is a Git repository')"
	if [ -z "$verify_n" ] || [ "$verify_n" -ne $((co_n + 1)) ] ||
		! grep -Fq '".git"' <<<"$verify_text" || ! grep -q 'throw' <<<"$verify_text"; then
		echo "(c) the step right after checkout must fail the job when there is no .git"
		return 1
	fi
	return 0
}

# Drop the step named $2 from job text $1.
without_step() {
	printf '%s\n' "$1" | awk -v step="$2" '
    $0 == "      - name: " step { skip = 1; next }
    skip && $0 ~ /^      - name: / { skip = 0 }
    !skip { print }
  '
}

expect_checkout_refused() { # label, expected reason prefix, job text
	local reason
	if reason="$(check_windows_checkout_contract "$3")"; then
		fail "the Windows checkout contract accepted a job $1"
	fi
	[[ $reason == "$2"* ]] ||
		fail "the Windows checkout contract refused a job $1 for the wrong reason: $reason"
}

if ! checkout_reason="$(check_windows_checkout_contract "$windows_per_pr")"; then
	fail "Windows per-PR origin-DAP checkout: $checkout_reason"
fi
expect_checkout_refused "without the Git bootstrap" "(a)" \
	"$(without_step "$windows_per_pr" 'Ensure Git and Git Bash are on PATH')"
expect_checkout_refused "whose checkout fetches submodules recursively" "(b)" \
	"${windows_per_pr//          submodules: false/          submodules: recursive}"
expect_checkout_refused "without the explicit submodule fetch" "(b)" \
	"$(without_step "$windows_per_pr" 'Fetch the submodules this job uses')"
expect_checkout_refused "that fetches a submodule too few" "(b)" \
	"$(grep -v '"libs/nim-stew", ' <<<"$windows_per_pr" || true)"
expect_checkout_refused "that fetches an unlisted submodule" "(b)" \
	"${windows_per_pr//\"libs\/tree-sitter-cadence\")/\"libs/tree-sitter-cadence\", \"libs/zip\")}"
expect_checkout_refused "without the .git check" "(c)" \
	"$(without_step "$windows_per_pr" 'Verify the checkout is a Git repository')"
# Matched by SHAPE, not by the mint step's id of the day. The id moved from
# `app-token` to `ci_token` when the workflows were consolidated onto a single
# mint step per job, and an id-literal assertion would have started failing on
# a workflow that had in fact got MORE correct. What must hold is that this
# checkout authenticates with a token minted in this job at all -- the
# credential contract in ci/test/sibling-provisioning-test.sh is what pins the
# id to a mint step that actually exists.
[ "$(printf '%s\n' "$checkout_step" |
	grep -cE 'token: \$\{\{ steps\.[A-Za-z0-9_-]+\.outputs\.token \}\}$')" -eq 1 ] ||
	fail "Windows checkout must retain the generated CI token"
grep -Fq 'run: just test-origin-dap' <<<"$required_gate_step" ||
	fail "Windows required gate must still run the strict origin-DAP router"
[ "$(printf '%s\n' "$required_gate_step" | grep -c 'shell: bash$')" -eq 1 ] ||
	fail "Windows required gate must still run under Git Bash"
if grep -Eq 'continue-on-error:|CT_ORIGIN_DAP_REQUIRED: "0"' <<<"$required_gate_step"; then
	fail "Windows required origin-DAP gate must not tolerate failure or skips"
fi

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/codetracer-origin-dap-self-test.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT
fake_cargo="$tmp_dir/fake-cargo"
cat >"$fake_cargo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -eq 3 ] && [ "$1" = "test" ] && [ "$2" = "--test" ] \
  && [ "$3" = "origin_dap_gate_test" ]; then
  echo "test result: ok. 4 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out"
  exit 0
fi

if [ "$#" -eq 5 ] && [ "$1" = "test" ] && [ "$2" = "--test" ] \
  && [ "$3" = "origin_python_dap_test" ] && [ "$4" = "--" ] \
  && [ "$5" = "--list" ]; then
  cat <<'LIST'
test_origin_python_simple_trivial_chain: test
test_origin_python_computational_origin: test
test_origin_python_parameter_pass: test
test_origin_python_return_capture: test
test_origin_python_destructuring_or_index: test
test_origin_python_augmented_assignment: test
test_origin_python_walrus_in_condition: test

7 tests, 0 benchmarks
LIST
  exit 0
fi

if [ "$#" -eq 5 ] && [ "$1" = "test" ] && [ "$2" = "--test" ] \
  && [ "$3" = "origin_python_dap_test" ] && [ "$4" = "--" ] \
  && [ "$5" = "--nocapture" ]; then
  if [ "${FAKE_ORIGIN_DAP_SKIP:-0}" = "1" ]; then
    echo "SKIPPED: python/fake: recorder unavailable"
  fi
  echo "test result: ok. 7 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s"
  exit 0
fi

echo "unexpected fake cargo arguments: $*" >&2
exit 64
EOF
chmod +x "$fake_cargo"

required_success="$(
	CT_TEST_LANGS=python \
		CT_ORIGIN_DAP_REQUIRED=1 \
		ORIGIN_DAP_SKIP_GATE_SELF_TESTS=1 \
		ORIGIN_DAP_CARGO_BIN="$fake_cargo" \
		"$GATE" 2>&1
)"
grep -Fq "origin-DAP required summary: expected=7 executed=7 skipped=0" <<<"$required_success" ||
	fail "required success did not emit the exact completion summary"

set +e
required_skip="$(
	CT_TEST_LANGS=python \
		CT_ORIGIN_DAP_REQUIRED=1 \
		FAKE_ORIGIN_DAP_SKIP=1 \
		ORIGIN_DAP_SKIP_GATE_SELF_TESTS=1 \
		ORIGIN_DAP_CARGO_BIN="$fake_cargo" \
		"$GATE" 2>&1
)"
required_skip_status=$?
set -e
[ "$required_skip_status" -ne 0 ] || fail "required mode accepted a SKIPPED sentinel"
grep -Fq "emitted a SKIPPED sentinel" <<<"$required_skip" ||
	fail "required skip reported the wrong failure"
if grep -Fq "origin-DAP required summary: expected=7 executed=7 skipped=0" <<<"$required_skip"; then
	fail "required skip emitted the successful completion summary"
fi

optional_skip="$(
	CT_TEST_LANGS=python \
		CT_ORIGIN_DAP_REQUIRED=0 \
		FAKE_ORIGIN_DAP_SKIP=1 \
		ORIGIN_DAP_SKIP_GATE_SELF_TESTS=1 \
		ORIGIN_DAP_CARGO_BIN="$fake_cargo" \
		"$GATE" 2>&1
)"
grep -Fq "Selected Value Origin Tracking DAP suites passed." <<<"$optional_skip" ||
	fail "developer-optional mode no longer accepts an intentional skip"

# The real required gate invokes this contract test while
# CT_ORIGIN_DAP_REQUIRED=1 is ambient. Re-run this script once under that
# exact environment to prevent optional selector cases from accidentally
# inheriting required mode again. The child sentinel prevents recursion.
if [ "${ORIGIN_DAP_AMBIENT_REQUIRED_CHILD:-0}" != "1" ]; then
	ambient_required_self_test="$(
		CT_ORIGIN_DAP_REQUIRED=1 \
			ORIGIN_DAP_AMBIENT_REQUIRED_CHILD=1 \
			bash "$REPO_ROOT/ci/test/origin-dap-gate.sh" 2>&1
	)" || fail "shell contract self-test failed under ambient required mode"
	grep -Fq "origin-DAP shell contract tests passed" <<<"$ambient_required_self_test" ||
		fail "ambient-required shell contract self-test omitted its success marker"
fi

# (c) on the WHOLE gate, not only on the contract function: a copy of the real
# workflow whose only defect is the missing .git check must be refused with the
# (c) message. Two ways to have that one defect while keeping every other
# assertion -- including the twelve-step Windows PowerShell count -- intact:
# the step stays but checks nothing, or it checks but no longer comes right
# after checkout. The child sentinel prevents recursion.
if [ "${ORIGIN_DAP_GATE_MUTATION_CHILD:-0}" != "1" ]; then
	mutation_dir="$(mktemp -d "${TMPDIR:-/tmp}/codetracer-origin-dap-gate-mutation.XXXXXX")"
	expect_whole_gate_refuses_c() { # label, mutated workflow file
		local out
		if out="$(ORIGIN_DAP_GATE_MUTATION_CHILD=1 ORIGIN_DAP_AMBIENT_REQUIRED_CHILD=1 \
			ORIGIN_DAP_GATE_WORKFLOW="$2" bash "$REPO_ROOT/ci/test/origin-dap-gate.sh" 2>&1)"; then
			rm -rf "$mutation_dir"
			fail "the whole gate accepted a workflow $1"
		fi
		grep -Fq "(c) the step right after checkout must fail the job when there is no .git" <<<"$out" || {
			rm -rf "$mutation_dir"
			fail "the whole gate refused a workflow $1, but not for (c): $(tail -n1 <<<"$out")"
		}
	}
	# The .git check's body replaced by a step that checks nothing.
	awk '
		/^  origin-dap-windows:$/ { job = 1 }
		job && /^  [A-Za-z0-9_-]+:$/ && !/^  origin-dap-windows:$/ { job = 0 }
		job && $0 == "      - name: Verify the checkout is a Git repository" { step = 1; print; next }
		step && /^      - name: / { step = 0 }
		step && /^        run: \|$/ { print; print "          Write-Host \"no check\""; skip = 1; next }
		step && skip && /^          / { next }
		{ print }
	' "$WORKFLOW" >"$mutation_dir/neutered.yml"
	expect_whole_gate_refuses_c "whose .git check checks nothing" "$mutation_dir/neutered.yml"
	# The .git check moved after the submodule fetch.
	awk '
		/^  origin-dap-windows:$/ { job = 1 }
		job && /^  [A-Za-z0-9_-]+:$/ && !/^  origin-dap-windows:$/ { job = 0 }
		job && $0 == "      - name: Verify the checkout is a Git repository" { held = 1 }
		held && $0 == "      - name: Fetch the submodules this job uses" { held = 0; moving = 1 }
		moving && $0 == "      - name: Restore the toolchain cache" { printf "%s", block; moving = 0 }
		held { block = block $0 "\n"; next }
		{ print }
	' "$WORKFLOW" >"$mutation_dir/moved.yml"
	expect_whole_gate_refuses_c "whose .git check is not right after checkout" "$mutation_dir/moved.yml"
	rm -rf "$mutation_dir"
fi

echo "origin-DAP shell contract tests passed"
