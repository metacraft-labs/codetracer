## test_plugin_protocol_schema.nim — pins the plugin protocol's wire format
## (Extensibility-Model.md §11.4), owned by `plugin_host/protocol.nim`.
##
## Pure: no process, no session, no stand-in of any kind. A change to the wire
## — a message type added or renamed, the framing's byte order, a limit, the
## view codec — turns a case here red, so it is a decision rather than drift.

import std/[json, sequtils, strutils, tables, unittest]

import plugin_host/protocol
import ../../../../common/view_vocabulary/vocabulary
import ../../../../common/key_names

suite "§11.4.1: framing":

  test "a frame is a 4-byte big-endian length, then the JSON":
    let f = encodeFrame("""{"type":"ping"}""")
    check f.len == 4 + 15
    check f[0 .. 3] == "\x00\x00\x00\x0f"
    check f[4 .. ^1] == """{"type":"ping"}"""

  test "frames split across reads come out whole, in order":
    var r: FrameReader
    let a = encodeFrame("one")
    let b = encodeFrame("two")
    let all = a & b
    var got: seq[string]
    for i in 0 ..< all.len:
      r.feed($all[i])
      var frame: string
      while r.next(frame) == fsFrame:
        got.add frame
    check got == @["one", "two"]
    check r.buffered == 0

  test "a frame over 4 MiB is refused on both sides":
    check MaxProtocolFrameBytes == 4 * 1024 * 1024
    check encodeFrame(newString(MaxProtocolFrameBytes + 1)) == ""
    var r: FrameReader
    let n = MaxProtocolFrameBytes + 1
    r.feed(chr((n shr 24) and 0xff) & chr((n shr 16) and 0xff) &
           chr((n shr 8) and 0xff) & chr(n and 0xff))
    var frame: string
    check r.next(frame) == fsOversize

  test "a frame of several MiB is written and read back whole, on every backend":
    # Up to the cap, a frame's size is the sender's business, and the hosts
    # that run the wire on the JavaScript backend (the desktop's main
    # process, `ct host`) send large ones: a mirrored batch carries the
    # stop's locals, and a module's include `__builtins__`. There, appending
    # the payload with `add` was one call with a byte per argument and threw
    # past ~100 000 bytes, so the batch was never sent and the plugin's mirror
    # stopped at the revision before it (codetracer-pm issues/
    # 2026-11-24-under-ct-host-a-plugins-mirror-never-learns-what-a-step-changed.md).
    let big = "x".repeat(3 * 1024 * 1024)
    let msg = %*{"type": "signal-batch", "session": "s", "revision": 7,
                 "batch": [{"key": "store.locals.locals", "value": big}]}
    let frame = encodeMessage(msg)
    let payload = $msg
    check frame.len == 4 + payload.len
    # Read back from ONE chunk of the whole frame (a pipe hands over as much
    # as it has), then from a second frame split in two large chunks.
    var r: FrameReader
    r.feed(frame)
    var got: string
    check r.next(got) == fsFrame
    check got.len == payload.len
    check parseJson(got)["batch"][0]["value"].getStr.len == big.len
    let half = frame.len div 2
    r.feed(frame[0 ..< half])
    check r.next(got) == fsIncomplete
    r.feed(frame[half .. ^1])
    check r.next(got) == fsFrame
    check got == payload
    check r.buffered == 0

suite "§11.4.4: the message set":

  test "host to process":
    check @HostToProcessTypes == @["hello", "signal-snapshot", "signal-batch",
      "view-event", "invoke", "query", "cancel", "activate", "deactivate",
      "settings-changed", "layer-popped", "ping", "shutdown"]

  test "process to host":
    check @ProcessToHostTypes == @["hello", "activated", "activation-failed",
      "action", "publish-batch", "view", "view-patch", "decorations", "status",
      "enablement", "context", "push-layer", "pop-layer", "ack", "answer",
      "rows", "done", "error", "log", "progress", "pong"]

  test "every message but hello and pong must name a registered plugin":
    let reg = @["acme.a"]
    check violation(%*{"type": "pong"}, reg) == ""
    check violation(%*{"type": "ack", "plugin": "acme.a", "id": "r1"}, reg) == ""
    check violation(%*{"type": "ack", "id": "r1"}, reg).contains("names no plugin")
    check violation(%*{"type": "ack", "plugin": "acme.b", "id": "r1"},
                    reg).contains("did not register")
    check violation(%*{"type": "teleport", "plugin": "acme.a"},
                    reg).contains("unknown message type")
    check violation(%*{"type": "view", "plugin": "acme.a"},
                    reg).contains("without 'surface'")
    check violation(%*[1, 2], reg).contains("not a JSON object")

suite "§11.4.2, §11.4.3: the handshake":

  test "the host's hello carries the protocol, the front-end and the features":
    let h = hostHello("1.2.3", "tui", "linux-amd64", @["x"])
    check h["protocol"]["major"].getInt == ProtocolMajor
    check h["host"]["frontEnd"].getStr == "tui"

  test "a matching process hello is accepted":
    let p = processHello("acme", @[("acme.a", "1.0.0"), ("acme.b", "1.0.0")])
    let c = checkProcessHello(p, "acme", @["acme.a", "acme.b"])
    check c.ok
    check c.pluginIds == @["acme.a", "acme.b"]

  test "a plugin missing from either side is a load error naming it":
    let p = processHello("acme", @[("acme.a", "1.0.0"), ("acme.x", "1.0.0")])
    let c = checkProcessHello(p, "acme", @["acme.a", "acme.b"])
    check not c.ok
    check c.problems.anyIt(it.contains("'acme.b'") and it.contains("does not register"))
    check c.problems.anyIt(it.contains("'acme.x'") and it.contains("no manifest"))

  test "a major version outside the host's range names the plugin and both versions":
    var p = processHello("acme", @[("acme.a", "1.0.0")])
    p["protocol"]["major"] = %2
    let c = checkProcessHello(p, "acme", @["acme.a"])
    check not c.ok
    check c.problems[0].contains("acme.a")
    check c.problems[0].contains("2.x")
    check c.problems[0].contains("1..1")

suite "§11.4.5: epochs":

  test "an answer is current only at the same session and position":
    let a = Epoch(session: "s", position: 4, revision: 9)
    check samePosition(a, Epoch(session: "s", position: 4, revision: 12))
    check not samePosition(a, Epoch(session: "s", position: 5, revision: 9))
    check not samePosition(a, Epoch(session: "t", position: 4, revision: 9))
    check epochFrom(a.toJson) == a

suite "§11.4.4 view trees and §11.4.7 limits":

  test "a view tree round-trips through the codec":
    let tree = viewTreeNode("root", "Root", @[
      viewText("t", "hello"), viewButton("b", "Go", disabled = true),
      viewList("l", @[ViewOption(id: "x", label: "X")]),
      viewTable("tb", @["a", "b"], @[@["1", "2"]]),
      viewProgress("p", 40)], expanded = true)
    let back = decodeViewTree(tree.toJson)
    check back.error == ""
    check back.nodes == 6
    check back.tree.toJson == tree.toJson

  test "a tree over 20,000 nodes is refused":
    check MaxViewNodes == 20_000
    var kids: seq[ViewNode]
    for i in 0 .. MaxViewNodes: kids.add viewText("n" & $i, "")
    let dec = decodeViewTree(viewTreeNode("r", "r", kids).toJson)
    check dec.error.contains("more than 20000 nodes")

  test "a third-party native view is refused (§11.11, answered 2026-11-20)":
    let dec = decodeViewTree(nativeEscape("e", "terminal", "editor").toJson)
    check dec.error.contains("native view")

  test "a patch replaces the node with that id, and is held to the budget":
    let tree = viewTreeNode("root", "Root", @[viewText("a", "old")])
    let patched = applyViewPatch(tree, %*[{"id": "a",
      "node": viewText("a", "new").toJson}])
    check patched.error == ""
    check patched.tree.children[0].text == "new"
    check applyViewPatch(tree, %*[{"id": "nope", "node": viewText("x", "").toJson}]).error.contains("does not have")

  test "the §11.4.7 limits are the spec's starting points":
    check MaxMessagesPerSecond == 500
    check MaxMessageBurst == 2000
    check MaxDecorationsPerDocument == 10_000
    check MaxLayersPerPlugin == 4
    check MaxContextKeysPerPlugin == 64
    check AckBudgetMs == 50
    check InputDeadlineMs == 500

suite "§11.7.2: bindings and when clauses":

  test "a when clause is a conjunction of context keys and negations":
    var ctx = initTable[string, bool]()
    ctx["a"] = true
    check evalWhen("", ctx)
    check evalWhen("a", ctx)
    check not evalWhen("b", ctx)
    check evalWhen("a && !b", ctx)
    check not evalWhen("a && b", ctx)
    check evalWhen("!!a", ctx)

suite "§11.4.1: the frame cap is inclusive":

  test "a frame of exactly 4 MiB is written and read; one byte more is not":
    # The cap is the largest frame allowed, not the first one refused: a
    # plugin that fills a frame to the limit must not be cut off at it.
    let payload = newString(MaxProtocolFrameBytes)
    let f = encodeFrame(payload)
    check f.len == MaxProtocolFrameBytes + 4
    var r: FrameReader
    r.feed(f[0 ..< 4])
    var frame: string
    # The length alone is not oversize; the payload is simply not there yet.
    check r.next(frame) == fsIncomplete
    r.feed(f[4 .. ^1])
    check r.next(frame) == fsFrame
    check frame.len == MaxProtocolFrameBytes
    check r.buffered == 0

suite "§11.4.5: an epoch read from anything else":

  test "an epoch that is missing, or not an object, is at no position":
    for n in [JsonNode(nil), newJNull(), %*[1, 2], %"s", %*{}]:
      let e = epochFrom(n)
      check e.session == ""
      check e.position == -1
      check e.revision == -1
    # An epoch is never current at "no position" by accident: a real one
    # starts at position 0.
    check not samePosition(epochFrom(nil), Epoch(session: "", position: 0))

suite "§11.4.2: the handshake's refusals name what was wrong":

  test "a first message that is not a hello is refused":
    let c = checkProcessHello(%*{"type": "activated", "plugin": "acme.a"},
                              "acme", @["acme.a"])
    check not c.ok
    check c.problems.len == 1
    check c.problems[0].contains("'acme'")
    check c.problems[0].contains("not a hello")
    check c.pluginIds.len == 0
    check not checkProcessHello(nil, "acme", @["acme.a"]).ok
    check not checkProcessHello(%*["hello"], "acme", @["acme.a"]).ok

  test "a process that says it is another package is refused, naming both":
    let p = processHello("other", @[("acme.a", "1.0.0")])
    let c = checkProcessHello(p, "acme", @["acme.a"])
    check not c.ok
    check c.problems.len == 1
    check c.problems[0].contains("'acme'")
    check c.problems[0].contains("'other'")

  test "the process's features are read, and a hello without any has none":
    let p = processHello("acme", @[("acme.a", "1.0.0")], @["autoAck", "x.y"])
    let c = checkProcessHello(p, "acme", @["acme.a"])
    check c.ok
    check c.features == @["autoAck", "x.y"]
    check checkProcessHello(processHello("acme", @[("acme.a", "1.0.0")]),
                            "acme", @["acme.a"]).features.len == 0

suite "§11.4.4: every required field, by name":

  test "each attributed message type is a violation without each of its fields":
    # The expectations are written out rather than read from
    # `RequiredFields`: a loop over the table it checks agrees with any edit
    # made to that table, a dropped field included.
    let expected = @[
      ("activated", @["plugin"]),
      ("activation-failed", @["plugin", "reason"]),
      ("action", @["plugin", "vm", "action"]),
      ("publish-batch", @["plugin", "viewModel", "batch", "epoch"]),
      ("view", @["plugin", "surface", "tree"]),
      ("view-patch", @["plugin", "surface", "patch"]),
      ("status", @["plugin", "item"]),
      ("enablement", @["plugin", "op", "enabled"]),
      ("context", @["plugin", "key"]),
      ("push-layer", @["plugin", "token", "owner", "bindings"]),
      ("pop-layer", @["plugin", "token"]),
      ("ack", @["plugin", "id"]),
      ("decorations", @["plugin", "document", "items"])]
    check expected.len == RequiredFields.len
    let reg = @["acme.a"]
    for (name, fields) in expected:
      var whole = %*{"type": name}
      for f in fields:
        whole[f] = if f == "plugin": %"acme.a" else: %"x"
      check violation(whole, reg) == ""
      for missing in fields:
        if missing == "plugin": continue
        var cut = %*{"type": name}
        for f in fields:
          if f != missing:
            cut[f] = if f == "plugin": %"acme.a" else: %"x"
        let why = violation(cut, reg)
        checkpoint name & " without " & missing & ": " & why
        check why.contains("without '" & missing & "'")

  test "the replies a request is matched by carry its id":
    let reg = @["acme.a"]
    for t in ["answer", "rows", "done"]:
      check violation(%*{"type": t, "plugin": "acme.a"}, reg).contains("without 'id'")
      check violation(%*{"type": t, "plugin": "acme.a", "id": "r1"}, reg) == ""
    # `error` names its request where it is matched, not on the wire.
    check violation(%*{"type": "error", "plugin": "acme.a"}, reg) == ""

  test "a log line and a progress report still name their plugin":
    let reg = @["acme.a"]
    check violation(%*{"type": "log", "message": "hi"}, reg).contains("names no plugin")
    check violation(%*{"type": "progress"}, reg).contains("names no plugin")
    check violation(%*{"type": "hello"}, reg) == ""

suite "§11.4.4: the view codec keeps every field a plugin sets":

  test "disabled options, a first-row highlight and a first-row selection survive":
    let tree = viewTreeNode("root", "Root", @[
      viewList("l", @[ViewOption(id: "a", label: "A"),
                      ViewOption(id: "b", label: "B", disabled: true)],
               highlight = 0),
      viewSelect("s", @[ViewOption(id: "x", label: "X")], selected = 0)])
    let back = decodeViewTree(tree.toJson)
    check back.error == ""
    let l = back.tree.children[0]
    check l.options.len == 2
    check not l.options[0].disabled
    check l.options[1].disabled
    check l.highlight == 0
    let s = back.tree.children[1]
    check s.selected == 0
    check s.highlight == 0
    # And a node that sets neither keeps "none" (-1), not row 0.
    check back.tree.selected == -1
    check back.tree.highlight == -1

suite "§11.4.4, §11.4.7: patches":

  test "the patched tree is held to the node budget as a whole":
    # Each replacement fits on its own; together with the rest of the tree
    # it does not.
    let tree = viewTreeNode("root", "Root", @[viewText("a", ""), viewText("b", "")])
    let patch = %*[{"id": "a", "node": viewTreeNode("a", "A", @[
      viewText("a1", ""), viewText("a2", "")]).toJson}]
    let refused = applyViewPatch(tree, patch, budget = 4)
    check refused.error.contains("the patched tree has 5 nodes, more than 4")
    let tree2 = viewTreeNode("root", "Root", @[viewText("a", ""), viewText("b", "")])
    let fits = applyViewPatch(tree2, patch, budget = 5)
    check fits.error == ""
    check fits.nodes == 5
    check countNodes(fits.tree) == 5

  test "a patch that is not an array, or for a surface with no tree, is refused":
    let tree = viewTreeNode("root", "Root", @[viewText("a", "old")])
    let notArray = applyViewPatch(tree, %*{"id": "a", "node": viewText("a", "new").toJson})
    check notArray.error.contains("not an array")
    check tree.children[0].text == "old"
    check applyViewPatch(nil, %*[]).error.contains("has no tree")
    check applyViewPatch(tree, nil).error.contains("not an array")

suite "§11.7.2: binding rows":

  test "a row's op may be spelled `command`, and its scope defaults to the window":
    # The manifest's own spelling (`"command": "watch.add-changed"`) is what
    # plugin authors write; `op` wins when a row has both.
    let rows = bindingsFrom(%*[
      {"key": "F7", "command": "watch.add-changed", "when": "plugin.ct-lens.watch.hasChanges"},
      {"key": "shift+f7", "op": "jump.mode", "command": "ignored", "scope": "ct-lens.jump/calls"}])
    check rows.len == 2
    check rows[0].op == "watch.add-changed"
    check rows[0].scope == "window"
    check rows[0].whenClause == "plugin.ct-lens.watch.hasChanges"
    check rows[0].key == bindingKeyName("F7")
    check rows[1].op == "jump.mode"
    check rows[1].scope == "ct-lens.jump/calls"
    check rows[1].whenClause == ""
    check bindingsFrom(nil).len == 0
    check bindingsFrom(%*{"key": "F7"}).len == 0

  test "a binding row round-trips through its JSON form":
    # The key is stored in its canonical spelling, which is what a row read
    # back from the wire carries.
    let row = PluginBinding(key: bindingKeyName("ctrl+alt+m"), op: "lens.mode",
                            scope: "ct-lens.jump/calls", whenClause: "a && !b")
    check bindingsFrom(%*[row.toJson]) == @[row]
