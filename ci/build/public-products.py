#!/usr/bin/env python3
"""The archive ct-build shares holds compiled files of public builds only.

    public-products.py ARCHIVE    exit 1 and name each file that does not belong

PUBLIC lists the compiled files of ct-build's products, each built from public
repositories. Any other compiled file fails the packing step before the upload:
add it to the list when its sources are public, else keep it out of the archive.
A file is compiled by its content (ELF, Mach-O, PE, WebAssembly or an archive of
objects), whatever its name.

No file of the archive holds an absolute path into a checkout of one of
quiet-siblings.py's SIBLINGS either, as debug information does. A relative path
or a bare name, as in a message, is fine.
"""

import pathlib
import re
import runpy
import sys
import tarfile

DEBUG = "codetracer/src/build-debug-repro/"
PUBLIC = [
    DEBUG + r"bin/(ct|ct-test|ct-plugin-host|db-backend-record|io-mon|replay-server|session-manager)",
    DEBUG + r"lib/librepro_monitor_shim\.so",
    DEBUG + r"public/dist/[0-9a-f]+\.wasm",
    DEBUG + r"wasm-panes/core_wasm\.wasm",
    r"isonim-gpui/rust/target/windowed/debug/libgpui_nim_shim\.so",
    r"isonim-gpui/build/virtual-pointer",
]
COMPILED = (
    b"\x7fELF", b"\0asm", b"!<arch>\n", b"!<thin>\n", b"MZ", b"\xca\xfe\xba\xbe",
    b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xfe\xed\xfa\xce",
)

QUIET = pathlib.Path(__file__).resolve().parents[1] / "test" / "quiet-siblings.py"
SIBLINGS = "|".join(re.escape(name) for name in runpy.run_path(str(QUIET))["SIBLINGS"])
SOURCE = re.compile(rf"(?<![\w.~:/@+-])/(?:[\w.@+-]+/)+(?:{SIBLINGS})(?![\w.-])".encode())


def main(argv):
    if len(argv) != 1:
        print("usage: public-products.py ARCHIVE", file=sys.stderr)
        return 2
    compiled, other, paths = 0, [], []
    with tarfile.open(argv[0]) as archive:
        for member in archive:
            if not member.isfile():
                continue
            content = archive.extractfile(member).read()
            if SOURCE.search(content):
                paths.append(member.name)
            if not content.startswith(COMPILED):
                continue
            compiled += 1
            if not any(re.fullmatch(p, member.name) for p in PUBLIC):
                other.append(member.name)
    for name in other:
        print(f"::error::{name} is not one of the public builds ci/build/public-products.py lists")
    for name in paths:
        print(f"::error::{name} holds a path into a checkout quiet-siblings.py lists")
    if not compiled:
        print("::error::the archive holds no compiled file; the check reads nothing")
        return 1
    if other or paths:
        return 1
    print(f"public-products: {compiled} compiled files, each a public build")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
