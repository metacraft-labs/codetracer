## viewmodel/host/js_gutter_diff_worker.nim — the Desktop/Web editor gutter's
## git diff, OFF the renderer thread (CTFEAT-M5 / GS-AREQ2: "O(ND) Myers diff
## off-thread").
##
## The native front-ends diff on `VcsGutterWorker`'s thread. The renderer has
## no threads, so it diffs in a Web Worker: one per renderer, created from a
## Blob URL (no bundle file to ship), holding the HEAD lines of every open
## editor (sent once per baseline read, `setBaseline`) and answering each
## `diff` with the hunks. The buffer text it is sent is the editor model's own
## JavaScript string, read when the debounced request goes out — never a Nim
## string, never per keystroke.
##
## THE KERNEL IS JAVASCRIPT, AND IT IS THE NIM DIFF'S TWIN. A worker cannot
## run the Nim-compiled `computeLineDiffHunks` (it shares the bundle's runtime),
## so `GutterDiffKernelJs` spells the same algorithm — git's line split, the
## prefix/suffix trim, Myers with the windowed trace and the same
## `MaxMyersEditDistance` fallback, the same hunk grouping — and
## `tests/unit/test_js_gutter_diff_kernel.nim` holds the two equal on
## thousands of random edits. A change to one is a change to both.
##
## Latest wins: requests for an editor that have not started yet are replaced
## by a newer one, and visible editors are diffed first.
##
## Where there is no `Worker` (node, the headless suites), the same kernel
## runs on a zero-delay timer instead: still asynchronous, not off-thread.
##
## JavaScript backend only.

when not defined(js):
  {.error: "js_gutter_diff_worker.nim is JavaScript-only".}

import std/[jsffi, tables]

import ../viewmodels/vcs_gutter_service

const
  GutterDiffKernelJs* = """
function ctGutterSplitLines(text) {
  if (!text) return [];
  var s = String(text);
  if (s.endsWith('\r\n')) s = s.slice(0, -2);
  else if (s.endsWith('\n')) s = s.slice(0, -1);
  return s.split(/\r\n|\n|\r/);
}
function ctGutterMyers(a, b, maxD) {
  var n = a.length, m = b.length;
  var limit = Math.min(maxD, n + m);
  var offset = limit + 1;
  var v = new Int32Array(2 * limit + 3);
  var trace = [];
  var foundD = -1;
  for (var d = 0; d <= limit; d++) {
    var snap = new Int32Array(2 * d + 1);
    for (var kk = -d; kk <= d; kk++) snap[kk + d] = v[offset + kk];
    trace.push(snap);
    for (var k = -d; k <= d; k += 2) {
      var x;
      if (k === -d || (k !== d && v[offset + k - 1] < v[offset + k + 1])) x = v[offset + k + 1];
      else x = v[offset + k - 1] + 1;
      var y = x - k;
      while (x < n && y < m && a[x] === b[y]) { x++; y++; }
      v[offset + k] = x;
      if (x >= n && y >= m) { foundD = d; break; }
    }
    if (foundD >= 0) break;
  }
  if (foundD < 0) return null;
  var kinds = [], olds = [], news = [];
  var cx = n, cy = m;
  for (var dd = foundD; dd >= 1; dd--) {
    var prev = trace[dd];
    var ck = cx - cy;
    var prevK;
    if (ck === -dd || (ck !== dd && prev[ck - 1 + dd] < prev[ck + 1 + dd])) prevK = ck + 1;
    else prevK = ck - 1;
    var prevX = prev[prevK + dd];
    var prevY = prevX - prevK;
    while (cx > prevX && cy > prevY) { cx--; cy--; kinds.push(0); olds.push(cx); news.push(cy); }
    if (cx === prevX) { cy--; kinds.push(2); olds.push(cx); news.push(cy); }
    else { cx--; kinds.push(1); olds.push(cx); news.push(cy); }
  }
  while (cx > 0 && cy > 0) { cx--; cy--; kinds.push(0); olds.push(cx); news.push(cy); }
  kinds.reverse(); olds.reverse(); news.reverse();
  return { kinds: kinds, olds: olds, news: news };
}
// Hunks as [kind, startLine, endLine, oldStart, oldCount, newStart, newCount],
// kind 1 added, 2 modified, 3 deleted-above, 4 deleted-below.
function ctGutterDiffKernel(base, cur, maxD) {
  var n = base.length, m = cur.length;
  if (n === 0 && m === 0) return [];
  var prefix = 0, minLen = Math.min(n, m);
  while (prefix < minLen && base[prefix] === cur[prefix]) prefix++;
  if (prefix === n && prefix === m) return [];
  var suffix = 0;
  while (suffix < n - prefix && suffix < m - prefix &&
         base[n - 1 - suffix] === cur[m - 1 - suffix]) suffix++;
  var oldMid = n - prefix - suffix, newMid = m - prefix - suffix;
  if (oldMid === 0 && newMid > 0)
    return [[1, prefix + 1, prefix + newMid, prefix, 0, prefix + 1, newMid]];
  if (newMid === 0 && oldMid > 0) {
    if (prefix === 0) return [[3, 1, 1, 1, oldMid, 0, 0]];
    return [[4, prefix, prefix, prefix + 1, oldMid, prefix, 0]];
  }
  var ops = ctGutterMyers(base.slice(prefix, n - suffix), cur.slice(prefix, m - suffix), maxD);
  if (ops === null)
    return [[2, prefix + 1, prefix + newMid, prefix + 1, oldMid, prefix + 1, newMid]];
  var out = [];
  var i = 0, len = ops.kinds.length;
  while (i < len) {
    if (ops.kinds[i] === 0) { i++; continue; }
    var del = 0, ins = 0;
    var firstOld = prefix + ops.olds[i], firstNew = prefix + ops.news[i];
    while (i < len && ops.kinds[i] !== 0) {
      if (ops.kinds[i] === 1) del++; else ins++;
      i++;
    }
    if (del === 0 && ins > 0)
      out.push([1, firstNew + 1, firstNew + ins, firstOld, 0, firstNew + 1, ins]);
    else if (ins === 0 && del > 0) {
      if (firstNew === 0) out.push([3, 1, 1, firstOld + 1, del, 0, 0]);
      else out.push([4, firstNew, firstNew, firstOld + 1, del, firstNew, 0]);
    } else
      out.push([2, firstNew + 1, firstNew + ins, firstOld + 1, del, firstNew + 1, ins]);
  }
  return out;
}
"""
    ## The diff kernel, in JavaScript (see the module header).

  GutterDiffWorkerShimJs = """
var ctBaselines = {};
var ctPending = {};
var ctOrder = [];
var ctScheduled = false;
function ctRunPending() {
  ctScheduled = false;
  while (ctOrder.length > 0) {
    var pick = 0;
    for (var i = 0; i < ctOrder.length; i++) {
      var r = ctPending[ctOrder[i]];
      if (r && r.visible) { pick = i; break; }
    }
    var key = ctOrder.splice(pick, 1)[0];
    var req = ctPending[key];
    delete ctPending[key];
    if (!req) continue;
    var base = ctBaselines[key];
    if (!base || base.gen !== req.gen) {
      postMessage({ id: req.id, missing: true });
      continue;
    }
    try {
      var hunks = ctGutterDiffKernel(base.lines, ctGutterSplitLines(req.text), req.maxD);
      postMessage({ id: req.id, hunks: hunks });
    } catch (e) {
      postMessage({ id: req.id, error: String(e) });
    }
  }
}
onmessage = function(ev) {
  var msg = ev.data || {};
  if (msg.type === 'baseline') {
    ctBaselines[msg.key] = { gen: msg.gen, lines: ctGutterSplitLines(msg.text) };
  } else if (msg.type === 'drop') {
    delete ctBaselines[msg.key];
  } else if (msg.type === 'diff') {
    var old = ctPending[msg.key];
    if (old) postMessage({ id: old.id, superseded: true });
    else ctOrder.push(msg.key);
    ctPending[msg.key] = msg;
    if (!ctScheduled) { ctScheduled = true; setTimeout(ctRunPending, 0); }
  }
};
"""

{.emit: GutterDiffKernelJs.}

type
  GutterDiffAnswer* = object
    ok*: bool
      ## Hunks computed.
    missing*: bool
      ## The worker holds no baseline of that generation (send it again).
    superseded*: bool
      ## A newer request for the same editor replaced this one before it ran.
    error*: string
    hunks*: seq[VcsDiffHunk]

  GutterDiffDone* = proc(answer: GutterDiffAnswer) {.closure.}

  GutterDiffClient* = ref object
    worker: JsObject
      ## The Web Worker, or nil (in-thread fallback).
    nextId: int
    pending: Table[int, GutterDiffDone]
    fallbackBaselines: Table[string, tuple[gen: int; lines: JsObject]]
    offThread*: bool
      ## Whether diffs run in a Web Worker.

proc jsNull(): JsObject {.importjs: "(null)@".}
proc jsIsNil(v: JsObject): bool {.importjs: "(# == null)".}
proc createBlobWorker(src: cstring): JsObject {.importjs: """
  (function(src) {
    try {
      if (typeof Worker === 'undefined' || typeof Blob === 'undefined' ||
          typeof URL === 'undefined' || !URL.createObjectURL) return null;
      var url = URL.createObjectURL(new Blob([src], { type: 'text/javascript' }));
      return new Worker(url);
    } catch (_) { return null; }
  })(#)""".}
proc postJs(w, msg: JsObject) {.importjs: "#.postMessage(#)".}
proc onWorkerMessage(w: JsObject; cb: proc(data: JsObject) {.closure.}) {.importjs:
  "#.onmessage = function(ev) { (#)(ev.data); }".}
proc onWorkerError(w: JsObject; cb: proc() {.closure.}) {.importjs:
  "#.onerror = function() { (#)(); }".}
proc jsSetTimeout0(cb: proc() {.closure.}) {.importjs: "setTimeout(#, 0)".}
proc kernelSplit(text: cstring): JsObject {.importjs: "ctGutterSplitLines(#)".}
proc kernelDiff(base, cur: JsObject; maxD: int): JsObject {.importjs: "ctGutterDiffKernel(#, #, #)".}
proc arrLen(a: JsObject): int {.importjs: "(#.length|0)".}
proc intAt(a: JsObject; i, j: int): int {.importjs: "(#[#][#]|0)".}

proc hunksOf*(arr: JsObject): seq[VcsDiffHunk] =
  ## The kernel's hunk arrays as `VcsDiffHunk`s.
  if jsIsNil(arr): return @[]
  for i in 0 ..< arrLen(arr):
    let kind = case intAt(arr, i, 0)
               of 1: vlcAdded
               of 2: vlcModified
               of 3: vlcDeletedAbove
               of 4: vlcDeletedBelow
               else: vlcNone
    result.add VcsDiffHunk(kind: kind,
                           startLine: intAt(arr, i, 1), endLine: intAt(arr, i, 2),
                           oldStart: intAt(arr, i, 3), oldCount: intAt(arr, i, 4),
                           newStart: intAt(arr, i, 5), newCount: intAt(arr, i, 6))

proc kernelDiffTexts*(baseText, curText: cstring;
                      maxEditDistance = MaxMyersEditDistance): seq[VcsDiffHunk] =
  ## The JavaScript kernel run here, synchronously (the parity suite, and
  ## the fallback where no Worker exists).
  hunksOf(kernelDiff(kernelSplit(baseText), kernelSplit(curText), maxEditDistance))

proc deliver(c: GutterDiffClient; data: JsObject) =
  let id = data["id"].to(int)
  let cb = c.pending.getOrDefault(id, nil)
  c.pending.del(id)
  if cb.isNil: return
  var answer: GutterDiffAnswer
  if not jsIsNil(data["missing"]): answer.missing = true
  elif not jsIsNil(data["superseded"]): answer.superseded = true
  elif not jsIsNil(data["error"]): answer.error = $data["error"].to(cstring)
  else:
    answer.ok = true
    answer.hunks = hunksOf(data["hunks"])
  cb(answer)

proc newGutterDiffClient*(useWorker = true): GutterDiffClient =
  ## A client with its own Web Worker when the platform has one (and
  ## `useWorker`), else the in-thread fallback.
  result = GutterDiffClient(pending: initTable[int, GutterDiffDone]())
  if useWorker:
    result.worker = createBlobWorker(cstring(GutterDiffKernelJs & GutterDiffWorkerShimJs))
  result.offThread = not jsIsNil(result.worker)
  if result.offThread:
    let c = result
    onWorkerMessage(result.worker, proc(data: JsObject) = c.deliver(data))
    onWorkerError(result.worker, proc() =
      # A worker that failed (a script error) answers nothing more: fail every
      # waiting request so its service is not left in flight, and fall back.
      let waiting = c.pending
      c.pending = initTable[int, GutterDiffDone]()
      c.worker = jsNull()
      c.offThread = false
      for _, cb in waiting:
        cb(GutterDiffAnswer(missing: true)))

proc setBaseline*(c: GutterDiffClient; key: string; gen: int; text: cstring) =
  ## Hand the worker the HEAD text of editor `key` (generation `gen`).
  if c.offThread:
    let msg = newJsObject()
    msg["type"] = cstring"baseline"
    msg["key"] = cstring(key)
    msg["gen"] = gen
    msg["text"] = text
    postJs(c.worker, msg)
  else:
    c.fallbackBaselines[key] = (gen, kernelSplit(text))

proc dropBaseline*(c: GutterDiffClient; key: string) =
  if c.offThread:
    let msg = newJsObject()
    msg["type"] = cstring"drop"
    msg["key"] = cstring(key)
    postJs(c.worker, msg)
  else:
    c.fallbackBaselines.del(key)

proc diff*(c: GutterDiffClient; key: string; gen: int; text: cstring;
           visible: bool; onDone: GutterDiffDone;
           maxEditDistance = MaxMyersEditDistance) =
  ## Diff editor `key`'s `text` against its baseline `gen`; `onDone` gets the
  ## answer later (never synchronously).
  inc c.nextId
  let id = c.nextId
  c.pending[id] = onDone
  if c.offThread:
    let msg = newJsObject()
    msg["type"] = cstring"diff"
    msg["key"] = cstring(key)
    msg["gen"] = gen
    msg["id"] = id
    msg["text"] = text
    msg["visible"] = visible
    msg["maxD"] = maxEditDistance
    postJs(c.worker, msg)
    return
  let client = c
  let k = key
  let g = gen
  let t = text
  let maxD = maxEditDistance
  jsSetTimeout0(proc() =
    let cb = client.pending.getOrDefault(id, nil)
    client.pending.del(id)
    if cb.isNil: return
    let base = client.fallbackBaselines.getOrDefault(k, (-1, jsNull()))
    if base.gen != g or jsIsNil(base.lines):
      cb(GutterDiffAnswer(missing: true))
      return
    cb(GutterDiffAnswer(ok: true,
                        hunks: hunksOf(kernelDiff(base.lines, kernelSplit(t), maxD)))))

proc pendingCount*(c: GutterDiffClient): int =
  if c.isNil: 0 else: c.pending.len
