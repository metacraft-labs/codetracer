## ui/collab_bridge.nim — Bidirectional cross-surface collaboration bridge
## connecting a live `SessionViewModel` (Desktop Electron & Web Chromium) to
## the `ct host` WebSocket room hub (`ws_client.nim`).

when defined(js):
  import std/[jsffi, json, options, sets, strutils]

  import isonim/core/[signals, owner, computation]
  import ../viewmodel/session_vm
  import ../viewmodel/store/[replay_data_store, types as store_types]
  import ../viewmodel/sdk/breakpoints
  import ../viewmodel/viewmodels/[state_vm, calltrace_vm]
  import ../viewmodel/collab/transport/ws_client
  import ../types

  var activeBridgeDispose: proc() = nil
  var activeCollabApi: JsObject = jsNull
  var activeBridgeVM: SessionViewModel = nil
  var activeBridgeData: Data = nil

  proc jsNullish(v: JsObject): bool {.importjs: "((#) == null)".}

  proc basenameOf(p: string): string =
    let norm = p.replace('\\', '/')
    let idx = norm.rfind('/')
    if idx >= 0 and idx + 1 < norm.len: norm[idx + 1 .. ^1]
    else: norm

  proc resolveTracePath(store: ReplayDataStore; data: Data; remotePath: string): string =
    if remotePath.len == 0:
      return ""
    if not store.isNil:
      let stopPath = store.stop.val.path
      if stopPath.len > 0 and (stopPath == remotePath or basenameOf(stopPath) == basenameOf(remotePath)):
        return stopPath
      let dbgPath = store.debugger.val.location.file
      if dbgPath.len > 0 and (dbgPath == remotePath or basenameOf(dbgPath) == basenameOf(remotePath)):
        return dbgPath
      for row in store.pointList.rows.val:
        if row.path.len > 0 and (row.path == remotePath or basenameOf(row.path) == basenameOf(remotePath)):
          return row.path
    if not data.isNil and not data.ui.isNil and not data.ui.editors.isNil:
      # Check open editor keys for an exact or basename match.
      proc findEditorKey(editors: JsObject; target, base: cstring): cstring {.importjs: """
        (function(ed, target, base) {
          if (!ed || typeof ed !== "object") return "";
          const keys = Object.keys(ed);
          for (const k of keys) {
            if (k === target) return k;
          }
          for (const k of keys) {
            const norm = k.replace(/\\/g, "/");
            const b = norm.split("/").pop();
            if (b && b === base) return k;
          }
          return "";
        })(#, #, #)
      """.}
      let matched = $findEditorKey(cast[JsObject](data.ui.editors), remotePath.cstring, basenameOf(remotePath).cstring)
      if matched.len > 0:
        return matched
    remotePath

  proc toggleEditorTracepointJs(data: Data; path: cstring; line: int) {.importjs: """
    (function(data, path, line) {
      try {
        if (!data || !data.ui || !data.ui.editors) return;
        const ed = data.ui.editors[path];
        if (ed && typeof ed.toggleTrace === "function") {
          ed.toggleTrace(path, line);
        }
      } catch (_err) {}
    })(#, #, #)
  """.}

  proc ensureCollabClientInstalled*(): JsObject =
    if not jsNullish(activeCollabApi):
      return activeCollabApi
    let handlers = js{
      isReady: proc(): bool =
        not activeBridgeVM.isNil and not activeBridgeVM.store.isNil and
          (activeBridgeVM.store.stop.val.line > 0 or activeBridgeVM.store.debugger.val.rrTicks > 0'u64),
      getTracePath: proc(): cstring =
        if not activeBridgeData.isNil and not activeBridgeData.startOptions.folder.isNil and
           ($activeBridgeData.startOptions.folder).len > 0:
          return activeBridgeData.startOptions.folder
        if not activeBridgeVM.isNil and not activeBridgeVM.store.isNil:
          return activeBridgeVM.store.stop.val.path.cstring
        cstring"",
      getCurrentPosition: proc(): JsObject =
        if activeBridgeVM.isNil or activeBridgeVM.store.isNil:
          return jsNull
        let st = activeBridgeVM.store.stop.val
        let dbg = activeBridgeVM.store.debugger.val
        let file = if st.path.len > 0: st.path else: dbg.location.file
        let line = if st.line > 0: st.line else: dbg.location.line
        js{
          tick: int(dbg.rrTicks),
          rrTicks: int(dbg.rrTicks),
          file: file.cstring,
          line: line,
          frameId: 0,
          function: st.functionName.cstring
        },
      applyPosition: proc(pos: JsObject) =
        if activeBridgeVM.isNil or activeBridgeVM.store.isNil or jsNullish(pos):
          return
        var tick = 0'i64
        if not jsNullish(pos[cstring"rrTicks"]):
          tick = pos[cstring"rrTicks"].to(int).int64
        elif not jsNullish(pos[cstring"tick"]):
          tick = pos[cstring"tick"].to(int).int64
        let curTick = activeBridgeVM.store.debugger.val.rrTicks.int64
        if tick == curTick and tick > 0:
          return
        activeBridgeVM.store.requestHistoricalNavigation(
          "ct/goto-ticks",
          %*{"ticks": tick}
        ),
      applyBreakpoint: proc(file: cstring; line: int; present: bool; condition: cstring) =
        if activeBridgeVM.isNil or activeBridgeVM.store.isNil or line <= 0:
          return
        let resolved = resolveTracePath(activeBridgeVM.store, activeBridgeData, $file)
        if resolved.len == 0:
          return
        let existing = activeBridgeVM.store.breakpointAt(resolved, line)
        if present:
          if existing.isNone:
            activeBridgeVM.store.toggleBreakpoint(resolved, line)
          if ($condition).len > 0:
            discard activeBridgeVM.store.setBreakpointCondition(resolved, line, 0, $condition)
        else:
          if existing.isSome:
            discard activeBridgeVM.store.deleteBreakpoint(resolved, line),
      applyTracepoint: proc(file: cstring; line: int; present: bool) =
        if activeBridgeVM.isNil or activeBridgeVM.store.isNil or line <= 0:
          return
        let resolved = resolveTracePath(activeBridgeVM.store, activeBridgeData, $file)
        if resolved.len == 0:
          return
        var hasTp = false
        for r in activeBridgeVM.store.pointList.rows.val:
          if r.kind != PointKindBreakpoint and r.line == line and
             (r.path == resolved or basenameOf(r.path) == basenameOf(resolved)):
            hasTp = true
            break
        if present != hasTp:
          toggleEditorTracepointJs(activeBridgeData, resolved.cstring, line),
      applyWatch: proc(expr: cstring; present: bool) =
        if activeBridgeVM.isNil or activeBridgeVM.stateVM.isNil:
          return
        let text = ($expr).strip()
        if text.len == 0:
          return
        let current = activeBridgeVM.stateVM.watchExpressions.val
        let hasIt = text in current
        if present and not hasIt:
          activeBridgeVM.stateVM.addWatch(text)
        elif (not present) and hasIt:
          activeBridgeVM.stateVM.removeWatch(text),
      applyCalltrace: proc(payload: JsObject) =
        if activeBridgeVM.isNil or activeBridgeVM.calltraceVM.isNil or jsNullish(payload):
          return
        if not jsNullish(payload[cstring"nodeId"]):
          let nid = $payload[cstring"nodeId"].to(cstring)
          try:
            let idx = parseBiggestInt(nid).int64
            activeBridgeVM.calltraceVM.selectedEntry.val = some(idx)
          except ValueError:
            discard
    }
    activeCollabApi = installWebCollabClient(handlers)
    activeCollabApi

  proc openCollabPopover*() =
    let api = ensureCollabClientInstalled()
    if not jsNullish(api):
      discard api.openPopover()

  proc maybeAutoJoinFromStartOptions*(data: Data) =
    if data.isNil:
      return
    activeBridgeData = data
    let api = ensureCollabClientInstalled()
    if jsNullish(api):
      return
    if not data.startOptions.collabJoinUrl.isNil and ($data.startOptions.collabJoinUrl).len > 0:
      let st = api.getState()
      let already = (not jsNullish(st)) and (st[cstring"connected"].to(bool) or st[cstring"connecting"].to(bool))
      if not already:
        let name =
          if not data.startOptions.collabDisplayName.isNil and ($data.startOptions.collabDisplayName).len > 0:
            data.startOptions.collabDisplayName
          elif not jsNullish(st) and not jsNullish(st[cstring"displayName"]) and ($st[cstring"displayName"].to(cstring)).len > 0:
            st[cstring"displayName"].to(cstring)
          else:
            cstring"Desktop"
        discard api.connect(data.startOptions.collabJoinUrl, js{ displayName: name })

  proc attachCollabBridge*(sessionVM: SessionViewModel; data: Data) =
    if not activeBridgeDispose.isNil:
      activeBridgeDispose()
      activeBridgeDispose = nil
    activeBridgeVM = sessionVM
    activeBridgeData = data
    let api = ensureCollabClientInstalled()
    if sessionVM.isNil or sessionVM.store.isNil or jsNullish(api):
      return

    let store = sessionVM.store
    let stateVM = sessionVM.stateVM
    let calltraceVM = sessionVM.calltraceVM

    var prevTick: uint64 = high(uint64)
    var prevFile = ""
    var prevLine = -1
    var prevBps = initHashSet[string]()
    var prevTps = initHashSet[string]()
    var prevWatches = initHashSet[string]()
    var bpPrimed = false
    var watchPrimed = false
    var prevSelectedCall = ""
    var callPrimed = false
    var readyNotified = false

    proc pointKey(path: string; line: int): string =
      path & ":" & $line

    proc splitPointKey(k: string): tuple[path: string, line: int] =
      let idx = k.rfind(':')
      if idx > 0 and idx + 1 < k.len:
        try:
          return (k[0 ..< idx], parseInt(k[idx + 1 .. ^1]))
        except ValueError:
          discard
      ("", 0)

    createRoot(proc(dispose: proc()) =
      activeBridgeDispose = dispose
      # 1. Execution position (step over/in/out, reverse, continue, seek, jump)
      createEffect(proc() =
        let dbg = store.debugger.val
        let st = store.stop.val
        let file = if st.path.len > 0: st.path else: dbg.location.file
        let line = if st.line > 0: st.line else: dbg.location.line
        let tick = dbg.rrTicks
        if line <= 0 and tick == 0'u64:
          return
        if not readyNotified:
          readyNotified = true
          discard api.onSessionReady()
        if tick == prevTick and file == prevFile and line == prevLine:
          return
        let wasInitial = prevLine < 0
        prevTick = tick
        prevFile = file
        prevLine = line
        if wasInitial:
          return
        discard api.emitOp(cstring"position", js{
          tick: int(tick),
          rrTicks: int(tick),
          file: file.cstring,
          line: line,
          frameId: 0,
          function: st.functionName.cstring
        })
      )

      # 2. Shared breakpoints & tracepoints
      createEffect(proc() =
        let rows = store.pointList.rows.val
        var curBps = initHashSet[string]()
        var curTps = initHashSet[string]()
        for r in rows:
          if r.line <= 0 or r.path.len == 0:
            continue
          let k = pointKey(r.path, r.line)
          if r.kind == PointKindBreakpoint:
            curBps.incl k
          else:
            curTps.incl k
        if not bpPrimed:
          bpPrimed = true
          prevBps = curBps
          prevTps = curTps
          return
        for k in curBps:
          if k notin prevBps:
            let (p, l) = splitPointKey(k)
            discard api.emitOp(cstring"breakpoint_set", js{
              file: p.cstring, line: l, enabled: true, condition: cstring""
            })
        for k in prevBps:
          if k notin curBps:
            let (p, l) = splitPointKey(k)
            discard api.emitOp(cstring"breakpoint_remove", js{
              file: p.cstring, line: l
            })
        for k in curTps:
          if k notin prevTps:
            let (p, l) = splitPointKey(k)
            discard api.emitOp(cstring"tracepoint_set", js{
              file: p.cstring, line: l
            })
        for k in prevTps:
          if k notin curTps:
            let (p, l) = splitPointKey(k)
            discard api.emitOp(cstring"tracepoint_remove", js{
              file: p.cstring, line: l
            })
        prevBps = curBps
        prevTps = curTps
      )

      # 3. Shared watch expressions
      if not stateVM.isNil:
        createEffect(proc() =
          let exprs = stateVM.watchExpressions.val
          var cur = initHashSet[string]()
          for e in exprs:
            let s = e.strip()
            if s.len > 0:
              cur.incl s
          if not watchPrimed:
            watchPrimed = true
            prevWatches = cur
            return
          for e in cur:
            if e notin prevWatches:
              discard api.emitOp(cstring"watch_add", js{ expression: e.cstring })
          for e in prevWatches:
            if e notin cur:
              discard api.emitOp(cstring"watch_remove", js{ expression: e.cstring })
          prevWatches = cur
        )

      # 4. Shared calltrace selection
      if not calltraceVM.isNil:
        createEffect(proc() =
          let sel = calltraceVM.selectedEntry.val
          let key = if sel.isSome: $sel.get else: ""
          if not callPrimed:
            callPrimed = true
            prevSelectedCall = key
            return
          if key != prevSelectedCall and key.len > 0:
            prevSelectedCall = key
            discard api.emitOp(cstring"calltrace_select", js{
              nodeId: key.cstring,
              tick: int(store.debugger.val.rrTicks)
            })
        )
    )
    maybeAutoJoinFromStartOptions(data)
