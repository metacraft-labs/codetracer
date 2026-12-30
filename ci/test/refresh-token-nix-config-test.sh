#!/usr/bin/env bash
# ci/test/refresh-token-nix-config-test.sh -- refresh-github-token's refresh.sh
# gives later steps a NIX_CONFIG with the new token, and leaves the old one in no
# netrc file.
#
# setup-nix can export the job's Nix settings, access-tokens included, as
# NIX_CONFIG. refresh.sh writes that value back through GITHUB_ENV with the
# token replaced. A typo in that one command ended the script with status 127,
# and only in the jobs whose NIX_CONFIG carries a token, so this runs the real
# script with such a value. setup-nix writes a netrc entry on three lines; the
# script used to leave the old password under the new entry, and ~/.netrc, which
# git reads, as it was. Every token here is made up.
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

# refresh <NIX_CONFIG> [job credential directory]: run the script with nothing of this machine's own
# configuration, then read NIX_CONFIG back as the runner reads GITHUB_ENV.
refresh() {
	: >"$work/github_env"
	status=0
	env -i PATH="$PATH" HOME="$work/home" GITHUB_WORKSPACE="$work/workspace" \
		GITHUB_ENV="$work/github_env" NEW_TOKEN=made-up-new NIX_CONFIG="$1" MCL_JOB_CREDENTIALS_DIR="${2:-}" \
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

echo "netrc files as setup-nix writes them"
netrc_entries='machine github.com
login x-access-token
password made-up-old

machine cache.example.com password made-up-cache'
renewed='machine github.com login x-access-token password made-up-new

machine cache.example.com password made-up-cache'
job="$work/job"
mkdir -p "$job" "$work/home/.config/nix"
echo "access-tokens = github.com=made-up-old" >"$job/nix-access-tokens.conf"
for file in "$job/netrc" "$work/home/.config/nix/netrc" "$work/home/.netrc"; do
	(umask 077 && printf '%s\n' "$netrc_entries" >"$file")
done
printf '%s\n' "$renewed" >"$work/expected"
refresh "max-jobs = 2" "$job"
check "refresh.sh succeeds" test "$status" = 0
for file in job/netrc home/.config/nix/netrc home/.netrc; do
	check "$file has the new token once, and the other entry" diff -u "$work/expected" "$work/$file"
	check "$file is readable by its owner only" test -z "$(find "$work/$file" -perm -g+r -o -perm -o+r)"
done

echo "a github.com entry at the end, and one before a default entry and a macro"
stanza=$'machine github.com\nlogin x-access-token\npassword made-up-old'
new="machine github.com login x-access-token password made-up-new"
cache="machine cache.example.com password made-up-cache"
macro=$'macdef init\npassword kept'
for order in last default macro; do
	case "$order" in
	last) before="$cache"$'\n'"$stanza" after="$cache"$'\n'"$new" ;;
	default) before="$stanza"$'\ndefault\nlogin anonymous\npassword nobody' after="$new"$'\ndefault\nlogin anonymous\npassword nobody' ;;
	macro) before="$stanza"$'\n'"$macro" after="$new"$'\n'"$macro" ;;
	esac
	printf '%s\n' "$before" >"$work/home/.netrc"
	printf '%s\n' "$after" >"$work/expected"
	refresh "max-jobs = 2" "$job"
	check "$order: the entry is renewed and nothing is lost" diff -u "$work/expected" "$work/home/.netrc"
done

echo "a job netrc without a github.com entry"
echo "machine cache.example.com password made-up-cache" >"$job/netrc"
refresh "max-jobs = 2" "$job"
printf '%s\n' "machine github.com login x-access-token password made-up-new" \
	"machine cache.example.com password made-up-cache" >"$work/expected"
check "it gets one" diff -u "$work/expected" "$job/netrc"

echo "a person's own github.com entry, beside a job token for another host"
for file in .netrc .config/nix/netrc; do
	for own in "machine github.com login someone password their-own" \
		$'machine github.com\nlogin someone\npassword their-own'; do
		printf '%s\n' "$own" "" "machine git.example.com login x-access-token password made-up-other" \
			"default login anonymous password nobody" >"$work/home/$file"
		cp "$work/home/$file" "$work/own"
		refresh "max-jobs = 2" "$job"
		check "$file is left alone" cmp "$work/own" "$work/home/$file"
	done
done

echo "nix.conf, and the token in no argument"
printf '%s\n' "max-jobs = 2" "access-tokens = github.com=made-up-old" >"$work/home/.config/nix/nix.conf"
printf '%s\n' "max-jobs = 2" "access-tokens = github.com=made-up-new" >"$work/expected"
mkdir -p "$work/bin"
for tool in awk sed grep cmp cat; do
	real="$(command -v "$tool")"
	printf '#!%s\nprintf "%%s\\n" "$*" >>%q\nexec %q "$@"\n' "$BASH" "$work/arguments" "$real" >"$work/bin/$tool"
	chmod +x "$work/bin/$tool"
done
printf '%s\n' "$netrc_entries" >"$work/home/.netrc"
PATH="$work/bin:$PATH" refresh "access-tokens = github.com=made-up-old" "$job"
check "nix.conf has the new token" diff -u "$work/expected" "$work/home/.config/nix/nix.conf"
check "the programs were watched" grep -q ENVIRON "$work/arguments"
check "none got the token as an argument" test "$(grep -c made-up-new "$work/arguments")" = 0

echo
if [ "$failures" -gt 0 ]; then
	echo "$failures failure(s)"
	exit 1
fi
echo "all checks passed"
