#!/usr/bin/env bash
#
# em-cache-physical-test.sh — the WebAssembly core's build hands emcc an
# EM_CACHE whose path names no symlink.
#
# `ci/lib/web-core-build.sh` (the `frontend-wasm-panes` action) links the core
# with emcc. With EM_CACHE unset, nixpkgs' emcc wrapper picks
# `/tmp/<emscripten>_cache`, and on macOS `/tmp` is a symlink: emcc builds a
# missing system library there with `../`-relative source paths counted from
# the symlinked path, the compiler resolves them from the real one, and the
# link fails (see `ci/lib/em-cache.sh`). Linux has no such `/tmp`, so this
# test builds the same shape on any host: a directory reached through a
# symlink, standing in for `/tmp -> private/tmp`.
#
# THE FAKES, AND WHY. The question is which EM_CACHE the build hands its
# compiler, not whether Emscripten compiles. So `emcc` is a stub inside a
# fake Emscripten install laid out as nixpkgs lays one out
# (`<install>/bin/emcc`, `<install>/share/emscripten/cache`), and `nim` is a
# stub that writes the EM_CACHE it was given and fails, which stops the build
# where the real compile would begin. Everything up to that point, including
# the cache setup, is the real script, copied into a checkout that is itself
# reached through the symlink.
#
# Cases:
#   1. Nothing set: the cache is under the checkout's `.repro/build`, keyed by
#      the Emscripten install, seeded from its shipped cache, and physical.
#   2. CT_EM_CACHE_ROOT behind the symlink (what repro.nim declares): the
#      cache is under it, keyed, and physical; it wins over an inherited
#      EM_CACHE.
#   3. EM_CACHE behind the symlink, no root: that directory, resolved.
#
# Exit 0 if every check holds, 1 otherwise.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

work="$(mktemp -d "${TMPDIR:-/tmp}/em-cache-physical-test.XXXXXX")"
work="$(cd "${work}" && pwd -P)"
trap 'rm -rf "${work}"' EXIT

failures=0
fail() {
	echo "  FAIL: $*"
	failures=$((failures + 1))
}
ok() { echo "  ok: $*"; }

# The symlink that stands in for macOS's /tmp.
mkdir -p "${work}/private"
ln -s "${work}/private" "${work}/tmp"

# A fake Emscripten install, as nixpkgs lays it out.
install="${work}/store/fake-emscripten-9.9.9"
mkdir -p "${install}/bin" "${install}/share/emscripten/cache"
: >"${install}/share/emscripten/cache/sysroot_install.stamp"
printf '#!/usr/bin/env bash\nexit 0\n' >"${install}/bin/emcc"
mkdir -p "${work}/bin"
cat >"${work}/bin/nim" <<'EOF'
#!/usr/bin/env bash
printf '%s' "${EM_CACHE-<unset>}" >"${CT_TEST_EM_CACHE_RECORD:?}"
exit 1
EOF
chmod +x "${install}/bin/emcc" "${work}/bin/nim"

# IsoNim's applier, which the script checks for before it builds.
mkdir -p "${work}/isonim/src/isonim/web"
: >"${work}/isonim/src/isonim/web/frame_applier.js"

# A checkout reached through the symlink, carrying the real scripts.
mkdir -p "${work}/private/checkout/ci/lib"
for f in web-core-build.sh nim-cache-root.sh em-cache.sh; do
	[ -f "${repo_root}/ci/lib/${f}" ] && cp "${repo_root}/ci/lib/${f}" "${work}/private/checkout/ci/lib/"
done
checkout="${work}/tmp/checkout"

# run_build <record> [VAR=value ...]: run the copied web-core-build.sh with
# the fakes first on PATH and print nothing; the EM_CACHE `nim` saw lands in
# <record>.
run_build() {
	local record="$1"
	shift
	env -u EM_CACHE -u CT_EM_CACHE_ROOT \
		PATH="${work}/bin:${install}/bin:${PATH}" \
		ISONIM_SRC="${work}/isonim/src" \
		CT_NIM_CACHE_ROOT="${work}/nimcache" \
		CT_TEST_EM_CACHE_RECORD="${record}" \
		"$@" \
		bash "${checkout}/ci/lib/web-core-build.sh" "${work}/out" >/dev/null 2>&1
}

# check <label> <record> <expected>: the recorded EM_CACHE is <expected>,
# exists, and is its own physical path.
check() {
	local label="$1" record="$2" expected="$3" got
	got="$(cat "${record}" 2>/dev/null || echo '<no compile reached>')"
	if [ "${got}" != "${expected}" ]; then
		fail "${label}: EM_CACHE was '${got}', expected '${expected}'"
		return
	fi
	if [ ! -d "${got}" ] || [ "$(cd "${got}" && pwd -P)" != "${got}" ]; then
		fail "${label}: EM_CACHE '${got}' is not a physical directory"
		return
	fi
	ok "${label}: EM_CACHE is ${got}"
}

echo "--- 1. nothing set: the checkout's own cache, keyed and seeded ---"
run_build "${work}/rec1"
want="${work}/private/checkout/.repro/build/emscripten-cache/fake-emscripten-9.9.9"
check "default" "${work}/rec1" "${want}"
if [ -f "${want}/sysroot_install.stamp" ]; then
	ok "default: seeded from the install's shipped cache"
else
	fail "default: ${want} was not seeded from ${install}/share/emscripten/cache"
fi

echo "--- 2. CT_EM_CACHE_ROOT behind the symlink, over an inherited EM_CACHE ---"
run_build "${work}/rec2" CT_EM_CACHE_ROOT="${work}/tmp/root" EM_CACHE="${work}/tmp/inherited"
check "declared root" "${work}/rec2" "${work}/private/root/fake-emscripten-9.9.9"

echo "--- 3. EM_CACHE behind the symlink ---"
run_build "${work}/rec3" EM_CACHE="${work}/tmp/explicit"
check "explicit EM_CACHE" "${work}/rec3" "${work}/private/explicit"

if [ "${failures}" -ne 0 ]; then
	echo "em-cache-physical-test: ${failures} check(s) failed"
	exit 1
fi
echo "em-cache-physical-test: all checks passed"
