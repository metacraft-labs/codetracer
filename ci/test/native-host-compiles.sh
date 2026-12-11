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
# WHY IT EXISTS
# -------------
# On 2026-12-10 `native_host.nim` stopped compiling on `agents`. `7fd61224d`
# added a call `storedSourcePaths(traceFolder / "files")` in the one-argument
# form, after `65dacf8a6` had given `storedSourcePaths` a required
# `walk: var PayloadWalk` parameter (the bound on the `files/` store scan):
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
# the revisions `repro.lock` pins (AGENTS.md, "Where a checkout has to live").
# Module paths are relative to the repository root, or absolute.
#
# EXIT STATUS
#   0  every module passed `nim check`
#   1  a module did not; the compiler's errors are printed under its name
#   2  the check could not run: no `nim` on PATH, or a module that does not exist

set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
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

if [ "$#" -gt 0 ]; then
	modules=("$@")
else
	modules=("${default_modules[@]}")
fi

if ! command -v nim >/dev/null 2>&1; then
	echo "native-host-compiles: no 'nim' on PATH; run it in the dev shell" \
		"(repro exec . -- bash ci/test/native-host-compiles.sh)" >&2
	exit 2
fi
for module in "${modules[@]}"; do
	if [ ! -f "${module}" ]; then
		echo "native-host-compiles: no such module: ${module}" >&2
		exit 2
	fi
done

# The compiler's version goes into the log, so a red run says which compiler
# gave it (ci/toolchain.pin holds the expected one).
echo "native-host-compiles: $(nim --version 2>/dev/null | head -n 1)"

# A scratch nimcache per run: concurrent runs, and other checkouts on the same
# host, never share or reuse one.
tmp_root="${TMPDIR:-/tmp}"
work="$(mktemp -d "${tmp_root%/}/ct-native-host-compiles.XXXXXX")" || exit 2
trap 'rm -rf "${work}"' EXIT

failed=()
index=0
for module in "${modules[@]}"; do
	index=$((index + 1))
	log="${work}/check-${index}.log"
	started="${SECONDS}"
	if nim check "${nim_flags[@]}" --nimcache:"${work}/nimcache-${index}" \
		"${module}" >"${log}" 2>&1; then
		echo "OK   ${module} ($((SECONDS - started)) s)"
		continue
	fi
	failed+=("${module}")
	echo "FAIL ${module} ($((SECONDS - started)) s): nim check reported:"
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
echo "native-host-compiles: ${#modules[@]} module(s) compile"
