#!/usr/bin/env bash
#
# plat35-gpui-capture-record-test.sh — the contract suite for
# ci/test/plat35_gpui_capture_record.py, the step of the PLAT-35 GPUI window
# capture (ci/test/plat35-gpui-window-capture.sh) that names each picture it
# took.
#
# WHY THIS EXISTS
# ---------------
# A tier-4 verdict in src/tests/visual/tier4-review.json is bound to the pair of
# pictures it judged by their names: per renderer a capture id and the PNG's
# SHA-256, the renderer fingerprint, and for GPUI the capture shim's stamp. The
# gate compares those with the capture records. Until this step the GPUI lane
# wrote frames and no record, so no verdict could name a GPUI picture, and a
# recapture from the same bundle, a rebuilt binary or a rebuilt shim left an
# old verdict matching. The lane needs a compositor and a windowed shim and
# cannot run here; the writer can, over synthetic frames, binaries and stamps.
#
# WHAT IT HOLDS THE WRITER TO
# ---------------------------
#   * a record only for a frame this invocation wrote (newer than the marker),
#     never for a stale one, and exit 1 when there is none;
#   * the size read from the PNG itself, the PNG's digest, a fresh capture id
#     per invocation, and the renderer fingerprint by the definition the
#     PLAT-37 parity runner uses (resolved path, then bytes, per file);
#   * a field that cannot be computed is null with its reason beside it, and
#     a stamp that is not a SHA-256 is refused rather than recorded;
#   * a frame that is not a PNG fails the run with no record written.
#
# Pure bash + python3, about a second.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
writer="${repo_root}/ci/test/plat35_gpui_capture_record.py"

failures=0
checks=0

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# check NAME EXPECTED ACTUAL
check() {
	checks=$((checks + 1))
	if [ "$2" = "$3" ]; then
		echo "  [OK] $1"
	else
		failures=$((failures + 1))
		echo "  [FAILED] $1: expected '$2', got '$3'"
	fi
}

# field RECORD PYTHON_EXPR — evaluates EXPR with `r` bound to the record.
field() {
	python3 -c '
import json, sys
r = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))
' "$1" "$2" 2>&1
}

echo "=== ci/test/plat35_gpui_capture_record.py contract suite ==="

repo="${work}/repo"
out="${repo}/build/plat35/gpui-window"
records="${repo}/src/tests/visual/answers"
mkdir -p "${out}" "${repo}/src/tests/visual" "${work}/bin"

# Two scenarios, one captured in this invocation (`shell`) and one left over
# from an earlier run (`state`).
cat >"${repo}/src/tests/visual/scenarios.json" <<'JSON'
{"viewports": {"wide": {"width": 4, "height": 3},
               "narrow": {"width": 2, "height": 2}},
 "scenarios": [
   {"id": "entry-shell", "view": "shell", "viewport": "wide"},
   {"id": "advanced-state", "view": "state", "viewport": "narrow"}]}
JSON

python3 - "${out}" "${work}/bin" <<'PY' || {
import os, struct, sys, zlib

out, bins = sys.argv[1], sys.argv[2]


def png(path, width, height):
    """A real PNG (https://www.w3.org/TR/png/): signature, IHDR, IDAT, IEND."""
    def chunk(kind, data):
        body = kind + data
        return (struct.pack(">I", len(data)) + body +
                struct.pack(">I", zlib.crc32(body) & 0xffffffff))
    rows = b"".join(b"\x00" + b"\x40\x80\xc0" * width for _ in range(height))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n")
        f.write(chunk(b"IHDR", struct.pack(">IIBBBBB", width, height,
                                           8, 2, 0, 0, 0)))
        f.write(chunk(b"IDAT", zlib.compress(rows)))
        f.write(chunk(b"IEND", b""))


# The stale pair: written by an earlier run, long before the marker.
for name in ("state.ppm", "state.png"):
    path = os.path.join(out, name)
    if name.endswith(".png"):
        png(path, 2, 2)
    else:
        open(path, "wb").write(b"P6\n2 2\n255\n" + b"\0" * 12)
    os.utime(path, (1_600_000_000, 1_600_000_000))
open(os.path.join(out, ".invocation"), "w").close()
os.utime(os.path.join(out, ".invocation"), (1_700_000_000, 1_700_000_000))
# This invocation's pair, written now.
open(os.path.join(out, "shell.ppm"), "wb").write(b"P6\n4 3\n255\n" + b"\0" * 36)
png(os.path.join(out, "shell.png"), 4, 3)
open(os.path.join(bins, "codetracer-gpui-window"), "wb").write(b"\x7fELF binary")
open(os.path.join(bins, "libgpui_nim_shim.so"), "wb").write(b"\x7fELF shim")
PY
	echo "plat35-gpui-capture-record contract: the synthetic frames could not be written" >&2
	exit 1
}

stamp="$(printf 'shim inputs' | sha256sum | cut -d' ' -f1)"
run_writer() { # run_writer [STAMP ARGS...] — the lane's call, over the work tree
	python3 "${writer}" --repo "${repo}" --out "${out}" \
		--since "${out}/.invocation" --binary "${work}/bin/codetracer-gpui-window" \
		--shim "${work}/bin/libgpui_nim_shim.so" "$@" 2>&1
}

# ---------------------------------------------------------------------------
# 1. This invocation's frame is named; the stale one is not.
# ---------------------------------------------------------------------------
echo "--- 1. a record for the frame this invocation took, and only for it ---"
run_writer --shim-stamp "${stamp}" >"${work}/run1.log"
check "the writer succeeds" 0 "$?"
record="${records}/entry-shell.gpui.capture.json"
check "the fresh frame has a record, the stale one none" "yes no" \
	"$([ -f "${record}" ] && echo yes || echo no) $([ -f "${records}/advanced-state.gpui.capture.json" ] && echo yes || echo no)"
check "the record names its scenario, view, viewport and front-end" \
	"('entry-shell', 'shell', 'wide', 'gpui-window')" \
	"$(field "${record}" '(r["scenario"], r["view"], r["viewport"], r["frontEnd"])')"
check "the size is the PNG's own, and the capture is named relative to the repo" \
	"('4x3', 'build/plat35/gpui-window/shell.png')" \
	"$(field "${record}" '(r["capturePixels"], r["capture"])')"
check "the PNG digest is the frame's SHA-256" \
	"$(sha256sum "${out}/shell.png" | cut -d' ' -f1)" \
	"$(field "${record}" 'r["pngSha256"]')"
check "the capture id is 128 bits of hex" "True" \
	"$(field "${record}" 'len(r["captureId"]) == 32 and int(r["captureId"], 16) >= 0')"

# THE FINGERPRINT, BY THE PARITY RUNNER'S DEFINITION, computed here
# independently: per file its resolved path and then its bytes.
want_fp="$(python3 -c '
import hashlib, pathlib, sys
d = hashlib.sha256()
for p in sys.argv[1:]:
    p = pathlib.Path(p)
    d.update(str(p.resolve()).encode())
    d.update(p.read_bytes())
print(d.hexdigest())' "${work}/bin/codetracer-gpui-window" "${work}/bin/libgpui_nim_shim.so")"
check "the renderer fingerprint covers the binary, then the shim" "${want_fp}" \
	"$(field "${record}" 'r["rendererFingerprint"]')"
check "the shim stamp is the one the lane passed, with no refusal" \
	"('${stamp}', False, False)" \
	"$(field "${record}" '(r["shimStamp"], "shimStampRefusal" in r, "rendererFingerprintRefusal" in r)')"

first_id="$(field "${record}" 'r["captureId"]')"
run_writer --shim-stamp "${stamp}" >/dev/null
check "a second invocation mints a new capture id for the same picture" \
	"True True" \
	"$(field "${record}" 'r["captureId"] != "'"${first_id}"'"') $(field "${record}" 'r["pngSha256"] == "'"$(sha256sum "${out}/shell.png" | cut -d' ' -f1)"'"')"

# ---------------------------------------------------------------------------
# 2. What cannot be computed is null, with the reason beside it.
# ---------------------------------------------------------------------------
echo "--- 2. refusals are recorded, never guessed ---"
mv "${work}/bin/libgpui_nim_shim.so" "${work}/shim.away"
run_writer --shim-stamp "${stamp}" >/dev/null
check "a missing shim leaves no fingerprint and names the shim" "(None, True)" \
	"$(field "${record}" '(r["rendererFingerprint"], "libgpui_nim_shim.so is not a file" in r["rendererFingerprintRefusal"])')"
mv "${work}/shim.away" "${work}/bin/libgpui_nim_shim.so"
run_writer --shim-stamp-refusal "the shim's inputs changed during the capture" >/dev/null
check "a stamp the lane could not take is null, with the lane's reason" \
	"(None, \"the shim's inputs changed during the capture\")" \
	"$(field "${record}" '(r["shimStamp"], r["shimStampRefusal"])')"
run_writer --shim-stamp "TBD" >/dev/null
check "a stamp that is not a SHA-256 is refused, not recorded" "(None, True)" \
	"$(field "${record}" '(r["shimStamp"], "not a SHA-256" in r["shimStampRefusal"])')"

# ---------------------------------------------------------------------------
# 3. Nothing captured, no marker, or a frame that is not a PNG: no record.
# ---------------------------------------------------------------------------
echo "--- 3. the run that captured nothing says so ---"
before="$(sha256sum "${record}" | cut -d' ' -f1)"
touch "${out}/.invocation"
python3 -c 'import os, sys; os.utime(sys.argv[1], (2_000_000_000, 2_000_000_000))' "${out}/.invocation"
msg="$(run_writer --shim-stamp "${stamp}")"
check "no frame newer than the marker exits 1 and says so" "1 True" \
	"$?"" $(grep -q 'captured nothing' <<<"${msg}" && echo True || echo False)"
python3 -c 'import os, sys; os.utime(sys.argv[1], (1_700_000_000, 1_700_000_000))' "${out}/.invocation"
mv "${out}/.invocation" "${work}/marker.away"
run_writer --shim-stamp "${stamp}" >/dev/null
check "a missing marker exits 2: no frame can be told apart from an old one" "2" "$?"
mv "${work}/marker.away" "${out}/.invocation"
printf 'not a png' >"${out}/shell.png"
msg="$(run_writer --shim-stamp "${stamp}")"
check "a frame that is not a PNG exits 1 and writes no record" "1 True ${before}" \
	"$?"" $(grep -q 'no record was written' <<<"${msg}" && echo True || echo False) $(sha256sum "${record}" | cut -d' ' -f1)"

echo ""
# The count itself is asserted: a suite that returned early must not be able to
# report success.
expected_checks=15
if [ "${checks}" -ne "${expected_checks}" ]; then
	echo "plat35-gpui-capture-record contract: ran ${checks} check(s), expected ${expected_checks}" >&2
	exit 1
fi
if [ "${failures}" -eq 0 ]; then
	echo "plat35-gpui-capture-record contract: ${checks} check(s) passed"
	exit 0
fi
echo "plat35-gpui-capture-record contract: ${failures} of ${checks} check(s) FAILED" >&2
exit 1
