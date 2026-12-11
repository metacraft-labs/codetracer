#!/usr/bin/env bash
# =============================================================================
# Python-version alignment guard.
#
# ## The defect this exists to catch
#
# A CPython extension module is ABI-locked to the interpreter minor version it
# was compiled for. `codetracer-python-recorder` ships one:
#
#     codetracer_python_recorder.cpython-312-x86_64-linux-gnu.so
#
# so every interpreter that has to import it must be 3.12, exactly. The version
# is therefore owned by the repo that PRODUCES the artefact, and declared in
# `codetracer-python-recorder/.python-version`; this repo reads it through the
# flake input and states nothing.
#
# Before that, nine sites across four .nix files here each had an opinion.
# `ci-base.nix` pinned `pkgs.python312` three times AND called the recorder's
# `mkCodetracerPackages pkgs pkgs.python312` -- the CONSUMER asserting a
# version at the PRODUCER -- while also pulling `pkgs.python3Packages.flake8` /
# `.distutils`, which propagate nixpkgs' DEFAULT interpreter (3.13 on the
# current pin) onto the dev shell's PATH ahead of the pinned one.
# `nix/shells/main.nix` then built `.python-recorder-venv` with a bare
# `python3 -m venv`, got 3.13, and `ct record x.py` died with
#
#     error: Python module `codetracer_python_recorder` is not installed for
#            interpreter: .../.python-recorder-venv/bin/python
#
# taking the `record-python-happy-path` E2E edge with it. No path wiring can
# bridge an ABI split, and a "keep these in sync" comment had never been the
# thing keeping them in sync.
#
# ## How this guard works
#
# It never states a Python version. Every figure it compares is DERIVED:
#
#   * the declaration   <- $CODETRACER_PYTHON_VERSION (what THIS repo's
#                          flake.lock pins the recorder to) and
#                          <recorder>/.python-version (what the SIBLING
#                          CHECKOUT says) -- cross-checked, because a flake.lock
#                          pinning a recorder revision that declares a different
#                          interpreter than the sibling you develop against is a
#                          real and otherwise silent way to get the mismatch back
#   * the venv          <- `.python-recorder-venv/bin/python`'s own
#                          sys.version_info
#   * the extension     <- the `cpython-NNN` tag in the recorder sibling's
#                          built .so filename
#   * the support       <- `requires-python` in the recorder's pyproject.toml
#     window               files, and PY_VERSIONS in its Justfile
#   * the pure floor    <- the pure recorder's own AST
#
# so a bump made in `.python-version` propagates everywhere and this guard keeps
# passing, while a version chosen anywhere else fails it.
#
# ## What it CHECKS but cannot make DERIVE
#
# `.python-version` propagates by being read. Nix reads it through the flake
# input; uv reads it natively, which is what makes `just dev` and the recorder's
# own `env.ps1` follow it without either knowing the file exists. Two things
# cannot read it, and (H) exists so that "the version is specified in one place"
# is not a claim that quietly holds for the Nix lane only:
#
#   * The Windows origin-DAP lanes (`.github/workflows/origin-dap-windows.yml`
#     and `origin-dap-windows-nightly.yml`, called from codetracer.yml) take
#     their Python from `uv venv --python 3.N` BEFORE the recorder is checked
#     out, so they carry a literal. (H1) compares it against the declaration.
#   * `codetracer/env.ps1` -- the native-Windows DIY environment -- provisions
#     no Python at all, so `ct record x.py` there falls through
#     `src/ct/trace/record.nim:52-78` to the developer's system interpreter,
#     unpinned. (H2) is a tripwire on that gap, not a fix for it; the gap is
#     recorded with an owner in nix/python.nix and in codetracer-specs.
#
# ## Running
#
#   bash scripts/test-python-version-alignment.sh     (or: just test-python-version-alignment)
#
# Environment overrides (used by ci/test/python-version-alignment-test.sh to
# drive this guard against synthetic trees carrying seeded defects):
#
#   CT_PYALIGN_ROOT         repo root to inspect       (default: this repo)
#   CT_PYALIGN_RECORDER     recorder sibling to inspect (default: ../codetracer-python-recorder)
#   CT_PYALIGN_NO_ENV=1     ignore the ambient CODETRACER_PYTHON_* exports and
#                           CT_DEV_SHELL
#
# Read from the environment, not an override:
#
#   CT_DEV_SHELL            set by nix/shells/ci-base.nix's hook. It says this
#                           run is inside the dev shell, so missing exports are
#                           a failure; see (C).
# =============================================================================
set -uo pipefail

REPO_ROOT="${CT_PYALIGN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
RECORDER_DIR="${CT_PYALIGN_RECORDER:-$REPO_ROOT/../codetracer-python-recorder}"

checks=0
failures=0
nas=0

pass() {
	checks=$((checks + 1))
	printf '    ok   %s\n' "$1"
}

fail() {
	checks=$((checks + 1))
	failures=$((failures + 1))
	printf '    FAIL %s\n' "$1"
	if [ -n "${2:-}" ]; then
		printf '%s\n' "$2" | sed 's/^/           /'
	fi
}

# Deliberately NOT called "skip". A skip reads as a pass at a glance; this
# prints its own line, is counted separately, and appears in the summary, so a
# run in which nothing could be checked cannot be mistaken for a clean one.
na() {
	nas=$((nas + 1))
	printf '    n/a  %s\n' "$1"
}

# ---------------------------------------------------------------------------
# (A) The declaration -- which lives in the OTHER repo
#
# codetracer-python-recorder produces the ABI-locked artefact, so it owns the
# version and declares it in its own `.python-version`. This repo reads that
# through the flake input and states nothing.
#
# Two independent ways to learn the declared version, and they are cross-
# checked against each other when both are available:
#
#   $CODETRACER_PYTHON_VERSION   what the FLAKE INPUT declares, exported by
#                                nix/shells/ci-base.nix. Authoritative for
#                                anything built here.
#   <recorder>/.python-version   what the SIBLING CHECKOUT declares. What `just
#                                dev` and `uv` in that checkout will actually
#                                produce.
#
# When they disagree, flake.lock pins a recorder revision that declares a
# different interpreter than the sibling you are developing against — which is
# a real and otherwise-silent way to get an ABI mismatch back.
# ---------------------------------------------------------------------------

PYTHON_NIX="$REPO_ROOT/nix/python.nix"
RECORDER_DECL="$RECORDER_DIR/.python-version"

env_version=""
in_dev_shell=""
if [ -z "${CT_PYALIGN_NO_ENV:-}" ]; then
	env_version="${CODETRACER_PYTHON_VERSION:-}"
	in_dev_shell="${CT_DEV_SHELL:-}"
fi

file_version=""
if [ -f "$RECORDER_DECL" ]; then
	# `head -n 1` and not `$(cat)`: the file carries a trailing newline (every
	# tool that writes it does) and may carry a comment line in future.
	file_version="$(head -n 1 "$RECORDER_DECL" | tr -d '[:space:]')"
fi

if [ -n "$env_version" ] && [ -n "$file_version" ]; then
	if [ "$env_version" = "$file_version" ]; then
		pass "(A1) the flake input and the recorder sibling declare the same version ($env_version)"
	else
		fail "(A1) the flake input and the recorder sibling declare the same version" \
			"the dev shell (via flake.lock's codetracer-python-recorder) says $env_version;
$RECORDER_DECL says $file_version.
flake.lock pins a recorder revision that declares a different interpreter than
the checkout you are developing against."
	fi
	PIN_VERSION="$env_version"
elif [ -n "$env_version" ]; then
	pass "(A1) declared version comes from the flake input: $env_version (no recorder sibling to cross-check)"
	PIN_VERSION="$env_version"
elif [ -n "$file_version" ]; then
	pass "(A1) declared version comes from $RECORDER_DECL: $file_version (\$CODETRACER_PYTHON_VERSION unset, so no flake-input cross-check)"
	PIN_VERSION="$file_version"
else
	# Deliberately a hard failure and not an `n/a`. Without the declaration
	# this guard has nothing to compare anything against, and an all-`n/a` run
	# that exits 0 is exactly the vacuous pass this file exists to prevent.
	fail "(A1) the declared Python version can be found" \
		"neither \$CODETRACER_PYTHON_VERSION (run this from the dev shell) nor
$RECORDER_DECL (check out the codetracer-python-recorder sibling) is available.
With neither, nothing below can be checked."
	printf '\n%d checks, %d n/a, %d failure(s)\n' "$checks" "$nas" "$failures"
	exit 1
fi

case "$PIN_VERSION" in
3.[0-9] | 3.[0-9][0-9]) ;;
*)
	fail "(A2) the declared version is a CPython minor version" \
		"got '$PIN_VERSION', expected something of the form 3.N"
	printf '\n%d checks, %d n/a, %d failure(s)\n' "$checks" "$nas" "$failures"
	exit 1
	;;
esac
PIN_NODOT="${PIN_VERSION#3.}"
PIN_ABI_TAG="cpython-3$PIN_NODOT"
pass "(A2) the declared version is a CPython minor version: $PIN_VERSION (ABI tag $PIN_ABI_TAG)"

# This repo must not have an opinion of its own. nix/python.nix is a FORWARDER:
# it reads `inputs."codetracer-python-recorder".lib.python` and states no
# version. A literal appearing there is the consumer asserting a version at the
# producer again, which is the inversion the whole change undoes.
if [ ! -f "$PYTHON_NIX" ]; then
	fail "(A3) nix/python.nix forwards the recorder's declaration" \
		"not found at $PYTHON_NIX"
else
	# `grep -o` over the whole file, not `grep -q` in a pipeline: this script
	# runs under `set -o pipefail`, and `grep -q` exits on its first match,
	# killing the producer with SIGPIPE so the pipeline reports 141 -- a
	# SUCCESSFUL match reading as a failure. Same trap
	# scripts/test-build-alignment.sh documents at its (J) check.
	own_opinion="$(grep -nE '\bpkgs\.python3[0-9]+\b|\bpython3[0-9]+Packages\b|\bpkgs\.python3Packages\b' "$PYTHON_NIX" |
		grep -vE '^[0-9]+:[[:space:]]*#' || true)"
	forwards="$(grep -cE 'codetracer-python-recorder"\]?\.lib\.python|inputs\."codetracer-python-recorder"' "$PYTHON_NIX" || true)"
	if [ -n "$own_opinion" ]; then
		fail "(A3) nix/python.nix forwards the recorder's declaration and states no version of its own" \
			"it names an interpreter directly:
$own_opinion"
	elif [ "$forwards" -eq 0 ]; then
		fail "(A3) nix/python.nix forwards the recorder's declaration" \
			'it does not read inputs."codetracer-python-recorder" at all'
	else
		pass "(A3) nix/python.nix forwards the recorder's declaration and states no version of its own"
	fi
fi

# ---------------------------------------------------------------------------
# (B) Nothing here may choose a version
#
# This is the check with teeth. The bug was not that some file had the wrong
# version -- it is that nine sites across four .nix files each had an opinion.
# Any versioned Python attribute in this repo's nix, and any `python3Packages`
# (which follows nixpkgs' default interpreter and is how 3.13 got onto the PATH
# in the first place), is a second opinion waiting to diverge. nix/python.nix
# is checked by (A3) above rather than exempted.
# ---------------------------------------------------------------------------

second_opinions=""
while IFS= read -r nixfile; do
	[ -n "$nixfile" ] || continue
	hits="$(grep -nE '\bpython3[0-9]+(Packages)?\b|\bpython3Packages\b' "$nixfile" |
		grep -vE '^[[:space:]]*[0-9]+:[[:space:]]*#' || true)"
	if [ -n "$hits" ]; then
		second_opinions="$second_opinions
${nixfile#"$REPO_ROOT/"}:
$hits"
	fi
done <<EOF
$(find "$REPO_ROOT/nix" -name '*.nix' -type f 2>/dev/null | sort)
$(ls "$REPO_ROOT"/flake.nix 2>/dev/null || true)
EOF

if [ -n "$second_opinions" ]; then
	fail "(B1) no .nix file in this repo chooses a Python version" \
		"a versioned python attribute (or python3Packages, which follows nixpkgs'
default interpreter) appears here. The version belongs to
codetracer-python-recorder's .python-version; read it through
nix/python.nix:$second_opinions"
else
	pass "(B1) no .nix file in this repo chooses a Python version"
fi

# The specific regression: a bare `python3` used to build the venv. It resolves
# from PATH, so it silently follows whatever interpreter a package happened to
# propagate. Named explicitly because it is the line the split entered through.
MAIN_NIX="$REPO_ROOT/nix/shells/main.nix"
if [ -f "$MAIN_NIX" ]; then
	# Comment lines are dropped first: this file's own prose explains what the
	# bare form was and why it went, and a guard that fires on the explanation
	# of the bug it guards against is a guard nobody can keep.
	bare="$(grep -nE '(^|[^/[:alnum:]_-])python3[[:space:]]+-m[[:space:]]+venv' "$MAIN_NIX" |
		grep -vE '^[0-9]+:[[:space:]]*#' || true)"
	if [ -n "$bare" ]; then
		fail "(B2) main.nix builds the venv from the declared interpreter, not from PATH" \
			"bare 'python3 -m venv' resolves from PATH:
$bare"
	else
		pass "(B2) main.nix builds the venv from the declared interpreter, not from PATH"
	fi
else
	fail "(B2) main.nix builds the venv from the declared interpreter, not from PATH" \
		"nix/shells/main.nix not found at $MAIN_NIX"
fi

# main.nix is not the only place a venv gets built. ci/test/
# python-recorder-smoke.sh builds two, and did so with the same bare `python3`,
# which meant the interpreter that lane tested was decided by package ordering
# in the dev shell rather than by anything written down. Same rule, same
# reason, applied to every shell script in the repo.
bare_sh=""
while IFS= read -r sh; do
	[ -n "$sh" ] || continue
	hits="$(grep -nE '(^|[^"$/[:alnum:]_}-])python3[[:space:]]+-m[[:space:]]+venv' "$sh" |
		grep -vE '^[0-9]+:[[:space:]]*#' || true)"
	if [ -n "$hits" ]; then
		bare_sh="$bare_sh
${sh#"$REPO_ROOT/"}:
$hits"
	fi
done <<EOF
$(find "$REPO_ROOT/ci" "$REPO_ROOT/scripts" -name '*.sh' -type f 2>/dev/null |
	grep -v 'test-python-version-alignment\|python-version-alignment-test' | sort)
EOF

if [ -n "$bare_sh" ]; then
	fail "(B3) no shell script builds a venv from a bare 'python3'" \
		"use \$CODETRACER_PYTHON_CMD (exported by nix/shells/ci-base.nix from the pin):$bare_sh"
else
	pass "(B3) no shell script builds a venv from a bare 'python3'"
fi

# ---------------------------------------------------------------------------
# (C) The dev shell's exports agree with the declaration
#
# ci-base.nix computes CODETRACER_PYTHON_VERSION / _ABI_TAG / _CMD from what
# the recorder's flake input declares. (A1) has already compared the version
# against the sibling checkout's `.python-version`; what is left to check here
# is that the DERIVED exports and the actual interpreters agree with it. Every
# consumer that reads these variables is believing them.
#
# With the exports gone, this section and (I) have nothing to read, which is
# also what a run outside the dev shell looks like. Those two runs must not get
# the same verdict, so the shell is identified by CT_DEV_SHELL, which the same
# hook exports independently of these variables: inside it a missing export
# fails (C1), (C2) or (C3); outside it the section is n/a. A shell that exports
# CODETRACER_PYTHON_VERSION without the marker, as the recorder's own dev shell
# does, is checked too.
# ---------------------------------------------------------------------------

if [ -n "${CT_PYALIGN_NO_ENV:-}" ]; then
	na "(C) dev-shell exports -- suppressed by CT_PYALIGN_NO_ENV"
elif [ -z "$env_version" ] && [ -z "$in_dev_shell" ]; then
	na "(C) dev-shell exports -- not inside the dev shell (CT_DEV_SHELL and CODETRACER_PYTHON_VERSION unset)"
else
	if [ -n "$env_version" ]; then
		pass "(C1) \$CODETRACER_PYTHON_VERSION is exported ($env_version)"
	else
		# shellcheck disable=SC2016 # literal variable name in the check label
		fail '(C1) $CODETRACER_PYTHON_VERSION is exported' \
			"CT_DEV_SHELL says this is the dev shell, but it does not export
CODETRACER_PYTHON_VERSION. nix/shells/ci-base.nix is what exports it."
	fi

	if [ "${CODETRACER_PYTHON_ABI_TAG:-}" = "$PIN_ABI_TAG" ]; then
		pass "(C2) \$CODETRACER_PYTHON_ABI_TAG (${CODETRACER_PYTHON_ABI_TAG:-<unset>}) is derived from the declared $PIN_VERSION"
	else
		# shellcheck disable=SC2016 # literal variable name in the check label
		fail '(C2) $CODETRACER_PYTHON_ABI_TAG is derived from the declared version' \
			"shell says ${CODETRACER_PYTHON_ABI_TAG:-<unset>}; the declared $PIN_VERSION gives $PIN_ABI_TAG"
	fi

	if [ -x "${CODETRACER_PYTHON_CMD:-}" ]; then
		cmd_v="$("$CODETRACER_PYTHON_CMD" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || true)"
		if [ "$cmd_v" = "$PIN_VERSION" ]; then
			pass "(C3) \$CODETRACER_PYTHON_CMD is Python $cmd_v"
		else
			# shellcheck disable=SC2016 # literal variable name in the check label
			fail '(C3) $CODETRACER_PYTHON_CMD is the declared interpreter' \
				"$CODETRACER_PYTHON_CMD is Python ${cmd_v:-<unreadable>}, declared is $PIN_VERSION"
		fi
	else
		# shellcheck disable=SC2016 # literal variable name in the check label
		fail '(C3) $CODETRACER_PYTHON_CMD is the declared interpreter' \
			"CODETRACER_PYTHON_CMD=${CODETRACER_PYTHON_CMD:-<unset>} is not executable"
	fi

	# The PATH check. This is the one that would have caught the original bug
	# at its source: `python3Packages.flake8` propagated a 3.13 interpreter and
	# it won the PATH search, ahead of the pinned 3.12 env. A future package
	# added to ci-base.nix can do exactly that again, and nothing else notices
	# until an extension refuses to load.
	#
	# The venv is prepended to PATH by main.nix and is itself built from the
	# pin, so whichever of the two comes first must report the pinned version.
	path_py="$(command -v python3 2>/dev/null || true)"
	if [ -n "$path_py" ]; then
		path_v="$("$path_py" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || true)"
		if [ "$path_v" = "$PIN_VERSION" ]; then
			pass "(C4) the first python3 on PATH is Python $path_v ($path_py)"
		else
			fail "(C4) the first python3 on PATH is the declared interpreter" \
				"$path_py is Python ${path_v:-<unreadable>}, declared is $PIN_VERSION
a package in nix/shells/ci-base.nix is propagating a different interpreter
ahead of the pinned one -- that is exactly how .python-recorder-venv came to
be built at the wrong minor version."
		fi
	else
		fail "(C4) the first python3 on PATH is the declared interpreter" \
			"no python3 on PATH inside the dev shell"
	fi
fi

# ---------------------------------------------------------------------------
# (D) The venv
# ---------------------------------------------------------------------------

RECORDER_VENV="$REPO_ROOT/.python-recorder-venv"

if [ -e "$RECORDER_VENV/.broken" ]; then
	fail "(D0) the dev shell reported no problem setting up .python-recorder-venv" \
		"$RECORDER_VENV/.broken says:
$(cat "$RECORDER_VENV/.broken" 2>/dev/null)"
elif [ -d "$RECORDER_VENV" ]; then
	pass "(D0) the dev shell reported no problem setting up .python-recorder-venv"
else
	na "(D0) .python-recorder-venv health -- venv not created (dev shell not entered here)"
fi

if [ -x "$RECORDER_VENV/bin/python" ]; then
	venv_v="$("$RECORDER_VENV/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || true)"
	if [ "$venv_v" = "$PIN_VERSION" ]; then
		pass "(D1) .python-recorder-venv is Python $venv_v"
	else
		fail "(D1) .python-recorder-venv is the declared interpreter" \
			"venv is Python ${venv_v:-<unreadable>}, .python-version declares $PIN_VERSION"
	fi

	# What `src/ct/trace/record.nim` actually demands of
	# CODETRACER_PYTHON_INTERPRETER before it will record anything.
	if "$RECORDER_VENV/bin/python" -c 'import codetracer_python_recorder' 2>/dev/null; then
		pass "(D2) .python-recorder-venv can import codetracer_python_recorder"
	else
		fail "(D2) .python-recorder-venv can import codetracer_python_recorder" \
			"this is the exact import 'ct record <file>.py' checks before recording;
without it the launcher<->recorder E2E edge fails at scenario 1."
	fi
else
	na "(D1/D2) .python-recorder-venv interpreter -- venv not created (dev shell not entered here)"
fi

if [ -n "${CT_PYALIGN_NO_ENV:-}" ] || [ -z "${CODETRACER_PYTHON_INTERPRETER:-}" ]; then
	# shellcheck disable=SC2016 # literal variable name in the check label
	na '(D3) $CODETRACER_PYTHON_INTERPRETER -- unset'
else
	interp_v="$("$CODETRACER_PYTHON_INTERPRETER" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || true)"
	if [ "$interp_v" = "$PIN_VERSION" ]; then
		pass "(D3) \$CODETRACER_PYTHON_INTERPRETER is Python $interp_v"
	else
		# shellcheck disable=SC2016 # literal variable name in the check label
		fail '(D3) $CODETRACER_PYTHON_INTERPRETER is the declared interpreter' \
			"$CODETRACER_PYTHON_INTERPRETER is Python ${interp_v:-<unreadable>}, declared is $PIN_VERSION"
	fi
fi

# ---------------------------------------------------------------------------
# (E) The compiled extension -- the ABI edge itself
# ---------------------------------------------------------------------------

if [ ! -d "$RECORDER_DIR" ]; then
	na "(E) compiled extension -- codetracer-python-recorder sibling absent at $RECORDER_DIR"
else
	sos="$(find "$RECORDER_DIR" -name 'codetracer_python_recorder.cpython-*.so' \
		-not -path '*/target/*' 2>/dev/null | sort || true)"
	if [ -z "$sos" ]; then
		na "(E) compiled extension -- the recorder sibling has not been built (no cpython-*.so)"
	else
		bad=""
		while IFS= read -r so; do
			[ -n "$so" ] || continue
			tag="$(basename "$so" | sed -E 's/^codetracer_python_recorder\.(cpython-[0-9]+)-.*/\1/')"
			if [ "$tag" != "$PIN_ABI_TAG" ]; then
				bad="$bad
  $tag  $so"
			fi
		done <<EOF
$sos
EOF
		if [ -n "$bad" ]; then
			fail "(E1) every built codetracer_python_recorder extension carries the declared ABI tag ($PIN_ABI_TAG)" \
				"a CPython extension only loads into the minor version it was compiled
for. These do not match the pin:$bad"
		else
			pass "(E1) every built codetracer_python_recorder extension carries the declared ABI tag ($PIN_ABI_TAG)"
		fi

		# Stated separately from (D1)+(E1) on purpose: this is THE failing edge.
		# Both sides are read from artifacts, so it stays true if the pin moves
		# and both sides move with it.
		if [ -x "$RECORDER_VENV/bin/python" ]; then
			venv_tag="cpython-$("$RECORDER_VENV/bin/python" -c 'import sys; print("%d%d" % sys.version_info[:2])' 2>/dev/null || echo '?')"
			first_so_tag="$(basename "$(printf '%s\n' "$sos" | head -n 1)" |
				sed -E 's/^codetracer_python_recorder\.(cpython-[0-9]+)-.*/\1/')"
			if [ "$venv_tag" = "$first_so_tag" ]; then
				pass "(E2) the venv interpreter and the compiled extension agree ($venv_tag)"
			else
				fail "(E2) the venv interpreter and the compiled extension agree" \
					"venv wants $venv_tag, the built extension is $first_so_tag --
this is an ABI split; no PATH or environment wiring can bridge it."
			fi
		else
			na "(E2) venv/extension ABI agreement -- venv not created"
		fi
	fi
fi

# ---------------------------------------------------------------------------
# (F) requires-python must admit the pin
#
# `requires-python` is a claim about which interpreters a distribution
# supports. For an ABI-locked compiled extension it is not a preference, it is
# a fact, and a window that does not contain the interpreter the whole
# workspace is pinned to is a lie that `pip`/`uv` will act on.
# ---------------------------------------------------------------------------

# Compare two "3.N" strings numerically. Pure shell, no sort -V (whose
# behaviour on 3.9 vs 3.10 differs between coreutils versions).
ver_ge() { # ver_ge A B  -> A >= B
	[ "${1#3.}" -ge "${2#3.}" ]
}
ver_lt() { # ver_lt A B  -> A <  B
	[ "${1#3.}" -lt "${2#3.}" ]
}

check_requires_python() { # <label> <pyproject> <must-admit-pin: yes|no>
	local label="$1" toml="$2" must_admit="$3"
	if [ ! -f "$toml" ]; then
		na "(F) $label -- $toml not found"
		return
	fi
	local spec
	spec="$(grep -m1 -E '^[[:space:]]*requires-python[[:space:]]*=' "$toml" |
		sed -E 's/.*=[[:space:]]*"([^"]*)".*/\1/' || true)"
	if [ -z "$spec" ]; then
		fail "(F) $label declares requires-python" "no requires-python in $toml"
		return
	fi

	local lower upper ok reason
	lower="$(printf '%s' "$spec" | grep -oE '>=[[:space:]]*3\.[0-9]+' | sed -E 's/>=[[:space:]]*//' || true)"
	upper="$(printf '%s' "$spec" | grep -oE '<[[:space:]]*3\.[0-9]+' | sed -E 's/<[[:space:]]*//' || true)"

	ok=1
	reason=""
	if [ -n "$lower" ] && ! ver_ge "$PIN_VERSION" "$lower"; then
		ok=0
		reason="pin $PIN_VERSION is below the declared lower bound >=$lower"
	fi
	if [ -n "$upper" ] && ! ver_lt "$PIN_VERSION" "$upper"; then
		ok=0
		reason="pin $PIN_VERSION is not below the declared upper bound <$upper"
	fi

	if [ "$must_admit" = "yes" ] && [ "$ok" -eq 0 ]; then
		fail "(F) $label: requires-python '$spec' admits the declared $PIN_VERSION" "$reason"
		return
	fi
	if [ "$must_admit" = "yes" ]; then
		pass "(F) $label: requires-python '$spec' admits the declared $PIN_VERSION"
	fi

	# An ABI-locked compiled extension cannot honestly declare an open-ended
	# lower bound: it does not run on any interpreter older than the one it was
	# built for, and `>=3.8` invites pip to install it into a 3.8 environment
	# where the import fails. Require BOTH bounds, and require the window to be
	# narrow enough to be a real claim rather than a wish.
	if [ "$must_admit" = "yes" ]; then
		if [ -n "$lower" ] && [ -n "$upper" ]; then
			pass "(F) $label: requires-python is bounded on both sides ('$spec')"
		else
			fail "(F) $label: requires-python is bounded on both sides" \
				"'$spec' -- an ABI-locked compiled extension supports a closed range of
interpreter minor versions; an open bound is not true of it."
		fi
	fi
}

check_requires_python "codetracer-python-recorder (compiled)" \
	"$RECORDER_DIR/codetracer-python-recorder/pyproject.toml" yes
check_requires_python "codetracer-python-recorder workspace root" \
	"$RECORDER_DIR/pyproject.toml" yes

# ---------------------------------------------------------------------------
# (G) The pure-Python recorder's floor must be true of its own source
#
# codetracer-pure-python-recorder has no compiled part, so it is NOT ABI-locked
# and (F)'s closed-window rule does not apply to it -- it legitimately supports
# more interpreters than the workspace as a whole. But it claimed ">=3.8" while
# src/trace.py:238 reads
#
#     def main(argv: List[str] | None = None) -> None:
#
# a PEP 604 union over a typing generic in a module with no
# `from __future__ import annotations`. Annotations on a `def` are evaluated at
# definition time and `_GenericAlias.__or__` arrived in 3.10, so on 3.8 and 3.9
# the module does not import at all:
#
#     Python 3.9.20  -> TypeError: unsupported operand type(s) for |:
#                       '_GenericAlias' and 'NoneType'
#     Python 3.10.15 -> ok
#
# The floor is therefore DERIVED from the source rather than asserted: the AST
# is parsed for a union operator inside an annotation, and if one is found in a
# module without the __future__ import, the declared lower bound must be at
# least 3.10. Nothing here has to be updated when the source changes -- adding
# such an annotation to a module raises the required floor automatically, and
# removing every one of them lowers it again.
# ---------------------------------------------------------------------------

PURE_DIR="$RECORDER_DIR/codetracer-pure-python-recorder"
pure_toml="$PURE_DIR/pyproject.toml"
pure_probe="${CODETRACER_PYTHON_CMD:-$(command -v python3 || true)}"

if [ ! -f "$pure_toml" ]; then
	na "(G) pure recorder floor -- $pure_toml not found"
elif [ ! -x "$pure_probe" ]; then
	na "(G) pure recorder floor -- no python3 available to parse the source with"
else
	pep604_files="$(
		"$pure_probe" - "$PURE_DIR" <<'PY' 2>/dev/null || true
import ast, pathlib, sys

root = pathlib.Path(sys.argv[1])
hits = []
for path in sorted(root.rglob("*.py")):
    try:
        tree = ast.parse(path.read_text(encoding="utf-8"))
    except (SyntaxError, UnicodeDecodeError):
        continue
    # PEP 563: with this import, annotations are strings and are never
    # evaluated, so a union in one costs nothing at runtime.
    if any(
        isinstance(n, ast.ImportFrom)
        and n.module == "__future__"
        and any(a.name == "annotations" for a in n.names)
        for n in ast.walk(tree)
    ):
        continue
    for node in ast.walk(tree):
        anns = []
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            anns = [a.annotation for a in node.args.args if a.annotation]
            anns += [a.annotation for a in node.args.kwonlyargs if a.annotation]
            if node.returns:
                anns.append(node.returns)
        elif isinstance(node, ast.AnnAssign) and node.annotation:
            anns = [node.annotation]
        for ann in anns:
            for sub in ast.walk(ann):
                if isinstance(sub, ast.BinOp) and isinstance(sub.op, ast.BitOr):
                    hits.append("%s:%d" % (path, getattr(node, "lineno", 0)))
                    break
print("\n".join(sorted(set(hits))))
PY
	)"

	pure_spec="$(grep -m1 -E '^[[:space:]]*requires-python[[:space:]]*=' "$pure_toml" |
		sed -E 's/.*=[[:space:]]*"([^"]*)".*/\1/' || true)"
	pure_lower="$(printf '%s' "$pure_spec" | grep -oE '>=[[:space:]]*3\.[0-9]+' | sed -E 's/>=[[:space:]]*//' || true)"

	if [ -z "$pep604_files" ]; then
		pass "(G) pure recorder: no evaluated PEP 604 annotation, so its floor is unconstrained by this rule ('$pure_spec')"
	elif [ -z "$pure_lower" ]; then
		fail "(G) pure recorder: requires-python declares a lower bound" \
			"'$pure_spec' has none, but the source uses PEP 604 unions in evaluated annotations:
$pep604_files"
	elif ver_ge "$pure_lower" "3.10"; then
		pass "(G) pure recorder: floor >=$pure_lower covers its evaluated PEP 604 annotations"
	else
		fail "(G) pure recorder: floor >=$pure_lower covers its evaluated PEP 604 annotations" \
			"PEP 604 unions in annotations are evaluated at def time and require 3.10+.
On 3.9 the module raises TypeError on import. Found at:
$pep604_files"
	fi
fi

# ---------------------------------------------------------------------------
# (H) The lanes the declaration cannot REACH, only be compared against
#
# `.python-version` propagates by being read: nix reads it through the flake
# input, uv reads it natively (so `just dev` and, through `.venv/pyvenv.cfg`,
# the recorder's own env.ps1 follow it without knowing it exists). Two places
# in this repo cannot read it, and saying "the version is specified in one
# place" without saying so would make the claim true of the Nix lane and false
# of the product -- the same class of defect as the one being fixed.
#
#   H1  The Windows origin-DAP lanes' interpreter request. Their Python step
#       runs BEFORE the recorder is checked out, so it has no file to read. The
#       literal is therefore CHECKED here rather than derived, and this is the
#       check. The block after this one says what it reads.
#   H2  codetracer/env.ps1 -- the native-Windows DIY environment. It provisions
#       no Python at all today, so `ct record x.py` there falls through
#       src/ct/trace/record.nim:52-78 to the developer's system interpreter,
#       unpinned. That is a gap, not a drift, and closing it is separate work.
#       What this check does is make the gap noisy the moment someone starts
#       closing it without wiring it to the declaration.
#   H3  the recorder's own multi-version support matrix must contain the
#       declared version, or the version we build against is one nobody tests.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# (H1) in detail: what it reads, and why "found nothing" is a failure.
#
# The subject is every workflow that holds a Windows origin-DAP lane: each
# .github/workflows/origin-dap-windows* file (the lanes have lived there since
# 5bfdeb5ae split them out of codetracer.yml), and codetracer.yml, which calls
# them and held them inline before. Each file is read whole, minus its comment
# lines, so a choice in any job of codetracer.yml is compared too, as it always
# was; none exists outside these lanes today. They are read as files, and not
# through ci/lib/inline-codetracer-workflow.py, so that a failure can name the
# file and line to edit, and a lane workflow is read even if nothing calls it.
#
# A version choice there takes one of two forms, matched by their syntax
# rather than by their words. Each lane also SAYS its version, in a step name,
# a comment and an error message, and a pattern that read those would stay
# green after the command itself drifted.
#
#   * setup-python's `python-version:` key, the form the lanes used until
#     4645a0440 took their Python from uv;
#   * the interpreter request of `uv venv` (`--python 3.N`, `--python=3.N` or
#     `-p 3.N`), the form they use now:
#       & $uv venv --seed --python 3.12 --python-preference only-managed $venv
#
# A choice that is not a 3.N or 3.N.M literal -- no request at all, which lets
# uv pick, a variable, `3.x` -- is a version chosen where nothing can compare
# it, and fails.
#
# From 4645a0440 until this block was written, H1 read only codetracer.yml's
# setup-python literals. It found none, printed n/a and exited 0 over lanes
# that could have drifted to any version. So now:
#
#   * while the lanes exist -- an origin-dap-windows* workflow, or a job of
#     that id in codetracer.yml, which keeps a stub of every id wherever its
#     body lives -- finding no choice at all FAILS;
#   * every lane workflow that uses Python must make a choice of its own that
#     this check can read, so one lane's literal cannot stand in for another
#     lane's: one site of two found is not the set compared;
#   * only a tree with neither such a workflow nor such a job is n/a.
# ---------------------------------------------------------------------------

WORKFLOWS_DIR="$REPO_ROOT/.github/workflows"
CALLER_WORKFLOW="$WORKFLOWS_DIR/codetracer.yml"

# setup-python's key, at the start of a YAML line (or a `- ` list item).
H1_SETUP_PYTHON_RE='^[[:space:]]*(-[[:space:]]+)?python-version:'
# A `venv` subcommand of uv in command position: at the start of a line (after
# a YAML `- ` and `run:`), or after an operator that starts a command in sh or
# PowerShell (& ; | ( {). The executable may be uv, uv.exe, $uv, ${UV} or a
# quoted path ending in one of them. A message such as
# `throw "uv could not create a ... venv"` has its `uv` after a quote, which is
# not a command position, so it is not read.
H1_UV_VENV_RE="(^[[:space:]]*(-[[:space:]]+)?(run:[[:space:]]+)?|[&;|({][[:space:]]*)[\"']?([^[:space:]\"']*[^[:alnum:][:space:]_.-])?[Uu][Vv](\\.[Ee][Xx][Ee])?[\"'}]?[[:space:]]+venv([[:space:]]|\$)"

# h1_minor <literal>: 3.N for a 3.N or 3.N.M literal, quoted or not; nothing
# for anything else. The ABI follows the minor version, so a request for a
# patch release of the declared minor agrees with it.
h1_minor() {
	local v="$1" dq='"' sq="'"
	v="${v#"$dq"}"
	v="${v%"$dq"}"
	v="${v#"$sq"}"
	v="${v%"$sq"}"
	if [[ $v =~ ^(3\.[0-9]+)(\.[0-9]+)?$ ]]; then
		printf '%s' "${BASH_REMATCH[1]}"
	fi
}

# h1_uv_request <command line>: the interpreter a `uv venv` line requests,
# as written after `venv` (--python X, --python=X or -p X); nothing when it
# requests none.
h1_uv_request() {
	local -a words
	local i after_venv=0
	read -r -a words <<<"$1"
	for ((i = 0; i < ${#words[@]}; i++)); do
		if [ "$after_venv" -eq 0 ]; then
			[ "${words[i]}" = venv ] && after_venv=1
			continue
		fi
		case "${words[i]}" in
		--python=*)
			printf '%s' "${words[i]#--python=}"
			return
			;;
		--python | -p)
			printf '%s' "${words[i + 1]:-}"
			return
			;;
		esac
	done
}

# h1_scan <workflow>: one line per version choice in <workflow>, comment lines
# aside, as `<line>|<minor version, or nothing when it is not a literal>|<text>`.
h1_scan() {
	local wf="$1" hit text value
	while IFS= read -r hit; do
		[ -n "$hit" ] || continue
		text="${hit#*:}"
		# The key's value, with a trailing comment and spaces dropped.
		value="$(printf '%s\n' "$text" |
			sed -E 's/^[^:]*python-version:[[:space:]]*//; s/[[:space:]]+#.*$//; s/[[:space:]]+$//')"
		printf '%s|%s|%s\n' "${hit%%:*}" "$(h1_minor "$value")" "$text"
	done <<EOF
$(grep -nE "$H1_SETUP_PYTHON_RE" "$wf" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
EOF
	while IFS= read -r hit; do
		[ -n "$hit" ] || continue
		text="${hit#*:}"
		printf '%s|%s|%s\n' "${hit%%:*}" "$(h1_minor "$(h1_uv_request "$text")")" "$text"
	done <<EOF
$(grep -nE "$H1_UV_VENV_RE" "$wf" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
EOF
}

h1_subject=()
h1_lanes_exist=0
if [ -f "$CALLER_WORKFLOW" ]; then
	h1_subject+=("$CALLER_WORKFLOW")
	# `grep -q` on a file, not at the end of a pipeline: see (A3).
	if grep -qE '^  origin-dap-windows[A-Za-z0-9_-]*:[[:space:]]*(#.*)?$' "$CALLER_WORKFLOW"; then
		h1_lanes_exist=1
	fi
fi
# Both extensions: GitHub reads both, and a lane renamed to .yaml must not
# leave the subject.
for wf in "$WORKFLOWS_DIR"/origin-dap-windows*.yml "$WORKFLOWS_DIR"/origin-dap-windows*.yaml; do
	[ -f "$wf" ] || continue
	h1_subject+=("$wf")
	h1_lanes_exist=1
done

h1_count=0
h1_agree=""
h1_bad=""
h1_opaque=""
h1_blind=""
# `${a[@]+...}`: an empty array is "unbound" to `set -u` before bash 4.4.
for wf in ${h1_subject[@]+"${h1_subject[@]}"}; do
	rel="${wf#"$REPO_ROOT/"}"
	wf_sites=0
	while IFS='|' read -r lineno minor text; do
		[ -n "$lineno" ] || continue
		wf_sites=$((wf_sites + 1))
		h1_count=$((h1_count + 1))
		text="${text#"${text%%[![:space:]]*}"}"
		if [ -z "$minor" ]; then
			h1_opaque="$h1_opaque
  $rel:$lineno: $text"
		elif [ "$minor" = "$PIN_VERSION" ]; then
			h1_agree="${h1_agree:+$h1_agree, }$rel:$lineno"
		else
			h1_bad="$h1_bad
  $rel:$lineno: $text"
		fi
	done <<EOF
$(h1_scan "$wf")
EOF
	# A lane workflow that uses Python yet makes no choice this check can read
	# gets its interpreter some other way (the `py` launcher, a runner's
	# preinstalled one), unseen. `grep -c` and not `grep -q` after the pipe:
	# see (A3). The caller is exempt; most of its jobs are not these lanes.
	if [ "$wf_sites" -eq 0 ] && [ "$wf" != "$CALLER_WORKFLOW" ]; then
		uses_python="$(grep -vE '^[[:space:]]*#' "$wf" | grep -ciE 'python' || true)"
		if [ "${uses_python:-0}" -gt 0 ]; then
			h1_blind="$h1_blind
  $rel"
		fi
	fi
done

if [ -n "$h1_bad" ]; then
	fail "(H1) the Windows lanes' Python version literals equal the declared $PIN_VERSION" \
		"setup-python and uv run before the recorder is checked out in these jobs, so
neither can read .python-version; they are compared with it instead -- and these
disagree:$h1_bad"
fi
if [ -n "$h1_opaque" ]; then
	fail "(H1) every Python version choice in the Windows lanes is a literal this check can compare" \
		"these request no version (uv then picks one itself) or request one that is not
a 3.N or 3.N.M literal, so nothing can compare it with the declared $PIN_VERSION:$h1_opaque"
fi
if [ "$h1_count" -eq 0 ]; then
	if [ "$h1_lanes_exist" -eq 1 ]; then
		fail "(H1) the Windows origin-DAP lanes' Python version choice is found and compared" \
			"the lanes exist (an origin-dap-windows workflow or job), but no
setup-python 'python-version:' key and no 'uv venv --python 3.N' was found in:
$(printf '  %s\n' "${h1_subject[@]#"$REPO_ROOT/"}")
If they now choose their Python another way, teach (H1) that form. Until it
does, nothing compares their Python with the declared $PIN_VERSION."
	else
		na "(H1) Windows origin-DAP Python version -- no origin-dap-windows workflow or job in this tree"
	fi
elif [ -n "$h1_blind" ]; then
	fail "(H1) every Windows origin-DAP workflow that uses Python makes a version choice this check can read" \
		"these use Python, but carry no setup-python 'python-version:' key and no
'uv venv --python 3.N', so where their interpreter comes from is compared with
nothing:$h1_blind"
elif [ -z "$h1_bad$h1_opaque" ]; then
	pass "(H1) all $h1_count Python version choice(s) in the Windows origin-DAP workflows equal the declared $PIN_VERSION ($h1_agree)"
fi

ENV_PS1="$REPO_ROOT/env.ps1"
if [ ! -f "$ENV_PS1" ]; then
	na "(H2) native-Windows DIY Python provisioning -- env.ps1 not found"
else
	ps_python="$(grep -icE 'python' "$ENV_PS1" || true)"
	if [ "$ps_python" -eq 0 ]; then
		pass "(H2) env.ps1 still provisions no Python, so the DIY-Windows gap is where it is recorded (see nix/python.nix)"
	else
		ps_derived="$(grep -cE 'CODETRACER_PYTHON_(VERSION|CMD|ABI_TAG)|\.python-version' "$ENV_PS1" || true)"
		if [ "$ps_derived" -gt 0 ]; then
			pass "(H2) env.ps1 provisions Python and derives the version from the declaration"
		else
			fail "(H2) env.ps1 provisions Python and derives the version from the declaration" \
				"env.ps1 has $ps_python reference(s) to Python but names neither
codetracer-python-recorder's .python-version nor CODETRACER_PYTHON_VERSION /
_CMD / _ABI_TAG. The native-Windows DIY lane had NO Python provisioning when
this guard was written, and that gap is recorded in nix/python.nix. Starting
to close it means deriving the version, not choosing one here."
		fi
	fi
fi

RECORDER_JUSTFILE="$RECORDER_DIR/Justfile"
if [ ! -f "$RECORDER_JUSTFILE" ]; then
	na "(H3) the recorder's support matrix contains the declared version -- $RECORDER_JUSTFILE not found"
else
	matrix="$(grep -m1 -E '^[[:space:]]*PY_VERSIONS[[:space:]]*:=' "$RECORDER_JUSTFILE" |
		sed -E 's/.*:=[[:space:]]*"([^"]*)".*/\1/' || true)"
	if [ -z "$matrix" ]; then
		fail "(H3) the recorder declares a multi-version support matrix" \
			"no PY_VERSIONS in $RECORDER_JUSTFILE"
	else
		# Membership by `case`, not `grep -q` in a pipeline: `set -o pipefail`
		# plus `grep -q`'s early exit gives the producer SIGPIPE and the
		# pipeline 141, so a SUCCESSFUL match reads as a failure.
		case " $matrix " in
		*" $PIN_VERSION "*)
			pass "(H3) the recorder's support matrix ($matrix) contains the declared $PIN_VERSION"
			;;
		*)
			fail "(H3) the recorder's support matrix contains the declared version" \
				"PY_VERSIONS is '$matrix' but .python-version declares $PIN_VERSION --
the version everything is built against is one nothing tests."
			;;
		esac
	fi
fi

# ---------------------------------------------------------------------------
# (I) Under the venv, `python3` is the interpreter that carries the recorder
#
# (C4) compares VERSIONS, so it cannot see this one: flake8's propagated bare
# interpreter is the SAME 3.12 as the pinned env, only without the recorder.
# Sitting ahead of the env on PATH it passed (C4) and then failed every
# `ct record x.py` the venv does not cover, because src/ct/trace/record.nim falls
# back to `python3` from PATH when CODETRACER_PYTHON_INTERPRETER is unset:
#
#     cannot import codetracer_python_recorder: ModuleNotFoundError
#
# The venv is taken off PATH for this check because it hides the defect. main.nix
# adds it only when it could be built, and devShells.ci never adds it, so what
# is underneath is what those shells actually run.
#
# An import that succeeds does not by itself mean the interpreter carries the
# recorder, because of PYTHONPATH. Every interpreter's nixpkgs setup hook defines
# a function of the same name, `addPythonPath`, and the one sourced last replaces
# the others. The dev shells hold only the pinned Python's hook (see (J)), so
# every package's 3.12 site-packages, the env's included, lands on PYTHONPATH
# and the bare interpreter imports the recorder through it. When
# devShells.default still held the 3.13 that pre-commit brings, that hook won,
# PYTHONPATH there was all 3.13 and the bare interpreter could not. Hence two
# probes, both run from / because `python -c` also searches the current
# directory:
#
#   (I2) with the ambient PYTHONPATH, which is what `ct record` passes on;
#   (I3) without it, which is what the interpreter itself provides. (I2) alone
#        stays green for the bare interpreter in devShells.ci, and for any
#        shell whose PYTHONPATH happens to name a recorder.
# ---------------------------------------------------------------------------

if [ -n "${CT_PYALIGN_NO_ENV:-}" ]; then
	na "(I) python3 under the venv -- suppressed by CT_PYALIGN_NO_ENV"
elif [ ! -x "${CODETRACER_PYTHON_CMD:-}" ]; then
	# Inside the dev shell a missing or non-executable value is already a (C3)
	# failure, whether or not CODETRACER_PYTHON_VERSION is set.
	na "(I) python3 under the venv -- CODETRACER_PYTHON_CMD=${CODETRACER_PYTHON_CMD:-<unset>} is not executable"
else
	path_without_venv=""
	IFS=: read -r -a path_entries <<<"$PATH"
	for path_entry in "${path_entries[@]}"; do
		case "${path_entry%/}" in
		"$RECORDER_VENV/bin") ;;
		*) path_without_venv="${path_without_venv:+$path_without_venv:}$path_entry" ;;
		esac
	done
	under_venv_py="$(
		PATH="$path_without_venv"
		command -v python3 2>/dev/null || true
	)"
	if [ "$under_venv_py" = "$CODETRACER_PYTHON_CMD" ]; then
		pass "(I1) under the venv, the first python3 on PATH is \$CODETRACER_PYTHON_CMD ($under_venv_py)"
	else
		# shellcheck disable=SC2016 # literal variable name in the check label
		fail '(I1) under the venv, the first python3 on PATH is $CODETRACER_PYTHON_CMD' \
			"first is ${under_venv_py:-<none>}, expected $CODETRACER_PYTHON_CMD
a package listed ahead of pythonWithRecorder in nix/shells/ci-base.nix is
propagating an interpreter that wins the PATH search."
	fi
	if [ -n "$under_venv_py" ] && (cd / && "$under_venv_py" -c 'import codetracer_python_recorder') 2>/dev/null; then
		pass "(I2) under the venv, the first python3 on PATH can import codetracer_python_recorder"
	else
		fail "(I2) under the venv, the first python3 on PATH can import codetracer_python_recorder" \
			"${under_venv_py:-<none>} cannot, so 'ct record <file>.py' refuses to record
wherever CODETRACER_PYTHON_INTERPRETER is unset."
	fi
	if [ -n "$under_venv_py" ] && (cd / && env -u PYTHONPATH "$under_venv_py" -c 'import codetracer_python_recorder') 2>/dev/null; then
		pass "(I3) under the venv, the first python3 on PATH carries codetracer_python_recorder itself, without PYTHONPATH"
	else
		fail "(I3) under the venv, the first python3 on PATH carries codetracer_python_recorder itself, without PYTHONPATH" \
			"${under_venv_py:-<none>} cannot import it once PYTHONPATH is removed, so it records
only for as long as this shell's PYTHONPATH happens to name a recorder."
	fi
fi

# ---------------------------------------------------------------------------
# (J) PYTHONPATH names no site-packages of another minor version
#
# PYTHONPATH is searched ahead of the interpreter's own site-packages, so every
# entry on it is imported by the pinned interpreter and by the venv built from
# it. An entry built for another minor version is the ABI split again, one
# import at a time: a pure-Python package happens to load, a compiled one fails
# or misbehaves.
#
# devShells.default carried 25 entries for 3.13 and none for 3.12, and the
# pinned interpreter's `import pytest` loaded the 3.13 copy. Each interpreter's
# nixpkgs setup hook defines `addPythonPath`, the one sourced last replaces the
# others, and that one adds `lib/python3.N/site-packages` of ITS version for
# every input; pre-commit and the other 3.13 applications in that shell won the
# race. ../nix/python.nix's `binariesOnly` is how the shells put such
# applications on PATH without their hooks.
#
# Entries that name no `lib/python3.N` directory (a source checkout, the
# recorder sibling) are not built for any version and are not judged here.
# ---------------------------------------------------------------------------

if [ -n "${CT_PYALIGN_NO_ENV:-}" ]; then
	na "(J) PYTHONPATH -- suppressed by CT_PYALIGN_NO_ENV"
elif [ -z "$env_version" ] && [ -z "$in_dev_shell" ]; then
	na "(J) PYTHONPATH -- not inside the dev shell (CT_DEV_SHELL and CODETRACER_PYTHON_VERSION unset)"
else
	foreign_entries=""
	foreign_count=0
	pin_count=0
	IFS=: read -r -a pythonpath_entries <<<"${PYTHONPATH:-}"
	for pythonpath_entry in "${pythonpath_entries[@]}"; do
		entry_version="$(printf '%s\n' "$pythonpath_entry" | sed -nE 's#.*/lib/python(3\.[0-9]+)/.*#\1#p; s#.*/lib/python(3\.[0-9]+)$#\1#p' | head -n 1)"
		if [ -z "$entry_version" ]; then
			continue
		elif [ "$entry_version" = "$PIN_VERSION" ]; then
			pin_count=$((pin_count + 1))
		else
			foreign_count=$((foreign_count + 1))
			foreign_entries="$foreign_entries
$pythonpath_entry"
		fi
	done
	if [ "$foreign_count" -eq 0 ]; then
		pass "(J1) PYTHONPATH names no site-packages of another minor version ($pin_count for $PIN_VERSION)"
	else
		fail "(J1) PYTHONPATH names no site-packages of another minor version" \
			"$foreign_count entr$([ "$foreign_count" -eq 1 ] && echo y || echo ies) built for another version than the declared $PIN_VERSION ($pin_count for $PIN_VERSION):${foreign_entries}
the pinned interpreter imports these ahead of its own site-packages. A package
in the shell carries another interpreter's setup hook; put it on PATH with
nix/python.nix's binariesOnly."
	fi
fi

# ---------------------------------------------------------------------------

printf '\n%d checks, %d n/a, %d failure(s)\n' "$checks" "$nas" "$failures"
if [ "$failures" -ne 0 ]; then
	exit 1
fi
