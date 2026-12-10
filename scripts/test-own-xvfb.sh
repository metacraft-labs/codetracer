#!/usr/bin/env bash
# Every script and recipe that starts its own Xvfb starts its clients only
# once the server answers (scripts/lib/own-xvfb.sh), and fails naming Xvfb
# when it never does.
#
# They used to pick a display, start Xvfb, sleep one second and start
# Playwright, so on a loaded host the clients could start before the server
# accepted connections and fail with "Missing X server".
#
# Two parts:
#
# A. Behaviour, through one real caller. plat68-desktop-keys.sh runs, with no
#    DISPLAY, from a copy of this repository's layout that carries the real
#    scripts/lib/own-xvfb.sh. Three stand-ins replace what is not under test,
#    each because the real thing needs a built desktop variant and minutes:
#    `scripts/plat45-desktop-prefix.sh` (an empty prefix), `stylus` (writes
#    nothing) and `npx` (the Playwright run: it probes the display with
#    `xdotool getdisplaygeometry`, the X request the specs' Electron makes
#    first, and fails as Playwright does when nothing answers). `Xvfb` on PATH
#    is the REAL Xvfb behind a wrapper that can delay its start — the loaded
#    host made reproducible — or stand in for a server that dies or never
#    comes up. Asserted:
#      1. a real Xvfb that takes 3 s to start: the specs run once the display
#         answers, the script succeeds, and the Xvfb is gone afterwards;
#      2. an Xvfb that exits at once: the script fails at once, not when the
#         default 60 s bound passes, naming Xvfb, with the server's own
#         output, and never starts the specs;
#      3. an Xvfb that never answers: with CODETRACER_XVFB_WAIT_SECONDS=3 the
#         script fails naming Xvfb within that bound, never starts the specs,
#         and kills the server;
#      4. a CODETRACER_XVFB_WAIT_SECONDS that is not a number is refused by
#         name before any server starts;
#      5. a bound with a leading zero (`08`) is read as decimal seconds;
#      6. a caller sent SIGTERM while it waits for a server that never
#         answers (CODETRACER_XVFB_WAIT_SECONDS=30): it dies of the signal at
#         once, never starts the specs, and the EXIT trap it installed before
#         calling own_xvfb_start stops the server. Its negative control, a
#         planted caller that starts the server before it installs that trap,
#         dies the same way and leaves its server running (the harness then
#         stops it), so the case tells the two orders apart.
#
# B. Coverage. No tracked shell script, `ci/` file, justfile recipe, or
#    Python/TypeScript/JavaScript/Nim/Ruby source launches Xvfb except through
#    scripts/lib/own-xvfb.sh, so every caller has part A's behaviour. The one
#    exemption is the single launch in `ctdr_start_xvfb` in
#    scripts/docs/deep-review-capture-lib.sh: its caller chooses the display
#    (CODETRACER_BOOK_SCREENSHOT_DISPLAY), which `-displayfd` cannot honour,
#    and it already waits, bounded, for that display to answer. Planted
#    copies of the old pattern and of the other launch forms prove the gate
#    reddens; a planted lookup, message, comment and xvfb-run prove it does
#    not redden on what is not a launch.
#    Every own_xvfb_start in those shell files must also run with an EXIT
#    trap in force that calls own_xvfb_stop, directly or through a function
#    of the same file: the order the helper's usage note asks for, which
#    case 6 shows for one caller, held for every caller. Planted callers
#    prove this reddens on a start before its trap, a trap that does not
#    stop the server, a stop trap replaced by a later one, a stop trapped on
#    TERM only and a trap in another justfile recipe, and does not redden on
#    the orders the callers use.
#
# Linux only: elsewhere no script starts an Xvfb. Needs Xvfb and xdotool,
# which the dev shell provides:
#
#   repro exec . -- bash scripts/test-own-xvfb.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() {
	echo "FAIL: $*" >&2
	exit 1
}

[ "$(uname -s)" = Linux ] ||
	fail "this test covers the Xvfb start, which the scripts do on Linux only"
real_xvfb="$(command -v Xvfb)" || fail "no Xvfb on PATH — run inside the dev shell"
real_xdotool="$(command -v xdotool)" || fail "no xdotool on PATH — run inside the dev shell"

WORK="$(mktemp -d)"
cleanup() {
	# A server a failed case left behind is killed here, never someone else's:
	# the wrapper records the pid it became.
	if [ -f "$WORK/xvfb.pid" ]; then
		kill "$(cat "$WORK/xvfb.pid")" 2>/dev/null || true
	fi
	rm -rf "$WORK"
}
trap cleanup EXIT

CT="$WORK/codetracer"
mkdir -p "$CT/scripts" "$CT/src/config" "$CT/src/tests/gui" \
	"$CT/node_modules/.bin" "$WORK/bin" "$WORK/built/styles" "$WORK/fixtures/calc-0"
mkdir -p "$CT/scripts/lib"
cp "$REPO/scripts/plat68-desktop-keys.sh" "$CT/scripts/"
cp "$REPO/scripts/lib/own-xvfb.sh" "$CT/scripts/lib/"
cat >"$CT/scripts/plat45-desktop-prefix.sh" <<SH
mkdir -p "\$1"
ln -s "$WORK/built" "\$1/frontend"
SH
printf '#!/bin/sh\nexit 0\n' >"$CT/node_modules/.bin/stylus"
chmod +x "$CT/node_modules/.bin/stylus"

# The Playwright stand-in: did a display answer when the specs started?
cat >"$WORK/bin/npx" <<SH
#!/usr/bin/env bash
echo "\${DISPLAY:-}" >"$WORK/specs-started"
"$real_xdotool" getdisplaygeometry >/dev/null 2>&1 || {
	echo "Missing X server or \\\$DISPLAY" >&2
	exit 1
}
SH
# The Xvfb wrapper. XVFB_MODE: delay (start the real server after
# XVFB_DELAY s), die (exit at once) or hang (never answer). It execs, so the
# pid the script holds is the server's. A hang lasts 60 s, not forever: a
# script that ignored its bound then sees the server exit, and fails the 15 s
# check below instead of hanging the test.
cat >"$WORK/bin/Xvfb" <<SH
#!/usr/bin/env bash
echo \$\$ >"$WORK/xvfb.pid"
case "\$XVFB_MODE" in
delay) sleep "\$XVFB_DELAY"; exec "$real_xvfb" "\$@" ;;
die) echo "stand-in Xvfb: cannot open the display" >&2; exit 1 ;;
hang) exec sleep 60 ;;
esac
SH
chmod +x "$WORK/bin/npx" "$WORK/bin/Xvfb"
# Case 6's negative control: a caller shaped like plat68-desktop-keys.sh that
# starts the server first and installs the trap that stops it afterwards.
cat >"$CT/scripts/planted-start-before-trap.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-xvfb.sh"
own_xvfb_start -screen 0 2560x1440x24 -dpi 96 -nolisten tcp || exit 1
trap 'own_xvfb_stop; rm -rf "$work"' EXIT
npx playwright test
SH

# Every case runs its caller the same way: with no DISPLAY and no bound of the
# calling shell's, the stand-ins first on PATH, and the fixtures.
case_env=(env -u DISPLAY -u CODETRACER_XVFB_WAIT_SECONDS PATH="$WORK/bin:$PATH"
	PLAT68_FIXTURES_DIR="$WORK/fixtures")

# run_case <mode> [VAR=value...] — runs the script, leaving its exit status in
# `status` and its stderr in $WORK/stderr.
run_case() {
	local mode="$1"
	shift
	rm -f "$WORK/specs-started" "$WORK/xvfb.pid"
	status=0
	"${case_env[@]}" XVFB_MODE="$mode" "$@" \
		bash "$CT/scripts/plat68-desktop-keys.sh" >"$WORK/stdout" 2>"$WORK/stderr" ||
		status=$?
}

# alive <pid> — the process has not exited. An exited process lingers as a
# zombie (state Z in /proc/<pid>/stat, proc(5)) until its parent reaps it, and
# `kill -0` succeeds on a zombie, which has nonetheless stopped serving.
alive() {
	local state
	kill -0 "$1" 2>/dev/null || return 1
	state="$(sed -n "s/^[0-9]* (.*) \([A-Za-z]\) .*/\1/p" "/proc/$1/stat" 2>/dev/null || true)"
	[ "$state" != Z ]
}

# stops_within_5s <pid> — the process exits within five seconds.
stops_within_5s() {
	for _ in $(seq 50); do
		alive "$1" || return 0
		sleep 0.1
	done
	return 1
}

assert_server_gone() {
	local pid
	pid="$(cat "$WORK/xvfb.pid")"
	stops_within_5s "$pid" || fail "$1: the Xvfb (pid $pid) outlived the script"
}

# signal_case <script> <label> — runs <script> as run_case runs plat68,
# against a server that never answers and a 30 s bound, and sends it SIGTERM
# while it waits: a second after the server's pid exists. own_xvfb_start
# holds that pid from the moment it starts the server, so by then it is
# polling for a display that will not come. The stand-in hangs for 60 s, so
# neither the bound passing nor the server exiting ends the wait first.
# Leaves the script's exit status in `status` and the seconds it took to
# stop after the signal in `took`.
signal_case() {
	local script="$1" label="$2" caller signalled
	rm -f "$WORK/specs-started" "$WORK/xvfb.pid"
	status=0
	"${case_env[@]}" XVFB_MODE=hang CODETRACER_XVFB_WAIT_SECONDS=30 \
		bash "$script" >"$WORK/stdout" 2>"$WORK/stderr" &
	caller=$!
	for _ in $(seq 150); do
		if [ -s "$WORK/xvfb.pid" ] || ! alive "$caller"; then
			break
		fi
		sleep 0.1
	done
	if [ ! -s "$WORK/xvfb.pid" ]; then
		kill "$caller" 2>/dev/null || true
		wait "$caller" || true
		fail "$label: the script started no server within 15 s: $(cat "$WORK/stderr")"
	fi
	sleep 1
	signalled=$SECONDS
	kill -TERM "$caller" 2>/dev/null || true
	wait "$caller" || status=$?
	took=$((SECONDS - signalled))
}

# 1. A slow but working server.
run_case delay XVFB_DELAY=3
[ -f "$WORK/specs-started" ] || fail "slow Xvfb: the specs never started: $(cat "$WORK/stderr")"
[ "$status" -eq 0 ] ||
	fail "slow Xvfb: the specs started before the display answered (exit $status): $(cat "$WORK/stderr")"
assert_server_gone "slow Xvfb"

# 2. A server that dies: the script notices at once, not when the default
# 60 s bound passes.
started=$SECONDS
run_case die
took=$((SECONDS - started))
[ "$status" -ne 0 ] || fail "dead Xvfb: the script succeeded"
[ ! -f "$WORK/specs-started" ] || fail "dead Xvfb: the specs started without a display"
grep -q "Xvfb" "$WORK/stderr" || fail "dead Xvfb: the failure does not name Xvfb: $(cat "$WORK/stderr")"
grep -q "cannot open the display" "$WORK/stderr" ||
	fail "dead Xvfb: the failure does not carry the server's output: $(cat "$WORK/stderr")"
[ "$took" -le 15 ] ||
	fail "dead Xvfb: the script took ${took}s to notice the server had exited"

# 3. A server that never answers.
started=$SECONDS
run_case hang CODETRACER_XVFB_WAIT_SECONDS=3
took=$((SECONDS - started))
[ "$status" -ne 0 ] || fail "silent Xvfb: the script succeeded"
[ ! -f "$WORK/specs-started" ] || fail "silent Xvfb: the specs started without a display"
grep -q "Xvfb" "$WORK/stderr" || fail "silent Xvfb: the failure does not name Xvfb: $(cat "$WORK/stderr")"
[ "$took" -le 15 ] || fail "silent Xvfb: the script took ${took}s against a 3s bound"
assert_server_gone "silent Xvfb"

# 4. A bound that is not a number.
run_case delay XVFB_DELAY=0 CODETRACER_XVFB_WAIT_SECONDS=soon
[ "$status" -ne 0 ] || fail "bad bound: the script succeeded"
[ ! -f "$WORK/specs-started" ] || fail "bad bound: the specs started"
[ ! -f "$WORK/xvfb.pid" ] || fail "bad bound: a server was started before the bound was checked"
grep -q "CODETRACER_XVFB_WAIT_SECONDS" "$WORK/stderr" ||
	fail "bad bound: the refusal does not name CODETRACER_XVFB_WAIT_SECONDS: $(cat "$WORK/stderr")"

# 5. A bound with a leading zero is a decimal number of seconds, not an
# octal one bash arithmetic refuses ("value too great for base").
started=$SECONDS
run_case hang CODETRACER_XVFB_WAIT_SECONDS=08
took=$((SECONDS - started))
[ "$status" -ne 0 ] || fail "bound 08: the script succeeded"
[ ! -f "$WORK/specs-started" ] || fail "bound 08: the specs started without a display"
grep -q "did not answer within 8s" "$WORK/stderr" ||
	fail "bound 08: the failure is not the 8 s bound passing: $(cat "$WORK/stderr")"
[ "$took" -le 20 ] || fail "bound 08: the script took ${took}s against an 8s bound"
assert_server_gone "bound 08"

# 6. A caller sent SIGTERM while it waits for a server that never answers.
# Bash runs the EXIT trap of a script that dies of SIGTERM, so the trap the
# script installed before calling own_xvfb_start stops the server. 143 is
# 128 + 15, SIGTERM's number: the script died of the signal, not of the bound
# passing.
signal_case "$CT/scripts/plat68-desktop-keys.sh" "signalled caller"
[ "$status" -eq 143 ] ||
	fail "signalled caller: the script did not die of the SIGTERM (exit $status): $(cat "$WORK/stderr")"
[ "$took" -le 10 ] || fail "signalled caller: the script took ${took}s to stop after SIGTERM"
[ ! -f "$WORK/specs-started" ] || fail "signalled caller: the specs started without a display"
assert_server_gone "signalled caller"

# The negative control: the same signal, at the same point, to the planted
# caller that starts the server before it installs the trap that stops it.
# It dies of the signal too, and its server outlives it by the whole window
# the check above allows. The harness then stops that server itself (and
# cleanup does, if this case fails first).
signal_case "$CT/scripts/planted-start-before-trap.sh" "start before trap"
leaked="$(cat "$WORK/xvfb.pid")"
[ "$status" -eq 143 ] ||
	fail "start before trap: the planted caller did not die of the SIGTERM (exit $status): $(cat "$WORK/stderr")"
if stops_within_5s "$leaked"; then
	fail "start before trap: its Xvfb stopped too, so case 6 cannot tell a caller that traps first from one that does not"
fi
kill "$leaked" 2>/dev/null || true
stops_within_5s "$leaked" || fail "start before trap: the Xvfb it left (pid $leaked) did not stop when killed"
rm -f "$WORK/xvfb.pid"

# B. No launch of Xvfb outside the helper.
#
# In shell (tracked *.sh, *.bash, the justfile and ci/) a launch is Xvfb in
# command position — after a line start, blank, `;`, `&`, `|` or `(`,
# optionally behind exec/nohup/setsid/command — followed by an argument
# (`Xvfb :99 …`, `Xvfb "…"`, `Xvfb '…'`, `Xvfb -…`, `Xvfb +…`, `Xvfb $…`),
# a line continuation or `&`; or, at the start of a line, a variable whose
# name holds "xvfb" used as the command with such an argument
# (`"$xvfb_bin" :99 …`). A comment, a message, a lookup (`command -v Xvfb`)
# or `xvfb-run`, which waits for its server itself, is not a launch.
# In the other languages that spawn processes here (Python, TypeScript,
# JavaScript, Nim, Ruby) a launch is "Xvfb" as a quoted argv element:
# `Popen(["Xvfb", …`, `spawn("Xvfb", […`, `startProcess("Xvfb", …`.
# The direct-launch pattern, matched against a line whose quoted strings are
# each replaced by "Q": `Xvfb` inside a message (`echo "… own Xvfb $DISPLAY …"`)
# is then gone, while a launch with a quoted argument (`Xvfb "$d"`) still reads
# `Xvfb "Q"`.
xvfb_launch_re='(^|[[:space:];&|(])((exec|nohup|setsid|command)[[:space:]]+)*Xvfb([[:space:]]+(-|\+|"|'"'"'|:|\$|\\$)|[[:space:]]*&([^&]|$))'
direct_launches() {
	local hit code
	grep -HnE "$xvfb_launch_re" "$@" | while IFS= read -r hit; do
		code="${hit#*:}"
		code="${code#*:}"
		code="$(sed -E 's/"([^"\\]|\\.)*"/"Q"/g; s/'"'"'[^'"'"']*'"'"'/"Q"/g' <<<"$code")"
		grep -qE "$xvfb_launch_re" <<<"$code" && printf '%s\n' "$hit"
	done
}
shell_launches() {
	{
		direct_launches "$@"
		# xvfb-run waits for its server itself, so a variable naming it is
		# not a launch.
		grep -HnE '^[[:space:]]*((exec|nohup|setsid|command)[[:space:]]+)*"?\$\{?[A-Za-z_]*[Xx][Vv][Ff][Bb][A-Za-z_]*\}?"?[[:space:]]+(-|\+|"|:|\$)' "$@" |
			grep -viE '\$\{?[A-Za-z_]*xvfb_?run'
	} | grep -vE '^[^:]*:[0-9]+:[[:space:]]*#' || true
}
argv_launches() {
	grep -HnE "[\"']Xvfb[\"'][[:space:]]*[,)]" "$@" |
		grep -vE '^[^:]*:[0-9]+:[[:space:]]*(#|//)' || true
}
# Planted copies of the old pattern, and of the forms a narrower gate missed,
# prove each matcher reddens; a planted lookup and message prove it does not
# redden on what is not a launch.
plant_dir="$WORK/planted"
mkdir -p "$plant_dir"
# shellcheck disable=SC2016 # the planted text is literal shell
printf '%s\n' 'Xvfb ":${display_num}" -screen 0 1920x1080x24 -nolisten tcp &' >"$plant_dir/old.sh"
printf '%s\n' 'exec Xvfb :99 -screen 0 1920x1080x24' >"$plant_dir/exec.sh"
# shellcheck disable=SC2016 # the planted text is literal shell
printf '%s\n' 'Xvfb "$display" -screen 0 1920x1080x24 &' >"$plant_dir/quoted-arg.sh"
printf '%s\n' 'cd /tmp && Xvfb :99 &' >"$plant_dir/after-and.sh"
# shellcheck disable=SC1003 # a backslash at the end of the planted line
printf '%s\n' 'nohup Xvfb \' '  :99 -screen 0 1920x1080x24 &' >"$plant_dir/continued.sh"
# shellcheck disable=SC2016 # the planted text is literal shell
printf '%s\n' '	"$xvfb_bin" ":$n" -screen 0 1920x1080x24 &' >"$plant_dir/indirect.sh"
printf '%s\n' 'xvfb = subprocess.Popen(["Xvfb", f":{n}", "-screen", "0"])' >"$plant_dir/spawn.py"
printf '%s\n' "spawn('Xvfb', [':99'])" >"$plant_dir/spawn.ts"
for planted in "$plant_dir"/*.sh; do
	[ -n "$(shell_launches "$planted")" ] || fail "gate: the planted launch in $(basename "$planted") was not found"
done
for planted in "$plant_dir"/*.py "$plant_dir"/*.ts; do
	[ -n "$(argv_launches "$planted")" ] || fail "gate: the planted launch in $(basename "$planted") was not found"
done
# shellcheck disable=SC2016 # the planted text is literal shell
printf '%s\n' 'command -v Xvfb >/dev/null' 'echo "Starting Xvfb..."' '# Xvfb :99 &' \
	'echo "==> display: own Xvfb ${DISPLAY:-} at 96 dpi"' \
	'"${xvfb_run}" -a electron .' 'xvfb-run -a -s "-screen 0 1920x1080x24" cmd' >"$plant_dir/benign.bash"
[ -z "$(shell_launches "$plant_dir/benign.bash")" ] ||
	fail "gate: a lookup, a message, a comment or xvfb-run read as a launch: $(shell_launches "$plant_dir/benign.bash")"

exempt=scripts/docs/deep-review-capture-lib.sh
mapfile -t shell_files < <(cd "$REPO" && git ls-files -- '*.sh' '*.bash' justfile 'ci/*' |
	grep -vxE "scripts/lib/own-xvfb\.sh|scripts/test-own-xvfb\.sh|${exempt//./\\.}")
mapfile -t argv_files < <(cd "$REPO" && git ls-files -- '*.py' '*.ts' '*.js' '*.mjs' '*.cjs' '*.nim' '*.rb')
offenders="$(cd "$REPO" && shell_launches "${shell_files[@]}" && argv_launches "${argv_files[@]}")"
[ -z "$offenders" ] ||
	fail "these launch Xvfb without scripts/lib/own-xvfb.sh, so their clients can start before it answers:
$offenders"
# The exemption covers the one launch in ctdr_start_xvfb, not the file: a
# second launch there is an offender too.
exempt_launches="$(cd "$REPO" && shell_launches "$exempt" | grep -cv ':[[:space:]]*ctdr_require_cmd ' || true)"
[ "$exempt_launches" -eq 1 ] ||
	fail "$exempt should launch Xvfb once (ctdr_start_xvfb), found $exempt_launches:
$(cd "$REPO" && shell_launches "$exempt")"

# B, continued. Every own_xvfb_start runs with an EXIT trap in force that
# stops the server, so a caller signalled while it waits for the display still
# stops it (case 6). A file is read top to bottom, the way the callers are
# written: the trap in force at a start is the last EXIT trap set before it,
# above it or earlier on its line, since each replaces the one before; in the
# justfile only one set in the same recipe, which runs in a shell of its own.
# The trap stops the server when its command calls own_xvfb_stop, or calls a
# function of the same file (the same recipe) whose body does. A comment is
# neither a trap nor a start, and a start inside a function is judged where
# it is written, not where the function is called.
#
# The awk program reads each file twice (`awk -v recipes=0|1 … FILE FILE`):
# the first pass notes the functions that call own_xvfb_stop, the second
# prints FILE:LINE:TEXT for each own_xvfb_start with no such trap in force.
# It is POSIX awk: the dev shell's is gawk, a stock Ubuntu's is mawk.
order_awk="$(
	cat <<'AWK'
function word_in(text, w) {
	return text ~ ("(^|[^A-Za-z0-9_])" w "([^A-Za-z0-9_]|$)")
}
function stops_server(action,    n, i, words) {
	if (word_in(action, "own_xvfb_stop"))
		return 1
	n = split(action, words, /[^A-Za-z0-9_:.-]+/)
	for (i = 1; i <= n; i++)
		if ((block, words[i]) in stopping)
			return 1
	return 0
}
# Takes one trap from `rest`, which starts just after the word trap: its
# command (quoted, or one word), then its signals up to the end of the shell
# command. A trap on EXIT (or 0) replaces the one in force.
function take_trap(    q, i, c, action, sigs) {
	sub(/^--[[:space:]]+/, "", rest)
	q = substr(rest, 1, 1)
	if (q == "'" || q == "\"") {
		action = ""
		for (i = 2; i <= length(rest); i++) {
			c = substr(rest, i, 1)
			if (c == q)
				break
			if (q == "\"" && c == "\\") {
				i++
				c = c substr(rest, i, 1)
			}
			action = action c
		}
		rest = substr(rest, i + 1)
	} else {
		match(rest, /^[^[:space:];&|)]*/)
		action = substr(rest, 1, RLENGTH)
		rest = substr(rest, RLENGTH + 1)
	}
	match(rest, /^[^;&|)#]*/)
	sigs = toupper(substr(rest, 1, RLENGTH))
	rest = substr(rest, RLENGTH + 1)
	if (action ~ /^-./)
		return
	if (word_in(sigs, "EXIT") || word_in(sigs, "0"))
		in_force = action != "-" && stops_server(action)
}
FNR == 1 {
	block = 0
	in_force = 0
	fn = ""
}
recipes && /^[^[:space:]]/ {
	block++
	in_force = 0
	fn = ""
}
/^[[:space:]]*#/ {
	next
}
# Pass 1: the functions whose body calls own_xvfb_stop. A body ends at the
# first `}` indented as its definition, as shfmt lays them out.
FNR == NR {
	if (fn != "") {
		if (word_in($0, "own_xvfb_stop"))
			stopping[block, fn] = 1
		if ($0 ~ ("^" fn_indent "[}]"))
			fn = ""
		next
	}
	if (match($0, /^[[:space:]]*(function[[:space:]]+)?[A-Za-z_][A-Za-z0-9_:.-]*[[:space:]]*[(][[:space:]]*[)]/) ||
	    match($0, /^[[:space:]]*function[[:space:]]+[A-Za-z_][A-Za-z0-9_:.-]*/)) {
		name = substr($0, RSTART, RLENGTH)
		body = substr($0, RSTART + RLENGTH)
		fn_indent = $0
		sub(/[^[:space:]].*/, "", fn_indent)
		sub(/^[[:space:]]*(function[[:space:]]+)?/, "", name)
		sub(/[[:space:]]*[(][[:space:]]*[)]$/, "", name)
		if (word_in(body, "own_xvfb_stop"))
			stopping[block, name] = 1
		if (body !~ /[{].*[}]/)
			fn = name
	}
	next
}
# Pass 2: each trap and each own_xvfb_start, in the order they run.
{
	rest = $0
	flagged = 0
	for (;;) {
		ts = match(rest, /(^|[^A-Za-z0-9_-])trap[[:space:]]+/)
		te = RSTART + RLENGTH
		ss = match(rest, /(^|[^A-Za-z0-9_-])own_xvfb_start([^A-Za-z0-9_(-]|$)/)
		se = RSTART + RLENGTH
		if (!ts && !ss)
			break
		if (ts && (!ss || ts < ss)) {
			rest = substr(rest, te)
			take_trap()
		} else {
			if (!in_force && !flagged) {
				print FILENAME ":" FNR ":" $0
				flagged = 1
			}
			rest = substr(rest, se)
		}
	}
}
AWK
)"
# starts_before_stop_trap <file...> — prints FILE:LINE:TEXT for each
# own_xvfb_start that runs with no EXIT trap in force that stops the server.
starts_before_stop_trap() {
	local file recipes
	while IFS= read -r file; do
		recipes=0
		[ "$(basename "$file")" != justfile ] || recipes=1
		awk -v recipes="$recipes" "$order_awk" "$file" "$file"
	done < <(grep -l -- own_xvfb_start "$@" || true)
}
# Planted callers prove the check reddens on a start before its trap (on the
# line above it, or earlier on the same line), a trap that does not stop the
# server, a stop trap replaced by a later one, a stop trapped on TERM only and
# a trap in another recipe; and that it does not on the orders the callers use
# (the stop in the trap, or in a function the trap calls, with a TERM trap
# after it; on one line; in the same recipe).
order_dir="$WORK/planted-order"
mkdir -p "$order_dir/bad/recipes" "$order_dir/good/recipes"
cat >"$order_dir/bad/start-then-trap.sh" <<'SH'
. scripts/lib/own-xvfb.sh
own_xvfb_start -screen 0 1920x1080x24 || exit 1
trap own_xvfb_stop EXIT
SH
cat >"$order_dir/bad/no-stop.sh" <<'SH'
trap 'rm -rf "$work"' EXIT
own_xvfb_start -screen 0 1920x1080x24 || exit 1
SH
cat >"$order_dir/bad/replaced.sh" <<'SH'
trap 'own_xvfb_stop' EXIT
trap 'rm -rf "$work"' EXIT
own_xvfb_start -screen 0 1920x1080x24 || exit 1
SH
cat >"$order_dir/bad/term-only.sh" <<'SH'
trap own_xvfb_stop TERM
own_xvfb_start -screen 0 1920x1080x24 || exit 1
SH
cat >"$order_dir/bad/same-line.sh" <<'SH'
own_xvfb_start -screen 0 1920x1080x24 && trap own_xvfb_stop EXIT
SH
cat >"$order_dir/bad/recipes/justfile" <<'JUST'
trap-here:
  #!/usr/bin/env bash
  trap own_xvfb_stop EXIT

start-there:
  #!/usr/bin/env bash
  own_xvfb_start -screen 0 1920x1080x24 || exit 1
JUST
cat >"$order_dir/good/trap-first.sh" <<'SH'
# own_xvfb_start -screen 0 1920x1080x24 (a comment, not a start)
trap 'own_xvfb_stop; rm -rf "$work"' EXIT
own_xvfb_start -screen 0 1920x1080x24 || exit 1
SH
cat >"$order_dir/good/through-a-function.sh" <<'SH'
on_exit() {
	if declare -F own_xvfb_stop >/dev/null; then own_xvfb_stop; fi
	rm -rf "$work"
}
trap on_exit EXIT
trap 'exit 143' TERM
own_xvfb_start -screen 0 1920x1080x24 || exit 1
SH
cat >"$order_dir/good/same-line.sh" <<'SH'
trap own_xvfb_stop EXIT && own_xvfb_start -screen 0 1920x1080x24
SH
cat >"$order_dir/good/recipes/justfile" <<'JUST'
capture:
  #!/usr/bin/env bash
  . scripts/lib/own-xvfb.sh
  trap "own_xvfb_stop" EXIT
  own_xvfb_start -screen 0 1920x1080x24 || exit 1
JUST
for planted in "$order_dir"/bad/*.sh "$order_dir/bad/recipes/justfile"; do
	[ -n "$(starts_before_stop_trap "$planted")" ] ||
		fail "gate: the start before its stop trap in planted ${planted#"$order_dir"/} was not found"
done
good_orders="$(starts_before_stop_trap "$order_dir"/good/*.sh "$order_dir/good/recipes/justfile")"
[ -z "$good_orders" ] || fail "gate: a start with its stop trap in force read as one without:
$good_orders"

order_offenders="$(cd "$REPO" && starts_before_stop_trap "${shell_files[@]}")"
[ -z "$order_offenders" ] ||
	fail "these call own_xvfb_start before they install an EXIT trap that calls own_xvfb_stop, so a signal while they wait for the display leaves their Xvfb running:
$order_offenders"

echo "PASS: every own Xvfb is started through scripts/lib/own-xvfb.sh, which waits for it to answer and names it when it never does, by a caller that has trapped its stop first"
