#!/usr/bin/env bash
# Renews this folder's copy of tree-sitter-nim's generated parser. Run it after
# the grammar's revision or tree-sitter changed in the flake; it needs about
# 8 GB of memory and several minutes. ci/test/tree-sitter-nim-parser-test.sh
# holds that the copy is what `tree-sitter generate` writes.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
system="$(nix eval --impure --raw --expr builtins.currentSystem)"
pkg="$(nix build --no-link --print-out-paths "$here/../../..#packages.${system}.tree-sitter-nim-parser")"
if [ "$(<"$pkg/origin")" = repository ]; then
	echo "the copy is current"
	exit 0
fi
for f in parser.c node-types.json; do
	xz -T1 --lzma2=preset=9e,dict=64MiB,lc=4,lp=0,pb=0 -c "$pkg/src/$f" >"$here/$f.xz"
done
install -m 644 "$pkg/generated-from.txt" "$here/generated-from.txt"
echo "renewed; commit $here"
