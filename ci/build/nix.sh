#!/usr/bin/env bash

set -euo pipefail

just build-nix

# The package brings Node.js and Electron as store paths of their own, so the
# versions are read from its whole closure. brotli is checked where it ships as
# a file of ours: in the AppImage.
package_paths="$(nix path-info --recursive ./result)"
mapfile -t folders < <(grep -v -- '-brotli-' <<<"$package_paths")
python3 ci/test/shipped-runtimes.py --need node,electron "${folders[@]}"
