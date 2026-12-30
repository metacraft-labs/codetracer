#!/usr/bin/env bash
# Source this: it exports the Agent Harbor inputs of the suites that drive a
# real Agent Harbor session (CTF-M13), from the pins in nix/ah-test-kit.nix,
# for `just test-tui` and `just test-gpui-shell`.
#
#   AH_SERVER_BIN    the pinned public release's `ah`
#   MOCK_AGENT_BIN   the test kit's `mock-agent`        (once the kit is pinned)
#   AH_SCENARIO_DIR  the test kit's e2e scenario files  (once the kit is pinned)
#
# A variable the caller has already set is left alone, so a developer's own
# agent-harbor build still wins. Nothing is fetched when all three are set,
# and nothing at all on a system the tarballs do not exist for. The fetch is
# a fixed-output Nix build checked against the pinned sha256; a failure is
# reported and the variable left unset, so the suites report a missing input
# rather than this script aborting the lane.

# ah_test_inputs_build NAME NIX-BUILD-COMMAND...: runs the build, its log in
# ${TMPDIR}/ah-test-inputs-NAME.log, and prints the out path. Each caller spells
# its `nix build .#<package>` in full, on one line, so
# ci/test/flake-packages-built-test.sh sees which package a CI lane builds here.
ah_test_inputs_build() {
	local name=$1
	shift
	"$@" 2>"${TMPDIR:-/tmp}/ah-test-inputs-${name}.log" | tail -1
}

if [ "$(uname -sm)" = "Linux x86_64" ]; then
	if [ -z "${AH_SERVER_BIN:-}" ]; then
		if ah_release="$(ah_test_inputs_build ah-release-portable nix build --no-link --print-out-paths '.#ah-release-portable')" && [ -x "${ah_release}/bin/ah" ]; then
			export AH_SERVER_BIN="${ah_release}/bin/ah"
			echo "ah-test-inputs: AH_SERVER_BIN=${AH_SERVER_BIN}" >&2
		else
			echo "ah-test-inputs: could not build the pinned ah (see ${TMPDIR:-/tmp}/ah-test-inputs-ah-release-portable.log)" >&2
		fi
	fi
	if [ -z "${MOCK_AGENT_BIN:-}" ] || [ -z "${AH_SCENARIO_DIR:-}" ]; then
		if nix eval --raw ".#packages.x86_64-linux.ah-test-kit.name" >/dev/null 2>&1; then
			if ah_kit="$(ah_test_inputs_build ah-test-kit nix build --no-link --print-out-paths '.#ah-test-kit')" && [ -x "${ah_kit}/bin/mock-agent" ]; then
				[ -n "${MOCK_AGENT_BIN:-}" ] || export MOCK_AGENT_BIN="${ah_kit}/bin/mock-agent"
				[ -n "${AH_SCENARIO_DIR:-}" ] || export AH_SCENARIO_DIR="${ah_kit}/share/e2e-scenarios"
				echo "ah-test-inputs: MOCK_AGENT_BIN=${MOCK_AGENT_BIN} AH_SCENARIO_DIR=${AH_SCENARIO_DIR}" >&2
			else
				echo "ah-test-inputs: could not build the pinned test kit (see ${TMPDIR:-/tmp}/ah-test-inputs-ah-test-kit.log)" >&2
			fi
		else
			echo "ah-test-inputs: no test kit is pinned yet (nix/ah-test-kit.nix); MOCK_AGENT_BIN and AH_SCENARIO_DIR are the caller's" >&2
		fi
	fi
fi
unset -f ah_test_inputs_build
