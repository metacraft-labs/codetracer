#!/usr/bin/env bash
#
# dev-shell-codex-acp-test.sh -- the `codex-acp` the dev shell puts on PATH
# starts, and answers an ACP `initialize` while its stdin is open.
#
# `nix/shells/main.nix` adds `ourPkgs.codex-acp`, and CodeTracer's Agent
# Activity pane spawns `codex-acp` from PATH. The package linked libssl.so.3
# and libcrypto.so.3 without a RUNPATH that names openssl, so the loader exited
# before reading any request:
#
#   codex-acp: error while loading shared libraries: libssl.so.3: cannot open
#   shared object file: No such file or directory
#
# (codetracer-pm issues/2026-11-04-dev-shell-codex-acp-cannot-load-libssl.md).
# A consumer found this in its own test, not the shell's, so this test runs
# the binary the shell provides and sends it the first ACP request.
#
# The pane keeps the stdin of its `codex-acp` open for the whole session, so an
# answer that is written only once stdin closes would leave it waiting forever.
#
# Asserted, for the default dev shell (`main.nix`; the `ci` shell does not carry
# codex-acp, ci-base.nix leaves it to main.nix):
#   * `codex-acp` resolves on PATH inside the shell;
#   * the loader's "error while loading shared libraries" line does not appear;
#   * an ACP `initialize` on stdin is answered while stdin is still open, within
#     60 s: the loop that holds stdin open leaves a marker when it stops on an
#     answer, and a missing marker fails the test, however the binary answers
#     once stdin has closed;
#   * the process exits 0 when stdin closes;
#   * the answer is a JSON-RPC response that carries the request's id, 1, and a
#     `result` with a `protocolVersion`.
#
# ci/test/dev-shell-codex-acp-probe-test.sh runs this script against a stub
# `nix` and stub `codex-acp`s, to show that it fails a late answer and a wrong
# id. Its stub that answers at end of input would wait out the whole minute, so
# CODEX_ACP_ANSWER_WINDOW (whole seconds, 1 to 60) shortens the window; nothing
# can lengthen it past the 60 s the pane is owed.
#
# Needs python3 beside nix, to read the answer. Runs `nix develop`, so it is
# slow; it is not part of the in-shell test recipes.
#
#   bash ci/test/dev-shell-codex-acp-test.sh
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
fail() {
	echo "FAIL: $*" >&2
	exit 1
}

command -v python3 >/dev/null || fail "python3 is not on PATH; this test reads the answer of codex-acp with it"

request='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}'

# How long the probe holds stdin open for the answer, in seconds.
window="${CODEX_ACP_ANSWER_WINDOW:-60}"
if ! [[ $window =~ ^[1-9][0-9]?$ ]] || [ "$window" -gt 60 ]; then
	fail "CODEX_ACP_ANSWER_WINDOW must be a whole number of seconds from 1 to 60, not '$window'"
fi

# Runs the probe inside dev shell <attr> ("" is the default one) and prints the
# path of `codex-acp`; then `answered-while-stdin-open` when the answer came
# before stdin closed, on a line of its own whatever the output ends with; then
# the combined output; then a final line `exit=<status>`. The single quotes are
# deliberate: the script expands inside the shell. `nix develop`'s own stderr
# is kept out of the output the assertions read; when the shell never reached
# the probe there is no `exit=` line, and the tail of that stderr is printed
# instead, so the FAIL names the real cause.
# shellcheck disable=SC2016
run_probe() {
	local attr="$1"
	local err="$SCRATCH/nix-develop-${attr:-default}.err"
	local out
	out="$(cd "$SCRATCH" && nix develop "$REPO${attr:+#$attr}" --no-write-lock-file -c bash -c '
		command -v codex-acp || { echo "codex-acp is not on PATH"; exit 127; }
		# Stdin stays open until the answer is written (at most the window,
		# $2 seconds): on EOF codex-acp shuts down, and an answer still in
		# flight is dropped. Closing it at once raced that shutdown, and on a
		# loaded garm runner the answer lost (run 44900586259: exit 0, no
		# result). The loop leaves the marker `answered` only when it stops on
		# an answer, that is while stdin is still open: a binary that answers
		# only at end of input still answers once the window runs out and
		# stdin closes, and the missing marker is what tells the two apart.
		d="$(mktemp -d)"
		{
			printf "%s\n" "$1"
			for _ in $(seq 1 $(($2 * 2))); do
				if grep -q "\"result\"" "$d/out" 2>/dev/null; then
					: >"$d/answered"
					break
				fi
				sleep 0.5
			done
		} | timeout $(($2 + 60)) codex-acp >"$d/out" 2>&1
		rc=$?
		if [ -e "$d/answered" ]; then echo "answered-while-stdin-open"; fi
		cat "$d/out"
		rm -rf "$d"
		echo "exit=$rc"
	' _ "$request" "$window" 2>"$err")" || true
	printf '%s\n' "$out"
	if ! grep -q '^exit=' <<<"$out"; then
		echo "(nix develop never reached codex-acp; its stderr ends:)"
		tail -n 20 "$err"
	fi
}

# The status `run_probe` printed last.
status_of() { sed -n 's/^exit=//p' <<<"$1" | tail -n 1; }

# Reads the probe's output from file <path>. Unless a JSON-RPC response on it
# (ACP writes one JSON object per line) carries the request's id, 1, and a
# `result` with a `protocolVersion`, prints what is wrong and returns 1. A
# parse, not a grep: the result nests objects with ids of their own (its
# `authMethods`), and the order of the members is the writer's to choose.
answer_problem() {
	python3 - "$1" <<'PY'
import json
import sys

responses = []
with open(sys.argv[1], encoding="utf-8", errors="replace") as output:
    for line in output:
        try:
            message = json.loads(line)
        except (ValueError, RecursionError):
            continue  # not a message: the PATH line, a log line, `exit=`
        if isinstance(message, dict) and ("result" in message or "error" in message):
            responses.append(message)


def carries_request_id(response):
    # The request's id is the number 1; true and "1" are other values.
    return type(response.get("id")) in (int, float) and response["id"] == 1


def has_protocol_version(response):
    result = response.get("result")
    return isinstance(result, dict) and "protocolVersion" in result


def id_of(response):
    return "id " + json.dumps(response["id"]) if "id" in response else "no id"


answers = [response for response in responses if carries_request_id(response)]
if not responses:
    print("it wrote no JSON-RPC response")
elif not answers:
    ids = ", ".join(id_of(response) for response in responses)
    print(f"its response carries {ids}, not the request's id 1")
elif not any(has_protocol_version(answer) for answer in answers):
    print("its response to the request has no result with a protocolVersion")
else:
    sys.exit(0)
sys.exit(1)
PY
}

out="$(run_probe "")"

grep -q 'error while loading shared libraries' <<<"$out" &&
	fail "codex-acp cannot load its shared libraries:"$'\n'"$out"
grep -qx 'answered-while-stdin-open' <<<"$out" ||
	fail "codex-acp did not answer initialize with a result within $window s while its stdin was open; an answer written only once stdin closes leaves the Agent Activity pane waiting:"$'\n'"$out"
[ "$(status_of "$out")" = 0 ] ||
	fail "codex-acp did not exit 0 after answering initialize:"$'\n'"$out"
printf '%s\n' "$out" >"$SCRATCH/probe-output"
problem="$(answer_problem "$SCRATCH/probe-output")" ||
	fail "codex-acp did not answer initialize with a result: $problem:"$'\n'"$out"
echo "ok: the dev shell's codex-acp starts and answers initialize while its stdin is open"

echo "PASS: the dev shell's codex-acp starts"
