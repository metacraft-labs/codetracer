#!/usr/bin/env bash
# Scripts, tests and recipes stop only the processes they started, by PID —
# never every process on the machine that has a given name or command line.
#
# They used to stop processes with `killall <name>` and `pkill -f <pattern>`,
# which select EVERY process on the host whose name, or command line, matches:
# `just stop` ran `killall -9 node electron db-backend ...`, which ends every
# Node.js program and every other checkout's and user's CodeTracer; the
# DeepReview capture scripts swept up with `pkill -f "review <dir>/review"`. On
# a shared machine those reach other people's and other sessions' processes.
#
# Three parts:
#
# A. scripts/lib/owned-processes.sh, the one way these scripts stop what they
#    started, driven against processes this test starts:
#      1. a PID's own process, its child and a grandchild that was re-parented
#         away (and ignores TERM) are all stopped; a process with the same
#         name that it did not start is not;
#      2. a pidfile entry whose start time is not the running process's (the
#         PID was reused) is left alone; one written by `ownedproc_record` is
#         stopped;
#      3. it refuses the shell that called it, `0` and a non-number, and with
#         nothing to stop it stops nothing and says how to name a window;
#      4. a pidfile that was never written means nothing was started.
#
# B. `just stop`, through `just`, inside a private PID namespace
#    (`unshare --user --map-root-user --pid --fork --mount-proc`), where the
#    only processes it can see are the ones this test starts there. A decoy is
#    running under every name the recipe used to `killall`, and a stand-in
#    CodeTracer window (`electron`, with a `db-backend` child):
#      1. `just stop` with no PID stops nothing, fails, and names `run-<pid>`;
#      2. `just stop <window pid>` stops the window and its child, and every
#         decoy is still running;
#      3. `just stop 1` is refused.
#    The namespace is not optional: run outside one, a recipe that kills by
#    name would end this machine's real Node.js and Electron processes. Where
#    no namespace can be made, part B is reported as NOT RUN, by name.
#
# C. Coverage. No tracked shell script, justfile, Nim, TypeScript, JavaScript,
#    Python, Ruby or workflow file invokes `pkill` or `killall`, except
#    `pkill -P <pid>`, which selects the children of a PID the caller holds.
#    A comment and a message that only prints the words are not invocations.
#    Planted copies of the forms this repository used prove the gate reddens;
#    planted comments, messages and `pkill -P` prove it does not redden on
#    them. Not scanned: *.nix (it names the `killall` PACKAGE, which looks
#    exactly like a bare invocation), data files (*.json, *.lock, *.txt, *.md)
#    and this file, which carries the planted copies.
#
# D. One real caller, end to end: scripts/docs/capture-deep-review-screenshots.sh
#    with `ct`, `nargo`, `Xvfb`, `xdotool`, `import` and `magick` stubbed on
#    PATH (the real ones need a built CodeTracer, a display and minutes). The
#    stub `ct review` is the window: it starts a child, and a helper that it
#    re-parents away and that ignores TERM, as an Electron app can. After the
#    capture, the window was opened in a process group of its own, and the
#    window, its child and the helper are all gone. (The script used to kill
#    only the window's own PID and then `pkill -f` its command line, which
#    left the window's children running.)
#
# Linux only (part A reads /proc through the library under test, and part B
# needs a PID namespace). Needs `just` on PATH for part B; the dev shell
# provides it.
#
#   bash scripts/test-owned-processes.sh
#   just test-owned-processes
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="${REPO}/scripts/lib/owned-processes.sh"

PASSED=0
FAILED=0

ok() {
	PASSED=$((PASSED + 1))
	printf '  ok   %s\n' "$1"
}

bad() {
	FAILED=$((FAILED + 1))
	printf '  FAIL %s\n' "$1"
	shift
	local line
	for line in "$@"; do printf '         %s\n' "${line}"; done
}

section() { printf '\n== %s\n' "$1"; }

# running <pid> — the process is alive and has not exited (a zombie that
# nobody has reaped yet counts as exited).
running() {
	local state
	state="$(ps -o stat= -p "$1" 2>/dev/null)" || return 1
	[[ -n ${state} && ${state} != Z* ]]
}

expect_running() {
	if running "$1"; then ok "$2"; else bad "$2" "pid $1 is not running"; fi
}

expect_stopped() {
	if running "$1"; then bad "$2" "pid $1 is still running"; else ok "$2"; fi
}

expect_contains() {
	if [[ $1 == *"$2"* ]]; then ok "$3"; else bad "$3" "expected to find: $2" "in: ${1:0:600}"; fi
}

[[ "$(uname -s)" == Linux ]] || {
	echo "test-owned-processes: Linux only (it reads /proc and makes a PID namespace)" >&2
	exit 3
}

SCRATCH="$(mktemp -d -t ct-owned-processes-test-XXXXXX)"
FIFO="${SCRATCH}/never-written"
mkfifo "${FIFO}"
mkdir -p "${SCRATCH}/bin"
# Every process this test starts, so that its own cleanup stops exactly those
# (by PID, as everything else here must). Each is disowned as it is recorded:
# the test watches them with `ps`, never with `wait`, and a job killed by a
# signal would otherwise be announced on stderr.
STARTED=()
started() {
	STARTED+=("$1")
	disown "$1" 2>/dev/null || true
}
finish() {
	local pid
	for pid in ${STARTED[@]+"${STARTED[@]}"}; do
		kill -KILL "${pid}" 2>/dev/null || true
	done
	rm -rf "${SCRATCH}"
}
trap finish EXIT

# named <name> — a program whose process NAME is <name>: a copy of bash, so the
# kernel's name for it (/proc/<pid>/comm, what `killall` compares) is the
# file's name. Copying `sleep` would not do: some coreutils are one binary that
# picks its behaviour from its own name.
named() {
	local file="${SCRATCH}/bin/$1"
	[[ -x ${file} ]] || cp "$(command -v bash)" "${file}"
	printf '%s\n' "${file}"
}

# idle <name> [<label>] — starts a <name> process that waits, without children,
# until it is signalled (it reads a FIFO nobody writes; 600 s at most), and
# sets IDLE_PID. <label> is its $0, which puts it on its command line.
IDLE_PID=""
idle() {
	local exe
	exe="$(named "$1")"
	# shellcheck disable=SC2016 # the script is the child shell's, expanded there
	"${exe}" -c 'exec 3<>"$1"; read -r -t 600 -u 3 _' "${2:-$1}" "${FIFO}" </dev/null >/dev/null 2>&1 &
	IDLE_PID=$!
	started "${IDLE_PID}"
}

# children_of <pid> — direct children, by parent PID.
children_of() {
	ps -e -o pid= -o ppid= | awk -v p="$1" '$2 == p { print $1 }'
}

# group_of <pgid> — every process in the process group.
group_of() {
	ps -e -o pid= -o pgid= | awk -v g="$1" '$2 == g { print $1 }'
}

# has_child <pid> / group_has <pgid> <n> — for wait_for.
has_child() { [[ -n "$(children_of "$1")" ]]; }
group_has() { [[ "$(group_of "$1" | wc -l)" -ge $2 ]]; }

# wait_for <seconds> <command...> — polls until the command succeeds.
wait_for() {
	local tries=$(($1 * 10))
	shift
	while ! "$@"; do
		tries=$((tries - 1))
		[[ ${tries} -gt 0 ]] || return 1
		sleep 0.1
	done
}

# ---------------------------------------------------------------------------
# B runs first when this file is re-run inside its namespace, and alone.
# ---------------------------------------------------------------------------

part_b() {
	section "B. just stop, in a private PID namespace"
	local just_bin
	just_bin="$(command -v just)" || {
		bad "part B needs 'just' on PATH (the dev shell provides it)"
		return
	}
	local decoys=() name pid out status
	for name in node electron .electron-wrapped db-backend backend-manager \
		ct-native-replay virtualization-layers replay-server; do
		idle "${name}"
		decoys+=("${IDLE_PID}")
	done

	# The window: an `electron` in a process group of its own, as an
	# interactive shell starts it, with a `db-backend` child.
	local electron_exe db_backend_exe
	electron_exe="$(named electron)"
	db_backend_exe="$(named db-backend)"
	set -m
	# shellcheck disable=SC2016 # the script is the child shell's, expanded there
	"${electron_exe}" -c '"$1" -c "exec 3<>\"\$1\"; read -r -t 600 -u 3 _" db-backend "$2" &
		exec 3<>"$2"; read -r -t 600 -u 3 _' electron "${db_backend_exe}" "${FIFO}" </dev/null >/dev/null 2>&1 &
	local window=$!
	set +m
	started "${window}"
	local child=""
	wait_for 10 has_child "${window}" && child="$(children_of "${window}")"
	[[ -n ${child} ]] && STARTED+=("${child}")

	out="$(cd "${REPO}" && "${just_bin}" stop 2>&1)"
	status=$?
	if [[ ${status} -ne 0 ]]; then
		ok "'just stop' with no PID fails instead of choosing processes itself"
	else
		bad "'just stop' with no PID fails instead of choosing processes itself" "it exited 0" "output: ${out:0:400}"
	fi
	expect_contains "${out}" "run-<pid>" "'just stop' with no PID says how to find a window's PID"
	for pid in "${decoys[@]}" "${window}"; do
		expect_running "${pid}" "'just stop' with no PID leaves pid ${pid} ($(cat "/proc/${pid}/comm" 2>/dev/null)) running"
	done

	out="$(cd "${REPO}" && "${just_bin}" stop "${window}" 2>&1)"
	status=$?
	if [[ ${status} -eq 0 ]]; then
		ok "'just stop <pid>' succeeds"
	else
		bad "'just stop <pid>' succeeds" "it exited ${status}" "output: ${out:0:400}"
	fi
	expect_stopped "${window}" "'just stop <pid>' stops the window it names"
	if [[ -n ${child} ]]; then
		expect_stopped "${child}" "'just stop <pid>' stops what the window started"
	else
		bad "'just stop <pid>' stops what the window started" "the stand-in window never started its child"
	fi
	for pid in "${decoys[@]}"; do
		expect_running "${pid}" "'just stop <pid>' leaves the decoy named $(cat "/proc/${pid}/comm" 2>/dev/null) running"
	done

	out="$(cd "${REPO}" && "${just_bin}" stop 1 2>&1)"
	status=$?
	if [[ ${status} -ne 0 && ${out} == *refusing* ]]; then
		ok "'just stop 1' is refused"
	else
		bad "'just stop 1' is refused" "exit ${status}" "output: ${out:0:400}"
	fi
}

if [[ ${OWNED_PROCESSES_TEST_PART:-} == B ]]; then
	part_b
	printf 'PART-B-RESULT %s %s\n' "${PASSED}" "${FAILED}"
	exit 0
fi

# ---------------------------------------------------------------------------
section "A. scripts/lib/owned-processes.sh stops what a PID covers, and only that"
# ---------------------------------------------------------------------------

if [[ ! -f ${LIB} ]]; then
	bad "the library is in place" "missing ${LIB}"
else
	# A1. An owner in its own process group, with a child, and a grandchild
	# that is re-parented away from it (a double fork) and ignores TERM.
	NODE_EXE="$(named node)"
	set -m
	# shellcheck disable=SC2016 # the script is the child shell's, expanded there
	"${NODE_EXE}" -c '"$1" -c "exec 3<>\"\$1\"; read -r -t 600 -u 3 _" node "$2" &
		( "$1" -c "trap \"\" TERM; exec 3<>\"\$1\"; read -r -t 600 -u 3 _" node "$2" & )
		exec 3<>"$2"; read -r -t 600 -u 3 _' owner "${NODE_EXE}" "${FIFO}" </dev/null >/dev/null 2>&1 &
	OWNER=$!
	set +m
	started "${OWNER}"
	wait_for 10 group_has "${OWNER}" 3 || true
	CHILD="$(children_of "${OWNER}" | head -n 1)"
	ORPHAN="$(group_of "${OWNER}" | grep -vx -e "${OWNER}" -e "${CHILD:-none}" | head -n 1)"
	for pid in ${CHILD} ${ORPHAN}; do STARTED+=("${pid}"); done
	idle node "a node this test did not start under the owner"
	DECOY="${IDLE_PID}"

	OUT="$(bash "${LIB}" --grace 1 "${OWNER}" 2>&1)"
	STATUS=$?
	if [[ ${STATUS} -eq 0 ]]; then
		ok "stopping an owned tree succeeds"
	else
		bad "stopping an owned tree succeeds" "exit ${STATUS}" "output: ${OUT}"
	fi
	expect_stopped "${OWNER}" "the PID it is given is stopped"
	if [[ -n ${CHILD} ]]; then
		expect_stopped "${CHILD}" "the PID's child is stopped"
	else
		bad "the PID's child is stopped" "the owner never started its child"
	fi
	if [[ -n ${ORPHAN} ]]; then
		expect_stopped "${ORPHAN}" "a re-parented grandchild that ignores TERM is stopped, through the process group"
	else
		bad "a re-parented grandchild that ignores TERM is stopped, through the process group" \
			"the owner never started it"
	fi
	expect_running "${DECOY}" "a process with the same name that the PID did not start is left running"

	# A2. A pidfile entry whose start time is not the running process's.
	printf '%s 1\n' "${DECOY}" >"${SCRATCH}/reused.pids"
	OUT="$(bash "${LIB}" --grace 1 --pidfile "${SCRATCH}/reused.pids" 2>&1)"
	expect_running "${DECOY}" "a recorded PID that now belongs to another process is left alone"
	expect_contains "${OUT}" "belongs to another process" "and it says why"

	idle node "recorded"
	RECORDED="${IDLE_PID}"
	# shellcheck source=scripts/lib/owned-processes.sh
	# shellcheck disable=SC1091
	(source "${LIB}" && ownedproc_record "${SCRATCH}/owned.pids" "${RECORDED}")
	OUT="$(bash "${LIB}" --grace 1 --pidfile "${SCRATCH}/owned.pids" 2>&1)"
	expect_stopped "${RECORDED}" "a PID recorded with ownedproc_record is stopped through the pidfile"
	expect_running "${DECOY}" "and the same-named process beside it is not"

	# A3. Refusals. The caller is a throwaway shell, so a refusal that broke
	# would end that shell and not this test.
	OUT="$(bash -c 'bash "$1" "$$"; echo "status=$?"' refuse-caller "${LIB}" 2>&1)"
	expect_contains "${OUT}" "status=2" "the shell that called it is refused"
	expect_contains "${OUT}" "refusing pid" "and the refusal says so"
	OUT="$(bash "${LIB}" 0 abc 2>&1)"
	STATUS=$?
	if [[ ${STATUS} -eq 2 && ${OUT} == *"refusing '0'"* && ${OUT} == *"refusing 'abc'"* ]]; then
		ok "'0' and a non-number are refused"
	else
		bad "'0' and a non-number are refused" "exit ${STATUS}" "output: ${OUT}"
	fi
	OUT="$(bash "${LIB}" 2>&1)"
	STATUS=$?
	if [[ ${STATUS} -eq 2 ]]; then
		ok "with no PID it stops nothing and fails"
	else
		bad "with no PID it stops nothing and fails" "exit ${STATUS}"
	fi
	expect_contains "${OUT}" "run-<pid>" "and says how to find a window's PID"
	expect_running "${DECOY}" "nothing was stopped by the refusals"

	# A4. A pidfile that was never written.
	OUT="$(bash "${LIB}" --pidfile "${SCRATCH}/never-written.pids" 2>&1)"
	STATUS=$?
	if [[ ${STATUS} -eq 0 && -z ${OUT} ]]; then
		ok "a pidfile that was never written stops nothing, quietly"
	else
		bad "a pidfile that was never written stops nothing, quietly" "exit ${STATUS}" "output: ${OUT}"
	fi
fi

# ---------------------------------------------------------------------------
# B. In a private PID namespace, or not at all.
# ---------------------------------------------------------------------------

NOT_RUN=""
if unshare --user --map-root-user --pid --fork --mount-proc true 2>/dev/null; then
	B_OUT="$(OWNED_PROCESSES_TEST_PART=B unshare --user --map-root-user --pid --fork --mount-proc \
		bash "${BASH_SOURCE[0]}" 2>&1)"
	printf '%s\n' "${B_OUT}" | grep -v '^PART-B-RESULT '
	B_RESULT="$(printf '%s\n' "${B_OUT}" | awk '$1 == "PART-B-RESULT" { print $2, $3 }')"
	if [[ -n ${B_RESULT} ]]; then
		PASSED=$((PASSED + ${B_RESULT% *}))
		FAILED=$((FAILED + ${B_RESULT#* }))
	else
		bad "part B ran to the end" "no result line from the namespace"
	fi
else
	NOT_RUN="B. just stop (no private PID namespace: 'unshare --user --pid' is not permitted here)"
	section "B. just stop, in a private PID namespace"
	printf '  NOT RUN: %s\n' "${NOT_RUN}"
fi

# ---------------------------------------------------------------------------
section "C. nothing tracked stops processes by name or command line"
# ---------------------------------------------------------------------------

# NAME_KILLS — an awk program that prints <file>:<line>: for every invocation
# of pkill or killall, in the files it is given, that selects by name or by
# command line.
# shellcheck disable=SC2016 # awk's own $0, not the shell's
NAME_KILLS='
		{
			line = $0
			sub(/^[ \t]+/, "", line)
			# A comment, in any of the languages scanned: a whole line, a
			# one-line /* ... */, or a # or // comment after the code.
			if (line ~ /^(#|\/\/|\/\*|\*)/) next
			gsub(/\/\*([^*]|\*+[^*\/])*\*+\//, "", line)
			sub(/[ \t]\/\/.*$/, "", line)
			sub(/[ \t]#.*$/, "", line)
			# A message that prints the words rather than running them.
			if (line ~ /^(echo|printf|print|console\.(log|error|warn))[ (]/) next
			if (line !~ /(^|[^A-Za-z0-9_.-])(pkill|killall)([^A-Za-z0-9_.-]|$)/) next
			# `pkill -P <pid>` selects the children of a PID the caller holds.
			rest = line
			gsub(/pkill[ \t]+(-P|--parent)[ \t]/, "", rest)
			if (rest !~ /(^|[^A-Za-z0-9_.-])(pkill|killall)([^A-Za-z0-9_.-]|$)/) next
			printf "%s:%d: %s\n", FILENAME, FNR, line
		}
'
name_kills() { awk "${NAME_KILLS}" "$@"; }

PLANTED="${SCRATCH}/planted"
mkdir -p "${PLANTED}"
cat >"${PLANTED}/must-flag.sh" <<'EOF'
pkill -f "review ${CORPUS_DIR}/review" 2>/dev/null || true
  killall -9 virtualization-layers db-backend node .electron-wrapped || true
[[ -n ${pid} ]] && pkill -f "ct review ${WORK}/review"
x="$(killall replay-server)"
EOF
cat >"${PLANTED}/must-flag.nim" <<'EOF'
  discard execShellCmd(fmt"killall {sig} {name}")
  discard execCmdEx("pkill -f \"[t]ouch " & done & "\"")
EOF
cat >"${PLANTED}/must-flag.ts" <<'EOF'
execSync(`pkill -f server_index.js`, { stdio: "ignore" });
killall -9 electron || true # a comment after the kill does not hide it
EOF
cat >"${PLANTED}/must-not-flag.sh" <<'EOF'
# pkill -f used to end every session whose prompt had the word
	## killall: a Nim doc comment
// pkill in a JavaScript comment
try { execSync(`pkill -P ${pid}`, { stdio: "ignore" }); }
pkill -P "${parent}" || true
		echo "    pkill -f 'node_modules/.bin/livereload'"
killall_count=0
catch { /* pkill exits 1 when no children matched */ }
wait "${pid}" # pkill used to be here
EOF
FLAGGED="$(name_kills "${PLANTED}/must-flag.sh" "${PLANTED}/must-flag.nim" "${PLANTED}/must-flag.ts")"
FLAGGED_COUNT="$(printf '%s' "${FLAGGED}" | grep -c . || true)"
if [[ ${FLAGGED_COUNT} -eq 8 ]]; then
	ok "the gate reddens on every planted name or pattern kill (8)"
else
	bad "the gate reddens on every planted name or pattern kill (8)" "flagged ${FLAGGED_COUNT}:" "${FLAGGED}"
fi
NOT_FLAGGED="$(name_kills "${PLANTED}/must-not-flag.sh")"
if [[ -z ${NOT_FLAGGED} ]]; then
	ok "the gate does not redden on comments, messages or pkill -P"
else
	bad "the gate does not redden on comments, messages or pkill -P" "${NOT_FLAGGED}"
fi

SCANNED=()
while IFS= read -r -d '' file; do
	[[ ${file} == scripts/test-owned-processes.sh ]] && continue
	[[ -f ${REPO}/${file} ]] && SCANNED+=("${REPO}/${file}")
done < <(git -C "${REPO}" ls-files -z -- \
	'*.sh' '*.bash' 'justfile' '*.just' '*.nim' '*.nims' '*.ts' '*.tsx' \
	'*.js' '*.mjs' '*.cjs' '*.py' '*.rb' '*.yml' '*.yaml' ':!:libs/**')
if [[ ${#SCANNED[@]} -lt 100 ]]; then
	bad "the gate scans the tracked tree" "only ${#SCANNED[@]} files matched; is this a git checkout?"
else
	# Through xargs: the tree is more files than one command line holds.
	TREE="$(printf '%s\0' "${SCANNED[@]}" | xargs -0 awk "${NAME_KILLS}")"
	TREE="${TREE//${REPO}\//}"
	if [[ -z ${TREE} ]]; then
		ok "no tracked file stops processes by name or command line (${#SCANNED[@]} files)"
	else
		bad "no tracked file stops processes by name or command line (${#SCANNED[@]} files)" \
			"stop what you started by its PID (scripts/lib/owned-processes.sh), not by name:" \
			"${TREE}"
	fi
fi

# ---------------------------------------------------------------------------
section "D. the docs capture stops the window it opened, and what the window started"
# ---------------------------------------------------------------------------

DOCS_CAPTURE="${REPO}/scripts/docs/capture-deep-review-screenshots.sh"
STUBS="${SCRATCH}/docs-stubs"
DOCS_BUILD="${SCRATCH}/docs-build"
DOCS_TRACE="${SCRATCH}/docs-trace.tsv"
mkdir -p "${STUBS}" "${DOCS_BUILD}/bin" "${DOCS_BUILD}/config" "${DOCS_BUILD}/frontend/styles"
: >"${DOCS_TRACE}"
printf '#!/usr/bin/env bash\nDOCS_TRACE=%q\n' "${DOCS_TRACE}" >"${DOCS_BUILD}/bin/ct"
cat >>"${DOCS_BUILD}/bin/ct" <<'STUB'
# `record` and `review collect` leave the minimum on disk for the caller to
# go on; `review <dataset>` is the window, which runs until it is stopped.
if [[ ${1:-} == record || (${1:-} == review && ${2:-} == collect) ]]; then
	while [[ $# -gt 0 ]]; do
		if [[ $1 == -o || $1 == --output ]]; then
			mkdir -p "$2"
			printf '{}\n' >"$2/stub.json"
			break
		fi
		shift
	done
	exit 0
fi
printf 'window\t%s\t%s\n' "$$" "$(ps -o pgid= -p "$$" | tr -d ' ')" >>"${DOCS_TRACE}"
sleep 300 &
printf 'child\t%s\n' "$!" >>"${DOCS_TRACE}"
(
	trap '' TERM
	sleep 300 &
	printf 'helper\t%s\n' "$!" >>"${DOCS_TRACE}"
)
wait
STUB
printf '#!/usr/bin/env bash\nexec sleep 300\n' >"${STUBS}/Xvfb"
# shellcheck disable=SC2016 # the stubs' own arguments, expanded when they run
printf '#!/usr/bin/env bash\n[[ ${1:-} == search ]] && echo 1\nexit 0\n' >"${STUBS}/xdotool"
printf '#!/usr/bin/env bash\nexit 0\n' >"${STUBS}/nargo"
# shellcheck disable=SC2016 # the stubs' own arguments, expanded when they run
printf '#!/usr/bin/env bash\n: >"${*: -1}"\n' >"${STUBS}/import"
# shellcheck disable=SC2016 # the stubs' own arguments, expanded when they run
printf '#!/usr/bin/env bash\nif [[ $1 == identify ]]; then echo "1500 1000"; else : >"${*: -1}"; fi\n' \
	>"${STUBS}/magick"
chmod +x "${STUBS}/Xvfb" "${STUBS}/xdotool" "${STUBS}/nargo" "${STUBS}/import" \
	"${STUBS}/magick" "${DOCS_BUILD}/bin/ct"
# A build tree newer than the sources, so the staleness preflight passes.
touch "${DOCS_BUILD}/ui.js" "${DOCS_BUILD}/config/default_config.yaml" \
	"${DOCS_BUILD}/config/default_layout.json" \
	"${DOCS_BUILD}/frontend/styles/default_dark_theme_electron.css"

OUT="$(PATH="${STUBS}:${PATH}" CODETRACER_CT_CMD="${DOCS_BUILD}/bin/ct" \
	CODETRACER_BOOK_SCREENSHOT_DIR="${SCRATCH}/docs-out" CODETRACER_BOOK_SCREENSHOT_SETTLE=0 \
	timeout 300 bash "${DOCS_CAPTURE}" </dev/null 2>&1)"
STATUS=$?
docs_trace_pid() {
	awk -F'\t' -v k="$1" '$1 == k { print $2 }' "${DOCS_TRACE}"
}
for kind in window child helper; do
	pid="$(docs_trace_pid "${kind}")"
	[[ -n ${pid} ]] && STARTED+=("${pid}")
done
if [[ ${STATUS} -eq 0 ]]; then
	ok "the stubbed docs capture runs to the end"
else
	bad "the stubbed docs capture runs to the end" "exit ${STATUS}" "output: ${OUT:0:800}"
fi
WINDOW_PID="$(docs_trace_pid window)"
WINDOW_GROUP="$(awk -F'\t' '$1 == "window" { print $3 }' "${DOCS_TRACE}")"
if [[ -n ${WINDOW_PID} && ${WINDOW_PID} == "${WINDOW_GROUP}" ]]; then
	ok "the window is opened in a process group of its own"
else
	bad "the window is opened in a process group of its own" \
		"pid '${WINDOW_PID}', process group '${WINDOW_GROUP}'"
fi
for kind in window child helper; do
	pid="$(docs_trace_pid "${kind}")"
	if [[ -z ${pid} ]]; then
		bad "the capture's cleanup stops the ${kind}" "the stub window never recorded its ${kind}"
	else
		expect_stopped "${pid}" "the capture's cleanup stops the ${kind}"
	fi
done

printf '\n%d passed, %d failed\n' "${PASSED}" "${FAILED}"
[[ -n ${NOT_RUN} ]] && printf 'NOT RUN: %s\n' "${NOT_RUN}"
[[ ${FAILED} -eq 0 ]]
