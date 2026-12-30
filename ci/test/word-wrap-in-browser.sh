#!/usr/bin/env bash
#
# word-wrap-in-browser.sh — soft word wrap in the browser build's editor, in a
# real tab against an assembled bundle (codetracer-pm GUI/Editor-Word-Wrap.md).
#
# WHAT THIS ASSERTS THAT NOTHING ELSE DOES
# ----------------------------------------
# The renderer's wrap (`ui/word_wrap`) is compiled for the browser with
# `-d:ctWeb`, but every other check of it runs in Electron or in a bare
# Chromium page over the shared editor. The browser build is its own path:
# no main process, no state root, `localStorage` where Electron has the
# `word-wrap` file, and the page's own menu and palette. Here, in that page:
#
#   1. the default is the configuration's `editor.wordWrap` ("off"): a long
#      line takes ONE row;
#   2. Alt+Z wraps it (more than one row), and Alt+Z again unwraps it;
#   3. View > Word Wrap is unticked, a click wraps the line, and the row is
#      then ticked (`aria-checked="true"`);
#   4. the palette's View: Toggle Word Wrap unwraps it;
#   5. ephemeral, the default: wrap on, reload, and the page is back at the
#      default, with nothing written under `localStorage["ct-word-wrap"]`.
#
# "Wraps" is the long line's HEIGHT on screen in line heights, from Monaco's
# own layout, not the option: an option set on an editor that never re-lays
# out would pass an option check and show the user one row. A persistent
# session is not covered here: the browser build reads no configuration file,
# so it cannot be told to remember (the desktop and terminal scenarios cover
# `wordWrapPersistence: persistent`).
#
# Usage:  bash ci/test/word-wrap-in-browser.sh
# Env:    CT_WEB_BUNDLE_DIR   a tree already assembled by web-bundle-assets.sh
#         CT_WRAP_GATE_TREE   serve this tree as-is instead of rebuilding
# Exit:   0 all assertions held, 1 otherwise, 2 could not run.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=ci/lib/nim-cache-root.sh
# shellcheck disable=SC1091 # resolved at runtime from the checkout root
source "${repo_root}/ci/lib/nim-cache-root.sh"
cd "${repo_root}" || exit 2

cache="$(ct_nim_cache_root "${repo_root}")/word-wrap-browser"
mkdir -p "${cache}"

checks=0
failures=0
ck() {
	local verdict="$1"
	shift
	checks=$((checks + 1))
	if [ "${verdict}" = ok ]; then
		echo "  [OK]     $*"
	else
		echo "  [FAILED] $*"
		failures=$((failures + 1))
	fi
}
note() { echo "      $*"; }

required_tools="node python3"
# `nim` only when this gate is going to build the renderer itself; an arm that
# supplies its own tree does not need a compiler on PATH.
[ -z "${CT_WRAP_GATE_TREE:-}" ] && required_tools="${required_tools} nim"
for tool in ${required_tools}; do
	command -v "${tool}" >/dev/null 2>&1 || {
		echo "word-wrap-in-browser.sh: no '${tool}' on PATH." >&2
		echo "  remedy: run inside the dev shell (direnv exec ${repo_root} ...)" >&2
		exit 2
	}
done
if [ ! -d node_modules/playwright ] && ! node -e "require('playwright')" >/dev/null 2>&1; then
	# Same precondition, and the same remedy, as `ci/test/web-renderer-mounts.sh`:
	# the dev shell provides `node_modules/playwright` at the repo root, which is
	# what `ci/test/menu_and_context_menu_probe.mjs` resolves against.
	echo "word-wrap-in-browser.sh: node_modules/playwright is missing;" >&2
	echo "  run inside the dev shell (direnv exec ${repo_root} ...)" >&2
	exit 2
fi

echo "=== soft word wrap in the browser build: the default, three toggles, a reload ==="
echo

# ---------------------------------------------------------------------------
# The tree
# ---------------------------------------------------------------------------
tree="${CT_WRAP_GATE_TREE:-}"
if [ -z "${tree}" ]; then
	bundle="${CT_WEB_BUNDLE_DIR:-}"
	if [ -z "${bundle}" ]; then
		bundle="${cache}/bundle"
		echo "Assembling a bundle (CT_WEB_BUNDLE_DIR unset)..."
		if ! CT_WEB_BUNDLE_DIR="${bundle}" bash ci/test/web-bundle-assets.sh \
			>"${cache}/assemble.log" 2>&1; then
			echo "  the bundle did not assemble; see ${cache}/assemble.log" >&2
			tail -20 "${cache}/assemble.log" >&2
			exit 2
		fi
	fi
	tree="${bundle}"
fi

# BOTH HALVES OF THE SUBJECT ARE REBUILT FROM SOURCE, because a pre-assembled
# `CT_WEB_BUNDLE_DIR` carries whatever `ui.js` and `.css` it was built with, and
# a gate that measured those would be reporting on a tree nobody edited.  That is
# the "verify the instrument" trap, and it bites hardest here: the menu half is
# entirely a stylesheet defect and the context-menu half is entirely a renderer
# one, so a stale copy of either half silently passes over its own defect.
#
# `CT_WRAP_GATE_TREE` opts out on purpose — it names a tree the caller has
# already prepared, which is how the mutation arms serve a mutated build.
if [ -z "${CT_WRAP_GATE_TREE:-}" ]; then
	# Into a COPY, so a caller's `CT_WEB_BUNDLE_DIR` is never written through.
	served="${cache}/tree"
	if [ -e "${served}" ]; then
		chmod -R u+w "${served}" 2>/dev/null
		rm -rf "${served}"
	fi
	cp -R "${tree}" "${served}"
	chmod -R u+w "${served}"
	tree="${served}"

	echo "Rebuilding the renderer into the tree..."
	rm -f "${cache}/ui.js"
	if ! nim js --hints:off --warnings:off -d:chronicles_enabled=off \
		-d:ctRenderer -d:ctWeb --nimcache:"${cache}/nimcache" \
		-o:"${cache}/ui.js" src/frontend/ui_js.nim \
		>"${cache}/build.log" 2>&1 || [ ! -f "${cache}/ui.js" ]; then
		# `nim js` has exited 0 while writing no artifact in this repo, so the
		# file itself is checked rather than the status.
		echo "  the renderer did not build; see ${cache}/build.log" >&2
		grep -E 'Error:' "${cache}/build.log" | head -3 | sed 's/^/      /' >&2
		exit 2
	fi
	# The assembled tree wraps `ui.js` in an IIFE.  Reproduce it, or the renderer
	# redefines globals and the page dies before mounting.
	{
		printf '(function () {\n'
		cat "${cache}/ui.js"
		printf '\n})();\n'
	} >"${tree}/ui.js"

	if [ -x node_modules/.bin/stylus ]; then
		if node node_modules/.bin/stylus -p \
			src/frontend/styles/default_dark_theme_electron.styl \
			>"${cache}/theme.css" 2>"${cache}/stylus.log" &&
			[ -s "${cache}/theme.css" ]; then
			cp "${cache}/theme.css" \
				"${tree}/frontend/styles/default_dark_theme_electron.css"
		else
			echo "  the theme did not compile; see ${cache}/stylus.log" >&2
			exit 2
		fi
	else
		echo "  node_modules/.bin/stylus is missing, so a stylesheet change" >&2
		echo "  would be invisible to the page." >&2
		exit 2
	fi
fi
note "tree: ${tree}"
echo

# ---------------------------------------------------------------------------
# Serve it the way the CDN does, so `/noir` resolves.
# ---------------------------------------------------------------------------
cat >"${cache}/serve.py" <<'PY'
import http.server, os, socketserver, sys
directory = sys.argv[1]


def load_rewrites(root):
    rules = []
    path = os.path.join(root, '_redirects')
    if not os.path.exists(path):
        return rules
    for line in open(path):
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        parts = line.split()
        if len(parts) != 3 or parts[2] != '200':
            continue
        pattern, target = parts[0], parts[1]
        if pattern.endswith('/*'):
            rules.append((pattern[:-2], True, target))
        else:
            rules.append((pattern, False, target))
    return rules


RULES = load_rewrites(directory)


class Quiet(http.server.SimpleHTTPRequestHandler):
    extensions_map = dict(http.server.SimpleHTTPRequestHandler.extensions_map)
    extensions_map['.wasm'] = 'application/wasm'
    extensions_map['.mjs'] = 'text/javascript'

    def __init__(self, *a, **kw):
        super().__init__(*a, directory=directory, **kw)

    def translate_rewrite(self, path):
        request = path.split('?', 1)[0].split('#', 1)[0]
        candidate = os.path.join(directory, request.lstrip('/'))
        if os.path.isfile(candidate):
            return None
        for prefix, is_splat, target in RULES:
            if is_splat:
                if request == prefix or request.startswith(prefix + '/'):
                    return target
            elif request == prefix or request == prefix + '/':
                return target
        return None

    def send_head(self):
        target = self.translate_rewrite(self.path)
        if target is not None:
            self.path = target
        return super().send_head()

    def log_message(self, *a):
        pass


socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("127.0.0.1", int(sys.argv[2])), Quiet) as httpd:
    httpd.serve_forever()
PY

port="${CT_WRAP_GATE_PORT:-8796}"
server_pid=""
stop_server() {
	if [ -n "${server_pid}" ]; then
		kill "${server_pid}" 2>/dev/null
		wait "${server_pid}" 2>/dev/null
		server_pid=""
	fi
}
trap stop_server EXIT
python3 "${cache}/serve.py" "${tree}" "${port}" >"${cache}/server.log" 2>&1 &
server_pid=$!
started=0
for _ in $(seq 1 40); do
	if curl -s -o /dev/null "http://127.0.0.1:${port}/noir"; then
		started=1
		break
	fi
	sleep 0.25
done
if [ "${started}" -ne 1 ]; then
	echo "  the static server did not start" >&2
	exit 2
fi

echo "Driving a browser..."
node ci/test/word_wrap_in_browser_probe.mjs "http://127.0.0.1:${port}/noir" \
	--shots "${cache}" >"${cache}/report.json" 2>"${cache}/probe.err"
probe_rc=$?
stop_server
if [ "${probe_rc}" -ne 0 ] || [ ! -s "${cache}/report.json" ]; then
	echo "  the probe produced no report" >&2
	head -20 "${cache}/probe.err" >&2
	exit 2
fi
echo

# q EXPR: a Python expression over the report `d`, printed (strings bare).
q() { python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
def g(*ks):
    x=d
    for k in ks:
        x = x.get(k) if isinstance(x,dict) else None
    return x
v=eval(sys.argv[2], {"d": d, "g": g})
print(v if isinstance(v,str) else json.dumps(v))
' "${cache}/report.json" "$1"; }
holds() { [ "$(q "$1")" = "true" ]; }

# NON-VACUITY FIRST: the product mounted, an editor holds the long line, and
# that line really is longer than the editor is wide.
if holds 'bool(g("mounted","navigationMenu")) and (g("mounted","editors") or 0) >= 1'; then
	ck ok "[mount] the caption bar and an editor are on the page"
else
	ck fail "[mount] the product did not mount: $(q 'g("mounted")'); nothing below measures anything"
	echo "      faults: $(q 'd["faults"]')"
	echo
	echo "RESULT: FAILED — the subject never came up"
	exit 1
fi
if holds '(g("initial","line2Length") or 0) * 7 > (g("initial","width") or 10**9)'; then
	ck ok "[subject] the long line ($(q 'g("initial","line2Length")') chars) is wider than the editor ($(q 'g("initial","width")') px)"
else
	ck fail "[subject] the long line would fit unwrapped: $(q 'g("initial")')"
fi

# 1. The default.
if holds 'g("initial","wordWrap") == "off" and g("initial","rows2") == 1'; then
	ck ok "[default] off: the long line takes one row"
else
	ck fail "[default] expected off and one row: $(q 'g("initial")')"
fi

# 2. Alt+Z, both ways.
if holds 'g("altZOn","wordWrap") == "on" and (g("altZOn","rows2") or 0) > 1 and g("altZOn","rows1") == 1'; then
	ck ok "[Alt+Z] wraps the long line onto $(q 'g("altZOn","rows2")') rows (the short line stays one)"
else
	ck fail "[Alt+Z] did not wrap: $(q 'g("altZOn")')"
fi
if holds 'g("altZOff","wordWrap") == "off" and g("altZOff","rows2") == 1'; then
	ck ok "[Alt+Z] again unwraps it"
else
	ck fail "[Alt+Z] again did not unwrap: $(q 'g("altZOff")')"
fi

# 3. The menu and its checkmark.
if holds 'g("menuBefore","found") is True and g("menuBefore","checked") is False and g("menuBefore","ariaChecked") == "false"'; then
	ck ok "[menu] View > Word Wrap is there, unticked"
else
	ck fail "[menu] View > Word Wrap missing or ticked while off: $(q 'g("menuBefore")')"
fi
if holds 'g("menuOn","wordWrap") == "on" and (g("menuOn","rows2") or 0) > 1'; then
	ck ok "[menu] a click wraps the long line ($(q 'g("menuOn","rows2")') rows)"
else
	ck fail "[menu] the click did not wrap: $(q 'g("menuOn")')"
fi
if holds 'g("menuAfter","checked") is True and g("menuAfter","ariaChecked") == "true"'; then
	ck ok "[menu] and the row is then ticked ($(q 'g("menuAfter","glyph")'))"
else
	ck fail "[menu] the row is not ticked while the file wraps: $(q 'g("menuAfter")')"
fi

# 4. The palette.
if holds 'g("palette","optionFound") is True and g("paletteOff","wordWrap") == "off" and g("paletteOff","rows2") == 1'; then
	ck ok "[palette] View: Toggle Word Wrap unwraps it"
else
	ck fail "[palette] the command did not toggle: $(q 'g("palette")') $(q 'g("paletteOff")')"
fi

# 5. Ephemeral: forgotten at a reload, and nothing stored.
if holds 'g("beforeReload","wordWrap") == "on" and (g("beforeReload","rows2") or 0) > 1'; then
	ck ok "[reload] wrapped before the reload"
else
	ck fail "[reload] the toggle before the reload did not wrap: $(q 'g("beforeReload")')"
fi
if holds 'g("afterReload","wordWrap") == "off" and g("afterReload","rows2") == 1'; then
	ck ok "[reload] the page comes back at the default (ephemeral)"
else
	ck fail "[reload] the toggle survived a reload in an ephemeral session: $(q 'g("afterReload")')"
fi
if holds 'g("beforeReload","storage") is None and g("afterReload","storage") is None'; then
	ck ok "[reload] nothing written to localStorage[\"ct-word-wrap\"]"
else
	ck fail "[reload] an ephemeral session wrote its toggles: $(q 'g("beforeReload","storage")')"
fi

faults="$(q 'len(d["faults"])')"
if [ "${faults}" = "0" ]; then
	ck ok "[console] no page errors"
else
	ck fail "[console] ${faults} page error(s): $(q 'd["faults"][:3]')"
fi

echo
if [ "${failures}" -eq 0 ]; then
	echo "RESULT: OK — ${checks} check(s)"
	exit 0
fi
echo "RESULT: FAILED — ${failures} of ${checks} check(s)"
exit 1
