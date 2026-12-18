#!/usr/bin/env bash
# web-capture-known-refusals-test.sh — the web re-take's known-refusals list
# lets the re-take past the refusals it names and no others.
#
# `just ctf-p1b-web-captures --known-refusals` (ci/test/ctf-p1b-web-capture.sh)
# gives each capture run the committed list
# src/tests/visual/agent-harbor-web-known-refusals.txt, and
# tools/visual-review/capture-storybook.mjs decides its exit code with
# tools/visual-review/known-refusals.mjs. This suite holds that decision:
#
#   1. the decision's self-test: an unlisted refusal still fails the run, a
#      listed one does not, a listed story refused for another reason fails
#      it, a listed story the judge passes (a stale entry) fails it, and a
#      malformed or duplicated line is refused;
#   2. the committed list parses under those rules, and names only web
#      captures of the Agent Harbor stories;
#   3. capture-storybook.mjs sets its exit code from that decision and the
#      re-take script passes the committed list only when asked to.
#
# No mocks: the decision is a pure function and is called as
# capture-storybook.mjs calls it; launching StoryBook and a browser to make a
# story fail on purpose would test the browser, not this decision.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${root}"
fail=0
echo "== the decision's self-test"
node tools/visual-review/known-refusals.mjs --self-test || fail=1
echo "== the committed list"
list=src/tests/visual/agent-harbor-web-known-refusals.txt
node tools/visual-review/known-refusals.mjs "${list}" || fail=1
bad=$(grep -vE '^\s*(#|$)' "${list}" | grep -vE '^agent-harbor-[a-z0-9-]+-(laptop|sidebar|panel|wide)-(dark|light) :: ' || true)
if [ -n "${bad}" ]; then
	echo "FAIL: ${list} names something that is not an Agent Harbor web capture id:"
	echo "${bad}"
	fail=1
fi
echo "== the wiring"
cs=tools/visual-review/capture-storybook.mjs
grep -q 'const outcome = classifyRefusals({ refused, attempted, known: knownRefusals });' "${cs}" ||
	{
		echo "FAIL: ${cs} no longer decides its exit code with classifyRefusals"
		fail=1
	}
grep -q 'if (outcome.exitCode !== 0) process.exitCode = outcome.exitCode;' "${cs}" ||
	{
		echo "FAIL: ${cs} no longer fails the run on an unexpected or stale refusal"
		fail=1
	}
ws=ci/test/ctf-p1b-web-capture.sh
grep -q -- '--known-refusals) known=1 ;;' "${ws}" ||
	{
		echo "FAIL: ${ws} has no --known-refusals option"
		fail=1
	}
grep -q 'knownArgs=()' "${ws}" ||
	{
		echo "FAIL: ${ws} passes the list without being asked"
		fail=1
	}
if [ "${fail}" = 0 ]; then echo "RESULT: OK"; else echo "RESULT: FAILED"; fi
exit "${fail}"
