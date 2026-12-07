## test_plat64_reachability.nim — Input-Routing-And-Keymaps.md §9 IR-2: EVERY
## OPERATION IS REACHABLE: bound in some keymap, offered by an element, or on a
## menu. The census runs over the shipped tables. An unreachable operation is
## LISTED below with the reason, not counted: a new one fails this suite by name,
## and one that became reachable fails it too, so the list only tells the truth.
##
## Set `PLAT64_CENSUS_OUT` to a path to have the census written there (the spec's
## published copy is generated this way).
##
## No mocks: the catalogue, the four bases, the click inventory, the context
## menus' table, the product menu and the session activity timeline's press
## operations are the shipped data.

import std/[algorithm, os, sets, strutils, unittest]

import codetracer_embed
import ../../headless_app/pane_clicks
import ../../viewmodel/keymap/[base_keymaps, client_actions, editing_keymap,
                               operation_catalogue]
import ../../viewmodel/viewmodels/product_menu
import ../../viewmodel/viewmodels/transport_icons
from ../../viewmodel/views/agent_harbor_activity_words import ActivityPressOperations

const
  OnlyByName = [
    # Reached by a hosted pane's row (`runPaneOperation`) or a user's row, with no
    # default chord and no element on any drawn surface yet.
    "frame-viewer.go-to-frame", "frame-viewer.next-frame",
    "frame-viewer.previous-frame", "file-tree.open", "file-tree.toggle-folder",
    "history.seek-to-tick", "variables.load-more",
  ]
    ## The operations a hosted editor binds by name.

  NoSurfaceYet = [
    # `ClientAction`s no menu, toolbar or element of the shared chrome offers, and
    # operations with no default chord: a user's row or the terminal's `:` line is
    # how they are reached today. Each is a surface to add, or a member to retire.
    "app.suspend", "build.compile", "build.run-program-in-current-tab",
    "build.run-static",
    "flow.loop-level-at-position", "flow.zoom-loop-in", "flow.zoom-loop-out",
    "help.about", "help.check-key-delivery", "help.suggest-feature",
    "help.user-manual", "layout.load", "layout.new-event-log",
    "layout.new-full-calltrace", "layout.new-horizontal-group",
    "layout.new-state", "layout.new-terminal", "layout.new-vertical-group",
    "layout.save", "layout.switch-debug-wide", "layout.switch-edit-normal",
    # The tiling gestures: catalogued for the palette and users' rows; the
    # front ends' default chords and arrange mode come with their bindings.
    "layout.focus-last", "layout.next-tab", "layout.previous-tab",
    "layout.move-left", "layout.move-right", "layout.move-up",
    "layout.move-down", "layout.move-to-edge-left",
    "layout.move-to-edge-right", "layout.move-to-edge-up",
    "layout.move-to-edge-down", "layout.swap-left", "layout.swap-right",
    "layout.swap-up", "layout.swap-down", "layout.swap-next",
    "layout.grow-left", "layout.grow-right", "layout.grow-up",
    "layout.grow-down", "layout.shrink-left", "layout.shrink-right",
    "layout.shrink-up", "layout.shrink-down", "layout.split-out-right",
    "layout.split-out-down", "layout.toggle-axis", "layout.toggle-tabbed",
    "layout.zoom", "layout.zoom-window", "layout.equalize",
    "layout.equalize-all", "layout.rotate", "layout.rotate-back",
    "layout.reverse", "layout.dock-toggle", "layout.move-pane-to-new-window",
    "layout.arrange-mode", "layout.undo", "layout.redo",
    "palette.fixed-search", "preferences.options", "search.replace-in-files",
    # the desktop palette's developer setting and keymap choices
    "preferences.toggle-shared-editor", "preferences.keymap-cua",
    "preferences.keymap-emacs", "preferences.keymap-vim",
    "preferences.keymap-kakoune",
    # the desktop palette's formatted source view
    "view.toggle-formatted-source",
    "session.debug", "session.load-trace", "session.new-file",
    "session.open-folder", "session.open-recent", "session.record-from-launch",
    "session.save", "session.save-all", "session.save-as",
    "session.switch-to-debug", "session.switch-to-edit", "session.trace",
    "table.resize-column", "tests.open-in-current-tab", "tests.open-in-new-tab",
    "tests.run-test", "tests.run-test-in-current-tab",
    "view.editor-theme-0", "view.next-point-in-time",
    "view.preview-multiline", "view.preview-none", "view.preview-single-line",
    "view.previous-point-in-time", "view.source-code", "view.start-window",
    "view.theme-0", "view.theme-2",
    # The omnibox composer's presses. Its elements carry them
    # (`agent_harbor_composer_words`) in the story hosts' composer, which
    # this census does not read (it counts the shell's surfaces); off this
    # list once the composer replaces the omnibox's agent mode.
    "composer.add-context", "composer.cite", "composer.recall", "composer.retry",
    "composer.send-again", "composer.stop",
    # The omnibox result commands' presses (`agent_harbor_results_words`):
    # `+N more` and the way back, in the story hosts' results, as above.
    "results.all", "results.more",
    # The suggested-actions block's presses (`agent_harbor_suggested_actions_words`,
    # P2c study D59): presses only in this step, in the story hosts' timeline.
    "suggested-actions.approve", "suggested-actions.dismiss", "suggested-actions.toggle",
    # The control center's presses (`agent_harbor_control_center_words`, P2c
    # study D64-D70): its mode, the initiative a launch is for, and a waiting
    # session's row, pressed in the story hosts; its keys walk the rows.
    "control-center.launch-for", "control-center.new-initiative",
    "control-center.new-task", "control-center.open-session",
  ]

proc bound(): HashSet[string] =
  result = initHashSet[string]()
  for base in BaseKeymap:
    for b in keymapOf(base).keymap.bindings:
      result.incl b.operation

proc offered(): HashSet[string] =
  result = initHashSet[string]()
  for (_, op) in ClickOperations: result.incl op
  for a in ContextAction: result.incl ContextActionOperations[a]
  for c in TransportControls:
    result.incl splitOperation(operationOfClientAction(c.clientAction)).name
  # The session activity timeline's presses: its elements carry them (a line
  # that opens, a detail's Copy, the unseen chip, Retry), and the three story
  # hosts draw the timeline and route them (StoryBook's
  # `stories/dom_activity_presses`, GPUI's `ah_stories.activityPresses`, the
  # terminal's `ah_tui_stories.pressActivity`).
  for op in ActivityPressOperations: result.incl op

proc onMenu(): HashSet[string] =
  result = initHashSet[string]()
  for (_, it) in productMenuTree("codetracer").actionItems():
    let op = operationOfClientAction(it.action)
    if op.len > 0: result.incl splitOperation(op).name

proc census(): tuple[bound, offered, menu: int; unreachable: seq[string]] =
  let b = bound()
  let e = offered()
  let m = onMenu()
  for o in Catalogue:
    if o.name in b: inc result.bound
    elif o.name in e: inc result.offered
    elif o.name in m: inc result.menu
    elif o.name notin OnlyByName: result.unreachable.add o.name
  result.unreachable.sort()

suite "IR-2: the reachability census":
  test "every operation is reachable, or listed here":
    let c = census()
    let text = "catalogued: " & $Catalogue.len & "\nbound in a base: " & $c.bound &
      "\noffered by an element: " & $c.offered & "\non a menu: " & $c.menu &
      "\nreached by name only: " & $OnlyByName.len &
      "\nunreachable:\n  " & c.unreachable.join("\n  ") & "\n"
    checkpoint(text)
    let target = getEnv("PLAT64_CENSUS_OUT")
    if target.len > 0: writeFile(target, text)
    var known = @NoSurfaceYet
    known.sort()
    if c.unreachable != known:
      for u in c.unreachable:
        if u notin known: checkpoint("newly unreachable: " & u)
      for k in known:
        if k notin c.unreachable: checkpoint("reachable now, take it off the list: " & k)
    check c.unreachable == known
    check c.bound + c.offered + c.menu + OnlyByName.len + known.len == Catalogue.len

  test "the list of named-only operations holds no stale name":
    for name in OnlyByName:
      check isCatalogued(name)
      check name notin bound()
