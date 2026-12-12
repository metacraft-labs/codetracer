## sync/mirror_session.nim
##
## `MirrorSession` — the mirror half: a `SessionViewModel` whose signals are
## written by a primary somewhere else (`sync_host`), over a `SyncChannel`.
##
## A mirror's panel ViewModels are the same ViewModels a primary has, built by
## the same `initializePanelViewModels`, so the views a webview or a page
## renders are unchanged; only where their data comes from differs. Two things
## keep the mirror from acting on its own:
##
## - its backend is INERT: every request it would send stays pending forever.
##   A panel ViewModel's effect may still ask (they ask when the position
##   changes), but nothing answers, so nothing it does locally overwrites the
##   loading state, the rows or the errors the primary's batches carry;
## - its runtime role is a collaborator's (`vrrCollaborator`), the role the
##   ViewModels already read as "render, do not issue backend commands".
##
## Actions go the other way: `relay` sends a ViewModel action to the primary,
## which runs it, and the outcome arrives as the primary's next batch. The
## measured viewport is one such action (`setViewport`).
##
## Works on both the C and JS backends.

import std/json

import isonim/core/[async_compat, owner]
import isonim/viewmodel  # `StopLoader.dispose`

import ../backend/backend_service
import ../collab/runtime_role
import ../collab/[codec, session_core, types as collab_types]
import ../session_vm
from ../sdk/stop_loader import StopLoader, createStopLoader, follow,
  MirrorLoadedPanes
import ../viewmodels/[debug_controls_vm, action_sink, calltrace_vm, state_vm,
                      event_log_vm, terminal_output_vm, scratchpad_vm,
                      trace_log_vm, flow_vm, point_list_vm,
                      filesystem_vm, origin_chain_vm]
import action_relay, sync_subscriber, transport

when defined(js):
  import std/asyncjs

type
  MirrorSession* = ref object
    session*: SessionViewModel
      ## The mirrored ViewModels a view renders.
    subscriber*: SyncSubscriber
    channel*: SyncChannel
    following*: string
      ## The primary session mirrored; "" before the host names one.
    unknownSession*: string
      ## The last session the host said it does not have.
    viewports: JsonNode
      ## The last viewport this mirror reported for each pane, by pane name
      ## (the `args` of a `viewport` / `set` action): sent again to every
      ## primary the mirror starts to follow (`switchTo`).
    unsentViewOps: seq[ViewOpEnvelope]
      ## View operations made in this mirror's panes before it followed any
      ## session — a `ct host` page is usable before the server's session
      ## exists, which is made at the replay's first stop. Sent to the first
      ## session it follows (`switchTo`), after its subscription: the snapshot
      ## answering that subscription replaces this mirror's document, and these
      ## are what the session's next batch brings back (codetracer-pm
      ## issues/2026-10-22-a-watch-typed-in-the-browser-never-produces-a-row.md).
    unsentBreakpoints: JsonNode
      ## The breakpoint sets changed on this mirror before it followed any
      ## session, by file (the `args` of a `breakpoints` / `set` action, the
      ## latest per file): a `ct host` page shows the trace, and accepts a
      ## gutter click, before the replay's first stop creates the server's
      ## session. Sent to the first session it follows (`switchTo`), after its
      ## subscription, whose snapshot would otherwise replace them.
    directLoads*: StopLoader
      ## The loader of the panes this mirror keeps itself, over its own
      ## connection (`useDirectBackend`); nil until a host gives it one.
    disposeRoot: proc()

proc inertBackend*(): BackendService =
  ## A backend that never answers and emits nothing: what a mirror's
  ## ViewModels talk to. A request that never settles leaves the state the
  ## primary published in place, where an immediate failure would overwrite
  ## it with a local error.
  BackendService(
    sendProc: proc(command: string; args: JsonNode): BackendFuture[JsonNode] =
      when defined(js):
        newPromise(proc(resolve: proc(response: JsonNode)) = discard)
      else:
        newFuture[JsonNode]("mirror inert backend"),
    onEventProc: proc(handler: EventHandler) = discard,
    disconnectProc: proc() = discard)

proc switchTo*(m: MirrorSession; sessionId: string) =
  ## Follow the primary session `sessionId`: ask for its snapshot, and apply
  ## its batches from then on. Messages about the session left are refused
  ## from this moment, so a late batch cannot show it again.
  ##
  ## THE PANES THE MIRROR MEASURED ARE REPORTED AGAIN, to the session it now
  ## follows. A pane reports its size when it is mounted and when it is
  ## resized or scrolled (Viewport-Driven-Loading V3), not when the primary
  ## changes: a report sent before this primary was hosted was dropped by the
  ## host (a `ct host` page measures its panes before the replay's first stop
  ## creates its session), and one sent to the session left was that
  ## session's. Without its viewport the primary's pane is unmeasured and
  ## loads nothing, so the mirror would show an empty pane until the user
  ## happened to resize it.
  m.following = sessionId
  m.subscriber.follow(sessionId)
  m.channel.send(%*{"type": "subscribe", "session": sessionId})
  if not m.viewports.isNil:
    for _, args in m.viewports.pairs:
      m.channel.send(serializeAction("viewport", "set", args, sessionId))
  for op in m.unsentViewOps:
    m.channel.send(serializeAction("collab", "viewop", op.toJson, sessionId))
  m.unsentViewOps = @[]
  if not m.unsentBreakpoints.isNil:
    for _, args in m.unsentBreakpoints.pairs:
      m.channel.send(serializeAction("breakpoints", "set", args, sessionId))
    m.unsentBreakpoints = nil

proc onHostMessage(m: MirrorSession; msg: JsonNode) =
  if msg.isNil or msg.kind != JObject:
    return
  case msg{"type"}.getStr("")
  of "activate":
    let id = msg{"session"}.getStr("")
    if id.len > 0 and id != m.following:
      m.switchTo(id)
  of "session-unknown":
    m.unknownSession = msg{"session"}.getStr("")
  of "signal-batch", "signal-snapshot":
    let wasInStep = m.subscriber.inStep
    discard m.subscriber.onMessage(msg)
    # A lost revision: the mirror is out of step, and a new snapshot is the
    # only way back. Asked once per loss, not once per later batch.
    if wasInStep and not m.subscriber.inStep:
      m.channel.send(%*{"type": "subscribe", "session": m.following})
  else:
    discard

proc relay*(m: MirrorSession; vm, action: string;
            args: JsonNode = newJObject())

type
  RelayFilter* = proc(vm, action: string): bool {.closure.}
    ## Whether the mirror relays `vm`.`action` to the primary (`true`) or
    ## leaves it to its own ViewModel (`false`).

proc relayActions(m: MirrorSession; relays: RelayFilter) =
  ## Hand the panel ViewModels' user actions that `relays` accepts (every
  ## one when it is nil) to the primary (`viewmodels/action_sink`): the views
  ## call the ViewModels as anywhere, and those actions run where the session
  ## is.
  let sink: ActionSink = proc(vm, action: string; args: JsonNode): bool =
    if not relays.isNil and not relays(vm, action):
      return false
    m.relay(vm, action, args)
    true
  let s = m.session
  if not s.calltraceVM.isNil: s.calltraceVM.actionSink = sink
  if not s.stateVM.isNil: s.stateVM.actionSink = sink
  if not s.eventLogVM.isNil: s.eventLogVM.actionSink = sink
  if not s.terminalOutputVM.isNil: s.terminalOutputVM.actionSink = sink
  if not s.scratchpadVM.isNil: s.scratchpadVM.actionSink = sink
  if not s.traceLogVM.isNil: s.traceLogVM.actionSink = sink
  if not s.flowVM.isNil: s.flowVM.actionSink = sink
  if not s.pointListVM.isNil: s.pointListVM.actionSink = sink
  if not s.fileTreeVM.isNil: s.fileTreeVM.actionSink = sink
  if not s.requestPanelVM.isNil: s.requestPanelVM.actionSink = sink
  if not s.originChainVM.isNil: s.originChainVM.actionSink = sink
  # The breakpoints are the store's, not a panel's (`sdk/breakpoints`).
  if not s.store.isNil: s.store.actionSink = sink

proc createMirrorSession*(
    channel: SyncChannel;
    debugCommandsFor: proc(session: SessionViewModel): DebugCommands = nil;
    relayActions = false;
    relays: RelayFilter = nil;
    localOwners: openArray[string] = [];
    originChain = false
): MirrorSession =
  ## A mirror over `channel`. It follows the session the host activates, or
  ## the one `switchTo` names.
  ##
  ## `originChain`: the mirror shows the primary's Origin Chain (its side
  ## panel, the chain asked for last) — a VS Code State panel, whose host
  ## asks for the chain (`vscode_host.showValueOrigin`). Off for a mirror
  ## whose own page builds and asks for its chain (`ct host`).
  ##
  ## `debugCommandsFor` gives the toolbar the host's own commands, for a host
  ## that drives the replay itself while another process owns the session
  ## (the page under `ct host`). It is called before the panel ViewModels are
  ## built, because `DebugControlsVM` takes its commands when it is created
  ## and the synced-signal registry walks the ViewModels that exist then.
  ## Without it the toolbar has the defaults over the inert backend, and
  ## its steps go nowhere.
  ##
  ## `relayActions`: the panels' user actions run on the primary
  ## (Shared-DOM-Front-Ends D6) — a VS Code webview, and a `ct host` page
  ## (`createHostedPageMirror`). Off for a mirror that only shows a session.
  ## `relays` narrows them to the actions it accepts; nil relays every one.
  ##
  ## `localOwners`: the ViewModels, by key prefix, whose state this side
  ## produces and the primary's snapshots and batches must not replace
  ## (`sync_subscriber.ownedLocally`; `HostedPageOwnedSignals`).
  let m = MirrorSession(channel: channel, viewports: newJObject())
  createRoot proc(dispose: proc()) =
    m.disposeRoot = dispose
    m.session = createSessionVM(inertBackend(), vrrCollaborator)
    if not debugCommandsFor.isNil:
      m.session.debugCommands = debugCommandsFor(m.session)
    m.session.initializePanelViewModels()
    if originChain:
      m.session.attachOriginChainVM(createOriginChainVM(m.session.store))
    if relayActions:
      m.relayActions(relays)
  m.subscriber = createSyncSubscriber(m.session, localOwners)
  channel.setHandler(proc(msg: JsonNode) = m.onHostMessage(msg))
  # THE VIEW STATE IS THE PRIMARY'S. A tab chosen, a row expanded or a watch
  # added in a mirror's pane goes through the session's collaboration core
  # (`dispatchLocalViewOp`), which applies it locally at once; publishing it
  # here sends it on to the primary (`action_relay`'s `collab` arm), whose
  # next batch confirms it for every mirror. Without it the primary's next
  # batch would undo the user's click.
  let core = m.session.collabCore
  if not core.isNil:
    core.collaborationEnabled = true
    core.publishLocalViewOp = proc(op: ViewOpEnvelope): bool =
      if m.following.len == 0:
        # Held for the first session followed (`unsentViewOps`), not dropped.
        m.unsentViewOps.add op
        return true
      m.channel.send(serializeAction("collab", "viewop", op.toJson,
                                     m.following))
      true
  # Ask which session to follow: the host's `activate` at attach may have
  # been sent before this mirror existed to hear it.
  channel.send(%*{"type": "hello"})
  m

proc hostedPageRelays*(vm, action: string): bool =
  ## The actions a `ct host` page relays to the server's session
  ## (`createHostedPageMirror`): the panes' viewports, the call trace's
  ## actions, the state pane's value-history toggle and "load more", the
  ## breakpoints, and the request panel's count poll, selection, filters and
  ## detail tab.
  ## The call trace's ViewModel takes no callback from the page, so all its
  ## actions run the same on either side. The request panel's window is
  ## loaded by the server's session, from the viewport the page relays, so
  ## its filters and selection must be the server's too: a filter set on the
  ## page alone would filter rows the page does not load. Its row activation
  ## (`jumpToHandler`) stays on the page, which installs the hook that opens
  ## a request recorded in another container (`openExternalTrace`).
  ##
  ## THE VALUE HISTORY IS LOADED BY THE SERVER'S SESSION. A row's history is
  ## the answer to `ct/load-history`, which the page's ViewModel would send
  ## through this mirror's inert backend, where it waits forever; and the
  ## history is the server's (`StateVM.valueHistory` is backend-authoritative),
  ## so a history the page loaded itself would be replaced by the server's on
  ## its next batch. Relayed, the toggle opens the row on the server's
  ## session, whose loader (`debugger_session.markReady`) asks its replay,
  ## and the open row and its history come back in the next batch. A history
  ## row's jump (`jumpToHistoryEntry`) stays on the page, which navigates
  ## over its own connection (`ReplayDataStore.navigationBackend`).
  ##
  ## A COLLECTION'S "LOAD MORE" IS THE SERVER'S for the same reason: the
  ## locals are the server's session's (the page's own decoders stand down,
  ## `claimLocalsLoading`), so the next elements (`ct/load-value-elements`)
  ## are asked and appended there, and reach the page with the locals.
  ##
  ## THE BREAKPOINTS ARE THE SERVER'S. A change planned on the page (the
  ## editor's gutter and menus, `sdk/breakpoints`) is the store's
  ## `breakpoints` / `set`: the server's session sends the file's set over
  ## its connection to the replay — the replay the page's Continue runs —
  ## and holds the rows the engine verified, which reach the page with its
  ## batches and outlive a reload of the page, as the replay's breakpoints
  ## do. Sent through the mirror's inert backend, the request never left
  ## the page and Continue ran past the breakpoint the gutter showed.
  ##
  ## THE REQUEST PANEL'S COUNT IS ASKED BY THE SERVER'S SESSION. The page's
  ## poll timer (`ui/request_panel.pollRequestSpans`) polls its store, a
  ## mirror's, whose backend is inert: a completed recording's count
  ## (`recordedTotal`, the panel's count and its auto-reveal) was never
  ## answered, and the server's session never asked. The store hands the
  ## poll on (`requestSpans` / `poll`); the server's session asks over its
  ## connection, keeps asking while the recorder still writes the container,
  ## and the count reaches the page with its batches.
  vm == "viewport" or vm == "calltrace" or vm == "breakpoints" or
    (vm == "requestSpans" and action == "poll") or
    (vm == "state" and action in ["toggleHistory", "loadMore"]) or
    (vm == "requestPanel" and action != "jumpToHandler")

const HostedPageOwnedSignals = ["fileTree.", "lowLevelCode."]
  ## The ViewModels whose state a `ct host` page produces itself, and which
  ## the server's session therefore must not overwrite in the page's mirror.
  ##
  ## THE FILE TREE IS THE PAGE'S. The server's session never loads one: the
  ## page asks the index for the trace's source folders and their lazily
  ## loaded sub-folders over its own IPC (`CODETRACER::filesystem-loaded`,
  ## `load-path-content`) and writes the answers into this mirror's
  ## `FilesystemVM` (`ui/filesystem.syncLegacyFilesystemIntoVM`), and every
  ## file-tree action runs on the page (`hostedPageRelays`). The server's
  ## `FilesystemVM` stays at its initial "Loading..." state, so applying it
  ## replaced the tree the page had loaded with "Loading..." on the first
  ## snapshot, for good. The VS Code host is the other way round — its
  ## extension host loads the tree into the primary
  ## (`vscode_host.setSourceFiles`) and its webviews take it from there —
  ## which is why the exception is this page's, not the subscriber's.
  ##
  ## THE LOW-LEVEL CODE IS THE PAGE'S. The page shows the pane, paints the
  ## generated C listing into it (`ui/generated_code`) and loads the stop's
  ## machine code over its own connection (`useDirectBackend`); the server's
  ## session never sees the pane shown and holds an empty listing, which a
  ## snapshot would otherwise paint over the page's. The VS Code host is the
  ## other way round again: its webviews draw the host's listing.
  ##
  ## A ViewModel joins this list when the page produces its state and the
  ## server's session does not, and leaves it when the server's session is
  ## given an equivalent (Shared-DOM-Front-Ends, "Server-managed sessions").

proc createHostedPageMirror*(
    channel: SyncChannel;
    debugCommandsFor: proc(session: SessionViewModel): DebugCommands = nil
): MirrorSession =
  ## The mirror a `ct host` page renders (Shared-DOM-Front-Ends D2): the
  ## server owns the client's session, and the page relays to it, with
  ## `action_relay`, the panel actions whose effect lives entirely in that
  ## session (`hostedPageRelays`):
  ##
  ## * every pane's measured viewport: the server's session has no screen,
  ##   so a pane loads nothing until the page's measurement reaches it
  ##   (Viewport-Driven-Loading V3);
  ## * the call trace's actions: a click on a call jumps over the server's
  ##   connection to the replay, not the mirror's inert backend.
  ## * the request panel's filters, selection and detail tab: its window is
  ##   loaded on the server's session, so they must be that session's.
  ## * the state pane's value-history toggle and a collection's "load more":
  ##   the history and the locals are loaded by the server's session, over
  ##   its connection to the replay.
  ## * the breakpoints (the store's `breakpoints` / `set`): the server's
  ##   session sends them to the replay and holds the rows it verified.
  ## * the request panel's count poll (the store's `requestSpans` / `poll`):
  ##   the server's session asks for a completed recording's count, which
  ##   reaches the page with its batches.
  ##
  ## The other panels' actions stay on the page, as before: several reach
  ## callbacks only the page installs — the file tree opens a file in the
  ## page's editor and loads a folder through it, the event log and the state
  ## pane switch the page's process, the terminal output saves the view the
  ## page chose — and the server's session has none of them. The toolbar
  ## stays the page's too, through `debugCommandsFor`: the page drives the
  ## replay it launched, and the server's session follows the moves it makes
  ## (`hosted_primary`).
  ##
  ## The file tree's STATE is the page's too, not only its actions: the page
  ## loads it (`HostedPageOwnedSignals`).
  createMirrorSession(channel, debugCommandsFor, relayActions = true,
                      relays = hostedPageRelays,
                      localOwners = HostedPageOwnedSignals)

proc useDirectBackend*(m: MirrorSession; backend: BackendService) =
  ## Give this mirror its side's own connection to the replay — a `ct host`
  ## page's — for what runs on this side and the answers only it keeps
  ## (`ReplayDataStore.navigationBackend`).
  ##
  ## THE LOW-LEVEL CODE IS LOADED HERE. A `ct host` page owns its ViewModel
  ## (`HostedPageOwnedSignals`): the pane is shown, and given a generated-code
  ## listing, on this side only. The
  ## server's session never sees the pane shown, so its stop loader never
  ## asked for the stop's machine code, and View Disassembly in the browser
  ## read "No low-level code at this position." while the desktop showed it.
  ## A loader of this mirror's own (`stop_loader.MirrorLoadedPanes`) asks at
  ## each stop the primary's batches bring, over `backend`, exactly as a
  ## page-owned session's loader does.
  if m.isNil or m.session.isNil or backend.isNil:
    return
  m.session.store.navigationBackend = backend
  if m.directLoads.isNil:
    m.directLoads = createStopLoader(m.session, MirrorLoadedPanes,
                                     direct = true)
    m.directLoads.follow()

proc rememberViewport(m: MirrorSession; args: JsonNode) =
  ## Keep `args` as the pane's last report, for the next primary `switchTo`
  ## follows. A report that names no pane is not one the primary can apply.
  let pane = args{"pane"}.getStr("")
  if pane.len > 0:
    m.viewports[pane] = args.copy

proc relay*(m: MirrorSession; vm, action: string;
            args: JsonNode = newJObject()) =
  ## Run `vm`.`action` on the primary this mirror follows. `args` is decoded
  ## by `action_relay` on the primary, enums by name.
  if vm == "viewport" and action == "set" and not args.isNil:
    m.rememberViewport(args)
  if vm == "breakpoints" and m.following.len == 0 and not args.isNil:
    # Held for the first session followed (`unsentBreakpoints`): no session
    # would run it now.
    if m.unsentBreakpoints.isNil:
      m.unsentBreakpoints = newJObject()
    m.unsentBreakpoints[args{"path"}.getStr("")] = args.copy
    return
  m.channel.send(serializeAction(vm, action, args, m.following))

proc setViewport*(m: MirrorSession; pane: string; rows: int; depth = 0;
                  firstRow = -1) =
  ## Report the viewport this mirror measured for `pane` to the primary,
  ## which decides what to load for it.
  let msg = viewportAction(pane, rows, depth, firstRow, m.following)
  m.rememberViewport(msg["args"])
  m.channel.send(msg)

proc dispose*(m: MirrorSession) =
  if m.isNil:
    return
  m.channel.close()
  if not m.directLoads.isNil:
    m.directLoads.dispose()
    m.directLoads = nil
  if not m.disposeRoot.isNil:
    m.disposeRoot()
    m.disposeRoot = nil
