#!/usr/bin/env bash
# NOT-A-CI-GATE: a command prefix the justfile's rq variables and scripts/build-siblings.sh name, not a check; ci/test/runquota-bridge-test.sh is the gate over it.
# runquota-bridge.sh -- put a heavy command under a RunQuota lease when one is available.
#
# The `test` / `test-serial` verbs and their helpers are the same as in codetracer-native-backend's
# scripts/runquota-bridge.sh, so the recipes of the two repositories size test runs alike; the
# NESTED rules below are this repository's, because codetracer's build-siblings runs other
# repositories' recipes inside its own lease.
#
#   runquota-bridge.sh run       [FLAGS] -- CMD [ARG...]   adapter verb: the grant is written into
#                                                          the command line (cargo nextest -j N)
#   runquota-bridge.sh jobserver [FLAGS] -- CMD [ARG...]   jobserver verb: cargo and the rustc it
#                                                          starts follow a jobserver of N tokens
#   runquota-bridge.sh test      [FLAGS] -- cargo nextest run ... | cargo test ...
#                                                          two leases: the compile under `jobserver`,
#                                                          then the tests under `run` at a fixed width
#   runquota-bridge.sh test-serial [FLAGS] -- cargo nextest run --profile single ...
#                                                          the same, with the tests' lease at width 1
#   runquota-bridge.sh active VERB                         exit 0 if VERB would take a lease
#
# WHY A TEST RUN TAKES TWO LEASES. `cargo nextest run` and `cargo test` compile first and then run
# tests. The `run` verb's nextest adapter bounds only the second phase: nextest's `-j` is the number
# of TESTS at once, and the compile nextest starts gets no width from it (one rustc per core under a
# lease of N). One `jobserver` lease with the test count taken from its RUNQUOTA_RUN_WIDTH would
# also be bounded: cargo and rustc follow its tokens, and the daemon never narrows a lease below the
# width it granted, which is the width that variable carries. The bridge splits the run anyway, so
# that the compile can be given only the command's build options: nextest refuses `--no-run` next to
# runner options, and a single command cannot drop them from its build alone.
# So `test` first runs the compile alone under `runquota jobserver FLAGS`: the command's prefix up
# to `nextest run` (or cargo's `test`), `--no-run`, and only the command's BUILD options (package
# and target selection, features, profile, target, manifest, config). Everything else is left out:
# nextest refuses `--no-run` together with runner options such as `--no-fail-fast` or `--max-fail`,
# warns about others, and filters select tests, not what is built. A command that already says
# `--no-run` is all compile and runs under the jobserver alone; `cargo test --doc` has no separate
# compile and skips this phase.
# Then it runs CMD under `runquota run FLAGS` (`test-serial`: `--width 1`), where an in-lease step
# writes the grant (RUNQUOTA_RUN_WIDTH) into the command line, never the environment, so tests that
# start their own cargo or test runs inherit nothing from it:
#   * nextest: `--test-threads=N` and `--build-jobs=J`, or an explicit -j / --test-threads /
#     --build-jobs capped; N is the smaller of the grant and a positive NEXTEST_TEST_THREADS the
#     caller set;
#   * cargo test: `-j J` (or an explicit one capped), and libtest's `--test-threads=N` first after
#     cargo's `--` (or an explicit one capped); N is the smaller of the grant and a positive
#     RUST_TEST_THREADS the caller set;
#   * J is the smaller of the grant and a positive CARGO_BUILD_JOBS the caller set (CI lowers it
#     so that links do not run out of memory).
# nextest's reuse-build runs (--archive-file, --binaries-metadata, --cargo-metadata) compile
# nothing and skip the compile phase. cargo's global options before the subcommand
# (`cargo --locked nextest run`) are recognised and kept in both phases.
#   `test-serial` makes the test count 1 whatever the lease or an RQ prefix grants.
# The compile's exit status is the command's when the compile fails. A command of neither shape runs
# as one `run` lease.
#
# It `exec`s either `runquota VERB FLAGS -- CMD` or plain `CMD`, so the command's output (a `$(...)`
# capture stays clean) and exit status are untouched, and where RunQuota is absent the command runs
# exactly as before. Several checkouts, agent sessions and CI jobs on one host each assume every core
# is theirs; under a lease the command takes its slots from one shared budget, waits its turn, and
# runs at the granted width. The idiom is documented in
# reprobuild/docs/user-guide/runquota-in-justfiles.md.
#
# CONTROL.  RQ unset    auto: bridge when the installed `runquota` has the verb
#           RQ=          (empty) off: run CMD directly
#           RQ="PREFIX"  any other value replaces `runquota VERB FLAGS --`
#                        (e.g. RQ="runquota run --width 2 --" pins a width)
#
# PROBE THE VERB, NOT THE BINARY: a `runquota` that predates a verb prints usage and exits 0, so a
# bridged recipe would pass without running anything.
#   run        `run --adapter list` prints a table starting `adapters`; takes no lease.
#   jobserver  with no command it prints `runquota jobserver: missing command`; takes no lease.
#
# ONE BRIDGE PER COMMAND CHAIN, at the command that does the work, not around a long script.
#
# NESTED: a command that already runs inside a lease (runquota's own markers: `run` exports
# RUNQUOTA_PARENT_LEASE, `jobserver` exports RUNQUOTA_JOBSERVER_FIFO and clears the other) takes no
# second `run` lease. Measured with runquota 0.1.3 on a 2-slot daemon: `run` inside `run` and `run`
# inside `jobserver` wait behind their own parent for ever, while `jobserver` inside either joins
# the outer jobserver or takes a sub-lease of the outer run. So inside a lease, whatever RQ says:
#   run          applies the width itself: RUNQUOTA_RUN_WIDTH becomes the smaller of the outer
#                grant and a --width the call asked for, and it is written into the command line
#                of the shapes the adapters know (nextest and cargo test as for `test`, Playwright's
#                --workers, nim's --parallelBuild); other commands get only the variable;
#   jobserver    `runquota jobserver`, which joins or sub-leases the outer lease;
#   test         the compile under `runquota jobserver` likewise, then the tests at that width
#                (test-serial: 1) without a lease of their own.
set -uo pipefail

_rq_verb_available() { # <verb>
	command -v runquota >/dev/null 2>&1 || return 1
	# Captured rather than piped into `grep -q`: under pipefail grep's early exit would SIGPIPE the
	# writer and read as "verb absent".
	local out
	case "$1" in
	run)
		out="$(runquota run --adapter list 2>/dev/null </dev/null)" || true
		case "$out" in adapters* | *$'\nadapters'*) return 0 ;; esac
		;;
	jobserver)
		out="$(runquota jobserver 2>&1 </dev/null)" || true
		case "$out" in *"runquota jobserver: missing command"*) return 0 ;; esac
		;;
	esac
	return 1
}

_rq_active() { # <verb>
	if [ "${RQ+set}" = set ]; then [ -n "$RQ" ]; else _rq_verb_available "$1"; fi
}

# _rq_cap_value VALUE WIDTH: VALUE capped at WIDTH; a value that is not a positive number (nextest's
# `num-cpus`, a negative count) becomes WIDTH.
_rq_cap_value() {
	case "$1" in
	'' | *[!0-9]* | 0) printf '%s' "$2" ;;
	*) if [ "$1" -le "$2" ]; then printf '%s' "$1"; else printf '%s' "$2"; fi ;;
	esac
}

# _rq_min_env VAR WIDTH: the smaller of WIDTH and a positive number the caller put in VAR.
_rq_min_env() {
	local c="${!1:-}"
	case "$c" in '' | *[!0-9]* | 0) printf '%s' "$2" ;; *) _rq_cap_value "$c" "$2" ;; esac
}

# _rq_shape CMD...: print `nextest I` or `test I`, I the index of the first argument after
# `nextest run` / cargo's `test` (past `+toolchain` and cargo's global options); print nothing for
# any other command.
_rq_shape() {
	local a=("$@") i=1
	case "${a[0]##*/}" in cargo) ;; *) return 0 ;; esac
	case "${a[1]:-}" in +*) i=2 ;; esac
	# cargo's global options before the subcommand (`cargo --locked nextest run`); these take a value
	# as the next word.
	while case "${a[$i]:-}" in -*) true ;; *) false ;; esac do
		case "${a[$i]}" in --config | -Z | -C | --color) i=$((i + 2)) ;; *) i=$((i + 1)) ;; esac
	done
	if [ "${a[$i]:-}" = nextest ] && [ "${a[$((i + 1))]:-}" = run ]; then
		printf 'nextest %s' "$((i + 2))"
	elif [ "${a[$i]:-}" = test ]; then
		printf 'test %s' "$((i + 1))"
	fi
}

# The options of `cargo nextest run` / `cargo test` that decide WHAT IS BUILT, by whether they take
# a value. Everything else (runner options, filters) is left out of the compile phase.
_RQ_BUILD_FLAGS=" --workspace --all --lib --bins --examples --tests --benches --all-targets
  --all-features --no-default-features -r --release --frozen --locked --offline --ignore-rust-version "
_RQ_BUILD_VALUES=" -p --package --exclude --bin --example --test --bench -F --features --target
  --target-dir --manifest-path --config -Z --cargo-profile "

# _rq_compile_argv CMD...: print, NUL-separated, the compile-only form of a test command (see the
# header); print nothing when the command has no separate compile phase.
_rq_compile_argv() {
	local shape kind at a=("$@") out=() i n=$# pend=0 opt
	shape="$(_rq_shape "$@")"
	[ -n "$shape" ] || return 0
	kind="${shape% *}"
	at="${shape#* }"
	for ((i = at; i < n; i++)); do
		case "${a[$i]}" in --) break ;; --no-run) return 0 ;; esac
		[ "$kind" = test ] && [ "${a[$i]}" = --doc ] && return 0
		# nextest's reuse-build options: the binaries come from an archive or an earlier build, so
		# there is nothing to compile first.
		[ "$kind" = nextest ] && case "${a[$i]}" in
		--archive-file | --archive-file=* | --binaries-metadata | --binaries-metadata=* | \
			--cargo-metadata | --cargo-metadata=*) return 0 ;;
		esac
	done
	out=("${a[@]:0:at}" --no-run)
	for ((i = at; i < n; i++)); do
		opt="${a[$i]}"
		[ "$opt" = -- ] && break
		if [ "$pend" = 1 ]; then
			out+=("$opt")
			pend=0
			continue
		fi
		case "$_RQ_BUILD_FLAGS" in *" $opt "* | *" $opt"$'\n'*)
			out+=("$opt")
			continue
			;;
		esac
		# cargo test's `--profile` is cargo's; nextest's is its own runner profile.
		if case "$_RQ_BUILD_VALUES" in *" $opt "* | *" $opt"$'\n'*) true ;; *) false ;; esac ||
			{ [ "$kind" = test ] && [ "$opt" = --profile ]; }; then
			out+=("$opt")
			pend=1
			continue
		fi
		case "$opt" in
		--*=*)
			case "$_RQ_BUILD_VALUES" in *" ${opt%%=*} "* | *" ${opt%%=*}"$'\n'*) out+=("$opt") ;; esac
			[ "$kind" = test ] && [ "${opt%%=*}" = --profile ] && out+=("$opt")
			;;
		-p?* | -F?* | -Z?*) out+=("$opt") ;;
		esac
	done
	printf '%s\0' "${out[@]}"
}

# _rq_libtest_has_threads ARG...: whether libtest's options (up to its own `--`) set --test-threads.
_rq_libtest_has_threads() {
	local x
	for x in "$@"; do
		case "$x" in --) return 1 ;; --test-threads | --test-threads=*) return 0 ;; esac
	done
	return 1
}

# _test-width [--serial] -- CMD...: runs inside the tests' lease. Writes the grant into the command
# line (see the header).
_rq_test_width() {
	local serial=0
	[ "${1:-}" = --serial ] && {
		serial=1
		shift
	}
	[ "${1:-}" = -- ] && shift
	# g: the grant, empty when there is none (an RQ prefix that is not runquota). The serial form
	# runs one test at a time with or without one; the build jobs follow only a real grant.
	local g="${RUNQUOTA_RUN_WIDTH:-}" shape kind at threads jobs
	case "$g" in '' | *[!0-9]* | 0) g="" ;; esac
	shape="$(_rq_shape "$@")"
	if [ -z "$shape" ] || { [ -z "$g" ] && [ "$serial" = 0 ]; }; then exec "$@"; fi
	kind="${shape% *}"
	at="${shape#* }"
	local a=("$@") n=$# i opt pend="" seen_t=0 seen_j=0 after=0
	if [ "$serial" = 1 ]; then
		threads=1
	elif [ "$kind" = nextest ]; then
		threads="$(_rq_min_env NEXTEST_TEST_THREADS "$g")"
	else threads="$(_rq_min_env RUST_TEST_THREADS "$g")"; fi
	# The build width: the grant, or a smaller CARGO_BUILD_JOBS the caller set (e.g. to keep links
	# from running out of memory).
	jobs=""
	[ -n "$g" ] && jobs="$(_rq_min_env CARGO_BUILD_JOBS "$g")"
	# With no grant there is no build width to write: mark it as already given.
	[ -n "$jobs" ] || seen_j=1
	local out=("${a[@]:0:at}")
	for ((i = at; i < n; i++)); do
		opt="${a[$i]}"
		case "$pend" in
		t)
			out+=("$(_rq_cap_value "$opt" "$threads")")
			pend=""
			continue
			;;
		j)
			out+=("$(_rq_cap_value "$opt" "$jobs")")
			pend=""
			continue
			;;
		esac
		if [ "$after" = 0 ]; then
			if [ "$kind" = nextest ]; then
				case "$opt" in
				-j | --test-threads | --jobs)
					seen_t=1
					pend=t
					;;
				-j=* | --test-threads=* | --jobs=*)
					seen_t=1
					opt="${opt%%=*}=$(_rq_cap_value "${opt#*=}" "$threads")"
					;;
				-j?*)
					seen_t=1
					opt="-j$(_rq_cap_value "${opt#-j}" "$threads")"
					;;
				--build-jobs)
					[ -n "$jobs" ] && pend=j
					seen_j=1
					;;
				--build-jobs=*)
					[ -n "$jobs" ] && opt="--build-jobs=$(_rq_cap_value "${opt#*=}" "$jobs")"
					seen_j=1
					;;
				esac
			else
				case "$opt" in
				-j | --jobs)
					[ -n "$jobs" ] && pend=j
					seen_j=1
					;;
				-j=* | --jobs=*)
					[ -n "$jobs" ] && opt="${opt%%=*}=$(_rq_cap_value "${opt#*=}" "$jobs")"
					seen_j=1
					;;
				-j?*)
					[ -n "$jobs" ] && opt="-j$(_rq_cap_value "${opt#-j}" "$jobs")"
					seen_j=1
					;;
				esac
			fi
			if [ "$opt" = -- ]; then
				after=1
				# The width goes in front of what follows, so a test binary's own arguments stay last.
				if [ "$kind" = nextest ]; then
					[ "$seen_t" = 1 ] || out+=("--test-threads=$threads")
					[ "$seen_j" = 1 ] || out+=("--build-jobs=$jobs")
					out+=("$opt")
				else
					[ "$seen_j" = 1 ] || out+=(-j "$jobs")
					out+=("$opt")
					# libtest's --test-threads goes first among libtest's arguments, ahead of a second
					# `--` after which libtest takes every word as a test name.
					_rq_libtest_has_threads "${a[@]:$((i + 1))}" || out+=("--test-threads=$threads")
				fi
				seen_t=1
				seen_j=1
				continue
			fi
		elif [ "$after" = 1 ] && [ "$kind" = test ]; then
			# libtest's own options, after cargo's `--` and up to libtest's own `--`.
			case "$opt" in
			--) after=2 ;;
			--test-threads) pend=t ;;
			--test-threads=*) opt="--test-threads=$(_rq_cap_value "${opt#*=}" "$threads")" ;;
			esac
		fi
		out+=("$opt")
	done
	if [ "$after" = 0 ]; then
		if [ "$kind" = nextest ]; then
			[ "$seen_t" = 1 ] || out+=("--test-threads=$threads")
			[ "$seen_j" = 1 ] || out+=("--build-jobs=$jobs")
		else
			[ "$seen_j" = 1 ] || out+=(-j "$jobs")
			out+=(-- "--test-threads=$threads")
		fi
	fi
	exec "${out[@]}"
}

if [ "${1:-}" = _test-width ]; then
	shift
	_rq_test_width "$@"
fi

# _nested-width -- CMD...: a nested `run` (see NESTED): writes RUNQUOTA_RUN_WIDTH into the command
# line of Playwright (`... playwright test`: --workers) and nim (`nim c|cpp|...`: --parallelBuild),
# capping an explicit value, as `runquota run`'s adapters do; other commands run unchanged.
if [ "${1:-}" = _nested-width ]; then
	shift
	[ "${1:-}" = -- ] && shift
	w="${RUNQUOTA_RUN_WIDTH:-1}"
	a=("$@")
	out=()
	i=0
	n=$#
	at=-1
	kind=""
	for ((i = 0; i < n - 1; i++)); do
		if [ "${a[$i]##*/}" = playwright ] && [ "${a[$((i + 1))]}" = test ]; then
			at=$((i + 2))
			kind=pw
			break
		fi
	done
	if [ -z "$kind" ] && [ "${a[0]##*/}" = nim ]; then
		case "${a[1]:-}" in c | cc | cpp | objc | js | r | compile*)
			at=2
			kind=nim
			;;
		esac
	fi
	[ -n "$kind" ] || exec "$@"
	# An explicit width anywhere after the subcommand is capped in place; only without one is the
	# flag added.
	seen=0
	pend=0
	for ((i = at; i < n; i++)); do
		case "$kind:${a[$i]}" in pw:--workers | pw:-j | pw:--workers=* | nim:--parallelBuild:* | nim:--parallelBuild=*) seen=1 ;; esac
	done
	for ((i = 0; i < n; i++)); do
		opt="${a[$i]}"
		if [ "$pend" = 1 ]; then
			out+=("$(_rq_cap_value "$opt" "$w")")
			pend=0
			continue
		fi
		if [ "$i" -ge "$at" ]; then
			case "$kind:$opt" in
			pw:--workers | pw:-j) pend=1 ;;
			pw:--workers=*) opt="--workers=$(_rq_cap_value "${opt#*=}" "$w")" ;;
			nim:--parallelBuild:* | nim:--parallelBuild=*) opt="--parallelBuild:$(_rq_cap_value "${opt#--parallelBuild?}" "$w")" ;;
			esac
		fi
		[ "$i" = "$at" ] && [ "$seen" = 0 ] && { case "$kind" in pw) out+=("--workers=$w") ;; nim) out+=("--parallelBuild:$w") ;; esac }
		out+=("$opt")
	done
	# The flag goes right after the subcommand; a command that ends there gets it last.
	[ "$at" = "$n" ] && [ "$seen" = 0 ] && { case "$kind" in pw) out+=("--workers=$w") ;; nim) out+=("--parallelBuild:$w") ;; esac }
	exec "${out[@]}"
fi

if [ "${1:-}" = active ]; then
	[ $# -eq 2 ] || {
		echo "usage: runquota-bridge.sh active VERB" >&2
		exit 2
	}
	case "$2" in test | test-serial) _rq_active run ;; *) _rq_active "$2" ;; esac
	exit $?
fi

verb="${1:-}"
case "$verb" in run | jobserver | test | test-serial) shift ;; *)
	echo "usage: runquota-bridge.sh run|jobserver|test|test-serial [FLAGS] -- CMD [ARG...]" >&2
	exit 2
	;;
esac
flags=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
	flags+=("$1")
	shift
done
[ "${1:-}" = "--" ] || {
	echo "runquota-bridge.sh: missing '--' before the command" >&2
	exit 2
}
shift
[ $# -gt 0 ] || {
	echo "runquota-bridge.sh: missing command" >&2
	exit 2
}

self="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/$(basename -- "${BASH_SOURCE[0]}")"
inner=("$self" _test-width)
[ "$verb" = test-serial ] && inner+=(--serial)
inner+=(--)

# RQ= turns the bridge off, nested or not.
if [ "${RQ+set}" = set ] && [ -z "$RQ" ]; then exec "$@"; fi

if [ -n "${RUNQUOTA_PARENT_LEASE:-}" ] || [ -n "${RUNQUOTA_JOBSERVER_FIFO:-}" ]; then
	# NESTED (see the header). The width: the outer grant, capped by a --width the call asked for
	# (N, or MIN:PREF's PREF; test-serial: 1).
	w="$(_rq_cap_value "${RUNQUOTA_RUN_WIDTH:-}" 1000000)"
	case "${RUNQUOTA_RUN_WIDTH:-}" in '' | *[!0-9]* | 0) w=1 ;; esac
	req=""
	skip=0
	for a in ${flags[@]+"${flags[@]}"}; do
		if [ "$skip" = 1 ]; then
			req="$a"
			skip=0
			continue
		fi
		case "$a" in --width) skip=1 ;; --width=*) req="${a#--width=}" ;; esac
	done
	case "$req" in *:*) req="${req#*:}" ;; esac
	[ -n "$req" ] && w="$(_rq_cap_value "$req" "$w")"
	case "$verb" in
	jobserver)
		_rq_verb_available jobserver && exec runquota jobserver ${flags[@]+"${flags[@]}"} -- "$@"
		exec "$@"
		;;
	run)
		export RUNQUOTA_RUN_WIDTH="$w"
		# Commands that test like `test` (nextest, cargo test) get the width as `test` writes it.
		[ -n "$(_rq_shape "$@")" ] && exec "$self" _test-width -- "$@"
		exec "$self" _nested-width -- "$@"
		;;
	esac
	if _rq_verb_available jobserver; then
		compile=()
		while IFS= read -r -d '' a; do compile+=("$a"); done < <(_rq_compile_argv "$@")
		if [ ${#compile[@]} -gt 0 ]; then
			runquota jobserver ${flags[@]+"${flags[@]}"} -- "${compile[@]}" >&2 || exit $?
		fi
	fi
	export RUNQUOTA_RUN_WIDTH="$w"
	exec "${inner[@]}" "$@"
fi

if [ "${RQ+set}" = set ]; then
	# shellcheck disable=SC2086  # the prefix is a command line on purpose
	case "$verb" in
	test | test-serial) exec $RQ "${inner[@]}" "$@" ;;
	*) exec $RQ "$@" ;;
	esac
fi

case "$verb" in
run | jobserver)
	if _rq_verb_available "$verb"; then
		exec runquota "$verb" ${flags[@]+"${flags[@]}"} -- "$@"
	fi
	exec "$@"
	;;
esac

# test / test-serial: the compile under a jobserver lease, then the tests under a fixed one.
compile=()
while IFS= read -r -d '' a; do compile+=("$a"); done < <(_rq_compile_argv "$@")
if [ ${#compile[@]} -eq 0 ] && [ -n "$(_rq_shape "$@")" ] && _rq_verb_available jobserver; then
	for a in "$@"; do
		case "$a" in
		--) break ;;
		# Already compile-only: the jobserver lease is the whole bound.
		--no-run) exec runquota jobserver ${flags[@]+"${flags[@]}"} -- "$@" ;;
		esac
	done
fi
if [ ${#compile[@]} -gt 0 ] && _rq_verb_available jobserver; then
	# The compile's output is the build's own: cargo writes it to stderr, as the single command
	# would, so a `$(...)` capture of the recipe still sees only the test run's stdout.
	runquota jobserver ${flags[@]+"${flags[@]}"} -- "${compile[@]}" >&2 || exit $?
fi
if _rq_verb_available run; then
	run_flags=(${flags[@]+"${flags[@]}"})
	if [ "$verb" = test-serial ]; then
		# Serial tests: width 1 whatever the compile's flags asked for.
		run_flags=()
		skip=0
		for a in ${flags[@]+"${flags[@]}"}; do
			if [ "$skip" = 1 ]; then
				skip=0
				continue
			fi
			case "$a" in --width) skip=1 ;; --width=*) ;; *) run_flags+=("$a") ;; esac
		done
		run_flags+=(--width 1)
	fi
	exec runquota run ${run_flags[@]+"${run_flags[@]}"} --adapter none -- "${inner[@]}" "$@"
fi
# No `run` verb: the serial form still runs its tests one at a time.
[ "$verb" = test-serial ] && exec "${inner[@]}" "$@"
exec "$@"
