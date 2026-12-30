#!/usr/bin/env bash
# ci/prefetch-flake-inputs.sh -- fetch the flake's locked inputs in advance,
# best effort: Nix fetches later, when it needs it, what is missing here.
#
# A failure is retried, three attempts in all, 30 s then 60 s apart. One kind is
# not: when every error is a 404, the inputs are ones the job's token does not
# name, and the next attempt would get the same answer.
#
# bash builtins, `sleep` and `nix` only: it runs outside the dev shell, and a
# nix-darwin runner has no grep or sed on its PATH there.
set -uo pipefail

for attempt in 1 2 3; do
	rc=1 missing="" other=0
	while IFS= read -r line; do
		case "$line" in
		prefetch-exit=*)
			rc="${line#prefetch-exit=}"
			continue
			;;
		# A bare `error:` heads the lines that say what went wrong.
		*"error: "*"unable to download '"*"': HTTP error 404")
			url="${line##*unable to download \'}"
			missing="$missing ${url%%\'*}"
			;;
		*"error: "*[!\ ]*) other=1 ;;
		esac
		printf '%s\n' "$line" >&2
	done < <(
		nix flake prefetch-inputs 2>&1
		printf '\nprefetch-exit=%s\n' "$?"
	)
	[ "$rc" = 0 ] && exit 0
	if [ -n "$missing" ] && [ "$other" = 0 ]; then
		echo "Inputs outside this job's repository list were not fetched in advance (404):$missing" >&2
		exit 0
	fi
	[ "$attempt" = 3 ] && break
	echo "::warning::'nix flake prefetch-inputs' failed (attempt $attempt of 3); retrying in $((attempt * 30)) s" >&2
	sleep $((attempt * 30))
done
echo "nix flake prefetch-inputs failed or is unsupported; inputs are fetched lazily" >&2
exit 0
