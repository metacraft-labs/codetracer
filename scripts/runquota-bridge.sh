#!/usr/bin/env bash
# NOT-A-CI-GATE: a command prefix the justfile's rq variables name, not a check; ci/test/runquota-bridge-test.sh is the gate over it.
# runquota-bridge.sh -- run a heavy command under a RunQuota lease when one is available.
#
#   runquota-bridge.sh run       [FLAGS] -- CMD [ARG...]   CMD takes a width flag (cargo nextest -j,
#                                                          playwright --workers, nim, nix, ...)
#   runquota-bridge.sh jobserver [FLAGS] -- CMD [ARG...]   CMD follows a GNU make jobserver
#                                                          (plain `cargo`, make, ninja)
#   runquota-bridge.sh test      [FLAGS] -- cargo nextest run ... | cargo test ...
#                                                          two leases: the compile under `jobserver`,
#                                                          then the tests under `run` at a fixed width
#   runquota-bridge.sh test-serial [FLAGS] -- cargo nextest run --profile single ...
#                                                          the same, with the tests' lease at width 1
#   runquota-bridge.sh active VERB                         exit 0 if VERB would take a lease
#
# WHY A TEST RUN TAKES TWO LEASES. `cargo nextest run` and `cargo test` compile first and then run
# tests, and the two phases are bounded by different means:
#   * The compile follows a jobserver: cargo and rustc take a token per job, so a `jobserver` lease
#     bounds it. The `run` verb's nextest adapter cannot: nextest's `-j` is the number of TESTS at
#     once, and the compile nextest starts gets no width from it (one rustc per core under a lease
#     of N).
#   * The tests take no tokens: nextest's test processes and libtest's threads run at a fixed count,
#     so they are bounded only when that count comes from the grant. Without one they run one per
#     core whatever bridge holds the lease.
# One jobserver lease whose granted width also sets the test thread counts would be bounded too:
# the daemon never narrows a lease below its grant, and RUNQUOTA_RUN_WIDTH is that grant. Two leases
# are used because each phase can then be sized on its own (`test-serial` compiles at the granted
# width and holds a single slot while its tests run serially), and because it is the same design
# as the native backend's bridge, which keeps the two repositories' recipes alike.
# So `test` runs the compile phase of `CMD` (`--no-run` and only CMD's build and filter options, see
# _rq_no_run) under `runquota jobserver FLAGS`, then `CMD` under `runquota run FLAGS`
# (`test-serial`: `--width 1`), where an in-lease step sets, from the grant (RUNQUOTA_RUN_WIDTH):
#   * NEXTEST_TEST_THREADS, RUST_TEST_THREADS and CARGO_BUILD_JOBS (anything the second phase still
#     compiles), each unless the caller already set a smaller number;
#   * an explicit -j / --test-threads after `nextest run` (which outranks the variable), cargo
#     test's -j, and libtest's `--test-threads` after a `cargo test ... --`, capped at the grant, as
#     the `run` adapter caps it; a smaller explicit value is kept.
# `test-serial` sizes the tests at 1 even under an RQ override. Inside an outer lease no verb takes a
# second `run` lease (see NESTED below). The compile's exit status is the
# command's when the compile fails. A command of neither shape, or `cargo test --doc`, runs as one
# `run` lease.
#
# It `exec`s either `runquota VERB FLAGS -- CMD` or plain `CMD`, so the command's standard output
# and exit status are untouched (a caller may capture the output with `$(...)`, or test `$?`), and
# where RunQuota is not installed the command runs exactly as it did before.
#
# WHY. Several checkouts, agent sessions and CI jobs on one machine each assume every core is
# theirs, so together they oversubscribe it. Under a lease the command takes its slots from the
# host's shared budget, waits its turn, and runs at the width it was granted. The recipes in the
# justfile reach this through the `rq`, `rq1`, `rqj` and `rqt` variables defined at its top.
#
# CONTROL (environment of whoever runs the recipe).
#   RQ unset     automatic: take a lease when the installed `runquota` has the verb
#   RQ=          (empty) off: run the command directly
#   RQ="PREFIX"  any other value replaces `runquota VERB FLAGS --`, for example
#                RQ="runquota run --width 2 --" to pin a width
#
# PROBE THE VERB, NOT THE BINARY. A `runquota` that predates a verb prints its usage and exits 0
# instead of rejecting the word, so a bridged recipe would "pass" without running anything. The
# probes below ask something only a build that has the verb answers, and neither takes a lease:
#   jobserver  with no command prints `runquota jobserver: missing command`
#   run        `--adapter list` prints a table that starts with `adapters`
#
# ONE BRIDGE PER COMMAND CHAIN, at the command that does the work and not around a whole script:
# a lease is held for the command's whole life. A `run` started inside a `jobserver` would queue
# behind the command that started it, so nest `jobserver` inside `run`, never the reverse.
#
# Documentation of the idiom: the "RunQuota in Justfiles" guide of the reprobuild project.
set -uo pipefail

_rq_verb_available() { # <verb>
	command -v runquota >/dev/null 2>&1 || return 1
	# Captured rather than piped into `grep -q`: under pipefail grep's early exit would
	# SIGPIPE the writer and read as "verb absent".
	local out
	case "$1" in
	jobserver)
		out="$(runquota jobserver 2>&1 </dev/null)" || true
		case "${out}" in *'runquota jobserver: missing command'*) return 0 ;; esac
		;;
	run)
		out="$(runquota run --adapter list 2>/dev/null </dev/null)" || true
		case "${out}" in adapters* | *$'\nadapters'*) return 0 ;; esac
		;;
	esac
	return 1
}

# 0 when VERB would take a lease under the current RQ setting.
_rq_active() { # <verb>
	if [ "${RQ+set}" = set ]; then
		[ -n "${RQ}" ]
	else
		_rq_verb_available "$1"
	fi
}

# _rq_cap_var NAME WIDTH: set NAME to WIDTH unless it already holds a positive number <= WIDTH.
_rq_cap_var() {
	local c="${!1:-}"
	case "${c}" in
	'' | *[!0-9]* | 0) export "$1=$2" ;;
	*) [ "${c}" -le "$2" ] || export "$1=$2" ;;
	esac
}

# _rq_cap_value VALUE WIDTH: VALUE capped at WIDTH; a value that is not a positive number (nextest's
# `num-cpus`, a negative count) becomes WIDTH.
_rq_cap_value() {
	case "$1" in
	'' | *[!0-9]* | 0) printf '%s' "$2" ;;
	*) if [ "$1" -le "$2" ]; then printf '%s' "$1"; else printf '%s' "$2"; fi ;;
	esac
}

# _rq_sub CMD...: the index of CMD's test subcommand and its kind, "INDEX KIND" with KIND `nextest`
# (`cargo [+tc] nextest run`, INDEX at `run`) or `test` (`cargo [+tc] test`); nothing for any other
# command.
_rq_sub() {
	local i=1 a=("$@")
	case "${a[0]##*/}" in cargo) ;; *) return 0 ;; esac
	[ $# -gt 1 ] && case "${a[1]}" in +*) i=2 ;; esac
	if [ "${a[$i]:-}" = nextest ] && [ "${a[$((i + 1))]:-}" = run ]; then
		echo "$((i + 1)) nextest"
	elif [ "${a[$i]:-}" = test ]; then
		echo "${i} test"
	fi
}

# _rq_no_run CMD...: print the compile phase of CMD, NUL-separated: CMD up to its test subcommand,
# `--no-run`, and of CMD's options only those that choose WHAT is built or which tests are selected
# (cargo's package, target, feature, profile and manifest options; nextest's filtersets). Runner
# options are left out: nextest rejects `--no-run` with `--no-fail-fast`, `--fail-fast` and
# `--max-fail` (exit 2, measured with nextest 0.9.114 and 0.9.143) and warns about others such as
# `-j` and `--retries`. Positional test-name filters and everything after `--` belong to the test
# run. An option this list does not know is left out too: whatever it changes is then compiled in
# the tests' lease, which CARGO_BUILD_JOBS bounds. Prints nothing when CMD is neither shape, or is
# `cargo test --doc` (doc tests compile as they run, and `--doc --no-run` exits 101).
_rq_no_run() {
	local sub idx kind
	sub="$(_rq_sub "$@")"
	[ -n "${sub}" ] || return 0
	idx="${sub% *}"
	kind="${sub#* }"
	local a=("$@") out=() i n=$# pend=0 opt
	out=("${a[@]:0:$((idx + 1))}" --no-run)
	# Options that take a value (`--opt V`, `--opt=V`, short ones also `-oV`), and bare flags.
	local takes=' -p --package --exclude --bin --example --test --bench -F --features --target --target-dir --manifest-path --config -Z --color --lockfile-path --artifact-dir '
	local flags=' --workspace --all --lib --bins --examples --tests --benches --all-targets --all-features --no-default-features --release --frozen --locked --offline --ignore-rust-version --timings -v --verbose -q --quiet --keep-going '
	if [ "${kind}" = nextest ]; then
		takes="${takes}--cargo-profile --build-jobs -E --filterset --filter-expr --run-ignored --partition "
		flags="${flags}--cargo-quiet --cargo-verbose --ignore-default-filter "
	else
		takes="${takes}--profile -j --jobs "
		flags="${flags}-r "
	fi
	for ((i = idx + 1; i < n; i++)); do
		opt="${a[$i]}"
		if [ "${pend}" = 1 ]; then
			out+=("${opt}")
			pend=0
			continue
		fi
		[ "${opt}" = -- ] && break
		[ "${kind}" = test ] && [ "${opt}" = --doc ] && return 0
		case "${opt}" in
		--*=*) case "${takes}" in *" ${opt%%=*} "*) out+=("${opt}") ;; esac ;;
		-[pFZEj]?*) case "${takes}" in *" ${opt:0:2} "*) out+=("${opt}") ;; esac ;;
		-*)
			case "${takes}" in
			*" ${opt} "*)
				out+=("${opt}")
				pend=1
				;;
			*) case "${flags}" in *" ${opt} "*) out+=("${opt}") ;; esac ;;
			esac
			;;
		esac
	done
	printf '%s\0' "${out[@]}"
}

# _test-width [--serial] -- CMD...: runs inside the tests' lease. Sizes the test runner by the grant,
# or at 1 for `--serial` (test-serial), whatever the lease or an RQ override granted.
_rq_test_width() { # <serial:0|1> CMD...
	local w="${RUNQUOTA_RUN_WIDTH:-}"
	if [ "$1" = 1 ]; then
		w=1
		export RUNQUOTA_RUN_WIDTH=1
	fi
	shift
	case "${w}" in '' | *[!0-9]* | 0) exec "$@" ;; esac # no grant (RQ override without runquota): unchanged
	_rq_cap_var NEXTEST_TEST_THREADS "${w}"
	_rq_cap_var RUST_TEST_THREADS "${w}"
	_rq_cap_var CARGO_BUILD_JOBS "${w}"
	# Cap an explicit width: before a `--`, nextest's -j / --test-threads and cargo test's -j (its
	# build jobs); after it, libtest's --test-threads for `cargo test` (nextest's binaries get what
	# follows `--` as their own arguments, and nextest sets their threads itself).
	local sub idx=-1 kind=""
	sub="$(_rq_sub "$@")"
	if [ -n "${sub}" ]; then
		idx="${sub% *}"
		kind="${sub#* }"
	fi
	local out=() i=0 after=0 pend="" a
	for a in "$@"; do
		if [ -n "${pend}" ]; then
			a="$(_rq_cap_value "${a}" "${w}")"
			pend=""
		elif [ -n "${kind}" ] && [ "${i}" -gt "${idx}" ]; then
			if [ "${after}" = 0 ]; then
				case "${a}" in
				--) after=1 ;;
				-j | --test-threads | --jobs) pend=1 ;;
				-j=* | --test-threads=* | --jobs=*) a="${a%%=*}=$(_rq_cap_value "${a#*=}" "${w}")" ;;
				-j?*) a="-j$(_rq_cap_value "${a#-j}" "${w}")" ;;
				esac
			elif [ "${kind}" = test ]; then
				case "${a}" in
				--test-threads) pend=1 ;;
				--test-threads=*) a="--test-threads=$(_rq_cap_value "${a#*=}" "${w}")" ;;
				esac
			fi
		fi
		out+=("${a}")
		i=$((i + 1))
	done
	exec "${out[@]}"
}

if [ "${1:-}" = _test-width ]; then
	shift
	serial=0
	[ "${1:-}" = --serial ] && serial=1 && shift
	[ "${1:-}" = "--" ] && shift
	[ $# -gt 0 ] || {
		echo "runquota-bridge.sh: missing command" >&2
		exit 2
	}
	_rq_test_width "${serial}" "$@"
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
case "${verb}" in
jobserver | run | test | test-serial) shift ;;
*)
	echo "usage: runquota-bridge.sh {run|jobserver|test|test-serial} [FLAGS] -- CMD [ARG...]" >&2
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

# RQ= turns the bridge off, nested or not.
if [ "${RQ+set}" = set ] && [ -z "${RQ}" ]; then
	exec "$@"
fi

# NESTED: an outer bridge already holds a lease for this process tree (`run` and `jobserver` both
# export RUNQUOTA_RUN_WIDTH; without a daemon neither does). A second `run` lease inside it waits on
# the host behind its own parent: measured with runquota 0.1.3 on a 2-slot daemon, `run` inside
# `run` and `run` inside `jobserver` both hang, while a `jobserver` inside either joins it (a
# jobserver) or takes a sub-lease of it (a run). So, inside a lease, whatever RQ says:
#   run          runs the command in the outer lease, with its RUNQUOTA_RUN_WIDTH;
#   jobserver    `runquota jobserver`, which joins or sub-leases the outer lease;
#   test         the compile likewise under `runquota jobserver`, then the tests sized by the outer
#                width (test-serial: 1) without a lease of their own.
if [ -n "${RUNQUOTA_RUN_WIDTH:-}" ]; then
	case "${verb}" in
	run) exec "$@" ;;
	jobserver)
		if _rq_verb_available jobserver; then
			exec runquota jobserver ${flags[@]+"${flags[@]}"} -- "$@"
		fi
		exec "$@"
		;;
	esac
	if _rq_verb_available jobserver; then
		no_run=()
		while IFS= read -r -d '' a; do no_run+=("${a}"); done < <(_rq_no_run "$@")
		if [ ${#no_run[@]} -gt 0 ]; then
			runquota jobserver ${flags[@]+"${flags[@]}"} -- "${no_run[@]}" >&2 || exit $?
		fi
	fi
	if [ "${verb}" = test-serial ]; then
		exec "${self}" _test-width --serial -- "$@"
	fi
	exec "${self}" _test-width -- "$@"
fi

if [ "${RQ+set}" = set ]; then
	if [ -n "${RQ}" ]; then
		# shellcheck disable=SC2086 # the prefix is a command line on purpose
		case "${verb}" in
		test) exec ${RQ} "${self}" _test-width -- "$@" ;;
		test-serial) exec ${RQ} "${self}" _test-width --serial -- "$@" ;;
		*) exec ${RQ} "$@" ;;
		esac
	fi
	exec "$@"
fi

case "${verb}" in
run | jobserver)
	if _rq_verb_available "${verb}"; then
		exec runquota "${verb}" ${flags[@]+"${flags[@]}"} -- "$@"
	fi
	exec "$@"
	;;
esac

# test / test-serial: the compile under a jobserver lease, then the tests under a fixed one.
if _rq_verb_available jobserver; then
	no_run=()
	while IFS= read -r -d '' a; do no_run+=("${a}"); done < <(_rq_no_run "$@")
	if [ ${#no_run[@]} -gt 0 ]; then
		# The compile's output is the build's own: cargo writes it to stderr, as the single command
		# would, so a `$(...)` capture of the recipe still sees only the test run's stdout.
		runquota jobserver ${flags[@]+"${flags[@]}"} -- "${no_run[@]}" >&2 || exit $?
	fi
fi
if _rq_verb_available run; then
	run_flags=(${flags[@]+"${flags[@]}"})
	if [ "${verb}" = test-serial ]; then
		# Serial tests: width 1 whatever the compile's flags asked for.
		run_flags=()
		skip=0
		for a in ${flags[@]+"${flags[@]}"}; do
			if [ "${skip}" = 1 ]; then
				skip=0
				continue
			fi
			case "${a}" in --width) skip=1 ;; --width=*) ;; *) run_flags+=("${a}") ;; esac
		done
		run_flags+=(--width 1)
	fi
	serial=()
	[ "${verb}" = test-serial ] && serial=(--serial)
	exec runquota run ${run_flags[@]+"${run_flags[@]}"} --adapter none -- "${self}" _test-width ${serial[@]+"${serial[@]}"} -- "$@"
fi
exec "$@"
