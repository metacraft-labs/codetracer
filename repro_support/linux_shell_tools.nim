## The Linux-only shell-action tools: util-linux's `flock` and `setsid` and
## procps' `pgrep`, run by `ci/lib/repro-cargo-slot.sh` and the build-alignment
## gate, and glibc's `getconf`, run by io-mon's shim build under `ct-io-mon`.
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

# io-mon's scripts/build_shim.sh runs `getconf GNU_LIBC_VERSION` to learn
# whether the Linux shim links against glibc, and only then passes the linker
# the version script that defines the shim's versioned `dlsym` symbols. The
# shim's C code emits those versions whenever it compiles against glibc, so
# without `getconf` on the action's PATH the link fails with
# `version node not found for symbol dlsym@@GLIBC_2.34`. io-mon's own recipe
# provisions it the same way.
package getconf:
  provisioning:
    nixPackage "nixpkgs#glibc.bin", executablePath = "bin/getconf",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
