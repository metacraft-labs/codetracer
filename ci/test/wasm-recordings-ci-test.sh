#!/usr/bin/env bash
# Source-shape contract for the real fixture lane. No tools are mocked: the
# fixture entry point separately exercises fresh recordings and replay controls.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
workflow="${1:-.github/workflows/codetracer.yml}"
job() { sed -n "/^  $1:/,/^  [a-zA-Z0-9_-]*:/p" "$workflow" | sed '$d'; }
lane="$(job wasm-recordings)"
fail() {
	echo "wasm-recordings-ci: $*" >&2
	exit 1
}
[[ -n $lane ]] || fail 'missing wasm-recordings job'
grep -Eq 'uses: metacraft-labs/metacraft-github-actions/setup-dev-env@[0-9a-f]{40}$' <<<"$lane" || fail 'missing setup action, named by its full commit id'
grep -Eq "^[[:space:]]+codetracer-trace-format[[:space:]]*$" <<<"$lane" || fail 'missing lock-pinned Rust trace writer'
# The decoder's own recipe builds ct-print alone, with that repository's shell:
# its plain `build` goes through `repro`, which the shell does not carry.
for entry in codetracer-wasm-recorder:build codetracer-wasm-instrumenter:build codetracer-trace-format-nim:build-ct-print; do
	sibling="${entry%%:*}"
	recipe="${entry#*:}"
	grep -Eq "^[[:space:]]+${sibling}[[:space:]]*$" <<<"$lane" || fail "$sibling must resolve from the committed lock"
	# Check the command in the same step as its working directory: merely naming
	# the producer does not build it, and another producer's build is no substitute.
	# It enters that environment with a GC root (ci/test/dev-shell-gcroot-test.py).
	cmd="        run: nix develop . --profile \"\${CT_GCROOT_DIR:-\$RUNNER_TEMP}/${sibling}-shell\" --command just ${recipe}"
	awk -v directory="../$sibling" -v cmd="$cmd" '
    /^      - / { selected = 0 }
    $1 == "working-directory:" { selected = ($2 == directory) }
    selected && $0 == cmd { found = 1 }
    END { exit !found }
  ' <<<"$lane" || fail "$sibling must be built in its own development environment"
done
for command in \
	'        run: nix develop .#ci --command cargo build --locked --manifest-path src/backend-manager/Cargo.toml' \
	'        run: nix develop .#ci --command just verify-wasm-recordings'; do
	grep -Fxq -- "$command" <<<"$lane" || fail "missing required command: $command"
done
# The job-level selector every codetracer.yml job carries since 4fa52c6a06b
# (a dispatch can run named jobs only), with its rule against pull requests from
# forks, chooses whether the job runs at all. It skips no step of a run that happens, so it is not what this check forbids.
selector="    if: \${{ (!inputs.jobs || fromJSON(needs.select.outputs.run)['wasm-recordings']) && (github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository) }}"
steps="$(grep -vxF -- "$selector" <<<"$lane")"
# Neither does the last step, which only removes cargo's output.
clear_step="      - name: Clear this job's build folders
        if: always()
        run: bash ci/lib/clear-build-folders.sh"
steps="${steps/"$clear_step"/}"
if grep -Eq 'continue-on-error:|if:|\|\|[[:space:]]*(true|:)' <<<"$steps"; then
	fail 'the required fixture lane must not suppress failures or skip steps'
fi
grep -Eq '^      - wasm-recordings$' <<<"$(job ci-verdict)" || fail 'ci-verdict must require the fixture lane'
grep -Fxq '  bash ci/test/wasm-recordings.sh' justfile || fail 'fixture recipe must execute the fixture entry point'
for fixture in wasm-memory-calldata wasm-nan-payloads wasm-parity-corpus; do
	grep -qF "$fixture" ci/test/wasm-recordings.sh || fail "fixture entry point omits $fixture"
done
echo 'wasm-recordings-ci: OK'
