#!/usr/bin/env bash
# ci/test/prefetch-flake-inputs-test.sh -- ci/prefetch-flake-inputs.sh repeats a
# failed fetch, except when every error is a 404. A fake `nix` prints what Nix
# 2.34 prints for each kind of failure, and a fake `sleep` only records.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failures=0
mkdir "$tmp/bin"
cat >"$tmp/bin/nix" <<'EOF'
#!/usr/bin/env bash
[ "$*" = "flake prefetch-inputs" ] || { echo "unexpected: nix $*" >&2; exit 97; }
echo x >>"$FAKE/calls"
fail_input() { # NAME REASON
	printf "error:\n       … while fetching the input 'github:o/%s'\n\n" "$1"
	printf "       error: Failed to open archive (Source threw exception: error: unable to download 'https://api.github.com/repos/o/%s/tarball/1': %s" "$1" "$2"
	case "$2" in HTTP*) printf '\n\n              response body:\n\n              {\n                "message": "Not Found"\n              })\n' ;; *) printf ')\n' ;; esac
}
kinds="$(cat "$FAKE/kinds")"
[ "$(wc -l <"$FAKE/calls")" -lt "${RECOVER_AT:-9}" ] || kinds=""
rc=0
{
	echo "fetching 'github:o/public'..."
	n=0
	for kind in $kinds; do
		n=$((n + 1)) rc=1
		case "$kind" in
		[0-9]*) fail_input "in$n" "HTTP error $kind" ;;
		network) fail_input "in$n" "Could not resolve host: api.github.com (6)" ;;
		unsupported) echo "error: 'prefetch-inputs' is not a recognised command" ;;
		silent) ;;
		esac
	done
} >&2
exit "$rc"
EOF
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\necho "$1" >>"$FAKE/sleeps"\n' >"$tmp/bin/sleep"
chmod +x "$tmp/bin/nix" "$tmp/bin/sleep"

outside="Inputs outside this job's repository list were not fetched in advance (404):"
lazily="inputs are fetched lazily"
case_of() { # LABEL KINDS RECOVER_AT WANTED_CALLS WANTED_SLEEPS SAYS NOT_SAYS
	local d="$tmp/$1" rc=0 calls sleeps
	mkdir "$d"
	echo "$2" >"$d/kinds"
	: >"$d/sleeps"
	FAKE="$d" RECOVER_AT="$3" PATH="$tmp/bin:$PATH" bash ci/prefetch-flake-inputs.sh >"$d/out" 2>&1 || rc=$?
	calls="$(wc -l <"$d/calls")" sleeps="$(tr '\n' ' ' <"$d/sleeps")"
	if [ "$rc" = 0 ] && [ "$((calls))" = "$4" ] && [ "${sleeps% }" = "$5" ] &&
		{ [ -z "$6" ] || grep -qF -- "$6" "$d/out"; } &&
		{ [ -z "$7" ] || ! grep -qF -- "$7" "$d/out"; }; then
		echo "  ok   $1"
	else
		echo "  FAIL $1: exit $rc, $((calls)) call(s), slept '${sleeps% }':"
		sed 's/^/         /' "$d/out"
		failures=1
	fi
}
case_of success "" 9 1 "" "" "not fetched in advance"
case_of only-404 "404" 9 1 "" "$outside https://api.github.com/repos/o/in1/tarball/1" "$lazily"
case_of two-404 "404 404" 9 1 "" "$outside https://api.github.com/repos/o/in1/tarball/1 https://api.github.com/repos/o/in2/tarball/1" "$lazily"
case_of a-404-and-a-network-error "404 network" 9 3 "30 60" "$lazily" "$outside"
case_of a-network-error-and-a-404 "network 404" 9 3 "30 60" "$lazily" "$outside"
case_of the-network-comes-back "404 network" 2 2 "30" "" "$lazily"
for status in 401 403 429 500 503; do
	case_of "a-404-and-a-$status" "404 $status" 9 3 "30 60" "$lazily" "$outside"
done
case_of only-a-network-error "network" 9 3 "30 60" "$lazily" "$outside"
case_of a-nix-without-the-command "unsupported" 9 3 "30 60" "$lazily" "$outside"
case_of a-failure-without-a-message "silent" 9 3 "30 60" "$lazily" "$outside"

# The shared action fetches through this script, and only so.
action=.github/actions/provision-repro-lock-siblings/action.yml
# shellcheck disable=SC2016
if grep -qxF '        bash "${CT_PROVISION_DIR}/ci/prefetch-flake-inputs.sh"' "$action" &&
	! grep -q 'nix flake prefetch-inputs' <<<"$(grep -v '^ *#' "$action")"; then
	echo "  ok   $action fetches through the script"
else
	echo "  FAIL $action does not fetch through the script"
	failures=1
fi

[ "$failures" = 0 ] || exit 1
echo "prefetch-flake-inputs-test: OK"
