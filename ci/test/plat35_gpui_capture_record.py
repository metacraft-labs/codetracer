#!/usr/bin/env python3
"""PLAT-35's GPUI window capture: name each picture the lane took.

A tier-4 verdict in `src/tests/visual/tier4-review.json` is bound to the pair
of pictures it judged, and the gate in
`src/frontend/gpui/tests/test_cross_renderer_visual_alignment.nim` compares
the names the verdict copied with the names the capture records hold now. The
bundle mtime alone cannot tell two captures of one scenario from one build
apart, and says nothing about the GPUI binary or the shim it loads.
`ci/test/plat35-gpui-window-capture.sh` calls this after it has converted the
frames, and it writes one record per scenario captured IN THAT INVOCATION:

    src/tests/visual/answers/<scenario>.gpui.capture.json

    scenario, view, viewport, frontEnd   from `scenarios.json`
    capturePixels        the PNG's own IHDR size, `<width>x<height>`
    captureId            128 random bits, minted here, once per picture
    pngSha256            the PNG's SHA-256
    rendererFingerprint  one SHA-256 over the resolved path and bytes of the
                         windowed binary and then the shim it loads: the
                         definition `ci/test/plat37_parity_capture.py`'s
                         `fingerprint` uses for its GPUI arm
    shimStamp            the shim's input digest, as isonim-gpui's
                         `tools/shim_input_digest.sh` prints it; the lane
                         takes it before the build and again after the
                         capture, and passes it only when the two agree
    capture, capturedAt  the PNG, relative to the repository, and when the
                         frame was written

A field that cannot be computed is `null`, with `<field>Refusal` beside it
saying why. The capture is not failed for it: the gate refuses that field by
name and quotes the reason, which is where a reader looks.

WHICH FRAMES ARE THIS INVOCATION'S. The lane's frame directory keeps the
frames of earlier runs (a run limited to one view leaves the others in place),
so a frame is this run's only when its `.ppm` and its `.png` are both newer
than the marker the lane touched before the capture started. A stale frame
gets no record: naming it would bind a verdict to a picture this run did not
take. A run that took no frame at all exits 1.

Usage:
    plat35_gpui_capture_record.py --repo DIR --out DIR --since MARKER
        --binary FILE --shim FILE (--shim-stamp HEX | --shim-stamp-refusal WHY)
"""

import argparse
import datetime
import hashlib
import json
import pathlib
import re
import secrets
import struct
import sys
from typing import Dict, List, Optional, Tuple

SCENARIOS_REL = pathlib.Path("src/tests/visual/scenarios.json")
RECORDS_REL = pathlib.Path("src/tests/visual/answers")
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
SHA256_HEX = re.compile(r"\A[0-9a-f]{64}\Z")


def png_size(path: pathlib.Path) -> Tuple[int, int]:
    """The width and height in a PNG's IHDR chunk, which must come first.

    https://www.w3.org/TR/png/#5PNG-file-signature and #11IHDR: an 8-byte
    signature, then a chunk of length 13 whose type is `IHDR` and whose data
    opens with the width and height as big-endian 32-bit integers.
    """
    with path.open("rb") as f:
        head = f.read(24)
    if len(head) < 24 or head[:8] != PNG_SIGNATURE or head[12:16] != b"IHDR":
        raise ValueError(f"{path} is not a PNG with an IHDR chunk first")
    width, height = struct.unpack(">II", head[16:24])
    return width, height


def sha256_file(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def shown(path: pathlib.Path, repo: pathlib.Path) -> str:
    """`path` as a committed record may spell it: relative to the repository,
    or by file name alone, never as an absolute path of the capturing
    machine."""
    try:
        return str(path.resolve().relative_to(repo))
    except ValueError:
        return path.name


def renderer_fingerprint(paths: List[pathlib.Path],
                         repo: pathlib.Path) -> str:
    """One SHA-256 over each file's resolved path and then its bytes.

    Raises ValueError naming the first path that is not a file, so the caller
    can record why there is no fingerprint rather than a digest of less.
    """
    digest = hashlib.sha256()
    for path in paths:
        if not path.is_file():
            raise ValueError(f"{shown(path, repo)} is not a file")
        digest.update(str(path.resolve()).encode())
        with path.open("rb") as f:
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                digest.update(chunk)
    return digest.hexdigest()


def fresh_views(out: pathlib.Path, since: pathlib.Path) -> List[str]:
    """The views whose `.ppm` and `.png` were both written after `since`."""
    marker = since.stat().st_mtime_ns
    views = []
    for ppm in sorted(out.glob("*.ppm")):
        png = ppm.with_suffix(".png")
        if (ppm.stat().st_mtime_ns > marker and png.is_file()
                and png.stat().st_mtime_ns > marker):
            views.append(ppm.stem)
    return views


def iso_utc(ns: int) -> str:
    moment = datetime.datetime.fromtimestamp(ns / 1e9, tz=datetime.timezone.utc)
    return moment.isoformat(timespec="milliseconds").replace("+00:00", "Z")


def record_for(repo: pathlib.Path, out: pathlib.Path, view: str,
               scenario: Dict, fingerprint: Optional[str],
               fingerprint_refusal: Optional[str], shim_stamp: Optional[str],
               shim_stamp_refusal: Optional[str]) -> Dict:
    png = out / f"{view}.png"
    width, height = png_size(png)
    record: Dict = {
        "scenario": scenario["id"],
        "view": view,
        "viewport": scenario["viewport"],
        "frontEnd": "gpui-window",
        "capturePixels": f"{width}x{height}",
        "captureId": secrets.token_hex(16),
        "pngSha256": sha256_file(png),
        "rendererFingerprint": fingerprint,
        "shimStamp": shim_stamp,
        # Relative to the repository, as the Electron record spells its own.
        "capture": shown(png, repo),
        "capturedAt": iso_utc((out / f"{view}.ppm").stat().st_mtime_ns),
    }
    if fingerprint_refusal is not None:
        record["rendererFingerprintRefusal"] = fingerprint_refusal
    if shim_stamp_refusal is not None:
        record["shimStampRefusal"] = shim_stamp_refusal
    return record


def write_records(args: argparse.Namespace) -> int:
    repo = args.repo.resolve()
    definition = json.loads((repo / SCENARIOS_REL).read_text(encoding="utf-8"))
    by_view = {s["view"]: s for s in definition["scenarios"]}
    views = fresh_views(args.out, args.since)
    if not views:
        print(f"plat35-gpui-capture-record: no frame in {args.out} is newer "
              f"than {args.since}, so this invocation captured nothing and "
              "no record was written", file=sys.stderr)
        return 1
    unknown = [v for v in views if v not in by_view]
    if unknown:
        print("plat35-gpui-capture-record: frames for views scenarios.json "
              f"does not declare: {', '.join(unknown)}", file=sys.stderr)
        return 1
    try:
        fingerprint = renderer_fingerprint([args.binary, args.shim], repo)
        fingerprint_refusal = None
    except (OSError, ValueError) as e:
        fingerprint, fingerprint_refusal = None, str(e)
    shim_stamp = args.shim_stamp
    shim_stamp_refusal = args.shim_stamp_refusal
    if shim_stamp is not None and not SHA256_HEX.match(shim_stamp):
        shim_stamp_refusal = (f"the lane passed `{shim_stamp}`, which is not "
                              "a SHA-256")
        shim_stamp = None
    # EVERY RECORD IS BUILT BEFORE ANY IS WRITTEN: a frame that is not a PNG
    # fails the run with nothing half-recorded beside the earlier records.
    try:
        records = [record_for(repo, args.out, view, by_view[view], fingerprint,
                              fingerprint_refusal, shim_stamp,
                              shim_stamp_refusal)
                   for view in views]
    except (OSError, ValueError) as e:
        print(f"plat35-gpui-capture-record: {e}; no record was written",
              file=sys.stderr)
        return 1
    records_dir = repo / RECORDS_REL
    records_dir.mkdir(parents=True, exist_ok=True)
    for record in records:
        target = records_dir / f"{record['scenario']}.gpui.capture.json"
        target.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
        print(f"plat35-gpui-capture-record: {record['scenario']} "
              f"({record['view']}) captureId {record['captureId']} -> {target}")
    return 0


def parse_args(argv: List[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Write the identity record of each frame a PLAT-35 GPUI "
                    "window capture took in this invocation.")
    parser.add_argument("--repo", type=pathlib.Path, required=True)
    parser.add_argument("--out", type=pathlib.Path, required=True)
    parser.add_argument("--since", type=pathlib.Path, required=True)
    parser.add_argument("--binary", type=pathlib.Path, required=True)
    parser.add_argument("--shim", type=pathlib.Path, required=True)
    stamp = parser.add_mutually_exclusive_group(required=True)
    stamp.add_argument("--shim-stamp")
    stamp.add_argument("--shim-stamp-refusal")
    return parser.parse_args(argv)


def main(argv: List[str]) -> int:
    args = parse_args(argv)
    if not args.since.is_file():
        print(f"plat35-gpui-capture-record: the marker {args.since} is not "
              "there, so no frame can be told apart from an earlier run's",
              file=sys.stderr)
        return 2
    return write_records(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
