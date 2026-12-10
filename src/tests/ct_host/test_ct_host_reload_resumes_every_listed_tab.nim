## test_ct_host_reload_resumes_every_listed_tab.nim
##
## A reload of a `ct host` page resumes every replay tab the page lists in its
## handshake, and releases only the tabs it leaves out.
##
## ## The defect this pins
##
## A page that reloaded kept its first replay tab only. The server took a new
## page document (`ct_page`) from a known client for a reload and closed every
## other tab's session and stopped its replay, and it kept only the first
## tab's messages (its replay selection, its last position) for the client's
## next socket. A user who refreshed a page therefore lost every replay tab but
## the first, with their replays and positions, although a dropped connection
## kept them all.
##
## The rule now: the page keeps its tab manifest (each replay tab's id and the
## recording it holds, in tab order) and presents it as `ct_tabs` in its
## handshake. On a reload the server resumes every listed tab whose session is
## still the client's and releases only the client's tabs the manifest leaves
## out; a reload without `ct_tabs` is treated as a manifest of the first tab;
## the same page document reconnecting keeps every tab, whatever its handshake
## lists. A reloaded page is sent every resumed tab's replay selection and
## last position; a reconnecting one, which still has its later tabs loaded,
## is sent the first tab's only.
##
## ## What runs
##
## The real `ct host --trace-path` on the materialized GDScript recording the
## admission suite uses (`ct_host_harness`): the real node index, the real
## Backend Manager and real `replay-server` processes. The page is socket.io's
## own client under node, speaking to the server as the page does: the session
## secret, its client id (`ct_client`), its document id (`ct_page`) and its tab
## manifest (`ct_tabs`, a JSON array of `{"tab", "recording"}` objects) in the
## handshake query, the page's `Origin`, `CODETRACER::started` answered; each
## tab's DAP requests as `CODETRACER::dap-raw-message` frames stamped with the
## tab's id (`sessionId`); a later tab's recording opened with
## `CODETRACER::load-recent-trace` naming the tab, as the Welcome Screen sends
## it; each tab's mirror on its own event (`CODETRACER::session-sync` for tab
## 0, `CODETRACER::session-sync/<tab>` otherwise), saying `hello`. Which tabs
## the server released and which replays it stopped are read from its log
## (`host_clients`, `traces.stopReplayProcess`).
##
## No mocks: nothing in `ct host` is replaced. The node script plays the page
## because the property is which server sessions a reload keeps, and a
## browser would add a renderer whose own state cannot tell us that. The
## browser half (the page writing its manifest and rebuilding each listed tab
## on its own channel) is `ui_js`'s, over the manifest form both halves read
## (`index/host_tab_manifest`, `src/frontend/tests/host_tab_manifest_test.nim`).
##
## ## The arms
##
## 1. One page load opens three replay tabs (ids 0, 1 and 2) and leaves them at
##    three different positions: tab 0 where the trace starts, tab 1 one step
##    on, tab 2 two steps on.
## 2. The same page document reconnects (a network blip), its handshake
##    listing only the first tab. socket.io repeats a socket's creation query
##    on every reconnect, so what a reconnect lists can be stale, and the
##    server does not read it: every tab's session is kept. The first tab is
##    sent its replay and its last position; the later tabs, still loaded on
##    that page, are not sent their loads again.
## 3. The page reloads and lists all three tabs: all three are resumed, each
##    with its own replay and at its own position, and no replay is stopped.
## 4. It reloads listing the first and third tabs (and a tab id it does not
##    have, which is ignored): exactly the second tab is released and exactly
##    its replay is stopped.
## 5. It reloads with no manifest: only the first tab is kept.
##
## Lane: `ct-host-admission` (`just test-ct-host-admission`).

import std/[json, os, strutils, unittest]
import ../../common/assertion_tally

import ct_host_harness

# One line: `ci/lib/run-nim-test-lane.sh` reads this spelling as the runtime
# assertion count.
const ExpectedAssertions = 54

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const ScenarioScript = """
'use strict';
// Plays one page with three replay tabs against one `ct host`, then
// reconnects and reloads it, and prints what each page load was told, as one
// JSON line.
const fs = require('fs');
const io = require('socket.io-client');
const port = process.env.CT_TEST_SOCKET_PORT;
const pageOrigin = process.env.CT_TEST_PAGE_ORIGIN;
const secret = process.env.CT_TEST_SECRET;
const hostLog = process.env.CT_TEST_HOST_LOG;
const CLIENT = 'client-reload';
const TABS = [0, 1, 2];
const WAIT_MS = 90000;
const SETTLE_MS = 10000;
const QUIET_MS = 3000;

const delay = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(cond, ms) {
  const deadline = Date.now() + ms;
  while (!cond()) {
    if (Date.now() > deadline) return false;
    await delay(50);
  }
  return true;
}
const syncEvent = (tab) =>
  tab === 0 ? 'CODETRACER::session-sync' : 'CODETRACER::session-sync/' + tab;
const last = (xs) => xs[xs.length - 1];

function position(body) {
  const loc = body && body.location ? body.location : {};
  return JSON.stringify([loc.path, loc.line, loc.rrTicks, loc.key]);
}

function newTab() {
  return { replayIds: [], positions: [], activates: [], responses: 0,
           recordingId: '', loadErrors: [] };
}

// A page load of the client: one socket, whose handshake names the client,
// this page document and, unless `manifest` is null, its tab manifest.
function page(pageId, manifest, launchOnSelection) {
  const p = { tabs: {}, seq: 0, errors: [], disconnected: [] };
  for (const t of TABS) p.tabs[t] = newTab();
  const query = { ct_session: secret, ct_client: CLIENT, ct_page: pageId };
  if (manifest !== null) query.ct_tabs = JSON.stringify(manifest);
  const socket = io('http://127.0.0.1:' + port, {
    transports: ['websocket'], forceNew: true, reconnection: false,
    timeout: 20000, query, extraHeaders: { Origin: pageOrigin },
  });
  p.socket = socket;
  p.send = (tab, command, args) => {
    socket.emit('CODETRACER::dap-raw-message', {
      seq: p.seq++, type: 'request', command, arguments: args || {}, sessionId: tab,
    });
  };
  p.hello = (tab) => socket.emit(syncEvent(tab), JSON.stringify({ type: 'hello' }));
  socket.on('connect_error', (e) => p.errors.push('connect_error: ' + (e && e.message)));
  socket.on('CODETRACER::started', () => socket.emit('CODETRACER::started', {}));
  socket.on('CODETRACER::connection-disconnected', (x) => p.disconnected.push(String(x)));
  socket.on('CODETRACER::dap-replay-selected', (x) => {
    const v = JSON.parse(x);
    const tab = typeof v.tab === 'number' ? v.tab : 0;
    const t = p.tabs[tab];
    if (!t) { p.errors.push('a selection for an unknown tab ' + tab); return; }
    t.replayIds.push(v.replayId);
    t.recordingId = (v.trace && v.trace.recordingId) || '';
    if (launchOnSelection) {
      p.send(tab, 'initialize', { clientName: 'codetracer' });
      p.send(tab, 'configurationDone', {});
      p.send(tab, 'launch', { traceFolder: v.trace.outputFolder });
    }
  });
  socket.on('CODETRACER::trace-load-error', (x) => {
    let v = {};
    try { v = JSON.parse(x); } catch (e) { /* not ours */ }
    const t = p.tabs[typeof v.tab === 'number' ? v.tab : 0];
    if (t) t.loadErrors.push(String(v.error || x));
  });
  socket.on('CODETRACER::dap-receive-event', (x) => {
    const v = JSON.parse(x);
    const t = p.tabs[v.sessionId];
    if (t && v.event === 'ct/complete-move') t.positions.push(position(v.body));
  });
  socket.on('CODETRACER::dap-receive-response', (x) => {
    const v = JSON.parse(x);
    const t = p.tabs[v.sessionId];
    if (t) t.responses += 1;
  });
  for (const tab of TABS) {
    socket.on(syncEvent(tab), (frame) => {
      let m;
      try { m = JSON.parse(frame); } catch (e) { return; }
      if (m.type === 'activate') p.tabs[tab].activates.push(m.session);
    });
  }
  return p;
}

async function step(p, tab) {
  const t = p.tabs[tab];
  const before = t.positions.length;
  p.send(tab, 'next', { threadId: 1 });
  return await until(() => t.positions.length > before, WAIT_MS);
}

// Open the recording in `tab` as the Welcome Screen does; a load refused
// while another one runs (`index/load_admission`) is asked again.
async function openTab(p, tab, recordingId) {
  const t = p.tabs[tab];
  const deadline = Date.now() + WAIT_MS;
  while (Date.now() < deadline) {
    const errors = t.loadErrors.length;
    p.socket.emit('CODETRACER::load-recent-trace', { traceId: recordingId, tab });
    await until(() => t.positions.length >= 1 || t.loadErrors.length > errors,
                Math.max(0, deadline - Date.now()));
    if (t.positions.length >= 1) return true;
    await delay(1000);
  }
  return false;
}

// The length of `ct host`'s log now, and what it logged since such a mark:
// the tabs whose sessions it released and the replays it stopped.
function logText() {
  try { return fs.readFileSync(hostLog, 'utf8'); } catch (e) { return ''; }
}
function releasesSince(mark) {
  const text = logText().slice(mark);
  const released = [];
  const stopped = [];
  for (const m of text.matchAll(/released the session of tab (\d+)/g)) released.push(Number(m[1]));
  for (const m of text.matchAll(/ct\/stop-replay for replayId (\d+)/g)) stopped.push(Number(m[1]));
  return { released, stopped };
}

function summary(p) {
  const tabs = {};
  for (const t of TABS) {
    const x = p.tabs[t];
    tabs[t] = { replayIds: x.replayIds, positions: x.positions, activates: x.activates,
                responses: x.responses, recordingId: x.recordingId };
  }
  return { tabs, errors: p.errors, disconnected: p.disconnected };
}

// One later load of the page (or reconnect of it): what each tab is told on
// arrival, whether its mirror is answered and its request served, and what
// the server released and stopped meanwhile.
async function visit(pageId, manifest) {
  const mark = logText().length;
  const p = page(pageId, manifest, false);
  const connected = await until(() => p.socket.connected, WAIT_MS);
  // What the page missed is sent as it connects.
  await delay(QUIET_MS);
  for (const t of TABS) p.hello(t);
  await until(() => TABS.every((t) => p.tabs[t].activates.length >= 1), SETTLE_MS);
  // A request of each tab: answered only on a replay the tab still has.
  for (const t of TABS) p.send(t, 'threads', {});
  await until(() => TABS.every((t) => p.tabs[t].responses >= 1), SETTLE_MS);
  await delay(QUIET_MS);
  const result = summary(p);
  result.connected = connected;
  Object.assign(result, releasesSince(mark));
  p.socket.close();
  await delay(1000);
  return result;
}

(async () => {
  const out = { phases: {} };
  // 1. Three replay tabs at three positions.
  const a = page('doc-1', null, true);
  out.phases.tab0Stopped = await until(() => a.tabs[0].positions.length >= 1, WAIT_MS);
  const recordingId = a.tabs[0].recordingId;
  out.recordingId = recordingId;
  out.phases.tab1Stopped = await openTab(a, 1, recordingId);
  out.phases.tab2Stopped = await openTab(a, 2, recordingId);
  out.phases.tab1Step = await step(a, 1);
  out.phases.tab2Step1 = await step(a, 2);
  out.phases.tab2Step2 = await step(a, 2);
  for (const t of TABS) a.hello(t);
  out.phases.aActivated = await until(
    () => TABS.every((t) => a.tabs[t].activates.length >= 1), WAIT_MS);
  await delay(QUIET_MS);
  out.a = summary(a);
  a.socket.close();
  await delay(1000);

  const manifestOf = (tabs) => tabs.map((tab) => ({ tab, recording: recordingId }));
  // 2. The same page document reconnects, listing only the first tab.
  out.reconnect = await visit('doc-1', manifestOf([0]));
  // 3. A reload that lists all three tabs.
  out.reloadAll = await visit('doc-2', manifestOf([0, 1, 2]));
  // 4. A reload that lists the first and third tabs, and one it does not have.
  out.reloadFirstAndThird = await visit('doc-3', manifestOf([0, 2, 7]));
  // 5. A reload with no manifest.
  out.reloadNoManifest = await visit('doc-4', null);
  process.stdout.write(JSON.stringify(out) + '\n');
  process.exit(0);
})().catch((e) => {
  process.stdout.write(JSON.stringify({ fatal: String(e && e.stack || e) }) + '\n');
  process.exit(0);
});
"""

var
  scratch = ""
  host: Host
  started = false
  seen: JsonNode
  hostLog = ""

proc strs(node: JsonNode): seq[string] =
  if node.isNil or node.kind != JArray: return @[]
  for item in node: result.add (if item.kind == JString: item.getStr else: $item)

proc ints(node: JsonNode): seq[int] =
  if node.isNil or node.kind != JArray: return @[]
  for item in node: result.add item.getInt(-1)

proc last[T](s: seq[T]; default: T): T =
  if s.len > 0: s[^1] else: default

proc first[T](s: seq[T]; default: T): T =
  if s.len > 0: s[0] else: default

type Before = object
  ## What the first page load left each tab with.
  replay: array[3, int]
  position: array[3, string]
  session: array[3, string]

proc before(): Before =
  let a = seen["a"]["tabs"]
  for t in 0 .. 2:
    result.replay[t] = a{$t}{"replayIds"}.ints.last(-1)
    result.position[t] = a{$t}{"positions"}.strs.last("")
    result.session[t] = a{$t}{"activates"}.strs.last("")

proc tabOf(visit: JsonNode; t: int): JsonNode = visit["tabs"]{$t}

proc resumed(visit: JsonNode; t: int; b: Before): bool =
  ## Whether the visit's tab `t` was handed its own replay again, at its own
  ## position, and is answered by its own session and its own replay.
  let x = visit.tabOf(t)
  if x.isNil: return false
  let replays = x{"replayIds"}.ints
  let positions = x{"positions"}.strs
  result = replays.len >= 1 and replays.first(-1) == b.replay[t] and
    positions.len >= 1 and positions.first("") == b.position[t] and
    x{"activates"}.strs.last("") == b.session[t] and
    x{"responses"}.getInt(0) >= 1
  if not result:
    checkpoint("tab " & $t & " was not resumed: " & $x & " (before: replay " &
               $b.replay[t] & ", position " & b.position[t] & ", session " &
               b.session[t] & ")")

proc released(visit: JsonNode; t: int): bool =
  ## Whether the visit's tab `t` has no session left: handed no replay, its
  ## mirror unanswered, its request served by no replay.
  let x = visit.tabOf(t)
  if x.isNil: return false
  result = x{"replayIds"}.ints.len == 0 and x{"activates"}.strs.len == 0 and
    x{"responses"}.getInt(-1) == 0
  if not result:
    checkpoint("tab " & $t & " still has a session: " & $x)

suite "a reloaded ct host page resumes every replay tab it lists":

  test "the prerequisites are present":
    if not fileExists(ctBinary):
      checkpoint("missing " & ctBinary & "; build it (`just build-once`) or " &
                 "set CODETRACER_CT_BIN")
    ck fileExists(ctBinary)
    ck findExe("node").len > 0
    ck dirExists(nodeModules / "socket.io-client")

  test "one page opens three replay tabs, then reconnects and reloads":
    scratch = createHostScratch("ct-host-reload-")
    host = startHost(scratch)
    started = host.secret.len > 0
    require started
    let script = scratch / "page.js"
    writeFile(script, ScenarioScript)
    let (output, _) = runNodeScript(host, script,
                                    [("CT_TEST_HOST_LOG", host.logPath)])
    for line in output.splitLines():
      if line.startsWith("{"):
        seen = parseJson(line)
    hostLog = readLog(host.logPath)
    if seen.isNil or seen.hasKey("fatal"):
      checkpoint("the page script printed:\n" & output)
      checkpoint("ct host log:\n" & hostLog)
    ck not seen.isNil and not seen.hasKey("fatal")
    if not seen.isNil:
      echo "result: ", $seen

  test "the page's three replay tabs hold three replays at three positions":
    require not seen.isNil and not seen.hasKey("fatal")
    let ph = seen["phases"]
    ck ph["tab0Stopped"].getBool and ph["tab1Stopped"].getBool and
       ph["tab2Stopped"].getBool
    ck ph["tab1Step"].getBool and ph["tab2Step1"].getBool and
       ph["tab2Step2"].getBool
    ck ph["aActivated"].getBool
    let b = before()
    ck b.replay[0] >= 0 and b.replay[1] >= 0 and b.replay[2] >= 0
    ck b.replay[0] != b.replay[1] and b.replay[1] != b.replay[2] and
       b.replay[0] != b.replay[2]
    ck b.position[0].len > 0 and b.position[1].len > 0 and b.position[2].len > 0
    ck b.position[0] != b.position[1] and b.position[1] != b.position[2] and
       b.position[0] != b.position[2]
    ck b.session[0].len > 0 and b.session[1].len > 0 and b.session[2].len > 0
    ck b.session[0] != b.session[1] and b.session[1] != b.session[2] and
       b.session[0] != b.session[2]
    ck seen["a"]["errors"].strs.len == 0 and seen["a"]["disconnected"].strs.len == 0

  test "the same page reconnecting keeps every tab's session, whatever it lists":
    require not seen.isNil and not seen.hasKey("fatal")
    let v = seen["reconnect"]
    let b = before()
    ck v["connected"].getBool
    ck v["released"].ints.len == 0
    ck v["stopped"].ints.len == 0
    for t in 0 .. 2:
      ck v.tabOf(t){"activates"}.strs.last("") == b.session[t]
      ck v.tabOf(t){"responses"}.getInt(0) >= 1
    ck v["errors"].strs.len == 0 and v["disconnected"].strs.len == 0

  test "the same page reconnecting is sent its first tab's replay and position only":
    require not seen.isNil and not seen.hasKey("fatal")
    let v = seen["reconnect"]
    let b = before()
    ck v.tabOf(0){"replayIds"}.ints.first(-1) == b.replay[0]
    ck v.tabOf(0){"positions"}.strs.first("") == b.position[0]
    # The later tabs are still loaded on that page: their loads are not sent
    # again.
    for t in 1 .. 2:
      ck v.tabOf(t){"replayIds"}.ints.len == 0
      ck v.tabOf(t){"positions"}.strs.len == 0

  test "a reload listing all three tabs resumes all three at their positions and stops no replay":
    require not seen.isNil and not seen.hasKey("fatal")
    let v = seen["reloadAll"]
    let b = before()
    ck v["connected"].getBool
    ck v.resumed(0, b)
    ck v.resumed(1, b)
    ck v.resumed(2, b)
    ck v["released"].ints.len == 0
    ck v["stopped"].ints.len == 0
    ck v["errors"].strs.len == 0 and v["disconnected"].strs.len == 0

  test "a reload listing the first and third tabs releases exactly the second":
    require not seen.isNil and not seen.hasKey("fatal")
    let v = seen["reloadFirstAndThird"]
    let b = before()
    ck v["connected"].getBool
    ck v.resumed(0, b)
    ck v.resumed(2, b)
    ck v.released(1)
    ck v["released"].ints == @[1]
    ck v["stopped"].ints == @[b.replay[1]]
    ck v["errors"].strs.len == 0 and v["disconnected"].strs.len == 0

  test "a reload without a manifest keeps only the first tab":
    require not seen.isNil and not seen.hasKey("fatal")
    let v = seen["reloadNoManifest"]
    let b = before()
    ck v["connected"].getBool
    ck v.resumed(0, b)
    ck v.released(1)
    ck v.released(2)
    ck v["released"].ints == @[2]
    ck v["stopped"].ints == @[b.replay[2]]
    ck v["errors"].strs.len == 0 and v["disconnected"].strs.len == 0

  test "ct host logs each release with the tab and its replay":
    require not seen.isNil and not seen.hasKey("fatal")
    let b = before()
    ck ("released the session of tab 1 (replay " & $b.replay[1] & ")") in hostLog
    ck ("released the session of tab 2 (replay " & $b.replay[2] & ")") in hostLog
    ck "released the session of tab 0" notin hostLog

  if started:
    stopHost(host)
  if scratch.len > 0:
    removeDir(scratch)

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
