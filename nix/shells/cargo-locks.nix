# The shell of .github/workflows/sibling-cargo-locks.yml: what
# `just test-sibling-cargo-locks` and the `cargo fetch` before it call, and
# nothing else. Everything here is downloaded, not compiled. devShells.default
# compiles Nim and Reprobuild, for which the smaller CI containers haven't
# enough memory, and this check uses neither.
#
# cargo is the one of the other shells (fenix's stable, ./ci-base.nix): the
# check compares the committed Cargo.locks with what cargo writes.
{ pkgs, inputs }:
let
  fenixPkgs = inputs.fenix.packages.${pkgs.system};
in
pkgs.mkShell {
  packages = with pkgs; [
    (fenixPkgs.combine [
      fenixPkgs.stable.cargo
      fenixPkgs.stable.rustc
    ])
    bash
    cacert
    coreutils
    diffutils
    findutils
    gawk
    git
    git-lfs
    gnugrep
    gnused
    gnutar
    just
    python3
  ];
}
