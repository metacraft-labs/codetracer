#!/usr/bin/env bash
# plat35-gpui-window-capture.sh [view] — PLAT-35's GPUI arm on Linux, as a real
# window on GuiAssert's headless sway (see `ci/test/plat35_gpui_window_capture.nim`
# for why: GPUI has no headless renderer off macOS).
#
#   1. isonim-gpui's windowed shim (`--features gpui-backend`), in its shell,
#      and that shell's LD_LIBRARY_PATH;
#   2. this checkout's `build/bin/codetracer-gpui-window`, pinned to it;
#   3. the capture, in GuiAssert's shell (`GUI_ASSERT_DIR`, default
#      ../GuiAssert), into `build/plat35/gpui-window/<view>.ppm`, and each
#      frame converted to `<view>.png`;
#   4. a record naming each picture this invocation took, in
#      `src/tests/visual/answers/<scenario>.gpui.capture.json`
#      (`ci/test/plat35_gpui_capture_record.py`): its capture id, its PNG's
#      digest, the fingerprint of the binary and shim that drew it, and the
#      shim's input stamp. A tier-4 verdict copies these to say which picture
#      it judged, and the PLAT-35 gate compares them, so a recapture or a
#      rebuilt binary or shim unbinds the verdict.
# Needs a built `replay-server` — `src/build-debug-repro/bin` (from `just
# build-once`), or `REPLAY_SERVER_BIN` — and the `calc` recording (`just
# test-tui` once). Run inside this repo's dev shell.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WS="$(cd "${root}/.." && pwd)"
ISONIM_GPUI="$(cd "${ISONIM_GPUI_DIR:-${WS}/isonim-gpui}" && pwd)"
GUI_ASSERT="$(cd "${GUI_ASSERT_DIR:-${WS}/GuiAssert}" && pwd)"
OUT="${root}/build/plat35/gpui-window"
TRACE="${CODETRACER_PLAT35_TRACE:-${root}/test-logs/tui-fixtures/calc-2f0db4f45192}"
# The build's output root FIRST (`CODETRACER_BUILD_DIR`, which the dev shell
# sets and which may name another checkout's build), then this checkout's own
# `src/build-debug-repro`.
_ct_replay_default="${CODETRACER_BUILD_DIR:-${root}/src/build-debug-repro}/bin/replay-server"
[ -x "${_ct_replay_default}" ] ||
	_ct_replay_default="${root}/src/build-debug-repro/bin/replay-server"
REPLAY="${REPLAY_SERVER_BIN:-${_ct_replay_default}}"
fail() {
	echo "FAIL: $*" >&2
	exit 1
}
[ -d "${TRACE}" ] || fail "the calc recording is not at ${TRACE} (just test-tui once)"
[ -x "${REPLAY}" ] || fail "no replay-server at ${REPLAY} (just build-once)"
target="${ISONIM_GPUI}/rust/target/windowed"
shim="${target}/debug/libgpui_nim_shim.so"
mkdir -p "${OUT}"
# THE SHIM'S INPUT STAMP, by isonim-gpui's own tool (one SHA-256 on stdout, or
# nothing and a reason on stderr), so this lane and the shim's own stamp agree
# on what "the same shim" means. It is taken before the build and again after
# the capture, and recorded only when the two agree: a stamp of a tree that
# moved during the run names neither shim. A reason is kept free of this
# machine's paths, because it lands in a committed record.
shim_stamp() {
	local tool="${ISONIM_GPUI}/tools/shim_input_digest.sh" digest
	if [ ! -f "${tool}" ]; then
		echo "the isonim-gpui checkout has no tools/shim_input_digest.sh" >"${OUT}/shim-stamp.err"
		return 0
	fi
	digest="$(bash "${tool}" "${ISONIM_GPUI}" 2>"${OUT}/shim-stamp.err")" || digest=""
	printf '%s' "${digest}"
}
shim_stamp_reason() {
	local reason
	# The tool wraps its reason over several lines; one line here.
	reason="$(tr -s '[:space:]' ' ' <"${OUT}/shim-stamp.err" 2>/dev/null)" || reason=""
	reason="${reason% }"
	# Quoted inside the expansion, so the checkout's path matches literally
	# and a `*`, `?` or `[` in it is not read as a pattern.
	printf '%s' "${reason//"${ISONIM_GPUI}"/isonim-gpui}"
}
stamp_before="$(shim_stamp)"
stamp_before_reason="$(shim_stamp_reason)"
(cd "${ISONIM_GPUI}" && nix develop --command bash -c \
	"cd rust && CARGO_TARGET_DIR='${target}' cargo build -q --features gpui-backend &&
	 printf '%s' \"\$LD_LIBRARY_PATH\" > '${OUT}/gpui.ld-path'") ||
	fail "could not build isonim-gpui's windowed shim"
nim c --hints:off --warnings:off --mm:orc -d:release \
	--path:src/frontend/viewmodel \
	--nimcache:build/nimcache/codetracer-gpui-window \
	"-d:gpuiShimPath=${shim}" \
	-o:build/bin/codetracer-gpui-window src/frontend/gpui/main.nim ||
	fail "could not build the windowed codetracer-gpui"
# A frame is this invocation's only if it is newer than this marker: the frame
# directory keeps earlier runs' frames, and none of them may be named as ours.
touch "${OUT}/.invocation"
(cd "${GUI_ASSERT}" &&
	PLAT35_GPUI_BIN="${root}/build/bin/codetracer-gpui-window" \
		PLAT35_GPUI_LD_LIBRARY_PATH="$(cat "${OUT}/gpui.ld-path")" \
		PLAT35_TRACE="${TRACE}" REPLAY_SERVER_BIN="${REPLAY}" \
		PLAT35_REPO="${root}" PLAT35_OUT="${OUT}" PLAT35_ONLY="${1:-}" \
		nix develop --command nim c -r --hints:off --warnings:off --path:src \
		--nimcache:"${root}/build/nimcache/plat35_gpui_window_capture" \
		-o:"${root}/build/plat35_gpui_window_capture" \
		"${root}/ci/test/plat35_gpui_window_capture.nim")
for ppm in "${OUT}"/*.ppm; do
	nix shell nixpkgs#imagemagick --command magick "${ppm}" "${ppm%.ppm}.png"
done
stamp_after="$(shim_stamp)"
if [ -z "${stamp_before}" ]; then
	stamp_args=(--shim-stamp-refusal "no stamp before the build: ${stamp_before_reason}")
elif [ "${stamp_after}" != "${stamp_before}" ]; then
	stamp_args=(--shim-stamp-refusal "the shim's inputs changed during the capture")
else
	stamp_args=(--shim-stamp "${stamp_before}")
fi
python3 "${root}/ci/test/plat35_gpui_capture_record.py" --repo "${root}" \
	--out "${OUT}" --since "${OUT}/.invocation" \
	--binary "${root}/build/bin/codetracer-gpui-window" --shim "${shim}" \
	"${stamp_args[@]}" ||
	fail "could not record the identities of this invocation's frames"
echo "plat35-gpui-window-capture: frames in ${OUT}"
