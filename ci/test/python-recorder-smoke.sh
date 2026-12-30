#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR=$(git rev-parse --show-toplevel)
cd "${ROOT_DIR}"

# Use a pre-built ct binary if CODETRACER_E2E_CT_PATH is set (e.g. from
# `nix build`), otherwise fall back to building a dev binary with `just build-once`.
if [[ -n ${CODETRACER_E2E_CT_PATH:-} ]]; then
	CT_BIN="${CODETRACER_E2E_CT_PATH}"
	echo "Using pre-built ct: ${CT_BIN}"
else
	echo '###############################################################################'
	echo "Building Codetracer CLI for smoke test"
	echo '###############################################################################'

	nix develop .#devShells.x86_64-linux.default --command just build-once

	CT_BIN="${CODETRACER_BUILD_DIR:-${ROOT_DIR}/src/build-debug-repro}/bin/ct"
fi
if [[ ! -x ${CT_BIN} ]]; then
	echo "error: ${CT_BIN} not found after build"
	exit 1
fi

# The interpreter both venvs below are built from. NOT a bare `python3`: that
# resolves from PATH, and a dev shell can carry more than one Python (it
# carried two, 3.12 and 3.13, until nix/python.nix collapsed the choice), so
# the version this lane tested was decided by package ordering rather than by
# anything anyone wrote down. $CODETRACER_PYTHON_CMD is exported by
# nix/shells/ci-base.nix from that single pin. The fallback keeps the script
# runnable outside the dev shell, where there is no pin to honour.
#
# Deliberately WITHOUT --system-site-packages: the second venv below must NOT
# be able to import codetracer_python_recorder — that is the whole point of the
# "recorder module is missing" case — and inheriting the pinned environment's
# site-packages would hand it the module and make that check vacuous.
SMOKE_PYTHON="${CODETRACER_PYTHON_CMD:-python3}"
echo "smoke venvs will be built from: ${SMOKE_PYTHON} ($("${SMOKE_PYTHON}" -V 2>&1))"

VENV_DIR=$(mktemp -d -t codetracer-python-recorder-smoke-venv-XXXXXX)
TRACE_DIR=$(mktemp -d -t codetracer-python-recorder-smoke-trace-XXXXXX)
MISSING_VENV_DIR=""
MISSING_TRACE_DIR=""
MISSING_INTERP_TRACE_DIR=""
EMPTY_PATH_DIR=""
ONE_VAR_TRACE_DIRS=()

cleanup() {
	if type deactivate >/dev/null 2>&1; then
		deactivate || true
	fi
	rm -rf "${VENV_DIR}" "${TRACE_DIR}"
	if [[ -n ${MISSING_VENV_DIR} ]]; then
		rm -rf "${MISSING_VENV_DIR}"
	fi
	if [[ -n ${MISSING_TRACE_DIR} ]]; then
		rm -rf "${MISSING_TRACE_DIR}"
	fi
	if [[ -n ${MISSING_INTERP_TRACE_DIR} ]]; then
		rm -rf "${MISSING_INTERP_TRACE_DIR}"
	fi
	if [[ -n ${EMPTY_PATH_DIR} ]]; then
		rm -rf "${EMPTY_PATH_DIR}" "${ONE_VAR_TRACE_DIRS[@]}"
	fi
}
trap cleanup EXIT

echo '###############################################################################'
echo "Preparing virtual environment with codetracer-python-recorder"
echo '###############################################################################'

"${SMOKE_PYTHON}" -m venv "${VENV_DIR}"
# shellcheck source=/dev/null
source "${VENV_DIR}/bin/activate"
python -m pip install --upgrade pip
# Prefer sibling repo, fall back to submodule path
WORKSPACE_ROOT="$(cd "${ROOT_DIR}/.." 2>/dev/null && pwd)"
if [ -d "${WORKSPACE_ROOT}/codetracer-python-recorder/codetracer-python-recorder" ]; then
	python -m pip install "${WORKSPACE_ROOT}/codetracer-python-recorder/codetracer-python-recorder"
elif [ -d "${ROOT_DIR}/libs/codetracer-python-recorder/codetracer-python-recorder" ]; then
	python -m pip install "${ROOT_DIR}/libs/codetracer-python-recorder/codetracer-python-recorder"
else
	echo "error: codetracer-python-recorder not found in sibling or submodule paths"
	exit 1
fi

echo '###############################################################################'
echo "Running python recorder smoke test via ct record"
echo '###############################################################################'

TRACE_PROGRAM="${ROOT_DIR}/examples/python_script.py"
export TRACE_DIR

"${CT_BIN}" record -o="${TRACE_DIR}" "${TRACE_PROGRAM}"

# The production recorder writes a single `.ct` container. A `trace.json`
# here would be test-oracle output, which CodeTracer refuses to open.
if [[ -f "${TRACE_DIR}/trace.json" ]]; then
	echo "error: ct record wrote a trace.json (test-oracle output, not a recording) at ${TRACE_DIR}"
	exit 1
fi

shopt -s nullglob
CT_FILES=("${TRACE_DIR}"/*.ct)
shopt -u nullglob
if [[ ${#CT_FILES[@]} -ne 1 ]]; then
	echo "error: expected exactly one .ct container in ${TRACE_DIR}, found ${#CT_FILES[@]}"
	ls -la "${TRACE_DIR}"
	exit 1
fi

echo '###############################################################################'
echo "Recording with no recorder on PATH, one variable at a time"
echo '###############################################################################'

# An installed CodeTracer ships no Python recorder, so these two variables are
# how a user without the recorder on PATH names one.  PATH is an empty
# directory: whatever records was found through the variable alone.
EMPTY_PATH_DIR=$(mktemp -d -t codetracer-python-recorder-empty-path-XXXXXX)
CT_ABS="$(command -v "${CT_BIN}")"
for variable in \
	"CODETRACER_PYTHON_INTERPRETER=${VENV_DIR}/bin/python" \
	"CODETRACER_PYTHON_RECORDER_PATH=${VENV_DIR}/bin/codetracer-python-recorder"; do
	ONE_VAR_TRACE_DIR=$(mktemp -d -t codetracer-python-recorder-one-var-trace-XXXXXX)
	ONE_VAR_TRACE_DIRS+=("${ONE_VAR_TRACE_DIR}")
	env -u CODETRACER_PYTHON_INTERPRETER -u CODETRACER_PYTHON_RECORDER_PATH \
		-u PYTHON_EXECUTABLE -u PYTHONEXECUTABLE -u PYTHON \
		"${variable}" PATH="${EMPTY_PATH_DIR}" \
		"${CT_ABS}" record -o="${ONE_VAR_TRACE_DIR}" "${TRACE_PROGRAM}"
	if [[ -z $(find "${ONE_VAR_TRACE_DIR}" -maxdepth 1 -name '*.ct' -print -quit) ]]; then
		echo "error: ct record with only ${variable%%=*} set wrote no .ct container"
		exit 1
	fi
done

echo '###############################################################################'
echo "A multiprocessing 'spawn' program: plain python, the old -m launch, ct record"
echo '###############################################################################'

# `ct record` starts the recorder with `python -c <launcher>`, not `python -m`.
# A `spawn` child re-imports the program's `__main__` from its file to find
# the function it runs, so a launch that loses track of the program's file
# breaks it. The program's own lines must be the same in all three.
SPAWN_DIR=$(mktemp -d -t codetracer-python-recorder-spawn-XXXXXX)
cat >"${SPAWN_DIR}/spawn_program.py" <<'SPAWN'
import multiprocessing as mp


def square(x):
    return x * x


if __name__ == "__main__":
    mp.set_start_method("spawn")
    with mp.Pool(2) as pool:
        print("squares:", pool.map(square, range(6)))
    child = mp.Process(target=square, args=(3,))
    child.start()
    child.join()
    print("child exitcode:", child.exitcode)
SPAWN
spawn_lines() { grep -E '^(squares|child exitcode):' || true; }
SPAWN_PLAIN=$(cd "${SPAWN_DIR}" && "${VENV_DIR}/bin/python" spawn_program.py | spawn_lines)
SPAWN_OLD=$(cd "${SPAWN_DIR}" && "${VENV_DIR}/bin/python" -m codetracer_python_recorder \
	--out-dir "${SPAWN_DIR}/old" spawn_program.py | spawn_lines)
SPAWN_NEW=$(cd "${SPAWN_DIR}" && CODETRACER_PYTHON_INTERPRETER="${VENV_DIR}/bin/python" \
	"${CT_BIN}" record -o="${SPAWN_DIR}/new" spawn_program.py | spawn_lines)
echo "plain: ${SPAWN_PLAIN//$'\n'/ | }"
echo "old -m: ${SPAWN_OLD//$'\n'/ | }"
echo "ct record: ${SPAWN_NEW//$'\n'/ | }"
if [[ -z ${SPAWN_PLAIN} || ${SPAWN_PLAIN} != "${SPAWN_OLD}" || ${SPAWN_PLAIN} != "${SPAWN_NEW}" ]]; then
	echo "error: the spawn program's output differs between plain python, the -m launch and ct record"
	exit 1
fi
rm -rf "${SPAWN_DIR}"

echo '###############################################################################'
echo "Verifying failure mode when recorder module is missing"
echo '###############################################################################'

deactivate

MISSING_VENV_DIR=$(mktemp -d -t codetracer-python-recorder-missing-venv-XXXXXX)
"${SMOKE_PYTHON}" -m venv "${MISSING_VENV_DIR}"

MISSING_TRACE_DIR=$(mktemp -d -t codetracer-python-recorder-missing-trace-XXXXXX)

# Without PYTHONPATH too: a dev shell exports one that reaches the recorder's
# package, which would hand this venv the module exactly as
# --system-site-packages would (see the venvs above), and `ct` would rightly
# record with it.
set +e
MISSING_OUTPUT=$(env -u PYTHONPATH CODETRACER_PYTHON_INTERPRETER="${MISSING_VENV_DIR}/bin/python" "${CT_BIN}" record -o="${MISSING_TRACE_DIR}" "${TRACE_PROGRAM}" 2>&1)
STATUS=$?
set -e

if [[ ${STATUS} -eq 0 ]]; then
	echo "error: ct record unexpectedly succeeded without codetracer_python_recorder"
	echo "${MISSING_OUTPUT}"
	exit 1
fi

if ! grep -q "codetracer_python_recorder" <<<"${MISSING_OUTPUT}"; then
	echo "error: failure output did not mention codetracer_python_recorder"
	echo "${MISSING_OUTPUT}"
	exit 1
fi

if ! grep -q -e "-m pip install ./codetracer-python-recorder" <<<"${MISSING_OUTPUT}"; then
	echo "error: failure output did not include installation guidance"
	echo "${MISSING_OUTPUT}"
	exit 1
fi

echo '###############################################################################'
echo "Verifying failure mode when interpreter cannot be located"
echo '###############################################################################'

MISSING_INTERP_TRACE_DIR=$(mktemp -d -t codetracer-python-recorder-missing-interp-trace-XXXXXX)

set +e
MISSING_INTERP_OUTPUT=$(CODETRACER_PYTHON_INTERPRETER="${ROOT_DIR}/nonexistent/python" "${CT_BIN}" record -o="${MISSING_INTERP_TRACE_DIR}" "${TRACE_PROGRAM}" 2>&1)
INTERP_STATUS=$?
set -e

if [[ ${INTERP_STATUS} -eq 0 ]]; then
	echo "error: ct record unexpectedly succeeded with a missing interpreter"
	echo "${MISSING_INTERP_OUTPUT}"
	exit 1
fi

if ! grep -q "CODETRACER_PYTHON_INTERPRETER is set" <<<"${MISSING_INTERP_OUTPUT}"; then
	echo "error: missing interpreter output did not explain which override failed"
	echo "${MISSING_INTERP_OUTPUT}"
	exit 1
fi

if ! grep -q "does not resolve to a Python interpreter" <<<"${MISSING_INTERP_OUTPUT}"; then
	echo "error: missing interpreter output did not describe the resolution failure"
	echo "${MISSING_INTERP_OUTPUT}"
	exit 1
fi

echo '###############################################################################'
echo "Testing ct record-test with pytest"
echo '###############################################################################'

# Re-activate the venv with recorder installed
# shellcheck source=/dev/null
source "${VENV_DIR}/bin/activate"

# Install pytest in the venv
python -m pip install pytest

PYTEST_TEST_FILE="${ROOT_DIR}/test-programs/py_pytest_example/test_calculator.py"

# Test recording a single pytest test function
# ct record-test <testName> <path> <line> <column>
# Line 17 is where test_add_positive is defined
RECORD_TEST_OUTPUT=$("${CT_BIN}" record-test test_add_positive "${PYTEST_TEST_FILE}" 17 0 2>&1)
echo "${RECORD_TEST_OUTPUT}"

# Verify the output contains a recordingId
if ! grep -q "recordingId:" <<<"${RECORD_TEST_OUTPUT}"; then
	echo "error: ct record-test did not output recordingId"
	exit 1
fi

# Extract trace ID and verify the trace exists
PYTEST_TRACE_ID=$(echo "${RECORD_TEST_OUTPUT}" | grep "recordingId:" | tail -1 | sed 's/.*recordingId://')
if [[ -z ${PYTEST_TRACE_ID} ]]; then
	echo "error: could not extract trace ID from ct record-test output"
	exit 1
fi

echo "Successfully recorded pytest test with trace ID: ${PYTEST_TRACE_ID}"

echo "Smoke test succeeded; artifacts stored in ${TRACE_DIR}"
