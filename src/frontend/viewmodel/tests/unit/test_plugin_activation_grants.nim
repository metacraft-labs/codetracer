## test_plugin_activation_grants.nim — what a plugin is handed when it is
## activated: the capabilities the user's stored grants say `grant` for,
## intersected with what its manifest requests, and never the manifest's
## request on its own (Extensibility-Model.md §11.4.2 and §11.9).
##
## The host of a WASM package keeps a capability only when `activate` carries
## it (`ct_plugin_host.grantsFor`), so the `grants` of that message ARE what
## the plugin may do. A capability the user never granted must therefore
## never be in it, whichever way the plugin came to be activated: its
## activation event, `:plugins grant`, `:plugins enable`, or
## `:plugins re-enable` — which clears a session's disablement, the same flag
## that holds back a plugin that waits for consent.
##
## ## WHAT IS REAL, AND THE ONE STAND-IN
##
## Everything up to the process boundary is the product's: the terminal's
## `openSessionPlugins` over a real component directory, the grant ledger
## under a scratch launcher root, the real `Supervisor` and `process_link`'s
## real pipes, and the `:plugins` verbs a user types. The stand-in is the
## process at the far end: a short python3 program in the place of
## `ct-plugin-host`, which answers the handshake and writes down every
## `activate` it receives. The real host needs a Rust engine and Emscripten
## (the `plugin-host-wasm` lane), and what it does with `grants` — keep a
## capability only when `activate` carries it — is a function of exactly the
## message recorded here, so the record is the whole of its input.
##
## Each case opens its own session over its own scratch roots, and the
## session's state (`CODETRACER_HOME`) is the test harness's own
## (`test_support/state_isolation`).

import std/[json, os, strutils, tempfiles, unittest]

import isonim/core/owner
import codetracer_embed
import backend/mock_backend
import ../../../../common/plugin_model
import ../../../../ct/launch/[component_roots, grant_store]
import ../../../host/plugin_processes
import plugin_host/[host, supervisor]

const
  Probe = "grant-probe.net"
    ## The plugin under test. It requests one capability, `socket:remote`.
  ProbeHost = "192.0.2.10:443"
    ## Its declared host: TEST-NET-1 (RFC 5737), never connected to.
  Ceiling = 60_000
    ## Every wait is on state, under this ceiling.
  Stamp = "2026-12-01T00:00:00Z"

  StandInHost = """
import json, os, select, struct, sys

# The place of `ct-plugin-host` (Extensibility-Model.md §11.9), for
# test_plugin_activation_grants.nim. Frames are a 4-byte big-endian length and
# UTF-8 JSON (§11.4.1): the host writes on descriptor 3 and reads on 4; pings
# arrive on 5 and pongs go back on 6.
args = sys.argv[1:]
packages, record = [], None
i = 0
while i < len(args):
    if args[i] == "--package" and i + 1 < len(args):
        packages.append(args[i + 1]); i += 2
    elif args[i] == "--record" and i + 1 < len(args):
        record = args[i + 1]; i += 2
    else:
        i += 1

plugins = []
for d in packages:
    with open(os.path.join(d, "plugin.json")) as f:
        for p in json.load(f).get("plugins", []):
            plugins.append({"id": p["id"], "version": p.get("version", "0.0.0")})

def send(fd, msg):
    data = json.dumps(msg).encode()
    frame = struct.pack(">I", len(data)) + data
    while frame:
        frame = frame[os.write(fd, frame):]

send(4, {"type": "hello", "protocol": {"major": 1, "minMinor": 0, "maxMinor": 0},
         "package": "ct-plugin-host", "plugins": plugins, "features": []})

buffers = {3: b"", 5: b""}
reading = [3, 5]
while reading:
    ready, _, _ = select.select(reading, [], [])
    for fd in ready:
        chunk = os.read(fd, 65536)
        if not chunk:
            if fd == 3:
                sys.exit(0)
            reading.remove(fd)
            continue
        buffers[fd] += chunk
        while len(buffers[fd]) >= 4:
            n = struct.unpack(">I", buffers[fd][:4])[0]
            if len(buffers[fd]) < 4 + n:
                break
            msg = json.loads(buffers[fd][4:4 + n])
            buffers[fd] = buffers[fd][4 + n:]
            kind = msg.get("type")
            if kind == "ping":
                send(6 if fd == 5 else 4, {"type": "pong", "seq": msg.get("seq", 0)})
            elif kind == "activate":
                # Written down BEFORE `activated` goes back, so a host that has
                # seen the plugin active can read what it was handed.
                with open(record, "a") as f:
                    f.write(json.dumps({"plugin": msg.get("plugin"),
                                        "grants": msg.get("grants")}) + "\n")
                send(4, {"type": "activated", "plugin": msg.get("plugin")})
            elif kind == "shutdown":
                sys.exit(0)
"""

type
  Rig = object
    root, comps, launcher, record, standIn: string
    plugins: SessionPlugins

proc requirePython(): string =
  ## LOUD, never a skip: a case that returned early for want of its
  ## prerequisite would be counted as passed.
  result = findExe("python3")
  if result.len == 0:
    raise newException(OSError,
      "this suite runs a python3 stand-in in the place of the WASM plugin " &
      "host, and python3 is not on PATH")

proc newRig(): Rig =
  result.root = createTempDir("ct-activation-grants-", "")
  result.comps = result.root / "components"
  result.launcher = result.root / "launcher"
  result.record = result.root / "activations.jsonl"
  createDir(result.launcher)
  # The probe's package, as `ct install` lays a WASM component out. Its
  # module is never read: the stand-in runs nothing.
  let dir = result.comps / "grant-probe@1.0.0"
  createDir(dir)
  writeFile(dir / "plugin.wasm", "\0asm\1\0\0\0")
  writeFile(dir / "plugin.json", pretty(%*{
    "package": "grant-probe",
    "host": {"kind": "wasm", "module": "plugin.wasm"},
    "plugins": [{
      "id": Probe, "version": "1.0.0",
      "requires": {"core": ">=1.0.0 <2.0.0"},
      "capabilities": ["socket:remote"],
      "hosts": [ProbeHost],
      "activation": [{"event": "trace-opened"}]}]}))
  # The stand-in, started the way the supervisor starts `ct-plugin-host`:
  # as an executable, with `--package <dir>` per WASM package and then
  # `Supervisor.wasmHostArgs`.
  let script = result.root / "ct_plugin_host_stand_in.py"
  writeFile(script, StandInHost)
  result.standIn = result.root / "ct-plugin-host"
  writeFile(result.standIn, "#!/bin/sh\nexec " & quoteShell(requirePython()) &
    " " & quoteShell(script) & " \"$@\"\n")
  setFilePermissions(result.standIn, {fpUserRead, fpUserWrite, fpUserExec})

proc store(r: Rig; decision: GrantDecision) =
  ## Record the user's decision about `socket:remote` in the ledger on disk,
  ## where `:plugins grant` and `ct plugins revoke` record theirs.
  let failure = updateGrantLedger(r.launcher, proc(l: var GrantLedger) =
    let outcome =
      if decision == gdGranted:
        l.grant(Probe, capSocketRemote, Stamp, "granted by the suite")
      else:
        l.revoke(Probe, capSocketRemote, Stamp, "revoked by the suite")
    doAssert outcome.decisionStands, outcomeText(outcome))
  doAssert failure.len == 0, failure

proc open(r: var Rig) =
  ## One session over the rig's roots: discovery, the ledger, the consent
  ## check, then `trace-opened` — what a front-end does when a trace opens.
  let prior = getEnv(componentsRootEnvVar, "")
  putEnv(componentsRootEnvVar, r.comps)
  defer:
    if prior.len > 0: putEnv(componentsRootEnvVar, prior)
    else: delEnv(componentsRootEnvVar)
  let mock = newMockBackendService(autoRespond = true)
  var session: SessionViewModel
  createRoot proc(dispose: proc()) =
    session = createSessionVM(mock.toBackendService())
    session.initializePanelViewModels()
  r.plugins = openSessionPlugins(session, "s1", true, startDir = r.root,
                                 launcherRoot = r.launcher)
  doAssert r.plugins.problems.len == 0, r.plugins.problems.join("\n")
  let sup = r.plugins.sup
  sup.wasmHost = r.standIn
  sup.wasmHostArgs = @["--record", r.record]
  sup.logDir = r.root / "logs"
  # Widened: liveness is not the subject.
  sup.helloDeadlineMs = 60_000
  sup.pongDeadlineMs = 30_000
  sup.busyHangMs = 60_000
  sup.inputDeadlineMs = 30_000
  r.plugins.attach(session, "s1")

proc activations(r: Rig): seq[seq[string]] =
  ## The `grants` of every `activate` the probe received, oldest first.
  if not fileExists(r.record): return
  for line in readFile(r.record).splitLines:
    if line.len == 0: continue
    let msg = parseJson(line)
    if msg{"plugin"}.getStr("") != Probe: continue
    var grants: seq[string]
    for g in msg{"grants"}.getElems:
      grants.add g.getStr("")
    result.add grants

proc waitFor(r: Rig; what: string; cond: proc(): bool): bool =
  let sup = r.plugins.sup
  let start = monotonicMs()
  while not cond():
    sup.poll()
    if monotonicMs() - start > Ceiling:
      checkpoint "timed out waiting for: " & what & "\n" & sup.report() &
        "\nevents:\n" & sup.events[max(0, sup.events.len - 30) .. ^1].join("\n")
      return false
    sleep(2)
  true

proc activation(r: Rig; n: int): seq[string] =
  ## The grants of the `n`th activation, once the host has seen it active.
  let s = r.plugins.sup.slot(Probe)
  doAssert r.waitFor("activation " & $n & " of " & Probe, proc(): bool =
    r.activations.len >= n and s.active)
  r.activations[n - 1]

proc endSession(r: var Rig) =
  ## Close the session: on this backend `Supervisor.shutdown` returns once
  ## every process it started is reaped (or killed).
  if not r.plugins.isNil:
    r.plugins.close()
    r.plugins = nil

proc close(r: var Rig) =
  r.endSession()
  removeDir(r.root)

suite "activation hands a plugin the user's stored grants, never its manifest's request":

  test "re-enabling a plugin that waits for consent hands it no capability":
    var r = newRig()
    defer: r.close()
    r.open()
    check Probe in r.plugins.awaitingConsent
    check r.plugins.host.grantStateOf(Probe, capSocketRemote) == gsUndecided
    # Waiting for consent: nothing was started.
    check r.activations.len == 0
    discard r.plugins.control(@["re-enable", Probe])
    let grants = r.activation(1)
    checkpoint "activate carried " & $grants
    check "socket:remote" notin grants
    check grants.len == 0
    # And re-enabling recorded no decision.
    check r.plugins.host.grantStateOf(Probe, capSocketRemote) == gsUndecided

  test "a stored grant is what activation hands it, before and after a re-enable":
    var r = newRig()
    defer: r.close()
    r.store(gdGranted)
    r.open()
    check Probe notin r.plugins.awaitingConsent
    check r.activation(1) == @["socket:remote"]
    discard r.plugins.control(@["disable-session", Probe])
    check r.waitFor("the probe to stop", proc(): bool =
      not r.plugins.sup.slot(Probe).active)
    discard r.plugins.control(@["re-enable", Probe])
    check r.activation(2) == @["socket:remote"]

  test "a revoked grant is not handed back by enabling the plugin again":
    # Granted and used in one session; revoked in the store between
    # sessions (`ct plugins revoke` writes the same ledger); enabled again by
    # the user in the next.
    var first = newRig()
    defer: first.close()
    first.store(gdGranted)
    first.open()
    check first.activation(1) == @["socket:remote"]
    first.endSession()
    first.store(gdRevoked)
    first.open()
    check first.plugins.host.grantStateOf(Probe, capSocketRemote) == gsRevoked
    # A revoked capability leaves the plugin disabled; the user enables it.
    check not first.plugins.sup.slot(Probe).enabled
    # Counted from here: closing the first session can start the probe once
    # more before it is stopped for good (a process that stops while its
    # plugin is still wanted is restarted), and that start is written down
    # too, with the grant it still had.
    let before = first.activations.len
    discard first.plugins.control(@["enable", Probe])
    let grants = first.activation(before + 1)
    checkpoint "activate carried " & $grants
    check "socket:remote" notin grants
    check grants.len == 0
