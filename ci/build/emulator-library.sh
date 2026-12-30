#!/usr/bin/env bash
# emulator-library.sh [DEST] -- build the MCR emulator's library and put it in
# DEST, default src/build-debug-repro/bin, beside the replay-server that loads
# it.
#
# The ct-build job's products do not carry it, so a job that restores them runs
# this in codetracer's dev shell, with the db-backend siblings checked out.
# src/db-backend/build.rs makes the library; here it runs for a crate that has
# nothing else to compile, at the versions src/db-backend/Cargo.lock names.
# ci/test/emulator-build-output-test.sh holds this script, and
# ci/test/unpack-ct-build-products-test.sh the products' packing.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dest="${1:-$repo/src/build-debug-repro/bin}"
[ -d "$dest" ] || {
	echo "emulator-library: $dest does not exist; restore or build the products first" >&2
	exit 1
}
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/emulator-library.XXXXXX")"
trap 'rm -rf "$work"' EXIT
crate="$work/src/db-backend"
mkdir -p "$crate/src"
cp "$repo/src/db-backend/build.rs" "$repo/src/db-backend/path_tools.rs" "$repo/src/db-backend/Cargo.lock" "$crate/"
echo 'fn main() {}' >"$crate/src/main.rs"
cat >"$crate/Cargo.toml" <<'TOML'
[package]
name = "replay-server"
version = "0.1.0"
edition = "2024"

[build-dependencies]
cc = "1"

[features]
io-transport = []

[workspace]
TOML
export CT_CODETRACER_NATIVE_RECORDER_SIBLING="${CT_CODETRACER_NATIVE_RECORDER_SIBLING:-$repo/../codetracer-native-recorder}"
env -u CARGO_TARGET_DIR -u CARGO_BUILD_TARGET \
	"$repo/ci/lib/build-quietly.sh" "the emulator's library" cargo build --manifest-path "$crate/Cargo.toml" --target-dir "$work/target"
library="$(find "$work/target/debug" -maxdepth 1 -type f \( -name 'libmcr_emulator.so' -o -name 'libmcr_emulator.dylib' \))"
[ -n "$library" ] || {
	echo "emulator-library: the build made no library" >&2
	exit 1
}
install -m 755 "$library" "$dest/"
