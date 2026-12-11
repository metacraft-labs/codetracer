#!/usr/bin/env bash
# ci/test/codetracer-package-evaluates-on-darwin.sh -- the `codetracer`
# package evaluates on macOS, and on Linux still takes the inputs that exist
# only there.
#
# flake.nix offers the package on aarch64-darwin, but it took three Linux-only
# inputs on every platform, and each stopped its evaluation there:
#
#   $ nix eval --raw .#packages.aarch64-darwin.codetracer.drvPath
#   error: Package 'libbpf-1.6.2' in .../os-specific/linux/libbpf/default.nix:63
#          is not available on the requested hostPlatform:
#            hostPlatform.system = "aarch64-darwin"
#
# and, once libbpf was out of the way, the same for ct-remote and then for
# glibc (Nix reports only the first). The three: libbpf and elfutils, for the
# BPF monitor `ct` imports only `when defined(linux)`
# (src/ct/ci/ci_commands.nim); the prebuilt ct-remote client, which exists for
# x86_64-linux only (its meta.platforms); and glibc, named by `-d:libcPath`.
# No CI lane saw it: they all run on Linux, and `nix flake check` evaluates
# only the current system's outputs. So this evaluates the macOS package from
# any host (evaluation only: nothing is built for macOS), and holds the Linux
# package to keeping libbpf and elfutils, the C_INCLUDE_PATH / LIBRARY_PATH
# exports that point the C compiler at them (without which its build fails
# with `bpf/libbpf.h: No such file`), and ct-remote.
#
# One system per side, the two the package is pinned for:
# node-packages/yarn-project.nix carries a yarn cache hash for aarch64-darwin
# and x86_64-linux only, so on x86_64-darwin and aarch64-linux the evaluation
# stops at that missing pin before it reaches these inputs.
#
#   bash ci/test/codetracer-package-evaluates-on-darwin.sh [nix eval options]
#
# Options are passed to every `nix eval` (an `--override-input`, say).
# Run by ci/lint/nix.sh.
set -euo pipefail
cd "$(dirname "$0")/../.."

flake='.?submodules=1'
darwin=aarch64-darwin
linux=x86_64-linux
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failures=0
ok() { echo "ok   $*"; }
bad() {
	echo "FAIL $*"
	failures=$((failures + 1))
}

# The Linux package, first: its build inputs' names, its build phase (where
# the exports are) and its install phase (where ct-remote is copied).
if nix eval --json "$@" "${flake}#packages.${linux}.codetracer" --apply \
	'p: { inputs = map (d: d.pname or d.name) p.buildInputs; inherit (p) buildPhase installPhase; }' \
	>"$work/linux.json" 2>"$work/err"; then
	# One `ok <check>` or `bad <check>` line per check. Written to a file
	# rather than read from a pipe, so that a failing python3 stops the
	# script (`set -e`) instead of reporting no checks at all.
	python3 -I -B - "$work/linux.json" >"$work/linux.checks" <<'PY'
import json, re, sys
package = json.load(open(sys.argv[1]))
phase = package["buildPhase"]
checks = [
    ("takes libbpf", "libbpf" in package["inputs"]),
    ("takes elfutils", "elfutils" in package["inputs"]),
    ("puts libbpf's headers on C_INCLUDE_PATH",
     re.search(r'^\s*export C_INCLUDE_PATH="[^"\n]*-libbpf-[^/"\n]*/include', phase, re.M)),
    ("puts libbpf's and elfutils' libraries on LIBRARY_PATH",
     re.search(r'^\s*export LIBRARY_PATH="[^"\n]*-libbpf-[^/"\n]*/lib:[^"\n]*-elfutils-[^/"\n]*/lib',
               phase, re.M)),
    ("ships ct-remote",
     re.search(r'^\s*cp -L [^\n]*-ct-remote-[^/\n]*/bin/ct-remote \$out/bin/$', package["installPhase"], re.M)),
]
for what, passed in checks:
    print(("ok " if passed else "bad ") + what)
PY
	while IFS= read -r line; do
		case "$line" in
		ok\ *) ok "packages.${linux}.codetracer ${line#ok }" ;;
		*) bad "packages.${linux}.codetracer ${line#bad }" ;;
		esac
	done <"$work/linux.checks"
else
	bad "packages.${linux}.codetracer does not evaluate:"
	sed 's/^/     /' "$work/err"
fi

# The macOS package. Its evaluation reads some sources (cargo-stylus's
# Cargo.lock, by import-from-derivation), and a Linux host cannot run the
# macOS fetchers that make them. Their outputs are fixed-output paths, the
# same on every system, so the Linux evaluation above has already made them
# here, with the Linux fetchers.
if drv="$(nix eval --raw "$@" "${flake}#packages.${darwin}.codetracer.drvPath" 2>"$work/err")"; then
	ok "packages.${darwin}.codetracer evaluates: $drv"
else
	bad "packages.${darwin}.codetracer does not evaluate:"
	sed 's/^/     /' "$work/err"
fi

if [ "$failures" -ne 0 ]; then
	echo "codetracer-package-evaluates-on-darwin: $failures check(s) failed" >&2
	exit 1
fi
echo "codetracer-package-evaluates-on-darwin: all checks passed"
