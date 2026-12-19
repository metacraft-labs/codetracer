## test_plat64_pointer_keymap.nim — Input-Routing-And-Keymaps.md §5.1 and §4: a
## pointer gesture on an element resolves through the one resolver, a user's row
## overrides the base's, the overlays' rows live in their pushed layers, and a
## pointer row is reported as any other row of a user's file.
##
## No mocks: the shipped four bases, the shipped router, a user file parsed by the
## shipped loader.

import std/[strutils, unittest]

import ../../keymap/[base_keymaps, context_keys, editing_keymap, keymap_router,
                     operation_catalogue, overlay_rows, pointer_rows, user_keymap]
import ../../viewmodels/product_mode
import ../../../../common/key_names

const
  Terminal = KeyDelivery(frontEnd: feTerminal, platform: pkLinux,
                         keyProtocol: kpLegacy)
  Desktop = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                        keyProtocol: kpNative)

proc pathOf(paneKind: string; kind: ElementKind): ScopePath =
  @[element(ekWindow, "window"), pane(paneKind), element(kind, "")]

proc facts(): SessionFacts =
  SessionFacts(product: pmDebug, replayLoaded: true,
               editor: sourceViewFacts())

proc opOf(router: KeymapRouter; paneKind: string; kind: ElementKind;
          gesture: string): string =
  let res = router.routePointer(facts(), pathOf(paneKind, kind), nmNormal, gesture)
  if res.kind == erOperation: res.operation else: ""

suite "§5.1: a gesture on an element":
  test "isPointerChord knows a gesture, with its modifiers or not":
    check isPointerChord("Click")
    check isPointerChord("Ctrl+Click")
    check pointerGesture(prPrimary, true, false, false) == "Ctrl+Click"
    check pointerGesture(prSecondary, true, true, true) == "Ctrl+Shift+Alt+RightClick"
    check pointerGesture(prMiddle, false, false, false) == "MiddleClick"
    check isPointerChord("Ctrl+Alt+MiddleClick")
    check not isPointerChord("Enter")
    check not isPointerChord("Ctrl+c")
    check normalizeChord("ctrl+click") == "Ctrl+Click"
    check normalizeChord("alt+rightclick") == "Alt+RightClick"

  test "every base declares each element's gesture":
    for base in BaseKeymap:
      let r = initKeymapRouter(base, Desktop)
      check opOf(r, "calltrace", ekRow, "Click") == "calltrace.go-to-call"
      check opOf(r, "calltrace", ekToggle, "Click") == "calltrace.toggle-call"
      check opOf(r, "calltrace", ekRow, "DoubleClick") == "calltrace.go-to-call"
      check opOf(r, "calltrace", ekRow, "RightClick") == "context-menu.open"
      check opOf(r, "eventLog", ekRow, "Click") == "event-log.jump"
      check opOf(r, "eventLog", ekRow, "RightClick") == "event-log.show-content"
      check opOf(r, "eventLog", ekHeader, "Click") == "event-log.sort"
      check opOf(r, "state", ekRow, "Click") == "variables.toggle-expand"
      check opOf(r, "fileTree", ekRow, "Click") == "file-tree.activate"
      check opOf(r, "fileTree", ekRow, "RightClick") == "context-menu.open"

  test "the element's kind and pane scope a row":
    let r = initKeymapRouter(bkCua, Desktop)
    check opOf(r, "eventLog", ekToggle, "Click") == ""
    check opOf(r, "calltrace", ekHeader, "Click") == ""
    check opOf(r, "calltrace", ekRow, "Ctrl+Click") == ""

  test "a divider's double-click equalizes its container, and nothing else on it acts":
    ## Layout-Gestures §5.5 on the desktop: a `divider` outside every pane
    ## (the layout's chrome scope). Its single clicks run nothing, so the
    ## presses that make up the double-click do nothing of their own (the
    ## desktop hit-tests a divider for a double-click only: a right press on
    ## a splitter stays GoldenLayout's, as before).
    for base in BaseKeymap:
      let r = initKeymapRouter(base, Desktop)
      check opOf(r, "layout", ekDivider, "DoubleClick") == "layout.equalize"
      check opOf(r, "layout", ekDivider, "Click") == ""

  test "a gesture is no key: a keyboard route never reaches a pointer row":
    var r = initKeymapRouter(bkCua, Desktop)
    let res = r.route(facts(), pathOf("calltrace", ekRow), nmNormal, "Click", 0)
    check res.kind != erOperation

suite "§4.3: configuration populates the pointer keymap":
  const File = """[
    { "key": "ctrl+click", "command": "debugger.step-over",
      "when": "paneKind == calltrace && elementKind == row" },
    { "key": "click", "command": "debugger.step-into",
      "when": "paneKind == eventLog && elementKind == row" }
  ]"""

  test "a user's row beats the base's, in its scope only":
    let r = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap(File))
    check r.errors.len == 0
    check opOf(r, "calltrace", ekRow, "Ctrl+Click") == "debugger.step-over"
    check opOf(r, "calltrace", ekRow, "Click") == "calltrace.go-to-call"
    check opOf(r, "eventLog", ekRow, "Click") == "debugger.step-into"
    check opOf(r, "eventLog", ekHeader, "Click") == "event-log.sort"

  test "the answer says the row is the user's":
    let r = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap(File))
    let res = r.routePointer(facts(), pathOf("calltrace", ekRow), nmNormal,
                             "Ctrl+Click")
    check res.layer.startsWith("user:")
    check r.routePointer(facts(), pathOf("calltrace", ekRow), nmNormal,
                         "Click").layer.startsWith("base:")

  test "a terminal with no extended keys can still deliver a gesture":
    let r = initKeymapRouter(bkCua, Terminal, user = parseUserKeymap(File))
    check r.errors.len == 0
    check opOf(r, "calltrace", ekRow, "Ctrl+Click") == "debugger.step-over"

  test "a removal takes a gesture's row out":
    let r = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap("""[
      { "key": "click", "command": "-event-log.jump" }
    ]"""))
    check opOf(r, "eventLog", ekRow, "Click") == ""

  test "a user's pointer row over a base row is listed as a shadow (IR-4)":
    let r = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap(File))
    var seen = false
    for s in r.shadows:
      if s.shadowedOperation == "event-log.jump": seen = true
    check seen

suite "§4.1: the overlays' rows":
  test "an overlay's rows hold only while its layer is pushed":
    var r = initKeymapRouter(bkCua, Desktop)
    let path = @[element(ekWindow, "window")]
    check r.route(facts(), path, nmNormal, "Up", 0).operation !=
      "menu.focus-previous"
    discard r.pushLayer(MenuTable, "window", "")
    check r.route(facts(), path, nmNormal, "Up", 0).operation ==
      "menu.focus-previous"
    check r.route(facts(), path, nmNormal, "Down", 0).operation == "menu.focus-next"
    check r.route(facts(), path, nmNormal, "Right", 0).operation == "menu.enter-folder"
    check r.route(facts(), path, nmNormal, "Left", 0).operation == "menu.leave-folder"
    check r.route(facts(), path, nmNormal, "Enter", 0).operation == "menu.accept"
    check r.route(facts(), path, nmNormal, "Esc", 0).operation == "menu.close"

  test "every base carries them":
    for base in BaseKeymap:
      var r = initKeymapRouter(base, Desktop)
      discard r.pushLayer(ContentViewTable, "window", "")
      let path = @[element(ekWindow, "window")]
      check r.route(facts(), path, nmNormal, "q", 0).operation == "content-view.close"
      check r.route(facts(), path, nmNormal, "PageUp", 0).operation == "content-view.page-up"

  test "a user can rebind a menu's key":
    var r = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap("""[
      { "key": "ctrl+n", "command": "menu.focus-next" }
    ]"""))
    discard r.pushLayer(MenuTable, "window", "")
    check r.route(facts(), @[element(ekWindow, "window")], nmNormal, "Ctrl+n", 0).operation ==
      "menu.focus-next"

  test "the row tables hold what they claim":
    check OverlayRows.len > 0
    check PointerRows.len > 0
    for row in PointerRows: check row.table == PointerTable

suite "the Video Player's own rows (Visual-Replay.md § Keyboard Shortcuts)":
  # The pane's keys, its picker's `Escape` and the terminal's magnifier, each a
  # row every base carries; a key resolved with the pane focused, and with the
  # pane's layers pushed as each front-end pushes them while they are open.
  let player = @[element(ekWindow, "window"), pane("videoPlayer")]

  proc keyOp(r: var KeymapRouter; path: ScopePath; key: string): string =
    let res = r.route(facts(), path, nmNormal, key, 0)
    if res.kind != erOperation: ""
    elif res.argument.len > 0: res.operation & "(" & res.argument & ")"
    else: res.operation

  test "every base sends the player's keys to its operations":
    for base in BaseKeymap:
      var r = initKeymapRouter(base, Desktop)
      check r.keyOp(player, "Space") == "video-player.toggle-play"
      check r.keyOp(player, "k") == "video-player.toggle-play"
      check r.keyOp(player, "j") == "video-player.rewind"
      check r.keyOp(player, "l") == "video-player.fast-forward"
      check r.keyOp(player, "Left") == "video-player.step-frame-back"
      check r.keyOp(player, "Right") == "video-player.step-frame-forward"
      check r.keyOp(player, "Shift+Left") == "video-player.step-draw-back"
      check r.keyOp(player, "Shift+Right") == "video-player.step-draw-forward"
      check r.keyOp(player, "Home") == "video-player.jump-start"
      check r.keyOp(player, "End") == "video-player.jump-end"
      check r.keyOp(player, "p") == "video-player.toggle-picker"

  test "Escape is the picker's only while its layer is pushed":
    var r = initKeymapRouter(bkCua, Desktop)
    check r.keyOp(player, "Esc") != "video-player.cancel-picker"
    r.syncOwnedLayers("videoPlayer", [(VideoPickerTable, "PICKER")])
    check r.keyOp(player, "Esc") == "video-player.cancel-picker"
    # Elsewhere the picker's layer is not on the path.
    check r.keyOp(@[element(ekWindow, "window"), pane("eventLog")], "Esc") !=
      "video-player.cancel-picker"
    r.syncOwnedLayers("videoPlayer", [])
    check r.keyOp(player, "Esc") != "video-player.cancel-picker"

  test "the magnifier's layer takes the arrows, Enter and p over the pane's":
    var r = initKeymapRouter(bkCua, Terminal)
    r.syncOwnedLayers("videoPlayer", [(VideoPickerTable, "PICKER"),
                                      (VideoMagnifierTable, "PICKER")])
    check r.keyOp(player, "Left") == "video-player.move-magnifier-left(1)"
    check r.keyOp(player, "Right") == "video-player.move-magnifier-right(1)"
    check r.keyOp(player, "Up") == "video-player.move-magnifier-up(1)"
    check r.keyOp(player, "Down") == "video-player.move-magnifier-down(1)"
    check r.keyOp(player, "Shift+Left") == "video-player.move-magnifier-left(8)"
    check r.keyOp(player, "Shift+Up") == "video-player.move-magnifier-up(8)"
    check r.keyOp(player, "Enter") == "video-player.commit-pick"
    check r.keyOp(player, "Esc") == "video-player.cancel-picker"
    check r.keyOp(player, "p") == "video-player.cancel-picker"
    # Closing the magnifier leaves the picker's layer as it was.
    r.syncOwnedLayers("videoPlayer", [(VideoPickerTable, "PICKER")])
    check r.keyOp(player, "Left") == "video-player.step-frame-back"

  test "a user's row rebinds a player key":
    var r = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap("""[
      { "key": "j", "command": "video-player.jump-start",
        "when": "paneKind == videoPlayer" }
    ]"""))
    check r.keyOp(player, "j") == "video-player.jump-start"

  test "the Visual Replay panes' presses are the pointer keymap's":
    for base in BaseKeymap:
      let r = initKeymapRouter(base, Desktop)
      check opOf(r, "videoPlayer", ekValue, "Click") == "video-player.select-pixel"
      check opOf(r, "pixelHistory", ekRow, "Click") == "pixel-history.activate"
      check opOf(r, "videoPlayer", ekButton, "Click") == ""

  test "every pane's row press is the pointer keymap's":
    for base in BaseKeymap:
      let r = initKeymapRouter(base, Desktop)
      check opOf(r, "pointList", ekRow, "Click") == "point-list.select"
      check opOf(r, "terminalOutput", ekRow, "Click") == "terminal-output.jump-to-write"
      check opOf(r, "vcs", ekRow, "Click") == "vcs.open-file-diff"
      check opOf(r, "vcs", ekToggle, "Click") == "vcs.toggle-commit"
      check opOf(r, "search", ekRow, "Click") == "search.open-result"
      check opOf(r, "requests", ekRow, "Click") == "requests.select"
      check opOf(r, "lowLevelCode", ekRow, "Click") == "low-level.go-to-source-line"
      check opOf(r, "lowLevelCode", ekToggle, "Click") == "low-level.toggle-sync"
      check opOf(r, "verification", ekRow, "Click") == "verification.go-to-source"
      check opOf(r, "constraints", ekRow, "Click") == "constraints.go-to-source"
      check opOf(r, "editor", ekValue, "Ctrl+Click") == "scratchpad.add-value"
      check opOf(r, "editor", ekValue, "Click") == ""
