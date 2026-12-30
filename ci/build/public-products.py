#!/usr/bin/env python3
"""The archive ct-build shares holds compiled files of public builds only.

    public-products.py ARCHIVE    exit 1 and name each file that does not belong

PUBLIC lists the compiled files of ct-build's products, each built from public
repositories. Any other compiled file fails the packing step before the upload:
add it to the list when its sources are public, else keep it out of the archive.
A file is compiled by its content (ELF, Mach-O, PE, WebAssembly or an archive of
objects), whatever its name.

No file of the archive holds an absolute path into a checkout of one of
quiet-siblings.py's SIBLINGS either, as debug information does, also behind a
compiler's option (`-I/path`) or in a compressed section of an ELF file. A
relative path or a bare name, as in a message, is fine.
"""

import pathlib
import re
import runpy
import shutil
import struct
import subprocess
import sys
import tarfile
import zlib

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
# A compiler's option that takes its path in the same word, as producer strings
# of debug information hold them.
OPTION = r"-(?:[BFILT]|isystem|iquote|idirafter|iprefix|iwithprefix|isysroot|include|imacros)"
SOURCE = re.compile(rf"(?<![\w.~:/@+-])(?:{OPTION})?/(?:[\w.@+-]+/)+(?:{SIBLINGS})(?![\w.-])".encode())

SHF_COMPRESSED = 0x800


def zstd(data):
    """DATA decompressed: by Python 3.14's module, else by the zstd program."""
    try:
        from compression import zstd as module
    except ImportError:
        program = shutil.which("zstd")
        if not program:
            raise ValueError("neither Python's compression.zstd nor a zstd program is here") from None
        done = subprocess.run([program, "-dcq"], input=data, capture_output=True, check=False)
        if done.returncode:
            raise ValueError("zstd cannot read it") from None
        return done.stdout
    return module.decompress(data)


def compressed_sections(content):
    """The compressed sections of an ELF file, decompressed; ValueError when one cannot be read."""
    if not content.startswith(b"\x7fELF"):
        return
    try:
        wide, order = content[4] == 2, "<" if content[5] == 1 else ">"
        table = struct.unpack_from(order + ("Q" if wide else "I"), content, 40 if wide else 32)[0]
        size, count, names = struct.unpack_from(order + "3H", content, 58 if wide else 46)
        if not table:
            return
        entry = order + ("2I4Q" if wide else "6I")
        def header(i):
            return struct.unpack_from(entry, content, table + i * size)

        # Past 0xfeff sections the first header holds the count and the index.
        first = header(0)
        count = count or first[5]
        if names == 0xFFFF:
            names = struct.unpack_from(order + "I", content, table + (40 if wide else 24))[0]
        strings = header(names)[4]
        for i in range(1, count):
            name, kind, flags, _, start, length = header(i)
            if kind == 8:  # SHT_NOBITS: no bytes in the file
                continue
            data = content[start : start + length]
            if len(data) != length:
                raise ValueError("a section ends behind the end of the file")
            if flags & SHF_COMPRESSED:
                method = struct.unpack_from(order + "I", data)[0]
                data = data[24 if wide else 12 :]
                if method not in (1, 2):
                    raise ValueError(f"compression method {method} is not known")
                yield zlib.decompress(data) if method == 1 else zstd(data)
            elif content.startswith(b".zdebug", strings + name):
                # The older form: "ZLIB", the size in 8 bytes, the data.
                yield zlib.decompress(data[12:])
    except (struct.error, IndexError, zlib.error) as error:
        raise ValueError(str(error)) from error


def main(argv):
    if len(argv) != 1:
        print("usage: public-products.py ARCHIVE", file=sys.stderr)
        return 2
    compiled, other, paths, unread = 0, [], [], []
    with tarfile.open(argv[0]) as archive:
        for member in archive:
            if not member.isfile():
                continue
            content = archive.extractfile(member).read()
            try:
                if SOURCE.search(content) or any(SOURCE.search(s) for s in compressed_sections(content)):
                    paths.append(member.name)
            except ValueError as error:
                unread.append((member.name, error))
            if not content.startswith(COMPILED):
                continue
            compiled += 1
            if not any(re.fullmatch(p, member.name) for p in PUBLIC):
                other.append(member.name)
    for name in other:
        print(f"::error::{name} is not one of the public builds ci/build/public-products.py lists")
    for name in paths:
        print(f"::error::{name} holds a path into a checkout quiet-siblings.py lists")
    for name, error in unread:
        print(f"::error::{name} has sections this check cannot read: {error}")
    if not compiled:
        print("::error::the archive holds no compiled file; the check reads nothing")
        return 1
    if other or paths or unread:
        return 1
    print(f"public-products: {compiled} compiled files, each a public build")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
