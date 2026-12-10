#!/usr/bin/env bash
#
# dev-shell-codex-acp-probe-test.sh -- the probe of
# ci/test/dev-shell-codex-acp-test.sh fails a `codex-acp` that answers
# `initialize` only once its stdin closes, or with an id the request did not
# carry.
#
# CodeTracer's Agent Activity pane spawns `codex-acp` and keeps its stdin open
# for the whole session, so the dev shell's `codex-acp` has to answer while
# stdin is open: within 60 s, one JSON-RPC response that carries the request's
# id and a `result` with a `protocolVersion`. The probe sends `initialize`
# (id 1) and holds stdin open while it polls for the answer, then closes it.
# It used to assert neither outcome of that poll: when the 60 s ran out, stdin
# closed, a binary that answers only at end of input still answered under
# `timeout 120`, and the final grep for "result" passed. Nothing read the
# response's id.
#
# The real test runs the probe inside `nix develop`, so this suite runs the
# real script with a stub `nix` first on PATH, which runs the probe in place,
# and a stub `codex-acp` per case:
#
#   * answers only once it has read stdin to its end    -> the test fails
#   * answers at once, with id 2                         -> the test fails
#   * answers at once, with id 2 and an id 1 nested in its result
#                                                        -> the test fails
#   * answers at once, with id 1 and no protocolVersion  -> the test fails
#   * answers at once, with id 1 and a protocolVersion, its result nesting ids
#     of its own as the real one's `authMethods` do      -> the test passes
#
# The case that answers at end of input waits out the probe's whole window, so
# it shortens the window with CODEX_ACP_ANSWER_WINDOW=2; the others answer at
# once and keep the real 60 s. No nix and no network; a few seconds.
#
#   bash ci/test/dev-shell-codex-acp-probe-test.sh
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SUBJECT="$REPO/ci/test/dev-shell-codex-acp-test.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

# `nix develop <installable> [options] -c <command> [args]...` runs the command
# right here, with this PATH, so the probe finds the stub `codex-acp` below.
cat >"$WORK/bin/nix" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" != develop ]; then
	echo "stub nix: only 'nix develop' is stubbed, not: nix $*" >&2
	exit 2
fi
while [ $# -gt 0 ]; do
	case "$1" in
	-c | --command)
		shift
		exec "$@"
		;;
	esac
	shift
done
echo "stub nix: 'nix develop' without -c/--command" >&2
exit 2
STUB

# STUB_ANSWERS=at-once writes STUB_RESPONSE as soon as it has read the first
# request; STUB_ANSWERS=at-eof reads stdin to its end first, as a binary that
# buffers its reply until end of input does. Both exit 0 once stdin closes.
cat >"$WORK/bin/codex-acp" <<'STUB'
#!/usr/bin/env bash
case "${STUB_ANSWERS:-}" in
at-once)
	IFS= read -r _ || true
	printf '%s\n' "$STUB_RESPONSE"
	cat >/dev/null
	;;
at-eof)
	cat >/dev/null
	printf '%s\n' "$STUB_RESPONSE"
	;;
*)
	echo "stub codex-acp: STUB_ANSWERS is '${STUB_ANSWERS:-}'" >&2
	exit 2
	;;
esac
STUB
chmod +x "$WORK/bin/nix" "$WORK/bin/codex-acp"

# A JSON-RPC response to the probe's request: response <id> <result>.
response() { printf '{"jsonrpc":"2.0","id":%s,"result":%s}' "$1" "$2"; }
# An `initialize` result shaped like the real one: the entries of its
# `authMethods` carry ids of their own.
result='{"protocolVersion":1,"agentCapabilities":{"loadSession":true},"authMethods":[{"id":"chatgpt","name":"Login with ChatGPT"},{"id":"openai-api-key","name":"Use OPENAI_API_KEY"}]}'

failures=0

# run_case <name> <pass|fail> <text the FAIL must contain> [VAR=value]...
# Runs the real test against the stubs, with the given environment, and checks
# that it passes, or that it fails and says why.
run_case() {
	local name="$1" expect="$2" reason="$3"
	shift 3
	local out line status=0 verdict=""
	out="$(env "$@" PATH="$WORK/bin:$PATH" timeout 300 bash "$SUBJECT" 2>&1)" || status=$?
	if [ "$expect" = pass ]; then
		[ "$status" -eq 0 ] || verdict="the test failed (exit $status)"
	elif [ "$status" -eq 0 ]; then
		verdict="the test passed"
	elif [ "$status" -eq 124 ]; then
		verdict="the test timed out"
	elif ! grep -qF -- "$reason" <<<"$out"; then
		verdict="the test failed (exit $status), but not with: $reason"
	fi
	if [ -z "$verdict" ]; then
		echo "  ok   $name"
	else
		echo "  FAIL $name: $verdict. Its output:"
		while IFS= read -r line; do
			echo "         $line"
		done <<<"$out"
		failures=$((failures + 1))
	fi
}

echo "== the dev-shell codex-acp test holds codex-acp to answering initialize while stdin is open"
run_case "an answer written only once stdin closes fails the test" fail \
	"while its stdin was open" \
	STUB_ANSWERS=at-eof STUB_RESPONSE="$(response 1 "$result")" CODEX_ACP_ANSWER_WINDOW=2
run_case "an answer with id 2 fails the test" fail \
	"not the request's id 1" \
	STUB_ANSWERS=at-once STUB_RESPONSE="$(response 2 "$result")"
run_case "an answer with id 2 and an id 1 nested in its result fails the test" fail \
	"not the request's id 1" \
	STUB_ANSWERS=at-once STUB_RESPONSE="$(response 2 '{"protocolVersion":1,"authMethods":[{"id":1,"name":"Login"}]}')"
run_case "an answer whose result has no protocolVersion fails the test" fail \
	"did not answer initialize with a result" \
	STUB_ANSWERS=at-once STUB_RESPONSE="$(response 1 '{"agentCapabilities":{"loadSession":true}}')"
run_case "an answer with id 1 and a protocolVersion, written at once, passes the test" pass "" \
	STUB_ANSWERS=at-once STUB_RESPONSE="$(response 1 "$result")"

if [ "$failures" -gt 0 ]; then
	echo "dev-shell-codex-acp-probe: $failures failure(s)"
	exit 1
fi
echo "PASS: the dev-shell codex-acp test fails a late answer and a wrong id"
