#!/bin/sh
# Stage ct's shell completion scripts in a bundle's share/ directory.
#
#   ct-stage-completion.sh <share-dir> <ct> [<arg>...]
#
# Runs `<ct> [<arg>...] completion bash|zsh|fish` -- the bundle's own `ct`,
# started the way a user starts it -- and writes what it prints to
#
#   <share-dir>/bash-completion/completions/ct
#   <share-dir>/zsh/site-functions/_ct
#   <share-dir>/fish/vendor_completions.d/ct.fish
#
# the layout of a prefix's share/ that bash-completion, zsh and fish read
# (and that the Nix package's `installShellCompletion` writes into $out). The
# Bash file is the unsuffixed `ct`, which every bash-completion 2.x loads on
# demand (bash-completion's README, Q2 and Q4:
# https://github.com/scop/bash-completion/blob/main/README.md).
#
# Callers, each of which ships the result:
#
#   appimage-scripts/build_appimage.sh   <AppDir>/usr/share, through AppRun
#   non-nix-build/build_mac_app.sh       CodeTracer.app/Contents/MacOS/share
#   repro.nim's `macos-app` action       the same, for the reprobuild build
#
# NOT-A-CI-GATE: a build step of the AppImage and the macOS app (the callers above), checked by ci/test/cs-m8d-packages-carry-completion-files.sh
#
# scripts/release/ct-build-packages.sh copies the AppImage's files into the
# .deb and .rpm, so every Linux package carries the bytes this script wrote.
#
# The scripts are never written by hand: ct prints clispec's scripts for its
# own command-line description, and those ask `ct __complete` for every
# answer, so they hold no knowledge of the command line and cannot go stale.
#
# A script that is empty, that does not call `__complete`, or (zsh) whose
# first line is not `#compdef ct` is refused: compinit registers only files
# that start with that tag (the zsh manual, "Use of compinit":
# https://zsh.sourceforge.io/Doc/Release/Completion-System.html#Use-of-compinit),
# and a bundle that ships a broken script is worse than one that fails to
# build. A `ct` that fails fails the build too.
#
# The bundle's `ct` must run on the build host. Every caller builds natively
# (the AppImage for `uname -m` of its builder, the .app on the Mac that
# builds it), so it always does.
set -eu

die() {
	printf 'ct-stage-completion: ERROR: %s\n' "$*" >&2
	exit 1
}

[ $# -ge 2 ] || die 'usage: ct-stage-completion.sh <share-dir> <ct> [<arg>...]'
share="$1"
shift
[ -x "$1" ] || die "$1 is not an executable ct"

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT INT TERM

for shell in bash zsh fish; do
	"$@" completion "$shell" >"$scratch/$shell" ||
		die "'$* completion $shell' failed"
	[ -s "$scratch/$shell" ] || die "'$* completion $shell' printed nothing"
	grep -q '__complete' "$scratch/$shell" ||
		die "'$* completion $shell' printed a script that does not call ct __complete"
done
[ "$(head -n 1 "$scratch/zsh")" = '#compdef ct' ] ||
	die "'$* completion zsh' does not start with '#compdef ct'"

mkdir -p "$share/bash-completion/completions" "$share/zsh/site-functions" \
	"$share/fish/vendor_completions.d"
cp "$scratch/bash" "$share/bash-completion/completions/ct"
cp "$scratch/zsh" "$share/zsh/site-functions/_ct"
cp "$scratch/fish" "$share/fish/vendor_completions.d/ct.fish"
chmod 0644 "$share/bash-completion/completions/ct" "$share/zsh/site-functions/_ct" \
	"$share/fish/vendor_completions.d/ct.fish"
printf 'ct-stage-completion: staged bash, zsh and fish completion under %s\n' "$share" >&2
