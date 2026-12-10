## host/plugin_panes.nim — a plugin's panes and editor decorations, as the
## terminal shows them (Extensibility-Model.md §6, §11.4.4).
##
## Everything here is drawn from what a plugin PUSHED: a pane is the last tree
## `Supervisor.renderSurface` holds (never plugin code), and a decoration is
## the last set the plugin sent for a document (`PluginSlot.decorations`). The
## one thing that goes the other way is `view-event`: a key or a click acting
## on a plugin pane's view runs the vocabulary's own `applyKey` on the pushed
## tree here, in the host, and the transition it produced is sent to the
## plugin through `Supervisor.viewEvent`, which answers it later with a new
## tree.
##
## ## DECORATIONS ARE JUDGED BY THEIR DOCUMENT VERSION (§11.4.5)
##
## A plugin computes its decorations against the text at some document
## version and says which (`PushedDecorations.version`); the user may have
## edited the document since. So a set is never drawn as pushed:
## `decorationsFor` reconciles it against the timeline of the document the
## front end draws (`EditingDocument.timeline`), as the editor core's
## `pkPluginDecorations` producer (`srTextDerived`,
## `reconcile.ProducerRules`), through `reconcile.reconcile` and nothing else:
##
## * an item that names its range (`from`/`to`, byte offsets in the text at
##   the set's version) is moved through an edit outside the range — drawn on
##   the line its moved range starts on — and dropped by one inside it;
## * an item that names only a line cannot be moved, so it is drawn while
##   the text is as it was at the set's version and dropped once it moved;
## * a set whose version the timeline has forgotten is dropped, and one from
##   a version the drawn text never had (`setsAhead`) is not drawn.
##
## A document drawn with no timeline is drawn as recorded, at
## `InitialVersion`: a set at that version is drawn on the lines it names.
##
## Every outcome is counted in `staleness`, once per set and document version:
## a set already judged against a version is not judged again, so a front end
## that redraws every frame neither repeats the work nor inflates the counts.
##
## The runtime (`app/`) reaches this module only through `PluginsService`'s
## closures (`plugin_service.service`), as plain strings and rows.

import std/[algorithm, json, os, strutils, tables]

import ../viewmodel/plugin_host/supervisor
import ../viewmodel/editor/[change_set, document_version, reconcile]
import ../../common/plugin_model
import ../../common/view_vocabulary/[vocabulary, behaviour]
import ./plugin_processes

export document_version.VersionedDocument
export reconcile.StalenessReport

type
  PaneRow = object
    text: string
    node: ViewNode
      ## The interactive node this row acts on, or nil.
    option: int
      ## The option of `node` the row shows, or -1.

  PaneState = ref object
    target: string
      ## The id of the interactive node keys go to (the last one clicked),
      ## or "" for the first interactive node of the tree.

  SourceDecoration* = tuple[line: int; glyph, text, plugin: string]

  JudgedSet = object
    ## One plugin's set for one document as this front end last judged it
    ## (`decorationsFor`): the push, the document version and whether a
    ## timeline was given, and what that judgement drew.
    serial: int
    against: DocumentVersion
    timelined: bool
    marks: seq[SourceDecoration]

  PluginPanes* = ref object
    plugins*: SessionPlugins
    states: Table[string, PaneState]
    viewEventsSent*: int
      ## Counted for the status report and for a suite: every `view-event`
      ## this front-end sent.
    staleness*: StalenessReport
      ## Every decoration item judged for this front end, by outcome
      ## (`pkPluginDecorations`), once per set and document version.
      ## A drop is a normal event and a stream of them a defect; only the
      ## count tells them apart.
    setsAhead*: int
      ## Sets that named a version the drawn document never had (newer than
      ## its timeline, or not `InitialVersion` for a document drawn as
      ## recorded). Not drawn: they describe a text this front end does not
      ## show. Counted once per set and document version, like `staleness`.
    judged: Table[string, JudgedSet]
      ## By plugin, pushed document and drawn document (`judgedKey`).

  ContributedPaneInfo* = tuple[id, title: string; running: bool]

proc newPluginPanes*(p: SessionPlugins): PluginPanes =
  PluginPanes(plugins: p, states: initTable[string, PaneState](),
              staleness: initStalenessReport(),
              judged: initTable[string, JudgedSet]())

proc contributedPanes*(pp: PluginPanes): seq[ContributedPaneInfo] =
  ## Every pane an INSTALLED plugin contributes, enabled or not — a disabled
  ## plugin's pane still names a loaded extension, and `renderSurface` says
  ## it is disabled — with whether its plugin is running (the panes the
  ## layout places when the plugin first activates).
  if pp.isNil or pp.plugins.isNil or pp.plugins.sup.isNil: return
  for s in pp.plugins.sup.slots.values:
    for c in s.spec.parsed.manifest.contributions:
      if c.kind == ckPane:
        result.add (id: s.id & "/" & c.id,
                    title: (if c.title.len > 0: c.title else: c.id),
                    running: s.active and s.enabled and not s.sessionDisabled)

proc stateOf(pp: PluginPanes; id: string): PaneState =
  if id notin pp.states: pp.states[id] = PaneState()
  pp.states[id]

proc collectRows(n: ViewNode; indent: int; rows: var seq[PaneRow]) =
  ## `plugin_processes.viewLines`' reading, with each row remembering the
  ## node (and option) it shows, so a click on it acts on that.
  if n.isNil: return
  let pad = repeat(' ', indent)
  let actsOn = if n.kind in InteractiveKinds and not n.disabled: n else: nil
  case n.kind
  of pkText, pkMarkdown:
    for line in n.text.splitLines:
      rows.add PaneRow(text: pad & line, node: nil, option: -1)
  of pkButton:
    rows.add PaneRow(text: pad & "[ " & n.label & " ]", node: actsOn, option: -1)
  of pkCheckbox, pkToggle:
    rows.add PaneRow(text: pad & (if n.checked: "[x] " else: "[ ] ") & n.label,
                     node: actsOn, option: -1)
  of pkInput:
    rows.add PaneRow(text: pad & n.label & ": " & n.text, node: actsOn,
                     option: -1)
  of pkProgressIndicator:
    rows.add PaneRow(text: pad & (if n.progress < 0: "…" else: $n.progress & "%"),
                     node: nil, option: -1)
  of pkImage:
    rows.add PaneRow(text: pad & "<" & n.mediaType & ", " & $n.mediaBytes &
                     " bytes> " & n.alt, node: nil, option: -1)
  of pkSelect, pkList, pkMenu, pkTabs:
    for i, o in n.options:
      let mark = if i == n.highlight or i == n.selected: "> " else: "  "
      rows.add PaneRow(text: pad & mark & o.label, node: actsOn, option: i)
  of pkTable:
    if n.columns.len > 0:
      rows.add PaneRow(text: pad & n.columns.join("  |  "), node: nil, option: -1)
    for i, r in n.rows:
      rows.add PaneRow(text: pad & r.join("  |  "), node: actsOn, option: i)
  of pkTree, pkCollapsible, pkModal:
    if n.label.len > 0:
      rows.add PaneRow(text: pad & (if n.children.len > 0:
        (if n.expanded: "▾ " else: "▸ ") else: "  ") & n.label,
        node: actsOn, option: -1)
    if n.expanded or n.kind == pkModal or n.label.len == 0:
      for c in n.children:
        collectRows(c, indent + 2, rows)

proc rowsOf(tree: ViewNode): seq[PaneRow] =
  collectRows(tree, 0, result)

proc findNode(n: ViewNode; id: string): ViewNode =
  if n.isNil: return nil
  if n.id == id: return n
  for c in n.children:
    let hit = findNode(c, id)
    if not hit.isNil: return hit
  nil

proc firstControl(n: ViewNode): ViewNode =
  ## The first node a key can act on, depth first — a `Tree`'s root counts
  ## only when nothing inside it is a control of its own (the metrics tree's
  ## children are text, so the tree takes the keys).
  if n.isNil: return nil
  for c in n.children:
    let hit = firstControl(c)
    if not hit.isNil: return hit
  if n.kind in InteractiveKinds and not n.disabled: n else: nil

proc indexOf(n: ViewNode): int =
  case n.kind
  of pkSelect, pkTabs: n.selected
  of pkList, pkMenu: n.highlight
  of pkTree, pkTable: n.cursor
  else: -1

proc eventFor(n: ViewNode; t: Transition): JsonNode =
  ## The `view-event` payload (§11.4.4): what the host's `applyKey` did, to
  ## which node, and the node's state after it.
  let idx = indexOf(n)
  result = %*{"transition": $t, "node": n.id, "kind": $n.kind, "index": idx,
              "checked": n.checked, "text": n.text}
  if idx >= 0 and idx < n.options.len:
    result["option"] = %n.options[idx].id
    result["label"] = %n.options[idx].label

proc treeOf(pp: PluginPanes; id: string): ViewNode =
  pp.plugins.sup.renderSurface(id)

proc paneView*(pp: PluginPanes; id: string):
    tuple[lines: seq[string]; cursor: int; stale: bool] =
  ## The pane's rows and the row the reader's attention is on (the target
  ## node's highlighted option), or -1.
  if pp.isNil or pp.plugins.isNil:
    return (@[], -1, false)
  let tree = pp.treeOf(id)
  let rows = rowsOf(tree)
  let st = pp.stateOf(id)
  var target = if st.target.len > 0: findNode(tree, st.target) else: nil
  if target.isNil: target = firstControl(tree)
  result.cursor = -1
  for i, r in rows:
    result.lines.add r.text
    if not target.isNil and r.node == target and r.option >= 0 and
       r.option == indexOf(target):
      result.cursor = i
  result.stale = pp.plugins.sup.isStale(id)

proc send(pp: PluginPanes; id: string; n: ViewNode; t: Transition) =
  pp.plugins.sup.viewEvent(id, eventFor(n, t))
  inc pp.viewEventsSent

proc paneKey*(pp: PluginPanes; id, key: string): bool =
  ## A key on the focused plugin pane. The vocabulary's `applyKey` runs on the
  ## pushed tree's target node; when it handles the key, the transition goes
  ## to the plugin as `view-event`. An unhandled key is the terminal's.
  if pp.isNil or pp.plugins.isNil: return false
  let (known, kp) = keyPressOfCanonical(key.toLowerAscii)
  if not known: return false
  let tree = pp.treeOf(id)
  let st = pp.stateOf(id)
  var target = if st.target.len > 0: findNode(tree, st.target) else: nil
  if target.isNil: target = firstControl(tree)
  if target.isNil: return false
  let o = applyKey(target, kp)
  if not o.handled: return false
  pp.send(id, target, o.transition)
  true

proc activate(pp: PluginPanes; id: string; n: ViewNode; option: int): bool =
  ## A press on node `n` of pane `id` (on its option `option`, or -1): the
  ## node becomes the key target, its option is highlighted (or chosen, for
  ## `Tabs` and `Select`), and the node is activated — a list row activated,
  ## a checkbox toggled, a button pressed, a tab chosen — through `applyKey`'s
  ## own transition for Enter, sent as `view-event`.
  pp.stateOf(id).target = n.id
  if option >= 0:
    case n.kind
    of pkList, pkMenu: n.highlight = option
    of pkTabs:
      n.selected = option
      pp.send(id, n, trCommit)
      return true
    of pkSelect:
      n.selected = option
      n.highlight = option
      n.open = false
      pp.send(id, n, trCommit)
      return true
    of pkTable, pkTree: n.cursor = option
    else: discard
  let o = applyKey(n, KeyPress(key: kEnter))
  pp.send(id, n, if o.handled: o.transition else: trActivate)
  true

proc paneClick*(pp: PluginPanes; id: string; row: int): bool =
  ## A click on content row `row` of a plugin pane (the terminal's rows).
  if pp.isNil or pp.plugins.isNil: return false
  let rows = rowsOf(pp.treeOf(id))
  if row < 0 or row >= rows.len or rows[row].node.isNil: return false
  pp.activate(id, rows[row].node, rows[row].option)

proc paneClickNode*(pp: PluginPanes; id, nodeId: string; option = -1): bool =
  ## A click on the element drawing node `nodeId` of a plugin pane (its option
  ## `option`, or -1 for the node itself) — a window that draws the pushed
  ## tree as elements names the press by node, not by row. False for a node
  ## the pushed tree does not have, or an option out of its range.
  if pp.isNil or pp.plugins.isNil or nodeId.len == 0: return false
  let n = findNode(pp.treeOf(id), nodeId)
  if n.isNil: return false
  if option >= 0:
    let count =
      case n.kind
      of pkList, pkMenu, pkTabs, pkSelect: n.options.len
      of pkTable: n.rows.len
      else: -1
    if count >= 0 and option >= count: return false
  pp.activate(id, n, option)

proc sameDocument(a, b: string): bool =
  a == b or (a.len > 0 and b.len > 0 and
             a.extractFilename == b.extractFilename and
             (a.endsWith("/" & b) or b.endsWith("/" & a) or
              a.isAbsolute != b.isAbsolute))

type
  ItemRange = tuple[named, valid: bool; fromPos, toPos: int]

proc rangeOf(it: JsonNode): ItemRange =
  ## The range an item names (`from`/`to`, byte offsets in the text at the
  ## set's version). An item naming neither names none; one naming only one
  ## end, or a range that is not two non-negative integers in order, is
  ## malformed and is not drawn (nothing is guessed or clamped into a range).
  let f = it{"from"}
  let t = it{"to"}
  if f.isNil and t.isNil:
    return (named: false, valid: true, fromPos: 0, toPos: 0)
  if f.isNil or t.isNil or f.kind != JInt or t.kind != JInt:
    return (named: true, valid: false, fromPos: 0, toPos: 0)
  let a = f.getBiggestInt
  let b = t.getBiggestInt
  if a < 0 or b < a or b > high(int32):
    return (named: true, valid: false, fromPos: 0, toPos: 0)
  (named: true, valid: true, fromPos: int(a), toPos: int(b))

proc lineStarts(text: string): seq[int] =
  ## The byte offset each line starts at; line N (1-based) starts at
  ## `result[N - 1]`.
  result = @[0]
  for i in 0 ..< text.len:
    if text[i] == '\n':
      result.add i + 1

proc lineAt(starts: seq[int]; offset: int): int =
  ## The 1-based line holding byte `offset` (`lineStarts`' lines).
  max(1, starts.upperBound(offset))

proc markOf(it: JsonNode; line: int; plugin: string): SourceDecoration =
  (line: line, glyph: it{"glyph"}.getStr("◆"), text: it{"text"}.getStr(""),
   plugin: plugin)

proc judgeSet(pushed: PushedDecorations; plugin: string;
              timeline: VersionedDocument; timelined: bool;
              report: var StalenessReport;
              ahead: var bool): seq[SourceDecoration] =
  ## §11.4.5: what a set pushed against `pushed.version` draws on the
  ## document as it is now (`timeline`, or — `timelined` false — the document
  ## as recorded, at `InitialVersion`). See the header for the rules; every
  ## item judged is counted in `report` as a `pkPluginDecorations` result.
  ahead = false
  if pushed.items.isNil or pushed.items.kind != JArray:
    return
  let current = if timelined: timeline.version else: InitialVersion
  if current < pushed.version:
    # Computed against a text this document never had here. Not a stale
    # result to move: a result about another text.
    ahead = true
    return
  # Only a known version has a delta; a forgotten one drops every item,
  # through `reconcile` for a ranged item and as counted below otherwise.
  let known = not timelined or timeline.knows(pushed.version)
  var docLen = 0        # the text's length at `pushed.version`
  var moved = false     # whether the text changed since `pushed.version`
  if timelined and known:
    let delta = timeline.delta(pushed.version)
    docLen = delta.length
    moved = not delta.isIdentity
  var starts: seq[int]
  for it in pushed.items:
    if it.kind != JObject: continue
    let line = it{"line"}.getInt(0)
    if line <= 0: continue
    let r = rangeOf(it)
    if not r.valid: continue
    if not timelined:
      # Drawn as recorded: the set is about this text (`current` above), so
      # every item is drawn on the line it names.
      report.record(pkPluginDecorations, roApplied, drNotDropped)
      result.add markOf(it, line, plugin)
    elif not r.named:
      # A line is not a position in the text, so it cannot be moved: the item
      # is drawn while the text is as the plugin read it.
      if not known:
        report.record(pkPluginDecorations, roDropped, drVersionForgotten)
      elif moved:
        report.record(pkPluginDecorations, roDropped, drEvidenceEdited)
      else:
        report.record(pkPluginDecorations, roApplied, drNotDropped)
        result.add markOf(it, line, plugin)
    else:
      if known and r.toPos > docLen:
        continue   # a range outside the text it names: malformed, not drawn
      let verdict =
        try:
          timeline.reconcile(producerResult(pkPluginDecorations, pushed.version,
                                            docLen, r.fromPos, r.toPos),
                             report)
        except CatchableError:
          # `ReconcileError`/`VersionError`: the checks above make both
          # unreachable, and a plugin's message is never allowed to raise
          # into a front end's frame (§11.6: a plugin that fails cannot make
          # CodeTracer unusable). The item is not drawn.
          continue
      case verdict.outcome
      of roApplied:
        result.add markOf(it, line, plugin)
      of roMapped:
        if starts.len == 0:
          starts = lineStarts(timeline.text)
        result.add markOf(it, starts.lineAt(verdict.value.evidenceFrom),
                          plugin)
      of roDropped:
        discard

proc judgedKey(plugin, pushed, drawn: string): string =
  plugin & "\t" & pushed & "\t" & drawn

proc collectDecorations(pp: PluginPanes; document: string;
                        timeline: VersionedDocument;
                        timelined: bool): seq[SourceDecoration] =
  if pp.isNil or pp.plugins.isNil or pp.plugins.sup.isNil or document.len == 0:
    return
  let current = if timelined: timeline.version else: InitialVersion
  for s in pp.plugins.sup.slots.values:
    if not s.active or not s.enabled or s.sessionDisabled: continue
    for doc, pushed in s.decorations:
      if not sameDocument(doc, document): continue
      let key = judgedKey(s.id, doc, document)
      let seen = pp.judged.getOrDefault(key)
      if seen.serial == pushed.serial and seen.against == current and
         seen.timelined == timelined and pushed.serial != 0:
        result.add seen.marks
        continue
      var ahead = false
      let marks = judgeSet(pushed, s.id, timeline, timelined, pp.staleness,
                           ahead)
      if ahead:
        inc pp.setsAhead
      pp.judged[key] = JudgedSet(serial: pushed.serial, against: current,
                                 timelined: timelined, marks: marks)
      result.add marks

proc decorationsFor*(pp: PluginPanes; document: string;
                     timeline: VersionedDocument): seq[SourceDecoration] =
  ## Every running plugin's decorations for `document`, judged against the
  ## document's `timeline` — the front end's editing timeline for the text it
  ## draws (`EditingDocument.timeline`) — and moved or dropped by the edits
  ## made since each set's version (see the header). Items are
  ## `{"line": N, "text": "…", "glyph": "◆"}`, with an optional
  ## `"from"`/`"to"`; a document is the path the mirrored session names
  ## (`location.file`). A plugin whose breaker is open or that is disabled
  ## draws none (§11.7.5).
  pp.collectDecorations(document, timeline, timelined = true)

proc decorationsFor*(pp: PluginPanes; document: string): seq[SourceDecoration] =
  ## `decorationsFor` for a document drawn as recorded — a replay's source,
  ## which no edit has moved — at `InitialVersion`: a set computed at that
  ## version is drawn on the lines it names, and one computed against an
  ## edited text is not drawn.
  pp.collectDecorations(document, VersionedDocument(), timelined = false)

proc markersFor*(pp: PluginPanes; document: string): seq[SourceDecoration] =
  ## Every running plugin's declared `marker` surfaces for `document`, read
  ## from the tree the plugin last pushed for that surface. A marker surface
  ## is a `Table` whose columns are `file`, `line`, `glyph` and `text` (any
  ## order; `glyph` and `text` optional) — data, never code — one row per
  ## marked line. A surface the plugin did not declare as a marker is never
  ## read here (the supervisor refuses a view for an undeclared surface).
  if pp.isNil or pp.plugins.isNil or pp.plugins.sup.isNil or document.len == 0:
    return
  for s in pp.plugins.sup.slots.values:
    if not s.active or not s.enabled or s.sessionDisabled: continue
    for c in s.spec.parsed.manifest.contributions:
      if c.kind != ckMarker: continue
      let entry = s.views.getOrDefault(c.id)
      let t = entry.tree
      if t.isNil or t.kind != pkTable: continue
      let fileCol = t.columns.find("file")
      let lineCol = t.columns.find("line")
      let glyphCol = t.columns.find("glyph")
      let textCol = t.columns.find("text")
      if fileCol < 0 or lineCol < 0: continue
      for r in t.rows:
        if r.len <= max(fileCol, lineCol): continue
        if not sameDocument(r[fileCol], document): continue
        var line = 0
        try: line = parseInt(r[lineCol])
        except ValueError: continue
        if line <= 0: continue
        result.add (line: line,
                    glyph: (if glyphCol >= 0 and glyphCol < r.len: r[glyphCol]
                            else: "▶"),
                    text: (if textCol >= 0 and textCol < r.len: r[textCol]
                           else: ""),
                    plugin: s.id)
