# Nix package for the CodeTracer AppImage distribution.
#
# This wraps the pre-built AppImage with proper desktop integration and
# bundles a copy of bpftrace for capabilities-based BPF process monitoring.
#
# For NixOS systems, use the companion nixos-module.nix to configure
# security.wrappers for bpftrace capabilities instead of manual setcap.
#
# Usage:
#   nix-build -E 'with import <nixpkgs> {}; callPackage ./default.nix {}'
#
# Or via the flake:
#   nix build .#codetracer-appimage
#
# Shell completion: the AppImage carries `ct`'s Bash, Zsh and Fish
# completion scripts in its AppDir, under `usr/share/` (appimage-scripts/
# build_appimage.sh writes what the image's own `ct completion <shell>`
# prints). This package copies those files out of the extracted image into
# `$out/share/`, where a Nix profile links them for the shells to find. It
# does not run `ct` to print them again: the image that is installed is the
# one source of the scripts. An image without them fails the build.

{
  lib,
  fetchurl,
  appimageTools,
  makeWrapper,
  bpftrace,
  installShellFiles,
  # The AppImage to wrap. Overridable so that a locally built image (a
  # release candidate, or the stand-in ci/test/e2e-cs-m8d-nix-installed-
  # tool-completes.sh builds) can be packaged the same way.
  src ? fetchurl {
    url = "https://downloads.codetracer.com/CodeTracer-latest-amd64.AppImage";
    # Hash must be filled in by the build pipeline or manually after download.
    hash = lib.fakeHash;
  },
}:

let
  pname = "codetracer";
  version = "latest"; # Parameterized at build time or by the CI pipeline.

  extracted = appimageTools.extractType2 { inherit pname version src; };
in
appimageTools.wrapType2 {
  inherit pname version src;

  nativeBuildInputs = [ installShellFiles ];

  # The extracted image, for tests that compare what this package installs
  # with what the image carries.
  passthru = { inherit extracted; };

  extraInstallCommands = ''
    # Install desktop file and icons from the extracted AppImage.
    install -Dm644 ${extracted}/codetracer.desktop \
      $out/share/applications/codetracer.desktop

    # Fix Exec path in the desktop file to point to the Nix store binary.
    substituteInPlace $out/share/applications/codetracer.desktop \
      --replace "Exec=ct edit %F" "Exec=$out/bin/codetracer edit %F"

    # Create the ct symlink that users expect.
    ln -s $out/bin/codetracer $out/bin/ct

    # Install bpftrace alongside the package. On NixOS, the nixos-module
    # sets capabilities via security.wrappers. On non-NixOS systems,
    # the user can manually setcap or rely on the ct install --bpf flow.
    mkdir -p $out/libexec
    cp ${bpftrace}/bin/bpftrace $out/libexec/codetracer-bpftrace

    # `ct`'s shell completion, copied from the image (see the header). The
    # names are the ones every CodeTracer package uses: an unsuffixed `ct`
    # for Bash, `_ct` for Zsh, `ct.fish` for Fish. A missing or empty file,
    # one that does not call `ct __complete`, or a Zsh file whose first line
    # is not `#compdef ct` fails the build rather than installing a package
    # that does not complete: compinit registers only a file that starts with
    # that tag (the zsh manual, "Use of compinit":
    # https://zsh.sourceforge.io/Doc/Release/Completion-System.html#Use-of-compinit),
    # and scripts/release/ct-stage-completion.sh refuses the same files when
    # it stages them into the image.
    for f in \
      usr/share/bash-completion/completions/ct \
      usr/share/zsh/site-functions/_ct \
      usr/share/fish/vendor_completions.d/ct.fish; do
      if [ ! -s "${extracted}/$f" ] || ! grep -q __complete "${extracted}/$f"; then
        echo "codetracer-appimage: the AppImage has no completion script at $f (missing, empty, or not calling __complete)" >&2
        exit 1
      fi
    done
    if [ "$(head -n 1 "${extracted}/usr/share/zsh/site-functions/_ct")" != '#compdef ct' ]; then
      echo "codetracer-appimage: the AppImage's usr/share/zsh/site-functions/_ct does not start with '#compdef ct'" >&2
      exit 1
    fi
    installShellCompletion --cmd ct \
      --bash --name ct ${extracted}/usr/share/bash-completion/completions/ct \
      --zsh ${extracted}/usr/share/zsh/site-functions/_ct \
      --fish ${extracted}/usr/share/fish/vendor_completions.d/ct.fish
  '';

  meta = with lib; {
    description = "Record/replay debugger with CI integration and BPF process monitoring";
    homepage = "https://codetracer.com";
    license = licenses.unfree;
    maintainers = [ ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "ct";
  };
}
