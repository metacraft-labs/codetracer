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
# the outer jobserver or takes a sub-lease of the outer run. RQ= still turns the bridge off here;
# an RQ prefix is not applied inside a lease. So:
#   jobserver    `runquota jobserver`, which joins or sub-leases the outer lease;
#   run, test    inside an outer `run` lease, the same call again under a `runquota jobserver`
#                sub-lease of it; inside a jobserver, a test's compile joins it, and the command
#                (a test's tests) runs at 1 + the tokens it can take from it without waiting, up to
#                its --width (test-serial: 1), returning them when it exits (_rq_with_tokens). The
#                width is written into the command lines the adapters know (nextest and cargo test
#                as for `test`, Playwright's --workers, nim's --parallelBuild) and is in
#                RUNQUOTA_RUN_WIDTH for the others.
# The limit, measured with runquota 0.1.3: the 1 is the slot of the job the call is, as in GNU
# make's protocol, where the jobserver-aware parent (make, cargo, ninja) took a token to start it;
# commands that a parent which takes no tokens starts at once (a shell's `a & b`, `xargs -P`, a test
# runner's workers, a `make -jN` or `ninja -jN` with its own width) each count that slot, so between
# them they can run wider than the grant. Calls started in parallel under an outer `run` lease are
# bounded between them: each takes its own jobserver sub-lease, and the daemon divides the parent's
# grant among its sub-leases, queueing one whose minimum does not fit until a sibling releases
# (measured with runquota 0.1.3 and at runquota 9427b53: two parallel calls under a 3-slot run ran
# one after the other at width 3).
# Where it uses less than it could: a nested call inside another nested call gets the tokens the
# outer one left, often none, so it runs at 1; and a call whose MAKEFLAGS no longer names the lease's
# FIFO (a `make -jN` in between serves its own slots) runs at 1.
# A nested `run` of a jobserver client (make, gmake, ninja, or cargo other than a test run) takes no
# tokens: the command takes them from the jobserver itself, as many as it can use, and tokens the
# bridge held would only starve it. It is exec'd as it would be at top level, and RUNQUOTA_RUN_WIDTH
# keeps the outer width, so a bridge call under that make is sized as it would be without this one.
# The client is recognised by the command's first word only: a client behind a wrapper (`env ...
# make`, `nix develop -c make`, `just ...`) is not recognised, and the bridge takes tokens for it.
# A client that does not read a `fifo:` jobserver (GNU make before 4.4, ninja before 1.13) runs
# at its own width, as at top level.
# Signals: a call that took no tokens `exec`s its command, so a signal reaches the command directly.
# A call that holds tokens runs the command as its child and forwards TERM, INT and HUP to it, then
# waits for it, returns the tokens and exits with the command's status, or, when the command died of
# the forwarded signal, dies of that signal itself, so a calling shell loop stops as it would have.
# A Ctrl-C at a terminal reaches the command twice (once from the terminal, once forwarded), so a
# command that treats a second interrupt as a request to stop at once does that. A SIGKILL of the
# bridge cannot be trapped: the tokens it held are lost until the jobserver ends, and the command, no
# longer waited for, runs on.
#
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

# _rq_with_tokens WANT CMD...: run CMD at 1 + the tokens it can take, up to WANT, from the jobserver
# it runs in (RUNQUOTA_JOBSERVER_FIFO), with that width in RUNQUOTA_RUN_WIDTH, and exit with CMD's
# status. The 1 is the slot of the job this call is, as in GNU make's jobserver protocol: the
# jobserver-aware parent that started it (make, cargo, ninja) took a token for it, or used its own
# implicit one. Tokens are taken without waiting, so a busy jobserver gives width 1, never a wait.
# Tokens are taken only while MAKEFLAGS still names that FIFO, as runquota's own nested jobserver
# checks: a `make -jN` in between serves its own slots, which are not the lease's, and the call then
# runs at width 1. With no jobserver at all (a re-entered call whose jobserver got no lease) CMD runs
# at WANT.
#   Taking tokens needs bash 4.3: `{var}` descriptors are 4.1, and before 4.3 `trap - INT` in a
# background subshell leaves SIGINT ignored (measured with the bash:4.1, 4.2 and 4.3 images), so the
# command could not be interrupted. An older bash takes none and runs at width 1.
#   No token taken: CMD is exec'd, exactly as at top level. Its descriptors, including any a
# pipe-based jobserver passes on (`--jobserver-auth=R,W`), and its signals are its own.
#   Tokens taken: the FIFO is held on a descriptor bash picks ({var}, never a fixed number that could
# be one the caller passed on), which CMD does not inherit. CMD runs as a child, and TERM, INT and HUP
# are forwarded to it: bash runs a trap only after the child it waits for exits, so without that a
# signal to this script would not stop CMD.
#   bash runs a pending trap between any two commands, also between the parts of an `a && b` list.
# Until CMD's pid is known the signal handlers therefore only record the signal (_RQ_SIG): a handler
# that acted itself could run after `read` took a token and before the token was recorded, or after
# CMD was started and before its pid was known. The main flow acts on a recorded signal where its
# state is whole: before CMD starts, the tokens are returned and the call dies of the signal; right
# after CMD's pid is known, the signal is forwarded to it. From then on the handler forwards each
# signal itself, the moment bash runs it: a signal recorded for the main flow to forward later
# could arrive after the flow's last check and before `wait` blocks, and would then not reach CMD
# until CMD ended by itself. _RQ_SIG has one slot and keeps the FIRST signal recorded: of two
# different signals before the pid is known, the second is dropped, and the call ends by the first.
#   `wait` returns early (status > 128) when a trapped signal arrives, and in a burst of signals it
# can return before the handler for the latest one has run. So whether to wait again is decided by
# bash's job table, not by the handlers: while it lists CMD as running, the call waits again. Once
# CMD has been reaped, bash keeps its status and one more `wait` returns it. Only then are the
# tokens written back; the call exits with CMD's status, or dies of the forwarded signal when CMD
# died of it.
_RQ_TOKS=""
_RQ_FD=""
_RQ_CHILD=""
_RQ_SIG=""
_RQ_FWD=""
# _rq_note_signal SIG: the INT/HUP/TERM handler. Before CMD's pid is known it only records SIG,
# keeping the first one; after that it forwards SIG at once.
_rq_note_signal() {
	if [ -n "$_RQ_CHILD" ]; then
		_rq_forward "$1"
	elif [ -z "$_RQ_SIG" ]; then
		_RQ_SIG="$1"
	fi
}
# _rq_return_tokens: write the tokens back. _RQ_TOKS is cleared first, so a second call (a signal
# handled during the first) cannot return them twice.
_rq_return_tokens() {
	local toks="$_RQ_TOKS"
	_RQ_TOKS=""
	if [ -n "$toks" ] && [ -n "$_RQ_FD" ]; then
		printf "%s" "$toks" 2>/dev/null 1>&"$_RQ_FD"
	fi
}
# _rq_die SIG: end this script by SIG, as the command died, so that a caller that checks how its
# child ended (a shell loop under Ctrl-C) sees the signal and not an exit status.
_rq_die() {
	trap - "$1"
	kill -s "$1" "$$"
	# Not reached unless SIG is blocked or ignored here.
	case "$1" in INT) exit 130 ;; HUP) exit 129 ;; *) exit 143 ;; esac
}
# _rq_child_running: whether bash's job table lists CMD as running. A child that has exited but not
# yet been reaped is still listed (its pid cannot be reused until it is reaped); a reaped one is not,
# and its pid may already belong to another process. A failed fork for the `$(jobs -rp)` (a process
# limit) answers "running": answering "exited" would end the wait while CMD runs on.
_rq_child_running() {
	local list p
	list="$(jobs -rp)" || return 0
	for p in $list; do
		[ "$p" = "$_RQ_CHILD" ] && return 0
	done
	return 1
}
# _rq_forward SIG: send SIG to CMD while the job table lists it running, and record it among the
# signals forwarded (_RQ_FWD): the call dies of whichever of them CMD died of. bash runs pending
# handlers in its own order (a HUP before a TERM that came first), so the last one forwarded is not
# necessarily the one CMD died of.
_rq_forward() {
	case " $_RQ_FWD " in *" $1 "*) ;; *) _RQ_FWD="$_RQ_FWD $1" ;; esac
	_rq_child_running && kill -s "$1" "$_RQ_CHILD" 2>/dev/null
	return 0
}
_rq_with_tokens() {
	local want="$1" t k=0 rc=127 fifo="${RUNQUOTA_JOBSERVER_FIFO:-}" n
	shift
	case "$want" in '' | *[!0-9]* | 0) want=1 ;; esac
	if [ "$want" -gt 1 ] && [ -p "$fifo" ] &&
		{ [ "${BASH_VERSINFO[0]:-0}" -gt 4 ] || { [ "${BASH_VERSINFO[0]:-0}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -ge 3 ]; }; }; then
		case " ${MAKEFLAGS:-} " in
		*" --jobserver-auth=fifo:$fifo "*)
			trap '_rq_note_signal INT' INT
			trap '_rq_note_signal HUP' HUP
			trap '_rq_note_signal TERM' TERM
			if exec {_RQ_FD}<>"$fifo"; then
				while [ $((k + 1)) -lt "$want" ] && [ -z "$_RQ_SIG" ] &&
					IFS= read -r -n 1 -t 0.05 -u "$_RQ_FD" t && [ -n "$t" ]; do
					_RQ_TOKS="$_RQ_TOKS$t"
					k=$((k + 1))
				done
			else
				_RQ_FD=""
			fi
			;;
		esac
	fi
	# A signal while the tokens were being taken: nothing has started, so give them back and stop.
	if [ -n "$_RQ_SIG" ]; then
		_rq_return_tokens
		_rq_die "$_RQ_SIG"
	fi
	# No jobserver at all (the second pass of a call whose jobserver got no lease): the outer width.
	[ -p "$fifo" ] || k=$((want - 1))
	export RUNQUOTA_RUN_WIDTH=$((k + 1))
	if [ -z "$_RQ_TOKS" ]; then
		[ -n "$_RQ_FD" ] && exec {_RQ_FD}<&-
		trap - INT HUP TERM
		# A signal recorded since the check above, before the handlers were removed.
		[ -z "$_RQ_SIG" ] || _rq_die "$_RQ_SIG"
		exec "$@"
	fi
	# Explicit `0<&0`: without job control bash gives a background command /dev/null as its input.
	# The subshell restores INT, which bash ignores in a background command, so the command can be
	# interrupted as it could be when exec'd.
	(
		trap - INT
		exec {_RQ_FD}<&-
		exec "$@"
	) 0<&0 &
	_RQ_CHILD=$!
	# A signal recorded before the pid was known goes to the command now; any later one the handler
	# forwards itself.
	if [ -n "$_RQ_SIG" ]; then
		n="$_RQ_SIG"
		_RQ_SIG=""
		_rq_forward "$n"
	fi
	# Wait while the job table lists the command as running (see above): a `wait` cut short by a
	# signal returns > 128 with the command still listed. A limit of bash's `wait`, measured with
	# bash 5.1, 5.2 and 5.3: when two different signals arrive together while it blocks, only the
	# handler of the later one runs, so only that one is forwarded.
	while :; do
		wait "$_RQ_CHILD"
		n=$?
		[ "$n" = 127 ] || rc=$n
		[ "$n" -gt 128 ] && _rq_child_running && continue
		break
	done
	# The loop may have left on a `wait` that a signal cut short just as the command exited: one more
	# `wait` returns the command's own status, which bash keeps once it has reaped it (127: it was
	# already taken, and the one taken stands).
	wait "$_RQ_CHILD" 2>/dev/null
	n=$?
	[ "$n" = 127 ] || rc=$n
	_rq_return_tokens
	trap - INT HUP TERM
	# CMD died of a signal that was forwarded to it: die of that one.
	for n in $_RQ_FWD; do
		case "$n:$rc" in INT:130 | HUP:129 | TERM:143) _rq_die "$n" ;; esac
	done
	exit "$rc"
}

if [ "${1:-}" = _test-width ]; then
	shift
	_rq_test_width "$@"
fi

# _nested-width -- CMD...: a nested `run` (see NESTED): writes RUNQUOTA_RUN_WIDTH into the command
# line of Playwright (`... playwright test`: --workers) and nim (`nim c|cpp|r|...`: --parallelBuild),
# capping an explicit value, as `runquota run`'s adapters do; other commands run unchanged.
# Playwright's width may be written --workers N, --workers=N, -j N or -jN. nim's options are
# style-insensitive (--parallelBuild, --parallel_build and --PARALLELBUILD are one option) and end at
# its first positional argument, the file: what follows belongs to the program `nim r` runs.
_rq_nim_opt() { # <arg>: print `parallelbuild` when ARG is nim's --parallelBuild option
	local name="${1#--}"
	[ "$name" != "$1" ] || return 0
	name="${name%%[:=]*}"
	name="${name//_/}"
	[ "$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')" = parallelbuild ] && printf parallelbuild
	return 0
}
if [ "${1:-}" = _nested-width ]; then
	shift
	[ "${1:-}" = -- ] && shift
	w="${RUNQUOTA_RUN_WIDTH:-1}"
	a=("$@")
	out=()
	n=$#
	at=-1
	end=$n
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
			# The options end at the first argument that is not one.
			for ((i = 2; i < n; i++)); do
				case "${a[$i]}" in -*) ;; *)
					end=$i
					break
					;;
				esac
			done
			;;
		esac
	fi
	[ -n "$kind" ] || exec "$@"
	# Playwright's options end at `--`, and the word after an option that takes a value is that
	# value, never an option (`--grep -jx` is a pattern, not a width): isval marks those words. One
	# pass finds both, so a value that is itself `--` (`--grep -- -j8`) does not end the options.
	isval=()
	if [ "$kind" = pw ]; then
		for ((i = at; i < n; i++)); do
			case "${a[$i]}" in
			--)
				end=$i
				break
				;;
			# `playwright test --help` (1.5x): the options that take a value as the next word.
			--workers | -j | -c | --config | --browser | -g | --grep | -gv | --grep-invert | --global-timeout | \
				--max-failures | --output | --project | --repeat-each | --reporter | --retries | --shard | \
				--timeout | --trace | --tsconfig | --test-list | --test-list-invert | --ui-host | --ui-port | \
				--update-source-method)
				isval[i + 1]=1
				i=$((i + 1))
				;;
			esac
		done
	fi
	# An explicit width among the options is capped in place; only without one is the flag added,
	# right after the subcommand.
	seen=0
	for ((i = at; i < end; i++)); do
		[ -n "${isval[$i]:-}" ] && continue
		case "$kind:${a[$i]}" in pw:--workers | pw:-j | pw:--workers=* | pw:-j?*) seen=1 ;; esac
		[ "$kind" = nim ] && [ -n "$(_rq_nim_opt "${a[$i]}")" ] && seen=1
	done
	pend=0
	for ((i = 0; i < n; i++)); do
		opt="${a[$i]}"
		if [ "$pend" = 1 ]; then
			out+=("$(_rq_cap_value "$opt" "$w")")
			pend=0
			continue
		fi
		if [ "$i" -ge "$at" ] && [ "$i" -lt "$end" ] && [ -z "${isval[$i]:-}" ]; then
			case "$kind:$opt" in
			pw:--workers | pw:-j) pend=1 ;;
			pw:--workers=*) opt="--workers=$(_rq_cap_value "${opt#*=}" "$w")" ;;
			pw:-j?*) opt="-j$(_rq_cap_value "${opt#-j}" "$w")" ;;
			nim:*)
				if [ -n "$(_rq_nim_opt "$opt")" ]; then
					case "$opt" in
					*[:=]*) opt="${opt%%[:=]*}:$(_rq_cap_value "${opt#*[:=]}" "$w")" ;;
					*) opt="$opt:$w" ;;
					esac
				fi
				;;
			esac
		fi
		[ "$i" = "$at" ] && [ "$seen" = 0 ] && { case "$kind" in pw) out+=("--workers=$w") ;; nim) out+=("--parallelBuild:$w") ;; esac }
		out+=("$opt")
	done
	# A command that ends at the subcommand gets the flag last.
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
	case "$1" in
	# runquota 0.1.3 takes these options only in their two-word form (`--width=2` is "unknown run
	# argument"), and the nested parsing below reads only that form: split the one-word form.
	--width=* | --stats-key=* | --mem=* | --project=* | --entry-point=*) flags+=("${1%%=*}" "${1#*=}") ;;
	*) flags+=("$1") ;;
	esac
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
	# NESTED (see the header). The width this call asks for: its --width (N, or MIN:PREF's PREF),
	# else the outer grant; test-serial: 1.
	# jf: the flags `runquota jobserver` also takes, with their values.
	req=""
	jf=()
	skip=0
	for a in ${flags[@]+"${flags[@]}"}; do
		if [ -n "$skip" ] && [ "$skip" != 0 ]; then
			jf+=("$a")
			[ "$skip" = width ] && req="$a"
			skip=0
			continue
		fi
		case "$a" in
		--width)
			jf+=("$a")
			skip=width
			;;
		--stats-key | --mem | --project | --entry-point)
			jf+=("$a")
			skip=1
			;;
		--verbose) jf+=("$a") ;;
		esac
	done
	case "$req" in *:*) req="${req#*:}" ;; esac
	want="$(_rq_cap_value "$req" "$(_rq_cap_value "${RUNQUOTA_RUN_WIDTH:-}" 1000000)")"
	case "${RUNQUOTA_RUN_WIDTH:-}" in '' | *[!0-9]* | 0) want="$(_rq_cap_value "$req" 1)" ;; esac
	[ "$verb" = test-serial ] && want=1
	if [ "$verb" = jobserver ]; then
		_rq_verb_available jobserver && exec runquota jobserver ${jf[@]+"${jf[@]}"} -- "$@"
		exec "$@"
	fi
	# Inside an outer `run` lease: a jobserver sub-lease of it, and this same call again inside that
	# jobserver, where it takes its width from tokens. The second pass is marked
	# (RUNQUOTA_BRIDGE_REENTERED): when the jobserver could not take a lease (no daemon answers, or it
	# went away), it runs the call unbridged with RUNQUOTA_PARENT_LEASE still set and no FIFO, and the
	# call must then run its command at the outer width instead of re-entering again.
	if [ -z "${RUNQUOTA_JOBSERVER_FIFO:-}" ] && [ -z "${RUNQUOTA_BRIDGE_REENTERED:-}" ] && _rq_verb_available jobserver; then
		exec runquota jobserver ${jf[@]+"${jf[@]}"} -- env RUNQUOTA_BRIDGE_REENTERED=1 "$self" "$verb" ${flags[@]+"${flags[@]}"} -- "$@"
	fi
	unset RUNQUOTA_BRIDGE_REENTERED
	# Inside a jobserver, a test compiles first, joining it (cargo and rustc take its tokens), before
	# this call holds any tokens; a nested `run` of a test command (nextest, cargo test) does the same.
	if { [ "$verb" != run ] || [ -n "$(_rq_shape "$@")" ]; } && _rq_verb_available jobserver; then
		compile=()
		while IFS= read -r -d '' a; do compile+=("$a"); done < <(_rq_compile_argv "$@")
		if [ ${#compile[@]} -gt 0 ]; then
			runquota jobserver ${jf[@]+"${jf[@]}"} -- "${compile[@]}" >&2 || exit $?
		fi
	fi
	case "$verb" in
	test) _rq_with_tokens "$want" "$self" _test-width -- "$@" ;;
	test-serial) _rq_with_tokens 1 "$self" _test-width --serial -- "$@" ;;
	*)
		# Commands that test like `test` (nextest, cargo test) get the width as `test` writes it.
		if [ -n "$(_rq_shape "$@")" ]; then
			_rq_with_tokens "$want" "$self" _test-width -- "$@"
		fi
		# A jobserver client takes its tokens from the jobserver itself (see NESTED): this call takes
		# none for it and leaves RUNQUOTA_RUN_WIDTH at the outer width, for the bridge calls under it.
		if [ -p "${RUNQUOTA_JOBSERVER_FIFO:-}" ]; then
			case "${1##*/}" in make | gmake | ninja | cargo) exec "$@" ;; esac
		fi
		_rq_with_tokens "$want" "$self" _nested-width -- "$@"
		;;
	esac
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
			case "$a" in --width) skip=1 ;; *) run_flags+=("$a") ;; esac
		done
		run_flags+=(--width 1)
	fi
	exec runquota run ${run_flags[@]+"${run_flags[@]}"} --adapter none -- "${inner[@]}" "$@"
fi
# No `run` verb: the serial form still runs its tests one at a time.
[ "$verb" = test-serial ] && exec "${inner[@]}" "$@"
exec "$@"
