#!/usr/bin/env bash
# =============================================================================
# Unified sibling repo detection for CodeTracer workspaces.
#
# Detects sibling repos checked out alongside the main codetracer repo (in a
# workspace layout) and exports CODETRACER_*_PATH environment variables for
# each detected sibling. Also derives backward-compatible CODETRACER_*_PRESENT=1
# variables from the _PATH vars.
#
# Usage:
#   source scripts/detect-siblings.sh [ROOT_DIR]
#
# Arguments:
#   ROOT_DIR  (optional) — absolute path to the codetracer repo root.
#             Defaults to $CODETRACER_REPO_ROOT_PATH, then falls back to
#             `git rev-parse --show-toplevel`.
#
# Environment:
#   DETECT_SIBLINGS_QUIET=1  — suppress summary output to stderr.
#
# Scope, and its counterpart:
#   This script is ADVISORY and covers the RUNTIME siblings — the recorders
#   (`ct-mcr`, ruby/js/php/BEAM/blockchain), `nargo`, `ct-native-replay`, the
#   trace-format FFI libraries. Their absence makes tests skip or `ct record`
#   fail at run time, so a missing one is a warning, never an error, and the
#   build scripts do not call this script at all.
#
#   The BUILD-TIME siblings — the source trees `nim --path` / cargo `path =` /
#   `build.rs` resolve by relative path, without which nothing compiles — are
#   a disjoint concern handled by `scripts/require-siblings.sh`, which
#   `build-once.sh` runs before any build step and which HARD-FAILS. Keep a
#   repo in whichever list matches what is needed from it; a repo can appear
#   in both (codetracer-native-recorder does) for different reasons.
#
# See: codetracer-specs/Working-with-the-CodeTracer-Repos.md
# =============================================================================

# Resolve the codetracer repo root directory.
_CT_ROOT_DIR="${1:-${CODETRACER_REPO_ROOT_PATH:-}}"
if [ -z "$_CT_ROOT_DIR" ]; then
	_CT_ROOT_DIR="$(git rev-parse --show-toplevel 2>/dev/null)" || true
fi
if [ -z "$_CT_ROOT_DIR" ]; then
	echo "detect-siblings.sh: ERROR: cannot determine repo root." >&2
	# shellcheck disable=SC2016  # $1 is literal here (user guidance, not expansion)
	echo '  Pass ROOT_DIR as $1 or set CODETRACER_REPO_ROOT_PATH.' >&2
	# shellcheck disable=SC2317  # exit is reachable when script is executed (not sourced)
	return 1 2>/dev/null || exit 1
fi

# Export CODETRACER_REPO_ROOT_PATH if not already set (needed by Justfile
# recipes like test-e2e that reference it).
export CODETRACER_REPO_ROOT_PATH="${CODETRACER_REPO_ROOT_PATH:-$_CT_ROOT_DIR}"

# ---------------------------------------------------------------------------
# Determine workspace root (parent directory containing sibling repos).
#
# Standard layout:        metacraft/codetracer/  → WORKSPACE_ROOT = metacraft/
# Worktree sub-workspace: metacraft/ws/codetracer/ → try two levels up if the
#                         immediate parent has no sibling repos.
# ---------------------------------------------------------------------------
_CT_WORKSPACE_ROOT=""

_ct_try_workspace_root() {
	local candidate="$1"
	# A valid workspace root should contain at least one known sibling directory.
	if [ -d "$candidate/codetracer-native-backend" ] ||
		[ -d "$candidate/codetracer-python-recorder" ] ||
		[ -d "$candidate/codetracer-php-recorder" ] ||
		[ -d "$candidate/codetracer-ruby-recorder" ] ||
		[ -d "$candidate/codetracer-js-recorder" ] ||
		[ -d "$candidate/codetracer-beam-recorder" ] ||
		[ -d "$candidate/codetracer-elixir-recorder" ] ||
		[ -d "$candidate/codetracer-shell-recorders" ] ||
		[ -d "$candidate/codetracer-wasm-recorder" ] ||
		[ -d "$candidate/codetracer-native-test-programs" ] ||
		[ -d "$candidate/codetracer-cairo-recorder" ] ||
		[ -d "$candidate/codetracer-cardano-recorder" ] ||
		[ -d "$candidate/codetracer-circom-recorder" ] ||
		[ -d "$candidate/codetracer-evm-recorder" ] ||
		[ -d "$candidate/codetracer-flow-recorder" ] ||
		[ -d "$candidate/codetracer-fuel-recorder" ] ||
		[ -d "$candidate/codetracer-leo-recorder" ] ||
		[ -d "$candidate/codetracer-miden-recorder" ] ||
		[ -d "$candidate/codetracer-move-recorder" ] ||
		[ -d "$candidate/codetracer-polkavm-recorder" ] ||
		[ -d "$candidate/codetracer-solana-recorder" ] ||
		[ -d "$candidate/codetracer-ton-recorder" ] ||
		[ -d "$candidate/codetracer-native-recorder" ] ||
		[ -d "$candidate/noir" ]; then
		_CT_WORKSPACE_ROOT="$candidate"
		return 0
	fi
	return 1
}

# Try parent first (standard layout), then grandparent (worktree layout).
_ct_parent="$(cd "$_CT_ROOT_DIR/.." 2>/dev/null && pwd)"
if [ -n "$_ct_parent" ]; then
	if ! _ct_try_workspace_root "$_ct_parent"; then
		_ct_grandparent="$(cd "$_CT_ROOT_DIR/../.." 2>/dev/null && pwd)"
		if [ -n "$_ct_grandparent" ]; then
			_ct_try_workspace_root "$_ct_grandparent" || true
		fi
	fi
fi

# Collector for summary output.
_CT_DETECTED_SIBLINGS=""

_ct_detect_summary() {
	if [ -z "${DETECT_SIBLINGS_QUIET:-}" ]; then
		_CT_DETECTED_SIBLINGS="${_CT_DETECTED_SIBLINGS}  sibling: $1 detected"$'\n'
	fi
}

# ---------------------------------------------------------------------------
# Sibling detection
# ---------------------------------------------------------------------------

# --- codetracer-native-backend (formerly codetracer-rr-backend) ---
# Prepends to PATH so `ct` finds ct-native-replay via the same PATH search as end users.
#
# The binary's build-time RPATH points at the production Nix derivation
# output dir (`codetracer-native-recorder/outputs/out/lib`) which only
# exists when the recorder ships through a `nix build`.  In a dev-shell
# `cargo build`, that dir is empty and the dynamic loader can't find
# liblldb / libstdc++, so `ct-native-replay --help` aborts with
# `error while loading shared libraries`.  Patch the RPATH on first
# detection so subsequent invocations through PATH (including from
# language-recorder bench harnesses) work without LD_LIBRARY_PATH
# wrangling.  Idempotent: skips when patchelf is missing or the binary
# already points at a valid liblldb / libstdc++.
# Expose the sibling directory (when the repo is checked out, regardless of
# whether ct-native-replay has been built yet) so the consumer `just`
# recipe `ensure-ct-native-replay` can build it on demand. Per
# metacraft-dev-guidelines/policies/cross-repo-builds.md §2.1, the dev
# shell MUST export the canonical CT_<NAME>_SIBLING path var; the build
# recipe — not detection — is responsible for triggering the build.
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-native-backend" ]; then
	export CT_CODETRACER_NATIVE_BACKEND_SIBLING="$_CT_WORKSPACE_ROOT/codetracer-native-backend"
	# Consumers gate on CODETRACER_RR_BACKEND_PATH rather than the canonical
	# CT_* name above: `just test` decides whether to run `just cross-test`
	# from it, and `check_rr_prerequisites` in
	# src/backend-manager/tests/real_recording_integration.rs treats it as
	# proof that the native-backend sibling under test is the one on PATH.
	# Its failure message tells the operator to run this script, so this
	# script has to be able to satisfy it; before this export the only place
	# that ever set the variable was one GitHub Actions step, which is why
	# those 48 RR tests never ran anywhere else.
	#
	# The value is the sibling REPO directory, regardless of whether
	# ct-native-replay has been built yet — the same value
	# .github/workflows/codetracer.yml sets, and what
	# codetracer-ci/scripts/record-test-traces.sh expects when it appends
	# /target/debug.  Build state is a separate question, answered by the
	# CODETRACER_RR_BACKEND_PRESENT probe further down.
	export CODETRACER_RR_BACKEND_PATH="$_CT_WORKSPACE_ROOT/codetracer-native-backend"
fi
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -x "$_CT_WORKSPACE_ROOT/codetracer-native-backend/target/debug/ct-native-replay" ]; then
	export PATH="$_CT_WORKSPACE_ROOT/codetracer-native-backend/target/debug:$PATH"
	if command -v patchelf >/dev/null 2>&1 && command -v ldd >/dev/null 2>&1; then
		if grep -qE "liblldb.*not found|libstdc\+\+.*not found" <<<"$(ldd "$_CT_WORKSPACE_ROOT/codetracer-native-backend/target/debug/ct-native-replay" 2>/dev/null)"; then
			_ct_lldb_dir=""
			if command -v nix >/dev/null 2>&1; then
				# `--inputs-from` resolves `nixpkgs` from codetracer's flake.lock.
				# A bare `nixpkgs#lldb` is the machine's flake REGISTRY, which can
				# be a newer nixpkgs than the glibc this binary was linked against:
				# on 2026-10-21 that gave an LLDB needing GLIBC_2.42 to a binary
				# whose interpreter is glibc 2.40, and it could not start.
				_ct_lldb_dir="$(nix build --no-link --print-out-paths --inputs-from "$_CT_ROOT_DIR" nixpkgs#lldb 2>/dev/null)/lib"
			fi
			_ct_stdcpp_dir=""
			if command -v g++ >/dev/null 2>&1; then
				_ct_stdcpp_dir="$(g++ -print-file-name=libstdc++.so 2>/dev/null | xargs -r dirname || true)"
			fi
			if [ -n "$_ct_lldb_dir" ] && [ -d "$_ct_lldb_dir" ] && [ -n "$_ct_stdcpp_dir" ] && [ -d "$_ct_stdcpp_dir" ]; then
				patchelf --set-rpath "$_ct_lldb_dir:$_ct_stdcpp_dir" "$_CT_WORKSPACE_ROOT/codetracer-native-backend/target/debug/ct-native-replay" 2>/dev/null || true
			fi
			unset _ct_lldb_dir _ct_stdcpp_dir
		fi
	fi
	_ct_detect_summary "codetracer-native-backend (ct-native-replay available)"
	# The rr that records. ct-native-replay records with `$CT_RR_EXE`, else
	# the `rr` beside it, else whatever `rr` is on PATH. Only CodeTracer's rr
	# (codetracer-rr, the native backend's `rr-soft` input) writes the
	# recording's output to `rr/write_events.txt`, which is where the Event
	# Log and the terminal read it from; a stock rr records a program that
	# replays but whose output is gone. The `rr` beside the binary is put
	# there by the native backend's own dev shell, so a checkout built
	# without entering it has none, and recording fell back to the host's
	# rr. Put the backend's own rr there, at the revision its flake.lock pins,
	# as its dev shell does (once: the next shell finds it); where the folder
	# cannot be written, name it in CT_RR_EXE instead.
	if [ -z "${CT_RR_EXE:-}" ] && [ ! -e "$_CT_WORKSPACE_ROOT/codetracer-native-backend/target/debug/rr" ] &&
		command -v nix >/dev/null 2>&1; then
		_ct_rr="$(nix build --no-link --print-out-paths \
			--inputs-from "$_CT_WORKSPACE_ROOT/codetracer-native-backend" 'rr-soft#rr' 2>/dev/null | head -n 1)"
		if [ -n "$_ct_rr" ] && [ -x "$_ct_rr/bin/rr" ]; then
			ln -sfn "$_ct_rr/bin/rr" "$_CT_WORKSPACE_ROOT/codetracer-native-backend/target/debug/rr" 2>/dev/null ||
				export CT_RR_EXE="$_ct_rr/bin/rr"
		else
			echo "  WARNING: ct-native-replay has no CodeTracer rr beside it, and the native backend's rr-soft" >&2
			echo "    input did not build: rr recordings will be made with the rr on PATH and carry no output" >&2
			echo "    (an empty Event Log). Set CT_RR_EXE to codetracer-rr's rr." >&2
		fi
		unset _ct_rr
	fi
fi

# --- codetracer-native-recorder (ct-mcr / Multi-Core Recorder) ---
# Exports CODETRACER_CT_MCR_CMD pointing at the built `ct_cli` binary, which is
# the same binary that ships as `ct-mcr` in production builds (the user-facing
# command name).  The recorder repo's Justfile builds the binary in-place at
# `ct_cli/ct_cli` (see codetracer-native-recorder/Justfile: `build-ct-mcr`).
#
# Why this matters: ct-native-replay (codetracer-native-backend) spawns the
# MCR debugserver via `ct-mcr` for `.ct` traces, and `ct host` invokes
# `ct-mcr export --portable` when importing MCR portable traces.  Both code
# paths look up the binary in this order:
#   1. $CODETRACER_CT_MCR_CMD (env var, exported here)
#   2. sibling-to-binary (`ct-mcr` next to the calling executable)
#   3. PATH search (`ct-mcr` or `ct_cli`)
# Without this block, the only path that resolves in a dev shell is (3) via
# PATH — but the binary is named `ct_cli`, not `ct-mcr`, so the Nim caller
# in `src/ct/online_sharing/mcr_enrichment.nim` (which only searches for
# `ct-mcr`) misses it.  Exporting the env var sidesteps both naming and
# location concerns.
#
# Also prepend the binary's directory to PATH so the Rust `find_ct_mcr` in
# codetracer-native-backend (which accepts either `ct-mcr` or `ct_cli`)
# always finds it via the same PATH lookup end users get.
# Expose the sibling directory (when the repo is checked out, regardless of
# whether ct_cli has been built yet) so the consumer `just` recipe
# `ensure-ct-mcr` can build it on demand. Per cross-repo-builds.md §2.1.
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-native-recorder" ]; then
	export CT_CODETRACER_NATIVE_RECORDER_SIBLING="$_CT_WORKSPACE_ROOT/codetracer-native-recorder"
fi
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -x "$_CT_WORKSPACE_ROOT/codetracer-native-recorder/ct_cli/ct_cli" ]; then
	export CODETRACER_CT_MCR_CMD="$_CT_WORKSPACE_ROOT/codetracer-native-recorder/ct_cli/ct_cli"
	export PATH="$_CT_WORKSPACE_ROOT/codetracer-native-recorder/ct_cli:$PATH"
	_ct_detect_summary "codetracer-native-recorder (ct-mcr available as ct_cli)"
elif [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-native-recorder" ]; then
	# Repo is present but ct_cli has not been built yet.  Surface a hint
	# rather than failing silently — tests that need ct-mcr (browser
	# MCR replay, three-trace-types, mcr_enrichment portable traces) will
	# otherwise fail with a confusing "ct-mcr binary not found" deep
	# inside the replay worker.
	#
	# NOTE: this branch must stay attached to the ct_cli test above, not to
	# the ct_server_record test below.  The two artifacts are built by
	# different recipes and are independently present or absent, so chaining
	# them would report "ct_cli not built" on a workspace whose ct_cli IS
	# built and whose ct_server_record merely is not.
	echo "  WARNING: codetracer-native-recorder present but ct_cli not built." >&2
	echo "    Run: cd $_CT_WORKSPACE_ROOT/codetracer-native-recorder && just build-ct-mcr" >&2
	_ct_detect_summary "codetracer-native-recorder (repo present, ct_cli not built)"
fi
# The same repo also builds `ct_server_record`, installed as
# `codetracer-native-recorder`: the supervisor that records a long-running
# native SERVER (time-sliced containers + `requests`/`discover` span
# extraction) rather than one program run.  `ct record --server` uses it for
# the native family; see src/ct/db_backend_record.nim's recordNativeServer.
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -x "$_CT_WORKSPACE_ROOT/codetracer-native-recorder/ct_server_record/codetracer-native-recorder" ]; then
	export CODETRACER_NATIVE_SERVER_RECORDER_PATH="$_CT_WORKSPACE_ROOT/codetracer-native-recorder/ct_server_record/codetracer-native-recorder"
	_ct_detect_summary "codetracer-native-recorder (ct_server_record available)"
fi

# --- codetracer-native-test-programs ---
# Exports: CODETRACER_NATIVE_TEST_PROGRAMS_PATH
#
# A value the caller already set WINS over the sibling checkout. Setting it is
# how a CI workflow or a developer points the test suites at native test
# programs that live somewhere else; CODETRACER_PYTHON_RECORDER_PATH and
# CODETRACER_RUBY_RECORDER_PATH are the same kind of override, and this script
# never assigns either. This block used to export the sibling path whenever the
# sibling existed, which silently replaced an explicit value.
#
# An empty value counts as unset. The value in effect is exported either way,
# so the processes this shell starts see the same one. A value equal to the
# sibling path is reported as the detected sibling, not as an explicit one: the
# dev shell and several `just` recipes source this script again in a shell
# where an earlier run already exported the sibling path.
#
# Contract suite: ci/test/detect-siblings-explicit-overrides-test.sh
_ct_native_test_programs=""
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-native-test-programs" ]; then
	_ct_native_test_programs="$_CT_WORKSPACE_ROOT/codetracer-native-test-programs"
fi
if [ -n "${CODETRACER_NATIVE_TEST_PROGRAMS_PATH:-}" ]; then
	export CODETRACER_NATIVE_TEST_PROGRAMS_PATH
	if [ "$CODETRACER_NATIVE_TEST_PROGRAMS_PATH" = "$_ct_native_test_programs" ]; then
		_ct_detect_summary "codetracer-native-test-programs"
	else
		_ct_detect_summary "codetracer-native-test-programs (CODETRACER_NATIVE_TEST_PROGRAMS_PATH=$CODETRACER_NATIVE_TEST_PROGRAMS_PATH, explicitly configured)"
	fi
elif [ -n "$_ct_native_test_programs" ]; then
	export CODETRACER_NATIVE_TEST_PROGRAMS_PATH="$_ct_native_test_programs"
	_ct_detect_summary "codetracer-native-test-programs"
fi
unset _ct_native_test_programs

# --- codetracer-python-recorder ---
# The Python recorder is a pip-installable module. The nix shell hook uses
# the _SRC vars to set up a venv with the recorder installed; the resulting
# `codetracer-python-recorder` console script ends up on PATH via the venv.
#
# Additionally, when the codetracer dev-shell's
# `.python-recorder-venv/bin/python` interpreter has already been
# materialised by a previous `nix develop`, surface it via
# `CODETRACER_PYTHON_INTERPRETER`. The campaign's P1/P2/P3/P4 harness
# uses this var (vs. the `codetracer-python-recorder` console script on
# PATH) so the bench / e2e test can invoke `python -m codetracer_python_recorder`
# with `PYTHONPATH=$CODETRACER_PYTHON_RECORDER_SRC` directly — this is
# the route that works from sibling repos (e.g. codetracer-ci) whose
# own dev shell does not run the codetracer venv hook.
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-python-recorder/codetracer-python-recorder" ]; then
	export CODETRACER_PYTHON_RECORDER_SRC="$_CT_WORKSPACE_ROOT/codetracer-python-recorder/codetracer-python-recorder"
	export CODETRACER_PYTHON_PURE_RECORDER_SRC="$_CT_WORKSPACE_ROOT/codetracer-python-recorder/codetracer-pure-python-recorder"
	if [ -x "$_CT_ROOT_DIR/.python-recorder-venv/bin/python" ]; then
		export CODETRACER_PYTHON_INTERPRETER="$_CT_ROOT_DIR/.python-recorder-venv/bin/python"
	elif [ -x "$_CT_WORKSPACE_ROOT/codetracer/.python-recorder-venv/bin/python" ]; then
		# Sibling repos that source this script (codetracer-ci,
		# codetracer-specs) won't find the venv under their own repo
		# root; fall back to the codetracer sibling's venv so the P1
		# E2E test harness picks up the recorder.
		export CODETRACER_PYTHON_INTERPRETER="$_CT_WORKSPACE_ROOT/codetracer/.python-recorder-venv/bin/python"
	fi

	# Shell entry must remain a filesystem-only observation. Local package
	# files neither establish importability nor rule out a recorder inherited
	# from the declared base environment (include-system-site-packages=true).
	# Do not run the interpreter or construct/install a package to refine this
	# advisory result; principal and recording qualification happen elsewhere.
	if [ -n "${CODETRACER_PYTHON_INTERPRETER:-}" ]; then
		_ct_py_installed=""
		for _ct_py_sp in "$(dirname "$(dirname "$CODETRACER_PYTHON_INTERPRETER")")"/lib/python*/site-packages; do
			if [ -e "$_ct_py_sp/codetracer_python_recorder" ] ||
				[ -n "$(find "$_ct_py_sp" -maxdepth 1 -name 'codetracer_python_recorder*' -print -quit 2>/dev/null)" ]; then
				_ct_py_installed="$_ct_py_sp"
				break
			fi
		done
		if [ -n "$_ct_py_installed" ]; then
			_ct_detect_summary "codetracer-python-recorder (local package files found; import unverified)"
		else
			echo "  WARNING: codetracer-python-recorder has no local package files in the venv." >&2
			echo "    interpreter: $CODETRACER_PYTHON_INTERPRETER" >&2
			echo "    The recorder may be inherited from the base environment; import availability is unverified." >&2
			_ct_detect_summary "codetracer-python-recorder (no local package files; availability unverified)"
		fi
		unset _ct_py_installed _ct_py_sp
	else
		# Two ways to land here, and they want different things said, so say
		# both rather than guessing: either this shell was never entered
		# through `nix develop` (the ordinary case outside CI), or the shell
		# hook in nix/shells/main.nix DELIBERATELY left the interpreter unset
		# because the venv did not match the pinned Python. That hook records
		# its reason in .python-recorder-venv/.broken, so point at it.
		echo "  WARNING: codetracer-python-recorder sources found, but no venv interpreter." >&2
		if [ -f "$_CT_ROOT_DIR/.python-recorder-venv/.broken" ]; then
			echo "    The dev shell marked the venv broken:" >&2
			sed 's/^/      /' "$_CT_ROOT_DIR/.python-recorder-venv/.broken" >&2
		else
			echo "    Nothing can import the recorder until 'nix develop' materialises one." >&2
		fi
		_ct_detect_summary "codetracer-python-recorder (sources only, no interpreter)"
	fi
fi

# --- codetracer-ruby-recorder ---
# Prepends to PATH so `ct` finds recorders via findTool (same as end users).
#
# PROBE THE COMPILED EXTENSION, NOT THE WRAPPER.
# ----------------------------------------------
# This block used to test `-x .../bin/codetracer-ruby-recorder`. That file is a
# nine-line Ruby shim, and it is CHECKED INTO GIT at mode 100755 -- so it is
# present and executable in every fresh clone, the test could not fail, this
# script printed "(native)" unconditionally, and the warning below was
# UNREACHABLE. The failure surfaced much later and somewhere else, inside
# `CodeTracer::Native.load_extension!`, as a bare `require` error for a file
# whose name the user had never seen.
#
# What actually has to exist is the cdylib that `load_extension!` requires. Its
# resolution (gems/codetracer-ruby-recorder/lib/codetracer/native.rb) is:
# `ext/native_tracer/target/release/codetracer_ruby_recorder.<RbConfig DLEXT>`,
# or any `libcodetracer_ruby_recorder.{so,bundle,dylib,dll}` beside it, which it
# then links or copies to the name `require` wants. This probe accepts exactly
# that set, so it agrees with the loader instead of guessing.
#
# DLEXT is `bundle` on macOS and `so` on Linux. Hard-coding `.so` -- which
# scripts/build-siblings.sh does, deliberately and with a comment, because its
# gate is Linux-only -- would make this probe wrong on every Mac.
#
# Contract suite: ci/test/detect-siblings-recorder-artifacts-test.sh
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-ruby-recorder/gems" ]; then
	export RUBY_RECORDER_ROOT="$_CT_WORKSPACE_ROOT/codetracer-ruby-recorder"
	_ct_ruby_gem_dir="$_CT_WORKSPACE_ROOT/codetracer-ruby-recorder/gems/codetracer-ruby-recorder"
	_ct_ruby_ext_dir="$_ct_ruby_gem_dir/ext/native_tracer/target/release"

	# Ask Ruby for DLEXT when Ruby is available; otherwise fall back to the
	# platform default, which is what RbConfig would have answered anyway.
	_ct_ruby_dlext=""
	if command -v ruby >/dev/null 2>&1; then
		_ct_ruby_dlext="$(ruby -e 'print RbConfig::CONFIG["DLEXT"]' 2>/dev/null || true)"
	fi
	if [ -z "$_ct_ruby_dlext" ]; then
		case "$(uname -s)" in
		Darwin) _ct_ruby_dlext="bundle" ;;
		*) _ct_ruby_dlext="so" ;;
		esac
	fi

	_ct_ruby_ext_built=""
	for _ct_ruby_cand in \
		"$_ct_ruby_ext_dir/codetracer_ruby_recorder.$_ct_ruby_dlext" \
		"$_ct_ruby_ext_dir/libcodetracer_ruby_recorder.so" \
		"$_ct_ruby_ext_dir/libcodetracer_ruby_recorder.bundle" \
		"$_ct_ruby_ext_dir/libcodetracer_ruby_recorder.dylib" \
		"$_ct_ruby_ext_dir/libcodetracer_ruby_recorder.dll"; do
		if [ -f "$_ct_ruby_cand" ]; then
			_ct_ruby_ext_built="$_ct_ruby_cand"
			break
		fi
	done

	if [ -n "$_ct_ruby_ext_built" ] && [ -x "$_ct_ruby_gem_dir/bin/codetracer-ruby-recorder" ]; then
		export PATH="$_ct_ruby_gem_dir/bin:$PATH"
		_ct_detect_summary "codetracer-ruby-recorder (native)"
	else
		# Deliberately NOT added to PATH: a wrapper that dies in
		# `load_extension!` is worse than an absent one, because `ct record`
		# then reports a `require` failure instead of "no recorder found".
		echo "  WARNING: codetracer-ruby-recorder native extension is NOT built." >&2
		echo "    looked for codetracer_ruby_recorder.$_ct_ruby_dlext (and lib*.{so,bundle,dylib,dll}) in:" >&2
		echo "      $_ct_ruby_ext_dir" >&2
		echo "    Run: cd $_CT_WORKSPACE_ROOT/codetracer-ruby-recorder && just build-extension" >&2
		echo "    Not adding the wrapper to PATH; it would fail inside load_extension!." >&2
		_ct_detect_summary "codetracer-ruby-recorder (gems present, extension NOT built)"
	fi
	unset _ct_ruby_gem_dir _ct_ruby_ext_dir _ct_ruby_dlext _ct_ruby_ext_built _ct_ruby_cand
fi

# --- codetracer-php-recorder ---
# Unlike every other recorder, this one ships NO executable: the recorder is
# the Zend extension `ext/modules/codetracer.so`, which `ct record app.php`
# loads by running `php -d extension=<so>` itself (the same thing that repo's
# scripts/run_with_tracing.sh does).  There is therefore nothing to put on
# PATH — the path of the built .so has to be named explicitly, which is what
# CODETRACER_PHP_RECORDER_EXTENSION does (read by src/common/paths.nim's
# `phpRecorderExtension`, and by the table in
# src/ct/trace/recorder_dispatch.nim).
#
# CODETRACER_PHP_RECORDER_PATH exposes the repo itself, matching the
# CODETRACER_BEAM_RECORDER_PATH / _BIN pair below: the repo path is what
# `just demo-request-panel php` and the request-panel fixture recipes need,
# the artifact path is what `ct` needs.
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-php-recorder" ]; then
	export CODETRACER_PHP_RECORDER_PATH="$_CT_WORKSPACE_ROOT/codetracer-php-recorder"
	_ct_php_ext=""
	for _ct_php_candidate in \
		"$CODETRACER_PHP_RECORDER_PATH/ext/modules/codetracer.so" \
		"$CODETRACER_PHP_RECORDER_PATH/ext/.libs/codetracer.so"; do
		if [ -f "$_ct_php_candidate" ]; then
			_ct_php_ext="$_ct_php_candidate"
			break
		fi
	done
	if [ -n "$_ct_php_ext" ]; then
		export CODETRACER_PHP_RECORDER_EXTENSION="$_ct_php_ext"
		_ct_detect_summary "codetracer-php-recorder (codetracer.so available)"
	else
		# Same loud-hint convention as the ruby / js / native blocks: the repo
		# being present but unbuilt is the case that otherwise fails deep
		# inside `ct record` with a confusing php error.
		echo "  WARNING: codetracer-php-recorder present but codetracer.so not built." >&2
		echo "    Run: cd $CODETRACER_PHP_RECORDER_PATH && just build" >&2
		_ct_detect_summary "codetracer-php-recorder (repo present, extension not built)"
	fi
	unset _ct_php_ext _ct_php_candidate
fi

# --- codetracer-js-recorder ---
# The JS recorder is a Node CLI (packages/cli/dist/index.js). After `npm install`
# it normally creates a bin symlink at node_modules/.bin/codetracer-js-recorder,
# but when the workspace's node_modules is provisioned by Nix (read-only
# derivation output) the bin symlink is not materialised — npm's workspace
# bin-installation step doesn't run inside the Nix builder.  Materialise a
# user-writable shim under <repo>/.bin/ that points at the built
# packages/cli/dist/index.js and prepend it to PATH; the operator just needs
# `direnv exec ../codetracer-js-recorder just build` to have run first so the
# napi addon (crates/recorder_native/index.node) + TypeScript dist are in
# place.  No silent skip — if the dist isn't built, the bench surfaces the
# recorder's stderr loudly.
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-js-recorder/packages/cli" ]; then
	_ct_js_root="$_CT_WORKSPACE_ROOT/codetracer-js-recorder"
	# Preference order:
	#   1. The repo's `node_modules/.bin/` — present when `just build` ran
	#      in a writable workspace.
	#   2. `.install-shadow/node_modules/.bin/` — a user-writable shadow
	#      tree (hardlink mirror of packages/ + crates/) that operators
	#      bootstrap with `(cp -al packages crates .install-shadow/ &&
	#      cp package.json package-lock.json .install-shadow/ && cd
	#      .install-shadow && npm install --include=dev)` when the
	#      workspace's primary node_modules is Nix-managed read-only
	#      (the production case — the Nix derivation pre-bakes runtime
	#      deps but doesn't symlink the workspace `@codetracer/*`
	#      packages or expose the dev tooling).
	if [ -x "$_ct_js_root/node_modules/.bin/codetracer-js-recorder" ]; then
		export PATH="$_ct_js_root/node_modules/.bin:$PATH"
		_ct_detect_summary "codetracer-js-recorder (node_modules bin)"
	elif [ -x "$_ct_js_root/.install-shadow/node_modules/.bin/codetracer-js-recorder" ]; then
		export PATH="$_ct_js_root/.install-shadow/node_modules/.bin:$PATH"
		_ct_detect_summary "codetracer-js-recorder (install-shadow bin)"
	else
		echo "  WARNING: codetracer-js-recorder CLI not on PATH." >&2
		echo "    Run: cd $_ct_js_root && just build" >&2
		echo "    or:  cd $_ct_js_root && cp -al packages crates .install-shadow/ \\" >&2
		# The trailing backslash is a literal line-continuation printed in the
		# copy-paste install instructions, not a shell escape (SC1003 false positive).
		# shellcheck disable=SC1003
		echo '              && cp package.json package-lock.json .install-shadow/ \' >&2
		echo "              && cd .install-shadow && npm install --include=dev" >&2
		_ct_detect_summary "codetracer-js-recorder (packages/cli present, not installed)"
	fi
	unset _ct_js_root
fi

# --- codetracer-beam-recorder (Erlang + Elixir; legacy alias: codetracer-elixir-recorder) ---
# Resolve the BEAM recorder repo. Prefer the explicit BEAM env var, then the
# legacy ELIXIR alias, then a workspace sibling scan that prefers
# codetracer-beam-recorder when both directories exist.
_ct_beam_recorder_path="${CODETRACER_BEAM_RECORDER_PATH:-${CODETRACER_ELIXIR_RECORDER_PATH:-}}"
if [ -z "$_ct_beam_recorder_path" ] && [ -n "$_CT_WORKSPACE_ROOT" ]; then
	if [ -d "$_CT_WORKSPACE_ROOT/codetracer-beam-recorder" ]; then
		_ct_beam_recorder_path="$_CT_WORKSPACE_ROOT/codetracer-beam-recorder"
	elif [ -d "$_CT_WORKSPACE_ROOT/codetracer-elixir-recorder" ]; then
		_ct_beam_recorder_path="$_CT_WORKSPACE_ROOT/codetracer-elixir-recorder"
	fi
fi
if [ -n "$_ct_beam_recorder_path" ] && [ -d "$_ct_beam_recorder_path" ]; then
	export CODETRACER_BEAM_RECORDER_PATH="$_ct_beam_recorder_path"
	# Keep the legacy alias populated for one release while downstream tooling
	# migrates to the BEAM-prefixed names.
	export CODETRACER_ELIXIR_RECORDER_PATH="$_ct_beam_recorder_path"
	for _ct_beam_profile in debug release; do
		# Prefer the BEAM binary name; fall back to the legacy elixir name.
		for _ct_beam_binary_name in codetracer-beam-recorder codetracer-elixir-recorder; do
			_ct_beam_bin="$_ct_beam_recorder_path/target/$_ct_beam_profile/$_ct_beam_binary_name"
			if [ -x "$_ct_beam_bin" ]; then
				export CODETRACER_BEAM_RECORDER_BIN="$_ct_beam_bin"
				export CODETRACER_ELIXIR_RECORDER_BIN="$_ct_beam_bin"
				export PATH="$_ct_beam_recorder_path/target/$_ct_beam_profile:$PATH"
				_ct_detect_summary "codetracer-beam-recorder ($_ct_beam_profile build, $_ct_beam_binary_name)"
				break 2
			fi
		done
	done
	if [ -z "${CODETRACER_BEAM_RECORDER_BIN:-}" ]; then
		_ct_detect_summary "codetracer-beam-recorder (repo present, binary not built)"
	fi
	unset _ct_beam_profile _ct_beam_bin _ct_beam_binary_name
fi
unset _ct_beam_recorder_path

# --- codetracer-shell-recorders ---
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-shell-recorders/bash-recorder" ]; then
	export PATH="$_CT_WORKSPACE_ROOT/codetracer-shell-recorders/bash-recorder:$_CT_WORKSPACE_ROOT/codetracer-shell-recorders/zsh-recorder:$PATH"
	_ct_detect_summary "codetracer-shell-recorders"
fi

# --- noir: which nargo the dev shell uses ---
# The dev shell provides `nargo` from the flake's pinned, column-aware noir, and
# that is the one every test and `ct` invocation should get. A `noir` sibling's
# `target/{release,debug}/nargo` is whatever that checkout was on when someone
# last built it; putting it first by default let a months-old build record
# containers the current reader refuses, on one machine only
# (ci/test/detect-siblings-nargo-test.sh pins this).
#
# So the sibling build is used only when asked for by name with
# CODETRACER_NARGO_FROM_SIBLING=1, and an explicitly set NARGO_PATH is kept.
# NARGO_PATH is exported either way because the column-aware ViewModel test
# (test_column_noir_vm.nim) deliberately requires it rather than searching
# PATH.
if [ -n "${NARGO_PATH:-}" ]; then
	_ct_detect_summary "nargo (NARGO_PATH=$NARGO_PATH, explicitly configured)"
elif [ "${CODETRACER_NARGO_FROM_SIBLING:-}" = "1" ]; then
	_ct_noir_sibling_nargo=""
	for _ct_noir_profile in release debug; do
		if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -x "$_CT_WORKSPACE_ROOT/noir/target/$_ct_noir_profile/nargo" ]; then
			_ct_noir_sibling_nargo="$_CT_WORKSPACE_ROOT/noir/target/$_ct_noir_profile/nargo"
			break
		fi
	done
	if [ -n "$_ct_noir_sibling_nargo" ]; then
		PATH="$(dirname "$_ct_noir_sibling_nargo"):$PATH"
		export PATH
		export NARGO_PATH="$_ct_noir_sibling_nargo"
		_ct_detect_summary "nargo (noir sibling build $NARGO_PATH, CODETRACER_NARGO_FROM_SIBLING=1)"
	else
		echo "  WARNING: CODETRACER_NARGO_FROM_SIBLING=1 but no built nargo under $_CT_WORKSPACE_ROOT/noir/target/{release,debug}." >&2
	fi
	unset _ct_noir_sibling_nargo _ct_noir_profile
elif command -v nargo >/dev/null 2>&1; then
	NARGO_PATH="$(command -v nargo)"
	export NARGO_PATH
	_ct_detect_summary "nargo (dev shell)"
fi

# --- codetracer-nim (patched Nim providing the `nim --trace` column-aware tracer) ---
# The column-aware Nim ViewModel test (test_column_nim_vm.nim) drives the
# codetracer-nim compiler's `--trace` recorder.  Export CODETRACER_NIM_BIN to the
# built bin/nim, and put libpcre on the library path: bin/nim dlopen()s libpcre
# (the `re`/`pcre` stdlib) at run time and fails with "could not load
# libpcre.so(.3|.1|)" when invoked from a shell that lacks it (e.g. the
# codetracer dev shell rather than codetracer-nim's own).  Mirror the lldb
# nix-build resolution used for ct-native-replay above.
#
# The sibling's bin/ is deliberately NOT put on PATH. The `nim` on PATH is the
# pinned fork (reprobuild's `packages.nim-fork`, built from the same
# codetracer-nim history at the revision reprobuild's flake.lock names), and it
# compiles every Nim program this shell builds, the db-backend tests' Nim
# fixtures included. bin/nim is whatever someone last built in the sibling,
# and nothing rebuilds it when the checkout moves, so putting it first let a
# stale local build shadow the pin: the Nim MCR flow test compiled its fixture
# with a compiler that predated the source-map fix the pin carries. Only the
# consumers that ask for the sibling by name get it, through
# CODETRACER_NIM_BIN.
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -x "$_CT_WORKSPACE_ROOT/codetracer-nim/bin/nim" ]; then
	export CODETRACER_NIM_BIN="$_CT_WORKSPACE_ROOT/codetracer-nim/bin/nim"
	# libpcre comes from the dev shell's pinned nixpkgs: ci-base.nix and
	# armShell.nix export CT_PCRE_LIB_DIR. Outside those shells, ask for it
	# with `--inputs-from`, which resolves `nixpkgs` from codetracer's
	# flake.lock. Never a bare `nixpkgs#pcre`: that is the machine's flake
	# REGISTRY, and nixpkgs-unstable has removed `pcre` (end of life). The
	# failed build printed nothing, the old `$(…)/lib` became `/lib`, and that
	# put the HOST glibc on LD_LIBRARY_PATH, so every Nix binary in the shell
	# died with "/lib/libc.so.6: undefined symbol: __pointer_chk_guard".
	# pcre2 is not a substitute: it is a different API and soname.
	_ct_pcre_dir="${CT_PCRE_LIB_DIR:-}"
	if [ -z "$_ct_pcre_dir" ] && command -v nix >/dev/null 2>&1; then
		_ct_pcre_out="$(nix build --no-link --print-out-paths --inputs-from "$_CT_ROOT_DIR" "nixpkgs#pcre.out" 2>/dev/null | head -n 1)" || true
		# Only a store path is a usable answer; empty output means the build
		# failed, and appending /lib to it would name the host's /lib.
		case "$_ct_pcre_out" in
		/nix/store/*) _ct_pcre_dir="$_ct_pcre_out/lib" ;;
		esac
		unset _ct_pcre_out
	fi
	if [ -n "$_ct_pcre_dir" ] && [ -d "$_ct_pcre_dir" ] && [ "$_ct_pcre_dir" != "/lib" ]; then
		export LD_LIBRARY_PATH="$_ct_pcre_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
		export CODETRACER_RECORDER_LD_LIBRARY_PATH="$_ct_pcre_dir${CODETRACER_RECORDER_LD_LIBRARY_PATH:+:$CODETRACER_RECORDER_LD_LIBRARY_PATH}"
	else
		echo "  WARNING: codetracer-nim's bin/nim needs libpcre, which could not be resolved." >&2
		echo "    CT_PCRE_LIB_DIR is unset and 'nix build --inputs-from $_CT_ROOT_DIR nixpkgs#pcre.out' failed." >&2
		echo "    'nim --trace' (CODETRACER_NIM_BIN) will fail with \"could not load: libpcre.so\"." >&2
		echo "    Enter the codetracer dev shell (nix develop), which provides it." >&2
	fi
	unset _ct_pcre_dir
	_ct_detect_summary "codetracer-nim (bin/nim --trace available)"
fi

# --- codetracer-wasm-recorder ---
# The wazero binary lives in the repo root (not target/release/).
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-wasm-recorder" ]; then
	if [ -x "$_CT_WORKSPACE_ROOT/codetracer-wasm-recorder/wazero" ]; then
		export PATH="$_CT_WORKSPACE_ROOT/codetracer-wasm-recorder:$PATH"
		_ct_detect_summary "codetracer-wasm-recorder (wazero binary available)"
	else
		_ct_detect_summary "codetracer-wasm-recorder (repo present, wazero not built)"
	fi
fi

# --- codetracer-trace-format ---
# Exports: library path for libcodetracer_trace_writer_ffi.so (needed by wazero)
#
# We export both LD_LIBRARY_PATH (for tools the user runs directly from the
# dev shell, e.g. wazero or a sibling recorder) and
# CODETRACER_RECORDER_LD_LIBRARY_PATH (for the chain that goes through `ct`).
# The latter exists because `ct` runs with Linux file capabilities
# (cap_bpf+cap_perfmon+cap_dac_read_search — applied by build-once.sh), and
# glibc's secure-execution mode unconditionally strips LD_LIBRARY_PATH from
# environ before ct's code runs.  CODETRACER_RECORDER_LD_LIBRARY_PATH carries
# the recorder-only entries through that scrub; ct's startup re-composition
# in src/ct/codetracer.nim then splices them back onto LD_LIBRARY_PATH for
# its subprocesses (db-backend-record → wazero etc.).
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-trace-format/target/release" ]; then
	export LD_LIBRARY_PATH="$_CT_WORKSPACE_ROOT/codetracer-trace-format/target/release:${LD_LIBRARY_PATH:-}"
	export CODETRACER_RECORDER_LD_LIBRARY_PATH="$_CT_WORKSPACE_ROOT/codetracer-trace-format/target/release${CODETRACER_RECORDER_LD_LIBRARY_PATH:+:$CODETRACER_RECORDER_LD_LIBRARY_PATH}"
	_ct_detect_summary "codetracer-trace-format (FFI library available)"
fi

# --- codetracer-trace-format-nim ---
# The wazero binary built with CGO links dynamically against
# `libcodetracer_trace_writer.so` (the Nim-built FFI surface from
# codetracer-trace-format-nim, distinct from the Rust trace-format crate
# above). The Nix builder bakes an RPATH into wazero pointing at the
# build-time output path, but once the build's nix-store output is
# garbage-collected (or in dev shells that swap that output for a sibling
# checkout) the binary fails with `libcodetracer_trace_writer.so: cannot
# open shared object file`. Export the sibling repo's library directory so
# the dynamic loader can resolve it. The Nim build drops the artefact at
# the repo root next to the .nimble manifest (`nim c --app:lib -o:...`).
#
# See the comment above (codetracer-trace-format block) for why this is
# duplicated into CODETRACER_RECORDER_LD_LIBRARY_PATH — ct's file
# capabilities cause glibc to scrub LD_LIBRARY_PATH at exec time, so we
# carry the path through a non-LD_-prefixed env var that survives the
# scrub and is re-spliced onto LD_LIBRARY_PATH by ct's startup hook in
# src/ct/codetracer.nim.
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/codetracer-trace-format-nim/src" ]; then
	export CODETRACER_TRACE_FORMAT_NIM_SRC="$_CT_WORKSPACE_ROOT/codetracer-trace-format-nim/src"
fi
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -f "$_CT_WORKSPACE_ROOT/codetracer-trace-format-nim/libcodetracer_trace_writer.so" ]; then
	export LD_LIBRARY_PATH="$_CT_WORKSPACE_ROOT/codetracer-trace-format-nim:${LD_LIBRARY_PATH:-}"
	export CODETRACER_RECORDER_LD_LIBRARY_PATH="$_CT_WORKSPACE_ROOT/codetracer-trace-format-nim${CODETRACER_RECORDER_LD_LIBRARY_PATH:+:$CODETRACER_RECORDER_LD_LIBRARY_PATH}"
	_ct_detect_summary "codetracer-trace-format-nim (Nim FFI library available for wazero)"
elif [ -n "${CODETRACER_TRACE_FORMAT_NIM_SRC:-}" ]; then
	_ct_detect_summary "codetracer-trace-format-nim (Nim source available)"
fi

# --- Solana SBF SDK + platform-tools ---
# The codetracer-solana-recorder consumes an SBF `.so` ELF produced
# by `cargo-build-sbf` (Solana SBF toolchain).  The Nix-packaged
# `cargo-build-sbf` is missing its bundled `platform-tools-sdk/sbf`
# layout (a packaging gap in nix-blockchain-development) so the
# operator vendors the SDK as two sibling checkouts:
#
#   solana-platform-tools/  (download from
#       github.com/anza-xyz/platform-tools/releases/v1.52)
#   solana-sbf-sdk/
#       dependencies/platform-tools -> ../solana-platform-tools
#       scripts/{dump.sh,objcopy.sh,strip.sh}  (from agave v3.1.11
#       platform-tools-sdk/sbf/scripts/)
#
# We export SBF_SDK_PATH so cargo-build-sbf finds the SDK layout,
# RUSTC so it uses the platform-tools rustc (the Solana-patched one
# with the `sbpf-solana-solana` target), and prepend the
# platform-tools rust+llvm bin dirs to PATH so the helper scripts
# resolve.  The dynamic binaries the SDK ships are patchelf'd on
# first detection to use the Nix glibc interpreter + bundled
# zlib/libstdc++ (idempotent — skips when the interpreter is already
# /nix/store/...glibc...).
if [ -n "$_CT_WORKSPACE_ROOT" ] &&
	[ -d "$_CT_WORKSPACE_ROOT/solana-sbf-sdk/dependencies/platform-tools/rust/bin" ] &&
	[ -d "$_CT_WORKSPACE_ROOT/solana-sbf-sdk/scripts" ]; then
	_ct_sbf_pt="$_CT_WORKSPACE_ROOT/solana-sbf-sdk/dependencies/platform-tools"
	# patchelf pass — only when the rustc binary still points at the
	# generic-Linux interpreter (i.e. has never been patched).
	if command -v patchelf >/dev/null 2>&1 && command -v file >/dev/null 2>&1 &&
		grep -q "/lib64/ld-linux" <<<"$(file "$_ct_sbf_pt/rust/bin/rustc" 2>/dev/null)"; then
		_ct_sbf_glibc=""
		if command -v nix >/dev/null 2>&1; then
			_ct_sbf_glibc="$(nix build --no-link --print-out-paths nixpkgs#glibc.out 2>/dev/null)"
			_ct_sbf_zlib="$(nix build --no-link --print-out-paths nixpkgs#zlib.out 2>/dev/null)"
		fi
		_ct_sbf_gcc=""
		if command -v g++ >/dev/null 2>&1; then
			_ct_sbf_gcc="$(g++ -print-file-name=libstdc++.so 2>/dev/null | xargs -r dirname || true)"
		fi
		if [ -n "$_ct_sbf_glibc" ] && [ -d "$_ct_sbf_glibc" ] && [ -n "$_ct_sbf_gcc" ]; then
			_ct_sbf_rpath="$_ct_sbf_pt/rust/lib:$_ct_sbf_pt/llvm/lib:$_ct_sbf_zlib/lib:$_ct_sbf_gcc:$_ct_sbf_glibc/lib"
			_ct_sbf_ld="$_ct_sbf_glibc/lib/ld-linux-x86-64.so.2"
			find "$_ct_sbf_pt" -type f \( -executable -o -name '*.so*' \) 2>/dev/null | while read -r _ct_sbf_f; do
				if grep -q 'dynamically linked\|ELF.*shared object' <<<"$(file "$_ct_sbf_f" 2>/dev/null)"; then
					if grep -q 'pie executable\|executable' <<<"$(file "$_ct_sbf_f" 2>/dev/null)"; then
						patchelf --set-interpreter "$_ct_sbf_ld" --set-rpath "$_ct_sbf_rpath" "$_ct_sbf_f" 2>/dev/null || true
					else
						patchelf --set-rpath "$_ct_sbf_rpath" "$_ct_sbf_f" 2>/dev/null || true
					fi
				fi
			done
		fi
		unset _ct_sbf_glibc _ct_sbf_zlib _ct_sbf_gcc _ct_sbf_rpath _ct_sbf_ld _ct_sbf_f
	fi
	export SBF_SDK_PATH="$_CT_WORKSPACE_ROOT/solana-sbf-sdk"
	export RUSTC="$_ct_sbf_pt/rust/bin/rustc"
	export PATH="$_ct_sbf_pt/rust/bin:$_ct_sbf_pt/llvm/bin:$PATH"
	_ct_detect_summary "solana-sbf-sdk (SBF_SDK_PATH + platform-tools)"
	unset _ct_sbf_pt
fi

# --- Cairo corelib vendoring ---
# The codetracer-cairo-recorder shells out to cairo-lang-compiler which
# needs the Cairo stdlib (`corelib`) at compile time.  The corelib is
# distributed separately from the recorder; we vendor it as a sibling
# checkout (`cairo-corelib-vendor`) pinned to the Cairo release matching
# the recorder's `cairo-lang-compiler = "2.17.0-rc.4"` dependency.  The
# corelib lives at `<sibling>/corelib/src` per the upstream layout.
if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -d "$_CT_WORKSPACE_ROOT/cairo-corelib-vendor/corelib/src" ]; then
	export CAIRO_CORELIB_DIR="$_CT_WORKSPACE_ROOT/cairo-corelib-vendor/corelib/src"
	_ct_detect_summary "cairo-corelib-vendor (CAIRO_CORELIB_DIR exported)"
fi

# --- Blockchain / VM recorder siblings ---
# Each blockchain recorder builds a binary at target/release/codetracer-<name>-recorder.
# We prepend to PATH so `ct` uses the same findTool PATH search in development as
# it does on end-user machines.
#
# We ALSO export the per-recorder CODETRACER_<NAME>_RECORDER_PATH env var.  Some
# column-aware ViewModel tests (e.g. test_column_move_vm.nim,
# test_column_polkavm_vm.nim) deliberately require an explicit
# CODETRACER_<NAME>_RECORDER_PATH opt-in with NO PATH/sibling fallback, so a
# legacy non-column-aware recorder can't silently surface column=None.  Pointing
# the var at the built sibling (which on the workspace branches carries the
# column-aware tracer) makes those tests RUN instead of skipping, in CI and
# locally, while `ct` itself still resolves the recorder via the PATH entry
# above (same as end users).
for _ct_bc_name in cairo cardano circom evm flow fuel leo miden move polkavm solana ton native; do
	_ct_bc_repo="codetracer-${_ct_bc_name}-recorder"
	_ct_bc_bin="target/release/codetracer-${_ct_bc_name}-recorder"
	if [ -n "$_CT_WORKSPACE_ROOT" ] && [ -x "$_CT_WORKSPACE_ROOT/$_ct_bc_repo/$_ct_bc_bin" ]; then
		export PATH="$_CT_WORKSPACE_ROOT/$_ct_bc_repo/target/release:$PATH"
		_ct_bc_var="CODETRACER_$(printf '%s' "$_ct_bc_name" | tr '[:lower:]' '[:upper:]')_RECORDER_PATH"
		export "$_ct_bc_var=$_CT_WORKSPACE_ROOT/$_ct_bc_repo/$_ct_bc_bin"
		_ct_detect_summary "$_ct_bc_repo (release build)"
	fi
done
unset _ct_bc_name _ct_bc_repo _ct_bc_bin _ct_bc_var

# --- Cadence Go helper ---
# The Cadence/Flow recorder needs the cadence-trace-helper Go binary.
# Build it if the source exists and the binary is missing or outdated.
_ct_flow_repo="$_CT_WORKSPACE_ROOT/codetracer-flow-recorder"
if [ -d "$_ct_flow_repo/go-helper" ] && [ -n "${CODETRACER_FLOW_RECORDER_PATH:-}" ]; then
	_ct_cadence_helper="$_ct_flow_repo/target/debug/cadence-trace-helper"
	if [ ! -x "$_ct_cadence_helper" ] || [ "$_ct_flow_repo/go-helper/main.go" -nt "$_ct_cadence_helper" ]; then
		mkdir -p "$_ct_flow_repo/target/debug"
		if command -v go >/dev/null 2>&1; then
			(cd "$_ct_flow_repo/go-helper" && go build -o "$_ct_cadence_helper" . 2>/dev/null) &&
				_ct_detect_summary "cadence-trace-helper (built)" || true
		fi
	fi
	if [ -x "$_ct_cadence_helper" ]; then
		export CADENCE_HELPER_BIN="$_ct_cadence_helper"
		export PATH="$_ct_flow_repo/target/debug:$PATH"
	fi
fi
unset _ct_flow_repo _ct_cadence_helper

# ---------------------------------------------------------------------------
# Backward compatibility: derive _PRESENT=1 from `command -v` on PATH.
# These are used by tests that conditionally skip when a recorder isn't available.
# ---------------------------------------------------------------------------
command -v ct-native-replay &>/dev/null && export CODETRACER_RR_BACKEND_PRESENT=1
command -v wazero &>/dev/null && export CODETRACER_WASM_RECORDER_PRESENT=1

# Note: Python interpreter detection was removed. The Python recorder is now
# invoked as a standalone binary (codetracer-python-recorder) found via PATH,
# just like every other recorder. The venv setup in the nix shell hook handles
# installing the module and placing the binary on PATH.

# ---------------------------------------------------------------------------
# Print summary to stderr (unless DETECT_SIBLINGS_QUIET=1)
# ---------------------------------------------------------------------------
if [ -z "${DETECT_SIBLINGS_QUIET:-}" ] && [ -n "$_CT_DETECTED_SIBLINGS" ]; then
	echo "$_CT_DETECTED_SIBLINGS" >&2
fi

# Clean up temporary variables (don't pollute the caller's namespace).
unset _CT_ROOT_DIR _CT_WORKSPACE_ROOT _CT_DETECTED_SIBLINGS
unset _ct_parent _ct_grandparent
unset -f _ct_try_workspace_root _ct_detect_summary
