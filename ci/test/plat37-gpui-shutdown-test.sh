#!/usr/bin/env bash
# Exercise the capture lane's actual process/shim teardown, without a GUI.
# The Python child stands in for the windowed app only: this suite tests the
# shell/process boundary, using real processes and a real atexit handler.
# ScreenCaptureKit and GPUI are covered by the host-conditional capture lane.
# --lane lets review run exactly these assertions against the unfixed script.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
exec python3 - "${root}/ci/test/plat37-macos-window-capture.sh" "$@" <<'PYTEST'
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

lane = Path(sys.argv[1])
# The real staging library, so that a case below stages as the lane does.
stage_lib = lane.parent.parent / "lib" / "gpui-shim-stage.sh"
if len(sys.argv) > 2:
    assert sys.argv[2] == "--lane" and len(sys.argv) == 4
    lane = Path(sys.argv[3])
source = lane.read_text()

def function(name):
    match = re.search(r"^" + name + r"\(\) \{\n.*?^\}", source, re.M | re.S)
    return match.group() if match else ""

# A setting as the lane assigns it, so that a case reaches it through the lane's
# own environment variable and otherwise gets the lane's own default.
def setting(name):
    match = re.search(r"^" + name + r"=.*$", source, re.M)
    return match.group() if match else ""

# Extract executable source, rather than a copy of its teardown policy. Keep
# the capture command and its assertions out: they need the GUI grant, whereas
# these process-lifetime assertions must run in the ordinary lint lane.
shutdown = source.split('|| cap_rc=$?\n\n', 1)[1].split('\n\t# THE RECORD', 1)[0]
functions = "\n".join(function(n) for n in ("fail", "capture_app_gone_by", "end_hung_capture_app",
                                                 "wait_capture_app", "quote_app_log", "restore_shim",
                                                 "capture_exit_trap"))
settings = "\n".join(setting(n) for n in ("WINDOW_MS", "QUIT_GRACE_S"))
exit_trap = re.search(r"^trap .* EXIT$", source, re.M).group()
failures = []
# Reject a disabled auto-quit before any GUI or build prerequisite is tested.
for value in ("0", "-1", "garbage", "000000000000000000000", "4294967296", "999999999999999999999999999"):
    result = subprocess.run(["bash", str(lane)], env=dict(os.environ,
                            CODETRACER_PLAT37_WINDOW_MS=value),
                            capture_output=True, text=True)
    if result.returncode == 0 or "WINDOW_MS must be" not in result.stderr:
        failures.append("invalid auto-quit was not refused: " + value)
        print("FAIL:", failures[-1])
# The hung-app grace likewise: whole seconds, and never zero. A grace that is
# accepted takes the lane on to its argument parser, which refuses the unknown
# argument below before any prerequisite is looked at, on any host.
for value, accepted in ((None, True), ("1", True), ("000000001", True), ("999999999", True),
                        ("0", False), ("-1", False), ("1.5", False), ("garbage", False),
                        ("0000000001", False), ("1000000000", False)):
    env = dict(os.environ, CODETRACER_PLAT37_WINDOW_MS="300")
    env.pop("CODETRACER_PLAT37_QUIT_GRACE_S", None)
    if value is not None:
        env["CODETRACER_PLAT37_QUIT_GRACE_S"] = value
    result = subprocess.run(["bash", str(lane), "--not-an-argument"], env=env,
                            capture_output=True, text=True)
    refused = "QUIT_GRACE_S must be" in result.stderr
    reached = "unknown argument" in result.stderr
    if result.returncode == 0 or refused == accepted or reached != accepted:
        failures.append(f"hung-app grace {value!r} was {'refused' if refused else 'accepted'}")
        print("FAIL:", failures[-1])

# The fixture's .3 s of life stands for the armed quit, --quit-after-ms=300. A
# hung app sleeps far past it, and its case cuts the lane's 30 s grace to one.
WINDOW_MS = 300
GRACE_S = 1
# A correct teardown of a hung app ends in about nine seconds: the bound, five
# seconds before SIGKILL, and the polls. One still running then has no bound.
BOUND_S = 30

def running(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True

def bash(script, env):
    """Run a teardown in its own process group. The status is None if it was
    still running BOUND_S seconds later; it is then killed with everything it
    started, so that a red run leaves no process behind."""
    child = subprocess.Popen(["bash", "-c", script], env=env, text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             start_new_session=True)
    try:
        return child.communicate(timeout=BOUND_S)[1], child.returncode
    except subprocess.TimeoutExpired:
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        return child.communicate()[1], None

with tempfile.TemporaryDirectory(prefix="plat37-shutdown-") as temporary:
    scratch = Path(temporary)
    fixture = scratch / "capture_app.py"
    # The app's stand-in. It writes its PID and start time to the ready file, which
    # it renames into place, and notes each SIGTERM it receives. It then dies of it,
    # as an app with the default disposition does, unless it is `deaf`: an app whose
    # handler only asks its wedged event loop to quit outlives SIGTERM.
    fixture.write_text('''\
import atexit, os, pathlib, signal, sys, time
marker, ready, live, delay, status = sys.argv[1:6]
deaf = sys.argv[6:] == ["deaf"]
def on_sigterm(signum, frame):
    with open(marker + ".signals", "a") as heard:
        heard.write("SIGTERM %.3f\\n" % time.monotonic())
    if not deaf:
        signal.signal(signum, signal.SIG_DFL)
        os.kill(os.getpid(), signum)
signal.signal(signal.SIGTERM, on_sigterm)
def cleanup():
    pathlib.Path(marker).write_text(pathlib.Path(live).read_text())
atexit.register(cleanup)
pathlib.Path(ready + ".tmp").write_text("%d %.3f" % (os.getpid(), time.monotonic()))
os.replace(ready + ".tmp", ready)
time.sleep(float(delay))
sys.exit(int(status))
''')

    def hung_app_errors(case, stderr, returned, ended, deaf, other):
        if not (case / "ready").exists():
            return ["the app was never started"]
        errors = []
        pid, started = (case / "ready").read_text().split()
        signals = case / "cleanup.signals"
        heard = [line.split() for line in signals.read_text().splitlines()] if signals.exists() else []
        named = [line for line in stderr.splitlines() if "hung app" in line]
        if not named:
            errors.append("stderr names no hung app")
        elif "fixture" not in named[0] or not re.search(r"\b" + pid + r"\b", named[0]):
            errors.append("the hung app was not named by its view and PID")
        if "the app's own last words" not in stderr:
            errors.append("the hung app's log was not quoted")
        # After a timeout the group was killed here, so only a teardown that
        # returned can be held to what it did to the app.
        if returned:
            if running(int(pid)):
                errors.append("the hung app is still running")
            if [h[0] for h in heard] != ["SIGTERM"]:
                errors.append(f"the hung app received {[h[0] for h in heard]}, not one SIGTERM")
            elif float(heard[0][1]) - float(started) < WINDOW_MS / 1000 + GRACE_S:
                errors.append("SIGTERM came before the app's grace had run out")
            elif deaf and ended - float(heard[0][1]) < 5:
                errors.append("SIGKILL came sooner than five seconds after SIGTERM")
        if other.poll() is not None or (case / "other.signals").exists():
            errors.append("an unrelated session of the same app was signalled")
        return errors

    def run(name, body, status=0, expected=0, hung=False, deaf=False):
        case = scratch / name
        case.mkdir()
        live = case / "live"
        arm = case / "windowed"
        live.write_text("original")
        arm.write_text("windowed")
        log = case / "app.log"
        log.write_text("the app's own last words\n")
        env = dict(os.environ, FIXTURE=str(fixture), PYTHON=sys.executable,
                   CASE=str(case), LIVE_SHIM=str(live), ARM=str(arm),
                   SHIM_BACKUP=str(live) + ".gpui-lane-backup",
                   STAGE_LIB=str(stage_lib), BIN=str(fixture), STATUS=str(status),
                   DELAY="3600" if hung else ".3", DEAF="deaf" if deaf else "",
                   log=str(log), CODETRACER_PLAT37_WINDOW_MS=str(WINDOW_MS))
        env.pop("CODETRACER_PLAT37_QUIT_GRACE_S", None)
        if hung:
            env["CODETRACER_PLAT37_QUIT_GRACE_S"] = str(GRACE_S)
        # The app writes to its log, as the lane's does, so that only the
        # teardown itself can hold the pipes this suite reads.
        script = "set -uo pipefail\ngpid=\nview=fixture\nAPP_LOG_QUOTE_LINES=20\n" + settings + \
            '\nsource "$STAGE_LIB"\n' + functions + r'''
gpui_shim_stage "$LIVE_SHIM" "$ARM" || exit 99
"$PYTHON" "$FIXTURE" "$CASE/cleanup" "$CASE/ready" "$LIVE_SHIM" "$DELAY" "$STATUS" ${DEAF:+"$DEAF"} >>"$log" 2>&1 &
gpid=$!
gpid_launched=$SECONDS
while [ ! -f "$CASE/ready" ]; do sleep .01; done
''' + body
        # Another session of precisely the same app, which no teardown of this
        # lane may signal. It outlives the case unless something ends it.
        other = None
        if hung:
            other = subprocess.Popen([sys.executable, str(fixture), str(case / "other"),
                                      str(case / "other-ready"), str(live), "3600", "0"])
        try:
            while other is not None and other.poll() is None and not (case / "other-ready").exists():
                time.sleep(.01)
            stderr, returncode = bash(script, env)
            ended = time.monotonic()
            errors = []
            if hung:
                errors += hung_app_errors(case, stderr, returncode is not None, ended, deaf, other)
            else:
                marker = case / "cleanup"
                if not marker.exists():
                    errors.append("atexit cleanup did not run")
                elif marker.read_text() != "windowed":
                    errors.append("shim restored before app cleanup")
            if returncode is None:
                errors.append(f"the teardown was still waiting {BOUND_S} s later")
            elif returncode != expected:
                errors.append(f"exit {returncode}, expected {expected}")
            if (hung or name.startswith("trap")) and live.read_text() != "original":
                errors.append("shim was not restored")
            if name == "scenario-error" and "the app's own last words" not in stderr:
                errors.append("a failed app's log was not quoted")
            if errors:
                failures.append(name + ": " + "; ".join(errors))
                print("FAIL:", failures[-1], stderr.strip())
            else:
                print("PASS:", name)
        finally:
            if other is not None:
                other.kill()
                other.wait()
            ready = case / "ready"
            if ready.exists() and running(int(ready.read_text().split()[0])):
                os.kill(int(ready.read_text().split()[0]), signal.SIGKILL)

    run("scenario", shutdown)
    run("explicit-restore", shutdown + '\nrestore_shim\nprintf continued > "$CASE/continued"\n')
    if not (scratch / "explicit-restore" / "continued").exists():
        failures.append("explicit restore exited before the lane verdict")
        print("FAIL:", failures[-1])
    run("restore-filesystem-error", shutdown + '\nmv() { return 1; }\nrestore_shim\n', expected=1)
    if not (scratch / "restore-filesystem-error" / "live.gpui-lane-backup").exists():
        failures.append("failed restoration lost its backup")
        print("FAIL:", failures[-1])
    run("scenario-error", shutdown, status=7, expected=1)
    run("trap-capture-error", exit_trap + "\nexit 23\n", expected=23)
    run("trap-app-error-successful-lane", exit_trap + "\nexit 0\n", status=7, expected=7)
    run("trap-app-error", exit_trap + "\nexit 23\n", status=7, expected=23)
    # The signal is acted on after the `sleep`, which is shorter than the app's life,
    # so the EXIT trap still has to wait for the app before it restores.
    run("trap-sigterm", exit_trap + "\ngpui_shim_trap_signals\nkill -TERM $$\nsleep .01\nexit 0\n",
        expected=143)
    # A second signal, as a cancelled CI job sends, lands while the EXIT trap waits
    # for the app. It must not abandon the restore that the wait is there for.
    run("trap-second-signal", exit_trap + "\ngpui_shim_trap_signals\n(sleep .1; kill -TERM $$) &\nexit 0\n")
    # A hung app: its event loop never reaches the armed quit. Both teardowns stop
    # waiting a grace after that quit, end that one PID, restore the shim and fail
    # whatever the app's own status. The scenario teardown, under the lane's EXIT trap:
    run("hung-app-scenario", exit_trap + "\n" + shutdown, hung=True, expected=1)
    # The EXIT cleanup of a lane that had otherwise passed, with an app that outlives
    # SIGTERM, so that only SIGKILL ends it.
    run("hung-app-trap", exit_trap + "\nexit 0\n", hung=True, deaf=True, expected=124)

    # An unrelated session of precisely the same executable must survive the
    # EXIT trap. Wait it ourselves so a failing old pkill cannot leave children.
    case = scratch / "unrelated"
    case.mkdir()
    live = case / "live"
    live.write_text("windowed")
    child = subprocess.Popen([sys.executable, str(fixture), str(case / "cleanup"),
                              str(case / "ready"), str(live), ".5", "0"])
    while not (case / "ready").exists():
        time.sleep(.01)
    result = subprocess.run(["bash", "-c", "set -uo pipefail\ngpid=\n" +
                             'source "$STAGE_LIB"\n' + functions +
                             "\n" + exit_trap + "\nexit 0\n"],
                            env=dict(os.environ, BIN=str(fixture), SHIM_BACKUP="",
                                     STAGE_LIB=str(stage_lib)),
                            capture_output=True, text=True)
    child_status = child.wait()
    if result.returncode or child_status or not (case / "cleanup").exists():
        failures.append("EXIT trap terminated an unrelated app session")
        print("FAIL:", failures[-1])
    else:
        print("PASS: unrelated session survives")
if failures:
    sys.exit(1)
PYTEST
