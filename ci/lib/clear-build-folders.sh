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
# remove_folder <path>: when a job is cancelled, its build can still write for a
# few seconds, and rm then finds the folder not empty. So it is tried again.
remove_folder() {
	local size try
	size="$(du -sh -- "$1" 2>/dev/null | cut -f1)" || true
	for try in 1 2 3 4 5; do
		if rm -rf -- "$1"; then
			echo "removed: $1 (${size:-size unknown})"
			return 0
		fi
		[ "$try" = 5 ] || sleep 3
	done
	echo "clear-build-folders: $1 (${size:-size unknown}) could not be removed" >&2
	return 1
}

echo "CARGO_TARGET_DIR: ${CARGO_TARGET_DIR:-unset, cargo builds in the checkout}"

left=0
for crate in "$root/src/db-backend" "$root/src/backend-manager" "$beside/codetracer-native-backend"; do
	if [ -L "$crate" ] || [ -L "$crate/target" ]; then
		echo "kept: $crate/target is reached through a link"
	elif [ -d "$crate/target" ]; then
		remove_folder "$crate/target" || left=1
	fi
done
exit "$left"
