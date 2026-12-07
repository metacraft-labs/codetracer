#!/usr/bin/env bash
#
# front-end-layering.sh — the import boundaries between the three layers of
# CodeTracer's front-end stack.
#
# The rule this enforces is codetracer-pm spec/Architecture/Front-End-Layering.md:
#
#   reusable cores   — the shared editing core and the docking-layout core.
#                      APIs, not configuration. They import the standard
#                      library, admitted third-party libraries and their own
#                      modules. Nothing of CodeTracer's, no ViewModel, no view.
#   ViewModels       — CodeTracer's own. They import the cores and CodeTracer's
#                      shared vocabulary, never a view, never a concrete live
#                      service (a host adapter or an I/O module). That is what
#                      keeps them instantiable headless, with fake time, in
#                      StoryBook and in the IsoNim Editor.
#   views            — Electron/DOM, terminal, GPUI, zgui. They import
#                      anything below them. Nothing below imports them.
#
# WHY DIRECT EDGES ARE ENOUGH
# ---------------------------
# Every module under the three roots is classified, and every rule is about an
# edge. A forbidden module can enter a layer's transitive closure only through
# some edge, and that edge has an importer in a classified layer, so the
# layering of the closure follows from the layering of the edges. The one way
# around that would be an UNCLASSIFIED module that is imported by a layer and
# imports a forbidden one; for the cores that is closed by refusing every
# import outside the core (an unclassified module is a violation by itself),
# and for ViewModels the unclassified modules are `src/common/` and the
# top-level `src/frontend/*.nim` shared types. Their imports of a view are a
# finding (`shared-imports-view`) when the module is reachable from a core, a
# ViewModel or a host through any chain of shared modules; the desktop's own
# top-level modules that no ViewModel reaches import its views freely.
#
# THE EXTRACTOR IS THE SHARED ONE
# -------------------------------
# `nim_imports` (ci/lib/nim-imports.sh) and `normpath` (ci/lib/nim-closure.sh),
# sourced, so every evasion route that library closes (newline-continued
# imports, block comments, `from … import`, `include`, quoted specs) is closed
# here too. A line the extractor refuses to analyse is a finding.
#
# THE BASELINE IS A RATCHET
# -------------------------
# ci/test/front-end-layering.allow lists the violations that existed when the
# gate landed, each with the issue that owns its removal. A violation not in it
# fails the gate. An entry that no longer matches a violation ALSO fails the
# gate, so a fixed violation must be deleted from the list in the same change
# and the list can only shrink.
#
# USAGE
#   bash ci/test/front-end-layering.sh              # the gate
#   bash ci/test/front-end-layering.sh --report     # every violation, baseline ignored
#   bash ci/test/front-end-layering.sh --root=DIR [--allow=FILE]
#
# `--root` exists for ci/test/front-end-layering-test.sh, which plants
# violations in a synthetic tree. It changes what is checked over, not what is
# checked.

set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=ci/lib/nim-imports.sh disable=SC1091
. "${here}/ci/lib/nim-imports.sh"
# shellcheck source=ci/lib/nim-closure.sh disable=SC1091
. "${here}/ci/lib/nim-closure.sh"

ROOT="${here}"
ALLOW=""
REPORT=0
JOBS="${FRONT_END_LAYERING_JOBS:-8}"

while [ $# -gt 0 ]; do
	case "$1" in
	--root=*) ROOT="${1#*=}" ;;
	--allow=*) ALLOW="${1#*=}" ;;
	--report) REPORT=1 ;;
	-h | --help)
		sed -n '2,60p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	*)
		echo "ERROR: unknown argument: $1" >&2
		exit 2
		;;
	esac
	shift
done

ROOT="$(cd "${ROOT}" && pwd)" || exit 2
[ -n "${ALLOW}" ] || ALLOW="${ROOT}/ci/test/front-end-layering.allow"
cd "${ROOT}" || exit 2

# Search roots, as the ViewModel lanes compile (`--path:src/frontend/viewmodel`)
# plus the frontend and src roots config.nims adds.
SEARCH_ROOTS=("src/frontend/viewmodel" "src/frontend" "src" "libs/ct-docking-layout/src" ".")

# ---------------------------------------------------------------------------
# The layer table. ONE function, and every path below the three roots must
# land in exactly one arm.
# ---------------------------------------------------------------------------
# The docking-layout core is the package `libs/ct-docking-layout` (its root
# is on the search roots above); every module of its `src/` is the core.
LAYOUT_CORE_ROOT="libs/ct-docking-layout/src"

# classify PATH — sets REPLY to the layer. A variable rather than output, so
# the per-edge calls below cost no subshell (the gate makes thousands).
classify() {
	local p="$1" base
	case "${p}" in
	*/tests/* | */benchmarks/* | */test_support/* | */property_test/*) REPLY="test" ;;
	src/frontend/viewmodel/editor/*.nim) REPLY=core-editor ;;
	"${LAYOUT_CORE_ROOT}"/*.nim | "${LAYOUT_CORE_ROOT}"/*/*.nim) REPLY=core-layout ;;
	src/frontend/headless_app/*.nim) REPLY=vm ;;
	# Views that happen to live under viewmodel/: the IsoNim web views, the
	# web app shells and the DOM input adapters.
	# `codetracer_ui_components` is the rendered-panes package surface
	# (CodeTracer-UI-Components.md), the view-side twin of the SDK facade.
	src/frontend/viewmodel/views/* | src/frontend/viewmodel/app/isonim_app*.nim | \
		src/frontend/viewmodel/input/dom_*.nim | \
		src/frontend/viewmodel/codetracer_ui_components.nim) REPLY=view ;;
	# Live services: host adapters, concrete backends, plugin processes,
	# transports, and the composition roots that wire them to ViewModels.
	# `platform/` is NOT here: it is the capability INTERFACES a ViewModel
	# holds (outcome, capabilities, process, vcs, …), not their
	# implementations. `codetracer_embed` is the SDK facade, which
	# `sdk-facade-boundary.sh` requires the headless app to import, so it is
	# a ViewModel; its own re-export of a concrete backend is then a finding.
	src/frontend/viewmodel/host/* | \
		src/frontend/viewmodel/plugin_host/plugin_io.nim | \
		src/frontend/viewmodel/plugin_host/host.nim | \
		src/frontend/viewmodel/plugin_host/surface_host.nim | \
		src/frontend/viewmodel/plugin_host/process_link.nim | \
		src/frontend/viewmodel/plugin_host/supervisor.nim | \
		src/frontend/viewmodel/sync/hosted_primary.nim | \
		src/frontend/viewmodel/sync/mirror_session.nim | \
		src/frontend/viewmodel/sync/socket_transport.nim | \
		src/frontend/viewmodel/sync/webview_transport.nim | \
		src/frontend/viewmodel/identity/rs256_verifier.nim | \
		src/frontend/viewmodel/collab/transport/local_socket.nim | \
		src/frontend/viewmodel/collab/transport/webrtc.nim | \
		src/frontend/viewmodel/collab/transport/browser_channel.nim | \
		src/frontend/viewmodel/backend/real_backend.nim | \
		src/frontend/viewmodel/backend/stdio_backend.nim | \
		src/frontend/viewmodel/backend/engine_stall_dump.nim | \
		src/frontend/viewmodel/backend/stderr_capture.nim | \
		src/frontend/viewmodel/headless_session.nim) REPLY=host ;;
	src/frontend/viewmodel/*) REPLY=vm ;;
	src/common/view_vocabulary/*) REPLY=vm ;;
	src/frontend/tui/* | src/frontend/gpui/* | src/frontend/zgui/* | \
		src/frontend/ui/* | src/frontend/index/* | src/frontend/web_core/* | \
		src/frontend/view_vocabulary/* | src/frontend/stories/* | \
		src/frontend/entries/* | src/frontend/styles/*) REPLY=view ;;
	src/frontend/kdom.nim | src/frontend/renderer.nim | src/frontend/ui_js.nim | \
		src/frontend/index.nim | src/frontend/subwindow.nim | \
		src/frontend/vscode.nim | src/frontend/web_main.nim | \
		src/frontend/web_boot.nim | src/frontend/storybook_components.nim | \
		src/frontend/isonim_editor_codetracer.nim) REPLY=view ;;
	*) REPLY=other ;;
	esac
}

# An import that resolves to no file is an external package or the standard
# library. These are the ones that are a view or a live service by name.
external_class() {
	case "$1" in
	isonim/web/* | isonim/dsl/* | isonim_tui | isonim_tui/* | isonim_gpui | \
		isonim_gpui/* | karax | karax/* | kdom | dom | std/dom) REPLY=view ;;
	osproc | std/osproc | net | std/net | asyncnet | std/asyncnet | \
		httpclient | std/httpclient | asynchttpserver | std/asynchttpserver) REPLY=io ;;
	*) REPLY=ext ;;
	esac
}

# What a core may import that is not its own module: the standard library and
# the third-party libraries the editor core already admits
# (src/common/editor_core_admission.nim). Anything else is a violation, which
# is how "no CodeTracer imports" is checked without listing CodeTracer.
core_admits_external() {
	case "$1" in
	std/* | system | regex | pkg/regex) return 0 ;;
	esac
	return 1
}

# resolve SPEC IMPORTER — sets RESOLVED to the repository file SPEC names, or
# to empty for the standard library and other packages. `normpath` (a
# subshell) runs only for a spec with a `.` or `..` component; every other
# candidate is already normal, and the gate resolves thousands of edges.
resolve() {
	local spec="$1" importer="$2" dir cand r
	RESOLVED=""
	case "${spec}" in std/* | pkg/* | system) return ;; esac
	dir="${importer%/*}"
	case "/${spec}/" in
	*/./* | */../*) cand="$(normpath "${dir}/${spec}.nim")" ;;
	*) cand="${dir}/${spec}.nim" ;;
	esac
	if [ -n "${cand}" ] && [ -f "${cand}" ]; then
		RESOLVED="${cand}"
		return
	fi
	case "${spec}" in ./* | ../*) return ;; esac
	for r in "${SEARCH_ROOTS[@]}"; do
		case "/${spec}/" in
		*/./* | */../*) cand="$(normpath "${r}/${spec}.nim")" ;;
		*) if [ "${r}" = "." ]; then cand="${spec}.nim"; else cand="${r}/${spec}.nim"; fi ;;
		esac
		if [ -n "${cand}" ] && [ -f "${cand}" ]; then
			RESOLVED="${cand}"
			return
		fi
	done
}

# ---------------------------------------------------------------------------
# The rules, over one file's imports.
# ---------------------------------------------------------------------------
# note RULE IMPORTER IMPORTED — one finding, one line.
note() { printf '%s %s %s\n' "$1" "$2" "$3"; }

check_file() {
	local importer="$1" spec from target to name
	classify "${importer}"
	from="${REPLY}"
	while IFS= read -r spec; do
		[ -n "${spec}" ] || continue
		resolve "${spec}" "${importer}"
		target="${RESOLVED}"
		if [ -n "${target}" ]; then
			classify "${target}"
			to="${REPLY}"
			name="${target}"
		else
			external_class "${spec}"
			to="${REPLY}"
			name="${spec}"
		fi
		case "${from}" in
		core-*)
			if [ -n "${target}" ]; then
				# A core imports its own modules and nothing else of the
				# repository, so "no CodeTracer imports" needs no list.
				[ "${to}" = "${from}" ] || note core-imports-outside "${importer}" "${name}"
			elif ! core_admits_external "${spec}"; then
				note core-imports-outside "${importer}" "${name}"
			fi
			;;
		vm)
			case "${to}" in
			view) note vm-imports-view "${importer}" "${name}" ;;
			host | io) note vm-imports-live-service "${importer}" "${name}" ;;
			esac
			;;
		host)
			[ "${to}" = view ] && note host-imports-view "${importer}" "${name}"
			;;
		other)
			# Shared CodeTracer modules (src/common, the top-level front-end
			# types) matter only where a ViewModel, host or core reaches
			# them; the desktop's own top-level modules import its views
			# freely. Emitted provisionally, kept after the reachability pass.
			[ "${to}" = view ] && printf '@SV %s %s\n' "${importer}" "${name}"
			[ "${to}" = other ] && printf '@OO %s %s\n' "${importer}" "${target}"
			;;
		esac
		case "${from}:${to}" in
		core-*:other | vm:other | host:other) printf '@USE %s\n' "${target}" ;;
		esac
	done < <(nim_imports "${importer}")
	return 0
}

# ---------------------------------------------------------------------------
# Every subject, in parallel workers. The workers are separate bash processes,
# so they receive the functions and the tables by export.
# ---------------------------------------------------------------------------
nim_imports_open_unanalysable_log
work="$(mktemp -d)"
# The library's trap removes its log; this one replaces it, so remove both.
trap 'rm -rf "${work}" "${IMPORT_UNANALYSABLE_LOG}"' EXIT

mapfile -t files < <(find src/frontend src/common "${LAYOUT_CORE_ROOT}" -name '*.nim' -type f 2>/dev/null | LC_ALL=C sort)
subjects=()
for f in "${files[@]}"; do
	classify "${f}"
	case "${REPLY}" in
	core-* | vm | host | other) subjects+=("${f}") ;;
	esac
done

export -f classify external_class core_admits_external resolve check_file note \
	nim_imports normpath
export LAYOUT_CORE_ROOT IMPORT_UNANALYSABLE_LOG
SEARCH_ROOTS_STR="${SEARCH_ROOTS[*]}"
export SEARCH_ROOTS_STR

violations="${work}/violations.txt"
if [ "${#subjects[@]}" -gt 0 ]; then
	# shellcheck disable=SC2016 # the script is expanded by the worker, not here
	printf '%s\0' "${subjects[@]}" |
		xargs -0 -P "${JOBS}" -n 16 bash -c '
			read -r -a SEARCH_ROOTS <<<"${SEARCH_ROOTS_STR}"
			for f in "$@"; do check_file "$f"; done' _ >"${violations}"
else
	: >"${violations}"
fi

# The reachability pass: the shared modules reached from a ViewModel, host or
# core, through any chain of shared modules, and the views they import.
awk '
	$1 == "@USE" { reach[$2] = 1; queue[++n] = $2; next }
	$1 == "@OO"  { succ[$2] = succ[$2] " " $3; next }
	$1 == "@SV"  { sv[++m] = $2 " " $3; next }
	{ print }
	END {
		for (i = 1; i <= n; i++) {
			k = split(succ[queue[i]], next_, " ")
			for (j = 1; j <= k; j++)
				if (!(next_[j] in reach)) { reach[next_[j]] = 1; queue[++n] = next_[j] }
		}
		for (i = 1; i <= m; i++) {
			split(sv[i], f, " ")
			if (f[1] in reach) print "shared-imports-view " sv[i]
		}
	}' "${violations}" >"${violations}.kept"
mv "${violations}.kept" "${violations}"
LC_ALL=C sort -u -o "${violations}" "${violations}"

failures=0
if [ -s "${IMPORT_UNANALYSABLE_LOG}" ]; then
	echo "VIOLATION import-specs-analysable: the extractor refused these lines"
	sed 's/^/              /' "${IMPORT_UNANALYSABLE_LOG}"
	failures=$((failures + 1))
fi

total="$(wc -l <"${violations}")"
if [ "${REPORT}" -eq 1 ]; then
	cat "${violations}"
	echo "${total} violation(s) over ${#subjects[@]} module(s)" >&2
	exit "$((failures > 0 ? 1 : 0))"
fi

# The baseline: `<rule> <importer> <imported>  # <owner issue>`. Comments and
# blank lines are ignored.
allowed="${work}/allowed.txt"
if [ -f "${ALLOW}" ]; then
	sed -e 's/#.*$//' -e 's/[[:space:]]*$//' -e '/^[[:space:]]*$/d' "${ALLOW}" |
		awk '{print $1" "$2" "$3}' | LC_ALL=C sort -u >"${allowed}"
else
	: >"${allowed}"
fi

new="$(LC_ALL=C comm -23 "${violations}" "${allowed}")"
stale="$(LC_ALL=C comm -13 "${violations}" "${allowed}")"

if [ -n "${new}" ]; then
	echo "VIOLATION layering: imports that cross a layer boundary the wrong way"
	awk '{ print "              " $0 }' <<<"${new}"
	echo "              (rule, importer, imported). See codetracer-pm"
	echo "              spec/Architecture/Front-End-Layering.md for where the code belongs."
	failures=$((failures + 1))
else
	echo "OK  layering: no new import crosses a layer boundary (${#subjects[@]} modules, $(wc -l <"${allowed}") baselined)"
fi

if [ -n "${stale}" ]; then
	echo "VIOLATION baseline-is-current: these baselined violations no longer exist;"
	echo "              delete them from ${ALLOW#"${ROOT}"/}"
	awk '{ print "              " $0 }' <<<"${stale}"
	failures=$((failures + 1))
else
	echo "OK  baseline-is-current: every baselined violation still exists"
fi

# A gate over zero subjects is a gate that checks nothing.
if [ "${#subjects[@]}" -eq 0 ]; then
	echo "VIOLATION subjects-found: no core, ViewModel or host module was classified"
	failures=$((failures + 1))
fi

[ "${failures}" -eq 0 ]
