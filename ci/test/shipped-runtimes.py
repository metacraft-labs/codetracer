#!/usr/bin/env python3
"""Say which Node.js, Electron and brotli a finished package carries, and fail
when one is below the lowest version CodeTracer ships.

    ci/test/shipped-runtimes.py [--need node,electron] <folder>...

<folder> is a staged AppDir, an unpacked package, a macOS `.app`, or any number
of Nix store paths (a package's closure).

THE VERSIONS ARE READ FROM THE PROGRAMS THEMSELVES. A manifest, a lock file or
a file name says what somebody meant to ship. The `node` in the AppImage was a
copy of whichever one the dev shell had, so a change to the shell changed the
shipped version and nothing in the package said so.

    Node.js   a program file that holds `node-v<version>` (the name of the
              release it was built from). A `node` holds it, and so does
              Electron, which has a Node.js of its own inside.
    Electron  the same file also holds `Electron/<version>`. Both versions in
              it are judged.
    A pre-release (`node-v24.24.0-rc.1`) is never one CodeTracer ships.
    brotli    `BrotliDecoderVersion()` / `BrotliEncoderVersion()`, asked of each
              libbrotlidec / libbrotlienc. The files carry no version text.

A Node.js of the project's own build carries brotli inside, and is judged by
the Node.js version: that copy is the project's to keep up to date. One that a
distribution or nixpkgs built can use the brotli library beside it instead. Its
own version says nothing about that library, so its decoder must be in a folder
this check is given, where it is judged like any other.

WHAT IT DOES NOT SAY: that a runtime has no fault, that the program starts, or
which curl there is (only the brotli beside it is read).
A package without any Node.js would pass if nothing were demanded of it, so
name what must be there with --need.
"""

import argparse
import ctypes
import os
import re
import stat
import sys

# The lowest version of each supported Node.js line. A line that isn't named
# here isn't shipped.
LOWEST_NODE = {22: (22, 23, 4), 24: (24, 22, 1), 26: (26, 12, 1)}
LOWEST_ELECTRON = {44: (44, 13, 3), 45: (45, 8, 2)}
LOWEST_BROTLI = (1, 2, 1)

NODE_RE = re.compile(rb"node-v(\d+)\.(\d+)\.(\d+)(-(?:rc|nightly|test|v8-canary|pre))?")
SHARED_BROTLI_RE = re.compile(rb"libbrotlidec\.(so|\d+\.dylib|dylib)")
ELECTRON_RE = re.compile(rb"Electron/(\d+)\.(\d+)\.(\d+)(-(?:alpha|beta|nightly))?")
# ELF, Mach-O (thin and universal), PE.
MAGIC = (
    b"\x7fELF",
    b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe",
    b"\xca\xfe\xba\xbf",
    b"MZ",
)
# A bundler may put a hash behind the name: libbrotlidec-3fa9c1.so.1.
BROTLI_FILE = re.compile(r"^libbrotli(dec|enc)(-[^.]+)?\.(so|([0-9.]+\.)?dylib)")
# No Node.js is smaller; this only keeps the scan quick.
SMALLEST_NODE = 20 * 1024 * 1024
PIECE = 16 * 1024 * 1024


def text(version):
    return ".".join(str(part) for part in version)


def program_files(root):
    """Every regular program file below root, each file once. A linked folder is
    looked into like any other: the program behind it is the one that runs."""
    seen = set()
    for folder, below, names in os.walk(root, followlinks=True):
        here = os.stat(folder)
        if (here.st_dev, here.st_ino) in seen:
            below.clear()  # here already, through another link
            continue
        seen.add((here.st_dev, here.st_ino))
        for name in names:
            path = os.path.join(folder, name)
            try:
                info = os.stat(path)
            except OSError:
                continue  # a link that leads nowhere holds no program
            if not stat.S_ISREG(info.st_mode) or (info.st_dev, info.st_ino) in seen:
                continue
            seen.add((info.st_dev, info.st_ino))
            with open(path, "rb") as handle:
                if handle.read(4).startswith(MAGIC):
                    yield path, info.st_size


def versions_in(path, pattern):
    """The versions `pattern` finds in the file, read in pieces: three numbers,
    and True for a pre-release."""
    found, tail = set(), b""
    with open(path, "rb") as handle:
        while tail is not None:
            piece = handle.read(PIECE)
            data = tail + piece
            for hit in pattern.finditer(data):
                if piece and hit.end() + 16 > len(data):
                    continue  # perhaps cut off; the next round begins before it
                numbers = tuple(int(part) for part in hit.groups()[:3])
                found.add((numbers, hit.group(4) is not None))
            tail = data[-64:] if piece else None
    return found


def holds(path, pattern):
    tail = b""
    with open(path, "rb") as handle:
        while piece := handle.read(PIECE):
            if pattern.search(tail + piece):
                return True
            tail = (tail + piece)[-64:]
    return False


def brotli_version(path):
    kind = "Decoder" if "brotlidec" in os.path.basename(path) else "Encoder"
    number = getattr(ctypes.CDLL(path), f"Brotli{kind}Version")
    number.restype = ctypes.c_uint32
    value = number()
    return (value >> 24, (value >> 12) & 0xFFF, value & 0xFFF)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n", 1)[0])
    parser.add_argument("--need", default="", help="comma-separated: node, electron, brotli")
    parser.add_argument("folder", nargs="+")
    args = parser.parse_args()

    needed = {name for name in args.need.split(",") if name}
    if unknown := needed - {"node", "electron", "brotli"}:
        parser.error(f"--need doesn't know {', '.join(sorted(unknown))}")

    failures, found = [], set()
    uses_library = []

    def judge(what, version, lowest, path, early=False):
        good = lowest is not None and version >= lowest and not early
        limit = f"lowest {text(lowest)}" if lowest else "not a line CodeTracer ships"
        if early:
            limit = "a pre-release"
        print(f"{'ok  ' if good else 'LOW '} {what} {text(version)} ({limit})  {path}")
        if not good:
            failures.append(f"{what} {text(version)} in {path}: {limit}")

    for root in args.folder:
        if not os.path.isdir(root):
            # A store path can be a single file; it holds none of these.
            if not os.path.exists(root):
                failures.append(f"{root} doesn't exist")
            continue
        for path, size in program_files(root):
            if BROTLI_FILE.search(os.path.basename(path)):
                found.add("brotli")
                if "brotlidec" in os.path.basename(path):
                    found.add("brotli's decoder")
                try:
                    judge("brotli", brotli_version(path), LOWEST_BROTLI, path)
                except (OSError, AttributeError) as error:
                    failures.append(f"{path}: its version can't be read: {error}")
                continue
            if size < SMALLEST_NODE:
                continue
            nodes = versions_in(path, NODE_RE)
            if not nodes:
                continue
            electrons = versions_in(path, ELECTRON_RE)
            found.add("electron" if electrons else "node")
            if holds(path, SHARED_BROTLI_RE):
                uses_library.append(path)
            for version, early in sorted(electrons):
                judge("Electron", version, LOWEST_ELECTRON.get(version[0]), path, early)
            holder = "Node.js in Electron" if electrons else "Node.js"
            for version, early in sorted(nodes):
                judge(holder, version, LOWEST_NODE.get(version[0]), path, early)

    if "brotli's decoder" not in found:
        for path in uses_library:
            failures.append(f"{path} uses a brotli library that is in none of the folders")
    for name in sorted(needed - found):
        failures.append(f"no {name} found, and this package must carry one")

    print()
    for failure in failures:
        print(f"FAILED: {failure}")
    if failures:
        return 1
    runtimes = sorted(found & {"node", "electron", "brotli"})
    print(f"PASSED: {', '.join(runtimes) or 'nothing of the three'} found, none too old")
    return 0


if __name__ == "__main__":
    sys.exit(main())
