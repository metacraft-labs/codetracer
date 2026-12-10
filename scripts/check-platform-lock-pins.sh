#!/usr/bin/env bash
# =============================================================================
# check-platform-lock-pins.sh — the two committed solve files must pin the same
# source revisions.
#
# WHY THIS EXISTS
# ---------------
# `repro.lock` is the `amd64-linux` solve and `locks/arm64-macosx.lock` is the
# Apple-arm one, and `scripts/build-once.sh` binds the second with `--lock` on
# an arm64 darwin host (codetracer-pm
# spec/Architecture/Build-Outputs-And-Path-Resolution.md section 4.6).
#
# A `packages` set differs between them legitimately: that is the whole point of
# a per-platform solve. A DEPENDENCY REVISION does not. Section 4.6's own words
# are that "selecting a file does not change its platform or silently solve
# again", and nothing about `arm64-macosx` makes `isonim` a different commit. So
# when the two files name different revisions for one dependency, one of them is
# wrong, and the consequence is a macOS build compiling source that CI never
# compiles -- exiting 0, with nothing said.
#
# That is not hypothetical. Measured at `agents` `0cfb1db300`, the two locks
# disagreed about 7 of 55 dependencies, six of them with the darwin file AHEAD
# and one (`reprobuild`, 5 commits) BEHIND -- including a Reprobuild revision
# `flake.lock` does not pin, which section 4.6 explicitly requires it to match.
# Filed as codetracer-pm
# issues/2026-11-03-six-native-lock-sibling-pins-diverged-unchecked-and-the-seventh-is-caught-only-on-a-mac.md.
#
# WHY NOTHING ELSE CATCHES IT
# ---------------------------
# Every mechanism that keeps a committed lock honest is keyed on the single path
# `<project>/repro.lock`: the commit-time sibling re-pin, `repro lock refresh`,
# the pre-push gate, and the H1/H2 consistency rules that relate a lock to
# `flake.lock`. None of them has heard of a second file (reprobuild-pm
# issues/2026-11-03-codetracers-two-committed-locks-pin-different-source-revisions-because-nothing-maintains-the-second.md).
# The Electron freshness digest hashes both files, so it notices a change to
# either and cannot notice a disagreement between them.
#
# Two pins are an exception: `test-build-once-platform-lock.sh` also relates
# each lock's `reprobuild` and `reprobuild-packages` entries to `flake.lock`.
# That assertion used to be gated to an Apple-arm host for the native lock, and
# the drift above is what that gate let through; it now runs everywhere, because
# once this check holds the native pins equal to `repro.lock`'s, a native pin
# that disagrees with `flake.lock` is wrong on every host.
#
# Relating the two locks TO EACH OTHER asks whether they name the same source,
# which is the same question on every host, so the committed-lock test runs this
# check in CI's `just test` as well as `build-once.sh` running it before a
# native build. It is also the half that reaches a dependency `flake.lock` does
# not name: of the seven that had drifted, six were flake inputs -- and
# `flake.lock` agreed with `repro.lock` on all six, which is what settled that
# the native file was the one in the wrong -- while `isonim-freya` is not an
# input and could only be caught here.
#
# WHAT IT COMPARES
# ----------------
# The `name` and `revision` of every non-`self` entry of each file's `deps`
# array. The `self` entry is excluded deliberately: it records the commit its
# own lock was last refreshed on, and the two are refreshed at different times
# by design.
#
# Two empty dep sets count as agreement. A file with no `deps` line has nothing
# to compare, which is the honest reading and is also what the driver's own
# recording-stub tests write.
#
# WHAT IT TELLS YOU TO RUN
# ------------------------
# Each difference is offered the one remedy that can fix it, because a printed
# command that writes nothing sends you away believing it worked.
#
#   * A dependency BOTH files have, at different revisions: `repro lock update
#     dep:<name> --to <repro.lock's revision>`, which works on any host.
#   * A dependency only ONE file has -- one a new `uses:` brought into
#     repro.lock, or one the native file still has after repro.lock dropped
#     it: the arm64 darwin re-solve, and nothing else. `repro lock update`
#     moves a pin a lock already has and cannot add or drop one, so for a
#     dependency the native file lacks it writes nothing.
#
# These are told apart by the dependency's NAME, not its pin.
#
# USAGE
# -----
#   check-platform-lock-pins.sh [<native-lock>] [<canonical-lock>]
#
# Both default to this checkout's committed files. Exit 0 they agree, 1 they
# do not (every difference named), 2 a file is missing.
#
# CODETRACER_ALLOW_PLATFORM_LOCK_PIN_DRIFT=1 downgrades the refusal to a
# warning, for the case where the older dependency set is what you meant to
# build.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

native_lock="${1:-$CT_ROOT/locks/arm64-macosx.lock}"
canonical_lock="${2:-$CT_ROOT/repro.lock}"

# `<name> <revision>` per non-self `deps` entry, sorted.
#
# The `deps` array is TOML inline tables, so `{` is the record separator
# within it. It is read from its `deps = [` line to its closing `]`: one line
# in a lock written before reprobuild 39e6f6bb0, one record per line after
# it. `packages` is a separate statement and is not read.
# The sort is C-collated so both sides order identically whatever LC_COLLATE
# the caller has.
lock_deps() {
	awk '/^deps = \[/{p=1} p{print} p&&/(^\]|\}\])$/{exit}' "$1" 2>/dev/null |
		tr '{' '\n' |
		grep -v 'self = "true"' |
		sed -n 's/.*name = "\([^"]*\)".*revision = "\([^"]*\)".*/\1 \2/p' |
		LC_ALL=C sort
}

# The `<name>`s of one file's non-self `deps`, space-separated, for awk.
lock_dep_names() {
	lock_deps "$1" | cut -d' ' -f1 | tr '\n' ' '
}

for f in "$native_lock" "$canonical_lock"; do
	if [ ! -f "$f" ]; then
		echo "check-platform-lock-pins.sh: no such lock: $f" >&2
		exit 2
	fi
done

canonical_name="$(basename "$canonical_lock")"
native_name="$(basename "$native_lock")"

# Every `<name> <revision>` one file has and the other lacks, as `comm -3`
# prints it: a canonical one as it is, a native one after a tab.
differences="$(LC_ALL=C comm -3 \
	<(lock_deps "$canonical_lock") \
	<(lock_deps "$native_lock"))"

if [ -z "$differences" ]; then
	exit 0
fi

drift="$(awk -v left="$canonical_name" -v right="$native_name" '
	/^\t/ { sub(/^\t/, ""); print "    " right ": " $0; next }
	      { print "    " left ": " $0 }' <<<"$differences")"

# What can fix each difference (see WHAT IT TELLS YOU TO RUN above), as a
# tag, a tab, and the line to print:
#   moved  <name> <revision>  both files have the dependency; the native pin
#                             moves to repro.lock's <revision>
#   only   only in <file>: <name> <revision>
#                             only <file> has it; only the arm64 darwin
#                             re-solve adds it to the native file or drops it
# The native half of a moved pin is the same fix and gets no line of its own.
classified="$(awk -v left="$canonical_name" -v right="$native_name" \
	-v left_names="$(lock_dep_names "$canonical_lock")" \
	-v right_names="$(lock_dep_names "$native_lock")" '
	BEGIN {
		n = split(left_names, a, " ")
		for (i = 1; i <= n; i++) in_left[a[i]] = 1
		n = split(right_names, a, " ")
		for (i = 1; i <= n; i++) in_right[a[i]] = 1
	}
	/^\t/ {
		sub(/^\t/, "")
		if (!($1 in in_left)) print "only\t    only in " right ": " $0
		next
	}
	($1 in in_right) { print "moved\t" $0; next }
	{ print "only\t    only in " left ": " $0 }' <<<"$differences")"
moved="$(awk -F'\t' '$1 == "moved" { print $2 }' <<<"$classified")"
only_one="$(awk -F'\t' '$1 == "only" { print $2 }' <<<"$classified")"

{
	echo "check-platform-lock-pins.sh: the two committed solve files pin"
	echo "  different source revisions. A revision is a source fact, not a"
	echo "  platform fact, so one of these files is wrong."
	echo ""
	printf '%s\n' "$drift"
	echo ""
	echo "  $canonical_name is the one the commit hook and the"
	echo "  pre-push gate keep current, so it is normally the right side."
	# reprobuild abbaafb24 (the dev shell's repro) moves every committed solve
	# file with repro.lock, in `repro lock update` and the commit-time re-pin,
	# so a moved pin is a native lock written by an older repro or by hand.
	# Neither adds a dependency to the native file: one that `repro lock
	# refresh` adds to repro.lock, for a new `uses:`, reaches the native file
	# only through the native file's own re-solve.
	if [ -n "$moved" ]; then
		echo "  To move the pins both files have to repro.lock's revisions, on any host:"
		while read -r dep rev; do
			echo "    repro lock update dep:$dep --to $rev"
		done <<<"$moved"
	fi
	if [ -n "$only_one" ]; then
		echo "  Only one file has these. 'repro lock update' moves a pin that a"
		echo "  lock already has; it cannot add a dependency or drop one:"
		printf '%s\n' "$only_one"
		echo "  Only a re-solve of the native file adds or drops them, on an arm64 darwin host:"
	else
		echo "  To re-solve the native file as a whole (packages too), on an arm64 darwin host:"
	fi
	# One line, so it can be copied as it stands -- and a trailing backslash
	# inside a quoted echo is what shellcheck SC1003 reads as a mis-escaped
	# quote.
	echo '    repro lock refresh . --lock locks/arm64-macosx.lock --platform=arm64-macosx'
	echo "  Build off it as it stands:"
	echo "    CODETRACER_ALLOW_PLATFORM_LOCK_PIN_DRIFT=1"
} >&2

if [ -n "${CODETRACER_ALLOW_PLATFORM_LOCK_PIN_DRIFT:-}" ]; then
	echo "check-platform-lock-pins.sh: proceeding anyway --" >&2
	echo "  CODETRACER_ALLOW_PLATFORM_LOCK_PIN_DRIFT is set." >&2
	exit 0
fi
exit 1
