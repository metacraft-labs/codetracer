#!/usr/bin/env bash
# ci/realise-within-memory.sh COMMAND... -- run a Nix command that may build a
# whole dev shell, with as many builds at once as this container's memory holds,
# and try it again when it fails.
#
# Below 16 GiB one package is built at a time: a single Nim build takes 6.5 GB,
# and with rustc and C compilers beside it a 12 GiB container was full, so the
# kernel ended `nix` itself three times in a row.
#
# A failure is retried, three attempts in all, 30 s then 60 s apart; nix's own
# retry inside a download lasts seconds, not the minute a resolver hiccup can.
# After a kill for memory the next attempt builds less at once, and when there
# is no less left, there is no next attempt.
#
# bash builtins, `sleep` and COMMAND only: it runs outside the dev shell, and a
# nix-darwin runner has no grep or sed on its PATH there.
# CT_CGROUP_DIR and CT_RETRY_PAUSE are for ci/test/realise-within-memory-test.sh.
set -uo pipefail

cgroup="${CT_CGROUP_DIR:-/sys/fs/cgroup}"
pause="${CT_RETRY_PAUSE:-30}"
given_config="${NIX_CONFIG:-}"

# Processes the kernel has ended in this container for lack of memory.
memory_kills() {
	local key value
	if [ -r "$cgroup/memory.events" ]; then
		while read -r key value; do
			if [ "$key" = oom_kill ]; then
				echo "$value"
				return
			fi
		done <"$cgroup/memory.events"
	fi
	echo 0
}

build_one_at_a_time() { # build_one_at_a_time CORES
	cores="$1"
	export NIX_CONFIG="$given_config"$'\n'"max-jobs = 1"$'\n'"cores = $cores"
	echo "building one package at a time with $cores cores"
}

# Empty: Nix's own settings.
cores=""
limit=max
if [ -r "$cgroup/memory.max" ]; then read -r limit <"$cgroup/memory.max"; fi
if [ "$limit" != max ] && [ "$limit" -lt $((16 * 1024 * 1024 * 1024)) ]; then
	echo "this container has $((limit / 1024 / 1024)) MiB of memory, less than 16 GiB"
	build_one_at_a_time 4
fi

for attempt in 1 2 3; do
	kills="$(memory_kills)"
	"$@" && exit 0
	if [ "$(memory_kills)" -gt "$kills" ]; then
		echo "::warning::the container's memory limit ended a process of '$*' (attempt $attempt of 3)" >&2
		case "$cores" in
		'') build_one_at_a_time 4 ;;
		4) build_one_at_a_time 2 ;;
		*)
			echo "::error::'$*' needs more memory than this container has, one package at a time with 2 cores" >&2
			exit 1
			;;
		esac
	fi
	if [ "$attempt" = 3 ]; then exit 1; fi
	echo "::warning::'$*' failed (attempt $attempt of 3); retrying in $((attempt * pause)) s" >&2
	sleep $((attempt * pause))
done
