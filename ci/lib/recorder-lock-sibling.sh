#!/usr/bin/env bash
# recorder-lock-sibling.sh -- sourced; defines one function.
#
# sibling_from_recorder_lock <workspace> <recorder repo> <sibling>: check the
# sibling out beside the recorder at the revision the RECORDER's own repro.lock
# pins. The Cardano recorder builds against ../aiken by path (its Cargo.toml),
# which codetracer's locks do not carry; the recorder's lock is the one home of
# that revision. An existing checkout at another revision is moved to it.
sibling_from_recorder_lock() {
	local ws="$1" recorder="$2" sibling="$3" lock rev url dir
	lock="$ws/$recorder/repro.lock"
	rev="$(grep -o "{ name = \"$sibling\", coord_kind[^}]*" "$lock" 2>/dev/null |
		sed -n 's/.*revision = "\([0-9a-f]\{40\}\)".*/\1/p' | head -n 1)"
	url="$(grep -o "{ name = \"$sibling\", coord_kind[^}]*" "$lock" 2>/dev/null |
		sed -n 's/.*url = "\([^"]*\)".*/\1/p' | head -n 1)"
	if [ -z "$rev" ] || [ -z "$url" ]; then
		echo "recorder-lock-sibling: $recorder's repro.lock pins no $sibling" >&2
		return 1
	fi
	dir="$ws/$sibling"
	if [ "$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)" != "$rev" ]; then
		# `|| return`: a caller that tests this function's status runs it with
		# `set -e` off, and a failed fetch must not end in the line below.
		mkdir -p "$dir" || return 1
		git -C "$dir" init -q || return 1
		git -C "$dir" fetch -q --depth 1 "$url" "$rev" || return 1
		git -C "$dir" checkout -q --force "$rev" || return 1
	fi
	echo "$sibling at $rev (from $recorder's repro.lock)"
}
