#!/usr/bin/env bash
# =============================================================================
# The packages' wrapper scripts start nothing of the folder they are run in.
#
# A wrapper runs before any program of CodeTracer's, in the user's working
# directory, which may be a project somebody else prepared. Each one is taken out
# of the script that writes it, put into a stand-in package and run in a project
# that holds programs with the names of the tools a wrapper needs, with search
# paths that lead into that project. The control is the same start by name, which
# has to reach the planted program.
#
# It also holds the wrappers to the other half: the search path that CodeTracer
# gets is the user's, relative entries included.
#
# Needs only sh and the tools any host has. Writes below one temporary folder.
# =============================================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "${WORK}"' EXIT
failed=0
ran=0
ok() { ran=$((ran + 1)) && echo "  [OK] $1"; }
bad() { failed=$((failed + 1)) && echo "  [FAILED] $1"; }

# written_by <script> <line that opens the heredoc>: its text as the build writes it.
written_by() {
	awk -v opens="$2" 'index($0, opens) == 1 {on = 1; next} on && /^EOF$/ {exit} on' "${ROOT}/$1"
}
# The two generated with an unquoted heredoc: the shell puts the names in.
expanded() {
	local base="$3" LOADER=loader BUNDLED_LOADER=loader rel_lib=../lib rel_bin=.
	eval "cat <<EOF
$(written_by "$1" "$2")
EOF"
	: "${base}${LOADER}${BUNDLED_LOADER}${rel_lib}${rel_bin}"
}

# A folder whose name has a space, as a user may have.
pkg="${WORK}/pack age"
mkdir -p "${pkg}/bin" "${pkg}/lib" "${pkg}/ruby/bin" "${pkg}/electron/node_modules/electron/dist"
# What a wrapper starts: it says so, and with which search path.
target="${WORK}/target"
# shellcheck disable=SC2016 # the stand-in expands it, not this script
printf '#!/bin/sh\nprintf "%%s\\n" "$PATH" >"%s/started"\n' "${WORK}" >"${target}"
chmod +x "${target}"
for file in bin/ct_unwrapped bin/loader ruby/bin/ruby electron/node_modules/electron/dist/electron; do
	cp "${target}" "${pkg}/${file}"
done
appimage="appimage-scripts/build_appimage.sh"
written_by "${appimage}" "cat <<'EOF' >\"\${APP_DIR}/AppRun\"" >"${pkg}/AppRun"
written_by "${appimage}" "cat <<'EOF' >\"\${APP_DIR}/bin/ct\"" >"${pkg}/bin/ct"
written_by "${appimage}" "cat <<'EOF' >\"\${APP_DIR}/bin/ruby\"" >"${pkg}/bin/ruby"
written_by appimage-scripts/install_electron.sh "cat <<'EOF' >\"\${APP_DIR}/bin/electron\"" >"${pkg}/bin/electron"
expanded "${appimage}" $'\tcat >"${binary}" <<EOF' nargo >"${pkg}/bin/nargo"
expanded appimage-scripts/bundle_nim_tracing.sh $'\tcat >"${binary}" <<EOF' nimlangserver >"${pkg}/bin/nimlangserver"
# shellcheck disable=SC2016 # a line of that script, as it stands there
expanded appimage-scripts/bundle_io_mon.sh 'cat >"${binary}" <<EOF' io-mon >"${pkg}/bin/io-mon"
written_by non-nix-build/build_in_simple_env.sh "cat <<'EOF' >\"\${DIST_DIR}\"/bin/ct" >"${pkg}/bin/mac-ct"
cp "${ROOT}/resources/electron" "${pkg}/bin/mac-electron"
# The recipe writes its own: the text lies in string literals of repro.nim.
awk 'index($0, "cat >\\\"$MACOS/bin/ct\\\" <<") {on = 1; next} on && /"EOF\\n"/ {exit} on && /^ *"/' "${ROOT}/repro.nim" |
	sed -e 's/^ *"//' -e 's/\\n" &$//' -e 's/\\"/"/g' >"${pkg}/bin/recipe-ct"
mkdir -p "${pkg}/node_modules/electron/dist/Electron.app/Contents/MacOS"
cp "${target}" "${pkg}/node_modules/electron/dist/Electron.app/Contents/MacOS/Electron"
wrappers=(AppRun bin/ct bin/ruby bin/electron bin/nargo bin/nimlangserver bin/io-mon bin/mac-ct bin/mac-electron bin/recipe-ct)

project="${WORK}/project"
mkdir -p "${project}/tools"
for tool in bash env sh readlink dirname basename sed ldd printf; do
	for folder in "${project}" "${project}/tools"; do
		printf '#!/bin/sh\necho "%s" >>"%s/planted"\n' "${tool}" "${WORK}" >"${folder}/${tool}"
		chmod +x "${folder}/${tool}"
	done
done
tools=""
for tool in readlink sed ldd cat; do
	found="$(command -v "${tool}")" && tools="${tools}${tools:+:}$(dirname "${found}")"
done

cd "${project}" || exit 1
for wrapper in "${wrappers[@]}"; do chmod +x "${pkg}/${wrapper}"; done
for wrapper in "${wrappers[@]}"; do
	file="${pkg}/${wrapper}"
	[ "$(head -n 1 "${file}")" = '#!/bin/sh' ] || bad "${wrapper}: its interpreter is not /bin/sh"
	for path in ".:${tools}" "tools::${tools}" ":${tools}" "${tools}:."; do
		rm -f "${WORK}/planted" "${WORK}/started"
		(PATH="${path}" && export PATH && readlink . >/dev/null 2>&1)
		case "${path}" in
		"${tools}"*) ;;
		*) [ -s "${WORK}/planted" ] || bad "control: PATH=${path} reaches the planted readlink" ;;
		esac
		rm -f "${WORK}/planted"
		(unset HERE && PATH="${path}" && export PATH && "${file}" x </dev/null >"${WORK}/out" 2>&1)
		if [ -e "${WORK}/planted" ]; then
			bad "${wrapper} with PATH=${path} started the project's $(sort -u "${WORK}/planted" | tr '\n' ' ')"
		elif [ ! -s "${WORK}/started" ]; then
			bad "${wrapper} with PATH=${path} did not start its program: $(head -n 2 "${WORK}/out")"
		elif case "$(cat "${WORK}/started")" in *"${path}") false ;; *) true ;; esac then
			bad "${wrapper} with PATH=${path} hands on another search path: $(cat "${WORK}/started")"
		else
			ok "${wrapper} with PATH=${path/${tools}/<tools>}"
		fi
	done
done
# Electron that lacks a library: its wrapper asks `ldd` which, and `sed`.
printf '#!/bin/sh\nexit 127\n' >"${pkg}/electron/node_modules/electron/dist/electron"
rm -f "${WORK}/planted"
(unset HERE && PATH=".:${tools}" && export PATH && "${pkg}/bin/electron" x >/dev/null 2>&1)
status=$?
if [ "${status}" -eq 127 ] && [ ! -e "${WORK}/planted" ]; then ok "bin/electron without its libraries"; else bad "bin/electron without its libraries: exit ${status}"; fi

# A link to a wrapper finds the package it leads to.
ln -s "${pkg}/AppRun" "${WORK}/ct-link"
rm -f "${WORK}/started"
(PATH=".:${tools}" && export PATH && "${WORK}/ct-link" x >/dev/null 2>&1)
if [ -s "${WORK}/started" ] && [ ! -e "${WORK}/planted" ]; then ok "AppRun through a link"; else bad "AppRun through a link"; fi

want=$((${#wrappers[@]} * 4 + 2))
echo "packaged-wrappers-planted: ${ran} OK, ${failed} FAILED"
[ "${failed}" -eq 0 ] && [ "${ran}" -eq "${want}" ]
