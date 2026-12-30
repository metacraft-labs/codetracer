#!/usr/bin/env bash
# ci/test/packaged-frontends-smoke.sh -- open a recording in each INSTALLED
# front-end and see it come up.
#
#   packaged-frontends-smoke.sh [--bin-dir <dir>] [--ct <ct>] [--trace <dir>]
#                               [--only <ui,...>] [--windowed] [--out <dir>]
#
# The subject is what the flake installs (nix/packages/default.nix), not a
# developer build: `--bin-dir` is the directory the front-ends are found in
# (a profile's `bin/`, or a `nix build` result's), and `--ct` the `ct` that
# hands off to them (`ct replay --ui=<ui>`, src/ct/ui_selection.nim). Without
# `--ct` each component binary is run directly, which is how the GPUI and
# zgui packages are checked before the Electron package (the one that carries
# `ct`) builds on the host.
#
# Two arms per front-end:
#   headless (default): no window, so it runs over ssh on a build host --
#     gpui `--report-plan` (the window's render plan), zgui `--headless
#     --facts-out` (what its panes show) and tui `--headless` (its screen)
#     must each draw the recorded program's own source (`drawn_source`).
#   --windowed: a real window in the logged-in GUI session (the operator's
#     test machine; start this script from Terminal there). gpui and zgui
#     close themselves (`--quit-after-ms`); the Electron front-end and a
#     windowed TUI cannot, so they must still be running after the same time
#     and are then stopped. A front-end that exits early, or non-zero, fails.
#
# --trace defaults to the committed Ruby flow_test recording
# (examples/recordings, a CTFS trace that replays without rr). Every outcome
# is one `ok:` / `FAIL:` line; logs go to --out (default: a temp dir, kept).
set -uo pipefail

bin_dir="" ct="" trace="" only="gpui,zgui,tui,electron" windowed=0 out=""
while [ $# -gt 0 ]; do
	case "$1" in
	--bin-dir)
		bin_dir="$2"
		shift 2
		;;
	--ct)
		ct="$2"
		shift 2
		;;
	--trace)
		trace="$2"
		shift 2
		;;
	--only)
		only="$2"
		shift 2
		;;
	--windowed)
		windowed=1
		shift
		;;
	--out)
		out="$2"
		shift 2
		;;
	*)
		echo "unknown argument: $1" >&2
		exit 2
		;;
	esac
done
repo="$(cd "$(dirname "$0")/../.." && pwd)"
trace="${trace:-${repo}/examples/recordings/ruby/flow_test}"
out="${out:-$(mktemp -d "${TMPDIR:-/tmp}/packaged-frontends-smoke.XXXXXX")}"
mkdir -p "${out}"
window_ms=8000

if [ ! -f "${trace}/trace_metadata.json" ] && [ ! -f "${trace}/trace.ct" ]; then
	echo "FAIL: ${trace} is not a recording folder (no trace_metadata.json or trace.ct)"
	exit 1
fi
echo "trace: ${trace}"
echo "logs:  ${out}"

fail=0
report() { # report <ui> <rc: 0 ok> <message>
	if [ "$2" -eq 0 ]; then echo "ok: $1: $3"; else
		echo "FAIL: $1: $3"
		fail=1
	fi
}

# The command that opens <ui>, into the array `cmd`: through `ct` when given,
# else the component binary.
launch() { # launch <ui> <component-args...>
	local ui="$1"
	shift
	if [ -n "${ct}" ]; then
		# `ct replay`'s positional argument is a program-name pattern; a
		# recording FOLDER is `--trace-folder`, which ct also translates for
		# the component it hands off to (src/ct/ui_selection.nim).
		local a args=()
		for a in "$@"; do
			if [ "${a}" = "${trace}" ]; then args+=(--trace-folder "${a}"); else args+=("${a}"); fi
		done
		if [ "${ui}" = electron ]; then cmd=("${ct}" replay "${args[@]}"); else cmd=("${ct}" replay "--ui=${ui}" "${args[@]}"); fi
	elif [ -n "${bin_dir}" ]; then
		cmd=("${bin_dir}/codetracer-${ui}" "$@")
	else
		cmd=("$(command -v "codetracer-${ui}" || echo "codetracer-${ui}")" "$@")
	fi
	echo "\$ ${cmd[*]}" >"${log}"
}

# drawn_source <kind> <file> -- whether a front-end's headless output shows
# the RECORDING: at least one word of the recorded program's own source
# (from the recording's `files/`) must appear in what it drew. <kind> says
# how to read <file>: `plan` (gpui's render plan: every text node, and an
# editor pane must exist), `facts` (zgui's facts: the editor pane's text) or
# `screen` (the terminal's rendered screen). Prints `ok <detail>` or the
# reason it is not. A front-end that opened without the recording, or
# without a backend, draws its panes but none of the program.
drawn_source() {
	python3 -I - "$1" "$2" "${trace}" <<'CHECK'
import json, os, re, sys
kind, path, trace = sys.argv[1:4]
try:
    raw = open(path, errors="replace").read()
    if kind == "plan":
        texts, panes = [], set()
        def walk(n):
            if n.get("text"): texts.append(n["text"])
            p = n.get("attributes", {}).get("data-ct-pane")
            if p: panes.add(p)
            for c in n.get("children", []): walk(c)
        walk(json.loads(raw.split("\n", 1)[1]))
        if "editor" not in panes:
            print("no editor pane in the plan"); sys.exit()
        drawn = "\n".join(texts)
    elif kind == "facts":
        drawn = json.loads(raw)["panes"]["editor"]["text"]
    else:
        drawn = raw.split("\n", 1)[1] if "\n" in raw else ""
except (OSError, ValueError, KeyError, TypeError, IndexError) as e:
    print(f"could not read {path}: {e}"); sys.exit()
words = set()
for root, _, files in os.walk(os.path.join(trace, "files")):
    for f in files:
        try: words |= set(re.findall(r"[A-Za-z_]\w{5,}", open(os.path.join(root, f), errors="replace").read()))
        except OSError: pass
seen = sorted(w for w in words if w in drawn)
print(f"ok the recording's source is drawn ({', '.join(seen[:3])})" if seen
      else f"none of the recording's source is drawn ({len(drawn)} chars)")
CHECK
}

run_headless() { # run_headless <ui>
	local ui="$1" log="${out}/$1.headless.log" rc verdict input kind
	case "${ui}" in
	gpui)
		launch gpui --report-plan "${trace}"
		input="${log}" kind=plan
		;;
	zgui)
		input="${out}/zgui.facts.json" kind=facts
		rm -f "${input}"
		if [ -n "${ct}" ]; then
			# `ct` refuses `--headless` with `--ui=zgui` by design: at the ct
			# level only the terminal front-end has a headless mode
			# (src/ct/ui_selection.nim). So this arm runs the component ct
			# hands off to -- the codetracer-zgui beside it -- directly; the
			# windowed arm goes through ct.
			local saved_ct="${ct}" saved_bin_dir="${bin_dir}"
			bin_dir="$(dirname "${ct}")" ct=""
			launch zgui --headless "--facts-out=${input}" "${trace}"
			ct="${saved_ct}" bin_dir="${saved_bin_dir}"
		else
			launch zgui --headless "--facts-out=${input}" "${trace}"
		fi
		;;
	tui)
		launch tui --headless "${trace}"
		input="${log}" kind=screen
		;;
	electron)
		echo "skip: electron: has no headless arm here; run with --windowed"
		return
		;;
	esac
	"${cmd[@]}" >>"${log}" 2>&1
	rc=$?
	if [ "${rc}" -ne 0 ]; then
		report "${ui}" 1 "headless run exited ${rc} (${log})"
		return
	fi
	verdict="$(drawn_source "${kind}" "${input}")"
	# zgui reports an editor stylesheet it could not install, or one naming an
	# unresolved style variable, on stderr (`SheetReport` in
	# src/frontend/zgui/main.nim); the package must supply both sheets.
	if [ "${ui}" = zgui ] && grep -q "^codetracer-zgui: the editor's stylesheet " "${log}"; then
		verdict="the editor's stylesheets are missing: $(grep -m1 "^codetracer-zgui: the editor's stylesheet " "${log}")"
	fi
	case "${verdict}" in
	ok*) report "${ui}" 0 "${verdict#ok }" ;;
	*) report "${ui}" 1 "${verdict:-could not check ${input}} (${log})" ;;
	esac
}

run_windowed() { # run_windowed <ui>
	local ui="$1" log="${out}/$1.windowed.log" pid rc
	case "${ui}" in
	gpui | zgui)
		launch "${ui}" "--quit-after-ms=${window_ms}" "${trace}"
		"${cmd[@]}" >>"${log}" 2>&1
		rc=$?
		report "${ui}" "${rc}" "window opened and closed itself after ${window_ms} ms, exit ${rc} (${log})"
		;;
	tui | electron)
		launch "${ui}" "${trace}"
		"${cmd[@]}" >>"${log}" 2>&1 </dev/null &
		pid=$!
		sleep $((window_ms / 1000))
		if kill -0 "${pid}" 2>/dev/null; then
			kill "${pid}" 2>/dev/null
			wait "${pid}" 2>/dev/null
			report "${ui}" 0 "still running after ${window_ms} ms, stopped (${log})"
		else
			wait "${pid}"
			report "${ui}" 1 "exited with $? before ${window_ms} ms (${log})"
		fi
		;;
	esac
}

IFS=, read -r -a uis <<<"${only}"
for ui in "${uis[@]}"; do
	case "${ui}" in
	gpui | zgui | tui | electron) ;;
	*)
		echo "unknown front-end: ${ui}" >&2
		exit 2
		;;
	esac
	if [ "${ui}" = electron ] && [ -z "${ct}" ]; then
		echo "skip: electron: the desktop front-end is ct itself; pass --ct"
		continue
	fi
	if [ "${windowed}" -eq 1 ]; then run_windowed "${ui}"; else run_headless "${ui}"; fi
done
exit "${fail}"
