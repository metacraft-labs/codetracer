# shellcheck shell=bash
# scripts/lib/uninit-submodules.sh -- sourced, not run.
#
# `ct_uninit_build_submodules <repo>` prints how many of <repo>'s submodules
# the build needs and that are still uninitialised. It is the one count the
# build's two preflights share: `toolchain-pins.sh --devshell-init` and
# `require-siblings.sh`.
#
# Every uninitialised submodule counts except `examples/recordings`, matched by
# its full path. That submodule holds committed recordings, not build input:
# the Nim build resolves its imports through `libs/*` and never through it, and
# the few scripts and tests that open a recording check for it themselves and
# say how to initialise it (`git submodule update --init examples/recordings`).
# Refusing the whole build over it stopped builds that could not fail on it.
#
# `git submodule status` prints one line per submodule, `<state><sha> <path>`,
# where a leading `-` means "not initialised"
# (https://git-scm.com/docs/git-submodule#Documentation/git-submodule.txt-status).
# A repo with no submodules, or a directory that is not a repo, counts 0: the
# preflights report those conditions themselves.

# The submodules the build does not need, by their full path in .gitmodules.
CT_SUBMODULES_NOT_NEEDED_BY_BUILD=("examples/recordings")

ct_uninit_build_submodules() {
	local repo="$1" state path skip n=0 line
	while IFS= read -r line; do
		state="${line:0:1}"
		[ "$state" = "-" ] || continue
		# `-<sha> <path>[ (<describe>)]`: the path is the second field.
		path="$(printf '%s\n' "$line" | awk '{print $2}')"
		skip=0
		for p in "${CT_SUBMODULES_NOT_NEEDED_BY_BUILD[@]}"; do
			[ "$path" = "$p" ] && skip=1
		done
		[ "$skip" -eq 1 ] || n=$((n + 1))
	done < <(git -C "$repo" submodule status 2>/dev/null)
	printf '%s\n' "$n"
}
