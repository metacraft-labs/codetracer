#!/usr/bin/env bash
#
# test-lane-files.sh — the single source of truth for WHICH Nim test files each
# test lane runs, and with which compiler flags.
#
# WHY THIS EXISTS
# ---------------
# Every lane used to answer "which files do I run?" inline, and almost all of
# them answered it with a hand-written list of paths in `justfile` or in
# `ci/test/*.sh`. A hand-written list omits silently: the file that nobody
# remembers to add simply never runs, and nothing anywhere says so. Measured on
# this tree before this file existed, 61 test-shaped `.nim` files carrying real
# `suite`/`test` blocks were reached by NO lane at all — every
# `src/ct_test/incremental/test_*.nim`, every
# `src/frontend/viewmodel/tests/unit/test_collab_*.nim`, all five
# `src/common/*_test.nim` (including `trace_index_test.nim`, the M-REC-8
# recording-id identity suite a shipped design decision rests on), and the ten
# `docs/book-isonim/tests/*`.
#
# The immediately preceding milestone is the proof that this is a generator and
# not an accident: it added `upload_wire_format_test.nim` to a lane BY NAME and
# missed `collab_invite_url_test.nim` sitting in the same directory — while
# rewriting a comment that asserted there was "one other `*_test.nim` file in
# that directory" when there were two.
#
# So the rule this file exists to enforce: A LANE DISCOVERS ITS FILES. Every
# lane below that can be expressed as "this directory, this pattern" is
# expressed that way, so a new file in that directory runs on the next CI run
# without anyone editing anything. Where a list genuinely has to stay
# (`m16-release-gate` needs a specific order and a per-file `GLIBC_TUNABLES`;
# `visual-replay-gate` maps each file to a report row), the list stays — and
# `ci/test/test-lane-coverage.sh` then guards it, because that guard reads THIS
# file and fails by name on any test-shaped file no lane claims.
#
# Consuming this file, rather than re-deriving the same globs, is what keeps the
# guard honest: the guard and the lanes cannot disagree about what a lane runs,
# because there is only one answer and it is here.
#
# USAGE
#   source ci/lib/test-lane-files.sh
#   test_lane_ids                    # every lane id, one per line
#   test_lane_files <id>             # the lane's files, sorted, one per line
#   test_lane_file_skip_reason <file> <uname-s> # empty when eligible
#   test_lane_backend <id>           # "c" or "js"
#   test_lane_extra_flags <id>       # extra nim flags (may be empty)
#   test_lane_description <id>       # one-line human description
#   test_lane_recipe <id>            # `just` recipe(s) that own the lane's
#                                    # execution; empty = the runner owns it
#   test_lane_run_library_path <id>  # extra LD_LIBRARY_PATH directories for
#                                    # the run (may be empty)
#
# All paths are repo-relative. Callers must run from the repo root.

# ---------------------------------------------------------------------------
# Shared discovery helpers
# ---------------------------------------------------------------------------

# _tlf_find DIR PATTERN... — every file under DIR matching any -name PATTERN,
# sorted. Sorting is deliberate: a lane's output must not depend on the order
# the filesystem happens to hand back, or a flaky-looking reordering shows up in
# every CI log diff.
_tlf_find() {
	local dir="$1"
	shift
	local expr=()
	local first=1
	local pat
	for pat in "$@"; do
		if [ "${first}" -eq 1 ]; then
			first=0
		else
			expr+=(-o)
		fi
		expr+=(-name "${pat}")
	done
	[ -d "${dir}" ] || return 0
	find "${dir}" -type f \( "${expr[@]}" \) | sort
}

# _tlf_glob DIR PATTERN... — like _tlf_find but ONE level deep, for lanes whose
# subdirectories belong to a different lane.
_tlf_glob() {
	local dir="$1"
	shift
	[ -d "${dir}" ] || return 0
	local pat f
	for pat in "$@"; do
		for f in "${dir}"/${pat}; do
			[ -f "${f}" ] && printf '%s\n' "${f}"
		done
	done | sort -u
}

# _tlf_keep_matching_file PATTERN — filter stdin (a list of paths), keeping only
# files whose CONTENTS match the `grep -E` PATTERN.
#
# Selecting a lane's set by what a file DEPENDS ON rather than by what it is
# NAMED is the stronger rule wherever the dependency is what the lane is about.
# The whole point of this file is that a lane discovers its files; a filename
# convention is a discovery rule that silently stops working the moment someone
# names a file reasonably and differently.
_tlf_keep_matching_file() {
	local pat="$1" f
	while read -r f; do
		[ -n "${f}" ] || continue
		[ -f "${f}" ] || continue
		if grep -qE -- "${pat}" "${f}"; then
			printf '%s\n' "${f}"
		fi
	done
}

# _tlf_reject_matching_file PATTERN — the complement of the above.
_tlf_reject_matching_file() {
	local pat="$1" f
	while read -r f; do
		[ -n "${f}" ] || continue
		[ -f "${f}" ] || continue
		if ! grep -qE -- "${pat}" "${f}"; then
			printf '%s\n' "${f}"
		fi
	done
}

# The standard-library modules that do not compile off the JavaScript target:
# each opens with `when not defined(js):` followed by a `{.fatal.}` or
# `{.error.}` pragma ("Module asyncjs is designed to be used with the
# JavaScript backend", "This module only works on the JavaScript platform").
# A suite that imports one at top level can only be compiled by `nim js`.
# `ci/test/vm-unit-js-only-suites-test.sh` holds this list against the active
# toolchain's stdlib, so a module added there cannot be missing here unnoticed.
_TLF_JS_ONLY_STDLIB_MODULES='asyncjs|dom|jsbigints|jsconsole|jscore|jsfetch|jsffi|jsformdata|jsheaders|jsre'

# The `grep -E` rule over `_tlf_top_level_imports` output that marks a suite
# JS-only. Three spellings, each requiring the name to be the stdlib module
# itself — bare, or `std/` / `js/` prefixed — and not a longer name or a
# project path that happens to end in it (`../helpers/dom`, `jsffi_compat`):
#   import std/asyncjs | import asyncjs | import json, std/jsffi as f
#   import std/[json, asyncjs, options]
#   from std/asyncjs import ...
# The delimiters are spelled out rather than written `\b`, which `grep -E`
# does not guarantee.
_TLF_JS_ONLY_IMPORT_RE="^import[[:space:]]([^[]*[[:space:],])?((std|js)/)?(${_TLF_JS_ONLY_STDLIB_MODULES})([[:space:],]|\$)"
_TLF_JS_ONLY_IMPORT_RE+="|^import[[:space:]](.*[[:space:],])?(std|js)/\\[([^]]*[[:space:],])?(${_TLF_JS_ONLY_STDLIB_MODULES})([[:space:],]|]|\$)"
_TLF_JS_ONLY_IMPORT_RE+="|^from[[:space:]]+((std|js)/)?(${_TLF_JS_ONLY_STDLIB_MODULES})[[:space:]]"

# _tlf_top_level_imports FILE — every column-0 `import` / `from` statement in
# FILE, one per line, comments stripped and continuation lines joined (a
# statement continues while a `[` is open or the line ends in a comma, which
# is how the unit suites wrap long `import ../../sync/[a, b,` lists). Indented
# imports — `when defined(js):` arms — are deliberately not statements of the
# file as a whole: the C backend never sees them.
_tlf_top_level_imports() {
	awk '
		function depth(s,   o, c) { o = gsub(/\[/, "[", s); c = gsub(/\]/, "]", s); return o - c }
		function emit() { gsub(/[[:space:]]+/, " ", stmt); print stmt; open_stmt = 0 }
		{
			line = $0
			sub(/#.*/, "", line)
			if (open_stmt) {
				stmt = stmt " " line
				d += depth(line)
				if (d <= 0 && stmt !~ /,[[:space:]]*$/) emit()
				next
			}
			if (line ~ /^(import|from)[[:space:]]/) {
				stmt = line
				d = depth(line)
				open_stmt = 1
				if (d <= 0 && stmt !~ /,[[:space:]]*$/) emit()
			}
		}
		END { if (open_stmt) emit() }
	' "$1"
}

# _tlf_js_only_suites MODE — filter stdin (a list of paths). MODE `keep` keeps
# the suites that import a JS-only stdlib module at top level; `reject` keeps
# the rest. One predicate for both directions, so the native lane's
# subtraction and the JS lane's addition are the same set by construction.
_tlf_js_only_suites() {
	local mode="$1" f
	while read -r f; do
		[ -n "${f}" ] || continue
		[ -f "${f}" ] || continue
		if grep -qE -- "${_TLF_JS_ONLY_IMPORT_RE}" <<<"$(_tlf_top_level_imports "${f}")"; then
			[ "${mode}" = keep ] && printf '%s\n' "${f}"
		else
			[ "${mode}" = reject ] && printf '%s\n' "${f}"
		fi
	done
	return 0
}

# _TLF_VM_UNIT_JS_NOT_SHIPPED — the `vm-unit` suites whose subject is compiled
# into NO bundle that ships under `nim js`, so `vm-unit-js` does not run them.
#
# The panes' ViewModels run in the WebAssembly core, and what still ships
# under `nim js` is the renderer's shell (`ui_js.nim`, desktop and web, with
# the wasm panes), the main process and `ct host` (`index.nim`), the
# subwindow, the VS Code host and panel, and BlockTracer's Embed SDK bundle
# (`codetracer_embed.nim`). The JS lane tests that, and nothing else: a suite
# whose project imports reach none of those bundles' modules runs on
# `vm-unit` and `vm-unit-wasm` only. `ci/test/vm-unit-js-ships-under-nim-js.sh`
# builds the bundles' module graphs and holds this list against them in both
# directions — a suite listed here whose subject a bundle now compiles, and a
# suite in the lane whose subject none compiles, both fail it.
#
# The shell still compiles almost the whole ViewModel tree (the panes' too),
# which is why the list is short; see that script for the counts.
#
#   agent-harbor views (fleet, pie, link ink, session tabs, results): the GPUI and TUI
#       front-ends draw them; no `nim js` bundle imports them.
#   the sessions bar's setting, fit and inbox group: the Agent Harbor frames
#       read them, and no `nim js` bundle imports them yet.
#   the Agent Harbor Tests and trace-link web views: only StoryBook draws
#       them so far, and it is none of the bundles above.
#   `codetracer_ui_components` (the editor gutter lanes) and the TUI
#       vocabulary generator: native front-ends only.
_TLF_VM_UNIT_JS_NOT_SHIPPED=(
	'/test_agent_harbor_fleet_activity_error\.nim$'
	'/test_agent_harbor_link_ink\.nim$'
	'/test_agent_harbor_pie_sites\.nim$'
	'/test_agent_harbor_session_list_view\.nim$'
	'/test_agent_harbor_tests_view_followups\.nim$'
	'/test_ctf_p2c_process_switcher_vm\.nim$'
	'/test_ctf_p2c_results_followups\.nim$'
	'/test_editor_gutter_lanes\.nim$'
	'/test_editor_vocabulary_laws\.nim$'
	'/test_sessions_bar_fit\.nim$'
	'/test_sessions_bar_inbox_group\.nim$'
	'/test_sessions_bar_setting\.nim$'
)

# _tlf_vm_unit_candidates — the ViewModel unit suites that belong to neither
# the recorder-gated lane nor the collab lane, on EITHER backend. `vm-unit` is
# this minus the JS-only suites, and `vm-unit-js` adds those JS-only suites
# back; see the notes at both lanes.
_tlf_vm_unit_candidates() {
	_tlf_find src/frontend/viewmodel/tests/unit 'test_*.nim' |
		_tlf_reject_matching_file '^[[:space:]]*import[[:space:]]+((\.\./)*recorder_gate|(\.\./)*headless_session)([[:space:],]|$)' |
		_tlf_reject '/test_collab_[a-z0-9_]*\.nim$'
}

# _TLF_NATIVE_RECORDING_IMPORT_RE — a suite that `import`s
# `fixtures/native_recording` (by any relative spelling, alone or in a list).
# That fixture records `codetracer-native-test-programs` under rr and replays it
# through `ct-native-replay`, so the suites that import it run only where rr
# works and that binary has been built. `tui` rejects them and `tui-native`
# keeps them: one pattern for both directions, so the two lanes partition the
# directory by construction. See the `tui-native` lane for why.
_TLF_NATIVE_RECORDING_IMPORT_RE='^[[:space:]]*import[[:space:]]+.*fixtures/native_recording([[:space:],]|$)'

# _TLF_NATIVE_BACKEND_CLI_RE — a `src/tests/cli` suite that REQUIRES the native
# backend: one that checks `findExe("ct-native-replay").len > 0` (a missing
# binary fails it, it never skips), or that reads the
# `"CT_CODETRACER_NATIVE_BACKEND_SIBLING"` checkout. `cli-record` rejects them
# and `cli-record-native` keeps them, so the two lanes partition the directory
# by construction. See the `cli-record-native` lane for why.
_TLF_NATIVE_BACKEND_CLI_RE='findExe\("ct-native-replay"\)\.len > 0|"CT_CODETRACER_NATIVE_BACKEND_SIBLING"'

# _tlf_tui_tier1_candidates — every Tier-1 TUI suite, before the rr split: the
# directories the `tui` lane discovers over. `tui` and `tui-native` both start
# here, so a directory added to one is added to the other.
_tlf_tui_tier1_candidates() {
	# Discovery, one level deep. `real_terminal/` is the Tier-2 lane
	# (`tui-real-terminal`) and needs three sibling `--path`s the Tier-1
	# lanes must not carry: a Tier-1
	# suite that could compile against TermAssert would be one edit away
	# from spawning a pty in the fast lane, and the split is what keeps
	# "asserted in process" and "asserted on a terminal" answerable
	# separately.
	_tlf_glob src/frontend/tui/tests 'test_*.nim'
	# CTUI-3's three layout suites live under `app/tests/` because the
	# milestone names them there, and the placement is load-bearing rather
	# than cosmetic: `tests/test_tui_facade_boundary.nim` walks EVERY
	# `.nim` file under `app/`, so a suite that sat there and reached for
	# `host/` or `std/posix` would redden that guard. That is exactly the
	# rule CTUI-3 asks for — SIGWINCH belongs to `host/resize.nim`, and the
	# Tier-1 reflow suite must therefore go through `h.resize` instead.
	# Same Tier-1 flags as the directory above; still no TermAssert.
	_tlf_glob src/frontend/tui/app/tests 'test_*.nim'
	# CTUI-12's launcher-routing suite. It lives at
	# `src/tests/launcher/` because the milestone names it there, and the
	# placement is right for what it is: it drives the `ct` LAUNCHER — a
	# binary from a sibling repository — over component bundles this
	# repository's packaging scripts assemble, so it belongs to neither
	# `app/` (which may not spawn a process) nor `tests/real_terminal/`
	# (it needs no pty). Tier-1 flags are harmless to it: it links no
	# grammar archive and imports no `isonim_tui`.
	_tlf_glob src/tests/launcher 'test_*.nim'
	# Unified syntax highlighting core suites (headless, linking the vendored
	# Tree-sitter grammar archive that this lane provisions).
	_tlf_glob src/frontend/viewmodel/syntax/tests 'test_*.nim'
}

# _tlf_reject PATTERN... — filter stdin, dropping any line matching any of the
# given `grep -E` patterns. Every call site must say WHY each pattern is there;
# an unexplained exclusion is the defect this whole file is about.
_tlf_reject() {
	local pat
	local out
	out="$(cat)"
	for pat in "$@"; do
		out="$(printf '%s\n' "${out}" | grep -Ev -- "${pat}" || true)"
	done
	printf '%s\n' "${out}" | grep -v '^$' || true
}

# ---------------------------------------------------------------------------
# The lanes
# ---------------------------------------------------------------------------

# Every lane id. Order is cheap pure-Nim units first, toolchain- and
# sibling-dependent lanes last.
#
# THIS IS THE COVERAGE QUESTION'S LIST, NOT A LIST OF RUNNER INVOCATIONS. Every
# lane here answers "which files does this lane claim?", and
# `ci/test/test-lane-coverage.sh` reads all of them. Only the lanes whose
# `test_lane_recipe` is EMPTY can also be run as
# `bash ci/lib/run-nim-test-lane.sh <id>`; the runner refuses the rest by name,
# because their execution lives in a `just` recipe that does something the
# generic loop cannot. A full local sweep therefore runs each lane through its
# `just` recipe (`just test-lanes` prints the recipe-owned ones' recipes), not
# through the runner.
test_lane_ids() {
	cat <<'EOF'
common-units
ct-cli-units
ct-trace-units
mcr-enrichment-units
online-sharing-live
identity-device-grant-live
extensions-marketplace-live
host-instantiations
renderer-electron
renderer-web
renderer-dom
renderer-chromium
main-process
frontend-native-units
frontend-js
vm-unit
docking-layout
vm-unit-js
vm-unit-wasm
plugin-tls
plugin-host-wasm
vm-collab-units
vm-collab-integration
vm-native
vm-js
vm-gui-headless
no-sidecar-manifests
cli-record
cli-record-native
ct-test-incremental
ct-test-incremental-e2e
ct-test-certificates
vm-recorder-gated
m16-release-gate
cs-m8d-nix-completion
cs-m8d-package-completion
ct-providers
visual-replay-gate
agentic-headless
agent-api-contract
bpf
book-isonim
tui
tui-native
tui-real-terminal
tui-real-emulators
gpui-shell
gpui-native
zgui
agent-harbor-gpui-captures
ui-selection
ct-host-admission
ct-host-manifest
screen-oracle
scenario-stages
scenario-bindings
scenario-term-bindings
EOF
}

test_lane_description() {
	case "$1" in
	common-units) echo "src/common unit suites (recording ids, paths, wire format)" ;;
	ct-cli-units) echo "ct CLI unit suites outside src/ct/trace (launch, sourcemap, zip)" ;;
	ct-trace-units) echo "ct trace-layer unit suites" ;;
	mcr-enrichment-units) echo "ct upload / MCR-enrichment unit suites" ;;
	online-sharing-live) echo "live sharing round-trip (compile-checked only, never executed)" ;;
	identity-device-grant-live) echo "live OIDC device-grant probe (compile-checked only; it needs a running issuer AND a browser)" ;;
	extensions-marketplace-live) echo "live Extensions Marketplace E2E suite (compile-checked only in CI; spawns local IsoNim marketplace binary when run)" ;;
	host-instantiations) echo "JS-backend modules no other lane compiles: the facade's host instantiations and platform_host's Electron arm (compile-checked only)" ;;
	renderer-electron) echo "the renderer entry points, BROWSER target, Electron arm (compile-checked only)" ;;
	renderer-web) echo "the renderer entry point, BROWSER target, -d:ctWeb arm (compile-checked only)" ;;
	renderer-dom) echo "renderer suites on the BROWSER target, run under node over jsdom" ;;
	renderer-chromium) echo "BROWSER-target suites run in a real page in headless Chromium, keys from its input pipeline" ;;
	main-process) echo "Electron main-process suites, the server_index build's defines, run under node" ;;
	frontend-native-units) echo "src/frontend/tests suites that compile with the C backend" ;;
	frontend-js) echo "src/frontend/tests suites that must run under node" ;;
	vm-unit) echo "ViewModel unit suites under src/frontend/viewmodel/tests/unit" ;;
	docking-layout) echo "the docking-layout package's own suites (libs/ct-docking-layout/tests), compiled with nothing of CodeTracer's on the path" ;;
	vm-unit-js) echo "the same ViewModel unit suites, JS backend via node" ;;
	vm-unit-wasm) echo "the same ViewModel unit suites, WASM backend (nim c --cpu:wasm32 via Emscripten) under node" ;;
	plugin-tls) echo "plugins' and the Agent Harbor source's TLS connections against real TLS servers (needs -d:ssl and openssl)" ;;
	plugin-host-wasm) echo "WebAssembly plugins in one real ct-plugin-host (needs just build-plugin-host and emcc)" ;;
	vm-collab-units) echo "collaboration ViewModel unit suites" ;;
	vm-collab-integration) echo "collaboration integration + soak suites" ;;
	vm-native) echo "GUI ViewModel headless suites, native (C) backend" ;;
	vm-js) echo "GUI ViewModel headless suites, JS backend via node" ;;
	vm-gui-headless) echo "GUI suites needing headless_session / stdio_backend" ;;
	no-sidecar-manifests) echo "RS-M12 sidecar retirement, real recording per language" ;;
	cli-record) echo "ct record CLI dispatch suites" ;;
	cli-record-native) echo "ct record CLI suites that need the native backend (the codetracer-native-backend checkout, ct-native-replay, rr; run by the rr CI job)" ;;
	ct-test-incremental) echo "ct-test incremental engine suites" ;;
	ct-test-incremental-e2e) echo "ct-test --incremental live-recorder e2e" ;;
	ct-test-certificates) echo "ct-test test-certificate issuance, verification and conformance vectors" ;;
	vm-recorder-gated) echo "recorder-gated column/formatted-view/statement-step suites" ;;
	m16-release-gate) echo "M16 ct-test release gate" ;;
	cs-m8d-nix-completion) echo "ct from its Nix package, installed into a scratch profile, completes in fresh bash, zsh and fish" ;;
	cs-m8d-package-completion) echo "ct from its .deb and .rpm, unpacked into a scratch root, completes in fresh bash, zsh and fish" ;;
	ct-providers) echo "cross-language ct-test provider suites" ;;
	visual-replay-gate) echo "visual-replay regression gate (codetracer-side files)" ;;
	agentic-headless) echo "agentic CodeTracer headless matrix" ;;
	agent-api-contract) echo "agent session API contract" ;;
	bpf) echo "BPF monitor unit / native / integration suites" ;;
	book-isonim) echo "docs/book-isonim SSG suites" ;;
	tui) echo "CodeTracer TUI Tier-1 suites (isonim-tui harness, no terminal)" ;;
	tui-native) echo "CodeTracer TUI Tier-1 suites over an rr recording of a native program (need rr, ct-native-replay and codetracer-native-test-programs; run by the rr CI job)" ;;
	tui-real-terminal) echo "CodeTracer TUI Tier-2 suites (TermAssert: real pty + libvterm)" ;;
	tui-real-emulators) echo "CodeTracer TUI in REAL terminal emulators (kitty, xterm, Ghostty, Alacritty on Xvfb; foot on GuiAssert's headless sway; tmux in kitty): personas captured and compared, the profile, the glyph test card read by OCR and pixels, OSC 52 against the profile" ;;
	gpui-shell) echo "PLAT-20 GPUI shell: the dock projection against gpui-kit's own fixtures, and the shell/leaf split through the real isonim-gpui shim" ;;
	gpui-native) echo "GPUI suites over an rr recording of a native program (need rr, ct-native-replay, codetracer-native-test-programs and build/bin/codetracer-gpui; run by the rr CI job)" ;;
	agent-harbor-gpui-captures) echo "CTF-P1b and CTF-P1c: the GPUI window captures of the Agent Harbor stories, and of the playback stories at each named moment, against the committed web layout records (just ctf-p1b-gpui-captures takes both sets of captures on headless sway first)" ;;
	zgui) echo "The zgui front-end (codetracer-zgui) headless on zgui's own platform: the vocabulary binding against the web binding, and the built binary on the calc recording (just test-zgui builds the binary and the isonim-zgui shim, and puts the shim on the library path)" ;;
	ui-selection) echo 'PLAT-1 --ui front-end selection, end to end: the real launcher, the real ct, the real TUI and a real ct host server' ;;
	ct-host-admission) echo 'ct host admission, session isolation and lifetime, end to end: the real ct host refuses a client without its session secret or from a foreign origin, gives every client its own replay and session, and leaves no process behind when it is signalled or killed; and it refuses a trace container it cannot read with one error line naming the reason' ;;
	ct-host-manifest) echo 'ct host --manifest slice selection, end to end: the real ct host opens the mcr_slices slice the replay start (or CODETRACER_START_SLICE_KEY) names, refuses one it does not list' ;;
	scenario-stages) echo "the scenario pack's stage tool: what a stage decides without a product build (which fixture-cache entries are whole)" ;;
	scenario-bindings) echo "the scenario pack's GPUI binding: what it reads off committed frames of the window, through the real OCR engine (a code-face digit by its outlines)" ;;
	scenario-term-bindings) echo "the scenario pack's editor bindings (Neovim, Emacs): what they read off an editor's screen and how they spell its keys and commands" ;;
	screen-oracle) echo "PLAT-39 unprivileged screen oracle: the committed record's gate, and the live pixel suite over the six Electron captures (just plat35-capture-electron) and the two GPUI window frames (the plat37-capture recipe, a compositor lane no workflow runs)" ;;
	*)
		echo "unknown lane '$1'" >&2
		return 1
		;;
	esac
}

# test_lane_recipe ID — the space-separated `just` recipe(s) that OWN this
# lane's execution, or nothing when `ci/lib/run-nim-test-lane.sh` does.
#
# A non-empty answer means the lane's files are listed here for the COVERAGE
# question only. The runner exits 2 on such a lane and prints the recipe,
# because running these files through the generic loop is not the lane. Five
# of them were measured red under the runner for reasons that are artefacts of
# the runner, not of the product — 3 + 1 + 4 + 10 failures over `frontend-js`,
# `m16-release-gate`, `bpf` and `book-isonim`, and a mis-scored
# `vm-recorder-gated`, at codetracer `661744f2c`. The rest are run by their
# recipe and by nothing else, so the recipe, not the runner, is what the lane
# means. Each arm says what the recipe does.
#
# The marker concedes that these lanes have two definitions — the file list
# here and the loop in the recipe — which can drift. Some recipes read their
# set back from `test_lane_files`, and those cannot. For the ones that
# enumerate their own files, `test-lane-coverage.sh`'s existence check catches
# a path that no longer exists, but nothing checks that the two lists agree. And
# `ci/test/recipe-owned-lanes-test.sh` keeps the marker itself honest: every
# lane is run through the runner by some recipe XOR named here, and every
# recipe named here exists.
#
# The default arm prints nothing, so an unknown id gets whatever the other
# lookups do with it (`test_lane_description` fails it by name).
test_lane_recipe() {
	case "$1" in
	frontend-js)
		# Compiles each file with `-d:chronicles_enabled=off -d:ctRenderer
		# -d:ctInExtension`, and runs several under node with
		# `globalThis.window = globalThis` aliased first (`types.nim` installs
		# a `window.data` hook at import). The lane carries neither; under the
		# runner three files die on `undeclared identifier: 'data'`.
		echo "test-frontend-js"
		;;
	no-sidecar-manifests)
		# Depends on `vm-test-prereqs` and records with six real recorder
		# siblings; a sibling that is not checked out is a `MISSING-RECORDER
		# SKIP:` the suite's own zero-test guard scores.
		echo "test-no-sidecar-manifests"
		;;
	vm-recorder-gated)
		# Builds the JS recorder sibling and replay-server first, sources
		# `scripts/detect-siblings.sh`, and classifies an all-`MISSING-RECORDER
		# SKIP:` file as SKIPPED. The runner scores the same output DID NOT RUN
		# (9 of its 14 "failures" at `661744f2c`).
		echo "test-vm-recorder-gated"
		;;
	m16-release-gate)
		# `ci/test/m16-release-gate.sh` runs these in a fixed order, under a
		# per-file `GLIBC_TUNABLES`, gates two behind CT_M16_HEAVY, and only
		# COMPILES `ct_test.nim` — it is the `ct-test` CLI later suites use,
		# not a suite. The runner executes it and scores its usage text.
		echo "test-m16-release-gate"
		;;
	cs-m8d-nix-completion)
		# ci/test/e2e-cs-m8d-nix-installed-tool-completes.sh installs ct's Nix
		# package into a scratch profile and runs the suite against it
		# (CT_NIX_PROFILE). Without the profile there is nothing to complete.
		echo "test-nix-installed-ct-completes"
		;;
	cs-m8d-package-completion)
		# ci/test/cs-m8d-packages-carry-completion-files.sh builds (or is
		# given) the AppImage, .deb and .rpm, unpacks each into a scratch root
		# and runs the suite once per package (CT_PACKAGE_ROOT,
		# CT_PACKAGE_ZSH_DIR, CT_PACKAGE_BIN).
		echo "test-packages-carry-completion-files"
		;;
	ct-providers)
		# `ci/test/ct-providers.sh` builds the native/js/ruby recorder siblings
		# in their own dev shells and needs the C/C++ provider toolchains
		# (gtest, catch2, cmake, CT_TEST_C{C,XX}) the dev shell supplies.
		echo "test-ct-providers"
		;;
	visual-replay-gate)
		# `ci/test/visual-replay-gate.sh` checks the codetracer-visual-replay
		# and native-backend siblings, the private cargo environment and the
		# Playwright specs, runs the sibling's own suites, and maps each file
		# to a row of the published gate report.
		echo "test-visual-replay-gate"
		;;
	plugin-host-wasm)
		# Builds `ct-plugin-host` first (`build-plugin-host`, a Rust engine)
		# and hands it to the suite as `$CT_PLUGIN_HOST_BIN`, which the generic
		# loop has no step for. The CI workflow `plugin-host-wasm.yml` runs
		# the same compile with the host it built.
		echo "test-plugin-host-wasm"
		;;
	agentic-headless)
		# `scripts/test-codetracer-agentic-headless.sh matrix` interleaves
		# these with Agent Harbor's own contract E2E tests.
		echo "test-codetracer-agentic-headless-matrix"
		;;
	bpf)
		# Four recipes, one per file: `-d:ssl -d:useOpenssl3 --mm:refc`,
		# `--passL:-lbpf -lelf -lz` against a built libbpf, BPF objects from
		# `just build-bpf-programs` and capabilities from `just
		# developer-setup`. None of that fits a data row.
		echo "test-bpf"
		;;
	book-isonim)
		# Needs the `isonim-docs` sibling's framework on the path (the book's
		# nimble requires ../../../isonim-docs) and runs the book's own
		# Justfile; under the runner every file is a COMPILE ERROR.
		echo "test-book-isonim"
		;;
	tui-real-emulators)
		# Terminal-Adaptation §13.4. `ci/test/tui-real-emulators.sh` provides
		# the emulators from the pinned nixpkgs, builds nothing of its own,
		# and compiles and runs the suite in GuiAssert's dev shell, which
		# declares the headless sway, grim, its Wayland helpers, Xvfb and
		# tesseract; under the runner the suite would find none of them. An
		# emulator that cannot run is a counted `MISSING-PREREQ SKIP:`.
		echo "test-tui-real-emulators"
		;;
	screen-oracle)
		# PLAT-39. `test_plat39_record.nim` is the portable gate
		# (`plat39-record-gate`); `test_screen_oracle.nim` reads gitignored
		# captures, needs `--path:../GuiAssert/src` and tesseract, and is
		# scored against the milestone's case floor by
		# `ci/test/editor-model-case-floor.sh PLAT-39` (`plat39-case-floor`).
		# The pane-census regression needs no captured frames and has its own
		# recipe, because delegation here bypasses the generic file runner.
		echo "plat39-record-gate test-pane-census plat39-case-floor"
		;;
	scenario-stages)
		# `ci/test/scenarios.sh stage-test` compiles each against the stage
		# tool's own modules beside it, which is also how every scenario lane
		# runs them first; the runner has no such path.
		echo "scenario-stage-test"
		;;
	scenario-bindings)
		# `ci/test/scenarios.sh gui-binding-test` compiles each against the
		# GPUI binding's own modules and GuiAssert / DemoVideoScript-GuiAssert
		# beside them, and they need `tesseract`; the runner has no such path.
		echo "scenario-gui-binding-test"
		;;
	scenario-term-bindings)
		# `ci/test/scenarios.sh term-binding-test` compiles each against the
		# terminal binding's modules and TermAssert / DemoVideoScript-TermAssert
		# beside them; the runner has no such path.
		echo "scenario-term-binding-test"
		;;
	*) ;;
	esac
}

# test_lane_backend ID — "c" (compile a binary and run it), "js" (compile with
# `nim js -d:nodejs` and run under node), "js-browser", "js-dom",
# "js-chromium", or "wasm".
#
# `js-chromium` is `js-browser`'s compile RUN in a real page in headless
# Chromium (`src/frontend/tests/chromium-run.mjs`), for suites whose claim is
# about what a BROWSER does — focus, trusted key events and the browser's own
# default actions, `showModal()` and the inert page — none of which jsdom has.
# The page asks the runner for keys (`window.ctPress`), and Playwright delivers
# them through Chromium's input pipeline. Needs `node_modules/playwright` and
# Playwright's Chromium (`PLAYWRIGHT_BROWSERS_PATH`), which the dev shell
# provides; the runner fails rather than skipping without them.
#
# `js-dom` is `js-browser`'s compile RUN under node over jsdom
# (`src/frontend/tests/jsdom-run.mjs`): for suites whose subject is a renderer
# module that needs the browser's DOM bindings, and whose property can be
# observed without a real browser. It needs the checkout's `node_modules/jsdom`.
#
# `js-browser` EXISTS BECAUSE `-d:nodejs` IS NOT A NEUTRAL FLAG. The `js`
# backend above passes it, and must: without it `std/exitprocs
# .setProgramResult` is undeclared on the JS target, `std/unittest` substitutes
# a no-op, and node exits 0 even when a case fails (`vm-js-lane-test.sh` proves
# that against the real toolchain rather than asserting it).
#
# The renderer needs the BROWSER bindings: `std/dom` imports the page's
# document there, but allocates a dummy document under `-d:nodejs`. Earlier
# renderer code also failed to compile under the define, through a qualified
# `dom.createElementNS` call. Removing the obsolete SVG helper in 58172d6af
# removed that incidental compile error, not the runtime binding difference.
# `renderer-browser-build.sh` checks document identity with the lane flags and
# a node-targeted negative control, rather than requiring that error to persist.
#
# The resolution is a third backend rather than an exception inside the second.
# `js-browser` is `nim js` with no `-d:nodejs`, and it is ALWAYS compile-only —
# see run-nim-test-lane.sh, which forces that rather than trusting a caller to
# pass `--compile-only`. There is nothing to run: a browser bundle needs a
# browser, and running it under node would either crash on `document` or, worse,
# appear to pass while executing none of it.
#
# `wasm` (PLAT-17) IS THE C BACKEND AIMED AT A DIFFERENT MACHINE, and that is
# the sentence to keep: `nim c --cpu:wasm32 --os:linux` with `emcc` as the C
# compiler and linker. It is a separate backend id rather than a `c` lane with
# extra flags for one reason and it is the same reason `js-browser` is separate
# — the RUN differs. A `c` lane executes its artifact; this one hands a `.js`
# loader to node, which instantiates the `.wasm` beside it. Folding that into
# the `c` branch would mean the runner deciding how to execute a lane by
# inspecting its flags, and the flags are data.
#
# It is deliberately NOT compile-only. §2.1.3 of
# codetracer-specs/Architecture/Uniform-WASM-Core.md says the verification for
# a WASM core is "run the existing suites on the third backend and require the
# same results"; a compile-only wasm lane would establish that the core BUILDS,
# which is the half that was never in doubt.
test_lane_backend() {
	case "$1" in
	frontend-js | vm-js | vm-unit-js | host-instantiations | main-process) echo "js" ;;
	renderer-electron | renderer-web) echo "js-browser" ;;
	renderer-dom) echo "js-dom" ;;
	renderer-chromium) echo "js-chromium" ;;
	vm-unit-wasm) echo "wasm" ;;
	*) echo "c" ;;
	esac
}

# test_lane_is_compile_only ID — whether this lane's files are NEVER executed.
#
# The runner already forces this for `js-browser` and says why in as many
# words: compile-only "BY CONSTRUCTION, not by the caller remembering a flag",
# so that "`just`, CI and a developer typing the command by hand cannot
# disagree". That reasoning is not specific to browsers, and until 2026-09-30
# the two lanes below were compile-only only because their `just` recipes
# passed `--compile-only`. A bare `run-nim-test-lane.sh <lane>` ran them.
#
# Measured at codetracer `26b6c2fd4`: `bash ci/lib/run-nim-test-lane.sh
# identity-device-grant-live` compiled the probe, RAN it with no arguments,
# got exit 2 and its usage text, and reported `0 file(s) passed, 1 failed`.
# `online-sharing-live` had the same hole and a worse consequence — its suite
# performs a live upload/download/delete round trip against the sharing
# service, so running it by accident is a write to production.
#
# So the property lives with the lane, as data, and the caller's flag can only
# ADD compile-only, never remove it.
test_lane_is_compile_only() {
	case "$1" in
	online-sharing-live | identity-device-grant-live | extensions-marketplace-live) echo 1 ;;
	*) echo 0 ;;
	esac
}

# test_lane_parallel_safe ID — 1 when ci/lib/run-nim-test-lane.sh may run the
# lane's files several at a time (ci/lib/job-pool.sh sizes the pool), else 0.
#
# The two ViewModel unit lanes compile ~270 files each, one at a time, and no
# longer fit their CI jobs (run 45590873552: 70 minutes for the WASM lane
# alone). Their files keep their state per file: a nimcache, CODETRACER_HOME,
# the XDG roots and the user-state sandbox layers are the lane's per file, and
# a fixed temporary name in a suite is that suite's own. The one directory they
# share, the plugin fixtures' build scratch (`CT_PLUGIN_TEST_SCRATCH`), is
# given per file by the runner when it runs files in parallel.
#
# Every other lane stays serial until someone has made the same check for it:
# a lane that spawns a browser, a terminal or a recorder can collide on things
# the runner does not isolate.
test_lane_parallel_safe() {
	case "$1" in
	vm-unit | vm-unit-wasm) echo 1 ;;
	*) echo 0 ;;
	esac
}

# test_lane_is_batched ID — "1" when the runner compiles the lane's files in
# BATCHES: the files of one directory (within the shard being run) become one
# program, so the module graph they share is analysed by Nim's front end once
# per batch instead of once per file. "0" otherwise.
#
# WHY. A TUI test file cost 1.5 to 6 minutes, nearly all of it the front end
# (semantic analysis and code generation of the whole TUI/ViewModel/isonim
# graph), and a shared nimcache did not help: it saves the C compile, which is
# not the cost — 3386 s against 3434 s on shard 3/8, both caches cold
# (codetracer-pm issues/2026-11-17-tui-nim-test-files-each-recompile-the-whole-
# module-graph.md). The governing expectation is CodeTracer-TUI.md §7.1.6a: a
# Tier-1 or Tier-2 file costs seconds of compilation beyond its own code.
#
# What a batch keeps from the one-program-per-file path, and how, is in
# `src/frontend/test_support/lane_batch.nim` (the per-file roots, the
# per-file verdict and `programResult`) and in the runner's `lane_run_batch`
# (the known-failure ledger per file; a batch that does not compile is
# compiled again one file at a time, and the files a batch that ended inside
# a file never reached are compiled as a new batch). A file that must be its
# own program says why through `test_lane_file_own_process_reason` below. `CT_LANE_BATCH=0` switches
# batching off for one run, e.g. to attribute a user-state write to a file.
#
# Only for the native C backend: the runner ignores this on the others.
# `ci/test/nim-test-lane-batch-test.sh` holds the property to account.
test_lane_is_batched() {
	case "$1" in
	tui | tui-native | tui-real-terminal) echo 1 ;;
	*) echo 0 ;;
	esac
}

# test_lane_file_own_process_reason FILE — why FILE cannot share a batch
# program with other files (one line), or nothing when it can.
#
# Detected from the file rather than listed, so a new suite that needs its own
# program cannot be batched by somebody forgetting to list it. The reasons are
# the things that differ when the PROGRAM is not the file:
#
#   * it reads its own command line or executable (`paramStr`, `paramCount`,
#     `commandLineParams`, `getAppFilename`): such suites re-execute
#     themselves as a helper (`test_stdio_diagnostics.nim` serves DAP when
#     started with `dap-server`) or locate files beside their binary;
#   * it reads its own compilation (`std/compilesettings`, `querySetting`):
#     `test_editor_front_end_observed.nim` rebuilds itself from the parent's
#     command line and asserts that the main module is itself;
#   * it ends the process (a bare `quit(…)` / `quit QuitFailure`, not a
#     method of that name such as a session's `sess.quit()`, and not in a
#     file that declares its own `quit`): every file after it would not run.
#     A `quit` this misses is still caught at run time: the batch ends inside
#     that file, and the files it never reached are compiled as a new batch;
#   * it carries a per-file configuration (`<file>.nims`, `<file>.nim.cfg`),
#     which only applies when it is the main module;
#   * a directory between it and the repository root holds a `nim.cfg`: the
#     batch program carries the directories' `config.nims` files over, not
#     their `nim.cfg`, so such a file would compile under other settings;
#   * it branches on `isMainModule`, which a file imported into a batch
#     program is not: its cases would compile away;
#   * it says so: a line `## ct-lane: own-process — <reason>` in the file, for
#     a reason no pattern can see.
#
# A match inside a comment errs towards a program of its own, which costs time
# and never correctness.
test_lane_file_own_process_reason() {
	local file="$1" base="${1%.nim}" declared d cfg=""
	declared="$(grep -m1 -oE '^##[[:space:]]*ct-lane:[[:space:]]*own-process.*' "${file}" 2>/dev/null)"
	d="$(dirname "${file}")"
	while [ -n "${d}" ] && [ "${d}" != "." ] && [ "${d}" != "/" ]; do
		if [ -e "${d}/nim.cfg" ]; then
			cfg="${d}/nim.cfg"
			break
		fi
		d="$(dirname "${d}")"
	done
	if [ -n "${declared}" ]; then
		printf '%s\n' "declared: ${declared#*own-process}"
	elif [ -e "${base}.nims" ] || [ -e "${base}.nim.cfg" ]; then
		echo "has a per-file configuration"
	elif [ -n "${cfg}" ]; then
		echo "its directory chain has a nim.cfg (${cfg}), which a batch does not carry over"
	elif grep -qE '\b(paramStr|paramCount|commandLineParams|getAppFilename|getAppDir)\b' "${file}" 2>/dev/null; then
		echo "reads its own command line or executable"
	elif grep -qE '\b(querySetting|querySettingSeq)\b|compilesettings' "${file}" 2>/dev/null; then
		echo "reads its own compilation settings"
	elif grep -qE '\bisMainModule\b' "${file}" 2>/dev/null; then
		echo "runs only as the main module (isMainModule)"
	elif ! grep -qE '\b(proc|func|template|method)[[:space:]]+quit\b' "${file}" 2>/dev/null &&
		grep -vE '^[[:space:]]*#' "${file}" 2>/dev/null |
		grep -qE '(^|[^.[:alnum:]_])quit([[:space:]]*\(|[[:space:]]+(Quit|[0-9]))'; then
		echo "ends the process (quit)"
	fi
	return 0
}

# test_lane_parity_partner ID — the lane that deliberately compiles the SAME
# files on the other backend, or empty.
#
# Two lanes on different backends sharing a file is normally a defect: one of
# them is feeding the compiler something that cannot build, and because
# coverage is a union nothing notices. That is what happened to
# `stop_command_test.nim` -- claimed by `frontend-js` AND by
# `frontend-native-units`, dying on `nim c` with "Module jsFFI is designed to
# be used with the JavaScript backend" on every run, while counting as
# covered. Eight files were in that state.
#
# But it is not ALWAYS a defect. Two pairs below exist precisely to compile
# one suite twice and compare: that is the parity they test. So the exception
# is DECLARED here, per lane pair, rather than inferred -- and declared as a
# pair of lanes, not as a list of files. The rot mode this is guarding against
# is per-file drift (a file joins one lane, nobody edits the other's list);
# lane pairs are four lines and change about once a year.
#
# `ci/test/test-lane-coverage.sh` Check C reads this. Adding a lane pair here
# switches that check off for those two lanes, so it needs the same
# justification these two have: the suites must genuinely build on both.
test_lane_parity_partner() {
	case "$1" in
	vm-js) echo "vm-native" ;;
	vm-native) echo "vm-js" ;;
	vm-unit-js) echo "vm-unit" ;;
	vm-unit) echo "vm-unit-js" ;;
	# The WASM lane recompiles `vm-unit`'s suites on a third backend on
	# purpose (PLAT-17: "run the existing suites on the third backend"), so a
	# suite it shares with `vm-unit` is a parity pair, not a clash. Without
	# this line every `vm-unit` suite `vm-unit-js` excludes would read as
	# claimed by two different backends.
	vm-unit-wasm) echo "vm-unit" ;;
	*) echo "" ;;
	esac
}

# test_lane_run_library_path ID — directories the lane's suites need on
# `LD_LIBRARY_PATH` when they RUN (never when they compile), ahead of the
# inherited value; empty for most lanes.
#
# The three lanes below hold suites that load isonim-gpui's shim INSIDE the
# test process: they import `isonim_gpui/bindings`, whose procs are
# `{.dynlib.}`, so the program loads `libgpui_nim_shim.so` when it starts. A
# shim built with `--features gpui-backend` (the one README.md and
# AGENTS.md build) links `libxcb`, `libxkbcommon` and the rest of the window
# stack. The dev shell exports those directories as
# CODETRACER_GPUI_RUNTIME_LIB_PATH and keeps them off LD_LIBRARY_PATH on
# purpose, so that only the processes that need them see them
# (`nix/shells/ci-base.nix`, "PLAT-37 — THE GPUI RUNTIME LIBRARY PATH").
# Without them each such suite exits 1 before its first case, on NixOS, with
# `could not load: …/libgpui_nim_shim.so`. Measured 2026-10-26 inside
# `repro exec .`:
#
#   gpui-shell             11 suites (`test_gpui_shell_split`,
#                          `test_gpui_editing_surface`, …), and
#                          `test_gpui_handshake_bound`, which starts
#                          `codetracer-gpui` with the inherited environment
#   tui                    `test_cross_renderer_panes`, `test_plat42_laws`,
#                          `test_editor_front_end_observed`,
#                          `test_plat44_both_arms_write`
#   vm-collab-integration  `test_collab_m8_cross_frontend`
#
# The suites that start `codetracer-gpui` with an environment of their own
# add the same directories for the child themselves
# (`src/frontend/gpui/tests/gpui_child_env.nim`). The variable is not set on
# macOS, so there the answer is empty and the run is unchanged.
test_lane_run_library_path() {
	case "$1" in
	gpui-shell | gpui-native | tui | tui-native | vm-collab-integration)
		echo "${CODETRACER_GPUI_RUNTIME_LIB_PATH:-}"
		;;
	plugin-tls)
		# std/openssl loads libssl/libcrypto with dlopen; the dev shell's
		# OpenSSL is on CT_LD_LIBRARY_PATH, not on the loader's default path.
		echo "${CT_LD_LIBRARY_PATH:-}"
		;;
	*) echo "" ;;
	esac
}

# test_lane_extra_flags ID — extra `nim` flags the lane's files need. Each
# non-empty answer must say what breaks without it.
test_lane_extra_flags() {
	case "$1" in
	mcr-enrichment-units | online-sharing-live)
		# api_client.nim pulls in std/net's `newContext`, which does not
		# compile without an SSL backend selected. Nothing here opens a TLS
		# connection; the define is a link-time requirement only.
		echo "-d:ssl -d:useOpenssl3"
		;;
	plugin-tls)
		# The suite opens real TLS connections through `plugin_io.connectTcp`;
		# without an SSL backend its TLS arm answers `ioUnsupported`.
		echo "--path:src/frontend/viewmodel -d:ssl -d:useOpenssl3"
		;;
	plugin-host-wasm)
		# The suite imports `plugin_host/supervisor` by that path, as the
		# other plugin suites do through the lane's viewmodel root.
		echo "--path:src/frontend/viewmodel"
		;;
	identity-device-grant-live)
		# Same define, a DIFFERENT reason, and the difference matters: this
		# lane's file really does open a TLS connection — `identity/
		# http_transport.nim` builds an `SslContext` around a CA bundle and
		# talks to a live issuer. Without `-d:ssl` that context type does not
		# exist and the probe does not compile.
		echo "-d:ssl -d:useOpenssl3"
		;;
	extensions-marketplace-live)
		# The E2E suite drives the native extensions client (std/httpclient),
		# SessionPlugins, and ExtensionsPageVM together.
		echo "--mm:orc --threads:on --path:src/frontend/viewmodel -d:ssl -d:useOpenssl3"
		;;
	ct-cli-units)
		# src/ct/sourcemap.nim calls `GC_disable`, which only exists under the
		# refc memory manager; with Nim 2.x's default ORC it is an undeclared
		# identifier and `test_sourcemap.nim` does not compile at all.
		#
		# `-d:ssl` arrived with `src/ct/identity/oidc_test.nim`, which this
		# lane discovers by glob. That suite drives a FAKE transport and opens
		# nothing — but it imports `oidc.nim`, which imports `http_transport
		# .nim`, which needs std/net's `newContext`. Measured at 4b453a266
		# before the define was added: `undeclared identifier: 'newContext'`,
		# i.e. the whole lane red, from a suite that touches no network.
		echo "--mm:refc -d:ssl -d:useOpenssl3"
		;;
	cli-record)
		# `src/tests/cli/ct_ci_parity_test.nim` exercises `ct ci` HTTP + OIDC
		# refresh + loopback fixture server over `std/asynchttpserver` and
		# `std/httpclient` (`api_client.nim` requires OpenSSL 3 and threads).
		echo "-d:ssl -d:useOpenssl3 --threads:on"
		;;
	ct-test-incremental | ct-test-incremental-e2e)
		# test_incremental_adapter_seam.nim imports `ct_incremental_adapter`,
		# which lives at src/ct_incremental_adapter.nim (deliberately outside
		# the incremental/ subtree, because `ct-test` ships it as a standalone
		# process seam).
		echo "--path:src"
		;;
	docking-layout)
		# `--skipParentCfg`: the repository's config.nims puts CodeTracer's
		# source roots on every compile; the package's suites must compile
		# without them, so only `libs/ct-docking-layout/tests/config.nims`
		# (the package root and the tests directory) is read. A package
		# module that reached into CodeTracer would not compile here, and
		# `ci/test/docking-layout-standalone.sh` proves that by planting one.
		echo "--skipParentCfg"
		;;
	vm-unit | vm-unit-js | vm-unit-wasm | vm-collab-units | vm-collab-integration | vm-native | vm-js | vm-gui-headless | vm-recorder-gated | host-instantiations)
		# The ViewModel suites import their subjects by bare module name.
		#
		# `vm-unit-wasm` is here and NOT carrying its emscripten flags: those
		# describe the TARGET rather than the lane, so they live in
		# run-nim-test-lane.sh's `wasm` branch beside `-d:nodejs`, which is
		# the same kind of flag for the same kind of reason. A second wasm
		# lane must inherit them by construction rather than by copying.
		echo "--path:src/frontend/viewmodel"
		;;
	renderer-electron)
		# The product's own renderer defines, from `RendererDefines` in
		# repro.nim. They are
		# load-bearing, not decoration:
		#
		#   -d:ctRenderer            selects the browser/renderer arm in
		#                            `lib/misc_lib.nim`, `lib/electron_lib.nim`
		#                            and `ui/menu.nim`. Without it this compiles
		#                            the module set the Electron MAIN process
		#                            uses, which is a different product.
		#   -d:chronicles_enabled=off the renderer does not link the logging
		#                            sinks; with them on, chronicles pulls
		#                            `std/os` file sinks into a browser bundle.
		#
		# Deliberately NOT `-d:ctInExtension`: that is the VS Code extension
		# build, a third product, and this lane's subject is what SHIPS as
		# CodeTracer.
		#
		# This note used to end "and it is currently broken for an unrelated
		# reason", which was true and then stayed true for as long as nobody
		# compiled it — the extension arm was broken twice over (an internal
		# `nim js` codegen error in `ui/trace.nim` and an identifier M49 added
		# to only one of `dap.nim`'s arms) and no gate could see it. It is
		# fixed, and `ci/test/renderer-extension-build.sh` (`just
		# test-renderer-extension-build`) compiles it now, in the exact
		# configuration `just build-ui-js` uses, so the sentence cannot rot
		# back into a description of a build nobody runs.
		echo "-d:chronicles_enabled=off -d:ctRenderer"
		;;
	renderer-dom)
		# The Electron renderer's defines (see `renderer-electron`): these
		# suites drive the renderer's own modules, so they are compiled the way
		# the renderer is.
		echo "-d:chronicles_enabled=off -d:ctRenderer"
		;;
	renderer-chromium)
		# The same, for the same reason: `calltrace_guides_chromium_test.nim`
		# mounts the renderer's call-trace view. Without `-d:ctRenderer` the
		# shared modules take their main-process arm, which `require`s node's
		# `os` and `path`, and the page dies on `require is not defined`.
		echo "-d:chronicles_enabled=off -d:ctRenderer"
		;;
	main-process)
		# The Electron MAIN process's defines — the `frontend-server-index-js`
		# action in `repro.nim` (`server_index.js`): `-d:ctIndex` selects the
		# main-process arm of the shared modules, and `-d:server` is what lets
		# `index/electron_vars.nim` load without Electron, so the suites run
		# under plain node. The modules under test have no `when
		# defined(server)` arm, so what runs is what `index.js` ships.
		echo "-d:ctIndex -d:server"
		;;
	renderer-web)
		# The same renderer, plus `-d:ctWeb` — the define `platform_host.nim`'s
		# three-way switch reads. This arm must link NO Electron host module,
		# which is what `ci/test/renderer-browser-build.sh` goes on to assert
		# about the bundle this lane compiles.
		echo "-d:chronicles_enabled=off -d:ctRenderer -d:ctWeb"
		;;
	screen-oracle)
		# The pixel readers come from GuiAssert (`gui_assert/ocr`,
		# `gui_assert/image_math`) — the same declared cross-repo edge the
		# `gpui-shell` lane carries for PLAT-37, and for the same pure-over-a-
		# file entry points.
		echo "--path:../GuiAssert/src"
		;;
	gpui-shell | gpui-native)
		# PLAT-20. `--path:src/frontend/viewmodel` for the same reason every
		# `vm-*` lane carries it: `codetracer_embed` is imported by bare module
		# name. `src/frontend` itself is already on the path from
		# `config.nims`, which is what makes `gpui/app/...` resolve.
		#
		# NO `isonim_tui` flags, and that is the lane's whole point: the GPUI
		# front-end links no terminal renderer, so a lane that carried the
		# grammar archive and the tree-sitter link flags would be hiding a
		# dependency the split exists to forbid. `test_gpui_shell_split.nim`
		# asserts the same property from inside; if these two ever disagree,
		# the lane is the one that is wrong.
		#
		# PLAT-37 ADDS `--path:../GuiAssert/src`, AND IT IS A DECLARED
		# CROSS-REPO EDGE RATHER THAN A DISCOVERED ONE. `GuiAssert` is a
		# workspace repo (`repos/GuiAssert.toml`, branch `dev`) and is **not a
		# build dependency of codetracer** — nothing outside this lane imports
		# it. `test_gpui_window_frame.nim` reaches it through
		# `src/frontend/gpui/tests/plat37_vision.nim` for FOUR entry points,
		# each of which is PURE OVER A FILE: `decodeGray`, `computeSsim`,
		# `edgeChangeRatio`, `runOcr`. No state, no driver, no lifecycle.
		#
		# What it buys is the only claim introspection structurally cannot
		# make — *there is a window and its pixels are not the pixels of a
		# blank screen*. What it costs is a sibling checkout, which the suite
		# refuses BY NAME when it is absent rather than skipping.
		#
		# The path is spelled the way GuiAssert's own `config.nims` expects
		# (`switch("path", "src")`), so modules are imported as
		# `gui_assert/<module>`.
		#
		# `gpui-native` is `gpui-shell`'s rr-recording half (see that lane)
		# and compiles the same kind of suite, so it takes these flags.
		echo "--path:src/frontend/viewmodel --path:../GuiAssert/src"
		;;
	zgui)
		# The zgui suites import the ViewModels by their bare module names, as
		# `codetracer-zgui` does (`just build-zgui` passes the same path).
		echo "--path:src/frontend/viewmodel"
		;;

	tui | tui-native | tui-real-terminal)
		# THE TUI LANES. Three groups of flags, and each is load-bearing.
		# `tui-native` is `tui`'s rr-recording half (see that lane) and
		# compiles the same kind of Tier-1 suite, so it takes `tui`'s flags.
		#
		#   --path:src/frontend/viewmodel
		#       `codetracer_embed` — the Embed SDK facade, and the only door
		#       `src/frontend/tui/app/` may use — is imported by bare module
		#       name, exactly as every `vm-*` lane above needs it to be.
		#
		#   --passL:-L<dir> --passL:-Wl,-rpath,<dir>
		#       `isonim_tui/syntax/treesitter_ffi.nim` ends its `{.passl.}`
		#       with `-ltree-sitter`, so EVERY binary that imports `isonim_tui`
		#       needs the runtime at link time and again at load time — and
		#       this repo's dev shell puts it on neither the linker's search
		#       path nor LD_LIBRARY_PATH. `scripts/build-tui-grammars.sh`
		#       resolves it (four routes, no hard-coded store path) and records
		#       the answer; this reads that record.
		#
		#       READ AT LANE TIME, NOT WRITTEN HERE, and the file's absence is
		#       deliberately NOT fatal here: without it the suites that link
		#       `isonim_tui` fail at the link step, while
		#       `test_tui_build_prerequisites.nim` — which imports no product
		#       code precisely so that it still runs — reports the real cause
		#       and names `just tui-prereqs`. Failing in this function instead
		#       would take that diagnosis away and replace it with a lane that
		#       could not start.
		#
		# Each flag has to be ONE shell word: the runner splits this answer on
		# whitespace into an argv array, so `--passL:"-L a"` would arrive as
		# two arguments and `nim` would reject the second.
		#
		#   -d:isonimTuiGrammarArchive=<abs path to OUR archive>
		#       `treesitter_ffi.nim` also emits the ARCHIVE path as `{.passl.}`,
		#       and its default is an absolute path inside the isonim-tui
		#       checkout. Upstream reads it from a `{.strdefine.}`, so this names
		#       the ten-grammar archive `scripts/build-tui-grammars.sh` builds
		#       here and the sibling path is never consulted. Left unsaid, the
		#       link takes whatever sits at that sibling path — which isonim-tui's
		#       own `just grammars` replaces with a TWO-grammar archive as soon as
		#       anyone builds there, degrading the highlighter from ten languages
		#       to two with nothing failing. `test_tui_build_prerequisites.nim`
		#       asserts the member count at both paths for the same reason.
		local tui_flags="--path:src/frontend/viewmodel"
		tui_flags="${tui_flags} -d:isonimTuiGrammarArchive=${PWD}/build/grammars/libcodetracer_tui_grammars.a"
		tui_flags="${tui_flags} -d:ctGrammarArchive=${PWD}/build/grammars/libcodetracer_tui_grammars.a"
		if [ -r build/grammars/tui-link-flags.txt ]; then
			# `sed` rather than a read-and-loop: the file holds one line of
			# whitespace-separated linker flags, and each has to reach `nim` as
			# its own `--passL:` argument.
			tui_flags="${tui_flags} $(sed 's/^/--passL:/; s/ / --passL:/g' \
				build/grammars/tui-link-flags.txt)"
		fi
		if [ "$1" = "tui-real-terminal" ]; then
			# Tier 2 spawns the compiled binary in a real pty and parses its
			# byte stream with a real terminal state machine. The three sibling
			# packages that do that — TermAssert (harness), TermAssertClient
			# (the child side of the IPC channel CTUI-2 uses instead of
			# sleep-and-poll) and nim-libvterm (which vendors libvterm and
			# compiles it in, so there is no system library to find) — are not
			# on config.nims's path, because nothing else in this repo uses
			# them.
			tui_flags="${tui_flags} --path:../TermAssert/src"
			tui_flags="${tui_flags} --path:../TermAssertClient/src"
			tui_flags="${tui_flags} --path:../nim-libvterm/src"
		fi
		echo "${tui_flags}"
		;;
	*) echo "" ;;
	esac
}

# test_lane_files ID — the files the lane runs, repo-relative and sorted.
test_lane_files() {
	case "$1" in

	common-units)
		# Discovery. src/common holds no test helpers, so the glob is the
		# whole rule. Also include top-level shared rich-html suite.
		{
			_tlf_find src/common '*_test.nim'
			_tlf_find tests 'test_rich_html_*.nim'
		} | LC_ALL=C sort
		;;

	ct-cli-units)
		# Discovery over the `ct` CLI's non-trace unit suites. src/ct/trace has
		# its own lane (different flags), and src/ct/online_sharing and
		# src/ct/ci likewise, so those three subtrees are pruned here rather
		# than named file by file.
		_tlf_find src/ct '*_test.nim' 'test_*.nim' |
			_tlf_reject \
				'^src/ct/trace/' \
				'^src/ct/online_sharing/' \
				'^src/ct/ci/' \
				'^src/ct/agent_session_api_contract_test\.nim$' \
				'^src/ct/cli/e2e_tests\.nim$'
		;;

	ct-trace-units)
		_tlf_find src/ct/trace '*_test.nim'
		;;

	mcr-enrichment-units)
		# Discovery minus exactly one file. `online_sharing_test.nim` performs
		# a live upload/download/delete round-trip against the sharing service
		# and says so in its own header; it has its own compile-only lane
		# below. Naming it here (rather than listing the four files that DO
		# belong) is what makes a new suite in this directory run by default —
		# the previous, inverted spelling of this rule is what left
		# `collab_invite_url_test.nim` dark.
		_tlf_find src/ct/online_sharing '*_test.nim' 'test_*.nim' |
			_tlf_reject '^src/ct/online_sharing/online_sharing_test\.nim$'
		;;

	online-sharing-live)
		# Compile-checked, never executed: running it would upload a real
		# recording to the sharing service. Compile-checking it is still worth
		# a lane — the file rotted into a non-compiling state precisely
		# because nothing ever looked at it.
		echo src/ct/online_sharing/online_sharing_test.nim
		;;

	identity-device-grant-live)
		# The same arrangement as the lane above, for the same reason and with
		# a second one on top.
		#
		# `identity_live_device_grant_probe.nim` cannot run here: it needs a
		# running Zitadel AND a second agent — a browser signing in and
		# pressing Allow — neither of which CI provisions. Its harness,
		# `ci/test/identity-live-device-grant.sh`, drives both and SKIPS loudly
		# (exit 2) when they are absent, which is the right behaviour there and
		# no coverage at all here.
		#
		# So it is compiled. That is the weakest check that catches what
		# actually rots, and what rots is real: the probe is the only caller of
		# `oidc.nim`'s `awaitDeviceGrant`/`fetchJwks` pair outside a fake
		# transport, so a signature change in the identity layer breaks it and
		# nothing else. `online-sharing-live` beside it is the recorded
		# precedent — that file was found not compiling at all, having rotted
		# against three signatures, precisely because nothing ever looked at it.
		#
		# It is NOT test-shaped (no `unittest`, no `suite`), so
		# `ci/test/test-lane-coverage.sh` would never have demanded a lane for
		# it. A file nothing collects and no guard misses is the quietest hole
		# there is; naming it here is the whole fix.
		echo ci/test/identity_live_device_grant_probe.nim
		;;

	extensions-marketplace-live)
		# Compile-checked in CI; executed live against a running
		# extensions_marketplace_server binary (from sibling codetracer-ci)
		# when CODETRACER_MARKETPLACE_SERVER_BIN or sibling checkout is present.
		echo src/tests/e2e/test_extensions_marketplace_e2e.nim
		;;

	host-instantiations)
		# NOT test files. Production modules of the platform facade, compiled
		# on the backend they actually ship on. Four are echoed at the bottom
		# of this arm; read that list, not a count written here.
		#
		# WHY THIS LANE EXISTS, and it is not a hypothetical. The argument is
		# about the two host INSTANTIATIONS — `desktop_electron.nim` and
		# `web_browser.nim`. Both are `{.error.}` on the C backend by design,
		# so `vm-unit` cannot see them; and neither is imported by any suite in
		# `vm-unit-js`, because the whole point of
		# `platform/web_platform.nim` is that it reaches no browser API and can
		# therefore be tested without these. The result was a hole exactly the
		# shape of those two files: NOTHING IN CI COMPILED THEM AT ALL.
		#
		# The other two in the list are here for their own reasons, not this
		# one. `platform_host.nim` is here for its Electron arm (spelled out
		# below). `opfs_volume.nim` is the web instantiation's OPFS volume: it
		# is also `{.error.}` on C, but unlike the two above it IS driven by a
		# suite — `test_opfs_volume.nim`, added to `vm-unit-js` against a fake
		# `navigator.storage` — so for it this lane is a second compile rather
		# than the only one.
		#
		# It was not theoretical for long. `web_browser.nim` reached `dev` at
		# ed9d6021 with a doc comment after the closing paren of an object
		# constructor — `Error: invalid indentation`, the module would not
		# build for anyone — and every lane stayed green, because every lane
		# was looking somewhere else. That is the same failure
		# `online-sharing-live` above was created for, in the same week, one
		# directory over.
		#
		# Compile-only, like that lane: `web_browser.nim` needs a browser and
		# `desktop_electron.nim` needs Electron, so neither can RUN here. A
		# compile is the weakest check that catches what actually broke, and
		# it costs seconds.
		#
		# Listed explicitly rather than discovered. A glob over `host/` would
		# pull in `desktop_native.nim` and `container_platform.nim`, which are
		# C-backend modules `vm-unit` already compiles, and a lane that
		# compiles a module on the wrong backend reports a green that means
		# nothing.
		# `platform_host.nim` is here for its ELECTRON arm specifically. It is
		# a three-way switch (`js`+`ctWeb`, `js`, native) and each arm needs a
		# gate, or the switch acquires a hole the shape of whichever arm is
		# newest — which is exactly how `web_browser.nim` came to sit
		# unparseable on `dev` for days. The three arms and their gates:
		#
		#   native            frontend-native-units, via
		#                     tests/platform_bootstrap_test.nim, which imports
		#                     platform_host and runs on the C backend
		#   js (Electron)     THIS LANE — nothing else compiles it. The
		#                     renderer entry `ui_js.nim` does, but only in the
		#                     product build, which CI does not run for this job
		#   js + ctWeb        ci/test/web-bundle-smoke.sh, which builds
		#                     web_main.nim with -d:ctWeb and additionally
		#                     asserts the bundle links no host bindings
		#
		# The lane's flags carry no `-d:ctWeb`, so the file compiles here on
		# its Electron arm. That is deliberate and is the arm with no other
		# gate; do not add the define to this lane without giving the Electron
		# arm one somewhere else.
		# `renderer.nim` IS NOT HERE, and the reason is worth recording because
		# it was tried. No lane compiles it either — a third instance of this
		# same hole, found while migrating its facade call sites — but it
		# CANNOT go in this lane: `run-nim-test-lane.sh` passes `-d:nodejs` to
		# every JS lane, which is load-bearing there (without it
		# `std/exitprocs.setProgramResult` is undeclared and node exits 0 even
		# when a case fails). That define also substitutes std/dom's dummy
		# document for the page's document. The renderer now compiles under it
		# after removal of an obsolete SVG helper, but that configuration still
		# does not ship. The renderer-electron/web lanes use js-browser and
		# `renderer-browser-build.sh` checks the DOM binding they select.
		#
		# The product build also compiles it transitively through ui_js.nim.
		# `browser_tab.nim` is here for the same reason `web_browser.nim` is:
		# it is `importjs` and `{.emit.}` throughout, so `vm-unit` cannot see
		# it, and the two modules that DO import it — `web_browser.nim` here
		# and `ui_js.nim` in `renderer-electron` — are each one edit away from
		# not doing so. It carries the ten operations that belong to the TAB
		# rather than to the container (§6.6), shared by the web deployment
		# and the container deployment, which is exactly the shape of module
		# that loses its last compiler without anyone noticing.
		echo src/frontend/platform_host.nim
		echo src/frontend/viewmodel/host/browser_tab.nim
		echo src/frontend/viewmodel/host/desktop_electron.nim
		echo src/frontend/viewmodel/host/opfs_volume.nim
		echo src/frontend/viewmodel/host/web_browser.nim
		;;

	renderer-electron)
		# THE RENDERER ENTRY POINTS, on the backend and in the configuration
		# they actually ship on. This lane and `renderer-web` below are what
		# close the hole the note in `host-instantiations` describes: until
		# they existed, NOTHING IN CI COMPILED THE RENDERER, and the only gate
		# was the product build at package time.
		#
		# THAT HOLE WAS NOT HYPOTHETICAL, and the cost is the reason these
		# lanes are worth their minutes. Commit 333ec709 removed
		# `ui_imports`' blanket re-export of `electron_lib` after auditing its
		# 14 exported symbols for uses "anywhere under `ui/`". `ui_js.nim` is
		# at `src/frontend/`, not under `ui/`, and it read `inElectron` from
		# that re-export. The renderer entry point stopped compiling, `dev`
		# carried it that way, and every suite stayed green — the same shape
		# as `web_browser.nim` sitting unparseable for days, one directory
		# over, in the same week.
		#
		# WHY THE ENTRY POINT AND NOT THE MODULES UNDER IT. `renderer.nim` and
		# `ui/menu.nim` are the two modules people reach for when they think of
		# "the renderer", and neither belongs here AS ITS OWN SUBJECT:
		#
		#   * both are compiled transitively by `ui_js.nim`, which imports
		#     `renderer` directly and `menu` through its `ui/[...]` list, so
		#     this lane already type-checks every line of them;
		#   * `menu.nim` does not compile STANDALONE, and did not before any of
		#     this work — it fails in `session_switch.nim` at an undeclared
		#     `rewireDebugControlsBridgeForActiveSession`. That is an artefact
		#     of the entry module, not a gap: `debug.nim` exports the proc,
		#     `session_switch.nim` imports `debug`, and the two sit in an
		#     import cycle with `menu` that Nim resolves in a different order
		#     when `menu.nim` is itself the main module. Compiled from
		#     `ui_js.nim` — the way the product builds it — it resolves and the
		#     whole graph type-checks.
		#
		# So listing `menu.nim` here would gate it in a configuration nothing
		# ships and fail red on unmodified `dev`, which is the exact mistake
		# the `-d:nodejs` note in `host-instantiations` warns against. The
		# entry point is the honest subject.
		#
		# `subwindow.nim` is the second renderer entry point (Electron's
		# install subwindow) and is Electron-only by its own `{.error.}` guard,
		# so it appears in this lane and NOT in `renderer-web`.
		#
		# PREREQUISITE, and it fails opaquely without it: `ui_js.nim` reaches
		# `isonim/dsl/tailwind`, which `staticRead`s
		# `<isonim>/build/tailwind-styles.json` at compile time. A missing file
		# is an UNCATCHABLE Nim compile error several minutes in, naming
		# neither this lane nor the file's purpose. CI seeds a `{}` placeholder
		# in `.github/actions/setup-isonim-siblings`; locally
		# `scripts/build-tailwind.sh` (or `just build-tailwind`) generates the
		# real one. `ci/test/renderer-browser-build.sh` checks for it up front
		# and says so by name.
		echo src/frontend/subwindow.nim
		echo src/frontend/ui_js.nim
		;;

	renderer-web)
		# The same entry point with `-d:ctWeb`. NS2's
		# `test_one_codebase_two_platforms` asks that one codebase produce two
		# builds; `ci/test/web-bundle-smoke.sh` covers the web INSTANTIATION
		# (`web_main.nim`) and explicitly disclaims the renderer, because at the
		# time the renderer's import graph still reached `electron_lib`
		# through `lib/misc_lib.nim`. That edge is cut, so the renderer now has
		# a web arm and this lane is what keeps it.
		#
		# ONE FILE, and the omissions are the point rather than an oversight:
		# `subwindow.nim`, `ui/panel_transfer.nim`,
		# `ui/agentic_worktree_test_hooks.nim` and `lib/electron_lib.nim` each
		# carry a `when defined(ctWeb): {.error: ...}` naming the capability
		# they need and the web profile lacks. They are ABSENT from this arm by
		# design. Adding one here would not test the web build; it would
		# assert that a module which declares itself impossible is possible.
		echo src/frontend/ui_js.nim
		;;

	renderer-dom)
		# Suites that RUN renderer modules — `ui/state.nim` and the DAP
		# transport under it — with the browser's DOM bindings.
		# `locals_answer_identity_test.nim` drives the web renderer's
		# `ct/load-locals` senders through the real response fan-out: one
		# request per stop, in the stopped-in file's language.
		# `origin_chain_wiring_test.nim` holds `ui/state.nim` to installing the
		# origin badge's chain fetch and the "Pin to scratchpad" bridge into the
		# Scratchpad pane's ViewModel (codetracer#856).
		# `later_session_launch_failure_test.nim` holds a replay that cannot
		# start to saying so in its own tab: the refusal a later tab's session
		# is sent reaches that tab's status bar, once, ends its busy state, and
		# is drawn into `#status` only while that tab is the one on screen.
		echo src/frontend/tests/locals_answer_identity_test.nim
		echo src/frontend/tests/later_session_launch_failure_test.nim
		# `subwindow_dom_test.nim` holds the installation dialog to its texts:
		# the headline before, during and after, and one line per step.
		echo src/frontend/tests/subwindow_dom_test.nim
		# `notification_time_unit_test.nim` holds a notice the renderer makes
		# itself (`event_helpers.makeNotification`, behind `infoMessage` and
		# its siblings) to stamping Unix SECONDS, the unit the engine uses and
		# the notification history reads.
		echo src/frontend/tests/notification_time_unit_test.nim
		# `complete_move_redelivery_test.nim` holds the last move, asked for
		# by a pane built after it, to reaching that pane only, and an editor
		# to building its flow once for one jump that opens it.
		echo src/frontend/tests/complete_move_redelivery_test.nim
		# `session_tab_strip_redraw_test.nim` holds the session strip to
		# keeping its nodes across a redraw that changes nothing, so a press
		# on "+" whose release comes after a redraw still clicks it.
		echo src/frontend/tests/session_tab_strip_redraw_test.nim
		# `calm_subtab_layout_test.nim` holds a same-workspace recording
		# sub-tab to opening with its recording's layout, the debugger's
		# panels and no Constraints pane, not the workspace's arrangement.
		echo src/frontend/tests/calm_subtab_layout_test.nim
		# `debug_toolbar_follows_active_tab_test.nim` holds the window's one
		# debugger toolbar to driving the tab on screen: its step, Run to
		# Entry and history jump reach the active tab's views mediator, not
		# the one that was active when the toolbar's routes were built.
		echo src/frontend/tests/debug_toolbar_follows_active_tab_test.nim
		# `launch_welcome_caption_model_test.nim` holds the welcome screen a
		# launch opens on to a complete caption-bar model (issue #884): the
		# menu component and the program menu, so the menu shell shows the
		# navigation menu and, on Linux and Windows, the window buttons.
		echo src/frontend/tests/launch_welcome_caption_model_test.nim
		# `menu_chord_lookups_dom_test.nim` holds one menu build (every
		# `data.redraw()` makes one) to asking the key router for each item's
		# chord once, not once per item per sibling.
		echo src/frontend/tests/menu_chord_lookups_dom_test.nim
		echo src/frontend/tests/agent_editor_selection_dom_test.nim
		# `agent_branches_read_moments_dom_test.nim` counts the git processes of
		# the Agent Activity pane: none while typing or while an answer
		# streams, one read of the branches when the pane opens, its session
		# changes, a prompt is sent or ends, and after a checkout in the VCS
		# panel; an outdated answer is dropped. Needs `git` and `sh` on PATH;
		# writes only under one `mkdtemp` directory, which it removes.
		echo src/frontend/tests/agent_branches_read_moments_dom_test.nim
		# `vcs_panel_close_dom_test.nim` holds the VCS panel's auto-refresh to
		# the panel's life: none after it is closed, one after it is reset,
		# and still one after another session tab is closed.
		# Needs `git` and `sh` on PATH; writes only under one `mkdtemp`
		# directory, which it removes.
		echo src/frontend/tests/vcs_panel_close_dom_test.nim
		echo src/frontend/tests/origin_chain_wiring_test.nim
		# `wasm_pane_transport_test.nim` holds the WebAssembly panes' transport
		# (`web_core/renderer_transport.nim`, -d:ctWasmPanes) to sharing this
		# DapApi: a core request reaches the wire, its answer reaches that
		# request, and a move event moves a session attached over it.
		echo src/frontend/tests/wasm_pane_transport_test.nim
		# `noir_m2_dom_test.nim` holds the Noir M2 fixes to the DOM they draw
		# (Field formatting and its hex `title`, the event log's trace rows,
		# the flow's chips). It is `nim js -d:ctRenderer` under jsdom; laned
		# in `frontend-native-units` by the directory's default, it failed to
		# compile there (jsffi on the C backend) and so ran nowhere
		# (codetracer-pm issues/2026-12-05-noir-m2-dom-test-is-in-a-c-lane-and-never-runs.md).
		echo src/frontend/tests/noir_m2_dom_test.nim
		# `value_provenance_dom_test.nim` holds the desktop to READING a
		# checkout's `.codetracer/visualisers.toml` when a trace opens and to
		# naming the visualiser that drew a value in the value span's `title`
		# — read back out of the DOM, with the built-in title as its control.
		echo src/frontend/tests/value_provenance_dom_test.nim
		# `origin_side_panel_confidence_test.nim` holds the origin side panel
		# to printing each hop's confidence, and the low-confidence label
		# below 0.7 (Value-Origin-Tracking.md §3.2.2 "Side panel").
		echo src/frontend/tests/origin_side_panel_confidence_test.nim
		# `session_viewmodels_test.nim` holds each window tab to owning its
		# ViewModels: the panel host renders a tab's panes over that tab's
		# session, a hidden tab's move updates its own store only, each tab has
		# its own Test Results ViewModel, and closing a tab disposes its own.
		echo src/frontend/tests/session_viewmodels_test.nim
		# `tab_session_ids_test.nim` holds a window tab's session id to never being
		# one another tab of the window has held: open 0 and 1, close 1, "+" (and
		# 0, 1, 2, close 1, "+") give the new tab a fresh id, an event in flight
		# for the closed tab reaches no tab, and every request a tab sends names
		# the replay the Backend Manager answered for it beside the tab's id.
		echo src/frontend/tests/tab_session_ids_test.nim
		# `source_revisions_across_recordings_test.nim`: a recording loaded in
		# place of another (Ctrl+R) does not show the replaced recording's
		# source at its stops.
		echo src/frontend/tests/source_revisions_across_recordings_test.nim
		# `cell_history_across_recordings_dom_test.nim`: a trace loaded into a
		# Terminal Output pane, or closing its tab, takes the cell picked there
		# out of Cell History and the pane's ring; a cell picked in another tab's
		# pane stays, and its row jumps the tab it was picked in.
		echo src/frontend/tests/cell_history_across_recordings_dom_test.nim
		# `reload_from_disk_keeps_edits_dom_test.nim`: after an external write
		# reloads an open file, the user's next edit dirties the tab Ctrl+S
		# saves, also when the write's second watcher event changes nothing.
		echo src/frontend/tests/reload_from_disk_keeps_edits_dom_test.nim
		# `status_notifications_across_reload_test.nim`: a notice on screen when
		# a trace load rebuilds the layout stays on the rebuilt status bar.
		echo src/frontend/tests/status_notifications_across_reload_test.nim
		# `low_level_code_markup_dom_test.nim`: a source line in the Low Level
		# Code pane is text in a real DOM, whatever markup it contains (HSF-D3).
		echo src/frontend/tests/low_level_code_markup_dom_test.nim
		# `review_deleted_line_tokens_dom_test.nim`: the review diff editor's
		# deleted-line repaint asks for the diff tab's CURRENT editor and model
		# on every retry, so a re-initialised tab is followed and a disposed
		# model is never touched (Monaco throws "Model is disposed!").
		echo src/frontend/tests/review_deleted_line_tokens_dom_test.nim
		# `shared_rows_keyboard_dom_test.nim`: Enter and Space on a shared
		# view's `role="button"` row are its click, in a real DOM.
		echo src/frontend/tests/shared_rows_keyboard_dom_test.nim
		# `fdr1_core_ui_dom_test.nim`: JS-DOM regressions for FDR-1 shared
		# core UI fixes (VARIABLES/FILES loading, origin badge tooltip,
		# Low Level Code tooltips, Call Trace flex pixel overflow).
		echo src/frontend/tests/fdr1_core_ui_dom_test.nim
		# `flow_redraw_and_location_dom_test.nim`: JS-DOM regressions for
		# FlowComponent.redrawFlow preserving liveness/flow, adoptWindows
		# rejecting mismatched updateLocationName, disconnected trace viewZone
		# refresh guard, and nil-safe hide/showDomElement.
		echo src/frontend/tests/flow_redraw_and_location_dom_test.nim
		# `flow_present_on_draw_dom_test.nim`: the desktop editor presents a flow
		# value when it draws it (a line's step, a loop's pass), once, and no other.
		echo src/frontend/tests/flow_present_on_draw_dom_test.nim
		# `row_links_dom_test.nim`: with a host's link builder (Shared-DOM-
		# Front-Ends D10), a plain click on a shared row's link is the row's
		# click and does not navigate; a modified click is the browser's.
		echo src/frontend/tests/row_links_dom_test.nim
		# `breakpoint_condition_dialog_dom_test.nim`: the "Edit breakpoint
		# condition" dialog's OK and Cancel are buttons carrying their
		# operations, pressed through the window's one pointer listener and
		# the router (a user's row takes the press); its field's Enter and
		# Escape are the field's, and Escape elsewhere is a dismissal.
		echo src/frontend/tests/breakpoint_condition_dialog_dom_test.nim
		# `story_playback_bar_dom_test.nim`: the web story host's playback
		# bar's buttons carry their operations, pressed through the page's one
		# pointer listener and the router as StoryBook wires it; a user's row
		# takes the press.
		echo src/frontend/tests/story_playback_bar_dom_test.nim
		# `element_operations_dom_test.nim`: an element carrying its operation
		# with the procedure bound to it, pressed through the window's one
		# pointer listener — on its click, on its press inside Monaco, outside
		# every pane, as an inline value (Ctrl+Click the scratchpad's), the
		# mouse's side buttons as pointer rows, a cut cell's `…`; a user's row
		# takes each over.
		echo src/frontend/tests/element_operations_dom_test.nim
		# `event_log_scroll_area_dom_test.nim`: the Event Log's scroll area is as
		# tall as the whole log, in a real DOM, whatever the table's fit does.
		echo src/frontend/tests/event_log_scroll_area_dom_test.nim
		# `ci_log_follow_cursor_dom_test.nim`: the desktop's CI log tab scrolls
		# where its presses ask (Next error, a search step) and, with Follow
		# output on, to its end on refill and once a reopened tab is attached.
		echo src/frontend/tests/ci_log_follow_cursor_dom_test.nim
		# `pane_view_model_survives_rerender_dom_test.nim`: a pane whose
		# renderer created its tab's ViewModel keeps following that ViewModel
		# after the panel host closes and mounts it again; the ViewModel is
		# not disposed with the first pane's root.
		echo src/frontend/tests/pane_view_model_survives_rerender_dom_test.nim
		# `vscode_request_panel_role_dom_test.nim`: the Request Panel is a VS
		# Code panel role (Shared-DOM-Front-Ends Q8): the webview entry mounts the
		# shared view over a mirror, its rows are the window the host's primary
		# loaded, and a row click and a filter run on the primary.
		echo src/frontend/tests/vscode_request_panel_role_dom_test.nim
		# `git_cli_index_lock_test.nim`: `ui/git_cli.gitExec`'s `status` and
		# `diff`, through the Electron process facade, over real repositories
		# with a stale stat cache, never rewrite the index or leave
		# `.git/index.lock` (VCS-Panel.md, "Reading the repository never takes
		# the index lock"). Here because `git_cli` is a renderer module, and
		# `jsdom-run.mjs` loads the suite with node's `require`, so git can
		# be spawned. Needs `git` on PATH; writes only under one `mkdtemp`
		# directory, which it removes.
		echo src/frontend/tests/git_cli_index_lock_test.nim
		# `git_cli_refresh_snapshot_test.nim`: the VCS panel's change check
		# (`ui/git_cli.readRefreshSnapshot`, `requestRefreshCheck`) through
		# the Electron VCS facade, over real repositories: the answer comes on
		# a later turn while the event loop runs, it changes exactly when the
		# repository does, a failed read is an empty part, overlapping
		# triggers coalesce into one more check, and an answer for a working
		# directory the panel left is marked stale (VCS-Panel.md, "An
		# auto-refresh never stalls the window"). Here for the same reason as
		# the suite above. Needs `git` and `sh` on PATH; writes only under one
		# `mkdtemp` directory, which it removes.
		echo src/frontend/tests/git_cli_refresh_snapshot_test.nim
		# `desktop_main_process_requests_dom_test.nim`: the Electron renderer's
		# facade asks the MAIN process for the certificate indicator's content
		# ids and declared scopes (`CODETRACER::content-id`,
		# `CODETRACER::declared-scopes`) and starts no child process for them.
		# The IPC is a recorder at the facade's seam and `child_process` is
		# counted; the header says why.
		echo src/frontend/tests/desktop_main_process_requests_dom_test.nim
		# `certificate_indicator_watch_dom_test.nim`: the renderer's `fs.watch`
		# asks the main process (`CODETRACER::fs-watch`), and on the desktop
		# profile the status bar's certificate indicator arms its `.git`, root and
		# store watches, and a watch event refreshes it at once with the
		# trigger it names (`citIndexChanged` for an index write), not only on
		# its 15 s timer. Needs `git` on PATH; writes only under one `mkdtemp`
		# directory, which it removes.
		echo src/frontend/tests/certificate_indicator_watch_dom_test.nim
		# `vcs_panel_reload_test.nim`: the VCS panel's reload
		# (`ui/vcs_reload.readPanelReload`, `panelStateOf`, `applyPanelState`,
		# `requestPanelReload`) through the Electron process facade's
		# `runLater`, over real repositories: the reads answer on a later turn
		# while the event loop runs, the gathered state equals the synchronous
		# reload's (clean, modified, staged, untracked, conflicted, detached,
		# branches, commits, an expanded commit, no commits, not a repository,
		# git missing), the panel changes in one step when every read has
		# answered, a superseded reload is applied before the one that follows
		# it (so a stream of requests cannot starve the panel), stale reloads
		# are discarded, and a folderless session runs no git (VCS-Panel.md, "An
		# auto-refresh never stalls the window"). Here for the same reason as
		# the suite above. Needs `git` and `sh` on PATH; writes only under one
		# `mkdtemp` directory, which it removes.
		echo src/frontend/tests/vcs_panel_reload_test.nim
		echo src/frontend/tests/loop_built_handlers_test.nim
		echo src/frontend/tests/legacy_remaining_loop_handlers_test.nim
		;;

	renderer-chromium)
		# Suites that need a BROWSER, not a DOM. PLAT-3's web arm: the view
		# vocabulary's web binding at `[WebRenderer, Element]`, in a real
		# document, driven by keys Chromium's own input pipeline delivers,
		# held to the same scripted expectations the terminal is held to in
		# `src/frontend/tui/tests/test_view_vocabulary_cross_medium.nim`, and
		# measuring what the browser's own elements do on their own (the
		# evidence behind `mappings.webMapping`'s grades).
		echo src/frontend/tests/view_vocabulary_chromium_test.nim
		# The debugger's four keyboard panes, carried from a real recording by
		# `test_cross_renderer_panes.nim`'s fixture: the web binding in a real
		# page, and the W3C ARIA Authoring Practices' reference widgets as a
		# second keyboard oracle beside isonim-tui's.
		echo src/frontend/tests/keyboard_panes_chromium_test.nim
		# The call trace's guide lines against the rows they connect, read
		# off a real layout before and after a zoom (#849). Geometry needs a
		# browser that lays out; jsdom answers 0 for every rect.
		echo src/frontend/tests/calltrace_guides_chromium_test.nim
		# A programmatic editor focus (`ui/editor_focus`, `utils.focusLine`)
		# leaves the keyboard in a text field being typed in. Where the
		# keyboard goes is decided only by a browser.
		echo src/frontend/tests/editor_focus_chromium_test.nim
		echo src/frontend/tests/agent_editor_selection_hover_chromium_test.nim
		# Native history context menus, exact destinations and dismissal.
		echo src/frontend/tests/debug_history_context_menu_chromium_test.nim
		# Measuring a pane stays out of the browser's ResizeObserver delivery.
		# Only a browser has that delivery loop; jsdom observes nothing.
		echo src/frontend/tests/pane_measure_resize_loop_chromium_test.nim
		# A review's loop slider is built when its control is laid out, however
		# late that is: a ResizeObserver and a real layout, which only a
		# browser has.
		echo src/frontend/tests/flow_loop_slider_chromium_test.nim
		# An output pane's Right / Left step is six columns of its lines, in
		# the face they are drawn in: text measured by a layout engine.
		echo src/frontend/tests/horizontal_view_step_chromium_test.nim
		# The desktop's shared editor (the `sharedEditor` developer setting):
		# trusted clicks, an input method's composition, the accessibility
		# tree a screen reader reads, a forced-colours theme — what only a
		# browser decides about the editor's DOM.
		echo src/frontend/tests/shared_editor_chromium_test.nim
		# …and its language features against the dev shell's real
		# `nimlangserver`, spoken to over stdio by the runner.
		echo src/frontend/tests/shared_editor_lsp_chromium_test.nim
		# A side overlay's hide finishes when its slide-out animation ends,
		# even when the renderer's timers stall. Animation events and timer
		# scheduling are a browser's; jsdom runs neither.
		echo src/frontend/tests/auto_hide_slide_out_chromium_test.nim
		;;

	main-process)
		# Suites that RUN the Electron main process's own modules.
		# `dap_session_routing_test.nim` drives the DAP router
		# (`index/ipc_subsystems/dap.nim`) with two sessions whose requests
		# share a `seq`, and asserts each answer reaches the session that
		# asked.
		#
		# `index_server_binds_loopback_test.nim` starts the REAL
		# `server_config.setupServer` and then tries to connect to it from
		# this host's own routable address: the default must refuse, and
		# `--bind 0.0.0.0` through the real `parseArgs` must accept.
		#
		# `facade_endpoint_verbs_test.nim` drives `index/facade_endpoint.nim`
		# as a server: a §6.2 `call` frame in and a `reply` frame out, over a
		# real temporary directory, real `git` repositories and real `sh`
		# children, and then the same dispatcher paired with the REAL client
		# (`host/container_platform.nim`) so that both ends of the endpoint
		# contract are exercised against each other with no socket. It needs
		# `git` and `sh` on PATH and writes only under one `mkdtemp`
		# directory, which it removes.
		#
		# `facade_endpoint_over_socket_test.nim` is the one that cannot be
		# faked: it starts the real `setupServer` and reaches the dispatcher
		# over a real socket.io connection, because the two suites above were
		# green for weeks while NOTHING under `src/frontend/index/` imported
		# `facade_endpoint` at all. It then holds the welcome's profile and
		# the dispatcher's refusals to the biconditional §6.3 promises. Needs
		# `git` and `sh` on PATH; writes only under one `mkdtemp` directory,
		# which it points `XDG_CONFIG_HOME` at and then removes.
		echo src/frontend/tests/dap_session_routing_test.nim
		# `dap_replay_selection_test.nim` drives the same router with tabs whose
		# id is not their replay's (Stop and a new run, a refused start, crossed
		# ids) and asserts each request runs on its tab's own replay, each event
		# reaches the tab owning the replay that sent it, and a tab with no
		# replay is not run on another tab's.
		echo src/frontend/tests/dap_replay_selection_test.nim
		# `dap_hosted_launch_test.nim`: under `ct host` a page's `launch`
		# replays the recording the server hosts for its tab, with no source
		# read on the host; dropped when the tab hosts none; other requests,
		# and the desktop's, pass as they are.
		echo src/frontend/tests/dap_hosted_launch_test.nim
		# `desktop_window_routing_test.nim` drives `index/window_routing.nim`
		# and the DAP router with two desktop windows: an answer reaches the
		# window that asked (across awaits), a replay's events reach every
		# window showing it under each window's own tab id, a window opened
		# for a tab is sent that tab's session, and one window's tab cannot
		# stop a replay another window shows.
		echo src/frontend/tests/desktop_window_routing_test.nim
		# `navigation_guard_test.nim`: what `index/navigation_guard.nim`
		# answers for each address, navigation and permission a desktop page
		# asks for.
		echo src/frontend/tests/navigation_guard_test.nim
		# `workspace_trust_main_test.nim`: how `index/workspace_trust.nim`
		# reads `ct trust answer`, runs ct, and guards the trust dialog.
		echo src/frontend/tests/workspace_trust_main_test.nim
		# `ui_mcp_bridge_integration_test.nim`: the agent's UI MCP bridge
		# (`acp_ipc`, `ui_mcp_bridge`) and the stdio server it starts,
		# `index/codetracer_ui_mcp_server.mjs`, which the suite names by full
		# path. A JavaScript program, so it runs here, under node, and not
		# in the native lane.
		echo src/frontend/tests/ui_mcp_bridge_integration_test.nim
		echo src/frontend/tests/index_server_binds_loopback_test.nim
		# `review_session_argument_test.nim`: `--review-session` through the real
		# `parseArgs`: the session is there, its file and directory are gone.
		echo src/frontend/tests/review_session_argument_test.nim
		echo src/frontend/tests/facade_endpoint_verbs_test.nim
		#
		# `electron_vcs_content_id_async_test.nim` drives the Electron
		# renderer's VCS facade (`host/desktop_electron.electronVcs`) over real
		# git repositories and asserts the status bar's two git reads —
		# `contentId` and `repositoryRoot` — leave the event loop running
		# while git does (Status-Bar.md, "A refresh never stalls the
		# window"), with the synchronous recipe's answers. Here because this
		# is the lane whose suites run under node: the renderer's own lanes
		# compile for a browser and cannot spawn git. Needs `git` and `sh` on
		# PATH; writes only under one `mkdtemp` directory, which it removes.
		echo src/frontend/tests/electron_vcs_content_id_async_test.nim
		# `content_id_worker_test.nim` drives the main process's content-id
		# service (`index/content_id_service.nim`) and its worker thread
		# (`index/content_id_worker.nim`) over real git repositories: W, H, S
		# and the declared scopes are the synchronous recipe's, main's event
		# loop keeps turning while the worker computes, a worker that cannot
		# start answers with a failure, and the IPC handlers answer with the
		# request's id. Needs `git` and `sh` on PATH; writes only under one
		# `mkdtemp` directory, which it removes.
		echo src/frontend/tests/content_id_worker_test.nim
		# `renderer_fs_watch_test.nim` drives the main process's relay for the
		# renderer's `fs.watch` (`index/renderer_fs_watch.nim`) with node's real
		# `fs.watch`: `git add` and `git commit` under a watched `.git` produce
		# the events the certificate indicator reads as staging and a commit,
		# a file created at a watched root is reported, and an unwatch stops
		# the events. Needs `git` on PATH; writes only under one `mkdtemp`
		# directory, which it removes.
		echo src/frontend/tests/renderer_fs_watch_test.nim
		# `agent_harbor_follower_test.nim` drives the main process's Agent
		# Harbor follower (`index/agent_harbor_follower.nim`, manager decision
		# D92) with two registered windows against a private, real `ah
		# server` started from node (nim-agent-harbor's
		# `testing/real_server_node`): the server it chooses, one connection
		# for every window, each window's listing answered to it alone, a
		# closed window dropped and the follower stopped with the last one, a
		# refused key reported as the listing's error; the inbox (CTF-M7) on
		# the same follower, its stream's state to both windows and a read's
		# or a press's answer to the asking window alone. Needs
		# `AH_SERVER_BIN` and `git` on PATH, and fails without a server
		# binary; writes only under one `mkdtemp` directory and the server's
		# own `/tmp/ahk*` directory, both removed.
		echo src/frontend/tests/agent_harbor_follower_test.nim
		# The desktop page's rules (`index/page_policy.nim`,
		# `lib/system_code_fonts.nim`): what its session's listeners answer,
		# every installed form's folder built in a scratch directory, and the
		# system's code font; and the Agent Harbor calls the main process makes
		# for the page (`index/agent_harbor_calls.nim`), against a server the
		# test starts on a loopback port of its own.
		echo src/frontend/tests/page_policy_rule_test.nim
		echo src/frontend/tests/page_policy_forms_test.nim
		echo src/frontend/tests/system_code_fonts_test.nim
		echo src/frontend/tests/agent_harbor_calls_test.nim
		# The source list a Nim build leaves (`build_sources.nim`), as the
		# renderer reads it: a broken one is refused, not taken for empty.
		echo src/frontend/tests/build_sources_test.nim
		# `agent_harbor_window_feed_test.nim` joins a window's feed
		# (`viewmodel/host/agent_harbor_window_feed.nim`) to the main
		# process's follower through a loopback in place of Electron's IPC,
		# against a private, real `ah server`, with the session strip over
		# the feed's source: the strip lists the server's sessions and a new
		# one from its frame, a refused key is the strip's error with the
		# words "Agent Harbor must be configured for this client", the
		# window's Inbox reads through the main process and settles on the
		# server's answer (CTF-M7), and with no server the feed says why.
		# Needs what the suite above needs.
		echo src/frontend/tests/agent_harbor_window_feed_test.nim
		# `agent_harbor_long_session_list_test.nim` joins the same two halves
		# against a fake server in its own process that holds more than one
		# page of sessions and names the next page by a cursor path, as
		# servers from 0.6.18 on do: the window lists the newest page rather
		# than an error. Needs no `ah` and writes nothing.
		echo src/frontend/tests/agent_harbor_long_session_list_test.nim
		# `electron_vcs_refresh_async_test.nim` drives the same facade's
		# `status` and `log` — the two reads the VCS pane's auto-refresh makes
		# every 5 s and on focus — over real repositories (clean, modified,
		# untracked, staged, unmerged, detached, no commits, not a
		# repository, git missing) and asserts they leave the event loop
		# running while git does (VCS-Panel.md, "An auto-refresh never stalls
		# the window"), with git's own answers and without rewriting the
		# index. Here for the reason the suite above is. Needs `git` and `sh`
		# on PATH; writes only under one `mkdtemp` directory, which it
		# removes.
		echo src/frontend/tests/electron_vcs_refresh_async_test.nim
		# `node_certificate_store_account_test.nim` holds the node hosts'
		# store-root account to Transport §2.1: the uid on POSIX, the token
		# user's SID (`whoami /user /fo csv /nh`) on Windows, and an
		# unresolved system root, with the reason, when it cannot be read.
		# The Windows branch is driven through a stubbed command runner (its
		# header says why); the real runner answers for this host. Runs
		# nothing but that and writes nothing.
		echo src/frontend/tests/node_certificate_store_account_test.nim
		#
		# `electron_vcs_index_lock_test.nim` drives the same facade's `status`
		# and `diff` over real repositories whose index has a stale stat cache,
		# and asserts the index is never rewritten and no `.git/index.lock` is
		# left (VCS-Panel.md, "Reading the repository never takes the index
		# lock"), with a plain `git status` as the control that does rewrite
		# it. Here for the same reason as the suite above. Needs `git` on
		# PATH; writes only under one `mkdtemp` directory, which it removes.
		echo src/frontend/tests/electron_vcs_index_lock_test.nim
		#
		# `settle_once_test.nim` drives `index/settle_once.nim` — the rule that
		# `traces.onRunTest` and `onRunTestSuite` answer a test run EXACTLY ONCE —
		# with real async handlers that reject, throw, or settle and then fail,
		# on the JS backend where a rejection arrives as a foreign exception.
		echo src/frontend/tests/settle_once_test.nim
		# The first-run installation prompt's own handler, with stand-ins for
		# `ct` and `pkexec`: which steps run for which boxes, and what the
		# dialog is told. It needs /bin/sh.
		echo src/frontend/tests/install_prompt_run_test.nim
		# `child_library_path_test.nim` starts real children through
		# `lib/electron_lib` and reads the library path each was given.
		echo src/frontend/tests/child_library_path_test.nim
		# `node_planted_starts_test.nim` opens a project that has a `git` and an
		# `rg` of its own, with search paths that lead into it, and starts
		# programs through the main process's and the window's own modules.
		echo src/frontend/tests/node_planted_starts_test.nim
		echo src/frontend/tests/concurrent_trace_loads_test.nim
		# `word_wrap_state_test.nim` saves the editor's remembered word wrap
		# through the main process's handler (`index/word_wrap_state`) into
		# a real state directory, and reads it back as the next start does.
		echo src/frontend/tests/word_wrap_state_test.nim
		echo src/frontend/tests/config_file_write_node_test.nim
		# `config_defaults_test.nim` lays a partial `.config.yaml` over the
		# shipped one with js-yaml, as `index/config.loadConfig` does.
		echo src/frontend/tests/config_defaults_test.nim
		#
		# `index_serves_deployment_cache_classes_test.nim` asks the running
		# server for two files and compares the `Cache-Control` it sends with
		# `web_deployment.headerFor(cacheClassFor(url))` — the same pair that
		# generates the Pages `_headers` file. Reading the function back would
		# have passed against the broken code, because the function was right
		# and nothing under `src/frontend/index/` called it. It writes two probe
		# files under `codetracerExeDir` and removes them.
		echo src/frontend/tests/facade_endpoint_over_socket_test.nim
		#
		# `facade_endpoint_answers_while_git_runs_test.nim` starts the same
		# real server with two socket.io clients and a `git` on the server's
		# PATH that takes 0.8 s per run: while client A's `vcs.status`,
		# `vcs.contentId` or `process.run` is outstanding, client B's
		# `fs.readText` must be answered first and promptly, and the server's
		# event loop must keep turning (`CLI/ct/host.md`, "A facade verb never
		# holds the server's event loop"). Needs `git` and `sh` on PATH;
		# writes only under one `mkdtemp` directory, which it removes.
		echo src/frontend/tests/facade_endpoint_answers_while_git_runs_test.nim
		#
		# `index_serves_one_deployment_descriptor_test.nim` is §7's "it arrives
		# differently per deployment and is the SAME document": it fetches
		# `/deployment.json` over HTTP, reads `welcome.deployment` over a real
		# socket, and compares the two to EACH OTHER rather than each to a
		# shape — two deliveries of one value can drift, and a shape check
		# passes while they do.
		echo src/frontend/tests/index_serves_deployment_cache_classes_test.nim
		#
		# `index_serves_design_system_fonts_test.nim` requests every face
		# `styles/generated/fonts.styl` names, at the URL a served page resolves it
		# to, from the running server: they must all be 200, and a name under the
		# same mount that is no file a 404.
		echo src/frontend/tests/index_serves_design_system_fonts_test.nim
		#
		# `index_reports_the_port_it_bound_test.nim` starts the real server on
		# `--port 0` and then CONNECTS to the port the `CODETRACER_HOST_URL=`
		# line named. The number cannot be compared against the input, because
		# with auto-assign there is no input — so the connection is the check,
		# and it is the only one an implementation that echoed the argument back
		# could not satisfy.
		echo src/frontend/tests/index_serves_one_deployment_descriptor_test.nim
		echo src/frontend/tests/index_reports_the_port_it_bound_test.nim
		#
		# `file_tree_root_load_test.nim` loads the Files pane over a real
		# temporary directory (GitHub #785, Viewport-Driven-Loading § V5): a
		# fallback onto a live repository gets the live-filesystem limits,
		# every tree is listed one level per load (payload folders lazily,
		# from where the root load read them), and a root load that rejects
		# still answers `filesystem-loaded` with an `error`. Writes only under one `mkdtemp`
		# directory, which it removes.
		echo src/frontend/tests/file_tree_root_load_test.nim
		#
		# `file_tree_operations_test.nim` runs the Files pane's Create, Rename
		# and Delete (`index/file_tree_operations.nim`) over a real temporary
		# directory: an empty file is created, entries are renamed, an existing
		# target or a bad name is refused, nothing outside the opened folder is
		# touched, and Delete on this lane's `-d:server` host (no Electron
		# shell, so no trash) is refused and deletes nothing. Writes only under
		# one `mkdtemp` directory, which it removes.
		echo src/frontend/tests/file_tree_operations_test.nim
		#
		# `hcr_apply_on_save_test.nim` saves files while a live-edit session is
		# open and checks how the project's apply-edit command is called
		# (`index/hcr_apply_edit.nim`): only when the project asked for it, only
		# for files of the session's project folder, one run at a time. Real
		# shell scripts stand for the project's programs. Writes only under one
		# `mkdtemp` directory, which it removes, except for the session's socket.
		echo src/frontend/tests/hcr_apply_on_save_test.nim
		#
		# `index_startup_state_test.nim` runs the real `startup.init` (an edit
		# launch) and `traces.loadTrace` (an imported trace) and asserts the
		# index process's own state holds what they set: the opened folder, the
		# save and the completed start options, which a copy of `ServerData`
		# used to swallow. Writes only under one `mkdtemp` directory, which it
		# removes.
		echo src/frontend/tests/index_startup_state_test.nim
		#
		# `index_startup_handshake_test.nim`: an answer to `CODETRACER::started`
		# given before the startup asked (a page that reloaded while the replay
		# was starting) lets `startup.started` resolve at once, with no ping.
		echo src/frontend/tests/index_startup_handshake_test.nim
		#
		# `ci_bridge_main_process_test.nim` runs the CI panel's main-process
		# side (`index/ci_bridge.nim`) over a stand-in `ct` started as a real
		# child: a panel command, Open Trace from the request to the imported
		# recording, that only https URLs are accepted, the private trace folder
		# and the time limit. Writes only under one `mkdtemp` directory, which
		# it removes.
		echo src/frontend/tests/ci_bridge_main_process_test.nim
		#
		# `host_session_guard_test.nim` holds `ct host`'s admission rule to
		# the cases one end-to-end run cannot reach: a supervisor's secret
		# (used, removed from the environment, refused when weak without
		# being quoted), the origins of each kind of bind, and
		# CODETRACER_HOST_ALLOWED_ORIGINS.
		echo src/frontend/tests/host_session_guard_test.nim
		#
		# `plugin_sessions_test.nim` (Extensibility-Model.md §11.2.1) runs the
		# desktop main process's and `ct host`'s installed plugins
		# (`index/plugin_sessions`) against REAL plugin processes, which node
		# spawns through `process_link`'s `child_process` arm: consent, one
		# process for a package's plugins, the desktop's mirror of a renderer
		# tab's session and the relay of a plugin's step back to it, the key
		# snapshot decided as the supervisor decides, and one process per
		# session with neither seeing the other. Builds the `acme-tools` test
		# package with the lane's `nim`; writes under its scratch directory.
		echo src/frontend/tests/plugin_sessions_test.nim
		;;

	frontend-native-units)
		# Discovery over EVERY unittest suite in the directory, not just the
		# `*_test.nim` ones: `agentic_coding_test_plan.nim` (5 suites, 25 cases,
		# 60 assertions, last edited three days before this lane existed) is a
		# real suite whose name simply does not end in `_test`.
		#
		# Minus the suites that are ABOUT the JS frontend and only compile for
		# it. SUBTRACTED AS THE `frontend-js` LANE ITSELF, not as a copy of its
		# contents, and that difference was a live red rather than a tidy-up.
		#
		# This used to reject four names by hand while `frontend-js` below
		# listed twelve. The eight in the gap were claimed by BOTH lanes, and
		# every one of them fails identically the moment `nim c` touches it:
		#
		#   src/frontend/tests/stop_command_test.nim ... COMPILE ERROR
		#     nim/lib/js/jsffi.nim(36, 10) Error: fatal error: Module jsFFI is
		#     designed to be used with the JavaScript backend.
		#
		# `stop_command_test.nim` joined `frontend-js` in d2ac3f802 and nobody
		# updated the denylist -- which is exactly the drift a hand-maintained
		# list sitting next to a discovery glob produces, and exactly what this
		# file's own header was written to stop. The suite itself is fine: on
		# its real lane it is 7 [OK], 0 [FAILED]. It was the CLAIM that was
		# wrong, so the claim is what moved.
		#
		# Expressing it as a set difference means the two lanes cannot disagree
		# again: adding a file to `frontend-js` removes it from here in the
		# same edit, and `ci/test/test-lane-coverage.sh` still sees it claimed
		# by the union.
		# `renderer-dom`'s suites are subtracted the same way, for the same
		# reason: they are browser-target modules and do not build with `nim c`.
		# So are `main-process`'s: the Electron main process is `nim js` only.
		_tlf_find src/frontend/tests '*_test.nim' '*_test_plan.nim' |
			grep -vxF -f <(
				test_lane_files frontend-js
				test_lane_files renderer-dom
				test_lane_files renderer-chromium
				test_lane_files main-process
			) || true
		;;

	frontend-js)
		# `just test-frontend-js` runs these through `nim js` + node, alongside
		# its .mjs suites. Listed rather than globbed because the recipe gives
		# each one a bespoke node invocation (the scratchpad one needs a
		# `globalThis.window` shim).
		#
		# `ipc_registry_test.nim` imports `std/jsffi`, which is a hard compile
		# error on the C backend ("Module jsFFI is designed to be used with the
		# JavaScript backend") — it belongs here and nowhere else.
		#
		# `target_axes_js_test.nim` is the JS half of the four-axis domain
		# types' PLACEMENT requirement: `src/common/target_axes.nim` and
		# `src/common/target_assessment.nim` must be reachable from every front
		# end, so they have to compile on both backends and the compiling is
		# itself part of the assertion (a stray `std/jsffi` or `os` import fails
		# on one side and nowhere else).  It was previously claimed only by the
		# C-backend `frontend-native-units` lane, which is the wrong backend for
		# the property it exists to prove, and by `just test-frontend-js`, which
		# no lane knew about — the "registered in only one place runs nowhere"
		# shape.  Its C-backend counterpart is
		# `src/tests/cli/target_axes_test.nim`, in the `cli-record` lane.
		#
		# `monaco_operations_test.nim` holds the desktop router's editing
		# table (`ui/monaco_operations`) to the CUA base, row by row, and
		# resolves the chords the retired Mousetrap / Monaco registries
		# disagreed about in the desktop's own delivery (PLAT-68).
		# `desktop_list_operations_test.nim` holds its list table the same way:
		# every list row the desktop delivers runs there or is answered on the
		# status bar (`Ctrl+Enter`, CUA-Keymap §3.6).
		# `debug_toolbar_tooltips_test.nim` is the same shape one level up: the
		# debug toolbar's tooltips must NAME the chord that is bound rather than
		# restate it as a literal, so it asserts the shipped table drives all 13
		# controls and that rebinding one changes the answer. JS-only for the
		# same `JsAssoc` reason.
		# `component_registry_binding_test.nim` is JS-only for the reason its
		# subject is: `Component.data` matters because every `self.data.<x>` in
		# `ui/` expands to `data.sessions[data.activeSessionIndex].<x>`, and
		# that forwarding only exists on the JS side (`std/jsffi`'s `JsAssoc`,
		# and the `{.emit.}`ed getters in `types.nim`). It is also the only
		# lane that RUNS `registerComponent` rather than compile-checking it.
		# `run_to_cursor_test.nim` is the Nim half of a cross-language
		# coupling: *Run to Cursor* is `ct/source-line-jump` with
		# `behaviour = ForwardJump`, and that enum crosses as its ORDINAL, so
		# the number leaving Nim has to equal the discriminant Rust decodes.
		# JS-only because the ordinal is a property of the JS backend's enum
		# representation — on the C backend the question does not arise. Its
		# Rust half is `the_wire_form_of_jump_behaviour_is_the_nim_ordinal` in
		# `src/db-backend/src/dap_handler.rs`.
		# `dap_refusal_surfaces_test.nim` asserts that a request the backend
		# REFUSES becomes text in the status bar, and that the text differs
		# from the one a timeout produces. JS-only twice over: the code under
		# test is dap.nim's `when not defined(ctInExtension)` arm — the
		# extension arm correlates responses through VS Code's own client and
		# has no `pendingResponses` table — and `types.nim`'s `Data` is
		# `std/jsffi`-based. It is also the ONLY suite in this lane compiled
		# WITHOUT `-d:ctInExtension`, for that first reason.
		# ACP notification handling runs the index module with -d:server so
		# the Electron window can be supplied without a display;
		# `acp_sessions_per_client_test.nim` does the same to hold `ct host`'s
		# clients to one ACP session each (`index/served_client` contexts).
		# `acp_git_visible_changes_test.nim` holds the same module's git change
		# detection to the files whose content changed, with no index write.
		# `caption_pie_test.nim` holds the web caption indicator's progress pie
		# (`ui/caption_bar_progress.captionPieOf`) to its role and words for
		# every agent state; JS-only because the caption is a web-only module.
		# `ci_log_tab_wiring_test.nim` holds `ui/ci_log_tabs`, the CI log tabs'
		# hold on their `EditorVM` files; JS-only through `types.nim`'s maps.
		# `component_ids_across_sessions_test.nim` (#835) imports `utils.nim`,
		# whose `generateId` reads every tab's `componentMapping` through the same
		# JS-only `Data`; it holds editor and diff ids unique across the window.
		# `about_dialog_test.nim` holds the desktop's About CodeTracer dialog
		# (`ui/about_dialog`) to the shared About model; JS-only because the
		# desktop compiles the notices into its bundle and its `ui/` is JS.
		printf '%s\n' \
			src/frontend/tests/about_dialog_test.nim \
			src/frontend/tests/acp_git_visible_changes_test.nim \
			src/frontend/tests/acp_notification_test.nim \
			src/frontend/tests/acp_sessions_per_client_test.nim \
			src/frontend/tests/caption_pie_test.nim \
			src/frontend/tests/ci_log_tab_wiring_test.nim \
			src/frontend/tests/component_ids_across_sessions_test.nim \
			src/frontend/tests/component_registry_binding_test.nim \
			src/frontend/tests/dap_refusal_surfaces_test.nim \
			src/frontend/tests/debug_toolbar_tooltips_test.nim \
			src/frontend/tests/desktop_list_operations_test.nim \
			src/frontend/tests/frontend_lang_test.nim \
			src/frontend/tests/ipc_registry_test.nim \
			src/frontend/tests/monaco_operations_test.nim \
			src/frontend/tests/nim_c_listing_test.nim \
			src/frontend/tests/nim_sourcemap_test.nim \
			src/frontend/tests/run_to_cursor_test.nim \
			src/frontend/tests/scratchpad_add_dispatch_test.nim \
			src/frontend/tests/shortcut_dialog_test.nim \
			src/frontend/tests/shortcut_presets_test.nim \
			src/frontend/tests/stop_command_test.nim \
			src/frontend/tests/target_axes_js_test.nim
		;;

	vm-unit)
		# Discovery over the ViewModel unit directory, minus the two families
		# that have their own lanes for their own reasons:
		#   * the recorder-gated suites, which need a built recorder sibling
		#     (`vm-recorder-gated`);
		#   * the collab suites, which need the collab signalling stack.
		# Anything else added to this directory lands here automatically.
		#
		# The recorder-gated set is subtracted BY DEPENDENCY, not by filename
		# family, and the difference was a live defect rather than a
		# refinement. The rejections here used to be three filename globs
		# (`test_column_*_vm`, `test_formatted_view_step_*_vm`,
		# `test_statement_step_*_vm`), and
		# `test_js_subdir_trace_vm.nim` — which imports `recorder_gate`, drives
		# the real `codetracer-js-recorder` sibling and skips without it —
		# matches none of the three. So it ran in THIS lane, skipped its only
		# case for want of a recorder, produced no `[OK]` line, and the runner
		# scored the whole file `DID NOT RUN`. That is the one red in `vm-unit`
		# on `dev`: a suite in a lane that does not provide what it needs.
		#
		# `headless_session` joins `recorder_gate` in the subtraction for the
		# same reason, one dependency further down: importing it means the
		# suite SPAWNS a real `replay-server`, and this lane's recipe
		# (`just test-vm-unit`) does not build one. Every such suite happened
		# to import `recorder_gate` too until `test_row_click_jump_vm.nim`,
		# which needs the replay-server but no recorder — so matching only on
		# `recorder_gate` would have left it here, failed `findReplayServer`,
		# produced no `[OK]` line and scored `DID NOT RUN`. That is exactly
		# the shape described above for `test_js_subdir_trace_vm.nim`; naming
		# the second dependency keeps it from recurring.
		# (Both subtractions live in `_tlf_vm_unit_candidates`, which
		# `vm-unit-js` shares.)
		#
		# The JAVASCRIPT-ONLY suites are subtracted by dependency too, for the
		# same reason and after the same defect. A suite that imports a stdlib
		# module which is a `{.fatal.}` off the JS target (`std/asyncjs`,
		# `std/jsffi`, `std/dom`, ...: `_TLF_JS_ONLY_STDLIB_MODULES`) cannot be
		# compiled by this lane's C backend at all. They used to be rejected by
		# filename, one line per suite (`test_opfs_volume`, `test_vscode_host`),
		# and `test_hosted_primary_over_socket.nim`, which imports
		# `std/[asyncjs, json, jsffi, options]`, was added without a line: this
		# lane compiled it and reported `COMPILE ERROR ... Module asyncjs is
		# designed to be used with the JavaScript backend` on every run
		# (codetracer-pm issue 2026-10-20, "The native `vm-unit` lane collects
		# `test_hosted_primary_over_socket.nim`"). Matching the import routes
		# the next such suite to `vm-unit-js` without anyone naming it. Only a
		# column-0 import counts: a `when defined(js):` arm is code the C
		# backend never compiles, and several native suites have one. The
		# suites this subtracts today, each because what it drives exists only
		# on the JS target:
		#   `test_opfs_volume` (NS2) — `viewmodel/host/opfs_volume.nim`, the
		#       browser's origin-private filesystem. The mirror image of
		#       `test_platform_desktop_native`, which `vm-unit-js` rejects.
		#   `test_vscode_host` (HSF-X2) — `entries/vscode_host`, the VS Code
		#       extension host's side: a debug session's `customRequest` and a
		#       webview's `postMessage` are JavaScript functions.
		#   `test_hosted_primary_over_socket` — a server-owned session
		#       (`sync/hosted_primary`) and its mirrors over a real socket.io
		#       WebSocket, server and client in one Node process.
		#   `test_plugin_process_host_node` — the plugin supervisor on Node,
		#       starting REAL plugin processes through `process_link`'s
		#       `child_process` arm (the desktop's main process and `ct host`
		#       run it so); the native twin is `test_plugin_process_host`.
		# `ci/test/vm-unit-js-only-suites-test.sh` asserts that no suite in this
		# lane imports a JS-only module, and proves the discovery on synthetic
		# suites nobody listed.
		_tlf_vm_unit_candidates | _tlf_js_only_suites reject |
			_tlf_reject '/test_plugin_tls\.nim$' '/test_plugin_host_wasm\.nim$' \
				'/test_agent_harbor_tls_name\.nim$'
		# `test_plugin_tls` and `test_agent_harbor_tls_name` open real TLS
		# connections, which need a build with an SSL backend and OpenSSL at
		# run time: they are `plugin-tls`'s.
		;;

	plugin-host-wasm)
		# Extensibility-Model.md §11.9: WebAssembly plugins from several
		# packages in ONE real `ct-plugin-host`, faulted one instance at a
		# time, a read import refused and granted by `decide`, and the host
		# killed mid-call. Its own lane because it needs the host binary
		# (`just build-plugin-host`, a Rust engine) and Emscripten to build
		# its plugin modules, which no other ViewModel suite does. The suite
		# FAILS by name when the host is not built.
		echo src/frontend/viewmodel/tests/unit/test_plugin_host_wasm.nim
		;;

	plugin-tls)
		# PLAT-8's TLS row with evidence: a plugin's `connectTcp(tls = true)`
		# against a real python TLS server whose certificates `openssl` mints
		# per run. Its own lane because it needs `-d:ssl` (below) and OpenSSL's
		# libraries at run time (`test_lane_run_library_path`), which no other
		# ViewModel suite does.
		echo src/frontend/viewmodel/tests/unit/test_plugin_tls.nim
		# The Agent Harbor source of the native front-ends against a real TLS
		# server whose certificate names another host. The same two needs, and
		# `unshare` for its trust store.
		echo src/frontend/viewmodel/tests/unit/test_agent_harbor_tls_name.nim
		;;

	vm-unit-js)
		# The Tier-1 ViewModel suites, on the backend BlockTracer actually
		# ships.
		#
		# WHY THIS LANE EXISTS. Front-End-Architecture.md §6 asks for the test
		# pyramid "run on both the C and JS backends", and until this lane
		# existed Tier 1 ran on C only: `vm-unit` is a C lane, and `vm-js`
		# reaches `src/tests/gui/tests` and nothing else, so every suite under
		# `viewmodel/tests/unit` — including the Embed SDK's own conformance
		# suite and M2b's §14 degraded-state assertions — was exercised on one
		# backend of the two.
		#
		# It was not a theoretical gap. Adding this lane immediately failed:
		# `DebuggerSession.launch` reported `dspReady` for a launch the backend
		# had answered `success: false`, because
		# `nim_everywhere/async_compat.onComplete` queues even a synchronously
		# resolved future's callback on the JS target while running it inline on
		# native. CodeTracer-Embed-SDK.md §6.3's whole error taxonomy was inert
		# on the backend the web debugger runs on.
		#
		# The set is `vm-unit` minus what cannot compile under `nim js`, and
		# each rejection says what breaks:
		test_lane_files vm-unit |
			_tlf_reject \
				'/test_editor_async_closure\.nim$' \
				'/test_editor_test_controls_m4\.nim$' \
				'/test_test_explorer_vm\.nim$' \
				'/test_sdk_facade_boundary\.nim$' \
				'/test_project_action_runner\.nim$' \
				'/test_platform_desktop_native\.nim$' \
				'/test_pane_mount_markers_are_released\.nim$' \
				'/test_source_vm_window\.nim$' \
				'/test_source_provider_revisions\.nim$' \
				'/test_plugin_io_sdk\.nim$' \
				'/test_plugin_source_admission\.nim$' \
				'/test_plugin_surfaces\.nim$' \
				'/test_plugin_grant_lifecycle\.nim$' \
				'/test_plugin_process_host\.nim$' \
				'/test_plugin_host_wasm\.nim$' \
				'/test_ct_lens_plugins\.nim$' \
				'/test_every_mountable_pane_has_a_factory_arm\.nim$' \
				'/test_every_status_surface_has_an_entry_point\.nim$' \
				'/test_view_census\.nim$' \
				'/test_no_legacy_apis\.nim$' \
				'/test_vcs_working_tree\.nim$' \
				'/test_vcs_content_id\.nim$' \
				'/test_agent_ui_mcp_config_native\.nim$' \
				'/test_native_file_tree_operations\.nim$' \
				'/test_native_ci_host\.nim$' \
				'/test_agent_harbor_task_link_native\.nim$' |
			_tlf_reject "${_TLF_VM_UNIT_JS_NOT_SHIPPED[@]}"
		# The second rejection is a different kind of reason from the first:
		# those suites compile here, but their subject ships in no `nim js`
		# bundle (`_TLF_VM_UNIT_JS_NOT_SHIPPED`, above).
		#
		# `test_plugin_process_host` (Extensibility-Model.md §11) starts REAL
		# plugin processes with `fork`/`execve` over `std/posix` pipes — the
		# native front-ends' plugin supervisor — which this backend has no
		# process to run; its wire half, `test_plugin_protocol_schema`, runs
		# here. `test_ct_lens_plugins` starts the `ct-lens` package the same
		# way, and runs git.
		# `test_native_file_tree_operations` (K19) creates, renames and moves
		# to a trash REAL files in a temporary directory: its subject,
		# `host/native_file_tree.nim`, is the native front-ends' disk half and
		# refuses to compile on this backend (the desktop's is the index
		# process, `main-process`'s `file_tree_operations_test.nim`). Rejected
		# rather than guarded for the vacuous-pass reason below; its
		# backend-independent half, `test_files_node_menu`, runs here.
		# `test_native_ci_host` (CTFEAT-M4) starts a REAL child process (a
		# stand-in `ct` script) through `std/osproc` and reads its output file:
		# its subject, `host/native_ci_host.nim`, is the native front-ends'
		# `ct ci` runner. Rejected rather than guarded for the vacuous-pass
		# reason below; its backend-independent half, `test_ci_panel_bridge`,
		# runs here.
		# `test_view_census` (HSF-D6) is a source scan of the same shape as the
		# two below: it walks `src/frontend` with `std/os`, which the JS target
		# lacks, and with the walk elided it would pass having read nothing.
		# `test_no_legacy_apis` (the legacy reactive API gate) is one more of
		# that shape: it walks the repository's Nim files with `std/os`.
		# `test_vcs_content_id` (SB-2a) is `test_vcs_working_tree`'s twin: its
		# claim is the NATIVE facade computing W, H and S against real
		# repositories it builds with the system git (`std/osproc`), which a
		# JS target cannot run. The JS instantiations of the same operation are
		# covered where they run: the endpoint's in `main-process`
		# (`facade_endpoint_verbs_test.nim`), the web's here
		# (`test_platform_web.nim`), Electron's in the GUI suite
		# (`status-bar/certificate-content-facts-electron.spec.ts`).
		# `test_every_mountable_pane_has_a_factory_arm` and
		# `test_every_status_surface_has_an_entry_point` (both 2026-09-04) are
		# the same shape as `test_pane_mount_markers_are_released` below: their
		# subject is the SOURCE TREE — `ui/layout.nim`'s factory dispatch, and
		# which status surfaces have an entry point — read at run time with
		# `std/os`. MEASURED, 2026-09-24, on origin/dev 174e593ff:
		#
		#     test_every_mountable_pane_has_a_factory_arm.nim(198, 13)
		#       Error: undeclared identifier: 'fileExists'
		#     test_every_status_surface_has_an_entry_point.nim(88, 12)
		#       Error: undeclared identifier: 'fileExists'
		#
		# `fileExists` does not exist on the JS target, so both died at the
		# `nim js` step, before a case ran, from the day they joined this lane
		# by discovery. Rejected rather than `when`-guarded for the reason the
		# mount-marker entry gives: with the scan elided each would report green
		# having asserted nothing about the tree. Both still run on native in
		# `vm-unit`, where the filesystem they read exists.
		# `test_editor_async_closure` (PLAT-29) SPAWNS the shell gate it grades
		#     — `ci/test/editor-import-closure.sh`, once against the real tree
		#     and once per planted route — through `std/osproc`. MEASURED rather
		#     than assumed, 2026-09-18:
		#
		#         osproc.nim(24, 8) Error: cannot export: quoteShell
		#
		#     which is `std/osproc` failing to compile at all on this backend
		#     rather than a routine failing at run time. The rejection is the fix
		#     rather than a `when` guard for the reason the wasm list below
		#     states at length: its central claim is *the gate refused this
		#     tree*, and that claim is green for free on a target that could not
		#     have run the gate at all. Its two sibling suites carry no process,
		#     no filesystem and no clock, and DO run here — with the same case
		#     and assertion counts as native, measured on both.
		# `test_plugin_grant_lifecycle` (PLAT-10) measures a REVOKED capability
		# as an effect: it spawns `touch` through PLAT-8's process primitive and
		# asserts the sentinel file is or is not there, and it writes and reads
		# the grant ledger with `std/os` under a real temporary user root. Both
		# halves are native — `plugin_io.nim`'s process arm is
		# `when not defined(js)` because a browser has no child processes.
		#
		# THE REJECTION IS THE FIX RATHER THAN A `when defined(js)` GUARD, and
		# here the vacuous-pass shape is unusually sharp: the suite's central
		# claim is *the child never ran*, which is GREEN, for free, on a backend
		# that could not have run a child under any grant at all. The
		# backend-independent half is deliberately in a different file —
		# `src/common/plugin_distribution_test.nim`, in `common-units`, which
		# asserts the narrowing over all sixty-four capability subsets with no
		# machine.
		# `test_plugin_surfaces` (PLAT-9) writes a REAL executable into a real
		# temporary directory, puts that directory on the real `PATH`, and
		# asserts that a contributed surface stops being degraded — because
		# §8.2's "installing the missing component does not require restarting
		# CodeTracer" is a claim about a program appearing on a machine.
		# `setFilePermissions`, `putEnv` and PLAT-8's `resolveExecutable` are
		# all native, and `surface_host.probeTool` answers `dpUnsupported` on
		# this backend BY DESIGN (§8.1: "a browser has no child processes").
		#
		# THE REJECTION IS THE FIX RATHER THAN A `when defined(js)` GUARD, for
		# the same reason as the suites below: a dependency-probe suite on a
		# backend that can never resolve a dependency would report green having
		# probed nothing. The backend-independent half is deliberately in a
		# different file — `src/common/plugin_surfaces_test.nim`, in
		# `common-units`, which asserts the pane identity, §6.2's view choice
		# and §6.3's refusal with no machine at all.
		# `test_plugin_source_admission` (PLAT-8) COMPILES AND RUNS a real
		# exploit — `nim c` on a probe that reads `/etc/hostname` with posix
		# `open`/`read` and reaches `/bin/sh` with `fork`/`execv` — and then
		# runs the boundary gate over a tree carrying it and asserts that
		# neither effect happens under admission. Every one of those needs a
		# process and a filesystem, so on `nim js` there is nothing for it to
		# assert. It is rejected for the same reason as the suite below rather
		# than guarded, and for the sharper version of it: a suite whose whole
		# subject is *the shell was not reached* is GREEN, vacuously, on a
		# backend that could not have reached a shell in the first place.
		# The backend-independent half is deliberately in a different file —
		# `src/common/plugin_source_admission_test.nim`, in `common-units`,
		# which probes the allow-list's own closure with `declared()` and needs
		# no machine at all.
		#
		# `test_plugin_io_sdk` (PLAT-8) drives REAL child processes over the
		# kernel's pipes, a REAL Unix domain socket against a real `python3`
		# peer, and measures a plugin teardown against `/proc`. Its subject —
		# `plugin_host/plugin_io.nim`'s native arm — is behind
		# `when not defined(js)` because a browser has no child processes, so
		# there is nothing on this backend for the suite to assert about.
		#
		# THE REJECTION IS THE FIX RATHER THAN A `when defined(js)` GUARD, for
		# the same reason as the two below: a suite compiled here with its
		# spawns elided would report green having exercised no sandbox at all,
		# and the sandbox is what the milestone is. What DOES run on this
		# backend is the half that is backend-independent and is deliberately
		# in a different file — `src/common/plugin_capabilities_test.nim`, the
		# capability policy and PLAT-8's trace-egress gate, in `common-units`,
		# which links no dispatcher on either target.
		#
		# `test_source_vm_window` and `test_source_provider_revisions` (CTUI-4)
		# WRITE the source files they then read back through the CTFS half of
		# `sdk/source_provider.nim`. That half is `when not defined(js)` for the
		# same reason these two are rejected here: it reads and writes files,
		# and `std/os`'s file I/O has no `nim js` equivalent.
		#
		# THE SUBJECT IS STILL COVERED ON THIS BACKEND, and that is why the
		# rejection is a rejection rather than a hole. `SourceVM` performs no
		# I/O at all and compiles on both targets; `codetracer_embed` exports
		# it, so every suite in this lane that imports the facade — the SDK's
		# own conformance suite among them — type-checks it under `nim js`. A
		# `when defined(js)` guard inside the suites instead would leave two
		# files reporting green on a backend where they had asserted nothing,
		# which is the vacuous pass this whole file exists to prevent.
		# `test_vcs_working_tree` (PLAT-47) runs the SYSTEM `git` through the
		# native VCS facade (`host/native_vcs.nim`, `std/osproc`) against a
		# real repository it builds with `scripts/plat47-vcs-fixture.sh`; its
		# porcelain parser half is backend-independent, but the file's claim is
		# the facade reading a real repository, which a JS target cannot.
		# `test_pane_mount_markers_are_released` walks `src/frontend/ui/*.nim`
		# with `std/os`'s `walkFiles` and reads each file, because its subject
		# is a property of the SOURCE TREE — which panes declare a mount marker
		# and which release it — and not of any running program. `walkFiles` is
		# an `{.error.}` on the JS target, so this suite has never compiled in
		# this lane: it fails at the `nim js` step, before a single case runs.
		#
		# THAT IS WHY THE REJECTION IS THE FIX AND NOT A `when defined(js)`
		# GUARD. Compiling the file under `nim js` with its scan elided would
		# leave a suite that reports green having asserted nothing about the
		# tree — a vacuous pass, which is worse than an honest absence, since
		# the whole point of the file is a counted debt list. A structural scan
		# has one correct backend, and it already runs there: `vm-unit` covers
		# it on native, where the filesystem exists.
		#
		# It was added to this lane by discovery — `vm-unit-js` is `vm-unit`
		# minus explicit rejections, so a new file lands here without an edit,
		# which is the property this lane wants and the reason this rejection
		# has to be written down rather than assumed.
		# `test_platform_desktop_native` (NS1) exercises the platform facade's
		# NATIVE desktop instantiation against the real host — `std/os`,
		# `std/osproc`, real child processes. Its subject,
		# `viewmodel/host/desktop_native.nim`, is a hard `{.error.}` on the JS
		# target by design: the Electron renderer has its own instantiation
		# (`host/desktop_electron.nim`) reaching node and Electron APIs, and
		# one module pretending to be both is the drift NS1 exists to prevent.
		# The BACKEND-INDEPENDENT half of the same milestone —
		# `test_platform_facade.nim`, which covers the capability model, the
		# topbar's capability-driven action set, the remote instantiation and
		# the path arithmetic — carries no host dependency and DOES run here,
		# on both backends. That split is the same one drawn for
		# `test_project_action_runner` above, and for the same reason.
		# `test_project_action_runner` (VN-M3) launches real child processes
		# through `runquota_process`, a POSIX launcher, and reads a project's
		# `tasks.json` off disk with `std/os`. Neither has a `nim js`
		# equivalent. The split is deliberate and matches the rejections
		# above: the *pure* half of the same milestone — the classifier, the
		# six-outcome vocabulary, the marker builder, the render plan and the
		# no-replay property — lives in `test_verification_vm.nim` and
		# `test_project_actions.nim`, which carry no host dependency and DO
		# run in this lane on both backends.
		#
		# `test_editor_test_controls_m4` and `test_test_explorer_vm` call
		# `os.getCurrentProcessId` to name a per-run temporary directory of real
		# fixture files, and that proc is an `{.error.}` on the NimScript/JS
		# target. They are filesystem-fixture suites rather than pure ViewModel
		# ones; they run in `vm-unit`.
		#
		# `test_sdk_facade_boundary` runs `ci/test/sdk-facade-boundary.sh`
		# through `std/osproc` (`cannot export: quoteShell` on JS). It exists as
		# a file at all because splitting it out of `test_sdk_facade.nim` is
		# what let the SDK's conformance suite into this lane — which is where
		# the `launch` defect above was found.
		#
		# Every OTHER suite in the directory runs here. Four of them
		# (`test_sync`, `test_event_log_marker_vm`, `test_origin_chain_vm`,
		# `test_state_value_history_toggle`) could not, until each swapped a
		# private `poll(0)` for `async_compat.drainPlatformCallbacks`:
		# `std/asyncdispatch` pulls in `std/nativesockets`, which does not
		# compile on JS. That was a test-harness import, not a subject
		# limitation, and rejecting the four would have been recording the
		# harness's habit as a fact about the product.
		#
		# And the files this lane has that `vm-unit` does not: the JavaScript-
		# only suites, which `vm-unit` subtracts by dependency (see the note
		# there) and this lane adds back by the SAME predicate,
		# `_tlf_js_only_suites`, over the same candidates. So the two lanes
		# cannot disagree about which suites are JS-only, and a new one is
		# discovered here rather than named. (This used to be two hard-coded
		# `printf` lines, the mirror of `vm-unit`'s two filename rejections.)
		# The one with the longest history is `test_opfs_volume` (NS2): it
		# drives `viewmodel/host/opfs_volume.nim` — the browser's
		# origin-private filesystem — against a fake `navigator.storage`
		# installed into the global object, so every `{.importjs.}` body in that
		# module runs unmodified under node. This is the only lane that can run
		# it, and the only place in the tree where the WEB instantiation's
		# browser-facing half is exercised at all.
		#
		# The two halves are disjoint by construction (`vm-unit` holds no
		# JS-only suite), so nothing is listed twice. Each half is sorted; the
		# concatenation is not, as it was not before.
		_tlf_vm_unit_candidates | _tlf_js_only_suites keep
		;;

	vm-unit-wasm)
		# THE THIRD BACKEND (PLAT-17). The same Tier-1 ViewModel suites,
		# compiled to wasm32 through Emscripten and run under node.
		#
		# WHY THIS LANE EXISTS.
		# codetracer-specs/Architecture/Uniform-WASM-Core.md §2.1.3 makes the
		# whole case in one sentence: the ViewModel suites are
		# backend-agnostic — `MockBackendService` and `withFakeTime`, no
		# platform dependency — and already run on TWO backends, so the
		# verification for a WASM core is not new test-writing. It is
		# running the existing suites on a third backend and requiring the
		# SAME RESULTS. §2.1.4 then says what "the same" has to mean: the
		# same case count and the same assertion count as native, not merely
		# green, and every suite that cannot run named with a reason that is
		# a platform fact.
		#
		# THE EXCLUSION LIST BELOW IS THE SECOND HALF OF THAT, and it is the
		# part with a history. `vm-unit-js` is 65 files against `vm-unit`'s
		# 76, and every one of those eleven is explained above — but the
		# shape the milestone warns about is a lane whose file set quietly
		# shrinks until "it passes" is true of a subset nobody counted. So
		# this list is SIX entries, each naming the symbol that does not
		# exist on a wasm32 target, and `ci/test/vm-unit-wasm-parity.sh`
		# asserts that the list is EXACTLY the set that fails to build —
		# a seventh file that stops compiling reddens by name, and a file
		# listed here that starts compiling reddens too.
		#
		# WHY THIS LIST IS SHORTER THAN `vm-unit-js`'s, which is the most
		# useful thing on this page for anyone sizing a future wasm lane:
		# Emscripten is built with `-sNODERAWFS=1`, so the module has node's
		# REAL filesystem. Six suites that `nim js` cannot run — the two
		# `getCurrentProcessId` fixture suites, the two CTFS source-provider
		# suites, the `walkFiles` structural scan and `test_plugin_surfaces`
		# — all read and write files, and all of them run here. A browser
		# has no filesystem either, so a browser-hosted build of this same
		# module would exclude more; the lane runs under node BECAUSE that
		# is what makes the count comparison against native meaningful, and
		# that bound is recorded rather than hidden.
		#
		# WHAT REMAINS is exactly one platform fact with two spellings:
		# a wasm32 module cannot create a process.
		test_lane_files vm-unit |
			_tlf_reject \
				'/test_editor_async_closure\.nim$' \
				'/test_sdk_facade_boundary\.nim$' \
				'/test_plugin_io_sdk\.nim$' \
				'/test_plugin_grant_lifecycle\.nim$' \
				'/test_plugin_source_admission\.nim$' \
				'/test_vcs_working_tree\.nim$' \
				'/test_vcs_content_id\.nim$' \
				'/test_platform_desktop_native\.nim$' \
				'/test_project_action_runner\.nim$' \
				'/test_native_file_tree_operations\.nim$' \
				'/test_native_ci_host\.nim$' \
				'/test_agent_ui_mcp_config_native\.nim$' \
				'/test_plugin_process_host\.nim$' \
				'/test_ct_lens_plugins\.nim$' \
				'/test_agent_harbor_task_link_native\.nim$' \
				'/test_nested_tiling_socket\.nim$' \
				'/test_constraints_planted_nargo\.nim$'
		# SEVENTEEN entries since the constraints pane's planted-`nargo` suite:
		# `test_constraints_planted_nargo` drives `host/native_constraints_host`,
		# which runs whichever `nargo` PATH names (here one of two planted
		# stand-in scripts) through `/bin/sh`. Its native imports also link a
		# host library the wasm32 link has not got ("wasm-ld: error: unable to
		# find library -lzstd"). The constraints ViewModel stays covered here by
		# `test_constraints_stale_on_edit`.
		# SIXTEEN entries since PLAT-98's socket client: `test_nested_tiling_socket`
		# starts a scripted host in another process and talks to it over a Unix
		# socket, as the native front-ends' NESTED_TILING_SOCKET client does.
		# Under Emscripten the socket call fails ("Address family not supported
		# by protocol"), and the module could not start the host anyway. The
		# portable cases stay in `test_nested_tiling`, which runs here.
		# FIFTEEN entries since the native CI panel host (CTFEAT-M4):
		# `test_native_ci_host` starts a stand-in `ct` as a child process
		# through `std/osproc`, as the native front-ends' `ct ci` runner does.
		# The portable cases stay in `test_ci_panel_bridge`, which runs here.
		# FOURTEEN entries since the native host's UI-control MCP descriptor:
		# `test_agent_ui_mcp_config_native` drives `host/native_agent_host`, whose
		# live worker runs on a `Thread`, which this lane's `--threads:off` build
		# has not got ("undeclared identifier: 'Thread'", CI job 146147931322).
		# The portable cases stay in `test_agent_ui_mcp_config`, which runs here.
		# THIRTEEN entries since the Agent Harbor task link: its native
		# desktop case drives `host/desktop_native`, whose content-id host
		# spawns processes through `runquota_process`. Under Emscripten that
		# module's `pidfd_open` is `syscall(434, …)` with no declaration, so the
		# suite did not compile (CI job 144073951894). The portable cases stay in
		# `test_agent_harbor_task_link`, which runs here.
		# TWELVE entries since the `ct-lens` plugin package: its suite, like
		# the supervisor's, forks and execs real plugin processes.
		# ELEVEN entries since Extensibility-Model.md §11: the plugin
		# supervisor's suite forks and execs real plugin processes.
		# TEN entries since K19: `test_native_file_tree_operations` creates,
		# renames and trashes REAL files in a temporary directory through
		# `std/posix` (`host/native_file_tree`, a native front-end's disk
		# half), the same reason it is rejected from `vm-unit-js` above.
		# NINE entries since SB-2a: `test_vcs_content_id` runs the system git
		# through `std/osproc` exactly as `test_vcs_working_tree` below does,
		# so it dies on the same `posix_spawnp` link line.
		# EIGHT entries since 2026-10-04: `test_vcs_working_tree` (PLAT-47)
		# runs the SYSTEM `git` through `std/osproc`, the same reason it is
		# rejected from `vm-unit-js` above, and it dies on the same line as
		# the rest of this family, measured on the stabilisation pass:
		#
		#     wasm-ld: error: @posproc.nim.c.o: undefined symbol: posix_spawnp
		#
		# It landed with the VCS pane (3214a61de) rejected from the JS lane
		# and not from this one, so this lane has been red on it since.
		#
		# SEVEN entries since 2026-09-18. `test_editor_async_closure` (PLAT-29)
		# joins the same `posix_spawnp` family as the five below, and the line it
		# dies on is the same one, measured:
		#
		#     wasm-ld: error: @posproc.nim.c.o: undefined symbol: posix_spawnp
		#
		# It spawns `ci/test/editor-import-closure.sh` once against the real tree
		# and once per planted route, and grades the gate's verdict. The other
		# two PLAT-29 suites — the laws and the examples — carry no process, no
		# filesystem and no clock, and run on all three backends with IDENTICAL
		# counts: 37 and 17 cases, 1,767 and 143 assertions, on C, `nim js` under
		# node, and wasm32 through Emscripten under node.
		#
		# Five of the six fail at the LINK step with the same one line:
		#
		#     wasm-ld: error: undefined symbol: posix_spawnp
		#
		# `std/osproc`'s `startProcess` is `posix_spawnp` on this platform,
		# emscripten's libc declares it and provides no definition, and that
		# is the honest form of "a wasm32 module cannot fork": not a
		# refusal at run time, a symbol that was never there.
		#
		#   `test_sdk_facade_boundary` runs `ci/test/sdk-facade-boundary.sh`
		#       through `std/osproc` — the gate is a BUILD property asserted
		#       by shelling out to a script, so there is nothing here for it
		#       to assert without a shell.
		#   `test_plugin_io_sdk` (PLAT-8) drives real child processes over
		#       the kernel's pipes and a real Unix domain socket against a
		#       real `python3` peer, and measures teardown against `/proc`.
		#   `test_plugin_grant_lifecycle` (PLAT-10) measures a REVOKED
		#       capability as an effect: it spawns `touch` and asserts the
		#       sentinel file is or is not there.
		#   `test_plugin_source_admission` (PLAT-8) COMPILES AND RUNS a real
		#       exploit — `nim c` on a probe that reaches `/bin/sh` with
		#       `fork`/`execv` — and asserts the shell was not reached.
		#   `test_platform_desktop_native` (NS1) exercises the platform
		#       facade's native desktop instantiation against the real host.
		#
		# THE REJECTION IS THE FIX RATHER THAN A `when` GUARD, and the four
		# plugin/sandbox suites are the sharp version of why: each one's
		# central claim is *the child never ran*, and that claim is GREEN,
		# for free, on a target that could not have run a child under any
		# grant at all. The backend-independent halves are deliberately in
		# other files and DO run here — `src/common/plugin_capabilities_test
		# .nim`, `plugin_source_admission_test.nim`, `plugin_distribution_test
		# .nim` in `common-units`, and `test_platform_facade.nim` in this
		# very lane, which covers the capability model and the path
		# arithmetic with no host at all.
		#
		# The sixth fails EARLIER, at the C compile, and for a different
		# reason worth keeping separate:
		#
		#   `test_project_action_runner` (VN-M3) launches child processes
		#       through `runquota_process`, whose directory walk issues a
		#       RAW LINUX SYSCALL — `syscall(SYS_getdents64, …)`. emscripten
		#       answers with `error: call to undeclared function 'syscall'`
		#       and `use of undeclared identifier '__syscall_getdents64'`.
		#       A syscall number is an ABI of a kernel, and a wasm32 module
		#       has no kernel; this is the one exclusion that would survive
		#       even if processes were somehow granted. Its pure half — the
		#       classifier, the six-outcome vocabulary, the marker builder,
		#       the render plan — is in `test_verification_vm.nim` and
		#       `test_project_actions.nim`, both of which run here.
		#
		# NOT EXCLUDED, and each was checked rather than assumed:
		#   The JavaScript-only suites (`test_opfs_volume`, `test_vscode_host`,
		#       `test_hosted_primary_over_socket`) are already absent,
		#       inherited from `vm-unit`, which subtracts every suite importing
		#       a stdlib module that is fatal off the JS target. wasm IS the C
		#       target, so no edit here can be forgotten.
		#   `test_plugin_surfaces` (PLAT-9) writes a real executable, puts
		#       its directory on the real `PATH` and asserts a contributed
		#       surface stops being degraded. It needs a FILESYSTEM and a
		#       PATH lookup, not a spawn, and NODERAWFS gives it both — it
		#       runs here and it is the one place the two exclusion lists
		#       most visibly disagree.
		#   `test_pane_mount_markers_are_released` walks `src/frontend/ui/
		#       *.nim` with `walkFiles`, which is an `{.error.}` under
		#       `nim js` and ordinary code here. It runs, and it reproduces
		#       native's pre-existing red with the identical tally, which is
		#       a better outcome than an exclusion: a lane that reproduces a
		#       known failure exactly is a lane that is measuring the same
		#       program.
		;;

	vm-collab-units)
		_tlf_find src/frontend/viewmodel/tests/unit 'test_collab_*.nim'
		;;

	vm-collab-integration)
		# Both directories, one lane: the soak suite is a long-running variant
		# of the integration ones and shares their environment.
		{
			_tlf_find src/frontend/viewmodel/tests/integration 'test_collab_*.nim'
			_tlf_find src/frontend/viewmodel/tests/soak 'test_collab_*.nim'
		} | sort
		;;

	vm-native)
		# Discovery over the whole GUI ViewModel tree. The rejections are the
		# lane's real constraints, each with its reason:
		_tlf_find src/tests/gui/tests '*_test.nim' |
			_tlf_reject \
				'/vm_test_helpers\.nim$' \
				'/integration/real_backend_test\.nim$' \
				'/integration/language_smoke_test\.nim$' \
				'/multi-replay/' \
				'/noir-space-ship/' \
				'/source-access/' \
				'/layout/mode_layout_test\.nim$' \
				'/request-panel/no_sidecar_manifests_test\.nim$'
		# real_backend_test / language_smoke_test / multi-replay /
		# noir-space-ship / source-access need `headless_session` or
		# `stdio_backend` (a real spawned backend process) — they are the
		# `vm-gui-headless` lane.
		# no_sidecar_manifests_test drives six recorder toolchains — it is the
		# `no-sidecar-manifests` lane.
		# mode_layout_test exercises JavaScript layout objects; vm-js includes
		# it separately so excluding its empty native body does not lose it.
		;;

	vm-js)
		# The native lane's set, minus what cannot compile or run under
		# `nim js`:
		{
			test_lane_files vm-native
			_tlf_find src/tests/gui/tests/layout 'mode_layout_test.nim'
		} | sort |
			_tlf_reject \
				'/agentic-coding/' \
				'/status-bar/certificate_indicator_native_test\.nim$' \
				'/welcome-screen/welcome_screen_recent_folders_test\.nim$' \
				'/request-panel/demo_recipe_vm_test\.nim$' \
				'/request-panel/python_request_panel_vm_test\.nim$' \
				'/request-panel/ruby_request_panel_vm_test\.nim$' \
				'/request-panel/php_request_panel_vm_test\.nim$' \
				'/request-panel/elixir_request_panel_vm_test\.nim$' \
				'/request-panel/js_request_panel_vm_test\.nim$' \
				'/request-panel/native_request_panel_vm_test\.nim$' \
				'/request-panel/remote_request_panel_vm_test\.nim$' \
				'/integration/recording_fixtures_test\.nim$' \
				'/request-panel/request_span_conformance_test\.nim$'
		# recording_fixtures_test exercises the real filesystem lookup of a
		# published recording (`std/os`'s `fileExists` has no JS backend); it
		# stays in `vm-native`, where the boundary it tests exists.
		# agentic-coding/* import std/osproc, whose `quoteShell` does not exist
		# on the JS target. `certificate_indicator_native_test.nim` (SB-1) is the
		# same error for the same reason and one more besides: it drives the
		# SHIPPED native platform instantiation (`host/desktop_native.nim`, a
		# hard `{.error.}` under `nim js`) against a real git repository, which
		# is the only way to prove the indicator's refresh triggers fire when
		# real facts move. Its backend-independent half is
		# `status-bar/certificate_indicator_vm_test.nim`, which carries no host
		# or filesystem dependency and DOES run in this lane on both backends —
		# the same split drawn for `test_platform_desktop_native` in `vm-unit`.
		# Rejecting it here rather than `when defined(js)`-guarding it is
		# deliberate: a suite compiled with its whole subject elided would report
		# green having asserted nothing.
		# `welcome_screen_recent_folders_test.nim` is the same
		# error through `src/common/trace_index` (osproc + db_sqlite), and it
		# exists as a separate file precisely so this rejection costs one
		# genuinely-native case instead of the 44 headless `WelcomeScreenVM`
		# cases that used to share its binary — see that file's header.
		# The request-panel suites read real `.ct` container
		# bytes through a zstd C FFI (and, for the remote one, `std/os` file
		# reads) that `nim js` has no equivalent for. All of them run in
		# `vm-native` and are registered in release_gate.nim's
		# CoreViewModelGateTests.
		;;

	vm-gui-headless)
		# The GUI suites that spawn a real backend process. Discovered from the
		# same tree as vm-native, keeping exactly what that lane rejects for
		# the headless_session / stdio_backend reason.
		{
			_tlf_find src/tests/gui/tests/integration '*_test.nim' |
				_tlf_reject '/language_smoke_mock_test\.nim$'
			_tlf_find src/tests/gui/tests/multi-replay '*_test.nim'
			_tlf_find src/tests/gui/tests/noir-space-ship '*_test.nim'
			# CTUI-4's source-access suite. It opens the `calc` and
			# `noir_space_ship` fixtures through a real `HeadlessDebugSession`
			# and asserts BOTH implementations of the source seam against the
			# same spawned `replay-server` — including the DAP `source` arm,
			# which needs a server on the other end of it.
			_tlf_find src/tests/gui/tests/source-access '*_test.nim'
		} | sort
		;;

	no-sidecar-manifests)
		echo src/tests/gui/tests/request-panel/no_sidecar_manifests_test.nim
		;;

	cli-record)
		# MINUS the suites that need the native backend: those are the
		# `cli-record-native` lane below.
		_tlf_find src/tests/cli '*_test.nim' |
			_tlf_reject_matching_file "${_TLF_NATIVE_BACKEND_CLI_RE}"
		;;

	cli-record-native)
		# The `ct record` CLI suites that need the native backend: the
		# `../codetracer-native-backend` checkout (recognize_vocabulary_pin
		# compares ct's recognition vocabulary with the backend's), a built
		# `ct-native-replay` on PATH (record_child_argv, recorder_env_e2e:
		# the real `ct` -> `db-backend-record` -> `ct-native-replay` chain with
		# only the recorder stubbed) and rr (record_portable_rr_e2e). A lane
		# of its own because of WHERE it can run: `cli-record` runs in the
		# WASM ViewModel job, which provisions none of these, so these suites
		# failed there on their missing prerequisites in every run that
		# reached the step (46036475105). `just test-cli-record-native` runs
		# this lane in `test-ui-tests-rr`, after that job's rr setup
		# (`ci/setup-rr-backend.sh`), `just test-gui` (which builds
		# `ct-native-replay`) and `just build-once` (`ct`).
		_tlf_find src/tests/cli '*_test.nim' |
			_tlf_keep_matching_file "${_TLF_NATIVE_BACKEND_CLI_RE}"
		;;

	ct-test-incremental)
		# BOTH prefixes. `test_*.nim` alone left the three `e2e_*.nim` suites
		# (12 cases, 52 assertions) dark: they are ordinary `unittest` suites
		# named after what they exercise rather than after the convention. That
		# is the failure mode this whole file exists to remove, so the glob
		# follows the directory, not the naming habit.
		#
		# AND THE INCREMENTAL SUITES THAT SIT ONE LEVEL UP. The directory rule
		# above reaches `src/ct_test/incremental/` and stops there, so
		# `src/ct_test/incremental_cli_test.nim` -- the argument-parsing
		# contract of `ct test --incremental`, 144 lines of ordinary `unittest`
		# over `incremental_cli` and `incremental/engine` -- ran in NO lane and
		# was caught by `ci/test/test-lane-coverage.sh`. It is a glob and not
		# an added path on purpose: the next `incremental_*_test.nim` written
		# beside it is covered without anyone editing this file, which is the
		# rule this whole file exists to enforce.
		#
		# `incremental_e2e_test.nim` is rejected because it belongs to
		# `ct-test-incremental-e2e`: it records with a real recorder sibling,
		# and this lane's recipe builds none. It is not dropped -- that lane
		# names it explicitly -- so the coverage guard still sees it.
		{
			_tlf_find src/ct_test/incremental 'test_*.nim' 'e2e_*.nim'
			_tlf_glob src/ct_test 'incremental_*_test.nim' |
				_tlf_reject '/incremental_e2e_test\.nim$'
		} | sort -u
		;;

	ct-test-incremental-e2e)
		# Separate from the lane above because these record with a real
		# recorder sibling; the incremental unit suites need no sibling at all.
		# One level deep on purpose: src/ct_test/incremental/e2e_*.nim are the
		# sibling-free unit suites and belong to the lane above.
		{
			echo src/ct_test/incremental_e2e_test.nim
			_tlf_glob src/ct_test 'e2e_*.nim'
		} | sort -u
		;;

	ct-test-certificates)
		# Globbed on the prefix, not enumerated, so a new certificate suite
		# runs on the next CI run without anyone editing this file — which is
		# the rule the whole file exists to enforce. The conformance-vector
		# walker in this lane needs the `test-certificates-spec` sibling repo
		# and fails loudly without it, rather than passing vacuously.
		_tlf_glob src/ct_test 'certificate*_test.nim'
		;;

	vm-recorder-gated)
		# The mirror image of `vm-unit`'s subtraction, and expressed the same
		# way so the two cannot disagree: a suite is recorder-gated iff it
		# imports `recorder_gate`, which is the module that exists to make the
		# missing-recorder outcome uniform and greppable. Selecting on the
		# dependency rather than on three filename families is what puts
		# `test_js_subdir_trace_vm.nim` in the lane whose runner builds a
		# recorder — see the note in `vm-unit`.
		# Extended to `headless_session` alongside `recorder_gate` so this stays
		# the exact complement of `vm-unit`'s subtraction — the two predicates
		# are one string, and a suite that needs a spawned `replay-server` but
		# no recorder still lands in the only lane whose recipe builds one.
		_tlf_find src/frontend/viewmodel/tests/unit 'test_*.nim' |
			_tlf_keep_matching_file '^[[:space:]]*import[[:space:]]+((\.\./)*recorder_gate|(\.\./)*headless_session)([[:space:],]|$)'
		;;

	cs-m8d-nix-completion)
		# One suite, run by its script against a profile it makes first.
		echo src/tests/cli/e2e_cs_m8d_nix_installed_tool_completes.nim
		;;

	cs-m8d-package-completion)
		# One suite, run by its script once per package root it unpacks.
		echo src/tests/cli/e2e_cs_m8d_package_root_completes.nim
		;;

	m16-release-gate)
		# ENUMERATED ON PURPOSE, and this is the one place that is defensible:
		# ci/test/m16-release-gate.sh runs these in a fixed order, wraps
		# `run_orchestration_test.nim` in a per-file `GLIBC_TUNABLES` override,
		# and gates the last two behind CT_M16_HEAVY. A glob cannot express
		# any of that. The list here must mirror that script; the coverage
		# guard's existence check is what catches the two drifting apart.
		printf '%s\n' \
			src/ct_test/release_gate_test.nim \
			src/ct_test/ct_test.nim \
			src/ct_test/contracts_test.nim \
			src/ct_test/discovery_test.nim \
			src/ct_test/run_store_test.nim \
			src/ct_test/run_orchestration_test.nim \
			src/ct_test/planted_starts_test.nim \
			src/ct_test/nim_lexer_test.nim \
			src/ct_test/nim_unittest_provider_test.nim \
			src/ct_test/python_providers_test.nim \
			src/ct_test/rust_libtest_provider_test.nim \
			src/ct_test/playwright_provider_test.nim \
			src/ct_test/m13_harness_outcomes_test.nim \
			src/frontend/viewmodel/tests/unit/test_test_explorer_vm.nim \
			src/frontend/viewmodel/tests/unit/test_editor_test_controls_m4.nim \
			src/ct_test/m13_smart_contract_harnesses_test.nim \
			src/tests/gui/tests/integration/language_smoke_test.nim
		;;

	ct-providers)
		# Enumerated: ci/test/ct-providers.sh interleaves these with sibling
		# recorder builds and per-language environment setup.
		printf '%s\n' \
			src/ct_test/cpp_providers_test.nim \
			src/ct_test/m11_native_languages_test.nim \
			src/ct_test/m12_fallback_languages_test.nim \
			src/ct_test/noir_providers_test.nim \
			src/ct_test/js_providers_test.nim \
			src/ct_test/ruby_providers_test.nim \
			src/ct_test/cs_m14_ct_test_collects_through_entry_test.nim \
			src/ct_test/ct_test_collects_own_unittest_test.nim \
			src/ct_test/ct_test_runs_each_own_test_alone_test.nim \
			src/ct_test/contracts_test.nim \
			src/ct_test/discovery_test.nim \
			src/ct_test/run_orchestration_test.nim \
			src/ct_test/release_gate_test.nim
		;;

	visual-replay-gate)
		# Enumerated: ci/test/visual-replay-gate-report.py maps each of these
		# paths to a specific row of the published gate report, so the set is
		# part of a contract with the report and not merely a directory.
		# (The gate also runs seven `tests/test_*.nim` files inside the
		# codetracer-visual-replay SIBLING repo; those are that repo's files
		# and are not part of this repo's coverage question.)
		printf '%s\n' \
			src/tests/gui/tests/frame-viewer/frame_viewer_vm_test.nim \
			src/tests/gui/tests/frame-viewer/visual_replay_layout_test.nim \
			src/tests/gui/tests/frame-viewer/visual_player_lifecycle_test.nim \
			src/tests/gui/tests/frame-viewer/video_player_vm_test.nim \
			src/tests/gui/tests/frame-viewer/video_player_polish_test.nim \
			src/tests/gui/tests/debug-controls/live_mcr_debug_controls_test.nim
		;;

	agentic-headless)
		# Enumerated: scripts/test-codetracer-agentic-headless.sh runs these
		# interleaved with Agent Harbor's own contract E2E tests.
		printf '%s\n' \
			src/tests/gui/tests/agentic-coding/agent_service_m3_test.nim \
			src/tests/gui/tests/agentic-coding/agentic_vm_m4_test.nim \
			src/tests/gui/tests/agentic-coding/agentic_deepreview_m5_test.nim \
			src/tests/gui/tests/agentic-coding/agentic_headless_m6_test.nim \
			src/tests/gui/tests/agentic-coding/agentic_provider_mode_m8_test.nim \
			src/tests/gui/tests/agent-activity/agent_activity_vm_test.nim \
			src/tests/gui/tests/agent-workspace/agent_workspace_vm_test.nim \
			src/tests/gui/tests/vcs/vcs_vm_test.nim \
			src/tests/gui/tests/deepreview/deepreview_vm_test.nim \
			src/tests/gui/tests/agent-activity-deepreview/agent_activity_rollup_removal_test.nim \
			src/frontend/viewmodel/tests/unit/test_collab_signal_registry.nim
		;;

	agent-api-contract)
		echo src/ct/agent_session_api_contract_test.nim
		;;

	bpf)
		# `just test-bpf` fans out to four recipes, one per file; each needs
		# different capabilities, so they stay separate recipes. Discovery over
		# the directory keeps the SET honest even though the recipes are named.
		_tlf_find src/ct/ci '*_test.nim'
		;;

	book-isonim)
		_tlf_find docs/book-isonim/tests 'test_*.nim'
		;;

	docking-layout)
		# The package's suites, against a sample product of their own
		# (`tests/sample_panes.nim`), never CodeTracer's catalogue.
		_tlf_find libs/ct-docking-layout/tests 'test_*.nim'
		;;

	tui)
		# The Tier-1 suites (`_tlf_tui_tier1_candidates` says where they are
		# discovered and why there), MINUS the ones that record a native
		# program under rr: those are the `tui-native` lane below. Selected by
		# what the file IMPORTS, not by its name, so the next suite that
		# reaches for `fixtures/native_recording` moves with no edit here.
		_tlf_tui_tier1_candidates |
			_tlf_reject_matching_file "${_TLF_NATIVE_RECORDING_IMPORT_RE}"
		;;

	tui-native)
		# The Tier-1 suites that open an rr recording of a native program:
		# every one that imports `fixtures/native_recording`, which records
		# `codetracer-native-test-programs` with rr and replays it through
		# `ct-native-replay` (`../codetracer-native-backend`). Same directories
		# and same flags as `tui`; a lane of its own because of WHERE it can
		# run. rr does not work on the generic Linux CI hosts the `tui-tests`
		# job runs on (`rr record /bin/true` hangs there), and that job builds
		# no `ct-native-replay`, so in the `tui` lane these suites skipped every
		# case and the lane — which fails an all-skipped file — was red
		# (codetracer-pm
		# `issues/2026-11-09-tui-job-runs-plat60-and-plat65-without-their-prerequisites.md`).
		# `just test-tui-native` runs this lane in `test-ui-tests-rr`, the job
		# the workflow routes rr work to: it sets rr up
		# (`ci/setup-rr-backend.sh`), clones the native test programs, and
		# builds `ct-native-replay` through `just test-gui` first.
		# `ci/test/native-recording-suites-run-where-rr-is-test.py` holds every
		# job that runs such a suite to those prerequisites.
		_tlf_tui_tier1_candidates |
			_tlf_keep_matching_file "${_TLF_NATIVE_RECORDING_IMPORT_RE}"
		;;

	gpui-shell)
		# Discovery. `src/frontend/gpui/tests/` holds only PLAT-20's suites and
		# the vendored gpui-kit fixtures they read; the glob is the whole rule.
		#
		# The two CROSS-front-end suites are NOT here: they need the terminal
		# projection as well, so they live in `src/frontend/tui/tests/` and run
		# in the `tui` lane, which is the one that links `isonim_tui`. Putting
		# them here would mean giving this lane the grammar archive and the
		# tree-sitter link flags, i.e. giving the GPUI lane a terminal
		# renderer, which is exactly what the split forbids.
		#
		# MINUS the suites that open an rr recording of a native program
		# (every one that imports `fixtures/native_recording`): they are the
		# `gpui-native` lane below, for the reason `tui-native` exists.
		_tlf_glob src/frontend/gpui/tests 'test_*.nim' |
			_tlf_reject_matching_file "${_TLF_NATIVE_RECORDING_IMPORT_RE}"
		;;

	gpui-native)
		# The GPUI suites that open an rr recording of a native program: every
		# one under `src/frontend/gpui/tests/` that imports
		# `fixtures/native_recording` (PLAT-60's Low Level Code pane over a C
		# program). They need rr, `ct-native-replay` and the native test
		# programs, none of which the `gpui-shell` hosts have, so there they
		# skipped every case. `just test-gpui-native` builds `ct-native-replay`
		# and the GPUI binary first; CI runs it in `test-ui-tests-rr`, the job
		# the workflow routes rr work to, after its rr setup and `just
		# test-gui`. `ci/test/native-recording-suites-run-where-rr-is-test.py`
		# holds every job that runs such a suite to those prerequisites.
		_tlf_glob src/frontend/gpui/tests 'test_*.nim' |
			_tlf_keep_matching_file "${_TLF_NATIVE_RECORDING_IMPORT_RE}"
		;;

	zgui)
		_tlf_glob src/frontend/zgui/tests 'test_*.nim'
		;;

	agent-harbor-gpui-captures)
		# CTF-P1b. `test_ctf_p1b_gpui_capture_matches_web_layout.nim` reads the
		# git-ignored GPUI window captures `ci/test/ctf-p1b-gpui-story-capture.sh`
		# takes on GuiAssert's headless sway (`build/ctf-p1b/gpui/`) and the
		# committed web record, so it is not in `gpui-shell`, whose recipe opens
		# no window. `just ctf-p1b-gpui-captures` captures first and then runs
		# this lane. In CI the `gpui-window-captures` shards take the captures in
		# shares and its `ctf-p1b-gpui-layout` job runs this lane over the union.
		# CTF-P1c's `test_ctf_p1c_gpui_capture_matches_web_layout_at_moments.nim`
		# is the same check over the playback stories at each named moment
		# (`build/ctf-p1c/gpui/`, which the same recipe takes); the shared
		# judge, `ctf_layout_judge.nim`, is not a `test_*` file and runs alone
		# in no lane.
		_tlf_glob src/tests/visual/agent_harbor 'test_*.nim'
		;;

	screen-oracle)
		# PLAT-39. Discovery over the oracle's own directory, so the next suite
		# the oracle grows is in a lane on the day it is written — the two that
		# exist sat in NO lane (`ci/test/test-lane-coverage.sh` said so) and
		# were run only by `just plat39-record-gate` and the case-floor gate.
		# `test_screen_oracle.nim` reads the six gitignored Electron captures
		# and the two gitignored GPUI window frames, and needs `tesseract`; its
		# prerequisites are `just plat35-capture-electron` and `just
		# plat37-capture` (which exports the windowed frames to
		# `captures/gpui/`), exactly as the floors recipe's declared deferral
		# says. `test_plat39_record.nim` asserts the committed record
		# and runs anywhere.
		_tlf_glob src/tests/visual/screen_oracle 'test_*.nim'
		;;

	scenario-stages)
		# The stage tool's own suites, run first by every scenario lane. The
		# first of them, `stage_cache_test.nim`, sat in NO lane and failed
		# lint-nim's coverage check in run 44612896066; discovery over the
		# directory keeps the next one in this lane.
		_tlf_glob src/tests/scenarios/stages '*_test.nim'
		;;

	scenario-bindings)
		# The GPUI binding's own suites, over committed frames of the window.
		# The first, `code_digits_test.nim` (fb2e27b09ad), sat in NO lane and
		# failed test-lane-coverage; discovery over the directory keeps the
		# next one in this lane.
		_tlf_glob src/tests/scenarios/bindings/guiassert '*_test.nim'
		;;

	scenario-term-bindings)
		# The editor bindings' own suites, over screens the editors draw.
		_tlf_glob src/tests/scenarios/bindings/termassert '*_test.nim'
		;;

	ui-selection)
		# PLAT-1's end-to-end suites. They live OUTSIDE every discovery glob an
		# existing lane owns, and that placement is deliberate rather than
		# tidy-mindedness: both files need artefacts no other lane guarantees --
		# `src/build-debug/bin/ct`, `build/bin/codetracer-tui`,
		# `../codetracer-launcher/out/launcher` and `node` -- so putting them
		# under `src/ct/` or `src/frontend/tui/tests/` would silently add those
		# prerequisites to a lane whose recipe does not build them, and the
		# failure would read as a broken test rather than as a missing build.
		# `just test-ui-selection` names all four.
		_tlf_find src/tests/ui_selection 'test_*.nim'
		;;

	ct-host-admission)
		# `ct host`'s admission rule (CLI/ct/host.md, "Admission") and its
		# per-client session isolation ("Sessions are isolated") and its lifetime
		# ("Corner Cases": it ends what it started however it ends), against
		# the real `ct host` and the node index it starts. Like `ui-selection`
		# it needs a built `src/build-debug/bin/ct` (or CODETRACER_CT_BIN),
		# `node` and socket.io-client, which is why it is a lane of its own
		# rather than part of `ct-trace-units`, whose recipe builds neither.
		# `just test-ct-host-admission` builds them. The import refusal suite
		# (`ct host` naming a container it cannot read, CLI/ct/host.md and
		# ctfs-container.md) is here for the same reason: it is about the real
		# binary's exit and output, which only a built `ct` can show.
		_tlf_find src/tests/ct_host 'test_*.nim'
		;;

	ct-host-manifest)
		# `ct host --manifest` choosing the slice of a recording manifest it
		# imports (CLI/ct/host.md, "The start position"), against the real
		# `ct host` and the node index it starts. Its own directory and lane for
		# the reason `ct-host-admission` has one: it needs a built
		# `src/build-debug/bin/ct` (or CODETRACER_CT_BIN), `node` and
		# socket.io-client. `just test-ct-host-manifest` builds them.
		_tlf_find src/tests/ct_host_manifest 'test_*.nim'
		;;

	tui-real-emulators)
		# The real emulators (Terminal-Adaptation §13.4): discovery over the
		# lane's own directory, which no Tier-1 or Tier-2 glob reaches (both
		# are one level deep under `tests/`, or `real_terminal/`).
		_tlf_find src/frontend/tui/tests/real_emulators 'test_*.nim'
		;;

	tui-real-terminal)
		# CTUI-0 declares this lane with one suite in it, and the emptiness it
		# is avoiding is the point: `run-nim-test-lane.sh` fails a lane that
		# matched no files, so a lane declared ahead of its tests would be red
		# from the day it was written — and the alternative, a recipe that
		# reports success over zero files, is the vacuous pass the whole
		# lane library exists to prevent. CTUI-2 fills it out with the
		# cross-tier snapshot-equivalence suites; discovery means those arrive
		# without an edit here.
		_tlf_find src/frontend/tui/tests/real_terminal 'test_*.nim'
		;;

	*)
		echo "test_lane_files: unknown lane '$1'" >&2
		return 1
		;;
	esac
}

# Platform eligibility is independent of discovery: coverage inventories must
# continue to claim Linux suites on every host. Keep the reason here, beside
# lane data, so every runner uses the same decision.
# An empty reason means eligible on the supplied uname -s host.
test_lane_file_skip_reason() {
	local file="$1" host="$2"
	case "${file}" in
	src/tests/ct_host/test_ct_host_killed_leaves_no_process_behind.nim)
		[ "${host}" = Linux ] || printf '%s\n' linux-only
		;;
	esac
	return 0
}

# test_lane_all_files — the union of every lane's files, sorted, unique.
test_lane_all_files() {
	local id
	while read -r id; do
		[ -n "${id}" ] || continue
		test_lane_files "${id}"
	done < <(test_lane_ids) | sort -u
}
