#!/usr/bin/env bash
# ci/test/isonim-editor-default-start-test.sh -- `just isonim-editor-codetracer`
# with no arguments listens on loopback only, and works there.
#
# The smoke and the layouts check pass --bind and --port themselves, so neither
# runs the start a developer types. This one does: it builds and serves the
# instance with the script's own defaults, in a network namespace of its own
# with a second, non-loopback address, and asserts that
#   - 127.0.0.1:6106 serves the editor page and its bundle, and an agent route
#     answers through the daemon;
#   - every listening TCP socket in the namespace is on a loopback address;
#   - the second address does not answer on the port.
# First it shows that the last two can fail: a listener on every address must
# be reported by each of them that is checked.
#
# A host may refuse the namespace (a hardened CI runner, Ubuntu's AppArmor
# default). The start then runs on the host's network: the second point is
# checked for port 6106 alone and the third is left out; the last line says so.
#
# Needs what the smoke builds (run that first): the namespace has no network,
# so the vendor bundle, IsoNim's node modules and the daemon must exist.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
isonim="${ISONIM_EDITOR_ROOT:-$(dirname "$repo")/isonim}"
export ISONIM_EDITOR_VENDOR="${ISONIM_EDITOR_VENDOR:-$repo/build/isonim-editor-codetracer-smoke/editor-vendor}"
export ISONIM_REVIEW_BINARY="${ISONIM_REVIEW_BINARY:-$isonim/build/bin/isonim-review}"
for needed in "$ISONIM_EDITOR_VENDOR/tiptap.umd.js" "$ISONIM_REVIEW_BINARY"; do
	[ -e "$needed" ] || {
		echo "FAIL: $needed is missing; run \`just isonim-editor-codetracer --smoke\` first" >&2
		exit 1
	}
done
log="$(mktemp)"
trap 'rm -f "$log"' EXIT

python3 - "$repo/scripts/isonim-editor-codetracer.sh" "$log" <<'PY'
import atexit, fcntl, ipaddress, os, re, signal, socket, struct, subprocess, sys, time, urllib.error, urllib.request

script, log = sys.argv[1:]
PORT, SECOND, REFUSED = 6106, "192.0.2.1", 77
PORT_WAIT = 180  # seconds another job on the same host may still hold the port
editor = None


def stop_editor():
    """Asks the start to end, so that it stops its daemon too; then whatever is left of its process group."""
    if editor is None:
        return
    if editor.poll() is None:
        editor.terminate()
        try:
            editor.wait(timeout=30)
        except subprocess.TimeoutExpired:
            pass
    try:
        os.killpg(editor.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


# On the host's network a leftover would keep the port: stop the editor on every way out.
atexit.register(stop_editor)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))


def fail(message):
    stop_editor()
    print(f"FAIL: {message}", flush=True)
    with open(log, errors="replace") as text:
        print("".join(text.readlines()[-40:]), flush=True)
    sys.exit(1)


def interface(request, name, payload):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as control:
        fcntl.ioctl(control, request, struct.pack("16s", name.encode()) + payload.ljust(24, b"\0"))


def address(ip):
    return struct.pack("HH4s8x", socket.AF_INET, 0, socket.inet_aton(ip))


def own_network():
    """A network namespace with a second address, in a user namespace that gives the right to set it up."""
    uid, gid = os.getuid(), os.getgid()
    os.unshare(os.CLONE_NEWUSER | os.CLONE_NEWNET)
    for name, text in (("setgroups", "deny"), ("uid_map", f"{uid} {uid} 1"), ("gid_map", f"{gid} {gid} 1")):
        with open(f"/proc/self/{name}", "w") as setting:
            setting.write(text)
    SIOCSIFFLAGS, SIOCSIFADDR = 0x8914, 0x8916
    interface(SIOCSIFFLAGS, "lo", struct.pack("h", 0x1 | 0x8 | 0x40))
    interface(SIOCSIFADDR, "lo:1", address(SECOND))


def allows_own_network():
    """Tried in a child: a host can allow the namespace and refuse its setup, and there is no way back out."""
    child = os.fork()
    if child == 0:
        try:
            own_network()
        except OSError as error:
            print(f"this host allows no network namespace of its own: {error}", flush=True)
            os._exit(REFUSED)
        except BaseException as error:
            print(f"{type(error).__name__}: {error}", flush=True)
            os._exit(1)
        os._exit(0)
    code = os.waitstatus_to_exitcode(os.waitpid(child, 0)[1])
    if code not in (0, REFUSED):
        fail(f"the try for a network namespace ended with {code}")
    return code == 0


def open_listeners(only=None):
    """The listening TCP sockets that are not on loopback; of the port `only`, when given."""
    found = []
    for table in filter(os.path.exists, ("/proc/self/net/tcp", "/proc/self/net/tcp6")):
        with open(table) as rows:
            for row in list(rows)[1:]:
                local, state = row.split()[1], row.split()[3]
                if state != "0A":
                    continue
                raw, port = local.split(":")
                words = [struct.pack("=I", int(raw[i:i + 8], 16)) for i in range(0, len(raw), 8)]
                ip = ipaddress.ip_address(b"".join(words))
                ip = getattr(ip, "ipv4_mapped", None) or ip
                if not ip.is_loopback and only in (None, int(port, 16)):
                    found.append(f"{ip}:{int(port, 16)}")
    return found


def answers(ip, port):
    try:
        socket.create_connection((ip, port), timeout=3).close()
        return True
    except OSError:
        return False


def listening():
    """This start's own word, printed after it has the port: another program may hold it on the host's network."""
    with open(log, errors="replace") as text:
        return re.search(rf"^Editor listening on http://\S+:{PORT}/", text.read(), re.M) is not None


def get(path, body=None):
    """GET, or POST when there is a body."""
    request = urllib.request.Request(f"http://127.0.0.1:{PORT}{path}", data=body)
    try:
        with urllib.request.urlopen(request, timeout=30) as reply:
            return reply.status, reply.read()
    except urllib.error.HTTPError as error:
        return error.code, error.read()


isolated = allows_own_network()
if isolated:
    own_network()
    with socket.create_server(("0.0.0.0", PORT)):
        if not open_listeners() or not answers(SECOND, PORT):
            fail("a listener on every address goes unnoticed, so this check proves nothing")
    if open_listeners() or answers(SECOND, PORT):
        fail("the namespace is not empty before the start")
else:
    with socket.create_server(("0.0.0.0", 0)) as control:
        if not open_listeners(control.getsockname()[1]):
            fail("a listener on every address goes unnoticed, so this check proves nothing")
    deadline = time.monotonic() + PORT_WAIT
    while open_listeners(PORT) or answers("127.0.0.1", PORT):
        if time.monotonic() > deadline:
            fail(f"port {PORT} is taken on this host, so the default start cannot be checked")
        time.sleep(1)
watched = None if isolated else PORT

with open(log, "w") as output:
    editor = subprocess.Popen(["bash", script], stdin=subprocess.DEVNULL, stdout=output, stderr=output,
                              start_new_session=True)
deadline = time.monotonic() + 1500
while not (listening() and answers("127.0.0.1", PORT)):
    if editor.poll() is not None:
        fail(f"the default start exited with {editor.returncode} before it listened on 127.0.0.1:{PORT}")
    if time.monotonic() > deadline:
        fail(f"nothing listens on 127.0.0.1:{PORT} after 1500 s")
    time.sleep(0.5)

# First the addresses: a server on every address may well refuse the requests below.
if open_listeners(watched):
    fail(f"listening beyond loopback: {', '.join(open_listeners(watched))}")
if isolated and answers(SECOND, PORT):
    fail(f"{SECOND}:{PORT} answers")
status, page = get("/")
if status != 200 or b"<title>CodeTracer stories - IsoNim Editor</title>" not in page:
    fail(f"the editor page answers {status} and is not CodeTracer's")
status, bundle = get("/editor.js")
if status != 200 or len(bundle) < 100_000:
    fail(f"editor.js answers {status} with {len(bundle)} bytes")
# The agent is reachable: its session handler refuses broken JSON before it starts anything.
status, body = get("/api/agent/sessions", b"{")
if status != 400 or b"invalid_json" not in body:
    fail(f"the agent route answers {status}: {body[:200]!r}")
if editor.poll() is not None:
    fail(f"the server exited with {editor.returncode} while it was checked")
editor.terminate()
try:
    editor.wait(timeout=30)
except subprocess.TimeoutExpired:
    fail("the server does not stop within 30 s of SIGTERM")
stop_editor()
where = "" if isolated else " (host network: only this port was checked, by the kernel's table)"
print(f"PASS: the default start serves the editor on 127.0.0.1:{PORT} and on no other address{where}")
PY
