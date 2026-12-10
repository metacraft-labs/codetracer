#!/usr/bin/env bash
#
# mutation-control-drift.sh — every mutation harness's control digests agree
# with the tree, or the re-grade they owe is recorded in the ledger.
#
# THE DEFECT
# ----------
# Each comparator harness (`run-*-mutations.py`) keeps a
# `*-mutation-control.sha256` beside it: the SHA-256 of every subject its arms
# mutate and of the suite that grades them. It refuses to grade while any
# recorded digest disagrees with the tree (`check_control_hashes()`, then
# `CONTROL DIGEST MOVED ... nothing was mutated`). That refusal is correct. What
# was missing is the other end: the change that EDITS a digested subject was
# told nothing, so the staleness surfaced only when somebody next tried to run
# the harness. 6 harnesses carried stale entries on 2026-09-20; on 2026-10-21 it
# was 30 of the 49 control files, including every harness covering the native
# front-ends' parity (codetracer-pm issue 2026-10-21, "30 of 49 mutation-control
# digest files are stale on agents"). Each stale entry is a commit that disabled
# a harness without seeing it.
#
# WHAT THIS GATE DOES (codetracer-pm Verification-Harness-Traps §39c)
# -------------------------------------------------------------------
# It reads every TRACKED `*-mutation-control.sha256`, takes each digest line
# (`<sha256>  <path>`; `#` lines and blank lines are prose), and compares the
# recorded digest with the SHA-256 of the subject's raw bytes in the working
# tree — the comparison each harness's `digest()` makes. An in-repo entry whose
# file does not exist is drift too: the harness cannot read it either.
#
# An entry that names a SIBLING checkout (`isonim-gpui/…`, `../<repo>/…`,
# `<repo>:…` — a path with a '/' or ':' whose first component is not tracked
# here) depends on which checkout the harness is pointed at. It is counted as
# NOT ASSESSED, each one is printed by name, and it is not graded.
#
# THE LEDGER IS NOT A RE-RECORD, AND NOT AN EXEMPTION
# ---------------------------------------------------
# Stale entries that already exist are listed in
# ci/test/mutation-control-drift.known-stale.txt, one line per entry:
#
#     <control file><TAB><subject><TAB><recorded digest><TAB><current digest>
#
# A line asserts nothing about the subject's bytes having been reviewed; it
# records a re-grade that is OWED (§39a). It fails in BOTH directions, like
# ci/test/shell-gate-coverage.known-dark.txt and
# ci/test/grep-q-pipefail.known-remaining.txt:
#
#   NEW DRIFT    an entry is stale and no ledger line names it. The change that
#                edited the subject sees here which harnesses it owes.
#   MOVED AGAIN  a ledger line names the entry, but the subject (or the record)
#                is not at the digests the line records. Every further edit of
#                an already-stale subject is surfaced, not only the first.
#   PAID         a ledger line describes an entry that is current again (the
#                owner re-graded and re-recorded it by §39b, or the edit was
#                reverted) or that no longer exists. Delete the line, so the
#                ledger cannot outlive the debt.
#
# A change settles NEW DRIFT / MOVED AGAIN either by the harness owner's
# re-grade (§39b's order), or by adding or updating the ledger line in the same
# diff, where a reviewer sees which harnesses it left owing. NEVER by running a
# harness's `--record-control-hashes` to make this gate green: that is §39a's
# violation — an assertion that unreviewed bytes are reviewed — whichever change
# runs it.
#
# THERE IS NO WRITER. The gate never edits the ledger and has no flag to; its
# failure output prints the exact line to add, replace or delete, so every
# ledger change is a deliberate edit in a reviewed diff.
#
# NOT VACUOUS. Fewer than --min-controls tracked control files (default 40; the
# tree had 49 on 2026-10-22) fails: a discovery that lost its files would grade
# what was left and pass. Zero always fails.
#
# Run:  bash ci/test/mutation-control-drift.sh [--root DIR] [--min-controls=N]
#       (`--root` and `--min-controls` exist for the contract suite,
#       ci/test/mutation-control-drift-test.sh, which drives this script
#       against synthetic repositories.)
# Exit: 0 clean, 1 drift or a ledger problem, 2 could not run.

set -uo pipefail

usage() {
	echo "usage: $0 [--root DIR] [--min-controls=N]" >&2
}

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
min_controls=40
while [ $# -gt 0 ]; do
	case "$1" in
	--root)
		[ $# -ge 2 ] || {
			usage
			exit 2
		}
		root="$2"
		shift 2
		;;
	--root=*)
		root="${1#--root=}"
		shift
		;;
	--min-controls=*)
		min_controls="${1#--min-controls=}"
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		echo "mutation-control-drift: unknown argument '$1' — refusing (this gate has no writer mode)" >&2
		usage
		exit 2
		;;
	esac
done

if ! [[ ${min_controls} =~ ^[1-9][0-9]*$ ]]; then
	echo "mutation-control-drift: --min-controls must be a positive integer, got '${min_controls}'" >&2
	exit 2
fi

cd "${root}" || exit 2
if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" != "true" ]; then
	echo "mutation-control-drift: ${root} is not a git work tree" >&2
	exit 2
fi

LEDGER="ci/test/mutation-control-drift.known-stale.txt"
HEX64='^[0-9a-f]{64}$'

failures=0
n_new=0
n_moved=0
n_paid=0
n_format=0

ok() { echo "  [OK]     $*"; }
bad() {
	echo "  [FAILED] $*"
	failures=$((failures + 1))
}
detail() { echo "             $*"; }

echo "=== mutation-harness control digests agree with the tree, or the owed re-grade is ledgered ==="
echo

# ---------------------------------------------------------------------------
# STEP 1: discovery, and the floor that keeps it from passing vacuously.
# ---------------------------------------------------------------------------
echo "Step 1: there are control files to read"

controls=()
while IFS= read -r c; do
	[ -n "${c}" ] && controls+=("${c}")
done < <(git -c core.quotePath=false ls-files -- '*-mutation-control.sha256')

if [ "${#controls[@]}" -lt "${min_controls}" ]; then
	bad "found only ${#controls[@]} control file(s); expected at least ${min_controls}"
	detail "A discovery that lost its files would grade what is left and pass, so this is"
	detail "a failure, not a clean tree. (git ls-files -- '*-mutation-control.sha256')"
	echo
	echo "RESULT: FAILED — the control-file list is implausible, so nothing below is evidence"
	exit 1
fi
ok "${#controls[@]} tracked control file(s)"
echo

# The first path components git tracks here. An entry whose first component is
# not one of them names a sibling checkout.
declare -A tracked_top=()
while IFS= read -r p; do
	tracked_top["${p%%/*}"]=1
done < <(git -c core.quotePath=false ls-files)

#
# A path with neither '/' nor ':' (`justfile`) cannot name a sibling checkout —
# every sibling spelling has a repository component — so it is always in-repo.
# Without that rule, deleting a top-level subject would make its first component
# untracked and quietly turn the entry into "not assessed" instead of drift.
is_sibling() {
	local p="$1"
	case "${p}" in
	/* | ../* | */../* | .. | */..) return 0 ;;
	*/* | *:*) ;;
	*) return 1 ;;
	esac
	[ -z "${tracked_top["${p%%/*}"]+x}" ]
}

# The harness that owns a control file: every `run-*-mutations.py` in the
# same directory whose source names the control file. Looked up by NAME rather
# than by directory, because one directory holds dozens of harnesses. Not
# only `run-plat*`: `run-hsf-sdk-`, `run-build-residuals-` and
# `run-wd7-session-allocation-` own control files too. A harness that never
# spells the name is still found by its own file name: the plat71 harnesses
# pass a stem to plat71_mutation_engine.py, which opens
# `<stem>-mutation-control.sha256`, so `run-<stem>-mutations.py` is the owner.
declare -A harness_of=()
harness_for() {
	local c="$1" dir base stem h found="" naming
	dir="${c%/*}"
	[ "${dir}" = "${c}" ] && dir="."
	base="${c##*/}"
	stem="${base%-mutation-control.sha256}"
	# ONE grep over the directory's harnesses, not one per harness: with
	# ~90 controls and ~90 harnesses that was 8000 processes, minutes of the
	# gate on a loaded host. Same answer, same order (the glob's).
	naming=$'\n'"$(grep -lF -- "${base}" "${dir}"/run-*-mutations.py 2>/dev/null)"$'\n'
	for h in "${dir}"/run-*-mutations.py; do
		[ -f "${h}" ] || continue
		if [ "${h##*/}" = "run-${stem}-mutations.py" ] ||
			[[ ${naming} == *$'\n'"${h}"$'\n'* ]]; then
			found="${found:+${found}, }${h}"
		fi
	done
	if [ -z "${found}" ]; then
		found="(no run-*-mutations.py in ${dir} names this control file)"
	fi
	harness_of["${c}"]="${found}"
}

# A subject spelled `<path>#<view>` is digested as the VIEW's text, the part
# of the file the harness's suites read (ci/lib/mutation_views.py, which the
# harness's `digest()` calls too). The views are this gate's own, read from
# beside it rather than from `--root`: a view is a definition, like the gate.
# A view that cannot be computed (the file is gone, or no view has that name)
# digests as `absent`, so the entry reads as drift rather than as agreement.
VIEWS_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)/mutation_views.py"
declare -A digest_cache=()
current_digest() {
	local p="$1" file view
	if [ -z "${digest_cache["${p}"]+x}" ]; then
		file="${p%%#*}"
		if [ "${file}" != "${p}" ]; then
			view="${p#*#}"
			digest_cache["${p}"]="$(python3 "${VIEWS_PY}" --sha256 "${file}" "${view}" 2>/dev/null)" ||
				digest_cache["${p}"]="absent"
		elif [ -f "${p}" ]; then
			digest_cache["${p}"]="$(sha256sum -- "${p}" | cut -d' ' -f1)"
		else
			digest_cache["${p}"]="absent"
		fi
	fi
	CD_OUT="${digest_cache["${p}"]}"
}

# THE DIGESTS, IN ONE PASS. Every plain subject any control names is hashed
# by one process before step 2 reads the controls, instead of one
# `sha256sum` per subject: about an hour of the gate at a load of 100 went to
# process start-up. `current_digest` reads the same cache it always filled; a
# view (`<path>#<view>`) and an absent file are still decided there, as before.
prefill_digests() {
	local path hash
	while IFS=$'\t' read -r -d '' path hash; do
		digest_cache["${path}"]="${hash}"
	done < <(
		python3 - "${controls[@]}" <<'PY'
import hashlib, os, re, sys
seen = set()
entry = re.compile(r"^([0-9a-f]{64})[ \t\n\r\f\v]+(.*[^ \t\n\r\f\v])[ \t\n\r\f\v]*$")
for control in sys.argv[1:]:
    try:
        text = open(control, encoding="utf-8", errors="surrogateescape").read()
    except OSError:
        continue
    for line in text.splitlines():
        m = entry.match(line.rstrip("\r"))
        if not m:
            continue
        path = m.group(2)
        if "#" in path or path in seen or not os.path.isfile(path):
            continue
        seen.add(path)
        with open(path, "rb") as f:
            digest = hashlib.sha256(f.read()).hexdigest()
        sys.stdout.write(f"{path}\t{digest}\0")
PY
	)
}
prefill_digests

# ---------------------------------------------------------------------------
# STEP 2: read every control file.
# ---------------------------------------------------------------------------
echo "Step 2: every control file parses"

# Keyed `<control><TAB><subject>`, in-repo entries only.
declare -A entry_recorded=()
declare -A entry_current=()
declare -A sibling_key=()
sibling_list=()
entry_keys=()
n_sibling=0
TAB=$'\t'

for c in "${controls[@]}"; do
	harness_for "${c}"
	if [ ! -f "${c}" ]; then
		bad "UNPARSEABLE CONTROL LINE: ${c} is tracked but missing from the working tree"
		n_format=$((n_format + 1))
		continue
	fi
	lineno=0
	while IFS= read -r line || [ -n "${line}" ]; do
		lineno=$((lineno + 1))
		line="${line%$'\r'}"
		[[ ${line} =~ ^[[:space:]]*$ ]] && continue
		[[ ${line} =~ ^[[:space:]]*# ]] && continue
		if ! [[ ${line} =~ ^([0-9a-f]{64})[[:space:]]+(.*[^[:space:]])[[:space:]]*$ ]]; then
			bad "UNPARSEABLE CONTROL LINE: ${c}:${lineno}"
			detail "${line}"
			detail "A line is prose ('#'), blank, or '<sha256>  <path>'. Anything else is an"
			detail "entry nothing can grade."
			n_format=$((n_format + 1))
			continue
		fi
		recorded="${BASH_REMATCH[1]}"
		subject="${BASH_REMATCH[2]}"
		key="${c}${TAB}${subject}"
		if is_sibling "${subject}"; then
			sibling_key["${key}"]=1
			sibling_list+=("${c}: ${subject}")
			n_sibling=$((n_sibling + 1))
			continue
		fi
		if [ -n "${entry_recorded["${key}"]+x}" ]; then
			bad "UNPARSEABLE CONTROL LINE: ${c}:${lineno} digests ${subject} a second time"
			n_format=$((n_format + 1))
			continue
		fi
		entry_recorded["${key}"]="${recorded}"
		# Into a variable, not through `$(…)`: a subshell per entry was ~1400
		# forks of this whole shell.
		current_digest "${subject}"
		entry_current["${key}"]="${CD_OUT}"
		entry_keys+=("${key}")
	done <"${c}"
done
if [ "${n_format}" -eq 0 ]; then
	ok "${#entry_keys[@]} in-repo entries, ${n_sibling} sibling entries not assessed"
fi
# Named, not only counted: an in-repo subject misread as a sibling (its whole
# top-level directory deleted, say) would otherwise vanish into the count.
for s in "${sibling_list[@]}"; do
	detail "not assessed: ${s}"
done
echo

# ---------------------------------------------------------------------------
# STEP 3: read the ledger.
# ---------------------------------------------------------------------------
echo "Step 3: the ledger parses"

declare -A ledger_recorded=()
declare -A ledger_current=()
declare -A ledger_line=()
ledger_keys=()
if [ -f "${LEDGER}" ]; then
	lineno=0
	while IFS= read -r line || [ -n "${line}" ]; do
		lineno=$((lineno + 1))
		line="${line%$'\r'}"
		[[ ${line} =~ ^[[:space:]]*$ ]] && continue
		[[ ${line} =~ ^[[:space:]]*# ]] && continue
		tabs="${line//[^$'\t']/}"
		IFS="${TAB}" read -r l_control l_subject l_recorded l_current <<<"${line}"
		if [ "${#tabs}" -ne 3 ] || [ -z "${l_control}" ] || [ -z "${l_subject}" ] ||
			! [[ ${l_recorded} =~ ${HEX64} ]] ||
			! [[ ${l_current} =~ ${HEX64} || ${l_current} == "absent" ]]; then
			bad "MALFORMED LEDGER LINE: ${LEDGER}:${lineno}"
			detail "${line}"
			detail "Wanted: <control><TAB><subject><TAB><recorded sha256><TAB><current sha256 | absent>"
			n_format=$((n_format + 1))
			continue
		fi
		key="${l_control}${TAB}${l_subject}"
		if [ -n "${ledger_line["${key}"]+x}" ]; then
			bad "DUPLICATE LEDGER LINE: ${LEDGER}:${lineno} names ${l_subject} in ${l_control} again"
			detail "Keep one line per entry; delete this one."
			n_format=$((n_format + 1))
			continue
		fi
		ledger_recorded["${key}"]="${l_recorded}"
		ledger_current["${key}"]="${l_current}"
		ledger_line["${key}"]="${line}"
		ledger_keys+=("${key}")
	done <"${LEDGER}"
	ok "${LEDGER} records ${#ledger_keys[@]} owed re-grade(s)"
else
	ok "${LEDGER} does not exist — no stale entry is ledgered"
fi
echo

# `report CLASS KEY` prints the control, its harness and the subject.
report() {
	local class="$1" key="$2" c s
	c="${key%%"${TAB}"*}"
	s="${key#*"${TAB}"}"
	bad "${class}"
	detail "control: ${c}"
	detail "harness: ${harness_of["${c}"]:-(control file not tracked)}"
	detail "subject: ${s}"
}

# ---------------------------------------------------------------------------
# STEP 4: every stale in-repo entry is ledgered at exactly its digests.
# ---------------------------------------------------------------------------
echo "Step 4: every in-repo entry is current, or its owed re-grade is ledgered"

n_ledgered=0
declare -A ledgered_controls=()
declare -A stale_controls=()
for key in "${entry_keys[@]}"; do
	recorded="${entry_recorded["${key}"]}"
	current="${entry_current["${key}"]}"
	[ "${recorded}" = "${current}" ] && continue
	stale_controls["${key%%"${TAB}"*}"]=1
	want="${key}${TAB}${recorded}${TAB}${current}"
	# The arms a subject owes, by name (`ci/lib/harness_guard.py`'s
	# `--subject`): every harness takes it and grades only those arms.
	owed_control="${key%%"${TAB}"*}"
	owed_base="${owed_control##*/}"
	owed_harness="${owed_control%/*}/run-${owed_base%-mutation-control.sha256}-mutations.py"
	owed_regrade="python3 ${owed_harness} --subject ${key#*"${TAB}"}"
	if [ -z "${ledger_line["${key}"]+x}" ]; then
		report "NEW DRIFT" "${key}"
		detail "recorded ${recorded}"
		detail "tree now ${current}"
		detail "This change leaves that harness owing a re-grade. Either its owner re-grades"
		detail "it in §39b's order, or add this line to ${LEDGER}:"
		printf '%s\n' "${want}"
		detail "The arms it owes, alone: ${owed_regrade}"
		detail "Do NOT run --record-control-hashes to clear this (§39a)."
		n_new=$((n_new + 1))
	elif [ "${ledger_recorded["${key}"]}" != "${recorded}" ] ||
		[ "${ledger_current["${key}"]}" != "${current}" ]; then
		report "MOVED AGAIN" "${key}"
		detail "The ledgered subject (or its record) moved since the line was written."
		detail "A re-grade must re-run the arms whose needles sit in it"
		detail "(${owed_regrade}). Replace the line"
		detail "in ${LEDGER}:"
		printf -- '- %s\n' "${ledger_line["${key}"]}"
		printf -- '+ %s\n' "${want}"
		n_moved=$((n_moved + 1))
	else
		n_ledgered=$((n_ledgered + 1))
		ledgered_controls["${key%%"${TAB}"*}"]=1
	fi
done
if [ "${n_new}" -eq 0 ] && [ "${n_moved}" -eq 0 ]; then
	ok "no unledgered drift; ${n_ledgered} stale entr(y/ies) ledgered at their exact digests"
fi
echo

# ---------------------------------------------------------------------------
# STEP 5: every ledger line still describes a debt.
# ---------------------------------------------------------------------------
echo "Step 5: every ledger line is still owed"

for key in "${ledger_keys[@]}"; do
	if [ -n "${sibling_key["${key}"]+x}" ]; then
		report "PAID — the line names a sibling entry, which this gate does not assess" "${key}"
	elif [ -z "${entry_recorded["${key}"]+x}" ]; then
		report "PAID — no tracked control file has this entry any more" "${key}"
	elif [ "${entry_recorded["${key}"]}" = "${entry_current["${key}"]}" ]; then
		report "PAID — the entry is current again (re-graded and re-recorded, or reverted)" "${key}"
	else
		continue
	fi
	detail "Delete this line from ${LEDGER}:"
	printf -- '- %s\n' "${ledger_line["${key}"]}"
	n_paid=$((n_paid + 1))
done
if [ "${n_paid}" -eq 0 ]; then
	ok "every ledger line names an entry that is still stale"
fi

# ---------------------------------------------------------------------------
# STEP 6: the two committed solve files pin the same source.
#
# Not a mutation-control question, but this is the gate every landing on
# `agents` runs. Before reprobuild abbaafb24 its lock writers maintained only
# repro.lock, and on 2026-11-30 four pins drifted within a day of a re-solve.
# Since then `repro lock update` and the commit-time re-pin move
# locks/arm64-macosx.lock with it, so a moved pin here is a native lock written
# by an older repro or by hand. A revision is the same on every host, so its
# remedy runs on this one. Neither writer adds a dependency to the native lock
# or drops one, though: a dependency only one lock has is left to the arm64
# darwin re-solve, and the check lists it apart from the moves. Each is relayed
# with its own remedy, so neither is told to run the other's.
# ---------------------------------------------------------------------------
echo "Step 6: the committed solve files pin the same source revisions"

n_pins=0
gate_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pins_check="${gate_dir}/../../scripts/check-platform-lock-pins.sh"
if [ ! -f repro.lock ] || [ ! -f locks/arm64-macosx.lock ]; then
	ok "no second committed solve file here; nothing to compare"
elif pins_out="$(bash "${pins_check}" locks/arm64-macosx.lock repro.lock 2>&1)"; then
	ok "repro.lock and locks/arm64-macosx.lock pin the same revisions"
else
	printf '  [FAILED] %s\n' "the two committed locks pin different revisions"
	printf '%s\n' "${pins_out}" | grep -E '^ +(repro|arm64-macosx)\.lock:' | sed 's/^ */             /'
	pins_moves="$(grep -E '^ +repro lock update ' <<<"${pins_out}")"
	pins_only="$(grep -E '^ +only in ' <<<"${pins_out}")"
	if [ -n "${pins_moves}" ]; then
		detail "Move the pins both locks have to repro.lock's revisions (any host), then commit it:"
		printf '%s\n' "${pins_moves}" | sed 's/^ */               /'
	fi
	if [ -n "${pins_only}" ]; then
		detail "Only one lock has these, and 'repro lock update' cannot add or drop one:"
		printf '%s\n' "${pins_only}" | sed 's/^ */               /'
	fi
	# The re-solve is the remedy for a dependency only one lock has, and the
	# one left when the check offered no move at all.
	if [ -n "${pins_only}" ] || [ -z "${pins_moves}" ]; then
		detail "Re-solve the native lock on an arm64 darwin host, then commit it:"
		grep -E '^ +repro lock refresh ' <<<"${pins_out}" | sed 's/^ */               /'
	fi
	n_pins=1
	failures=$((failures + 1))
fi

# ---------------------------------------------------------------------------
# STEP 7: the arms of every stale control still point at code that exists.
# A subject that moved can take an arm's needle with it, and the harness then
# refuses to grade, so the line it owes cannot be paid (`ci/lib/needle_gate.py`,
# which runs each such harness's `--needle-scan`: no build). Lost needles are
# ledgered in ${NEEDLE_LEDGER}, in both directions, as above.
# ---------------------------------------------------------------------------
echo "Step 7: every stale control's arms still find their needles"
NEEDLE_LEDGER="ci/test/mutation-needle-drift.known-lost.txt"
n_needles=0
stale_list="$(mktemp)"
for c in "${!stale_controls[@]}"; do printf '%s\n' "${c}"; done >"${stale_list}"
# The gate's own copy, as for the views: a rule is a definition, like the gate.
NEEDLE_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)/needle_gate.py"
if ! python3 "${NEEDLE_PY}" "${PWD}" "${stale_list}" "${NEEDLE_LEDGER}"; then
	n_needles=1
	failures=$((failures + 1))
fi
rm -f "${stale_list}"

# ---------------------------------------------------------------------------
echo
if [ "${failures}" -eq 0 ]; then
	echo "RESULT: OK — ${#controls[@]} control file(s), ${#entry_keys[@]} in-repo entries," \
		"${n_ledgered} stale-and-ledgered over ${#ledgered_controls[@]} control file(s)," \
		"${n_sibling} sibling entries not assessed"
	exit 0
fi
echo "RESULT: FAILED — ${n_new} new drift, ${n_moved} moved again, ${n_paid} paid," \
	"${n_format} unparseable/malformed/duplicate line(s), ${n_pins} platform-lock pin drift," \
	"${n_needles} lost-needle failure(s)"
exit 1
