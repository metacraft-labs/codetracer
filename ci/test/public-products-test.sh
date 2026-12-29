#!/usr/bin/env bash
# ci/test/public-products-test.sh -- ci/build/public-products.py refuses an
# archive with a compiled file it does not list, or with a path into a checkout
# quiet-siblings.py lists: written plainly, behind a compiler's option, or in a
# compressed section. The ELF files are made here, byte by byte.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
tmp="$(mktemp -d)" || exit 1
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/plant.py" <<'EOF'
import io, struct, subprocess, sys, tarfile, zlib

PLACE, WANTED, OUT = sys.argv[1:4]
CT = "codetracer/src/build-debug-repro/bin/ct"
PATH = b"/work/ws/codetracer-rr/src/a.c"
FINE = b"../codetracer-rr/src/a.c codetracer-rr https://example.org/x/codetracer-rr /work/ws/isonim/a.c"


def elf(name, data, flags=0, wide=True, order="<"):
    """An ELF file with one section NAME besides its table of names."""
    names = b"\0" + name + b"\0.shstrtab\0"
    head, entry = (64, "2I4Q2I2Q") if wide else (52, "10I")
    at_names = head + len(data)
    table = at_names + len(names)
    row = lambda *v: struct.pack(order + entry, *v)
    ident = b"\x7fELF" + bytes([2 if wide else 1, 1 if order == "<" else 2, 1]) + bytes(9)
    header = ident + struct.pack(order + ("2HI3QI6H" if wide else "2HI3II6H"), 1, 62, 1, 0, 0, table, 0,
                                 head, 0, 0, struct.calcsize(order + entry), 3, 2)
    return (header + data + names + row(*[0] * 10) + row(1, 1, flags, 0, head, len(data), 0, 0, 1, 0)
            + row(len(name) + 2, 3, 0, 0, at_names, len(names), 0, 0, 1, 0))


def packed(method, data, wide=True, order="<"):
    # Enough other text that the path itself is coded, not stored as it is.
    data += b"\0" + b" ".join(b"symbol_%d" % (i * i) for i in range(400))
    body = zlib.compress(data) if method == 1 else subprocess.run(
        ["zstd", "-cq"], input=data, capture_output=True, check=True).stdout if method == 2 else data
    if method != 7 and PATH in data and b"codetracer-rr" in body:
        sys.exit("the path is still readable after packing; the case would prove nothing")
    head = struct.pack(order + "2I2Q", method, 0, len(data), 1) if wide else struct.pack(order + "3I", method, len(data), 1)
    return elf(b".debug_str", head + body, 0x800, wide, order)


files = {CT: elf(b".debug_str", FINE)}
made = {
    "nothing": lambda: {},
    "fine-compressed": lambda: {CT: packed(1, FINE)},
    "plain": lambda: {CT: elf(b".debug_str", b"\0" + PATH + b"\0")},
    "option-I": lambda: {CT: elf(b".debug_str", b"GNU C17 -O2 -I" + PATH + b" -g")},
    "option-isystem": lambda: {CT: elf(b".debug_str", b"GNU C17 -isystem" + PATH)},
    "option-in-text": lambda: {"codetracer/src/build-debug-repro/flags.txt": b"-I" + PATH},
    "zlib": lambda: {CT: packed(1, b"\0" + PATH + b"\0")},
    "zlib-option-I": lambda: {CT: packed(1, b"-I" + PATH)},
    "zlib-32-bit": lambda: {CT: packed(1, PATH, wide=False)},
    "zlib-big-endian": lambda: {CT: packed(1, PATH, order=">")},
    "zdebug": lambda: {CT: elf(b".zdebug_str", b"ZLIB" + struct.pack(">Q", len(PATH)) + zlib.compress(PATH))},
    "zstd": lambda: {CT: packed(2, b"\0" + PATH + b"\0")},
    "unknown-method": lambda: {CT: packed(7, FINE)},
    "cut-short": lambda: {CT: packed(1, FINE)[:-200]},
    "unlisted": lambda: {"codetracer/src/build-debug-repro/bin/other": elf(b".text", b"x")},
}
files.update(made[PLACE]())
with tarfile.open(OUT, "w:gz") as archive:
    for name, content in files.items():
        info = tarfile.TarInfo(name)
        info.size = len(content)
        archive.addfile(info, io.BytesIO(content))
EOF

failures=0
case_of() { # CASE WANTED: words of the refusal, or `ok`
	local out rc=0
	python3 -I "$tmp/plant.py" "$1" "$2" "$tmp/a.tar.gz" || {
		echo "  FAIL $1: the archive was not made"
		failures=1
		return
	}
	out="$(python3 -I ci/build/public-products.py "$tmp/a.tar.gz" 2>&1)" || rc=$?
	if { [ "$2" = ok ] && [ "$rc" = 0 ]; } || { [ "$2" != ok ] && [ "$rc" = 1 ] && [[ $out == *"$2"* ]]; }; then
		echo "  ok   $1"
	else
		echo "  FAIL $1: wanted '$2', got exit $rc: $out"
		failures=1
	fi
}

readonly path="holds a path into a checkout" unread="has sections this check cannot read"
case_of nothing ok
case_of fine-compressed ok
case_of plain "$path"
case_of option-I "$path"
case_of option-isystem "$path"
case_of option-in-text "$path"
case_of zlib "$path"
case_of zlib-option-I "$path"
case_of zlib-32-bit "$path"
case_of zlib-big-endian "$path"
case_of zdebug "$path"
if command -v zstd >/dev/null; then
	case_of zstd "$path"
else
	echo "  not run: zstd (no zstd program to plant it with)"
fi
case_of unknown-method "$unread"
case_of cut-short "$unread"
case_of unlisted "is not one of the public builds"
[ "$failures" = 0 ] || exit 1
echo "public-products-test: OK"
