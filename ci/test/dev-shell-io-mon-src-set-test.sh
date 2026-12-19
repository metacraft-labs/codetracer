#!/usr/bin/env bash
# =============================================================================
# Contract: both ways into the development environment, the dev shell's hook
# (nix/shells/main.nix) and direnv's .envrc, export io-mon's source and the
# three libraries it builds on as ONE set or not at all: IO_MON_SRC,
# STACKABLE_HOOKS_SRC, SHM_GSET_SRC and CLI_SPEC_SRC are either all set, from
# one side (this repository's pins, or the sibling checkouts), or all left as
# the caller had them.
#
# Why: reprobuild resolves each of the four on its own, and a name left unset
# resolves to the engine's own copy. The dev shell used to export IO_MON_SRC
# alone, so the engine compiled io-mon from codetracer's pin against its own
# copies of the other three, and refused: "refusing to compile one package
# against a library from another revision set".
#
# How: the export block is cut out of each file and run in a clean `env -i`
# bash: the shell hook's from its CODETRACER_TRACE_FORMAT_NIM_SRC check to
# the line before RECORDER_SRC= (Nix's ''${ unescaped, each ${inputs.<name>}
# replaced by a stand-in store directory), and .envrc's io-mon block, run
# from a scratch workspace in which the siblings exist or do not.
#
# Falsifying mutation: delete the SHM_GSET_SRC assignment from the dev shell's
# block and check 1 fails; delete it from .envrc's and check 5 fails. At
# codetracer 063857c57, before the fix, check 1 fails (IO_MON_SRC alone), and
# so would 4 and 6.
# Vacuity guard: each cut block must be non-empty and mention IO_MON_SRC, so
# a moved anchor cannot turn this into a pass that tests nothing.
# Negative control: check 3 (a caller's partial choice is left as it is) and
# check 7 (no io-mon sibling: .envrc exports nothing), so the checks are not
# merely "every name is always set".
# No mocks: the real file text runs in a real bash over a real directory
# tree; only the store paths the hook would interpolate are stand-ins.
# Measured: about 0.1 s.
# =============================================================================
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
names=(IO_MON_SRC STACKABLE_HOOKS_SRC SHM_GSET_SRC CLI_SPEC_SRC)

fail() {
	echo "dev-shell-io-mon-src-set-test: FAIL: $*" >&2
	exit 1
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
store="$tmp/store"
ws="$tmp/ws"

shell_block="$(awk '
	/^ *if \[ -z "'"''"'\$\{CODETRACER_TRACE_FORMAT_NIM_SRC:-\}" \]; then/ { on = 1 }
	on && /^ *RECORDER_SRC=/ { exit }
	on { print }
' "$repo_root/nix/shells/main.nix" |
	sed -e "s/''\\\${/\${/g" -e "s#\${inputs\.\([A-Za-z0-9_-]*\)}#$store/\1#g")"
envrc_block="$(awk '
	/^if \[\[ -d \.\.\/io-mon \]\]; then/ { on = 1 }
	on { print }
	on && /^fi$/ { exit }
' "$repo_root/.envrc")"

# Vacuity guard.
[ -n "$shell_block" ] || fail "could not find the export block in nix/shells/main.nix"
grep -q IO_MON_SRC <<<"$shell_block" || fail "the dev shell's export block no longer mentions IO_MON_SRC"
grep -q 'inputs\.' <<<"$shell_block" && fail "a reference to inputs.<name> was not replaced"
[ -n "$envrc_block" ] || fail "could not find the io-mon block in .envrc"
grep -q IO_MON_SRC <<<"$envrc_block" || fail ".envrc's io-mon block no longer mentions IO_MON_SRC"

# Runs the given blocks, in order, in a clean bash from directory $1 with the
# caller environment given as NAME=value words after `--`, and prints the four
# names, one `NAME=value` per line.
run_blocks() {
	local dir=$1
	shift
	local code="set -euo pipefail; PATH_add() { :; }"
	while [ "$1" != -- ]; do
		code+=$'\n'"$1"
		shift
	done
	shift
	# shellcheck disable=SC2016 # expanded by the inner bash, after the blocks
	code+=$'\n''for n in IO_MON_SRC STACKABLE_HOOKS_SRC SHM_GSET_SRC CLI_SPEC_SRC; do printf "%s=%s\n" "$n" "${!n:-}"; done'
	(cd "$dir" && env -i PATH="$PATH" HOME="$tmp" "$@" bash -c "$code")
}

# expect <label> <output> NAME=value...: the output names exactly these values.
expect() {
	local label=$1 out=$2
	shift 2
	local want
	want="$(printf '%s\n' "$@")"
	[ "$out" = "$want" ] || fail "$label:"$'\n'"got:"$'\n'"$out"$'\n'"expected:"$'\n'"$want"
}

ct="$ws/codetracer"
mkdir -p "$ct/libs/nim-cli-spec/src"
for d in io-mon nim-stackable-hooks nim-shm-gset; do mkdir -p "$ws/$d/src"; done
ws="$(cd "$ws" && pwd)"
ct="$ws/codetracer"

# 1. The dev shell, nothing set by the caller: all four, from the pins, with
#    clispec from the checkout's submodule.
expect "dev shell, caller set none" "$(run_blocks "$ct" "$shell_block" -- ROOT_PATH="$ct")" \
	IO_MON_SRC="$store/io-mon/src" STACKABLE_HOOKS_SRC="$store/nim-stackable-hooks/src" \
	SHM_GSET_SRC="$store/nim-shm-gset/src" CLI_SPEC_SRC="$ct/libs/nim-cli-spec/src"

# 2. The dev shell without a checkout: clispec from the nim-cli-spec input.
expect "dev shell, no checkout" "$(run_blocks "$tmp" "$shell_block" -- ROOT_PATH=)" \
	IO_MON_SRC="$store/io-mon/src" STACKABLE_HOOKS_SRC="$store/nim-stackable-hooks/src" \
	SHM_GSET_SRC="$store/nim-shm-gset/src" CLI_SPEC_SRC="$store/nim-cli-spec/src"

# 3. Negative control: the caller set IO_MON_SRC; the shell adds nothing.
expect "dev shell, caller set IO_MON_SRC" \
	"$(run_blocks "$ct" "$shell_block" -- ROOT_PATH="$ct" IO_MON_SRC=/caller/io-mon/src)" \
	IO_MON_SRC=/caller/io-mon/src STACKABLE_HOOKS_SRC= SHM_GSET_SRC= CLI_SPEC_SRC=

# 4. The caller set only CLI_SPEC_SRC; the shell adds nothing either.
expect "dev shell, caller set CLI_SPEC_SRC" \
	"$(run_blocks "$ct" "$shell_block" -- ROOT_PATH="$ct" CLI_SPEC_SRC=/caller/clispec/src)" \
	IO_MON_SRC= STACKABLE_HOOKS_SRC= SHM_GSET_SRC= CLI_SPEC_SRC=/caller/clispec/src

# 5. .envrc with every sibling present: all four from the siblings, and the
#    dev shell after it (`use flake`) leaves them as they are.
siblings=(IO_MON_SRC="$ws/io-mon/src" STACKABLE_HOOKS_SRC="$ws/nim-stackable-hooks/src"
	SHM_GSET_SRC="$ws/nim-shm-gset/src" CLI_SPEC_SRC="$ct/libs/nim-cli-spec/src")
expect ".envrc, all siblings" "$(run_blocks "$ct" "$envrc_block" --)" "${siblings[@]}"
expect ".envrc then the dev shell, all siblings" \
	"$(run_blocks "$ct" "$envrc_block" "$shell_block" -- ROOT_PATH="$ct")" "${siblings[@]}"

# 6. .envrc with nim-shm-gset missing: none of the four, so the dev shell
#    after it exports all four from the pins.
rm -rf "$ws/nim-shm-gset"
expect ".envrc, nim-shm-gset missing" "$(run_blocks "$ct" "$envrc_block" --)" \
	IO_MON_SRC= STACKABLE_HOOKS_SRC= SHM_GSET_SRC= CLI_SPEC_SRC=
expect ".envrc then the dev shell, nim-shm-gset missing" \
	"$(run_blocks "$ct" "$envrc_block" "$shell_block" -- ROOT_PATH="$ct")" \
	IO_MON_SRC="$store/io-mon/src" STACKABLE_HOOKS_SRC="$store/nim-stackable-hooks/src" \
	SHM_GSET_SRC="$store/nim-shm-gset/src" CLI_SPEC_SRC="$ct/libs/nim-cli-spec/src"

# 7. Negative control: no io-mon sibling, .envrc exports nothing.
rm -rf "$ws/io-mon"
expect ".envrc, no io-mon" "$(run_blocks "$ct" "$envrc_block" --)" \
	IO_MON_SRC= STACKABLE_HOOKS_SRC= SHM_GSET_SRC= CLI_SPEC_SRC=

echo "dev-shell-io-mon-src-set-test: ok (${#names[@]} names, 2 entry points)"
