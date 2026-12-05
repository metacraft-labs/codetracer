## The Linux-only shell-action tools: util-linux's `flock` and `setsid` and
## procps' `pgrep`, run by `ci/lib/repro-cargo-slot.sh` and the build-alignment
## gate.
## Imported on Linux only, where they were traced: what the macOS shell
## actions need has not been measured on a darwin host.
import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin

package `flock`:
  provisioning:
    nixPackage "nixpkgs#util-linux", executablePath = "bin/flock",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `setsid`:
  provisioning:
    nixPackage "nixpkgs#util-linux", executablePath = "bin/setsid",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `pgrep`:
  provisioning:
    nixPackage "nixpkgs#procps", executablePath = "bin/pgrep",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
