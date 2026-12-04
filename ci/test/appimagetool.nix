# appimagetool for the completion tests' stand-in AppImage
# (ci/test/cs-m8d-standin-appimage.sh), when none is on PATH.
#
# nixpkgs has no attribute that BUILDS an AppImage (`appimageTools` only
# extracts and wraps one), so this is the upstream static release, pinned by
# hash, with the upstream type-2 runtime it prepends, also pinned, so that
# packing an image downloads nothing at run time:
#
#   https://github.com/AppImage/appimagetool/releases/tag/1.9.1
#   https://github.com/AppImage/type2-runtime/releases/tag/20251108
#
# `appimagetool` here runs the release with `--appimage-extract-and-run`
# (the image unpacks itself to a temporary directory instead of mounting
# through FUSE) and `--runtime-file`, with `file` on PATH (appimagetool
# refuses to run without it). x86_64-linux only, as the stand-in is.
{
  repo,
  system ? builtins.currentSystem,
}:
let
  flake = builtins.getFlake "git+file://${repo}?submodules=1";
  pkgs = flake.inputs.nixpkgs.legacyPackages.${system};
  tool = pkgs.fetchurl {
    url = "https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-x86_64.AppImage";
    sha256 = "ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0";
  };
  runtime = pkgs.fetchurl {
    url = "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64";
    sha256 = "2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d";
  };
in
assert system == "x86_64-linux";
pkgs.runCommand "appimagetool-1.9.1" { } ''
  mkdir -p $out/libexec $out/bin
  cp ${tool} $out/libexec/appimagetool.AppImage
  chmod 0755 $out/libexec/appimagetool.AppImage
  cat > $out/bin/appimagetool <<WRAP
  #!${pkgs.runtimeShell}
  export PATH=${pkgs.file}/bin:\$PATH
  exec $out/libexec/appimagetool.AppImage --appimage-extract-and-run --runtime-file ${runtime} "\$@"
  WRAP
  chmod 0755 $out/bin/appimagetool
''
