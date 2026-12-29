#!/usr/bin/env bash
# ci/test/git-credential-header-test.sh -- in a job that registers the git
# credential helper, a stale github.com extraHeader cannot outlive its token.
#
# git sends an http.<url>.extraHeader with every request and does not fall back
# to a credential helper when the header is refused, so a header fixed at a
# step's start failed metacraft-labs fetches an hour later however fresh the
# helper's token (codetracer-pm issues/2026-11-17-a-ci-step-longer-than-an-
# hour-sends-metacraft-labs-git-requests-a-stale-token.md).
#
# Against a local smart-HTTP server that answers like GitHub for a private
# repository (ci/test/git-basic-auth-server.py), this holds that:
#   * CONTROL: a stale extraHeader fails the fetch even with the helper holding
#     the good token -- the defect, reproduced;
#   * the same entry with an empty value resets the header list, git asks the
#     helper, and the fetch succeeds;
#   * ci/register-git-credential-helper.sh blanks the github.com extraHeader
#     entries when the job netrc is there, and keeps them when it is not;
#   * refresh-github-token's refresh.sh leaves a blanked entry blank and still
#     refreshes one that is set;
#   * after setup-dev-env's compatibility mode, which puts a helper of its own
#     first and answers with a variable fixed at a step's start, git and Nix
#     still get the refreshed token, in later steps and in one long step.
set -euo pipefail
cd "$(dirname "$0")/../.."
root="$PWD"
failures=0
fail() {
	echo "  FAIL $*"
	failures=$((failures + 1))
}
ok() { echo "  ok   $*"; }
check() {
	local good="$1" bad="$2"
	shift 2
	if "$@"; then ok "$good"; else fail "$bad"; fi
}

work="$(mktemp -d)"
server=""
cleanup() {
	[ -z "$server" ] || kill "$server" 2>/dev/null || true
	rm -rf "$work"
}
trap cleanup EXIT

basic() { printf 'x-access-token:%s' "$1" | base64 | tr -d '\n'; }

# A private repository with one commit.
mkdir -p "$work/srv/metacraft-labs"
git init -q --bare "$work/srv/metacraft-labs/private.git"
git -C "$work/srv/metacraft-labs/private.git" config http.receivepack false
git init -q "$work/seed"
git -C "$work/seed" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m seed
git -C "$work/seed" push -q "$work/srv/metacraft-labs/private.git" HEAD:refs/heads/main

python3 ci/test/git-basic-auth-server.py "$work/srv" good-token "$work/port" 2>"$work/server.log" &
server=$!
for _ in $(seq 1 50); do
	[ -s "$work/port" ] && break
	sleep 0.1
done
port="$(cat "$work/port")"
base="http://127.0.0.1:${port}"
url="${base}/metacraft-labs/private.git"

mkdir -p "$work/cred"
printf 'machine github.com login x-access-token password good-token\n' >"$work/cred/netrc"
helper="!bash ${root}/ci/git-credential-job-netrc.sh"

# fetch <header value> -- ls-remote the private repository with the scoped
# extraHeader set to <header value> (empty: blanked) and the helper registered.
fetch() {
	env -u GIT_CONFIG_PARAMETERS HOME="$work" GIT_TERMINAL_PROMPT=0 \
		MCL_JOB_CREDENTIALS_DIR="$work/cred" CT_GIT_CREDENTIAL_ORIGIN="http 127.0.0.1:${port}" \
		GIT_CONFIG_COUNT=2 \
		GIT_CONFIG_KEY_0="http.${base}/metacraft-labs/.extraHeader" GIT_CONFIG_VALUE_0="$1" \
		GIT_CONFIG_KEY_1="credential.${base}.helper" GIT_CONFIG_VALUE_1="$helper" \
		git ls-remote "$url" HEAD >/dev/null 2>"$work/fetch.err"
}
nofetch() { ! fetch "$@"; }

: >"$work/fetch.err"
echo "the defect, against a git server that answers like GitHub"
check "a good extraHeader is let in (the server works)" "a good header was refused: $(cat "$work/fetch.err")" \
	fetch "AUTHORIZATION: basic $(basic good-token)"
check "CONTROL: a stale extraHeader fails even with the helper holding the good token" \
	"a stale header got through, so this test cannot see the defect" \
	nofetch "AUTHORIZATION: basic $(basic stale-token)"

echo "a blanked extraHeader lets the helper answer"
seen="$(wc -l <"$work/server.log")"
check "an empty value resets the header list and the helper's token gets in" \
	"a blanked header still failed: $(cat "$work/fetch.err")" fetch ""
check "the server let in requests carrying one Authorization header, the helper's" \
	"no request was let in on the helper's credential alone" \
	grep -q "auth=1 allowed=True" <(tail -n +"$((seen + 1))" "$work/server.log")

echo "register-git-credential-helper.sh blanks the github.com header"
reg() {
	: >"$work/github_env"
	env GITHUB_ENV="$work/github_env" GITHUB_WORKSPACE="$work/seed" "$@" \
		GIT_CONFIG_COUNT=1 \
		GIT_CONFIG_KEY_0="http.https://github.com/metacraft-labs/.extraHeader" \
		GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $(basic stale-token)" \
		bash ci/register-git-credential-helper.sh >/dev/null
}
reg MCL_JOB_CREDENTIALS_DIR="$work/cred"
check "with the job netrc: GIT_CONFIG_VALUE_0 is written empty" "not blanked: $(cat "$work/github_env")" \
	grep -qx 'GIT_CONFIG_VALUE_0=' "$work/github_env"
check "and the helper is registered" "helper not registered: $(cat "$work/github_env")" \
	grep -qx 'GIT_CONFIG_KEY_1=credential.https://github.com.helper' "$work/github_env"
reg MCL_JOB_CREDENTIALS_DIR="$work/no-such-dir"
check "without the job netrc: the header is kept" "blanked with no netrc for the helper to read" \
	test "$(grep -c '^GIT_CONFIG_VALUE_0=' "$work/github_env")" = 0

echo "refresh.sh leaves a blanked header blank"
# The credential directory is this test's own: refresh.sh rewrites the one it is
# given, and a CI job's holds the token that the job's later `nix` calls send.
printf 'access-tokens = github.com=stale-token\n' >"$work/cred/nix-access-tokens.conf"
refresh() {
	: >"$work/github_env"
	env HOME="$work" MCL_JOB_CREDENTIALS_DIR="$work/cred" GITHUB_ENV="$work/github_env" GITHUB_WORKSPACE="$work/seed" NEW_TOKEN=new-token \
		GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.https://github.com/metacraft-labs/.extraHeader" \
		GIT_CONFIG_VALUE_0="$1" bash .github/actions/refresh-github-token/refresh.sh >/dev/null
}
refresh ""
check "a blank entry is not written back" "refresh.sh restored the header: $(cat "$work/github_env")" \
	test "$(grep -c '^GIT_CONFIG_VALUE_0=' "$work/github_env")" = 0
refresh "AUTHORIZATION: basic $(basic stale-token)"
check "a set entry is still refreshed" "refresh.sh no longer refreshes a set header" \
	grep -qx "GIT_CONFIG_VALUE_0=AUTHORIZATION: basic $(basic new-token)" "$work/github_env"
check "the new token went into this test's credential directory" "refresh.sh wrote to another one" \
	grep -qx "access-tokens = github.com=new-token" "$work/cred/nix-access-tokens.conf"

# setup-dev-env without `repositories` runs in a compatibility mode
# (metacraft-github-actions setup-dev-env/compat-token.cjs). It exports the
# token as MCL_COMPAT_GITHUB_TOKEN and in NIX_CONFIG, resets git's helpers for
# https://github.com and adds one that answers with that variable. The job's
# credential directory then has a netrc without github.com and no
# nix-access-tokens.conf.
echo "setup-dev-env's compatibility mode"
# shellcheck disable=SC2016 # expanded by git's shell, as in compat-token.cjs
compat_helper='!f() { test "$1" = get || exit 0; echo username=x-access-token; echo "password=$MCL_COMPAT_GITHUB_TOKEN"; }; f'
gh=https://github.com
job="$work/compat"

# The environment of the job's next step, as compat-token.cjs leaves it.
compat_job() {
	rm -rf "$job"
	mkdir -p "$job/cred" "$job/home"
	printf 'machine cache.example login x password cache-token\n' >"$job/cred/netrc"
	chmod 600 "$job/cred/netrc"
	step=(
		"MCL_JOB_CREDENTIALS_DIR=$job/cred" "MCL_COMPAT_GITHUB_TOKEN=stale-token"
		"NIX_CONFIG=experimental-features = nix-command flakes
access-tokens = gitlab.example=PAT:other github.com=stale-token"
		GIT_CONFIG_COUNT=3
		"GIT_CONFIG_KEY_0=credential.$gh.helper" "GIT_CONFIG_VALUE_0="
		"GIT_CONFIG_KEY_1=credential.$gh.helper" "GIT_CONFIG_VALUE_1=$compat_helper"
		"GIT_CONFIG_KEY_2=credential.$gh.username" "GIT_CONFIG_VALUE_2=x-access-token"
	)
}
# in_job <command...>: run it in that environment, nothing inherited.
in_job() {
	env -i PATH="$PATH" HOME="$job/home" GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 \
		GITHUB_WORKSPACE="$work/seed" GITHUB_ENV="$job/github_env" "${step[@]}" "$@"
}
# next_step <command...>: run it as a step, then add what it wrote to
# GITHUB_ENV to the environment of the steps after it, as the runner does.
next_step() {
	local line name delimiter value rc=0
	: >"$job/github_env"
	in_job "$@" >"$job/step.log" 2>&1 || rc=$?
	while IFS= read -r line; do
		case "$line" in
		*'<<'*)
			name="${line%%<<*}" delimiter="${line#*<<}" value=""
			while IFS= read -r line && [ "$line" != "$delimiter" ]; do
				value="$value${value:+
}$line"
			done
			step+=("$name=$value")
			;;
		*=*) step+=("$line") ;;
		esac
	done <"$job/github_env"
	return "$rc"
}
register() { next_step bash ci/register-git-credential-helper.sh; }
registers_nothing() { register && [ ! -s "$job/github_env" ]; }
refresh_step() { next_step env NEW_TOKEN="$1" bash .github/actions/refresh-github-token/refresh.sh; }
# What keep-refreshing.sh does while a long step runs: files only.
refresh_in_background() {
	in_job NEW_TOKEN="$1" GITHUB_ENV=/dev/null GITHUB_WORKSPACE=/nonexistent GIT_CONFIG_COUNT=0 \
		bash .github/actions/refresh-github-token/refresh.sh >"$job/background.log" 2>&1
}
# The token git gets for github.com. `credential fill` asks the helpers as a
# fetch does and sends nothing anywhere.
git_token() {
	printf 'protocol=https\nhost=github.com\n\n' | in_job git credential fill 2>/dev/null |
		sed -n 's/^password=//p'
}
git_gets() { [ "$(git_token)" = "$1" ]; }
# The entry for a host in Nix's effective access-tokens: the last assignment
# wins, and an `!include` of a missing file is ignored.
# shellcheck disable=SC2016 # expanded by the inner shell
nix_token() {
	in_job bash -c 'printf "%s\n" "$NIX_CONFIG"' | while IFS= read -r line; do
		case "$line" in
		'!include '*) cat "${line#!include }" 2>/dev/null || true ;;
		*) printf '%s\n' "$line" ;;
		esac
	done | sed -n 's/^ *access-tokens *= *//p' | tail -n 1 | tr ' ' '\n' | sed -n "s/^$1=//p"
}
nix_gets() { [ "$(nix_token github.com)" = "$1" ]; }

compat_job
check "CONTROL: the compatibility helper alone answers with the first token" \
	"this test does not reproduce the mode: git got '$(git_token)'" git_gets stale-token
register
check "registered before any refresh: git still gets the job's token" \
	"no token, or another one: '$(git_token)'" git_gets stale-token
check "a second registration changes nothing" "it wrote: $(cat "$job/github_env")" \
	registers_nothing
refresh_in_background second-token
check "the same step, after a background refresh: git gets the new token" \
	"git got '$(git_token)'" git_gets second-token

compat_job
register
check "refresh.sh succeeds in this mode" "it failed: $(cat "$job/step.log" 2>/dev/null)" refresh_step second-token
check "a later step: git gets the new token" "git got '$(git_token)'" git_gets second-token
check "a later step: Nix gets the new token" "Nix got '$(nix_token github.com)'" nix_gets second-token
refresh_in_background third-token
check "one long step: git gets a token refreshed while it runs" "git got '$(git_token)'" git_gets third-token
check "one long step: Nix gets a token refreshed while it runs" "Nix got '$(nix_token github.com)'" nix_gets third-token
check "another host's Nix token is kept" "it is '$(nix_token gitlab.example)'" \
	test "$(nix_token gitlab.example)" = PAT:other
check "the cache's netrc entry is kept" "the netrc is: $(sed 's/password .*/password .../' "$job/cred/netrc")" \
	grep -qx 'machine cache.example login x password cache-token' "$job/cred/netrc"
check "the files that hold a token are readable by their owner only" "$(ls -l "$job/cred")" \
	test -z "$(find "$job/cred" -type f ! -perm 600 ! -name github-token-minted-at)"

# setup-nix writes no job netrc when the host's own is in force.
compat_job
rm "$job/cred/netrc"
register
refresh_step second-token
refresh_in_background third-token
check "no job netrc before the refresh: one long step still gets the new token" "git got '$(git_token)'" git_gets third-token
check "and the new netrc is readable by its owner only" "$(ls -l "$job/cred")" \
	test -n "$(find "$job/cred/netrc" -perm 600)"

compat_job
refresh_step second-token
check "without our helper: a later step gets the new token through the variable" \
	"git got '$(git_token)'" git_gets second-token

compat_job
register
rm -rf "$job/cred"
check "without the credential directory: refresh.sh succeeds" "it failed: $(cat "$job/step.log")" refresh_step second-token
check "and git still gets the new token in a later step" "git got '$(git_token)'" git_gets second-token

echo
if [ "$failures" -gt 0 ]; then
	echo "$failures failure(s)"
	exit 1
fi
echo "all checks passed"
