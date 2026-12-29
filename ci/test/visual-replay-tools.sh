#!/usr/bin/env bash
# visual-replay-tools.sh <env-file> — provide what opening a visual recording
# needs, built from the sibling checkouts the way `visual-replay-gate.sh` builds
# them: `ct-native-replay` and a test licence, `ct_gfx_player`, and `ct-mcr`.
# Writes the variables that name them to <env-file>, for the caller to source. A
# missing sibling or a failed build fails by name; nothing is skipped.
set -euo pipefail

env_file="${1:?usage: visual-replay-tools.sh <env-file>}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WS="$(dirname "${root}")"
# Every build here is reported in one line; its output goes to a file.
quietly="${root}/ci/lib/build-quietly.sh"
visual="${CODETRACER_VISUAL_REPLAY_REPO_PATH:-${WS}/codetracer-visual-replay}"
backend="${CODETRACER_NATIVE_BACKEND_REPO_PATH:-${WS}/codetracer-native-backend}"
recorder="${NATIVE_RECORDER_REPO:-${WS}/codetracer-native-recorder}"
for sibling in "${visual}" "${backend}" "${recorder}"; do
	[ -d "${sibling}" ] || {
		echo "visual-replay-tools: no sibling checkout at ${sibling}" >&2
		exit 1
	}
done

# ct-native-replay first, BEFORE the private-cargo Git policy below, and with
# codetracer-native-backend's submodules checked out. The sibling is cloned
# without them, so `nix develop '.?submodules=1'` tried to fetch libs/rr and
# libs/delve from the empty submodule paths over file://, which the policy
# (`protocol.allow=never`, https only) refused: "transport 'file' not allowed",
# TUI shard 6 of run 44081496736. With them checked out Nix reads them in
# place, and the policy has nothing to refuse. libs/rr is private, so they are
# cloned with the job's credentials, which the policy would drop. The private
# lldb-sys dependency is fetched with the git CLI and answered by the job's
# credential helper. ci/test/native-backend-submodules-test.sh holds the order.
# `--target-dir target`: the binary is read from `${backend}/target/debug`
# below, and a runner that exports CARGO_TARGET_DIR (a shared target, as on
# mcl-003) would otherwise put it there instead: run 46151097891's tools job
# built it and then failed on `ct-native-replay: No such file or directory`.
native_replay="${backend}/target/debug/ct-native-replay"
if [ ! -x "${native_replay}" ]; then
	"${quietly}" "ct-native-replay's submodules" git -C "${backend}" submodule update --init --recursive
	(cd "${backend}" && CARGO_NET_GIT_FETCH_WITH_CLI=true "${quietly}" ct-native-replay nix develop '.?submodules=1' --command cargo build --bin ct-native-replay --target-dir target)
fi

# shellcheck source=ci/test/visual-replay-private-cargo-env.sh
source "${root}/ci/test/visual-replay-private-cargo-env.sh"

license_dir="$(dirname "${env_file}")/visual-replay-license"
mkdir -p "${license_dir}"
"${quietly}" "visual replay test licence" "${native_replay}" license generate-visual-replay-test-license \
	--license-file "${license_dir}/visual-replay-test.license.dat" \
	--env-file "${license_dir}/visual-replay-test.env"

# CT_VISUAL_REPLAY_TOOLS_PREBUILT=1: an earlier step of this job built
# ct_gfx_player, its companion and ct-mcr (the provide-visual-replay-tools
# action), so they are not rebuilt here. Only that flag, never a binary merely being
# present, skips the build: a persistent runner keeps an older build from
# another revision in the same paths.
if [ "${CT_VISUAL_REPLAY_TOOLS_PREBUILT:-}" = 1 ] && [ -x "${visual}/ct_gfx_player" ] &&
	[ -x "${recorder}/ct_cli/ct_cli" ]; then
	echo "visual-replay-tools: ct_gfx_player and ct-mcr are prebuilt (an earlier step of this job)"
	[ -x "${visual}/ct-native-replay" ] || cp "${native_replay}" "${visual}/ct-native-replay"
else
	(cd "${visual}" && CODETRACER_NATIVE_REPLAY="${native_replay}" "${quietly}" "ct_gfx_player and ct-mcr" nix develop --command bash -c \
		'nimble build && ./scripts/install-native-replay-companion.sh && just build-ct-mcr')
fi

{
	cat "${license_dir}/visual-replay-test.env"
	echo "export CODETRACER_LICENSE_FILE CODETRACER_DEV_LICENSE_VERIFYING_KEY_BASE64"
	echo "export CODETRACER_CT_GFX_PLAYER_CMD='${visual}/ct_gfx_player'"
	echo "export CODETRACER_CT_NATIVE_REPLAY_CMD='${native_replay}'"
	echo "export CODETRACER_CT_MCR_CMD='${recorder}/ct_cli/ct_cli'"
	echo "export CODETRACER_CT_GFX_PLAYER_BACKEND=software"
	echo "export CODETRACER_NATIVE_REPLAY='${native_replay}'"
} >"${env_file}"
