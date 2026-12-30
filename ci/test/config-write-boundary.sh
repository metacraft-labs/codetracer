#!/usr/bin/env bash
#
# config-write-boundary.sh — every write of a file the user may manage goes
# through `src/common/config_file_write.nim`.
#
# WHY THIS EXISTS
# ---------------
# CodeTracer's configuration (`~/.config/codetracer`: `.config.yaml`,
# `keybindings.json`, the desktop's layouts, settings keys, `remote.config`,
# `license.dat`) and its preference documents (the native state root:
# `tui-layout.json`, `gpui-layout.json`, `word-wrap`, `keymap`, …) are files a
# user may keep in dotfiles — a GNU Stow symlink, a chain of links, a
# hardlink. Until 2026-12 a dozen writers each wrote them their own way, and
# most renamed a staged file over the path or deleted and recreated it, which
# replaces a symlink with a private regular file and splits a hardlink.
# `config_file_write` is now the one writer that resolves the link chain and
# writes in place (codetracer-pm spec/Configuration/CodeTracer-Configuration.md,
# "Writing the file"). This gate keeps it the only one.
#
# THE RULES
# ---------
#   1. A product source that NAMES a configuration or state location (one of
#      `LOCATION_TOKENS`) calls no raw write primitive (`RAW_WRITES`:
#      `writeFile`, `moveFile`, `copyFile`, `removeFile`, `open(…, fmWrite)`,
#      Node's `writeFileSync` / `renameSync` / `unlinkSync` / `rmSync` /
#      `copyFileSync` / `appendFileSync`, the old `helpers.fs*WithErr`, …).
#      A raw write in such a file that is NOT a configuration file — a
#      generic file-system facade writing the user's own source files, a
#      probe output, a run database — carries the marker
#          config-write-boundary: not a config file (<why>)
#      on its line or within the ${MARKER_WINDOW} lines above it, or is listed,
#      with the reason, in `ci/test/config-write-boundary.allow` (which
#      leaves the product file untouched). Either is the reviewable claim; a
#      raw write with neither fails here by file:line, and an allowlist line
#      that matches no write any more fails as stale.
#   2. Every writer the module replaced still routes through it: each file in
#      `ROUTED_WRITERS` calls one of the module's operations (or
#      `native_state.writeStaged`, which is one). Deleting the routing from
#      one of them fails here by name, even if the raw write that replaces it
#      happens to dodge rule 1.
#   3. The subject is stated with a floor: at least ${LOCATION_FLOOR}
#      location-naming product files are scanned, so a token list that stops
#      matching (a rename) fails rather than reporting a clean sweep of
#      nothing.
#
# WHAT IT CANNOT SEE, BY NAME
# ---------------------------
# A writer that reaches a configuration path through a value computed in
# ANOTHER file and names no location token itself (a path passed in as a
# string). Rule 2 covers the writers known on 2026-12-01; a new one is the
# reviewer's to route. `ci/test/config-write-boundary-test.sh` plants each
# rule's violation in a synthetic tree and requires this gate to fail.
#
# USAGE: config-write-boundary.sh [--root DIR]

set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
if [[ ${1:-} == "--root" ]]; then
	root="$2"
fi
cd "$root"

MARKER="config-write-boundary: not a config file"
MARKER_WINDOW=3
LOCATION_FLOOR="${CONFIG_WRITE_LOCATION_FLOOR:-30}"
MODULE="src/common/config_file_write.nim"

LOCATION_TOKENS='ctConfigDir|userConfigDir|userLayoutDir|nativeStateRoot|ctStateDir|layoutStateRoot|keybindingsPath|configFilePath|\.config\.yaml|chaConfig|electronUserConfigDir|scopeDir|scopeDirectory'
# POSIX ERE without `\b` (awk has none): a name delimited by non-identifier
# characters, or one of Node's async `fs.x(` spellings.
RAW_WRITES='(^|[^A-Za-z0-9_])(writeFile|moveFile|copyFile|copyFileWithPermissions|removeFile|writeFileSync|renameSync|copyFileSync|unlinkSync|rmSync|appendFileSync|createWriteStream|fsWriteFileWithErr|fsCopyFileWithErr|fsUnlinkWithErr|writeFileBytes|appendFileBytes|fmWrite|fmReadWrite)([^A-Za-z0-9_]|$)|fs[.](writeFile|rename|unlink|copyFile|rm|appendFile)[(]'
ROUTING='\b(writeConfigFile|removeConfigFile|copyIntoConfigFile|writeStaged)\b'

ROUTED_WRITERS=(
	src/common/config.nim
	src/ct/online_sharing/activate_command.nim
	src/ct/online_sharing/remote_config.nim
	src/frontend/gpui/layout_memory.nim
	src/frontend/host/plugin_processes.nim
	src/frontend/index/config.nim
	src/frontend/index/editor_setting_state.nim
	src/frontend/index/facade_endpoint.nim
	src/frontend/index/install.nim
	src/frontend/index/keybindings.nim
	src/frontend/index/replay_open_in.nim
	src/frontend/index/table_columns.nim
	src/frontend/index/window.nim
	src/frontend/index/word_wrap_state.nim
	src/frontend/tui/host/layout_store.nim
	src/frontend/tui/host/terminal_cache.nim
	src/frontend/viewmodel/host/desktop_electron.nim
	src/frontend/viewmodel/host/desktop_native.nim
	src/frontend/viewmodel/host/editor_settings_preference.nim
	src/frontend/viewmodel/host/icons_preference.nim
	src/frontend/viewmodel/host/keybindings_file.nim
	src/frontend/viewmodel/host/keymap_preference.nim
	src/frontend/viewmodel/host/layout_preferences.nim
	src/frontend/viewmodel/host/native_state.nim
	src/frontend/viewmodel/host/table_column_widths.nim
	src/frontend/viewmodel/host/terminal_output_source.nim
	src/frontend/viewmodel/host/word_wrap_preference.nim
)

failures=0
fail() {
	echo "config-write-boundary: FAIL: $*"
	failures=$((failures + 1))
}

if [[ ! -f $MODULE ]]; then
	fail "$MODULE is missing: there is no configuration writer to route through"
fi

# Product sources: tracked when this is a git checkout, else every .nim file
# (the contract suite's synthetic trees are plain directories).
list_sources() {
	if git rev-parse --is-inside-work-tree >/dev/null 2>&1 &&
		[[ $(git rev-parse --show-toplevel) == "$(pwd -P)" ]]; then
		git ls-files -- 'src/*.nim'
	else
		find src -name '*.nim' -type f | sed 's|^\./||' | sort
	fi
}

is_test_source() {
	[[ $1 =~ (_test|/test_[^/]*)\.nim$ || $1 =~ /tests?/ || $1 =~ /test_support/ ||
		$1 =~ /stories/ || $1 =~ /benchmarks/ || $1 =~ /codetracer-bench/ ]]
}

product_sources() {
	local f
	while IFS= read -r f; do
		[[ -f $f ]] || continue
		[[ $f == "$MODULE" ]] && continue
		is_test_source "$f" && continue
		printf '%s\0' "$f"
	done < <(list_sources)
}

# The allowlist: `<file>\t<trimmed line>\t<why>`, `#` lines are prose.
ALLOW="ci/test/config-write-boundary.allow"
declare -A allowed=()
declare -A used=()
if [[ -f $ALLOW ]]; then
	while IFS=$'\t' read -r a_file a_code a_why; do
		[[ -z $a_file || $a_file == \#* ]] && continue
		if [[ -z ${a_why:-} ]]; then
			fail "$ALLOW: the entry for $a_file has no reason"
		fi
		allowed["$a_file"$'\t'"$a_code"]=1
	done <"$ALLOW"
fi

scanned=0
while IFS= read -r f; do
	scanned=$((scanned + 1))
	# awk: each code line (not a `#` comment line) with a raw write must carry
	# the marker on it or within MARKER_WINDOW lines above.
	while IFS= read -r hit; do
		[[ -n $hit ]] || continue
		code="${hit#*: }"
		if [[ -n ${allowed["$f"$'\t'"$code"]+x} ]]; then
			used["$f"$'\t'"$code"]=1
			continue
		fi
		fail "$f:$hit: raw write in a file that names a configuration location; use common/config_file_write, or list it in $ALLOW / mark it '$MARKER (<why>)'"
	done < <(CWB_RAW="$RAW_WRITES" CWB_MARKER="$MARKER" CWB_WINDOW="$MARKER_WINDOW" awk '
		BEGIN { raw = ENVIRON["CWB_RAW"]; marker = ENVIRON["CWB_MARKER"]; window = ENVIRON["CWB_WINDOW"] + 0 }
		{
			line[NR] = $0
			code = $0
			sub(/^[ \t]+/, "", code)
			if (code ~ /^#/) next
			if (code !~ raw) next
			ok = 0
			for (i = NR - window; i <= NR; i++) {
				if (i >= 1 && index(line[i], marker) > 0) { ok = 1 }
			}
			if (!ok) print NR ": " code
		}' "$f")
done < <(product_sources | xargs -0 -r grep -lE "$LOCATION_TOKENS" -- | sort)

for key in "${!allowed[@]}"; do
	if [[ -z ${used["$key"]+x} ]]; then
		fail "$ALLOW: stale entry (no such raw write any more): ${key%%$'\t'*}: ${key#*$'\t'}"
	fi
done

if ((scanned < LOCATION_FLOOR)); then
	fail "only $scanned product files name a configuration location (floor $LOCATION_FLOOR): the token list no longer matches the tree"
fi

for f in "${ROUTED_WRITERS[@]}"; do
	if [[ ! -f $f ]]; then
		fail "$f: a routed writer is missing (renamed? update ROUTED_WRITERS)"
	elif ! grep -qE "$ROUTING" "$f"; then
		fail "$f: no longer writes through common/config_file_write"
	fi
done

if ((failures > 0)); then
	echo "config-write-boundary: $failures failure(s) over $scanned location-naming files"
	exit 1
fi
echo "config-write-boundary: OK ($scanned location-naming files, ${#ROUTED_WRITERS[@]} routed writers)"
