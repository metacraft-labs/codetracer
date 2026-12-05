#!/usr/bin/env bash
set -euo pipefail

WORKSPACE_ROOT="${1:-$(cd "$(dirname "$0")/../../.." && pwd)}"

# These are the concrete sibling sources consumed while CodeTracer's build
# prerequisites compile. Keep this list aligned with the lock-resolved
# `visual-replay-regression-gate` sibling inventory. Checking the imported
# module or manifest (rather than only the repository directory) catches an
# incomplete or incompatible checkout before the real build fans out.
REQUIRED_BUILD_SIBLING_FILES=(
	"isonim/src/isonim/core/platform.nim"
	"nim-everywhere/src/nim_everywhere/platform.nim"
	"nim-acp/src/nim_acp.nim"
	"nim-agent-harbor/src/nim_agent_harbor.nim"
	"nim-agents/src/nim_agents.nim"
	"codetracer-trace-format/codetracer_ctfs/Cargo.toml"
	"codetracer-trace-format-nim/src/codetracer_trace_writer/new_trace_reader.nim"
	"io-mon/src/io_mon.nim"
	# No nim-shm-queue: io-mon no longer uses it (io-mon 34306f1), and nothing
	# here imports `shm_queue`.
	# io-mon and nim-shm-gset are a MATCHED PAIR, for the same reason
	# codetracer-trace-format and codetracer-trace-format-nim are. `io_mon.nim`
	# imports `io_mon/writer` and `io_mon/fs_snoop`, both of which import
	# `shm_gset` / `shm_gset/transport` -- the grow-only shared-memory set that
	# backs io-mon's Linux dependency-capture channel. Nothing in io-mon's own
	# manifest names nim-shm-gset (io-mon resolves it as a plain sibling via its
	# `config.nims` `SHM_GSET_SRC` default), so provisioning io-mon alone looks
	# complete and is not.
	#
	# The repo-root `config.nims` threads it on with `addPathIfDir`, which is
	# SILENT when the directory is absent: the missing sibling does not surface
	# at provisioning time, it surfaces much later as
	#
	#     cannot open file: shm_gset/transport
	#
	# out of whichever compile in this lane imports io-mon's capture half (the
	# `io_mon` umbrella, `io_mon/writer`, `io_mon/fs_snoop` -- e.g. the `io-mon`
	# CLI, cmd/io_mon_snoop.nim, which a test lane builds from this checkout).
	# `ct` itself imports only `io_mon/depfile`, whose closure does not reach
	# nim-shm-gset; that is why scripts/require-siblings.sh requires io-mon and
	# nim-stackable-hooks for every build but leaves nim-shm-gset advisory.
	# Checking it here names the real cause instead.
	"nim-shm-gset/src/shm_gset/transport.nim"
	"nim-stackable-hooks/src/stackable_hooks/propagation.nim"
)

for required_file in "${REQUIRED_BUILD_SIBLING_FILES[@]}"; do
	if [[ ! -f $WORKSPACE_ROOT/$required_file ]]; then
		echo "Missing required visual replay build sibling source: ../$required_file" >&2
		exit 1
	fi
done

# io-mon and nim-cli-spec are a matched pair too, from io-mon efe6dc5 on: the
# `io-mon` binary's command line is a clispec description (`io_mon/cli`, which
# cmd/io_mon_snoop.nim imports), and io-mon's `config.nims` resolves the library
# through `CLI_SPEC_SRC`, by default the `../nim-cli-spec/src` sibling. Without
# it, or with a nim-cli-spec that predates a module io-mon imports, the CLI
# build a test lane runs from this checkout dies late with
#
#     cannot open file: clispec
#     cannot open file: clispec/splice
#
# The requirement is read from the io-mon checked out here rather than standing
# in the list above: every `import clispec` / `import clispec/<module>` line
# in its `src/io_mon` must find its module. An io-mon older than efe6dc5 has
# none, and a workspace provisioned for one carries no nim-cli-spec. The
# library half (`io_mon`, `io_mon/depfile`, the shim) never imports clispec.
#
# Only those two spellings, one module to a line and unindented, are read
# (they are the ones io-mon writes); any other is left to the compiler. So is
# a nim-cli-spec that has every module and an older API: the revision to
# provision is the one io-mon pins.
# ci/test/visual-replay-build-sibling-preflight-test.sh covers both sides.
#
# The source checked is the one the build compiles against, resolved the way
# scripts/build-once.sh resolves it:
#
#   1. a non-empty `CLI_SPEC_SRC`, which build-once leaves alone;
#   2. else this checkout's own submodule, `libs/nim-cli-spec/src`, when it is
#      there: build-once exports it as CLI_SPEC_SRC, replacing an unset or
#      empty one, before the `ct-io-mon` action compiles io-mon's CLI, so a
#      sibling beside it is never read;
#   3. else a set but empty `CLI_SPEC_SRC`: io-mon's `config.nims` reads a set
#      variable even when it is empty, and looks nowhere else;
#   4. else io-mon's `config.nims` default, the `../nim-cli-spec` sibling.
#
# Checking only (3) refused `visual-replay-regression-gate`, which clones no
# nim-cli-spec sibling and builds against the submodule, with
# "../nim-cli-spec/src/clispec.nim" although its build would have succeeded
# (reprobuild-pm issue
# 2026-11-19-codetracer-io-mon-builds-need-nim-cli-spec-from-io-mon-efe6dc5).
# "This checkout" is the one holding this script, as $CT_ROOT is build-once's.
checkout_root="$(cd "$(dirname "$0")/../.." && pwd)"
cli_spec_remedy="clone nim-cli-spec at the revision io-mon pins (nim-cli-spec in io-mon's .github/sibling-repos)"
cli_spec_env_remedy="point CLI_SPEC_SRC at a nim-cli-spec src directory at the revision io-mon pins, or unset it"
if [[ -n ${CLI_SPEC_SRC:-} ]]; then
	cli_spec_src="$CLI_SPEC_SRC"
	cli_spec_shown="\$CLI_SPEC_SRC ('$CLI_SPEC_SRC')"
	cli_spec_remedy="$cli_spec_env_remedy"
elif [[ -d $checkout_root/libs/nim-cli-spec/src ]]; then
	cli_spec_src="$checkout_root/libs/nim-cli-spec/src"
	cli_spec_shown="$checkout_root/libs/nim-cli-spec/src"
	cli_spec_remedy="run 'git submodule update --init libs/nim-cli-spec'; if the committed submodule revision lacks it, move the submodule to the revision io-mon pins"
elif [[ -n ${CLI_SPEC_SRC+set} ]]; then
	cli_spec_src=""
	cli_spec_shown="\$CLI_SPEC_SRC ('')"
	cli_spec_remedy="$cli_spec_env_remedy"
else
	cli_spec_src="$WORKSPACE_ROOT/nim-cli-spec/src"
	cli_spec_shown="../nim-cli-spec/src"
fi
io_mon_modules=()
for io_mon_module in "$WORKSPACE_ROOT"/io-mon/src/io_mon/*.nim; do
	if [[ -f $io_mon_module ]]; then
		io_mon_modules+=("$io_mon_module")
	fi
done
io_mon_clispec_imports=()
if [[ ${#io_mon_modules[@]} -gt 0 ]]; then
	io_mon_clispec_imports_text="$(sed -n \
		's/^import[[:space:]]\{1,\}\(clispec\(\/[A-Za-z0-9_]\{1,\}\)*\)[[:space:]]*$/\1/p' \
		"${io_mon_modules[@]}")"
	if [[ -n $io_mon_clispec_imports_text ]]; then
		mapfile -t io_mon_clispec_imports < <(printf '%s\n' "$io_mon_clispec_imports_text" | sort -u)
	fi
fi
for module in ${io_mon_clispec_imports[@]+"${io_mon_clispec_imports[@]}"}; do
	if [[ ! -f $cli_spec_src/$module.nim ]]; then
		echo "Missing required visual replay build sibling source: $cli_spec_shown/$module.nim" >&2
		echo "  the io-mon checked out here imports $module for its command line (io-mon config.nims: CLI_SPEC_SRC);" >&2
		echo "  $cli_spec_remedy" >&2
		exit 1
	fi
done
