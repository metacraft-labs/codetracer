#!/usr/bin/env python3
"""Contract suite for ci/test/shipped-runtimes.py: every way it must refuse a
package, on small planted files, and the ones it must let through."""

import contextlib
import importlib.util
import io
import os
import subprocess
import sys
import tempfile

CHECK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "shipped-runtimes.py")
spec = importlib.util.spec_from_file_location("shipped_runtimes", CHECK)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

ELF, MACHO = b"\x7fELF", b"\xcf\xfa\xed\xfe"
results = []


def arm(name, good, output=""):
    results.append(good)
    print(f"{'PASSED' if good else 'FAILED'}: {name}")
    if not good:
        print(output)


def program(root, path, body, magic=ELF, size=24 * 1024 * 1024, at=4096):
    """A sparse file, large enough to be looked into, with `body` inside."""
    path = os.path.join(root, path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as handle:
        handle.write(magic)
        handle.seek(at)
        handle.write(body)
        handle.truncate(max(size, at + len(body)))


def run(root, *options):
    done = subprocess.run(
        [sys.executable, CHECK, *options, root], capture_output=True, text=True, check=False
    )
    return done.returncode, done.stdout + done.stderr


def package(plant, *options):
    with tempfile.TemporaryDirectory() as root:
        plant(root)
        return run(root, *options)


def expect(name, plant, code, wanted, *options):
    rc, out = package(plant, *options)
    arm(name, rc == code and all(part in out for part in wanted), f"rc {rc}\n{out}")


GOOD_ELECTRON = b"\0Electron/44.13.3\0node-v24.24.0\0"


def good(root):
    # As large as the smallest real ones.
    program(root, "bin/node.real", b"\0node-v24.24.0\0", size=80 * 1024 * 1024)
    program(root, "electron/dist/electron", GOOD_ELECTRON, size=80 * 1024 * 1024)


expect("a package with repaired runtimes passes", good, 0,
       ["Node.js 24.24.0", "Electron 44.13.3", "Node.js in Electron 24.24.0", "PASSED"],
       "--need", "node,electron")

for line, lowest in check.LOWEST_NODE.items():
    below = (line, lowest[1], lowest[2] - 1)
    expect(f"Node.js {check.text(lowest)} passes",
           lambda root, v=lowest: program(root, "bin/node", b"node-v" + check.text(v).encode()),
           0, ["PASSED"], "--need", "node")
    expect(f"Node.js {check.text(below)} is refused, and named",
           lambda root, v=below: program(root, "bin/node", b"node-v" + check.text(v).encode()),
           1, [f"FAILED: Node.js {check.text(below)}", "bin/node"], "--need", "node")

expect("a Node.js line that isn't shipped is refused, however new",
       lambda root: program(root, "bin/node", b"node-v20.99.0"), 1, ["not a line CodeTracer ships"])

expect("an old Node.js inside a new Electron is refused",
       lambda root: program(root, "electron", b"Electron/44.13.3\0node-v24.19.0"),
       1, ["FAILED: Node.js in Electron 24.19.0"], "--need", "electron")

for old in ("44.13.2", "30.0.0", "45.8.1"):
    expect(f"Electron {old} is refused, whatever Node.js it says it holds",
           lambda root, v=old: program(root, "electron", f"Electron/{v}\0node-v24.24.0".encode()),
           1, [f"FAILED: Electron {old}"], "--need", "electron")

for word in ("rc.1", "nightly20261201", "test2026", "v8-canary2026", "pre"):
    expect(f"Node.js 24.24.0-{word} is refused",
           lambda root, w=word: program(root, "bin/node", b"node-v24.24.0-" + w.encode()), 1,
           ["a pre-release"])
for word in ("alpha.1", "beta.2", "nightly.2026"):
    expect(f"Electron 45.9.0-{word} is refused",
           lambda root, w=word: program(
               root, "electron", f"Electron/45.9.0-{w}\0node-v24.24.0".encode()), 1,
           ["a pre-release"])
expect("an old Electron beside a good one in the same file is refused",
       lambda root: program(root, "electron", GOOD_ELECTRON + b"Electron/44.1.1"), 1,
       ["FAILED: Electron 44.1.1"])
expect("the name of a good Node.js's archive is no pre-release",
       lambda root: program(root, "bin/node", b"node-v24.24.0-linux-x64.tar.xz"), 0, ["PASSED"])

for old in ("22.22.2", "26.0.0"):
    expect(f"an old {old} beside a good 24.24.0 in the same file is refused",
           lambda root, v=old: program(root, "node", f"node-v24.24.0\0node-v{v}".encode()), 1,
           [f"FAILED: Node.js {old}"])

expect("the macOS framework is read like the Linux program",
       lambda root: program(root, "Electron Framework", GOOD_ELECTRON, magic=MACHO),
       0, ["PASSED: electron"], "--need", "electron")

for name, magic in (("universal Mach-O", b"\xca\xfe\xba\xbe"),
                    ("large universal Mach-O", b"\xca\xfe\xba\xbf"), ("Windows", b"MZ\x90\0")):
    expect(f"a {name} program is read",
           lambda root, m=magic: program(root, "node", b"node-v22.22.2", magic=m), 1, ["22.22.2"])

for cut in range(1, 24):
    expect(f"a pre-release cut after {cut} characters by the end of a piece is refused",
           lambda root, c=cut: program(root, "bin/node", b"node-v24.24.0-nightly2026", at=check.PIECE - c),
           1, ["a pre-release"], "--need", "node")
    expect(f"a version cut after {cut} characters by the end of a piece is read whole",
           lambda root, c=cut: program(root, "bin/node", b"node-v22.22.22", at=check.PIECE - c),
           1, ["Node.js 22.22.22 "], "--need", "node")

    expect(f"a good version cut after {cut} characters isn't taken for an older one",
           lambda root, c=cut: program(root, "bin/node", b"node-v22.23.10", at=check.PIECE - c),
           0, ["Node.js 22.23.10 "], "--need", "node")

for size in (5 * check.PIECE, 5 * check.PIECE + 7):
    expect(f"a version at the very end of a file of {size} bytes is read",
           lambda root, s=size: program(root, "bin/node", b"node-v22.22.2", size=s, at=s - 13),
           1, ["22.22.2"], "--need", "node")

expect("a package without the Node.js it must carry is refused",
       lambda root: program(root, "electron", GOOD_ELECTRON), 1,
       ["no node found"], "--need", "node,electron")

expect("a package without the Electron it must carry is refused",
       lambda root: program(root, "node", b"node-v24.24.0"), 1,
       ["no electron found"], "--need", "node,electron")
expect("a package without the brotli it must carry is refused",
       lambda root: program(root, "node", b"node-v24.24.0"), 1,
       ["no brotli found"], "--need", "node,brotli")
expect("everything that's missing is named, not only the first", lambda root: None, 1,
       ["no brotli found", "no electron found", "no node found"], "--need", "node,electron,brotli")
expect("a small program that only names a version is no Node.js",
       lambda root: program(root, "installer", b"node-v18.0.0", size=4096), 0, ["nothing of the three"])
expect("a runtime nobody knows can't be demanded", good, 2, ["doesn't know deno"], "--need", "deno")

expect("a text that only mentions a version is no Node.js",
       lambda root: program(root, "README", b"node-v24.24.0", magic=b"# He"), 1,
       ["no node found"], "--need", "node")


def linked(root):
    program(root, "real/node", b"node-v22.22.2")
    os.makedirs(os.path.join(root, "bin"))
    os.symlink("../real/node", os.path.join(root, "bin/node"))
    os.symlink("nowhere", os.path.join(root, "bin/dangling"))


def beside_dangling(root):
    program(root, "bin/node", b"node-v22.22.2")
    for number in range(20):
        os.symlink("nowhere", os.path.join(root, f"bin/{number}"))


expect("a linked program is read, and a dangling link is no error", linked, 1, ["22.22.2"])
expect("dangling links don't end the look into their folder", beside_dangling, 1, ["22.22.2"])



def linked_folder(root):
    program(root, "elsewhere/node", b"node-v22.22.2")
    os.makedirs(os.path.join(root, "package"))
    os.symlink("../elsewhere", os.path.join(root, "package/bin"))
    os.symlink(".", os.path.join(root, "package/again"))


with tempfile.TemporaryDirectory() as outer:
    linked_folder(outer)
    rc, out = run(os.path.join(outer, "package"))
    arm("a program behind a linked folder is read, and a folder that links to itself ends",
        rc == 1 and "22.22.2" in out, out)

with tempfile.TemporaryDirectory() as one, tempfile.TemporaryDirectory() as two:
    program(one, "node", b"node-v24.24.0")
    program(two, "node", b"node-v22.22.2")
    rc, out = run(two, one)[0], run(one, two)
    arm("every folder is read, not only the first or the last", rc == 1 and out[0] == 1, out[1])

expect("a brotli whose version can't be read is refused",
       lambda root: program(root, "lib/libbrotlidec.so.1", b"", size=64), 1,
       ["libbrotlidec.so.1: its version can't be read"])

rc, out = run("/nonexistent/package")
arm("a folder that doesn't exist is refused", rc == 1 and "doesn't exist" in out, out)


# The version brotli answers with is one number, 12 bits to a part. A real
# library answers only on its own system, so from here on a planted one does.
class Library:
    def __init__(self, path):
        with open(path, "rb") as handle:
            kind, value = handle.read()[4:].decode().split()
        if value == "none":
            return
        setattr(self, f"Brotli{kind}Version", type("F", (), {"__call__": lambda _: int(value, 16)})())


check.ctypes.CDLL = Library


def brotli(root, name, version, kind=None):
    kind = kind or ("Decoder" if "dec" in name else "Encoder")
    major, minor, patch = version
    value = major << 24 | minor << 12 | patch
    program(root, f"lib/{name}", f"{kind} {value:#x}".encode(), size=0, at=4)


def expect_here(name, plant, code, wanted, *options):
    """Like expect, in this process, where the planted libraries answer."""
    with tempfile.TemporaryDirectory() as root:
        plant(root)
        sys.argv, said = [CHECK, *options, root], io.StringIO()
        with contextlib.redirect_stdout(said):
            rc = check.main()
    out = said.getvalue()
    arm(name, rc == code and all(part in out for part in wanted), f"rc {rc}\n{out}")


expect_here("a brotli that doesn't answer for its version is refused",
            lambda root: program(root, "lib/libbrotlidec.so.1", b"Decoder none", size=0, at=4),
            1, ["its version can't be read"])
expect_here("an Electron that uses a brotli library is refused without it",
            lambda root: program(root, "electron", GOOD_ELECTRON + b"libbrotlidec.so.1\0"),
            1, ["electron uses a brotli library that is in none of the folders"])

for file in ("libbrotlidec.so.1", "libbrotlienc.so", "libbrotlidec.1.dylib", "libbrotlienc.dylib",
             "libbrotlidec-3fa9c1.so.1", "libbrotlienc-3fa9c1.dylib"):
    expect_here(f"{file} 1.2.1 passes", lambda root, f=file: brotli(root, f, (1, 2, 1)),
                0, ["ok   brotli 1.2.1", "PASSED: brotli found"], "--need", "brotli")
    for version in ((1, 1, 0), (1, 2, 0)):
        expect_here(f"{file} {check.text(version)} is refused",
                    lambda root, f=file, v=version: brotli(root, f, v),
                    1, [f"FAILED: brotli {check.text(version)}"])

for name in ("libbrotlidec.so.1", "libbrotlidec.1.dylib", "libbrotlidec.dylib"):

    def user(root, library=name, at=4096):
        program(root, "bin/node", b"node-v24.24.0\0".ljust(32, b"\0") + library.encode(), at=at)

    missing = ["bin/node uses a brotli library that is in none of the folders"]
    expect_here(f"a Node.js that uses {name} is refused without it", user, 1, missing)
    expect_here(f"a Node.js that uses {name} is refused with an encoder alone",
                lambda root, u=user: (u(root), brotli(root, "libbrotlienc.so.1", (1, 2, 1))),
                1, missing)
    expect_here(f"a Node.js that uses {name} passes beside a good one",
                lambda root, u=user, n=name: (u(root), brotli(root, n, (1, 2, 1))),
                0, ["PASSED: brotli, node found"])
    expect_here(f"a Node.js that uses {name} is refused beside an old one",
                lambda root, u=user, n=name: (u(root), brotli(root, n, (1, 1, 0))),
                1, ["FAILED: brotli 1.1.0"])
    expect_here(f"{name} is found where a piece of the file ends",
                lambda root, u=user: u(root, at=check.PIECE - 40), 1, missing)

print(f"\n{sum(results)} of {len(results)} passed")
sys.exit(0 if all(results) and results else 1)
