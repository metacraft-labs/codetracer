#!/usr/bin/env bash
# Replace every stored copy of the job's GitHub token with $NEW_TOKEN.
# See action.yml for why. Each replacement is a no-op when that store is absent.
set -euo pipefail
: "${NEW_TOKEN:?NEW_TOKEN is required}"
echo "::add-mask::$NEW_TOKEN"
basic="$(printf 'x-access-token:%s' "$NEW_TOKEN" | base64 | tr -d '\n')"
echo "::add-mask::$basic"

# awk reads the token from the environment, not from its arguments, which other
# processes can see.
export NEW_TOKEN

# renewed_access_tokens: standard input with the new token as the value of its
# access-tokens line.
renewed_access_tokens() {
	awk 'match($0, /^ *access-tokens *= */) { print substr($0, 1, RLENGTH) "github.com=" ENVIRON["NEW_TOKEN"]; next } { print }'
}

# renewed_netrc FILE any|job: FILE with the new token as its github.com entry.
# The entry may be one line or, as setup-nix writes it, one line each for
# machine, login and password. With `job` an entry whose login isn't a job
# token's stays. So does every entry for another machine.
renewed_netrc() {
	WHICH="$2" awk '
    function flush(  i, n, words, login) {
      if (!held) return
      n = split(entry, words, /[[:space:]]+/)
      for (i = 1; i < n; i++) if (words[i] == "login") { login = words[i + 1]; break }
      if (ENVIRON["WHICH"] == "any" || login == "x-access-token") {
        if (!done) print "machine github.com login x-access-token password " ENVIRON["NEW_TOKEN"]
        done = 1
        printf "%s", rest
      } else printf "%s", entry
      held = 0
    }
    $1 == "machine" || $1 == "default" || $1 == "macdef" { flush() }
    $1 == "machine" && $2 == "github.com" { held = 1; entry = $0 "\n"; rest = ""; next }
    held { entry = entry $0 "\n"; if ($1 != "login" && $1 != "password") rest = rest $0 "\n"; next }
    { print }
    END { flush() }
  ' "$1"
}

# nix.conf: Nix's own github: fetchers.
conf="$HOME/.config/nix/nix.conf"
if [ -f "$conf" ] && grep -q '^ *access-tokens *=' "$conf"; then
	tmp="$(mktemp)"
	renewed_access_tokens <"$conf" >"$tmp"
	cat "$tmp" >"$conf"
	rm -f "$tmp"
	echo "refreshed access-tokens in $conf"
fi

cred_dir="${MCL_JOB_CREDENTIALS_DIR:-}"

# setup-dev-env's compatibility mode (metacraft-github-actions setup-dev-env/
# compat-token.cjs, for a caller that names no `repositories`) hands its token
# to later steps in the environment alone: MCL_COMPAT_GITHUB_TOKEN, which its
# git credential helper answers with, and NIX_CONFIG. A variable helps the
# steps after this one. A step that is already running keeps its environment,
# so such a job also gets the files below, which git, through
# ci/git-credential-job-netrc.sh, and Nix read anew each time. The other hosts'
# tokens go into the file too: its access-tokens line replaces NIX_CONFIG's.
if [ -n "${MCL_COMPAT_GITHUB_TOKEN:-}" ]; then
	if [ -n "${GITHUB_ENV:-}" ]; then
		echo "MCL_COMPAT_GITHUB_TOKEN=$NEW_TOKEN" >>"$GITHUB_ENV"
		echo "refreshed setup-dev-env's compatibility token for later steps"
	fi
	if [ -n "$cred_dir" ] && [ -d "$cred_dir" ]; then
		(
			umask 077
			[ -f "$cred_dir/netrc" ] || : >"$cred_dir/netrc"
			if ! grep -q '^[[:space:]]*access-tokens[[:space:]]*=' "$cred_dir/nix-access-tokens.conf" 2>/dev/null; then
				tokens="$(sed -n 's/^ *access-tokens *= *//p' <<<"${NIX_CONFIG:-}" | tail -n 1)"
				printf 'access-tokens = %s\n' "$tokens" >>"$cred_dir/nix-access-tokens.conf"
			fi
		)
	fi
fi

# NIX_CONFIG: setup-nix also exports the job's Nix settings, access-tokens
# included, through GITHUB_ENV, and Nix applies NIX_CONFIG after nix.conf, so
# a stale token there wins over the one refreshed above. TUI job 127318265290
# failed that way: `nix develop` 80 minutes into the job got "401 Bad
# credentials" fetching a github: flake input. The new value goes back through
# GITHUB_ENV, with a random heredoc delimiter because the value is multiline
# (https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-commands#multiline-strings).
if [ -n "${NIX_CONFIG:-}" ] && [ -n "${GITHUB_ENV:-}" ] &&
	grep -q '^ *access-tokens *=' <<<"$NIX_CONFIG"; then
	new_nix_config="$(renewed_access_tokens <<<"$NIX_CONFIG")"
	# In compatibility mode the file has the last word, so a step that outlives
	# this token reads the next one. The line above still counts if it is gone.
	if [ -n "${MCL_COMPAT_GITHUB_TOKEN:-}" ] && [ -f "$cred_dir/nix-access-tokens.conf" ]; then
		include="!include $cred_dir/nix-access-tokens.conf"
		new_nix_config="$(grep -vxF "$include" <<<"$new_nix_config")
$include"
	fi
	delimiter="NIX_CONFIG_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
	{
		echo "NIX_CONFIG<<$delimiter"
		printf '%s\n' "$new_nix_config"
		echo "$delimiter"
	} >>"$GITHUB_ENV"
	echo "refreshed access-tokens in NIX_CONFIG for later steps"
fi

# The job credential directory. Newer setup-nix keeps the Nix token out of the
# environment: NIX_CONFIG and nix.conf hold only an `!include` of
# $MCL_JOB_CREDENTIALS_DIR/nix-access-tokens.conf, whose `netrc-file` names the
# job netrc beside it, and a refresh is meant to rewrite those two files in
# place, after which every new `nix` process reads the new token
# (metacraft-github-actions refresh-build-auth/job-credentials.cjs, `rotate`).
# The NIX_CONFIG rewrite above cannot reach them, so TUI job 127569213481 still
# got "401 Bad credentials" after a refresh. Same edits as `rotate`: the
# github.com entry and a github.com/metacraft-labs prefix get the new token,
# every other host and machine is kept, and each file is replaced atomically.
if [ -n "$cred_dir" ] && [ -f "$cred_dir/nix-access-tokens.conf" ]; then
	tokens_file="$cred_dir/nix-access-tokens.conf"
	tmp="$(mktemp "$tokens_file.tmp.XXXXXXXX")"
	awk '
    BEGIN { tok = ENVIRON["NEW_TOKEN"] }
    /^[[:space:]]*access-tokens[[:space:]]*=/ {
      sub(/^[[:space:]]*access-tokens[[:space:]]*=[[:space:]]*/, "")
      n = split($0, entries, /[[:space:]]+/)
      out = ""; seen = 0
      for (i = 1; i <= n; i++) {
        if (entries[i] == "") continue
        eq = index(entries[i], "=")
        host = substr(entries[i], 1, eq - 1)
        if (host == "github.com") { seen = 1 }
        if (host == "github.com" || host == "github.com/metacraft-labs") {
          entries[i] = host "=" tok
        }
        out = out (out == "" ? "" : " ") entries[i]
      }
      if (!seen) out = "github.com=" tok (out == "" ? "" : " " out)
      print "access-tokens = " out
      next
    }
    { print }
  ' "$tokens_file" >"$tmp"
	chmod 600 "$tmp"
	mv -f "$tmp" "$tokens_file"
	echo "refreshed access-tokens in the job credential directory"
	job_netrc="$cred_dir/netrc"
	if [ -f "$job_netrc" ]; then
		tmp="$(mktemp "$job_netrc.tmp.XXXXXXXX")"
		{
			grep -Eq '^[[:space:]]*machine[[:space:]]+github\.com([[:space:]]|$)' "$job_netrc" ||
				echo "machine github.com login x-access-token password $NEW_TOKEN"
			renewed_netrc "$job_netrc" any
		} >"$tmp"
		chmod 600 "$tmp"
		mv -f "$tmp" "$job_netrc"
		echo "refreshed github.com in the job netrc"
	fi
	# The token git reads through setup-dev-env's credential helper
	# (metacraft-github-actions git-auth/git-credential-job-token.sh), which
	# git asks before ci/git-credential-job-netrc.sh. Left at the first mint, a
	# git fetch an hour into the job sends an expired token ("Invalid username
	# or token" from cargo's fetch of lldb-sys.rs, run 45755922336).
	if [ -f "$cred_dir/git-token" ]; then
		tmp="$(mktemp "$cred_dir/git-token.tmp.XXXXXXXX")"
		printf '%s\n' "$NEW_TOKEN" >"$tmp"
		chmod 600 "$tmp"
		mv -f "$tmp" "$cred_dir/git-token"
		echo "refreshed the git credential helper's token"
	fi
	# When this token was minted, for keep-refreshing.sh and the git credential
	# helper (ci/git-credential-job-netrc.sh), which renew a token by its age.
	date +%s >"$cred_dir/github-token-minted-at"
fi

# The Nix netrc, and the one that git reads for git+https inputs, which Nix
# fetches by running git. Both are in the home directory, where a person's own
# entry can stand: only a job token's entry is replaced.
for netrc in "$HOME/.config/nix/netrc" "$HOME/.netrc"; do
	if [ -f "$netrc" ] && grep -q 'machine github.com' "$netrc"; then
		tmp="$(mktemp)"
		renewed_netrc "$netrc" job >"$tmp"
		if ! cmp -s "$tmp" "$netrc"; then
			cat "$tmp" >"$netrc"
			echo "refreshed github.com in $netrc"
		fi
		rm -f "$tmp"
	fi
done

# The git extraHeader setup-dev-env exports for the rest of the job. An entry
# ci/register-git-credential-helper.sh blanked stays blank: the helper answers
# for it, with a token it renews by age.
for i in $(seq 0 $((${GIT_CONFIG_COUNT:-0} - 1))); do
	key_var="GIT_CONFIG_KEY_$i" value_var="GIT_CONFIG_VALUE_$i"
	case "${!key_var:-}" in
	http.https://github.com/*.extraHeader | http.https://github.com/*.extraheader)
		if [ -z "${!value_var:-}" ]; then
			echo "left ${!key_var} blank: the git credential helper answers for it"
			continue
		fi
		echo "GIT_CONFIG_VALUE_$i=AUTHORIZATION: basic $basic" >>"$GITHUB_ENV"
		echo "refreshed ${!key_var} for later steps"
		;;
	esac
done

# The credential actions/checkout persisted in the checkout.
if git -C "$GITHUB_WORKSPACE" config --local --get-all http.https://github.com/.extraheader >/dev/null 2>&1; then
	git -C "$GITHUB_WORKSPACE" config --local --replace-all http.https://github.com/.extraheader "AUTHORIZATION: basic $basic"
	echo "refreshed the checkout's persisted credential"
fi
