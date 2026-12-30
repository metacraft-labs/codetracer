#!/usr/bin/env bash
# gpui-window-capture.sh — one `codetracer-gpui` window, opened on a real
# window system, framed once it has SETTLED. Sourced by the pane capture
# lanes (`ci/test/plat40-panes-window.sh`, `ci/test/plat41-panes-window.sh`,
# `ci/test/plat42-surfaces-window.sh`, `ci/test/plat45-arrangement-window.sh`);
# it defines functions and sets nothing until one is called.
#
# The caller sets, before calling `capture_window`:
#   BIN            the windowed binary (built with -d:gpuiShimPath)
#   OUT            the directory frames and records go to
#   TRACE          the recording to open
#   OPS            the `--replay-ops` spec
#   FRAME_W/H      the window's size (default 1920x1080)
#
# THE FRAME IS TAKEN WHEN THE WINDOW HAS SETTLED, NOT AFTER A FIXED DELAY:
# two consecutive byte-identical, non-blank grabs, polled every POLL_S. A
# fixed sleep was measured to produce black frames at this host's load.
#
# TWO GRABS, ONE FRAME FORMAT. On Linux a grab is `grim` over the headless
# compositor's whole output. On macOS there is no compositor to photograph:
# a grab is `plat37_macos_window_capture capture --owner=<the binary>`, which
# attests the window through `CGWindowListCopyWindowInfo` and captures that
# window's OWN surface through ScreenCaptureKit, in device pixels. The
# device-pixel PNG is downscaled to the window's POINT extent
# (`<id>.points.png`, the frame `plat37-macos-window-capture.sh` grades,
# because the readers' constants are 1x) and that frame is converted to the
# binary PPM every reader already reads. The PNG, the point-extent PNG and the
# capture's own record are kept beside the PPM.
#
# The macOS grab needs `gpui_capture_darwin_prereqs` to have run (it builds
# the capture program and takes the host control); the lanes call it before
# `--inside`.

: "${FRAME_W:=1920}" "${FRAME_H:=1080}" "${POLL_S:=3}" "${STABLE_GRABS:=2}"
: "${SETTLE_MAX_S:=150}" "${QUIT_AFTER_MS:=180000}"

# gpui_grab_frame <out.ppm> <log> <id> — one grab of the window into a binary
# PPM. Linux: the compositor's whole output, through `grim`. macOS: the
# window's own surface, at its point extent, recorded under view <id>. Fails
# when no frame was written.
gpui_grab_frame() {
	if [ "$(uname -s)" != "Darwin" ]; then
		grim -t ppm "$1" >>"$2" 2>&1
		return
	fi
	local base="${1%.ppm}"
	local id="${3:-${base##*/}}"
	rm -f "${base}.png" "${base}.points.png" "${base}.capture.json"
	# --wait-ms=0: the window is polled by the caller's settle loop, so one
	# grab looks once and a window that is not there yet is a failed grab.
	timeout "${GPUI_CAPTURE_TIMEOUT_S:-120}" "${GPUI_MACOS_CAPTURE:?}" capture \
		--owner="${GPUI_CAPTURE_OWNER:-${BIN##*/}}" \
		--out="${base}.png" --record="${base}.capture.json" \
		--view="${id}" --scenario="${id}" \
		--requested-width="${FRAME_W}" --requested-height="${FRAME_H}" \
		--timeout-ms=30000 --wait-ms=0 >>"$2" 2>&1 || return 1
	local pw ph
	pw="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['capturedPoints']['width'])" \
		"${base}.capture.json")" || return 1
	ph="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['capturedPoints']['height'])" \
		"${base}.capture.json")" || return 1
	ffmpeg -loglevel error -y -i "${base}.png" \
		-vf "scale=${pw}:${ph}:flags=lanczos" "${base}.points.png" >>"$2" 2>&1 || return 1
	ffmpeg -loglevel error -y -i "${base}.points.png" \
		-pix_fmt rgb24 -c:v ppm -f image2 "$1" >>"$2" 2>&1
}

# gpui_grab_keep <cur.ppm> <final.ppm> — the settled grab's companions follow
# it. Linux has none: the PPM is the whole grab.
gpui_grab_keep() {
	[ "$(uname -s)" = "Darwin" ] || return 0
	local from="${1%.ppm}" to="${2%.ppm}" ext
	for ext in png points.png capture.json; do
		[ -f "${from}.${ext}" ] && mv "${from}.${ext}" "${to}.${ext}"
	done
	return 0
}

# gpui_grab_discard <ppm>… — removes the companions of unsettled grabs.
gpui_grab_discard() {
	[ "$(uname -s)" = "Darwin" ] || return 0
	local f
	for f in "$@"; do
		rm -f "${f%.ppm}.png" "${f%.ppm}.points.png" "${f%.ppm}.capture.json"
	done
}

# gpui_grab_blank <out.ppm> <log> — THE NEGATIVE CONTROL. Linux: the
# compositor's output before any window exists, on which every reader must
# find no pane. macOS has no such frame: the window server's desktop is not
# the lane's output, so the control is the capture path's own refusal of an
# owner that does not exist (`plat37-macos-window-capture.sh`'s control 2).
# A capture path that answered OK there would be answering about something
# other than its target, so that is a failure here, not a blank frame. No
# PPM is written on macOS; the refusal's record is `<out>.capture.json`.
gpui_grab_blank() {
	if [ "$(uname -s)" != "Darwin" ]; then
		grim -t ppm "$1" >"$2" 2>&1
		return 0
	fi
	local base="${1%.ppm}"
	if timeout "${GPUI_CAPTURE_TIMEOUT_S:-120}" "${GPUI_MACOS_CAPTURE:?}" capture \
		--owner="gpui-window-capture-no-such-application" \
		--out="${base}.png" --record="${base}.capture.json" \
		--view=blank --scenario=absent-owner \
		--requested-width="${FRAME_W}" --requested-height="${FRAME_H}" \
		--wait-ms=0 >"$2" 2>&1; then
		echo "FAIL: the capture path answered OK for an owner that does not exist" >&2
		return 1
	fi
	python3 - "${base}.capture.json" <<'PY' || return 1
import json, sys
r = json.load(open(sys.argv[1]))
assert r["outcome"] == "refused", r["outcome"]
assert r["attestation"]["matched"] == 0, r["attestation"]["matched"]
PY
}

# gpui_capture_darwin_prereqs <root> — macOS only. Refuses, by name, what the
# grab needs (python3, ffmpeg, timeout, the GuiAssert sibling), builds the
# capture program, and takes the host control: a still of the display, which
# fails without a GUI session or the capture bundle's Screen Recording grant.
# Exports GPUI_MACOS_CAPTURE for the `--inside` run.
gpui_capture_darwin_prereqs() {
	local root="$1" tool
	for tool in python3 ffmpeg timeout nim; do
		command -v "${tool}" >/dev/null 2>&1 || {
			echo "FAIL: '${tool}' is not on PATH" >&2
			return 1
		}
	done
	[ -d "${root}/../GuiAssert/src" ] || {
		echo "FAIL: the GuiAssert sibling is not at ${root}/../GuiAssert" >&2
		return 1
	}
	export GPUI_MACOS_CAPTURE="${root}/build/plat37_macos_window_capture"
	mkdir -p "${root}/build"
	nim c --hints:off --warnings:off --path:"${root}/../GuiAssert/src" \
		--nimcache:"${root}/nimcache/plat37macoscap" -o:"${GPUI_MACOS_CAPTURE}" \
		"${root}/ci/test/plat37_macos_window_capture.nim" || {
		echo "FAIL: the macOS capture program did not compile" >&2
		return 1
	}
	timeout "${GPUI_CAPTURE_TIMEOUT_S:-120}" "${GPUI_MACOS_CAPTURE}" host \
		--record="${root}/build/gpui-window-capture-host.json" --timeout-ms=30000 || {
		echo "FAIL: the host control failed; its record at
      ${root}/build/gpui-window-capture-host.json names which of: no still
      capture at all, no Screen Recording grant for the capture bundle, or a
      display that could not be captured" >&2
		return 1
	}
}

# gpui_keys_darwin_prereqs <root> <binary> — macOS only. Builds the key
# poster `ci/test/wtype-keys.sh` hands its arguments to there
# (`ci/test/macos_keys.nim`, over GuiAssert's `GuiAssertInput.app`), checks
# that the input bundle holds a grant (`denied` is refused here, by name,
# before any window opens), and names the window's process as the target.
# Exports GPUI_MACOS_KEYS and GPUI_KEYS_TARGET_NAME.
gpui_keys_darwin_prereqs() {
	local root="$1" bin="$2"
	export GPUI_MACOS_KEYS="${root}/build/macos_keys"
	mkdir -p "${root}/build"
	nim c --hints:off --warnings:off --path:"${root}/../GuiAssert/src" \
		--nimcache:"${root}/nimcache/macoskeys" -o:"${GPUI_MACOS_KEYS}" \
		"${root}/ci/test/macos_keys.nim" || {
		echo "FAIL: the macOS key poster did not compile" >&2
		return 1
	}
	"${GPUI_MACOS_KEYS}" --preflight || {
		echo "FAIL: GuiAssertInput.app holds neither the PostEvent nor the
      Accessibility grant, so no key can reach the window. Grant it at this
      Mac's console (System Settings > Privacy & Security > Accessibility)." >&2
		return 1
	}
	export GPUI_KEYS_TARGET_NAME="${GPUI_KEYS_TARGET_NAME:-${bin##*/}}"
}

# capture_window <id> [extra args…] — writes ${OUT}/<id>.ppm, <id>.plan.json,
# <id>.run.log, and appends one JSON line to ${OUT}/manifest.jsonl.
capture_window() {
	local id="$1"
	shift
	LD_LIBRARY_PATH="${CODETRACER_GPUI_RUNTIME_LIB_PATH:-}:${LD_LIBRARY_PATH:-}" \
		"${BIN}" "--quit-after-ms=${QUIT_AFTER_MS}" \
		"--width=${FRAME_W}" "--height=${FRAME_H}" \
		"--replay-ops=${OPS}" "--plan-out=${OUT}/${id}.plan.json" \
		"$@" "${TRACE}" >"${OUT}/${id}.run.log" 2>&1 &
	local app=$!
	local prev="${OUT}/${id}.prev.ppm" cur="${OUT}/${id}.cur.ppm" settled=false
	local waited=0 same=0
	while [ "${waited}" -lt "${SETTLE_MAX_S}" ] && kill -0 "${app}" 2>/dev/null; do
		sleep "${POLL_S}"
		waited=$((waited + POLL_S))
		gpui_grab_frame "${cur}" "${OUT}/${id}.grim.log" "${id}" || continue
		if [ -f "${prev}" ] && cmp -s "${prev}" "${cur}"; then
			same=$((same + 1))
		else
			same=0
		fi
		if [ "${same}" -ge "${STABLE_GRABS}" ] &&
			python3 - "${cur}" <<'PY'; then
import sys
d = open(sys.argv[1], "rb").read()
raster = d.split(b"\n", 3)[3]
sys.exit(0 if max(raster[::97]) > 40 else 1)
PY
			settled=true
			mv "${cur}" "${OUT}/${id}.ppm"
			gpui_grab_keep "${cur}" "${OUT}/${id}.ppm"
			break
		fi
		mv "${cur}" "${prev}"
	done
	rm -f "${prev}" "${cur}"
	gpui_grab_discard "${cur}"
	kill "${app}" 2>/dev/null
	wait "${app}" 2>/dev/null
	local rc=$?
	printf '{"id":"%s","ops":"%s","extra":"%s","rc":%d,"settled":%s,"settledAfterS":%d}\n' \
		"${id}" "${OPS}" "$*" "${rc}" "${settled}" "${waited}" >>"${OUT}/manifest.jsonl"
	echo "  ${id}: settled=${settled} after ${waited}s"
}

# capture_blank — the negative control every reader must find no pane on
# (`gpui_grab_blank` says what it is on each platform).
capture_blank() {
	gpui_grab_blank "${OUT}/blank.ppm" "${OUT}/blank.grim.log" || return 1
	printf '{"id":"blank","ops":"","extra":"","rc":0,"settled":true,"settledAfterS":0}\n' \
		>>"${OUT}/manifest.jsonl"
}
