## The macOS-only shell-action tools: cctools' `lipo`.
##
## `ct-io-mon` builds io-mon's interpose shim with io-mon's own recipe, which
## compiles it for both `arm64` and `arm64e` (`-arch arm64 -arch arm64e`).
## Given two `-arch` flags, clang compiles each slice separately and then runs
## `lipo`, by bare name from PATH, to merge them into one fat binary. A shell
## action's PATH holds only the tools its package declares in `uses:`, so
## without this the merge fails with `posix_spawn failed: No such file or
## directory` / `lipo command failed`. io-mon's recipe provisions the same tool
## from the same package (io-mon `repro_support/cctools.nim`).
## Imported on macOS only: Linux builds the shim for one architecture.
import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin

package `lipo`:
  provisioning:
    nixPackage "nixpkgs#darwin.cctools", executablePath = "bin/lipo",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
