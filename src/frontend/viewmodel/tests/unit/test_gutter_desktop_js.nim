## test_gutter_desktop_js.nim — the Desktop/Web live gutter's JavaScript
## halves (CTFEAT-M5 review findings 1 and 5), under node.
##
## 1. THE DIFF WORKER'S KERNEL IS THE NIM DIFF'S TWIN. `js_gutter_diff_worker`
##    runs the diff in a Web Worker, in JavaScript; the Nim
##    `computeLineDiffHunks` is what everything else uses. Thousands of random
##    edits (inserts, deletes, replacements, CRLF, trailing-newline changes,
##    rewrites past the Myers bound) must give identical hunks.
## 2. THE CLIENT ANSWERS ASYNCHRONOUSLY, latest baseline generation only.
## 3. THE TIMER, FOR REAL. `GutterTickScheduler` on the real `setTimeout`,
##    driven in Monaco's event order (a content change, then the cursor event
##    it fires right after every keystroke), with a provider that answers on
##    its own timer: after typing stops, the re-diff for the newest version
##    must arrive. Node exits when no timer is pending, so a scheduler that
##    lost its debounce would simply end the run; an `exit` hook turns that
##    into a failure (the vacuity guard), and the scenario's verdict sets the
##    exit code.
##
## JavaScript backend only (`vm-unit-js`).

import std/[jsffi, strutils, unittest]

import ../../viewmodels/gutter_services_vm
import ../../viewmodels/gutter_tick_scheduler
import ../../host/js_gutter_diff_worker

proc jsSetTimeout(cb: proc() {.closure.}; ms: int): int {.importjs: "setTimeout(#, #)".}
proc jsClearTimeout(id: int) {.importjs: "clearTimeout(#)".}
proc jsNowMs(): int64 {.importjs: "BigInt(Date.now())@".}
proc onProcessExit(cb: proc() {.closure.}) {.importjs: "process.on('exit', #)".}
proc setExitCode(code: int) {.importjs: "process.exitCode = #".}

var seed = 2463534242'u32
proc rnd(n: int): int =
  seed = seed xor (seed shl 13)
  seed = seed xor (seed shr 17)
  seed = seed xor (seed shl 5)
  int(seed mod uint32(max(1, n)))

proc randomText(lines: int): seq[string] =
  for i in 0 ..< lines:
    result.add "x" & $rnd(6)

proc mutate(base: seq[string]): seq[string] =
  result = base
  for e in 0 ..< 1 + rnd(8):
    case rnd(4)
    of 0: result.insert("i" & $rnd(6), rnd(result.len + 1))
    of 1:
      if result.len > 0: result.delete(rnd(result.len))
    of 2:
      if result.len > 0: result[rnd(result.len)] = "r" & $rnd(6)
    else:
      let at = rnd(result.len + 1)
      for k in 0 ..< rnd(5): result.insert("b" & $k, at)

proc joined(lines: seq[string]; crlf, trailing: bool): string =
  result = lines.join(if crlf: "\r\n" else: "\n")
  if trailing and lines.len > 0:
    result.add(if crlf: "\r\n" else: "\n")

suite "the diff worker's JavaScript kernel equals the Nim diff":
  test "3000 random edits give identical hunks":
    var compared = 0
    for trial in 1 .. 3000:
      let base = randomText(rnd(60))
      let cur = mutate(base)
      let crlf = rnd(5) == 0
      let baseText = joined(base, crlf, rnd(2) == 0)
      let curText = joined(cur, crlf, rnd(2) == 0)
      let nimHunks = computeLineDiffHunks(splitDocumentLines(baseText),
                                          splitDocumentLines(curText))
      let jsHunks = kernelDiffTexts(cstring(baseText), cstring(curText))
      if nimHunks != jsHunks:
        checkpoint "base=" & baseText.escape & " cur=" & curText.escape
      check nimHunks == jsHunks
      inc compared
    check compared == 3000

  test "past the Myers bound both fall back to the same single hunk":
    var a, b: seq[string]
    for i in 0 ..< 400:
      a.add "a" & $i
      b.add "b" & $i
    let at = a.join("\n")
    let bt = b.join("\n")
    let nimHunks = computeLineDiffHunks(a, b, maxEditDistance = 50)
    check nimHunks.len == 1
    check kernelDiffTexts(cstring(at), cstring(bt), 50) == nimHunks

suite "the diff client (in-thread fallback under node)":
  test "has no Worker here, and says so":
    let c = newGutterDiffClient()
    check not c.offThread

  test "answers later, never synchronously":
    let c = newGutterDiffClient()
    c.setBaseline("e1", 1, "a\nb\n")
    var answered = false
    c.diff("e1", 1, "a\nX\nb\n", true, proc(ans: GutterDiffAnswer) = answered = true)
    check not answered
    check c.pendingCount == 1

# ---------------------------------------------------------------------------
# The real-timer scenario (runs after the suites above, on node's loop).
# ---------------------------------------------------------------------------

var scenarioDone = false
onProcessExit(proc() =
  if not scenarioDone:
    echo "[FAILED] real-timer scenario never finished: no timer was left armed ",
         "for the debounce (the gutter stopped re-diffing)"
    setExitCode(1))

block realTimers:
  const Head = "fn a() {\n    one();\n}\n"
  var buffer = Head
  var requests: seq[VcsDiffRequest] = @[]
  let client = newGutterDiffClient()
  client.setBaseline("ed", 1, Head)
  var vm: GutterServicesVM
  var sched: GutterTickScheduler
  let provider = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
    requests.add req
    # The diff runs asynchronously (the worker's path), on the text as it is
    # when the request goes out.
    client.diff("ed", 1, cstring(req.currentText), true, proc(ans: GutterDiffAnswer) =
      onDone(VcsDiffResponse(filePath: req.filePath,
                             documentVersion: req.documentVersion,
                             kind: vdrHunks, hunks: ans.hunks,
                             baselineRefreshed: true))
      sched.arm())
  vm = createGutterServicesVM(vcsProvider = provider, vcsDebounceMs = 60,
                              lspDebounceMs = 80)
  vm.textSource = proc(): string = buffer
  sched = newGutterTickScheduler(vm,
    proc(cb: proc() {.closure.}; delayMs: int): int = jsSetTimeout(cb, delayMs),
    proc(handle: int) = jsClearTimeout(handle),
    proc(): int64 = jsNowMs())
  vm.openDocument("a.rs", "file:///a.rs", Head, jsNowMs())
  sched.arm()
  # Five keystrokes 20 ms apart, each a content change followed by the cursor
  # event, as Monaco delivers them.
  var typed = 0
  proc typeOne() =
    inc typed
    buffer = Head.replace("one();", "one();\n    k" & $typed & "();")
    let now = jsNowMs()
    vm.applyEditRange(2, 2, 3, now)
    sched.arm()
    vm.setCursorLine(3, now)
    sched.arm()
    if typed < 5:
      discard jsSetTimeout(typeOne, 20)
  discard jsSetTimeout(typeOne, 30)
  # Typing ends after ~110 ms; the 60 ms debounce plus the async diff are
  # well inside 1 s. Then judge.
  discard jsSetTimeout(proc() =
    scenarioDone = true
    let last = if requests.len > 0: requests[^1] else: VcsDiffRequest()
    let ok = typed == 5 and requests.len >= 2 and
             last.documentVersion == vm.vcs.documentVersion and
             "k5();" in last.currentText and
             vm.vcs.syncedVersion == vm.vcs.documentVersion and
             vm.vcs.changeKindAt(3) == vlcAdded and
             vm.textReads <= 3
    echo (if ok: "  [OK] " else: "  [FAILED] "),
         "real setTimeout, Monaco event order: requests=", requests.len,
         " synced=", vm.vcs.syncedVersion, "/", vm.vcs.documentVersion,
         " line3=", vm.vcs.changeKindAt(3), " textReads=", vm.textReads
    if not ok: setExitCode(1)
    sched.dispose()
  , 1000)
