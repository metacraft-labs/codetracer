#!/usr/bin/env bash
#
# renderer-host-reach-budget.sh — NS1's residual 1, as a ratchet.
#
# NS1 put every host-facing capability behind a facade and left the call-site
# migration for later; every milestone since has deferred it. It is now the
# thing standing between the web bundle and a rendered pane
# (Noir-Studio.milestones.org NS2), so it needs to be measurable and it needs
# to be unable to grow.
#
# THIS SCRIPT IS THE COUNTING RULE. The rule used to live in prose in the
# milestone file, and prose is not enforcement: a looser grep over the same
# region returns nearly half again as many hits, and the extra ones are not
# host access at all. Someone re-deriving the number from a plausible grep
# chases modules that are already fine. So the rule lives here, where it runs,
# and the milestone file points at this file rather than restating it.
#
# ## The rule
#
# REGION: src/frontend/, minus four directories, each excluded for a reason:
#   index/                 the Electron MAIN process. It *is* the desktop
#                          instantiation's host side; the web has no
#                          counterpart to migrate. NS1's survey excludes it
#                          for the same reason and says so.
#   viewmodel/host/        the host modules. They exist to touch the host.
#   tests/, viewmodel/tests/  test code.
#
# COUNTED: a require() of a NODE BUILT-IN or of Electron (fs, child_process,
# os, path, electron, and the ./helpers node shim), and the Electron renderer
# APIs (ipcRenderer, dialog, app, clipboard, shell). Comment lines do not
# count.
#
# NOT COUNTED, and this is the half that matters:
#   * a require() of a BUNDLED JAVASCRIPT LIBRARY. `require("tippy.js")` in
#     ui/flow.nim and `require("js-yaml")` in lib/misc_lib.nim are npm packages
#     a bundler resolves; they run in a browser today and are not host access.
#     A rule that counted every `require(` would report them as work to do.
#   * `globalThis.process` reads that are already guarded, as in hmr_runtime.
#   * path ARITHMETIC (parentDir, joinPath, splitFile). NS1's poison list
#     declares those three exclusions too; they are not host capabilities.
#
# ## Why a ratchet and not a target
#
# The budget below is the measured present, not a goal. The gate fails when a
# module goes UP, which is the property that keeps the number honest while the
# migration proceeds module by module — and it fails when a module goes DOWN
# without the budget being lowered, so a completed migration cannot be left
# uncredited and silently re-grown later.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${repo_root}" || exit 2

failures=0
ok() { printf '  [OK]     %s\n' "$*"; }
bad() {
	printf '  [FAILED] %s\n' "$*"
	failures=$((failures + 1))
}
note() { printf '  %s\n' "$*"; }

# The pattern IS the rule. Kept as one string so there is exactly one place to
# change it, and so the controls below test the same string the count uses.
HOST_PATTERN="require\\((['\"])(fs|child_process|os|path|electron|\\./helpers)\\1\\)|electron\\.(ipcRenderer|dialog|app|clipboard|shell)|\\bipcRenderer\\b|app\\.getPath|dialog\\.show"

# Requires that are NOT host access. Listed by name so the exclusion is a
# decision rather than an accident of the pattern.
LIBRARY_REQUIRES='tippy\.js|js-yaml'

renderer_region() {
	find src/frontend -name '*.nim' \
		-not -path 'src/frontend/index/*' \
		-not -path 'src/frontend/viewmodel/host/*' \
		-not -path 'src/frontend/tests/*' \
		-not -path 'src/frontend/viewmodel/tests/*' | sort
}

count_in() {
	# Comment lines are dropped BEFORE counting: this file's own prose quotes
	# `require('fs')` several times, and a rule that counted its own
	# documentation would grow every time someone explained it.
	grep -nE "${HOST_PATTERN}" "$1" 2>/dev/null | grep -cvE "^[0-9]+: *##?"
}

# ---------------------------------------------------------------------------
# THE BUDGET. One line per module that still reaches the host, with what it
# needs. Lowering a number here is how a migration is recorded.
#
# `facade`      a consumer reaching past its platform. The facade already has
#               the operation; the call site should be `ctPlatform()`. These
#               are the only ones that are REMAINING WORK.
# `guarded`     the module IS in a web build, and this reach is unreachable
#               there at run time (renderer.nim's `ipc = electron.ipcRenderer`
#               under `if inElectron:`). Counted, because it is still an
#               Electron symbol in a web bundle, but not migration work.
# `webexcluded` the whole MODULE is absent from a web build, enforced by a
#               `when defined(ctWeb): {.error.}` guard that names the capability
#               it needs. Not "not done yet": either it exists to wrap the host
#               (lib/electron_lib.nim), or it is desktop-test machinery
#               (ui/agentic_worktree_test_hooks.nim), or it needs a capability
#               the web profile does not have (subwindow.nim and
#               ui/panel_transfer.nim are multi-window IPC and `capMultiWindow`
#               is absent on web). A facade arm for these would promise what a
#               tab cannot do.
#
# THE THREE KINDS ARE REPORTED SEPARATELY, ON PURPOSE. Most of the reaches
# budgeted below sit in `webexcluded` modules; run this gate and read its
# RESULT line for the split, which is computed from `budget_for` rather than
# restated here — a hardcoded total is exactly what goes stale the next time a
# budget moves, and the one that used to stand here did. "In a module a web
# build cannot compile" is NOT the same fact as "migrated", and a single
# shrinking total would let the two read alike: the exclusion removed them from
# one CONFIGURATION, it did not remove a single call. Step 3 checks the guards
# actually exist, so the classification is enforced rather than asserted.
# ---------------------------------------------------------------------------
budget_for() {
	case "$1" in
	src/frontend/lib/electron_lib.nim) echo "5 webexcluded" ;;
	# 3 -> 1. `readFileUtf8` now goes through `ctPlatform().fs.readText` and the
	# dead `loadFileDialog` is gone. What remains is `ipc = electron.ipcRenderer`
	# inside `if inElectron:` — the IPC transport to the Electron main process,
	# which the web has no counterpart to and must not pretend to have.
	src/frontend/renderer.nim) echo "1 guarded" ;;
	# The reprobuild HCR tab indicator's status-file poll (c9f7c392d):
	# `require('fs')` after an early return when REPRO_HCR_STATUS_FILE is not
	# named or there is no `require`. A tab keeps the `ct-reprobuild-hcr`
	# event and never polls a file.
	src/frontend/ui/build.nim) echo "1 guarded" ;;
	src/frontend/subwindow.nim) echo "1 webexcluded" ;;
	# `guarded`, and it is the module that MAKES the others guardable. Its one
	# reach is `require('electron').ipcRenderer` inside
	# `(typeof require === 'function')`, which is the whole body of the probe
	# that answers "am I in an Electron renderer?" for a build that may have no
	# Electron to ask.
	#
	# It is counted rather than excused, because the definition above is
	# deliberate: this IS an Electron symbol in a web bundle. What it is not is
	# migration work — there is no facade operation for "which host am I", and
	# a facade that could answer it would have to be constructed by the very
	# code that needs the answer. The alternative it replaced was worse on both
	# counts: reading `electron_lib.inElectron` cost the same symbol AND put
	# Electron's entire `fs`/`child_process`/`path` binding layer into the
	# renderer's import graph, which is what kept `-d:ctWeb` impossible.
	src/frontend/lib/electron_presence.nim) echo "1 guarded" ;;
	src/frontend/ui/agentic_worktree_test_hooks.nim) echo "3 webexcluded" ;;
	# The Report a problem panel's trace size (2e4649f71): `folderBytes` reads
	# the trace folder with node's `fs` and `path`, after an early
	# `typeof require` return. In a tab it returns -1, and the "This trace"
	# row shows the name without a size.
	src/frontend/ui/status.nim) echo "1 guarded" ;;
	# 7 -> 8: f1788c93b ("a second window shows its session and keeps
	# working") added one more IPC send. The module is multi-window IPC, which
	# a web build cannot have (capMultiWindow), so the reach is legitimate.
	src/frontend/ui/panel_transfer.nim) echo "8 webexcluded" ;;
	# Node programs, not renderer code: the VS Code extension's side
	# (vscode.nim, under `ctInExtension`, reading the trace store: abd8b41aa)
	# and the extension host's session owner (entries/vscode_host.nim, reading
	# a stop's source: 438766406), and the build step that writes the default
	# layouts (headless_app/generate_default_layout.nim: ebdd2bc64). Each
	# refuses a web build by name.
	src/frontend/vscode.nim) echo "3 webexcluded" ;;
	src/frontend/entries/vscode_host.nim) echo "2 webexcluded" ;;
	src/frontend/headless_app/generate_default_layout.nim) echo "2 webexcluded" ;;
	# Not renderer code at all: it sits under viewmodel/ beside the plugin
	# protocol, but the renderer imports only plugin_host/protocol and
	# key_snapshot. Its JavaScript arm starts plugin processes from the
	# Electron main process (index/plugin_sessions.nim): the signal table
	# (`os`), the setpriv probe (`fs`, `path`) and the probe's run
	# (`child_process`). A tab cannot start a process, so the module refuses
	# a web build.
	src/frontend/viewmodel/plugin_host/process_link.nim) echo "3 webexcluded" ;;
	# A benchmark program, not renderer code: viewmodel/benchmarks/ sits in the
	# region, but nothing in the renderer imports it, and its JavaScript build
	# runs under node (`just bench-editor-core-js`). Its --json report is
	# written with `fs` (caf31720e, which added the suite) and `--isolate`
	# runs each scenario in a process of its own with `child_process`
	# (1ef0c3bfc). The module refuses a web build by name.
	src/frontend/viewmodel/benchmarks/editor_core_bench.nim) echo "2 webexcluded" ;;
	*) echo "0 none" ;;
	esac
}

echo "=== renderer host-reach budget (NS1 residual 1) ==="
echo

# ---------------------------------------------------------------------------
echo "Step 1: the rule can see a host reach, and does not see a library"
# Both directions. Without the first, a pattern that matched nothing would
# report a clean tree; without the second, the exclusion is untested and the
# next person to widen the pattern silently adds phantom work.
if [ "$(count_in src/frontend/subwindow.nim)" -ge 1 ]; then
	ok "positive control: the pattern finds the known electron.ipcRenderer in subwindow.nim"
else
	bad "positive control FAILED: the pattern no longer matches a reach that is present — every count below is meaningless"
fi

# shellcheck disable=SC2126 # -o emits one line PER OCCURRENCE, which is what is
# being counted here; `grep -c` counts matching LINES and would undercount two
# library requires on one line.
lib_hits="$(grep -rhoE "require\\((['\"])(${LIBRARY_REQUIRES})\\1\\)" src/frontend --include='*.nim' 2>/dev/null | wc -l | tr -d ' ')"
if [ "${lib_hits}" -ge 2 ]; then
	ok "the excluded library requires still exist (${lib_hits} found), so the exclusion is doing work"
else
	bad "the library requires this rule deliberately excludes are gone (${lib_hits} found); the exclusion is now vacuous and should be removed rather than left looking meaningful"
fi

lib_counted="$(grep -rhE "require\\((['\"])(${LIBRARY_REQUIRES})\\1\\)" src/frontend --include='*.nim' 2>/dev/null | grep -cE "${HOST_PATTERN}")"
if [ "${lib_counted}" = "0" ]; then
	ok "and none of them is counted as host access"
else
	bad "${lib_counted} bundled-library require(s) are being counted as host access; the rule has drifted"
fi
echo

# ---------------------------------------------------------------------------
echo "Step 2: no module reaches the host more than its budget"
total=0
budget_total=0
excluded_total=0
web_reachable=0
excluded_files=""
while IFS= read -r file; do
	n="$(count_in "${file}")"
	[ "${n}" = "0" ] && continue
	read -r allowed kind <<<"$(budget_for "${file}")"
	total=$((total + n))
	budget_total=$((budget_total + allowed))
	if [ "${n}" -gt "${allowed}" ]; then
		bad "${file}: ${n} reaches, budget ${allowed} (${kind}) — a new one was added"
		grep -nE "${HOST_PATTERN}" "${file}" | grep -vE "^[0-9]+: *##?" | sed 's/^/        /' | head -12
	elif [ "${n}" -lt "${allowed}" ]; then
		bad "${file}: ${n} reaches, budget ${allowed} (${kind}) — MIGRATED but the budget was not lowered. Lower it in budget_for(), so the work is recorded and cannot be silently undone."
	else
		note "${file}: ${n} (${kind})"
	fi
	case "${kind}" in
	webexcluded)
		excluded_total=$((excluded_total + n))
		excluded_files="${excluded_files} ${file}"
		;;
	*) web_reachable=$((web_reachable + n)) ;;
	esac
done < <(renderer_region)

if [ "${total}" = "${budget_total}" ]; then
	ok "total ${total}, matching the budget exactly"
else
	bad "total ${total} against a budget of ${budget_total}"
fi
echo

# ---------------------------------------------------------------------------
echo "Step 3: every 'webexcluded' module actually refuses a web build"
echo "    Otherwise the classification is a comment. A module marked excluded"
echo "    without the guard would be counted as handled while still compiling"
echo "    into a web bundle -- the same silent-success shape this whole gate"
echo "    exists to catch."
for file in ${excluded_files}; do
	if grep -q "defined(ctWeb)" "${file}" && grep -q "{.error:" "${file}"; then
		ok "$(basename "${file}"): guarded, and the guard names why"
	else
		bad "${file} is marked webexcluded but carries no 'when defined(ctWeb): {.error.}' guard — mark it correctly or add the guard"
	fi
done
echo

if [ "${failures}" -eq 0 ]; then
	echo "RESULT: OK — ${total} host reaches in the desktop build."
	echo "  ${excluded_total} of them are in modules a WEB build cannot compile at all"
	echo "  (guarded and verified above). That is a different fact from ${excluded_total}"
	echo "  having been migrated: the exclusion removed them from one configuration,"
	echo "  it did not remove a call. ${web_reachable} reach the host from a module a"
	echo "  web build DOES compile, and those are the remaining work."
	exit 0
fi
echo "RESULT: FAILED — ${failures} check(s)"
exit 1
