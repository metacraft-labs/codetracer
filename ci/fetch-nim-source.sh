#!/usr/bin/env bash
# ci/fetch-nim-source.sh -- put the source of the toolchains' Nim into the Nix
# store before a job's first build, from its GitHub release asset.
#
# The nix-codetracer-toolchains revision flake.lock pins fetches it from
# nim-lang.org alone, which not every runner's network reaches; a runner with an
# empty store then fails every job that enters a dev shell. The hash and the
# file name are the ones that revision names, so Nix finds the source at the
# path it expects and downloads nothing. A file with another hash is refused.
#
# REMOVE THIS once flake.lock pins nix-codetracer-toolchains 1f085ac9c1 or
# newer, which tries the same address itself. After a Nim version change it is
# useless but harmless.
#
# Best effort: without it Nix fetches the source as before. bash builtins and
# `nix` only: it runs outside the dev shell.
set -uo pipefail

name=nim-2.2.8.tar.xz
hash=sha256-EUGRr6CDxQWdy+XOiNvk9CVCz/BOLDAXZo7kOLwLjPw=
url="https://github.com/nim-lang/website/releases/download/downloads/$name"

if ! nix --extra-experimental-features nix-command \
	--option connect-timeout 15 --option stalled-download-timeout 60 \
	--option download-attempts 3 \
	store prefetch-file --name "$name" --expected-hash "$hash" "$url"; then
	echo "::warning::$name was not fetched in advance from $url; Nix fetches it when a build needs it" >&2
fi
exit 0
