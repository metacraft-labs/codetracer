## Shell-action tools the reprobuild stdlib does not define.
##
## Since reprobuild 6f749bbd3 a `shell(...)` action's PATH holds only the
## directories of the tools its package declares in `uses:` (repro.nim), and
## every name declared there must carry a realization. The stdlib defines
## most of coreutils, sed, grep and awk (`repro_dsl_stdlib/packages/
## host_system_tools`); these are the rest that codetracer's shell actions
## run. Defined here as io-mon (`repro_support/shim_publication_tools.nim`)
## and runquota (`repro_support/timeout.nim`) define theirs.
import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin
# The stdlib's own: sed, grep, awk and most of coreutils (host_system_tools,
# which `import repro_dsl_stdlib` already reaches through its constructors,
# named here so scripts/test-reprobuild-catalog-coverage.sh can see where they
# come from), and jq, which `import repro_dsl_stdlib` does not bring in.
import repro_dsl_stdlib/packages/host_system_tools
import repro_dsl_stdlib/packages/jq

package `cksum`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/cksum",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `comm`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/comm",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `env`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/env",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `id`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/id",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `paste`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/paste",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `realpath`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/realpath",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `rmdir`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/rmdir",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `seq`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/seq",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `timeout`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/timeout",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

# `which`: nixpkgs' emscripten wrapper runs `which emcc` (locate_cache.sh).

package `which`:
  provisioning:
    nixPackage "nixpkgs#which", executablePath = "bin/which",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
