#!/usr/bin/env bash
# =============================================================================
# Contract: each sibling build of `scripts/build-siblings.sh` (the
# `build-siblings` prerequisite of `just test-gui`) runs under a RunQuota
# lease, at the width it was granted, instead of assuming every core of the
# machine is its own.
#
#   bash ci/test/build-siblings-runquota-test.sh [--mutate]
#   (or: just test-build-siblings-runquota [--mutate])
#
# A build that lost the bridge still PASSES -- it just runs wider -- so nothing
# but a test of the bound itself notices. This is that test.
#
# WHAT IS REAL
#   * a private `runquotad` (3 CPU slots; its socket in a 0700 scratch
#     directory, RUNQUOTA_SOCKET + RUNQUOTA_ENDPOINT_SCOPE=private, so no other
#     daemon is touched);
#   * the real `just`, the real justfile's `build-siblings` recipe, the real
#     scripts/build-siblings.sh and scripts/runquota-bridge.sh (copied
#     byte-for-byte into throwaway workspaces: the script derives the workspace
#     root from its own location);
#   * the real `runquota` and its jobserver.
#
# WHAT IS STUBBED, AND WHY (a real sibling build is a cold `cargo build
# --release` of minutes to hours per repo, and the thing under test is which
# command reaches the bridge and at what width, not what a compiler does)
#   * `repro exec <dir> -- CMD...` runs CMD unchanged, with the caller's
#     environment and PATH. That is the property of the real `repro exec` the
#     bridge relies on (it finds `runquota`, RQ and RUNQUOTA_SOCKET inside the
#     activated environment); it was measured against the real `repro` (see
#     the commit that added this test). The real one would provision a Nix dev
#     shell per sibling, minutes each.
#   * `cargo` stands in for a sibling's `cargo build`: like the real one it
#     runs 1 + the number of tokens it can take from the GNU make jobserver in
#     MAKEFLAGS, or 8 jobs (the machine's cores) when there is none. Each job
#     is `sleep $BSRQ_SLEEP`, a duration unique to this run (0.2 followed by
#     seven digits of the run's pid), so counting processes with exactly that
#     command line counts this run's concurrent work and nobody else's: a fixed
#     duration also counted the stand-ins of any other bridge test running on
#     the host, and an unbridged --mutate run beside a clean one pushed the
#     clean one over its budget. The stub reads the variable without a
#     default, so a session that lost it fails instead of passing. It
#     writes the entry's artifact, as the real build does.
#     When RQ is not empty it also runs `$RQ true`, as a sibling recipe's own
#     bridge would (native-backend's `{{rqj}} cargo build`), bounded by a
#     timeout so a second lease that hangs is reported.
#   * `go` stands in for the wasm recorder's `go build`, and records GOFLAGS,
#     npm_config_jobs and JOBS (node-gyp's --jobs, which must stay unset so its
#     make keeps following the jobserver).
#   * `nimble` runs `nim c` by name from PATH, as the real build tasks do, and
#     `nim` records its arguments: the `--parallelBuild` build-siblings' shim
#     passes is what is under test. `pkg-config` answers the up-front lookup.
# The peak is read from /proc every few milliseconds, never from a log.
#
# WHAT IT ASSERTS
#   1. static: both `repro exec` build lines of the real script run the build
#      through the bridge, and the bridge is the jobserver verb;
#   2. three workspaces build the same cargo sibling at once: the peak of
#      concurrent jobs is <= the budget and > 1, every cargo saw a jobserver,
#      and every build succeeded (artifact written, row PASS);
#   3. `go build` under the lease gets `-p=<granted width>` in GOFLAGS, and a
#      GOFLAGS the caller already set is kept;
#      node-gyp gets no --jobs (its make follows the jobserver), and both
#      nimble tasks' `nim c` get `--parallelBuild:<width>`;
#   3c. with the documented override RQ="runquota run --width 2 --", the
#      builds still take a jobserver lease, finish (none hang), stay within
#      the budget, see RQ= themselves, and take no second lease inside it;
#   4. RQ= (the escape hatch): the same three builds exceed the budget, so the
#      bound is the bridge's doing, and `go` gets no -p;
#   5. NEGATIVE CONTROL (--mutate): the bridge is deleted from a copy of the
#      real script, and the measurement must then exceed the budget. Prints
#      "MUTATION KILLED" when it does.
# =============================================================================
set -uo pipefail

MUTATE=0
[ "${1:-}" = "--mutate" ] && MUTATE=1

SRC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUDGET=3
SESSIONS=3
PASSED=0
FAILED=0
ok() {
	PASSED=$((PASSED + 1))
	echo "  ok   $*"
}
bad() {
	FAILED=$((FAILED + 1))
	echo "  FAIL $*"
}
note() { echo "  note $*"; }
die() {
	echo "build-siblings-runquota-test: $*" >&2
	exit 2
}
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2], got [$3]"; fi; }

# A private world: nothing a caller's own lease or jobserver exported may reach the builds (the
# bridge treats an inherited RUNQUOTA_RUN_WIDTH as an outer lease), and RQ is this test's to set.
unset RQ RUNQUOTA_RUN_WIDTH RUNQUOTA_JOBSERVER_FIFO RUNQUOTA_JOBSERVER_TREE RUNQUOTA_PARENT_LEASE \
	RUNQUOTA_RUN_STATS_KEY MAKEFLAGS CARGO_MAKEFLAGS MFLAGS GOFLAGS npm_config_jobs JOBS

for tool in runquota runquotad just python3 git timeout; do
	command -v "$tool" >/dev/null 2>&1 || die "$tool is required on PATH"
done
[ "$(runquota jobserver 2>&1 </dev/null | grep -c 'runquota jobserver: missing command')" -ge 1 ] ||
	die "the installed runquota has no jobserver verb"

# A Unix socket path is limited to ~100 bytes: keep the scratch directory short.
S="$(mktemp -d /tmp/bsrq.XXXXXX)" || die "mktemp failed"
chmod 700 "$S"
DAEMON_PID=""
cleanup() {
	[ -n "${BSRQ_KEEP:-}" ] && {
		echo "kept $S" >&2
		return
	}
	if [ -n "$DAEMON_PID" ] && grep -q -- "--socket $S/rq.sock" <<<"$(ps -o args= -p "$DAEMON_PID" 2>/dev/null)"; then
		kill "$DAEMON_PID" 2>/dev/null
		sleep 0.3
	fi
	rm -rf "$S"
}
trap cleanup EXIT

export RUNQUOTA_SOCKET="$S/rq.sock" RUNQUOTA_ENDPOINT_SCOPE=private
runquotad --socket "$S/rq.sock" --cpu-milli $((BUDGET * 1000)) --memory-bytes 68719476736 \
	--no-write-stats --estimate-db "$S/est.db" --observation-db "$S/obs.db" --log-file "$S/rqd.log" \
	>"$S/rqd.out" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 100); do
	runquota status >/dev/null 2>&1 && break
	sleep 0.1
done
runquota status >/dev/null 2>&1 || die "the private runquotad did not answer: $(tail -3 "$S/rqd.log" "$S/rqd.out" 2>/dev/null)"

# --- stubs -------------------------------------------------------------------
BIN="$S/bin"
mkdir -p "$BIN"
cat >"$BIN/repro" <<'STUB'
#!/usr/bin/env bash
# `repro exec <dir> -- CMD...`: run CMD with the caller's environment and PATH.
if [ "${1:-}" = "exec" ]; then
  shift 2
  [ "${1:-}" = "--" ] && shift
  exec "$@"
fi
exit 0
STUB
cat >"$BIN/cargo" <<'STUB'
#!/usr/bin/env -S python3 -I
# Stands in for a sibling's `cargo build`; see ci/test/build-siblings-runquota-test.sh.
import json, os, subprocess, sys
n, tokens, fifo = 8, [], None
for w in os.environ.get("MAKEFLAGS", "").split():
    if w.startswith("--jobserver-auth=fifo:"):
        fifo = w.split(":", 1)[1]
if fifo:
    fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
    while len(tokens) < 7:
        try:
            t = os.read(fd, 1)
        except BlockingIOError:
            break
        if not t:
            break
        tokens.append(t)
    n = 1 + len(tokens)
rq = os.environ.get("RQ")
rec = {"kind": "cargo", "n": n, "jobserver": fifo is not None,
       "width_env": os.environ.get("RUNQUOTA_RUN_WIDTH"),
       "rq": "unset" if rq is None else ("empty" if rq == "" else rq)}
if rq:
    # A sibling recipe's own bridge, which reads RQ, as native-backend's `{{rqj}}` does: a second
    # lease taken inside this build's. Bounded, so a hang is reported rather than waited out.
    rec["nested_rc"] = subprocess.run(["timeout", "20"] + rq.split() + ["true"]).returncode
lf = os.open(os.environ["BSRQ_LOG"], os.O_WRONLY | os.O_APPEND | os.O_CREAT)
os.write(lf, (json.dumps(rec) + "\n").encode())
os.close(lf)
procs = [subprocess.Popen(["sleep", os.environ["BSRQ_SLEEP"]]) for _ in range(n)]
for p in procs:
    p.wait()
if tokens:
    os.write(fd, b"".join(tokens))
art = "target/release/libcodetracer_trace_writer_ffi.so"
os.makedirs(os.path.dirname(art), exist_ok=True)
open(art, "w").write("built\n")
STUB
cat >"$BIN/go" <<'STUB'
#!/usr/bin/env -S python3 -I
# Stands in for `go build -o wazero ...`: records GOFLAGS, writes the artifact.
import json, os, sys
lf = os.open(os.environ["BSRQ_LOG"], os.O_WRONLY | os.O_APPEND | os.O_CREAT)
os.write(lf, (json.dumps({"kind": "go", "goflags": os.environ.get("GOFLAGS"),
                          "npm_jobs": os.environ.get("npm_config_jobs"),
                          "jobs": os.environ.get("JOBS")}) + "\n").encode())
os.close(lf)
a = sys.argv[1:]
out = a[a.index("-o") + 1] if "-o" in a else "a.out"
open(out, "w").write("built\n")
STUB
cat >"$BIN/nimble" <<'STUB'
#!/usr/bin/env bash
# Stands in for nimble: its build tasks start `nim c` by name from PATH, as the real tasks do.
case "${1:-}" in
buildSharedLib) nim c -d:release --app:lib src/x.nim && echo built >libcodetracer_trace_writer.so ;;
buildCtPrint) nim c -d:release -o:ct-print src/x.nim && echo built >ct-print ;;
esac
STUB
cat >"$BIN/nim" <<'STUB'
#!/usr/bin/env bash
# Stands in for nim: records the arguments it was started with. `nim e` runs a NimScript that
# starts `nim c` by name, as a nimble task's build script does.
printf '{"kind": "nim", "args": "%s"}\n' "$*" >>"${BSRQ_LOG:?}"
if [ "${1:-}" = e ]; then nim c inner.nim; fi
STUB
printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/pkg-config"
chmod +x "$BIN"/*

# --- throwaway workspaces ----------------------------------------------------
seed_repo() { # <ws> <repo>
	mkdir -p "$1/$2"
	git -C "$1/$2" init -q
	git -C "$1/$2" -c user.email=t@e.invalid -c user.name=T -c commit.gpgsign=false \
		commit -q --allow-empty -m one
}
make_ws() { # <ws> <mutate:0|1>
	local ws="$1"
	mkdir -p "$ws/codetracer/scripts"
	cp "$SRC_ROOT/justfile" "$ws/codetracer/justfile" || die "cannot copy the justfile"
	cp "$SRC_ROOT/scripts/runquota-bridge.sh" "$ws/codetracer/scripts/" || die "cannot copy the bridge"
	if [ "$2" = 1 ]; then
		sed -E 's/ "\$\{rq_bridge\[@\]\}"//' "$SRC_ROOT/scripts/build-siblings.sh" >"$ws/codetracer/scripts/build-siblings.sh"
		cmp -s "$SRC_ROOT/scripts/build-siblings.sh" "$ws/codetracer/scripts/build-siblings.sh" &&
			die "the mutation changed nothing"
	else
		cp "$SRC_ROOT/scripts/build-siblings.sh" "$ws/codetracer/scripts/"
	fi
	seed_repo "$ws" codetracer-trace-format
	seed_repo "$ws" codetracer-trace-format-nim
	seed_repo "$ws" codetracer-wasm-recorder
}

BSRQ_SLEEP="0.2$(printf '%07d' "$(($$ % 10000000))")"
export BSRQ_SLEEP
cat >"$S/sample.py" <<'EOF'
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

# build <ws> <out> <entry> [args...] : one `just build-siblings --only <entry> --force` run.
build() {
	local ws="$1" out="$2" entry="$3"
	shift 3
	(cd "$ws/codetracer" && timeout 300 env PATH="$BIN:$PATH" BSRQ_LOG="$S/calls.log" \
		just --justfile "$ws/codetracer/justfile" --working-directory "$ws/codetracer" \
		build-siblings --only "$entry" --force "$@") >"$out" 2>&1
}

# measure <tag> <mutate> : SESSIONS concurrent cargo-sibling builds; sets PEAK and RC_FAILS.
measure() {
	local tag="$1" i
	rm -f "$S/stop" "$S/peak" "$S/calls.log"
	python3 -I "$S/sample.py" "$S/stop" "$S/peak" "$BSRQ_SLEEP" &
	local sampler=$! pids=()
	for i in $(seq "$SESSIONS"); do
		make_ws "$S/$tag$i" "$2"
		build "$S/$tag$i" "$S/out.$tag$i" codetracer-trace-format --skip trace-format-nim &
		pids+=($!)
	done
	RC_FAILS=0
	for i in "${pids[@]}"; do wait "$i" || RC_FAILS=$((RC_FAILS + 1)); done
	touch "$S/stop"
	wait "$sampler"
	PEAK="$(cat "$S/peak")"
}

if [ "$MUTATE" = 1 ]; then
	echo "== NEGATIVE CONTROL: the bridge deleted from a copy of the real script =="
	measure mut 1
	echo "mutated: peak concurrent jobs = $PEAK, budget = $BUDGET, sessions failing = $RC_FAILS"
	if [ "$PEAK" -gt "$BUDGET" ]; then
		echo "MUTATION KILLED: without the bridge the sibling builds exceed the budget"
		exit 0
	fi
	echo "MUTATION SURVIVED: the test cannot tell the bridge is gone" >&2
	exit 1
fi

echo "== 1. static, over the real scripts/build-siblings.sh =="
script="$SRC_ROOT/scripts/build-siblings.sh"
# shellcheck disable=SC2016 # the pattern matches the script's literal `$` text
assert_eq "both repro exec build lines run the build through the bridge" 2 \
	"$(grep -cE '^[[:space:]]*repro exec "\$env_dir" -- "\$\{rq_bridge\[@\]\}" bash -c' "$script")"
# shellcheck disable=SC2016 # the pattern matches the script's literal `$` text
assert_eq "no repro exec build line skips it" 0 \
	"$(grep -E '^[[:space:]]*repro exec "\$env_dir" -- bash -c' "$script" | grep -c .)"
# shellcheck disable=SC2016 # the pattern matches the script's literal `$` text
assert_eq "the bridge is the jobserver verb of scripts/runquota-bridge.sh, with the caller's RQ removed" 1 \
	"$(grep -cE 'rq_bridge=\(env -u RQ "\$CT_ROOT/scripts/runquota-bridge.sh" jobserver ' "$script")"

echo "== 2. $SESSIONS workspaces build a cargo sibling at once, budget $BUDGET =="
measure ok 0
assert_eq "every session exited 0" 0 "$RC_FAILS"
if [ "$PEAK" -ge 2 ]; then ok "more than one job ran at once ($PEAK)"; else bad "peak $PEAK: the bound is met by running nothing"; fi
if [ "$PEAK" -le "$BUDGET" ]; then ok "peak concurrent jobs $PEAK <= budget $BUDGET"; else bad "peak $PEAK exceeds budget $BUDGET"; fi
verdict="$(
	python3 -I - "$S/calls.log" "$BUDGET" <<'EOF'
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
c = [r for r in recs if r["kind"] == "cargo"]
print(len(c), sum(1 for r in c if not r["jobserver"]), sum(1 for r in c if r["n"] > int(sys.argv[2])))
EOF
)"
assert_eq "cargo calls / without a jobserver / wider than the budget" "$SESSIONS 0 0" "$verdict"
built=0
for i in $(seq "$SESSIONS"); do
	if [ -f "$S/ok$i/codetracer-trace-format/target/release/libcodetracer_trace_writer_ffi.so" ] &&
		grep -qE '^[[:space:]]*PASS[[:space:]]+codetracer-trace-format[[:space:]]' "$S/out.ok$i"; then
		built=$((built + 1))
	else
		note "session $i: $(tail -5 "$S/out.ok$i" | tr '\n' ' ')"
	fi
done
assert_eq "every session's row is PASS and its artifact exists" "$SESSIONS" "$built"
note "measured peak $PEAK of budget $BUDGET across $SESSIONS sessions"

echo "== 3. go build gets the granted width through GOFLAGS =="
make_ws "$S/go" 0
rm -f "$S/calls.log"
build "$S/go" "$S/out.go" codetracer-wasm-recorder || bad "the go sibling build failed: $(tail -5 "$S/out.go" | tr '\n' ' ')"
g="$(python3 -I -c 'import json,sys; print([json.loads(l)["goflags"] for l in open(sys.argv[1]) if "go" in l])' "$S/calls.log" 2>/dev/null)"
case "$g" in
"['-p=1']" | "['-p=2']" | "['-p=3']") ok "go build ran with GOFLAGS $g, within the budget" ;;
*) bad "go build's GOFLAGS: $g" ;;
esac
rm -f "$S/calls.log"
(
	export GOFLAGS=-mod=mod
	build "$S/go" "$S/out.go2" codetracer-wasm-recorder
)
g="$(python3 -I -c 'import json,sys; print([json.loads(l)["goflags"] for l in open(sys.argv[1]) if "go" in l])' "$S/calls.log" 2>/dev/null)"
case "$g" in "['-mod=mod -p="?"']") ok "a GOFLAGS the caller set is kept: $g" ;; *) bad "caller's GOFLAGS: $g" ;; esac

g="$(python3 -I -c 'import json,sys; print([(json.loads(l)["npm_jobs"], json.loads(l)["jobs"]) for l in open(sys.argv[1]) if "go" in l])' "$S/calls.log" 2>/dev/null)"
# node-gyp's make follows the jobserver only while nothing gives it a --jobs (`make -jN` leaves
# jobserver mode), so neither variable may be set for it.
assert_eq "npm install's node-gyp gets no npm_config_jobs or JOBS (its make follows the jobserver)" "[(None, None)]" "$g"

echo "== 3b. nim (nimble's tasks) gets the granted width as --parallelBuild =="
make_ws "$S/nim" 0
mkdir -p "$S/nim/codetracer-trace-format-nim/src"
rm -f "$S/calls.log"
build "$S/nim" "$S/out.nim" codetracer-trace-format-nim || bad "the nim sibling build failed: $(tail -5 "$S/out.nim" | tr '\n' ' ')"
n="$(python3 -I -c 'import json,sys; print([json.loads(l)["args"] for l in open(sys.argv[1]) if "\"nim\"" in l])' "$S/calls.log" 2>/dev/null)"
case "$n" in
"['c --parallelBuild:"[1-3]" -d:release --app:lib src/x.nim', 'c --parallelBuild:"[1-3]" -d:release -o:ct-print src/x.nim']")
	ok "both nimble tasks' nim c ran with --parallelBuild within the budget"
	;;
*) bad "nim's arguments: $n" ;;
esac
assert_eq "both nim entries are PASS" 2 "$(grep -cE '^[[:space:]]*PASS[[:space:]]+codetracer-trace-format-nim' "$S/out.nim")"

shim="$S/nim/codetracer/.tools/build-siblings-logs/rq-nim-shim/nim"
if [ -x "$shim" ]; then
	# Two copies of the shim and a directory named `nim` ahead of the real one: the call reaches the
	# real nim once, with one --parallelBuild, instead of passing between the copies.
	mkdir -p "$S/shim2" "$S/dirnim/nim"
	cp "$shim" "$S/shim2/nim"
	rm -f "$S/calls.log"
	(PATH="$(dirname "$shim"):$S/shim2:$S/dirnim:$BIN:$PATH" CT_SIBLING_NIM_WIDTH=2 BSRQ_LOG="$S/calls.log" \
		timeout 20 nim c y.nim)
	rc=$?
	n="$(python3 -I -c 'import json,sys; print([json.loads(l)["args"] for l in open(sys.argv[1]) if "\"nim\"" in l])' "$S/calls.log" 2>/dev/null)"
	assert_eq "the nim shim reaches the real nim past a second copy and a directory named nim" "0 ['c --parallelBuild:2 y.nim']" "$rc $n"
else
	bad "the nim shim was not written at $shim"
fi

if [ -x "$shim" ]; then
	# A nim the real nim starts (a NimScript's `nim c`) goes through the shim again and is sized too.
	rm -f "$S/calls.log"
	(PATH="$(dirname "$shim"):$BIN:$PATH" CT_SIBLING_NIM_WIDTH=2 BSRQ_LOG="$S/calls.log" timeout 20 nim e build.nims)
	rc=$?
	n="$(python3 -I -c 'import json,sys; print([json.loads(l)["args"] for l in open(sys.argv[1]) if "\"nim\"" in l])' "$S/calls.log" 2>/dev/null)"
	assert_eq "nim e's own nim c gets the width too" "0 ['e build.nims', 'c --parallelBuild:2 inner.nim']" "$rc $n"
	rm -f "$S/calls.log"
	(PATH="$(dirname "$shim"):$BIN:$PATH" CT_SIBLING_NIM_WIDTH=2 BSRQ_LOG="$S/calls.log" timeout 20 nim r prog.nim -j9)
	rc=$?
	n="$(python3 -I -c 'import json,sys; print([json.loads(l)["args"] for l in open(sys.argv[1]) if "\"nim\"" in l])' "$S/calls.log" 2>/dev/null)"
	assert_eq "nim r gets the width for its compile, and the program keeps its own arguments" "0 ['r --parallelBuild:2 prog.nim -j9']" "$rc $n"
fi

echo "== 3d. the native backend's dev-shell setup runs under its own lease, before the build's =="
# The entry's real recipe (`just ensure-ct-native-replay`, run by the real just) evaluates the
# backend's dev shell with `nix develop`; a stub nix records which lease each call ran in and fails
# the recipe's later steps, which are not under test (the build's FAIL row is expected).
mkdir -p "$S/nixstub"
cat >"$S/nixstub/nix" <<'STUB'
#!/usr/bin/env bash
printf '{"kind": "nix", "args": "%s", "parent": "%s", "fifo": "%s"}\n' "$*" \
	"${RUNQUOTA_PARENT_LEASE:+set}" "${RUNQUOTA_JOBSERVER_FIFO:+set}" >>"${BSRQ_LOG:?}"
exit 1
STUB
chmod +x "$S/nixstub/nix"
nb_ws() { # <ws>
	make_ws "$1" 0
	seed_repo "$1" codetracer-native-backend
	echo '{}' >"$1/codetracer-native-backend/flake.nix"
	mkdir -p "$1/codetracer-native-backend/libs/rr" "$1/codetracer-native-backend/libs/delve"
	: >"$1/codetracer-native-backend/libs/rr/.git"
	: >"$1/codetracer-native-backend/libs/delve/.git"
}
nb_calls() {
	# How many `nix develop` calls ran, and the lease markers of the first (the setup's, when it ran).
	python3 -I -c 'import json,sys; d=[(r["parent"], r["fifo"]) for r in map(json.loads, open(sys.argv[1])) if r["kind"] == "nix" and r["args"].startswith("develop")]; print(len(d), d[:1])' "$S/calls.log" 2>/dev/null
}
nb_ws "$S/nb"
rm -f "$S/calls.log"
(PATH="$S/nixstub:$PATH" build "$S/nb" "$S/out.nb" codetracer-native-backend)
# The setup's two calls (`.?submodules=1`, then `.`), then the recipe's own two.
assert_eq "the setup's nix develop ran first, in a run lease of its own, not in the build's jobserver" "4 [('set', '')]" "$(nb_calls)"
nb_ws "$S/nb2"
rm -f "$S/calls.log"
mkdir -p "$S/norq"
printf '#!/usr/bin/env bash\nexit 0\n' >"$S/norq/runquota"
chmod +x "$S/norq/runquota"
(PATH="$S/norq:$S/nixstub:$PATH" build "$S/nb2" "$S/out.nb2" codetracer-native-backend)
assert_eq "without a runquota that has the verbs the setup is skipped: only the recipe's own two calls ran" "2 [('', '')]" "$(nb_calls)"

echo "== 3c. an RQ override neither hangs nor takes a second lease inside the build's =="
export RQ="runquota run --width 2 --"
measure rqo 0
assert_eq "RQ=<run prefix> : every session exited 0 (none hung)" 0 "$RC_FAILS"
if [ "$PEAK" -le "$BUDGET" ]; then ok "RQ=<run prefix> : peak $PEAK <= budget $BUDGET"; else bad "RQ=<run prefix> : peak $PEAK exceeds budget $BUDGET"; fi
verdict="$(
	python3 -I - "$S/calls.log" <<'EOF'
import json, sys
c = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
c = [r for r in c if r["kind"] == "cargo"]
print(len(c), sum(1 for r in c if r["jobserver"]), sorted(set(r["rq"] for r in c)),
      sum(1 for r in c if "nested_rc" in r))
EOF
)"
assert_eq "RQ=<run prefix> : the builds still ran in a jobserver lease, saw RQ= and nested no lease" \
	"$SESSIONS $SESSIONS ['empty'] 0" "$verdict"
unset RQ

echo "== 4. RQ= turns the bridge off =="
export RQ=
measure off 0
assert_eq "RQ= : every session still exited 0" 0 "$RC_FAILS"
if [ "$PEAK" -gt "$BUDGET" ]; then ok "RQ= : the same builds exceed the budget ($PEAK > $BUDGET)"; else bad "RQ= : peak $PEAK did not exceed the budget"; fi
rm -f "$S/calls.log"
build "$S/go" "$S/out.go3" codetracer-wasm-recorder
g="$(python3 -I -c 'import json,sys; print([json.loads(l)["goflags"] for l in open(sys.argv[1]) if "go" in l])' "$S/calls.log" 2>/dev/null)"
assert_eq "RQ= : go gets no -p" "[None]" "$g"
unset RQ

echo ""
if [ "$FAILED" -ne 0 ]; then
	echo "FAIL: $FAILED of $((PASSED + FAILED)) checks failed" >&2
	exit 1
fi
echo "PASS: sibling builds run within the RunQuota budget ($PASSED checks)"
