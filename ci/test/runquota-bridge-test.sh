#!/usr/bin/env bash
#
# runquota-bridge-test.sh -- the heavy commands of `just test-rust` and the
# Playwright recipes behind `just test-gui` take a RunQuota lease and run at the
# granted width, instead of each assuming every core of the machine is theirs.
#
# A call site that lost its prefix still PASSES (the command just runs wider),
# so nothing but a test of the bound itself can notice. This is that test.
#
# WHAT IS REAL
#   * a private `runquotad` (3 CPU slots, its socket in a scratch directory,
#     RUNQUOTA_SOCKET + RUNQUOTA_ENDPOINT_SCOPE=private, so no other daemon is
#     touched or asked);
#   * the repository's real `justfile`, run by the real `just`, through the real
#     recipes `test-rust`, `test-e2e` and `dev-tools-test-e2e` (a copy of the
#     justfile is used only for the --mutate run);
#   * the real scripts/runquota-bridge.sh, ci/lib/codetracer-home.sh and `jq`;
#   * the real `runquota`, including its `run` adapters (nextest `-j`,
#     playwright `--workers`) and its jobserver.
#
# WHAT IS STUBBED, AND WHY (the real recipes take hours and a shared machine
# must not be asked to run them; the thing under test is which commands reach
# the bridge and what width they run at, not what a compiler does)
#   * `cargo` is a stub that stands in for cargo, `cargo test` and `cargo
#     nextest`, and models their two phases. The COMPILE (every build, every
#     `--no-run`, and a test run whose targets `--no-run` has not built for
#     the session) runs 1 + the number of tokens it can take from the GNU make
#     jobserver in MAKEFLAGS, else CARGO_BUILD_JOBS, else 8 jobs (the
#     machine's cores); nextest's `-j` does not reach it, as it does not reach
#     the real compile. The TESTS run nextest's `-j`, else
#     NEXTEST_TEST_THREADS (`cargo test`: RUST_TEST_THREADS), else 8 at once.
#     Each job is `sleep $RQB_SLEEP`, a duration unique to this run (0.2
#     followed by seven digits of the run's pid) that nothing else on a
#     host runs, so counting processes with exactly that command line counts
#     concurrent work. `cargo build --message-format=json-render-diagnostics`
#     prints the one JSON line the recipe's `jq` reads, so the recipe's `$(...)`
#     capture of the bridged command's standard output is exercised. A nextest
#     `--run-ignored ignored-only` run exits 4, the "no tests to run" status the
#     recipes tolerate, so the exit-status path through the bridge is exercised.
#   * `npx` is a stub: `npx tsc` succeeds at once (it is a type-check, not a
#     width), `npx playwright test` records its arguments and holds one
#     `sleep $RQB_SLEEP`, as the real runner does for its single worker.
#   * ci/lib/npm-install.sh is a stub in the fixture tree: the real one installs
#     node packages from the network, which has nothing to do with the bridge.
#   * HOME and TMPDIR are scratch directories, so the recipes' guard over the
#     user's own CodeTracer state compares nothing of the real machine and
#     cannot be tripped by someone else using it while this runs.
# The peak is read from /proc every few milliseconds, never from a log.
#
# WHAT IT ASSERTS
#   1. static, over the real justfile: every cargo test / cargo build, cargo
#      nextest and Playwright line of the three recipes carries the matching
#      prefix, in the expected number (a deleted line cannot pass as "none
#      missing");
#   2. several sessions of all three recipes at once peak at <= the budget and
#      at > 1 (so the bound is not met by running nothing); every nextest
#      received an `-j` it did not write, every jobserver command had a
#      jobserver, and Playwright kept its own `--workers=1` untouched;
#   3. the recipe's `$(...)` captures of cargo's JSON still work through the
#      bridge, and the `ignored-only` exit status 4 and a real failing status
#      survive it;
#   4. the same sessions with RQ= (the escape hatch) exceed the budget: the
#      bound is the bridge's doing;
#   5. inside the recipe's own Linux sandbox re-execution (when the host has
#      one) the commands are still leased;
#   6. the bridge script's probes: a `runquota` without the verb is not used,
#      RQ=<prefix> replaces the prefix, no `runquota` runs the command as
#      before, and a command's standard output through the real `runquota` is
#      exactly its own;
#   7. NEGATIVE CONTROLS, each on a copy of the real justfile, where the same
#      measurement must then exceed the budget ("MUTATION KILLED"):
#        --mutate           every prefix deleted;
#        --mutate-plain-run the test recipes back on one plain `runquota run`
#                           lease (the bridge before its `test` verb), whose
#                           nextest adapter sizes the tests but not the compile
#                           nextest and cargo test start first.
#
# Usage: ci/test/runquota-bridge-test.sh [--mutate|--mutate-plain-run]
#        (or: just test-runquota-bridge [--mutate|--mutate-plain-run])
set -uo pipefail

MUTATE=0
case "${1:-}" in
--mutate) MUTATE=1 ;;
--mutate-plain-run) MUTATE=2 ;;
esac

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../.." && pwd)"

BUDGET=3 # CPU slots of the private daemon
RUST_SESSIONS=3
E2E_SESSIONS=3
DEVTOOLS_SESSIONS=2
FAILED=0

pass() { echo "  ok   $*"; }
fail() {
	echo "  FAIL $*"
	FAILED=$((FAILED + 1))
}
note() { echo "  note $*"; }
die() {
	echo "runquota-bridge-test: $*" >&2
	exit 2
}
assert_eq() { # <what> <expected> <actual>
	if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected [$2], got [$3]"; fi
}
assert_ge() { # <what> <min> <actual>
	if [ "$3" -ge "$2" ] 2>/dev/null; then pass "$1 ($3 >= $2)"; else fail "$1: expected >= $2, got [$3]"; fi
}

# A private world: nothing a caller's own lease or jobserver exported may reach the recipes (the
# bridge treats an inherited RUNQUOTA_RUN_WIDTH as an outer lease), and RQ is this test's to set.
unset RQ RUNQUOTA_RUN_WIDTH RUNQUOTA_JOBSERVER_FIFO RUNQUOTA_JOBSERVER_TREE RUNQUOTA_PARENT_LEASE \
	RUNQUOTA_RUN_STATS_KEY MAKEFLAGS CARGO_MAKEFLAGS MFLAGS NEXTEST_TEST_THREADS RUST_TEST_THREADS CARGO_BUILD_JOBS

for tool in runquota runquotad just jq python3 timeout; do
	command -v "${tool}" >/dev/null 2>&1 || die "${tool} is required on PATH"
done
# `runquota` must have both verbs, or every bridged call would silently run bare.
[ "$(runquota jobserver 2>&1 </dev/null | grep -c 'runquota jobserver: missing command')" -ge 1 ] ||
	die "the installed runquota has no jobserver verb"
grep -q '^adapters' <<<"$(runquota run --adapter list 2>/dev/null)" || die "the installed runquota has no run verb"

# A Unix socket path is limited to ~100 bytes: keep the scratch directory under a short parent.
S="$(mktemp -d /tmp/rqb.XXXXXX)" || die "mktemp failed"
DAEMON_PID=""
# shellcheck disable=SC2329 # invoked by the EXIT trap below
cleanup() {
	[ -n "${RQB_KEEP:-}" ] && {
		echo "kept ${S}" >&2
		return
	}
	# Stop only the daemon this run started, after checking the pid still is it.
	if [ -n "${DAEMON_PID}" ] && grep -q -- "--socket ${S}/rq.sock" <<<"$(ps -o args= -p "${DAEMON_PID}" 2>/dev/null)"; then
		kill "${DAEMON_PID}" 2>/dev/null
		sleep 0.3
	fi
	rm -rf "${S}"
}
trap cleanup EXIT

# --- the private daemon ------------------------------------------------------------------------
export RUNQUOTA_SOCKET="${S}/rq.sock" RUNQUOTA_ENDPOINT_SCOPE=private
runquotad --socket "${S}/rq.sock" --cpu-milli $((BUDGET * 1000)) --memory-bytes 17179869184 \
	--no-write-stats --estimate-db "${S}/est.db" --observation-db "${S}/obs.db" --log-file "${S}/rqd.log" \
	>"${S}/rqd.out" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 100); do
	runquota status >/dev/null 2>&1 && break
	sleep 0.1
done
runquota status >/dev/null 2>&1 || die "the private runquotad did not answer: $(tail -3 "${S}/rqd.log" "${S}/rqd.out" 2>/dev/null)"

# --- the fixture tree: the real justfile and scripts, empty crate directories --------------------
make_project() { # <dir> <mutate:0|1|2>
	local p="$1"
	mkdir -p "${p}/scripts" "${p}/ci/lib" "${p}/src/db-backend" "${p}/src/backend-manager" "${p}/src/tests/gui"
	local d
	for d in ct-home ct-dap-client ct-data-breakpoints ct-open-beneath ct-flow-wire origin-classifier jsbound; do mkdir -p "${p}/libs/${d}"; done
	cp "${REPO_ROOT}/scripts/runquota-bridge.sh" "${p}/scripts/" || die "cannot copy the bridge script"
	cp "${REPO_ROOT}/ci/lib/codetracer-home.sh" "${p}/ci/lib/" || die "cannot copy codetracer-home.sh"
	printf '#!/usr/bin/env bash\nexit 0\n' >"${p}/ci/lib/npm-install.sh"
	if [ "$2" = 1 ]; then
		# Delete every prefix from the recipe bodies (the definitions have no `{{`).
		sed -E 's/\{\{(rqt|rq1|rqj)\}\} //g' "${REPO_ROOT}/justfile" >"${p}/justfile"
		cmp -s "${REPO_ROOT}/justfile" "${p}/justfile" && die "the mutation changed nothing"
	elif [ "$2" = 2 ]; then
		# The test recipes back on the plain `run` verb, as they were before `test`.
		sed -E -e 's/\{\{rqt\}\} /{{rq}} /g' \
			-e "s|^rqt := (.*)/scripts/runquota-bridge.sh\" test --'\$|rq := \\1/scripts/runquota-bridge.sh\" run --'|" \
			"${REPO_ROOT}/justfile" >"${p}/justfile"
		grep -q '^rq := .*runquota-bridge.sh" run --' "${p}/justfile" || die "the plain-run mutation did not define rq"
		grep -q '{{rqt}}' "${p}/justfile" && die "the plain-run mutation left a {{rqt}}"
	else
		cp "${REPO_ROOT}/justfile" "${p}/justfile"
	fi
}

mkdir -p "${S}/bin" "${S}/built" "${S}/home/.local/state/codetracer" "${S}/home/.config/codetracer" \
	"${S}/home/.local/share/codetracer" "${S}/home/.cache/codetracer" "${S}/tmp"
: >"${S}/fake-exe"
chmod +x "${S}/fake-exe"

cat >"${S}/bin/cargo" <<'EOF'
#!/usr/bin/env -S python3 -I
# test stub for `cargo`, `cargo test` and `cargo nextest`; see ci/test/runquota-bridge-test.sh
import hashlib, json, os, subprocess, sys
args = sys.argv[1:]
kind = "nextest" if args[:1] == ["nextest"] else (args[0] if args else "")
no_run = "--no-run" in args
SLEEP = os.environ["RQB_SLEEP"]          # no default: a session that lost it fails
# What the real tools refuse (measured with nextest 0.9.114 and 0.9.143, cargo 1.96):
# nextest exits 2 for --no-run with a runner option, cargo exits 101 for `test --doc --no-run`.
RUNNER_ONLY = ("--no-fail-fast", "--nff", "--fail-fast", "--ff", "--max-fail", "--retries",
               "-j", "--test-threads", "--profile", "--no-tests", "--message-format")
if no_run and kind == "nextest":
    bad = [a for a in args if a.split("=", 1)[0] in RUNNER_ONLY]
    if bad:
        sys.stderr.write("error: the argument '--no-run' cannot be used with %r\n" % bad[0])
        sys.exit(2)
if no_run and kind == "test" and "--doc" in args:
    sys.stderr.write("error: can't skip running doc tests with --no-run\n")
    sys.exit(101)

def hold(n):                             # n jobs at once, each one `sleep $RQB_SLEEP`
    procs = [subprocess.Popen(["sleep", SLEEP]) for _ in range(n)]
    for p in procs:
        p.wait()

def fifo():
    for w in os.environ.get("MAKEFLAGS", "").split():
        if w.startswith("--jobserver-auth=fifo:"):
            return w.split(":", 1)[1]
    return None

def compile_phase():
    """cargo's compile: one implicit job plus a token per extra job from the
    jobserver; without one, CARGO_BUILD_JOBS or every core (8). nextest's -j
    does not reach it, as it does not reach the real one."""
    path, tokens = fifo(), []
    if path:
        fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
        while len(tokens) < 7:
            try:
                t = os.read(fd, 1)
            except BlockingIOError:
                break
            if not t:
                break
            tokens.append(t)
        n = 1 + len(tokens)
    else:
        cj = os.environ.get("CARGO_BUILD_JOBS", "")
        n = int(cj) if cj.isdigit() and int(cj) > 0 else 8
    hold(n)
    if tokens:
        os.write(fd, b"".join(tokens))
    return n, path is not None

def flag(name):
    for i, a in enumerate(args):
        if a == name and i + 1 < len(args):
            return int(args[i + 1])
    return None

def opt(names):
    # The value of the last of NAMES before cargo's `--`, as `--name V` or `--name=V`.
    v = None
    for i, a in enumerate(args):
        if a == "--":
            break
        if a in names and i + 1 < len(args):
            v = args[i + 1]
        for n in names:
            if a.startswith(n + "="):
                v = a.split("=", 1)[1]
    return int(v) if v and v.isdigit() else None

def libtest_threads():
    # libtest's --test-threads, after cargo test's `--`.
    if "--" not in args:
        return None
    rest = args[args.index("--") + 1:]
    for i, a in enumerate(rest):
        if a == "--test-threads" and i + 1 < len(rest):
            return int(rest[i + 1])
        if a.startswith("--test-threads="):
            return int(a.split("=", 1)[1])
    return None

# What decides what is built: the build options alone (a test run's filters and runner options
# do not), so a test run finds what its `--no-run` built for the session, as the real cargo
# finds its targets fresh.
BUILD_VALUES = ("-p", "--package", "--bin", "--test", "--example", "--bench", "-F", "--features")
BUILD_FLAGS = ("--release", "-r", "--lib", "--bins", "--tests", "--workspace", "--all-targets")
build_set, i = [], 0
while i < len(args) and args[i] != "--":
    if args[i] in BUILD_VALUES and i + 1 < len(args):
        build_set += args[i:i + 2]; i += 2; continue
    if args[i] in BUILD_FLAGS:
        build_set.append(args[i])
    i += 1
rec = {"kind": kind, "args": args, "no_run": no_run,
       "width_env": os.environ.get("RUNQUOTA_RUN_WIDTH")}
key = hashlib.sha256(json.dumps([os.environ.get("RQB_SESSION", ""), os.getcwd(), kind,
                                 build_set]).encode()).hexdigest()
built = os.path.join(os.environ["RQB_BUILT"], key)
if kind == "build" or no_run or not os.path.exists(built):
    # A test phase that still compiles is held to its --build-jobs (nextest) or -j (cargo test).
    j = opt(("--build-jobs",)) if kind == "nextest" else (opt(("-j", "--jobs")) if kind == "test" and not no_run else None)
    if j and not fifo():
        os.environ["CARGO_BUILD_JOBS"] = str(j)
    rec["compile_n"], rec["compile_jobserver"] = compile_phase()
if no_run:
    open(built, "w").close()
elif kind == "nextest":
    rec["tests_n"] = opt(("-j", "--test-threads", "--jobs")) or int(os.environ.get("NEXTEST_TEST_THREADS") or 8)
    rec["tests_sized_by_argv"] = opt(("-j", "--test-threads", "--jobs")) is not None
elif kind == "test":
    rec["tests_n"] = libtest_threads() or int(os.environ.get("RUST_TEST_THREADS") or 8)
    rec["tests_sized_by_argv"] = libtest_threads() is not None
fd = os.open(os.environ["RQB_LOG"], os.O_WRONLY | os.O_APPEND | os.O_CREAT)
os.write(fd, (json.dumps(rec) + "\n").encode())
os.close(fd)
if no_run or kind == "build":
    if kind == "build" and any(a.startswith("--message-format=json") for a in args):
        print(json.dumps({"reason": "compiler-artifact", "executable": os.environ["RQB_FAKE_EXE"]}))
    sys.exit(0)
if kind == "nextest" and "ignored-only" in args:
    sys.exit(4)              # "no tests to run", which the recipes tolerate
hold(rec["tests_n"])
if kind == "nextest" and "--test" in args and os.environ.get("RQB_FAIL_NEXTEST") == "1":
    sys.exit(1)
EOF
cat >"${S}/bin/npx" <<'EOF'
#!/usr/bin/env -S python3 -I
# test stub for `npx`; see ci/test/runquota-bridge-test.sh
import json, os, subprocess, sys
args = sys.argv[1:]
if args[:1] != ["playwright"]:
    sys.exit(0)              # `npx tsc --noEmit` is a type-check, not a width
rec = {"kind": "playwright", "args": args, "dev_tools": os.environ.get("CODETRACER_DEV_TOOLS"),
       "width_env": os.environ.get("RUNQUOTA_RUN_WIDTH")}
fd = os.open(os.environ["RQB_LOG"], os.O_WRONLY | os.O_APPEND | os.O_CREAT)
os.write(fd, (json.dumps(rec) + "\n").encode())
os.close(fd)
subprocess.Popen(["sleep", os.environ["RQB_SLEEP"]]).wait()
EOF
chmod +x "${S}/bin/cargo" "${S}/bin/npx"

# --- the sampler: peak number of concurrent `sleep $RQB_SLEEP` -----------------------------------
# The duration is unique to this run. A fixed one (0.2537, until 2026-12-01) also
# counted the stand-ins of any other copy of this gate, or of another repository's
# bridge test, running on the host at the same time: an unbridged --mutate run
# beside a clean one made the clean one report 6 of 3. The stubs read the
# variable without a default, so a session that lost it fails instead of passing.
RQB_SLEEP="0.2$(printf '%07d' "$(($$ % 10000000))")"
export RQB_SLEEP
cat >"${S}/sample.py" <<'EOF'
import os, sys, time
stop, out = sys.argv[1], sys.argv[2]
marker = b'sleep\x00' + sys.argv[3].encode() + b'\x00'
peak = 0
while not os.path.exists(stop):
    n = 0
    for p in os.listdir('/proc'):
        if p.isdigit():
            try:
                with open('/proc/%s/cmdline' % p, 'rb') as f:
                    if f.read() == marker:
                        n += 1
            except OSError:
                pass
    peak = max(peak, n)
    time.sleep(0.004)
open(out, 'w').write(str(peak))
EOF

# session_env <project> : the environment every recipe session runs in.
run_recipe() { # <project> <outfile> <recipe> [args...]
	local p="$1" out="$2"
	shift 2
	(cd "${p}" && env HOME="${S}/home" TMPDIR="${S}/tmp" PATH="${S}/bin:${PATH}" \
		RQB_LOG="${S}/calls.log" RQB_FAKE_EXE="${S}/fake-exe" RQB_BUILT="${S}/built" DISPLAY=:99 \
		CODETRACER_REPO_ROOT_PATH="${p}" \
		just --justfile "${p}/justfile" --working-directory "${p}" "$@") >"${out}" 2>&1
}

# measure <label> <project> : all sessions at once; sets PEAK and RC_FAILS; leaves ${S}/calls.log.
measure() {
	local label="$1" p="$2" pids=() sp i
	rm -f "${S}/stop" "${S}/peak.${label}" "${S}/calls.log"
	: >"${S}/calls.log"
	python3 -I "${S}/sample.py" "${S}/stop" "${S}/peak.${label}" "${RQB_SLEEP}" &
	sp=$!
	for i in $(seq "${RUST_SESSIONS}"); do
		RQB_SESSION="${label}.${i}" CT_USER_STATE_SANDBOX=0 run_recipe "${p}" "${S}/out.${label}.rust.${i}" test-rust &
		pids+=($!)
	done
	for i in $(seq "${E2E_SESSIONS}"); do
		run_recipe "${p}" "${S}/out.${label}.e2e.${i}" test-e2e tests/some.spec.ts &
		pids+=($!)
	done
	for i in $(seq "${DEVTOOLS_SESSIONS}"); do
		run_recipe "${p}" "${S}/out.${label}.dt.${i}" dev-tools-test-e2e tests/some.spec.ts &
		pids+=($!)
	done
	RC_FAILS=0
	local pid
	for pid in "${pids[@]}"; do wait "${pid}" || RC_FAILS=$((RC_FAILS + 1)); done
	: >"${S}/stop"
	wait "${sp}"
	PEAK="$(cat "${S}/peak.${label}")"
}

if [ "${MUTATE}" != 0 ]; then
	make_project "${S}/mut" "${MUTATE}"
	measure mutated "${S}/mut"
	what="every prefix deleted"
	[ "${MUTATE}" = 2 ] && what="the test recipes on a plain runquota run lease"
	echo "mutated (${what}, in a copy of the real justfile): peak concurrent work = ${PEAK}, budget = ${BUDGET}, sessions failing = ${RC_FAILS}"
	if [ "${PEAK}" -gt "${BUDGET}" ]; then
		echo "MUTATION KILLED"
		exit 0
	fi
	echo "MUTATION SURVIVED: the measurement does not depend on the bridge"
	exit 1
fi

# =================================================================================================
echo "== 1. every heavy line of the three recipes carries its prefix (static, real justfile) =="
recipe_body() { # <recipe> : the recipe's lines, comments and echo lines removed
	awk -v r="$1" '
		$0 ~ "^" r "( .*)?:" { on = 1; next }
		on && /^[^ \t]/ && !/^$/ { on = 0 }
		on { print }' "${REPO_ROOT}/justfile" | grep -vE '^[[:space:]]*(#|echo )'
}
body="$({
	recipe_body test-rust
	recipe_body test-e2e
	recipe_body dev-tools-test-e2e
})"
[ -n "${body}" ] || die "could not extract the recipe bodies"
# A heavy command, wherever it sits on a line: cargo test / build, cargo nextest, npx playwright.
missing_j="$(printf '%s\n' "${body}" | grep -E 'cargo build( |$)' | grep -vE '\{\{rqj\}\} cargo build' || true)"
missing_r="$(printf '%s\n' "${body}" | grep -E 'cargo (nextest run|test)( |$)' | grep -vE '\{\{rqt\}\} cargo (nextest run|test)( |$)' || true)"
missing_p="$(printf '%s\n' "${body}" | grep -E 'npx playwright test' | grep -vE '\{\{rq1\}\} npx playwright test' || true)"
assert_eq "no cargo build line lacks {{rqj}}" "" "${missing_j}"
assert_eq "no cargo nextest / cargo test line lacks {{rqt}}" "" "${missing_r}"
assert_eq "no playwright line lacks {{rq1}}" "" "${missing_p}"
assert_eq "cargo build sites carrying {{rqj}}" 2 "$(printf '%s\n' "${body}" | grep -cE '\{\{rqj\}\} cargo build')"
assert_eq "cargo nextest (7) and cargo test (5) sites carrying {{rqt}}" 12 "$(printf '%s\n' "${body}" | grep -cE '\{\{rqt\}\} cargo (nextest run|test)( |$)')"
assert_eq "playwright sites carrying {{rq1}}" 2 "$(printf '%s\n' "${body}" | grep -cE '\{\{rq1\}\} npx playwright test')"
assert_eq "the prefix follows VAR=value words, never precedes them" "" \
	"$(printf '%s\n' "${body}" | grep -E '\{\{rq[1jt]?\}\} [A-Za-z_]+=' || true)"
assert_eq "test-gui-prebuilt and test-gui-visible each reach test-e2e, the one bridged playwright line" "1 1" \
	"$(for r in test-gui-prebuilt test-gui-visible; do grep -q 'just test-e2e' <<<"$(recipe_body "${r}")" && printf 1 || printf 0; done | sed 's/./& /;s/ $//')"
assert_eq "the three prefixes are defined once, naming the bridge script" 3 \
	"$(grep -cE "^(rqt|rq1|rqj) := '\"' \\+ justfile_directory\\(\\) \\+ '/scripts/runquota-bridge.sh\" (test|run|jobserver) " "${REPO_ROOT}/justfile")"

echo "== 2. $((RUST_SESSIONS + E2E_SESSIONS + DEVTOOLS_SESSIONS)) sessions of the real recipes, one budget =="
make_project "${S}/proj" 0
measure bridged "${S}/proj"
assert_eq "every session exited 0" 0 "${RC_FAILS}"
assert_ge "more than one unit of work ran at once (not met by running nothing)" 2 "${PEAK}"
if [ "${PEAK}" -le "${BUDGET}" ]; then pass "peak concurrent work ${PEAK} <= budget ${BUDGET}"; else fail "peak concurrent work ${PEAK} exceeds budget ${BUDGET}"; fi
note "measured peak ${PEAK} of budget ${BUDGET} across $((RUST_SESSIONS + E2E_SESSIONS + DEVTOOLS_SESSIONS)) sessions"
cp "${S}/calls.log" "${S}/calls.bridged.log"
verdict="$(
	python3 -I - "${S}/calls.bridged.log" "${BUDGET}" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
budget = int(sys.argv[2])
out = []
cargo = [r for r in rows if r["kind"] in ("nextest", "test", "build")]
pw = [r for r in rows if r["kind"] == "playwright"]
runs = [r for r in cargo if r["kind"] in ("nextest", "test") and not r["no_run"]]
compiles = [r for r in cargo if "compile_n" in r]
out.append("calls %d %d %d %d %d" % (
    sum(1 for r in cargo if r["kind"] == "nextest" and r["no_run"]),
    sum(1 for r in cargo if r["kind"] == "nextest" and not r["no_run"]),
    sum(1 for r in cargo if r["kind"] == "test" and r["no_run"]),
    sum(1 for r in cargo if r["kind"] == "test" and not r["no_run"]),
    sum(1 for r in cargo if r["kind"] == "build")))
out.append("compile_in_test_phase %d" % sum(1 for r in runs if "compile_n" in r))
out.append("compile_without_jobserver %d" % sum(1 for r in compiles if not r["compile_jobserver"]))
out.append("compile_over_budget %d" % sum(1 for r in compiles if r["compile_n"] > budget))
out.append("tests_unsized %d" % sum(1 for r in runs if r.get("width_env") is None))
out.append("tests_over_budget %d" % sum(1 for r in runs if r.get("tests_n", 0) > budget))
out.append("tests_unsized_argv %d" % sum(1 for r in runs if not r.get("tests_sized_by_argv")))
out.append("pw_workers_flags %s" % sorted(set(sum(1 for a in r["args"] if a.startswith("--workers")) for r in pw)))
out.append("pw_workers_value %s" % sorted(set(a for r in pw for a in r["args"] if a.startswith("--workers"))))
out.append("pw_width_env %s" % sorted(set(str(r["width_env"]) for r in pw)))
out.append("pw_dev_tools %s" % sorted(set(str(r["dev_tools"]) for r in pw)))
out.append("quoted_filter_kept %d" % sum(1 for r in runs if "--test" in r["args"] and r["args"][r["args"].index("--test") + 1] == "*"))
print("\n".join(out))
PY
)"
field() { printf '%s\n' "${verdict}" | sed -n "s/^$1 //p"; }
R="${RUST_SESSIONS}"
assert_eq "calls per kind: nextest --no-run / run, cargo test --no-run / run, cargo build" \
	"$((R * 7)) $((R * 7)) $((R * 4)) $((R * 4)) $((R * 2))" "$(field calls)"
assert_eq "every test run's compile happened in its --no-run phase, none in the tests' lease" 0 "$(field compile_in_test_phase)"
assert_eq "every compile ran with a jobserver" 0 "$(field compile_without_jobserver)"
assert_eq "no compile was wider than the budget" 0 "$(field compile_over_budget)"
assert_eq "every test phase ran under a lease (RUNQUOTA_RUN_WIDTH is set)" 0 "$(field tests_unsized)"
assert_eq "no test phase ran more tests at once than the budget" 0 "$(field tests_over_budget)"
assert_eq "every test phase got its width on its command line (nextest --test-threads, libtest --test-threads)" 0 "$(field tests_unsized_argv)"
assert_eq "playwright kept exactly its own --workers=1, the adapter added none" "[1]" "$(field pw_workers_flags)"
assert_eq "playwright's worker flag is untouched" "['--workers=1']" "$(field pw_workers_value)"
assert_eq "playwright ran under a lease (RUNQUOTA_RUN_WIDTH is set)" "['1']" "$(field pw_width_env)"
assert_eq "VAR=value words before the prefix reach the command (CODETRACER_DEV_TOOLS 0 and 1)" "['0', '1']" "$(field pw_dev_tools)"
assert_eq "a quoted --test '*' survives the bridge unsplit" "$((RUST_SESSIONS))" "$(field quoted_filter_kept)"

echo "== 3. captured output and exit statuses =="
# The recipe captured cargo's JSON through `$(...)` and `jq` found the executable, or it would have failed above.
no_op="$(cat "${S}"/out.bridged.rust.* | grep -c 'treating as no-op')"
assert_eq "nextest's exit 4 passed through the bridge: the recipe tolerated it ($((RUST_SESSIONS * 2)) times)" "$((RUST_SESSIONS * 2))" "${no_op}"
: >"${S}/calls.log"
RQB_SESSION=fail RQB_FAIL_NEXTEST=1 CT_USER_STATE_SANDBOX=0 run_recipe "${S}/proj" "${S}/out.fail" test-rust
rc=$?
assert_eq "a failing nextest (exit 1) fails the recipe" 1 "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)"

echo "== 4. the escape hatch and its control =="
RQ='' measure off "${S}/proj"
assert_eq "RQ= : every session still exited 0" 0 "${RC_FAILS}"
assert_ge "RQ= turns the bridge off: the same sessions then exceed the budget" $((BUDGET + 1)) "${PEAK}"
note "unbridged peak ${PEAK} (budget ${BUDGET})"

echo "== 5. the recipe's own sandbox re-execution =="
probe_out="$(cd "${S}/proj" && HOME="${S}/home" TMPDIR="${S}/tmp" bash -c '. ci/lib/codetracer-home.sh; ct_user_state_sandbox_enable && echo yes || echo no' 2>/dev/null | tail -1)"
if [ "${probe_out}" = yes ]; then
	: >"${S}/calls.log"
	RQB_SESSION=sandbox run_recipe "${S}/proj" "${S}/out.sandbox" test-rust
	rc=$?
	assert_eq "test-rust exited 0 inside its sandbox" 0 "${rc}"
	assert_eq "the run really was sandboxed" 1 "$(grep -c 'running in a sandbox' "${S}/out.sandbox")"
	sb="$(
		python3 -I - "${S}/calls.log" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
compiles = [r for r in rows if "compile_n" in r]
runs = [r for r in rows if r["kind"] in ("nextest", "test") and not r["no_run"]]
print(len(compiles), sum(1 for r in compiles if r["compile_jobserver"]),
      len(runs), sum(1 for r in runs if r.get("width_env") is not None and "compile_n" not in r))
PY
	)"
	assert_eq "inside the sandbox every compile had a jobserver and every test phase a lease (compiles, with jobserver, test runs, leased)" "13 13 11 11" "${sb}"
else
	note "SKIPPED: this host has no usable user-state sandbox (ct_user_state_sandbox_enable failed), so the recipe does not re-execute itself"
fi

echo "== 6. the bridge script's probes, and standard output through the real runquota =="
B="${REPO_ROOT}/scripts/runquota-bridge.sh"
assert_eq "x=\$(runquota run -- ...) captures only the command's output" "hi" "$(runquota run -- printf hi)"
assert_eq "x=\$(runquota jobserver -- ...) captures only the command's output" "hi" "$(runquota jobserver -- printf hi)"
assert_eq "through the bridge script: run" "hi" "$("${B}" run -- printf hi)"
assert_eq "through the bridge script: jobserver" "hi" "$("${B}" jobserver -- printf hi)"
assert_eq "with no daemon answering, the command still runs, output clean" "hi" \
	"$(RUNQUOTA_SOCKET="${S}/none.sock" "${B}" run -- printf hi 2>/dev/null)"
"${B}" run -- sh -c 'exit 4'
assert_eq "exit status 4 passes through run" 4 "$?"
"${B}" jobserver -- sh -c 'exit 7'
assert_eq "exit status 7 passes through jobserver" 7 "$?"
mkdir -p "${S}/old"
printf '#!/usr/bin/env bash\necho "usage: runquota ..."; exit 0\n' >"${S}/old/runquota"
chmod +x "${S}/old/runquota"
out="$(PATH="${S}/old:${PATH}" "${B}" run -- echo ran)"
assert_eq "a runquota without the verb is not used; the command still runs" "ran" "${out}"
PATH="${S}/old:${PATH}" "${B}" active run
assert_eq "and the bridge reports it inactive" 1 "$?"
"${B}" active run
assert_eq "the real runquota is reported active (run)" 0 "$?"
"${B}" active jobserver
assert_eq "the real runquota is reported active (jobserver)" 0 "$?"
# shellcheck disable=SC2016 # expanded by the inner shell
out="$(RQ='env BRIDGED=yes' "${B}" run -- sh -c 'echo ${BRIDGED:-no}')"
assert_eq "RQ=<prefix> replaces the prefix" yes "${out}"
RQ='' "${B}" active run
assert_eq "RQ= reports inactive" 1 "$?"
out="$(PATH="$(dirname "$(command -v bash)"):$(dirname "$(command -v env)")" "${B}" run -- echo plain 2>&1)"
assert_eq "with no runquota on PATH the command runs unchanged" plain "${out}"

# The `test` verb's own contract, through the real runquota and the private daemon.
mkdir -p "${S}/failc"
printf '#!/usr/bin/env bash\ncase " $* " in *" --no-run "*) echo compile-failed >&2; exit 101 ;; esac\necho tests-ran\n' >"${S}/failc/cargo"
chmod +x "${S}/failc/cargo"
out="$(PATH="${S}/failc:${PATH}" "${B}" test -- cargo test 2>/dev/null)"
rc=$?
assert_eq "test: a failing compile is the command's status (101) and no tests run" "101 []" "${rc} [${out}]"
# shellcheck disable=SC2016 # expanded by the stand-in, not here
printf '#!/usr/bin/env bash\ncase " $* " in *" --no-run "*) echo compiled >&2; exit 0 ;; esac\necho "tests-ran w=${RUNQUOTA_RUN_WIDTH:-} args=$*"\n' >"${S}/failc/cargo"
out="$(PATH="${S}/failc:${PATH}" "${B}" test -- cargo test 2>/dev/null)"
case "${out}" in
"tests-ran w="[1-3]" args=test -j "[1-3]" -- --test-threads="[1-3]) pass "test: \$(...) captures only the tests' output, run under a lease with -j and libtest --test-threads from it (${out})" ;;
*) fail "test: captured [${out}]" ;;
esac
"${B}" active test
assert_eq "the real runquota is reported active (test)" 0 "$?"

# The compile phase gets only build and filter options. A stand-in that records each phase's
# arguments and, like the real nextest, refuses --no-run with a runner option (exit 2).
mkdir -p "${S}/argc"
cat >"${S}/argc/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${RQB_PHASES:?}"
case " $* " in
*" --no-run "*)
	for a in "$@"; do
		case "${a%%=*}" in --no-fail-fast | --nff | --fail-fast | --ff | --max-fail | --retries | -j | --test-threads) exit 2 ;; esac
	done
	case " $* " in *" test "*" --doc "*) exit 101 ;; esac
	;;
*) echo "tests w=${RUNQUOTA_RUN_WIDTH:-} args=$*" ;;
esac
EOF
chmod +x "${S}/argc/cargo"
phases() { # <cmd...> : run CMD through the bridge's test verb; prints "rc | compile phase | test phase output"
	: >"${S}/phases"
	local o rc
	o="$(PATH="${S}/argc:${PATH}" RQB_PHASES="${S}/phases" "${B}" "$@" 2>/dev/null)"
	rc=$?
	printf '%s | %s | %s' "${rc}" "$(grep -e '--no-run' "${S}/phases" || true)" "${o}"
}
out="$(phases test -- cargo nextest run --release --no-fail-fast --max-fail 3 -j 8 --retries 2 -p ct --bin replay-server -E 'test(x)' --run-ignored=all name_filter -- --nocapture)"
case "${out}" in
"0 | nextest run --no-run --release -p ct --bin replay-server | tests w="[1-3]" args=nextest run --release --no-fail-fast --max-fail 3 -j "[1-3]" --retries 2 -p ct --bin replay-server -E test(x) --run-ignored=all name_filter --build-jobs="[1-3]" -- --nocapture")
	pass "test: --no-fail-fast, --max-fail, -j and --retries stay out of the compile and reach the tests (-j capped)"
	;;
*) fail "test: runner options: [${out}]" ;;
esac
out="$(phases test -- cargo nextest run -r --archive-file a.tar.zst)"
case "${out}" in
"0 |  | tests w="[1-3]" args=nextest run -r --archive-file a.tar.zst --test-threads="[1-3]" --build-jobs="[1-3]) pass "test: a reuse-build run (--archive-file) compiles nothing first" ;;
*) fail "test: --archive-file: [${out}]" ;;
esac
out="$(RQ='env RUNQUOTA_RUN_WIDTH=2' phases test -- cargo --locked nextest run -r --build-jobs 16)"
assert_eq "test: cargo's global options before the subcommand are kept, and an explicit --build-jobs is capped" \
	"0 |  | tests w=2 args=--locked nextest run -r --build-jobs 2 --test-threads=2" "${out}"
out="$(phases test -- cargo --locked nextest run -r -p ct --no-fail-fast)"
case "${out}" in
"0 | --locked nextest run --no-run -r -p ct | "*) pass "test: the compile phase keeps cargo's global options and nextest's -r" ;;
*) fail "test: compile phase with global options: [${out}]" ;;
esac
out="$(phases test -- cargo test --doc -p ct)"
case "${out}" in
"0 |  | tests w="[1-3]" args=test --doc -p ct -j "[1-3]" -- --test-threads="[1-3]) pass "test: cargo test --doc skips the --no-run phase and runs under one lease" ;;
*) fail "test: cargo test --doc: [${out}]" ;;
esac
out="$(RQ='env RUNQUOTA_RUN_WIDTH=2' phases test -- cargo nextest run -j 8 --test-threads=9 -- -j 7)"
assert_eq "test: the grant caps -j / --test-threads after nextest run, not after --, and adds --build-jobs" \
	"0 |  | tests w=2 args=nextest run -j 2 --test-threads=2 --build-jobs=2 -- -j 7" "${out}"
out="$(RQ='env RUNQUOTA_RUN_WIDTH=4' NEXTEST_TEST_THREADS=1 phases test -- cargo nextest run -j 3)"
assert_eq "test: a smaller NEXTEST_TEST_THREADS the caller set wins over the grant" "0 |  | tests w=4 args=nextest run -j 1 --build-jobs=4" "${out}"
out="$(RQ='env RUNQUOTA_RUN_WIDTH=2' phases test -- cargo test -j 9 --release name -- --test-threads=9 --nocapture)"
assert_eq "test: cargo test's -j and libtest's --test-threads after -- are capped at the grant" \
	"0 |  | tests w=2 args=test -j 2 --release name -- --test-threads=2 --nocapture" "${out}"
out="$(RQ='env RUNQUOTA_RUN_WIDTH=2' phases test -- cargo test -- --test-threads 9)"
assert_eq "test: ... and in its two-word form" "0 |  | tests w=2 args=test -j 2 -- --test-threads 2" "${out}"
out="$(RQ='env RUNQUOTA_RUN_WIDTH=4' phases test-serial -- cargo nextest run --profile single -j 4)"
assert_eq "test-serial: the tests run at width 1 even under an RQ override" \
	"0 |  | tests w=4 args=nextest run --profile single -j 1 --build-jobs=4" "${out}"
out="$(phases test-serial -- cargo nextest run --profile single)"
case "${out}" in
"0 | nextest run --no-run | tests w=1 args=nextest run --profile single --test-threads=1 --build-jobs=1") pass "test-serial: the tests' lease is width 1 under the real runquota" ;;
*) fail "test-serial under the real runquota: [${out}]" ;;
esac

# Inside an outer lease that holds the whole budget, no verb may ask the host for a `run` lease: it
# would wait behind its own parent for ever (runquota 0.1.3: `run` inside `run` or `jobserver`).
# shellcheck disable=SC2016 # expanded by the inner shell
out="$(timeout 30 runquota run --width "${BUDGET}" -- "${B}" run -- sh -c 'echo "ran w=$RUNQUOTA_RUN_WIDTH"' 2>/dev/null)"
rc=$?
assert_eq "nested: run inside a run lease runs in it, without a second lease" "0 ran w=${BUDGET}" "${rc} ${out}"
out="$(timeout 30 runquota jobserver --width "${BUDGET}" -- env PATH="${S}/argc:${PATH}" RQB_PHASES="${S}/phases" "${B}" test -- cargo nextest run -j 9 2>/dev/null)"
rc=$?
assert_eq "nested: test inside a jobserver lease compiles in it and sizes the tests by its width" \
	"0 tests w=${BUDGET} args=nextest run -j ${BUDGET} --build-jobs=${BUDGET}" "${rc} ${out}"
out="$(timeout 30 runquota jobserver --width "${BUDGET}" -- env PATH="${S}/argc:${PATH}" RQB_PHASES="${S}/phases" RQ='runquota run --' "${B}" test-serial -- cargo nextest run 2>/dev/null)"
rc=$?
assert_eq "nested: an RQ override is not applied inside a lease; test-serial still runs at 1" \
	"0 tests w=1 args=nextest run --test-threads=1 --build-jobs=1" "${rc} ${out}"
# shellcheck disable=SC2016 # expanded by the inner shell
out="$(timeout 30 runquota run --width "${BUDGET}" -- "${B}" jobserver -- sh -c 'echo "js w=$RUNQUOTA_RUN_WIDTH"' 2>/dev/null)"
rc=$?
assert_eq "nested: jobserver inside a run lease takes a sub-lease of it" "0 js w=${BUDGET}" "${rc} ${out}"

# A nested `run` writes the width into the command lines the adapters know.
mkdir -p "${S}/nimstub"
printf '#!/usr/bin/env bash\necho "nim $*"\n' >"${S}/nimstub/nim"
chmod +x "${S}/nimstub/nim"
out="$(timeout 30 runquota run --width "${BUDGET}" -- "${B}" run -- echo npx playwright test --workers=8 a.spec 2>/dev/null)"
assert_eq "nested: run caps Playwright's --workers at the outer width" "npx playwright test --workers=${BUDGET} a.spec" "${out}"
out="$(timeout 30 runquota jobserver --width "${BUDGET}" -- "${B}" run --width 1 -- echo npx playwright test 2>/dev/null)"
assert_eq "nested: run --width 1 inside a lease still runs Playwright at 1" "npx playwright test --workers=1" "${out}"
out="$(timeout 30 runquota run --width "${BUDGET}" -- "${B}" run -- echo npx playwright test --grep -jx -j9 -- -j7 2>/dev/null)"
assert_eq "nested: Playwright's option values and the words after -- are not widths" \
	"npx playwright test --grep -jx -j${BUDGET} -- -j7" "${out}"
out="$(timeout 30 runquota run --width "${BUDGET}" -- "${B}" run -- echo npx playwright test -g -j5 -- -j7 2>/dev/null)"
assert_eq "nested: ... and without a width of its own Playwright gets one, before --" \
	"npx playwright test --workers=${BUDGET} -g -j5 -- -j7" "${out}"
out="$(timeout 30 runquota run --width "${BUDGET}" -- "${B}" run -- echo npx playwright test --grep -- -j8 2>/dev/null)"
assert_eq "nested: ... and a value that is itself -- does not end Playwright's options" \
	"npx playwright test --grep -- -j${BUDGET}" "${out}"
# The one-word forms of the flags runquota takes only as two words are split, nested or not.
# shellcheck disable=SC2016 # expanded by the inner shell
out="$(timeout 30 runquota run --width "${BUDGET}" -- "${B}" run --width=1 --stats-key=rqb -- sh -c 'echo "w=$RUNQUOTA_RUN_WIDTH"' 2>/dev/null)"
assert_eq "nested: run --width=1 --stats-key=k is read and passed on as runquota takes it" "w=1" "${out}"
# shellcheck disable=SC2016 # expanded by the inner shell
out="$("${B}" run --width=2 --stats-key=rqb -- sh -c 'echo "w=$RUNQUOTA_RUN_WIDTH"' 2>/dev/null)"
assert_eq "run --width=2 --stats-key=k at top level takes a lease of 2" "w=2" "${out}"
out="$(timeout 30 runquota run --width "${BUDGET}" -- env PATH="${S}/nimstub:${PATH}" "${B}" run --width 1:2 -- nim c x.nim 2>/dev/null)"
assert_eq "nested: run gives nim the smaller of the outer width and its own --width as --parallelBuild" "nim c --parallelBuild:2 x.nim" "${out}"

# The jobserver clients' cases need a make that reads a `fifo:` jobserver, which GNU make does from
# 4.4; an older make runs at its own width, and these cases are then not run.
make_reads_fifo=0
if command -v make >/dev/null 2>&1; then
	mv="$(make --version 2>/dev/null | sed -n '1s/^GNU Make \([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p')"
	if [ -n "${mv}" ] && { [ "${mv% *}" -gt 4 ] || { [ "${mv% *}" -eq 4 ] && [ "${mv#* }" -ge 4 ]; }; }; then
		make_reads_fifo=1
	fi
fi

# Nested runs started in parallel by a jobserver-aware parent share the outer jobserver's tokens
# instead of each taking its whole width: two make jobs under a jobserver of the whole budget, each
# a nested `run` that holds its width for a second, have widths that add up to the budget (make
# takes a token for the second job; the one left goes to one of the runs).
if [ "${make_reads_fifo}" = 1 ]; then
	mkdir -p "${S}/mk"
	# Each job prints the width its nested run was given (the inner sh expands it) and holds it.
	cat >"${S}/mk/Makefile" <<'MK'
all: a b
a b:
	@"$(B)" run -- sh -c 'echo $$RUNQUOTA_RUN_WIDTH; sleep 1'
MK
	out="$(timeout 60 runquota jobserver --width "${BUDGET}" -- make -s -j -C "${S}/mk" B="${B}" 2>"${S}/mk/err")"
	rc=$?
	[ "${rc}" = 0 ] || note "make: $(tail -3 "${S}/mk/err" | tr '\n' ' ')"
	sum=0
	for x in ${out}; do sum=$((sum + x)); done
	assert_eq "nested: two parallel make jobs' runs share the jobserver (widths add up to the budget)" "0 ${BUDGET}" "${rc} ${sum}"
else
	note "NOT RUN: nested runs sharing a jobserver under make -j (no GNU make >= 4.4 on PATH)"
fi

# A call that re-entered through a jobserver which got no lease (no daemon answers) runs its
# command once, at the outer width, instead of re-entering again.
: >"${S}/reentry"
# shellcheck disable=SC2016 # expanded by the inner shell
out="$(RUNQUOTA_SOCKET="${S}/none.sock" RUNQUOTA_PARENT_LEASE=1 RUNQUOTA_RUN_WIDTH=3 \
	timeout 20 "${B}" run -- sh -c 'echo x >>"$1"; echo "w=$RUNQUOTA_RUN_WIDTH"' sh "${S}/reentry" 2>/dev/null)"
rc=$?
assert_eq "nested: with no daemon a re-entered call runs its command once, at the outer width" "0 w=3 1" \
	"${rc} ${out} $(wc -l <"${S}/reentry" | tr -d ' ')"
# A signal sent only to the bridge reaches the command it runs at once, and the command's own end
# comes back: TERM, INT and HUP stop a command that would otherwise sleep 6 s (143, 130, 129), and a
# command that traps TERM and exits 0 returns 0. That holds whether the bridge holds tokens (it
# forwards the signal) or took none (it exec'd the command), and under an outer `run` lease through
# its jobserver sub-lease. Afterwards the jobserver holds exactly its BUDGET-1 tokens again: one less
# is a leak, one more a double return. `set -m` gives the bridge a signal disposition of its own (a
# background job of a shell without job control ignores INT, and an ignored signal cannot be
# trapped). Time is read from SECONDS, which every bash has.
# shellcheck disable=SC2016 # expanded by the inner shells
sig_case() { # <outer runquota verb> <bridge width> <signal> <command> [<how many signals>]
	timeout 30 runquota "$1" --width "${BUDGET}" -- bash -c '
	set -m
	toks() { # the tokens in the jobserver FIFO, counted and put back
		local f n=0 t s=""
		[ -p "${RUNQUOTA_JOBSERVER_FIFO:-}" ] || return 0
		exec {f}<>"${RUNQUOTA_JOBSERVER_FIFO}"
		while IFS= read -r -n 1 -t 0.2 -u "$f" t; do n=$((n + 1)); s="$s$t"; done
		printf "%s" "$s" >&"$f"
		exec {f}<&-
		echo " toks=$n"
	}
	"$1" run --width "$2" -- sh -c "$4" & p=$!
	sleep 0.5; t0=$SECONDS
	for ((i = 0; i < ${5:-1}; i++)); do kill -s "$3" "$p" 2>/dev/null; done
	wait "$p"; rc=$?
	if [ $((SECONDS - t0)) -lt 3 ]; then s=fast; else s=slow; fi
	echo "rc=$rc $s$(toks)"
	"$1" run -- sh -c "echo again=\$RUNQUOTA_RUN_WIDTH"' sh "${B}" "$2" "$3" "$4" "${5:-1}" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'
}
# shellcheck disable=SC2016 # expanded by the command's shell
sleeper='echo held=$RUNQUOTA_RUN_WIDTH; exec sleep 6'
# shellcheck disable=SC2016 # expanded by the command's shell
trapper='trap "kill \$!; exit 0" TERM; echo held=$RUNQUOTA_RUN_WIDTH; sleep 6 & wait'
spare=$((BUDGET - 1))
assert_eq "nested: a TERM to a bridge that holds tokens stops its command at once (143), tokens back once" \
	"held=${BUDGET} rc=143 fast toks=${spare} again=${BUDGET}" "$(sig_case jobserver "${BUDGET}" TERM "${sleeper}")"
# A shell that started this test in the background without job control (`nohup ... &`) left INT
# ignored, and an ignored signal is inherited and cannot be trapped or delivered: the command
# ignores it with or without the bridge, so the case is not run.
if [ "$(trap -p INT)" = "trap -- '' SIGINT" ]; then
	note "NOT RUN: INT forwarding (this test was started with INT ignored: $(trap -p INT))"
else
	assert_eq "nested: ... an INT likewise (130)" \
		"held=${BUDGET} rc=130 fast toks=${spare} again=${BUDGET}" "$(sig_case jobserver "${BUDGET}" INT "${sleeper}")"
fi
assert_eq "nested: ... a HUP likewise (129)" \
	"held=${BUDGET} rc=129 fast toks=${spare} again=${BUDGET}" "$(sig_case jobserver "${BUDGET}" HUP "${sleeper}")"
assert_eq "nested: ... and a command that traps the TERM and exits 0 returns 0" \
	"held=${BUDGET} rc=0 fast toks=${spare} again=${BUDGET}" "$(sig_case jobserver "${BUDGET}" TERM "${trapper}")"
assert_eq "nested: ... under an outer run lease, through its jobserver sub-lease" \
	"held=${BUDGET} rc=143 fast again=${BUDGET}" "$(sig_case run "${BUDGET}" TERM "${sleeper}")"
assert_eq "nested: a TERM to a bridge that took no tokens reaches its exec'd command (143)" \
	"held=1 rc=143 fast toks=${spare} again=${BUDGET}" "$(sig_case jobserver 1 TERM "${sleeper}")"
# A burst of signals must not end the bridge while its command runs: with five TERMs back to back to
# a bridge that holds tokens, whose command ignores TERM and exits 7 after 2 s, the bridge waits for
# it and returns 7. In a burst `wait` can return before the handler for the latest signal has run,
# and a bridge that decided from its handlers whether to wait again left early, gave the tokens
# back and died of the TERM while the command ran on (143, measured under bash 5.1, 5.2 and 5.3).
# shellcheck disable=SC2016 # expanded by the command's shell
ignorer='trap "" TERM; echo held=$RUNQUOTA_RUN_WIDTH; sleep 2; exit 7'
assert_eq "nested: a burst of TERMs that the command ignores leaves the bridge waiting for it (7)" \
	"held=${BUDGET} rc=7 fast toks=${spare} again=${BUDGET}" "$(sig_case jobserver "${BUDGET}" TERM "${ignorer}" 5)"
# A signal that bash handles after the bridge's last look for one and just before its `wait` blocks
# must still reach the command. A DEBUG trap, which `set -T` carries into the bridge's functions
# (the bridge is sourced, so they run in the test's shell), sends the TERM at exactly that point.
# A handler that only recorded the signal let the command run its 3 s and exit 5.
cat >"${S}/prewait.sh" <<'EOF'
set -T
trap '[ -z "${__rq_sent:-}" ] && [[ ${BASH_COMMAND} == "wait \"\$_RQ_CHILD\"" ]] && { __rq_sent=1; kill -TERM $$; }' DEBUG
# shellcheck disable=SC1090 # the bridge under test, named by the caller
source "$1" run -- sh -c 'sleep 3; exit 5'
EOF
# shellcheck disable=SC2016 # expanded by the inner shell
out="$(timeout 30 runquota jobserver --width "${BUDGET}" -- bash -c '
	t0=$SECONDS; bash "$1" "$2"; rc=$?
	if [ $((SECONDS - t0)) -lt 2 ]; then s=fast; else s=slow; fi
	echo "rc=$rc $s"' sh "${S}/prewait.sh" "${B}" 2>/dev/null)"
assert_eq "nested: a TERM handled just before the bridge waits still stops its command (143)" "rc=143 fast" "${out}"
# The bridge ends by the signal it forwarded, not by an exit status that imitates one: its parent
# sees "killed by SIGTERM" (Python's returncode -15), so a caller that checks how its child ended
# (a shell loop under Ctrl-C) stops. A bridge that exited 143 instead reads as a plain failure.
# After several signals it dies of the one the command died of. A HUP and a TERM that are pending
# together are handled HUP first (bash runs pending handlers in signal-number order), so the TERM is
# forwarded last; the command ignores TERM and dies of the HUP, and so must the bridge (returncode
# -1). A bridge that remembered only the last signal it forwarded did not recognise the HUP and
# exited 129. The DEBUG trap of the pre-wait case sends both, so that both are pending at once:
# sent from outside while the bridge is in `wait`, bash runs only the handler of the later one.
if command -v python3 >/dev/null 2>&1; then
	cat >"${S}/diesig.py" <<'EOF'
import signal, subprocess, sys, time
# diesig.py BRIDGE COMMAND SIGNAL...: start COMMAND through the bridge, send the signals back to back
# after half a second, print how the bridge ended.
p = subprocess.Popen([sys.argv[1], "run", "--", "sh", "-c", sys.argv[2]])
time.sleep(0.5)
for name in sys.argv[3:]:
    p.send_signal(getattr(signal, "SIG" + name))
print("returncode=%d" % p.wait())
EOF
	diesig() { # <command> <signal>...: "held=W returncode=N", under a jobserver of the whole budget
		timeout 30 runquota jobserver --width "${BUDGET}" -- python3 -I "${S}/diesig.py" "${B}" "$@" 2>/dev/null |
			tr '\n' ' ' | sed 's/ $//'
	}
	# held=BUDGET: the bridge took tokens, so the signals went through its forwarding path, not an exec.
	assert_eq "nested: the bridge dies of the TERM it forwarded (returncode -15, not 143)" \
		"held=${BUDGET} returncode=-15" "$(diesig "${sleeper}" TERM)"
	cat >"${S}/endhow.py" <<'EOF'
import subprocess, sys
# endhow.py COMMAND...: run COMMAND and print how it ended (a negative returncode: killed by a signal).
print("returncode=%d" % subprocess.Popen(sys.argv[1:]).wait())
EOF
	cat >"${S}/prewait-hup.sh" <<'EOF'
set -T
trap '[ -z "${__rq_sent:-}" ] && [[ ${BASH_COMMAND} == "wait \"\$_RQ_CHILD\"" ]] && { __rq_sent=1; kill -HUP $$; kill -TERM $$; }' DEBUG
# shellcheck disable=SC1090 # the bridge under test, named by the caller
source "$1" run -- sh -c 'trap "" TERM; exec sleep 6'
EOF
	out="$(timeout 30 runquota jobserver --width "${BUDGET}" -- python3 -I "${S}/endhow.py" bash "${S}/prewait-hup.sh" "${B}" 2>/dev/null)"
	assert_eq "nested: ... and of the HUP the command died of when a HUP and a TERM were pending together (returncode -1)" \
		"returncode=-1" "${out}"
else
	note "NOT RUN: how the bridge ends after a forwarded signal (no python3 on PATH)"
fi
# A call that takes no tokens runs its command as it is: a descriptor the caller passed on (a
# pipe-based jobserver's 7 and 8) reaches it. One that takes tokens holds the FIFO on a descriptor
# of bash's choosing, which the command does not inherit, and leaves the caller's 7 alone.
# shellcheck disable=SC2016 # expanded by the inner shells
out="$(timeout 30 runquota jobserver --width "${BUDGET}" -- bash -c '
	exec 7</dev/null 8</dev/null
	"$1" run --width 1 -- sh -c "[ -e /proc/self/fd/7 ] && [ -e /proc/self/fd/8 ] && echo kept || echo closed"
	"$1" run -- sh -c "echo w=\$RUNQUOTA_RUN_WIDTH; [ -e /proc/self/fd/7 ] && echo kept7 || echo closed7; ls /proc/self/fd | wc -l"
	sh -c "ls /proc/self/fd | wc -l"
	' sh "${B}" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
if [ -d /proc/self/fd ]; then
	# The last number is the same `ls` run directly in the same place: the command sees no
	# descriptor more than that (a leaked FIFO would be one more).
	base="${out##* }"
	assert_eq "nested: fds 7 and 8 of the caller reach the command; the token FIFO does not" \
		"kept w=${BUDGET} kept7 ${base} ${base}" "${out}"
else
	note "NOT RUN: descriptor inheritance (no /proc)"
fi
# A jobserver client (make) under a nested run takes the tokens itself: the bridge holds none, so
# the make below gets the whole budget (its own slot plus BUDGET-1 tokens) for its parallel jobs.
# make has no -j of its own: it follows the jobserver in MAKEFLAGS (a bare -j would run unbounded
# and pass whoever held the tokens). A bridge that held the tokens itself left make a peak of 1.
# And RUNQUOTA_RUN_WIDTH stays the outer width in make's recipes, so a bridge call under that make
# is sized as without this one (a bridge that set it to 1 for make sized every such call at 1).
if [ "${make_reads_fifo}" = 1 ]; then
	mkdir -p "${S}/mkc"
	# Each of BUDGET+2 jobs records itself and holds its slot for a second; the peak is counted.
	cat >"${S}/mkc/Makefile" <<'MK'
J := $(shell seq 1 $(N))
all: $(J)
$(J):
	@echo start >>"$(LOG)"; sleep 1; echo end >>"$(LOG)"
MK
	: >"${S}/mkc/log"
	out="$(timeout 60 runquota jobserver --width "${BUDGET}" -- "${B}" run -- make -s -C "${S}/mkc" N=$((BUDGET + 2)) LOG="${S}/mkc/log" 2>&1)"
	rc=$?
	# make ran BUDGET jobs at once: it had every slot, and no more.
	peak="$(awk '/start/{c++; if (c>m) m=c} /end/{c--} END{print m+0}' "${S}/mkc/log")"
	assert_eq "nested: run of make leaves the tokens to make, which runs the budget's width" "0 ${BUDGET}" "${rc} ${peak}"
	# shellcheck disable=SC2016 # expanded by make and its recipe's shell
	out="$(timeout 30 runquota jobserver --width "${BUDGET}" -- "${B}" run -- make -s -f /dev/null \
		--eval 'all: ; @echo w=$$RUNQUOTA_RUN_WIDTH' 2>/dev/null)"
	assert_eq "nested: ... and its recipes see the outer width in RUNQUOTA_RUN_WIDTH" "w=${BUDGET}" "${out}"
else
	note "NOT RUN: a nested run of a jobserver client (no GNU make >= 4.4 on PATH)"
fi
# A `make -jN` between the lease and the call serves its own slots: the call takes none of them.
# shellcheck disable=SC2016 # expanded by the inner shell
out="$(timeout 30 runquota jobserver --width "${BUDGET}" -- env MAKEFLAGS="-j8 --jobserver-auth=fifo:/tmp/other" \
	"${B}" run -- sh -c 'echo "w=$RUNQUOTA_RUN_WIDTH"' 2>/dev/null)"
assert_eq "nested: under another jobserver's MAKEFLAGS the call takes no tokens from the lease" "w=1" "${out}"

# `just test-gui` also builds the sibling recorders and backends first (its
# `build-siblings` prerequisite), and those builds are the heavier half of it.
# Their bound is the companion gate's; it starts its own private daemon. Its
# negative control is `ci/test/build-siblings-runquota-test.sh --mutate`.
echo "== build-siblings, the prerequisite of test-gui (ci/test/build-siblings-runquota-test.sh) =="
env -u RQ bash "${HERE}/build-siblings-runquota-test.sh"
assert_eq "the sibling builds behind test-gui stay within their budget" 0 "$?"

echo
if [ "${FAILED}" -eq 0 ]; then
	echo "runquota-bridge-test: all assertions passed"
	exit 0
fi
echo "runquota-bridge-test: ${FAILED} assertion(s) FAILED"
exit 1
