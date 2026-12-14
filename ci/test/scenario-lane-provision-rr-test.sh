#!/usr/bin/env bash
# scenario-lane-provision-rr-test.sh -- `scenario-lane-provision.sh rr` appends
# only tool directories to $GITHUB_PATH.
#
# It reads where rr, gdb and dlv are from codetracer-native-backend's dev
# shell. That shell's hook prints its own lines on stdout ("sibling: ...
# detected", "Welcome to CodeTracer RR Support"), and while the directories
# were read from stdout, those lines were appended to $GITHUB_PATH too: junk
# entries on every scenario-lanes job's PATH. Here a stand-in `nix` prints such
# lines and then runs the command it was given, with stand-in tools on PATH;
# every line $GITHUB_PATH gets must be one of their directories.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# A workspace: <ws>/codetracer runs the script; <ws>/codetracer-native-backend exists.
mkdir -p "$tmp/ws/codetracer" "$tmp/ws/codetracer-native-backend" "$tmp/bin" "$tmp/tools/rr" "$tmp/tools/gdb"
for tool in rr gdb; do
	printf '#!/bin/sh\nexit 0\n' >"$tmp/tools/$tool/$tool"
	chmod +x "$tmp/tools/$tool/$tool"
done
# The stand-in `nix develop <flake> ... --command <cmd...>`: the hook's lines on
# stdout, then the command, with the tools on PATH.
cat >"$tmp/bin/nix" <<'NIX'
#!/usr/bin/env bash
echo "  sibling: ct-dap-client detected (tracepoint output tests enabled)"
echo "Welcome to CodeTracer RR Support"
while [ "$#" -gt 0 ] && [ "$1" != --command ]; do shift; done
shift
PATH="$TOOLS_PATH:$PATH" exec "$@"
NIX
chmod +x "$tmp/bin/nix"

github_path="$tmp/github_path"
: >"$github_path"
out="$(cd "$tmp/ws/codetracer" && GITHUB_PATH="$github_path" TOOLS_PATH="$tmp/tools/rr:$tmp/tools/gdb" \
	PATH="$tmp/bin:$PATH" bash "$here/scenario-lane-provision.sh" rr 2>&1)"
rc=$?

failures=0
fail() {
	failures=$((failures + 1))
	printf '  FAIL %s\n' "$@"
}
[ "$rc" -eq 0 ] || fail "scenario-lane-provision.sh rr exited $rc" "$out"
while IFS= read -r line; do
	case "$line" in
	"$tmp/tools/rr" | "$tmp/tools/gdb") ;;
	*) fail "\$GITHUB_PATH got a line that is not a tool directory: '$line'" ;;
	esac
done <"$github_path"
grep -qx "$tmp/tools/rr" "$github_path" || fail "\$GITHUB_PATH lacks rr's directory" "$(cat "$github_path")"
grep -qx "$tmp/tools/gdb" "$github_path" || fail "\$GITHUB_PATH lacks gdb's directory" "$(cat "$github_path")"

if [ "$failures" -ne 0 ]; then
	printf '%d failure(s)\n' "$failures"
	exit 1
fi
printf 'ok: GITHUB_PATH holds only the tool directories (%d lines)\n' "$(wc -l <"$github_path")"
