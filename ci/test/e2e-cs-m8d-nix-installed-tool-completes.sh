#!/usr/bin/env bash
# =============================================================================
# `ct`, installed through its Nix package into a scratch profile, completes in
# a fresh Bash, Zsh and Fish with no setup of its own.
#
# The package installs the scripts `ct completion <shell>` prints under its
# `share/` (`installShellCompletion`, `ctShellCompletionInstall` in
# nix/packages/default.nix). This check:
#
#   1. builds the package, or takes it from `CT_NIX_PACKAGE` (a store path or
#      an installable, e.g. `.#codetracer`). By default it builds
#      ci/test/nix-package-bin-slice.nix: the package's own build, install
#      and fixup of `bin/ct`, completion included, without the runtime
#      closure the full package also builds;
#   2. installs it into a scratch profile with `nix profile add`;
#   3. runs src/tests/cli/e2e_cs_m8d_nix_installed_tool_completes.nim against
#      that profile: the three files are in its `share/` and equal
#      `ct completion <shell>`, and `ct rec<Tab>` completes to `ct record` in
#      real bash (with bash-completion), zsh and fish, which find the files
#      only through the profile (a profile without `share/` does not
#      complete).
#
# Needs `nix`, `nim`, bash (with programmable completion), zsh, fish and
# bash-completion on PATH / in XDG_DATA_DIRS; the CI dev shell
# (nix/shells/ci-base.nix) has all of them. Touches no real state: the
# profile, HOME and CODETRACER_HOME are scratch.
#
# Run:  bash ci/test/e2e-cs-m8d-nix-installed-tool-completes.sh
#       (or: just test-nix-installed-ct-completes)
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ct-nix-installed-completes.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

for tool in nix nim; do
	command -v "$tool" >/dev/null || {
		echo "e2e-cs-m8d-nix-installed-tool-completes: '$tool' is not on PATH" >&2
		exit 1
	}
done

if [ -n "${CT_NIX_PACKAGE:-}" ]; then
	echo "using the package $CT_NIX_PACKAGE ..."
	"$REPO_ROOT/ci/lib/build-quietly.sh" "the codetracer package" nix build -L "$CT_NIX_PACKAGE" --out-link "$WORK/package"
else
	echo "building the codetracer package's bin/ (ct, with its completion) ..."
	nix build --impure -L \
		--expr "import $REPO_ROOT/ci/test/nix-package-bin-slice.nix { repo = \"$REPO_ROOT\"; }" \
		--out-link "$WORK/package"
fi
package="$(readlink -f "$WORK/package")"
echo "package: $package"

# `nix profile add` is the current spelling; Nix before 2.30 has only
# `install`.
profile="$WORK/profile"
if ! nix profile add --profile "$profile" "$package" 2>/dev/null; then
	nix profile install --profile "$profile" "$package"
fi
[ -x "$profile/bin/ct" ] || {
	echo "FAIL: the profile has no bin/ct" >&2
	exit 1
}
echo "ok   installed into the scratch profile $profile"

driver="$WORK/e2e_cs_m8d_nix_installed_tool_completes"
nim c --hints:off --warnings:off --mm:orc --nimcache:"$WORK/nimcache" \
	-o:"$driver" "$REPO_ROOT/src/tests/cli/e2e_cs_m8d_nix_installed_tool_completes.nim" >/dev/null
# The driver's scratch worlds and control profiles go under $WORK, so the
# trap above removes them with the rest.
mkdir -p "$WORK/tmp"
TMPDIR="$WORK/tmp" CT_NIX_PROFILE="$profile" "$driver"
