#!/usr/bin/env bash
# ci/test/unpack-ct-build-products-test.sh -- a short ct-build products download
# is caught before extraction and downloaded again; a whole one unpacks.
#
# Run 44269676398: GPUI shard 15 and TUI shard 7 got a truncated archive from
# actions/download-artifact, which reported success, and failed in tar.
set -euo pipefail
cd "$(dirname "$0")/../.."
failures=0
fail() {
	echo "  FAIL $*"
	failures=$((failures + 1))
}
ok() { echo "  ok   $*"; }
check() {
	local good="$1" bad="$2"
	shift 2
	if "$@"; then ok "$good"; else fail "$bad"; fi
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src/codetracer/src/build-debug" "$work/dl" "$work/short" "$work/dest" "$work/dest2"
head -c 2000000 /dev/urandom >"$work/src/codetracer/src/build-debug/ct"
tar -czf "$work/dl/ct-build-products.tar.gz" -C "$work/src" codetracer
size="$(stat -c %s "$work/dl/ct-build-products.tar.gz")"
head -c $((size / 2)) "$work/dl/ct-build-products.tar.gz" >"$work/short/ct-build-products.tar.gz"

unpack() {
	CT_BUILD_PRODUCTS_DEST="$2" bash ci/unpack-ct-build-products.sh "$1" >"$work/out" 2>&1
}
check "a whole archive unpacks" "a whole archive did not unpack: $(cat "$work/out" 2>/dev/null)" \
	unpack "$work/dl" "$work/dest"
check "and its files arrive intact" "the unpacked file differs" \
	cmp -s "$work/src/codetracer/src/build-debug/ct" "$work/dest/codetracer/src/build-debug/ct"
set +e
unpack "$work/short" "$work/dest2"
rc=$?
set -e
check "a truncated archive exits 3" "a truncated archive exited ${rc}" test "$rc" = 3
check "and says it is incomplete" "no 'incomplete' message: $(cat "$work/out")" grep -q "is incomplete" "$work/out"
check "and extracts nothing" "a truncated archive left files behind" test -z "$(ls -A "$work/dest2")"
set +e
unpack "$work/no-such-dir" "$work/dest2"
rc=$?
set -e
check "a missing archive exits 3" "a missing archive exited ${rc}" test "$rc" = 3

# The products' recorded runtime closure is realised where this store lacks
# it (run 44612896066: ct ran against glibc-2.40-66, missing on every GPUI
# shard, and `ct record` exited 127). A fake nix-store records what it is
# asked; a path already present is not asked for.
missing=/nix/store/00000000000000000000000000000000-glibc-test-only
present="$(readlink -f "$(command -v bash)" | grep -oE '^/nix/store/[^/]+' || echo /)"
mkdir -p "$work/isrc/codetracer/src/build-debug-repro/bin" "$work/idl" "$work/idest" "$work/idest2" "$work/fakebin"
printf '%s\n%s\n' "$missing" "$present" >"$work/isrc/codetracer/src/build-debug-repro/nix-runtime-closure.txt"
tar -czf "$work/idl/ct-build-products.tar.gz" -C "$work/isrc" codetracer
# shellcheck disable=SC2016 # the fake's own script, expanded when it runs
printf '#!/usr/bin/env bash\necho "$*" >>"%s/realised"\nexit "${FAKE_NIX_STORE_RC:-0}"\n' "$work" >"$work/fakebin/nix-store"
chmod +x "$work/fakebin/nix-store"
# shellcheck disable=SC2016 # bash -c expands its own positional parameters
check "an archive with a runtime closure unpacks" "it did not unpack: $(cat "$work/out")" \
	env PATH="$work/fakebin:$PATH" CT_BUILD_PRODUCTS_DEST="$work/idest" \
	bash -c 'bash ci/unpack-ct-build-products.sh "$1" >"$2" 2>&1' _ "$work/idl" "$work/out"
check "and only the closure's missing paths are realised" "nix-store was asked: $(cat "$work/realised" 2>/dev/null)" \
	grep -qx -- "--realise ${missing}" "$work/realised"
check "and says so" "no 'realised' message: $(cat "$work/out")" grep -q "realised 1 store path(s)" "$work/out"
# shellcheck disable=SC2016 # bash -c expands its own positional parameters
check "a path that cannot be realised is named, and the unpack still succeeds" "it failed or said nothing: $(cat "$work/out")" \
	env PATH="$work/fakebin:$PATH" CT_BUILD_PRODUCTS_DEST="$work/idest2" FAKE_NIX_STORE_RC=1 \
	bash -c 'bash ci/unpack-ct-build-products.sh "$1" >"$2" 2>&1 && grep -q "could not be realised.*${3}" "$2"' _ "$work/idl" "$work/out" "$missing"

# The recorder takes an ELF file's interpreter and RUNPATH, closed over: run
# on this shell's own bash, it lists bash's glibc, and skips a non-ELF file.
if command -v readelf >/dev/null 2>&1 && command -v nix-store >/dev/null 2>&1 && [ "$present" != / ]; then
	printf 'not elf\n' >"$work/plain"
	bash ci/build/record-runtime-closure.sh "$work/closure" "$(readlink -f "$(command -v bash)")" "$work/plain" >/dev/null
	check "the recorder lists an ELF file's interpreter's store path" "its list: $(cat "$work/closure")" \
		grep -qE '^/nix/store/[a-z0-9]{32}-glibc-' "$work/closure"
	glibc="$(grep -m1 -E '^/nix/store/[a-z0-9]{32}-glibc-' "$work/closure" || true)"
	check "and closes over it" "its list lacks some of ${glibc}'s closure" \
		test -n "$glibc" -a -z "$(nix-store -qR "$glibc" | sort -u | comm -23 - "$work/closure")"
else
	echo "  skip the recorder checks: readelf or nix-store is not on PATH"
fi
check "ct-build.yml records the runtime closure into what it packs" "ct-build.yml does not record it" \
	grep -qF 'bash ci/build/record-runtime-closure.sh' .github/workflows/ct-build.yml

# shellcheck disable=SC2016 # the workflow lines, literally
for f in .github/workflows/gpui-window-captures.yml .github/workflows/tui-tests.yml .github/workflows/scenario-lanes.yml; do
	check "$f unpacks through the script, and may fail into a retry" "$f: no checked unpack step" \
		grep -q 'run: bash ci/unpack-ct-build-products.sh "${RUNNER_TEMP}/ct-build"$' "$f"
	check "$f downloads again when the first unpack fails" "$f: no retry download" \
		grep -q 'Restore the ct-build products again, the first download being incomplete' "$f"
	check "$f unpacks the second download" "$f: no second unpack" \
		grep -q 'run: bash ci/unpack-ct-build-products.sh "${RUNNER_TEMP}/ct-build-retry"$' "$f"
done

# ct-build packs build-once's output directory, which the justfile names as
# `require-runtime-assets`' OUT_ROOT. 471fb023529 moved it to
# src/build-debug-repro and ct-build kept packing src/build-debug: run
# 44444132651's ct-build failed at "Cannot stat" and no shard ran.
out_root="$(sed -nE 's/^require-runtime-assets OUT_ROOT="([^"]+)":.*/\1/p' justfile)"
if [ -n "$out_root" ] && grep -qF " codetracer/${out_root} \\" .github/workflows/ct-build.yml; then
	ok "ct-build packs build-once's output directory (${out_root})"
else
	fail "ct-build does not pack build-once's output directory '${out_root}' (justfile require-runtime-assets OUT_ROOT)"
fi

# The workflow's own packing step, over a planted tree.
awk '/- name: Pack the products the shards use/ { p = 1 } p && /^          cd \.\.$/ { q = 1 } p && q && !/^          / { exit } q { print }' \
	.github/workflows/ct-build.yml >"$work/pack.sh"
ws="$work/ws"
debug="$ws/codetracer/src/build-debug-repro"
mkdir -p "$debug/bin" "$debug/wasm-panes" "$ws/codetracer/ci/build" "$ws/codetracer/ci/test" "$ws/isonim-gpui/rust/target/windowed/debug" "$ws/isonim-gpui/build" "$work/packbin"
cp ci/build/*.py "$ws/codetracer/ci/build/" 2>/dev/null || true
cp ci/test/quiet-siblings.py "$ws/codetracer/ci/test/"
# An ELF header that says it has no sections: the packing step reads the
# sections of what it packs, and refuses a file it cannot read.
elf() { printf '\177ELF\2\1\1' && head -c 57 /dev/zero; }
for f in "$debug/bin/ct" "$debug/bin/replay-server" "$debug/bin/libmcr_emulator.so" \
	"$ws/isonim-gpui/rust/target/windowed/debug/libgpui_nim_shim.so" "$ws/isonim-gpui/build/virtual-pointer"; do
	{ elf && printf planted; } >"$f"
done
printf '\0asm planted' >"$debug/wasm-panes/core_wasm.wasm"
echo '{}' >"$debug/index.js"
# `nix develop SHELL --command CMD...` runs CMD here.
# shellcheck disable=SC2016 # the planted script's own text
printf '#!/usr/bin/env bash\nwhile [ "$1" != --command ]; do shift; done\nshift\nexec "$@"\n' >"$work/packbin/nix"
chmod +x "$work/packbin/nix"
pack() { (cd "$ws/codetracer" && env PATH="$work/packbin:$PATH" GITHUB_WORKSPACE="$PWD" RUNNER_TEMP="$work" bash -e "$1") >"$work/out" 2>&1; }

check "ct-build's packing step passes over public builds" "it failed: $(cat "$work/out")" pack "$work/pack.sh"
members="$(tar -tzf "$work/ct-build-products.tar.gz")"
check "it packs replay-server" "it is not in: $members" grep -q 'bin/replay-server$' <<<"$members"
check "it leaves the emulator's library out" "the library is packed" test "$(grep -c mcr_emulator <<<"$members")" = 0
sed "s/--exclude='[^']*' //" "$work/pack.sh" >"$work/pack-all.sh"
if ! pack "$work/pack-all.sh" && grep -q 'bin/libmcr_emulator.so is not one of the public builds' "$work/out"; then
	ok "packing the library fails the step and names it"
else
	fail "the step packs the library and passes: $(cat "$work/out")"
fi
for kind in 'bin/helper|\177ELF' 'lib/plugin.so|\177ELF' 'public/dist/data.bin|\0asm' 'lib/objects.a|!<arch>\n'; do
	planted="$debug/${kind%%|*}"
	mkdir -p "$(dirname "$planted")"
	# shellcheck disable=SC2059 # the magic number is the format
	printf "${kind#*|}planted" >"$planted"
	if ! pack "$work/pack.sh" && grep -qF "${kind%%|*} is not one of the public builds" "$work/out"; then
		ok "a compiled file that is not listed (${kind%%|*}) fails the step"
	else
		fail "${kind%%|*} is packed: $(cat "$work/out")"
	fi
	rm "$planted"
done

# What a listed file holds: an absolute path into a private checkout fails.
holds() { { elf && printf '\0%s\0' "$1"; } >"$debug/bin/ct"; }
for path in /w/codetracer-native-recorder/ct_emulator/build /w/codetracer/../isonim-zgui/src/a.nim; do
	holds "$path"
	if ! pack "$work/pack.sh" && grep -q 'bin/ct holds a path into a checkout' "$work/out"; then
		ok "a path into a private checkout ($path) fails the step"
	else
		fail "$path is packed: $(cat "$work/out")"
	fi
done
for text in ../codetracer-native-recorder/ct_cli https://github.com/metacraft-labs/codetracer-native-recorder /w/codetracer-trace-format/a.rs; do
	holds "$text"
	check "$text in a listed file passes" "it fails: $(cat "$work/out")" pack "$work/pack.sh"
done

# Each job that unpacks the products builds the library after its last unpack.
late="$(awk '
	FNR == 1 { if (u > b) print f; u = b = 0; f = FILENAME }
	/unpack-ct-build-products\.sh "\$\{RUNNER_TEMP\}\/ct-build(-retry)?"$/ { u = FNR; n++ }
	/bash ci\/build\/emulator-library\.sh$/ { b = FNR }
	END { if (u > b) print f; if (n < 7) print "only " n " unpack steps found" }' .github/workflows/*.yml)"
check "each job that restores the products builds the library after" "not in: $late" test -z "$late"

echo
if [ "$failures" -gt 0 ]; then
	echo "$failures failure(s)"
	exit 1
fi
echo "all checks passed"
