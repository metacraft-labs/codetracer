#!/usr/bin/env bash
# Store the job's GitHub token, GH_TOKEN, where Nix, git and later steps read it.
#
# metacraft-github-actions' setup-nix installs Nix and the login of the binary
# cache, and no GitHub token. Nix needs one for the flake inputs in private
# repositories. It goes where .github/actions/refresh-github-token renews it:
#
#   $MCL_JOB_CREDENTIALS_DIR/nix-access-tokens.conf  Nix's github: inputs
#   $MCL_JOB_CREDENTIALS_DIR/netrc                   ci/git-credential-job-netrc.sh
#   ~/.netrc                                         git, for git+https: inputs
#
# The first two are in RUNNER_TEMP, which the runner empties. ~/.netrc stays on a
# runner that is used again, until the next job replaces the entry; the token in
# it has expired by then.
#
# Runs before any dev shell: bash, mktemp and mv are all it needs. macOS has
# bash 3.2.
set -euo pipefail
set -f # words are split below, and no pattern is meant
umask 077

cred="${MCL_JOB_CREDENTIALS_DIR:?setup-nix must run first}"
conf="$HOME/.config/nix/nix.conf"
[ -f "$conf" ] && [ -f "$cred/nix-job.conf" ] || {
	echo "::error::no $conf or no $cred/nix-job.conf: has setup-nix changed where it writes them?"
	exit 1
}

{
	printf '\nextra-experimental-features = pipe-operators\n'
	# A flake's own nixConfig doesn't change a job's caches or settings.
	printf 'accept-flake-config = false\n'
	if [ -L /nix ]; then printf 'allow-symlinked-store = true\n'; fi
} >>"$conf"

if [ -z "${GH_TOKEN:-}" ]; then
	echo "::warning::no gh-token was given: Nix can't read flake inputs in private repositories"
	exit 0
fi
case "$GH_TOKEN" in
*[[:space:]]*)
	echo "::error::gh-token contains white space, which neither a netrc nor nix.conf can hold"
	exit 1
	;;
esac
echo "::add-mask::$GH_TOKEN"

# with_job_entry FILE: FILE's entries after a github.com entry with GH_TOKEN.
# curl and git take the first that fits. An earlier job's entry is left out, on
# one line or on several. All others stay, a person's own for github.com too.
with_job_entry() {
	local line first entry="" macro="" words
	printf 'machine github.com login x-access-token password %s\n' "$GH_TOKEN"
	[ -f "$1" ] || return 0
	while IFS= read -r line || [ -n "$line" ]; do
		# shellcheck disable=SC2206 # split on purpose, without patterns
		words=($line)
		first="${words[0]:-}"
		# A macro's text ends at an empty line and may hold any word.
		if [ -n "$macro" ]; then
			[ -n "$first" ] || macro=""
			printf '%s\n' "$line"
			continue
		fi
		case "$first" in
		machine | default | macdef)
			other_entry "$entry"
			entry=""
			;;
		esac
		if [ "$first" = macdef ]; then
			macro=1
			printf '%s\n' "$line"
		else
			entry="$entry$line"$'\n'
		fi
	done <"$1"
	other_entry "$entry"
}

# other_entry ENTRY: print it, unless it is a job token's for github.com.
other_entry() {
	local words
	# shellcheck disable=SC2206 # split on purpose, without patterns
	words=($1)
	if [ "${words[0]:-} ${words[1]:-}" = "machine github.com" ]; then
		case " ${words[*]} " in *" login x-access-token "*) return 0 ;; esac
	fi
	printf '%s' "$1"
}

store_netrc() { # store_netrc FILE
	local tmp
	if [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }; then
		echo "::error::$1 is no regular file; it isn't replaced"
		return 1
	fi
	tmp="$(mktemp "$cred/netrc.XXXXXX")"
	with_job_entry "$1" >"$tmp"
	mv -f "$tmp" "$1"
	echo "stored the GitHub token in $1"
}

store_netrc "$HOME/.netrc"
# Without a login for the cache, Nix reads the netrc of the runner's own
# configuration, and this job has none beside it.
if [ "$(<"$cred/nix-job.conf")" = "netrc-file = $cred/netrc" ]; then
	store_netrc "$cred/netrc"
fi

tmp="$(mktemp "$cred/nix-access-tokens.conf.XXXXXX")"
printf 'access-tokens = github.com=%s\n' "$GH_TOKEN" >"$tmp"
mv -f "$tmp" "$cred/nix-access-tokens.conf"
printf '!include %s\n' "$cred/nix-access-tokens.conf" >>"$conf"
echo "stored the GitHub token for Nix in $cred/nix-access-tokens.conf"
