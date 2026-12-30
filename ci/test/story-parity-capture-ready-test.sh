#!/usr/bin/env bash
#
# story-parity-capture-ready-test.sh — contract suite for when the story-parity
# harness's DOM arm (tools/story-parity/capture-dom.mjs) takes its capture.
#
# THE DEFECT
# ----------
# The capture waited for the page's `load` event (30 s) before it looked at
# the story. The default debugging layout's caption bar leaves the document
# `interactive` and never reports `load`, so its capture timed out with the
# story fully drawn (the table-fit work hit it on gpu-server-001). It was not
# the only wait on `load`: Chromium keeps `document.fonts.ready` pending while
# the document is loading, and Playwright's screenshot awaits it, so even with
# the load wait gone the screenshot timed out on such a page (this suite's
# first arm, measured). Waiting for
# `domcontentloaded` instead only moved the guess: what a capture needs is
# the story's host populated, no `[data-story-pending]` left (the editor story
# marks itself so until its fonts are in and its first frames are drawn) and
# the document's fonts loaded, and that is what it now waits for, under one
# deadline whose error names what was still missing.
#
# WHAT THIS SUITE DRIVES
# ----------------------
# The real capture-dom.mjs, in the dev shell's real Electron, on its own Xvfb,
# against a story page whose `load` never fires: the fixture story holds an
# image request that a second local server accepts and never answers. Arms:
#
#   1. LOAD NEVER FIRES: the capture is taken, and the page it captured was
#      still `interactive` (the positive control: the fixture really held
#      `load`, so a `load` wait would have timed out on it).
#   2. PENDING CLEARS LATE: a story that marks itself `[data-story-pending]`
#      and clears it 1.5 s later is captured after it cleared.
#   3. PENDING NEVER CLEARS: the capture fails within its deadline, naming
#      `[data-story-pending]` as what it waited for.
#
# The fixture story module and the never-answering server are the stand-ins,
# and neither is a mock: they are the page and the network the capture reads,
# built so that a real Chromium reaches the states under test on demand. The
# fixture's `components.js` is empty because the fixture story draws its own
# element rather than CodeTracer's.
#
# Needs the dev shell (node, Playwright, Electron, Xvfb). Writes only a scratch
# directory.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "${here}/../.." && pwd)"
capture="${repo}/tools/story-parity/capture-dom.mjs"
work="$(mktemp -d "${TMPDIR:-/tmp}/ct-story-parity-capture.XXXXXX")"
hang_pid=""
cleanup() {
	[ -n "${hang_pid}" ] && kill "${hang_pid}" 2>/dev/null || true
	declare -F own_xvfb_stop >/dev/null && own_xvfb_stop || true
	[ "${CT_KEEP_WORK:-0}" = 1 ] || rm -rf "${work}"
}
trap cleanup EXIT

pass=0
fail=0
ok() {
	pass=$((pass + 1))
	printf '  [OK]     %s\n' "$1"
}
bad() {
	fail=$((fail + 1))
	printf '  [FAILED] %s\n' "$1"
}

if [ "$(uname -s)" = Linux ] && [ -z "${DISPLAY:-}" ]; then
	. "${repo}/scripts/lib/own-xvfb.sh"
	own_xvfb_start -screen 0 1920x1200x24 -dpi 96 -nolisten tcp >/dev/null
fi

# A server that accepts every request and never answers it.
cat >"${work}/hang.mjs" <<'EOF'
import { createServer } from "node:http";
const held = [];
const server = createServer((req, res) => { held.push(res); });
server.listen(0, "127.0.0.1", () => console.log(server.address().port));
EOF
node "${work}/hang.mjs" >"${work}/hang.port" &
hang_pid=$!
for _ in $(seq 1 50); do
	[ -s "${work}/hang.port" ] && break
	sleep 0.1
done
port="$(cat "${work}/hang.port")"
[ -n "${port}" ] || {
	echo "the never-answering server did not start" >&2
	exit 2
}

# The fixture story: `renderSurface(kind, surface)` draws a populated host
# with an image from the never-answering server (so `load` never fires) and,
# by surface, sets `[data-story-pending]` for a while or for good.
www="${work}/www"
mkdir -p "${www}/codetracer-storybook/lib"
: >"${www}/codetracer-storybook/components.js"
cat >"${www}/codetracer-storybook/lib/surfaces.js" <<EOF
export function renderSurface(kind, surface) {
  const frame = document.createElement("div");
  frame.className = "ct-storybook-surface";
  frame.style.cssText = "width:100%;height:100%;background:#204060";
  const host = document.createElement("div");
  host.className = "ct-storybook-panel-content";
  const label = document.createElement("span");
  label.textContent = "story " + surface;
  host.appendChild(label);
  frame.appendChild(host);
  const held = document.createElement("img");
  held.src = "http://127.0.0.1:${port}/never.png";
  frame.appendChild(held);
  if (surface !== "load-never-fires") {
    host.setAttribute("data-story-pending", "fixture");
    if (surface === "pending-clears-late") {
      setTimeout(() => {
        host.removeAttribute("data-story-pending");
        host.setAttribute("data-cleared-at", String(Date.now()));
      }, 1500);
    }
  }
  return frame;
}
EOF

run_capture() { # surface timeout-ms
	local out="${work}/$1.png"
	set +e
	timeout 180 node "${capture}" --www "${www}" --story "panel/$1/populated" \
		--width 640 --height 400 --scale 1 --out "${out}" --ready-timeout "$2" \
		>"${work}/$1.log" 2>&1
	local rc=$?
	set -e
	echo "${rc}"
}

echo "=== the DOM arm captures what a story needs, not a load state ==="

rc="$(run_capture load-never-fires 30000)"
if [ "${rc}" = 0 ] && [ -s "${work}/load-never-fires.png" ]; then
	ok "a page whose load never fires is captured"
else
	bad "a page whose load never fires is captured (rc=${rc})"
	sed 's/^/           /' "${work}/load-never-fires.log"
fi
if grep -q 'readyState=interactive' "${work}/load-never-fires.log"; then
	ok "the captured page was still interactive: the fixture held load, as the default layout does"
else
	bad "the captured page was still interactive (the positive control)"
	grep '^environment:' "${work}/load-never-fires.log" | sed 's/^/           /' || true
fi

start=$(date +%s%N)
rc="$(run_capture pending-clears-late 30000)"
elapsed_ms=$((($(date +%s%N) - start) / 1000000))
if [ "${rc}" = 0 ] && [ -s "${work}/pending-clears-late.png" ] && [ "${elapsed_ms}" -ge 1500 ]; then
	ok "a story pending for 1.5 s is captured once it cleared (${elapsed_ms} ms)"
else
	bad "a story pending for 1.5 s is captured once it cleared (rc=${rc}, ${elapsed_ms} ms)"
	sed 's/^/           /' "${work}/pending-clears-late.log"
fi

start=$(date +%s%N)
rc="$(run_capture pending-forever 3000)"
elapsed_s=$((($(date +%s%N) - start) / 1000000000))
if [ "${rc}" != 0 ] && grep -q 'not ready in 3 s: waited for no \[data-story-pending\] left' "${work}/pending-forever.log" &&
	[ ! -e "${work}/pending-forever.png" ] && [ "${elapsed_s}" -lt 60 ]; then
	ok "a story that never clears fails within its deadline and names what it waited for"
else
	bad "a story that never clears fails within its deadline and names what it waited for (rc=${rc}, ${elapsed_s} s)"
	sed 's/^/           /' "${work}/pending-forever.log"
fi

echo
echo "RESULT: ${pass} passed, ${fail} failed"
[ "${fail}" = 0 ] && [ "${pass}" = 4 ]
