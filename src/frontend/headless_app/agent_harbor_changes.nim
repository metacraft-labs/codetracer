## headless_app/agent_harbor_changes.nim -- one Changes panel per opened
## Agent Harbor session's tab, for the native front-ends that show them.
##
## A session's tab shows its activity or its changes
## (`agent_harbor_session_parts`); this keeps which
## part each tab shows and the `ChangesVM` behind the second. The panel is
## made and loaded when its tab first shows the changes, so a tab that never
## does asks the server for none; it is kept while the tab shows its activity
## again, read again when the tab returns to it, and disposed when the tab
## closes (`sync`, as `agent_harbor_timelines`
## keeps the timelines). A disposed panel's outstanding reads deliver nothing.
##
## Pure: native and JavaScript.

import std/tables

import isonim/core/owner
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/changes_vm
import ./agent_harbor_session_parts

export changes_vm, agent_harbor_session_parts

type
  OpenedPanel = object
    ## An opened session's changes: the panel's viewmodel, the reactive root
    ## it lives in, and whether its tab shows it now.
    vm: ChangesVM
    disposeRoot: proc()
    shown: bool
    rereading: bool
      ## Read again since it was last settled: the file the reader has open
      ## is still to be loaded for the new answer (`sync`).
    requestsTaken: int
      ## The panel's requests of its host answered so far (`takeRequest`).

  OpenedChanges* = ref object
    source: AgentHarborDataSource
    panels: Table[string, OpenedPanel]
      ## One per opened session whose changes were shown, by session id.

proc newOpenedChanges*(source: AgentHarborDataSource): OpenedChanges =
  ## The Changes panels of the tabs opened over `source`.
  OpenedChanges(source: source)

proc partOf*(changes: OpenedChanges; id: string): SessionPart =
  ## The part session `id`'s tab shows: its activity until `show` says else.
  if not changes.isNil and changes.panels.getOrDefault(id).shown: spChanges
  else: spActivity

proc changesOf*(changes: OpenedChanges; id: string): ChangesVM =
  ## Session `id`'s changes, nil until its tab first showed them.
  if changes.isNil: nil else: changes.panels.getOrDefault(id).vm

proc show*(changes: OpenedChanges; id: string; part: SessionPart): bool =
  ## Session `id`'s tab shows `part`; true when that changed it. The changes'
  ## first showing makes the panel and loads it; a later one reads it again,
  ## keeping what the reader set, so a running session's changes are the
  ## newest and a failed read is tried again. A read still out is waited for.
  if changes.isNil or id.len == 0 or changes.partOf(id) == part: return false
  if id notin changes.panels:
    var made = OpenedPanel()
    let source = changes.source
    # Detached, as a timeline is: a panel lives until its tab closes.
    createDetachedRoot proc(disposeRoot: proc()) =
      made.disposeRoot = disposeRoot
      made.vm = newChangesVM(source, ReviewScope(sessionId: id))
      made.vm.load()
    changes.panels[id] = made
  elif part == spChanges and changes.panels[id].vm.state.val in {asReady, asError}:
    changes.panels[id].vm.restart()
    changes.panels[id].rereading = true
  changes.panels[id].shown = part == spChanges
  true

proc takeRequest*(changes: OpenedChanges; id: string): string =
  ## What session `id`'s panel asked of its host since the last call, said as
  ## why it was not done, "" for nothing: opening a file in the editor, the
  ## Tests panel and a test's recording are not wired for an Agent Harbor
  ## session yet, so the press says so instead of doing nothing.
  if changes.isNil or id notin changes.panels: return ""
  let vm = changes.panels[id].vm
  let asked = vm.editorRequests.val + vm.testsRequests.val + vm.traceRequests.val
  if asked == changes.panels[id].requestsTaken: return ""
  changes.panels[id].requestsTaken = asked
  NotFromChangesYetText

proc anyOpen*(changes: OpenedChanges): bool =
  ## Some opened session has a Changes panel.
  not changes.isNil and changes.panels.len > 0

proc drop(changes: OpenedChanges; id: string) =
  var panel: OpenedPanel
  if not changes.panels.pop(id, panel): return
  panel.vm.dispose()
  panel.disposeRoot()

proc reopenFile(panel: var OpenedPanel) =
  ## After a re-read settled: the file the reader had open is loaded again,
  ## since a re-read drops every file's diff but keeps the choice.
  if not panel.rereading or panel.vm.state.val notin {asReady, asError}: return
  panel.rereading = false
  let path = panel.vm.selectedFile.val
  if path.len > 0 and panel.vm.fileDiff(path).state == fdNotLoaded:
    panel.vm.loadFile(path)

proc sync*(changes: OpenedChanges; strip: SessionTabStripVM) =
  ## Drops the panel of every session that has no tab in `strip` any more,
  ## and finishes the re-reads of the others.
  if changes.isNil or strip.isNil: return
  var opened, gone: seq[string]
  for tab in strip.tabs: opened.add tab.id
  for id in changes.panels.keys:
    if id notin opened: gone.add id
  for id in gone: changes.drop(id)
  for panel in changes.panels.mvalues: panel.reopenFile()

proc clear*(changes: OpenedChanges) =
  ## Drops every panel (the host closes).
  if changes.isNil: return
  var ids: seq[string]
  for id in changes.panels.keys: ids.add id
  for id in ids: changes.drop(id)
