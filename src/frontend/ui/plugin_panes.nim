## ui/plugin_panes.nim — installed plugins in the desktop renderer and in a
## `ct host` browser page (Extensibility-Model.md §11): their contributed
## panes in the layout, their commands and the reserved `Plugins:` entries in
## the palette, their status items on the status bar, their keys in the key
## router, and the consent, fault and recovery screens.
##
## The plugins run beside the session in the main process (the desktop) or the
## server (`ct host`) — `index/plugin_sessions`. This module holds no plugin
## and asks none: everything it shows and every key it decides comes from the
## last `CODETRACER::plugins-state` that process sent for the tab
## (§11.7.1), and what the user does goes back on `plugins-message`.
##
## ## KEYS, DECIDED IN THE KEYDOWN (§11.7.1)
##
## `pluginKeyHook` runs inside the key router's listener. It decides from the
## tab's key snapshot (`key_snapshot`) with the same order the terminal uses
## (`tui/app/runtime`): every `Esc` is observed for the recovery chord first;
## then, unless a host modal is open, the plugin layers top first, then the
## plugins' static bindings for keys no user row binds. A key a plugin takes
## is consumed in this turn — the router calls `preventDefault` — and sent to
## the main process, which routes it with the input deadline. A key that falls
## through a suspect plugin's layer is reported, so that plugin is struck as
## the supervisor would strike it. The third `Esc` within the chord's window
## drops every plugin layer from the snapshot AT ONCE, before the main process
## answers, so the next key is the host's.
##
## ## THE DESKTOP'S SESSION
##
## On the desktop the tab's `SessionViewModel` lives here, and the plugins'
## process mirrors it: `hostSessionForPlugins` serves it as sync primary
## `desktop-<tab>` over `CODETRACER::plugins-sync` (`sync_host`), which is
## also how a plugin's relayed step reaches this session. Under `ct host` the
## server already holds the tab's session and this is not called.

import std/[json, jsffi, strutils, tables]

import isonim/web/web_renderer
import isonim/web/dom_api

import ../../common/view_vocabulary
import ../view_vocabulary/web_binding as wbind
import ../viewmodel/plugin_host/[protocol, key_snapshot]
import ../../common/key_names
import ../viewmodel/session_vm
import ../viewmodel/sync/[transport, sync_host, plugin_follow]
import ./plugin_hooks
import ../viewmodel/input/dom_pointer
from ../platform_host import ctPlatform
from ../viewmodel/platform/platform import paneLinkOpener

proc jsOpenWindow(url: cstring) {.importjs: "window.open(#, '_blank', 'noopener')".}

const
  PluginPaneKind* = "pluginPane"
    ## A contributed pane's kind for presses (`data-ct-pane`).
  PluginPaneActivate* = "plugin-pane.activate"
    ## The operation a press on a plugin pane's row or control carries.
  PluginDialogRun* = "plugin-dialog.run"
    ## The operation a button of the plugins' dialog carries.

const
  PluginsStateChannel = cstring"CODETRACER::plugins-state"
  PluginsControlResultChannel = cstring"CODETRACER::plugins-control-result"
  PluginsSyncChannel = cstring"CODETRACER::plugins-sync"
  PluginsMessageChannel = cstring"CODETRACER::plugins-message"
  PluginsOpenChannel = cstring"CODETRACER::plugins-open"
  StatusLineShownMs = 8_000.0
  ReservedEntries* = [
    ("Plugins - Show status", @["status"]),
    ("Plugins - Recover input", @["recover"]),
    ("Plugins - Disable all for this session", @["disable-all"]),
    ("Plugins - Find the plugin causing a problem", @["bisect"])]
    ## §11.7.6: entries no plugin can shadow — the terminal's
    ## `plugin_service.ReservedPaletteEntries`, as `:plugins` verbs. A
    ## plugin's own entries carry its id in their label, so none can spell
    ## one of these exactly. The desktop palette reads `Name: argument` as a
    ## command and its argument, so no label here carries a colon (`label`).

type
  MountedPane = ref object
    id: string
    tab: int
      ## The tab whose layout holds the pane: each tab keeps its own
      ## GoldenLayout (`session_switch`), so a pane shows ITS tab's plugins.
    host: Element

  PluginUi = ref object
    ipc: JsObject
    activeTab: proc(): int
    userBound: proc(key: string): bool
    states: Table[int, JsonNode]
    panes: seq[MountedPane]
    escapes: seq[float]
    syncHost: SyncHost
    syncChannels: Table[int, SyncChannel]
    follows: Table[int, PluginFollow]
      ## Whether each tab's channel is followed: only while its plugins
      ## state names a plugin that runs or may still run (`plugin_follow`).
    dialog: Element
    lastCommands: string
    lastStatus: string
    statusLine: string
    statusLineAtMs: float
    answer: string
    answerAtMs: float
      ## The last one-line answer of `control` ("disabled ct-lens.jump"),
      ## kept here, not in the session's state: the next state the main
      ## process sends replaces that, and with it the answer, at once.
    notesShown: seq[string]
      ## The fault notifications already raised (`plugin|atMs|text`).
    lastMarks: string
      ## The editor marks last drawn, as JSON text.

var ui: PluginUi

proc jsNowMs(): float {.importjs: "Date.now()".}
proc eventTimeMs(ev: JsObject): float {.importjs:
  "((# || {}).timeStamp ?? performance.now())".}
  ## When a key event arrived, on the page's performance clock.
proc jsonParse(s: cstring): JsObject {.importjs: "JSON.parse(#)".}
proc jsonStringify(o: JsObject): cstring {.importjs: "JSON.stringify(#)".}
proc ipcSend(ipc: JsObject; channel: cstring; payload: JsObject) {.
  importjs: "#.send(#, #)".}
proc ipcOn(ipc: JsObject; channel: cstring;
           cb: proc(event: JsObject; payload: JsObject)) {.importjs: "#.on(#, #)".}
proc newDiv(): Element {.importjs: "(document.createElement('div'))".}
proc createEl(tag: cstring): Element {.importjs: "document.createElement(#)".}
proc closeDialog(e: Element) {.importjs: "#.close()".}
proc onDialogClosed(e: Element; cb: proc()) {.importjs:
  "#.addEventListener('close', function () { (#)(); })".}
  ## The `<dialog>`'s own `close` event: it fires however the dialog closed,
  ## by one of its buttons or by the browser's Escape (`cancel`).
proc dialogKind(e: Element): cstring {.importjs:
  "(#.getAttribute('data-plugin-dialog-kind') || '')".}
proc showModalOnce(e: Element) {.importjs:
  "(function (d) { if (!d.open) { d.showModal(); } })(#)".}
proc setText(e: Element; t: cstring) {.importjs: "#.textContent = #".}
proc setAttr(e: Element; name, value: cstring) {.importjs: "#.setAttribute(#, #)".}
proc clearChildren(e: Element) {.importjs: "#.replaceChildren()".}
proc appendEl(p, c: Element) {.importjs: "#.appendChild(#)".}
proc isConnected(e: Element): bool {.importjs:
  "(function (e) { return !!(e && e.isConnected); })(#)".}
proc closestPressable(target: JsObject): JsObject {.importjs: """
  (function (t) {
    return (t && t.closest) ? t.closest('[data-option-index], [data-row-index], [data-view-id]') : null;
  })(#)""".}
proc closestOwnerId(e: JsObject): cstring {.importjs: """
  (function (e) {
    var o = e && e.parentElement ? e.parentElement.closest('[data-view-id]') : null;
    return o ? o.getAttribute('data-view-id') : '';
  })(#)""".}
proc attrOr(e: JsObject; name: cstring): cstring {.importjs: """
  (function (e, n) { return (e && e.getAttribute && e.getAttribute(n)) || ''; })(#, #)""".}
proc closestPaneId(e: JsObject): cstring {.importjs: """
  (function (e) {
    var el = e && e.closest ? e.closest('[data-contributed-pane]') : null;
    return el ? el.getAttribute('data-contributed-pane') : '';
  })(#)""".}
proc stateField(state: JsObject; name: cstring): cstring {.importjs:
  "(String((# || {})[#] || ''))".}
proc containerElement(container: JsObject): Element {.importjs:
  "#.element".}
proc onContainerDestroy(container: JsObject; cb: proc()) {.importjs:
  "#.on('destroy', #)".}
proc addLayoutComponent(layout: JsObject; name: cstring; state: JsObject;
                        title: cstring) {.importjs:
  "#.addComponent(#, #, #)".}
proc documentBody(): Element {.importjs: "(document.body)".}
proc focusedContributedPane(): cstring {.importjs: """
  (function () {
    var a = document.activeElement;
    var el = a && a.closest ? a.closest('[data-contributed-pane]') : null;
    return el ? el.getAttribute('data-contributed-pane') : '';
  })()""".}

proc toJsonNode(o: JsObject): JsonNode =
  if o.isNil or o.isUndefined: newJObject()
  else: parseJson($jsonStringify(o))

proc toJsObject(j: JsonNode): JsObject = jsonParse(cstring($j))

proc send(kind: string; fields: JsonNode = newJObject()) =
  if ui.isNil or ui.ipc.isNil: return
  var msg = fields
  msg["kind"] = %kind
  msg["sessionId"] = %ui.activeTab()
  ui.ipc.ipcSend(PluginsMessageChannel, toJsObject(msg))

proc activeState(): JsonNode =
  if ui.isNil: return nil
  ui.states.getOrDefault(ui.activeTab(), nil)

proc control*(words: seq[string]) =
  ## Run a `:plugins` verb in the tab on screen's plugins.
  send("control", %*{"words": words})

# ---------------------------------------------------------------------------
# Panes
# ---------------------------------------------------------------------------

proc paneState(tab: int; id: string): JsonNode =
  let st = ui.states.getOrDefault(tab, nil)
  if st.isNil: return nil
  for p in st{"panes"}.getElems():
    if p{"id"}.getStr("") == id: return p
  nil

proc renderPane(m: MountedPane) =
  ## Draw `m` from the last tree its plugin pushed for the tab on screen.
  if m.host.isNil: return
  clearChildren(m.host)
  let p = paneState(m.tab, m.id)
  var tree: ViewNode
  var stale = false
  if p.isNil:
    let st = ui.states.getOrDefault(m.tab, nil)
    let why =
      if st.isNil: "Plugins are starting."
      elif not st{"extensionsEnabled"}.getBool(true):
        "Extensions are off for this session (--no-extensions)."
      else: "No plugin in this session contributes '" & m.id & "'."
    tree = viewText("plugin-pane-absent:" & m.id, why)
  else:
    let decoded = decodeViewTree(p{"tree"})
    tree = if decoded.error.len > 0:
             viewText("plugin-pane-refused:" & m.id, decoded.error)
           else: decoded.tree
    stale = p{"stale"}.getBool(false)
  if stale:
    let note = newDiv()
    note.setAttr("class", "plugin-pane-stale")
    note.setText("(stale: computed at an earlier stop)")
    m.host.appendEl(note)
  let b = renderWeb[WebRenderer, Element](WebRenderer(), tree)
  # A link in the pane's Markdown opens through `paneLinkOpener`; the page
  # never follows it itself.
  b.openLink = paneLinkOpener(ctPlatform(), proc(url: string) = jsOpenWindow(cstring(url)))
  mountWeb(b, m.host)

proc renderPanesOf(tab: int) =
  if ui.isNil: return
  var kept: seq[MountedPane]
  for m in ui.panes:
    if m.host.isConnected:
      kept.add m
      if m.tab == tab: m.renderPane()
  ui.panes = kept

proc mountPluginPane*(container: JsObject; state: JsObject) =
  ## GoldenLayout's `pluginPaneComponent` factory (`ui/layout`): the pane
  ## named by the state's `contributedPane`, drawn from its plugin's tree,
  ## its clicks sent to the plugin as view events.
  let id = $stateField(state, cstring"contributedPane")
  let root = containerElement(container)
  let host = newDiv()
  host.setAttr("class", "plugin-pane")
  host.setAttr("data-contributed-pane", cstring(id))
  # A press on the pane's rows is the pointer keymap's (`dom_pointer`): the
  # pane names its kind for presses, and its hit test (`installPluginUi`)
  # names the row or control under the press.
  host.setAttr("data-ct-pane", cstring(PluginPaneKind))
  root.appendEl(host)
  let m = MountedPane(id: id, host: host,
                      tab: (if ui.isNil: -1 else: ui.activeTab()))
  if not ui.isNil:
    ui.panes.add m
  m.renderPane()
  onContainerDestroy(container, proc() =
    if not ui.isNil:
      var kept: seq[MountedPane]
      for x in ui.panes:
        if x != m: kept.add x
      ui.panes = kept)

var layoutOf*: proc(): JsObject
  ## The window's GoldenLayout (`data.ui.layout`), set by `ui_js`.

proc openPluginPane*(id, title: string) =
  ## Show the contributed pane `id`: focus it if it is open, else add it.
  if ui.isNil: return
  for m in ui.panes:
    if m.id == id and m.tab == ui.activeTab() and m.host.isConnected:
      m.renderPane()
      return
  if layoutOf.isNil or layoutOf().isNil: return
  addLayoutComponent(layoutOf(), cstring"pluginPaneComponent",
    toJsObject(%*{"id": 0, "label": title, "contributedPane": id}),
    cstring(title))

# ---------------------------------------------------------------------------
# The dialog: consent, status, faults, recovery
# ---------------------------------------------------------------------------

const RecoveryDialogKind = "recovery"

proc dialogButton(label: string; words: seq[string]; primary: bool): Element =
  ## A button running `words` (or closing the dialog): it carries
  ## `PluginDialogRun` and its words (`data-plugin-verb`), and the pointer
  ## router runs the operation on the press (`dom_pointer`, `dialogPressed`).
  ## A shared design-system button, never the browser's own look (D-41): the
  ## dialog's main action is primary, every other secondary (D-80).
  result = createEl("button")
  result.setAttr("type", "button")
  result.setAttr("class",
    if primary: "ct-button-md-primary" else: "ct-button-md-secondary")
  result.setText(cstring(label))
  result.setAttr("data-plugin-verb", cstring(words.join(" ")))
  result.setAttr(cstring(OperationAttribute), cstring(PluginDialogRun))

proc dialogPressed(press: ElementPress): bool =
  ## `PluginDialogRun`: the pressed button's words, as `:plugins` verbs; a
  ## button with none only closes the dialog (its `close` event tells the
  ## supervisor when it was the recovery dialog: `openDialog`).
  let verb = $attrOr(press.element, cstring"data-plugin-verb")
  if not ui.isNil and not ui.dialog.isNil:
    # Told now, not only by the `close` event: that event comes later, and an
    # answer opening a new dialog in between would have taken its kind.
    if $ui.dialog.dialogKind == RecoveryDialogKind: send("close-recovery")
    ui.dialog.closeDialog()
  if verb.len > 0: control(verb.splitWhitespace)
  true

proc openDialog(kind: string): Element =
  ## The one plugin `<dialog>`, emptied for a new content. `kind` names what it
  ## shows (`data-plugin-dialog-kind`), so the `close` event knows whether the
  ## recovery dialog closed: the supervisor keeps `recoveryOpen` until told,
  ## and while it is set the next chord opens no dialog. Closing it with
  ## Escape used to leave it set.
  if ui.isNil: return nil
  if ui.dialog.isNil:
    ui.dialog = createEl("dialog")
    ui.dialog.setAttr("class", "plugin-dialog")
    ui.dialog.setAttr("data-ct-plugin-dialog", "")
    let d = ui.dialog
    d.onDialogClosed(proc() =
      if $d.dialogKind == RecoveryDialogKind: send("close-recovery"))
    documentBody().appendEl(ui.dialog)
  result = ui.dialog
  clearChildren(result)
  result.setAttr("data-plugin-dialog-kind", cstring(kind))

proc addDialogText(d: Element; cls, text: string) =
  let e = newDiv()
  e.setAttr("class", cstring(cls))
  e.setText(cstring(text))
  d.appendEl(e)

proc addDialogActions(d: Element; buttons: seq[(string, seq[string], bool)]) =
  ## The dialog's actions, at its foot, right-aligned; `Close` last. The
  ## primary button (or `Close`, when none is) takes the focus on opening, so
  ## Enter never runs a destructive action by accident.
  let row = newDiv()
  row.setAttr("class", "plugin-dialog-actions")
  var anyPrimary = false
  for (_, _, primary) in buttons:
    if primary: anyPrimary = true
  for (label, words, primary) in buttons & @[("Close", newSeq[string](), not anyPrimary)]:
    let b = dialogButton(label, words, primary)
    if primary: b.setAttr("autofocus", "")
    row.appendEl(b)
  d.appendEl(row)

proc showDialog(title, body: string; buttons: seq[(string, seq[string], bool)];
                code = false) =
  ## A titled answer of the plugins' `control`: its text, and a button per
  ## verb it offers. `code`: the body is program output (the plugin log), in
  ## the code font (typography.md).
  let d = openDialog("answer")
  if d.isNil: return
  d.addDialogText("plugin-dialog-title", title)
  d.addDialogText(
    if code: "plugin-dialog-body plugin-dialog-body-code" else: "plugin-dialog-body",
    body)
  d.addDialogActions(buttons)
  d.showModalOnce()

proc showRecoveryDialog(plugins: seq[string]) =
  ## The recovery chord's dialog on the desktop (D-80): plain words and a row
  ## per plugin that held the keyboard, with its two Disable buttons. The
  ## terminal's text (`plugin_processes`, `recover`) lists `:plugins` verbs
  ## to type; here the buttons are those verbs, so the text does not repeat
  ## them.
  let d = openDialog(RecoveryDialogKind)
  if d.isNil: return
  let one = plugins.len == 1
  d.addDialogText("plugin-dialog-title", "Keyboard taken back from " &
    (if one: "a plugin" else: "plugins"))
  d.addDialogText("plugin-dialog-body",
    "CodeTracer took the keyboard back from " &
    (if one: "this plugin. If it keeps holding the keyboard, disable it."
     else: "these plugins. If one keeps holding the keyboard, disable it."))
  let list = newDiv()
  list.setAttr("class", "plugin-dialog-plugins")
  for id in plugins:
    let row = newDiv()
    row.setAttr("class", "plugin-dialog-plugin")
    row.addDialogText("plugin-dialog-plugin-name", id)
    row.appendEl(dialogButton("Disable for this session",
                              @["disable-session", id], false))
    row.appendEl(dialogButton("Disable", @["disable", id], false))
    list.appendEl(row)
  d.appendEl(list)
  d.addDialogText("plugin-dialog-note",
    "Pressing Esc three times in a row always takes the keyboard back.")
  d.addDialogActions(@[("Disable all plugins for this session",
                        @["disable-all"], false)])
  d.showModalOnce()

proc sayOnStatusLine(text: string) =
  ## A one-line answer, on the status bar's plugin item for a few seconds.
  if ui.isNil: return
  ui.answer = text
  ui.answerAtMs = jsNowMs()
  if not pluginStatusChanged.isNil: pluginStatusChanged()

proc onControlResult(payload: JsonNode) =
  let title = payload{"title"}.getStr("")
  let body = payload{"body"}.getStr("")
  let st = activeState()
  if title == "RECOVER INPUT":
    var plugins: seq[string]
    if not st.isNil:
      for p in st{"recoveryPlugins"}.getElems():
        if p.getStr("").len > 0: plugins.add p.getStr("")
    if plugins.len > 0:
      showRecoveryDialog(plugins)
      return
    # No plugin held the keyboard, so there is nothing to recover or disable:
    # no dialog, a sentence on the status line (D-80).
    send("close-recovery")
    sayOnStatusLine("No plugin was holding the keyboard.")
    return
  if title.len == 0:
    # A one-line answer: the status bar's plugin item carries it.
    sayOnStatusLine(body)
    return
  var buttons: seq[(string, seq[string], bool)]
  if title.startsWith("GRANT "):
    let id = title["GRANT ".len .. ^1].strip(chars = {'?', ' '})
    buttons = @[("Allow", @["grant", id], true),
                ("Keep it off", @["disable", id], false)]
  showDialog(title, body, buttons, code = title == "PLUGIN LOG")

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

proc commandsSignature(st: JsonNode): string =
  if st.isNil: return ""
  var stopped = ""
  for pl in st{"plugins"}.getElems():
    if pl{"breaker"}.getStr("") == "open": stopped.add pl{"id"}.getStr("") & ","
  $st{"commands"} & $st{"panes"}.getElems().len & $st{"awaitingConsent"} & stopped

proc statusOf(st: JsonNode): tuple[text, title: string] =
  if st.isNil: return ("", "")
  var parts: seq[string]
  for it in st{"status"}.getElems():
    let t = it{"text"}.getStr("")
    if t.len > 0: parts.add t
  let layer = st{"layerLabel"}.getStr("")
  if layer.len > 0: parts.add layer
  for id in st{"awaitingConsent"}.getElems():
    parts.add "plugin " & id.getStr("") & " waits for your consent"
  # The last sentence (a dropped key, a refusal), for a few seconds after it
  # was said, as the terminal shows it on its status line.
  let line = st{"statusLine"}.getStr("")
  if not ui.isNil and line != ui.statusLine:
    ui.statusLine = line
    ui.statusLineAtMs = jsNowMs()
  if line.len > 0 and not ui.isNil and
     jsNowMs() - ui.statusLineAtMs < StatusLineShownMs:
    parts.add line
  if not ui.isNil and ui.answer.len > 0 and ui.answer != line and
     jsNowMs() - ui.answerAtMs < StatusLineShownMs:
    parts.add ui.answer
  (parts.join("  "), st{"statusText"}.getStr(""))

proc controlEntry(label: string; words: seq[string]): PluginPaletteCommand =
  ## One palette entry running `words`. A factory, not a closure built in the
  ## loop below: a closure there would share the loop's one environment, and
  ## every entry would run the LAST iteration's words.
  (label: label, run: proc() = control(words))

proc faultActionWords(action, plugin: string): seq[string] =
  ## A fault notification's action (`Supervisor.notifications`) as the
  ## `:plugins` verb it runs.
  case action
  of "Re-enable": @["re-enable", plugin]
  of "Disable": @["disable", plugin]
  of "Show log": @["log", plugin]
  else: @[]

proc raiseFaultNotifications(st: JsonNode) =
  ## Each fault notification not raised yet, through the desktop's own
  ## notifications (`pluginNotify`), its actions as the notification's
  ## buttons: the terminal prints the sentence and lists the verbs, GPUI
  ## offers them in its omnibar, the desktop has buttons.
  if pluginNotify.isNil: return
  for n in st{"notifications"}.getElems():
    let plugin = n{"plugin"}.getStr("")
    let key = plugin & "|" & $n{"atMs"}.getBiggestInt(0) & "|" & n{"text"}.getStr("")
    if key in ui.notesShown: continue
    ui.notesShown.add key
    var actions: seq[PluginPaletteCommand]
    for a in n{"actions"}.getElems():
      let words = faultActionWords(a.getStr(""), plugin)
      if words.len > 0:
        actions.add controlEntry(a.getStr("") & " " & plugin, words)
    pluginNotify(n{"text"}.getStr(""), actions)

proc onState(payload: JsonNode) =
  let tab = payload{"sessionId"}.getInt(-1)
  let before = ui.states.getOrDefault(tab, nil)
  let wasRecovery = not before.isNil and before{"recoveryOpen"}.getBool(false)
  ui.states[tab] = payload
  if ui.follows.hasKey(tab):
    ui.follows[tab].update(payload)
  renderPanesOf(tab)
  if tab != ui.activeTab(): return
  let sig = commandsSignature(payload)
  if sig != ui.lastCommands:
    ui.lastCommands = sig
    if not pluginPaletteChanged.isNil: pluginPaletteChanged()
  let status = $statusOf(payload)
  if status != ui.lastStatus:
    ui.lastStatus = status
    if not pluginStatusChanged.isNil: pluginStatusChanged()
  if payload{"recoveryOpen"}.getBool(false) and not wasRecovery:
    control(@["recovery-dialog"])
  raiseFaultNotifications(payload)
  let marks = $payload{"editorMarks"}
  if marks != ui.lastMarks:
    ui.lastMarks = marks
    if not pluginMarksChanged.isNil: pluginMarksChanged()

# ---------------------------------------------------------------------------
# Keys (§11.7)
# ---------------------------------------------------------------------------

proc pluginKeyName(name: string): string =
  ## The desktop's canonical key, in the plugin bindings' spelling
  ## (`key_names.bindingKeyName`): the modifiers' spelling folded, the key's
  ## own case kept, so a binding of `J` does not take `j`.
  bindingKeyName(name)

proc focusedSurface(): string =
  ## The contributed pane holding the focus, or "".
  $focusedContributedPane()

proc decideKey(name: string; ev: JsObject; hostModalOpen: bool): bool =
  if ui.isNil: return false
  let st = activeState()
  if st.isNil or not st{"extensionsEnabled"}.getBool(true): return false
  let snap = st{"keys"}
  let key = pluginKeyName(name)
  if isRecoveryChordKey(key):
    # The chord is timed on when each key ARRIVED (the event's own
    # `timeStamp`), here and in the supervisor, never on when it was handled:
    # behind a busy event loop three quick Escapes are handled seconds apart,
    # which is when the user needs recovery most.
    let t = eventTimeMs(ev)
    send("escape", %*{"at": t})
    var kept: seq[float]
    for x in ui.escapes:
      if x <= t and t - x <= float(snap.chordWindowMs): kept.add x
    kept.add t
    ui.escapes = kept
    if kept.len >= snap.chordCount:
      # §11.7.6: the third `Esc` — every plugin layer is gone now, and the
      # key is still the host's (the terminal delivers it as usual too).
      ui.escapes = @[]
      snap.dropLayers()
      return false
  if hostModalOpen: return false
  let focused = focusedSurface()
  var route = snap.resolveLayer(key, focused)
  if route.passedSuspect.len > 0:
    send("key-passed", %*{"key": key, "focused": focused})
  if not route.found and not (not ui.userBound.isNil and ui.userBound(name)):
    route = snap.resolveStatic(key, focused)
  if not route.found: return false
  send("key", %*{"key": key, "plugin": route.plugin, "op": route.op,
                 "viaLayer": route.viaLayer})
  true

# ---------------------------------------------------------------------------
# The palette
# ---------------------------------------------------------------------------

proc label(text: string): string =
  ## A palette label: the desktop palette splits a query at its first `:`
  ## (`command_interpreter.parseCommandQuery`), so a plugin's `Metrics:
  ## Step forward` is offered as `Metrics - Step forward`.
  text.replace(": ", " - ").replace(":", " ")

proc paneEntry(label, id, title: string): PluginPaletteCommand =
  (label: label, run: proc() = openPluginPane(id, title))

proc paletteCommands(): seq[PluginPaletteCommand] =
  for (label, words) in ReservedEntries:
    result.add controlEntry(label, words)
  let st = activeState()
  if st.isNil: return
  for id in st{"awaitingConsent"}.getElems():
    let plugin = id.getStr("")
    result.add controlEntry("Plugins - Review " & plugin, @["review", plugin])
  # A plugin its breaker stopped (§11.7.5): Re-enable, Disable and Show log,
  # as GPUI's omnibar offers them (`gpui_plugins.faultEntries`).
  for pl in st{"plugins"}.getElems():
    if pl{"breaker"}.getStr("") == "open":
      let plugin = pl{"id"}.getStr("")
      result.add controlEntry("Plugins - Re-enable " & plugin, @["re-enable", plugin])
      result.add controlEntry("Plugins - Disable " & plugin, @["disable", plugin])
      result.add controlEntry("Plugins - Show log " & plugin, @["log", plugin])
  for c in st{"commands"}.getElems():
    let plugin = c{"plugin"}.getStr("")
    let op = c{"op"}.getStr("")
    result.add controlEntry(label(c{"title"}.getStr(op)) & " (" & plugin & ")",
                            @["run", plugin, op])
  for p in st{"panes"}.getElems():
    let id = p{"id"}.getStr("")
    let title = p{"title"}.getStr(id)
    result.add paneEntry("Show pane - " & label(title) & " (" & id & ")", id, title)

# ---------------------------------------------------------------------------
# The desktop's sync primary
# ---------------------------------------------------------------------------

proc hostSessionForPlugins*(tab: int; session: SessionViewModel) =
  ## The desktop: serve tab `tab`'s session to its plugins' process as sync
  ## primary `desktop-<tab>`, and ask for its plugins.
  if ui.isNil or session.isNil: return
  if ui.syncHost.isNil:
    ui.syncHost = newSyncHost()
  let id = "desktop-" & $tab
  if not sync_host.primary(ui.syncHost, id).isNil:
    ui.syncHost.removePrimary(id)
  if ui.syncChannels.hasKey(tab):
    ui.syncHost.detach(ui.syncChannels[tab])
  let ipc = ui.ipc
  let channel = newSyncChannel(proc(msg: JsonNode) =
    ipc.ipcSend(PluginsSyncChannel,
                toJsObject(%*{"sessionId": tab, "msg": msg})))
  ui.syncChannels[tab] = channel
  ui.syncHost.addPrimary(id, session)
  # The open first: the main process makes the mirror, then the attachment's
  # `activate` reaches it (one renderer's messages arrive in order). The
  # channel is attached only once the tab's plugins state names a plugin
  # that runs or may still run (`plugin_follow`): until then nothing is
  # encoded for it.
  ipc.ipcSend(PluginsOpenChannel, toJsObject(%*{"sessionId": tab}))
  let host = ui.syncHost
  let follow = newPluginFollow(
    proc() = host.attach(channel, follow = id),
    proc() = host.detach(channel))
  ui.follows[tab] = follow
  follow.update(ui.states.getOrDefault(tab, nil))

proc releaseSessionPlugins*(tab: int) =
  ## The tab closed: its plugins stop.
  if ui.isNil: return
  if ui.syncChannels.hasKey(tab):
    if not ui.syncHost.isNil:
      ui.syncHost.detach(ui.syncChannels[tab])
      ui.syncHost.removePrimary("desktop-" & $tab)
    ui.syncChannels.del(tab)
    ui.follows.del(tab)
    ui.ipc.ipcSend(PluginsMessageChannel,
                   toJsObject(%*{"kind": "close", "sessionId": tab}))
  ui.states.del(tab)

# ---------------------------------------------------------------------------
# Installing
# ---------------------------------------------------------------------------

proc sameDocument(a, b: string): bool =
  ## The session names a file as its recording did (often absolute); the
  ## editor as it opened it. The same file either way.
  a == b or (a.len > 0 and b.len > 0 and
             (a.endsWith("/" & b) or b.endsWith("/" & a)))

proc editorMarksFor(path: string): seq[PluginEditorMark] =
  ## `pluginEditorMarks`: the tab on screen's plugin marks for `path`.
  let st = activeState()
  if st.isNil: return
  let marks = st{"editorMarks"}
  if marks.isNil or not sameDocument(marks{"file"}.getStr(""), path): return
  for d in marks{"decorations"}.getElems():
    result.add (line: d{"line"}.getInt(0), glyph: d{"glyph"}.getStr(""),
                text: d{"text"}.getStr(""), plugin: d{"plugin"}.getStr(""),
                marker: false)
  for m in marks{"markers"}.getElems():
    result.add (line: m{"line"}.getInt(0), glyph: m{"glyph"}.getStr(""),
                text: m{"text"}.getStr(""), plugin: m{"plugin"}.getStr(""),
                marker: true)

proc refreshForActiveTab*() =
  ## The tab on screen changed: show its plugins.
  if ui.isNil: return
  renderPanesOf(ui.activeTab())
  ui.lastCommands = ""
  ui.lastStatus = ""
  let st = activeState()
  ui.lastCommands = commandsSignature(st)
  if not pluginPaletteChanged.isNil: pluginPaletteChanged()
  if not pluginStatusChanged.isNil: pluginStatusChanged()
  ui.lastMarks = ""
  if not pluginMarksChanged.isNil: pluginMarksChanged()

proc pluginPaneHit(target, ev: JsObject): ElementHit =
  ## The plugin pane's hit test (§5.3): the option, table row or node the
  ## vocabulary's web binding drew under the press. It carries
  ## `PluginPaneActivate`, which the pointer router runs on the press.
  let el = closestPressable(target)
  if el.isNil or el.isUndefined: ElementHit()
  else: ElementHit(element: el, kind: "button", operation: PluginPaneActivate)

proc activatePressed(press: ElementPress): bool =
  ## `PluginPaneActivate` on the element pressed: the view node and its
  ## option (or table row) go to the plugin as a `view-event`, which the main
  ## process applies as the terminal's and GPUI's presses are applied
  ## (`plugin_panes.paneClickNode`).
  let el = press.element
  let pane = $closestPaneId(el)
  if pane.len == 0: return false
  let option = $attrOr(el, cstring"data-option-index")
  let row = $attrOr(el, cstring"data-row-index")
  var node = ""
  var index = -1
  if option.len > 0 or row.len > 0:
    node = $closestOwnerId(el)
    try: index = parseInt(if option.len > 0: option else: row)
    except ValueError: return false
  else:
    node = $attrOr(el, cstring"data-view-id")
  if node.len == 0: return false
  send("view-event", %*{"surface": pane,
    "event": {"kind": "activate", "node": node, "option": index}})
  true

proc installPluginUi*(ipc: JsObject; activeTab: proc(): int;
                      userBound: proc(key: string): bool = nil) =
  ## Listen for the plugins' state and set the hooks the key router, the
  ## status bar and the palette read. Idempotent.
  if not ui.isNil or ipc.isNil: return
  ui = PluginUi(ipc: ipc, activeTab: activeTab, userBound: userBound,
                states: initTable[int, JsonNode](),
                syncChannels: initTable[int, SyncChannel]())
  ipc.ipcOn(PluginsStateChannel, proc(event: JsObject; payload: JsObject) =
    onState(toJsonNode(payload)))
  ipc.ipcOn(PluginsControlResultChannel, proc(event: JsObject; payload: JsObject) =
    onControlResult(toJsonNode(payload)))
  ipc.ipcOn(PluginsSyncChannel, proc(event: JsObject; payload: JsObject) =
    let msg = toJsonNode(payload)
    let tab = msg{"sessionId"}.getInt(-1)
    if ui.syncChannels.hasKey(tab) and not msg{"msg"}.isNil:
      ui.syncChannels[tab].deliver(msg["msg"]))
  pluginKeyHook = decideKey
  registerHitTest(PluginPaneKind, pluginPaneHit)
  registerElementOperation(PluginPaneActivate, activatePressed)
  registerElementOperation(PluginDialogRun, dialogPressed)
  pluginStatusText = proc(): tuple[text, title: string] = statusOf(activeState())
  pluginPaletteCommands = paletteCommands
  pluginTabSwitched = refreshForActiveTab
  pluginTabClosed = releaseSessionPlugins
  pluginEditorMarks = editorMarksFor
  # A page that loaded after its plugins' state was first sent asks again.
  send("state")

proc pluginStateText(): cstring =
  ## The tab on screen's last plugins state, as JSON text ("" when none):
  ## `window.__ctPluginState()`, which the GUI suites read.
  let st = activeState()
  if st.isNil: cstring"" else: cstring($st)

{.emit: ["window.__ctPluginState = function () { return ", pluginStateText,
         "(); };"].}
