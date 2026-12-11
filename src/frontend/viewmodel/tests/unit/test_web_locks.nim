## `host/web_locks.nim` against a fake `navigator.locks`, and the project store
## taking its writer role over it.
##
## **JS only.** Its subject binds a browser API and is a hard `{.error.}` on
## the C target; the import of `std/asyncjs` below is what routes this suite to
## `vm-unit-js` alone (`ci/lib/test-lane-files.sh`), as it does
## `test_opfs_volume.nim`.
##
## ## What is faked, and what is not
##
## The fake is the browser's lock manager: `navigator.locks.request(name,
## options, callback)` with exclusive locks, `ifAvailable` answered by calling
## back with `null`, `steal` rejecting the previous holder's request with an
## `AbortError`, and a lock held until the promise its callback returned
## settles (https://w3c.github.io/web-locks/#api-lock-manager-request). One
## global stands for one origin's lock manager, and `inContext` says which tab
## the next request comes from, so two tabs are two `WebLocks` instances used
## from two contexts.
##
## Nothing in `web_locks.nim` or the store is replaced.
##
## ## Every assertion is awaited
##
## The grant is a genuine promise, so `drainPlatformCallbacks` cannot deliver
## it; this suite is one `{.async.}` driver whose harness fails the process on
## any failed check and on no checks at all, as `test_opfs_volume.nim`'s does.
## That is also what lets it hold the JS backend to the property the store's
## own suite can check only natively: two tabs that open a project at the same
## moment, with both opens in flight before either has an answer, get one
## writer.

when not defined(js):
  {.error: "test_web_locks.nim drives the browser Web Locks binding and runs " &
           "on the JS backend only; it is registered in vm-unit-js".}

import std/[asyncjs, jsffi]

import ../../platform/outcome
import ../../platform/memory_volume
import ../../platform/project_store
import ../../host/web_locks

# ---------------------------------------------------------------------------
# The harness
# ---------------------------------------------------------------------------

var checksRun = 0
var failures: seq[string] = @[]

proc expect(condition: bool; what: string) =
  inc checksRun
  if not condition:
    failures.add what

proc expectEq[T](actual, wanted: T; what: string) =
  inc checksRun
  if actual != wanted:
    failures.add what & " (got '" & $actual & "', wanted '" & $wanted & "')"

proc reportAndExit() =
  echo ""
  echo "[Suite] host/web_locks.nim against a fake navigator.locks"
  if checksRun == 0:
    echo "  [FAILED] the driver ran no assertions at all"
    quit 1
  for failure in failures:
    echo "  [FAILED] " & failure
  if failures.len > 0:
    echo ""
    echo "web_locks: " & $failures.len & " of " & $checksRun & " check(s) failed"
    quit 1
  echo "  [OK] " & $checksRun & " check(s) against the real module"
  echo ""
  echo "web_locks: 0 failed, " & $checksRun & " check(s)"

# ---------------------------------------------------------------------------
# The fake lock manager
# ---------------------------------------------------------------------------

proc installFakeLocks() =
  {.emit: """
  var state = {held: new Map(), requests: [], context: 'context-a'};
  globalThis.__ctLocks = state;
  globalThis.navigator = globalThis.navigator || {};
  globalThis.navigator.locks = {
    request: function (name, options, callback) {
      var context = state.context;
      options = options || {};
      state.requests.push({context: context, name: String(name),
                           mode: options.mode, ifAvailable: !!options.ifAvailable,
                           steal: !!options.steal});
      return new Promise(function (resolveEnd, rejectEnd) {
        if (String(name).charAt(0) === '-') {
          var reserved = new Error('names starting with - are reserved');
          reserved.name = 'NotSupportedError';
          rejectEnd(reserved);
          return;
        }
        if (options.steal && options.ifAvailable) {
          var both = new Error('steal and ifAvailable together');
          both.name = 'NotSupportedError';
          rejectEnd(both);
          return;
        }
        var current = state.held.get(name);
        if (current && !options.steal) {
          if (options.ifAvailable) {
            Promise.resolve().then(function () { return callback(null); })
              .then(resolveEnd, rejectEnd);
            return;
          }
          var queued = new Error('this fake does not queue requests');
          queued.name = 'NotSupportedError';
          rejectEnd(queued);
          return;
        }
        if (current) {
          state.held.delete(name);
          var stolen = new Error('the lock was stolen');
          stolen.name = 'AbortError';
          current.end(stolen);
        }
        var entry = {context: context, end: rejectEnd};
        state.held.set(name, entry);
        Promise.resolve().then(function () {
          return callback({name: name, mode: 'exclusive'});
        }).then(function (value) {
          if (state.held.get(name) === entry) { state.held.delete(name); }
          resolveEnd(value);
        }, function (error) {
          if (state.held.get(name) === entry) { state.held.delete(name); }
          rejectEnd(error);
        });
      });
    }
  };
  """.}

proc uninstallFakeLocks() =
  {.emit: """
  if (globalThis.navigator) { delete globalThis.navigator.locks; }
  delete globalThis.__ctLocks;
  """.}

proc inContext(context: string) =
  ## The tab the next `navigator.locks.request` comes from.
  let c = context.cstring
  {.emit: "globalThis.__ctLocks.context = String(`c`);".}

proc holderOf(name: string): string =
  ## Read the fake's state directly, so an assertion about who holds a lock
  ## does not go back through the module under test.
  let n = name.cstring
  var holder: cstring = ""
  {.emit: """
  var entry = globalThis.__ctLocks.held.get(String(`n`));
  `holder` = entry ? String(entry.context) : '';
  """.}
  $holder

proc lastRequest(): string =
  ## `<context> <mode> ifAvailable=<bool> steal=<bool>`.
  var text: cstring = ""
  {.emit: """
  var requests = globalThis.__ctLocks.requests;
  var r = requests[requests.length - 1];
  `text` = r ? (r.context + ' ' + r.mode + ' ifAvailable=' + r.ifAvailable +
                ' steal=' + r.steal) : '';
  """.}
  $text

proc settleTurns(): Future[void] =
  ## Let the fake's microtasks — a steal's `AbortError`, a release's end —
  ## reach the module before the next assertion.
  newPromise(proc(resolve: proc()) =
    {.emit: "setTimeout(`resolve`, 0);".})

# ---------------------------------------------------------------------------
# The driver
# ---------------------------------------------------------------------------

proc drive() {.async.} =
  let name = projectLockName("p1")

  # --- detection ----------------------------------------------------------
  uninstallFakeLocks()
  let absent = newBrowserWebLocks()
  expect(not absent.available,
    "with no navigator.locks, Web Locks report unavailable")
  let memoryOnly = newMemoryVolume()
  let plain = await openStore(memoryOnly.asVolume, "tab-x", true, true, 0,
                              absent)
  expect(plain.ok and not plain.value.usesWebLocks,
    "a store given no Web Locks takes the writer role under its mutex")

  installFakeLocks()
  let tabLocksA = newBrowserWebLocks()
  let tabLocksB = newBrowserWebLocks()
  expect(tabLocksA.available,
    "with navigator.locks present, Web Locks report available")

  # --- the binding ----------------------------------------------------------
  inContext("context-a")
  let grantedA = await tabLocksA.request(name, false)
  expect(grantedA.ok and grantedA.value, "a free lock is granted")
  expectEq(lastRequest(), "context-a exclusive ifAvailable=true steal=false",
    "an open asks for the lock exclusive and ifAvailable")
  expectEq(holderOf(name), "context-a", "the granted lock is held")

  inContext("context-b")
  let refusedB = await tabLocksB.request(name, false)
  expect(refusedB.ok and not refusedB.value,
    "a lock another tab holds is refused at once, not waited for")
  discard await tabLocksB.release(name)
  expectEq(holderOf(name), "context-a",
    "a tab that was refused releases nothing")

  let stolen = await tabLocksB.request(name, true)
  expect(stolen.ok and stolen.value, "a steal is granted")
  expectEq(lastRequest(), "context-b exclusive ifAvailable=false steal=true",
    "a takeover asks for the lock with steal")
  await settleTurns()
  expectEq(holderOf(name), "context-b", "the stealer holds the lock")

  inContext("context-a")
  discard await tabLocksA.release(name)
  await settleTurns()
  expectEq(holderOf(name), "context-b",
    "the tab the lock was stolen from cannot release the stealer's lock")

  inContext("context-b")
  let again = await tabLocksB.request(name, true)
  expect(again.ok and again.value,
    "a tab can steal the lock it already holds")
  await settleTurns()
  expectEq(holderOf(name), "context-b",
    "stealing from itself leaves the tab holding the lock")
  discard await tabLocksB.release(name)
  await settleTurns()
  expectEq(holderOf(name), "",
    "release gives the lock back after a self-steal too")

  let reserved = await tabLocksB.request("-reserved", false)
  expect(not reserved.ok, "a request the browser rejects is a failure")
  expectEq(reserved.error.kind, pkNotSupported,
    "the rejection's DOMException name is translated")

  # --- the store over it: two tabs open one project at the same moment ----
  let memory = newMemoryVolume()
  inContext("context-a")
  let openedA = await openStore(memory.asVolume, "tab-a", true, true, 0,
                                tabLocksA)
  let openedB = await openStore(memory.asVolume, "tab-b", true, true, 0,
                                tabLocksB)
  expect(openedA.ok and openedB.ok, "both tabs open the store")
  let tabA = openedA.value
  let tabB = openedB.value
  tabA.acknowledgeDurability()
  tabB.acknowledgeDurability()
  expect(tabA.usesWebLocks and tabB.usesWebLocks,
    "a store given Web Locks takes the writer role under them")
  discard await memory.asVolume.createDir(workingTreeRoot("p1"))

  # Both opens are issued before either has been answered.
  inContext("context-a")
  let openingA = tabA.openProject("p1", 1)
  inContext("context-b")
  let openingB = tabB.openProject("p1", 1)
  let a = await openingA
  let b = await openingB
  expect(a.ok and b.ok, "both opens answer")
  expectEq(a.value.role, wrOwner, "the tab granted the lock is the writer")
  expectEq(b.value.role, wrReadOnly,
    "the tab refused the lock is read-only, at open")
  expectEq(tabB.writerRole("p1"), wrReadOnly,
    "the read-only tab does not believe it is the writer")
  expectEq(holderOf(name), "context-a", "the writer holds the project's lock")
  let written = await tabA.writeProjectText("p1", "main.nr", "from a")
  expect(written.ok, "the writer's write lands")
  let refused = await tabB.writeProjectText("p1", "main.nr", "from b")
  expectEq(refused.error.kind, pkAccessDenied,
    "the read-only tab's write is refused as read-only")

  # --- takeover across tabs -------------------------------------------------
  inContext("context-b")
  let taken = await tabB.takeOverProject("p1", 2)
  expect(taken.ok and taken.value.role == wrOwner, "the takeover succeeds")
  expectEq(taken.value.lock.generation, 2, "the takeover bumps the generation")
  await settleTurns()
  expectEq(holderOf(name), "context-b", "the taker holds the lock")
  inContext("context-a")
  let stale = await tabA.writeProjectText("p1", "main.nr", "stale")
  expectEq(stale.error.kind, pkConflict,
    "the previous writer's next write is refused")
  await settleTurns()
  expectEq(holderOf(name), "context-b",
    "the refused tab's giving back did not release the taker's lock")
  inContext("context-b")
  let released = await tabB.releaseProject("p1")
  expect(released.ok, "the writer releases the project")
  await settleTurns()
  expectEq(holderOf(name), "", "releasing the project gives its lock back")

  uninstallFakeLocks()

proc main() {.async.} =
  try:
    await drive()
  except CatchableError as error:
    failures.add "the driver raised: " & error.msg
  except Exception as error:
    failures.add "the driver raised: " & error.msg
  reportAndExit()

discard main()
