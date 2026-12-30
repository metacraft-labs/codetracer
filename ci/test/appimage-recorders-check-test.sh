#!/usr/bin/env bash
# =============================================================================
# The two checks that keep a Linux package from being made without a recorder
# (appimage-scripts/bundle_ruby_recorder.sh and check_recorders.sh), each seen
# to pass and to fail.
#
# The AppDir here is a small one: a `bin/` with the real recorders, no
# CodeTracer. One is taken away, or replaced by a build that cannot record, at
# a time:
#
#   * no codetracer-ruby-recorder checkout: the build stops, and says where it
#     looked;
#   * the Ruby recorder's sources without its native extension, as a plain
#     clone has them;
#   * the Ruby recorder with an extension it finds only where it may write, and
#     with one that is a link into the build directory;
#   * more of the Ruby recorder's checkout than the package needs;
#   * no `nargo`; no `wazero`; no Ruby recorder;
#   * a `wazero` built with CGO_ENABLED=0, which runs programs but has no trace
#     writer.
#
# The check leaves the tree as it was. The test also holds the recipe to calling both, the second one on the finished tree
# and before `appimagetool` seals it.
#
# NOT shown here: that the recorders work after build_appimage.sh has rewritten
# their library paths and wrapped them. Only the real build, which runs
# check_recorders.sh on its own tree, can say so.
#
# Mocks: none. Needs the dev shell (nix, go, rustc, nargo, wazero, ruby) and
# the codetracer-ruby-recorder and codetracer-wasm-recorder siblings.
#
# Run: just test-appimage-recorders-check
# =============================================================================
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
siblings="$(cd "${root}/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/appimage-recorders.XXXXXX")"
trap 'chmod -R u+w "${work}"; rm -rf "${work}"' EXIT
fails=0
ok() { echo "  [OK] $1"; }
bad() {
	echo "  [FAILED] $1" >&2
	fails=$((fails + 1))
}
must() { "$@" || {
	echo "ERROR: cannot run this test: $*" >&2
	exit 2
}; }

ruby_checkout="${siblings}/codetracer-ruby-recorder"
wasm_checkout="${siblings}/codetracer-wasm-recorder"
must test -d "${ruby_checkout}/gems"
must test -f "${wasm_checkout}/go.mod"
for tool in nix go rustc nargo wazero ruby; do must command -v "${tool}" >/dev/null; done

native="$(must nix build --no-link --print-out-paths "${root}#ruby-recorder-native")" || exit 2
(cd "${wasm_checkout}" && CGO_ENABLED=0 go build -o "${work}/wazero-without-cgo" ./cmd/wazero) || exit 2

# A clone of the recorder as git has it, whatever was built in the sibling.
mkdir "${work}/clone"
must git -C "${ruby_checkout}" archive --output="${work}/clone.tar" HEAD
must tar -xf "${work}/clone.tar" -C "${work}/clone"

app="${work}/app"
fresh() {
	rm -rf "${app}"
	mkdir -p "${app}/bin"
	ln -s "$(command -v ruby)" "${app}/bin/ruby"
	ln -s "$(command -v nargo)" "${app}/bin/nargo"
	ln -s "$(command -v wazero)" "${app}/bin/wazero"
	bash "${root}/appimage-scripts/bundle_ruby_recorder.sh" "${app}" "${native}" "${work}/absent" "${work}/clone" || exit 2
	chmod -R u+w "${app}"
}
extension=codetracer-ruby-recorder/gems/codetracer-ruby-recorder/ext/native_tracer/target/release
listing() { (cd "${app}" && find . -printf '%p %y %s %m %T@ %l\n' | sort); }

# refuses <case> <what the message has to say> [<recorder that has to be fine>...]
refuses() {
	local name="$1" says="$2" status=0
	shift 2
	bash "${root}/appimage-scripts/check_recorders.sh" "${app}" >"${work}/log" 2>&1 || status=$?
	if [ "${status}" -ne 1 ] || ! grep -qF -- "${says}" "${work}/log"; then
		bad "${name}: exit ${status}, wanted 1 and '${says}'"
		sed 's/^/    /' "${work}/log" >&2
		return
	fi
	for other in "$@"; do
		grep -qx "check-recorders: ${other}: recorded" "${work}/log" || {
			bad "${name}: ${other} was to be fine"
			return
		}
	done
	ok "${name}"
}

echo "[Suite] a package is not made without its recorders"

fresh
shipped="$(cd "${app}/codetracer-ruby-recorder" && find . -mindepth 1 -maxdepth 1 | LC_ALL=C sort | tr '\n' ' ')"
if [ "${shipped}" = "./LICENSE ./gems ./version.txt " ]; then
	ok "only the Ruby recorder's gems, licence and version are shipped"
else
	bad "only the Ruby recorder's gems, licence and version are shipped, not: ${shipped}"
fi
listing >"${work}/before"
if bash "${root}/appimage-scripts/check_recorders.sh" "${app}" >"${work}/log" 2>&1; then
	ok "all three recorders record"
else
	bad "all three recorders record"
	sed 's/^/    /' "${work}/log" >&2
fi
if listing | diff "${work}/before" - >"${work}/log"; then
	ok "the check leaves the tree as it was"
else
	bad "the check leaves the tree as it was"
	sed 's/^/    /' "${work}/log" >&2
fi

fresh
mv "${app}/${extension}/codetracer_ruby_recorder.so" "${app}/${extension}/libcodetracer_ruby_recorder.so"
refuses "an extension the Ruby recorder has to link first" "not working: Ruby" Noir WebAssembly
ln -s "${app}/${extension}/libcodetracer_ruby_recorder.so" "${app}/${extension}/codetracer_ruby_recorder.so"
refuses "an extension that is a link into the build directory" "links into the build directory" Noir WebAssembly

mkdir -p "${work}/empty/bin"
status=0
bash "${root}/appimage-scripts/bundle_ruby_recorder.sh" "${work}/empty" "${native}" "${work}/absent" >"${work}/log" 2>&1 || status=$?
if [ "${status}" -eq 1 ] && grep -qF "${work}/absent" "${work}/log" && [ ! -e "${work}/empty/codetracer-ruby-recorder" ]; then
	ok "no Ruby recorder checkout stops the build"
else
	bad "no Ruby recorder checkout stops the build: exit ${status}"
fi

fresh
rm -r "${app:?}/${extension}"
refuses "the Ruby recorder without its native extension" "not working: Ruby" Noir WebAssembly

fresh
rm -r "${app}/codetracer-ruby-recorder" "${app}/bin/codetracer-ruby-recorder"
refuses "no Ruby recorder" "not working: Ruby" Noir WebAssembly

fresh
rm "${app}/bin/nargo"
refuses "no nargo" "not working: Noir" Ruby WebAssembly

fresh
rm "${app}/bin/wazero"
refuses "no wazero" "not working: WebAssembly" Ruby Noir

fresh
rm "${app}/bin/wazero"
cp "${work}/wazero-without-cgo" "${app}/bin/wazero"
refuses "a wazero built without cgo" "requires cgo" Ruby Noir

recipe="${root}/appimage-scripts/build_appimage.sh"
line() { grep -nE "$1" "${recipe}" | tail -n 1 | cut -d: -f1; }
bundled="$(line '^bash .*/bundle_ruby_recorder\.sh ')"
wrapped="$(line '^[[:space:]]+wrap_with_bundled_loader ')"
checked="$(line '^bash .*/check_recorders\.sh "\$\{APP_DIR\}"$')"
sealed="$(line '^ARCH=.* appimagetool ')"
if [ -n "${bundled}" ] && [ -n "${wrapped}" ] && [ -n "${checked}" ] && [ -n "${sealed}" ] &&
	[ "${wrapped}" -lt "${checked}" ] && [ "${checked}" -lt "${sealed}" ]; then
	ok "the recipe bundles the Ruby recorder, and checks the finished tree before sealing it"
else
	bad "the recipe: bundled at '${bundled}', wrapped at '${wrapped}', checked at '${checked}', sealed at '${sealed}'"
fi

echo "CHECKS: 12, failed: ${fails}"
[ "${fails}" -eq 0 ]
