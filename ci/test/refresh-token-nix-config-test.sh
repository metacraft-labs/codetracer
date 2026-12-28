#!/usr/bin/env bash
# ci/test/refresh-token-nix-config-test.sh -- refresh-github-token's refresh.sh
# gives later steps a NIX_CONFIG with the new token.
#
# setup-nix can export the job's Nix settings, access-tokens included, as
# NIX_CONFIG. refresh.sh writes that value back through GITHUB_ENV with the
# token replaced. A typo in that one command ended the script with status 127,
# and only in the jobs whose NIX_CONFIG carries a token, so this runs the real
# script with such a value. Every token here is made up.
set -euo pipefail
cd "$(dirname "$0")/../.."
failures=0
check() { # check <what must hold> <command...>
	local what="$1"
	shift
	if "$@"; then
		echo "  ok   $what"
	else
		echo "  FAIL $what"
		failures=$((failures + 1))
	fi
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home" "$work/workspace"

# refresh <NIX_CONFIG>: run the script with nothing of this machine's own
# configuration, then read NIX_CONFIG back as the runner reads GITHUB_ENV.
refresh() {
	: >"$work/github_env"
	status=0
	env -i PATH="$PATH" HOME="$work/home" GITHUB_WORKSPACE="$work/workspace" \
		GITHUB_ENV="$work/github_env" NEW_TOKEN=made-up-new NIX_CONFIG="$1" \
		bash .github/actions/refresh-github-token/refresh.sh >"$work/out" 2>&1 || status=$?
	awk '
		end == "" && /^NIX_CONFIG<</ { end = substr($0, 13); next }
		end != "" && $0 == end { closed = 1; exit }
		end != "" { print }
		END { if (end != "" && !closed) print "the value has no end" }
	' "$work/github_env" >"$work/nix_config"
}

echo "a NIX_CONFIG that carries a token"
refresh "experimental-features = nix-command flakes
  access-tokens = github.com=made-up-old
max-jobs = 2"
check "refresh.sh succeeds (status $status: $(tail -n 1 "$work/out"))" test "$status" = 0
printf '%s\n' "experimental-features = nix-command flakes" \
	"  access-tokens = github.com=made-up-new" "max-jobs = 2" >"$work/expected"
check "later steps get the new token and every other line unchanged" \
	diff -u "$work/expected" "$work/nix_config"

echo "a NIX_CONFIG without one"
refresh "max-jobs = 2"
check "refresh.sh succeeds" test "$status" = 0
check "NIX_CONFIG is not written" test ! -s "$work/github_env"

echo
if [ "$failures" -gt 0 ]; then
	echo "$failures failure(s)"
	exit 1
fi
echo "all checks passed"
