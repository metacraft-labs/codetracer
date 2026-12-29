#!/usr/bin/env bash
# Remove the cargo target folders a CI job fills: this checkout's db-backend and
# backend-manager, and the codetracer-native-backend clone beside it.
#
# A self-hosted runner keeps its work folder between jobs, and these folders
# take gigabytes of its disk. A job runs this once after its checkout, for what
# an earlier job left, and once as its last step. It works on the checkout it
# lies in and never follows a link. Only for CI: a developer's checkout keeps
# its build folders.
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
	echo "clear-build-folders: only for a CI job (GITHUB_ACTIONS is not true)" >&2
	exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
beside="$(dirname "$root")"
echo "CARGO_TARGET_DIR: ${CARGO_TARGET_DIR:-unset, cargo builds in the checkout}"

for crate in "$root/src/db-backend" "$root/src/backend-manager" "$beside/codetracer-native-backend"; do
	if [ -L "$crate" ] || [ -L "$crate/target" ]; then
		echo "kept: $crate/target is reached through a link"
	elif [ -d "$crate/target" ]; then
		rm -rf -- "$crate/target"
		echo "removed: $crate/target"
	fi
done
