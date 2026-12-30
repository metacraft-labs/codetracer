#!/usr/bin/env python3
"""check-shipped-renderer-test.py -- the packages' renderer check, run as they run it.

`scripts/check-shipped-renderer.py` refuses a renderer that carries the
development hot reload. Every trace it looks for must be refused by itself, and
a renderer without one must pass, whatever numbers the compiler gave its types.
"""

import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
CHECK = ROOT / "scripts/check-shipped-renderer.py"

# name, the renderer's text, the traces the check must name ([] = it passes)
CASES = [
    ("an ordinary renderer", "var a = 1;", []),
    ("the digits inside a type number", "var NTI5922357299 = {size: 0};", []),
    ("the digits ending a type number", "var NTI1235729 = {size: 0};", []),
    ("the digits starting a longer number", "var n = 357291;", []),
    ("a type number of just those digits", "var NTI35729 = {size: 0};", []),
    ("the digits behind a decimal point", "var x = 0.35729;", []),
    ("the server's address", 'connect("ws://localhost:35729/livereload");', ["35729", "/livereload"]),
    ("the port in an address", 'connect("ws://127.0.0.1:35729");', ["35729"]),
    ("the port as a number", "var port = 35729;", ["35729"]),
    ("the port at both ends of the file", "35729", ["35729"]),
    ("the path alone", 'var p = "/livereload";', ["/livereload"]),
    ("the protocol's name", 'hello("http://livereload.com/protocols/official-7");', ["/livereload", "livereload.com/protocols"]),
    ("the module's name", "function start__hmr_livereload_u1() {}", ["hmr_livereload"]),
    ("both a type number and the port", "var NTI5922357299 = 0, port = 35729;", ["35729"]),
]

failures = []


def expect(name: str, ok: bool, said: str) -> None:
    print(f"  [{'OK' if ok else 'FAILED'}] {name}")
    if not ok:
        failures.append(f"{name}: {said.strip()}")


def run(*files: pathlib.Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(CHECK), *map(str, files)], capture_output=True, text=True, check=False
    )


with tempfile.TemporaryDirectory() as folder:
    bundle = pathlib.Path(folder) / "ui.js"
    for name, text, traces in CASES:
        bundle.write_text(text, encoding="utf-8")
        got = run(bundle)
        named = f"({', '.join(traces)})" in got.stderr
        expect(name, got.returncode == 0 if not traces else got.returncode == 1 and named, got.stderr)
    clean = pathlib.Path(folder) / "clean.js"
    clean.write_text("var a = 1;", encoding="utf-8")
    expect("one bad renderer of two, the second", run(clean, bundle).returncode == 1, "")
    expect("one bad renderer of two, the first", run(bundle, clean).returncode == 1, "")
    bundle.write_text("", encoding="utf-8")
    expect("an empty renderer is refused", run(bundle).returncode == 1, "")
    expect("a missing one is refused", run(pathlib.Path(folder) / "absent.js").returncode == 1, "")
    expect("no renderer named is an error", run().returncode == 2, "")

if failures:
    sys.exit("check-shipped-renderer-test: " + "; ".join(failures))
