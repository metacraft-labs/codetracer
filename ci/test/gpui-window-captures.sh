#!/usr/bin/env bash
# gpui-window-captures.sh — RE-TAKE the GPUI window's measurements on a real
# compositor and assert them, end to end, from nothing but a checkout.
#
#   bash ci/test/gpui-window-captures.sh [plat45] [plat47] [plat48] [plat68] [plat69] [plat59] [plat70a] [plat70b] [m71] [vcsoffloop] [flowfirst] [plugins]
#   just gpui-window-captures                 # all nine
#   bash ci/test/gpui-window-captures.sh --shim-only    # step 1 only: the
#                                             # windowed shim and the virtual
#                                             # pointer (CI's ct-build job)
#   bash ci/test/gpui-window-captures.sh --build-only   # steps 1-2 only: the
#                                             # windowed shim and front-end the
#                                             # GPUI scenario lane opens (the CI
#                                             # shards that take no captures)
#
# The GPUI window suites (`test_plat45_three_media.nim`,
# `test_plat47_gpui_window.nim`, `test_plat48_gpui_window.nim`,
# `test_plat68_cua_window.nim`, `test_plat70a_gpui_window.nim`,
# `test_plat70b_gpui_window.nim`, `test_m71_gpui_window.nim`) assert
# COMMITTED records measured off a real window on a headless sway. A record
# nobody re-takes stops describing the product the first time the window
# changes — which is how PLAT-45's and PLAT-47's records came to predate the
# top bar. This script is what re-takes them, and it is a CI job
# (`gpui-window-captures` in `.github/workflows/codetracer.yml`), so on every
# run the committed record is REPLACED by a fresh measurement of this commit's
# window and the suite asserts that, not the file a person last committed.
#
# For each capture named (default: all of them):
#   1. isonim-gpui's WINDOWED shim (`--features gpui-backend`) and its
#      `build/virtual-pointer`, built in isonim-gpui's own dev shell — the
#      shell that declares the X/Wayland link libraries and the compositor
#      tools (sway, grim, wtype);
#   2. `build/bin/codetracer-gpui-window`, this checkout's GPUI front-end
#      pinned to that shim (`-d:gpuiShimPath`);
#   3. the recordings the drivers open (`calc`, `call_pages` for PLAT-47,
#      `wide_lines` for PLAT-70a and `multi_root` for M71),
#      recorded by the terminal lanes' own fixture provider when absent, and
#      the terminal front-end where a capture drives it (PLAT-45's three
#      media, PLAT-48's terminal-saved layout);
#   4. the capture (`ci/test/plat4N-…window…`) on a headless sway, the record
#      step that measures its frames into `src/tests/visual/…json`, and the
#      Nim suite that asserts that record.
#
# `plat69` is the other shape: GuiAssert scenarios
# (`ci/test/plat69-window-chrome.sh`) that drive the window through its title
# bar on GuiAssert's own sway target and assert what the compositor reports
# live — there is no committed record to re-take. It needs the GuiAssert
# checkout (`GUI_ASSERT_DIR`, default `../GuiAssert`) and, for the desktop
# half of `plat69-initial-window`, `just build-once`'s `ct` and Electron
# bundle. `PLAT69_SCENARIOS` names some of its scenarios (default: all).
#
# Prerequisites it does not build are refused BY NAME: the isonim-gpui
# checkout (`ISONIM_GPUI_DIR`, default `../isonim-gpui`), `nix`, `nim`,
# `tesseract`, and `REPLAY_SERVER_BIN` (default: the one `just build-once`
# leaves in `src/build-debug-repro/bin`). Run it inside this repo's dev shell.
#
# `GPUI_WINDOWED_TARGET_DIR` overrides where the windowed shim is built
# (default `<isonim-gpui>/rust/target/windowed`, kept apart from
# `target/debug`, the featureless shim every other consumer links).
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${root}" || exit 1
WS="$(cd "${root}/.." && pwd)"
ISONIM_GPUI="$(cd "${ISONIM_GPUI_DIR:-${WS}/isonim-gpui}" 2>/dev/null && pwd)"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

# CT_GPUI_SHIM_PREBUILT=1: the windowed shim and the virtual pointer are
# already in place (CI's shards restore them from the ct-build job), so step 1
# is skipped and only checked.
build_only=0
shim_only=0
case "${1:-}" in
--build-only)
	build_only=1
	shift
	;;
--shim-only)
	shim_only=1
	shift
	;;
esac
which=("$@")
[ "${#which[@]}" -gt 0 ] || which=(plat45 plat47 plat48 plat59 plat68 plat69 plat70a plat70b m71 vcsoffloop flowfirst plugins)
for w in "${which[@]}"; do
	case "${w}" in
	plat45 | plat47 | plat48 | plat59 | plat68 | plat69 | plat70a | plat70b | m71 | vcsoffloop | flowfirst | plugins) ;;
	*) fail "unknown capture '${w}' (plat45, plat47, plat48, plat59, plat68, plat69, plat70a, plat70b, m71, vcsoffloop, flowfirst, plugins)" ;;
	esac
done

[ -n "${ISONIM_GPUI}" ] && [ -d "${ISONIM_GPUI}/rust/gpui-nim-shim" ] ||
	fail "no isonim-gpui checkout at ${ISONIM_GPUI_DIR:-${WS}/isonim-gpui}"
for tool in nix nim tesseract python3; do
	command -v "${tool}" >/dev/null 2>&1 || fail "'${tool}' is not on PATH (run inside the dev shell)"
done
# The build's output root FIRST (`CODETRACER_BUILD_DIR`, which the dev shell
# sets and which may name another checkout's build), then this checkout's own
# `src/build-debug-repro`.
_ct_replay_default="${CODETRACER_BUILD_DIR:-${root}/src/build-debug-repro}/bin/replay-server"
[ -x "${_ct_replay_default}" ] ||
	_ct_replay_default="${root}/src/build-debug-repro/bin/replay-server"
export REPLAY_SERVER_BIN="${REPLAY_SERVER_BIN:-${_ct_replay_default}}"
[ -x "${REPLAY_SERVER_BIN}" ] || fail "no replay-server at ${REPLAY_SERVER_BIN} (just build-once)"

# ---- 1. the windowed shim and the virtual pointer, in isonim-gpui's shell ---
target="${GPUI_WINDOWED_TARGET_DIR:-${ISONIM_GPUI}/rust/target/windowed}"
shim="${target}/debug/libgpui_nim_shim.so"
if [ "${CT_GPUI_SHIM_PREBUILT:-0}" = 1 ]; then
	echo "=== isonim-gpui: the windowed shim and build/virtual-pointer are prebuilt (CT_GPUI_SHIM_PREBUILT=1)"
	[ -x "${ISONIM_GPUI}/build/virtual-pointer" ] ||
		fail "CT_GPUI_SHIM_PREBUILT=1, but there is no ${ISONIM_GPUI}/build/virtual-pointer"
else
	echo "=== isonim-gpui: the windowed shim (${target}) and build/virtual-pointer"
	gcroot=()
	[ -n "${CT_GCROOT_DIR:-}" ] && gcroot=(--profile "${CT_GCROOT_DIR}/isonim-gpui-shell")
	(cd "${ISONIM_GPUI}" && nix develop ${gcroot[@]+"${gcroot[@]}"} --command bash -c \
		"cd rust && CARGO_TARGET_DIR='${target}' cargo build --features gpui-backend &&
		 cd .. && bash scripts/build-virtual-pointer.sh") ||
		fail "could not build isonim-gpui's windowed shim or its virtual pointer"
fi
[ -f "${shim}" ] || fail "the windowed shim is not at ${shim}"
if [ "${shim_only}" = 1 ]; then
	echo "gpui-window-captures: built ${shim} and build/virtual-pointer (--shim-only)"
	exit 0
fi

# ---- 2. this checkout's GPUI front-end, pinned to that shim -----------------
echo "=== build/bin/codetracer-gpui-window against ${shim}"
mkdir -p build/bin
nim c --hints:off --warnings:off --mm:orc -d:release -d:ctCheckoutFonts \
	--path:src/frontend/viewmodel \
	--nimcache:build/nimcache/codetracer-gpui-window \
	"-d:gpuiShimPath=${shim}" \
	-o:build/bin/codetracer-gpui-window src/frontend/gpui/main.nim ||
	fail "could not build the windowed codetracer-gpui"
if [ "${build_only}" = 1 ]; then
	echo "gpui-window-captures: built build/bin/codetracer-gpui-window (--build-only)"
	exit 0
fi

# ---- 3. the recordings -------------------------------------------------------
#
# Which recordings each capture opens, and their specs, are
# `window_capture_fixtures.nim`'s: most are not in the provider's declared
# corpus, so a name alone cannot be resolved (`test_window_capture_fixtures.nim`
# asserts every capture's recordings resolve). The provider reuses a recording
# whose program is unchanged, so this is cheap when they already exist.
#
# plat59 is not one of them: it opens the committed gl_scene recording
# (visual_fixture.nim), which nothing here records, and the recorder's
# `WindowCaptures` does not list it. Passing it failed the whole step with
# "unknown capture 'plat59'" whenever the default list ran.
recorded=()
for w in "${which[@]}"; do
	[ "$w" = plat59 ] || recorded+=("$w")
done
if [ "${#recorded[@]}" -gt 0 ]; then
	echo "=== recording the fixtures ${recorded[*]} open"
	nim c -r --hints:off --warnings:off --path:src/frontend/tui/tests \
		--nimcache:build/nimcache/window-capture-fixtures \
		-o:build/window-capture-fixtures \
		src/frontend/tui/tests/fixtures/window_capture_fixtures.nim "${recorded[@]}" ||
		fail "could not record the fixtures ${recorded[*]} open"
fi

# ---- 3b. the no-display refusal, with the binary that CAN open a window -----
#
# `codetracer-gpui` linked to the WINDOWED shim, with no `DISPLAY` and no
# `WAYLAND_DISPLAY`, used to wait forever in silence: GPUI picks its headless
# platform, which opens no window and so never closes one
# (`codetracer-pm/issues/2026-10-01-gpui-launch-is-silent-when-no-window-can-open.md`).
# It must now refuse by kind with exit 3 (`codetracer-pm/spec/CLI/ct/
# ui-selection.md` §8a). This is the only lane that builds a windowed binary
# outside a compositor, so the case lives here; the featureless kind is
# `src/frontend/gpui/tests/test_gpui_window_refusal.nim`'s, in `gpui-shell`.
# `timeout` keeps the old failure mode a red step rather than a hung job, and
# the rc is captured directly, never through a pipe.
echo "=== the windowed binary refuses a launch with no graphical session"
refusal_err="$(mktemp "${root}/build/gpui-window-refusal.XXXXXX")"
# Step 3 recorded `calc`, so the glob matches; its first match is the trace.
refusal_trace=(test-logs/tui-fixtures/calc-*)
LD_LIBRARY_PATH="${CODETRACER_GPUI_RUNTIME_LIB_PATH:-}:${LD_LIBRARY_PATH:-}" \
	timeout 120 env -u DISPLAY -u WAYLAND_DISPLAY -u ZED_HEADLESS \
	build/bin/codetracer-gpui-window --quit-after-ms=5000 \
	"${refusal_trace[0]}" \
	>/dev/null 2>"${refusal_err}"
refusal_rc=$?
cat "${refusal_err}"
grep -q '^codetracer-gpui: no graphical session' "${refusal_err}" &&
	[ "${refusal_rc}" -eq 3 ] || {
	rm -f "${refusal_err}"
	fail "the windowed binary with no display exited ${refusal_rc} without the
      'no graphical session' refusal (expected exit 3 and that line on stderr)"
}
rm -f "${refusal_err}"

# ---- 4. capture, measure, assert --------------------------------------------
export ISONIM_GPUI_DIR="${ISONIM_GPUI}" CODETRACER_WINDOW_BIN_PINS_SHIM=1
export CODETRACER_REPO_ROOT="${root}"
# shellcheck source=/dev/null
. ci/lib/test-lane-files.sh

suite() {
	# suite <lane> <file>: one Nim suite, compiled with its lane's flags.
	local lane="$1" file="$2" name
	name="$(basename "${file}" .nim)"
	# shellcheck disable=SC2046  # the flag string must word-split
	nim c -r --hints:off --warnings:off $(test_lane_extra_flags "${lane}") \
		--nimcache:"build/nimcache/gpui-window-captures-${name}" \
		-o:"build/gpui-window-captures-${name}" "${file}"
}

in_compositor_shell() {
	# The capture runs in isonim-gpui's dev shell (sway, grim, wtype,
	# wayland-info come first on its PATH); this shell's PATH (tesseract,
	# python3, nim) is appended, and the environment is inherited.
	local outer="${PATH}"
	(cd "${ISONIM_GPUI}" && nix develop --command bash -c \
		"export PATH=\"\$PATH:${outer}\"; cd '${root}' && $*")
}

failed=()
for w in "${which[@]}"; do
	echo "=== ${w}"
	case "${w}" in
	plat48)
		# The last case opens a layout the TERMINAL saved, so the terminal
		# front-end is built too (`build-tui` runs `tui-prereqs`).
		just build-tui &&
			in_compositor_shell "bash ci/test/plat48-gpui-window.sh" &&
			python3 ci/test/plat48_gpui_window.py record &&
			suite gpui-shell src/frontend/gpui/tests/test_plat48_gpui_window.nim ||
			failed+=("${w}")
		;;
	plat47)
		in_compositor_shell "bash ci/test/plat47-gpui-window.sh" &&
			python3 ci/test/plat47_gpui_window.py record &&
			suite gpui-shell src/frontend/gpui/tests/test_plat47_gpui_window.nim ||
			failed+=("${w}")
		;;
	plat69)
		# PLAT-69: the top bar as the window's title bar, on GuiAssert's
		# sway target; the scenarios assert the compositor's readings live.
		# shellcheck disable=SC2086  # the scenario names must word-split
		bash ci/test/plat69-window-chrome.sh ${PLAT69_SCENARIOS:-} ||
			failed+=("${w}")
		;;
	plat68)
		# PLAT-68: the CUA editing sequence typed by `wtype` into the edit
		# window; the record is the file on disk and every key's canonical
		# name as the edit arm decoded it. No recording is opened.
		in_compositor_shell "CODETRACER_PLAT68_ISONIM_GPUI='${ISONIM_GPUI}' bash ci/test/plat68-cua-window.sh" &&
			bash ci/test/plat68-cua-window.sh --record &&
			suite gpui-shell src/frontend/gpui/tests/test_plat68_cua_window.nim ||
			failed+=("${w}")
		;;
	vcsoffloop)
		# The window answers a key while the VCS pane's git is held by a
		# fake git first on PATH; the record is the window's own trace order.
		in_compositor_shell "CODETRACER_VCSOFF_ISONIM_GPUI='${ISONIM_GPUI}' bash ci/test/gpui-vcs-off-loop-window.sh" &&
			bash ci/test/gpui-vcs-off-loop-window.sh --record &&
			suite gpui-shell src/frontend/gpui/tests/test_gpui_vcs_off_loop_window.nim ||
			failed+=("${w}")
		;;
	flowfirst)
		# The window maps before the first stop's flow answers: the flow's
		# answer held by a proxy in front of the replay-server; the record is
		# sway's tree while it is held and the window's own trace order.
		in_compositor_shell "CODETRACER_FLOWFIRST_ISONIM_GPUI='${ISONIM_GPUI}' bash ci/test/gpui-flow-first-window.sh" &&
			bash ci/test/gpui-flow-first-window.sh --record &&
			suite gpui-shell src/frontend/gpui/tests/test_gpui_flow_first_window.nim ||
			failed+=("${w}")
		;;
	plugins)
		# Installed plugins in the window (Extensibility-Model §11): the
		# `acme-tools` test package installed as a component, consent, one
		# process for both plugins, a docked pane, a command, a restart,
		# `--no-extensions`, the input defences, a plugin pane's keys and
		# click and its decorations, and the `ct-lens` package's three
		# plugins; the record is the window's own trace, the process table
		# and OCR of its frames.
		in_compositor_shell "CODETRACER_PLUGINS_ISONIM_GPUI='${ISONIM_GPUI}' bash ci/test/gpui-plugins-window.sh" &&
			bash ci/test/gpui-plugins-window.sh --record &&
			suite gpui-shell src/frontend/gpui/tests/test_gpui_plugins_window.nim ||
			failed+=("${w}")
		;;
	plat59)
		# The Video Player's frames on the `gl_scene` visual recording: its
		# tab pressed by the virtual pointer, frame 30 and the last frame by
		# real keys. Linux has no off-screen GPUI renderer, so these are the
		# window's pixels. Needs what the desktop's Visual Replay needs: ct-mcr
		# and ct_gfx_player.
		# shellcheck disable=SC1090,SC1091 # written by the script just run
		if ! bash ci/test/visual-replay-tools.sh build/plat59-tools.env ||
			! . build/plat59-tools.env; then
			failed+=("${w}")
			continue
		fi
		# The committed gl_scene recording (the examples/recordings submodule).
		[ -f examples/recordings/mcr/linux-x86_64/visual-gl-scene/gfx_stream/gfx_frames.idx ] || {
			echo "gpui-window-captures: the gl_scene recording is not checked out (git submodule update --init examples/recordings)" >&2
			failed+=("${w}")
			continue
		}
		in_compositor_shell "bash ci/test/plat59-gpui-window.sh" &&
			python3 ci/test/plat59_gpui_window.py record &&
			suite gpui-shell src/frontend/gpui/tests/test_plat59_gpui_window.nim ||
			failed+=("${w}")
		;;
	plat70a)
		# PLAT-70 Part A: the editor and Terminal Output on `wide_lines`,
		# scrolled sideways by the virtual pointer's `hwheel`, Shift + wheel
		# and a press on the editor's bar.
		in_compositor_shell "bash ci/test/plat70a-gpui-window.sh" &&
			python3 ci/test/plat70a_gpui_window.py record &&
			suite gpui-shell src/frontend/gpui/tests/test_plat70a_gpui_window.nim ||
			failed+=("${w}")
		;;
	m71)
		# M71 (codetracer#838): the State, Files and VCS panes of
		# `multi_root`, in a layout where all three overflow, scrolled by the
		# virtual pointer's wheel and the State bar pressed.
		in_compositor_shell "bash ci/test/m71-gpui-window.sh" &&
			python3 ci/test/m71_gpui_window.py record &&
			suite gpui-shell src/frontend/gpui/tests/test_m71_gpui_window.nim ||
			failed+=("${w}")
		;;
	plat70b)
		# PLAT-70 Part B: the Event Log on `wide_lines` — a cut cell hovered
		# and a fitting one, its `…` pressed twice, the `#` separator dragged.
		in_compositor_shell "bash ci/test/plat70b-gpui-window.sh" &&
			python3 ci/test/plat70b_gpui_window.py record &&
			suite gpui-shell src/frontend/gpui/tests/test_plat70b_gpui_window.nim ||
			failed+=("${w}")
		;;
	plat45)
		# The three-media suite also reads the SHIPPED featureless binary's
		# dock document and opens the terminal on `calc`, so it needs
		# `just build-gpui` (over isonim-gpui's featureless shim) and the
		# terminal's prerequisites as well as the window's frames.
		# CT_GPUI_FEATURELESS_SHIM_PREBUILT=1: the visual-replay-tools job
		# built that shim (about 9.5 minutes here otherwise).
		if [ "${CT_GPUI_FEATURELESS_SHIM_PREBUILT:-0}" = 1 ] &&
			[ -e "${ISONIM_GPUI}/rust/target/debug/libgpui_nim_shim.so" ]; then
			echo "=== plat45: isonim-gpui's featureless shim is prebuilt (CT_GPUI_FEATURELESS_SHIM_PREBUILT=1)"
		else
			(cd "${ISONIM_GPUI}" && nix develop --command bash -c "cd rust && cargo build")
		fi &&
			ISONIM_GPUI_SHIM_DIR="${ISONIM_GPUI}/rust/target/debug" just build-gpui &&
			just tui-prereqs &&
			in_compositor_shell "CODETRACER_PLAT45_BIN='${root}/build/bin/codetracer-gpui-window' bash ci/test/plat45-arrangement-window.sh" &&
			just plat45-window-record &&
			ISONIM_GPUI_SHIM_DIR="${ISONIM_GPUI}/rust/target/debug" \
				suite tui src/frontend/tui/tests/test_plat45_three_media.nim ||
			failed+=("${w}")
		;;
	esac
	# What moved in the committed record, for a reader of the log: the suite
	# above is the verdict; this is the evidence.
	git --no-pager diff --stat -- src/tests/visual/ || true
done

if [ "${#failed[@]}" -gt 0 ]; then
	echo "gpui-window-captures: FAILED: ${failed[*]}"
	exit 1
fi
echo "gpui-window-captures: ${which[*]} re-taken and asserted"
