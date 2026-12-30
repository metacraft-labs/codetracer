#!/usr/bin/env python3
"""Refuse to ship a renderer that carries the development hot reload.

Hot reload makes the page connect to a LiveReload server on this machine and
load its bundle again when told to. It belongs to `just build` alone (the
`hotReload` variant of `repro.nim`); every package runs this over the renderer
it is about to ship.

Usage: check-shipped-renderer.py <ui.js> [<ui.js> ...]
"""

import pathlib
import re
import sys

# The server's port and path, and the name of the protocol the transport
# greets it with (isonim/web/hmr_livereload.nim). The port counts as a number
# of its own only: the compiler numbers its types (`NTI5922357299`), and the
# same digits come up inside such a number by chance.
TRACES = {
    "35729": re.compile(r"(?<![\w.])35729(?!\w)"),
    "/livereload": re.compile(re.escape("/livereload")),
    "livereload.com/protocols": re.compile(re.escape("livereload.com/protocols")),
    "hmr_livereload": re.compile(re.escape("hmr_livereload")),
}


def traces_in(text: str) -> list[str]:
    return [trace for trace, pattern in TRACES.items() if pattern.search(text)]


def main(paths: list[str]) -> int:
    if not paths:
        print("check-shipped-renderer: name the renderer bundles to check", file=sys.stderr)
        return 2
    status = 0
    for name in paths:
        path = pathlib.Path(name)
        text = path.read_text(encoding="utf-8", errors="replace") if path.is_file() else ""
        if not text:
            print(f"check-shipped-renderer: {name} is missing or empty", file=sys.stderr)
            status = 1
        elif found := traces_in(text):
            print(
                f"check-shipped-renderer: {name} carries the development hot reload "
                f"({', '.join(found)}). Build it without hotReload=on in REPRO_VARIANTS.",
                file=sys.stderr,
            )
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
