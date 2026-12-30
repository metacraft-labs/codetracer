#!/usr/bin/env bash
# shellcheck shell=bash
#
# em-cache.sh — give Emscripten a cache directory whose path names no symlink.
#
# Sourced. `ct_em_cache_prepare <repo-root>` exports EM_CACHE as a physical
# directory (no symlink anywhere in its path), creating it on first use.
#
# WHY A PHYSICAL PATH
# -------------------
# When EM_CACHE is unset, nixpkgs' emcc wrapper derives it in
# `share/emscripten/locate_cache.sh`:
#
#     export EM_CACHE=${EM_CACHE:-"/tmp/$(basename $(realpath $(dirname $(which emcc))/..))_cache"}
#
# emcc builds a missing system library (libGL-getprocaddr.a, for one) in
# `<EM_CACHE>/build/<library>-tmp` and names each source relative to that
# directory, counting the `..`s from the path it was given. On macOS `/tmp` is
# a symlink to `private/tmp`, so the compiler, which runs in the real
# directory, is one level deeper than emcc counted:
# `../../../../nix/store/...` resolves to `/private/nix/store/...`, which does
# not exist, and the link of `core_wasm.js` fails ("clang: error: no such file
# or directory"). Measured on aarch64-darwin with Emscripten 4.0.21, through
# `just build-dmg`. Any cache path with a symlink in it can do the same, on any
# host, so the path is resolved here rather than special-cased for macOS.
#
# WHERE
# -----
#   * EM_CACHE, when the caller set it (the Nix package seeds its own copy):
#     that directory, resolved. A caller that set it chose it.
#   * Otherwise `<root>/<emscripten>`, where <root> is CT_EM_CACHE_ROOT, which
#     the `frontend-wasm-panes` action in repro.nim declares, or else
#     `<repo-root>/.repro/build/emscripten-cache`. A relative root is taken
#     from <repo-root>. CT_EM_CACHE_ROOT, when set, wins over an EM_CACHE the
#     caller inherited, so the repro action uses the cache its recipe declares.
#
# <emscripten> is the basename of the Emscripten install emcc runs from, the
# same key nixpkgs' default uses, so two Emscriptens (the dev shell's and the
# one `repro build` provisions) never share a cache. Each cache belongs to one
# Emscripten version, and emcc does not check that.
#
# A NEW CACHE IS SEEDED from the install's own `share/emscripten/cache` when
# it has one (nixpkgs ships the prebuilt sysroot there), as the Nix package
# does, so the first build does not rebuild the whole sysroot. The copy goes
# to a temporary sibling and is renamed into place, so a concurrent build
# never sees a half-copied cache.
#
# Exit status 1, with a message on stderr, when the directory cannot be made.

ct_em_cache_prepare() {
	local repo_root="${1:?usage: ct_em_cache_prepare <repo-root>}"
	local dir root emcc_path install seed staging

	if [ -z "${CT_EM_CACHE_ROOT:-}" ] && [ -n "${EM_CACHE:-}" ]; then
		dir="${EM_CACHE}"
	else
		root="${CT_EM_CACHE_ROOT:-.repro/build/emscripten-cache}"
		case "${root}" in
		/*) ;;
		*) root="${repo_root}/${root}" ;;
		esac
		emcc_path="$(command -v emcc)" || {
			echo "ERROR: emcc is not on PATH; cannot name its cache." >&2
			return 1
		}
		install="$(realpath "$(dirname "${emcc_path}")/..")" || return 1
		dir="${root}/$(basename "${install}")"
		seed="${install}/share/emscripten/cache"
		if [ ! -d "${dir}" ] && [ -d "${seed}" ]; then
			mkdir -p "${root}" || return 1
			staging="$(mktemp -d "${root}/.seed.XXXXXX")" || return 1
			if cp -R "${seed}/." "${staging}/" && chmod -R u+w "${staging}"; then
				# Losing the rename to a concurrent build is fine: its copy is
				# the same seed. When that build's directory appeared first,
				# `mv` (which has no portable `-T`) moves this copy INTO it,
				# so that nested copy is removed.
				mv "${staging}" "${dir}" 2>/dev/null || rm -rf "${staging}"
				rm -rf "${dir:?}/${staging##*/}"
			else
				rm -rf "${staging}"
				echo "ERROR: could not seed ${dir} from ${seed}" >&2
				return 1
			fi
		fi
	fi

	mkdir -p "${dir}" || {
		echo "ERROR: could not create the Emscripten cache ${dir}" >&2
		return 1
	}
	# `pwd -P` resolves every symlink in the path, as realpath does, and
	# needs no tool.
	EM_CACHE="$(cd "${dir}" && pwd -P)" || return 1
	export EM_CACHE
}
