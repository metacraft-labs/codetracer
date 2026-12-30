# The third-party runtimes CodeTracer's packages carry: Node.js, Electron, and
# the brotli that the shipped curl links. One place, so that the AppImage (and
# the .deb and .rpm made from it) and the Nix package ship the same versions.
#
# They are chosen here and not by the nixpkgs pin: that pin decides far more
# than these three. curl itself, and every other library of the Nix package,
# still come from the pin. The dev shell keeps nixpkgs' own programs; it only
# builds its `node_modules` folder with the Node.js below, like the packages.
#
# TO RAISE ONE: change the version and its hashes, then build the package.
# `ci/test/shipped-runtimes.py <package folder>` reads the versions back out of
# the finished files. The AppImage and the macOS app run it and stop when one is
# below its lowest version; so does ci/build/nix.sh, for the Nix package's
# Node.js and Electron.
{
  pkgs,
  # `pkgs.path`, or another nixpkgs, for the recipe that unpacks Electron.
  nixpkgsPath ? pkgs.path,
}:
let
  inherit (pkgs) lib stdenv;
  inherit (stdenv.hostPlatform) system;

  forSystem =
    what: table: table.${system} or (throw "shipped-runtimes.nix: no ${what} for ${system}");

  # The Electron version has one home: the npm pin the AppImage and the macOS
  # app install from. The hashes below belong to exactly that version.
  electronVersion =
    (builtins.fromJSON (builtins.readFile ../../appimage-scripts/electron/package.json))
    .dependencies.electron;
  electronHashes = {
    version = "44.13.3";
    x86_64-linux = "a0d99f3d753967b721265ecdd6d53ce57877604add9e63e345559a22e5d28bf2";
    aarch64-linux = "a9c55e445ee628367439ce7e958d8ad391207d4fa81f7ba631c0eedded9e147e";
    aarch64-darwin = "ec1389a42e478861756d7d5d3ff57c32ae91ba925d364d6e3df1719fdef56ca6";
    x86_64-darwin = "f53e4d1e6b347e2812e8c16e9f0773d8bef36395cd878e1477e7bba7825f5ce1";
    headers = "1qc7zk070xjrifc5xb0yznm6ni7smciyswjv1abjnqdq0yh1ll7s";
  };
in
rec {
  # The Node.js project's own build. It is linked against an old glibc, so it
  # runs on the glibc the AppImage bundles, whichever nixpkgs that comes from,
  # and nothing has to be compiled.
  nodejs = stdenv.mkDerivation (finalAttrs: {
    pname = "nodejs";
    version = "24.24.0";

    src =
      let
        file = forSystem "Node.js" {
          x86_64-linux = {
            tag = "linux-x64";
            sha256 = "e18f625c59096773a08eabc889e41a9b44a265478ca3ad36441b66f8216dde17";
          };
          aarch64-linux = {
            tag = "linux-arm64";
            sha256 = "1d72b6c0f94bed300f455af7a57c373b1b899cf6768c51176b336a200db5de31";
          };
          aarch64-darwin = {
            tag = "darwin-arm64";
            sha256 = "b44dda7ea8b483f634fc68905757ce3f75f20a52467d748a12dfc364eb605960";
          };
          x86_64-darwin = {
            tag = "darwin-x64";
            sha256 = "9f749d88dc6e897408052afabe47634f9543b3f79a1e019324cbc8adba4c4862";
          };
        };
      in
      pkgs.fetchurl {
        url = "https://nodejs.org/dist/v${finalAttrs.version}/node-v${finalAttrs.version}-${file.tag}.tar.xz";
        inherit (file) sha256;
      };

    nativeBuildInputs = lib.optional stdenv.hostPlatform.isLinux pkgs.autoPatchelfHook;
    # libstdc++ and libgcc_s are all it links beside glibc.
    buildInputs = lib.optional stdenv.hostPlatform.isLinux stdenv.cc.cc.lib;

    dontConfigure = true;
    dontBuild = true;
    # Stripping a signed Mach-O program breaks its signature.
    dontStrip = true;

    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -R bin include lib share $out/
      runHook postInstall
    '';

    doInstallCheck = stdenv.buildPlatform.canExecute stdenv.hostPlatform;
    installCheckPhase = ''
      runHook preInstallCheck
      [ "$($out/bin/node --version)" = "v${finalAttrs.version}" ]
      runHook postInstallCheck
    '';

    # What nixpkgs' own Node.js recipes offer to the ones that use them.
    passthru.python = pkgs.python3;

    meta = {
      description = "Node.js runtime CodeTracer ships";
      homepage = "https://nodejs.org";
      license = lib.licenses.mit;
      mainProgram = "node";
      platforms = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
        "x86_64-darwin"
      ];
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    };
  });

  electron =
    assert lib.assertMsg (electronVersion == electronHashes.version)
      "nix/packages/shipped-runtimes.nix has the hashes of Electron ${electronHashes.version}, but appimage-scripts/electron/package.json names ${electronVersion}: change both together.";
    ((pkgs.callPackage "${nixpkgsPath}/pkgs/development/tools/electron/binary/generic.nix" { })
      electronVersion
      electronHashes
    ).overrideAttrs
      (
        old:
        # From version 44 on, the graphics libraries (libEGL, libGLESv2) are part
        # of the electron program. A recipe older than that patches them as
        # files and fails; newer ones leave the step out, and so does this,
        # until the nixpkgs pin has such a recipe.
        let
          libraries = "# patch libANGLE";
          next = "# replace bundled vulkan-loader";
          part = builtins.match "(.*)${libraries}.*(${next}.*)" (old.postFixup or "");
        in
        lib.optionalAttrs (part != null) { postFixup = lib.concatStrings part; }
      );

  brotli = pkgs.brotli.overrideAttrs (
    finalAttrs: _: {
      version = "1.2.1";
      src = pkgs.fetchFromGitHub {
        owner = "google";
        repo = "brotli";
        tag = "v${finalAttrs.version}";
        hash = "sha256-llY72cYffDv0ugsH0p89xIPEbElV4L8u7U/Fe8hT3gI=";
      };
      # The pin's recipe patches the version it was written for; nixpkgs' own
      # recipe for this one needs nothing on the systems CodeTracer ships for.
      patches = [ ];
    }
  );

  # Only the curl CodeTracer ships; nixpkgs' own curl stays what it is for
  # everything else.
  curl = pkgs.curl.override { inherit brotli; };
}
