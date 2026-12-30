#!/usr/bin/env bash
# Build the CI dev shells and the codetracer package, and push their closures to
# the Attic cache that the runner hosts substitute from. Run by
# .github/workflows/cache-push.yml, inside `.#ci` (which carries attic-client).
#
# A shell is pushed as its `inputDerivation`: that derivation's output
# references every input of the shell, so its closure is exactly what
# `nix develop` would otherwise build on a cold runner (780 paths, 15.1 GiB for
# `.#ci`, measured 2026-11-16).
#
# Without an upload login (ATTIC_TOKEN empty or unset) it builds the same
# targets and uploads nothing.

set -euo pipefail

: "${ATTIC_ENDPOINT:?ATTIC_ENDPOINT is required}"
: "${ATTIC_CACHE:?ATTIC_CACHE is required}"

if [ -n "${ATTIC_TOKEN:-}" ]; then
	attic login --set-default codetracer-ci "$ATTIC_ENDPOINT" "$ATTIC_TOKEN"
fi

# shellcheck source=ci/deploy/attic-push-lib.sh
. "$(dirname "$0")/attic-push-lib.sh"

upload() {
	if [ -z "${ATTIC_TOKEN:-}" ]; then
		echo "== NOT uploaded: no upload login"
		return 0
	fi
	attic_push "$@"
}

# test-ui-tests builds ct-mcr in codetracer-native-recorder's own dev shell
# (`nix develop` in the sibling, which sits at the revision codetracer's
# flake.lock pins). That shell is the same derivation as the flake input's at
# that revision (checked 2026-11-16: both evaluate to one .drv), so it is
# pushed from there.
recorder_node="$(jq -r '.nodes.root.inputs["codetracer-native-recorder"]' flake.lock)"
recorder_rev="$(jq -r --arg n "$recorder_node" '.nodes[$n].locked.rev' flake.lock)"
case "$recorder_rev" in
[0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) ;;
*)
	echo "build-nix-and-push-to-attic: cannot read codetracer-native-recorder's revision from flake.lock (got '${recorder_rev}')" >&2
	exit 1
	;;
esac

for target in \
	.#devShells.x86_64-linux.ci.inputDerivation \
	.#devShells.x86_64-linux.default.inputDerivation \
	.#devShells.x86_64-linux.full.inputDerivation \
	"github:metacraft-labs/codetracer-native-recorder/${recorder_rev}#devShells.x86_64-linux.default.inputDerivation" \
	".?submodules=1#codetracer"; do
	echo "== building ${target}"
	# Built first, so that a failure is one line and not the end of its log.
	ci/lib/build-quietly.sh "${target}" nix build --no-link "${target}"
	out="$(nix build --no-link --print-out-paths "${target}")"
	echo "== pushing ${out}"
	# shellcheck disable=SC2086 # one store path per line
	upload ${out}
done

# What #codetracer was BUILT from, not only what it runs with (see
# codetracer_build_closure in attic-push-lib.sh).
echo "== pushing #codetracer's build-time inputs"
mapfile -t build_inputs < <(codetracer_build_closure)
echo "== ${#build_inputs[@]} realised build-time path(s)"
if [ "${#build_inputs[@]}" -gt 0 ]; then
	upload "${build_inputs[@]}"
fi

# The flake's inputs too: a runner whose substituters hold a locked input
# copies it instead of fetching it (see flake_input_store_paths).
echo "== pushing the flake's inputs"
mapfile -t inputs < <(flake_input_store_paths)
echo "== ${#inputs[@]} input source(s) present"
if [ "${#inputs[@]}" -gt 0 ]; then
	upload "${inputs[@]}"
fi

# The terminal front-end's install component, and with it #codetracer-tui (its
# build input): no other job builds either, so a change that broke them went
# unnoticed -- the TUI's import chain reached runquota while the package set no
# RUNQUOTA_SRC, and it failed to compile for as long as nothing built it. Last,
# so a failure here fails this job without holding back the pushes above.
# ci/test/flake-packages-built-test.sh holds that every flake package is built
# by some job, as an input of one, or is a named exception.
echo "== building and pushing #codetracer-tui-component"
tui_out="$(nix build --no-link --print-out-paths '.?submodules=1#codetracer-tui-component')"
# shellcheck disable=SC2086 # one store path per line
upload ${tui_out}
