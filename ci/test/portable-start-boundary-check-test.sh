#!/usr/bin/env bash
# portable-start-boundary-check-test.sh -- the verdicts of
# portable-start-boundary-check.sh, driven by a stand-in ct-mcr that prints
# the replay's own lines. No recorder, no recording: the check reads only the
# replay's stderr, so a stub that says each thing is enough to hold it to
# reading the right thing.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="$here/portable-start-boundary-check.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

assertions=0
failures=0
expect() { # name want-exit want-text got-exit got-text
	assertions=$((assertions + 1))
	if [ "$4" -eq "$2" ] && grep -q -- "$3" <<<"$5"; then
		printf '  ok   %s\n' "$1"
	else
		failures=$((failures + 1))
		printf '  FAIL %s (exit %s, want %s; want text %s)\n%s\n' "$1" "$4" "$2" "$3" "$5"
	fi
}

stub() { # name stderr-line
	cat >"$tmp/$1" <<EOF
#!/usr/bin/env bash
echo "$2" >&2
exec sleep 30
EOF
	chmod +x "$tmp/$1"
}
stub applied 'stage0 START boundary applied: 1234 instructions'
stub refused "stage0 START boundary not used (written by a ct-mcr whose engine state differs from this build's); the replay executes the runtime's bootstrap"
stub silent 'something else entirely'

mkdir -p "$tmp/rec/mcr/windows-x86_64" "$tmp/empty/mcr/linux-x86_64"
: >"$tmp/rec/mcr/windows-x86_64/trace-portable.ct"
: >"$tmp/empty/mcr/linux-x86_64/trace-portable.ct"

out="$(bash "$check" "$tmp/applied" "$tmp/rec" 2>&1)"
expect "an applied boundary passes" 0 "its START boundary is applied" $? "$out"

out="$(bash "$check" "$tmp/refused" "$tmp/rec" 2>&1)"
expect "a refused boundary fails, quoting the replay's reason" 1 "engine state differs" $? "$out"

out="$(CT_START_BOUNDARY_VERDICT_TIMEOUT=3 bash "$check" "$tmp/silent" "$tmp/rec" 2>&1)"
expect "a replay that never gives a verdict fails" 1 "never said whether" $? "$out"

out="$(bash "$check" "$tmp/applied" "$tmp/empty" 2>&1)"
expect "no Windows portable recording fails instead of passing on nothing" 1 "would pass on nothing" $? "$out"

out="$(bash "$check" 2>&1)"
expect "missing arguments are a usage error" 2 "usage:" $? "$out"

printf '\n'
if [ "$failures" -ne 0 ]; then
	printf '%d of %d assertions failed\n' "$failures" "$assertions"
	exit 1
fi
printf 'all %d assertions passed\n' "$assertions"
