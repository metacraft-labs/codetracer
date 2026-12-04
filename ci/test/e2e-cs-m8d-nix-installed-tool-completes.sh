#!/usr/bin/env bash
# =============================================================================
# `ct`, installed through each of its Nix packages into a scratch profile,
# completes in a fresh Bash, Zsh and Fish with no setup of its own.
#
# Two packages, two legs (`CT_E2E_NIX_PACKAGES`, default both):
#
#   codetracer  the `codetracer` package (the desktop component) runs its own
#               `ct completion <shell>` at build time and installs the
#               output under its `share/` (`installShellCompletion`,
#               `ctShellCompletionInstall` in nix/packages/default.nix);
#   appimage    the `codetracer-appimage` package copies the completion
#               files the AppImage itself carries (its AppDir's `usr/share/`)
#               into its `share/` (nix/packages/codetracer-appimage). It does
#               not run `ct`, so the leg also requires the installed files to
#               be byte-equal to the image's own.
#
# Each leg:
#
#   1. builds the package:
#      codetracer: from `CT_NIX_PACKAGE` (a store path or an installable,
#        e.g. `.#codetracer`), or by default ci/test/nix-package-bin-slice.nix:
#        the package's own build, install and fixup of `bin/ct`, completion
#        included, without the runtime closure the full package also builds;
#      appimage: ci/test/nix-appimage-package.nix, the flake's package with
#        its `src` replaced by `CT_APPIMAGE` (a built CodeTracer AppImage),
#        or by default by the stand-in AppImage
#        ci/test/cs-m8d-standin-appimage.sh packs around the codetracer
#        leg's `bin/ct` and build_appimage.sh's own completion step (the
#        published image the package downloads predates the completion
#        files, and its hash is the release pipeline's to fill in);
#   2. installs it into a scratch profile with `nix profile add`;
#   3. runs src/tests/cli/e2e_cs_m8d_nix_installed_tool_completes.nim against
#      that profile: the three files are in its `share/` and equal
#      `ct completion <shell>` (for the AppImage, the image's `ct`, run
#      through the package's FHS wrapper, and the image's own files), and
#      `ct rec<Tab>` completes to `ct record` in real bash (with
#      bash-completion), zsh and fish, which find the files only through the
#      profile (a profile without `share/` does not complete).
#
# Needs `nix`, `nim`, bash (with programmable completion), zsh, fish and
# bash-completion on PATH / in XDG_DATA_DIRS; the CI dev shell
# (nix/shells/ci-base.nix) has all of them. The AppImage leg also needs
# unprivileged user namespaces (the package's `ct` runs the image in a
# bubblewrap FHS environment), and appimagetool, which it builds from
# ci/test/appimagetool.nix when none is on PATH. Touches no real state: the
# profiles, HOME and CODETRACER_HOME are scratch.
#
# Run:  bash ci/test/e2e-cs-m8d-nix-installed-tool-completes.sh
#       (or: just test-nix-installed-ct-completes)
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ct-nix-installed-completes.XXXXXX")"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

for tool in nix nim; do
	command -v "$tool" >/dev/null || {
		echo "e2e-cs-m8d-nix-installed-tool-completes: '$tool' is not on PATH" >&2
		exit 1
	}
done

legs="${CT_E2E_NIX_PACKAGES:-codetracer appimage}"
for leg in $legs; do
	case "$leg" in
	codetracer | appimage) ;;
	*)
		echo "e2e-cs-m8d-nix-installed-tool-completes: unknown package '$leg' in CT_E2E_NIX_PACKAGES (codetracer, appimage)" >&2
		exit 2
		;;
	esac
done

# The codetracer package (or its bin/ slice). The AppImage leg needs it too
# when it packs the stand-in image around its `ct`.
need_codetracer=0
case " $legs " in *" codetracer "*) need_codetracer=1 ;; esac
case " $legs " in *" appimage "*) [ -n "${CT_APPIMAGE:-}" ] || need_codetracer=1 ;; esac
if [ "$need_codetracer" = 1 ]; then
	if [ -n "${CT_NIX_PACKAGE:-}" ]; then
		echo "using the package $CT_NIX_PACKAGE ..."
		nix build -L "$CT_NIX_PACKAGE" --out-link "$WORK/codetracer"
	else
		echo "building the codetracer package's bin/ (ct, with its completion) ..."
		nix build --impure -L \
			--expr "import $REPO_ROOT/ci/test/nix-package-bin-slice.nix { repo = \"$REPO_ROOT\"; }" \
			--out-link "$WORK/codetracer"
	fi
	echo "codetracer package: $(readlink -f "$WORK/codetracer")"
fi

driver="$WORK/e2e_cs_m8d_nix_installed_tool_completes"
nim c --hints:off --warnings:off --mm:orc --nimcache:"$WORK/nimcache" \
	-o:"$driver" "$REPO_ROOT/src/tests/cli/e2e_cs_m8d_nix_installed_tool_completes.nim" >/dev/null

# run_leg <label> <package out-link> [<image tree>]
run_leg() {
	local label="$1" package profile
	package="$(readlink -f "$2")"
	profile="$WORK/profile-$label"
	# `nix profile add` is the current spelling; Nix before 2.30 has only
	# `install`.
	if ! nix profile add --profile "$profile" "$package" 2>/dev/null; then
		nix profile install --profile "$profile" "$package"
	fi
	[ -x "$profile/bin/ct" ] || {
		echo "FAIL $label: the profile has no bin/ct" >&2
		return 1
	}
	echo "ok   $label: installed $package into the scratch profile $profile"
	# The driver's scratch worlds and control profiles go under $WORK, so
	# the trap above removes them with the rest.
	mkdir -p "$WORK/tmp-$label"
	TMPDIR="$WORK/tmp-$label" CT_NIX_PROFILE="$profile" CT_NIX_LABEL="$label" \
		CT_NIX_IMAGE_TREE="${3:-}" "$driver"
}

failed=''
for leg in $legs; do
	echo "── $leg ──"
	case "$leg" in
	codetracer)
		run_leg codetracer "$WORK/codetracer" || failed="$failed $leg"
		;;
	appimage)
		if [ -n "${CT_APPIMAGE:-}" ]; then
			appimage="$(readlink -f "$CT_APPIMAGE")"
		else
			appimage="$WORK/CodeTracer.AppImage"
			echo "packing the stand-in AppImage around $(readlink -f "$WORK/codetracer")/bin/ct ..."
			if ! bash "$REPO_ROOT/ci/test/cs-m8d-standin-appimage.sh" \
				"$(readlink -f "$WORK/codetracer")/bin/ct" "$WORK/standin" "$appimage"; then
				# Exit 3 still packs an image (without the files); the
				# package build below then refuses it, which is the check.
				[ -f "$appimage" ] || {
					failed="$failed $leg"
					continue
				}
			fi
		fi
		echo "building the codetracer-appimage package around $appimage ..."
		expr="import $REPO_ROOT/ci/test/nix-appimage-package.nix { repo = \"$REPO_ROOT\"; appimage = \"$appimage\"; }"
		# The package's licence is `unfree` (as ci/lint/nix.sh also allows).
		if NIXPKGS_ALLOW_UNFREE=1 nix build --impure -L --expr "$expr" --out-link "$WORK/appimage-package" &&
			NIXPKGS_ALLOW_UNFREE=1 nix build --impure --expr "($expr).extracted" --out-link "$WORK/appimage-tree"; then
			run_leg appimage "$WORK/appimage-package" "$(readlink -f "$WORK/appimage-tree")" ||
				failed="$failed $leg"
		else
			echo "FAIL appimage: the codetracer-appimage package did not build" >&2
			failed="$failed $leg"
		fi
		;;
	esac
done

if [ -n "$failed" ]; then
	echo "RESULT: FAILED:$failed"
	exit 1
fi
echo "RESULT: OK ($legs)"
