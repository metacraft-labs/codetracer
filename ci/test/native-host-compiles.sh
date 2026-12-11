#!/usr/bin/env bash
#
# native-host-compiles.sh — `src/frontend/host/native_host.nim` compiles.
#
# WHAT IT CHECKS
# --------------
# Runs `nim check` (the compiler's semantic pass: no C compiler, no link) over
# the native host, the module the terminal front-end (`just build-tui`), the
# GPUI front-end and every TUI suite that opens a recording are built on. A
# type error anywhere in its import closure fails the check and is printed by
# file and line.
#
# What `nim check` does not cover: it runs without the `-d:release` that
# `just build-tui` adds, and its compile-time VM runs no external program
# (`staticExec` returns "" and `gorgeEx` ("", 0), where `nim c` runs both), so
# a break only in a `when defined(release)` arm, or one that depends on such
# output, is left to the build.
#
# WHY IT EXISTS
# -------------
# On 2026-12-10 `native_host.nim` stopped compiling on `agents`. `7fd61224d`
# rewrote the line that lists a trace's `files/` store when `paths.json` gives
# no usable source root, and dropped the `walk` argument of its
# `storedSourcePaths` call: the bound on that scan, which `65dacf8a6` had made
# a required `walk: var PayloadWalk` parameter:
#
#   native_host.nim(838, 31) Error: type mismatch
#   Expression: storedSourcePaths(traceFolder / "files")
#     missing parameter: walk
#
# The terminal front-end and every suite that imports the host stopped
# building, and no CI lane said so. The lane that builds the terminal
# front-end on pushes to `agents` (`.github/workflows/tui-build.yml`) never
# reached its build step while the break was there: its step "Provision
# dependency siblings from repro.lock" failed in one run and was cancelled in
# the other. That step ends with checks that the clones agree with the locks
# (`reprobuild-pinned-siblings`, the repro.lock catalog agreement), and they
# fail on disagreements between locks that the compiler never reads (a clone
# behind reprobuild's pin, a sibling's lock naming another package catalog),
# AFTER every sibling has been cloned. `b89e04160` restored the argument.
#
# This check needs only what `nim check` reads: the Nim sources of the
# siblings `config.nims` resolves and the `libs/` submodules. It needs no
# grammar archive, no Yoga sources and no agreement between the locks, so the
# workflow runs it even when that provisioning step failed after cloning, and
# it takes about ten seconds.
#
# USAGE
#   bash ci/test/native-host-compiles.sh                # the native host
#   bash ci/test/native-host-compiles.sh <module.nim>…  # these modules instead
#
# Run it from the dev shell, whose `nim` is the pinned compiler
# (`ci/toolchain.pin`), with the siblings checked out beside this checkout at
# the revisions `repro.lock` pins (AGENTS.md, "Where a checkout — or a
# worktree — has to live"). Module paths are relative to the repository root,
# or absolute. A module of another checkout is refused: the compiler would
# read that checkout's `config.nims` and this one's module path, and the
# verdict would be about neither tree.
#
# ENVIRONMENT
#   NIM  the compiler to run (default: `nim` on PATH)
#
# EXIT STATUS
#   0  every module passed `nim check`
#   1  a module did not; the compiler's errors are printed under its name
#   2  the check could not run: no compiler, a module that does not exist or
#      belongs to another checkout, or a compiler killed before it finished

set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "${root}" || exit 2

# The modules checked when none are named. Listed, not discovered: a module
# joins this list when everything its import closure needs is in the Nim
# sources above. The front-ends' entry points are not here: theirs also needs
# isonim's Yoga submodule and the front-end assets, which `just build-tui` and
# `just build-gpui` provide.
default_modules=(
	src/frontend/host/native_host.nim
)

# The same module search path `just build-tui` and the `tui` test lane give
# the compiler (`ci/lib/test-lane-files.sh`); the rest comes from `config.nims`.
nim_flags=(--hints:off --warnings:off --path:src/frontend/viewmodel)

# Lines of compiler output shown for a failing module. A missing sibling makes
# every module that imports it fail too, and the first errors name the cause.
max_error_lines=60

nim_bin="${NIM:-nim}"

if [ "$#" -gt 0 ]; then
	modules=("$@")
else
	modules=("${default_modules[@]}")
fi

if ! command -v "${nim_bin}" >/dev/null 2>&1; then
	echo "native-host-compiles: the Nim compiler '${nim_bin}' is not on PATH; run" \
		"the check in the dev shell (repro exec . -- bash ci/test/native-host-compiles.sh)" >&2
	exit 2
fi
for module in "${modules[@]}"; do
	if [ ! -f "${module}" ]; then
		echo "native-host-compiles: no such module: ${module}" >&2
		exit 2
	fi
	module_top="$(env -u GIT_DIR -u GIT_WORK_TREE \
		git -C "$(dirname "${module}")" rev-parse --show-toplevel 2>/dev/null)" ||
		module_top=""
	if [ -n "${module_top}" ] && [ "${module_top}" != "${root}" ]; then
		echo "native-host-compiles: ${module} belongs to another checkout" \
			"(${module_top}); run that checkout's own copy of this check" >&2
		exit 2
	fi
done

# The compiler's version goes into the log, so a red run says which compiler
# gave it (ci/toolchain.pin holds the expected one).
echo "native-host-compiles: $("${nim_bin}" --version 2>/dev/null | head -n 1)"

# A scratch nimcache per run: concurrent runs, and other checkouts on the same
# host, never share or reuse one.
tmp_root="${TMPDIR:-/tmp}"
work="$(mktemp -d "${tmp_root%/}/ct-native-host-compiles.XXXXXX")" || exit 2
trap 'rm -rf "${work}"' EXIT

failed=()
unchecked=()
index=0
for module in "${modules[@]}"; do
	index=$((index + 1))
	log="${work}/check-${index}.log"
	started="${SECONDS}"
	status=0
	"${nim_bin}" check "${nim_flags[@]}" --nimcache:"${work}/nimcache-${index}" \
		"${module}" >"${log}" 2>&1 || status=$?
	if [ "${status}" -eq 0 ]; then
		echo "OK   ${module} ($((SECONDS - started)) s)"
		continue
	fi
	if [ "${status}" -gt 128 ]; then
		# Killed (out of memory, a timeout, a signal): the module was not
		# checked, which is not the same answer as "does not compile".
		unchecked+=("${module}")
		echo "STOP ${module} ($((SECONDS - started)) s): the compiler was killed" \
			"by signal $((status - 128)) before it finished; the module was not checked"
	else
		failed+=("${module}")
		echo "FAIL ${module} ($((SECONDS - started)) s): nim check exited" \
			"with status ${status} and reported:"
	fi
	head -n "${max_error_lines}" "${log}" | sed 's/^/  /'
	total_lines="$(wc -l <"${log}")"
	if [ "${total_lines}" -gt "${max_error_lines}" ]; then
		echo "  … $((total_lines - max_error_lines)) more lines; run the check locally for all of them"
	fi
	if grep -q 'Error: cannot open file' "${log}"; then
		echo "  A module could not be found: check that the siblings are beside this" \
			"checkout at the revisions repro.lock pins, and that the libs/" \
			"submodules are initialised (git submodule update --init)."
	fi
done

if [ "${#failed[@]}" -gt 0 ]; then
	echo "native-host-compiles: ${#failed[@]} of ${#modules[@]} module(s) do not compile:" \
		"${failed[*]}" >&2
	exit 1
fi
if [ "${#unchecked[@]}" -gt 0 ]; then
	echo "native-host-compiles: ${#unchecked[@]} of ${#modules[@]} module(s) could not be" \
		"checked: ${unchecked[*]}" >&2
	exit 2
fi
echo "native-host-compiles: ${#modules[@]} module(s) compile"
