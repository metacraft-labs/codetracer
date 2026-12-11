## test_plugin_key_snapshot.nim — `plugin_host/key_snapshot.nim`, the key
## snapshot a front-end that does not hold the `Supervisor` decides plugin keys
## from (§11.7.1).
##
## Pure: the snapshot is JSON, written here in the shape the desktop main
## process sends it (`index/plugin_sessions.snapshotOf`: `layers`, `statics`,
## `context`, `reserved`, `chordCount`, `chordWindowMs`), and every case asks
## the resolver one question about it. Nothing is started and nothing is
## waited for, so the suite runs on every backend the renderer and the main
## process are built for.
##
## What is pinned is the routing a user sees (the writing-plugins guide's
## "Commands, keys and enablement" and "Modal layers"):
##
## * a reserved key (the palette's, the recovery chord's) is no plugin's, in
##   any spelling of it;
## * the TOP layer answers first; a surface layer answers only while its
##   surface is focused; a layer whose plugin is suspect is transparent, and
##   the plugin is named so it can take the strike;
## * a static binding answers in its scope, which a plugin may write as its
##   own local surface id, and only while its `when` clause holds over the
##   plugin context in the snapshot and the front-end's own context;
## * the recovery chord is three Escapes within a second unless the snapshot
##   says otherwise, and it drops every layer at once.

import std/[json, tables, unittest]

import plugin_host/key_snapshot
import ../../../../common/key_names

proc binding(key, op: string; whenClause = ""): JsonNode =
  ## A binding row as the snapshot carries it: the key in its canonical
  ## spelling, the way `protocol.bindingsFrom` stored it.
  %*{"key": bindingKeyName(key), "op": op, "when": whenClause}

proc layer(plugin, token: string; bindings: seq[JsonNode]; window = true;
           owner = ""; suspect = false): JsonNode =
  var bs = newJArray()
  for b in bindings: bs.add b
  %*{"plugin": plugin, "token": token, "window": window, "owner": owner,
     "label": token, "suspect": suspect, "bindings": bs}

proc staticRow(plugin, key, op: string; scope = "window";
               whenClause = ""): JsonNode =
  %*{"plugin": plugin, "key": bindingKeyName(key), "scope": scope,
     "when": whenClause, "op": op}

proc snapshot(layers: seq[JsonNode] = @[]; statics: seq[JsonNode] = @[];
              context = newJObject(); reserved: seq[string] = @[]): JsonNode =
  var ls = newJArray()
  for l in layers: ls.add l
  var ss = newJArray()
  for s in statics: ss.add s
  var rs = newJArray()
  for r in reserved: rs.add %r
  %*{"layers": ls, "statics": ss, "context": context, "reserved": rs}

suite "§11.7.1: reserved keys are no plugin's":

  test "the palette key is reserved in every spelling, for layers and statics alike":
    # The main process sends the reserved keys lower-cased; a front-end names
    # the key pressed in its own spelling. Both are compared canonically.
    let snap = snapshot(
      layers = @[layer("acme.a", "t1", @[binding("ctrl+shift+p", "palette.steal"),
                                         binding("j", "acme.down")])],
      statics = @[staticRow("acme.a", "ctrl+shift+p", "palette.steal")],
      reserved = @["ctrl+shift+p"])
    check snap.isReserved("Ctrl+Shift+P")
    check snap.isReserved("ctrl+shift+p")
    check not snap.resolveLayer("Ctrl+Shift+P", "").found
    check not snap.resolveStatic("Ctrl+Shift+P", "").found
    # The control: the same layer still answers a key nobody reserved.
    let r = snap.resolveLayer("j", "")
    check r.found
    check r.op == "acme.down"

  test "the recovery chord's key is Esc in any spelling, and only Esc":
    check isRecoveryChordKey("Esc")
    check isRecoveryChordKey("escape")
    check not isRecoveryChordKey("e")
    check not isRecoveryChordKey("ctrl+[")

suite "§11.7.3: plugin layers":

  test "the top layer answers first":
    let snap = snapshot(layers = @[
      layer("acme.a", "bottom", @[binding("j", "a.down")]),
      layer("acme.b", "top", @[binding("j", "b.down")])])
    let r = snap.resolveLayer("j", "")
    check r.found
    check r.plugin == "acme.b"
    check r.op == "b.down"
    check r.viaLayer == "top"
    check r.passedSuspect.len == 0

  test "a key the top layer does not bind falls to the layer below":
    let snap = snapshot(layers = @[
      layer("acme.a", "bottom", @[binding("k", "a.up")]),
      layer("acme.b", "top", @[binding("j", "b.down")])])
    let r = snap.resolveLayer("k", "")
    check r.found
    check r.plugin == "acme.a"
    check r.viaLayer == "bottom"
    check not snap.resolveLayer("x", "").found

  test "a surface layer answers only while its surface is focused":
    let snap = snapshot(layers = @[
      layer("acme.a", "pane-mode", @[binding("j", "a.down")], window = false,
            owner = "acme.a/calls")])
    check snap.resolveLayer("j", "acme.a/calls").found
    check not snap.resolveLayer("j", "acme.b/other").found
    check not snap.resolveLayer("j", "").found

  test "a suspect plugin's layer is transparent, and its plugin is named":
    # §11.7.4: a layer whose plugin missed an input deadline lets keys
    # through; the front-end reports the plugin back so it takes the strike.
    let snap = snapshot(layers = @[
      layer("acme.a", "below", @[binding("j", "a.down")]),
      layer("acme.b", "stuck", @[binding("j", "b.down")], suspect = true)])
    let r = snap.resolveLayer("j", "")
    check r.found
    check r.plugin == "acme.a"
    check r.viaLayer == "below"
    check r.passedSuspect == @["acme.b"]

  test "a key no layer takes still names the suspect layer it fell through":
    let snap = snapshot(layers = @[
      layer("acme.b", "stuck", @[binding("j", "b.down")], suspect = true)])
    let r = snap.resolveLayer("j", "")
    check not r.found
    check r.passedSuspect == @["acme.b"]

  test "a layer binding's when clause is read over the plugin context":
    let ctx = %*{"plugin.acme.a.armed": false}
    let snap = snapshot(
      layers = @[layer("acme.a", "t", @[binding("j", "a.down",
                                                "plugin.acme.a.armed")])],
      context = ctx)
    check not snap.resolveLayer("j", "").found
    snap["context"]["plugin.acme.a.armed"] = %true
    check snap.resolveLayer("j", "").found

  test "the recovery chord drops every layer at once, and the statics stay":
    let snap = snapshot(
      layers = @[layer("acme.a", "t", @[binding("j", "a.down")])],
      statics = @[staticRow("acme.a", "f7", "a.add")])
    check snap.resolveLayer("j", "").found
    snap.dropLayers()
    check not snap.resolveLayer("j", "").found
    check snap["layers"].len == 0
    check snap.resolveStatic("f7", "").found

suite "§11.7.2: static bindings":

  test "a window binding answers wherever the focus is":
    let snap = snapshot(statics = @[staticRow("acme.a", "f7", "a.add")])
    for focus in ["", "acme.a/calls", "editor"]:
      let r = snap.resolveStatic("F7", focus)
      check r.found
      check r.plugin == "acme.a"
      check r.op == "a.add"

  test "a binding scoped to a plugin's own surface answers on that surface only":
    # A plugin writes its own pane's LOCAL id as the scope; the front-end
    # names the focused surface by its qualified id.
    let snap = snapshot(statics = @[
      staticRow("acme.a", "enter", "a.jump", scope = "calls")])
    check snap.resolveStatic("enter", "acme.a/calls").found
    check snap.resolveStatic("enter", "calls").found
    check not snap.resolveStatic("enter", "acme.b/calls").found
    check not snap.resolveStatic("enter", "").found

  test "a when clause gates the binding, over the snapshot's context":
    let snap = snapshot(
      statics = @[staticRow("acme.a", "f7", "a.add",
                            whenClause = "plugin.acme.a.hasChanges")],
      context = %*{"plugin.acme.a.hasChanges": false})
    check not snap.resolveStatic("f7", "").found
    snap["context"]["plugin.acme.a.hasChanges"] = %true
    check snap.resolveStatic("f7", "").found

  test "the front-end's own context is read too, and the snapshot's overrides it":
    var host = initTable[string, bool]()
    host["editorFocus"] = true
    host["plugin.acme.a.ready"] = true
    let snap = snapshot(
      statics = @[staticRow("acme.a", "f7", "a.add", whenClause = "editorFocus"),
                  staticRow("acme.a", "f8", "a.go",
                            whenClause = "plugin.acme.a.ready")],
      context = %*{"plugin.acme.a.ready": false})
    check snap.resolveStatic("f7", "", host).found
    check not snap.resolveStatic("f7", "").found
    # The plugin's own pushed value is the one in force.
    check not snap.resolveStatic("f8", "", host).found

  test "the first matching row answers":
    let snap = snapshot(statics = @[
      staticRow("acme.a", "f7", "a.add", whenClause = "never"),
      staticRow("acme.b", "f7", "b.add"),
      staticRow("acme.c", "f7", "c.add")])
    let r = snap.resolveStatic("f7", "")
    check r.found
    check r.plugin == "acme.b"
    check r.op == "b.add"

  test "a missing snapshot routes nothing":
    let none: JsonNode = nil
    check not none.resolveLayer("j", "").found
    check not none.resolveStatic("j", "").found

suite "§11.7.6: the recovery chord's shape":

  test "three Escapes within a second unless the snapshot says otherwise":
    let none: JsonNode = nil
    check none.chordCount == 3
    check none.chordWindowMs == 1_000
    check newJObject().chordCount == 3
    check newJObject().chordWindowMs == 1_000
    let told = %*{"chordCount": 4, "chordWindowMs": 750}
    check told.chordCount == 4
    check told.chordWindowMs == 750

  test "dropping the layers of a missing snapshot is harmless":
    let none: JsonNode = nil
    none.dropLayers()
    check none.isNil
