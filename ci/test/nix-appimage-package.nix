# The flake's `codetracer-appimage` package, wrapping a given AppImage
# instead of the published one -- for
# `ci/test/e2e-cs-m8d-nix-installed-tool-completes.sh`.
#
# The package as committed downloads the latest published image (its hash is
# filled in by the release pipeline), so a test cannot build it as is. This
# is the same evaluated package with only `src` replaced (`.override`), so
# its install commands, completion copy included, are the ones a user gets.
# `.extracted` (the package's passthru) is the image's own tree, which the
# test compares the installed completion files with.
#
# `appimage` is the image's absolute path, as a string.
{
  repo,
  appimage,
  system ? builtins.currentSystem,
}:
let
  flake = builtins.getFlake "git+file://${repo}?submodules=1";
in
flake.packages.${system}.codetracer-appimage.override {
  src = builtins.path {
    path = /. + appimage;
    name = "CodeTracer.AppImage";
  };
}
